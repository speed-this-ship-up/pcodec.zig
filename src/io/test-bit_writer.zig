//! Tests of the public declarations of `bit_writer.zig`.

const std = @import("std");
const BitWriter = @import("bit_writer.zig").BitWriter;
const BitReader = @import("bit_reader.zig").BitReader;
const Crc32c = @import("../checksum.zig").Crc32c;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

test "BitWriter packs bit fields across flushes" {
    var out_buf: [32]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var writer: BitWriter = .init(&out);
    try writer.reserve(16);
    writer.writeUint(u32, (1 << 8) + 1, 9);
    writer.writeUint(u32, (1 << 16) + (1 << 5), 17);
    writer.writeUint(u32, 1 << 1, 17);
    try writer.flush();
    try writer.reserve(16);
    writer.writeUint(u32, 1 << 1, 13);
    try writer.flush();
    try writer.reserve(16);
    writer.writeUint(u32, (1 << 23) + (1 << 15), 24);
    try writer.flush();
    try expectEqualSlices(u8, &.{ 1, 65, 0, 10, 0, 16, 0, 0, 128, 128 }, out.buffered());
    try expectEqual(@as(u64, 10), writer.bytes_written);
}

test "BitWriter.writeUint round-trips every width through BitReader" {
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var writer: BitWriter = .init(&out);
    var prng: std.Random.DefaultPrng = .init(0xb175);
    const random = prng.random();
    var values: [200]u64 = undefined;
    var widths: [200]u32 = undefined;
    try writer.reserve(200 * 8 + 8);
    for (&values, &widths) |*value, *width| {
        width.* = random.intRangeAtMost(u32, 0, 64);
        value.* = if (width.* == 64) random.int(u64) else random.int(u64) & ((@as(u64, 1) << @intCast(width.*)) - 1);
        writer.writeUint(u64, value.*, width.*);
    }
    writer.finishByte();
    try writer.flush();

    const written = out.buffered().len;
    @memset(out_buf[written..][0..16], 0);
    var reader: BitReader = .init(out_buf[0 .. written + 16], written, 0);
    for (values, widths) |value, width| try expectEqual(value, reader.readUint(u64, width));
    try reader.checkInBounds();
}

test "BitWriter.finishByte pads with zeros and is idempotent" {
    var out_buf: [8]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var writer: BitWriter = .init(&out);
    try writer.reserve(4);
    writer.writeBool(true);
    writer.writeBool(false);
    writer.writeBool(true);
    try std.testing.expect(!writer.isAligned());
    writer.finishByte();
    writer.finishByte();
    try std.testing.expect(writer.isAligned());
    try writer.flush();
    try expectEqualSlices(u8, &.{0b101}, out.buffered());
}

test "BitWriter keeps an unfinished byte staged across a flush" {
    var out_buf: [8]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var writer: BitWriter = .init(&out);
    try writer.reserve(4);
    writer.writeUint(u8, 0b1011, 4);
    try writer.flush();
    try expectEqual(@as(usize, 0), out.buffered().len);
    try writer.reserve(4);
    writer.writeUint(u8, 0b0110, 4);
    try writer.flush();
    try expectEqualSlices(u8, &.{0b0110_1011}, out.buffered());
}

test "BitWriter.writeAlignedBytes handles small and oversized payloads" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var writer: BitWriter = .init(&out.writer);
    try writer.startChecksum();
    try writer.writeAlignedBytes("abc");
    const big = try std.testing.allocator.alloc(u8, BitWriter.max_reserve + 100);
    defer std.testing.allocator.free(big);
    for (big, 0..) |*byte, i| byte.* = @truncate(i);
    try writer.writeAlignedBytes(big);
    try writer.writeAlignedBytes("");
    const checksum = try writer.finishChecksum();
    const written = out.written();
    try expectEqual(3 + big.len, written.len);
    try expectEqualSlices(u8, "abc", written[0..3]);
    try expectEqualSlices(u8, big, written[3..]);
    try expectEqual(Crc32c.hash(written), checksum);
    try expectEqual(@as(u64, written.len), writer.bytes_written);
}

