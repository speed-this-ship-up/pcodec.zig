//! Tests of the chunk index through the public interface: writing it,
//! reading ranges and decoding on several threads with it, and what a
//! damaged or lying index does.

const std = @import("std");
const pcodec = @import("root.zig");
const build_options = @import("build_options");
const standalone = pcodec.standalone;
const parallel = pcodec.parallel;
const chunk_index = pcodec.chunk_index;
const Crc32c = @import("checksum.zig").Crc32c;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;
const io = std.testing.io;

fn testNums() [5000]i64 {
    var nums: [5000]i64 = undefined;
    for (&nums, 0..) |*num, i| num.* = @as(i64, @intCast(i)) * 31 + @as(i64, @intCast(i * 7919 % 97));
    return nums;
}

const config: pcodec.ChunkConfig = .{ .paging_spec = .{ .equal_pages_up_to = 700 }, .compression_level = 3 };

test "the index follows the end of the file, which is unchanged before it" {
    const nums = testNums();
    const with = try standalone.compress(i64, gpa, &nums, &config, .{});
    defer gpa.free(with);
    const without = try standalone.compress(i64, gpa, &nums, &config, .{ .index = false });
    defer gpa.free(without);
    try std.testing.expectEqualSlices(u8, without, with[0..without.len]);
    try expectEqual(without.len + chunk_index.size(8).?, with.len);
    const index = (try standalone.readIndex(with, .{})).?;
    try expectEqual(@as(usize, 8), index.chunkCount());
    try expectEqual(@as(u64, nums.len), index.numberCount());
    try expectEqual(@as(?chunk_index.Index, null), try standalone.readIndex(without, .{}));
    // The size guarantee covers it, and parallel compression writes it too.
    try expect(with.len <= try standalone.guarantee.fileSize(.i64, nums.len, config.paging_spec, .{}));
    const concurrent = try parallel.compress(i64, io, gpa, &nums, &config, .{ .max_concurrent_chunks = 1 });
    defer gpa.free(concurrent);
    try std.testing.expectEqualSlices(u8, with, concurrent);
}

test "every range of numbers reads the same with an index and without one" {
    const nums = testNums();
    for ([_]bool{ true, false }) |index| {
        const bytes = try standalone.compress(i64, gpa, &nums, &config, .{ .index = index });
        defer gpa.free(bytes);
        var dst: [1600]i64 = undefined;
        for ([_]usize{ 0, 1, 255, 256, 699, 700, 701, 1399, 3000, 4999, 5000, 7000 }) |first| {
            for ([_]usize{ 0, 1, 2, 255, 256, 257, 700, 1600 }) |len| {
                @memset(&dst, -1);
                const n = try standalone.decompressRange(i64, gpa, bytes, first, dst[0..len], .{});
                const want = nums[@min(first, nums.len)..@min(first + len, nums.len)];
                try expectEqual(want.len, n);
                try std.testing.expectEqualSlices(i64, want, dst[0..n]);
                for (dst[n..len]) |untouched| try expectEqual(@as(i64, -1), untouched);
            }
        }
    }
}

test "decoding on several threads gives what decoding on one gives" {
    if (!build_options.test_threads) return error.SkipZigTest;
    const nums = testNums();
    for ([_]bool{ true, false }) |index| {
        const bytes = try standalone.compress(i64, gpa, &nums, &config, .{ .index = index, .chunk_checksums = index });
        defer gpa.free(bytes);
        for ([_]usize{ 1, 2, 3, 16 }) |threads| {
            const all = try parallel.decompress(i64, io, gpa, bytes, .unlimited, .{ .max_concurrent_chunks = threads });
            defer gpa.free(all);
            try std.testing.expectEqualSlices(i64, &nums, all);
            for ([_]usize{ 0, 700, 1000, 5000, 6000 }) |len| {
                var dst: [6000]i64 = undefined;
                const progress = try parallel.decompressInto(i64, io, gpa, bytes, dst[0..len], .{ .max_concurrent_chunks = threads });
                try expectEqual(@min(len, nums.len), progress.n_processed);
                try expectEqual(len >= nums.len, progress.finished);
                try std.testing.expectEqualSlices(i64, nums[0..progress.n_processed], dst[0..progress.n_processed]);
            }
        }
        try expectError(error.OutputLimitExceeded, parallel.decompress(i64, io, gpa, bytes, .limited(4999), .{}));
    }
}

