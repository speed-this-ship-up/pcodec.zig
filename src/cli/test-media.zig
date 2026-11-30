//! Tests of the public declarations of `media.zig`.

const std = @import("std");
const media = @import("media.zig");
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;

/// Builds a binary netpbm image with a smooth gradient and a little noise.
fn buildNetpbm(magic: []const u8, width: usize, height: usize, max_value: usize, trailer: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.print("{s}\n# made for a test\n{d} {d}\n{d}\n", .{ magic, width, height, max_value });
    const channels: usize = if (std.mem.eql(u8, magic, "P6")) 3 else 1;
    var prng: std.Random.DefaultPrng = .init(width * 31 + height);
    for (0..height) |y| {
        for (0..width) |x| {
            for (0..channels) |c| {
                const value = (x * 3 + y * 5 + c * 40 + prng.random().uintLessThan(usize, 3)) % (max_value + 1);
                if (max_value < 256) try out.writer.writeByte(@intCast(value)) else try out.writer.writeInt(u16, @intCast(value), .big);
            }
        }
    }
    try out.writer.writeAll(trailer);
    return out.toOwnedSlice();
}

/// Builds a PCM or float WAV file with a sine per channel.
fn buildWav(format_tag: u16, channels: u16, bits: u16, frames: usize, trailer: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    const block: u16 = channels * bits / 8;
    const data_len: u32 = @intCast(frames * block);
    try w.writeAll("RIFF");
    try w.writeInt(u32, 36 + 8 + data_len, .little);
    try w.writeAll("WAVEfmt ");
    try w.writeInt(u32, 16, .little);
    try w.writeInt(u16, format_tag, .little);
    try w.writeInt(u16, channels, .little);
    try w.writeInt(u32, 44100, .little);
    try w.writeInt(u32, 44100 * @as(u32, block), .little);
    try w.writeInt(u16, block, .little);
    try w.writeInt(u16, bits, .little);
    try w.writeAll("LIST");
    try w.writeInt(u32, 3, .little);
    try w.writeAll("abc\x00");
    try w.writeAll("data");
    try w.writeInt(u32, data_len, .little);
    for (0..frames) |i| {
        for (0..channels) |c| {
            const phase = @as(f64, @floatFromInt(i)) * 0.05 * @as(f64, @floatFromInt(c + 1));
            const amplitude = @sin(phase);
            switch (bits) {
                8 => try w.writeByte(@intFromFloat(127.5 + 100.0 * amplitude)),
                16 => try w.writeInt(i16, @intFromFloat(20000.0 * amplitude), .little),
                24 => try w.writeInt(i24, @intFromFloat(5_000_000.0 * amplitude), .little),
                32 => if (format_tag == 3) try w.writeInt(u32, @bitCast(@as(f32, @floatCast(amplitude))), .little) else try w.writeInt(i32, @intFromFloat(1.0e9 * amplitude), .little),
                64 => try w.writeInt(u64, @bitCast(amplitude), .little),
                else => unreachable,
            }
        }
    }
    try w.writeAll(trailer);
    return out.toOwnedSlice();
}

/// Encodes, decodes and compares bit for bit. Returns the encoded size.
fn expectRestores(original: []const u8, level: usize) !usize {
    var encoded: std.Io.Writer.Allocating = .init(gpa);
    defer encoded.deinit();
    try media.encode(gpa, original, level, &encoded.writer);
    var decoded: std.Io.Writer.Allocating = .init(gpa);
    defer decoded.deinit();
    try media.decode(gpa, encoded.written(), &decoded.writer);
    try std.testing.expectEqualSlices(u8, original, decoded.written());
    return encoded.written().len;
}

test "parse recognizes netpbm layouts" {
    const gray = try buildNetpbm("P5", 7, 3, 255, "");
    defer gpa.free(gray);
    const gray_layout = try media.parse(gray);
    try expectEqual(media.Kind.netpbm, gray_layout.kind);
    try expectEqual(@as(usize, 21), gray_layout.sampleCount());
    try expectEqual(@as(u32, 7), gray_layout.row_len);
    try expectEqual(@as(u32, 1), gray_layout.channels);

    const deep = try buildNetpbm("P6", 4, 2, 65535, "tail");
    defer gpa.free(deep);
    const deep_layout = try media.parse(deep);
    try expectEqual(@as(u8, 2), deep_layout.source_bytes);
    try expectEqual(@as(u32, 12), deep_layout.row_len);
    try expectEqual(@as(usize, 48), deep_layout.data_len);
    try expectEqual(deep.len - 4 - 48, deep_layout.data_start);
}

test "parse recognizes wav layouts and skips other chunks" {
    const stereo = try buildWav(1, 2, 16, 100, "");
    defer gpa.free(stereo);
    const layout = try media.parse(stereo);
    try expectEqual(media.Kind.wav, layout.kind);
    try expectEqual(@as(u32, 2), layout.channels);
    try expectEqual(@as(usize, 200), layout.sampleCount());
    try expectEqual(@as(u8, 2), layout.source_bytes);
    const float = try buildWav(3, 1, 64, 10, "");
    defer gpa.free(float);
    try expectEqual(@as(usize, 10), (try media.parse(float)).sampleCount());
}

