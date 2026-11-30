//! Tests of the public declarations of `aarch64.zig`.

const std = @import("std");
const aarch64 = @import("aarch64.zig");

test "lookup16 picks bytes by index" {
    if (!aarch64.has_neon) return error.SkipZigTest;
    var table: [16]u8 = undefined;
    for (&table, 0..) |*byte, i| byte.* = @intCast(0xA0 + i);
    const reversed: [16]u8 = aarch64.lookup16(table, [16]u8{ 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0 });
    for (reversed, 0..) |byte, i| try std.testing.expectEqual(table[15 - i], byte);
    // Repeats are allowed, and an index past the table yields zero.
    const repeated: [16]u8 = aarch64.lookup16(table, [16]u8{ 0, 0, 3, 3, 16, 17, 255, 128, 1, 1, 1, 1, 15, 15, 31, 32 });
    try std.testing.expectEqual([16]u8{ 0xA0, 0xA0, 0xA3, 0xA3, 0, 0, 0, 0, 0xA1, 0xA1, 0xA1, 0xA1, 0xAF, 0xAF, 0, 0 }, repeated);
}

test "crc32c64 and crc32c8 compute the Castagnoli checksum" {
    if (!aarch64.has_crc) return error.SkipZigTest;
    // The check value of CRC-32C: the checksum of "123456789".
    const text = "123456789";
    var crc: u32 = 0xFFFF_FFFF;
    crc = aarch64.crc32c64(crc, std.mem.readInt(u64, text[0..8], .little));
    crc = aarch64.crc32c8(crc, text[8]);
    try std.testing.expectEqual(@as(u32, 0xE306_9283), ~crc);
}

test "crc32c64 equals eight steps of crc32c8" {
    if (!aarch64.has_crc) return error.SkipZigTest;
    var prng: std.Random.DefaultPrng = .init(0xc5c);
    for (0..64) |_| {
        const word = prng.random().int(u64);
        const start = prng.random().int(u32);
        var by_bytes = start;
        for (std.mem.asBytes(&std.mem.nativeToLittle(u64, word))) |byte| by_bytes = aarch64.crc32c8(by_bytes, byte);
        try std.testing.expectEqual(by_bytes, aarch64.crc32c64(start, word));
    }
}
