//! FloatMult mode: floats that are approximately multiples of a base, such
//! as decimal prices. The primary latent is the multiple (as an integer
//! float), the secondary the adjustment in units in the last place.

const std = @import("std");
const builtin = @import("builtin");
const number = @import("../number.zig");
const simd = @import("../simd.zig");
const aarch64 = @import("../arch/aarch64.zig");
const x86_64 = @import("../arch/x86_64.zig");
const center = @import("../delta/center.zig");

pub fn Config(comptime F: type) type {
    return struct {
        base: F,
        inv_base: F,

        pub fn fromBase(base: F) @This() {
            return .{ .base = base, .inv_base = 1.0 / base };
        }

        /// For a base the caller asks for, however small. Where its
        /// reciprocal overflows, the largest float stands in: an infinite
        /// one would turn every zero of the data into a NaN, zero times
        /// infinity, and the sign of a NaN made that way differs from one
        /// processor to another, so the same numbers would give different
        /// files. Which multiple a number gets is free: the adjustment
        /// makes up for it.
        pub fn fromRequestedBase(base: F) @This() {
            const largest = std.math.floatMax(F);
            return .{ .base = base, .inv_base = std.math.clamp(1.0 / base, -largest, largest) };
        }

        pub fn fromInvBase(inv_base: F) @This() {
            return .{ .base = 1.0 / inv_base, .inv_base = inv_base };
        }
    };
}

inline fn intFloatToLatentVector(comptime F: type, comptime lanes: comptime_int, x: @Vector(lanes, F)) @Vector(lanes, number.Latent(F)) {
    const L = number.Latent(F);
    const V = @Vector(lanes, L);
    const FV = @Vector(lanes, F);
    const helpers = number.Float(F);
    const sign_mask: V = @splat(number.mid(L));
    const raw: V = @bitCast(x);
    const magnitude: FV = @bitCast(raw & ~sign_mask);
    const abs_int: V = if (F == f32) blk: {
        const gpi: L = @as(L, 1) << @intCast(helpers.precision_bits + 1);
        const gpi_float: F = @floatFromInt(gpi);
        const gpi_bits: L = @bitCast(gpi_float);
        const is_small = magnitude < @as(FV, @splat(gpi_float));
        const safe_mag = @select(F, is_small, magnitude, @as(FV, @splat(0.0)));
        const small: V = @bitCast(@as(@Vector(lanes, i32), @intFromFloat(safe_mag)));
        const big = @as(V, @splat(gpi)) +% (@as(V, @bitCast(magnitude)) -% @as(V, @splat(gpi_bits)));
        break :blk @select(L, is_small, small, big);
    } else if (comptime x86_64.has_avx512dq or builtin.cpu.arch.isAARCH64()) blk: {
        const gpi: L = @as(L, 1) << @intCast(helpers.precision_bits + 1);
        const gpi_float: F = @floatFromInt(gpi);
        const gpi_bits: L = @bitCast(gpi_float);
        const is_small = magnitude < @as(FV, @splat(gpi_float));
        const safe_mag = @select(F, is_small, magnitude, @as(FV, @splat(0.0)));
        const small: V = @intFromFloat(safe_mag);
        const big = @as(V, @splat(gpi)) +% (@as(V, @bitCast(magnitude)) -% @as(V, @splat(gpi_bits)));
        break :blk @select(L, is_small, small, big);
    } else blk: {
        // Every integer float below 2^52 becomes bits directly by adding 2^52;
        // at or above 2^52, `toBits(mag)` already advances linearly by integer steps.
        const two_pow_52_u: L = 1 << 52;
        const two_pow_52_f: F = 4503599627370496.0;
        const two_pow_52_bits: L = @bitCast(two_pow_52_f);
        const is_small = magnitude < @as(FV, @splat(two_pow_52_f));
        if (@reduce(.And, is_small)) {
            const sum_bits: V = @bitCast(magnitude + @as(FV, @splat(two_pow_52_f)));
            break :blk sum_bits & @as(V, @splat(two_pow_52_u - 1));
        }
        const safe_mag = @select(F, is_small, magnitude, @as(FV, @splat(0.0)));
        const sum_bits: V = @bitCast(safe_mag + @as(FV, @splat(two_pow_52_f)));
        const small = sum_bits & @as(V, @splat(two_pow_52_u - 1));
        const big = @as(V, @splat(two_pow_52_u)) +% (@as(V, @bitCast(magnitude)) -% @as(V, @splat(two_pow_52_bits)));
        break :blk @select(L, is_small, small, big);
    };
    const is_pos = (raw & sign_mask) == @as(V, @splat(0));
    const one: V = @splat(1);
    return @select(L, is_pos, sign_mask +% abs_int, (sign_mask -% one) -% abs_int);
}

pub noinline fn split(comptime F: type, nums: []const F, config: Config(F), primary: []number.Latent(F), secondary: []number.Latent(F)) void {
    const L = number.Latent(F);
    const helpers = number.Float(F);
    var done: usize = 0;
    if (comptime F != f16 and aarch64.has_neon) {
        done = aarch64.floatMultSplitNeonAsm(F, config.base, config.inv_base, nums.ptr, primary.ptr, secondary.ptr, nums.len);
    } else if (comptime vectorLen(F)) |lanes| {
        const V = @Vector(lanes, L);
        const FV = @Vector(lanes, F);
        const inv_base_v: FV = @splat(config.inv_base);
        const base_v: FV = @splat(config.base);
        const mid_v: V = @splat(number.mid(L));
        while (done + lanes <= nums.len) : (done += lanes) {
            const num_v: FV = nums[done..][0..lanes].*;
            const mult = @round(num_v * inv_base_v);
            primary[done..][0..lanes].* = intFloatToLatentVector(F, lanes, mult);
            const approx = number.toLatentOrderedVector(F, lanes, mult * base_v);
            const exact = number.toLatentOrderedVector(F, lanes, num_v);
            secondary[done..][0..lanes].* = (exact -% approx) +% mid_v;
        }
    }
    for (nums[done..], primary[done..nums.len], secondary[done..nums.len]) |num, *mult_latent, *adj| {
        const mult = @round(num * config.inv_base);
        mult_latent.* = helpers.intFloatToLatent(mult);
        // The adjustment is a signed count of units in the last place;
        // centering puts zero in the middle of the latent range.
        const approx = number.toLatentOrdered(F, mult * config.base);
        adj.* = center.toggle(L, number.toLatentOrdered(F, num) -% approx);
    }
}

