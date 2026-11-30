//! Conv1 delta encoding: each latent is predicted by a quantized linear
//! combination of the previous `order` latents, with weights fit by least
//! squares over the chunk.
//!
//! All arithmetic of a prediction happens in a signed type twice as wide as
//! the latent (`number.Conv`); chunk metadata validation guarantees that it
//! cannot overflow. The decoder nevertheless uses wrapping operations, so a
//! mistake there could only yield garbage, never undefined behaviour.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const constants = @import("../constants.zig");
const number = @import("../number.zig");
const center = @import("center.zig");
const simd = @import("../simd.zig");
const aarch64 = @import("../arch/aarch64.zig");
const x86_64 = @import("../arch/x86_64.zig");
const sort_utils = @import("../compress/sort_utils.zig");
const Conv1Config = @import("../meta/delta_encoding.zig").Conv1Config;
const Bitlen = constants.Bitlen;
const max_order = constants.max_conv1_delta_order;

const encode_batch_size = 512;
const l2_regularization: f64 = 0.1;

/// The weights and bias of a config in the accumulator type of latent `L`.
fn Params(comptime L: type) type {
    const S = number.Conv(L);
    return struct {
        weights: [max_order]S,
        order: usize,
        bias: S,
        quantization: std.math.Log2Int(S),

        fn init(config: *const Conv1Config) @This() {
            var weights: [max_order]S = @splat(0);
            for (weights[0..config.order], config.weightSlice()) |*dst, weight| dst.* = @truncate(@as(i64, weight));
            return .{
                .weights = weights,
                .order = config.order,
                .bias = @truncate(config.bias),
                .quantization = @intCast(config.quantization),
            };
        }

        inline fn toConv(latent: L) S {
            return @intCast(latent);
        }

        inline fn fromConv(value: S) L {
            const Unsigned = @Int(.unsigned, @bitSizeOf(S));
            return @truncate(@as(Unsigned, @bitCast(value)));
        }

        /// `sum`, or zero if it is negative, still at the width of the sum.
        /// `@max(sum, 0)` on its own is a type one bit narrower, and the
        /// largest quantization a file may ask for, one bit less than the
        /// sum is wide, is then no legal shift of it.
        inline fn nonNegative(sum: S) S {
            return @max(sum, 0);
        }

        /// The prediction that follows the `order` latents of `previous`.
        inline fn predict(self: *const @This(), previous: []const L) L {
            const order = self.order;
            var sum = self.bias;
            var k: usize = 0;
            if (comptime @bitSizeOf(S) <= 32) {
                if (order >= 8) {
                    const V = @Vector(8, S);
                    var vacc: V = @splat(0);
                    while (k + 8 <= order) : (k += 8) {
                        const w: V = self.weights[k..][0..8].*;
                        const p: V = @intCast(@as(@Vector(8, L), previous[k..][0..8].*));
                        vacc +%= w *% p;
                    }
                    sum +%= @reduce(.Add, vacc);
                }
            } else if (order >= 8) {
                var s0: S = 0;
                var s1: S = 0;
                var s2: S = 0;
                var s3: S = 0;
                while (k + 4 <= order) : (k += 4) {
                    s0 +%= self.weights[k] *% toConv(previous[k]);
                    s1 +%= self.weights[k + 1] *% toConv(previous[k + 1]);
                    s2 +%= self.weights[k + 2] *% toConv(previous[k + 2]);
                    s3 +%= self.weights[k + 3] *% toConv(previous[k + 3]);
                }
                sum +%= (s0 +% s1) +% (s2 +% s3);
            }
            for (self.weights[k..order], previous[k..order]) |weight, latent| {
                sum +%= weight *% toConv(latent);
            }
            return fromConv(nonNegative(sum) >> self.quantization);
        }
        /// Vectorized prediction across `lanes` consecutive positions at once:
        /// works for every `order >= 1`, including the recommended `order == 6`.
        inline fn predictLanes(self: *const @This(), comptime lanes: comptime_int, rest: []const L) @Vector(lanes, L) {
            const V = @Vector(lanes, S);
            const U = @Int(.unsigned, @bitSizeOf(S));
            var acc: V = @splat(self.bias);
            for (0..self.order) |k| {
                const w: V = @splat(self.weights[k]);
                const p: V = @intCast(@as(@Vector(lanes, L), rest[k..][0..lanes].*));
                acc +%= w *% p;
            }
            const non_neg: V = @max(acc, @as(V, @splat(0)));
            const shifted = non_neg >> @as(@Vector(lanes, std.math.Log2Int(S)), @splat(self.quantization));
            return @truncate(@as(@Vector(lanes, U), @bitCast(shifted)));
        }
    };
}

