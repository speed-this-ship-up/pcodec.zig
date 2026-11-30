//! IntMult mode: `number = primary * base + secondary` on the ordered latent,
//! for integers that cluster around multiples of a base.

const std = @import("std");
const builtin = @import("builtin");
const number = @import("../number.zig");
const simd = @import("../simd.zig");
const aarch64 = @import("../arch/aarch64.zig");
const x86_64 = @import("../arch/x86_64.zig");

/// Invariant unsigned division by a nonzero runtime constant using Granlund-Montgomery
/// multiply-shift parameters computed once per chunk/sample.
fn FastDiv(comptime L: type) type {
    const W = @bitSizeOf(L);
    const Wide = @Int(.unsigned, 2 * W);
    return struct {
        divisor: L,
        mul: L,
        shift1: std.math.Log2Int(L),
        shift2: std.math.Log2Int(L),
        is_pow2: bool,

        fn init(d: L) @This() {
            std.debug.assert(d > 0);
            if ((d & (d - 1)) == 0) {
                return .{
                    .divisor = d,
                    .mul = 0,
                    .shift1 = @intCast(@ctz(d)),
                    .shift2 = 0,
                    .is_pow2 = true,
                };
            }
            // 2^(p-1) < d < 2^p with 2 <= p <= W.
            const p: u32 = W - @clz(d - 1);
            const two_p: Wide = @as(Wide, 1) << @intCast(p);
            const m: L = @intCast(((@as(Wide, 1) << W) * (two_p - d)) / d + 1);
            return .{
                .divisor = d,
                .mul = m,
                .shift1 = 1,
                .shift2 = @intCast(p - 1),
                .is_pow2 = false,
            };
        }

        inline fn div(self: @This(), n: L) L {
            if (self.is_pow2) return n >> self.shift1;
            const t1: L = @truncate((@as(Wide, n) * @as(Wide, self.mul)) >> W);
            // `t1 <= n` and `t1 + ((n - t1) >> 1) <= n`, so wrapping operators
            // are exact and keep ReleaseSafe vector/scalar loops branchless.
            return (t1 +% ((n -% t1) >> 1)) >> self.shift2;
        }

        inline fn divVector(self: @This(), comptime lanes: comptime_int, n: @Vector(lanes, L)) @Vector(lanes, L) {
            const V = @Vector(lanes, L);
            const ShiftV = @Vector(lanes, std.math.Log2Int(L));
            if (self.is_pow2) return n >> @as(ShiftV, @splat(self.shift1));
            const WideV = @Vector(lanes, Wide);
            const WideShiftV = @Vector(lanes, std.math.Log2Int(Wide));
            const t1: V = @truncate((@as(WideV, n) * @as(WideV, @splat(self.mul))) >> @as(WideShiftV, @splat(W)));
            return (t1 +% ((n -% t1) >> @as(ShiftV, @splat(1)))) >> @as(ShiftV, @splat(self.shift2));
        }
    };
}

pub noinline fn split(comptime T: type, nums: []const T, base: number.Latent(T), primary: []number.Latent(T), secondary: []number.Latent(T)) void {
    std.debug.assert(base > 0);
    const L = number.Latent(T);
    const fd = FastDiv(L).init(base);
    var done: usize = 0;
    if (fd.is_pow2) {
        const shift = fd.shift1;
        const mask = base - 1;
        if (comptime simd.lanes(L)) |lanes| {
            const V = @Vector(lanes, L);
            const sh_v: @Vector(lanes, std.math.Log2Int(L)) = @splat(shift);
            const mask_v: V = @splat(mask);
            while (done + lanes <= nums.len) : (done += lanes) {
                const latents = number.toLatentOrderedVector(T, lanes, nums[done..][0..lanes].*);
                primary[done..][0..lanes].* = latents >> sh_v;
                secondary[done..][0..lanes].* = latents & mask_v;
            }
        }
        for (nums[done..], primary[done..nums.len], secondary[done..nums.len]) |num, *mult, *adj| {
            const latent = number.toLatentOrdered(T, num);
            mult.* = latent >> shift;
            adj.* = latent & mask;
        }
        return;
    }
    if (comptime @bitSizeOf(L) == 64 and aarch64.assembles and builtin.cpu.arch == .aarch64) {
        const signed = comptime @typeInfo(T) == .int and @typeInfo(T).int.signedness == .signed;
        done = aarch64.intMultSplitU64Asm(signed, @ptrCast(nums.ptr), primary.ptr, secondary.ptr, nums.len, fd.mul, base, fd.shift2);
    } else if (comptime if (@bitSizeOf(L) <= 32) simd.lanes(L) else null) |lanes| {
        const V = @Vector(lanes, L);
        const base_v: V = @splat(base);
        while (done + lanes <= nums.len) : (done += lanes) {
            const latents = number.toLatentOrderedVector(T, lanes, nums[done..][0..lanes].*);
            const mults = fd.divVector(lanes, latents);
            primary[done..][0..lanes].* = mults;
            secondary[done..][0..lanes].* = latents -% (mults *% base_v);
        }
    }
    for (nums[done..], primary[done..nums.len], secondary[done..nums.len]) |num, *mult, *adj| {
        const latent = number.toLatentOrdered(T, num);
        const q = fd.div(latent);
        mult.* = q;
        adj.* = latent -% q *% base;
    }
}