test "BitWriter reports a failing destination" {
    var out_buf: [2]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var writer: BitWriter = .init(&out);
    try writer.reserve(8);
    writer.writeUint(u32, 0xdeadbeef, 32);
    try std.testing.expectError(error.WriteFailed, writer.flush());
    try std.testing.expectError(error.WriteFailed, writer.writeAlignedBytes(&(@as([BitWriter.max_reserve + 1]u8, @splat(0)))));
}

test "BitWriter.reserve flushes when the staging buffer is full" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var writer: BitWriter = .init(&out.writer);
    for (0..10) |round| {
        try writer.reserve(BitWriter.max_reserve);
        for (0..BitWriter.max_reserve) |i| writer.writeUint(u8, @truncate(i + round), 8);
    }
    try writer.flush();
    try expectEqual(10 * BitWriter.max_reserve, out.written().len);
    try expectEqual(@as(u8, 9), out.written()[9 * BitWriter.max_reserve]);
}

test "BitWriter.writeBatchShort and writeBatchLong match single writes" {
    var prng: std.Random.DefaultPrng = .init(0xba7c);
    const random = prng.random();
    // The widest value of each case, and how many values are joined.
    inline for (.{ .{ 56, 1 }, .{ 28, 2 }, .{ 14, 4 }, .{ 7, 8 }, .{ 3, 8 }, .{ 64, 0 } }) |case| {
        // Every count: whole groups, a tail of single values, or both.
        for ([_]usize{ 0, 1, 2, 7, 8, 9, 255, 256 }) |count| {
            var masked: [256]u64 = undefined;
            var widths: [256]u8 = undefined;
            for (&masked, &widths) |*value, *width| {
                width.* = random.intRangeAtMost(u8, 0, case[0]);
                value.* = if (width.* == 64) random.int(u64) else random.int(u64) & ((@as(u64, 1) << @intCast(width.*)) - 1);
            }

            var batch_buf: [4096]u8 = undefined;
            var batch_out: std.Io.Writer = .fixed(&batch_buf);
            var batch: BitWriter = .init(&batch_out);
            try batch.reserve(3);
            batch.writeUint(u8, 5, 3);
            try batch.reserve(256 * 8 + 8);
            if (case[1] == 0) batch.writeBatchLong(masked[0..count], widths[0..count]) else batch.writeBatchShort(u64, case[1], masked[0..count], widths[0..count]);
            batch.finishByte();
            try batch.flush();

            var single_buf: [4096]u8 = undefined;
            var single_out: std.Io.Writer = .fixed(&single_buf);
            var single: BitWriter = .init(&single_out);
            try single.reserve(256 * 8 + 16);
            single.writeUint(u8, 5, 3);
            for (masked[0..count], widths[0..count]) |value, width| single.writeUint(u64, value, width);
            single.finishByte();
            try single.flush();
            try expectEqualSlices(u8, single_out.buffered(), batch_out.buffered());
        }
    }
}

test "BitWriter.writeBatchLong writes full words at every bit position" {
    for (0..8) |start_bits| {
        var buf: [64]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        var writer: BitWriter = .init(&out);
        try writer.reserve(40);
        writer.writeUint(u8, 0, @intCast(start_bits));
        const values = [_]u64{ std.math.maxInt(u64), 0x0123_4567_89AB_CDEF, 0, 1 };
        writer.writeBatchLong(&values, &.{ 64, 64, 0, 64 });
        writer.finishByte();
        try writer.flush();
        // Read back bit by bit.
        var bit: usize = start_bits;
        for ([_]u64{ values[0], values[1], values[3] }) |expected| {
            var actual: u64 = 0;
            for (0..64) |k| {
                const byte = out.buffered()[(bit + k) / 8];
                actual |= @as(u64, (byte >> @intCast((bit + k) % 8)) & 1) << @intCast(k);
            }
            try expectEqual(expected, actual);
            bit += 64;
        }
    }
}

test "BitWriter.groupFor joins only what fits 56 bits" {
    try expectEqual(.eight, BitWriter.groupFor(0));
    try expectEqual(.eight, BitWriter.groupFor(7));
    try expectEqual(.four, BitWriter.groupFor(8));
    try expectEqual(.four, BitWriter.groupFor(14));
    try expectEqual(.two, BitWriter.groupFor(15));
    try expectEqual(.two, BitWriter.groupFor(28));
    try expectEqual(.one, BitWriter.groupFor(29));
    try expectEqual(.one, BitWriter.groupFor(64));
}
