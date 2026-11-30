//! Compresses one chunk: decides how to split the numbers into latent
//! variables, delta encodes them page by page, trains bins and writes the
//! chunk metadata and the pages.
//!
//! Everything that lives as long as the compressor is allocated from its
//! `ChunkMemory`; temporaries use the caller's allocator and are freed at
//! once.

const std = @import("std");
const Allocator = std.mem.Allocator;
const bits = @import("../bits.zig");
const constants = @import("../constants.zig");
const errors = @import("../errors.zig");
const number = @import("../number.zig");
const bin_meta = @import("../meta/bin.zig");
const delta_meta = @import("../meta/delta_encoding.zig");
const dyn = @import("../meta/dyn.zig");
const page_meta = @import("../meta/page_meta.zig");
const per_latent_var = @import("../meta/per_latent_var.zig");
const choose = @import("choose.zig");
const ChunkMemory = @import("chunk_memory.zig").ChunkMemory;
const latent_compressor = @import("latent_compressor.zig");
const Dissected = latent_compressor.Dissected;
const train = @import("train.zig");
const consecutive = @import("../delta/consecutive.zig");
const conv1 = @import("../delta/conv1.zig");
const grid = @import("../delta/grid.zig");
const histogram = @import("histogram.zig");
const lookback = @import("../delta/lookback.zig");
const BitWriter = @import("../io/bit_writer.zig").BitWriter;
const BinSpec = @import("../chunk_config.zig").BinSpec;
const ChunkConfig = @import("../chunk_config.zig").ChunkConfig;
const ChunkMeta = @import("../meta/chunk_meta.zig").ChunkMeta;
const FormatVersion = @import("../meta/format_version.zig").FormatVersion;
const Mode = @import("../meta/mode.zig").Mode;
const Bitlen = constants.Bitlen;
const Weight = constants.Weight;
const DeltaLookback = constants.DeltaLookback;
const Diagnostics = errors.Diagnostics;
const DeltaEncoding = delta_meta.DeltaEncoding;
const LatentVarDelta = delta_meta.LatentVarDelta;
const DynLatents = dyn.DynLatents;
const LatentType = number.LatentType;
const NumberType = number.NumberType;
const LatentVarKey = per_latent_var.LatentVarKey;
const PerLatentVar = per_latent_var.PerLatentVar;
const full_batch_n = constants.full_batch_n;

const log = std.log.scoped(.pcodec);

/// A page size hint assumes the page takes this much more than the average
/// bits per latent suggest.
const page_size_overestimation: f64 = 1.2;

/// The latents of a chunk before delta encoding, and the mode that produced
/// them.
pub const SplitLatents = struct {
    mode: Mode,
    primary: DynLatents,
    secondary: ?DynLatents = null,
    /// False when `primary` borrows the caller's unsigned numbers directly
    /// (`classic` + `no_op` delta in standalone/parallel compression).
    owns_primary: bool = true,
};

/// What a chunk takes over from an earlier chunk of the same data, and
/// leaves for later ones (see `choose.decide`).
pub fn Carry(comptime T: type) type {
    return struct {
        /// The decision to try first.
        hint: ?choose.Decision(T) = null,
        /// Where to put the decision the chunk made or took over; null if
        /// it has none worth taking over.
        made: ?*?choose.Decision(T) = null,
        /// Optional callback invoked as soon as mode/delta selection finishes,
        /// before delta encoding and bin training, so waiting threads can
        /// proceed immediately.
        on_decision: ?struct {
            ctx: *anyopaque,
            func: *const fn (ctx: *anyopaque, decision: ?choose.Decision(T)) void,
        } = null,
    };
}

const DynLatentCompressor = union(LatentType) {
    u8: latent_compressor.LatentCompressor(u8),
    u16: latent_compressor.LatentCompressor(u16),
    u32: latent_compressor.LatentCompressor(u32),
    u64: latent_compressor.LatentCompressor(u64),

    fn avgBitsPerLatent(self: *const DynLatentCompressor) f64 {
        return switch (self.*) {
            inline else => |*c| c.avgBitsPerLatent(),
        };
    }

    fn ansSizeLog(self: *const DynLatentCompressor) Bitlen {
        return switch (self.*) {
            inline else => |*c| c.encoder.size_log,
        };
    }
};