/// Delta encodes one page in place and writes its first `config.order`
/// latents (zero-padded for a shorter page) to `state`. Leaves junk in the
/// first `config.order` latents.
pub noinline fn encodeInPlace(comptime L: type, config: *const Conv1Config, latents: []L, state: []L) void {
    const params = Params(L).init(config);
    const order = params.order;
    std.debug.assert(state.len == order);
    const state_n = @min(order, latents.len);
    @memset(state, 0);
    @memcpy(state[0..state_n], latents[0..state_n]);

    // `predictions[k]` is the prediction of latent `start + k`; the first
    // `order` slots carry over from the end of the previous batch.
    var predictions: [encode_batch_size + max_order]L = @splat(0);
    var start: usize = 0;
    const vec_lanes = comptime if (L == u32) 4 else (simd.registerLanes(number.Conv(L)) orelse 1);
    while (start < latents.len) {
        const end = @min(start + encode_batch_size, latents.len);
        const rest = latents[start..];
        const n_predictable = if (rest.len >= order) @min(rest.len - order + 1, encode_batch_size) else 0;
        var i: usize = 0;
        if (comptime L == u32 and builtin.cpu.arch == .aarch64 and aarch64.assembles) {
            if (order >= 1 and order <= 8) {
                switch (@as(u4, @intCast(order))) {
                    inline 1...8 => |ord| {
                        i = aarch64.conv1PredictBatchU32Asm(ord, &params.weights, params.bias, params.quantization, rest.ptr, predictions[order..].ptr, n_predictable);
                    },
                    else => {},
                }
            }
        }
        if (comptime vec_lanes > 1) {
            while (i + vec_lanes <= n_predictable) : (i += vec_lanes) {
                predictions[order + i ..][0..vec_lanes].* = params.predictLanes(vec_lanes, rest[i..]);
            }
        }
        while (i < n_predictable) : (i += 1) {
            predictions[order + i] = params.predict(rest[i..]);
        }
        // Only now overwrite this batch: the predictions above needed its
        // original latents.
        const chunk_len = end - start;
        var j: usize = 0;
        if (comptime simd.lanes(L)) |lanes| {
            const V = @Vector(lanes, L);
            const mid_v: V = @splat(number.mid(L));
            while (j + lanes <= chunk_len) : (j += lanes) {
                const cur: V = latents[start + j ..][0..lanes].*;
                const pred: V = predictions[j..][0..lanes].*;
                latents[start + j ..][0..lanes].* = (cur -% pred) ^ mid_v;
            }
        }
        for (latents[start + j .. end], predictions[j..chunk_len]) |*latent, prediction| {
            latent.* = center.toggle(L, latent.* -% prediction);
        }
        @memcpy(predictions[0..order], predictions[encode_batch_size..][0..order]);
        start = end;
    }
}

/// Decodes one batch in place. `state` holds the `config.order` latents that
/// precede the batch and is advanced to those preceding the next one.
pub noinline fn decodeInPlace(comptime L: type, config: *const Conv1Config, state: []L, latents: []L) void {
    std.debug.assert(state.len == config.order and latents.len <= constants.full_batch_n);
    const params = Params(L).init(config);
    if (params.order == 6) return decodeOrder6(L, &params, state[0..6], latents);

    const order = params.order;
    var residuals: [constants.full_batch_n + max_order]L = undefined;
    @memcpy(residuals[0..order], state);
    center.copyToggled(L, residuals[order..][0..latents.len], latents);
    for (order..order + latents.len) |i| {
        residuals[i] +%= params.predict(residuals[i - order ..]);
    }
    @memcpy(latents, residuals[0..latents.len]);
    @memcpy(state, residuals[latents.len..][0..order]);
}

