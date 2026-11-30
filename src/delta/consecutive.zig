//! Consecutive delta encoding: differences of adjacent latents, taken
//! `order` times.
//!
//! The page stores `order` "moments" as delta state: the first latent, the
//! first first-order delta, and so on. Decoding is a repeated cumulative sum
//! seeded with those moments.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("../constants.zig");
const center = @import("center.zig");
const number = @import("../number.zig");
const simd = @import("../simd.zig");
const x86_64 = @import("../arch/x86_64.zig");
const aarch64 = @import("../arch/aarch64.zig");

/// Delta encodes one page in place and writes the `moments.len` moments.
/// Like every in-place encoder, it leaves junk in the first `moments.len`
/// latents; the page body is what follows them.
pub noinline fn encodeInPlace(comptime L: type, latents: []L, moments: []L) void {
    const m = moments.len;
    if (m == 0) {
        center.toggleInPlace(L, latents);
        return;
    }
    if (m == 1) {
        moments[0] = if (latents.len > 0) latents[0] else 0;
        differencesAndToggleInPlace(L, latents);
        return;
    }
    if (m == 2 and latents.len >= 2) {
        moments[0] = latents[0];
        moments[1] = latents[1] -% latents[0];
        encodeOrder2InPlace(L, latents);
        return;
    }
    if (m == 3 and latents.len >= 3) {
        const d0 = latents[1] -% latents[0];
        const d1 = latents[2] -% latents[1];
        moments[0] = latents[0];
        moments[1] = d0;
        moments[2] = d1 -% d0;
        encodeOrder3InPlace(L, latents);
        return;
    }
    const tile_n = 2048;
    if (latents.len > tile_n and latents.len > m) {
        var tile: [tile_n + constants.max_consecutive_delta_order]L = undefined;
        var tile_end = latents.len;
        while (tile_end > m) {
            const tile_start = @max(m, tile_end -| tile_n);
            const len = tile_end - tile_start;
            @memcpy(tile[0 .. m + len], latents[tile_start - m .. tile_end]);
            for (0..m - 1) |k| differencesInPlace(L, tile[k .. m + len]);
            differencesAndToggleInPlace(L, tile[m - 1 .. m + len]);
            @memcpy(latents[tile_start..tile_end], tile[m .. m + len]);
            tile_end = tile_start;
        }
        var rest = latents[0..m];
        for (moments) |*moment| {
            moment.* = rest[0];
            differencesInPlace(L, rest);
            rest = rest[@min(1, rest.len)..];
        }
        return;
    }
    var rest = latents;
    for (moments, 0..) |*moment, k| {
        moment.* = if (rest.len > 0) rest[0] else 0;
        if (k + 1 == m) {
            differencesAndToggleInPlace(L, rest);
        } else {
            differencesInPlace(L, rest);
        }
        rest = rest[@min(1, rest.len)..];
    }
}

/// Replaces `latents[2..]` with `((x[i] - 2*x[i-1] + x[i-2]) ^ mid)` in a
/// single backward pass.
fn encodeOrder2InPlace(comptime L: type, latents: []L) void {
    const mid: L = number.mid(L);
    var i = latents.len;
    if (comptime simd.lanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        const mid_v: V = @splat(mid);
        while (i >= lanes + 2) : (i -= lanes) {
            const cur: V = latents[i - lanes ..][0..lanes].*;
            const p1: V = latents[i - lanes - 1 ..][0..lanes].*;
            const p2: V = latents[i - lanes - 2 ..][0..lanes].*;
            latents[i - lanes ..][0..lanes].* = ((cur -% (p1 << @splat(1))) +% p2) ^ mid_v;
        }
    }
    while (i > 2) {
        i -= 1;
        latents[i] = ((latents[i] -% (latents[i - 1] << 1)) +% latents[i - 2]) ^ mid;
    }
}