/// Both latents come off the wire, so the arithmetic wraps.
pub fn join(comptime T: type, base: number.Latent(T), primary: []const number.Latent(T), secondary: []const number.Latent(T), dst: []T) void {
    const L = number.Latent(T);
    var done: usize = 0;
    if (base != 0 and (base & (base - 1)) == 0) {
        const shift: std.math.Log2Int(L) = @intCast(@ctz(base));
        if (comptime simd.lanes(L)) |lanes| {
            const V = @Vector(lanes, L);
            const sh_v: @Vector(lanes, std.math.Log2Int(L)) = @splat(shift);
            while (done + lanes <= dst.len) : (done += lanes) {
                const mults: V = primary[done..][0..lanes].*;
                const adjs: V = secondary[done..][0..lanes].*;
                dst[done..][0..lanes].* = number.fromLatentOrderedVector(T, lanes, (mults << sh_v) +% adjs);
            }
        }
        for (primary[done..dst.len], secondary[done..dst.len], dst[done..]) |mult, adj, *num| {
            num.* = number.fromLatentOrdered(T, (mult << shift) +% adj);
        }
        return;
    }
    if (comptime L == u64) {
        if (comptime x86_64.has_avx512dq) {
            if (comptime simd.lanes(u64)) |lanes| {
                const V = @Vector(lanes, u64);
                while (done + lanes <= dst.len) : (done += lanes) {
                    const mults: V = primary[done..][0..lanes].*;
                    const adjs: V = secondary[done..][0..lanes].*;
                    dst[done..][0..lanes].* = number.fromLatentOrderedVector(T, lanes, mults *% @as(V, @splat(base)) +% adjs);
                }
            }
        } else if (comptime x86_64.has_avx2) {
            if (comptime simd.lanes(u64)) |lanes| {
                const V = @Vector(lanes, u64);
                const mask32: V = @splat(0xFFFF_FFFF);
                const sh32: @Vector(lanes, u6) = @splat(32);
                if (base <= std.math.maxInt(u32)) {
                    const base32: V = @splat(base);
                    while (done + lanes <= dst.len) : (done += lanes) {
                        const mults: V = primary[done..][0..lanes].*;
                        const adjs: V = secondary[done..][0..lanes].*;
                        const lo_m = mults & mask32;
                        const hi_m = mults >> sh32;
                        const prod = (lo_m *% base32) +% ((hi_m *% base32) << sh32);
                        dst[done..][0..lanes].* = number.fromLatentOrderedVector(T, lanes, prod +% adjs);
                    }
                } else {
                    const lo_b: V = @splat(base & 0xFFFF_FFFF);
                    const hi_b: V = @splat(base >> 32);
                    while (done + lanes <= dst.len) : (done += lanes) {
                        const mults: V = primary[done..][0..lanes].*;
                        const adjs: V = secondary[done..][0..lanes].*;
                        const lo_m = mults & mask32;
                        const hi_m = mults >> sh32;
                        const prod = (lo_m *% lo_b) +% (((lo_m *% hi_b) +% (hi_m *% lo_b)) << sh32);
                        dst[done..][0..lanes].* = number.fromLatentOrderedVector(T, lanes, prod +% adjs);
                    }
                }
            }
        } else if (comptime builtin.cpu.arch.isAARCH64()) {
            while (done + 4 <= dst.len) : (done += 4) {
                inline for (0..4) |k| {
                    dst[done + k] = number.fromLatentOrdered(T, primary[done + k] *% base +% secondary[done + k]);
                }
            }
        }
    } else if (comptime simd.lanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        while (done + lanes <= dst.len) : (done += lanes) {
            const mults: V = primary[done..][0..lanes].*;
            const adjs: V = secondary[done..][0..lanes].*;
            dst[done..][0..lanes].* = number.fromLatentOrderedVector(T, lanes, mults *% @as(V, @splat(base)) +% adjs);
        }
    }
    for (primary[done..dst.len], secondary[done..dst.len], dst[done..]) |mult, adj, *num| {
        num.* = number.fromLatentOrdered(T, mult *% base +% adj);
    }
}

