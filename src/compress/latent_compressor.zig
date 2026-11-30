//! Compression of one latent variable of a chunk: finding the bin of every
//! latent, tANS encoding the bin symbols and bit-packing the offsets.
//!
//! tANS is last-in first-out, so a page is "dissected" back to front, packing
//! each 256-element batch (tANS bits + offset bits) while its latents and bin
//! indices remain hot in L1, then blitting packed batches front to back.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const ans = @import("../ans.zig");
const bits = @import("../bits.zig");
const constants = @import("../constants.zig");
const bin_meta = @import("../meta/bin.zig");
const bin_optimization = @import("bin_optimization.zig");
const table_mod = @import("table.zig");
const BitWriter = @import("../io/bit_writer.zig").BitWriter;
const AnsState = constants.AnsState;
const Bitlen = constants.Bitlen;
const full_batch_n = constants.full_batch_n;
const ans_interleaving = constants.ans_interleaving;

const has_bmi2 = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .bmi2);

/// Low-bit masks for `0..=14` bits: avoids variable-shift `cl` contention on
/// x86-64 targets without BMI2 (`bzhi`).
const low_mask_u16 = blk: {
    var masks: [constants.max_ans_bits + 1]u16 = undefined;
    for (&masks, 0..) |*m, n| m.* = @intCast((@as(u32, 1) << @intCast(n)) - 1);
    break :blk masks;
};

inline fn ansLowBits(state: AnsState, n_bits: Bitlen) u64 {
    if (comptime builtin.cpu.arch == .x86_64 and !has_bmi2) {
        return state & low_mask_u16[n_bits];
    }
    return bits.lowestBitsFast(AnsState, state, n_bits);
}

/// Describes one pre-packed batch inside `Dissected.packed_bytes`.
pub const PackedBatch = struct {
    byte_off: u32,
    bit_len: u16,
};

/// Pre-packed batches of one latent variable for one page. When the variable
/// has a single bin (`!needs_ans`), no dissection buffer is allocated at all.
pub const Dissected = struct {
    /// Where the page's latents start in the chunk.
    start: usize,
    /// How many latents of the page take part in the page body: all of them,
    /// or none if every latent is fully described by its one bin.
    n: usize,
    /// Pre-packed batch bits (stored in reverse batch order, with 8 bytes of
    /// trailing slack for word loads in `BitWriter.writePackedBits`).
    packed_bytes: []u8 = &.{},
    /// Per-batch `(byte_off, bit_len)` indexed by `batch_start / full_batch_n`.
    batches: []PackedBatch = &.{},
    /// Inline storage for pages with up to 64 batches (<= 16 384 elements),
    /// eliminating the `batches` heap allocation for ClickHouse 8K/16K blocks.
    stack_batches: [64]PackedBatch = undefined,
    uses_heap_batches: bool = false,
    /// The states the decoder starts from.
    ans_final_states: [ans_interleaving]AnsState,

    pub fn deinit(self: *Dissected, gpa: Allocator) void {
        gpa.free(self.packed_bytes);
        if (self.uses_heap_batches) gpa.free(self.batches);
        self.packed_bytes = &.{};
        self.batches = &.{};
        self.uses_heap_batches = false;
    }

    inline fn batchInfo(self: *const Dissected, batch_idx: usize) PackedBatch {
        return if (self.uses_heap_batches) self.batches[batch_idx] else self.stack_batches[batch_idx];
    }
};

const PackedLen = struct {
    byte_len: usize,
    bit_len: u16,
};

