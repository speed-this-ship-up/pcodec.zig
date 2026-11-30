//! Tests of the decoding of two chunks together (`latent.pair_decoding`):
//! whatever the chunks hold, the numbers are those of decoding one chunk
//! after another, into a destination of any length, and a damaged file
//! fails as it does one chunk at a time.

const std = @import("std");
const pcodec = @import("root.zig");
const build_options = @import("build_options");
const standalone = pcodec.standalone;
const gpa = std.testing.allocator;

/// Segments of different kinds, so that chunks next to each other differ
/// in mode, delta encoding and bins.
fn changing(comptime T: type, nums: []T, seed: u64) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var ids: [64]T = undefined;
    for (&ids) |*id| id.* = if (@typeInfo(T) == .float) @floatFromInt(random.int(u16)) else random.int(T);
    for (nums, 0..) |*num, i| {
        num.* = switch (i / 1700 % 4) {
            // Repeated identifiers: lookback, sparse offsets.
            0 => ids[@min(random.uintLessThan(usize, ids.len), random.uintLessThan(usize, ids.len))],
            1 => if (@typeInfo(T) == .float) @as(T, @floatFromInt(i % 977)) * 0.25 else @intCast(i % 977),
            2 => if (@typeInfo(T) == .float) @floatFromInt(random.int(i16)) else random.int(T),
            else => if (@typeInfo(T) == .float) 3.0 else 3,
        };
    }
}

fn expectPairsAsInOrder(comptime T: type, nums: []const T, config: *const pcodec.ChunkConfig, options: standalone.CompressOptions) !void {
    const file = try standalone.compress(T, gpa, nums, config, options);
    defer gpa.free(file);
    const in_order = try standalone.decompress(T, gpa, file, .unlimited, .{});
    defer gpa.free(in_order);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(nums), std.mem.sliceAsBytes(in_order));
    const back = try gpa.alloc(T, nums.len + 300);
    defer gpa.free(back);
    for ([_]usize{ nums.len, nums.len + 300, nums.len / 2, 1000, 3000, 255, 0 }) |len| {
        @memset(std.mem.sliceAsBytes(back), 0);
        // The paired decoding itself, not the decoding in order that
        // `decompressInto` falls back on after a failure.
        const progress = try standalone.decompressIntoPaired(T, gpa, file, back[0..len], .always);
        const n = @min(len, nums.len);
        try std.testing.expectEqual(n, progress.n_processed);
        try std.testing.expectEqual(len >= nums.len, progress.finished);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(nums[0..n]), std.mem.sliceAsBytes(back[0..n]));
    }
}

/// Geometric numbers of either sign: wide offsets of many widths.
fn geometric(nums: []i64, seed: u64) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    for (nums) |*num| {
        const magnitude: i64 = @intFromFloat(@min(4e18, std.math.pow(f64, 1.5, random.float(f64) * 90.0)));
        num.* = if (random.boolean()) magnitude else -magnitude;
    }
}

test "chunks of wide geometric numbers decode in pairs too" {
    const nums = try gpa.alloc(i64, 40_000);
    defer gpa.free(nums);
    geometric(nums, 0x6e0);
    try expectPairsAsInOrder(i64, nums, &.{ .paging_spec = .{ .equal_pages_up_to = 8192 } }, .{});
}

test "chunks decoded in pairs give the numbers of one after another" {
    inline for (.{ u16, i32, u64, i64, f32, f64 }) |T| {
        const nums = try gpa.alloc(T, 13_000);
        defer gpa.free(nums);
        changing(T, nums, 0x9a1 + @sizeOf(T));
        for ([_]usize{ 1000, 2048, 1700, 4096 }) |chunk_n| {
            const config: pcodec.ChunkConfig = .{ .paging_spec = .{ .equal_pages_up_to = chunk_n } };
            try expectPairsAsInOrder(T, nums, &config, .{});
            try expectPairsAsInOrder(T, nums, &config, .{ .chunk_checksums = true });
        }
        // A lookback delta in every chunk, with a delta state.
        const lookback: pcodec.ChunkConfig = .{ .paging_spec = .{ .equal_pages_up_to = 2500 }, .delta_spec = .try_lookback };
        try expectPairsAsInOrder(T, nums, &lookback, .{});
        const consecutive: pcodec.ChunkConfig = .{ .paging_spec = .{ .equal_pages_up_to = 2500 }, .delta_spec = .{ .try_consecutive = 2 } };
        try expectPairsAsInOrder(T, nums, &consecutive, .{});
    }
}

test "threads decode chunks in pairs where each gets two, the numbers as in order" {
    if (!build_options.test_threads) return error.SkipZigTest;
    const nums = try gpa.alloc(u16, 9 * 1500 + 700);
    defer gpa.free(nums);
    changing(u16, nums, 0x51);
    const file = try standalone.compress(u16, gpa, nums, &.{ .paging_spec = .{ .equal_pages_up_to = 1500 } }, .{});
    defer gpa.free(file);
    const back = try gpa.alloc(u16, nums.len);
    defer gpa.free(back);
    // Ten chunks: up to five threads take pairs, more take one chunk each.
    for ([_]usize{ 1, 2, 3, 5, 6, 10 }) |threads| {
        @memset(back, 0);
        const progress = try pcodec.parallel.decompressInto(u16, std.testing.io, gpa, file, back, .{ .max_concurrent_chunks = threads });
        try std.testing.expectEqual(nums.len, progress.n_processed);
        try std.testing.expectEqualSlices(u16, nums, back);
    }
}

test "a damaged file fails in pairs as it does one chunk at a time" {
    const nums = try gpa.alloc(i64, 9000);
    defer gpa.free(nums);
    changing(i64, nums, 0x77);
    const file = try standalone.compress(i64, gpa, nums, &.{ .paging_spec = .{ .equal_pages_up_to = 1500 } }, .{ .chunk_checksums = true });
    defer gpa.free(file);
    const back = try gpa.alloc(i64, nums.len);
    defer gpa.free(back);
    var prng: std.Random.DefaultPrng = .init(0xdead);
    for (0..200) |_| {
        const at = prng.random().uintLessThan(usize, file.len);
        const flip: u8 = @as(u8, 1) << prng.random().int(u3);
        file[at] ^= flip;
        defer file[at] ^= flip;
        var paired: pcodec.Diagnostics = .{};
        var in_order: pcodec.Diagnostics = .{};
        const got = standalone.decompressInto(i64, gpa, file, back, .{ .diagnostics = &paired });
        const want = standalone.decompress(i64, gpa, file, .unlimited, .{ .diagnostics = &in_order });
        if (want) |numbers| {
            defer gpa.free(numbers);
            // The index may be what was damaged; the chunks decode alike.
            const progress = try got;
            try std.testing.expectEqualSlices(i64, numbers, back[0..progress.n_processed]);
        } else |err| {
            try std.testing.expectError(err, got);
            try std.testing.expectEqual(in_order.reason, paired.reason);
            try std.testing.expectEqual(in_order.chunk, paired.chunk);
            try std.testing.expectEqual(in_order.byte_offset, paired.byte_offset);
        }
    }
}