/// Where the stored latents of one variable of one page lie in the chunk's
/// latents, and the delta state that precedes them.
const PageVar = struct {
    delta_state: DynLatents,
    start: usize,
    end: usize,
};

const PageInfo = struct {
    page_n: usize,
    vars: PerLatentVar(PageVar),
    cached_bytes: ?[]const u8 = null,
};

pub const ChunkCompressor = struct {
    memory: ChunkMemory,
    meta: ChunkMeta,
    latents: PerLatentVar(DynLatentCompressor),
    page_infos: []PageInfo,
    number_type: NumberType,

    pub const Error = errors.CompressError;

    /// Does the bulk of the work of compressing `nums`. Release with
    /// `deinit`.
    pub fn init(
        comptime T: type,
        gpa: Allocator,
        nums: []const T,
        config: *const ChunkConfig,
        version: FormatVersion,
        carry: Carry(T),
        diag: ?*Diagnostics,
    ) Error!ChunkCompressor {
        return initWith(T, gpa, nums, config, version, carry, false, diag);
    }

    /// `init` that may borrow `nums` without copying for the lifetime of the
    /// compressor when `T` is unsigned and the chunk chooses `classic` + `no_op`.
    pub fn initBorrowing(
        comptime T: type,
        gpa: Allocator,
        nums: []const T,
        config: *const ChunkConfig,
        version: FormatVersion,
        carry: Carry(T),
        diag: ?*Diagnostics,
    ) Error!ChunkCompressor {
        return initWith(T, gpa, nums, config, version, carry, true, diag);
    }

    noinline fn initWith(
        comptime T: type,
        gpa: Allocator,
        nums: []const T,
        config: *const ChunkConfig,
        version: FormatVersion,
        carry: Carry(T),
        borrow_nums: bool,
        diag: ?*Diagnostics,
    ) Error!ChunkCompressor {
        const number_type: NumberType = .of(T);
        try config.validate(number_type, diag);
        if (nums.len == 0) return errors.invalidArgument(diag, .empty_chunk);
        if (nums.len > constants.max_entries) return errors.invalidArgument(diag, .chunk_too_large);
        if (config.delta_spec.isExtension() and !version.isExtended()) {
            return errors.invalidArgument(diag, .extension_not_enabled);
        }

        var memory: ChunkMemory = .init(gpa);
        errdefer memory.deinit();
        const a = memory.allocator();
        const n_per_page = try config.paging_spec.nPerPage(a, nums.len, diag);

        const bins_log = chooseUnoptimizedBinsLog(config.compression_level, nums.len);
        const want_decision = carry.made != null or carry.on_decision != null;
        const decided = try choose.decideWith(T, a, gpa, nums, config, bins_log, carry.hint, borrow_nums, want_decision);
        if (carry.made) |made| made.* = decided.decision;
        if (carry.on_decision) |cb| cb.func(cb.ctx, decided.decision);
        const split = decided.split;
        const delta_encoding = decided.delta;
        log.debug("chunk of {d} {s}: mode {t}, delta {t}, 2^{d} unoptimized bins", .{ nums.len, number_type.name(), split.mode, delta_encoding, bins_log });

        var built = try build(a, gpa, split, delta_encoding, n_per_page, bins_log, config.bin_spec);
        std.debug.assert(built.meta.validate(number_type, version) == null);
        if (try exceedsGuarantee(a, gpa, &built, number_type.latentType(), nums.len)) {
            log.debug("chunk of {d} {s}: falling back to raw bins", .{ nums.len, number_type.name() });
            // Start over in fresh memory so the candidate's memory is
            // released now.
            memory.deinit();
            memory = .init(gpa);
            const fresh = memory.allocator();
            const pages = try config.paging_spec.nPerPage(fresh, nums.len, diag);
            const fallback_split: SplitLatents = if (borrow_nums and @typeInfo(T) == .int and @typeInfo(T).int.signedness == .unsigned)
                .{ .mode = .classic, .primary = .init(T, @constCast(nums)), .owns_primary = false }
            else
                try choose.splitClassic(T, fresh, nums);
            built = try buildFallback(fresh, gpa, fallback_split, pages);
        }
        return .{ .memory = memory, .meta = built.meta, .latents = built.latents, .page_infos = built.page_infos, .number_type = number_type };
    }

    pub fn deinit(self: *ChunkCompressor) void {
        self.memory.deinit();
    }

    pub fn pageCount(self: *const ChunkCompressor) usize {
        return self.page_infos.len;
    }

    /// The count of numbers in page `page_idx`.
    pub fn pageN(self: *const ChunkCompressor, page_idx: usize) error{InvalidArgument}!usize {
        if (page_idx >= self.page_infos.len) return error.InvalidArgument;
        return self.page_infos[page_idx].page_n;
    }

    /// An upper bound of the size of the chunk metadata in bytes.
    pub fn metaSizeHint(self: *const ChunkCompressor) usize {
        return self.meta.maxSize();
    }

    /// An estimate of the size of a page in bytes, usually an overestimate.
    pub fn pageSizeHint(self: *const ChunkCompressor, page_idx: usize) error{InvalidArgument}!usize {
        if (page_idx >= self.page_infos.len) return error.InvalidArgument;
        return self.pageSizeEstimate(page_idx, page_size_overestimation);
    }

    fn pageSizeEstimate(self: *const ChunkCompressor, page_idx: usize, overestimation: f64) usize {
        const page = &self.page_infos[page_idx];
        var body_bits: usize = 0;
        for (LatentVarKey.all) |key| {
            const compressor = self.latents.get(key) orelse continue;
            const page_var = page.vars.get(key).?;
            const stored_n: f64 = @floatFromInt(page_var.end - page_var.start);
            body_bits += @intFromFloat(@ceil(stored_n * compressor.avgBitsPerLatent() * overestimation));
        }
        return self.meta.exactPageMetaSize() + (body_bits + 7) / 8;
    }

    /// Writes the chunk metadata, padded to a whole byte, and flushes.
    pub fn writeMeta(self: *const ChunkCompressor, writer: *BitWriter) BitWriter.Error!void {
        try self.meta.write(writer);
    }

    /// Writes page `page_idx`, padded to a whole byte, and flushes. `gpa` is
    /// used for working memory only.
    pub fn writePage(self: *const ChunkCompressor, gpa: Allocator, page_idx: usize, writer: *BitWriter) Error!void {
        if (page_idx >= self.page_infos.len) return error.InvalidArgument;
        const page = &self.page_infos[page_idx];
        if (page.cached_bytes) |bytes| {
            try writer.writeAlignedBytes(bytes);
            try writer.flush();
            return;
        }
        return writePageOf(gpa, &self.latents, page, writer);
    }
};