/// Stack-local bit packer for a single 256-element batch into `dst`.
/// `dst` must have room for the entire batch plus 8 bytes of store slack.
const LocalBitBuf = struct {
    dst: [*]u8,
    pos: usize = 0,
    acc: u64 = 0,
    bits_past_byte: Bitlen = 0,

    inline fn writeShort(self: *LocalBitBuf, val: u64, width: Bitlen) void {
        self.acc |= val << @intCast(self.bits_past_byte);
        bits.storeU64(self.dst[0 .. self.pos + 8], self.pos, self.acc);
        const total = self.bits_past_byte + width;
        self.pos += total >> 3;
        self.acc >>= @intCast(total & ~@as(Bitlen, 7));
        self.bits_past_byte = total & 7;
    }

    inline fn writeLong(self: *LocalBitBuf, value: u64, width: Bitlen) void {
        const low = self.acc | (value << @intCast(self.bits_past_byte));
        bits.storeU64(self.dst[0 .. self.pos + 8], self.pos, low);
        const total = self.bits_past_byte + width;
        const advance = total >> 3;
        self.pos += advance;
        const high = (value >> 1) >> @intCast(63 - self.bits_past_byte);
        const kept = low >> @intCast(total & 56);
        self.acc = if (advance == 8) high else kept;
        self.bits_past_byte = total & 7;
    }

    inline fn finish(self: *LocalBitBuf) PackedLen {
        const bit_len: u16 = @intCast(self.pos * 8 + self.bits_past_byte);
        if (self.bits_past_byte != 0) {
            self.dst[self.pos] = @truncate(self.acc);
            self.pos += 1;
        }
        return .{ .byte_len = self.pos, .bit_len = bit_len };
    }
};