/// The multiplication must be a single correctly rounded IEEE operation, as
/// it is in every encoder: no fused multiply-add, no extended precision.
pub fn join(comptime F: type, base: F, primary: []const number.Latent(F), secondary: []const number.Latent(F), dst: []F) void {
    var done: usize = 0;
    if (comptime vectorLen(F)) |lanes| {
        while (done + lanes <= dst.len) : (done += lanes) {
            dst[done..][0..lanes].* = joinVector(F, lanes, base, primary[done..][0..lanes].*, secondary[done..][0..lanes].*);
        }
    }
    for (primary[done..dst.len], secondary[done..dst.len], dst[done..]) |mult_latent, adj, *num| {
        num.* = joinOne(F, base, mult_latent, adj);
    }
}

/// `join` when every secondary latent is `number.mid(Latent(F))` (zero
/// adjustment): skips reading `secondary` and skips the ordered-latent
/// roundtrip, which is bit-for-bit the identity.
pub fn joinNoAdj(comptime F: type, base: F, primary: []const number.Latent(F), dst: []F) void {
    var done: usize = 0;
    const vec_lanes: ?comptime_int = comptime blk: {
        if (F == f16 or builtin.cpu.arch.isArm() or builtin.cpu.arch.isThumb()) break :blk null;
        if (builtin.cpu.arch.isAARCH64() and F == f64) break :blk 2;
        break :blk simd.lanes(number.Latent(F));
    };
    if (comptime vec_lanes) |lanes| {
        const base_v: @Vector(lanes, F) = @splat(base);
        while (done + lanes <= dst.len) : (done += lanes) {
            dst[done..][0..lanes].* = intFloatFromLatentVector(F, lanes, primary[done..][0..lanes].*) * base_v;
        }
    }
    for (primary[done..dst.len], dst[done..]) |mult_latent, *num| {
        num.* = joinOneNoAdj(F, base, mult_latent);
    }
}

inline fn joinOneNoAdj(comptime F: type, base: F, mult_latent: number.Latent(F)) F {
    const L = number.Latent(F);
    const top = @bitSizeOf(L) - 1;
    const sign: L = number.mid(L);
    const exact_end = @as(L, 1) << @intCast(number.Float(F).precision_bits + 1);
    const S = @Int(.signed, @bitSizeOf(L));
    const negative = ~@as(L, @bitCast(@as(S, @bitCast(mult_latent)) >> top));
    const magnitude = (mult_latent ^ negative) & (sign - 1);
    if (magnitude >= exact_end) {
        @branchHint(.unlikely);
        return number.Float(F).intFloatFromLatent(mult_latent) * base;
    }
    const product: L = @bitCast(@as(F, @floatFromInt(magnitude)) * base);
    return @bitCast(product ^ (negative & sign));
}

/// How many floats the explicit vector path handles at once, or null to use
/// the scalar path only: for `f16`, which vector registers do not convert
/// to, for `f64` on AArch64, where a vector holds only two (see
/// `simd.lanes`) and `joinOne` is more than twice as fast, and on 32-bit
/// Arm, whose NEON flushes subnormal numbers to zero: a product there that
/// should be subnormal, as with a subnormal base, would come out zero. Its
/// scalar floating-point unit keeps them.
fn vectorLen(comptime F: type) ?comptime_int {
    if (F == f16) return null;
    if (builtin.cpu.arch.isArm() or builtin.cpu.arch.isThumb()) return null;
    return simd.lanes(number.Latent(F));
}

/// The join of one number, bit for bit `joinFormula` for every base a file
/// can hold (finite and not zero, see `Mode.isValidFor`), arranged so that a
/// value crosses from the integer registers to the floating-point ones and
/// back only once: the conversion and the multiplication are the only
/// floating-point steps, and everything about signs is integer arithmetic.
///
/// The sign of the multiple is put onto the product, not onto the multiple.
/// That is the same: a multiplication xors the signs of its operands and
/// rounds the magnitude alike for both signs. It holds for multiples that
/// are exact integers, which is all of them in honest data; the others take
/// the formula as it stands.
inline fn joinOne(comptime F: type, base: F, mult_latent: number.Latent(F), adj: number.Latent(F)) F {
    const L = number.Latent(F);
    const top = @bitSizeOf(L) - 1;
    const sign: L = number.mid(L);
    // The integers up to here are floats one for one.
    const exact_end = @as(L, 1) << @intCast(number.Float(F).precision_bits + 1);
    // All ones for a negative multiple: the top bit of its latent is clear.
    const negative = ~(@as(L, 0) -% (mult_latent >> top));
    const magnitude = (mult_latent ^ negative) & (sign - 1);
    if (magnitude >= exact_end) {
        // Out of line, and a branch on purpose: multiples this large are
        // rare, and as a selection both results would have to cross
        // between the register files for every number.
        @branchHint(.unlikely);
        return joinHuge(F, base, mult_latent, adj);
    }
    const product: L = @bitCast(@as(F, @floatFromInt(magnitude)) * base);
    const unadjusted = product ^ (negative & sign);
    // To the ordered latent, the adjustment, and back.
    const ordered = unadjusted ^ ((@as(L, 0) -% (unadjusted >> top)) | sign);
    const adjusted = ordered +% adj +% sign;
    return @bitCast(adjusted ^ (~(@as(L, 0) -% (adjusted >> top)) | sign));
}

noinline fn joinHuge(comptime F: type, base: F, mult_latent: number.Latent(F), adj: number.Latent(F)) F {
    @branchHint(.cold);
    return joinFormula(F, base, mult_latent, adj);
}

/// The join of one number as the format defines it.
fn joinFormula(comptime F: type, base: F, mult_latent: number.Latent(F), adj: number.Latent(F)) F {
    const L = number.Latent(F);
    const unadjusted = number.Float(F).intFloatFromLatent(mult_latent) * base;
    return number.fromLatentOrdered(F, center.toggle(L, number.toLatentOrdered(F, unadjusted) +% adj));
}

test "joinOne is bit for bit the formula, special values included" {
    inline for (.{ f16, f32, f64 }) |F| {
        const L = number.Latent(F);
        const helpers = number.Float(F);
        var prng: std.Random.DefaultPrng = .init(0x10e + @bitSizeOf(F));
        const random = prng.random();
        const exact_end = @as(L, 1) << @intCast(helpers.precision_bits + 1);
        const inf_bits: L = @bitCast(std.math.inf(F));
        // Multiples around zero, around the last exact integer, and with the
        // bits of infinities and NaNs; of both signs.
        const magnitudes = [_]L{ 0, 1, 2, 3, 1000, exact_end - 1, exact_end, exact_end + 1, inf_bits, inf_bits + 1, number.mid(L) - 1 };
        const bases = [_]F{ 0.01, -0.01, 1.0, 3.0, std.math.floatMin(F), std.math.floatMax(F), 1.0e-3 };
        for (bases) |base| {
            for (0..4000) |round| {
                // A latent is the middle plus the magnitude, or mirrored
                // below the middle for a negative multiple.
                const magnitude = if (round < 2 * magnitudes.len) magnitudes[round / 2] else random.int(L) % 5000;
                const mult = if (round >= 4 * magnitudes.len and round % 5 == 0)
                    random.int(L)
                else if (round % 2 == 0)
                    number.mid(L) +% magnitude
                else
                    number.mid(L) -% 1 -% magnitude;
                const adj = if (round % 3 == 0) random.int(L) else number.mid(L) +% (random.int(L) % 16) -% 8;
                const expected: L = @bitCast(joinFormula(F, base, mult, adj));
                const actual: L = @bitCast(joinOne(F, base, mult, adj));
                try std.testing.expectEqual(expected, actual);
            }
        }
    }
}