/// Writes `page` of the latents, padded to a whole byte, and flushes.
noinline fn writePageOf(gpa: Allocator, latents: *const PerLatentVar(DynLatentCompressor), page: *const PageInfo, writer: *BitWriter) ChunkCompressor.Error!void {
    var dissected: [LatentVarKey.all.len]?Dissected = @splat(null);
    defer for (&dissected) |*slot| {
        if (slot.*) |*d| d.deinit(gpa);
    };
    for (LatentVarKey.all, &dissected) |key, *slot| {
        const compressor = latents.get(key) orelse continue;
        const page_var = page.vars.get(key).?;
        slot.* = switch (compressor.*) {
            inline else => |*c| try c.dissectPage(gpa, page_var.start, page_var.end),
        };
    }
    for (LatentVarKey.all, &dissected) |key, *slot| {
        const compressor = latents.get(key) orelse continue;
        try writePageVarMeta(compressor, page.vars.get(key).?, &slot.*.?, writer);
    }
    try writer.reserve(1);
    writer.finishByte();

    var batch_start: usize = 0;
    while (batch_start < page.page_n) : (batch_start += full_batch_n) {
        for (LatentVarKey.all, &dissected) |key, *slot| {
            const compressor = latents.get(key) orelse continue;
            switch (compressor.*) {
                inline else => |*c| try c.writeBatch(&slot.*.?, batch_start, writer),
            }
        }
    }
    try writer.reserve(1);
    writer.finishByte();
    try writer.flush();
}

