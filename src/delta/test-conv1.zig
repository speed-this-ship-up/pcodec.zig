//! Tests of the public declarations of `conv1.zig`.

const std = @import("std");
const conv1 = @import("conv1.zig");
const Conv1Config = @import("../meta/delta_encoding.zig").Conv1Config;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const gpa = std.testing.allocator;

/// Encodes `original` as one page and decodes it in batches of 256.
fn expectRoundTrip(comptime L: type, config: *const Conv1Config, original: []const L) !void {
    const order = config.order;
    const encoded = try gpa.dupe(L, original);
    defer gpa.free(encoded);
    var state: [32]L = undefined;
    conv1.encodeInPlace(L, config, encoded, state[0..order]);

    const n = original.len;
    var start: usize = 0;
    while (start < n) : (start += 256) {
        const batch_n = @min(256, n - start);
        var batch: [256]L = @splat(0);
        const body_n = @min(batch_n, (n -| order) -| start);
        if (body_n > 0) @memcpy(batch[0..body_n], encoded[order + start ..][0..body_n]);
        conv1.decodeInPlace(L, config, state[0..order], batch[0..batch_n]);
        try expectEqualSlices(L, original[start..][0..batch_n], batch[0..batch_n]);
    }
}

fn config2(quantization: u32, bias: i64, weights: []const i32) Conv1Config {
    var config: Conv1Config = .{ .quantization = quantization, .bias = bias, .order = @intCast(weights.len) };
    @memcpy(config.weights[0..weights.len], weights);
    return config;
}

test "conv1 with weights 2, -1 turns a line into zero residuals" {
    // Linear extrapolation: prediction = 2 * previous - the one before.
    const config = config2(4, 0, &.{ -16, 32 });
    var line: [40]u32 = undefined;
    for (&line, 0..) |*latent, i| latent.* = @intCast(1000 + 7 * i);
    var encoded = line;
    var state: [2]u32 = undefined;
    conv1.encodeInPlace(u32, &config, &encoded, &state);
    try expectEqualSlices(u32, &.{ 1000, 1007 }, &state);
    for (encoded[2..]) |residual| try expectEqual(@as(u32, 1 << 31), residual);
    try expectRoundTrip(u32, &config, &line);
}

test "conv1 round-trips every order, including the specialized order 6" {
    var prng: std.Random.DefaultPrng = .init(0xc0f1);
    const random = prng.random();
    inline for (.{ u8, u16, u32 }) |L| {
        var original: [1300]L = undefined;
        for (&original) |*latent| latent.* = random.int(L);
        for ([_]usize{ 1, 2, 6, 7, 32 }) |order| {
            var config: Conv1Config = .{ .quantization = 3, .bias = -5, .order = @intCast(order) };
            for (config.weights[0..order]) |*weight| weight.* = random.intRangeAtMost(i32, -3, 3);
            // Lengths around the 512 encode batch and shorter than the order.
            for ([_]usize{ 0, 1, order - 1, order, order + 1, 255, 256, 511, 512, 513, 512 + order - 1, 1025, 1300 }) |n| {
                try expectRoundTrip(L, &config, original[0..n]);
            }
        }
    }
}

test "conv1 clamps negative predictions to zero" {
    const config = config2(0, -1000, &.{1});
    var latents = [_]u16{ 5, 9, 2 };
    var state: [1]u16 = undefined;
    conv1.encodeInPlace(u16, &config, &latents, &state);
    // Every prediction is max(0, latent - 1000) = 0.
    try expectEqualSlices(u16, &.{ 0x8000 + 9, 0x8000 + 2 }, latents[1..]);
    try expectRoundTrip(u16, &config, &.{ 5, 9, 2 });
}

