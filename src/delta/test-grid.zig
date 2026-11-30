//! Tests of the public declarations of `grid.zig`.

const std = @import("std");
const grid = @import("grid.zig");
const GridConfig = @import("../meta/delta_encoding.zig").GridConfig;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const gpa = std.testing.allocator;

/// Encodes `original` as one page and decodes it in batches.
fn expectRoundTrip(comptime L: type, config: GridConfig, original: []const L) !void {
    const encoded = try gpa.dupe(L, original);
    defer gpa.free(encoded);
    grid.encodeInPlace(L, config, encoded);
    var decoder = try grid.Decoder(L).init(gpa, config, original.len);
    defer decoder.deinit(gpa);
    var start: usize = 0;
    while (start < encoded.len) : (start += 256) {
        const batch = encoded[start..@min(start + 256, encoded.len)];
        decoder.decodeInPlace(batch);
    }
    try expectEqualSlices(L, original, encoded);
}

test "grid encodes a plane to zero residuals past the first row and column" {
    // value = 3 * column + 5 * row is exactly predicted by the plane.
    var latents: [6 * 4]u32 = undefined;
    for (&latents, 0..) |*latent, i| latent.* = @intCast(3 * (i % 6) + 5 * (i / 6));
    const config: GridConfig = .{ .row_len = 6, .stride = 1, .predictor = .plane };
    var encoded = latents;
    grid.encodeInPlace(u32, config, &encoded);
    const mid: u32 = 1 << 31;
    for (encoded, 0..) |residual, i| {
        if (i / 6 >= 1 and i % 6 >= 1) try expectEqual(mid, residual);
    }
    try expectEqual(mid, encoded[0]);
    try expectEqual(mid +% 3, encoded[1]);
    try expectRoundTrip(u32, config, &latents);
}

test "grid round-trips random data for both predictors and all latent types" {
    var prng: std.Random.DefaultPrng = .init(0x961d);
    const random = prng.random();
    inline for (.{ u8, u16, u32, u64 }) |L| {
        var original: [3000]L = undefined;
        for (&original) |*latent| latent.* = random.int(L);
        for ([_]GridConfig.Predictor{ .plane, .med }) |predictor| {
            for ([_][2]u32{ .{ 1, 1 }, .{ 7, 1 }, .{ 12, 3 }, .{ 300, 4 }, .{ 2999, 1 }, .{ 3000, 256 }, .{ 1 << 24, 256 } }) |shape| {
                const config: GridConfig = .{ .row_len = shape[0], .stride = shape[1], .predictor = predictor };
                try expectRoundTrip(L, config, &original);
                try expectRoundTrip(L, config, original[0..1]);
                try expectRoundTrip(L, config, original[0..257]);
            }
        }
    }
}

test "grid Decoder bounds its buffer by the page length" {
    const config: GridConfig = .{ .row_len = 1 << 24, .stride = 200, .predictor = .med };
    var decoder = try grid.Decoder(u64).init(gpa, config, 10);
    defer decoder.deinit(gpa);
    try expectEqual(@as(usize, 512), decoder.buf.len);
    var empty_page = try grid.Decoder(u8).init(gpa, config, 0);
    defer empty_page.deinit(gpa);
    var none: [0]u8 = .{};
    empty_page.decodeInPlace(&none);
    try expectRoundTrip(u8, config, &.{});
}

test "choosePredictor prefers med around spikes and plane on gradients" {
    // An isolated spike makes the plane overshoot below and right of it,
    // where the median edge detector stays at the flat level.
    var edges: [64 * 64]u16 = undefined;
    for (&edges, 0..) |*latent, i| {
        const col = i % 64;
        const row = i / 64;
        latent.* = if (row % 3 == 1 and col % 7 == 3) 1000 else 10;
    }
    try expectEqual(GridConfig.Predictor.med, grid.choosePredictor(u16, 64, 1, &edges));
    var gradient: [64 * 64]u16 = undefined;
    for (&gradient, 0..) |*latent, i| latent.* = @intCast(5 * (i % 64) + 9 * (i / 64));
    try expectEqual(GridConfig.Predictor.plane, grid.choosePredictor(u16, 64, 1, &gradient));
    // Too short to judge: defaults to plane.
    try expectEqual(GridConfig.Predictor.plane, grid.choosePredictor(u16, 64, 1, edges[0..65]));
}
