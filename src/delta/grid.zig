//! Grid delta encoding, a pcodec.zig format extension for data laid out as a
//! row-major grid: images, rasters, simulation fields.
//!
//! Each latent is predicted from three already decoded neighbours:
//!
//!     up_left  up
//!     left     x
//!
//! `left` is `stride` latents back (the count of interleaved channels), `up`
//! is `row_len` back and `up_left` is `row_len + stride` back. Positions
//! before the start of the page read as zero, so a page needs no stored state
//! and may start anywhere in the grid. See `docs/format-extensions.md`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const constants = @import("../constants.zig");
const center = @import("center.zig");
const consecutive = @import("consecutive.zig");
const number = @import("../number.zig");
const simd = @import("../simd.zig");
const x86_64 = @import("../arch/x86_64.zig");
const GridConfig = @import("../meta/delta_encoding.zig").GridConfig;
const Predictor = GridConfig.Predictor;
const full_batch_n = constants.full_batch_n;

/// How many latents the predictor choice looks at.
const predictor_sample_n = 1 << 16;

inline fn predict(comptime L: type, comptime predictor: Predictor, left: L, up: L, up_left: L) L {
    const plane = left +% up -% up_left;
    switch (predictor) {
        .plane => return plane,
        .med => {
            // LOCO-I: clamp the plane prediction between the two direct
            // neighbours, which follows an edge instead of smearing it.
            const lo = @min(left, up);
            const hi = @max(left, up);
            return if (up_left >= hi) lo else if (up_left <= lo) hi else plane;
        },
    }
}

/// The neighbour `distance` back from index `i`, or zero before the page.
inline fn neighbour(comptime L: type, latents: []const L, i: usize, distance: usize) L {
    return if (i >= distance) latents[i - distance] else 0;
}

inline fn predictVector(
    comptime L: type,
    comptime predictor: Predictor,
    comptime lanes: usize,
    left: @Vector(lanes, L),
    up: @Vector(lanes, L),
    up_left: @Vector(lanes, L),
) @Vector(lanes, L) {
    const plane = left +% up -% up_left;
    switch (predictor) {
        .plane => return plane,
        .med => {
            const lo = @min(left, up);
            const hi = @max(left, up);
            return @select(L, up_left >= hi, lo, @select(L, up_left <= lo, hi, plane));
        },
    }
}

/// Delta encodes one page in place. No state is produced and no latent is
/// left as junk.
pub noinline fn encodeInPlace(comptime L: type, config: GridConfig, latents: []L) void {
    switch (config.predictor) {
        inline else => |predictor| encodeWith(L, predictor, config, latents),
    }
}

fn encodeWith(comptime L: type, comptime predictor: Predictor, config: GridConfig, latents: []L) void {
    const left_d: usize = config.stride;
    const up_d: usize = config.row_len;
    const reach = config.reach();
    const mid: L = number.mid(L);
    // Walking backwards keeps every neighbour in its original form.
    var i = latents.len;
    if (comptime simd.lanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        const mid_v: V = @splat(mid);
        while (i >= reach + lanes) : (i -= lanes) {
            const start = i - lanes;
            const cur: V = latents[start..][0..lanes].*;
            const left: V = latents[start - left_d ..][0..lanes].*;
            const up: V = latents[start - up_d ..][0..lanes].*;
            const up_left: V = latents[start - reach ..][0..lanes].*;
            latents[start..][0..lanes].* = (cur -% predictVector(L, predictor, lanes, left, up, up_left)) +% mid_v;
        }
    }
    while (i > reach) {
        i -= 1;
        latents[i] = (latents[i] -% predict(L, predictor, latents[i - left_d], latents[i - up_d], latents[i - reach])) +% mid;
    }
    while (i > 0) {
        i -= 1;
        const left = neighbour(L, latents, i, left_d);
        const up = neighbour(L, latents, i, up_d);
        latents[i] = (latents[i] -% predict(L, predictor, left, up, neighbour(L, latents, i, reach))) +% mid;
    }
}

