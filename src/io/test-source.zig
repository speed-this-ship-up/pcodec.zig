//! Tests of the public declarations of `source.zig`.

const std = @import("std");
const Source = @import("source.zig").Source;
const Crc32c = @import("../checksum.zig").Crc32c;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

/// A reader that hands out at most `step` bytes per underlying read, so a
/// `Source` sees short reads and a buffer of any capacity.
const TrickleReader = struct {
    data: []const u8,
    pos: usize = 0,
    step: usize,
    fail_at: ?usize = null,
    interface: std.Io.Reader,

    fn init(data: []const u8, step: usize, buffer: []u8) TrickleReader {
        return .{
            .data = data,
            .step = step,
            .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
        };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *TrickleReader = @fieldParentPtr("interface", r);
        if (self.fail_at) |fail_at| if (self.pos >= fail_at) return error.ReadFailed;
        if (self.pos == self.data.len) return error.EndOfStream;
        const n = @min(limit.minInt(self.step), self.data.len - self.pos);
        try w.writeAll(self.data[self.pos..][0..n]);
        self.pos += n;
        return n;
    }
};

/// Reads the whole stream back in fields of `width` bits, taking views of
/// `view_len` bytes, and checks every field and the end-of-data behaviour.
fn expectReadsBack(source: *Source, data: []const u8, view_len: usize, width: u32) !void {
    const total_bits = data.len * 8;
    var bit: usize = 0;
    while (bit + width <= total_bits) {
        var reader = try source.begin(view_len);
        const fields = @min(8, (total_bits - bit) / width);
        for (0..fields) |_| {
            var expected: u64 = 0;
            for (0..width) |k| {
                const idx = bit + k;
                expected |= @as(u64, (data[idx / 8] >> @intCast(idx % 8)) & 1) << @intCast(k);
            }
            try expectEqual(expected, reader.readUint(u64, width));
            bit += width;
        }
        try source.end(&reader);
    }
    try expectEqual(@as(u64, bit / 8), source.bytesConsumed());
    var reader = try source.begin(view_len);
    _ = reader.readUint(u64, @intCast(total_bits - bit + 1));
    try expectError(error.InsufficientData, source.end(&reader));
}

fn randomBytes(buffer: []u8, seed: u64) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    prng.random().bytes(buffer);
}

test "Source over a slice reads back every bit and pads the end with zeros" {
    var data: [9000]u8 = undefined;
    randomBytes(&data, 1);
    for ([_]usize{ 0, 1, 7, 64, 4095, 4096, 4097, 9000 }) |len| {
        for ([_]u32{ 1, 13, 64 }) |width| {
            var source: Source = .initSlice(data[0..len]);
            try expectReadsBack(&source, data[0..len], Source.max_view_len, width);
        }
    }
}

test "Source over a fixed reader matches the slice behaviour" {
    var data: [5000]u8 = undefined;
    randomBytes(&data, 2);
    for ([_]usize{ 0, 3, 2500, 5000 }) |len| {
        var fixed: std.Io.Reader = .fixed(data[0..len]);
        var source: Source = .initReader(&fixed);
        try expectReadsBack(&source, data[0..len], 2512, 23);
    }
}

test "Source works with readers of any buffer capacity and short reads" {
    var data: [7000]u8 = undefined;
    randomBytes(&data, 3);
    var buffer: [8192]u8 = undefined;
    for ([_]usize{ 1, 16, 100, 2512, 4096, 8192 }) |capacity| {
        for ([_]usize{ 1, 7, 1000, 100_000 }) |step| {
            var trickle: TrickleReader = .init(&data, step, buffer[0..capacity]);
            var source: Source = .initReader(&trickle.interface);
            try expectReadsBack(&source, &data, 2512, 31);
        }
    }
}

test "Source.begin propagates a failing reader in both modes" {
    var data: [6000]u8 = undefined;
    randomBytes(&data, 4);
    var buffer: [4096]u8 = undefined;
    for ([_]usize{ 64, 4096 }) |capacity| {
        var trickle: TrickleReader = .init(&data, 512, buffer[0..capacity]);
        trickle.fail_at = 1024;
        var source: Source = .initReader(&trickle.interface);
        var failed = false;
        for (0..40) |_| {
            var reader = source.begin(2512) catch |err| {
                try expectEqual(error.ReadFailed, err);
                failed = true;
                break;
            };
            _ = reader.readUint(u64, 64);
            try source.end(&reader);
        }
        try std.testing.expect(failed);
    }
}

test "Source.peekByte does not consume and reports the end" {
    var source: Source = .initSlice(&.{ 0xab, 0xcd });
    try expectEqual(@as(?u8, 0xab), try source.peekByte());
    try expectEqual(@as(?u8, 0xab), try source.peekByte());
    var reader = try source.begin(Source.max_view_len);
    _ = try reader.readAlignedBytes(2);
    try source.end(&reader);
    try expectEqual(@as(?u8, null), try source.peekByte());
    try expectEqual(@as(u64, 2), source.bytesConsumed());
    var empty: Source = .initSlice("");
    try expectEqual(@as(?u8, null), try empty.peekByte());
}

test "Source keeps a partially consumed byte between views" {
    var source: Source = .initSlice(&.{ 0b1010_0110, 0xff, 0x01 });
    var first = try source.begin(64);
    try expectEqual(@as(u32, 0b110), first.readUint(u32, 3));
    try source.end(&first);
    try std.testing.expect(!source.isAligned());
    try expectEqual(@as(u64, 0), source.bytesConsumed());
    var second = try source.begin(64);
    try expectEqual(@as(u32, 0b10100), second.readUint(u32, 5));
    try expectEqual(@as(u32, 0x1ff), second.readUint(u32, 9));
    try source.end(&second);
    try expectEqual(@as(u64, 2), source.bytesConsumed());
    var third = try source.begin(64);
    try third.drainEmptyByte();
    try source.end(&third);
    try std.testing.expect(source.isAligned());
    try expectEqual(@as(u64, 3), source.bytesConsumed());
}

test "Source feeds every consumed byte to the checksum exactly once" {
    var data: [6000]u8 = undefined;
    randomBytes(&data, 5);
    var buffer: [300]u8 = undefined;
    var trickle: TrickleReader = .init(&data, 77, &buffer);
    var source: Source = .initReader(&trickle.interface);
    source.startChecksum();
    var remaining: usize = data.len;
    while (remaining > 0) {
        var reader = try source.begin(1024);
        const n = @min(remaining, 333);
        _ = try reader.readAlignedBytes(n);
        try source.end(&reader);
        remaining -= n;
    }
    try expectEqual(Crc32c.hash(&data), source.finishChecksum());
    try expectEqual(@as(?Crc32c, null), source.crc);
}