pub fn LatentCompressor(comptime L: type) type {
    return struct {
        table: table_mod.CompressionTable(L),
        encoder: ans.Encoder,
        bins: []const bin_meta.Bin(L),
        /// Whether the page body of this variable is always empty.
        is_trivial: bool,
        /// A single bin (or zero bins) needs no tANS stream.
        needs_ans: bool,
        max_offset_bits: Bitlen,
        /// The delta encoded latents of the whole chunk. Borrowed.
        latents: []const L,

        const Self = @This();
        const Info = bin_optimization.BinCompressionInfo(L);

        pub const InitError = Allocator.Error || error{InvalidArgument};

        /// `infos` and `bins` describe the same bins, with tANS weights that
        /// sum to `1 << ans_size_log`. Both, and `latents`, must outlive the
        /// compressor.
        pub fn init(gpa: Allocator, infos: []const Info, ans_size_log: Bitlen, bins: []const bin_meta.Bin(L), latents: []const L) InitError!Self {
            return initInto(gpa, gpa, infos, ans_size_log, bins, latents);
        }

        pub fn initInto(out_gpa: Allocator, work_gpa: Allocator, infos: []const Info, ans_size_log: Bitlen, bins: []const bin_meta.Bin(L), latents: []const L) InitError!Self {
            const needs_ans = bins.len > 1;
            var encoder: ans.Encoder = if (needs_ans) blk: {
                var stack_weights: [256]constants.Weight = undefined;
                const heap_weights = if (bins.len > stack_weights.len) try work_gpa.alloc(constants.Weight, bins.len) else null;
                defer if (heap_weights) |buf| work_gpa.free(buf);
                const weights = heap_weights orelse stack_weights[0..bins.len];
                for (weights, bins) |*weight, bin| weight.* = bin.weight;
                break :blk ans.Encoder.initFromWeights(out_gpa, work_gpa, ans_size_log, weights) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.WeightsMismatch => return error.InvalidArgument,
                };
            } else .{ .size_log = ans_size_log, .symbols = &.{}, .next_states = &.{} };
            errdefer encoder.deinit(out_gpa);
            return .{
                .table = try table_mod.CompressionTable(L).init(out_gpa, infos),
                .encoder = encoder,
                .bins = bins,
                .is_trivial = bin_meta.areTrivial(L, bins),
                .needs_ans = needs_ans,
                .max_offset_bits = bin_meta.maxOffsetBits(L, bins),
                .latents = latents,
            };
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.table.deinit(gpa);
            self.encoder.deinit(gpa);
        }

        pub fn avgBitsPerLatent(self: *const Self) f64 {
            return bin_meta.avgBitsPerLatent(L, self.bins, self.encoder.size_log);
        }

        /// Dissects the latents `[start, end)` of the chunk, one page. The
        /// caller owns the result.
        pub fn dissectPage(self: *const Self, gpa: Allocator, start: usize, end: usize) Allocator.Error!Dissected {
            const n = if (self.is_trivial) 0 else end - start;
            var dissected: Dissected = .{
                .start = start,
                .n = n,
                .ans_final_states = @splat(self.encoder.defaultState()),
            };
            if (n == 0 or !self.needs_ans) return dissected;

            const n_batches = (n + full_batch_n - 1) / full_batch_n;
            if (n_batches > dissected.stack_batches.len) {
                dissected.batches = try gpa.alloc(PackedBatch, n_batches);
                dissected.uses_heap_batches = true;
            }
            errdefer if (dissected.uses_heap_batches) {
                gpa.free(dissected.batches);
                dissected.batches = &.{};
                dissected.uses_heap_batches = false;
            };

            // Worst-case bytes for one 256-element batch plus 8-byte word slack.
            const max_batch_bytes = (full_batch_n * (@as(usize, constants.max_ans_bits) + self.max_offset_bits) + 7) / 8 + 8;
            // Start with a compact estimate to avoid over-allocating multi-MB buffers
            // on compressible pages while avoiding repeated reallocs.
            const est_bits_per_num = @min(@as(usize, self.encoder.size_log) + self.max_offset_bits, @as(usize, constants.max_ans_bits) + @bitSizeOf(L));
            const init_cap = @max(max_batch_bytes + 8, (n * est_bits_per_num) / 8 + n_batches * 2 + 16);
            var buf: std.ArrayList(u8) = try .initCapacity(gpa, init_cap);
            errdefer buf.deinit(gpa);

            // Back to front, because tANS decodes in the reverse of the
            // order it encodes in.
            var batch_idx = n_batches;
            var batch_end = n;
            while (batch_idx > 0) {
                batch_idx -= 1;
                const batch_start = batch_idx * full_batch_n;
                try buf.ensureUnusedCapacity(gpa, max_batch_bytes);
                const byte_off = buf.items.len;
                const packed_info = self.dissectAndPackBatch(
                    self.latents[start + batch_start .. start + batch_end],
                    buf.items.ptr + byte_off,
                    &dissected.ans_final_states,
                );
                buf.items.len = byte_off + packed_info.byte_len;
                const slot = if (dissected.uses_heap_batches) &dissected.batches[batch_idx] else &dissected.stack_batches[batch_idx];
                slot.* = .{ .byte_off = @intCast(byte_off), .bit_len = packed_info.bit_len };
                batch_end = batch_start;
            }
            // Append 8 bytes of zero slack so `writePackedBits` can safely load
            // full 64-bit words on the final batch without bounds checks.
            try buf.ensureUnusedCapacity(gpa, 8);
            @memset(buf.items.ptr[buf.items.len..][0..8], 0);
            buf.items.len += 8;
            dissected.packed_bytes = try buf.toOwnedSlice(gpa);
            return dissected;
        }

        /// Finds bins, encodes tANS in reverse into pre-joined 4-symbol words,
        /// and immediately packs tANS + offsets into `dst` while `latents` and
        /// `bin_idxs` stay hot in L1 cache.
        pub noinline fn dissectAndPackBatch(
            self: *const Self,
            latents: []const L,
            dst: [*]u8,
            states: *[ans_interleaving]AnsState,
        ) PackedLen {
            var bin_idxs: [full_batch_n]u16 = undefined;
            const syms = bin_idxs[0..latents.len];
            self.table.binarySearchU16(latents, syms);

            var ans_words: [full_batch_n / 4]u64 = undefined;
            var ans_widths: [full_batch_n / 4]u8 = undefined;
            const tail = encodeAnsPacked(&self.encoder, syms, &ans_words, &ans_widths, states);

            var lb: LocalBitBuf = .{ .dst = dst };
            const n_groups = syms.len >> 2;
            for (ans_words[0..n_groups], ans_widths[0..n_groups]) |word, width| {
                lb.writeShort(word, width);
            }
            if (tail.width != 0) lb.writeShort(tail.word, tail.width);

            if (self.max_offset_bits > 0) {
                const pack_bins = self.table.pack_bins;
                if (@bitSizeOf(L) > 56 and self.max_offset_bits > 56) {
                    packOffsetsLong(&lb, latents, syms, pack_bins);
                } else switch (BitWriter.groupFor(self.max_offset_bits)) {
                    .one => if (@bitSizeOf(L) > 28) packOffsets(&lb, L, 1, latents, syms, pack_bins) else unreachable,
                    .two => if (@bitSizeOf(L) > 14) packOffsets(&lb, L, 2, latents, syms, pack_bins) else unreachable,
                    .four => if (@bitSizeOf(L) > 7) packOffsets(&lb, L, 4, latents, syms, pack_bins) else unreachable,
                    .eight => packOffsets(&lb, L, 8, latents, syms, pack_bins),
                }
            }
            return lb.finish();
        }

        /// Writes one batch of a dissected page, starting at the
        /// page-relative index `batch_start`.
        pub fn writeBatch(self: *const Self, dissected: *const Dissected, batch_start: usize, writer: *BitWriter) BitWriter.Error!void {
            if (batch_start >= dissected.n) return;
            if (self.needs_ans) {
                const info = dissected.batchInfo(batch_start / full_batch_n);
                const byte_len = (@as(usize, info.bit_len) + 7) >> 3;
                try writer.reserve(byte_len + 1);
                writer.writePackedBits(dissected.packed_bytes[info.byte_off..], info.bit_len);
                return;
            }
            if (self.max_offset_bits == 0) return;
            const batch_end = @min(batch_start + full_batch_n, dissected.n);
            try writer.reserve(full_batch_n * @sizeOf(L) + 1);
            const latents = self.latents[dissected.start + batch_start .. dissected.start + batch_end];
            const info = self.table.infos[0];
            const width = info.offset_bits;
            if (@bitSizeOf(L) > 56 and self.max_offset_bits > 56) {
                writer.writeBatchFixedLong(latents, info.lower, width);
            } else switch (BitWriter.groupFor(self.max_offset_bits)) {
                .one => if (@bitSizeOf(L) > 28) writer.writeBatchFixed(L, 1, latents, info.lower, width) else unreachable,
                .two => if (@bitSizeOf(L) > 14) writer.writeBatchFixed(L, 2, latents, info.lower, width) else unreachable,
                .four => if (@bitSizeOf(L) > 7) writer.writeBatchFixed(L, 4, latents, info.lower, width) else unreachable,
                .eight => writer.writeBatchFixed(L, 8, latents, info.lower, width),
            }
        }
    };
}