/// Picks the predictor whose residuals look cheaper on a sample of the
/// chunk: the sum of the bit lengths of the residual magnitudes.
pub fn choosePredictor(comptime L: type, row_len: u32, stride: u32, latents: []const L) Predictor {
    const config: GridConfig = .{ .row_len = row_len, .stride = stride, .predictor = .plane };
    const reach = config.reach();
    if (latents.len <= reach) return .plane;
    const end = @min(latents.len, reach + predictor_sample_n);
    var costs: [2]u64 = @splat(0);
    var i = reach;
    if (comptime simd.lanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        const zero_v: V = @splat(0);
        if (comptime builtin.cpu.arch != .x86_64 or x86_64.has_avx512cd) {
            const bits_v: @Vector(lanes, u32) = @splat(@bitSizeOf(L));
            var acc0: @Vector(lanes, u32) = @splat(0);
            var acc1: @Vector(lanes, u32) = @splat(0);
            while (i + lanes <= end) : (i += lanes) {
                const cur: V = latents[i..][0..lanes].*;
                const left: V = latents[i - stride ..][0..lanes].*;
                const up: V = latents[i - row_len ..][0..lanes].*;
                const up_left: V = latents[i - reach ..][0..lanes].*;
                const plane = left +% up -% up_left;
                const med = @select(L, up_left >= @max(left, up), @min(left, up), @select(L, up_left <= @min(left, up), @max(left, up), plane));
                const r0 = cur -% plane;
                const r1 = cur -% med;
                acc0 += bits_v - @as(@Vector(lanes, u32), @intCast(@clz(@min(r0, zero_v -% r0))));
                acc1 += bits_v - @as(@Vector(lanes, u32), @intCast(@clz(@min(r1, zero_v -% r1))));
            }
            costs[0] = @reduce(.Add, acc0);
            costs[1] = @reduce(.Add, acc1);
        } else {
            // AVX2 lacks vector `@clz`: compute residuals with SIMD, then count bits
            // via scalar `lzcnt` so LLVM never emits emulated vector CLZ.
            var c0: u64 = 0;
            var c1: u64 = 0;
            while (i + lanes <= end) : (i += lanes) {
                const cur: V = latents[i..][0..lanes].*;
                const left: V = latents[i - stride ..][0..lanes].*;
                const up: V = latents[i - row_len ..][0..lanes].*;
                const up_left: V = latents[i - reach ..][0..lanes].*;
                const plane = left +% up -% up_left;
                const med = @select(L, up_left >= @max(left, up), @min(left, up), @select(L, up_left <= @min(left, up), @max(left, up), plane));
                const r0 = cur -% plane;
                const r1 = cur -% med;
                const m0: [lanes]L = @min(r0, zero_v -% r0);
                const m1: [lanes]L = @min(r1, zero_v -% r1);
                inline for (0..lanes) |k| {
                    c0 += @bitSizeOf(L) - @clz(m0[k]);
                    c1 += @bitSizeOf(L) - @clz(m1[k]);
                }
            }
            costs[0] = c0;
            costs[1] = c1;
        }
    }
    for (i..end) |idx| {
        const left = latents[idx - stride];
        const up = latents[idx - row_len];
        const up_left = latents[idx - reach];
        inline for (.{ Predictor.plane, Predictor.med }, 0..) |predictor, k| {
            const residual = latents[idx] -% predict(L, predictor, left, up, up_left);
            costs[k] += @bitSizeOf(L) - @clz(@min(residual, 0 -% residual));
        }
    }
    return if (costs[1] < costs[0]) .med else .plane;
}

