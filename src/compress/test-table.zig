//! Tests of the public declarations of `table.zig`.

const std = @import("std");
const table = @import("table.zig");
const BinCompressionInfo = @import("bin_optimization.zig").BinCompressionInfo;
const expectEqual = std.testing.expectEqual;
const gpa = std.testing.allocator;

fn infosFromLowers(comptime L: type, comptime lowers: []const L) [lowers.len]BinCompressionInfo(L) {
    var infos: [lowers.len]BinCompressionInfo(L) = undefined;
    for (&infos, lowers, 0..) |*info, lower, i| {
        info.* = .{ .weight = 1, .lower = lower, .upper = lower, .offset_bits = 0, .symbol = @intCast(i) };
    }
    return infos;
}

test "CompressionTable.binarySearch finds the bin of every latent" {
    const infos = infosFromLowers(u32, &.{ 10, 20, 30, 40, 50 });
    var t = try table.CompressionTable(u32).init(gpa, &infos);
    defer t.deinit(gpa);
    try expectEqual(@as(u32, 3), t.search_size_log);
    try std.testing.expect(!t.isTrivial());
    var idxs: [256]u32 = undefined;
    const latents = [_]u32{ 10, 19, 20, 29, 35, 49, 50, 999, std.math.maxInt(u32) };
    t.binarySearch(&latents, &idxs);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 1, 1, 2, 3, 4, 4, 4 }, idxs[0..latents.len]);
}

test "CompressionTable with zero or one bin is trivial" {
    var empty = try table.CompressionTable(u16).init(gpa, &.{});
    defer empty.deinit(gpa);
    try std.testing.expect(empty.isTrivial());
    const infos = infosFromLowers(u16, &.{7});
    var single = try table.CompressionTable(u16).init(gpa, &infos);
    defer single.deinit(gpa);
    try std.testing.expect(single.isTrivial());
    var idxs: [256]u32 = @splat(9);
    single.binarySearch(&.{ 7, 8, 65535 }, &idxs);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 0 }, idxs[0..3]);
    single.binarySearch(&.{}, &idxs);
}

test "CompressionTable.binarySearch agrees with a linear scan on full batches" {
    var prng: std.Random.DefaultPrng = .init(0x7ab1e);
    const random = prng.random();
    inline for (.{ u8, u64 }) |L| {
        for ([_]usize{ 2, 3, 4, 17, 64, 200 }) |n_bins| {
            var infos: [200]BinCompressionInfo(L) = undefined;
            var lower: L = 0;
            for (infos[0..n_bins], 0..) |*info, i| {
                info.* = .{ .weight = 1, .lower = lower, .upper = lower, .offset_bits = 0, .symbol = @intCast(i) };
                lower += 1;
            }
            var t = try table.CompressionTable(L).init(gpa, infos[0..n_bins]);
            defer t.deinit(gpa);
            var latents: [256]L = undefined;
            for (&latents) |*latent| latent.* = random.int(L);
            var idxs: [256]u32 = undefined;
            t.binarySearch(&latents, &idxs);
            for (latents, idxs) |latent, idx| {
                const expected: u32 = @intCast(@min(@as(u64, latent), n_bins - 1));
                try expectEqual(expected, idx);
            }
        }
    }
}

test "CompressionTable.init frees nothing on allocation failure" {
    const infos = infosFromLowers(u32, &.{ 1, 2, 3 });
    var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, table.CompressionTable(u32).init(failing.allocator(), &infos));
}
