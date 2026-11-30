//! Tests of the public declarations of `int_mult.zig`.

const std = @import("std");
const int_mult = @import("int_mult.zig");
const expectEqual = std.testing.expectEqual;
const gpa = std.testing.allocator;

test "int_mult split and join are inverse" {
    const nums = [_]u32{ 8, 1, 5 };
    var primary: [3]u32 = undefined;
    var secondary: [3]u32 = undefined;
    int_mult.split(u32, &nums, 4, &primary, &secondary);
    try std.testing.expectEqualSlices(u32, &.{ 2, 0, 1 }, &primary);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 1 }, &secondary);
    var joined: [3]u32 = undefined;
    int_mult.join(u32, 4, &primary, &secondary, &joined);
    try std.testing.expectEqualSlices(u32, &nums, &joined);
}

test "int_mult round-trips signed numbers and the full range" {
    var prng: std.Random.DefaultPrng = .init(0x1a7);
    const random = prng.random();
    inline for (.{ i8, u16, i32, i64, u64 }) |T| {
        const L = @import("../number.zig").Latent(T);
        var nums: [300]T = undefined;
        for (&nums) |*num| num.* = random.int(T);
        for ([_]L{ 1, 3, 100, std.math.maxInt(L) }) |base| {
            var primary: [300]L = undefined;
            var secondary: [300]L = undefined;
            var joined: [300]T = undefined;
            int_mult.split(T, &nums, base, &primary, &secondary);
            int_mult.join(T, base, &primary, &secondary, &joined);
            try std.testing.expectEqualSlices(T, &nums, &joined);
        }
    }
}

test "int_mult.join wraps on corrupt latents instead of trapping" {
    var out: [1]u8 = undefined;
    int_mult.join(u8, 200, &.{250}, &.{99}, &out);
    // (250 * 200 + 99) mod 256.
    try expectEqual(@as(u8, 179), out[0]);
}

test "chooseCandidateBase finds bases with evidence" {
    // Not significant enough.
    try expectEqual(@as(?int_mult.Candidate(u32), null), try int_mult.chooseCandidateBase(u32, gpa, &.{ 0, 4, 8 }));
    try expectEqual(@as(u32, 4), (try int_mult.chooseCandidateBase(u32, gpa, &.{ 0, 4, 8, 10, 14, 18, 20, 24, 28 })).?.base);
    // Two of three triples share a rare congruence.
    try expectEqual(@as(u32, 10), (try int_mult.chooseCandidateBase(u32, gpa, &.{ 1, 11, 21, 31, 41, 51, 61, 71, 82 })).?.base);
    // Only one of three does.
    try expectEqual(@as(?int_mult.Candidate(u32), null), try int_mult.chooseCandidateBase(u32, gpa, &.{ 1, 11, 22, 31, 41, 51, 61, 71, 82 }));
    try expectEqual(@as(?int_mult.Candidate(u32), null), try int_mult.chooseCandidateBase(u32, gpa, &.{}));
}

test "chooseCandidateBase detects evens when the signal is strong" {
    // With only 66 triples an unlucky draw can make a multiple of 2 look
    // better; the seed is fixed to a typical draw.
    var prng: std.Random.DefaultPrng = .init(0);
    var twos: [200]u32 = undefined;
    for (&twos) |*value| value.* = prng.random().uintLessThan(u32, 1000) * 2;
    try expectEqual(@as(u32, 2), (try int_mult.chooseCandidateBase(u32, gpa, &twos)).?.base);
}

test "chooseBase accepts multiples and declines random or short input" {
    var prng: std.Random.DefaultPrng = .init(0xba5e);
    const random = prng.random();
    var multiples: [3000]i64 = undefined;
    for (&multiples) |*num| num.* = @as(i64, random.intRangeAtMost(i32, -100_000, 100_000)) * 1000 + 77;
    try expectEqual(@as(?u64, 1000), try int_mult.chooseBase(i64, gpa, &multiples));
    var noise: [3000]u32 = undefined;
    for (&noise) |*num| num.* = random.int(u32);
    try expectEqual(@as(?u32, null), try int_mult.chooseBase(u32, gpa, &noise));
    try expectEqual(@as(?u64, null), try int_mult.chooseBase(i64, gpa, multiples[0..9]));
    // A handful of distinct multiples could be memorized by classic bins.
    var few: [3000]u16 = undefined;
    for (&few, 0..) |*num, i| num.* = @intCast(100 * (i % 3));
    try expectEqual(@as(?u16, null), try int_mult.chooseBase(u16, gpa, &few));
}

test "chooseBase frees everything on allocation failure" {
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var nums: [600]u32 = undefined;
            for (&nums, 0..) |*num, i| num.* = @intCast((i * 7919 % 1000) * 50);
            _ = try int_mult.chooseBase(u32, allocator, &nums);
        }
    }.run, .{});
}