/// Replaces `latents[3..]` with `((x[i] - 3*x[i-1] + 3*x[i-2] - x[i-3]) ^ mid)`
/// in a single backward pass.
fn encodeOrder3InPlace(comptime L: type, latents: []L) void {
    const mid: L = number.mid(L);
    var i = latents.len;
    if (comptime simd.lanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        const mid_v: V = @splat(mid);
        while (i >= lanes + 3) : (i -= lanes) {
            const cur: V = latents[i - lanes ..][0..lanes].*;
            const p1: V = latents[i - lanes - 1 ..][0..lanes].*;
            const p2: V = latents[i - lanes - 2 ..][0..lanes].*;
            const p3: V = latents[i - lanes - 3 ..][0..lanes].*;
            const t = p2 -% p1;
            latents[i - lanes ..][0..lanes].* = ((cur -% p3) +% (t +% (t << @splat(1)))) ^ mid_v;
        }
    }
    while (i > 3) {
        i -= 1;
        const t = latents[i - 2] -% latents[i - 1];
        latents[i] = ((latents[i] -% latents[i - 3]) +% (t +% (t << 1))) ^ mid;
    }
}

/// Replaces `latents[1..]` by adjacent differences with `center.toggle` fused
/// in, leaving `latents[0]` untouched.
fn differencesAndToggleInPlace(comptime L: type, latents: []L) void {
    const mid: L = number.mid(L);
    var i = latents.len;
    if (comptime simd.lanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        const mid_v: V = @splat(mid);
        const shift_mask: [lanes]i32 = comptime blk: {
            var m: [lanes]i32 = undefined;
            m[0] = ~@as(i32, lanes - 1);
            for (1..lanes) |k| m[k] = @intCast(k - 1);
            break :blk m;
        };
        if (i >= 2 * lanes) {
            var cur: V = latents[i - lanes ..][0..lanes].*;
            while (i >= 2 * lanes) : (i -= lanes) {
                const prev: V = latents[i - 2 * lanes ..][0..lanes].*;
                const subtrahends = @shuffle(L, cur, prev, shift_mask);
                latents[i - lanes ..][0..lanes].* = (cur -% subtrahends) ^ mid_v;
                cur = prev;
            }
        }
        while (i > lanes) : (i -= lanes) {
            const minuends: V = latents[i - lanes ..][0..lanes].*;
            const subtrahends: V = latents[i - lanes - 1 ..][0..lanes].*;
            latents[i - lanes ..][0..lanes].* = (minuends -% subtrahends) ^ mid_v;
        }
    }
    while (i > 1) {
        i -= 1;
        latents[i] = (latents[i] -% latents[i - 1]) ^ mid;
    }
}

/// Replaces every latent but the first by its difference from the one
/// before. From the back, so that no latent is overwritten before the one
/// after it has used it.
pub fn differencesInPlace(comptime L: type, latents: []L) void {
    var i = latents.len;
    if (comptime simd.lanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        const shift_mask: [lanes]i32 = comptime blk: {
            var m: [lanes]i32 = undefined;
            m[0] = ~@as(i32, lanes - 1);
            for (1..lanes) |k| m[k] = @intCast(k - 1);
            break :blk m;
        };
        if (i >= 2 * lanes) {
            var cur: V = latents[i - lanes ..][0..lanes].*;
            while (i >= 2 * lanes) : (i -= lanes) {
                const prev: V = latents[i - 2 * lanes ..][0..lanes].*;
                const subtrahends = @shuffle(L, cur, prev, shift_mask);
                latents[i - lanes ..][0..lanes].* = cur -% subtrahends;
                cur = prev;
            }
        }
        while (i > lanes) : (i -= lanes) {
            const minuends: V = latents[i - lanes ..][0..lanes].*;
            const subtrahends: V = latents[i - lanes - 1 ..][0..lanes].*;
            latents[i - lanes ..][0..lanes].* = minuends -% subtrahends;
        }
    }
    while (i > 1) {
        i -= 1;
        latents[i] -%= latents[i - 1];
    }
}

/// Decodes one batch in place and advances the moments to the next batch.
pub noinline fn decodeInPlace(comptime L: type, moments: []L, latents: []L) void {
    if (moments.len == 0) return center.toggleInPlace(L, latents);
    if (moments.len == 2) return decodeOrder2(L, moments[0..2], latents);
    if (moments.len == 3) return decodeOrder3(L, moments[0..3], latents);
    // The centering is undone on the way into the first sum: a pass of its
    // own would read and write every latent once more.
    var k = moments.len - 1;
    moments[k] = cumulativeSum(L, .centered, moments[k], latents);
    while (k > 0) {
        k -= 1;
        moments[k] = cumulativeSum(L, .plain, moments[k], latents);
    }
}

