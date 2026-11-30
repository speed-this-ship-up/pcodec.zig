//! Chooses the final bins of a latent variable by merging adjacent histogram
//! bins so that the estimated total size is minimal: bin metadata plus, per
//! latent, the tANS cost of its bin and the offset bits.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const aarch64 = @import("../arch/aarch64.zig");
const x86_64 = @import("../arch/x86_64.zig");
const bits = @import("../bits.zig");
const simd = @import("../simd.zig");
const constants = @import("../constants.zig");
const bin_meta = @import("../meta/bin.zig");
const HistogramBin = @import("histogram.zig").HistogramBin;
const Bitlen = constants.Bitlen;
const Weight = constants.Weight;
const Symbol = constants.Symbol;

/// A single bin decodes fastest; it is preferred unless it costs more than
/// this many bits per number.
const single_bin_speedup_worth_in_bits_per_num: f32 = 0.1;
/// Bins without offset bits decode faster; likewise.
const trivial_offset_speedup_worth_in_bits_per_num: f32 = 0.1;

pub fn BinCompressionInfo(comptime L: type) type {
    return struct {
        /// The count of latents until weights are quantized, then the tANS
        /// weight.
        weight: Weight,
        lower: L,
        upper: L,
        offset_bits: Bitlen,
        /// Also the index of this bin among the optimized bins.
        symbol: Symbol,
    };
}

/// Fast approximate base-2 logarithm of a positive, normal `x`; exact at
/// powers of two, continuous and monotonic, off by less than 0.0076.
/// Inspired by `log2_raw` of the fast-math crate. The exact formula is part
/// of the compressor's cost model.
pub inline fn log2Approx(x: f32) f32 {
    const raw: u32 = @bitCast(x);
    const signif = raw & log2_signif_mask;
    const high_bit: u32 = @intFromBool(signif > log2_z_signif);
    const log_int = (raw >> 23) +% high_bit -% 127;
    const normalized: f32 = @bitCast(((0x7F ^ high_bit) << 23) | signif);
    return (@as(f32, @floatFromInt(log_int)) + log2_a) + normalized * (log2_b + log2_c * normalized);
}

// The constants of `log2Approx`. Cutoff for the local approximation over
// [z, 2z].
const log2_z: f32 = 0.674;
const log2_signif_mask: u32 = 0x7FFFFF;
const log2_z_signif: u32 = @as(u32, @bitCast(log2_z)) & log2_signif_mask;
const log2_b: f32 = 2.0 / log2_z;
const log2_c: f32 = -log2_b / (6.0 * log2_z);
const log2_a: f32 = -log2_b - log2_c;

/// `log2Approx` of every lane, by the same operations in the same order:
/// the same result bit for bit. The lanes must hold numbers below 2^31.
inline fn log2ApproxLanes(comptime n: comptime_int, x: @Vector(n, f32)) @Vector(n, f32) {
    const U = @Vector(n, u32);
    const F = @Vector(n, f32);
    const raw: U = @bitCast(x);
    const signif = raw & @as(U, @splat(log2_signif_mask));
    const high_bit = @select(u32, signif > @as(U, @splat(log2_z_signif)), @as(U, @splat(1)), @as(U, @splat(0)));
    const log_int = (raw >> @splat(23)) +% high_bit -% @as(U, @splat(127));
    const normalized: F = @bitCast(((@as(U, @splat(0x7F)) ^ high_bit) << @splat(23)) | signif);
    // The exponent is small: as a signed number it converts to the same float.
    const log_int_f: F = @floatFromInt(@as(@Vector(n, i32), @bitCast(log_int)));
    return (log_int_f + @as(F, @splat(log2_a))) + normalized * (@as(F, @splat(log2_b)) + @as(F, @splat(log2_c)) * normalized);
}

/// The estimated bits a bin of `count` latents spanning `[lower, upper]`
/// costs in total.
inline fn binCost(comptime L: type, bin_meta_cost: f32, lower: L, upper: L, count: u32, total_count_log2: f32) f32 {
    const count_f: f32 = @floatFromInt(count);
    const ans_cost = total_count_log2 - log2Approx(count_f);
    const offset_cost: f32 = @floatFromInt(bits.bitsToEncodeOffset(L, upper - lower));
    return bin_meta_cost + (ans_cost + offset_cost) * count_f;
}