test "a damaged index stops the readers that use it and no others" {
    const nums = testNums();
    const bytes = try standalone.compress(i64, gpa, &nums, &config, .{});
    defer gpa.free(bytes);
    const index_start = bytes.len - chunk_index.size(8).?;
    for (index_start..bytes.len - chunk_index.magic.len) |at| {
        bytes[at] ^= 0x04;
        defer bytes[at] ^= 0x04;
        var diag: pcodec.Diagnostics = .{};
        try expectError(error.Corruption, standalone.readIndex(bytes, .{ .diagnostics = &diag }));
        try expectEqual(pcodec.errors.Reason.invalid_index, diag.reason);
        var dst: [10]i64 = undefined;
        try expectError(error.Corruption, standalone.decompressRange(i64, gpa, bytes, 100, &dst, .{}));
        try expectError(error.Corruption, parallel.decompress(i64, io, gpa, bytes, .unlimited, .{ .max_concurrent_chunks = 1 }));
        const plain = try standalone.decompress(i64, gpa, bytes, .unlimited, .{});
        defer gpa.free(plain);
        try std.testing.expectEqualSlices(i64, &nums, plain);
    }
}

test "an index that lies about a chunk, with a checksum that fits, is caught" {
    const nums = testNums();
    const bytes = try standalone.compress(i64, gpa, &nums, &config, .{});
    defer gpa.free(bytes);
    const entries_start = bytes.len - chunk_index.size(8).?;
    const entries = bytes[entries_start .. bytes.len - chunk_index.footer_size];
    // Entry 3 one number later, then entry 5 one byte later: each passes
    // the checks of the index itself but not the chunks.
    for ([_]usize{ 3 * 16 + 8, 5 * 16 }) |field| {
        const original = std.mem.readInt(u64, entries[field..][0..8], .little);
        std.mem.writeInt(u64, entries[field..][0..8], original + 1, .little);
        defer std.mem.writeInt(u64, entries[field..][0..8], original, .little);
        const checksum_at = bytes.len - chunk_index.footer_size;
        const checksum = std.mem.readInt(u32, bytes[checksum_at..][0..4], .little);
        std.mem.writeInt(u32, bytes[checksum_at..][0..4], Crc32c.hash(entries), .little);
        defer std.mem.writeInt(u32, bytes[checksum_at..][0..4], checksum, .little);
        _ = (try standalone.readIndex(bytes, .{})).?;
        try expectError(error.Corruption, parallel.decompress(i64, io, gpa, bytes, .unlimited, .{ .max_concurrent_chunks = 1 }));
        var dst: [700]i64 = undefined;
        var caught = false;
        for (0..8) |chunk| {
            _ = standalone.decompressRange(i64, gpa, bytes, chunk * 700, &dst, .{}) catch {
                caught = true;
                continue;
            };
        }
        try expect(caught);
    }
}

test "an empty file has an index of no chunks" {
    const bytes = try standalone.compress(u32, gpa, &.{}, &.{}, .{});
    defer gpa.free(bytes);
    const index = (try standalone.readIndex(bytes, .{})).?;
    try expectEqual(@as(usize, 0), index.chunkCount());
    try expectEqual(@as(u64, 0), index.numberCount());
    var dst: [4]u32 = undefined;
    try expectEqual(@as(usize, 0), try standalone.decompressRange(u32, gpa, bytes, 0, &dst, .{}));
    const all = try parallel.decompress(u32, io, gpa, bytes, .unlimited, .{});
    defer gpa.free(all);
    try expectEqual(@as(usize, 0), all.len);
    try expect(bytes.len <= try standalone.guarantee.fileSize(.u32, 0, .default, .{}));
}
