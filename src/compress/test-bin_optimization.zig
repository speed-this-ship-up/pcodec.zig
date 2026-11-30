//! Tests of the public declarations of `bin_optimization.zig`.

const std = @import("std");
const bin_optimization = @import("bin_optimization.zig");
const HistogramBin = @import("histogram.zig").HistogramBin;
const gpa = std.testing.allocator;

const Info = bin_optimization.BinCompressionInfo(u32);

fn bin(count: usize, lower: u32, upper: u32) HistogramBin(u32) {
    return .{ .count = count, .lower = lower, .upper = upper };
}

fn expectOptimized(bins: []const HistogramBin(u32), ans_size_log: u32, expected: []const Info) !void {
    const infos = try bin_optimization.optimizeBins(u32, gpa, bins, ans_size_log);
    defer gpa.free(infos);
    try std.testing.expectEqualSlices(Info, expected, infos);
}

test "optimizeBins merges bins of equal density" {
    try expectOptimized(&.{
        bin(100, 1, 16), // far from the others: stays alone
        bin(100, 33, 48), // same density as the next: merged
        bin(100, 49, 64),
        bin(100, 65, 74), // same density as the next, but not as the previous
        bin(50, 75, 79),
    }, 10, &.{
        .{ .weight = 100, .lower = 1, .upper = 16, .offset_bits = 4, .symbol = 0 },
        .{ .weight = 200, .lower = 33, .upper = 64, .offset_bits = 5, .symbol = 1 },
        .{ .weight = 150, .lower = 65, .upper = 79, .offset_bits = 4, .symbol = 2 },
    });
}

test "optimizeBins keeps a dense bin apart from a wide neighbour" {
    // The first bin's 8 offset bits would cover the second, but the second
    // is so much denser that merging does not pay.
    try expectOptimized(&.{ bin(1000, 0, 150), bin(1000, 200, 200) }, 10, &.{
        .{ .weight = 1000, .lower = 0, .upper = 150, .offset_bits = 8, .symbol = 0 },
        .{ .weight = 1000, .lower = 200, .upper = 200, .offset_bits = 0, .symbol = 1 },
    });
}

test "optimizeBins of a single bin and of uniform data yields one bin" {
    try expectOptimized(&.{bin(7, 5, 5)}, 0, &.{.{ .weight = 7, .lower = 5, .upper = 5, .offset_bits = 0, .symbol = 0 }});
    // Sixteen equally dense adjacent bins are one uniform range.
    var bins: [16]HistogramBin(u32) = undefined;
    for (&bins, 0..) |*b, i| b.* = bin(100, @intCast(i * 64), @intCast(i * 64 + 63));
    try expectOptimized(&bins, 6, &.{.{ .weight = 1600, .lower = 0, .upper = 1023, .offset_bits = 10, .symbol = 0 }});
}

test "optimizeBins keeps single-value bins when they are cheap enough" {
    try expectOptimized(&.{ bin(500, 10, 10), bin(300, 1000, 1000), bin(200, 70000, 70000) }, 4, &.{
        .{ .weight = 500, .lower = 10, .upper = 10, .offset_bits = 0, .symbol = 0 },
        .{ .weight = 300, .lower = 1000, .upper = 1000, .offset_bits = 0, .symbol = 1 },
        .{ .weight = 200, .lower = 70000, .upper = 70000, .offset_bits = 0, .symbol = 2 },
    });
}

test "optimizeBins output covers the input in order for every latent type" {
    var prng: std.Random.DefaultPrng = .init(0xb1a5);
    const random = prng.random();
    inline for (.{ u8, u16, u64 }) |L| {
        var bins: [40]HistogramBin(L) = undefined;
        var lower: L = 0;
        var total: usize = 0;
        for (&bins) |*b| {
            const width = random.uintLessThan(L, 3);
            b.* = .{ .count = random.intRangeAtMost(usize, 1, 500), .lower = lower, .upper = lower + width };
            lower += width + 1 + random.uintLessThan(L, 2);
            total += b.count;
        }
        const infos = try bin_optimization.optimizeBins(L, gpa, &bins, 8);
        defer gpa.free(infos);
        var covered: usize = 0;
        for (infos, 0..) |info, i| {
            try std.testing.expectEqual(@as(u32, @intCast(i)), info.symbol);
            try std.testing.expect(info.lower <= info.upper);
            if (i > 0) try std.testing.expect(infos[i - 1].upper < info.lower);
            covered += info.weight;
        }
        try std.testing.expectEqual(total, covered);
        try std.testing.expectEqual(bins[0].lower, infos[0].lower);
        try std.testing.expectEqual(bins[39].upper, infos[infos.len - 1].upper);
    }
}

test "optimizeBins frees everything on allocation failure" {
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const bins = [_]HistogramBin(u32){ bin(100, 1, 16), bin(100, 33, 48), bin(100, 49, 64) };
            allocator.free(try bin_optimization.optimizeBins(u32, allocator, &bins, 10));
        }
    }.run, .{});
}
