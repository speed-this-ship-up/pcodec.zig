//! Decompression of one latent variable: the per-chunk lookup table, the
//! per-page state, and the two hot loops that turn bits into latents.
//!
//! A batch is decoded in two passes. The first walks the four interleaved
//! tANS streams and yields, per latent, the lower bound of its bin and the
//! width and position of its offset. The second reads the offsets, which lie
//! bit-packed after the tANS bits, and adds them to the lower bounds.

const std = @import("std");
const builtin = @import("builtin");
const simd = @import("../simd.zig");
const Allocator = std.mem.Allocator;
const ans = @import("../ans.zig");
const bits = @import("../bits.zig");
const constants = @import("../constants.zig");
const errors = @import("../errors.zig");
const page_meta = @import("../meta/page_meta.zig");
const bin_mod = @import("../meta/bin.zig");
const delta_meta = @import("../meta/delta_encoding.zig");
const consecutive = @import("../delta/consecutive.zig");
const conv1 = @import("../delta/conv1.zig");
const grid = @import("../delta/grid.zig");
const lookback = @import("../delta/lookback.zig");
const aarch64 = @import("../arch/aarch64.zig");
const x86_64 = @import("../arch/x86_64.zig");
const BitReader = @import("../io/bit_reader.zig").BitReader;
const Source = @import("../io/source.zig").Source;
const Bitlen = constants.Bitlen;
const AnsState = constants.AnsState;
const DeltaLookback = constants.DeltaLookback;
const LatentVarDelta = delta_meta.LatentVarDelta;
const full_batch_n = constants.full_batch_n;
const ans_interleaving = constants.ans_interleaving;

/// Working memory of one latent variable for one batch. Aligned to cache
/// lines so the hot loops vectorize predictably. The arrays are written
/// before they are read, every batch, and start undefined: zeroing the 12 KB
/// of a page's three cost a tenth of decoding a small chunk.
pub const Scratch = struct {
    /// Bit position of each latent's offset, relative to the first offset.
    offset_bits_csum: [full_batch_n]u16 align(64) = undefined,
    offset_bits: [full_batch_n]u8 align(64) = undefined,
    /// The latents of the batch, in the variable's own latent type; wide
    /// enough for any of them.
    latents: [full_batch_n]u64 align(64) = undefined,
    /// The value that every one of `latents` holds, as the bits of the
    /// variable's latent type, or null if they may differ. A variable of
    /// one bin without offsets and without a delta decodes to the same
    /// batch every time, and filling it once is half of what such a column
    /// costs to decode. Whatever writes to `latents` must reset this.
    filled_with: ?u64 = null,

    pub fn latentsAs(self: *Scratch, comptime L: type) *[full_batch_n]L {
        return @ptrCast(&self.latents);
    }

    pub fn constLatentsAs(self: *const Scratch, comptime L: type) *const [full_batch_n]L {
        return @ptrCast(&self.latents);
    }
};

/// Whether two pages of different chunks are decoded together, their tANS
/// symbols in one loop. The tANS step waits on a chain of table lookups and
/// bit positions that the format makes one long chain per page; two pages
/// are two chains, which a processor that waits on the chain runs side by
/// side. On the Neoverse cores the tANS step then takes 0.64 instead of 1.16
/// ns per symbol, and a batch with its offsets 13 to 24 % less; on x86-64,
/// whose cores do not wait on the chain as long, it is slower, and stays
/// off. The tests run it on every machine, against the decoding of one
/// chunk after another.
pub const pair_decoding = builtin.cpu.arch.isAARCH64() or builtin.is_test;

/// How the offsets of a variable are fetched, chosen from its widest bin.
/// One 8-byte load at any bit position holds 57 bits: one offset of up to
/// 57 bits, or several narrower ones that follow each other. An offset of up
/// to 25 bits also fits a 4-byte load, which is what the gathers use.
pub const OffsetRead = enum {
    none,
    /// Up to 7 bits: eight offsets per 8-byte load.
    bits7,
    /// Up to 14 bits: four.
    bits14,
    /// Up to 19 bits: three.
    bits19,
    /// Up to 25 bits: two.
    bits25,
    /// Up to 57 bits: one.
    bits57,
    /// Up to 64 bits: two overlapping 8-byte loads for one offset.
    bits64,
    /// As `bits57` and `bits64`, for a variable whose offsets are mostly of
    /// width zero, as when a lookback finds the same number most of the
    /// time: those are skipped, on a branch that the processor predicts.
    sparse57,
    sparse64,

    /// The share of the tANS states, in eighths, that must lie in bins of
    /// width zero for the sparse reads. Below it a mispredicted branch for
    /// every wide offset costs more than reading every offset does.
    pub const sparse_min_eighths = 7;

    /// How to read offsets of the widths of `bins`: the narrowest load that
    /// holds the widest, and a sparse read where wide offsets are rare.
    pub fn chooseFor(comptime L: type, bins: []const bin_mod.Bin(L)) OffsetRead {
        const plain = choose(bin_mod.maxOffsetBits(L, bins));
        if (plain != .bits57 and plain != .bits64) return plain;
        var zero_weight: u64 = 0;
        var total_weight: u64 = 0;
        for (bins) |bin| {
            total_weight += bin.weight;
            if (bin.offset_bits == 0) zero_weight += bin.weight;
        }
        if (zero_weight * 8 < total_weight * sparse_min_eighths) return plain;
        return if (plain == .bits57) .sparse57 else .sparse64;
    }

    pub fn choose(max_offset_bits: Bitlen) OffsetRead {
        return switch (max_offset_bits) {
            0 => .none,
            1...7 => .bits7,
            8...14 => .bits14,
            15...19 => .bits19,
            20...25 => .bits25,
            26...57 => .bits57,
            else => .bits64,
        };
    }

    /// How many consecutive offsets the scalar path takes from one load.
    pub fn groupLen(comptime read: OffsetRead) comptime_int {
        return switch (read) {
            .bits7 => 8,
            .bits14 => 4,
            .bits19 => 3,
            .bits25 => 2,
            .none, .bits57, .bits64, .sparse57, .sparse64 => 1,
        };
    }
};

