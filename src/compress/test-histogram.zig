//! Tests of the public declarations of `histogram.zig`.

const std = @import("std");
const histogram_mod = @import("histogram.zig");
const histogram = histogram_mod.histogram;
const expectEqual = std.testing.expectEqual;
const gpa = std.testing.allocator;

const Bin = histogram_mod.HistogramBin(u32);

fn bin(count: usize, lower: u32, upper: u32) Bin {
    return .{ .count = count, .lower = lower, .upper = upper };
}

fn expectHistogram(latents: []u32, n_bins_log: u32, expected: []const Bin) !void {
    const bins = try histogram(u32, gpa, latents, n_bins_log);
    defer gpa.free(bins);
    try std.testing.expectEqualSlices(Bin, expected, bins);
}

test "histogram of empty and single-element input" {
    var empty: [0]u32 = .{};
    try expectHistogram(&empty, 2, &.{});
    var single = [_]u32{8};
    try expectHistogram(&single, 0, &.{bin(1, 8, 8)});
    try expectHistogram(&single, 12, &.{bin(1, 8, 8)});
}

test "histogram splits shuffled ranges into equal bins" {
    for (0..16) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var latents: [100]u32 = undefined;
        for (&latents, 0..) |*latent, i| latent.* = @intCast(i);
        random.shuffle(u32, &latents);
        try expectHistogram(&latents, 2, &.{ bin(25, 0, 24), bin(25, 25, 49), bin(25, 50, 74), bin(25, 75, 99) });
    }
}

test "histogram keeps runs of equal latents in one bin" {
    for (0..16) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var latents: [100]u32 = @splat(0);
        latents[0] = 1;
        random.shuffle(u32, &latents);
        try expectHistogram(&latents, 2, &.{ bin(99, 0, 0), bin(1, 1, 1) });

        latents = @splat(1);
        latents[0] = 0;
        random.shuffle(u32, &latents);
        try expectHistogram(&latents, 2, &.{ bin(1, 0, 0), bin(99, 1, 1) });

        latents = @splat(5);
        latents[0] = 3;
        latents[1] = 7;
        latents[2] = 7;
        random.shuffle(u32, &latents);
        try expectHistogram(&latents, 2, &.{ bin(1, 3, 3), bin(97, 5, 5), bin(2, 7, 7) });
        try expectHistogram(&latents, 1, &.{ bin(98, 3, 5), bin(2, 7, 7) });

        latents = @splat(5);
        latents[0] = 3;
        latents[1] = 3;
        latents[2] = 7;
        random.shuffle(u32, &latents);
        try expectHistogram(&latents, 1, &.{ bin(2, 3, 3), bin(98, 5, 7) });
    }
}

/// Checks the invariants every histogram must satisfy against a full sort.
fn expectValidHistogram(comptime L: type, original: []const L, n_bins_log: u32) !void {
    const latents = try gpa.dupe(L, original);
    defer gpa.free(latents);
    const bins = try histogram(L, gpa, latents, n_bins_log);
    defer gpa.free(bins);
    const sorted = try gpa.dupe(L, original);
    defer gpa.free(sorted);
    std.mem.sort(L, sorted, {}, std.sort.asc(L));

    try std.testing.expect(bins.len <= @as(usize, 1) << @intCast(n_bins_log));
    var start: usize = 0;
    for (bins, 0..) |b, i| {
        try std.testing.expect(b.count > 0);
        try expectEqual(sorted[start], b.lower);
        try expectEqual(sorted[start + b.count - 1], b.upper);
        if (i > 0) try std.testing.expect(bins[i - 1].upper < b.lower);
        start += b.count;
    }
    try expectEqual(original.len, start);
}

test "histogram is exact for every latent type and adversarial patterns" {
    var prng: std.Random.DefaultPrng = .init(0x4157);
    const random = prng.random();
    inline for (.{ u8, u16, u32, u64 }) |L| {
        var latents: [3000]L = undefined;
        for ([_]u32{ 0, 1, 4, 8, 12 }) |n_bins_log| {
            for (&latents) |*latent| latent.* = random.int(L);
            try expectValidHistogram(L, &latents, n_bins_log);
            // Sorted, reversed and organ-pipe inputs defeat naive pivots.
            for (&latents, 0..) |*latent, i| latent.* = @truncate(i * 3);
            try expectValidHistogram(L, &latents, n_bins_log);
            std.mem.reverse(L, &latents);
            try expectValidHistogram(L, &latents, n_bins_log);
            for (&latents, 0..) |*latent, i| latent.* = @truncate(@min(i, latents.len - i));
            try expectValidHistogram(L, &latents, n_bins_log);
            for (&latents) |*latent| latent.* = std.math.maxInt(L) - @as(L, random.int(u2));
            try expectValidHistogram(L, &latents, n_bins_log);
            try expectValidHistogram(L, latents[0..7], n_bins_log);
        }
    }
}