/// Order 6 is the recommended order and gets a specialization: each decoded
/// latent adds its contribution to the next six partial predictions, which
/// shortens the dependency chain between consecutive latents.
fn decodeOrder6(comptime L: type, params: *const Params(L), state: *[6]L, latents: []L) void {
    const P = Params(L);
    const S = number.Conv(L);
    const order = 6;
    var s = state.*;
    var weights_rev: [order]S = undefined;
    for (&weights_rev, 0..) |*weight, k| weight.* = params.weights[order - 1 - k];
    var next: [order]S = @splat(params.bias);
    for (0..order) |i| {
        for (order - 1 - i..order) |j| next[i + j + 1 - order] +%= weights_rev[j] *% P.toConv(s[i]);
    }

    if (comptime @bitSizeOf(S) <= 32) {
        const V = @Vector(8, S);
        var next_vec: V = .{ next[0], next[1], next[2], next[3], next[4], next[5], 0, 0 };
        const weights_vec: V = .{ weights_rev[0], weights_rev[1], weights_rev[2], weights_rev[3], weights_rev[4], weights_rev[5], 0, 0 };
        // Feed `params.bias` directly into lane 5 via the shuffle second operand,
        // removing an extra vector addition from the critical dependency chain.
        const bias_vec: V = @splat(params.bias);
        const shift_mask = [8]i32{ 1, 2, 3, 4, 5, -1, -1, -1 };
        for (latents) |*latent| {
            const decoded = P.fromConv(P.nonNegative(next_vec[0]) >> params.quantization) +% center.toggle(L, latent.*);
            latent.* = s[0];
            inline for (0..order - 1) |k| s[k] = s[k + 1];
            s[order - 1] = decoded;

            const decoded_conv = P.toConv(decoded);
            const shifted = @shuffle(S, next_vec, bias_vec, shift_mask);
            next_vec = shifted +% weights_vec *% @as(V, @splat(decoded_conv));
        }
        state.* = s;
        return;
    }

    for (latents) |*latent| {
        const decoded = P.fromConv(P.nonNegative(next[0]) >> params.quantization) +% center.toggle(L, latent.*);
        latent.* = s[0];
        inline for (0..order - 1) |k| s[k] = s[k + 1];
        s[order - 1] = decoded;

        const decoded_conv = P.toConv(decoded);
        inline for (0..order - 1) |k| next[k] = next[k + 1] +% weights_rev[k] *% decoded_conv;
        next[order - 1] = params.bias +% weights_rev[order - 1] *% decoded_conv;
    }
    state.* = s;
}

/// A dense column-major matrix; just enough linear algebra for the fit.
const Matrix = struct {
    data: []f64,
    h: usize,
    w: usize,

    fn init(gpa: Allocator, h: usize, w: usize) Allocator.Error!Matrix {
        const data = try gpa.alloc(f64, h * w);
        @memset(data, 0.0);
        return .{ .data = data, .h = h, .w = w };
    }

    fn deinit(self: *Matrix, gpa: Allocator) void {
        gpa.free(self.data);
        self.data = &.{};
    }

    inline fn get(self: *const Matrix, i: usize, j: usize) f64 {
        return self.data[i + j * self.h];
    }

    inline fn set(self: *Matrix, i: usize, j: usize, value: f64) void {
        self.data[i + j * self.h] = value;
    }

    /// Replaces a positive semi-definite matrix `X` by the lower triangular
    /// `L` with `X = L L^T` (Cholesky–Crout).
    fn choleskyInPlace(self: *Matrix) void {
        std.debug.assert(self.h == self.w);
        const h = self.h;
        for (0..h) |j| {
            for (0..j) |i| self.set(i, j, 0.0);
            var s: f64 = 0.0;
            // Fused multiply-adds accumulate fewer rounding errors.
            for (0..j) |k| s = @mulAdd(f64, self.get(j, k), self.get(j, k), s);
            const diagonal = @sqrt(@max(self.get(j, j) - s, 0.0));
            self.set(j, j, diagonal);
            const scale = if (diagonal == 0.0) 0.0 else 1.0 / diagonal;
            for (j + 1..h) |i| {
                var t: f64 = 0.0;
                for (0..j) |k| t = @mulAdd(f64, self.get(i, k), self.get(j, k), t);
                self.set(i, j, scale * (self.get(i, j) - t));
            }
        }
    }

    /// Solves `self * x = y` in place for lower triangular `self`.
    fn forwardSubInPlace(self: *const Matrix, y: *Matrix) void {
        std.debug.assert(self.h == self.w and self.h == y.h);
        for (0..y.w) |k| {
            for (0..self.h) |j| {
                const value = y.get(j, k) / self.get(j, j);
                y.set(j, k, value);
                for (j + 1..self.h) |i| y.set(i, k, y.get(i, k) - value * self.get(i, j));
            }
        }
    }

    /// Solves `self^T * x = y` in place for lower triangular `self`.
    fn transposedBackwardSubInPlace(self: *const Matrix, y: *Matrix) void {
        std.debug.assert(self.h == self.w and self.h == y.h);
        for (0..y.w) |k| {
            var j = self.h;
            while (j > 0) {
                j -= 1;
                const value = y.get(j, k) / self.get(j, j);
                y.set(j, k, value);
                for (0..j) |i| y.set(i, k, y.get(i, k) - value * self.get(j, i));
            }
        }
    }
};

