//! Tests of the public declarations of `wrapped.zig`: headers, chunk
//! metadata and pages written and read independently, through slices and
//! through readers and writers of awkward buffer sizes.

const std = @import("std");
const pcodec = @import("root.zig");
const wrapped = pcodec.wrapped;
const ChunkConfig = pcodec.ChunkConfig;
const Source = pcodec.Source;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;

const Chunk = struct {
    nums: []const u32,
    config: ChunkConfig,
};

fn sequence(comptime n: usize) [n]u32 {
    @setEvalBranchQuota(10 * n);
    var nums: [n]u32 = undefined;
    for (&nums, 0..) |*num, i| num.* = @intCast(i);
    return nums;
}

const first = sequence(1700);
const second = sequence(500);
const reference_chunks = [_]Chunk{
    .{ .nums = &first, .config = .{ .delta_spec = .no_op, .paging_spec = .{ .equal_pages_up_to = 600 } } },
    .{ .nums = &second, .config = .{ .delta_spec = .{ .try_consecutive = 2 }, .paging_spec = .{ .exact = &.{ 1, 499 } } } },
    .{ .nums = &.{ 1, 2, 3 }, .config = .{ .delta_spec = .try_lookback, .paging_spec = .{ .exact = &.{ 1, 1, 1 } } } },
    .{ .nums = &second, .config = .{ .delta_spec = .{ .try_conv1 = 6 }, .paging_spec = .{ .exact = &.{ 3, 250, 247 } } } },
};

/// Writes the header, then per chunk its metadata and pages.
fn compressChunks(chunks: []const Chunk, writer: *std.Io.Writer) !void {
    const file: wrapped.FileCompressor = .init(.{});
    try file.writeHeader(writer);
    for (chunks) |chunk| {
        var compressor = try file.chunkCompressor(u32, gpa, chunk.nums, &chunk.config, null);
        defer compressor.deinit();
        try compressor.writeMeta(writer);
        for (0..compressor.pageCount()) |page_idx| try compressor.writePage(gpa, page_idx, writer);
    }
}

/// Reads everything back page by page and batch by batch.
fn expectChunks(chunks: []const Chunk, src: *Source) !void {
    const file = try wrapped.FileDecompressor.init(src, null);
    try expectEqual(pcodec.FormatVersion.current, file.format_version);
    for (chunks) |chunk| {
        var decompressor = try file.chunkDecompressor(u32, gpa, src, null);
        defer decompressor.deinit(gpa);
        const n_per_page = try chunk.config.paging_spec.nPerPage(gpa, chunk.nums.len, null);
        defer gpa.free(n_per_page);
        var page_start: usize = 0;
        for (n_per_page) |page_n| {
            var page = try decompressor.pageDecompressor(gpa, src, page_n, null);
            defer page.deinit(gpa);
            const nums = try gpa.alloc(u32, page_n);
            defer gpa.free(nums);
            var start: usize = 0;
            while (start < page_n) {
                const end = @min(start + pcodec.full_batch_n, page_n);
                const progress = try page.read(nums[start..end]);
                try expectEqual(end - start, progress.n_processed);
                try expectEqual(end == page_n, progress.finished);
                start = end;
            }
            try std.testing.expectEqualSlices(u32, chunk.nums[page_start..][0..page_n], nums);
            page_start += page_n;
        }
    }
}

test "wrapped chunks and pages round-trip through a slice" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try compressChunks(&reference_chunks, &out.writer);
    var src: Source = .initSlice(out.written());
    try expectChunks(&reference_chunks, &src);
    try expectEqual(@as(u64, out.written().len), src.bytesConsumed());
}

test "wrapped round-trips through a real file with tiny buffers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    {
        const file = try tmp.dir.createFile(io, "chunks.pco", .{});
        defer file.close(io);
        var buffer: [7]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try compressChunks(&reference_chunks, &writer.interface);
        try writer.interface.flush();
    }
    for ([_]usize{ 1, 64, 4096, 1 << 16 }) |capacity| {
        const file = try tmp.dir.openFile(io, "chunks.pco", .{});
        defer file.close(io);
        const buffer = try gpa.alloc(u8, capacity);
        defer gpa.free(buffer);
        var reader = file.readerStreaming(io, buffer);
        var src: Source = .initReader(&reader.interface);
        try expectChunks(&reference_chunks, &src);
    }
}

test "wrapped page sizes: hints are sane and the guarantee holds" {
    var prng: std.Random.DefaultPrng = .init(0x9a6e);
    var noise: [3000]u32 = undefined;
    for (&noise) |*num| num.* = prng.random().int(u32);
    const config: ChunkConfig = .{ .paging_spec = .{ .equal_pages_up_to = 700 } };
    const file: wrapped.FileCompressor = .init(.{});
    var compressor = try file.chunkCompressor(u32, gpa, &noise, &config, null);
    defer compressor.deinit();
    try expectEqual(@as(usize, 5), compressor.pageCount());
    try expectEqual(@as(usize, 600), try compressor.pageN(0));

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try compressor.writeMeta(&out.writer);
    try std.testing.expect(out.written().len <= compressor.metaSizeHint());
    for (0..5) |page_idx| {
        const before = out.written().len;
        try compressor.writePage(gpa, page_idx, &out.writer);
        try std.testing.expect(out.written().len - before <= try compressor.pageSizeHint(page_idx));
    }
    try std.testing.expect(out.written().len <= wrapped.guarantee.chunkSize(.u32, noise.len));
    try expectEqual(@as(usize, 2), wrapped.guarantee.headerSize());
}

