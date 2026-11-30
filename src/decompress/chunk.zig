//! The type-erased core of decompression: everything that depends on the
//! latent type but not on the number type.
//!
//! `ChunkCore` holds what is fixed for a chunk and is immutable once built,
//! so pages of one chunk can be decoded concurrently. `PageCore` holds the
//! state of one page and its own working memory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const constants = @import("../constants.zig");
const errors = @import("../errors.zig");
const number = @import("../number.zig");
const latent = @import("latent.zig");
const page_meta = @import("../meta/page_meta.zig");
const per_latent_var = @import("../meta/per_latent_var.zig");
const ChunkMeta = @import("../meta/chunk_meta.zig").ChunkMeta;
const Source = @import("../io/source.zig").Source;
const BitReader = @import("../io/bit_reader.zig").BitReader;
const Diagnostics = errors.Diagnostics;
const LatentType = number.LatentType;
const LatentVarKey = per_latent_var.LatentVarKey;
const PerLatentVar = per_latent_var.PerLatentVar;
const Scratch = latent.Scratch;
const full_batch_n = constants.full_batch_n;

const DynChunkLatent = union(LatentType) {
    u8: latent.ChunkLatent(u8),
    u16: latent.ChunkLatent(u16),
    u32: latent.ChunkLatent(u32),
    u64: latent.ChunkLatent(u64),

    fn deinit(self: *DynChunkLatent, gpa: Allocator) void {
        switch (self.*) {
            inline else => |*chunk_latent| chunk_latent.deinit(gpa),
        }
    }

    fn nBins(self: *const DynChunkLatent) usize {
        return switch (self.*) {
            inline else => |*chunk_latent| chunk_latent.n_bins,
        };
    }

    /// `latent.ChunkLatent.batch_bytes`.
    fn batchBytes(self: *const DynChunkLatent) usize {
        return switch (self.*) {
            inline else => |*chunk_latent| chunk_latent.batch_bytes,
        };
    }

    /// `latent.ChunkLatent.batchBytesFor`.
    fn batchBytesFor(self: *const DynChunkLatent, pre_delta_n: usize) usize {
        return switch (self.*) {
            inline else => |*chunk_latent| chunk_latent.batchBytesFor(pre_delta_n),
        };
    }

    fn nLatentsPerState(self: *const DynChunkLatent) usize {
        return switch (self.*) {
            inline else => |*chunk_latent| chunk_latent.delta.nLatentsPerState(),
        };
    }
};

/// Of two pages decoded together, the one that failed.
pub const Side = enum { a, b };

/// Three quarters of the 64 KB first-level data cache of the Neoverse cores.
const pair_table_bytes = 48 * 1024;
/// A quarter of their 1 MB second-level cache.
const pair_history_bytes = 256 * 1024;

const DynPageLatent = union(LatentType) {
    u8: latent.PageLatent(u8),
    u16: latent.PageLatent(u16),
    u32: latent.PageLatent(u32),
    u64: latent.PageLatent(u64),

    fn deinit(self: *DynPageLatent, gpa: Allocator) void {
        switch (self.*) {
            inline else => |*page_latent| page_latent.deinit(gpa),
        }
    }
};

/// The working memory of one page: a batch of latents per latent variable.
pub const PageScratch = struct {
    delta: Scratch = .{},
    primary: Scratch = .{},
    secondary: Scratch = .{},
    /// The tANS states of a batch of two pages decoded together
    /// (`readBatchPair`), of the first page's scratch; after the rest, which
    /// keeps its layout.
    pair_states: [2][full_batch_n]u16 align(64) = undefined,

    fn get(self: *PageScratch, key: LatentVarKey) *Scratch {
        return switch (key) {
            .delta => &self.delta,
            .primary => &self.primary,
            .secondary => &self.secondary,
        };
    }
};