/// `binCost` of every lane, by the same operations in the same order. The
/// counts must be below 2^31, as those of a chunk are.
inline fn binCostLanes(comptime n: comptime_int, bin_meta_cost: f32, counts: @Vector(n, u32), offset_bits: @Vector(n, u32), total_count_log2: f32) @Vector(n, f32) {
    const F = @Vector(n, f32);
    const I = @Vector(n, i32);
    const count_f: F = @floatFromInt(@as(I, @bitCast(counts)));
    const ans_cost = @as(F, @splat(total_count_log2)) - log2ApproxLanes(n, count_f);
    const offset_cost: F = @floatFromInt(@as(I, @bitCast(offset_bits)));
    return @as(F, @splat(bin_meta_cost)) + (ans_cost + offset_cost) * count_f;
}

/// How many first bins `solvePartitioning` tries at once: a register of
/// 32-bit floats.
pub const cost_lanes = simd.registerLanes(u32) orelse 1;

/// Exact `32 - @clz(diff)` across `n` lanes of `u32`.
/// Uses hardware `clz` on NEON and AVX-512CD, and exact IEEE-754 float
/// exponent extraction (`hi = diff >> 8` fits in 24 mantissa bits with zero
/// rounding) on AVX2 where vector `@clz` is absent.
inline fn offsetBitsU32Lanes(comptime n: comptime_int, diff: @Vector(n, u32)) @Vector(n, u32) {
    const U = @Vector(n, u32);
    if (comptime aarch64.has_neon or x86_64.has_avx512cd or n == 1) {
        return @as(U, @splat(32)) - @clz(diff);
    }
    const I = @Vector(n, i32);
    const F = @Vector(n, f32);
    const zero: U = @splat(0);
    const hi = diff >> @splat(8);
    const has_hi = hi != zero;
    const val = @select(u32, has_hi, hi, diff);
    const bias = @select(u32, has_hi, @as(U, @splat(118)), @as(U, @splat(126)));
    const f: F = @floatFromInt(@as(I, @bitCast(val)));
    const exp = @as(U, @bitCast(f)) >> @splat(23);
    return @select(u32, val == zero, zero, exp -% bias);
}

/// Computes `bitsToEncodeOffset(L, upper -% lowers[j..j+n])` directly in a
/// register without touching a separate `offset_bits` scratch array.
inline fn offsetBitsLanes(comptime L: type, comptime n: comptime_int, upper: L, lowers: []const (if (L == u64) u64 else u32), j: usize) @Vector(n, u32) {
    if (comptime L != u64) {
        const U = @Vector(n, u32);
        const diff = @as(U, @splat(@as(u32, upper))) -% @as(U, lowers[j..][0..n].*);
        return offsetBitsU32Lanes(n, diff);
    }
    if (comptime x86_64.has_avx512cd) {
        const U64 = @Vector(n, u64);
        const diff = @as(U64, @splat(upper)) -% @as(U64, lowers[j..][0..n].*);
        return @truncate(@as(U64, @splat(64)) - @clz(diff));
    }
    var out: [n]u32 = undefined;
    inline for (0..n) |k| {
        out[k] = @as(u32, 64) - @clz(upper -% lowers[j + k]);
    }
    return out;
}

/// Inclusive range of histogram bins that become one optimized bin.
const Group = struct { first: usize, last: usize };