/// `joinVector` on `lanes` numbers at once; bit for bit the scalar formula.
inline fn joinVector(comptime F: type, comptime lanes: comptime_int, base: F, mult_latents: @Vector(lanes, number.Latent(F)), adjs: @Vector(lanes, number.Latent(F))) @Vector(lanes, F) {
    const L = number.Latent(F);
    const V = @Vector(lanes, L);
    const top_shift: @Vector(lanes, std.math.Log2Int(L)) = @splat(@bitSizeOf(L) - 1);
    const sign: V = @splat(number.mid(L));
    const zero: V = @splat(0);

    const unadjusted = intFloatFromLatentVector(F, lanes, mult_latents) * @as(@Vector(lanes, F), @splat(base));
    // To the ordered latent: flip everything if negative, else the sign.
    const raw: V = @bitCast(unadjusted);
    const ordered = raw ^ ((zero -% (raw >> top_shift)) | sign);
    const adjusted = ordered +% adjs +% sign;
    // And back.
    return @bitCast(adjusted ^ (~(zero -% (adjusted >> top_shift)) | sign));
}

/// `number.Float(F).intFloatFromLatent` on a vector.
inline fn intFloatFromLatentVector(comptime F: type, comptime lanes: comptime_int, latents: @Vector(lanes, number.Latent(F))) @Vector(lanes, F) {
    const L = number.Latent(F);
    const S = @Int(.signed, @bitSizeOf(L));
    const V = @Vector(lanes, L);
    const SV = @Vector(lanes, S);
    const helpers = number.Float(F);
    const top_shift: @Vector(lanes, std.math.Log2Int(L)) = @splat(@bitSizeOf(L) - 1);
    const sign: V = @splat(number.mid(L));
    const gpi: L = @as(L, 1) << @intCast(helpers.precision_bits + 1);
    const gpi_bits_offset: L = @as(L, @bitCast(@as(F, @floatFromInt(gpi)))) -% gpi;

    const neg = ~@as(V, @bitCast(@as(SV, @bitCast(latents)) >> top_shift));
    const abs_int = (latents ^ neg) & @as(V, @splat(number.mid(L) - 1));
    if (comptime F == f64 and !x86_64.has_avx512dq and !builtin.cpu.arch.isAARCH64()) {
        // Common case: every lane is below 2^52 (1-uop vptest on AVX2).
        // Avoids bit-52 selection, the `big` path, and emulated unsigned 64-bit `<`.
        const high_bits = abs_int & @as(V, @splat(~@as(u64, (1 << 52) - 1)));
        if (@reduce(.Or, high_bits) == 0) {
            const two_pow_52_bits: u64 = @bitCast(@as(f64, 4503599627370496.0));
            const small_f = @as(@Vector(lanes, f64), @bitCast(abs_int | @as(V, @splat(two_pow_52_bits)))) - @as(@Vector(lanes, f64), @splat(4503599627370496.0));
            const small_bits: V = @bitCast(small_f);
            return @bitCast(small_bits | (neg & sign));
        }
    }
    const small: V = @bitCast(exactFloatFromSmallInt(F, lanes, abs_int));
    const big = abs_int +% @as(V, @splat(gpi_bits_offset));
    const abs_bits = @select(L, abs_int < @as(V, @splat(gpi)), small, big);
    return @bitCast(abs_bits | (neg & sign));
}

/// Converts integers below `2^(precision bits + 1)` to floats, exactly.
/// Larger inputs give unspecified values, which the caller discards.
inline fn exactFloatFromSmallInt(comptime F: type, comptime lanes: comptime_int, ints: @Vector(lanes, number.Latent(F))) @Vector(lanes, F) {
    if (F == f32) {
        // Below 2^31 the signed conversion, which AVX2 has, is the same.
        const signed: @Vector(lanes, i32) = @bitCast(ints);
        return @floatFromInt(signed);
    }
    if (comptime x86_64.has_avx512dq or builtin.cpu.arch.isAARCH64()) {
        return @floatFromInt(ints);
    }
    // There is no vector conversion from 64-bit integers before AVX-512.
    // Setting the exponent of 2^52 over the low 52 bits makes the double
    // 2^52 + low, and subtracting 2^52 leaves `low` exactly. Bit 52, the only
    // one left below 2^53, is added back as 2^52 or 0; the sum is exact.
    const V = @Vector(lanes, u64);
    const two_pow_52_bits: u64 = @bitCast(@as(f64, 4503599627370496.0));
    const low = ints & @as(V, @splat((1 << 52) - 1));
    const low_float = @as(@Vector(lanes, f64), @bitCast(low | @as(V, @splat(two_pow_52_bits)))) - @as(@Vector(lanes, f64), @splat(4503599627370496.0));
    const has_bit_52 = (ints & @as(V, @splat(1 << 52))) != @as(V, @splat(0));
    const bit_52_float: @Vector(lanes, f64) = @bitCast(@select(u64, has_bit_52, @as(V, @splat(two_pow_52_bits)), @as(V, @splat(0))));
    return low_float + bit_52_float;
}

// ── detection ───────────────────────────────────────────────────────────────
//
// Finding a base such that the floats are approximately `mult * base` is
// harder than for integers: every float is a multiple of some tiny base. We
// model each number as a multiple of the base perturbed by floating point
// error, try three ways of proposing a base, and keep the one that saves the
// most bits on the sample.

const Allocator = std.mem.Allocator;
const constants = @import("../constants.zig");
const int_mult = @import("int_mult.zig");
const sampling = @import("../compress/sampling.zig");
const sort_utils = @import("../compress/sort_utils.zig");
const Bitlen = constants.Bitlen;

const required_precision_bits = 6;
const snap_threshold_absolute = 0.02;
const snap_threshold_decimal_relative = 0.01;
const interesting_trailing_zeros = 5;
const required_trailing_zeros_frequency = 0.5;
const required_power_of_ten_frequency = 0.5;
const required_gcd_pair_frequency = 0.001;
const power_of_ten_max_sample_n = 200;
const power_of_ten_p_value = 0.01;