fn decodeOrder2(comptime L: type, moments: *[2]L, latents: []L) void {
    const mid: L = number.mid(L);
    var done: usize = 0;
    if (comptime builtin.cpu.arch == .aarch64 and aarch64.assembles and (L == u8 or L == u16 or L == u32 or L == u64)) {
        done = aarch64.decodeOrder2ConsecutiveAsm(L, moments, latents.ptr, latents.len);
        var m0 = moments[0];
        var m1 = moments[1];
        for (latents[done..]) |*p| {
            const d2 = p.* ^ mid;
            p.* = m0;
            m0 +%= m1;
            m1 +%= d2;
        }
        moments[0] = m0;
        moments[1] = m1;
        return;
    }
    if (comptime builtin.cpu.arch == .x86_64 and x86_64.assembles and L == u32) {
        done = x86_64.decodeOrder2ConsecutiveAsm(L, moments, latents.ptr, latents.len);
        var m0 = moments[0];
        var m1 = moments[1];
        for (latents[done..]) |*p| {
            const d2 = p.* ^ mid;
            p.* = m0;
            m0 +%= m1;
            m1 +%= d2;
        }
        moments[0] = m0;
        moments[1] = m1;
        return;
    }
    var m0 = moments[0];
    var m1 = moments[1];
    if (comptime sumLanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        const mid_v: V = @splat(mid);
        var c0: V = @splat(m0);
        var c1: V = @splat(m1);
        while (done + lanes <= latents.len) : (done += lanes) {
            const d2 = @as(V, latents[done..][0..lanes].*) ^ mid_v;
            const s1 = sumsWithin(L, lanes, d2);
            const v1 = c1 +% (s1 -% d2);
            c1 +%= @as(V, @splat(s1[lanes - 1]));
            const s0 = sumsWithin(L, lanes, v1);
            latents[done..][0..lanes].* = c0 +% (s0 -% v1);
            c0 +%= @as(V, @splat(s0[lanes - 1]));
        }
        m0 = c0[0];
        m1 = c1[0];
    }
    for (latents[done..]) |*p| {
        const d2 = p.* ^ mid;
        p.* = m0;
        m0 +%= m1;
        m1 +%= d2;
    }
    moments[0] = m0;
    moments[1] = m1;
}

fn decodeOrder3(comptime L: type, moments: *[3]L, latents: []L) void {
    const mid: L = number.mid(L);
    var done: usize = 0;
    if (comptime builtin.cpu.arch == .aarch64 and aarch64.assembles and (L == u8 or L == u16 or L == u32 or L == u64)) {
        done = aarch64.decodeOrder3ConsecutiveAsm(L, moments, latents.ptr, latents.len);
        var m0 = moments[0];
        var m1 = moments[1];
        var m2 = moments[2];
        for (latents[done..]) |*p| {
            const d3 = p.* ^ mid;
            p.* = m0;
            m0 +%= m1;
            m1 +%= m2;
            m2 +%= d3;
        }
        moments[0] = m0;
        moments[1] = m1;
        moments[2] = m2;
        return;
    }
    if (comptime builtin.cpu.arch == .x86_64 and x86_64.assembles and L == u32) {
        done = x86_64.decodeOrder3ConsecutiveAsm(L, moments, latents.ptr, latents.len);
        var m0 = moments[0];
        var m1 = moments[1];
        var m2 = moments[2];
        for (latents[done..]) |*p| {
            const d3 = p.* ^ mid;
            p.* = m0;
            m0 +%= m1;
            m1 +%= m2;
            m2 +%= d3;
        }
        moments[0] = m0;
        moments[1] = m1;
        moments[2] = m2;
        return;
    }
    var m0 = moments[0];
    var m1 = moments[1];
    var m2 = moments[2];
    if (comptime sumLanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        const mid_v: V = @splat(mid);
        var c0: V = @splat(m0);
        var c1: V = @splat(m1);
        var c2: V = @splat(m2);
        while (done + lanes <= latents.len) : (done += lanes) {
            const d3 = @as(V, latents[done..][0..lanes].*) ^ mid_v;
            const s2 = sumsWithin(L, lanes, d3);
            const v2 = c2 +% (s2 -% d3);
            c2 +%= @as(V, @splat(s2[lanes - 1]));
            const s1 = sumsWithin(L, lanes, v2);
            const v1 = c1 +% (s1 -% v2);
            c1 +%= @as(V, @splat(s1[lanes - 1]));
            const s0 = sumsWithin(L, lanes, v1);
            latents[done..][0..lanes].* = c0 +% (s0 -% v1);
            c0 +%= @as(V, @splat(s0[lanes - 1]));
        }
        m0 = c0[0];
        m1 = c1[0];
        m2 = c2[0];
    }
    for (latents[done..]) |*p| {
        const d3 = p.* ^ mid;
        p.* = m0;
        m0 +%= m1;
        m1 +%= m2;
        m2 +%= d3;
    }
    moments[0] = m0;
    moments[1] = m1;
    moments[2] = m2;
}

