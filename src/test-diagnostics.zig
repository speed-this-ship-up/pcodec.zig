//! Tests of where and why decoding fails: every failure of a damaged or
//! truncated file names its reason, the byte it was noticed at and, where
//! the code that read it knew it, the chunk; and the reasons of the C header
//! are those of the library, by name and number.

const std = @import("std");
const pcodec = @import("root.zig");
const errors = @import("errors.zig");
const build_options = @import("build_options");
const standalone = pcodec.standalone;
const Diagnostics = errors.Diagnostics;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const gpa = std.testing.allocator;

fn ramp(nums: []i64) void {
    for (nums, 0..) |*num, i| num.* = @as(i64, @intCast(i)) * 3 + @as(i64, @intCast(i % 7));
}

/// A file of 6 chunks of 1000 numbers, with checksums and an index.
fn sixChunks() ![]u8 {
    var nums: [6000]i64 = undefined;
    ramp(&nums);
    return standalone.compress(i64, gpa, &nums, &.{ .paging_spec = .{ .equal_pages_up_to = 1000 } }, .{ .chunk_checksums = true });
}

test "a damaged chunk is named, and the place lies inside it" {
    const file = try sixChunks();
    defer gpa.free(file);
    const index = (try standalone.readIndex(file, .{})).?;
    var back: [6000]i64 = undefined;
    for ([_]usize{ 0, 2, 5 }) |k| {
        const start = index.entry(k).offset;
        const end = index.entry(k + 1).offset;
        const at: usize = @intCast(start + (end - start) / 2);
        file[at] ^= 0x21;
        defer file[at] ^= 0x21;
        var diag: Diagnostics = .{};
        try std.testing.expectError(error.Corruption, standalone.decompressInto(i64, gpa, file, &back, .{ .diagnostics = &diag }));
        try expect(diag.reason != .none);
        try expectEqual(@as(?u64, k), diag.chunk);
        const place = diag.byte_offset.?;
        try expect(place >= start and place <= end);

        // Through the index, chunks on their own sources: the same chunk,
        // the place still in the file.
        diag = .{};
        try std.testing.expectError(error.Corruption, standalone.decompressRange(i64, gpa, file, 0, &back, .{ .diagnostics = &diag }));
        try expectEqual(@as(?u64, k), diag.chunk);
        try expect(diag.byte_offset.? >= start and diag.byte_offset.? <= end);

        if (build_options.test_threads) {
            diag = .{};
            try std.testing.expectError(error.Corruption, pcodec.parallel.decompressInto(i64, std.testing.io, gpa, file, &back, .{ .diagnostics = &diag, .max_concurrent_chunks = 3 }));
            try expectEqual(@as(?u64, k), diag.chunk);
            try expect(diag.byte_offset.? >= start and diag.byte_offset.? <= end);
        }
    }
}

test "a truncated file ends in a chunk, at a place before its end" {
    const file = try sixChunks();
    defer gpa.free(file);
    const index = (try standalone.readIndex(file, .{})).?;
    var back: [6000]i64 = undefined;
    for ([_]usize{ 1, 4 }) |k| {
        const start = index.entry(k).offset;
        const cut: usize = @intCast(start + 10);
        var diag: Diagnostics = .{};
        try std.testing.expectError(error.InsufficientData, standalone.decompressInto(i64, gpa, file[0..cut], &back, .{ .diagnostics = &diag }));
        try expectEqual(errors.Reason.input_ends, diag.reason);
        try expectEqual(@as(?u64, k), diag.chunk);
        try expect(diag.byte_offset.? >= start and diag.byte_offset.? <= cut);
    }
    // Cut inside the header: no chunk yet.
    var diag: Diagnostics = .{};
    try std.testing.expectError(error.InsufficientData, standalone.decompressInto(i64, gpa, file[0..5], &back, .{ .diagnostics = &diag }));
    try expectEqual(errors.Reason.input_ends, diag.reason);
    try expectEqual(@as(?u64, null), diag.chunk);
    try expectEqual(@as(?u64, 0), diag.byte_offset);
}

test "the header and the index say where they are wrong" {
    const file = try sixChunks();
    defer gpa.free(file);
    var back: [6000]i64 = undefined;
    var diag: Diagnostics = .{};
    file[0] ^= 1;
    try std.testing.expectError(error.Corruption, standalone.decompressInto(i64, gpa, file, &back, .{ .diagnostics = &diag }));
    file[0] ^= 1;
    try expectEqual(errors.Reason.bad_magic, diag.reason);
    try expectEqual(@as(?u64, 0), diag.byte_offset);

    // An entry of the index that does not fit the file.
    const index = (try standalone.readIndex(file, .{})).?;
    const entries_at = file.len - pcodec.chunk_index.footer_size - index.entries.len;
    const entry_2: usize = entries_at + 2 * pcodec.chunk_index.entry_size;
    file[entry_2] ^= 0x40;
    diag = .{};
    try std.testing.expectError(error.Corruption, standalone.readIndex(file, .{ .diagnostics = &diag }));
    file[entry_2] ^= 0x40;
    try expectEqual(errors.Reason.invalid_index, diag.reason);
    try expect(diag.byte_offset.? >= entries_at and diag.byte_offset.? < file.len);
}

test "a diagnostics record used again holds the last failure only" {
    const file = try sixChunks();
    defer gpa.free(file);
    var back: [6000]i64 = undefined;
    var diag: Diagnostics = .{};
    file[0] ^= 1;
    try std.testing.expectError(error.Corruption, standalone.decompressInto(i64, gpa, file, &back, .{ .diagnostics = &diag }));
    file[0] ^= 1;
    try std.testing.expectError(error.InsufficientData, standalone.decompressInto(i64, gpa, file[0 .. file.len / 2], &back, .{ .diagnostics = &diag }));
    try expectEqual(errors.Reason.input_ends, diag.reason);
    try expect(diag.byte_offset.? > 0 and diag.chunk != null);
}

test "the reasons of the C header are the library's, by name and number" {
    const header = @embedFile("pcodec_h");
    var seen: usize = 0;
    var lines = std.mem.splitScalar(u8, header, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " ,");
        if (!std.mem.startsWith(u8, trimmed, "PCODEC_REASON_")) continue;
        const eq = std.mem.indexOf(u8, trimmed, " = ").?;
        const name = trimmed["PCODEC_REASON_".len..eq];
        const number = try std.fmt.parseInt(u16, trimmed[eq + 3 ..], 10);
        const reason: errors.Reason = @fromBackingInt(number);
        var lower: [64]u8 = undefined;
        try std.testing.expectEqualStrings(std.ascii.lowerString(&lower, name), @tagName(reason));
        seen += 1;
    }
    try expectEqual(std.enums.values(errors.Reason).len, seen);
}