inline fn packOffsets(
    lb: *LocalBitBuf,
    comptime L: type,
    comptime group: comptime_int,
    latents: []const L,
    bin_idxs: []const u16,
    pack_bins: []const table_mod.PackBin(L),
) void {
    var pos = lb.pos;
    var acc = lb.acc;
    var bits_past_byte = lb.bits_past_byte;
    const dst = lb.dst;
    var i: usize = 0;
    if (group > 1) {
        while (i + group <= latents.len) : (i += group) {
            var v: [group]u64 = undefined;
            var w: [group]Bitlen = undefined;
            inline for (0..group) |j| {
                const pb = pack_bins[bin_idxs[i + j]];
                v[j] = @intCast(latents[i + j] - pb.lower);
                w[j] = pb.offset_bits;
            }
            const joined: u64, const joined_width: Bitlen = switch (group) {
                2 => .{ v[0] | (v[1] << @intCast(w[0])), w[0] + w[1] },
                4 => blk: {
                    const w01 = w[0] + w[1];
                    const p0 = v[0] | (v[1] << @intCast(w[0]));
                    const p1 = v[2] | (v[3] << @intCast(w[2]));
                    break :blk .{ p0 | (p1 << @intCast(w01)), w01 + w[2] + w[3] };
                },
                8 => blk: {
                    const w01 = w[0] + w[1];
                    const w23 = w[2] + w[3];
                    const w03 = w01 + w23;
                    const q0 = (v[0] | (v[1] << @intCast(w[0]))) | ((v[2] | (v[3] << @intCast(w[2]))) << @intCast(w01));
                    const w45 = w[4] + w[5];
                    const w67 = w[6] + w[7];
                    const q1 = (v[4] | (v[5] << @intCast(w[4]))) | ((v[6] | (v[7] << @intCast(w[6]))) << @intCast(w45));
                    break :blk .{ q0 | (q1 << @intCast(w03)), w03 + w45 + w67 };
                },
                else => unreachable,
            };
            acc |= joined << @intCast(bits_past_byte);
            bits.storeU64(dst[0 .. pos + 8], pos, acc);
            const total = bits_past_byte + joined_width;
            pos += total >> 3;
            acc >>= @intCast(total & ~@as(Bitlen, 7));
            bits_past_byte = total & 7;
        }
    }
    for (latents[i..], bin_idxs[i..]) |latent, bin_idx| {
        const pb = pack_bins[bin_idx];
        const width: Bitlen = pb.offset_bits;
        acc |= @as(u64, @intCast(latent - pb.lower)) << @intCast(bits_past_byte);
        bits.storeU64(dst[0 .. pos + 8], pos, acc);
        const total = bits_past_byte + width;
        pos += total >> 3;
        acc >>= @intCast(total & ~@as(Bitlen, 7));
        bits_past_byte = total & 7;
    }
    lb.pos = pos;
    lb.acc = acc;
    lb.bits_past_byte = bits_past_byte;
}