/// Dynamic program over prefixes: `best_firsts[i]` is where the last group
/// starts in the cheapest partitioning of bins `0..i`. Exactly optimal under
/// the cost model. Returns the cost of the best partitioning of all bins.
///
/// `c_counts`, `best_costs` and `lowers` must have `cost_lanes` more
/// elements than the bins need, set to anything: those lanes are read and
/// left out.
pub noinline fn solvePartitioning(
    comptime L: type,
    bins: []const HistogramBin(L),
    c_counts: []const u32,
    lowers: []const (if (L == u64) u64 else u32),
    bin_meta_cost: f32,
    total_count_log2: f32,
    best_costs: []f32,
    best_firsts: []u16,
) f32 {
    const n = cost_lanes;
    const U = @Vector(n, u32);
    const F = @Vector(n, f32);
    std.debug.assert(c_counts.len >= bins.len + 1 + n and best_costs.len >= bins.len + 1 + n and lowers.len >= bins.len + n);
    const lane_index: U = std.simd.iota(u32, n);
    const inf: F = @splat(std.math.inf(f32));
    best_costs[0] = 0.0;
    for (bins, 0..) |bin, i| {
        const upper = bin.upper;
        const c_count_i: U = @splat(c_counts[i + 1]);
        var lane_best0 = inf;
        var lane_first0: U = @splat(0);
        var lane_best1 = inf;
        var lane_first1: U = @splat(0);
        var j: usize = 0;
        // Two independent accumulators across full unmasked vectors hide
        // `log2ApproxLanes` + FP comparison latency.
        while (j + 2 * n <= i + 1) : (j += 2 * n) {
            const firsts0 = @as(U, @splat(@intCast(j))) + lane_index;
            const counts0 = c_count_i -% @as(U, c_counts[j..][0..n].*);
            const off0 = offsetBitsLanes(L, n, upper, lowers, j);
            const cost0 = @as(F, best_costs[j..][0..n].*) + binCostLanes(n, bin_meta_cost, counts0, off0, total_count_log2);
            const better0 = cost0 <= lane_best0;
            lane_best0 = @select(f32, better0, cost0, lane_best0);
            lane_first0 = @select(u32, better0, firsts0, lane_first0);

            const j1 = j + n;
            const firsts1 = @as(U, @splat(@intCast(j1))) + lane_index;
            const counts1 = c_count_i -% @as(U, c_counts[j1..][0..n].*);
            const off1 = offsetBitsLanes(L, n, upper, lowers, j1);
            const cost1 = @as(F, best_costs[j1..][0..n].*) + binCostLanes(n, bin_meta_cost, counts1, off1, total_count_log2);
            const better1 = cost1 <= lane_best1;
            lane_best1 = @select(f32, better1, cost1, lane_best1);
            lane_first1 = @select(u32, better1, firsts1, lane_first1);
        }
        while (j + n <= i + 1) : (j += n) {
            const firsts = @as(U, @splat(@intCast(j))) + lane_index;
            const counts = c_count_i -% @as(U, c_counts[j..][0..n].*);
            const off = offsetBitsLanes(L, n, upper, lowers, j);
            const cost = @as(F, best_costs[j..][0..n].*) + binCostLanes(n, bin_meta_cost, counts, off, total_count_log2);
            const better = cost <= lane_best0;
            lane_best0 = @select(f32, better, cost, lane_best0);
            lane_first0 = @select(u32, better, firsts, lane_first0);
        }
        if (j <= i) {
            const firsts = @as(U, @splat(@intCast(j))) + lane_index;
            const counts = c_count_i -% @as(U, c_counts[j..][0..n].*);
            const off = offsetBitsLanes(L, n, upper, lowers, j);
            const cost = @as(F, best_costs[j..][0..n].*) + binCostLanes(n, bin_meta_cost, counts, off, total_count_log2);
            const in_range = firsts <= @as(U, @splat(@intCast(i)));
            const better = @select(bool, in_range, cost <= lane_best0, @as(@Vector(n, bool), @splat(false)));
            lane_best0 = @select(f32, better, cost, lane_best0);
            lane_first0 = @select(u32, better, firsts, lane_first0);
        }
        const best_cost = if (comptime builtin.cpu.arch == .aarch64)
            @min(@reduce(.Min, lane_best0), @reduce(.Min, lane_best1))
        else
            minCostLanes(n, @select(f32, lane_best0 < lane_best1, lane_best0, lane_best1));
        const best_v: F = @splat(best_cost);
        const f0 = @reduce(.Max, @select(u32, lane_best0 == best_v, lane_first0, @as(U, @splat(0))));
        const f1 = @reduce(.Max, @select(u32, lane_best1 == best_v, lane_first1, @as(U, @splat(0))));
        best_costs[i + 1] = best_cost;
        best_firsts[i] = @intCast(@max(f0, f1));
    }
    return best_costs[bins.len];
}