test "parse rejects unsupported or malformed media" {
    for ([_][]const u8{ "", "P4\n1 1\n\x00", "P5", "P5\n0 4\n255\n", "P5\n2 2\n70000\n", "P5\n2 2\n255", "P5\n4 4\n255\nab", "P6\n99999 99999\n255\n", "RIFF", "RIFFxxxxWAVE", "RIFFxxxxAVI fmt ", "GIF89a" }) |bytes| {
        try expectError(error.UnsupportedMedia, media.parse(bytes));
    }
    // ADPCM and 12-bit PCM are not PCM we handle.
    const adpcm = try buildWav(2, 1, 16, 4, "");
    defer gpa.free(adpcm);
    try expectError(error.UnsupportedMedia, media.parse(adpcm));
    const odd = try buildWav(1, 1, 16, 4, "");
    defer gpa.free(odd);
    odd[34] = 12;
    try expectError(error.UnsupportedMedia, media.parse(odd));
}

test "images are restored bit for bit and compress well" {
    inline for (.{ .{ "P5", 255 }, .{ "P5", 65535 }, .{ "P6", 255 }, .{ "P6", 1023 } }) |case| {
        const image = try buildNetpbm(case[0], 97, 61, case[1], "trailing bytes survive");
        defer gpa.free(image);
        const encoded_len = try expectRestores(image, 8);
        try std.testing.expect(encoded_len * 2 < image.len);
    }
    const tiny = try buildNetpbm("P5", 1, 1, 255, "");
    defer gpa.free(tiny);
    _ = try expectRestores(tiny, 0);
}

test "audio is restored bit for bit in every sample format" {
    inline for (.{ .{ 1, 1, 8 }, .{ 1, 2, 16 }, .{ 1, 6, 24 }, .{ 1, 2, 32 }, .{ 3, 2, 32 }, .{ 3, 1, 64 } }) |case| {
        const audio = try buildWav(case[0], case[1], case[2], 3000, "xy");
        defer gpa.free(audio);
        _ = try expectRestores(audio, 6);
    }
    // A partial final frame is carried in the suffix.
    const ragged = try buildWav(1, 2, 16, 50, "\x01\x02\x03");
    defer gpa.free(ragged);
    std.mem.writeInt(u32, ragged[std.mem.indexOf(u8, ragged, "data").? + 4 ..][0..4], 203, .little);
    _ = try expectRestores(ragged, 6);
    const silent = try buildWav(1, 2, 16, 0, "");
    defer gpa.free(silent);
    _ = try expectRestores(silent, 6);
}

test "decode rejects truncated and corrupted containers without crashing" {
    const image = try buildNetpbm("P6", 31, 17, 255, "end");
    defer gpa.free(image);
    var encoded: std.Io.Writer.Allocating = .init(gpa);
    defer encoded.deinit();
    try media.encode(gpa, image, 4, &encoded.writer);
    const valid = encoded.written();
    for (0..valid.len) |len| {
        var sink: std.Io.Writer.Allocating = .init(gpa);
        defer sink.deinit();
        try expectError(error.InsufficientData, media.decode(gpa, valid[0..len], &sink.writer));
    }
    // No changed byte gives another file: the header, the prefix and the
    // suffix are under the checksum of the container, the samples under
    // those of their chunks. What is under neither, the size hint in the
    // header of the pco stream, does not reach the output.
    const corrupt = try gpa.dupe(u8, valid);
    defer gpa.free(corrupt);
    for (valid, 0..) |original, idx| {
        for ([_]u8{ 0x01, 0x40, 0xff }) |flip| {
            corrupt[idx] = original ^ flip;
            var sink: std.Io.Writer.Allocating = .init(gpa);
            defer sink.deinit();
            if (media.decode(gpa, corrupt, &sink.writer)) |_| {
                try std.testing.expectEqualSlices(u8, image, sink.written());
            } else |err| try std.testing.expect(err == error.Corruption or err == error.InsufficientData);
        }
        corrupt[idx] = original;
    }
    // Nor can anything follow the end.
    const longer = try std.mem.concat(gpa, u8, &.{ valid, "x" });
    defer gpa.free(longer);
    var sink: std.Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    try expectError(error.Corruption, media.decode(gpa, longer, &sink.writer));
}

test "decode refuses a sample count no media file could have had" {
    const image = try buildNetpbm("P5", 4, 4, 255, "");
    defer gpa.free(image);
    var encoded: std.Io.Writer.Allocating = .init(gpa);
    defer encoded.deinit();
    try media.encode(gpa, image, 4, &encoded.writer);
    const bytes = encoded.written();
    // The count sits before the checksum of the header, which is made to
    // match: only the limit stands between the claim and the allocation.
    const header_len = std.mem.indexOf(u8, bytes, "pco!").? - 4;
    std.mem.writeInt(u64, bytes[header_len - 8 ..][0..8], media.max_file_bytes + 1, .little);
    std.mem.writeInt(u32, bytes[header_len..][0..4], std.hash.crc.@"CRC-32/ISCSI".hash(bytes[0..header_len]), .little);
    var sink: std.Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    try expectError(error.Corruption, media.decode(std.testing.failing_allocator, bytes, &sink.writer));
}

test "encode and decode release everything on allocation failure" {
    const audio = try buildWav(1, 2, 16, 400, "");
    defer gpa.free(audio);
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator, bytes: []const u8) !void {
            var encoded: std.Io.Writer.Allocating = .init(allocator);
            defer encoded.deinit();
            media.encode(allocator, bytes, 4, &encoded.writer) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => |other| return other,
            };
            var decoded: std.Io.Writer.Allocating = .init(allocator);
            defer decoded.deinit();
            media.decode(allocator, encoded.written(), &decoded.writer) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => |other| return other,
            };
        }
    }.run, .{audio});
}