inline fn packOffsetsLong(
    lb: *LocalBitBuf,
    latents: []const u64,
    bin_idxs: []const u16,
    pack_bins: []const table_mod.PackBin(u64),
) void {
    var pos = lb.pos;
    var acc = lb.acc;
    var bits_past_byte = lb.bits_past_byte;
    const dst = lb.dst;
    for (latents, bin_idxs) |latent, bin_idx| {
        const pb = pack_bins[bin_idx];
        const value = latent - pb.lower;
        const width: Bitlen = pb.offset_bits;
        const low = acc | (value << @intCast(bits_past_byte));
        bits.storeU64(dst[0 .. pos + 8], pos, low);
        const total = bits_past_byte + width;
        const advance = total >> 3;
        pos += advance;
        const high = (value >> 1) >> @intCast(63 - bits_past_byte);
        const kept = low >> @intCast(total & 56);
        acc = if (advance == 8) high else kept;
        bits_past_byte = total & 7;
    }
    lb.pos = pos;
    lb.acc = acc;
    lb.bits_past_byte = bits_past_byte;
}

const PackedTail = struct {
    word: u64 = 0,
    width: Bitlen = 0,
};

/// tANS encodes the symbols of one batch back to front, pre-joining each
/// 4-symbol group into one `u64` (at most `4 * 14 = 56` bits) so writing
/// requires only one store per four symbols.
pub inline fn encodeAnsPacked(
    encoder: *const ans.Encoder,
    symbols: []const u16,
    out_words: *[full_batch_n / 4]u64,
    out_widths: *[full_batch_n / 4]u8,
    states: *[ans_interleaving]AnsState,
) PackedTail {
    comptime std.debug.assert(ans_interleaving == 4);
    comptime std.debug.assert(4 * constants.max_ans_bits <= 56);
    var i = symbols.len;
    var tail: PackedTail = .{};
    while ((i & 3) != 0) {
        i -= 1;
        const state = &states[i & 3];
        const step = encoder.encode(state.*, symbols[i]);
        const v = ansLowBits(state.*, step.bits);
        tail.word = (tail.word << @intCast(step.bits)) | v;
        tail.width += step.bits;
        state.* = step.state;
    }
    var s0 = states[0];
    var s1 = states[1];
    var s2 = states[2];
    var s3 = states[3];
    var g = i >> 2;
    while (g > 0) {
        g -= 1;
        const base = g << 2;
        const step3 = encoder.encode(s3, symbols[base + 3]);
        const step2 = encoder.encode(s2, symbols[base + 2]);
        const step1 = encoder.encode(s1, symbols[base + 1]);
        const step0 = encoder.encode(s0, symbols[base + 0]);
        const v3 = ansLowBits(s3, step3.bits);
        const v2 = ansLowBits(s2, step2.bits);
        const v1 = ansLowBits(s1, step1.bits);
        const v0 = ansLowBits(s0, step0.bits);
        const w01 = step0.bits + step1.bits;
        const p0 = v0 | (v1 << @intCast(step0.bits));
        const p1 = v2 | (v3 << @intCast(step2.bits));
        out_words[g] = p0 | (p1 << @intCast(w01));
        out_widths[g] = @intCast(w01 + step2.bits + step3.bits);
        s3 = step3.state;
        s2 = step2.state;
        s1 = step1.state;
        s0 = step0.state;
    }
    states[0] = s0;
    states[1] = s1;
    states[2] = s2;
    states[3] = s3;
    return tail;
}