/// Writes one variable's share of the page metadata: the delta state, then
/// the tANS states moved down to `[0, table_size)`.
fn writePageVarMeta(compressor: *const DynLatentCompressor, page_var: *const PageVar, dissected: *const Dissected, writer: *BitWriter) BitWriter.Error!void {
    switch (page_var.delta_state) {
        inline else => |state, tag| try page_meta.writeDeltaState(tag.Type(), state, writer),
    }
    const ans_size_log = compressor.ansSizeLog();
    var states = dissected.ans_final_states;
    for (&states) |*state| state.* -= @as(constants.AnsState, 1) << @intCast(ans_size_log);
    try page_meta.writeAnsStates(states, ans_size_log, writer);
}

/// Higher levels use more histogram bins, but never so many that the bins
/// could not be learned from the chunk.
fn chooseUnoptimizedBinsLog(compression_level: usize, n: usize) Bitlen {
    const level: Bitlen = @intCast(compression_level);
    const log_n: Bitlen = std.math.log2_int(usize, n);
    const fast = log_n -| 4;
    return if (level <= fast) level else fast + (level - fast) / 2;
}

const Built = struct {
    meta: ChunkMeta,
    latents: PerLatentVar(DynLatentCompressor),
    page_infos: []PageInfo,
    /// Per variable and bin, how many latents fell into the bin.
    bin_counts: PerLatentVar([]const Weight),
};

/// Delta encodes the latents and trains every latent variable. Everything in
/// the result is allocated from `a`.
noinline fn build(a: Allocator, gpa: Allocator, split: SplitLatents, delta_encoding: DeltaEncoding, n_per_page: []const usize, bins_log: Bitlen, bin_spec: BinSpec) Allocator.Error!Built {
    if (!split.owns_primary) std.debug.assert(delta_encoding == .no_op);
    var latents: PerLatentVar(DynLatents) = .{ .primary = split.primary, .secondary = split.secondary };
    const page_infos = try deltaEncodePages(a, gpa, delta_encoding, n_per_page, &latents);

    var vars: [LatentVarKey.all.len]?VarBuilt = @splat(null);
    for (LatentVarKey.all, &vars) |key, *slot| {
        const var_latents = latents.get(key) orelse continue;
        // Secondary latents matter less and are trained faster.
        const var_bins_log = if (key == .secondary) @min(bins_log, constants.limited_unoptimized_bins_log) else bins_log;
        slot.* = try buildVar(a, gpa, var_latents.*, page_infos, key, var_bins_log, bin_spec);
    }
    const delta, const primary, const secondary = vars;
    return .{
        .meta = .{
            .mode = split.mode,
            .delta_encoding = delta_encoding,
            .per_latent_var = .{
                .delta = if (delta) |v| v.meta else null,
                .primary = primary.?.meta,
                .secondary = if (secondary) |v| v.meta else null,
            },
        },
        .latents = .{
            .delta = if (delta) |v| v.compressor else null,
            .primary = primary.?.compressor,
            .secondary = if (secondary) |v| v.compressor else null,
        },
        .page_infos = page_infos,
        .bin_counts = .{
            .delta = if (delta) |v| v.counts else null,
            .primary = primary.?.counts,
            .secondary = if (secondary) |v| v.counts else null,
        },
    };
}

const VarBuilt = struct {
    meta: bin_meta.ChunkLatentVarMeta,
    compressor: DynLatentCompressor,
    counts: []const Weight,
};