/// Dot products of `v` with itself at lags `0..order`, over the first
/// `v.len - order` positions. The main loop walks in batches so every lag
/// reuses cached data, and adds up several lags in one pass over a batch,
/// each in four partial sums (`addBatchDots`).
fn addBatchDotsRange(v: []const f64, count: usize, dots: []f64) void {
    var sep: usize = 0;
    while (sep + 4 <= count) : (sep += 4) addBatchDots(4, v, sep, dots[sep..][0..4]);
    if (sep + 2 <= count) {
        addBatchDots(2, v, sep, dots[sep..][0..2]);
        sep += 2;
    }
    if (sep < count) addBatchDots(1, v, sep, dots[sep..][0..1]);
}

fn initialAutocovDots(v: []const f64, order: usize, dots: []f64) void {
    std.debug.assert(dots.len == order + 1 and v.len >= order);
    @memset(dots, 0.0);
    const n = v.len;
    const batched_n = (n - order) / encode_batch_size * encode_batch_size;
    var start: usize = 0;
    while (start < batched_n) : (start += encode_batch_size) {
        addBatchDotsRange(v[start..], order + 1, dots);
    }
    for (batched_n..n - order) |i| {
        for (dots, 0..) |*dot, sep| dot.* += v[i] * v[i + sep];
    }
}

/// Adds to `dots[k]` the dot product of the batch at `v` with the batch
/// `first_sep + k` elements later, each in four partial sums: those of the
/// elements at `i % 4 == 0, 1, 2, 3`. That is the order of the additions
/// of the reference implementation, so the fit comes out the same to the
/// bit; doing several separations in one pass only lets the processor run
/// their chains side by side, which one separation at a time could not.
inline fn addBatchDots(comptime count: usize, v: []const f64, first_sep: usize, dots: *[count]f64) void {
    const V = @Vector(4, f64);
    var partials: [count]V = @splat(@splat(0.0));
    var i: usize = 0;
    while (i < encode_batch_size) : (i += 4) {
        const here: V = v[i..][0..4].*;
        inline for (&partials, 0..) |*partial, k| {
            const later: V = v[i + first_sep + k ..][0..4].*;
            partial.* += here * later;
        }
    }
    inline for (dots, partials) |*dot, partial| dot.* += (partial[0] + partial[1]) + (partial[2] + partial[3]);
}

/// Builds `X^T X` and `X^T y` of the regression of each element of `v` on the
/// `order` elements before it and a constant. Rolling dot products make this
/// O(n * order + order^2) instead of O(n * order^2). `initial_sum` is the
/// sum of `v[0 .. v.len - order]` as `serialSum` adds it up.
fn buildAutocovMats(v: []const f64, order: usize, initial_sum: f64, regularization: f64, xtx: *Matrix, xty: *Matrix) void {
    const n = v.len;
    var dots: [max_order + 1]f64 = undefined;
    initialAutocovDots(v, order, dots[0 .. order + 1]);
    buildAutocovMatsFromBounds(n, dots[0 .. order + 1], v[0..order], v[n - order .. n], order, initial_sum, regularization, xtx, xty);
}

fn buildAutocovMatsFromBounds(
    n: usize,
    dots: []const f64,
    head: []const f64,
    tail: []const f64,
    order: usize,
    initial_sum: f64,
    regularization: f64,
    xtx: *Matrix,
    xty: *Matrix,
) void {
    std.debug.assert(dots.len == order + 1 and head.len == order and tail.len == order);
    for (0..order) |i| {
        xtx.set(i, 0, dots[i]);
        xtx.set(0, i, dots[i]);
    }
    xtx.set(order, 0, initial_sum);
    xtx.set(0, order, initial_sum);
    xty.set(0, 0, dots[order]);
    for (1..order) |i| {
        for (1..i + 1) |j| {
            const dot = xtx.get(i - 1, j - 1) + (tail[i - 1] * tail[j - 1] - head[i - 1] * head[j - 1]);
            xtx.set(i, j, dot);
            xtx.set(j, i, dot);
        }
        const sum = xtx.get(order, i - 1) + (tail[i - 1] - head[i - 1]);
        xtx.set(order, i, sum);
        xtx.set(i, order, sum);
    }
    for (1..order) |i| {
        xty.set(i, 0, xtx.get(order - 1, i - 1) + (tail[i - 1] * tail[order - 1] - head[i - 1] * head[order - 1]));
    }
    xtx.set(order, order, @floatFromInt(n - order));
    xty.set(order, 0, xtx.get(order, order - 1) + (tail[order - 1] - head[order - 1]));
    // The values are integers, so even a small ridge term keeps the Cholesky
    // decomposition stable.
    for (0..order + 1) |i| xtx.set(i, i, xtx.get(i, i) + regularization);
}