test "the size guarantee of a chunk holds however finely it is paged" {
    var prng: std.Random.DefaultPrng = .init(0x7a9e);
    const random = prng.random();
    const file: wrapped.FileCompressor = .init(.{});
    inline for (.{ u8, i16, u32, f64 }) |T| {
        // Every second number alike, the rest anything: bins that pay over
        // the chunk, and tANS states that weigh on a page of a few numbers.
        var nums: [1200]T = undefined;
        for (&nums, 0..) |*num, i| num.* = if (i % 2 == 0) 0 else @bitCast(random.int(@Int(.unsigned, @bitSizeOf(T))));
        for ([_]usize{ 1, 2, 3, 8, 50, 1200 }) |page_n| {
            for ([_]ChunkConfig{
                .{ .mode_spec = .classic, .delta_spec = .no_op },
                .{},
                .{ .delta_spec = .{ .try_consecutive = 1 } },
            }) |base_config| {
                var config = base_config;
                config.paging_spec = .{ .equal_pages_up_to = page_n };
                config.enable_8_bit = true;
                var compressor = try file.chunkCompressor(T, gpa, &nums, &config, null);
                defer compressor.deinit();
                var out: std.Io.Writer.Allocating = .init(gpa);
                defer out.deinit();
                try compressor.writeMeta(&out.writer);
                for (0..compressor.pageCount()) |page_idx| try compressor.writePage(gpa, page_idx, &out.writer);
                try std.testing.expect(out.written().len <= wrapped.guarantee.chunkSize(.of(T), nums.len));

                // And it still is the numbers.
                var src: Source = .initSlice(out.written());
                const reader: wrapped.FileDecompressor = .{ .format_version = .current };
                var decompressor = try reader.chunkDecompressor(T, gpa, &src, null);
                defer decompressor.deinit(gpa);
                var start: usize = 0;
                for (0..compressor.pageCount()) |page_idx| {
                    const n = try compressor.pageN(page_idx);
                    var page = try decompressor.pageDecompressor(gpa, &src, n, null);
                    defer page.deinit(gpa);
                    var back: [1200]T = undefined;
                    _ = try page.read(back[0..n]);
                    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(nums[start..][0..n]), std.mem.sliceAsBytes(back[0..n]));
                    start += n;
                }
            }
        }
    }
}

test "wrapped compressor rejects page indices out of range instead of panicking" {
    const file: wrapped.FileCompressor = .init(.{});
    const config: ChunkConfig = .{};
    var compressor = try file.chunkCompressor(u32, gpa, &.{ 1, 2, 3 }, &config, null);
    defer compressor.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try expectError(error.InvalidArgument, compressor.pageSizeHint(1));
    try expectError(error.InvalidArgument, compressor.pageN(1));
    try expectError(error.InvalidArgument, compressor.writePage(gpa, 1, &out.writer));
    try expectError(error.InvalidArgument, compressor.writePage(gpa, std.math.maxInt(usize), &out.writer));
    try expectEqual(@as(usize, 0), out.written().len);
}

test "wrapped chunkCompressor rejects empty and oversized chunks and bad configs" {
    const file: wrapped.FileCompressor = .init(.{});
    var diag: pcodec.Diagnostics = .{};
    try expectError(error.InvalidArgument, file.chunkCompressor(u32, gpa, &.{}, &.{}, &diag));
    try expectEqual(pcodec.errors.Reason.empty_chunk, diag.reason);
    try expectError(error.InvalidArgument, file.chunkCompressor(u8, gpa, &.{1}, &.{}, &diag));
    try expectEqual(pcodec.errors.Reason.eight_bit_disabled, diag.reason);
    try expectError(error.InvalidArgument, file.chunkCompressor(u32, gpa, &.{1}, &.{ .paging_spec = .{ .exact = &.{2} } }, &diag));
    try expectEqual(pcodec.errors.Reason.invalid_paging, diag.reason);
    // The grid delta is an extension: the file must opt in.
    const grid_config: ChunkConfig = .{ .delta_spec = .{ .try_grid = .{ .row_len = 2 } } };
    try expectError(error.InvalidArgument, file.chunkCompressor(u32, gpa, &.{ 1, 2, 3, 4 }, &grid_config, &diag));
    try expectEqual(pcodec.errors.Reason.extension_not_enabled, diag.reason);
    const too_many = try gpa.alloc(u16, pcodec.constants.max_entries + 1);
    defer gpa.free(too_many);
    @memset(too_many, 0);
    try expectError(error.InvalidArgument, file.chunkCompressor(u16, gpa, too_many, &.{}, &diag));
    try expectEqual(pcodec.errors.Reason.chunk_too_large, diag.reason);
}