/// Everything about a latent variable that is fixed for a chunk.
pub fn ChunkLatent(comptime L: type) type {
    return struct {
        /// One entry per tANS state; empty when `n_bins <= 1`.
        nodes: []ans.Node(L),
        /// Lower bound and offset width of bin 0 (or 0 when `n_bins == 0`),
        /// kept inline so single-bin variables allocate no tANS table.
        first_lower: L,
        first_offset_bits: Bitlen,
        n_bins: usize,
        ans_size_log: Bitlen,
        delta: LatentVarDelta,
        offset_read: OffsetRead,
        /// The most bytes a batch of the variable takes, the tANS bits and
        /// offsets of every latent at their widest, with the padding the
        /// loads overshoot by: a reader of this many bytes never reads past
        /// its view, whatever the bits say. Mostly far less than the bound
        /// of any variable (`constants.max_batch_latent_var_size`), so
        /// that near the end of the input fewer batches are copied into
        /// the padded window of the source.
        batch_bytes: usize,
        max_bits_per_latent: usize,

        const Self = @This();

        pub const InitError = Allocator.Error || error{Corruption};

        pub fn init(gpa: Allocator, ans_size_log: Bitlen, bins: []const bin_mod.Bin(L), delta: LatentVarDelta) InitError!Self {
            var nodes: []ans.Node(L) = &.{};
            const first_lower: L = if (bins.len > 0) bins[0].lower else 0;
            const first_offset_bits: Bitlen = if (bins.len > 0) bins[0].offset_bits else 0;
            if (bins.len <= 1) {
                const table_size: u64 = @as(u64, 1) << @intCast(ans_size_log);
                const total: u64 = if (bins.len == 0) 1 else bins[0].weight;
                if (total != table_size) return error.Corruption;
            } else {
                nodes = ans.buildDecoderFromBins(L, gpa, ans_size_log, bins) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.WeightsMismatch => return error.Corruption,
                };
            }
            var widest: usize = 0;
            for (bins) |bin| widest = @max(widest, bin.offset_bits);
            const ans_bits: usize = if (bins.len > 1) ans_size_log else 0;
            const max_bits_per_latent = ans_bits + widest;
            return .{
                .batch_bytes = if (max_bits_per_latent == 0) 0 else (full_batch_n * max_bits_per_latent + 7) / 8 + constants.overshoot_padding,
                .max_bits_per_latent = max_bits_per_latent,
                .nodes = nodes,
                .first_lower = first_lower,
                .first_offset_bits = first_offset_bits,
                .n_bins = bins.len,
                .ans_size_log = ans_size_log,
                .delta = delta,
                .offset_read = .chooseFor(L, bins),
            };
        }

        pub fn batchBytesFor(self: *const Self, pre_delta_n: usize) usize {
            if (pre_delta_n == 0 or self.max_bits_per_latent == 0) return 0;
            if (pre_delta_n >= full_batch_n) return self.batch_bytes;
            return @min(self.batch_bytes, (pre_delta_n * self.max_bits_per_latent + 7) / 8 + 1 + constants.overshoot_padding);
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            if (self.nodes.len > 0) gpa.free(self.nodes);
            self.nodes = &.{};
        }

        /// Readies the scratch of a page for this variable.
        pub fn primeScratch(self: *const Self, scratch: *Scratch) void {
            _ = self;
            // The scratch may have served a variable of another type.
            scratch.filled_with = null;
        }
    };
}

/// The state of one latent variable within a page.
pub fn PageLatent(comptime L: type) type {
    return struct {
        ans_state_idxs: [ans_interleaving]AnsState,
        delta: Delta,
        allow_gather64: bool = true,

        const Self = @This();

        const Delta = union(enum) {
            none,
            consecutive: struct { moments: [constants.max_consecutive_delta_order]L, order: usize },
            conv1: struct { state: [constants.max_conv1_delta_order]L, config: delta_meta.Conv1Config },
            lookback: lookback.Decoder(L),
            grid: grid.Decoder(L),
        };

        pub const InitError = errors.ReadError || Allocator.Error;

        /// Reads this variable's share of the page metadata. `decodable_n`
        /// is how many numbers of the page will be decoded at most. The
        /// delta decoders keep history for no more than that, which keeps
        /// their memory within what the caller asked to receive, whatever
        /// the page claims to hold.
        pub fn init(gpa: Allocator, src: *Source, chunk: *const ChunkLatent(L), decodable_n: usize) InitError!Self {
            var delta: Delta = switch (chunk.delta) {
                .no_op => .none,
                .consecutive => |order| .{ .consecutive = .{ .moments = @splat(0), .order = order } },
                .conv1 => |config| .{ .conv1 = .{ .state = @splat(0), .config = config } },
                .lookback => |config| .{ .lookback = try lookback.Decoder(L).init(gpa, config, decodable_n) },
                .grid => |config| .{ .grid = try grid.Decoder(L).init(gpa, config, decodable_n) },
            };
            errdefer deinitDelta(&delta, gpa);
            switch (delta) {
                .none, .grid => {},
                .consecutive => |*c| try page_meta.readDeltaState(L, src, c.moments[0..c.order]),
                .conv1 => |*c| try page_meta.readDeltaState(L, src, c.state[0..c.config.order]),
                .lookback => |*decoder| try page_meta.readDeltaState(L, src, decoder.stateSlice()),
            }
            return .{
                .ans_state_idxs = try page_meta.readAnsStates(src, chunk.ans_size_log),
                .delta = delta,
                .allow_gather64 = x86_64.useGather64OnCurrentCore(),
            };
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            deinitDelta(&self.delta, gpa);
        }

        fn deinitDelta(delta: *Delta, gpa: Allocator) void {
            switch (delta.*) {
                .lookback => |*decoder| decoder.deinit(gpa),
                .grid => |*decoder| decoder.deinit(gpa),
                .none, .consecutive, .conv1 => {},
            }
            delta.* = .none;
        }

        /// Decodes `batch_n` constant/zero latents when no bits are read (`batch_bytes == 0`).
        pub noinline fn fillConstantPreDelta(self: *Self, chunk: *const ChunkLatent(L), batch_n: usize, scratch: *Scratch) void {
            _ = self;
            const latents = scratch.latentsAs(L);
            const first_lower = chunk.first_lower;
            if (batch_n == 0) {
                scratch.filled_with = null;
                @memset(latents, 0);
                return;
            }
            if (scratch.filled_with != first_lower) {
                @memset(latents, first_lower);
                scratch.filled_with = first_lower;
            }
        }

        /// Decodes `batch_n` latents, not yet delta decoded, into
        /// `scratch.latents`, and always leaves all `full_batch_n` entries
        /// initialized. `reader` must be readable for `chunk.batch_bytes`
        /// bytes.
        pub noinline fn readBatchPreDelta(self: *Self, chunk: *const ChunkLatent(L), reader: *BitReader, batch_n: usize, scratch: *Scratch) void {
            std.debug.assert(batch_n <= full_batch_n);
            const latents = scratch.latentsAs(L);
            const first_lower = chunk.first_lower;
            if (chunk.n_bins <= 1 and chunk.offset_read == .none and batch_n > 0) {
                // The whole batch is the lower bound of the one bin.
                if (scratch.filled_with != first_lower) {
                    @memset(latents, first_lower);
                    scratch.filled_with = first_lower;
                }
                return;
            }
            scratch.filled_with = null;
            if (batch_n == 0) {
                @branchHint(.cold);
                @memset(latents, 0);
                return;
            }
            if (chunk.n_bins <= 1) {
                // A single bin: offsets of one width, one after another.
                @branchHint(.unlikely);
                readOffsetsFixedDyn(L, chunk.offset_read, reader, latents[0..batch_n], first_lower, chunk.first_offset_bits);
                if (batch_n < full_batch_n) @memset(latents[batch_n..], first_lower);
                return;
            }
            if (batch_n == full_batch_n) {
                if (chunk.offset_read == .none) {
                    decodeAnsFullNoOffsets(L, chunk.nodes, &self.ans_state_idxs, reader, scratch);
                } else {
                    decodeAnsFull(L, chunk.nodes, &self.ans_state_idxs, reader, scratch);
                }
            } else {
                @branchHint(.cold);
                if (chunk.offset_read == .none) {
                    decodeAnsPartial(L, false, chunk.nodes, &self.ans_state_idxs, reader, batch_n, scratch);
                } else {
                    decodeAnsPartial(L, true, chunk.nodes, &self.ans_state_idxs, reader, batch_n, scratch);
                }
                @memset(latents[batch_n..], first_lower);
            }
            switch (chunk.offset_read) {
                .none => {},
                inline else => |read| readOffsetsWithGather(L, read, reader, scratch, batch_n, self.allow_gather64),
            }
        }

        /// Whether a variable gains from pairing: one with a tANS stream,
        /// and offsets that are narrow or mostly of width zero. Dense wide
        /// offsets take as long to read again from the table as the pairing
        /// saves, and longer.
        pub fn pairs(chunk: *const ChunkLatent(L)) bool {
            return chunk.n_bins > 1 and chunk.offset_read != .bits57 and chunk.offset_read != .bits64;
        }

        /// `readBatchPreDelta` of a full batch of two pages, `a` and `b`, of
        /// two chunks: of the same result, with the tANS symbols of both in
        /// one loop where both have them.
        pub fn readBatchPreDeltaPair(
            a: *Self,
            chunk_a: *const ChunkLatent(L),
            reader_a: *BitReader,
            scratch_a: *Scratch,
            b: *Self,
            chunk_b: *const ChunkLatent(L),
            reader_b: *BitReader,
            scratch_b: *Scratch,
            states: *[2][full_batch_n]u16,
        ) void {
            if (!pairs(chunk_a) or !pairs(chunk_b)) {
                a.readBatchPreDelta(chunk_a, reader_a, full_batch_n, scratch_a);
                b.readBatchPreDelta(chunk_b, reader_b, full_batch_n, scratch_b);
                return;
            }
            scratch_a.filled_with = null;
            scratch_b.filled_with = null;
            decodeAnsStates2(chunk_a.nodes, chunk_a.batch_bytes, &a.ans_state_idxs, reader_a, &states[0], chunk_b.nodes, chunk_b.batch_bytes, &b.ans_state_idxs, reader_b, &states[1]);
            inline for (.{ .{ chunk_a, reader_a, scratch_a, &states[0] }, .{ chunk_b, reader_b, scratch_b, &states[1] } }) |one| {
                switch (one[0].offset_read) {
                    // A copy of its own for each page: the hardware
                    // prefetcher follows the reads of one instruction,
                    // which would jump from one page to the other.
                    inline else => |read| @call(.always_inline, expandOffsets, .{ L, read, one[0].nodes, one[3], one[1], one[2].latentsAs(L) }),
                }
            }
        }

        /// Whether `decodeDelta` changes the latents it is given.
        pub fn writesLatents(self: *const Self) bool {
            return self.delta != .none;
        }

        /// Delta decodes `latents` in place. `lookbacks` are the latents the
        /// delta latent variable decoded for this batch, if it exists.
        /// A caller that passes the latents of a `Scratch` resets its
        /// `filled_with` unless `writesLatents` says there is no need.
        pub noinline fn decodeDelta(self: *Self, lookbacks: []const DeltaLookback, latents: []L) error{Corruption}!void {
            switch (self.delta) {
                .none => {},
                .consecutive => |*c| consecutive.decodeInPlace(L, c.moments[0..c.order], latents),
                .conv1 => |*c| {
                    if (@bitSizeOf(L) > 32) unreachable; // rejected by ChunkMeta.validate
                    conv1.decodeInPlace(L, &c.config, c.state[0..c.config.order], latents);
                },
                .lookback => |*decoder| if (decoder.decodeInPlace(lookbacks, latents)) {
                    @branchHint(.cold);
                    return error.Corruption;
                },
                .grid => |*decoder| decoder.decodeInPlace(latents),
            }
        }
    };
}

