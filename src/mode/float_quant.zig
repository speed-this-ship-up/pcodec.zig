//! FloatQuant mode: floats whose lowest `k` bits are almost always zero,
//! such as 32-bit floats stored in 64 bits. The primary latent holds the
//! ordered float shifted right by `k`, the secondary the dropped bits.

const std = @import("std");
const number = @import("../number.zig");
const simd = @import("../simd.zig");
const constants = @import("../constants.zig");
const Bitlen = constants.Bitlen;

/// Requires `0 < k <= precision bits`.
pub noinline fn split(comptime F: type, nums: []const F, k: Bitlen, primary: []number.Latent(F), secondary: []number.Latent(F)) void {
    const L = number.Latent(F);
    const shift: std.math.Log2Int(L) = @intCast(k);
    const low_mask = (@as(L, 1) << shift) - 1;
    var done: usize = 0;
    if (comptime if (F != f16) simd.lanes(L) else null) |lanes| {
        const V = @Vector(lanes, L);
        const shift_v: @Vector(lanes, std.math.Log2Int(L)) = @splat(shift);
        const mask_v: V = @splat(low_mask);
        while (done + lanes <= nums.len) : (done += lanes) {
            const nums_v = nums[done..][0..lanes].*;
            const raw: V = @bitCast(nums_v);
            const latent = number.toLatentOrderedVector(F, lanes, nums_v);
            primary[done..][0..lanes].* = latent >> shift_v;
            // For both positive (`latent == raw ^ mid`) and negative (`latent == ~raw`,
            // then `low_mask - low_bits`) floats, the low `k <= precision_bits` bits
            // equal `raw & low_mask`.
            secondary[done..][0..lanes].* = raw & mask_v;
        }
    }
    for (nums[done..], primary[done..nums.len], secondary[done..nums.len]) |num, *high, *low| {
        const raw: L = @bitCast(num);
        const latent = number.toLatentOrdered(F, num);
        high.* = latent >> shift;
        low.* = raw & low_mask;
    }
}

/// Requires `0 < k <= precision bits`. A secondary latent wider than `k`
/// bits, which only corrupt data has, decodes to garbage.
pub fn join(comptime F: type, k: Bitlen, primary: []const number.Latent(F), secondary: []const number.Latent(F), dst: []F) void {
    const L = number.Latent(F);
    const shift: std.math.Log2Int(L) = @intCast(k);
    // A float is non-negative exactly when its shifted latent reaches `mid >> shift`,
    // i.e. when `(high >> (@bitSizeOf(L) - 1 - shift)) != 0`. Using `== 0` instead
    // of `<` avoids emulated unsigned 64-bit comparison on AVX2.
    const sign_rshift: std.math.Log2Int(L) = @intCast(@bitSizeOf(L) - 1 - k);
    const sign_cutoff = number.mid(L) >> shift;
    const high_mask = ~((@as(L, 1) << shift) - 1);
    // The shifted primary and the low bits never overlap, so joining them is
    // an xor, and so are both remaining steps: un-flipping the low bits of a
    // negative float and undoing the ordered mapping.
    //   positive: (y << k | m) ^ mid
    //   negative: ~(y << k | (m ^ ~high_mask)) == (y << k) ^ m ^ high_mask
    var done: usize = 0;
    if (comptime F != f16 and aarch64.has_neon) {
        done = aarch64.floatQuantJoinNeonAsm(F, @intCast(k), primary.ptr, secondary.ptr, dst.ptr, dst.len);
    } else if (comptime simd.lanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        const shifts: @Vector(lanes, std.math.Log2Int(L)) = @splat(shift);
        const rshifts: @Vector(lanes, std.math.Log2Int(L)) = @splat(sign_rshift);
        const zero_v: V = @splat(0);
        const high_mask_v: V = @splat(high_mask);
        const mid_v: V = @splat(number.mid(L));
        while (done + lanes <= dst.len) : (done += lanes) {
            const highs: V = primary[done..][0..lanes].*;
            const lows: V = secondary[done..][0..lanes].*;
            const is_neg = (highs >> rshifts) == zero_v;
            const flips = @select(L, is_neg, high_mask_v, mid_v);
            dst[done..][0..lanes].* = @bitCast((highs << shifts) ^ lows ^ flips);
        }
    }
    for (primary[done..dst.len], secondary[done..dst.len], dst[done..]) |high, low, *num| {
        const flip = if (high < sign_cutoff) high_mask else number.mid(L);
        num.* = @bitCast((high << shift) ^ low ^ flip);
    }
}

// ── detection ───────────────────────────────────────────────────────────────

const Allocator = std.mem.Allocator;
const aarch64 = @import("../arch/aarch64.zig");
const entropy = @import("entropy.zig");
const sampling = @import("../compress/sampling.zig");

pub const Estimate = struct {
    /// The best count of quantized bits, 0 if quantization does not help.
    k: Bitlen,
    /// Bits saved on each number whose primary latent is infrequent.
    bits_saved: f64,
};