pub const ChunkCore = struct {
    meta: ChunkMeta,
    latents: PerLatentVar(DynChunkLatent),
    /// True when `.dict` + `.no_op` delta and primary bins prove every index < dict.len.
    dict_bounds_proven: bool = false,
    /// True when `.lookback` delta bins prove every decoded lookback is in `[1, window_n]`.
    lookback_bounds_proven: bool = false,
    /// Precomputed result of `readsBits()`.
    reads_bits: bool = true,
    /// Precomputed max delta state count across primary/secondary/meta.
    max_state_n: usize = 0,

    /// Whether a variable of the chunk gains from being decoded with one of
    /// another chunk (`latent.PageLatent.pairs`).
    pub fn gainsFromPairs(self: *const ChunkCore) bool {
        for (LatentVarKey.all) |key| {
            const dyn = self.latents.get(key) orelse continue;
            switch (dyn.*) {
                inline else => |*chunk_latent, tag| if (latent.PageLatent(tag.Type()).pairs(chunk_latent)) return true,
            }
        }
        return false;
    }

    /// The bytes of history its lookback windows reach back over, which
    /// decoding reads anywhere in for every number.
    pub fn historyBytes(self: *const ChunkCore) usize {
        var sum: usize = 0;
        for (LatentVarKey.all) |key| {
            const dyn = self.latents.get(key) orelse continue;
            switch (dyn.*) {
                inline else => |*chunk_latent, tag| switch (chunk_latent.delta) {
                    .lookback => |config| sum += config.windowN() * @sizeOf(tag.Type()),
                    else => {},
                },
            }
        }
        return sum;
    }

    /// Whether two chunks gain from being decoded together: a variable of
    /// each does, and what both read for every symbol fits the caches.
    /// Taking turns between two chunks batch by batch takes turns with
    /// their tables, which the first-level cache must hold both of, and
    /// with their lookback windows, which the second-level one must.
    pub fn pairsWith(a: *const ChunkCore, b: *const ChunkCore) bool {
        return a.gainsFromPairs() and b.gainsFromPairs() and
            a.tableBytes() + b.tableBytes() <= pair_table_bytes and
            a.historyBytes() + b.historyBytes() <= pair_history_bytes;
    }

    /// Whether its batches read any bits. Those that read none, of a
    /// constant, are written as fast as memory takes them.
    pub inline fn readsBits(self: *const ChunkCore) bool {
        return self.reads_bits;
    }

    pub fn constantClassicValue(self: *const ChunkCore, comptime T: type) ?T {
        if (self.reads_bits or self.meta.mode != .classic or self.meta.delta_encoding != .no_op) return null;
        const tag = comptime LatentType.of(number.Latent(T));
        const chunk_latent = &@field(self.latents.primary, @tagName(tag));
        return number.fromLatentOrdered(T, chunk_latent.first_lower);
    }

    /// The bytes of its tANS tables, which decoding reads for every symbol.
    pub fn tableBytes(self: *const ChunkCore) usize {
        var sum: usize = 0;
        for (LatentVarKey.all) |key| {
            const dyn = self.latents.get(key) orelse continue;
            sum += switch (dyn.*) {
                inline else => |*chunk_latent| chunk_latent.nodes.len * @sizeOf(@TypeOf(chunk_latent.nodes[0])),
            };
        }
        return sum;
    }

    pub const InitError = Allocator.Error || error{Corruption};

    /// Builds the decoding tables of a chunk. On success the core owns
    /// `meta`; on failure the caller still does.
    pub fn init(gpa: Allocator, meta: ChunkMeta) InitError!ChunkCore {
        var delta: ?DynChunkLatent = null;
        errdefer if (delta) |*dyn| dyn.deinit(gpa);
        if (meta.per_latent_var.delta != null) delta = try initLatent(gpa, &meta, .delta);
        var primary = try initLatent(gpa, &meta, .primary);
        errdefer primary.deinit(gpa);
        var secondary: ?DynChunkLatent = null;
        errdefer if (secondary) |*dyn| dyn.deinit(gpa);
        if (meta.per_latent_var.secondary != null) secondary = try initLatent(gpa, &meta, .secondary);
        const dict_bounds_proven = blk: {
            if (meta.mode != .dict or meta.delta_encoding != .no_op) break :blk false;
            const dict_len = meta.mode.dict.len();
            const bins = meta.per_latent_var.primary.bins.get(u32);
            if (bins.len == 0) break :blk false;
            for (bins) |bin| {
                if (bin.offset_bits > 32) break :blk false;
                const max_idx = @as(u64, bin.lower) + ((@as(u64, 1) << @intCast(bin.offset_bits)) - 1);
                if (max_idx >= dict_len) break :blk false;
            }
            break :blk true;
        };
        const lookback_bounds_proven = blk: {
            if (meta.delta_encoding != .lookback) break :blk false;
            const window_n = meta.delta_encoding.lookback.config.windowN();
            const delta_meta = meta.per_latent_var.delta orelse break :blk false;
            const bins = delta_meta.bins.get(constants.DeltaLookback);
            if (bins.len == 0) break :blk false;
            for (bins) |bin| {
                if (bin.lower < 1 or bin.offset_bits > 32) break :blk false;
                const max_lb = @as(u64, bin.lower) + ((@as(u64, 1) << @intCast(bin.offset_bits)) - 1);
                if (max_lb > window_n) break :blk false;
            }
            break :blk true;
        };
        const latents: PerLatentVar(DynChunkLatent) = .{ .delta = delta, .primary = primary, .secondary = secondary };
        var reads_bits = false;
        for (LatentVarKey.all) |key| {
            const dyn = latents.get(key) orelse continue;
            switch (dyn.*) {
                inline else => |*chunk_latent| if (chunk_latent.n_bins > 1 or chunk_latent.offset_read != .none) {
                    reads_bits = true;
                },
            }
        }
        var max_state_n = meta.nLatentsPerDeltaState();
        for ([_]LatentVarKey{ .primary, .secondary }) |key| {
            if (latents.get(key)) |dyn| max_state_n = @max(max_state_n, dyn.nLatentsPerState());
        }
        return .{
            .meta = meta,
            .latents = latents,
            .dict_bounds_proven = dict_bounds_proven,
            .lookback_bounds_proven = lookback_bounds_proven,
            .reads_bits = reads_bits,
            .max_state_n = max_state_n,
        };
    }

    fn initLatent(gpa: Allocator, meta: *const ChunkMeta, key: LatentVarKey) InitError!DynChunkLatent {
        const latent_var = meta.per_latent_var.get(key).?;
        const delta = meta.delta_encoding.forLatentVar(key);
        switch (latent_var.bins) {
            inline else => |bins, tag| {
                const chunk_latent = try latent.ChunkLatent(tag.Type()).init(gpa, latent_var.ans_size_log, bins, delta);
                return @unionInit(DynChunkLatent, @tagName(tag), chunk_latent);
            },
        }
    }

    pub fn deinit(self: *ChunkCore, gpa: Allocator) void {
        for (LatentVarKey.all) |key| {
            if (self.latents.getMut(key)) |dyn| dyn.deinit(gpa);
        }
        self.meta.deinit(gpa);
    }
};

