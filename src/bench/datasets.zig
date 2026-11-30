//! Deterministic synthetic datasets for benchmarks and differential tests.
//! Each one models a shape of data that occurs in practice and exercises a
//! different part of the codec.

const std = @import("std");
const pcodec = @import("pcodec");
const NumberType = pcodec.NumberType;
const Random = std.Random;

pub const Dataset = struct {
    name: []const u8,
    number_type: NumberType,
    /// What the dataset models.
    about: []const u8,
};

pub const all = [_]Dataset{
    .{ .name = "i64_uniform", .number_type = .i64, .about = "uniform over the whole range: incompressible" },
    .{ .name = "i64_constant", .number_type = .i64, .about = "one repeated value" },
    .{ .name = "i64_sparse", .number_type = .i64, .about = "zero except one value in a hundred" },
    .{ .name = "i64_geometric", .number_type = .i64, .about = "small heavy-tailed counts" },
    .{ .name = "i64_normal", .number_type = .i64, .about = "bell curve around a large number" },
    .{ .name = "i64_timestamps", .number_type = .i64, .about = "increasing microsecond timestamps with jitter" },
    .{ .name = "i64_cents", .number_type = .i64, .about = "amounts that are mostly multiples of 100" },
    .{ .name = "i32_walk", .number_type = .i32, .about = "random walk" },
    .{ .name = "u32_pattern", .number_type = .u32, .about = "a long repeating pattern of arbitrary values" },
    .{ .name = "u64_ids", .number_type = .u64, .about = "a few thousand wide identifiers, skewed" },
    .{ .name = "u16_image", .number_type = .u16, .about = "640 pixel wide smooth image with noise" },
    .{ .name = "u8_image", .number_type = .u8, .about = "640 pixel wide 3-channel image" },
    .{ .name = "i16_audio", .number_type = .i16, .about = "two interleaved channels of tones" },
    .{ .name = "f64_normal", .number_type = .f64, .about = "standard normal samples" },
    .{ .name = "f64_decimal", .number_type = .f64, .about = "prices with two decimals" },
    .{ .name = "f64_from_f32", .number_type = .f64, .about = "single precision values stored as doubles" },
    .{ .name = "f64_integers", .number_type = .f64, .about = "integers stored as doubles" },
    .{ .name = "f32_cosine", .number_type = .f32, .about = "a slow smooth signal" },
    .{ .name = "f32_decimal", .number_type = .f32, .about = "measurements with one decimal" },
    .{ .name = "f16_uniform", .number_type = .f16, .about = "half precision values in [0, 1)" },
};

pub fn find(name: []const u8) ?Dataset {
    for (all) |dataset| {
        if (std.mem.eql(u8, dataset.name, name)) return dataset;
    }
    return null;
}

/// A standard normal sample (Box–Muller).
fn normal(random: Random) f64 {
    const radius = 1.0 - random.float(f64);
    const angle = random.float(f64);
    return @sqrt(-2.0 * @log(radius)) * @cos(2.0 * std.math.pi * angle);
}

/// Fills `nums` with the named dataset. `T` must be the dataset's type.
pub fn fill(comptime T: type, name: []const u8, nums: []T) void {
    var prng: Random.DefaultPrng = .init(std.hash.Wyhash.hash(0, name));
    const random = prng.random();
    switch (T) {
        i64 => fillI64(name, random, nums),
        i32 => {
            var value: i32 = 0;
            for (nums) |*num| {
                value +%= random.intRangeAtMost(i32, -50, 50);
                num.* = value;
            }
        },
        u32 => {
            var pattern: [1000]u32 = undefined;
            for (&pattern) |*value| value.* = random.int(u32);
            for (nums, 0..) |*num, i| num.* = pattern[i % pattern.len];
        },
        u64 => {
            var ids: [4096]u64 = undefined;
            for (&ids) |*id| id.* = random.int(u64);
            for (nums) |*num| num.* = ids[@min(random.uintLessThan(usize, ids.len), random.uintLessThan(usize, ids.len))];
        },
        u16 => for (nums, 0..) |*num, i| {
            const x = i % 640;
            const y = i / 640;
            num.* = @truncate(20000 + 13 * x + 7 * y + random.uintLessThan(usize, 9));
        },
        u8 => for (nums, 0..) |*num, i| {
            const pixel = i / 3;
            const x = pixel % 640;
            const y = pixel / 640;
            num.* = @truncate((x + 2 * y) / 8 + 40 * (i % 3) + random.uintLessThan(usize, 3));
        },
        i16 => for (nums, 0..) |*num, i| {
            const t: f64 = @floatFromInt(i / 2);
            const tone = if (i % 2 == 0) @sin(t * 0.031) * 9000.0 else @sin(t * 0.047 + 1.0) * 7000.0;
            num.* = @intFromFloat(tone + @sin(t * 0.4) * 500.0 + normal(random) * 20.0);
        },
        f64 => fillF64(name, random, nums),
        f32 => if (std.mem.eql(u8, name, "f32_cosine")) {
            for (nums, 0..) |*num, i| num.* = @floatCast(@cos(@as(f64, @floatFromInt(i)) * 0.0001) * 1000.0);
        } else {
            for (nums) |*num| num.* = @as(f32, @floatFromInt(random.intRangeAtMost(i32, -4000, 4000))) / 10.0;
        },
        f16 => for (nums) |*num| {
            num.* = @floatCast(random.float(f32));
        },
        else => @compileError("no dataset of type " ++ @typeName(T)),
    }
}

fn fillI64(name: []const u8, random: Random, nums: []i64) void {
    const Kind = enum { uniform, constant, sparse, geometric, normal, timestamps, cents };
    const kind = std.meta.stringToEnum(Kind, name["i64_".len..]).?;
    var timestamp: i64 = 1_700_000_000_000_000;
    for (nums) |*num| {
        num.* = switch (kind) {
            .uniform => random.int(i64),
            .constant => 77_777,
            .sparse => if (random.uintLessThan(u32, 100) == 0) random.intRangeAtMost(i64, 1, 1000) else 0,
            .geometric => @intFromFloat(@floor(-@log(1.0 - random.float(f64)) * 20.0)),
            .normal => @intFromFloat(1.0e12 + normal(random) * 1.0e6),
            .timestamps => blk: {
                timestamp += 1_000_000 + random.intRangeAtMost(i64, -2_000, 2_000);
                break :blk timestamp;
            },
            .cents => blk: {
                const dollars = random.intRangeAtMost(i64, 1, 50_000);
                const cents: i64 = if (random.uintLessThan(u32, 10) == 0) random.uintLessThan(u8, 100) else 0;
                break :blk dollars * 100 + cents;
            },
        };
    }
}

fn fillF64(name: []const u8, random: Random, nums: []f64) void {
    const Kind = enum { normal, decimal, from_f32, integers };
    const kind = std.meta.stringToEnum(Kind, name["f64_".len..]).?;
    for (nums) |*num| {
        num.* = switch (kind) {
            .normal => normal(random),
            .decimal => @as(f64, @floatFromInt(random.intRangeAtMost(i64, 100, 50_000_000))) / 100.0,
            .from_f32 => @as(f32, @floatCast(normal(random) * 100.0)),
            .integers => @floatFromInt(random.intRangeAtMost(i64, -1_000_000, 1_000_000)),
        };
    }
}