/// Pairwise minimum across a non-NaN `f32` vector without `@reduce(.Min)`'s
/// NaN-checking `vcmpunordss` cascade.
inline fn minCostLanes(comptime n: comptime_int, x: @Vector(n, f32)) f32 {
    if (comptime n == 1) return x[0];
    if (comptime n == 4) {
        const p2 = @select(f32, std.simd.extract(x, 0, 2) < std.simd.extract(x, 2, 2), std.simd.extract(x, 0, 2), std.simd.extract(x, 2, 2));
        return if (p2[0] < p2[1]) p2[0] else p2[1];
    }
    if (comptime n == 8) {
        const lo = std.simd.extract(x, 0, 4);
        const hi = std.simd.extract(x, 4, 4);
        const q4 = @select(f32, lo < hi, lo, hi);
        const p2 = @select(f32, std.simd.extract(q4, 0, 2) < std.simd.extract(q4, 2, 2), std.simd.extract(q4, 0, 2), std.simd.extract(q4, 2, 2));
        return if (p2[0] < p2[1]) p2[0] else p2[1];
    }
    return @reduce(.Min, x);
}

/// The plain form of `solvePartitioning`, for the tests: the last bins one
/// at a time, the first bins from the last one down.
fn solvePartitioningScalar(
    comptime L: type,
    bins: []const HistogramBin(L),
    c_counts: []const u32,
    bin_meta_cost: f32,
    total_count_log2: f32,
    best_costs: []f32,
    best_firsts: []u16,
) f32 {
    best_costs[0] = 0.0;
    for (bins, 0..) |bin, i| {
        var best_cost = std.math.floatMax(f32);
        var best_first: usize = 0;
        const c_count_i = c_counts[i + 1];
        var j = i + 1;
        while (j > 0) {
            j -= 1;
            const cost = best_costs[j] + binCost(L, bin_meta_cost, bins[j].lower, bin.upper, c_count_i - c_counts[j], total_count_log2);
            if (cost < best_cost) {
                best_cost = cost;
                best_first = j;
            }
        }
        best_costs[i + 1] = best_cost;
        best_firsts[i] = @intCast(best_first);
    }
    return best_costs[bins.len];
}

/// The cost of keeping every histogram bin as it is, when none of them needs
/// offset bits; null otherwise.
fn trivialOffsetCost(comptime L: type, bins: []const HistogramBin(L), bin_meta_cost: f32, total_count_log2: f32) ?f32 {
    var cost: f32 = 0.0;
    for (bins) |bin| {
        if (bin.lower != bin.upper) return null;
        cost += binCost(L, bin_meta_cost, bin.lower, bin.upper, @intCast(bin.count), total_count_log2);
    }
    return cost;
}

const stack_bins_cap = 256;