test "chooseConfig fits a recurrence closely" {
    // x[i] = 2 x[i-1] - x[i-2] + noise: a random walk of slopes.
    var prng: std.Random.DefaultPrng = .init(0xf17);
    const random = prng.random();
    var latents: [4000]u32 = undefined;
    var value: i64 = 1 << 30;
    var slope: i64 = 0;
    for (&latents) |*latent| {
        slope += random.intRangeAtMost(i64, -3, 3);
        value += slope;
        latent.* = @intCast(value);
    }
    const config = (try conv1.chooseConfig(u32, gpa, 2, &latents)).?;
    try expectEqual(@as(u8, 2), config.order);
    const scale: f64 = @floatFromInt(@as(u64, 1) << @intCast(config.quantization));
    const w0 = @as(f64, @floatFromInt(config.weights[0])) / scale;
    const w1 = @as(f64, @floatFromInt(config.weights[1])) / scale;
    try std.testing.expectApproxEqAbs(@as(f64, -1.0), w0, 0.05);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), w1, 0.05);
    try expectRoundTrip(u32, &config, &latents);
}

test "chooseConfig declines chunks shorter than order + 1" {
    const latents = [_]u16{ 1, 2, 3, 4, 5, 6 };
    try expectEqual(@as(?Conv1Config, null), try conv1.chooseConfig(u16, gpa, 6, &latents));
    try expectEqual(@as(?Conv1Config, null), try conv1.chooseConfig(u16, gpa, 32, &latents));
    try expect((try conv1.chooseConfig(u16, gpa, 5, &latents)) != null);
    try expect((try conv1.chooseConfig(u8, gpa, 1, &.{ 9, 9 })) != null);
}

test "chooseConfig frees its scratch on allocation failure" {
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var latents: [600]u16 = undefined;
            for (&latents, 0..) |*latent, i| latent.* = @intCast(i * 3 % 1000);
            _ = try conv1.chooseConfig(u16, allocator, 6, &latents);
        }
    }.run, .{});
}

test "decoding takes the largest quantization the format allows for each type" {
    const validateConv1 = @import("../meta/chunk_meta.zig").validateConv1;
    const constants = @import("../constants.zig");
    const number = @import("../number.zig");
    const center = @import("center.zig");
    var prng: std.Random.DefaultPrng = .init(0xc0471);
    const random = prng.random();
    inline for (.{ u8, u16, u32 }) |L| {
        const latent_type: number.LatentType = switch (L) {
            u8 => .u8,
            u16 => .u16,
            u32 => .u32,
            else => comptime unreachable,
        };
        // One bit less than the sum is wide, or the most the field holds.
        const quantization: u32 = @min(constants.max_conv1_delta_quantization, @bitSizeOf(number.Conv(L)) - 1);
        // Order 6 has a decoder of its own.
        for ([_]u8{ 1, 3, 6, 32 }) |order| {
            var config: Conv1Config = .{ .quantization = quantization, .bias = 5, .order = order };
            for (config.weights[0..order], 0..) |*weight, k| weight.* = if (k % 3 == 2) -1 else 2;
            try expectEqual(null, validateConv1(latent_type, config));

            var state: [32]L = undefined;
            // One batch of latents as a page stores them: centered residuals.
            var residuals: [200]L = undefined;
            random.bytes(std.mem.sliceAsBytes(&state));
            random.bytes(std.mem.sliceAsBytes(&residuals));
            // The page by the definition, in arithmetic too wide to overflow.
            var expected: [32 + 200]L = undefined;
            @memcpy(expected[0..order], state[0..order]);
            for (residuals, order..) |residual, i| {
                var sum: i128 = config.bias;
                for (config.weightSlice(), expected[i - order .. i]) |weight, latent| sum += @as(i128, weight) * latent;
                const prediction: L = @truncate(@as(u128, @intCast(@max(sum, 0))) >> @intCast(quantization));
                expected[i] = prediction +% center.toggle(L, residual);
            }
            var decoded = residuals;
            conv1.decodeInPlace(L, &config, state[0..order], &decoded);
            try expectEqualSlices(L, expected[0..200], &decoded);
        }
    }
}