pub const PageCore = struct {
    /// Numbers of the page not yet decoded.
    n_remaining: usize,
    /// How many of them may still be decoded: the delta decoders were given
    /// history for no more.
    n_decodable: usize,
    latents: PerLatentVar(DynPageLatent),
    scratch: *PageScratch,
    owns_scratch: bool = true,
    /// How many lookbacks the delta latent variable decoded for the current
    /// batch.
    lookback_n: usize = 0,

    pub const InitError = errors.ReadError || Allocator.Error;

    /// Reads the metadata of a page of `n` numbers, of which the caller
    /// will decode at most `read_limit`. Working memory that grows with the
    /// length of a page is sized by the limit, rounded up to whole batches,
    /// so that a page cannot claim more of it than its reader will take.
    pub fn init(gpa: Allocator, src: *Source, chunk: *const ChunkCore, n: usize, read_limit: usize, diag: ?*Diagnostics) InitError!PageCore {
        return initInto(gpa, null, src, chunk, n, read_limit, diag);
    }

    /// Like `init`, using caller-provided `scratch` instead of allocating it.
    pub fn initWithScratch(gpa: Allocator, scratch: *PageScratch, src: *Source, chunk: *const ChunkCore, n: usize, read_limit: usize, diag: ?*Diagnostics) InitError!PageCore {
        return initInto(gpa, scratch, src, chunk, n, read_limit, diag);
    }

    fn initInto(gpa: Allocator, scratch_opt: ?*PageScratch, src: *Source, chunk: *const ChunkCore, n: usize, read_limit: usize, diag: ?*Diagnostics) InitError!PageCore {
        const decodable_n = if (read_limit >= n) n else @min(n, std.mem.alignForward(usize, read_limit, full_batch_n));
        const n_in_body = n -| chunk.meta.nLatentsPerDeltaState();
        if (n_in_body > 0) {
            for (LatentVarKey.all) |key| {
                const dyn = chunk.latents.get(key) orelse continue;
                if (dyn.nBins() == 0) return errors.corruption(diag, .no_bins_for_page);
            }
        }
        const owns_scratch = scratch_opt == null;
        const scratch = scratch_opt orelse try gpa.create(PageScratch);
        errdefer if (owns_scratch) gpa.destroy(scratch);
        // Field by field: assigned whole, the 13 KB were copied from a
        // constant, the arrays that are undefined anyway included.
        inline for (.{ &scratch.delta, &scratch.primary, &scratch.secondary }) |part| part.filled_with = null;

        var delta: ?DynPageLatent = null;
        errdefer if (delta) |*dyn| dyn.deinit(gpa);
        if (chunk.latents.delta) |*dyn| delta = try initLatent(gpa, src, dyn, decodable_n, &scratch.delta);
        var primary = try initLatent(gpa, src, &chunk.latents.primary, decodable_n, &scratch.primary);
        errdefer primary.deinit(gpa);
        var secondary: ?DynPageLatent = null;
        errdefer if (secondary) |*dyn| dyn.deinit(gpa);
        if (chunk.latents.secondary) |*dyn| secondary = try initLatent(gpa, src, dyn, decodable_n, &scratch.secondary);
        if (chunk.lookback_bounds_proven) {
            setLookbackProven(&primary);
            if (secondary) |*s| setLookbackProven(s);
        }

        try page_meta.drainPadding(src, diag);
        return .{
            .n_remaining = n,
            .n_decodable = decodable_n,
            .latents = .{ .delta = delta, .primary = primary, .secondary = secondary },
            .scratch = scratch,
            .owns_scratch = owns_scratch,
        };
    }

    fn setLookbackProven(dyn: *DynPageLatent) void {
        switch (dyn.*) {
            inline else => |*page_latent| switch (page_latent.delta) {
                .lookback => |*decoder| decoder.bounds_proven = decoder.retained > decoder.window_n,
                else => {},
            },
        }
    }

    fn initLatent(gpa: Allocator, src: *Source, dyn: *const DynChunkLatent, decodable_n: usize, scratch: *Scratch) InitError!DynPageLatent {
        switch (dyn.*) {
            inline else => |*chunk_latent, tag| {
                chunk_latent.primeScratch(scratch);
                const page_latent = try latent.PageLatent(tag.Type()).init(gpa, src, chunk_latent, decodable_n);
                return @unionInit(DynPageLatent, @tagName(tag), page_latent);
            },
        }
    }

    pub fn deinit(self: *PageCore, gpa: Allocator) void {
        for (LatentVarKey.all) |key| {
            if (self.latents.getMut(key)) |dyn| dyn.deinit(gpa);
        }
        if (self.owns_scratch) gpa.destroy(self.scratch);
    }

    /// Decodes the latents of the next batch into the scratch: afterwards
    /// the first `min(n_remaining, full_batch_n)` primary and secondary
    /// latents are final. Call `finishBatch` once they are consumed.
    pub fn readBatch(self: *PageCore, src: *Source, chunk: *const ChunkCore, batch_n: usize, diag: ?*Diagnostics) errors.ReadError!void {
        std.debug.assert(batch_n == @min(self.n_remaining, full_batch_n));
        std.debug.assert(batch_n <= self.n_decodable);
        if (self.latents.delta) |*dyn| {
            // Lookbacks line up with the page body, which lacks the state.
            const limit = @min(self.n_remaining -| chunk.meta.nLatentsPerDeltaState(), batch_n);
            var reader = try src.begin(chunk.latents.delta.?.batchBytesFor(limit));
            switch (dyn.*) {
                inline else => |*page_latent, tag| {
                    const chunk_latent = &@field(chunk.latents.delta.?, @tagName(tag));
                    page_latent.readBatchPreDelta(chunk_latent, &reader, limit, &self.scratch.delta);
                },
            }
            try src.end(&reader);
            self.lookback_n = limit;
        }
        try self.readVar(src, &chunk.latents.primary, &self.latents.primary, &self.scratch.primary, diag);
        if (self.latents.secondary) |*dyn| {
            try self.readVar(src, &chunk.latents.secondary.?, dyn, &self.scratch.secondary, diag);
        }
    }

    fn readVar(
        self: *PageCore,
        src: *Source,
        dyn_chunk: *const DynChunkLatent,
        dyn_page: *DynPageLatent,
        scratch: *Scratch,
        diag: ?*Diagnostics,
    ) errors.ReadError!void {
        switch (dyn_page.*) {
            inline else => |*page_latent, tag| {
                const chunk_latent = &@field(dyn_chunk.*, @tagName(tag));
                return self.readVarTyped(tag.Type(), src, chunk_latent, page_latent, scratch, diag);
            },
        }
    }

    noinline fn readVarTyped(
        self: *PageCore,
        comptime L: type,
        src: *Source,
        chunk_latent: *const latent.ChunkLatent(L),
        page_latent: *latent.PageLatent(L),
        scratch: *Scratch,
        diag: ?*Diagnostics,
    ) errors.ReadError!void {
        const n_remaining = self.n_remaining;
        // The final batches of a page hold fewer stored latents than
        // numbers: the delta state supplies the rest.
        const pre_delta_n = @min(full_batch_n, n_remaining -| chunk_latent.delta.nLatentsPerState());
        const req_bytes = chunk_latent.batchBytesFor(pre_delta_n);
        if (req_bytes == 0) {
            @branchHint(.unlikely);
            page_latent.fillConstantPreDelta(chunk_latent, pre_delta_n, scratch);
        } else {
            var reader = try src.begin(req_bytes);
            page_latent.readBatchPreDelta(chunk_latent, &reader, pre_delta_n, scratch);
            try src.end(&reader);
        }
        const batch = scratch.latentsAs(L)[0..@min(n_remaining, full_batch_n)];
        const lookbacks = self.scratch.delta.constLatentsAs(constants.DeltaLookback)[0..self.lookback_n];
        if (page_latent.writesLatents()) scratch.filled_with = null;
        page_latent.decodeDelta(lookbacks, batch) catch {
            return errors.corruption(diag, .lookback_out_of_range);
        };
    }

    /// The delta decoding of a variable whose batch is in `scratch`.
    inline fn decodeVarDelta(self: *PageCore, dyn_page: *DynPageLatent, scratch: *Scratch, diag: ?*Diagnostics) error{Corruption}!void {
        switch (dyn_page.*) {
            inline else => |*page_latent, tag| {
                const L = tag.Type();
                const batch = scratch.latentsAs(L)[0..@min(self.n_remaining, full_batch_n)];
                const lookbacks = self.scratch.delta.constLatentsAs(constants.DeltaLookback)[0..self.lookback_n];
                if (page_latent.writesLatents()) scratch.filled_with = null;
                page_latent.decodeDelta(lookbacks, batch) catch {
                    return errors.corruption(diag, .lookback_out_of_range);
                };
            },
        }
    }

    /// Whether the next batch of every variable of the page is a full one,
    /// which `readBatchPair` needs.
    pub inline fn canPair(self: *const PageCore, chunk: *const ChunkCore) bool {
        if (!latent.pair_decoding) return false;
        return self.n_decodable >= full_batch_n and self.n_remaining >= full_batch_n + chunk.max_state_n;
    }

    /// `readBatch` of the next full batches of two pages, `a` of `chunk_a`
    /// and `b` of `chunk_b`, both `canPair`: of the same result, with the
    /// tANS symbols of every variable both have, of the same latent type,
    /// decoded in one loop. On an error, `failed` says which page it was.
    pub fn readBatchPair(
        a: *PageCore,
        src_a: *Source,
        chunk_a: *const ChunkCore,
        diag_a: ?*Diagnostics,
        b: *PageCore,
        src_b: *Source,
        chunk_b: *const ChunkCore,
        diag_b: ?*Diagnostics,
        failed: *Side,
    ) errors.ReadError!void {
        try preDeltaPair(.delta, a, src_a, chunk_a, b, src_b, chunk_b, failed);
        if (a.latents.delta != null) a.lookback_n = full_batch_n;
        if (b.latents.delta != null) b.lookback_n = full_batch_n;
        inline for (.{ LatentVarKey.primary, LatentVarKey.secondary }) |key| {
            try preDeltaPair(key, a, src_a, chunk_a, b, src_b, chunk_b, failed);
            if (a.latents.getMut(key)) |dyn| {
                failed.* = .a;
                try a.decodeVarDelta(dyn, a.scratch.get(key), diag_a);
            }
            if (b.latents.getMut(key)) |dyn| {
                failed.* = .b;
                try b.decodeVarDelta(dyn, b.scratch.get(key), diag_b);
            }
        }
    }

    /// The batch of variable `key` of both pages before its delta decoding:
    /// in one loop if both have it with the same latent type, else each.
    fn preDeltaPair(
        comptime key: LatentVarKey,
        a: *PageCore,
        src_a: *Source,
        chunk_a: *const ChunkCore,
        b: *PageCore,
        src_b: *Source,
        chunk_b: *const ChunkCore,
        failed: *Side,
    ) errors.ReadError!void {
        const page_a = a.latents.getMut(key);
        const page_b = b.latents.getMut(key);
        if (page_a == null and page_b == null) return;
        failed.* = .a;
        var reader_a: ?BitReader = if (page_a != null) try src_a.begin(chunk_a.latents.get(key).?.batchBytes()) else null;
        failed.* = .b;
        var reader_b: ?BitReader = if (page_b != null) try src_b.begin(chunk_b.latents.get(key).?.batchBytes()) else null;
        const same_type = page_a != null and page_b != null and std.meta.activeTag(page_a.?.*) == std.meta.activeTag(page_b.?.*);
        if (same_type) {
            switch (page_a.?.*) {
                inline else => |*latent_a, tag| {
                    const latent_b = &@field(page_b.?.*, @tagName(tag));
                    const chunk_latent_a = &@field(chunk_a.latents.get(key).?.*, @tagName(tag));
                    const chunk_latent_b = &@field(chunk_b.latents.get(key).?.*, @tagName(tag));
                    latent_a.readBatchPreDeltaPair(chunk_latent_a, &reader_a.?, a.scratch.get(key), latent_b, chunk_latent_b, &reader_b.?, b.scratch.get(key), &a.scratch.pair_states);
                },
            }
        } else {
            inline for (.{ .{ page_a, &reader_a, chunk_a, a }, .{ page_b, &reader_b, chunk_b, b } }) |one| {
                if (one[0]) |dyn| switch (dyn.*) {
                    inline else => |*page_latent, tag| {
                        const chunk_latent = &@field(one[2].latents.get(key).?.*, @tagName(tag));
                        page_latent.readBatchPreDelta(chunk_latent, &one[1].*.?, full_batch_n, one[3].scratch.get(key));
                    },
                };
            }
        }
        failed.* = .a;
        if (reader_a) |*reader| try src_a.end(reader);
        failed.* = .b;
        if (reader_b) |*reader| try src_b.end(reader);
    }

    /// Marks `batch_n` numbers as consumed and, at the end of the page,
    /// checks its zero padding.
    pub fn finishBatch(self: *PageCore, src: *Source, batch_n: usize, diag: ?*Diagnostics) errors.ReadError!void {
        self.n_remaining -= batch_n;
        self.n_decodable -= batch_n;
        if (self.n_remaining == 0) try page_meta.drainPadding(src, diag);
    }
};