/// The sum of `v` one element after another, as the reference
/// implementation adds it up.
fn serialSum(v: []const f64) f64 {
    var sum: f64 = 0.0;
    for (v) |value| sum += value;
    return sum;
}

inline fn centerSlice(comptime L: type, src: []const L, pivot_f: f64, dst: []f64) void {
    std.debug.assert(src.len == dst.len);
    const lanes = 8;
    const V = @Vector(lanes, f64);
    var i: usize = 0;
    if (comptime L == u32 and x86_64.has_avx2 and !x86_64.has_avx512dq) {
        // AVX2 has native signed `vcvtdq2pd` but no unsigned `u32 -> f64`.
        // Shifting by 2^31 keeps every value an exact integer in `f64`.
        const sign_v: @Vector(lanes, u32) = @splat(0x8000_0000);
        const adj_pivots: V = @splat(pivot_f - 2147483648.0);
        while (i + lanes <= src.len) : (i += lanes) {
            const signed: @Vector(lanes, i32) = @bitCast(@as(@Vector(lanes, u32), src[i..][0..lanes].*) ^ sign_v);
            dst[i..][0..lanes].* = @as(V, @floatFromInt(signed)) - adj_pivots;
        }
    } else {
        const pivots: V = @splat(pivot_f);
        while (i + lanes <= src.len) : (i += lanes) {
            const values: V = @floatFromInt(@as(@Vector(lanes, L), src[i..][0..lanes].*));
            dst[i..][0..lanes].* = values - pivots;
        }
    }
    for (src[i..], dst[i..]) |latent, *value| value.* = @as(f64, @floatFromInt(latent)) - pivot_f;
}

/// Writes the latents less `pivot` to `centered` and returns the sum of all
/// but the last `order` of them, the same to the bit as `serialSum` of
/// them. The centered values are integers below 2^bits in magnitude: while
/// there are at most 2^(53 - bits) of them, every partial sum is an integer
/// below 2^53, which a double holds exactly, so every order of the
/// additions gives the same sum. Longer chunks are summed serially.
fn centerLatents(comptime L: type, latents: []const L, pivot: L, order: usize, centered: []f64) f64 {
    std.debug.assert(centered.len == latents.len and latents.len >= order);
    const lanes = 8;
    const V = @Vector(lanes, f64);
    const pivot_f: f64 = @floatFromInt(pivot);
    const pivots: V = @splat(pivot_f);
    var sums: V = @splat(0.0);
    var i: usize = 0;
    // Both values are exact in a double and so is their difference.
    while (i + lanes <= latents.len) : (i += lanes) {
        const values: V = @floatFromInt(@as(@Vector(lanes, L), latents[i..][0..lanes].*));
        const diffs = values - pivots;
        centered[i..][0..lanes].* = diffs;
        sums += diffs;
    }
    for (latents[i..], centered[i..]) |latent, *value| value.* = @as(f64, @floatFromInt(latent)) - pivot_f;
    const summed_n = latents.len - order;
    if (latents.len > (@as(u64, 1) << (53 - @bitSizeOf(L)))) return serialSum(centered[0..summed_n]);
    var sum = @reduce(.Add, sums);
    for (centered[i..]) |value| sum += value;
    for (centered[summed_n..]) |value| sum -= value;
    return sum;
}