test "encodeAnsPacked threads four interleaved states and matches forward bit stream" {
    const gpa = std.testing.allocator;
    var spec = try ans.Spec.fromWeights(gpa, 3, &.{ 3, 3, 2 });
    defer spec.deinit(gpa);
    var encoder = try ans.Encoder.init(gpa, &spec);
    defer encoder.deinit(gpa);
    const symbols = [_]u16{ 2, 0, 1, 1, 1, 0, 0, 1, 2, 2 };
    var words: [full_batch_n / 4]u64 = undefined;
    var widths: [full_batch_n / 4]u8 = undefined;
    var states: [ans_interleaving]AnsState = @splat(encoder.defaultState());
    const tail = encodeAnsPacked(&encoder, &symbols, &words, &widths, &states);

    // Build expected per-symbol vals/widths by replaying each stream independently.
    var expected_vals: [10]u16 = undefined;
    var expected_widths: [10]u8 = undefined;
    for (0..ans_interleaving) |stream| {
        var state = encoder.defaultState();
        var i = symbols.len;
        while (i > 0) {
            i -= 1;
            if (i % ans_interleaving != stream) continue;
            const step = encoder.encode(state, symbols[i]);
            expected_widths[i] = @intCast(step.bits);
            expected_vals[i] = @intCast(state & ((@as(u32, 1) << @intCast(step.bits)) - 1));
            state = step.state;
        }
        try std.testing.expectEqual(state, states[stream]);
    }
    // Check packed words reproduce exact forward bit stream.
    var packed_buf: [64]u8 = @splat(0);
    var lb: LocalBitBuf = .{ .dst = &packed_buf };
    for (0..2) |g| lb.writeShort(words[g], widths[g]);
    if (tail.width != 0) lb.writeShort(tail.word, tail.width);
    const fin = lb.finish();

    var ref_out: [64]u8 = @splat(0);
    var ref_w: std.Io.Writer = .fixed(&ref_out);
    var bw: BitWriter = .init(&ref_w);
    try bw.reserve(64);
    bw.writeBatchShort(u16, 4, &expected_vals, &expected_widths);
    bw.finishByte();
    try bw.flush();

    try std.testing.expectEqualSlices(u8, ref_out[0..fin.byte_len], packed_buf[0..fin.byte_len]);
}