/// Decodes a full batch of tANS symbols. Each step loads one 64-bit word
/// and lets all four streams take their bits from it, which is why
/// `ans_interleaving * max_ans_bits` must not exceed 57.
pub fn decodeAnsFull(comptime L: type, nodes: []const ans.Node(L), state_idxs: *[ans_interleaving]AnsState, reader: *BitReader, scratch: *Scratch) void {
    decodeAnsFullImpl(L, true, nodes, state_idxs, reader, scratch);
}

fn decodeAnsFullNoOffsets(comptime L: type, nodes: []const ans.Node(L), state_idxs: *[ans_interleaving]AnsState, reader: *BitReader, scratch: *Scratch) void {
    decodeAnsFullImpl(L, false, nodes, state_idxs, reader, scratch);
}

inline fn ansBits(word_shifted: u64, bits_to_read: u32) u32 {
    return bits.lowestBitsFast(u32, @truncate(word_shifted), bits_to_read);
}

inline fn decodeAnsFullImpl(
    comptime L: type,
    comptime track_offsets: bool,
    nodes: []const ans.Node(L),
    state_idxs: *[ans_interleaving]AnsState,
    reader: *BitReader,
    scratch: *Scratch,
) void {
    if (comptime x86_64.has_bmi2 and builtin.cpu.arch.endian() == .little) {
        reader.bit_idx = x86_64.decodeAnsFullAsm(
            L,
            track_offsets,
            reader.src.ptr,
            nodes.ptr,
            @ptrCast(scratch),
            state_idxs,
            reader.bit_idx,
            @offsetOf(Scratch, "offset_bits_csum"),
            @offsetOf(Scratch, "offset_bits"),
            @offsetOf(Scratch, "latents"),
        );
        return;
    }
    if (comptime builtin.cpu.arch == .aarch64 and aarch64.assembles and builtin.cpu.arch.endian() == .little) {
        reader.bit_idx = aarch64.decodeAnsFullAsm(
            L,
            track_offsets,
            reader.src.ptr,
            nodes.ptr,
            @ptrCast(scratch),
            state_idxs,
            reader.bit_idx,
            @offsetOf(Scratch, "offset_bits_csum"),
            @offsetOf(Scratch, "offset_bits"),
            @offsetOf(Scratch, "latents"),
        );
        return;
    }
    const src = reader.src;
    const latents = scratch.latentsAs(L);
    var bit_idx = reader.bit_idx;
    var offset_bit_idx: u32 = 0;
    var states = state_idxs.*;
    var base_i: usize = 0;
    while (base_i < full_batch_n) : (base_i += ans_interleaving) {
        const byte_idx = bit_idx >> 3;
        var shift: u32 = @intCast(bit_idx & 7);
        const word = bits.loadU64(src, byte_idx);
        var ob: [ans_interleaving]u8 = undefined;
        var oc: [ans_interleaving]u16 = undefined;
        var lv: [ans_interleaving]L = undefined;
        inline for (0..ans_interleaving) |j| {
            const node = nodes[states[j]];
            const bits_to_read: u32 = node.bits_to_read;
            const ans_val = ansBits(word >> @intCast(shift), bits_to_read);
            if (track_offsets) {
                oc[j] = @intCast(offset_bit_idx);
                ob[j] = node.offset_bits;
                offset_bit_idx += node.offset_bits;
            }
            lv[j] = node.lower;
            shift += bits_to_read;
            states[j] = node.next_state_idx_base + ans_val;
        }
        if (track_offsets) {
            scratch.offset_bits_csum[base_i..][0..ans_interleaving].* = oc;
            scratch.offset_bits[base_i..][0..ans_interleaving].* = ob;
        }
        latents[base_i..][0..ans_interleaving].* = lv;
        bit_idx = byte_idx * 8 + shift;
    }
    reader.bit_idx = bit_idx;
    state_idxs.* = states;
}

