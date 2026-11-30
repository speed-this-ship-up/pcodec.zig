//! Tests of the public declarations of `work_memory.zig`.

const std = @import("std");
const pcodec = @import("root.zig");
const WorkMemory = @import("work_memory.zig").WorkMemory;
const large_min = @import("work_memory.zig").large_min;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const gpa = std.testing.allocator;

test "WorkMemory hands out again what is freed, without asking for more" {
    var work: WorkMemory = .init(gpa);
    defer work.deinit();
    const a = work.allocator();
    const first = try a.alloc(u8, 1 << 20);
    const held = work.heldBytes();
    a.free(first);
    const second = try a.alloc(u8, 1 << 20);
    defer a.free(second);
    try expectEqual(first.ptr, second.ptr);
    try expectEqual(held, work.heldBytes());
    try expectEqual(@as(usize, 1), work.usedCount());
}

test "WorkMemory cuts parts from a free region and joins them back" {
    var work: WorkMemory = .init(gpa);
    defer work.deinit();
    const a = work.allocator();
    const whole = try a.alloc(u8, 2 << 20);
    const held = work.heldBytes();
    a.free(whole);
    // Five parts that fill the region; none needs more memory.
    var parts: [5][]u8 = undefined;
    for (&parts, [_]usize{ 512, 256, 512, 512, 256 }) |*part, kib| part.* = try a.alloc(u8, kib * 1024);
    try expectEqual(held, work.heldBytes());
    for (parts, 0..) |part, i| for (parts[i + 1 ..]) |other| {
        const start, const other_start = .{ @intFromPtr(part.ptr), @intFromPtr(other.ptr) };
        try expect(start + part.len <= other_start or other_start + other.len <= start);
    };
    // Freed in an order that leaves holes, they still join into one part.
    for ([_]usize{ 1, 3, 0, 4, 2 }) |index| a.free(parts[index]);
    const again = try a.alloc(u8, 2 << 20);
    defer a.free(again);
    try expectEqual(whole.ptr, again.ptr);
    try expectEqual(held, work.heldBytes());
}

test "WorkMemory honours alignment" {
    var work: WorkMemory = .init(gpa);
    defer work.deinit();
    const a = work.allocator();
    const pad = try a.alloc(u8, 3);
    defer a.free(pad);
    const line = try a.alignedAlloc(u8, .@"64", 100);
    defer a.free(line);
    const page = try a.alignedAlloc(u8, .fromByteUnits(4096), 5000);
    defer a.free(page);
    const big = try a.alignedAlloc(u64, .fromByteUnits(1 << 16), large_min);
    defer a.free(big);
    try expect(std.mem.isAligned(@intFromPtr(line.ptr), 64));
    try expect(std.mem.isAligned(@intFromPtr(page.ptr), 4096));
    try expect(std.mem.isAligned(@intFromPtr(big.ptr), 1 << 16));
}

test "WorkMemory grows a part into free memory after it and shrinks it in place" {
    var work: WorkMemory = .init(gpa);
    defer work.deinit();
    const a = work.allocator();
    var part = try a.alloc(u8, 1000);
    @memset(part, 7);
    try expect(a.resize(part, 4000));
    part = part.ptr[0..4000];
    try expect(a.resize(part, 10));
    part = part.ptr[0..10];
    const after = try a.alloc(u8, 100);
    defer a.free(after);
    // The part after it now holds the memory it would grow into.
    try expect(!a.resize(part, 4000));
    for (part) |byte| try expectEqual(@as(u8, 7), byte);
    a.free(part);
}

test "WorkMemory replaces regions that are wholly free and too small" {
    var work: WorkMemory = .init(gpa);
    defer work.deinit();
    const a = work.allocator();
    a.free(try a.alloc(u8, 128 * 1024));
    const big = try a.alloc(u8, 1 << 20);
    defer a.free(big);
    // The small region went back; only the large one is held.
    try expectEqual(@as(usize, 1 << 20), work.heldBytes());
}

test "chunk after chunk, working memory neither grows nor keeps anything in use" {
    var nums: [50_000]i64 = undefined;
    var prng: std.Random.DefaultPrng = .init(5);
    for (&nums, 0..) |*num, i| num.* = @as(i64, @intCast(i)) * 100 + prng.random().intRangeAtMost(i64, -3, 3) * 100 + 7;
    var work: WorkMemory = .init(gpa);
    defer work.deinit();
    const file: pcodec.standalone.FileCompressor = .init(.{});
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var held: usize = 0;
    for (0..4) |round| {
        var chunk = try file.chunkCompressor(i64, work.allocator(), &nums, &.{}, null);
        try chunk.write(work.allocator(), &out.writer);
        chunk.deinit();
        try expectEqual(@as(usize, 0), work.usedCount());
        if (round == 0) held = work.heldBytes() else try expectEqual(held, work.heldBytes());
    }
}