/// Fits the weights and bias for a chunk's latents. Returns null when the
/// chunk is too short or the fit is not usable, in which case the caller
/// falls back to no delta encoding. Requires `1 <= order <= 32`.
pub fn chooseConfig(comptime L: type, gpa: Allocator, order: usize, latents: []const L) Allocator.Error!?Conv1Config {
    comptime std.debug.assert(@bitSizeOf(L) <= 32);
    std.debug.assert(order >= 1 and order <= max_order);
    _ = gpa;
    const n = latents.len;
    if (n < order + 1) return null;
    const pivot = sort_utils.choosePivot(L, latents);
    const pivot_f: f64 = @floatFromInt(pivot);

    // Center, dot, and sum inside a stack sliding window so no chunk-sized
    // `f64` array is allocated, keeping the exact reference summation order.
    var head: [max_order]f64 = undefined;
    var tail: [max_order]f64 = undefined;
    centerSlice(L, latents[0..order], pivot_f, head[0..order]);
    centerSlice(L, latents[n - order .. n], pivot_f, tail[0..order]);

    var dots: [max_order + 1]f64 = @splat(0.0);
    const m = n - order;
    const batched_n = m / encode_batch_size * encode_batch_size;
    const use_serial_sum = n > (@as(u64, 1) << (53 - @bitSizeOf(L)));
    var serial_sum: f64 = 0.0;
    const lanes = 8;
    var vec_sums: @Vector(lanes, f64) = @splat(0.0);
    var rem_sum: f64 = 0.0;

    var win: [encode_batch_size + max_order]f64 = undefined;
    if (batched_n > 0) {
        var start: usize = 0;
        while (start < batched_n) : (start += encode_batch_size) {
            if (start == 0) {
                centerSlice(L, latents[0 .. encode_batch_size + order], pivot_f, win[0 .. encode_batch_size + order]);
            } else {
                // `order <= max_order < encode_batch_size`, so slices never overlap.
                @memcpy(win[0..order], win[encode_batch_size .. encode_batch_size + order]);
                centerSlice(L, latents[start + order .. start + encode_batch_size + order], pivot_f, win[order .. encode_batch_size + order]);
            }
            if (use_serial_sum) {
                for (win[0..encode_batch_size]) |val| serial_sum += val;
            } else {
                var i: usize = 0;
                while (i < encode_batch_size) : (i += lanes) {
                    vec_sums += win[i..][0..lanes].*;
                }
            }
            addBatchDotsRange(&win, order + 1, dots[0 .. order + 1]);
        }
    }
    const tail_elems = m - batched_n;
    if (tail_elems > 0) {
        if (batched_n > 0) {
            @memcpy(win[0..order], win[encode_batch_size .. encode_batch_size + order]);
            centerSlice(L, latents[batched_n + order .. n], pivot_f, win[order .. tail_elems + order]);
        } else {
            centerSlice(L, latents[0..n], pivot_f, win[0..n]);
        }
        if (use_serial_sum) {
            for (win[0..tail_elems]) |val| serial_sum += val;
        } else {
            var i: usize = 0;
            while (i + lanes <= tail_elems) : (i += lanes) {
                vec_sums += win[i..][0..lanes].*;
            }
            for (win[i..tail_elems]) |val| rem_sum += val;
        }
        for (0..tail_elems) |i| {
            for (dots[0 .. order + 1], 0..) |*dot, sep| dot.* += win[i] * win[i + sep];
        }
    }
    const initial_sum = if (use_serial_sum) serial_sum else @reduce(.Add, vec_sums) + rem_sum;

    var xtx_data: [(max_order + 1) * (max_order + 1)]f64 = @splat(0.0);
    var beta_data: [max_order + 1]f64 = @splat(0.0);
    var xtx: Matrix = .{ .data = xtx_data[0 .. (order + 1) * (order + 1)], .h = order + 1, .w = order + 1 };
    var beta: Matrix = .{ .data = beta_data[0 .. order + 1], .h = order + 1, .w = 1 };
    buildAutocovMatsFromBounds(n, dots[0 .. order + 1], head[0..order], tail[0..order], order, initial_sum, l2_regularization, &xtx, &beta);
    xtx.choleskyInPlace();
    xtx.forwardSubInPlace(&beta);
    xtx.transposedBackwardSubInPlace(&beta);
    return quantizeFit(L, beta.data, order, pivot_f);
}

