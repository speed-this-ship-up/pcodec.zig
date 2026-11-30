//! Tests of the public declarations of `float_mult.zig`.

const std = @import("std");
const float_mult = @import("float_mult.zig");
const number = @import("../number.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const gpa = std.testing.allocator;

fn plusEpsilons(a: f32, epsilons: i32) f32 {
    return number.fromLatentOrdered(f32, number.toLatentOrdered(f32, a) +% @as(u32, @bitCast(epsilons)));
}

test "float_mult.Config constructors are consistent" {
    const from_base = float_mult.Config(f64).fromBase(0.25);
    try expectEqual(@as(f64, 4.0), from_base.inv_base);
    const from_inv = float_mult.Config(f32).fromInvBase(8.0);
    try expectEqual(@as(f32, 0.125), from_inv.base);
}

test "a requested base too small to invert makes no NaN of a zero" {
    inline for (.{ f16, f32, f64 }) |F| {
        const L = number.Latent(F);
        const helpers = number.Float(F);
        // Subnormal: its reciprocal overflows.
        inline for (.{ std.math.floatTrueMin(F), -std.math.floatTrueMin(F) * 3.0 }) |base| {
            try expect(std.math.isInf(1.0 / @as(F, base)));
            const config = float_mult.Config(F).fromRequestedBase(base);
            try expect(std.math.isFinite(config.inv_base));
            const nums = [_]F{ 0.0, -0.0, 1.0, -2.5, std.math.floatTrueMin(F), std.math.floatMax(F), std.math.inf(F), std.math.nan(F) };
            var primary: [nums.len]L = undefined;
            var secondary: [nums.len]L = undefined;
            float_mult.split(F, &nums, config, &primary, &secondary);
            // A zero is the multiple zero of either sign, not a NaN whose
            // sign would be the processor's choice.
            const zero = helpers.intFloatToLatent(0.0);
            const negative_zero = helpers.intFloatToLatent(-0.0);
            try expect(primary[0] == zero or primary[0] == negative_zero);
            try expect(primary[1] == zero or primary[1] == negative_zero);
            var joined: [nums.len]F = undefined;
            float_mult.join(F, config.base, &primary, &secondary, &joined);
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&nums), std.mem.sliceAsBytes(&joined));
        }
        // An ordinary base is taken as it is.
        try expectEqual(float_mult.Config(F).fromBase(0.25), float_mult.Config(F).fromRequestedBase(0.25));
    }
}

test "float_mult split and join round-trip bit for bit" {
    var prng: std.Random.DefaultPrng = .init(0xf10a7);
    const random = prng.random();
    inline for (.{ f16, f32, f64 }) |F| {
        const L = number.Latent(F);
        var nums: [400]F = undefined;
        for (&nums, 0..) |*num, i| {
            num.* = switch (i % 4) {
                0 => @bitCast(random.int(L)), // anything, including NaN payloads
                1 => @as(F, @floatFromInt(random.intRangeAtMost(i32, -500, 500))) * 0.01,
                2 => 0.0,
                else => -std.math.inf(F),
            };
        }
        inline for (.{ 0.01, 7.0, 1.0e-3 }) |base| {
            const config = float_mult.Config(F).fromBase(base);
            var primary: [400]L = undefined;
            var secondary: [400]L = undefined;
            var joined: [400]F = undefined;
            float_mult.split(F, &nums, config, &primary, &secondary);
            float_mult.join(F, config.base, &primary, &secondary, &joined);
            for (nums, joined) |expected, actual| try expectEqual(@as(L, @bitCast(expected)), @as(L, @bitCast(actual)));
        }
    }
}

test "float_mult.split leaves exact multiples with a centered zero adjustment" {
    const nums = [_]f64{ 0.5, 1.5, -2.0, 0.0 };
    var primary: [4]u64 = undefined;
    var secondary: [4]u64 = undefined;
    float_mult.split(f64, &nums, .fromBase(0.5), &primary, &secondary);
    for (secondary) |adj| try expectEqual(number.mid(u64), adj);
    try expectEqual(number.Float(f64).intFloatToLatent(3.0), primary[1]);
}