/// How far ahead of the tANS bits of two pages `decodeAnsStates2` fetches
/// their bytes, and how many cache lines of each: the hardware prefetcher
/// keeps up with one stream of bits, not with two read in turns.
const input_prefetch_ahead = 512;
const input_prefetch_lines = 16;

/// The tANS symbols of full batches of two pages at once, `_a` and `_b`, two
/// independent chains in one loop: only the state each symbol was decoded
/// from is stored, the rest comes from the table in `expandOffsets`, for a
/// loop that does little but follow its chains.
fn decodeAnsStates2(
    nodes_a: anytype,
    batch_bytes_a: usize,
    states_a: *[ans_interleaving]AnsState,
    reader_a: *BitReader,
    out_a: *[full_batch_n]u16,
    nodes_b: anytype,
    batch_bytes_b: usize,
    states_b: *[ans_interleaving]AnsState,
    reader_b: *BitReader,
    out_b: *[full_batch_n]u16,
) void {
    const src_a = reader_a.src;
    const src_b = reader_b.src;
    var bit_a = reader_a.bit_idx;
    var bit_b = reader_b.bit_idx;
    var sa = states_a.*;
    var sb = states_b.*;
    // A prefetch never faults: past the end of the bytes it does nothing.
    // Cap prefetch count to the batch's actual byte budget so narrow streams
    // do not issue redundant `prfm` uops over the same lines every batch.
    inline for (.{
        .{ @intFromPtr(src_a.ptr) + (bit_a >> 3), src_a.len -| (bit_a >> 3), batch_bytes_a },
        .{ @intFromPtr(src_b.ptr) + (bit_b >> 3), src_b.len -| (bit_b >> 3), batch_bytes_b },
    }) |triple| {
        const at, const remaining, const bbytes = triple;
        const lines: usize = @min(@as(usize, input_prefetch_lines), (bbytes + 63) / 64);
        const limit = @min(remaining, input_prefetch_ahead + 64 * lines);
        var off: usize = input_prefetch_ahead;
        while (off < limit) : (off += 64) {
            const line: [*]const u8 = @ptrFromInt(at + off);
            @prefetch(line, .{ .rw = .read, .locality = 3, .cache = .data });
        }
    }
    var base_i: usize = 0;
    while (base_i < full_batch_n) : (base_i += ans_interleaving) {
        const byte_a = bit_a >> 3;
        const byte_b = bit_b >> 3;
        var shift_a: u32 = @intCast(bit_a & 7);
        var shift_b: u32 = @intCast(bit_b & 7);
        const word_a = bits.loadU64(src_a, byte_a);
        const word_b = bits.loadU64(src_b, byte_b);
        inline for (0..ans_interleaving) |j| {
            const node_a = nodes_a[sa[j]];
            const node_b = nodes_b[sb[j]];
            const bits_a: u32 = node_a.bits_to_read;
            const bits_b: u32 = node_b.bits_to_read;
            const value_a = ansBits(word_a >> @intCast(shift_a), bits_a);
            const value_b = ansBits(word_b >> @intCast(shift_b), bits_b);
            out_a[base_i + j] = @intCast(sa[j]);
            out_b[base_i + j] = @intCast(sb[j]);
            shift_a += bits_a;
            shift_b += bits_b;
            sa[j] = node_a.next_state_idx_base + value_a;
            sb[j] = node_b.next_state_idx_base + value_b;
        }
        bit_a = byte_a * 8 + shift_a;
        bit_b = byte_b * 8 + shift_b;
    }
    reader_a.bit_idx = bit_a;
    reader_b.bit_idx = bit_b;
    states_a.* = sa;
    states_b.* = sb;
}

/// After `decodeAnsStates2`: the lower bound of each symbol's bin and its
/// offset, read from where the tANS bits of the batch end, as
/// `readOffsets` reads them.
fn expandOffsets(comptime L: type, comptime read: OffsetRead, nodes: []const ans.Node(L), states: *const [full_batch_n]u16, reader: *BitReader, latents: *[full_batch_n]L) void {
    if (read == .none) {
        var i: usize = 0;
        while (i + 4 <= full_batch_n) : (i += 4) {
            latents[i + 0] = nodes[states[i + 0]].lower;
            latents[i + 1] = nodes[states[i + 1]].lower;
            latents[i + 2] = nodes[states[i + 2]].lower;
            latents[i + 3] = nodes[states[i + 3]].lower;
        }
        return;
    }
    const src = reader.src;
    var bit: usize = reader.bit_idx;
    const group = comptime read.groupLen();
    var i: usize = 0;
    while (i + group <= full_batch_n) : (i += group) {
        switch (read) {
            .none => unreachable,
            .bits7, .bits14, .bits19, .bits25 => {
                const word = bits.loadU64(src, bit >> 3) >> @intCast(bit & 7);
                var grp_nodes: [group]ans.Node(L) = undefined;
                var shifts: [group]u6 = undefined;
                var total: u32 = 0;
                inline for (0..group) |j| {
                    grp_nodes[j] = nodes[states[i + j]];
                    shifts[j] = @intCast(total);
                    total += grp_nodes[j].offset_bits;
                }
                bit += total;
                inline for (0..group) |j| {
                    const node = grp_nodes[j];
                    latents[i + j] = node.lower +% @as(L, @truncate(bits.lowestBitsFast(u64, word >> shifts[j], node.offset_bits)));
                }
            },
            .bits57, .sparse57, .bits64, .sparse64 => {
                const node = nodes[states[i]];
                const width = node.offset_bits;
                latents[i] = node.lower;
                if (read == .sparse57 or read == .sparse64) {
                    if (width == 0) continue;
                }
                const shift: u6 = @intCast(bit & 7);
                const offset: u64 = if (read == .bits57 or read == .sparse57)
                    bits.lowestBitsFast(u64, bits.loadU64(src, bit >> 3) >> shift, width)
                else
                    bits.lowestBits(u64, (bits.loadU64(src, bit >> 3) >> shift) | (bits.loadU64(src, (bit >> 3) + 7) << @intCast(@as(u7, 56) - shift)), width);
                latents[i] +%= @truncate(offset);
                bit += width;
            },
        }
    }
    while (i < full_batch_n) : (i += 1) {
        const node = nodes[states[i]];
        const width = node.offset_bits;
        const word = bits.loadU64(src, bit >> 3) >> @intCast(bit & 7);
        latents[i] = node.lower +% @as(L, @truncate(bits.lowestBitsFast(u64, word, width)));
        bit += width;
    }
    reader.bit_idx = bit;
}