/// Decodes the grid delta of one page, batch by batch. The buffer holds the
/// part of the history a prediction can reach, bounded by the page length.
pub fn Decoder(comptime L: type) type {
    return struct {
        buf: []L,
        /// Index in `buf` of the next latent to decode.
        pos: usize,
        /// How many latents before `pos` are kept when the buffer cycles.
        retained: usize,
        left_d: usize,
        up_d: usize,
        up_left_d: usize,
        predictor: Predictor,

        const Self = @This();

        /// `page_n` is the count of numbers in the page.
        pub fn init(gpa: Allocator, config: GridConfig, page_n: usize) Allocator.Error!Self {
            // A distance beyond the page always reads zero, so clamping it
            // to the page length changes nothing and bounds the buffer by
            // what the caller already accepted to decode.
            const cap = @max(page_n, 1);
            const retained = @min(config.reach(), cap);
            const buf = try gpa.alloc(L, 2 * @max(retained, full_batch_n));
            @memset(buf[0..retained], 0);
            return .{
                .buf = buf,
                .pos = retained,
                .retained = retained,
                .left_d = @min(config.stride, cap),
                .up_d = @min(config.row_len, cap),
                .up_left_d = retained,
                .predictor = config.predictor,
            };
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            gpa.free(self.buf);
            self.buf = &.{};
        }

        /// Decodes one batch in place.
        pub noinline fn decodeInPlace(self: *Self, latents: []L) void {
            if (latents.len == 0) return;
            std.debug.assert(latents.len <= full_batch_n);
            if (self.pos + latents.len > self.buf.len) {
                @memmove(self.buf[0..self.retained], self.buf[self.pos - self.retained .. self.pos]);
                self.pos = self.retained;
            }
            switch (self.predictor) {
                inline else => |predictor| self.decodeWith(predictor, latents),
            }
            @memcpy(latents, self.buf[self.pos..][0..latents.len]);
            self.pos += latents.len;
        }

        fn decodeWith(self: *Self, comptime predictor: Predictor, latents: []const L) void {
            const buf = self.buf;
            const pos = self.pos;
            const left_d = self.left_d;
            const up_d = self.up_d;
            const up_left_d = self.up_left_d;
            const mid: L = number.mid(L);
            if (comptime simd.lanes(L)) |lanes| {
                const V = @Vector(lanes, L);
                const mid_vec: V = @splat(mid);
                // When every neighbour lags by at least one full vector, no element
                // in the vector depends on another element in the same vector.
                if (left_d >= lanes and up_d >= lanes and up_left_d >= lanes) {
                    var done: usize = 0;
                    while (done + lanes <= latents.len) : (done += lanes) {
                        const i = pos + done;
                        const residual: V = latents[done..][0..lanes].*;
                        const left: V = buf[i - left_d ..][0..lanes].*;
                        const up: V = buf[i - up_d ..][0..lanes].*;
                        const up_left: V = buf[i - up_left_d ..][0..lanes].*;
                        buf[i..][0..lanes].* = (residual +% mid_vec) +% predictVector(L, predictor, lanes, left, up, up_left);
                    }
                    for (latents[done..], pos + done..) |residual, i| {
                        const prediction = predict(L, predictor, buf[i - left_d], buf[i - up_d], buf[i - up_left_d]);
                        buf[i] = (residual +% mid) +% prediction;
                    }
                    return;
                }
                // Stride 1 with plane prediction splits within each row into a vector
                // vertical delta + residual pass followed by an inclusive prefix sum.
                if (predictor == .plane and left_d == 1 and up_d >= 8) {
                    var done: usize = 0;
                    while (done < latents.len) {
                        const step = @min(up_d, latents.len - done);
                        const base = pos + done;
                        var k: usize = 0;
                        while (k + lanes <= step) : (k += lanes) {
                            const i = base + k;
                            const residual: V = latents[done + k ..][0..lanes].*;
                            const up: V = buf[i - up_d ..][0..lanes].*;
                            const up_left: V = buf[i - up_left_d ..][0..lanes].*;
                            buf[i..][0..lanes].* = (residual +% mid_vec) +% up -% up_left;
                        }
                        while (k < step) : (k += 1) {
                            const i = base + k;
                            buf[i] = (latents[done + k] +% mid) +% buf[i - up_d] -% buf[i - up_left_d];
                        }
                        _ = consecutive.inclusiveSum(L, buf[base - 1], buf[base .. base + step]);
                        done += step;
                    }
                    return;
                }
            }
            if (left_d == 1 and up_d >= 1) {
                var left = buf[pos - 1];
                var up_left = buf[pos - up_left_d];
                for (latents, pos..) |residual, i| {
                    const up = buf[i - up_d];
                    const decoded = (residual ^ mid) +% predict(L, predictor, left, up, up_left);
                    buf[i] = decoded;
                    left = decoded;
                    up_left = up;
                }
                return;
            }
            if (left_d == 3 and up_d >= 3 and up_left_d == up_d + 3) {
                var lefts = [3]L{ buf[pos - 3], buf[pos - 2], buf[pos - 1] };
                var up_lefts = [3]L{ buf[pos - up_left_d], buf[pos - up_left_d + 1], buf[pos - up_left_d + 2] };
                var k: usize = 0;
                while (k + 3 <= latents.len) : (k += 3) {
                    inline for (0..3) |c| {
                        const i = pos + k + c;
                        const up = buf[i - up_d];
                        const decoded = (latents[k + c] ^ mid) +% predict(L, predictor, lefts[c], up, up_lefts[c]);
                        buf[i] = decoded;
                        lefts[c] = decoded;
                        up_lefts[c] = up;
                    }
                }
                for (latents[k..], pos + k..) |residual, i| {
                    const prediction = predict(L, predictor, buf[i - left_d], buf[i - up_d], buf[i - up_left_d]);
                    buf[i] = (residual ^ mid) +% prediction;
                }
                return;
            }
            for (latents, pos..) |residual, i| {
                const prediction = predict(L, predictor, buf[i - left_d], buf[i - up_d], buf[i - up_left_d]);
                buf[i] = (residual ^ mid) +% prediction;
            }
        }
    };
}

test "predict follows the plane and clamps at edges" {
    try std.testing.expectEqual(@as(u8, 12), predict(u8, .plane, 10, 7, 5));
    try std.testing.expectEqual(@as(u8, 254), predict(u8, .plane, 0, 0, 2));
    try std.testing.expectEqual(@as(u8, 10), predict(u8, .med, 10, 7, 5));
    try std.testing.expectEqual(@as(u8, 7), predict(u8, .med, 10, 7, 12));
    try std.testing.expectEqual(@as(u8, 9), predict(u8, .med, 10, 7, 8));
    try std.testing.expectEqual(@as(u8, 10), predict(u8, .med, 10, 10, 10));
}

test "neighbour reads zero before the page" {
    const latents = [_]u16{ 4, 5, 6 };
    try std.testing.expectEqual(@as(u16, 5), neighbour(u16, &latents, 2, 1));
    try std.testing.expectEqual(@as(u16, 4), neighbour(u16, &latents, 2, 2));
    try std.testing.expectEqual(@as(u16, 0), neighbour(u16, &latents, 2, 3));
}