/// `base^exponent` by repeated squaring, the way the reference computes
/// integer powers; exact whenever the result is representable.
fn powi(base: f64, exponent: i32) f64 {
    var remaining: u32 = @abs(exponent);
    var factor = base;
    var result: f64 = 1.0;
    while (true) {
        if (remaining & 1 != 0) result *= factor;
        remaining >>= 1;
        if (remaining == 0) break;
        factor *= factor;
    }
    return if (exponent < 0) 1.0 / result else result;
}

fn insignificantFloatTo(comptime F: type, x: F) F {
    const helpers = number.Float(F);
    const spare_bits: i32 = @intCast(helpers.precision_bits -| required_precision_bits);
    return x * helpers.exp2(-spare_bits);
}

fn isApproxZero(comptime F: type, small: F, big: F) bool {
    return small <= insignificantFloatTo(F, big);
}

/// The approximate GCD of two positive floats by the Euclidean algorithm
/// with error tracking, or null when the remainders drown in rounding error
/// before a common divisor emerges.
fn approxPairGcd(comptime F: type, greater: F, lesser: F) ?F {
    const helpers = number.Float(F);
    const spare_bits: i32 = @intCast(helpers.precision_bits -| required_precision_bits);
    const insig_scale = comptime helpers.exp2(-spare_bits);
    const machine_eps = comptime helpers.exp2(-@as(i32, @intCast(helpers.precision_bits)));
    const small_remainder = comptime helpers.exp2(-16);
    const imprecision = comptime helpers.exp2(required_precision_bits);
    const zero_thresh = greater * insig_scale;
    if (lesser <= zero_thresh or lesser == greater) return null;
    const Term = struct { value: F, err: F };
    var big: Term = .{ .value = greater, .err = 0.0 };
    var small: Term = .{ .value = lesser, .err = 0.0 };
    while (true) {
        const previous = big.value;
        const ratio = @round(big.value / small.value);
        big.err += ratio * small.err + big.value * machine_eps;
        big.value = @abs(big.value - ratio * small.value);
        if (big.value <= previous * small_remainder or big.value <= big.err) return small.value;
        if (big.value <= zero_thresh or big.value <= big.err * imprecision) return null;
        std.mem.swap(Term, &big, &small);
    }
}

/// Evaluates 4 independent pairs in parallel to hide `fdiv` latency (12+ cycles).
fn approxPairGcd4(comptime F: type, a: [4]F, b: [4]F) [4]?F {
    const helpers = number.Float(F);
    const spare_bits: i32 = @intCast(helpers.precision_bits -| required_precision_bits);
    const insig_scale = comptime helpers.exp2(-spare_bits);
    const machine_eps = comptime helpers.exp2(-@as(i32, @intCast(helpers.precision_bits)));
    const small_remainder = comptime helpers.exp2(-16);
    const imprecision = comptime helpers.exp2(required_precision_bits);

    var big_v: [4]F = undefined;
    var big_e: [4]F = @splat(0.0);
    var small_v: [4]F = undefined;
    var small_e: [4]F = @splat(0.0);
    var zero_thresh: [4]F = undefined;
    var out: [4]?F = @splat(null);
    var active: u4 = 0;

    inline for (0..4) |k| {
        const g = @max(a[k], b[k]);
        const l = @min(a[k], b[k]);
        const zt = g * insig_scale;
        big_v[k] = g;
        small_v[k] = l;
        zero_thresh[k] = zt;
        if (!(l <= zt or l == g)) active |= @as(u4, 1) << k;
    }

    while (active != 0) {
        inline for (0..4) |k| {
            if ((active & (@as(u4, 1) << k)) != 0) {
                const previous = big_v[k];
                const ratio = @round(big_v[k] / small_v[k]);
                big_e[k] += ratio * small_e[k] + big_v[k] * machine_eps;
                big_v[k] = @abs(big_v[k] - ratio * small_v[k]);
                if (big_v[k] <= previous * small_remainder or big_v[k] <= big_e[k]) {
                    out[k] = small_v[k];
                    active &= ~(@as(u4, 1) << k);
                } else if (big_v[k] <= zero_thresh[k] or big_v[k] <= big_e[k] * imprecision) {
                    active &= ~(@as(u4, 1) << k);
                } else {
                    std.mem.swap(F, &big_v[k], &small_v[k]);
                    std.mem.swap(F, &big_e[k], &small_e[k]);
                }
            }
        }
    }
    return out;
}

/// Decimal data: tries bases 10^-k from the coarsest that the Euclidean
/// method cannot find down to machine precision.
fn chooseConfigByPowersOfTen(comptime F: type, sample: []const F) ?Config(F) {
    const precision: f64 = @floatFromInt(number.Float(F).precision_bits);
    var nonzero: [power_of_ten_max_sample_n]F = undefined;
    var n: usize = 0;
    for (sample) |x| {
        if (x == 0.0) continue;
        nonzero[n] = x;
        n += 1;
        if (n == nonzero.len) break;
    }
    if (n < sampling.min_sample) return null;

    const typical: f64 = sort_utils.choosePivot(F, nonzero[0..n]);
    const typical_log10 = number.saturatingIntFromFloat(i32, @log10(typical));
    const log10_2: f64 = std.math.log10(2.0);
    // +1 to the minimum because machine epsilon itself is useless, +1 to the
    // maximum in case the typical number is smaller than usual.
    const min_log = @min(typical_log10 -| @as(i32, @intFromFloat(precision * log10_2)) +| 1, -1);
    const max_log = @min(typical_log10 -| @as(i32, @intFromFloat(precision * log10_2 / 2.0)) +| 1, -1);
    const threshold: F = @floatCast(@as(f64, power_of_ten_p_value));
    const lanes = comptime if (F != f16) (simd.registerLanes(number.Latent(F)) orelse 4) else 4;
    var log = max_log;
    while (log >= min_log) : (log -= 1) {
        const inv_base: F = @floatCast(powi(10.0, -log));
        var amenable_n: usize = 0;
        var idx: usize = 0;
        if (comptime F != f16) {
            const FV = @Vector(lanes, F);
            const inv_v: FV = @splat(inv_base);
            const thresh_v: FV = @splat(threshold);
            var vec_cnt: @Vector(lanes, u32) = @splat(0);
            while (idx + lanes <= n) : (idx += lanes) {
                const xv: FV = nonzero[idx..][0..lanes].*;
                const mult = xv * inv_v;
                const ok = @abs(mult - @round(mult)) < thresh_v;
                vec_cnt += @intCast(@intFromBool(ok));
            }
            amenable_n = @reduce(.Add, vec_cnt);
        }
        for (nonzero[idx..n]) |x| {
            const mult = x * inv_base;
            amenable_n += @intFromBool(@abs(mult - @round(mult)) < threshold);
        }
        const required = @as(f64, @floatFromInt(n)) * required_power_of_ten_frequency;
        if (@as(f64, @floatFromInt(amenable_n)) >= required) return .fromInvBase(inv_base);
    }
    return null;
}

