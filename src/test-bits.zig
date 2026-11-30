//! Tests of the public declarations of `bits.zig`.

const std = @import("std");
const bits = @import("bits.zig");
const expectEqual = std.testing.expectEqual;

test "lowestBits keeps the requested low bits" {
    try expectEqual(@as(u32, 0), bits.lowestBits(u32, std.math.maxInt(u32), 0));
    try expectEqual(@as(u32, 7), bits.lowestBits(u32, std.math.maxInt(u32), 3));
    try expectEqual(@as(u32, std.math.maxInt(u32)), bits.lowestBits(u32, std.math.maxInt(u32), 32));
    try expectEqual(@as(u64, std.math.maxInt(u64)), bits.lowestBits(u64, std.math.maxInt(u64), 99));
    try expectEqual(@as(u8, 0x0f), bits.lowestBits(u8, 0xff, 4));
}

test "lowestBitsFast matches lowestBits below the type width" {
    try expectEqual(@as(u32, 0), bits.lowestBitsFast(u32, std.math.maxInt(u32), 0));
    try expectEqual(@as(u32, 7), bits.lowestBitsFast(u32, std.math.maxInt(u32), 3));
    try expectEqual(@as(u64, (1 << 63) - 1), bits.lowestBitsFast(u64, std.math.maxInt(u64), 63));
}

test "bitsToEncodeOffset counts significant bits" {
    try expectEqual(@as(u32, 0), bits.bitsToEncodeOffset(u32, 0));
    try expectEqual(@as(u32, 1), bits.bitsToEncodeOffset(u32, 1));
    try expectEqual(@as(u32, 3), bits.bitsToEncodeOffset(u32, 7));
    try expectEqual(@as(u32, 4), bits.bitsToEncodeOffset(u32, 8));
    try expectEqual(@as(u32, 64), bits.bitsToEncodeOffset(u64, std.math.maxInt(u64)));
    try expectEqual(@as(u32, 8), bits.bitsToEncodeOffset(u8, 255));
}

test "bitsToEncodeOffsetBits fits the count range of every latent type" {
    try expectEqual(@as(u32, 4), bits.bitsToEncodeOffsetBits(u8));
    try expectEqual(@as(u32, 5), bits.bitsToEncodeOffsetBits(u16));
    try expectEqual(@as(u32, 6), bits.bitsToEncodeOffsetBits(u32));
    try expectEqual(@as(u32, 7), bits.bitsToEncodeOffsetBits(u64));
}

test "divCeil rounds up" {
    try expectEqual(@as(usize, 0), bits.divCeil(0, 8));
    try expectEqual(@as(usize, 1), bits.divCeil(1, 8));
    try expectEqual(@as(usize, 1), bits.divCeil(8, 8));
    try expectEqual(@as(usize, 2), bits.divCeil(9, 8));
}

test "loadU64, loadU32 and storeU64 are little-endian and unaligned" {
    var buf: [17]u8 = @splat(0);
    bits.storeU64(&buf, 3, 0x0807060504030201);
    try expectEqual(@as(u8, 1), buf[3]);
    try expectEqual(@as(u8, 8), buf[10]);
    try expectEqual(@as(u64, 0x0807060504030201), bits.loadU64(&buf, 3));
    try expectEqual(@as(u32, 0x04030201), bits.loadU32(&buf, 3));
    try expectEqual(@as(u64, 0x0706050403020100), bits.loadU64(&buf, 2));
}