/// Turns the float fit (`order` weights, then the bias of the centered
/// problem) into integers at the largest quantization that cannot overflow.
fn quantizeFit(comptime L: type, fit: []const f64, order: usize, pivot: f64) ?Conv1Config {
    const S = number.Conv(L);
    var total_weight: f64 = 0.0;
    var total_abs_weight: f64 = 0.0;
    for (fit[0..order]) |weight| {
        total_abs_weight += @abs(weight);
        total_weight += weight;
    }
    if (!std.math.isFinite(total_weight) or !std.math.isFinite(total_abs_weight)) return null;
    const float_bias = (1.0 - total_weight) * pivot + fit[order];
    // Rounding may double a weight (0.5 -> 1), so the largest value the
    // arithmetic can reach is 2^quantization * 2 * (total_abs_weight * max
    // latent + |bias|); that must fit the accumulator.
    const conv_max: f64 = @floatFromInt(std.math.maxInt(S));
    const latent_max: f64 = @floatFromInt(std.math.maxInt(L));
    const headroom = @floor(@log2(conv_max / (total_abs_weight * latent_max + @abs(float_bias) + 1.0)));
    const quantization = @min(
        number.saturatingIntFromFloat(i32, headroom) - 1,
        @as(i32, constants.max_conv1_delta_quantization),
        @as(i32, @bitSizeOf(S)) - 1,
    );
    if (quantization < 0) return null;

    const factor = std.math.ldexp(@as(f64, 1.0), quantization);
    var config: Conv1Config = .{
        .quantization = @intCast(quantization),
        .bias = number.saturatingIntFromFloat(i64, float_bias * factor),
        .order = @intCast(order),
    };
    for (config.weights[0..order], fit[0..order]) |*dst, weight| {
        const quantized = number.saturatingIntFromFloat(i64, @round(weight * factor));
        // Weights are stored in 32 bits; a fit that does not fit is useless.
        dst.* = std.math.cast(i32, quantized) orelse return null;
    }
    return config;
}

fn matrixFromRows(gpa: Allocator, comptime h: usize, comptime w: usize, rows: [h][w]f64) !Matrix {
    var m = try Matrix.init(gpa, h, w);
    for (rows, 0..) |row, i| {
        for (row, 0..) |value, j| m.set(i, j, value);
    }
    return m;
}

test "buildAutocovMats matches the reference example" {
    const gpa = std.testing.allocator;
    var xtx = try Matrix.init(gpa, 3, 3);
    defer xtx.deinit(gpa);
    var xty = try Matrix.init(gpa, 3, 1);
    defer xty.deinit(gpa);
    const v = [_]f64{ 1.0, 2.0, -1.0, 5.0, -3.0 };
    buildAutocovMats(&v, 2, serialSum(v[0..3]), 0.7, &xtx, &xty);
    try std.testing.expectEqualSlices(f64, &.{ 6.7, -5.0, 2.0, -5.0, 30.7, 6.0, 2.0, 6.0, 3.7 }, xtx.data);
    try std.testing.expectEqualSlices(f64, &.{ 12.0, -22.0, 1.0 }, xty.data);
}

test "initialAutocovDots agrees with the direct sum across the batched path" {
    var prng: std.Random.DefaultPrng = .init(0xd075);
    var v: [1200]f64 = undefined;
    for (&v) |*value| value.* = @floatFromInt(prng.random().intRangeAtMost(i32, -50, 50));
    for ([_]usize{ 1, 6, 32 }) |order| {
        var dots: [33]f64 = undefined;
        initialAutocovDots(&v, order, dots[0 .. order + 1]);
        for (dots[0 .. order + 1], 0..) |dot, sep| {
            var expected: f64 = 0.0;
            for (0..v.len - order) |i| expected += v[i] * v[i + sep];
            try std.testing.expectEqual(expected, dot);
        }
    }
}

test "Matrix.choleskyInPlace recovers the lower triangle" {
    const gpa = std.testing.allocator;
    var a = try matrixFromRows(gpa, 3, 3, .{ .{ 0.01, -0.2, -0.4 }, .{ -0.2, 13.0, 23.0 }, .{ -0.4, 23.0, 77.0 } });
    defer a.deinit(gpa);
    var l = try matrixFromRows(gpa, 3, 3, .{ .{ 0.1, 0.0, 0.0 }, .{ -2.0, 3.0, 0.0 }, .{ -4.0, 5.0, 6.0 } });
    defer l.deinit(gpa);
    a.choleskyInPlace();
    for (a.data, l.data) |actual, expected| try std.testing.expectApproxEqAbs(expected, actual, 1e-12);
}