/// The greatest `k` such that `2^k` divides the float exactly, given its
/// exponent and its count of trailing zero bits.
fn powerOf2Divisor(comptime F: type, x: F) i32 {
    const helpers = number.Float(F);
    const fractional_bits = helpers.precision_bits -| helpers.trailingZeros(x);
    return helpers.exponent(x) - @as(i32, @intCast(fractional_bits));
}

/// Floats that are integers times a power of two: converts them to integers
/// and reuses the integer base detection.
fn chooseConfigByTrailingZeros(comptime F: type, gpa: Allocator, sample: []const F) Allocator.Error!?Config(F) {
    const helpers = number.Float(F);
    const L = number.Latent(F);
    const latent_bits: i32 = @bitSizeOf(L);
    var k: i32 = std.math.maxInt(i32);
    var count: usize = 0;
    for (sample) |x| {
        if (x == 0.0 or helpers.trailingZeros(x) < interesting_trailing_zeros) continue;
        k = @min(k, powerOf2Divisor(F, x));
        count += 1;
    }
    const half: usize = @intFromFloat(@ceil(@as(f64, @floatFromInt(sample.len)) * required_trailing_zeros_frequency));
    const required = @max(half, sampling.min_sample);
    if (count < required) return null;

    var ints: std.ArrayList(L) = try .initCapacity(gpa, sample.len);
    defer ints.deinit(gpa);
    const lshift: std.math.Log2Int(L) = @intCast(@bitSizeOf(L) - helpers.precision_bits - 1);
    for (sample) |x| {
        const exponent = helpers.exponent(x);
        if (powerOf2Divisor(F, x) < k or exponent >= k + latent_bits) continue;
        // The significand with its leading one made explicit, as an integer
        // multiple of 2^k.
        const rshift: std.math.Log2Int(L) = @intCast(latent_bits - 1 - (exponent - k));
        ints.appendAssumeCapacity(((helpers.toBits(x) << lshift) | number.mid(L)) >> rshift);
    }
    if (ints.items.len < required) return null;
    const candidate = try int_mult.chooseCandidateBase(L, gpa, ints.items);
    const int_base: L = if (candidate) |c| c.base else 1;
    return Config(F).fromBase(helpers.fromLatentNumerical(int_base) * helpers.exp2(k));
}

fn selectNth(comptime T: type, slice: []T, target: usize) void {
    var lo: usize = 0;
    var hi: usize = slice.len;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (slice[mid] < slice[lo]) std.mem.swap(T, &slice[lo], &slice[mid]);
        if (slice[hi - 1] < slice[lo]) std.mem.swap(T, &slice[lo], &slice[hi - 1]);
        if (slice[hi - 1] < slice[mid]) std.mem.swap(T, &slice[mid], &slice[hi - 1]);
        const pivot = slice[mid];
        var lt: usize = lo;
        var gt: usize = hi;
        var cur: usize = lo;
        while (cur < gt) {
            if (slice[cur] < pivot) {
                std.mem.swap(T, &slice[lt], &slice[cur]);
                lt += 1;
                cur += 1;
            } else if (slice[cur] > pivot) {
                gt -= 1;
                std.mem.swap(T, &slice[cur], &slice[gt]);
            } else {
                cur += 1;
            }
        }
        if (target < lt) {
            hi = lt;
        } else if (target >= gt) {
            lo = gt;
        } else {
            return;
        }
    }
}

/// The GCD shared by many pairs of the sample, if any.
fn approxSampleGcdEuclidean(comptime F: type, gpa: Allocator, sample: []const F) Allocator.Error!?F {
    var gcds: std.ArrayList(F) = try .initCapacity(gpa, sample.len / 2);
    defer gcds.deinit(gpa);
    var i: usize = 0;
    while (i + 8 <= sample.len) : (i += 8) {
        const res = approxPairGcd4(
            F,
            .{ sample[i + 0], sample[i + 2], sample[i + 4], sample[i + 6] },
            .{ sample[i + 1], sample[i + 3], sample[i + 5], sample[i + 7] },
        );
        inline for (res) |maybe| {
            if (maybe) |gcd| gcds.appendAssumeCapacity(gcd);
        }
    }
    while (i + 1 < sample.len) : (i += 2) {
        const a = sample[i];
        const b = sample[i + 1];
        if (approxPairGcd(F, @max(a, b), @min(a, b))) |gcd| gcds.appendAssumeCapacity(gcd);
    }
    const sample_n: f64 = @floatFromInt(sample.len);
    const required: usize = 1 + @as(usize, @intFromFloat(@ceil(sample_n * required_gcd_pair_frequency)));
    if (gcds.items.len < required) return null;

    const tolerance: F = @floatCast(@as(f64, 0.01));
    const gcd_n: f64 = @floatFromInt(gcds.items.len);
    var start: usize = 0;
    // A few GCDs around the middle are checked for showing up often enough.
    for ([_]f64{ 0.1, 0.3, 0.5 }) |percentile| {
        const idx: usize = @intFromFloat(percentile * gcd_n);
        if (idx >= start) {
            selectNth(F, gcds.items[start..], idx - start);
            start = idx + 1;
        }
        const candidate = gcds.items[idx];
        var similar_n: usize = 0;
        for (gcds.items) |gcd| similar_n += @intFromBool(@abs(gcd - candidate) < tolerance * candidate);
        if (similar_n >= required) return candidate;
    }
    return null;
}

/// Adjusts the base to minimize the average deviation of the sample from its
/// multiples, holding the multiples fixed and weighting small ones more.
fn centerSampleBase(comptime F: type, base: F, sample: []const F) F {
    const helpers = number.Float(F);
    const precision: i32 = @intCast(helpers.precision_bits);
    const inv_base = 1.0 / base;
    var tweak_sum: F = 0.0;
    var tweak_weight: F = 0.0;
    for (sample) |x| {
        const mult = @round(x * inv_base);
        const mult_exponent = helpers.exponent(mult);
        if (mult == 0.0 or mult_exponent < 0 or mult_exponent >= precision) continue;
        const overshoot = mult * base - x;
        const weight: F = @floatFromInt(precision - mult_exponent);
        tweak_sum += weight * (overshoot / mult);
        tweak_weight += weight;
    }
    // No usable multiple: the base stays as it is rather than turning NaN.
    if (tweak_weight == 0.0) return base;
    return base - tweak_sum / tweak_weight;
}

