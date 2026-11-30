//! Tests of the public declarations of `train.zig`.

const std = @import("std");
const train = @import("train.zig");
const gpa = std.testing.allocator;

test "trainInfos of no latents yields no bins" {
    var empty: [0]u32 = .{};
    var trained = try train.trainInfos(u32, gpa, &empty, 8, .cost_balanced);
    defer trained.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), trained.infos.len);
    try std.testing.expectEqual(@as(u32, 0), trained.ans_size_log);
}

test "trainInfos of a constant yields one bin of weight 1" {
    var latents: [500]u64 = @splat(42);
    var trained = try train.trainInfos(u64, gpa, &latents, 8, .cost_balanced);
    defer trained.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), trained.infos.len);
    try std.testing.expectEqual(@as(u32, 0), trained.ans_size_log);
    try std.testing.expectEqual(@as(u32, 1), trained.infos[0].weight);
    try std.testing.expectEqual(@as(u32, 0), trained.infos[0].offset_bits);
    try std.testing.expectEqualSlices(u32, &.{500}, trained.counts);
}

test "trainInfos weights fill the table and counts cover every latent" {
    var prng: std.Random.DefaultPrng = .init(0x7a1);
    const random = prng.random();
    inline for (.{ u8, u16, u32, u64 }) |L| {
        for ([_]u32{ 0, 3, 8, 12 }, 0..) |bins_log, case| {
            var latents: [5000]L = undefined;
            // A mix of a few hot values and a wide tail.
            for (&latents) |*latent| latent.* = if (random.boolean()) random.uintLessThan(L, 5) else random.int(L);
            const original = latents;
            var trained = try train.trainInfos(L, gpa, &latents, bins_log, if (case % 2 == 0) .cost_balanced else .equal_count);
            defer trained.deinit(gpa);
            var weight_sum: u64 = 0;
            var count_sum: u64 = 0;
            for (trained.infos, trained.counts) |info, count| {
                try std.testing.expect(info.weight >= 1);
                weight_sum += info.weight;
                count_sum += count;
            }
            try std.testing.expectEqual(@as(u64, 1) << @intCast(trained.ans_size_log), weight_sum);
            try std.testing.expectEqual(@as(u64, 5000), count_sum);
            try std.testing.expect(trained.ans_size_log <= 12);
            // Every latent lies in some bin, within its offset bits.
            for (original) |latent| {
                var found = false;
                for (trained.infos) |info| {
                    if (latent < info.lower or latent > info.upper) continue;
                    found = true;
                    const span = info.upper - info.lower;
                    try std.testing.expect(info.offset_bits == @bitSizeOf(L) or span >> @intCast(info.offset_bits) == 0);
                }
                try std.testing.expect(found);
            }
        }
    }
}

test "trainInfos frees everything on allocation failure" {
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var latents: [300]u16 = undefined;
            for (&latents, 0..) |*latent, i| latent.* = @intCast(i * 7919 % 1000);
            var trained = try train.trainInfos(u16, allocator, &latents, 5, .cost_balanced);
            trained.deinit(allocator);
        }
    }.run, .{});
}

/// The bits the trained bins take per latent: entropy of the bin plus the
/// offset within it.
fn bitsPerLatent(comptime L: type, trained: *const train.Trained(L), n: usize) f64 {
    var total: f64 = 0.0;
    for (trained.infos, trained.counts) |info, count| {
        const share = @as(f64, @floatFromInt(count)) / @as(f64, @floatFromInt(n));
        total += share * (@as(f64, @floatFromInt(info.offset_bits)) - @log2(share));
    }
    return total;
}

test "trainInfos with cost-balanced bins beats equal counts on repeated values with a wide tail" {
    // Nine latents in ten repeat one of three values; the plain histogram
    // then has few bins left over for the tail.
    var prng: std.Random.DefaultPrng = .init(0xb145);
    const random = prng.random();
    const latents = try gpa.alloc(u32, 40_000);
    defer gpa.free(latents);
    for (latents) |*latent| {
        latent.* = if (random.uintLessThan(u32, 10) != 0)
            1000 * random.uintLessThan(u32, 3)
        else
            @as(u32, 1) << random.uintLessThan(u5, 30) | random.int(u16);
    }
    const copy = try gpa.dupe(u32, latents);
    defer gpa.free(copy);
    var plain = try train.trainInfos(u32, gpa, latents, 5, .equal_count);
    defer plain.deinit(gpa);
    var balanced = try train.trainInfos(u32, gpa, copy, 5, .cost_balanced);
    defer balanced.deinit(gpa);
    try std.testing.expect(balanced.infos.len <= 32);
    try std.testing.expect(bitsPerLatent(u32, &balanced, latents.len) < bitsPerLatent(u32, &plain, latents.len) - 0.05);
}

test "trainInfos with cost-balanced bins leaves evenly spread latents to the plain histogram" {
    var prng: std.Random.DefaultPrng = .init(0xb146);
    const random = prng.random();
    const latents = try gpa.alloc(u64, 20_000);
    defer gpa.free(latents);
    for (latents) |*latent| latent.* = random.int(u64);
    const copy = try gpa.dupe(u64, latents);
    defer gpa.free(copy);
    var plain = try train.trainInfos(u64, gpa, latents, 6, .equal_count);
    defer plain.deinit(gpa);
    var balanced = try train.trainInfos(u64, gpa, copy, 6, .cost_balanced);
    defer balanced.deinit(gpa);
    try std.testing.expectEqual(plain.infos.len, balanced.infos.len);
    for (plain.infos, balanced.infos) |a, b| try std.testing.expectEqual(a, b);
}
