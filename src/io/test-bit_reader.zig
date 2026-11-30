//! Tests of the public declarations of `bit_reader.zig`.

const std = @import("std");
const BitReader = @import("bit_reader.zig").BitReader;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

test "BitReader reads little-endian bit fields" {
    // Bits in stream order: 10010001 01100100 11111111 10000010 ...
    var src: [24]u8 = @splat(0);
    @memcpy(src[0..4], &[_]u8{ 137, 38, 255, 65 });
    var reader: BitReader = .init(&src, 5, 0);
    try expectEqual(@as(u32, 9), reader.readUint(u32, 4));
    try std.testing.expect(!reader.isAligned());
    try expectEqual(@as(u32, 8), reader.readUint(u32, 4));
    try std.testing.expect(reader.isAligned());
    try std.testing.expectEqualSlices(u8, &.{38}, try reader.readAlignedBytes(1));
    try expectEqual(@as(u32, 255 + 65 * 256), reader.readUint(u32, 15));
    try reader.drainEmptyByte();
    try expectEqual(@as(usize, 32), reader.bit_idx);
    try reader.checkInBounds();
}

test "BitReader.readUint handles zero-width and full-width reads" {
    var src: [40]u8 = undefined;
    for (&src, 0..) |*byte, i| byte.* = @intCast(i * 37 % 251);
    var reader: BitReader = .init(&src, src.len, 3);
    try expectEqual(@as(u8, 0), reader.readUint(u8, 0));
    try expectEqual(@as(usize, 3), reader.bit_idx);
    const expected: u128 = std.mem.readInt(u128, src[0..16], .little) >> 3;
    try expectEqual(@as(u64, @truncate(expected)), reader.readUint(u64, 64));
    try expectEqual(@as(usize, 67), reader.bit_idx);
    try expectEqual(@as(u57, @truncate(expected >> 64)), @as(u57, @truncate(reader.readUint(u64, 57))));
}

test "BitReader.readUint of 64 bits is right at every bit offset" {
    var src: [32]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(77);
    prng.random().bytes(&src);
    const whole = std.mem.readInt(u128, src[0..16], .little);
    for (0..8) |offset| {
        for ([_]u32{ 1, 31, 32, 33, 56, 57, 58, 63, 64 }) |n| {
            var reader: BitReader = .init(&src, src.len, @intCast(offset));
            const mask: u128 = (@as(u128, 1) << @intCast(n)) - 1;
            try expectEqual(@as(u64, @truncate((whole >> @intCast(offset)) & mask)), reader.readUint(u64, n));
        }
    }
}

test "BitReader.readBool reads single bits" {
    var src: [16]u8 = @splat(0);
    src[0] = 0b0000_0101;
    var reader: BitReader = .init(&src, 1, 0);
    try std.testing.expect(reader.readBool());
    try std.testing.expect(!reader.readBool());
    try std.testing.expect(reader.readBool());
    try std.testing.expect(!reader.readBool());
}

test "BitReader.checkInBounds fails once reads pass the unpadded data" {
    const src: [16]u8 = @splat(0);
    var reader: BitReader = .init(&src, 1, 0);
    _ = reader.readUint(u32, 8);
    try reader.checkInBounds();
    _ = reader.readUint(u32, 1);
    try expectError(error.InsufficientData, reader.checkInBounds());
    try expectError(error.InsufficientData, reader.drainEmptyByte());
}

test "BitReader.readAlignedBytes refuses to cross into the padding" {
    const src: [16]u8 = @splat(7);
    var reader: BitReader = .init(&src, 3, 0);
    try expectError(error.InsufficientData, reader.readAlignedBytes(4));
    try expectEqual(@as(usize, 3), (try reader.readAlignedBytes(3)).len);
    try expectEqual(@as(usize, 0), (try reader.readAlignedBytes(0)).len);
    try expectError(error.InsufficientData, reader.readAlignedBytes(1));
    try expectError(error.InsufficientData, reader.readAlignedBytes(std.math.maxInt(usize)));
}

test "BitReader.drainEmptyByte rejects nonzero padding bits" {
    var src: [16]u8 = @splat(0);
    src[0] = 0b0001_0001;
    var reader: BitReader = .init(&src, 1, 0);
    _ = reader.readUint(u32, 1);
    try expectError(error.Corruption, reader.drainEmptyByte());
    var aligned: BitReader = .init(&src, 1, 0);
    try aligned.drainEmptyByte();
    try expectEqual(@as(usize, 0), aligned.bit_idx);
    var clean: BitReader = .init(&src, 1, 0);
    _ = clean.readUint(u32, 5);
    try clean.drainEmptyByte();
    try expectEqual(@as(usize, 8), clean.bit_idx);
}

test "BitReader.checkAvailable compares against the unpadded data" {
    const src: [16]u8 = @splat(0);
    var reader: BitReader = .init(&src, 2, 0);
    try reader.checkAvailable(16);
    try expectError(error.InsufficientData, reader.checkAvailable(17));
    _ = reader.readUint(u32, 9);
    try reader.checkAvailable(7);
    try reader.checkAvailable(0);
    try expectError(error.InsufficientData, reader.checkAvailable(8));
    _ = reader.readUint(u32, 9);
    try expectError(error.InsufficientData, reader.checkAvailable(0));
    try expectError(error.InsufficientData, reader.checkAvailable(std.math.maxInt(usize)));
}
