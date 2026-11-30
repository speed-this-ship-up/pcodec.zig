//! Tests of the public declarations of `float_quant.zig`.

const std = @import("std");
const float_quant = @import("float_quant.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const gpa = std.testing.allocator;

test "float_quant.split matches the reference bit patterns" {
    const inf = std.math.inf(f32);
    const eps = std.math.floatEps(f32);
    const nums = [_]f32{ -inf, -1.0 - eps, -1.0, -0.0, 0.0, 1.0, 1.0 + eps, inf };
    const expected_high = [_]u32{
        0b00000000000000111111111111111111, 0b00000010000000111111111111111111,
        0b00000010000000111111111111111111, 0b00000011111111111111111111111111,
        0b00000100000000000000000000000000, 0b00000101111111000000000000000000,
        0b00000101111111000000000000000000, 0b00000111111111000000000000000000,
    };
    const expected_low = [_]u32{ 0, 1, 0, 0, 0, 0, 1, 0 };
    var high: [8]u32 = undefined;
    var low: [8]u32 = undefined;
    float_quant.split(f32, &nums, 5, &high, &low);
    try std.testing.expectEqualSlices(u32, &expected_high, &high);
    try std.testing.expectEqualSlices(u32, &expected_low, &low);
}

test "float_quant secondary is zero for exactly quantized floats of both signs" {
    const singles = [_]f32{ -2.345, -1.234, -0.0, 0.0, 1.234, 2.345 };
    var nums: [6]f64 = undefined;
    for (&nums, singles) |*num, single| num.* = single;
    var high: [6]u64 = undefined;
    var low: [6]u64 = undefined;
    float_quant.split(f64, &nums, 52 - 23, &high, &low);
    for (low) |value| try expectEqual(@as(u64, 0), value);
}

test "float_quant split and join round-trip special values at every k" {
    inline for (.{ f16, f32, f64 }) |F| {
        const L = @import("../number.zig").Latent(F);
        const nums = [_]F{ 1.234, -9999.999, std.math.nan(F), -std.math.inf(F), 0.0, -0.0, std.math.floatMin(F), -std.math.floatTrueMin(F) };
        const precision = @import("../number.zig").Float(F).precision_bits;
        for (1..precision + 1) |k| {
            var high: [nums.len]L = undefined;
            var low: [nums.len]L = undefined;
            var joined: [nums.len]F = undefined;
            float_quant.split(F, &nums, @intCast(k), &high, &low);
            float_quant.join(F, @intCast(k), &high, &low, &joined);
            for (nums, joined) |expected, actual| try expectEqual(@as(L, @bitCast(expected)), @as(L, @bitCast(actual)));
        }
    }
}

test "float_quant.join decodes garbage for oversized secondaries without trapping" {
    var out: [2]f32 = undefined;
    float_quant.join(f32, 5, &.{ 0, std.math.maxInt(u32) }, &.{ std.math.maxInt(u32), std.math.maxInt(u32) }, &out);
}

test "estimateBestK finds the quantization of the sample" {
    // All but the last have 21 of the 23 significand bits zeroed.
    var sample: [22]f32 = undefined;
    const pattern = [_]f32{ 1.0, 1.25, -1.5, 1.75, -0.875, 0.75, 0.625 };
    for (sample[0..21], 0..) |*x, i| x.* = pattern[i % 7];
    sample[21] = @bitCast(@as(u32, @bitCast(@as(f32, 1.0))) + 1);
    const estimate = float_quant.estimateBestK(f32, &sample);
    try expectEqual(@as(u32, 21), estimate.k);
    try expect(estimate.bits_saved < 21.0 and estimate.bits_saved > 10.0);
}

test "estimateBestK at full precision and on an empty sample" {
    const ones: [20]f64 = @splat(1.0);
    const full = float_quant.estimateBestK(f64, &ones);
    try expectEqual(@as(u32, 52), full.k);
    try expectEqual(@as(f64, 52.0), full.bits_saved);
    const empty = float_quant.estimateBestK(f16, &.{});
    try expectEqual(@as(u32, 0), empty.k);
}

test "computeBid proposes quantization only when it clearly helps" {
    // The larger numbers have 23 - 6 = 17 bits of quantization.
    var sample: [100]f32 = undefined;
    for (&sample, 0..) |*x, i| x.* = @floatFromInt(i);
    const exact = (try float_quant.computeBid(f32, gpa, &sample)).?;
    try expectEqual(@as(u32, 17), exact.k);
    try expectEqual(@as(f64, 17.0), exact.bits_saved_per_num);

    sample[0] += 0.1;
    sample[37] -= 0.1;
    const noisy = (try float_quant.computeBid(f32, gpa, &sample)).?;
    try expectEqual(@as(u32, 17), noisy.k);
    try expect(noisy.bits_saved_per_num < 17.0 and noisy.bits_saved_per_num > 15.0);

    // Too few distinct primaries: classic would memorize them.
    for (&sample, 0..) |*x, i| x.* = @floatFromInt(i % 2);
    try expectEqual(@as(?float_quant.Bid, null), try float_quant.computeBid(f32, gpa, &sample));
    try expectEqual(@as(?float_quant.Bid, null), try float_quant.computeBid(f32, gpa, &.{}));
}
