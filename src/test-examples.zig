//! The examples of `README.md`, compiled and run so that they stay true.

const std = @import("std");
const pcodec = @import("root.zig");
const build_options = @import("build_options");

test "README: compress and decompress a slice" {
    const gpa = std.testing.allocator;
    const prices = [_]f64{ 101.25, 101.50, 101.50, 101.75, 102.00, 101.75 };

    const compressed = try pcodec.standalone.compress(f64, gpa, &prices, &.{}, .{});
    defer gpa.free(compressed);

    // The limit is not optional: the size of the output is the data's claim.
    const restored = try pcodec.standalone.decompress(f64, gpa, compressed, .limited(1_000_000), .{});
    defer gpa.free(restored);

    try std.testing.expectEqualSlices(f64, &prices, restored);
}

test "README: settings and the reason of a failure" {
    const gpa = std.testing.allocator;
    var readings: [5000]i32 = undefined;
    for (&readings, 0..) |*reading, i| reading.* = @intCast(20_000 + (i * 7919) % 300);

    const config: pcodec.ChunkConfig = .{
        .compression_level = 10,
        .delta_spec = .{ .try_consecutive = 1 },
        .paging_spec = .{ .equal_pages_up_to = 2000 },
    };
    const compressed = try pcodec.standalone.compress(i32, gpa, &readings, &config, .{ .chunk_checksums = true });
    defer gpa.free(compressed);

    // A damaged file is an error with a reason, not a crash and not garbage.
    // Here the damage is inside a chunk, and its checksum catches it.
    compressed[compressed.len / 2] ^= 0x01;
    var diagnostics: pcodec.Diagnostics = .{};
    const result = pcodec.standalone.decompress(i32, gpa, compressed, .limited(5000), .{ .diagnostics = &diagnostics });
    try std.testing.expectError(error.Corruption, result);
    try std.testing.expectEqual(pcodec.errors.Reason.checksum_mismatch, diagnostics.reason);
}

test "README: decompress into a buffer of your own" {
    const gpa = std.testing.allocator;
    var counters: [1000]u64 = undefined;
    for (&counters, 0..) |*counter, i| counter.* = 1_000_000 + 3 * i;
    const compressed = try pcodec.standalone.compress(u64, gpa, &counters, &.{}, .{});
    defer gpa.free(compressed);

    var first: [300]u64 = undefined;
    const progress = try pcodec.standalone.decompressInto(u64, gpa, compressed, &first, .{});
    try std.testing.expectEqual(@as(usize, 300), progress.n_processed);
    try std.testing.expect(!progress.finished);
    try std.testing.expectEqualSlices(u64, counters[0..300], &first);
}

test "README: chunks on several threads" {
    if (!build_options.test_threads) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const samples = try gpa.alloc(f32, 100_000);
    defer gpa.free(samples);
    for (samples, 0..) |*sample, i| sample.* = @floatFromInt(i % 1000);

    const config: pcodec.ChunkConfig = .{ .paging_spec = .{ .equal_pages_up_to = 20_000 } };
    const compressed = try pcodec.parallel.compress(f32, io, gpa, samples, &config, .{ .max_concurrent_chunks = 4 });
    defer gpa.free(compressed);

    // The same bytes as the single-threaded call.
    const sequential = try pcodec.standalone.compress(f32, gpa, samples, &config, .{});
    defer gpa.free(sequential);
    try std.testing.expectEqualSlices(u8, sequential, compressed);
}

test "README: pages of a wrapped file" {
    const gpa = std.testing.allocator;
    var column: [3000]u32 = undefined;
    for (&column, 0..) |*value, i| value.* = @intCast(i / 7);

    // The wrapping format decides where the header, the chunk metadata and
    // the pages go. Here they simply follow each other in one buffer.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const file: pcodec.wrapped.FileCompressor = .init(.{});
    try file.writeHeader(&out.writer);
    const config: pcodec.ChunkConfig = .{ .paging_spec = .{ .equal_pages_up_to = 1000 } };
    var chunk = try file.chunkCompressor(u32, gpa, &column, &config, null);
    defer chunk.deinit();
    try chunk.writeMeta(&out.writer);
    for (0..chunk.pageCount()) |page_idx| try chunk.writePage(gpa, page_idx, &out.writer);

    // The reader must know the count of numbers of every page.
    var src: pcodec.Source = .initSlice(out.written());
    const reader = try pcodec.wrapped.FileDecompressor.init(&src, null);
    var chunk_reader = try reader.chunkDecompressor(u32, gpa, &src, null);
    defer chunk_reader.deinit(gpa);
    var restored: [3000]u32 = undefined;
    for (0..3) |page_idx| {
        var page = try chunk_reader.pageDecompressor(gpa, &src, 1000, null);
        defer page.deinit(gpa);
        const progress = try page.read(restored[page_idx * 1000 ..][0..1000]);
        try std.testing.expect(progress.finished);
    }
    try std.testing.expectEqualSlices(u32, &column, &restored);
}

test "README: an image with the grid delta" {
    const gpa = std.testing.allocator;
    // A texture that differs from column to column and brightens downwards:
    // every pixel follows from its left, upper and upper-left neighbours.
    const width = 64;
    var pixels: [width * 48]u16 = undefined;
    for (&pixels, 0..) |*pixel, i| {
        const texture = (i % width) *% 2654435761 >> 7 & 0x3ff;
        pixel.* = @intCast(1000 + texture + 5 * (i / width));
    }

    // An extension: the reference pco cannot read this file.
    const config: pcodec.ChunkConfig = .{ .delta_spec = .{ .try_grid = .{ .row_len = width } } };
    const compressed = try pcodec.standalone.compress(u16, gpa, &pixels, &config, .{});
    defer gpa.free(compressed);
    const plain = try pcodec.standalone.compress(u16, gpa, &pixels, &.{}, .{});
    defer gpa.free(plain);
    try std.testing.expect(compressed.len < plain.len / 2);

    const restored = try pcodec.standalone.decompress(u16, gpa, compressed, .limited(pixels.len), .{});
    defer gpa.free(restored);
    try std.testing.expectEqualSlices(u16, &pixels, restored);
}
