//! Tests of the public declarations of `sampling.zig`.

const std = @import("std");
const sampling = @import("sampling.zig");
const expectEqual = std.testing.expectEqual;
const gpa = std.testing.allocator;

test "calcSampleN" {
    try expectEqual(@as(?usize, null), sampling.calcSampleN(0));
    try expectEqual(@as(?usize, null), sampling.calcSampleN(9));
    try expectEqual(@as(?usize, 10), sampling.calcSampleN(10));
    try expectEqual(@as(?usize, 12), sampling.calcSampleN(100));
    try expectEqual(@as(?usize, 25010), sampling.calcSampleN(1000010));
}

test "Xoroshiro128PlusPlus matches the reference generator" {
    // rand_xoshiro's Xoroshiro128PlusPlus::seed_from_u64(0), first outputs.
    var rng: sampling.Xoroshiro128PlusPlus = .init(0);
    try expectEqual(@as(u64, 0xe220a8397b1dcdaf), rng.s0);
    try expectEqual(@as(u64, 0x6e789e6aa1b965f4), rng.s1);
    const first = rng.next();
    const second = rng.next();
    try std.testing.expect(first != second);
    var again: sampling.Xoroshiro128PlusPlus = .init(0);
    try expectEqual(first, again.next());
    var other: sampling.Xoroshiro128PlusPlus = .init(1);
    try std.testing.expect(other.next() != first);
}

fn dropZero(x: f32) ?f32 {
    return if (x == 0.0) null else x;
}

fn keepAll(x: u32) ?u32 {
    return x;
}

fn dropAll(x: u32) ?u32 {
    _ = x;
    return null;
}

test "chooseModeSample draws the sample the reference draws" {
    var nums: [150]f32 = undefined;
    for (&nums, 0..) |*num, i| num.* = -@as(f32, @floatFromInt(i));
    const sample = (try sampling.chooseModeSample(f32, f32, gpa, &nums, dropZero)).?;
    defer gpa.free(sample);
    std.mem.sort(f32, sample, {}, std.sort.asc(f32));
    try expectEqual(@as(usize, 13), sample.len);
    try std.testing.expectEqualSlices(f32, &.{ -135.0, -131.0, -114.0 }, sample[0..3]);
}

test "chooseModeSample samples without replacement and needs enough numbers" {
    var nums: [4000]u32 = undefined;
    for (&nums, 0..) |*num, i| num.* = @intCast(i);
    const sample = (try sampling.chooseModeSample(u32, u32, gpa, &nums, keepAll)).?;
    defer gpa.free(sample);
    try expectEqual(sampling.calcSampleN(nums.len).?, sample.len);
    var seen: [4000]bool = @splat(false);
    for (sample) |value| {
        try std.testing.expect(!seen[value]);
        seen[value] = true;
    }
    try expectEqual(@as(?[]u32, null), try sampling.chooseModeSample(u32, u32, gpa, nums[0..9], keepAll));
    try expectEqual(@as(?[]u32, null), try sampling.chooseModeSample(u32, u32, gpa, &nums, dropAll));
    try expectEqual(@as(?[]u32, null), try sampling.chooseModeSample(u32, u32, gpa, &.{}, keepAll));
}

test "chooseModeSample frees everything on allocation failure" {
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var nums: [500]u32 = undefined;
            for (&nums, 0..) |*num, i| num.* = @intCast(i);
            if (try sampling.chooseModeSample(u32, u32, allocator, &nums, keepAll)) |sample| allocator.free(sample);
            if (try sampling.chooseModeSample(u32, u32, allocator, &nums, dropAll)) |sample| allocator.free(sample);
        }
    }.run, .{});
}

test "chooseDeltaSample takes contiguous groups" {
    var latents: [100_000]u16 = undefined;
    for (&latents, 0..) |*latent, i| latent.* = @truncate(i);
    const sample = (try sampling.chooseDeltaSample(u16, gpa, &latents)).?;
    defer gpa.free(sample);
    // 2509 numbers wanted, rounded up to 13 groups of 200.
    try expectEqual(@as(usize, 2600), sample.len);
    for (0..13) |group| {
        const run = sample[group * 200 ..][0..200];
        for (run[1..], run[0 .. run.len - 1]) |value, previous| try expectEqual(previous +% 1, value);
    }
    try expectEqual(@as(?[]u16, null), try sampling.chooseDeltaSample(u16, gpa, latents[0..9]));
    const short = (try sampling.chooseDeltaSample(u16, gpa, latents[0..50])).?;
    defer gpa.free(short);
    try std.testing.expectEqualSlices(u16, latents[0..50], short);
}

test "estBitsSavedPerNum only credits infrequent primary latents" {
    // 600 distinct primaries and one that covers 40% of the sample.
    var primaries: [1000]u32 = undefined;
    for (&primaries, 0..) |*primary, i| primary.* = if (i < 400) 7 else @intCast(1000 + i);
    const saved = try sampling.estBitsSavedPerNum(u32, gpa, &primaries, .{ .constant = 5.0 });
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), saved, 1e-12);

    var per_item: [1000]f64 = @splat(0.0);
    per_item[999] = 100.0;
    per_item[0] = 1.0e9;
    const weighted = try sampling.estBitsSavedPerNum(u32, gpa, &primaries, .{ .per_item = &per_item });
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), weighted, 1e-12);
}

test "estBitsSavedPerNum of an empty sample is zero, not NaN" {
    try expectEqual(@as(f64, 0.0), try sampling.estBitsSavedPerNum(u64, gpa, &.{}, .{ .constant = 9.0 }));
    try expectEqual(@as(f64, 9.0), try sampling.estBitsSavedPerNum(u64, gpa, &.{5}, .{ .constant = 9.0 }));
}
