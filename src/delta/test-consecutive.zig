//! Tests of the public declarations of `consecutive.zig`.

const std = @import("std");
const consecutive = @import("consecutive.zig");
const expectEqualSlices = std.testing.expectEqualSlices;

test "consecutive encode then decode in two batches restores the latents" {
    const original = [_]u32{ 2, 2, 1, std.math.maxInt(u32), 0 };
    var deltas = original;
    var moments: [2]u32 = undefined;
    consecutive.encodeInPlace(u32, &deltas, &moments);
    try expectEqualSlices(u32, &.{ 2, 0 }, &moments);

    // Encoding leaves junk at the front; decoding wants junk at the end.
    var to_decode = [_]u32{ deltas[2], deltas[3], deltas[4], 1337, 1337 };
    consecutive.decodeInPlace(u32, &moments, to_decode[0..3]);
    try expectEqualSlices(u32, original[0..3], to_decode[0..3]);
    consecutive.decodeInPlace(u32, &moments, to_decode[3..]);
    try expectEqualSlices(u32, original[3..], to_decode[3..]);
}

test "consecutive handles pages shorter than the order and order zero" {
    var short = [_]u16{ 7, 9 };
    var moments: [5]u16 = undefined;
    consecutive.encodeInPlace(u16, &short, &moments);
    try expectEqualSlices(u16, &.{ 7, 2, 0, 0, 0 }, &moments);
    var out: [2]u16 = @splat(0x8000);
    consecutive.decodeInPlace(u16, &moments, &out);
    try expectEqualSlices(u16, &.{ 7, 9 }, &out);

    var empty: [0]u64 = .{};
    var no_moments: [0]u64 = .{};
    consecutive.encodeInPlace(u64, &empty, &no_moments);
    consecutive.decodeInPlace(u64, &no_moments, &empty);
    var untouched = [_]u8{ 1, 2, 3 };
    var none: [0]u8 = .{};
    consecutive.encodeInPlace(u8, &untouched, &none);
    try expectEqualSlices(u8, &.{ 129, 130, 131 }, &untouched);
}

test "consecutive round-trips every order and latent type on random data" {
    var prng: std.Random.DefaultPrng = .init(0xc025);
    const random = prng.random();
    inline for (.{ u8, u16, u32, u64 }) |L| {
        for (0..8) |order| {
            var original: [700]L = undefined;
            for (&original) |*latent| latent.* = random.int(L);
            var encoded = original;
            var moments: [7]L = undefined;
            consecutive.encodeInPlace(L, &encoded, moments[0..order]);
            // The body is everything after the junk, padded for the delay.
            var body: [700]L = @splat(0);
            @memcpy(body[0 .. 700 - order], encoded[order..]);
            var start: usize = 0;
            while (start < 700) : (start += 256) {
                const end = @min(start + 256, 700);
                consecutive.decodeInPlace(L, moments[0..order], body[start..end]);
            }
            try expectEqualSlices(L, &original, &body);
        }
    }
}