noinline fn buildVar(a: Allocator, gpa: Allocator, var_latents: DynLatents, page_infos: []const PageInfo, key: LatentVarKey, bins_log: Bitlen, bin_spec: BinSpec) Allocator.Error!VarBuilt {
    switch (var_latents) {
        inline else => |values, tag| {
            const L = tag.Type();
            const trained: train.Trained(L) = if (page_infos.len == 1) blk: {
                const page_var = page_infos[0].vars.get(key).?;
                const stored = values[page_var.start..page_var.end];
                if (stored.len == 0) break :blk try train.trainInfosInto(L, a, gpa, stored, bins_log, bin_spec);
                const extremes = histogram.Extremes(L).both(stored);
                if (bins_log == 0) {
                    const infos = try a.alloc(@import("bin_optimization.zig").BinCompressionInfo(L), 1);
                    infos[0] = .{
                        .weight = 1,
                        .lower = extremes.min,
                        .upper = extremes.max,
                        .offset_bits = bits.bitsToEncodeOffset(L, extremes.max - extremes.min),
                        .symbol = 0,
                    };
                    const counts = try a.alloc(Weight, 1);
                    counts[0] = @intCast(stored.len);
                    break :blk .{ .infos = infos, .ans_size_log = 0, .counts = counts };
                }
                const method = histogram.Method(L).fromExtremes(stored.len, extremes.min, extremes.max);
                if (method == .counting) {
                    // Counting never mutates `stored`.
                    break :blk try train.trainInfosIntoWithMethod(L, a, gpa, stored, bins_log, bin_spec, method);
                }
                const contiguous = try gpa.dupe(L, stored);
                defer gpa.free(contiguous);
                break :blk try train.trainInfosIntoWithMethod(L, a, gpa, contiguous, bins_log, bin_spec, method);
            } else blk: {
                var stored_n: usize = 0;
                var min: L = std.math.maxInt(L);
                var max: L = 0;
                for (page_infos) |page| {
                    const page_var = page.vars.get(key).?;
                    const stored = values[page_var.start..page_var.end];
                    if (stored.len == 0) continue;
                    stored_n += stored.len;
                    const ext = histogram.Extremes(L).both(stored);
                    min = @min(min, ext.min);
                    max = @max(max, ext.max);
                }
                if (stored_n == 0) break :blk .{ .infos = &.{}, .ans_size_log = 0, .counts = &.{} };
                if (bins_log == 0) {
                    const infos = try a.alloc(@import("bin_optimization.zig").BinCompressionInfo(L), 1);
                    infos[0] = .{
                        .weight = 1,
                        .lower = min,
                        .upper = max,
                        .offset_bits = bits.bitsToEncodeOffset(L, max - min),
                        .symbol = 0,
                    };
                    const counts = try a.alloc(Weight, 1);
                    counts[0] = @intCast(stored_n);
                    break :blk .{ .infos = infos, .ans_size_log = 0, .counts = counts };
                }
                const method = histogram.Method(L).fromExtremes(stored_n, min, max);
                if (method == .counting) {
                    const range = method.counting;
                    var table = try histogram.CountTable.initEmpty(gpa, stored_n, range.n_values);
                    defer table.deinit(gpa);
                    for (page_infos) |page| {
                        const page_var = page.vars.get(key).?;
                        table.addSlice(L, values[page_var.start..page_var.end], range.min);
                    }
                    break :blk try train.trainInfosFromCountTable(L, a, gpa, stored_n, bins_log, bin_spec, range, &table);
                }
                // Quicksort reorders its input, so it gets a contiguous copy.
                const contiguous = try gpa.alloc(L, stored_n);
                defer gpa.free(contiguous);
                var filled: usize = 0;
                for (page_infos) |page| {
                    const page_var = page.vars.get(key).?;
                    const stored = values[page_var.start..page_var.end];
                    @memcpy(contiguous[filled..][0..stored.len], stored);
                    filled += stored.len;
                }
                break :blk try train.trainInfosIntoWithMethod(L, a, gpa, contiguous, bins_log, bin_spec, method);
            };
            const bins = try a.alloc(bin_meta.Bin(L), trained.infos.len);
            for (bins, trained.infos) |*bin, info| bin.* = .{ .weight = info.weight, .lower = info.lower, .offset_bits = info.offset_bits };
            const compressor = latent_compressor.LatentCompressor(L).initInto(a, gpa, trained.infos, trained.ans_size_log, bins, values) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // The weights were just quantized to fill the table.
                error.InvalidArgument => unreachable,
            };
            return .{
                .meta = .{ .ans_size_log = trained.ans_size_log, .bins = .init(L, bins) },
                .compressor = @unionInit(DynLatentCompressor, @tagName(tag), compressor),
                .counts = trained.counts,
            };
        },
    }
}