/// Writes the groups of the chosen partitioning to the front of `groups` and
/// returns how many there are; `cost` gets its estimated size in bits.
fn choosePartitioning(comptime L: type, work_gpa: Allocator, bins: []const HistogramBin(L), ans_size_log: Bitlen, groups: []Group, cost: *f32) Allocator.Error!usize {
    const n = bins.len;
    const LowerT = if (L == u64) u64 else u32;
    // A register of lanes more than the bins need: `solvePartitioning`.
    var stack_c_counts: [stack_bins_cap + 1 + cost_lanes]u32 = undefined;
    var stack_best_costs: [stack_bins_cap + 1 + cost_lanes]f32 = undefined;
    var stack_best_firsts: [stack_bins_cap]u16 = undefined;
    var stack_lowers: [stack_bins_cap + cost_lanes]LowerT = undefined;

    const use_heap = n > stack_bins_cap;
    const c_counts_len = n + 1 + cost_lanes;
    const lowers_len = n + cost_lanes;
    const heap_raw = if (use_heap) blk: {
        const lowers_bytes = lowers_len * @sizeOf(LowerT);
        const c_counts_off = std.mem.alignForward(usize, lowers_bytes, @alignOf(u32));
        const best_costs_off = std.mem.alignForward(usize, c_counts_off + c_counts_len * @sizeOf(u32), @alignOf(f32));
        const best_firsts_off = std.mem.alignForward(usize, best_costs_off + c_counts_len * @sizeOf(f32), @alignOf(u16));
        break :blk try work_gpa.alignedAlloc(u8, .@"8", best_firsts_off + n * @sizeOf(u16));
    } else null;
    defer if (heap_raw) |buf| work_gpa.free(buf);

    const lowers: []LowerT = if (heap_raw) |buf|
        @as([*]LowerT, @ptrCast(@alignCast(buf.ptr)))[0..lowers_len]
    else
        stack_lowers[0..lowers_len];
    const c_counts: []u32 = if (heap_raw) |buf| blk: {
        const off = std.mem.alignForward(usize, lowers_len * @sizeOf(LowerT), @alignOf(u32));
        break :blk @as([*]u32, @ptrCast(@alignCast(buf.ptr + off)))[0..c_counts_len];
    } else stack_c_counts[0..c_counts_len];
    const best_costs: []f32 = if (heap_raw) |buf| blk: {
        const c_off = std.mem.alignForward(usize, lowers_len * @sizeOf(LowerT), @alignOf(u32));
        const off = std.mem.alignForward(usize, c_off + c_counts_len * @sizeOf(u32), @alignOf(f32));
        break :blk @as([*]f32, @ptrCast(@alignCast(buf.ptr + off)))[0..c_counts_len];
    } else stack_best_costs[0..c_counts_len];
    const best_firsts: []u16 = if (heap_raw) |buf| blk: {
        const c_off = std.mem.alignForward(usize, lowers_len * @sizeOf(LowerT), @alignOf(u32));
        const b_off = std.mem.alignForward(usize, c_off + c_counts_len * @sizeOf(u32), @alignOf(f32));
        const off = std.mem.alignForward(usize, b_off + c_counts_len * @sizeOf(f32), @alignOf(u16));
        break :blk @as([*]u16, @ptrCast(@alignCast(buf.ptr + off)))[0..n];
    } else stack_best_firsts[0..n];

    @memset(c_counts[n + 1 ..], 0);
    @memset(best_costs[n + 1 ..], 0.0);
    @memset(lowers[n..], 0);
    c_counts[0] = 0;
    for (bins, 0..) |bin, i| {
        c_counts[i + 1] = c_counts[i] + @as(u32, @intCast(bin.count));
        lowers[i] = bin.lower;
    }
    const total_count = c_counts[n];
    const total_count_f: f32 = @floatFromInt(total_count);
    const total_count_log2 = log2Approx(total_count_f);
    const bin_meta_cost: f32 = @floatFromInt(bin_meta.Bin(L).exactBitSize(ans_size_log));
    const best_cost = solvePartitioning(L, bins, c_counts, lowers, bin_meta_cost, total_count_log2, best_costs, best_firsts);

    const single_bin_cost = binCost(L, bin_meta_cost, bins[0].lower, bins[n - 1].upper, total_count, total_count_log2);
    if (single_bin_cost < best_cost + single_bin_speedup_worth_in_bits_per_num * total_count_f) {
        groups[0] = .{ .first = 0, .last = n - 1 };
        cost.* = single_bin_cost;
        return 1;
    }
    if (trivialOffsetCost(L, bins, bin_meta_cost, total_count_log2)) |trivial_cost| {
        if (trivial_cost < best_cost + trivial_offset_speedup_worth_in_bits_per_num * total_count_f) {
            for (groups[0..n], 0..) |*group, i| group.* = .{ .first = i, .last = i };
            cost.* = trivial_cost;
            return n;
        }
    }
    cost.* = best_cost;
    // Walk the choices back from the last bin, then put them in order.
    var n_groups: usize = 0;
    var last = n - 1;
    while (true) {
        const first = best_firsts[last];
        groups[n_groups] = .{ .first = first, .last = last };
        n_groups += 1;
        if (first == 0) break;
        last = first - 1;
    }
    std.mem.reverse(Group, groups[0..n_groups]);
    return n_groups;
}