/// Decodes the `batch_n` tANS symbols of a final, partial batch.
pub fn decodeAns(comptime L: type, nodes: []const ans.Node(L), state_idxs: *[ans_interleaving]AnsState, reader: *BitReader, batch_n: usize, scratch: *Scratch) void {
    decodeAnsImpl(L, true, nodes, state_idxs, reader, batch_n, scratch);
}

noinline fn decodeAnsPartial(comptime L: type, track_offsets: bool, nodes: []const ans.Node(L), state_idxs: *[ans_interleaving]AnsState, reader: *BitReader, batch_n: usize, scratch: *Scratch) void {
    @branchHint(.cold);
    if (track_offsets) {
        decodeAnsImpl(L, true, nodes, state_idxs, reader, batch_n, scratch);
    } else {
        decodeAnsImpl(L, false, nodes, state_idxs, reader, batch_n, scratch);
    }
}

inline fn decodeAnsImpl(comptime L: type, comptime track_offsets: bool, nodes: []const ans.Node(L), state_idxs: *[ans_interleaving]AnsState, reader: *BitReader, batch_n: usize, scratch: *Scratch) void {
    const src = reader.src;
    const latents = scratch.latentsAs(L);
    var bit_idx = reader.bit_idx;
    var offset_bit_idx: u32 = 0;
    for (0..batch_n) |i| {
        const state = &state_idxs[i % ans_interleaving];
        const node = nodes[state.*];
        const bits_to_read: u32 = node.bits_to_read;
        const word = bits.loadU64(src, bit_idx >> 3) >> @intCast(bit_idx & 7);
        const ans_val = ansBits(word, bits_to_read);
        if (track_offsets) {
            scratch.offset_bits_csum[i] = @intCast(offset_bit_idx);
            scratch.offset_bits[i] = node.offset_bits;
            offset_bit_idx += node.offset_bits;
        }
        latents[i] = node.lower;
        bit_idx += bits_to_read;
        state.* = node.next_state_idx_base + ans_val;
    }
    reader.bit_idx = bit_idx;
}

/// Reads the `n >= 1` offsets of a batch and adds them to the lower bounds
/// in `scratch.latents`. The offsets are independent of each other, so on
/// AVX2/AVX-512 targets with fast gathers several are fetched at once with a
/// gather; on non-gather AVX2 targets (and hybrid Intel E-cores) narrow
/// offsets unpack via 16-byte `vpshufb` shuffles; on AArch64 the grouped
/// scalar 64-bit load path is fastest.
pub fn readOffsets(comptime L: type, comptime read: OffsetRead, reader: *BitReader, scratch: *Scratch, n: usize) void {
    readOffsetsWithGather(L, read, reader, scratch, n, x86_64.useGather());
}

fn readOffsetsWithGather(comptime L: type, comptime read: OffsetRead, reader: *BitReader, scratch: *Scratch, n: usize, allow_gather: bool) void {
    const base_bit_idx: u32 = @intCast(reader.bit_idx);
    const sparse = read == .sparse57 or read == .sparse64;
    const narrow = comptime (read == .bits7 or read == .bits14 or read == .bits19 or read == .bits25);
    const done: usize = if (x86_64.can_gather and !sparse and read != .bits64 and allow_gather)
        readOffsetsGather(L, read, reader.src, base_bit_idx, scratch, n)
    else if (comptime narrow and builtin.cpu.arch.endian() == .little and x86_64.has_avx2)
        readOffsetsSimdNarrow(L, read, reader.src, base_bit_idx, scratch, n)
    else
        0;
    if (done < n) readOffsetsScalar(L, read, reader.src, base_bit_idx, scratch, done, n);
    reader.bit_idx = @as(usize, base_bit_idx) + scratch.offset_bits_csum[n - 1] + scratch.offset_bits[n - 1];
}

noinline fn readOffsetsFixedDyn(comptime L: type, read_kind: OffsetRead, reader: *BitReader, latents: []L, lower: L, width: Bitlen) void {
    switch (read_kind) {
        .none => unreachable,
        inline else => |read| readOffsetsFixed(L, read, reader, latents, lower, width),
    }
}

/// The offsets of a variable with a single bin, all `width` bits wide and
/// one after another, each added to `lower`: the latents of the batch, as
/// `readOffsets` gives them.
fn readOffsetsFixed(comptime L: type, comptime read: OffsetRead, reader: *BitReader, latents: []L, lower: L, width: Bitlen) void {
    const src = reader.src;
    var bit_idx: usize = reader.bit_idx;
    const n = latents.len;
    var i: usize = 0;
    switch (read) {
        .none => unreachable,
        .bits7, .bits14, .bits19, .bits25 => {
            const group = comptime read.groupLen();
            const mask: u64 = (@as(u64, 1) << @intCast(width)) - 1;
            const w: u6 = @intCast(width);
            while (i + group <= n) : (i += group) {
                const word = bits.loadU64(src, bit_idx >> 3) >> @intCast(bit_idx & 7);
                inline for (0..group) |j| {
                    latents[i + j] = lower +% @as(L, @truncate((word >> @intCast(@as(u6, @intCast(j)) * w)) & mask));
                }
                bit_idx += group * @as(usize, width);
            }
            for (latents[i..]) |*latent| {
                latent.* = lower +% @as(L, @truncate((bits.loadU32(src, bit_idx >> 3) >> @intCast(bit_idx & 7)) & @as(u32, @truncate(mask))));
                bit_idx += width;
            }
        },
        .bits57, .sparse57 => for (latents) |*latent| {
            latent.* = lower +% @as(L, @truncate(bits.lowestBitsFast(u64, bits.loadU64(src, bit_idx >> 3) >> @intCast(bit_idx & 7), width)));
            bit_idx += width;
        },
        .bits64, .sparse64 => {
            if (@bitSizeOf(L) == 64 and width == 64) {
                const shift: u6 = @intCast(bit_idx & 7);
                var byte_idx = bit_idx >> 3;
                if (shift == 0) {
                    if (comptime builtin.cpu.arch.endian() == .little) {
                        if (lower == 0) {
                            @memcpy(std.mem.sliceAsBytes(latents), src[byte_idx..][0 .. n * 8]);
                            reader.bit_idx = bit_idx + n * 64;
                            return;
                        }
                        if (comptime simd.lanes(u64)) |lanes| {
                            const V = @Vector(lanes, u64);
                            const lower_v: V = @splat(lower);
                            while (i + lanes <= n) : (i += lanes) {
                                const vals = @as(*align(1) const V, @ptrCast(src[byte_idx..][0 .. lanes * 8])).*;
                                latents[i..][0..lanes].* = lower_v +% vals;
                                byte_idx += lanes * 8;
                            }
                        }
                    }
                    for (latents[i..]) |*latent| {
                        latent.* = lower +% bits.loadU64(src, byte_idx);
                        byte_idx += 8;
                    }
                } else {
                    const inv_shift: u6 = @intCast(@as(u7, 64) - shift);
                    if (comptime simd.lanes(u64)) |lanes| if (comptime builtin.cpu.arch.endian() == .little) {
                        const V = @Vector(lanes, u64);
                        const lower_v: V = @splat(lower);
                        while (i + lanes <= n) : (i += lanes) {
                            const first = @as(*align(1) const V, @ptrCast(src[byte_idx..][0 .. lanes * 8])).*;
                            const second = @as(*align(1) const V, @ptrCast(src[byte_idx + 8 ..][0 .. lanes * 8])).*;
                            latents[i..][0..lanes].* = lower_v +% ((first >> @splat(shift)) | (second << @splat(inv_shift)));
                            byte_idx += lanes * 8;
                        }
                    };
                    if (i < n) {
                        var prev = bits.loadU64(src, byte_idx);
                        byte_idx += 8;
                        for (latents[i..]) |*latent| {
                            const next = bits.loadU64(src, byte_idx);
                            latent.* = lower +% ((prev >> shift) | (next << inv_shift));
                            prev = next;
                            byte_idx += 8;
                        }
                    }
                }
                bit_idx += n * 64;
            } else for (latents) |*latent| {
                const byte_idx = bit_idx >> 3;
                const shift: u6 = @intCast(bit_idx & 7);
                const first = bits.loadU64(src, byte_idx) >> shift;
                const second = bits.loadU64(src, byte_idx + 7) << @intCast(@as(u7, 56) - shift);
                latent.* = lower +% @as(L, @truncate(bits.lowestBitsFast(u64, first | second, width)));
                bit_idx += width;
            }
        },
    }
    reader.bit_idx = bit_idx;
}