test "histogram frees its bins on allocation failure" {
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var latents: [200]u16 = undefined;
            for (&latents, 0..) |*latent, i| latent.* = @intCast(i * 7919 % 500);
            allocator.free(try histogram(u16, allocator, &latents, 4));
        }
    }.run, .{});
}

test "mergeByCost keeps bins that already fit" {
    var bins = [_]Bin{ bin(5, 0, 9), bin(5, 10, 19), bin(5, 20, 29) };
    try expectEqual(@as(usize, 3), histogram_mod.mergeByCost(u32, &bins, 3));
    try expectEqual(@as(usize, 3), histogram_mod.mergeByCost(u32, &bins, 8));
    try std.testing.expectEqualSlices(Bin, &.{ bin(5, 0, 9), bin(5, 10, 19), bin(5, 20, 29) }, &bins);
}

test "mergeByCost merges bins of equal cost evenly" {
    var bins: [8]Bin = undefined;
    for (&bins, 0..) |*slot, i| slot.* = bin(10, @intCast(100 * i), @intCast(100 * i + 15));
    try expectEqual(@as(usize, 4), histogram_mod.mergeByCost(u32, &bins, 4));
    try std.testing.expectEqualSlices(Bin, &.{ bin(20, 0, 115), bin(20, 200, 315), bin(20, 400, 515), bin(20, 600, 715) }, bins[0..4]);
    // One group takes everything.
    try expectEqual(@as(usize, 1), histogram_mod.mergeByCost(u32, bins[0..4], 1));
    try expectEqual(bin(80, 0, 715), bins[0]);
}

test "mergeByCost keeps wide bins apart and merges narrow ones" {
    // Four single values, then four bins that need 20 bits per offset.
    var bins: [8]Bin = undefined;
    for (bins[0..4], 0..) |*slot, i| slot.* = bin(10, @intCast(i), @intCast(i));
    for (bins[4..], 0..) |*slot, i| slot.* = bin(10, @intCast((i + 1) << 20), @intCast(((i + 2) << 20) - 1));
    const merged_n = histogram_mod.mergeByCost(u32, &bins, 4);
    try expectEqual(@as(usize, 4), merged_n);
    // The narrow bins cost a twentieth of the wide ones: they share a group
    // with the first wide bin, and every other wide bin has its own.
    try expectEqual(bin(50, 0, (2 << 20) - 1), bins[0]);
    try expectEqual(bin(10, 2 << 20, (3 << 20) - 1), bins[1]);
    try expectEqual(bin(10, 4 << 20, (5 << 20) - 1), bins[3]);
}

test "mergeByCost loses no latents and keeps ranges ascending" {
    var prng: std.Random.DefaultPrng = .init(0x3e6);
    const random = prng.random();
    for (0..200) |_| {
        var bins: [64]Bin = undefined;
        const n = 1 + random.uintLessThan(usize, bins.len);
        var lower: u32 = 0;
        var total: usize = 0;
        for (bins[0..n]) |*slot| {
            const width = if (random.boolean()) 0 else random.uintLessThan(u32, 1 << 16);
            slot.* = bin(1 + random.uintLessThan(usize, 1000), lower, lower + width);
            lower += width + 1 + random.uintLessThan(u32, 50);
            total += slot.count;
        }
        const first_lower = bins[0].lower;
        const last_upper = bins[n - 1].upper;
        const max_bins = 1 + random.uintLessThan(usize, 20);
        const merged_n = histogram_mod.mergeByCost(u32, bins[0..n], max_bins);
        try std.testing.expect(merged_n >= 1 and merged_n <= @min(n, max_bins));
        var merged_total: usize = 0;
        for (bins[0..merged_n], 0..) |merged, i| {
            merged_total += merged.count;
            try std.testing.expect(merged.lower <= merged.upper);
            if (i > 0) try std.testing.expect(bins[i - 1].upper < merged.lower);
        }
        try expectEqual(total, merged_total);
        try expectEqual(first_lower, bins[0].lower);
        try expectEqual(last_upper, bins[merged_n - 1].upper);
    }
}

test "Method.of counts narrow ranges and partitions wide ones, to the same bins" {
    var latents: [64]u64 = undefined;
    for (&latents, 0..) |*latent, i| latent.* = 7_000_000 + i * 7 % 10;
    const Method = histogram_mod.Method(u64);
    try std.testing.expect(Method.of(&latents) == .counting);
    const counted = try histogram_mod.histogramBy(u64, gpa, &latents, 2, Method.of(&latents));
    defer gpa.free(counted);
    const partitioned = try histogram_mod.histogramBy(u64, gpa, &latents, 2, .{ .quicksort = null });
    defer gpa.free(partitioned);
    try std.testing.expectEqualSlices(histogram_mod.HistogramBin(u64), partitioned, counted);

    latents[3] = 1 << 50;
    try std.testing.expect(Method.of(&latents) == .quicksort);
}