// ── detection ───────────────────────────────────────────────────────────────

const Allocator = std.mem.Allocator;
const constants = @import("../constants.zig");
const entropy = @import("entropy.zig");
const sampling = @import("../compress/sampling.zig");

/// The Riemann zeta function at 2.
const zeta_of_2: f64 = std.math.pi * std.math.pi / 6.0;
const lcb_ratio: f64 = 1.0;

/// Binary GCD (Stein's algorithm): replaces hardware integer division with
/// `@ctz`, shifts, and conditional moves.
fn calcGcd(comptime L: type, a: L, b: L) L {
    if (a == 0) return b;
    if (b == 0) return a;
    const za = @ctz(a);
    const zb = @ctz(b);
    const shift = @min(za, zb);
    var u = a >> @intCast(za);
    var v = b;
    while (true) {
        v >>= @intCast(@ctz(v));
        const lo = @min(u, v);
        const hi = @max(u, v);
        u = lo;
        v = hi - lo;
        if (v == 0) return u << @intCast(shift);
    }
}

/// The GCD of the differences of three latents, zero if they are all equal.
fn calcTripleGcd(comptime L: type, triple: *const [3]L) L {
    const lowest = @min(triple[0], triple[1], triple[2]);
    const highest = @max(triple[0], triple[1], triple[2]);
    const middle = triple[0] ^ triple[1] ^ triple[2] ^ lowest ^ highest;
    return calcGcd(L, middle - lowest, highest - middle);
}

/// Finds a root of the increasing function `f` in `[lower, upper]` by the
/// method of false position, squeezed slightly toward bisection so that it
/// also converges where `f` is flat. Returns null if `f` does not change
/// sign over the interval.
fn solveRootByFalsePosition(context: anytype, comptime f: fn (@TypeOf(context), f64) f64, lower: f64, upper: f64) ?f64 {
    const x_tolerance = 1e-4;
    var lb = lower;
    var ub = upper;
    var flb = f(context, lb);
    var fub = f(context, ub);
    if (flb > 0.0 or fub < 0.0) return null;
    while (ub - lb > x_tolerance and fub - flb > 0.0) {
        const lb_prop = 0.001 + 0.998 * fub / (fub - flb);
        const middle = lb_prop * lb + (1.0 - lb_prop) * ub;
        const fmid = f(context, middle);
        if (fmid < 0.0) {
            lb = middle;
            flb = fmid;
        } else {
            ub = middle;
            fub = fmid;
        }
    }
    return (lb + ub) / 2.0;
}

/// `p^3 + (1 - p)^3 / (gcd - 1)^2 - target`: the excess probability that
/// three numbers are congruent modulo the GCD when one residue has
/// probability `p` and the others share the rest evenly.
const TripleCongruence = struct {
    gcd_m1_inv_sq: f64,
    target: f64,

    fn eval(self: TripleCongruence, p: f64) f64 {
        const q = 1.0 - p;
        return p * p * p + q * q * q * self.gcd_m1_inv_sq - self.target;
    }
};