/// Whether the latents a sum reads are still centered.
const Deltas = enum { centered, plain };

/// How many latents one 128-bit vector holds, for the types whose
/// cumulative sum is taken a vector at a time, which takes three shifted
/// additions for a vector of eight. With few lanes the scalar groups of
/// `cumulativeSum` are as fast or faster: with two 64-bit lanes everywhere,
/// and with four 32-bit lanes on AArch64, where the cores this was measured
/// on (Neoverse V3AE) run only two vector operations per cycle.
fn sumLanes(comptime L: type) ?comptime_int {
    return switch (L) {
        u8, u16 => 128 / @bitSizeOf(L),
        u32 => if (builtin.cpu.arch == .aarch64) null else 4,
        else => null,
    };
}

/// Replaces every latent by `start` plus the sum of the deltas before it,
/// and returns `start` plus the sum of all of them. The deltas are the
/// latents, with their centering undone if they are `.centered`.
fn cumulativeSum(comptime L: type, comptime deltas_are: Deltas, start: L, latents: []L) L {
    const centering: L = if (deltas_are == .centered) number.mid(L) else 0;
    var moment = start;
    var done: usize = 0;
    if (comptime builtin.cpu.arch == .aarch64 and aarch64.has_neon and (L == u8 or L == u16)) {
        const res = aarch64.consecutiveSumNeonAsm(L, false, deltas_are == .centered, start, latents.ptr, latents.len);
        done = res.done;
        moment = res.moment;
    } else if (comptime sumLanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        // Only this addition carries over from one vector to the next.
        var carry: V = @splat(start);
        while (done + lanes <= latents.len) : (done += lanes) {
            const raw: V = latents[done..][0..lanes].*;
            const deltas = if (deltas_are == .centered) raw ^ @as(V, @splat(centering)) else raw;
            const sums = sumsWithin(L, lanes, deltas);
            latents[done..][0..lanes].* = carry +% (sums -% deltas);
            carry +%= @as(V, @splat(sums[lanes - 1]));
        }
        moment = carry[0];
    }
    // Groups of four: the sums within a group do not wait for one another,
    // and the running sum advances by one addition per group, not per
    // latent. For `.centered`, `mid +% mid == 0`, so pairs `(g0 +% g1)` and
    // `(g2 +% g3)` cancel their centering automatically.
    while (done + 4 <= latents.len) : (done += 4) {
        const group = latents[done..][0..4];
        const g0 = group[0];
        const g1 = group[1];
        const g2 = group[2];
        const g3 = group[3];
        if (deltas_are == .centered) {
            const d0 = g0 ^ centering;
            const d2 = g2 ^ centering;
            const first_two = g0 +% g1;
            const last_two = g2 +% g3;
            group.* = .{ moment, moment +% d0, moment +% first_two, moment +% (first_two +% d2) };
            moment +%= keptWhole(L, first_two +% last_two);
        } else {
            const first_two = g0 +% g1;
            group.* = .{ moment, moment +% g0, moment +% first_two, moment +% (first_two +% g2) };
            moment +%= keptWhole(L, first_two +% (g2 +% g3));
        }
    }
    for (latents[done..]) |*latent| {
        const delta = if (deltas_are == .centered) latent.* ^ centering else latent.*;
        latent.* = moment;
        moment +%= delta;
    }
    return moment;
}