fn readOffsetsScalar(comptime L: type, comptime read: OffsetRead, src: []const u8, base_bit_idx: u32, scratch: *Scratch, start: usize, n: usize) void {
    const latents = scratch.latentsAs(L);
    var i = start;
    if (comptime (read == .bits57 or read == .bits64) and (L == u64 or (L == u32 and read == .bits57)) and builtin.cpu.arch.endian() == .little) {
        if (comptime x86_64.has_bmi2) {
            i = x86_64.readOffsetsWide4Asm(
                L,
                read == .bits64,
                src.ptr,
                @ptrCast(scratch),
                base_bit_idx,
                i,
                n,
                @offsetOf(Scratch, "offset_bits_csum"),
                @offsetOf(Scratch, "offset_bits"),
                @offsetOf(Scratch, "latents"),
            );
        } else if (comptime builtin.cpu.arch == .aarch64 and aarch64.assembles) {
            i = aarch64.readOffsetsWide4Asm(
                L,
                read == .bits64,
                src.ptr,
                @ptrCast(scratch),
                base_bit_idx,
                i,
                n,
                @offsetOf(Scratch, "offset_bits_csum"),
                @offsetOf(Scratch, "offset_bits"),
                @offsetOf(Scratch, "latents"),
            );
        }
    } else if (comptime builtin.cpu.arch == .aarch64 and aarch64.assembles and builtin.cpu.arch.endian() == .little and (read == .bits14 or read == .bits7)) {
        if (read == .bits14) {
            i = aarch64.readOffsetsGroup4Asm(
                L,
                src.ptr,
                @ptrCast(scratch),
                base_bit_idx,
                i,
                n,
                @offsetOf(Scratch, "offset_bits_csum"),
                @offsetOf(Scratch, "offset_bits"),
                @offsetOf(Scratch, "latents"),
            );
        }
    }
    // Narrow offsets follow each other closely enough for one load to hold
    // several: a load and its address then serve a whole group.
    const group = comptime read.groupLen();
    if (group > 1) {
        while (i + group <= n) : (i += group) {
            const first_csum = scratch.offset_bits_csum[i];
            const bit_idx = base_bit_idx + first_csum;
            const raw_word = bits.loadU64(src, bit_idx >> 3);
            const first_shift = bit_idx & 7;
            inline for (0..group) |j| {
                const rel_shift = first_shift + (scratch.offset_bits_csum[i + j] - first_csum);
                const width = scratch.offset_bits[i + j];
                latents[i + j] +%= @truncate(bits.lowestBitsFast(u64, raw_word >> @intCast(rel_shift), width));
            }
        }
    }
    for (latents[i..n], scratch.offset_bits_csum[i..n], scratch.offset_bits[i..n]) |*latent_ptr, csum, width| {
        if (read == .sparse57 or read == .sparse64) {
            if (width == 0) continue;
        }
        const bit_idx = base_bit_idx + csum;
        const byte_idx = bit_idx >> 3;
        const shift = bit_idx & 7;
        const offset: L = switch (read) {
            .none => unreachable,
            .bits7, .bits14, .bits19, .bits25 => @truncate(bits.lowestBitsFast(u32, bits.loadU32(src, byte_idx) >> @intCast(shift), width)),
            .bits57, .sparse57 => @truncate(bits.lowestBitsFast(u64, bits.loadU64(src, byte_idx) >> @intCast(shift), width)),
            .bits64, .sparse64 => blk: {
                const first = bits.loadU64(src, byte_idx) >> @intCast(shift);
                const second = bits.loadU64(src, byte_idx + 7) << @intCast(56 - shift);
                break :blk @truncate(bits.lowestBits(u64, first | second, width));
            },
        };
        latent_ptr.* +%= offset;
    }
}

inline fn shuffle16(table: @Vector(16, u8), idx: @Vector(16, u8)) @Vector(16, u8) {
    if (comptime x86_64.has_avx2) return x86_64.shuffleBytes16(table, idx);
    unreachable;
}

