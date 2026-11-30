//! Tests of the public declarations of `parallel.zig`.

const std = @import("std");
const pcodec = @import("root.zig");
const parallel = pcodec.parallel;
const ChunkConfig = pcodec.ChunkConfig;
const gpa = std.testing.allocator;
const io = std.testing.io;

fn testNums() [20_000]f64 {
    var prng: std.Random.DefaultPrng = .init(0x9a2a);
    var nums: [20_000]f64 = undefined;
    for (&nums, 0..) |*num, i| num.* = @as(f64, @floatFromInt(i / 7)) * 0.5 + prng.random().float(f64);
    return nums;
}

test "parallel.compress writes exactly what the sequential function writes" {
    const nums = testNums();
    for ([_]usize{ 1, 3, 1000, 7777, 1 << 20 }) |chunk_n| {
        const config: ChunkConfig = .{ .paging_spec = .{ .equal_pages_up_to = chunk_n }, .compression_level = 3 };
        const sequential = try pcodec.standalone.compress(f64, gpa, nums[0..@min(nums.len, chunk_n * 40)], &config, .{});
        defer gpa.free(sequential);
        for ([_]usize{ 1, 2, 16 }) |window| {
            const concurrent = try parallel.compress(f64, io, gpa, nums[0..@min(nums.len, chunk_n * 40)], &config, .{ .max_concurrent_chunks = window });
            defer gpa.free(concurrent);
            try std.testing.expectEqualSlices(u8, sequential, concurrent);
        }
    }
}

test "parallel.compress handles empty input and checksums" {
    const empty = try parallel.compress(u32, io, gpa, &.{}, &.{}, .{});
    defer gpa.free(empty);
    const expected_empty = try pcodec.standalone.compress(u32, gpa, &.{}, &.{}, .{});
    defer gpa.free(expected_empty);
    try std.testing.expectEqualSlices(u8, expected_empty, empty);

    const nums = testNums();
    const config: ChunkConfig = .{ .paging_spec = .{ .equal_pages_up_to = 4096 } };
    const checked = try parallel.compress(f64, io, gpa, &nums, &config, .{ .chunk_checksums = true });
    defer gpa.free(checked);
    const decompressed = try pcodec.standalone.decompress(f64, gpa, checked, .unlimited, .{});
    defer gpa.free(decompressed);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&nums), std.mem.sliceAsBytes(decompressed));
}

test "parallel.compress reports invalid arguments with their reason" {
    var diag: pcodec.Diagnostics = .{};
    try std.testing.expectError(error.InvalidArgument, parallel.compress(u8, io, gpa, &.{1}, &.{}, .{ .diagnostics = &diag }));
    try std.testing.expectEqual(pcodec.errors.Reason.eight_bit_disabled, diag.reason);
    // Zero threads are refused before a byte is written.
    var out: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out);
    try std.testing.expectError(error.InvalidArgument, parallel.compressInto(u32, io, gpa, &.{1}, &.{}, &writer, .{ .max_concurrent_chunks = 0, .diagnostics = &diag }));
    try std.testing.expectEqual(pcodec.errors.Reason.zero_concurrent_chunks, diag.reason);
    try std.testing.expectEqual(@as(usize, 0), writer.end);
    try std.testing.expectError(error.InvalidArgument, parallel.compress(u32, io, gpa, &.{ 1, 2 }, &.{ .paging_spec = .{ .exact = &.{5} } }, .{ .diagnostics = &diag }));
    try std.testing.expectEqual(pcodec.errors.Reason.invalid_paging, diag.reason);
}

test "parallel.compress reports a failing destination" {
    const nums = testNums();
    var small: [100]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&small);
    const config: ChunkConfig = .{ .paging_spec = .{ .equal_pages_up_to = 2000 }, .mode_spec = .classic };
    try std.testing.expectError(error.WriteFailed, parallel.compressInto(f64, io, gpa, &nums, &config, &writer, .{}));
}

/// What `compressChunksWith` must write: the chunks one after the other.
fn sequentialChunks(file: *const pcodec.standalone.FileCompressor, nums: []const f64, n_per_chunk: []const usize, config: *const ChunkConfig) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var start: usize = 0;
    for (n_per_chunk) |chunk_n| {
        var chunk = try file.chunkCompressor(f64, gpa, nums[start..][0..chunk_n], config, null);
        defer chunk.deinit();
        try chunk.write(gpa, &out.writer);
        start += chunk_n;
    }
    return out.toOwnedSlice();
}

test "Slots serve call after call, and many more chunks than there are places" {
    const nums = testNums();
    const config: ChunkConfig = .{ .compression_level = 2 };
    // 2000 chunks of ten numbers through three threads and their six places.
    const n_per_chunk: [2000]usize = @splat(10);
    const file: pcodec.standalone.FileCompressor = .init(.{ .n_hint = nums.len, .uniform_type = .f64 });
    const sequential = try sequentialChunks(&file, &nums, &n_per_chunk, &config);
    defer gpa.free(sequential);

    var slots: parallel.Slots = try .init(gpa, 3);
    defer slots.deinit();
    for (0..3) |_| {
        var concurrent: std.Io.Writer.Allocating = .init(gpa);
        defer concurrent.deinit();
        try parallel.compressChunksWith(f64, io, &slots, &file, &nums, &n_per_chunk, &config, &concurrent.writer, null, null, null);
        try std.testing.expectEqualSlices(u8, sequential, concurrent.written());
    }
}

