//! Tests of the public declarations of `chunk_memory.zig`.

const std = @import("std");
const chunk_memory = @import("chunk_memory.zig");
const ChunkMemory = chunk_memory.ChunkMemory;
const expect = std.testing.expect;
const gpa = std.testing.allocator;

test "ChunkMemory takes large parts at their own size and releases everything" {
    var counting: std.testing.FailingAllocator = .init(gpa, .{});
    var memory: ChunkMemory = .init(counting.allocator());
    defer memory.deinit();
    const a = memory.allocator();
    const big = try a.alloc(u8, 1 << 20);
    // The part and the list that records it, and no arena block around it.
    try expect(counting.allocated_bytes >= 1 << 20 and counting.allocated_bytes < (1 << 20) + 4096);
    const bigger = try a.realloc(big, 3 << 20);
    @memset(bigger, 1);
    for (0..100) |i| _ = try a.alloc(u32, i + 1);
    const freed_before = counting.freed_bytes;
    a.free(bigger);
    try expect(counting.freed_bytes - freed_before >= 3 << 20);
    // A second large part, left for `deinit` to free.
    _ = try a.alloc(u64, chunk_memory.large_min);
}