/// Prefers a base whose reciprocal is an integer or a power of ten when the
/// estimate is close to one: real data is far more often such a base.
fn snapToIntReciprocal(comptime F: type, base: F) Config(F) {
    const inv_base = 1.0 / base;
    const round_inv_base = @round(inv_base);
    const log10_exp = @round(@log10(@as(f64, inv_base)));
    const decimal_inv_base: F = @floatCast(if (@abs(log10_exp) <= 308.0)
        powi(10.0, @intFromFloat(log10_exp))
    else
        std.math.pow(f64, 10.0, log10_exp));
    if (round_inv_base >= 1.0 and @abs(inv_base - round_inv_base) < @as(F, @floatCast(@as(f64, snap_threshold_absolute)))) {
        return .fromInvBase(round_inv_base);
    }
    if (@abs(inv_base - decimal_inv_base) / inv_base < @as(F, @floatCast(@as(f64, snap_threshold_decimal_relative)))) {
        return .fromInvBase(decimal_inv_base);
    }
    return .fromBase(base);
}

fn chooseConfigByEuclidean(comptime F: type, gpa: Allocator, sample: []const F) Allocator.Error!?Config(F) {
    const gcd = try approxSampleGcdEuclidean(F, gpa, sample) orelse return null;
    return snapToIntReciprocal(F, centerSampleBase(F, gcd, sample));
}

fn isUsable(comptime F: type, config: Config(F)) bool {
    return std.math.isFinite(config.base) and std.math.isFinite(config.inv_base) and config.base != 0.0;
}

/// The bits per number the config saves over classic on the sample, or null
/// if that is too little.
fn bitsSavedPerNumOverClassic(comptime F: type, gpa: Allocator, config: Config(F), sample: []const F) Allocator.Error!?f64 {
    const L = number.Latent(F);
    const primaries = try gpa.alloc(L, sample.len);
    defer gpa.free(primaries);
    const bits_saved = try gpa.alloc(f64, sample.len);
    defer gpa.free(bits_saved);
    var scratch: sampling.TallyScratch = .{};
    defer scratch.deinit(gpa);
    return bitsSavedPerNumOverClassicWithBuffers(F, gpa, &scratch, config, sample, primaries, bits_saved);
}

fn bitsSavedPerNumOverClassicWithBuffers(
    comptime F: type,
    gpa: Allocator,
    scratch: *sampling.TallyScratch,
    config: Config(F),
    sample: []const F,
    primaries: []number.Latent(F),
    bits_saved: []f64,
) Allocator.Error!?f64 {
    const helpers = number.Float(F);
    const L = number.Latent(F);
    var i: usize = 0;
    if (comptime vectorLen(F)) |lanes| {
        const V = @Vector(lanes, L);
        const FV = @Vector(lanes, F);
        const inv_base_v: FV = @splat(config.inv_base);
        const base_v: FV = @splat(config.base);
        const sign_clear: V = @splat(number.mid(L) - 1);
        const exp_off: @Vector(lanes, i32) = @splat(@as(i32, (1 << (std.math.floatExponentBits(F) - 1)) - 1));
        const prec_sh: @Vector(lanes, std.math.Log2Int(L)) = @splat(@intCast(helpers.precision_bits));
        const bits_total_v: @Vector(lanes, i32) = @splat(@as(i32, @bitSizeOf(L)));
        while (i + lanes <= sample.len) : (i += lanes) {
            const xv: FV = sample[i..][0..lanes].*;
            const mult = @round(xv * inv_base_v);
            primaries[i..][0..lanes].* = intFloatToLatentVector(F, lanes, mult);

            const mult_raw: V = @bitCast(mult);
            const mult_exp: @Vector(lanes, i32) = @as(@Vector(lanes, i32), @intCast((mult_raw & sign_clear) >> prec_sh)) - exp_off;
            const inter_v: @Vector(lanes, i32) = @select(i32, mult_exp < @as(@Vector(lanes, i32), @splat(0)), @as(@Vector(lanes, i32), @splat(0)), @max(@as(@Vector(lanes, i32), @splat(@intCast(helpers.precision_bits))) - mult_exp, @as(@Vector(lanes, i32), @splat(0))));

            const approx = number.toLatentOrderedVector(F, lanes, mult * base_v);
            const exact = number.toLatentOrderedVector(F, lanes, xv);
            const abs_adj = @max(exact, approx) - @min(exact, approx);
            const clz_v: @Vector(lanes, i32) = if (comptime builtin.cpu.arch == .x86_64 and !x86_64.has_avx512cd) blk: {
                const adj_arr: [lanes]L = abs_adj;
                var clz_arr: [lanes]i32 = undefined;
                inline for (0..lanes) |k| clz_arr[k] = @intCast(@clz(adj_arr[k]));
                break :blk clz_arr;
            } else @intCast(@clz(abs_adj));
            const adj_v = @as(@Vector(lanes, i32), @splat(1)) + (@as(@Vector(lanes, i32), @splat(2)) * (bits_total_v - clz_v));

            const diff_v = inter_v - adj_v;
            bits_saved[i..][0..lanes].* = @as(@Vector(lanes, f64), @floatFromInt(diff_v));
        }
    }
    for (sample[i..], primaries[i..], bits_saved[i..]) |x, *primary, *saved| {
        const mult = @round(x * config.inv_base);
        primary.* = helpers.intFloatToLatent(mult);
        // Classic would spend about this many bits between two adjacent
        // multiples of the base at this magnitude.
        const mult_exponent = helpers.exponent(mult);
        const inter_base_bits: Bitlen = if (mult_exponent < 0) 0 else helpers.precision_bits -| @as(Bitlen, @intCast(mult_exponent));
        const approx = number.toLatentOrdered(F, mult * config.base);
        const exact = number.toLatentOrdered(F, x);
        const abs_adj = @max(exact, approx) - @min(exact, approx);
        // Adjustments are assumed to follow P(adj) = 1 / (2 (adj^2 + 1)),
        // which costs about 1 + 2 log2|adj| bits.
        const adj_bits: Bitlen = 1 + 2 * (@as(Bitlen, @bitSizeOf(L)) - @clz(abs_adj));
        saved.* = @as(f64, @floatFromInt(inter_base_bits)) - @as(f64, @floatFromInt(adj_bits));
    }
    const per_num = try sampling.estBitsSavedPerNumWithScratch(L, gpa, scratch, primaries, .{ .per_item = bits_saved });
    return if (per_num >= constants.mult_required_bits_saved_per_num) per_num else null;
}

pub fn Bid(comptime F: type) type {
    return struct { config: Config(F), bits_saved_per_num: f64 };
}