/// Picks `k` from a histogram where `at_least[k]` counts the samples with at
/// least `k` trailing zero bits. The function from `k` to bits saved may have
/// several local maxima; the first is taken, since later ones tend to make
/// the primary latent degenerate and easily memorized.
fn estimateFromHistogram(at_least: []const u32, sample_n: usize) Estimate {
    var best: Estimate = .{ .k = 0, .bits_saved = 0.0 };
    for (at_least[1..], 1..) |occurrences, k| {
        if (occurrences == 0) continue;
        // The worst case consistent with this frequency of exact
        // quantization: the low bits are zero that often and otherwise
        // uniform.
        const freq = @as(f64, @floatFromInt(occurrences)) / @as(f64, @floatFromInt(sample_n));
        const n_categories: f64 = @floatFromInt((@as(u64, 1) << @intCast(k)) - 1);
        const bits_saved = @as(f64, @floatFromInt(k)) - entropy.worstCaseCategoricalEntropy(freq, n_categories);
        if (!(bits_saved > best.bits_saved)) break;
        best = .{ .k = @intCast(k), .bits_saved = bits_saved };
    }
    return best;
}

/// Estimates how many low bits of the sampled floats are usually zero.
pub fn estimateBestK(comptime F: type, sample: []const F) Estimate {
    const helpers = number.Float(F);
    const precision_bits = helpers.precision_bits;
    // The significand comes last in the float layouts in use, so trailing
    // zero bits of the representation are trailing zeros of the significand.
    // 4-way scalar `@ctz` into 4 independent histograms avoids AVX2 emulated
    // vector `@ctz` and breaks store-to-load forwarding stalls on `hist[0]`.
    const hist_len = number.Float(f64).precision_bits + 1;
    var h0: [hist_len]u32 = @splat(0);
    var h1: [hist_len]u32 = @splat(0);
    var h2: [hist_len]u32 = @splat(0);
    var h3: [hist_len]u32 = @splat(0);
    var i: usize = 0;
    while (i + 4 <= sample.len) : (i += 4) {
        h0[@min(precision_bits, helpers.trailingZeros(sample[i + 0]))] += 1;
        h1[@min(precision_bits, helpers.trailingZeros(sample[i + 1]))] += 1;
        h2[@min(precision_bits, helpers.trailingZeros(sample[i + 2]))] += 1;
        h3[@min(precision_bits, helpers.trailingZeros(sample[i + 3]))] += 1;
    }
    var hist: [hist_len]u32 = undefined;
    for (0..precision_bits + 1) |idx| {
        hist[idx] = (h0[idx] + h1[idx]) + (h2[idx] + h3[idx]);
    }
    for (sample[i..]) |x| hist[@min(precision_bits, helpers.trailingZeros(x))] += 1;
    var at_least: u32 = 0;
    var k: usize = precision_bits + 1;
    while (k > 0) {
        k -= 1;
        at_least += hist[k];
        hist[k] = at_least;
    }
    return estimateFromHistogram(hist[0 .. precision_bits + 1], sample.len);
}

pub const Bid = struct {
    k: Bitlen,
    bits_saved_per_num: f64,
};

/// Proposes FloatQuant for a sample of floats, or null if it would not
/// clearly beat classic.
pub fn computeBid(comptime F: type, gpa: Allocator, sample: []const F) Allocator.Error!?Bid {
    var scratch: sampling.TallyScratch = .{};
    defer scratch.deinit(gpa);
    return computeBidWithScratch(F, gpa, &scratch, sample);
}

/// Like `computeBid`, reusing `scratch` across repeated bids.
pub noinline fn computeBidWithScratch(comptime F: type, gpa: Allocator, scratch: *sampling.TallyScratch, sample: []const F) Allocator.Error!?Bid {
    const L = number.Latent(F);
    const estimate = estimateBestK(F, sample);
    if (estimate.k == 0) return null;
    var stack_primaries: [256]L = undefined;
    const heap_primaries = if (sample.len > stack_primaries.len) try gpa.alloc(L, sample.len) else null;
    defer if (heap_primaries) |buf| gpa.free(buf);
    const primaries = heap_primaries orelse stack_primaries[0..sample.len];
    const shift: std.math.Log2Int(L) = @intCast(estimate.k);
    var done: usize = 0;
    if (comptime simd.lanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        const sh_v: @Vector(lanes, std.math.Log2Int(L)) = @splat(shift);
        while (done + lanes <= sample.len) : (done += lanes) {
            const raw: V = @bitCast(sample[done..][0..lanes].*);
            primaries[done..][0..lanes].* = raw >> sh_v;
        }
    }
    for (primaries[done..], sample[done..]) |*primary, x| primary.* = @as(L, @bitCast(x)) >> shift;
    const saved = try sampling.estBitsSavedPerNumWithScratch(L, gpa, scratch, primaries, .{ .constant = estimate.bits_saved });
    if (!(saved > constants.quant_required_bits_saved_per_num)) return null;
    return .{ .k = estimate.k, .bits_saved_per_num = saved };
}

test "estimateFromHistogram stops at the first local maximum" {
    // Every sample has at least 3 trailing zeros, a fifth has 4, none 5.
    const flat = estimateFromHistogram(&.{ 100, 100, 100, 100, 20, 0, 0 }, 100);
    try std.testing.expectEqual(@as(Bitlen, 3), flat.k);
    try std.testing.expectEqual(@as(f64, 3.0), flat.bits_saved);
    const none = estimateFromHistogram(&.{ 100, 0, 0 }, 100);
    try std.testing.expectEqual(@as(Bitlen, 0), none.k);
    try std.testing.expectEqual(@as(f64, 0.0), none.bits_saved);
}