/// Gather-free SIMD unpacking for narrow offsets (bits7/bits14/bits19/bits25):
/// loads one 16-byte window, shuffles bytes into lanes via NEON `tbl` or
/// x86-64 `vpshufb`, then applies vector right-shift and bit-mask.
fn readOffsetsSimdNarrow(comptime L: type, comptime read: OffsetRead, src: []const u8, base_bit_idx: u32, scratch: *Scratch, n: usize) usize {
    const latents = scratch.latentsAs(L);
    var i: usize = 0;
    if (comptime read == .bits7) {
        // 8 offsets of <= 7 bits + up to 7 leading bits = at most 63 bits (< 16 bytes).
        // Each offset spans at most 2 bytes (`b` and `b + 1`, with `b <= 7`).
        while (i + 8 <= n) : (i += 8) {
            const first_csum = scratch.offset_bits_csum[i];
            const first_bit = base_bit_idx + first_csum;
            const first_byte = first_bit >> 3;
            if (first_byte + 16 > src.len) break;
            const first_shift: u16 = @intCast(first_bit & 7);
            const raw16: @Vector(16, u8) = src[first_byte..][0..16].*;
            const csums: @Vector(8, u16) = scratch.offset_bits_csum[i..][0..8].*;
            const rel_bits = (csums -% @as(@Vector(8, u16), @splat(first_csum))) +% @as(@Vector(8, u16), @splat(first_shift));
            const rel_bytes: [8]u8 = @as(@Vector(8, u8), @truncate(rel_bits >> @splat(3)));
            const shifts: @Vector(8, u4) = @truncate(rel_bits & @as(@Vector(8, u16), @splat(7)));
            const widths: @Vector(8, u4) = @truncate(@as(@Vector(8, u8), scratch.offset_bits[i..][0..8].*));
            const idx: @Vector(16, u8) = .{
                rel_bytes[0], rel_bytes[0] + 1,
                rel_bytes[1], rel_bytes[1] + 1,
                rel_bytes[2], rel_bytes[2] + 1,
                rel_bytes[3], rel_bytes[3] + 1,
                rel_bytes[4], rel_bytes[4] + 1,
                rel_bytes[5], rel_bytes[5] + 1,
                rel_bytes[6], rel_bytes[6] + 1,
                rel_bytes[7], rel_bytes[7] + 1,
            };
            const words: @Vector(8, u16) = @bitCast(shuffle16(raw16, idx));
            const shifted = words >> shifts;
            const masks = ~(@as(@Vector(8, u16), @splat(0xFFFF)) << widths);
            const offsets = shifted & masks;
            const dst = latents[i..][0..8];
            dst.* = @as(@Vector(8, L), dst.*) +% toLatents(L, 8, offsets);
        }
        return i;
    }
    // bits14, bits19, bits25: 4 offsets fit inside one 16-byte load (`7 + 4*25 = 107 <= 128`).
    while (i + 4 <= n) : (i += 4) {
        const first_csum = scratch.offset_bits_csum[i];
        const first_bit = base_bit_idx + first_csum;
        const first_byte = first_bit >> 3;
        if (first_byte + 16 > src.len) break;
        const first_shift: u16 = @intCast(first_bit & 7);
        const raw16: @Vector(16, u8) = src[first_byte..][0..16].*;
        const csums: @Vector(4, u16) = scratch.offset_bits_csum[i..][0..4].*;
        const rel_bits = (csums -% @as(@Vector(4, u16), @splat(first_csum))) +% @as(@Vector(4, u16), @splat(first_shift));
        const rel_bytes: [4]u8 = @as(@Vector(4, u8), @truncate(rel_bits >> @splat(3)));
        const shifts: @Vector(4, u5) = @truncate(rel_bits & @as(@Vector(4, u16), @splat(7)));
        const widths: @Vector(4, u5) = @truncate(@as(@Vector(4, u8), scratch.offset_bits[i..][0..4].*));
        const idx: @Vector(16, u8) = .{
            rel_bytes[0], rel_bytes[0] + 1, rel_bytes[0] + 2, rel_bytes[0] + 3,
            rel_bytes[1], rel_bytes[1] + 1, rel_bytes[1] + 2, rel_bytes[1] + 3,
            rel_bytes[2], rel_bytes[2] + 1, rel_bytes[2] + 2, rel_bytes[2] + 3,
            rel_bytes[3], rel_bytes[3] + 1, rel_bytes[3] + 2, rel_bytes[3] + 3,
        };
        const words: @Vector(4, u32) = @bitCast(shuffle16(raw16, idx));
        const shifted = words >> shifts;
        const masks = ~(@as(@Vector(4, u32), @splat(0xFFFF_FFFF)) << widths);
        const offsets = shifted & masks;
        const dst = latents[i..][0..4];
        dst.* = @as(@Vector(4, L), dst.*) +% toLatents(L, 4, offsets);
    }
    return i;
}

/// Converts a vector of offsets to the latent type: offsets never have more
/// significant bits than the latent, so narrowing loses nothing.
inline fn toLatents(comptime L: type, comptime lanes: usize, offsets: anytype) @Vector(lanes, L) {
    const Word = @typeInfo(@TypeOf(offsets)).vector.child;
    return if (@bitSizeOf(L) < @bitSizeOf(Word)) @truncate(offsets) else offsets;
}

/// The AVX2 / AVX-512 path: processes whole vectors and returns how many
/// offsets it handled; the scalar path finishes the rest.
fn readOffsetsGather(comptime L: type, comptime read: OffsetRead, src: []const u8, base_bit_idx: u32, scratch: *Scratch, n: usize) usize {
    const latents = scratch.latentsAs(L);
    const narrow = comptime (read.groupLen() > 1);
    const lanes = comptime if (x86_64.has_avx512f) (if (narrow) 16 else 8) else (if (narrow) 8 else 4);
    const Idx = @Vector(lanes, u32);
    const base: Idx = @splat(base_bit_idx);
    var i: usize = 0;
    while (i + lanes <= n) : (i += lanes) {
        const bit_idx = base +% @as(Idx, @as(@Vector(lanes, u16), scratch.offset_bits_csum[i..][0..lanes].*));
        const byte_idx = bit_idx >> @splat(3);
        const shift = bit_idx & @as(Idx, @splat(7));
        const width: Idx = @as(@Vector(lanes, u8), scratch.offset_bits[i..][0..lanes].*);
        const dst = latents[i..][0..lanes];
        switch (read) {
            .none => unreachable,
            .bits7, .bits14, .bits19, .bits25 => {
                // At most 25 bits, starting up to 7 bits into a 32-bit word.
                const words = if (comptime x86_64.has_avx512f) x86_64.gather32x16(src.ptr, byte_idx) else x86_64.gather32x8(src.ptr, byte_idx);
                const mask = (@as(Idx, @splat(1)) << @intCast(width)) -% @as(Idx, @splat(1));
                const offsets = (words >> @intCast(shift)) & mask;
                dst.* = @as(@Vector(lanes, L), dst.*) +% toLatents(L, lanes, offsets);
            },
            .sparse57, .sparse64 => unreachable,
            .bits57 => {
                // At most 57 bits, starting up to 7 bits into a 64-bit word.
                const Wide = @Vector(lanes, u64);
                const words = if (comptime x86_64.has_avx512f) x86_64.gather64x8(src.ptr, byte_idx) else x86_64.gather64x4(src.ptr, byte_idx);
                const mask = (@as(Wide, @splat(1)) << @intCast(width)) -% @as(Wide, @splat(1));
                const offsets = (words >> @intCast(shift)) & mask;
                dst.* = @as(@Vector(lanes, L), dst.*) +% toLatents(L, lanes, offsets);
            },
            .bits64 => {
                // Up to 64 bits: two words that overlap by one byte.
                const Wide = @Vector(lanes, u64);
                const first = (if (comptime x86_64.has_avx512f) x86_64.gather64x8(src.ptr, byte_idx) else x86_64.gather64x4(src.ptr, byte_idx)) >> @intCast(shift);
                const second = (if (comptime x86_64.has_avx512f) x86_64.gather64x8(src.ptr, byte_idx +% @as(Idx, @splat(7))) else x86_64.gather64x4(src.ptr, byte_idx +% @as(Idx, @splat(7)))) << @intCast(@as(Idx, @splat(56)) - shift);
                // Branchless 0..64 bit mask: when width == 64, (1 - 1) << 0 -% 1 = maxInt(u64).
                const w64: Wide = width;
                const mask = ((@as(Wide, @splat(1)) -% (w64 >> @splat(6))) << @truncate(w64)) -% @as(Wide, @splat(1));
                dst.* = @as(@Vector(lanes, L), dst.*) +% toLatents(L, lanes, (first | second) & mask);
            },
        }
    }
    return i;
}