test "Matrix substitutions solve triangular systems" {
    const gpa = std.testing.allocator;
    var a = try matrixFromRows(gpa, 2, 2, .{ .{ 2.0, 0.0 }, .{ 3.0, -4.0 } });
    defer a.deinit(gpa);
    var y = try matrixFromRows(gpa, 2, 1, .{ .{1.0}, .{2.0} });
    defer y.deinit(gpa);
    a.forwardSubInPlace(&y);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), y.data[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -0.125), y.data[1], 1e-9);
    y.data[0] = 1.0;
    y.data[1] = 2.0;
    a.transposedBackwardSubInPlace(&y);
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), y.data[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -0.5), y.data[1], 1e-9);
}

test "quantizeFit rejects non-finite fits and keeps headroom" {
    try std.testing.expectEqual(@as(?Conv1Config, null), quantizeFit(u32, &.{ std.math.nan(f64), 0.0 }, 1, 0.0));
    try std.testing.expectEqual(@as(?Conv1Config, null), quantizeFit(u32, &.{ std.math.inf(f64), 0.0 }, 1, 0.0));
    // A weight so large that no quantization leaves room in the accumulator.
    try std.testing.expectEqual(@as(?Conv1Config, null), quantizeFit(u8, &.{ 1.0e6, 0.0 }, 1, 0.0));
    const config = quantizeFit(u16, &.{ 2.0, -1.0, 3.5 }, 2, 0.0).?;
    try std.testing.expectEqual(@as(u32, 12), config.quantization);
    try std.testing.expectEqualSlices(i32, &.{ 8192, -4096 }, config.weightSlice());
    try std.testing.expectEqual(@as(i64, 14336), config.bias);
}

/// The dot products as the reference implementation adds them: one
/// separation at a time, in four partial sums each.
fn referenceAutocovDots(v: []const f64, order: usize, dots: []f64) void {
    @memset(dots, 0.0);
    const n = v.len;
    const batched_n = (n - order) / encode_batch_size * encode_batch_size;
    var start: usize = 0;
    while (start < batched_n) : (start += encode_batch_size) {
        for (dots, 0..) |*dot, sep| {
            var partial: [4]f64 = @splat(0.0);
            var i = start;
            while (i < start + encode_batch_size) : (i += 4) {
                inline for (0..4) |lane| partial[lane] += v[i + lane] * v[i + sep + lane];
            }
            dot.* += (partial[0] + partial[1]) + (partial[2] + partial[3]);
        }
    }
    for (batched_n..n - order) |i| {
        for (dots, 0..) |*dot, sep| dot.* += v[i] * v[i + sep];
    }
}

test "initialAutocovDots adds in the order of the reference, to the bit" {
    var prng: std.Random.DefaultPrng = .init(0xd075);
    const random = prng.random();
    var v: [3 * encode_batch_size + 77]f64 = undefined;
    for (&v) |*value| value.* = @as(f64, @floatFromInt(random.intRangeAtMost(i32, -40_000, 40_000))) + random.float(f64);
    for ([_]usize{ 40, encode_batch_size + 1, v.len }) |n| {
        for (1..max_order + 1) |order| {
            var got: [max_order + 1]f64 = undefined;
            var want: [max_order + 1]f64 = undefined;
            initialAutocovDots(v[0..n], order, got[0 .. order + 1]);
            referenceAutocovDots(v[0..n], order, want[0 .. order + 1]);
            for (got[0 .. order + 1], want[0 .. order + 1]) |g, w| try std.testing.expectEqual(@as(u64, @bitCast(w)), @as(u64, @bitCast(g)));
        }
    }
}

test "centerLatents sums the same to the bit as the serial sum" {
    var prng: std.Random.DefaultPrng = .init(0xce47);
    const random = prng.random();
    var latents: [1000]u32 = undefined;
    var centered: [1000]f64 = undefined;
    for ([_]u32{ 0, 1 << 31, std.math.maxInt(u32) }) |pivot| {
        for (&latents) |*latent| latent.* = random.int(u32);
        for ([_]usize{ 1, 7, 8, 9, 999, 1000 }) |n| {
            for ([_]usize{ 0, 1, 6 }) |order| {
                if (order > n) continue;
                const sum = centerLatents(u32, latents[0..n], pivot, order, centered[0..n]);
                try std.testing.expectEqual(@as(u64, @bitCast(serialSum(centered[0 .. n - order]))), @as(u64, @bitCast(sum)));
                for (latents[0..n], centered[0..n]) |latent, value| {
                    const want: f64 = if (latent < pivot) -@as(f64, @floatFromInt(pivot - latent)) else @floatFromInt(latent - pivot);
                    try std.testing.expectEqual(@as(u64, @bitCast(want)), @as(u64, @bitCast(value)));
                }
            }
        }
    }
}