test "wrapped PageDecompressor.read enforces the destination length rule" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const chunk = [_]Chunk{.{ .nums = &first, .config = .{ .paging_spec = .{ .exact = &.{1700} } } }};
    try compressChunks(&chunk, &out.writer);
    var src: Source = .initSlice(out.written());
    const file = try wrapped.FileDecompressor.init(&src, null);
    var decompressor = try file.chunkDecompressor(u32, gpa, &src, null);
    defer decompressor.deinit(gpa);
    var diag: pcodec.Diagnostics = .{};
    var page = try decompressor.pageDecompressor(gpa, &src, 1700, &diag);
    defer page.deinit(gpa);

    var nums: [2048]u32 = undefined;
    try expectError(error.InvalidArgument, page.read(nums[0..100]));
    try expectEqual(pcodec.errors.Reason.destination_length, diag.reason);
    try expectEqual(@as(usize, 0), (try page.read(nums[0..0])).n_processed);
    try expectEqual(@as(usize, 512), (try page.read(nums[0..512])).n_processed);
    try expectEqual(@as(usize, 1188), page.nRemaining());
    // A destination at least as long as the rest may have any length.
    const rest = try page.read(nums[512..]);
    try expectEqual(@as(usize, 1188), rest.n_processed);
    try std.testing.expect(rest.finished);
    try std.testing.expectEqualSlices(u32, &first, nums[0..1700]);
    const done = try page.read(nums[0..256]);
    try expectEqual(@as(usize, 0), done.n_processed);
    try std.testing.expect(done.finished);
}

test "wrapped decompression of a page of the wrong declared size fails cleanly" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    // Noise needs bits for every number, so a page that claims more numbers
    // than were written runs out of data. (A page whose bins need no bits at
    // all has no size to check against: that is inherent to the format.)
    var prng: std.Random.DefaultPrng = .init(0x0bad);
    var noise: [500]u32 = undefined;
    for (&noise) |*num| num.* = prng.random().int(u32);
    const chunk = [_]Chunk{.{ .nums = &noise, .config = .{ .delta_spec = .{ .try_consecutive = 1 }, .paging_spec = .{ .exact = &.{500} } } }};
    try compressChunks(&chunk, &out.writer);
    for ([_]usize{ 501, 100_000, pcodec.constants.max_entries }) |wrong_n| {
        var src: Source = .initSlice(out.written());
        const file = try wrapped.FileDecompressor.init(&src, null);
        var decompressor = try file.chunkDecompressor(u32, gpa, &src, null);
        defer decompressor.deinit(gpa);
        var page = try decompressor.pageDecompressor(gpa, &src, wrong_n, null);
        defer page.deinit(gpa);
        const nums = try gpa.alloc(u32, wrong_n);
        defer gpa.free(nums);
        if (page.read(nums)) |_| return error.TestExpectedError else |err| {
            try std.testing.expect(err == error.InsufficientData or err == error.Corruption);
        }
    }
    var src: Source = .initSlice(out.written());
    const file = try wrapped.FileDecompressor.init(&src, null);
    var decompressor = try file.chunkDecompressor(u32, gpa, &src, null);
    defer decompressor.deinit(gpa);
    try expectError(error.InvalidArgument, decompressor.pageDecompressor(gpa, &src, pcodec.constants.max_entries + 1, null));
}

test "wrapped FileDecompressor rejects a newer major version" {
    var src: Source = .initSlice(&.{ 5, 0 });
    var diag: pcodec.Diagnostics = .{};
    try expectError(error.Corruption, wrapped.FileDecompressor.init(&src, &diag));
    try expectEqual(pcodec.errors.Reason.unsupported_format_version, diag.reason);
    // An unknown revision of the extensions: a newer one, and revision 0.
    for ([_]u8{ 0x82, 0xff, 0x80 }) |minor| {
        var extended: Source = .initSlice(&.{ 4, minor });
        diag = .{};
        try expectError(error.Corruption, wrapped.FileDecompressor.init(&extended, &diag));
        try expectEqual(pcodec.errors.Reason.unsupported_format_version, diag.reason);
    }
    var known: Source = .initSlice(&.{ 4, 0x81 });
    try std.testing.expect((try wrapped.FileDecompressor.init(&known, null)).format_version.isExtended());
    var empty: Source = .initSlice("");
    try expectError(error.InsufficientData, wrapped.FileDecompressor.init(&empty, null));
    var truncated: Source = .initSlice(&.{4});
    try expectError(error.InsufficientData, wrapped.FileDecompressor.init(&truncated, null));
    var old: Source = .initSlice(&.{ 2, 99 });
    const file = try wrapped.FileDecompressor.init(&old, null);
    try expectEqual(@as(u8, 2), file.format_version.major);
    try expectEqual(@as(u64, 1), old.bytesConsumed());
}