/// Scores a GCD seen in `triples_w_gcd` of `total_triples` triples: null if
/// it lacks statistical evidence or would save too few bits, otherwise a
/// conservative estimate of the bits it saves per number.
fn filterScoreTripleGcd(gcd: f64, triples_w_gcd: usize, total_triples: usize) ?f64 {
    const with_gcd: f64 = @floatFromInt(triples_w_gcd);
    const total: f64 = @floatFromInt(total_triples);
    // 1. Under the null hypothesis that the numbers are uniform modulo the
    // GCD, a triple shows exactly this GCD (and not a multiple) with
    // probability 1 / (zeta(2) * gcd^2). A simple z test must reject it.
    const natural_prob = 1.0 / (zeta_of_2 * gcd * gcd);
    const stdev = @sqrt(natural_prob * (1.0 - natural_prob) / total);
    const z_score = (with_gcd / total - natural_prob) / stdev;
    if (!(z_score >= 3.0)) return null;

    // 2. A lower confidence bound of the share of congruent triples,
    // corrected by zeta(2) for triples that showed a multiple of the GCD.
    const with_gcd_lcb = with_gcd - lcb_ratio * @sqrt(with_gcd);
    if (with_gcd_lcb <= 0.0) return null;
    const congruence_prob_lcb = @min(zeta_of_2 * with_gcd_lcb / total, 1.0);

    // 3. The bits saved are log2(gcd) minus the entropy of the residues. The
    // worst case consistent with the observed congruence concentrates the
    // probability in one residue and spreads the rest evenly.
    const gcd_m1 = gcd - 1.0;
    const curve: TripleCongruence = .{ .gcd_m1_inv_sq = 1.0 / (gcd_m1 * gcd_m1), .target = congruence_prob_lcb };
    // The curve is minimal at 1/gcd and positive beyond the cube root of the
    // target; the epsilon covers truncation error for large GCDs.
    const upper = std.math.cbrt(congruence_prob_lcb) + std.math.floatEps(f64);
    const concentrated_p = solveRootByFalsePosition(curve, TripleCongruence.eval, 1.0 / gcd, upper) orelse return null;
    const bits_saved = @log2(gcd) - entropy.worstCaseCategoricalEntropy(concentrated_p, gcd_m1);
    if (!(bits_saved >= constants.mult_required_bits_saved_per_num)) return null;
    return bits_saved;
}

pub fn Candidate(comptime L: type) type {
    return struct { base: L, bits_saved_per_adjustment: f64 };
}

inline fn gcdHashSlot(comptime L: type, key: L, mask: usize) usize {
    const k: u64 = @intCast(key);
    const h = k *% 0x9e3779b97f4a7c15;
    return @as(usize, @truncate((h >> 32) ^ h)) & mask;
}

/// Looks for a base that many triples of the sample are congruent modulo.
/// Ties between equally good bases go to the one seen first.
pub noinline fn chooseCandidateBase(comptime L: type, gpa: Allocator, sample: []const L) Allocator.Error!?Candidate(L) {
    const total_triples = sample.len / 3;
    if (total_triples == 0) return null;

    if (comptime L == u8) {
        var counts: [256]u32 = @splat(0);
        var order: [256]u8 = undefined;
        var unique: usize = 0;
        for (0..total_triples) |i| {
            const gcd = calcTripleGcd(u8, sample[i * 3 ..][0..3]);
            if (gcd <= 1) continue;
            if (counts[gcd] == 0) {
                order[unique] = gcd;
                unique += 1;
            }
            counts[gcd] += 1;
        }
        var best: ?Candidate(L) = null;
        for (order[0..unique]) |gcd| {
            const score = filterScoreTripleGcd(@floatFromInt(gcd), counts[gcd], total_triples) orelse continue;
            if (best == null or score > best.?.bits_saved_per_adjustment) {
                best = .{ .base = gcd, .bits_saved_per_adjustment = score };
            }
        }
        return best;
    }

    const table_len = std.math.ceilPowerOfTwo(usize, total_triples * 2) catch return error.OutOfMemory;
    const mask = table_len - 1;
    const empty_slot: u32 = std.math.maxInt(u32);
    var stack_slots: [512]u32 = undefined;
    var stack_keys: [256]L = undefined;
    var stack_counts: [256]u32 = undefined;
    const use_stack = total_triples <= 256 and table_len <= 512;

    const heap_slots = if (!use_stack) try gpa.alloc(u32, table_len) else null;
    defer if (heap_slots) |b| gpa.free(b);
    const heap_keys = if (!use_stack) try gpa.alloc(L, total_triples) else null;
    defer if (heap_keys) |b| gpa.free(b);
    const heap_counts = if (!use_stack) try gpa.alloc(u32, total_triples) else null;
    defer if (heap_counts) |b| gpa.free(b);

    const slots = heap_slots orelse stack_slots[0..table_len];
    const keys = heap_keys orelse stack_keys[0..total_triples];
    const counts = heap_counts orelse stack_counts[0..total_triples];
    @memset(slots, empty_slot);
    var unique: usize = 0;

    for (0..total_triples) |i| {
        const gcd = calcTripleGcd(L, sample[i * 3 ..][0..3]);
        if (gcd <= 1) continue;
        var pos = gcdHashSlot(L, gcd, mask);
        while (true) {
            const slot = slots[pos];
            if (slot == empty_slot) {
                slots[pos] = @intCast(unique);
                keys[unique] = gcd;
                counts[unique] = 1;
                unique += 1;
                break;
            }
            if (keys[slot] == gcd) {
                counts[slot] += 1;
                break;
            }
            pos = (pos + 1) & mask;
        }
    }

    var best: ?Candidate(L) = null;
    for (keys[0..unique], counts[0..unique]) |gcd, count| {
        const score = filterScoreTripleGcd(@floatFromInt(gcd), count, total_triples) orelse continue;
        if (best == null or score > best.?.bits_saved_per_adjustment) {
            best = .{ .base = gcd, .bits_saved_per_adjustment = score };
        }
    }
    return best;
}

