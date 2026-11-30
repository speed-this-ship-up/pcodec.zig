//! Tests of the public declarations of `x86_64.zig`.

const std = @import("std");
const x86_64 = @import("x86_64.zig");

test "gather32x8 loads unaligned words from arbitrary offsets" {
    if (!x86_64.has_avx2) return error.SkipZigTest;
    var bytes: [300]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(0x6a7);
    prng.random().bytes(&bytes);
    const idx = [8]u32{ 0, 1, 7, 100, 3, 296, 255, 8 };
    const got: [8]u32 = x86_64.gather32x8(&bytes, idx);
    for (0..8) |i| {
        try std.testing.expectEqual(std.mem.readInt(u32, bytes[idx[i]..][0..4], .little), got[i]);
    }
}

test "gather64x4 loads unaligned words from arbitrary offsets" {
    if (!x86_64.has_avx2) return error.SkipZigTest;
    var bytes: [300]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(0x6a8);
    prng.random().bytes(&bytes);
    const idx = [4]u32{ 292, 0, 13, 13 };
    const got: [4]u64 = x86_64.gather64x4(&bytes, idx);
    for (0..4) |i| {
        try std.testing.expectEqual(std.mem.readInt(u64, bytes[idx[i]..][0..8], .little), got[i]);
    }
}

test "gathers are repeatable: the consumed mask is rebuilt on every call" {
    if (!x86_64.has_avx2) return error.SkipZigTest;
    var bytes: [64]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @intCast(i);
    const idx: @Vector(8, u32) = .{ 0, 4, 8, 12, 16, 20, 24, 28 };
    const first: [8]u32 = x86_64.gather32x8(&bytes, idx);
    const second: [8]u32 = x86_64.gather32x8(&bytes, idx);
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqual(@as(u32, 0x03020100), first[0]);
    try std.testing.expectEqual(@as(u32, 0x1f1e1d1c), first[7]);
}

test "permute32x8 picks lanes by index" {
    if (!x86_64.has_avx2) return error.SkipZigTest;
    const values = [8]u32{ 10, 11, 12, 13, 14, 15, 16, 17 };
    const reversed: [8]u32 = x86_64.permute32x8(values, [8]u32{ 7, 6, 5, 4, 3, 2, 1, 0 });
    try std.testing.expectEqual([8]u32{ 17, 16, 15, 14, 13, 12, 11, 10 }, reversed);
    // Repeats are allowed, and the high bits of an index are ignored.
    const repeated: [8]u32 = x86_64.permute32x8(values, [8]u32{ 0, 0, 3, 3, 8, 9, 15, 0xFFFF_FFF9 });
    try std.testing.expectEqual([8]u32{ 10, 10, 13, 13, 10, 11, 17, 11 }, repeated);
}

test "select picks by the condition" {
    if (!x86_64.has_avx2) return error.SkipZigTest;
    var condition = true;
    _ = &condition;
    try std.testing.expectEqual(@as(usize, 11), x86_64.select(condition, 11, 22));
    try std.testing.expectEqual(@as(usize, 22), x86_64.select(!condition, 11, 22));
    try std.testing.expectEqual(@as(usize, std.math.maxInt(usize)), x86_64.select(condition, std.math.maxInt(usize), 0));
}