/// Delta encodes every page in place and records where each variable's
/// stored latents lie. With the lookback encoding, `latents.delta` becomes
/// the lookbacks of all pages.
noinline fn deltaEncodePages(a: Allocator, gpa: Allocator, delta_encoding: DeltaEncoding, n_per_page: []const usize, latents: *PerLatentVar(DynLatents)) Allocator.Error![]PageInfo {
    const page_infos = try a.alloc(PageInfo, n_per_page.len);
    if (delta_encoding == .lookback and n_per_page.len == 1) {
        const page_n = n_per_page[0];
        const page_lookbacks = try chooseLookbacksInto(a, gpa, delta_encoding.lookback.config, latents.primary, 0, page_n);
        page_infos[0] = .{ .page_n = page_n, .vars = .{
            .delta = .{ .delta_state = .empty(.u32), .start = 0, .end = page_lookbacks.len },
            .primary = try encodePageVar(a, delta_encoding.forLatentVar(.primary), page_lookbacks, latents.primary, 0, page_n),
            .secondary = if (latents.secondary) |secondary| try encodePageVar(a, delta_encoding.forLatentVar(.secondary), page_lookbacks, secondary, 0, page_n) else null,
        } };
        latents.delta = .init(DeltaLookback, page_lookbacks);
        return page_infos;
    }

    const n = latents.primary.len();
    var all_lookbacks: std.ArrayList(DeltaLookback) = .empty;
    if (delta_encoding == .lookback) try all_lookbacks.ensureTotalCapacity(a, n);
    var lookback_ws: lookback.Workspace = .{};
    defer lookback_ws.deinit(gpa);

    var start: usize = 0;
    for (n_per_page, page_infos) |page_n, *page| {
        const end = start + page_n;
        var page_lookbacks: []const DeltaLookback = &.{};
        defer gpa.free(page_lookbacks);
        var delta_var: ?PageVar = null;
        if (delta_encoding == .lookback) {
            page_lookbacks = try chooseLookbacksWith(gpa, gpa, &lookback_ws, delta_encoding.lookback.config, latents.primary, start, end);
            delta_var = .{ .delta_state = .empty(.u32), .start = all_lookbacks.items.len, .end = all_lookbacks.items.len + page_lookbacks.len };
            all_lookbacks.appendSliceAssumeCapacity(page_lookbacks);
        }
        page.* = .{ .page_n = page_n, .vars = .{
            .delta = delta_var,
            .primary = try encodePageVar(a, delta_encoding.forLatentVar(.primary), page_lookbacks, latents.primary, start, end),
            .secondary = if (latents.secondary) |secondary| try encodePageVar(a, delta_encoding.forLatentVar(.secondary), page_lookbacks, secondary, start, end) else null,
        } };
        start = end;
    }
    if (delta_encoding == .lookback) latents.delta = .init(DeltaLookback, all_lookbacks.items);
    return page_infos;
}

fn chooseLookbacksInto(out_gpa: Allocator, work_gpa: Allocator, config: delta_meta.LookbackConfig, primary: DynLatents, start: usize, end: usize) Allocator.Error![]DeltaLookback {
    switch (primary) {
        inline else => |values, tag| return lookback.chooseLookbacksInto(tag.Type(), out_gpa, work_gpa, config, values[start..end]),
    }
}

fn chooseLookbacksWith(out_gpa: Allocator, work_gpa: Allocator, ws: *lookback.Workspace, config: delta_meta.LookbackConfig, primary: DynLatents, start: usize, end: usize) Allocator.Error![]DeltaLookback {
    switch (primary) {
        inline else => |values, tag| return lookback.chooseLookbacksWith(tag.Type(), out_gpa, work_gpa, ws, config, values[start..end]),
    }
}