/// Proposes FloatMult for a sample of positive, normal floats, or null if no
/// base clearly beats classic.
pub fn computeBid(comptime F: type, gpa: Allocator, sample: []const F) Allocator.Error!?Bid(F) {
    var scratch: sampling.TallyScratch = .{};
    defer scratch.deinit(gpa);
    return computeBidWithScratch(F, gpa, &scratch, sample);
}

/// Like `computeBid`, reusing `scratch` across repeated bids.
pub noinline fn computeBidWithScratch(comptime F: type, gpa: Allocator, scratch: *sampling.TallyScratch, sample: []const F) Allocator.Error!?Bid(F) {
    const candidates = [3]?Config(F){
        chooseConfigByPowersOfTen(F, sample),
        try chooseConfigByTrailingZeros(F, gpa, sample),
        try chooseConfigByEuclidean(F, gpa, sample),
    };
    const L = number.Latent(F);
    var stack_primaries: [256]L = undefined;
    var stack_bits_saved: [256]f64 = undefined;
    var heap_primaries: ?[]L = null;
    defer if (heap_primaries) |p| gpa.free(p);
    var heap_bits_saved: ?[]f64 = null;
    defer if (heap_bits_saved) |b| gpa.free(b);

    var best: ?Bid(F) = null;
    for (candidates, 0..) |maybe_config, ci| {
        const config = maybe_config orelse continue;
        if (!isUsable(F, config)) continue;
        // Skip duplicate bases already scored by an earlier candidate; if it
        // matched `best`, keep the later config on ties as before.
        var dup = false;
        for (candidates[0..ci]) |prev_opt| {
            const prev = prev_opt orelse continue;
            if (prev.base == config.base and prev.inv_base == config.inv_base) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        const primaries: []L = if (sample.len <= stack_primaries.len)
            stack_primaries[0..sample.len]
        else blk: {
            if (heap_primaries == null) heap_primaries = try gpa.alloc(L, sample.len);
            break :blk heap_primaries.?;
        };
        const bits_saved: []f64 = if (sample.len <= stack_bits_saved.len)
            stack_bits_saved[0..sample.len]
        else blk: {
            if (heap_bits_saved == null) heap_bits_saved = try gpa.alloc(f64, sample.len);
            break :blk heap_bits_saved.?;
        };
        const saved = try bitsSavedPerNumOverClassicWithBuffers(F, gpa, scratch, config, sample, primaries, bits_saved) orelse continue;
        if (best == null or saved >= best.?.bits_saved_per_num) best = .{ .config = config, .bits_saved_per_num = saved };
    }
    return best;
}

/// What a float must be for the mode heuristics to learn from it: normal and
/// not so large that doubling it overflows. Returns its magnitude.
pub fn filterSample(comptime F: type) fn (F) ?F {
    return struct {
        fn f(x: F) ?F {
            if (!std.math.isNormal(x)) return null;
            const magnitude = @abs(x);
            return if (magnitude <= number.Float(F).max_for_sampling) magnitude else null;
        }
    }.f;
}

test "intFloatFromLatentVector matches the scalar conversion on every lane" {
    var prng: std.Random.DefaultPrng = .init(0x1f17);
    const random = prng.random();
    inline for (.{ f32, f64 }) |F| {
        const lanes = comptime vectorLen(F) orelse continue;
        const L = number.Latent(F);
        const helpers = number.Float(F);
        const precision = helpers.precision_bits;
        for (0..4000) |round| {
            var latents: [lanes]L = undefined;
            for (&latents) |*latent| {
                // Magnitudes around the limit of exact integers, both signs,
                // and arbitrary bit patterns.
                const magnitude: L = switch (round % 4) {
                    0 => random.int(L) >> @intCast(@bitSizeOf(L) - precision - 2),
                    1 => (@as(L, 1) << @intCast(precision + 1)) -% 2 +% random.uintLessThan(L, 5),
                    2 => random.uintLessThan(L, 1000),
                    else => random.int(L) >> 1,
                };
                latent.* = if (random.boolean()) number.mid(L) +% magnitude else number.mid(L) -% 1 -% magnitude;
            }
            const got: [lanes]F = intFloatFromLatentVector(F, lanes, latents);
            for (latents, got) |latent, value| {
                try std.testing.expectEqual(helpers.toBits(helpers.intFloatFromLatent(latent)), helpers.toBits(value));
            }
        }
    }
}

fn repeat(comptime F: type, comptime pattern: []const F, comptime times: usize) [pattern.len * times]F {
    var out: [pattern.len * times]F = undefined;
    for (&out, 0..) |*x, i| x.* = pattern[i % pattern.len];
    return out;
}

fn plusEpsilons(a: f32, epsilons: i32) f32 {
    return number.fromLatentOrdered(f32, number.toLatentOrdered(f32, a) +% @as(u32, @bitCast(epsilons)));
}

test "powi" {
    try std.testing.expectEqual(@as(f64, 1.0), powi(10.0, 0));
    try std.testing.expectEqual(@as(f64, 1.0e7), powi(10.0, 7));
    try std.testing.expectEqual(@as(f64, 1.0e22), powi(10.0, 22));
    try std.testing.expectEqual(@as(f64, 0.125), powi(2.0, -3));
}

test "insignificantFloatTo" {
    try std.testing.expectEqual(@as(f64, 1.0) / @as(f64, 1 << 46), insignificantFloatTo(f64, 1.0));
    try std.testing.expectEqual(@as(f32, 1.0) / @as(f32, 1 << 17), insignificantFloatTo(f32, 1.0));
    try std.testing.expectEqual(@as(f32, 1.0) / @as(f32, 1 << 12), insignificantFloatTo(f32, 32.0));
}

test "approxPairGcd" {
    const max_f32 = number.Float(f32).max_for_sampling;
    try std.testing.expectEqual(@as(?f32, null), approxPairGcd(f32, 0.0, 0.0));
    try std.testing.expectEqual(@as(?f32, null), approxPairGcd(f32, 1.0, 0.0));
    try std.testing.expectEqual(@as(?f32, null), approxPairGcd(f32, 1.0, 1.0));
    try std.testing.expectEqual(@as(?f32, 3.0), approxPairGcd(f32, 6.0, 3.0));
    try std.testing.expectEqual(@as(?f64, 0.009999999999999787), approxPairGcd(f64, 10.01, 0.009999999999999787));
    try std.testing.expectEqual(@as(?f32, null), approxPairGcd(f32, std.math.ldexp(@as(f32, 1.0), 100), 3.0));
    try std.testing.expectEqual(@as(?f32, max_f32 * 0.2), approxPairGcd(f32, max_f32, max_f32 * 0.6));
    try std.testing.expectEqual(@as(?f32, null), approxPairGcd(f32, max_f32, 0.0000000000001));
    const third = approxPairGcd(f32, 1.0 / 3.0, 1.0 / 4.0).?;
    try std.testing.expect(@abs(@as(i64, number.toLatentOrdered(f32, third)) - number.toLatentOrdered(f32, 1.0 / 12.0)) <= 1);
}

test "chooseConfigByPowersOfTen" {
    const zeros = repeat(f32, &.{ 0.0, 0.0, 0.0, 0.0, 0.0 }, 20);
    try std.testing.expectEqual(@as(?Config(f32), null), chooseConfigByPowersOfTen(f32, &zeros));
    const irrational = repeat(f32, &.{ std.math.tau, std.math.e, std.math.sqrt2 }, 30);
    try std.testing.expectEqual(@as(?Config(f32), null), chooseConfigByPowersOfTen(f32, &irrational));
    const extreme = repeat(f64, &.{ std.math.floatMax(f64), -std.math.floatMax(f64), 0.01 }, 30);
    try std.testing.expectEqual(@as(?Config(f64), null), chooseConfigByPowersOfTen(f64, &extreme));
    const decimals = repeat(f64, &.{ 47.1234567, 49.7654321, 32.2345678, 55.8765432 }, 20);
    try std.testing.expectEqual(@as(?Config(f64), Config(f64).fromInvBase(1.0e7)), chooseConfigByPowersOfTen(f64, &decimals));
}

test "chooseConfigByTrailingZeros" {
    const gpa = std.testing.allocator;
    const sample = repeat(f32, &.{ 0.0, 3.0, 6.0, 21.0, 1.2676506e30 }, 5);
    try std.testing.expectEqual(@as(?Config(f32), Config(f32).fromBase(3.0)), try chooseConfigByTrailingZeros(f32, gpa, &sample));
    const odd = repeat(f32, &.{ 0.1, 0.7, 1.3 }, 10);
    try std.testing.expectEqual(@as(?Config(f32), null), try chooseConfigByTrailingZeros(f32, gpa, &odd));
}

test "approxSampleGcdEuclidean and chooseConfigByEuclidean" {
    const gpa = std.testing.allocator;
    // 2^-100.
    const tiny: f32 = 7.888609052210118e-31;
    const adverse = repeat(f32, &.{ 0.0, tiny, 0.0037, 1.0001, std.math.floatMax(f32) }, 5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0e-4), (try approxSampleGcdEuclidean(f32, gpa, &adverse)).?, 1.0e-6);
    const clean = repeat(f32, &.{ 0.0, tiny, 0.0037, 0.0049, 1.0001, std.math.floatMax(f32) }, 5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0e-4), (try approxSampleGcdEuclidean(f32, gpa, &clean)).?, 1.0e-9);

    var prng: std.Random.DefaultPrng = .init(0);
    var uniform: [25]f32 = undefined;
    for (&uniform) |*x| x.* = prng.random().float(f32);
    try std.testing.expectEqual(@as(?f32, null), try approxSampleGcdEuclidean(f32, gpa, &uniform));

    var with_max = repeat(f32, &.{ 0.0, tiny, 0.0037, 1.0001 }, 5) ++ [1]f32{std.math.floatMax(f32)};
    const config = (try chooseConfigByEuclidean(f32, gpa, &with_max)).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0e-4), config.base, 1.0e-6);
}

