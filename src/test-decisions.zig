//! Tests of decisions taken over from chunk to chunk: the same bytes on any
//! number of threads, little lost where the data changes, and a hint that
//! no longer fits is dropped.

const std = @import("std");
const pcodec = @import("root.zig");
const build_options = @import("build_options");
const choose = @import("compress/choose.zig");
const standalone = pcodec.standalone;
const parallel = pcodec.parallel;
const expect = std.testing.expect;
const gpa = std.testing.allocator;
const io = std.testing.io;

/// Segments of numbers of different kinds, not aligned to chunks or groups:
/// amounts in cents, a ramp, noise, small counts, again amounts.
fn changingNums(nums: []i64) void {
    var prng: std.Random.DefaultPrng = .init(0xdec1);
    const random = prng.random();
    for (nums, 0..) |*num, i| {
        const segment = i / 7300;
        const index: i64 = @intCast(i);
        num.* = switch (segment % 5) {
            0, 4 => @as(i64, random.intRangeAtMost(i32, 100, 90_000)) * 100,
            1 => index * 3 + random.intRangeAtMost(i64, -2, 2),
            2 => random.int(i64),
            else => random.intRangeAtMost(i64, 0, 40),
        };
    }
}

const config: pcodec.ChunkConfig = .{ .paging_spec = .{ .equal_pages_up_to = 1000 }, .compression_level = 4 };

test "decisions taken over give the same bytes on any number of threads" {
    if (!build_options.test_threads) return error.SkipZigTest;
    const nums = try gpa.alloc(i64, 70_000);
    defer gpa.free(nums);
    changingNums(nums);
    const sequential = try standalone.compress(i64, gpa, nums, &config, .{});
    defer gpa.free(sequential);
    for ([_]usize{ 1, 2, 3, 16 }) |threads| {
        const concurrent = try parallel.compress(i64, io, gpa, nums, &config, .{ .max_concurrent_chunks = threads });
        defer gpa.free(concurrent);
        try std.testing.expectEqualSlices(u8, sequential, concurrent);
    }
    const back = try standalone.decompress(i64, gpa, sequential, .unlimited, .{});
    defer gpa.free(back);
    try std.testing.expectEqualSlices(i64, nums, back);
}

test "taking decisions over loses little where the data changes" {
    const nums = try gpa.alloc(i64, 70_000);
    defer gpa.free(nums);
    changingNums(nums);
    const reused = try standalone.compress(i64, gpa, nums, &config, .{ .index = false });
    defer gpa.free(reused);
    const fresh = try standalone.compress(i64, gpa, nums, &config, .{ .index = false, .reuse_decisions = false });
    defer gpa.free(fresh);
    // Exactly so here: the delta encodings taken over are those the chunks
    // would choose, and the mode is chosen afresh.
    try std.testing.expectEqual(fresh.len, reused.len);
}

test "a hint that does not fit the chunk is dropped" {
    // Multiples of 100 decide on IntMult; a chunk of plain noise must not
    // keep it, nor a chunk of a ramp keep no delta encoding.
    var cents: [5000]i64 = undefined;
    for (&cents, 0..) |*num, i| num.* = @as(i64, @intCast(i * 7919 % 9000)) * 100;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const from_cents = try choose.decide(i64, a, gpa, &cents, &.{}, 8, null);
    const hint = from_cents.decision.?;
    try expect(hint.plan == .int_mult);

    var noise: [5000]i64 = undefined;
    var prng: std.Random.DefaultPrng = .init(0x401e);
    for (&noise) |*num| num.* = prng.random().int(i64);
    const for_noise = try choose.decide(i64, a, gpa, &noise, &.{}, 8, hint);
    try expect(for_noise.decision.?.plan == .classic);

    var ramp: [5000]i64 = undefined;
    for (&ramp, 0..) |*num, i| num.* = @as(i64, @intCast(i)) * 100 + 5_000_000;
    const for_ramp = try choose.decide(i64, a, gpa, &ramp, &.{}, 8, hint);
    try expect(for_ramp.delta == .consecutive);
    // A hint that fits is kept as it is, its cost included.
    const kept = try choose.decide(i64, a, gpa, &cents, &.{}, 8, hint);
    try expect(kept.decision.?.cost == hint.cost);
}

test "what the config fixes is done for every chunk, hint or not" {
    var cents: [5000]i64 = undefined;
    for (&cents, 0..) |*num, i| num.* = @as(i64, @intCast(i * 7919 % 9000)) * 100;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const hint = (try choose.decide(i64, a, gpa, &cents, &.{}, 8, null)).decision.?;
    const fixed: pcodec.ChunkConfig = .{ .mode_spec = .classic, .delta_spec = .{ .try_consecutive = 2 } };
    const decided = try choose.decide(i64, a, gpa, &cents, &fixed, 8, hint);
    try expect(decided.split.mode == .classic);
    try expect(decided.delta == .consecutive and decided.delta.consecutive.order == 2);
    try expect(decided.decision == null);
}