/// Replaces every element with `start` plus the inclusive prefix sum of the
/// slice (`out[i] = start + sum_{j<=i} in[j]`), and returns the final element.
pub fn inclusiveSum(comptime L: type, start: L, latents: []L) L {
    var moment = start;
    var done: usize = 0;
    if (comptime builtin.cpu.arch == .aarch64 and aarch64.has_neon and (L == u8 or L == u16)) {
        const res = aarch64.consecutiveSumNeonAsm(L, true, false, start, latents.ptr, latents.len);
        done = res.done;
        moment = res.moment;
    } else if (comptime sumLanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        var carry: V = @splat(start);
        while (done + lanes <= latents.len) : (done += lanes) {
            const deltas: V = latents[done..][0..lanes].*;
            const sums = sumsWithin(L, lanes, deltas);
            latents[done..][0..lanes].* = carry +% sums;
            carry +%= @as(V, @splat(sums[lanes - 1]));
        }
        moment = carry[0];
    }
    while (done + 4 <= latents.len) : (done += 4) {
        const group = latents[done..][0..4];
        const d0 = group[0];
        const d1 = group[1];
        const d2 = group[2];
        const d3 = group[3];
        const first_two = d0 +% d1;
        const three = first_two +% d2;
        const all_four = first_two +% (d2 +% d3);
        group.* = .{ moment +% d0, moment +% first_two, moment +% three, moment +% all_four };
        moment +%= keptWhole(L, all_four);
    }
    for (latents[done..]) |*latent| {
        moment +%= latent.*;
        latent.* = moment;
    }
    return moment;
}

/// `value`, hidden from the optimizer. Left to itself the compiler takes the
/// sum of a group apart again and adds its terms to the running sum one by
/// one, which is the chain of additions the groups are there to avoid. An
/// empty assembly block is free and cannot be seen through.
inline fn keptWhole(comptime L: type, value: L) L {
    if (builtin.zig_backend != .stage2_llvm) return value;
    var kept = value;
    asm (""
        : [kept] "+r" (kept),
    );
    return kept;
}

/// Lane `i` of the result is the sum of lanes `0..i` of `deltas`, inclusive.
inline fn sumsWithin(comptime L: type, comptime lanes: comptime_int, deltas: @Vector(lanes, L)) @Vector(lanes, L) {
    var sums = deltas;
    comptime var distance = 1;
    inline while (distance < lanes) : (distance *= 2) {
        // Lane `i` takes in lane `i - distance`; zeros come in from below.
        const from_below: [lanes]i32 = comptime blk: {
            var mask: [lanes]i32 = undefined;
            for (&mask, 0..) |*index, lane| index.* = if (lane < distance) -1 else lane - distance;
            break :blk mask;
        };
        sums +%= @shuffle(L, sums, @as(@Vector(1, L), @splat(0)), from_below);
    }
    return sums;
}

test "cumulativeSum agrees with the scalar sum at every length" {
    inline for (.{ u8, u16, u32, u64 }) |L| {
        inline for (.{ Deltas.centered, Deltas.plain }) |deltas_are| {
            var prng: std.Random.DefaultPrng = .init(0xc5 + @bitSizeOf(L));
            const random = prng.random();
            var latents: [67]L = undefined;
            for (&latents) |*latent| latent.* = random.int(L);
            for (0..latents.len + 1) |len| {
                const start = random.int(L);
                var expected: [67]L = undefined;
                var moment = start;
                for (latents[0..len], expected[0..len]) |latent, *sum| {
                    sum.* = moment;
                    moment +%= if (deltas_are == .centered) center.toggle(L, latent) else latent;
                }
                var actual = latents;
                try std.testing.expectEqual(moment, cumulativeSum(L, deltas_are, start, actual[0..len]));
                try std.testing.expectEqualSlices(L, expected[0..len], actual[0..len]);
            }
        }
    }
}

test "sumsWithin sums the lanes below and its own" {
    const sums: [8]u16 = sumsWithin(u16, 8, [8]u16{ 1, 2, 3, 4, 5, 6, 7, 65535 });
    try std.testing.expectEqual([8]u16{ 1, 3, 6, 10, 15, 21, 28, 27 }, sums);
}

test "differencesInPlace agrees with the scalar loop at every length" {
    inline for (.{ u8, u16, u32, u64 }) |L| {
        var prng: std.Random.DefaultPrng = .init(0xd1ff + @bitSizeOf(L));
        var latents: [131]L = undefined;
        for (&latents) |*latent| latent.* = prng.random().int(L);
        for (0..latents.len + 1) |len| {
            var expected = latents;
            var i = len;
            while (i > 1) {
                i -= 1;
                expected[i] -%= expected[i - 1];
            }
            var actual = latents;
            differencesInPlace(L, actual[0..len]);
            try std.testing.expectEqualSlices(L, &expected, &actual);
        }
    }
}