test "centerSampleBase" {
    const nums = [_]f32{ 6.0 / 7.0 - 1e-4, 16.0 / 7.0 + 1e-4, 18.0 / 7.0 - 1e-4 };
    try std.testing.expectApproxEqAbs(@as(f32, 2.0 / 7.0), centerSampleBase(f32, 0.28, &nums), 1e-4);
    // No usable multiple: the base is returned unchanged instead of NaN.
    try std.testing.expectEqual(@as(f32, 0.28), centerSampleBase(f32, 0.28, &.{ 0.0, 0.01 }));
    try std.testing.expectEqual(@as(f32, 0.28), centerSampleBase(f32, 0.28, &.{}));
}

test "snapToIntReciprocal" {
    try std.testing.expectEqual(Config(f64){ .base = 0.01, .inv_base = 100.0 }, snapToIntReciprocal(f64, 0.01000333));
    try std.testing.expectEqual(Config(f64){ .base = 0.01, .inv_base = 100.0 }, snapToIntReciprocal(f64, 0.009999666));
    try std.testing.expectEqual(Config(f64){ .base = 1.0 / 7.0, .inv_base = 7.0 }, snapToIntReciprocal(f64, 0.143));
    try std.testing.expectEqual(Config(f64).fromBase(0.0105), snapToIntReciprocal(f64, 0.0105));
    try std.testing.expectEqual(@as(f32, std.math.tau), snapToIntReciprocal(f32, std.math.tau).base);
    // A base far above 1 must not snap to a reciprocal of zero.
    try std.testing.expect(isUsable(f64, snapToIntReciprocal(f64, 100.0)));
}

test "bitsSavedPerNumOverClassic separates useful bases from useless ones" {
    const gpa = std.testing.allocator;
    const tenths = Config(f32).fromInvBase(10.0);
    const mixed = [_]f32{ -std.math.inf(f32), -std.math.nan(f32), -999.0, -0.3, 0.0, 0.1, 0.2, 0.3, 0.3, 0.4, 0.5, 0.6, 0.7, std.math.nan(f32), std.math.inf(f32) };
    try std.testing.expect((try bitsSavedPerNumOverClassic(f32, gpa, tenths, &mixed)) != null);
    inline for (.{ 10, 1000 }) |n| {
        var good: [n]f32 = undefined;
        for (&good, 0..) |*x, i| x.* = plusEpsilons(@as(f32, @floatFromInt(i)) * 0.1, @intCast(i % 2));
        try std.testing.expect((try bitsSavedPerNumOverClassic(f32, gpa, tenths, &good)) != null);

        const constant: [n]f32 = @splat(0.1);
        try std.testing.expectEqual(@as(?f64, null), try bitsSavedPerNumOverClassic(f32, gpa, tenths, &constant));
        var irrational: [n]f32 = undefined;
        for (&irrational, 0..) |*x, i| x.* = (@as(f32, @floatFromInt(i)) + 1.0) * std.math.tau;
        try std.testing.expectEqual(@as(?f64, null), try bitsSavedPerNumOverClassic(f32, gpa, tenths, &irrational));
        // At this magnitude a step of the base is only about 2 bits.
        var large: [n]f32 = undefined;
        for (&large, 0..) |*x, i| x.* = @as(f32, @floatFromInt(i + 5_000_000)) * 0.1;
        try std.testing.expectEqual(@as(?f64, null), try bitsSavedPerNumOverClassic(f32, gpa, tenths, &large));
    }
}
