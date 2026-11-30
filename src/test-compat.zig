//! Files written by released versions of the reference implementation must
//! keep decoding to the numbers they were made from. The generators mirror
//! `pco/src/tests/compatibility.rs` of the reference.

const std = @import("std");
const pcodec = @import("root.zig");
const number = pcodec.number;
const gpa = std.testing.allocator;

fn expectCompatible(comptime T: type, comptime file: []const u8, expected: []const T) !void {
    const compressed = @embedFile("compat/" ++ file);
    var diag: pcodec.Diagnostics = .{};
    const decompressed = pcodec.standalone.decompress(T, gpa, compressed, .unlimited, .{ .diagnostics = &diag }) catch |err| {
        std.debug.print("{s}: {t} ({t})\n", .{ file, err, diag.reason });
        return err;
    };
    defer gpa.free(decompressed);
    try std.testing.expectEqual(expected.len, decompressed.len);
    for (expected, decompressed, 0..) |want, got, i| {
        if (number.toLatentOrdered(T, want) != number.toLatentOrdered(T, got)) {
            std.debug.print("{s}: number {d} is {any}, expected {any}\n", .{ file, i, got, want });
            return error.TestExpectedEqual;
        }
    }

    // The same through a caller-supplied destination.
    const dst = try gpa.alloc(T, expected.len);
    defer gpa.free(dst);
    const progress = try pcodec.standalone.decompressInto(T, gpa, compressed, dst, .{});
    try std.testing.expectEqual(expected.len, progress.n_processed);
    try std.testing.expect(progress.finished);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(decompressed), std.mem.sliceAsBytes(dst));
}

fn pseudorandomF16s() [2000]f16 {
    // Floats spread over (-2, -1] and [1, 2).
    var nums: [2000]f16 = undefined;
    var num: f32 = 0.1;
    for (&nums) |*out| {
        num = @rem((num * 77.7) + 0.1, 2.0);
        out.* = @floatCast(if (num < 1.0) -1.0 - num else num);
    }
    return nums;
}

test "v0.0.0 classic" {
    var nums: [2000]i32 = undefined;
    for (&nums, 0..) |*num, i| num.* = @intCast(if (i < 1000) i else i + 1000);
    try expectCompatible(i32, "v0_0_0_classic.pco", &nums);
}

test "v0.0.0 delta with float mult" {
    var nums: [2000]f32 = undefined;
    for (&nums, 0..) |*num, i| num.* = @floatFromInt(i);
    nums[1337] += 1.001;
    try expectCompatible(f32, "v0_0_0_delta_float_mult.pco", &nums);
}

test "v0.1.0 delta with int mult" {
    var nums: [2000]i32 = undefined;
    for (&nums, 0..) |*num, i| num.* = @intCast(i * 1000);
    nums[1337] -= 1;
    try expectCompatible(i32, "v0_1_0_delta_int_mult.pco", &nums);
}

test "v0.1.1 standalone versioning, empty file" {
    try expectCompatible(f32, "v0_1_1_standalone_versioned.pco", &.{});
}

test "v0.3.0 f16" {
    const nums = pseudorandomF16s();
    try expectCompatible(f16, "v0_3_0_f16.pco", &nums);
}

test "v0.3.0 float quant" {
    const halves = pseudorandomF16s();
    var nums: [2000]f32 = undefined;
    for (&nums, halves) |*num, half| {
        const x: f32 = half;
        num.* = if (@abs(x) < 1.1) @bitCast(@as(u32, @bitCast(x)) + 1) else x;
    }
    try expectCompatible(f32, "v0_3_0_float_quant.pco", &nums);
}

test "v0.4.0 lookback delta" {
    const pattern = [10]u32{
        1121827092, 729032807,  3968137854, 2875434067, 3775328080,
        431649926,  1048116090, 1906978350, 14752788,   1180462487,
    };
    var nums: [1000]u32 = undefined;
    for (&nums, 0..) |*num, i| num.* = pattern[i % 10];
    try expectCompatible(u32, "v0_4_0_lookback_delta.pco", &nums);
}

test "v0.4.5 uniform type, two chunks" {
    try expectCompatible(u32, "v0_4_5_uniform_type.pco", &.{ 1, 2, 3, 4, 5 });
}

test "v0.4.8 minor format version" {
    try expectCompatible(u32, "v0_4_8_minor_version.pco", &.{ 1, 2, 3, 4, 5 });
}

test "v1.0.0 conv1 delta" {
    var nums: [2000]i32 = undefined;
    var xm1: f32 = 0.0;
    var xm2: f32 = 0.0;
    for (&nums, 0..) |*num, i| {
        const noise: i32 = @rem(@as(i32, @intCast(i)) * 47, 77) - 38;
        const x = xm1 * 1.99 - xm2 + @as(f32, @floatFromInt(noise));
        num.* = number.saturatingIntFromFloat(i32, x + 10000.0);
        xm2 = xm1;
        xm1 = x;
    }
    try expectCompatible(i32, "v1_0_0_conv1.pco", &nums);
}

test "v1.0.0 dict" {
    const pattern = [3]u64{ 8924659283, 234897984367, 9827358920 };
    var nums: [3000]u64 = undefined;
    for (&nums, 0..) |*num, i| num.* = pattern[i % 3];
    try expectCompatible(u64, "v1_0_0_dict.pco", &nums);
}

test "v1.0.0 u8" {
    var nums: [129]u8 = undefined;
    for (&nums, 0..) |*num, i| num.* = @intCast(if (i <= 64) i else i + 127);
    try expectCompatible(u8, "v1_0_0_u8.pco", &nums);
}

test "v1.0.0 i8" {
    var nums: [129]i8 = undefined;
    for (&nums, 0..) |*num, i| {
        const value: i32 = @intCast(i);
        num.* = @intCast(if (i <= 64) value - 128 else value - 1);
    }
    try expectCompatible(i8, "v1_0_0_i8.pco", &nums);
}