/// Merges adjacent histogram bins into the bins to compress with. `bins`
/// must not be empty. The weights of the result are counts of latents. The
/// caller owns the result.
pub fn optimizeBins(comptime L: type, gpa: Allocator, bins: []const HistogramBin(L), ans_size_log: Bitlen) Allocator.Error![]BinCompressionInfo(L) {
    var cost: f32 = undefined;
    return optimizeBinsCosted(L, gpa, bins, ans_size_log, &cost);
}

/// `optimizeBins` that also gives the estimated size in bits of what it
/// chose, to compare proposals by.
pub fn optimizeBinsCosted(comptime L: type, gpa: Allocator, bins: []const HistogramBin(L), ans_size_log: Bitlen, cost: *f32) Allocator.Error![]BinCompressionInfo(L) {
    return optimizeBinsCostedInto(L, gpa, gpa, bins, ans_size_log, cost);
}

pub fn optimizeBinsCostedInto(comptime L: type, out_gpa: Allocator, work_gpa: Allocator, bins: []const HistogramBin(L), ans_size_log: Bitlen, cost: *f32) Allocator.Error![]BinCompressionInfo(L) {
    std.debug.assert(bins.len > 0);
    var stack_groups: [stack_bins_cap]Group = undefined;
    const heap_groups = if (bins.len > stack_bins_cap) try work_gpa.alloc(Group, bins.len) else null;
    defer if (heap_groups) |buf| work_gpa.free(buf);
    const groups = heap_groups orelse stack_groups[0..bins.len];
    const n_groups = try choosePartitioning(L, work_gpa, bins, ans_size_log, groups, cost);
    const infos = try out_gpa.alloc(BinCompressionInfo(L), n_groups);
    for (infos, groups[0..n_groups], 0..) |*info, group, symbol| {
        var count: usize = 0;
        for (bins[group.first .. group.last + 1]) |bin| count += bin.count;
        const lower = bins[group.first].lower;
        const upper = bins[group.last].upper;
        info.* = .{
            .weight = @intCast(count),
            .lower = lower,
            .upper = upper,
            .offset_bits = bits.bitsToEncodeOffset(L, upper - lower),
            .symbol = @intCast(symbol),
        };
    }
    return infos;
}

test "log2Approx is exact at powers of two, monotonic and close" {
    for (0..32) |exp| {
        const x: f32 = @floatFromInt(@as(u64, 1) << @intCast(exp));
        try std.testing.expectEqual(@as(f32, @floatFromInt(exp)), log2Approx(x));
    }
    var previous = -std.math.inf(f32);
    for (1..101) |i| {
        const x: f32 = @floatFromInt(i);
        const approx = log2Approx(x);
        try std.testing.expect(approx >= previous);
        try std.testing.expect(@abs(@log2(x) - approx) < 0.0076);
        previous = approx;
    }
}

test "binCost adds metadata, entropy and offset bits" {
    // 8 of 64 latents: 3 bits of entropy each; a range of 16 values: 4 bits.
    try std.testing.expectEqual(@as(f32, 10.0 + (3.0 + 4.0) * 8.0), binCost(u32, 10.0, 16, 31, 8, 6.0));
    try std.testing.expectEqual(@as(f32, 10.0), binCost(u8, 10.0, 7, 7, 64, 6.0));
}

test "trivialOffsetCost needs every bin to be a single value" {
    const B = HistogramBin(u32);
    try std.testing.expectEqual(@as(?f32, null), trivialOffsetCost(u32, &[_]B{ .{ .count = 4, .lower = 1, .upper = 1 }, .{ .count = 4, .lower = 2, .upper = 3 } }, 5.0, 3.0));
    try std.testing.expectEqual(@as(?f32, 2 * (5.0 + 1.0 * 4.0)), trivialOffsetCost(u32, &[_]B{ .{ .count = 4, .lower = 1, .upper = 1 }, .{ .count = 4, .lower = 9, .upper = 9 } }, 5.0, 3.0));
}