/// Delta encodes one variable of one page in place. The first latents of the
/// page become junk and move into the returned delta state instead.
fn encodePageVar(a: Allocator, delta: LatentVarDelta, lookbacks: []const DeltaLookback, var_latents: DynLatents, start: usize, end: usize) Allocator.Error!PageVar {
    switch (var_latents) {
        inline else => |values, tag| {
            const L = tag.Type();
            const page = values[start..end];
            const state = try a.alloc(L, delta.nLatentsPerState());
            switch (delta) {
                .no_op => {},
                .consecutive => consecutive.encodeInPlace(L, page, state),
                .lookback => |config| lookback.encodeInPlace(L, config, lookbacks, page, state),
                .conv1 => |config| {
                    if (@bitSizeOf(L) > 32) unreachable; // rejected by ChunkConfig.validate
                    conv1.encodeInPlace(L, &config, page, state);
                },
                .grid => |config| grid.encodeInPlace(L, config, page),
            }
            return .{ .delta_state = .init(L, state), .start = @min(start + state.len, end), .end = end };
        },
    }
}

/// A chunk must never be larger than its numbers stored raw plus a small
/// constant, `guaranteedChunkSize`. Whether the candidate can be: raw bins
/// are used instead of it then.
noinline fn exceedsGuarantee(a: Allocator, gpa: Allocator, built: *const Built, latent_type: LatentType, n: usize) ChunkCompressor.Error!bool {
    const limit = guaranteedChunkSize(latent_type, n);
    if (worstCaseSize(built) <= limit) return false;
    // Classic latents without delta are the numbers themselves, and their
    // bins are chosen to cost no more than storing them raw. That covers a
    // chunk of one page, as it does in the reference implementation.
    if (built.meta.delta_encoding == .no_op and built.meta.mode == .classic and built.page_infos.len == 1) return false;
    // Otherwise the bound is not met by its estimate, which for a mode or a
    // delta encoding can be well above what the chunk takes, and the chunk
    // is measured: one that fits is kept rather than replaced by raw bins.
    // Every further page brings tANS states and padding of its own, of
    // which the choice of bins knows nothing: with pages of one number a
    // chunk came out at three times its guarantee.
    return measureAndCache(a, gpa, built, limit);
}

/// Measures the exact encoded size of `built` and, if it fits within `limit`,
/// caches the encoded page bytes on `built.page_infos` so `writePage` does
/// not dissect and pack every page a second time.
fn measureAndCache(a: Allocator, gpa: Allocator, built: *const Built, limit: usize) ChunkCompressor.Error!bool {
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    var meta_writer: BitWriter = .init(&discarding.writer);
    try built.meta.write(&meta_writer);
    const meta_bytes = meta_writer.bytes_written;
    if (meta_bytes > limit) return true;

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var stack_ranges: [64][2]usize = undefined;
    const heap_ranges = if (built.page_infos.len > stack_ranges.len) try gpa.alloc([2]usize, built.page_infos.len) else null;
    defer if (heap_ranges) |buf| gpa.free(buf);
    const ranges = heap_ranges orelse stack_ranges[0..built.page_infos.len];

    for (built.page_infos, ranges) |*page, *range| {
        const page_start = out.written().len;
        var writer: BitWriter = .init(&out.writer);
        writePageOf(gpa, &built.latents, page, &writer) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |other| return other,
        };
        const page_end = out.written().len;
        range.* = .{ page_start, page_end };
        if (meta_bytes + page_end > limit) return true;
    }

    const cached = try a.alloc(u8, out.written().len);
    @memcpy(cached, out.written());
    for (built.page_infos, ranges) |*page, range| page.cached_bytes = cached[range[0]..range[1]];
    return false;
}

/// An upper bound of the size of the candidate: every latent at the most
/// bits its bin can take.
fn worstCaseSize(built: *const Built) usize {
    const meta = &built.meta;
    const n_pages = built.page_infos.len;
    // Up to 7 padding bits per page.
    var worst_body_bits: usize = 7 * n_pages;
    for (LatentVarKey.all) |key| {
        const latent_var = meta.per_latent_var.get(key) orelse continue;
        const counts = built.bin_counts.get(key).?.*;
        switch (latent_var.bins) {
            inline else => |bins| {
                for (bins, counts) |bin, count| worst_body_bits += @as(usize, count) * bin.worstCaseBitsPerLatent(latent_var.ans_size_log);
            },
        }
    }
    return meta.maxSize() + n_pages * meta.exactPageMetaSize() + (worst_body_bits + 7) / 8;
}