test "after a call that failed, Slots serve the next one with its own chunks" {
    const first = testNums();
    // Other numbers, so that a chunk left over from a failed call shows.
    var second = first;
    for (&second) |*num| num.* = num.* * 3.0 + 1.0;
    const config: ChunkConfig = .{ .compression_level = 2 };
    const n_per_chunk: [2000]usize = @splat(10);
    const file: pcodec.standalone.FileCompressor = .init(.{ .n_hint = first.len, .uniform_type = .f64 });
    const expected = try sequentialChunks(&file, &second, &n_per_chunk, &config);
    defer gpa.free(expected);

    var slots: parallel.Slots = try .init(gpa, 4);
    defer slots.deinit();
    var whole: std.Io.Writer.Allocating = .init(gpa);
    defer whole.deinit();
    // Room for none, one, a few or many of the 2000 chunks: the threads are
    // at later ones, or waiting for a place, when the writer gives up.
    for ([_]usize{ 0, 1, 300, 5000 }) |capacity| {
        const small = try gpa.alloc(u8, capacity);
        defer gpa.free(small);
        var writer: std.Io.Writer = .fixed(small);
        try std.testing.expectError(error.WriteFailed, parallel.compressChunksWith(f64, io, &slots, &file, &first, &n_per_chunk, &config, &writer, null, null, null));
        whole.clearRetainingCapacity();
        try parallel.compressChunksWith(f64, io, &slots, &file, &second, &n_per_chunk, &config, &whole.writer, null, null, null);
        try std.testing.expectEqualSlices(u8, expected, whole.written());
    }
    // The same after chunks that could not be compressed: their error and
    // its reason are not handed to the next call.
    const refused: ChunkConfig = .{ .compression_level = 99 };
    var diag: pcodec.Diagnostics = .{};
    try std.testing.expectError(error.InvalidArgument, parallel.compressChunksWith(f64, io, &slots, &file, &first, &n_per_chunk, &refused, &whole.writer, null, null, &diag));
    try std.testing.expectEqual(pcodec.errors.Reason.invalid_compression_level, diag.reason);
    whole.clearRetainingCapacity();
    diag = .{};
    try parallel.compressChunksWith(f64, io, &slots, &file, &second, &n_per_chunk, &config, &whole.writer, null, null, &diag);
    try std.testing.expectEqualSlices(u8, expected, whole.written());
    try std.testing.expectEqual(pcodec.errors.Reason.none, diag.reason);
}

/// A call for `cancelableCall` to run as a task of its own.
const CanceledCall = struct {
    slots: *parallel.Slots,
    file: *const pcodec.standalone.FileCompressor,
    nums: []const f64,
    n_per_chunk: []const usize,
    config: *const ChunkConfig,
    out: *std.Io.Writer.Allocating,

    fn run(call: CanceledCall) parallel.Error!void {
        return parallel.compressChunksWith(f64, io, call.slots, call.file, call.nums, call.n_per_chunk, call.config, &call.out.writer, null, null, null);
    }
};

test "a canceled call returns with its threads stopped, and the Slots serve on" {
    const nums = testNums();
    const config: ChunkConfig = .{ .compression_level = 2 };
    const n_per_chunk: [2000]usize = @splat(10);
    const file: pcodec.standalone.FileCompressor = .init(.{ .n_hint = nums.len, .uniform_type = .f64 });
    const expected = try sequentialChunks(&file, &nums, &n_per_chunk, &config);
    defer gpa.free(expected);

    var slots: parallel.Slots = try .init(gpa, 3);
    defer slots.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (0..20) |_| {
        out.clearRetainingCapacity();
        const call: CanceledCall = .{ .slots = &slots, .file = &file, .nums = &nums, .n_per_chunk = &n_per_chunk, .config = &config, .out = &out };
        var task = io.concurrent(CanceledCall.run, .{call}) catch return error.SkipZigTest;
        // Canceled at once, the call is somewhere among its 2000 chunks; if
        // it has finished all the same, what it wrote must be whole.
        if (task.cancel(io)) |_| {
            try std.testing.expectEqualSlices(u8, expected, out.written());
        } else |err| {
            try std.testing.expectEqual(error.Canceled, err);
            try std.testing.expect(std.mem.startsWith(u8, expected, out.written()));
        }
        out.clearRetainingCapacity();
        try parallel.compressChunksWith(f64, io, &slots, &file, &nums, &n_per_chunk, &config, &out.writer, null, null, null);
        try std.testing.expectEqualSlices(u8, expected, out.written());
    }
}

test "compressStreamWith matches standalone byte for byte across thread counts" {
    const nums = testNums();
    const config: ChunkConfig = .{ .paging_spec = .{ .equal_pages_up_to = 500 }, .compression_level = 2 };
    const expected = try pcodec.standalone.compress(f64, gpa, &nums, &config, .{});
    defer gpa.free(expected);

    const SliceFeed = struct {
        data: []const f64,
        pos: usize = 0,
        pub fn read(self: *@This(), dst: []f64) error{}!usize {
            const n = @min(dst.len, self.data.len - self.pos);
            @memcpy(dst[0..n], self.data[self.pos..][0..n]);
            self.pos += n;
            return n;
        }
    };

    for ([_]usize{ 1, 2, 4 }) |threads| {
        const file: pcodec.standalone.FileCompressor = .init(.{ .n_hint = nums.len, .uniform_type = .f64 });
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try file.writeHeader(&out.writer);
        var index: pcodec.chunk_index.Builder = .init(file.headerSize());
        defer index.deinit(gpa);
        var log: pcodec.standalone.DecisionLog(f64) = .{};
        defer log.deinit(gpa);
        var slots: parallel.Slots = try .init(gpa, threads);
        defer slots.deinit();
        var feed: SliceFeed = .{ .data = &nums };
        try parallel.compressStreamWith(f64, io, &slots, &file, 500, &feed, &config, &out.writer, &index, &log, null);
        try file.writeFooter(&out.writer);
        try index.write(&out.writer);
        try std.testing.expectEqualSlices(u8, expected, out.written());
    }
}