test "OffsetRead.choose picks the narrowest sufficient load" {
    try std.testing.expectEqual(OffsetRead.none, OffsetRead.choose(0));
    try std.testing.expectEqual(OffsetRead.bits7, OffsetRead.choose(1));
    try std.testing.expectEqual(OffsetRead.bits7, OffsetRead.choose(7));
    try std.testing.expectEqual(OffsetRead.bits14, OffsetRead.choose(8));
    try std.testing.expectEqual(OffsetRead.bits14, OffsetRead.choose(14));
    try std.testing.expectEqual(OffsetRead.bits19, OffsetRead.choose(15));
    try std.testing.expectEqual(OffsetRead.bits19, OffsetRead.choose(19));
    try std.testing.expectEqual(OffsetRead.bits25, OffsetRead.choose(20));
    try std.testing.expectEqual(OffsetRead.bits25, OffsetRead.choose(25));
    try std.testing.expectEqual(OffsetRead.bits57, OffsetRead.choose(26));
    try std.testing.expectEqual(OffsetRead.bits57, OffsetRead.choose(57));
    try std.testing.expectEqual(OffsetRead.bits64, OffsetRead.choose(58));
    try std.testing.expectEqual(OffsetRead.bits64, OffsetRead.choose(64));
}

test "a group of the widest offsets of its class fits one 8-byte load" {
    inline for (.{ .{ OffsetRead.bits7, 7 }, .{ OffsetRead.bits14, 14 }, .{ OffsetRead.bits19, 19 }, .{ OffsetRead.bits25, 25 }, .{ OffsetRead.bits57, 57 } }) |case| {
        // Up to 7 bits are lost to the position of the first offset.
        try std.testing.expect(case[0].groupLen() * case[1] + 7 <= 64);
    }
}

test "readOffsets adds bit-packed offsets at every width class" {
    var prng: std.Random.DefaultPrng = .init(0x0ff5);
    const random = prng.random();
    inline for (.{
        .{ u8, OffsetRead.bits7, 7 },    .{ u64, OffsetRead.bits7, 7 },
        .{ u8, OffsetRead.bits14, 8 },   .{ u16, OffsetRead.bits14, 14 },
        .{ u16, OffsetRead.bits25, 16 }, .{ u32, OffsetRead.bits25, 25 },
        .{ u64, OffsetRead.bits25, 25 }, .{ u32, OffsetRead.bits57, 32 },
        .{ u64, OffsetRead.bits57, 57 }, .{ u64, OffsetRead.bits64, 64 },
    }) |case| {
        const L = case[0];
        var src: [full_batch_n * 8 + 32]u8 = @splat(0);
        var scratch: Scratch = .{};
        var expected: [full_batch_n]L = undefined;
        var bit_idx: usize = 5;
        for (0..full_batch_n) |i| {
            const width = random.intRangeAtMost(u32, 0, case[2]);
            const offset: u64 = if (width == 0) 0 else random.int(u64) >> @intCast(64 - width);
            const lower = random.int(L);
            scratch.latentsAs(L)[i] = lower;
            scratch.offset_bits[i] = @intCast(width);
            scratch.offset_bits_csum[i] = @intCast(bit_idx - 5);
            expected[i] = lower +% @as(L, @truncate(offset));
            for (0..width) |k| {
                if ((offset >> @intCast(k)) & 1 != 0) src[(bit_idx + k) / 8] |= @as(u8, 1) << @intCast((bit_idx + k) % 8);
            }
            bit_idx += width;
        }
        // Every count: whole vectors, a scalar tail, or both.
        const lowers = scratch.latents;
        for (1..full_batch_n + 1) |count| {
            scratch.latents = lowers;
            var partial: BitReader = .init(&src, src.len, 5);
            readOffsets(L, case[1], &partial, &scratch, count);
            try std.testing.expectEqualSlices(L, expected[0..count], scratch.latentsAs(L)[0..count]);
            try std.testing.expectEqual(@as(usize, 5) + scratch.offset_bits_csum[count - 1] + scratch.offset_bits[count - 1], partial.bit_idx);
        }
        try std.testing.expectEqual(bit_idx, @as(usize, 5) + scratch.offset_bits_csum[full_batch_n - 1] + scratch.offset_bits[full_batch_n - 1]);
    }
}

test "the sparse reads give the numbers the plain ones do" {
    var prng: std.Random.DefaultPrng = .init(0x5a25);
    const random = prng.random();
    var src: [256 * 8 + 64]u8 = undefined;
    random.bytes(&src);
    inline for (.{ .{ OffsetRead.bits57, OffsetRead.sparse57, 57 }, .{ OffsetRead.bits64, OffsetRead.sparse64, 64 } }) |pair| {
        var plain: Scratch = .{};
        var sparse: Scratch = .{};
        var csum: u32 = 0;
        for (0..full_batch_n) |i| {
            // Mostly width zero, a few up to the full width.
            const width: u32 = if (random.uintLessThan(u32, 16) == 0) random.uintAtMost(u32, pair[2]) else 0;
            for ([_]*Scratch{ &plain, &sparse }) |scratch| {
                scratch.offset_bits[i] = @intCast(width);
                scratch.offset_bits_csum[i] = @intCast(csum);
                scratch.latentsAs(u64)[i] = i * 3;
            }
            csum += width;
        }
        var plain_reader: BitReader = .init(&src, src.len, 5);
        var sparse_reader: BitReader = .init(&src, src.len, 5);
        readOffsets(u64, pair[0], &plain_reader, &plain, full_batch_n);
        readOffsets(u64, pair[1], &sparse_reader, &sparse, full_batch_n);
        try std.testing.expectEqualSlices(u64, plain.latentsAs(u64), sparse.latentsAs(u64));
        try std.testing.expectEqual(plain_reader.bit_idx, sparse_reader.bit_idx);
    }
}

test "OffsetRead.chooseFor reads sparsely only where wide offsets are rare" {
    const Bin = bin_mod.Bin(u64);
    const mostly_zero = [_]Bin{ .{ .weight = 12, .lower = 0, .offset_bits = 63 }, .{ .weight = 1001, .lower = 0, .offset_bits = 0 }, .{ .weight = 11, .lower = 0, .offset_bits = 63 } };
    try std.testing.expectEqual(OffsetRead.sparse64, OffsetRead.chooseFor(u64, &mostly_zero));
    const half = [_]Bin{ .{ .weight = 512, .lower = 0, .offset_bits = 40 }, .{ .weight = 512, .lower = 0, .offset_bits = 0 } };
    try std.testing.expectEqual(OffsetRead.bits57, OffsetRead.chooseFor(u64, &half));
    const narrow = [_]Bin{ .{ .weight = 1000, .lower = 0, .offset_bits = 0 }, .{ .weight = 24, .lower = 0, .offset_bits = 12 } };
    try std.testing.expectEqual(OffsetRead.bits14, OffsetRead.chooseFor(u64, &narrow));
}
