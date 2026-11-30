//! Tests of the public declarations of `sort_utils.zig`.

const std = @import("std");
const sort_utils = @import("sort_utils.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "choosePivot of short slices is the middle or the median of three" {
    try expectEqual(@as(u32, 5), sort_utils.choosePivot(u32, &.{5}));
    try expectEqual(@as(u32, 2), sort_utils.choosePivot(u32, &.{ 9, 2, 7 }));
    // From 8 elements on: the median of the elements at 1/4, 1/2 and 3/4.
    try expectEqual(@as(u32, 40), sort_utils.choosePivot(u32, &.{ 0, 0, 90, 0, 40, 0, 10, 0 }));
    try expectEqual(@as(f32, -1.5), sort_utils.choosePivot(f32, &.{ 3.0, -1.5, 8.0 }));
}

test "choosePivot of long slices lands near the median" {
    var prng: std.Random.DefaultPrng = .init(0x9170);
    const random = prng.random();
    var values: [1000]u64 = undefined;
    for (&values) |*value| value.* = random.int(u64);
    const pivot = sort_utils.choosePivot(u64, &values);
    var below: usize = 0;
    for (values) |value| below += @intFromBool(value < pivot);
    try expect(below > 100 and below < 900);
    var sorted: [100]u16 = undefined;
    for (&sorted, 0..) |*value, i| value.* = @intCast(i);
    try expectEqual(@as(u16, 50), sort_utils.choosePivot(u16, &sorted));
}

test "partition moves smaller elements to the front" {
    var values = [_]u32{ 5, 1, 9, 3, 7, 3, 8, 2 };
    const result = sort_utils.partition(u32, &values, 5);
    try expectEqual(@as(usize, 4), result.left_n);
    try expect(!result.was_bad_pivot);
    for (values[0..4]) |value| try expect(value < 5);
    for (values[4..]) |value| try expect(value >= 5);
    var sum: u32 = 0;
    for (values) |value| sum += value;
    try expectEqual(@as(u32, 38), sum);
}

test "partition reports lopsided splits and handles empty input" {
    var values: [64]u32 = @splat(7);
    values[0] = 1;
    try expect(sort_utils.partition(u32, &values, 7).was_bad_pivot);
    try expect(sort_utils.partition(u32, &values, 0).was_bad_pivot);
    var empty: [0]u32 = .{};
    const result = sort_utils.partition(u32, &empty, 3);
    try expectEqual(@as(usize, 0), result.left_n);
    try expect(!result.was_bad_pivot);
}

test "partition splits every length of every type and loses nothing" {
    // Long enough for the vector path where there is one, with its blocks
    // read from both sides, and for every length of the scalar remainder.
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x9a27);
    const random = prng.random();
    inline for (.{ u8, u16, u32, u64 }) |T| {
        for (0..700) |len| {
            const values = try gpa.alloc(T, len);
            defer gpa.free(values);
            // Few distinct values, all distinct, and skewed to one side.
            for (values) |*value| value.* = switch (len % 3) {
                0 => random.uintLessThan(T, 5),
                1 => random.int(T),
                else => @min(random.int(T), random.int(T), random.int(T)),
            };
            const sorted = try gpa.dupe(T, values);
            defer gpa.free(sorted);
            std.mem.sort(T, sorted, {}, std.sort.asc(T));
            const pivot: T = switch (len % 5) {
                0 => 0,
                1 => std.math.maxInt(T),
                else => if (len == 0) 3 else values[random.uintLessThan(usize, len)],
            };
            var expected_left_n: usize = 0;
            for (values) |value| expected_left_n += @intFromBool(value < pivot);

            const result = sort_utils.partition(T, values, pivot);
            try expectEqual(expected_left_n, result.left_n);
            for (values[0..result.left_n]) |value| try expect(value < pivot);
            for (values[result.left_n..]) |value| try expect(value >= pivot);
            std.mem.sort(T, values, {}, std.sort.asc(T));
            try std.testing.expectEqualSlices(T, sorted, values);
        }
    }
}

test "heapsort sorts every length" {
    var prng: std.Random.DefaultPrng = .init(0x4ea9);
    const random = prng.random();
    for (0..70) |len| {
        var values: [70]u16 = undefined;
        for (values[0..len]) |*value| value.* = random.int(u16) % 50;
        var expected = values;
        std.mem.sort(u16, expected[0..len], {}, std.sort.asc(u16));
        sort_utils.heapsort(u16, values[0..len]);
        try std.testing.expectEqualSlices(u16, expected[0..len], values[0..len]);
    }
}

test "breakPatterns permutes without losing elements" {
    var values: [100]u32 = undefined;
    for (&values, 0..) |*value, i| value.* = @intCast(i);
    sort_utils.breakPatterns(u32, &values);
    var seen: [100]bool = @splat(false);
    var moved: usize = 0;
    for (values, 0..) |value, i| {
        seen[value] = true;
        moved += @intFromBool(value != i);
    }
    for (seen) |was_seen| try expect(was_seen);
    try expect(moved > 0);
    var short = [_]u32{ 3, 1, 2 };
    sort_utils.breakPatterns(u32, &short);
    try std.testing.expectEqualSlices(u32, &.{ 3, 1, 2 }, &short);
}