test "solvePartitioning chooses as the plain loop does, ties included" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x501e);
    const random = prng.random();
    inline for (.{ u16, u32, u64 }) |L| {
        for (0..60) |round| {
            const n = 1 + random.uintLessThan(usize, if (round < 20) 20 else 300);
            const bins = try gpa.alloc(HistogramBin(L), n);
            defer gpa.free(bins);
            // Some rounds of identical bins, whose groupings tie in cost.
            const alike = round % 3 == 0;
            const max_step: u64 = @min(@as(u64, std.math.maxInt(L)) / (2 * @as(u64, n) + 2), 1 << 40);
            var at: u64 = random.uintLessThan(u64, max_step);
            for (bins) |*b| {
                const width = if (alike) max_step / 4 else random.uintLessThan(u64, max_step / 2 + 1);
                b.* = .{ .count = if (alike) 64 else 1 + random.uintLessThan(usize, 5000), .lower = @intCast(at), .upper = @intCast(at + width) };
                at += width + 1 + (if (alike) 0 else random.uintLessThan(u64, max_step / 2 + 1));
            }
            const c_counts = try gpa.alloc(u32, n + 1 + cost_lanes);
            defer gpa.free(c_counts);
            @memset(c_counts, 0);
            for (bins, 0..) |b, i| c_counts[i + 1] = c_counts[i] + @as(u32, @intCast(b.count));
            const total_count_log2 = log2Approx(@floatFromInt(c_counts[n]));
            const meta: f32 = @floatFromInt(bin_meta.Bin(L).exactBitSize(10));
            const costs = try gpa.alloc(f32, n + 1 + cost_lanes);
            defer gpa.free(costs);
            @memset(costs, 0.0);
            const firsts = try gpa.alloc(u16, n);
            defer gpa.free(firsts);
            const LowerT = if (L == u64) u64 else u32;
            const lowers = try gpa.alloc(LowerT, n + cost_lanes);
            defer gpa.free(lowers);
            @memset(lowers, 0);
            for (bins, 0..) |b, i| lowers[i] = b.lower;
            const plain_costs = try gpa.alloc(f32, n + 1);
            defer gpa.free(plain_costs);
            const plain_firsts = try gpa.alloc(u16, n);
            defer gpa.free(plain_firsts);
            const got = solvePartitioning(L, bins, c_counts, lowers, meta, total_count_log2, costs, firsts);
            const want = solvePartitioningScalar(L, bins, c_counts, meta, total_count_log2, plain_costs, plain_firsts);
            try std.testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(got)));
            try std.testing.expectEqualSlices(u16, plain_firsts, firsts);
            for (plain_costs, costs[0 .. n + 1]) |a, b| try std.testing.expectEqual(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
        }
    }
}

test "offsetBitsU32Lanes matches scalar bitsToEncodeOffset on boundaries" {
    const edge_values = [_]u32{
        0,        1,         2,          3,          127,        128,        254,        255,
        256,      257,       511,        512,        0xFFFF,     0x10000,    0x7FFFFF,   0x800000,
        0xFFFFFF, 0x1000000, 0x7FFFFFFE, 0x7FFFFFFF, 0x80000000, 0x80000001, 0xFFFFFFFE, 0xFFFFFFFF,
    };
    const n = cost_lanes;
    var i: usize = 0;
    while (i < edge_values.len) : (i += n) {
        var v: [n]u32 = @splat(0);
        for (0..n) |k| v[k] = edge_values[(i + k) % edge_values.len];
        const got: [n]u32 = offsetBitsU32Lanes(n, v);
        for (0..n) |k| {
            try std.testing.expectEqual(bits.bitsToEncodeOffset(u32, v[k]), got[k]);
        }
    }
}