/// An upper bound of the size in bytes of a wrapped chunk of `n` numbers of
/// a type whose latent is `latent_type`, metadata and all pages included.
/// Saturates for counts far beyond what a chunk can hold.
pub fn guaranteedChunkSize(latent_type: LatentType, n: usize) usize {
    const latent_bits: usize = latent_type.bits();
    const bin_bits: usize = switch (latent_type) {
        inline else => |tag| bin_meta.Bin(tag.Type()).exactBitSize(0),
    };
    const meta_bits = constants.bits_to_encode_mode_variant + DeltaEncoding.max_bit_size +
        constants.bits_to_encode_ans_size_log + constants.bits_to_encode_n_bins + bin_bits;
    return (meta_bits + 7) / 8 +| ((n *| latent_bits) +| 7) / 8;
}

/// The compressor that always meets the size guarantee: classic mode, no
/// delta encoding, and one bin spanning the whole latent range.
noinline fn buildFallback(a: Allocator, gpa: Allocator, split: SplitLatents, n_per_page: []const usize) Allocator.Error!Built {
    const page_infos = try a.alloc(PageInfo, n_per_page.len);
    var start: usize = 0;
    for (n_per_page, page_infos) |page_n, *page| {
        page.* = .{ .page_n = page_n, .vars = .{ .primary = .{ .delta_state = .empty(split.primary.latentType()), .start = start, .end = start + page_n } } };
        start += page_n;
    }
    const counts = try a.alloc(Weight, 1);
    counts[0] = @intCast(split.primary.len());
    switch (split.primary) {
        inline else => |values, tag| {
            const L = tag.Type();
            const infos = try a.alloc(@import("bin_optimization.zig").BinCompressionInfo(L), 1);
            infos[0] = .{ .weight = 1, .lower = 0, .upper = std.math.maxInt(L), .offset_bits = @bitSizeOf(L), .symbol = 0 };
            const bins = try a.alloc(bin_meta.Bin(L), 1);
            bins[0] = .{ .weight = 1, .lower = 0, .offset_bits = @bitSizeOf(L) };
            const compressor = latent_compressor.LatentCompressor(L).initInto(a, gpa, infos, 0, bins, values) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidArgument => unreachable, // one bin of weight 1
            };
            return .{
                .meta = .{ .mode = .classic, .delta_encoding = .no_op, .per_latent_var = .{ .primary = .{ .ans_size_log = 0, .bins = .init(L, bins) } } },
                .latents = .{ .primary = @unionInit(DynLatentCompressor, @tagName(tag), compressor) },
                .page_infos = page_infos,
                .bin_counts = .{ .primary = counts },
            };
        },
    }
}

test "chooseUnoptimizedBinsLog grows with the level but is limited by the data" {
    try std.testing.expectEqual(@as(Bitlen, 8), chooseUnoptimizedBinsLog(8, 1 << 20));
    try std.testing.expectEqual(@as(Bitlen, 12), chooseUnoptimizedBinsLog(12, 1 << 20));
    try std.testing.expectEqual(@as(Bitlen, 0), chooseUnoptimizedBinsLog(0, 1 << 20));
    // 1000 numbers: log2 is 9, so levels up to 5 are taken as they are.
    try std.testing.expectEqual(@as(Bitlen, 5), chooseUnoptimizedBinsLog(5, 1000));
    try std.testing.expectEqual(@as(Bitlen, 6), chooseUnoptimizedBinsLog(8, 1000));
    try std.testing.expectEqual(@as(Bitlen, 8), chooseUnoptimizedBinsLog(12, 1000));
    try std.testing.expectEqual(@as(Bitlen, 4), chooseUnoptimizedBinsLog(8, 1));
}