test "float_mult.filterSample keeps normal magnitudes only" {
    const filter = float_mult.filterSample(f32);
    try expectEqual(@as(?f32, 2.5), filter(-2.5));
    try expectEqual(@as(?f32, null), filter(0.0));
    try expectEqual(@as(?f32, null), filter(std.math.nan(f32)));
    try expectEqual(@as(?f32, null), filter(std.math.inf(f32)));
    try expectEqual(@as(?f32, null), filter(std.math.floatTrueMin(f32)));
    try expectEqual(@as(?f32, null), filter(std.math.floatMax(f32)));
    try expectEqual(@as(?f32, std.math.floatMax(f32) * 0.5), filter(std.math.floatMax(f32) * 0.5));
}

test "computeBid finds sevenths and noisy decimals" {
    var sevenths: [50]f32 = undefined;
    for (&sevenths, 0..) |*x, i| x.* = (@as(f32, @floatFromInt(i % 50)) - 20.0) * (1.0 / 7.0);
    const seventh_bid = (try float_mult.computeBid(f32, gpa, &sevenths)).?;
    try expectEqual(@as(f32, 1.0 / 7.0), seventh_bid.config.base);

    var decimals: [1000]f32 = undefined;
    for (&decimals, 0..) |*x, i| {
        const k: i32 = @intCast(i);
        x.* = plusEpsilons(0.1 * @as(f32, @floatFromInt(k - 100)), -7 + @rem(k, 15));
    }
    const decimal_bid = (try float_mult.computeBid(f32, gpa, &decimals)).?;
    try expectEqual(@as(f32, 1.0 / 10.0), decimal_bid.config.base);
    try expect(decimal_bid.bits_saved_per_num >= 0.5);
}

test "computeBid declines constants, junk and extremes" {
    const ones: [1000]f32 = @splat(1.0);
    try expectEqual(@as(?float_mult.Bid(f32), null), try float_mult.computeBid(f32, gpa, &ones));
    var junk: [1000]f32 = undefined;
    for (&junk, 0..) |*x, i| x.* = @sin(@as(f32, @floatFromInt(i)));
    try expectEqual(@as(?float_mult.Bid(f32), null), try float_mult.computeBid(f32, gpa, &junk));
    // Only has to terminate.
    var big: [20]f32 = undefined;
    for (&big, 0..) |*x, i| x.* = if (i < 10) std.math.floatMax(f32) else std.math.floatMax(f32) * 0.6;
    _ = try float_mult.computeBid(f32, gpa, &big);
    try expectEqual(@as(?float_mult.Bid(f64), null), try float_mult.computeBid(f64, gpa, &.{}));
}

test "computeBid frees everything on allocation failure" {
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var decimals: [300]f64 = undefined;
            for (&decimals, 0..) |*x, i| x.* = @as(f64, @floatFromInt(i * 37 % 1000)) * 0.01;
            _ = try float_mult.computeBid(f64, allocator, &decimals);
        }
    }.run, .{});
}

test "float_mult.join gives the same bits for every length and alignment" {
    // The vector body and the scalar tail must agree, whatever the split.
    var prng: std.Random.DefaultPrng = .init(0x7a11);
    const random = prng.random();
    inline for (.{ f16, f32, f64 }) |F| {
        const L = number.Latent(F);
        var primary: [70]L = undefined;
        var secondary: [70]L = undefined;
        for (&primary, &secondary) |*p, *s| {
            p.* = if (random.boolean()) random.int(L) else number.mid(L) +% random.uintLessThan(L, 100);
            s.* = if (random.boolean()) random.int(L) else number.mid(L) +% random.uintLessThan(L, 9);
        }
        var one_by_one: [70]F = undefined;
        for (&one_by_one, 0..) |*num, i| float_mult.join(F, 0.37, primary[i..][0..1], secondary[i..][0..1], num[0..1]);
        for (0..70) |len| {
            var batch: [70]F = undefined;
            float_mult.join(F, 0.37, primary[0..len], secondary[0..len], batch[0..len]);
            for (one_by_one[0..len], batch[0..len]) |expected, actual| try expectEqual(@as(L, @bitCast(expected)), @as(L, @bitCast(actual)));
        }
    }
}