/// Chooses a base for the chunk, or null if IntMult would not clearly beat
/// classic.
pub noinline fn chooseBase(comptime T: type, gpa: Allocator, nums: []const T) Allocator.Error!?number.Latent(T) {
    const L = number.Latent(T);
    const toLatent = struct {
        fn f(num: T) ?L {
            return number.toLatentOrdered(T, num);
        }
    }.f;
    const sample = try sampling.chooseModeSample(T, L, gpa, nums, toLatent) orelse return null;
    defer gpa.free(sample);
    const candidate = try chooseCandidateBase(L, gpa, sample) orelse return null;
    // The sample becomes the primary latents the base would produce.
    const fd = FastDiv(L).init(candidate.base);
    var i: usize = 0;
    if (comptime if (@bitSizeOf(L) <= 32) simd.lanes(L) else null) |lanes| {
        while (i + lanes <= sample.len) : (i += lanes) {
            sample[i..][0..lanes].* = fd.divVector(lanes, sample[i..][0..lanes].*);
        }
    }
    for (sample[i..]) |*latent| latent.* = fd.div(latent.*);
    var tally: sampling.TallyScratch = .{};
    defer tally.deinit(gpa);
    const saved = try sampling.estBitsSavedPerNumWithScratch(L, gpa, &tally, sample, .{ .constant = candidate.bits_saved_per_adjustment });
    return if (saved > constants.mult_required_bits_saved_per_num) candidate.base else null;
}

test "calcGcd" {
    try std.testing.expectEqual(@as(u32, 0), calcGcd(u32, 0, 0));
    try std.testing.expectEqual(@as(u32, 1), calcGcd(u32, 0, 1));
    try std.testing.expectEqual(@as(u32, 1), calcGcd(u32, 1, 0));
    try std.testing.expectEqual(@as(u32, 2), calcGcd(u32, 2, 0));
    try std.testing.expectEqual(@as(u32, 1), calcGcd(u32, 2, 3));
    try std.testing.expectEqual(@as(u32, 3), calcGcd(u32, 6, 3));
    try std.testing.expectEqual(@as(u32, 6), calcGcd(u32, 12, 30));
}

test "calcTripleGcd" {
    try std.testing.expectEqual(@as(u32, 4), calcTripleGcd(u32, &.{ 1, 5, 9 }));
    try std.testing.expectEqual(@as(u32, 3), calcTripleGcd(u32, &.{ 8, 5, 2 }));
    try std.testing.expectEqual(@as(u32, 0), calcTripleGcd(u32, &.{ 3, 3, 3 }));
    try std.testing.expectEqual(@as(u32, 5), calcTripleGcd(u32, &.{ 5, 0, 10 }));
    try std.testing.expectEqual(@as(u8, 14), calcTripleGcd(u8, &.{ 21, 7, 7 }));
}

test "solveRootByFalsePosition" {
    const Fns = struct {
        fn parabola(_: void, x: f64) f64 {
            return x * x - 1.0;
        }
        fn square(_: void, x: f64) f64 {
            return x * x;
        }
        fn zero(_: void, _: f64) f64 {
            return 0.0;
        }
    };
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), solveRootByFalsePosition({}, Fns.parabola, -0.9, 2.0).?, 1e-4);
    try std.testing.expectEqual(@as(?f64, null), solveRootByFalsePosition({}, Fns.square, -0.9, 2.0));
    try std.testing.expectEqual(@as(?f64, 0.5), solveRootByFalsePosition({}, Fns.zero, 0.0, 1.0));
}

test "filterScoreTripleGcd needs evidence and a worthwhile saving" {
    try std.testing.expectEqual(@as(?f64, null), filterScoreTripleGcd(4.0, 1, 1));
    try std.testing.expect(filterScoreTripleGcd(4.0, 3, 3) != null);
    try std.testing.expectEqual(@as(?f64, null), filterScoreTripleGcd(10.0, 1, 3));
    try std.testing.expect(filterScoreTripleGcd(10.0, 2, 3) != null);
}
