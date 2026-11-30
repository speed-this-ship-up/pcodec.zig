//! Round trips through the standalone format: whatever is compressed must
//! decompress to the same numbers, bit for bit.

const std = @import("std");
const pcodec = @import("root.zig");
const number = pcodec.number;
const ChunkConfig = pcodec.ChunkConfig;
const gpa = std.testing.allocator;

/// Compresses, decompresses and compares bitwise (so NaNs compare too).
/// Returns the compressed size.
pub fn expectRecovers(comptime T: type, nums: []const T, config: ChunkConfig, name: []const u8) !usize {
    var diag: pcodec.Diagnostics = .{};
    const compressed = pcodec.standalone.compress(T, gpa, nums, &config, .{ .diagnostics = &diag }) catch |err| {
        std.debug.print("{s}: compress failed with {t} ({t})\n", .{ name, err, diag.reason });
        return err;
    };
    defer gpa.free(compressed);
    const decompressed = pcodec.standalone.decompress(T, gpa, compressed, .unlimited, .{ .diagnostics = &diag }) catch |err| {
        std.debug.print("{s}: decompress failed with {t} ({t})\n", .{ name, err, diag.reason });
        return err;
    };
    defer gpa.free(decompressed);
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(nums), std.mem.sliceAsBytes(decompressed))) {
        std.debug.print("{s}: {d} numbers in, {d} out, contents differ\n", .{ name, nums.len, decompressed.len });
        return error.TestExpectedEqual;
    }
    return compressed.len;
}

test "round trip of empty input and single numbers" {
    _ = try expectRecovers(i32, &.{}, .{}, "empty");
    _ = try expectRecovers(i32, &.{7}, .{}, "one");
    _ = try expectRecovers(f64, &.{std.math.nan(f64)}, .{}, "nan");
    _ = try expectRecovers(u64, &.{ 0, std.math.maxInt(u64) }, .{}, "extremes");
}

test "round trip of a constant chunk costs almost nothing" {
    const nums: [10_000]u32 = @splat(77);
    const size = try expectRecovers(u32, &nums, .{}, "constant");
    try std.testing.expect(size < 40 + pcodec.chunk_index.size(1).?);
}

test "round trip of every number type at every compression level" {
    var prng: std.Random.DefaultPrng = .init(0x7019);
    const random = prng.random();
    inline for (pcodec.NumberType.all) |number_type| {
        const T = number_type.Type();
        const L = number.Latent(T);
        var nums: [1500]T = undefined;
        for (&nums, 0..) |*num, i| {
            // A slow trend with noise, and a few arbitrary bit patterns.
            const smooth: L = @truncate(i * 3 + random.uintLessThan(u32, 7));
            num.* = if (i % 97 == 0) @bitCast(random.int(L)) else number.fromLatentOrdered(T, number.mid(L) +% smooth);
        }
        for (0..13) |level| {
            _ = try expectRecovers(T, &nums, .{ .compression_level = level, .enable_8_bit = true }, number_type.name());
        }
    }
}

test "round trip of sparse and wide integers" {
    var prng: std.Random.DefaultPrng = .init(0x5fa2);
    const random = prng.random();
    var sparse: [3000]i64 = @splat(0);
    for (&sparse, 0..) |*num, i| if (i % 131 == 7) {
        num.* = random.int(i64);
    };
    _ = try expectRecovers(i64, &sparse, .{}, "sparse");
    var wide: [3000]u64 = undefined;
    for (&wide) |*num| num.* = random.int(u64);
    const size = try expectRecovers(u64, &wide, .{}, "wide");
    // Incompressible data stays within the size guarantee.
    try std.testing.expect(size <= try pcodec.standalone.guarantee.fileSize(.u64, wide.len, .default, .{}));
}

const DeltaSpec = pcodec.DeltaSpec;
const ModeSpec = pcodec.ModeSpec;

/// Round-trips `nums` under every delta encoding and both classic and
/// automatic mode selection, like the reference's recovery tests.
fn expectRecoversAllSpecs(comptime T: type, nums: []const T, level: usize, name: []const u8) !void {
    const base_deltas = [_]DeltaSpec{ .no_op, .{ .try_consecutive = 0 }, .{ .try_consecutive = 1 }, .{ .try_consecutive = 7 }, .try_lookback, .auto };
    const conv_deltas = [_]DeltaSpec{ .{ .try_conv1 = 2 }, .{ .try_conv1 = 6 }, .{ .try_conv1 = 32 } };
    for ([_]ModeSpec{ .classic, .auto }) |mode_spec| {
        for (base_deltas) |delta_spec| {
            _ = try expectRecovers(T, nums, .{ .compression_level = level, .mode_spec = mode_spec, .delta_spec = delta_spec, .enable_8_bit = true }, name);
        }
        if (@bitSizeOf(T) > 32) continue;
        for (conv_deltas) |delta_spec| {
            _ = try expectRecovers(T, nums, .{ .compression_level = level, .mode_spec = mode_spec, .delta_spec = delta_spec, .enable_8_bit = true }, name);
        }
    }
}

test "round trip of edge cases under every delta spec" {
    try expectRecoversAllSpecs(u64, &.{ 0, std.math.maxInt(u64) }, 0, "u64 extremes");
    try expectRecoversAllSpecs(f64, &.{ -std.math.floatMax(f64), std.math.floatMax(f64) }, 0, "f64 extremes");
    for (0..3) |level| try expectRecoversAllSpecs(f32, &.{1.2}, level, "one f32");
    try expectRecoversAllSpecs(u32, &.{}, 6, "empty u32");
    try expectRecoversAllSpecs(u16, &.{}, 0, "empty u16");
    try expectRecoversAllSpecs(u8, &.{}, 6, "empty u8");
    try expectRecoversAllSpecs(u8, &.{ 0, 255, 2, 3, 4, 5 }, 1, "u8");
    try expectRecoversAllSpecs(u16, &.{ 0, 65535, 2, 3, 4, 5 }, 1, "u16");
    try expectRecoversAllSpecs(u32, &.{ 0, std.math.maxInt(u32), 3, 4, 5 }, 1, "u32");
    try expectRecoversAllSpecs(i8, &.{ 0, -1, 127, -128, 7 }, 1, "i8");
    try expectRecoversAllSpecs(i16, &.{ 0, -1, 32767, -32768, 7 }, 1, "i16");
    try expectRecoversAllSpecs(i32, &.{ 0, -1, std.math.maxInt(i32), std.math.minInt(i32), 7 }, 1, "i32");
    try expectRecoversAllSpecs(i64, &.{ 0, -1, std.math.maxInt(i64), std.math.minInt(i64), 7 }, 1, "i64");
}

test "round trip of special floats under every delta spec" {
    inline for (.{ f16, f32, f64 }) |F| {
        const nums = [_]F{
            -std.math.inf(F),     -std.math.floatMax(F), -1.0,            -0.0,             0.0,                      3.0,
            std.math.floatMax(F), std.math.inf(F),       std.math.nan(F), -std.math.nan(F), std.math.floatTrueMin(F), 1.0 / 3.0,
        };
        try expectRecoversAllSpecs(F, &nums, 1, @typeName(F));
    }
}

test "round trip of moderate, sparse and island data under every delta spec" {
    var moderate: [2000]i32 = undefined;
    for (&moderate, 0..) |*num, i| num.* = @intCast((i * 77) % 300);
    try expectRecoversAllSpecs(i32, &moderate, 3, "moderate");

    var sparse: [2000]bool = @splat(false);
    var sparse_nums: [2000]u8 = undefined;
    for (&sparse, 0..) |*flag, i| flag.* = i % 317 == 5;
    for (&sparse_nums, sparse) |*num, flag| num.* = @intFromBool(flag);
    try expectRecoversAllSpecs(u8, &sparse_nums, 1, "sparse");

    // Tight clusters far apart.
    var prng: std.Random.DefaultPrng = .init(0x151e);
    const random = prng.random();
    var islands: [2000]i64 = undefined;
    for (&islands) |*num| num.* = (@as(i64, random.uintLessThan(u8, 20)) << 40) + random.uintLessThan(u8, 5);
    try expectRecoversAllSpecs(i64, &islands, 4, "islands");
}

test "round trip of offsets of 56, 57 and 64 bits" {
    inline for (.{ 56, 57, 64 }) |width| {
        var prng: std.Random.DefaultPrng = .init(width);
        var nums: [600]u64 = undefined;
        for (&nums) |*num| num.* = prng.random().int(u64) >> (64 - width);
        _ = try expectRecovers(u64, &nums, .{ .delta_spec = .no_op, .mode_spec = .classic, .compression_level = 0 }, "wide offsets");
        _ = try expectRecovers(u64, &nums, .{}, "wide offsets auto");
    }
}

test "round trip with int mult chosen automatically and by request" {
    var prng: std.Random.DefaultPrng = .init(0x117);
    const random = prng.random();
    var nums: [3000]i32 = undefined;
    for (&nums) |*num| num.* = random.intRangeAtMost(i32, -5000, 5000) * 100 + random.uintLessThan(u8, 2);
    const auto_size = try expectRecovers(i32, &nums, .{ .delta_spec = .no_op }, "int mult auto");
    const classic_size = try expectRecovers(i32, &nums, .{ .delta_spec = .no_op, .mode_spec = .classic }, "int mult classic");
    try std.testing.expect(auto_size < classic_size);
    for ([_]u64{ 1, 7, 100, std.math.maxInt(u32) }) |base| {
        _ = try expectRecovers(i32, &nums, .{ .mode_spec = .{ .try_int_mult = base } }, "int mult forced");
    }
}

test "round trip of decimals with float mult chosen automatically and by request" {
    var prng: std.Random.DefaultPrng = .init(0xdec);
    const random = prng.random();
    inline for (.{ f32, f64 }) |F| {
        var nums: [3000]F = undefined;
        for (&nums) |*num| num.* = @as(F, @floatFromInt(random.intRangeAtMost(i32, -100_000, 100_000))) * 0.01;
        nums[17] = std.math.nan(F);
        nums[1000] = -0.0;
        nums[2000] = std.math.inf(F);
        const auto_size = try expectRecovers(F, &nums, .{}, "decimals auto");
        const classic_size = try expectRecovers(F, &nums, .{ .mode_spec = .classic }, "decimals classic");
        try std.testing.expect(auto_size < classic_size);
        _ = try expectRecovers(F, &nums, .{ .mode_spec = .{ .try_float_mult = 0.01 } }, "decimals forced");
        _ = try expectRecovers(F, &nums, .{ .mode_spec = .{ .try_float_mult = 100.0 } }, "decimals bad base");
    }
    var halves: [500]f16 = undefined;
    for (&halves, 0..) |*num, i| num.* = @as(f16, @floatFromInt(i % 60)) * 100.0;
    _ = try expectRecovers(f16, &halves, .{ .mode_spec = .{ .try_float_mult = 100.0 } }, "f16 mult");
}

test "round trip with float quant chosen automatically and by request" {
    var prng: std.Random.DefaultPrng = .init(0x9a7);
    const random = prng.random();
    // Single precision values stored in doubles: 29 low bits are zero.
    var nums: [3000]f64 = undefined;
    for (&nums) |*num| num.* = @as(f32, @floatFromInt(random.int(i16))) * @as(f32, 1.7);
    nums[5] = 0.1;
    const auto_size = try expectRecovers(f64, &nums, .{}, "quant auto");
    const classic_size = try expectRecovers(f64, &nums, .{ .mode_spec = .classic }, "quant classic");
    try std.testing.expect(auto_size < classic_size);
    for ([_]u32{ 1, 29, 52 }) |k| {
        _ = try expectRecovers(f64, &nums, .{ .mode_spec = .{ .try_float_quant = k } }, "quant forced");
    }
}

test "round trip with dict mode" {
    var prng: std.Random.DefaultPrng = .init(0xd1c7);
    const random = prng.random();
    var ids: [40]u64 = undefined;
    for (&ids) |*id| id.* = random.int(u64);
    var nums: [5000]u64 = undefined;
    for (&nums) |*num| num.* = ids[@min(random.uintLessThan(usize, 40), random.uintLessThan(usize, 40))];
    const dict_size = try expectRecovers(u64, &nums, .{ .mode_spec = .try_dict, .delta_spec = .no_op }, "dict");
    const classic_size = try expectRecovers(u64, &nums, .{ .mode_spec = .classic, .delta_spec = .no_op }, "dict classic");
    try std.testing.expect(dict_size < classic_size);
    _ = try expectRecovers(u64, &nums, .{ .mode_spec = .try_dict }, "dict auto delta");
    _ = try expectRecovers(f32, &.{ 1.5, 1.5, -0.0, 0.0, 1.5 }, .{ .mode_spec = .try_dict }, "dict floats");
    _ = try expectRecovers(i8, &.{-5}, .{ .mode_spec = .try_dict, .enable_8_bit = true }, "dict single");
}

test "round trip with lookback delta on repeating patterns" {
    var prng: std.Random.DefaultPrng = .init(0x100b);
    const random = prng.random();
    var pattern: [37]u32 = undefined;
    for (&pattern) |*value| value.* = random.int(u32);
    var nums: [6000]u32 = undefined;
    for (&nums, 0..) |*num, i| num.* = pattern[i % 37] +% @as(u32, @intCast(i / 1000));
    const lookback_size = try expectRecovers(u32, &nums, .{ .delta_spec = .try_lookback }, "lookback");
    const flat_size = try expectRecovers(u32, &nums, .{ .delta_spec = .no_op }, "lookback flat");
    try std.testing.expect(lookback_size * 4 < flat_size);
    // The automatic choice finds it as well.
    const auto_size = try expectRecovers(u32, &nums, .{}, "lookback auto");
    try std.testing.expect(auto_size * 2 < flat_size);
}

test "round trip with conv1 delta, including degenerate chunks" {
    // A noisy recurrence, as in the reference's conv1 tests.
    var nums: [3000]i32 = undefined;
    var xm1: f32 = 0.0;
    var xm2: f32 = 0.0;
    for (&nums, 0..) |*num, i| {
        const noise: i32 = @rem(@as(i32, @intCast(i)) * 47, 77) - 38;
        const x = xm1 * 1.99 - xm2 + @as(f32, @floatFromInt(noise));
        num.* = number.saturatingIntFromFloat(i32, x + 10000.0);
        xm2 = xm1;
        xm1 = x;
    }
    const conv_size = try expectRecovers(i32, &nums, .{ .delta_spec = .{ .try_conv1 = 3 } }, "conv1");
    const flat_size = try expectRecovers(i32, &nums, .{ .delta_spec = .no_op }, "conv1 flat");
    try std.testing.expect(conv_size < flat_size);
    for ([_]usize{ 1, 2, 6, 32 }) |order| {
        // Too short for the order, constant, and lengths around the encoder's
        // batch of 512 that leave fewer numbers than the order at the end.
        for ([_]usize{ 1, order, order + 1, 513, 512 + order - 1, 1025 }) |n| {
            _ = try expectRecovers(i32, nums[0..n], .{ .delta_spec = .{ .try_conv1 = order } }, "conv1 lengths");
        }
        const constant: [100]u16 = @splat(5);
        _ = try expectRecovers(u16, &constant, .{ .delta_spec = .{ .try_conv1 = order } }, "conv1 constant");
    }
}

test "round trip of several chunks through the paging of the simple API" {
    var prng: std.Random.DefaultPrng = .init(0xc4c5);
    var nums: [5000]f32 = undefined;
    for (&nums, 0..) |*num, i| num.* = @as(f32, @floatFromInt(i)) + prng.random().float(f32);
    for ([_]usize{ 1, 255, 256, 257, 999, 5000, 1 << 20 }) |chunk_n| {
        _ = try expectRecovers(f32, &nums, .{ .paging_spec = .{ .equal_pages_up_to = chunk_n }, .compression_level = 2 }, "multi chunk");
    }
    _ = try expectRecovers(f32, &nums, .{ .paging_spec = .{ .exact = &.{ 1, 4998, 1 } } }, "exact chunks");
}

test "compressed size stays within the guarantee for adversarial settings" {
    var prng: std.Random.DefaultPrng = .init(0x6a8a);
    const random = prng.random();
    var nums: [300]f32 = undefined;
    for (&nums) |*num| num.* = random.float(f32) * 2.0 - 1.0;
    const config: ChunkConfig = .{ .mode_spec = .{ .try_float_mult = 0.1 }, .delta_spec = .{ .try_consecutive = 5 }, .paging_spec = .{ .equal_pages_up_to = 10 } };
    const size = try expectRecovers(f32, &nums, config, "adversarial");
    try std.testing.expect(size <= try pcodec.standalone.guarantee.fileSize(.f32, nums.len, config.paging_spec, .{}));
    const empty_size = try expectRecovers(i32, &.{}, .{}, "empty");
    try std.testing.expect(empty_size <= try pcodec.standalone.guarantee.fileSize(.i32, 0, .default, .{}));
}

test "round trip of constants and constant steps over several batches and chunks" {
    // A constant batch is filled once and reused, so every way the batches
    // of a variable can be alike or differ is tried: one constant, another
    // in the next chunk, a constant step, whose sums overwrite the batch,
    // and a constant after noise.
    var nums: [3000]i64 = undefined;
    @memset(&nums, -9);
    _ = try expectRecovers(i64, &nums, .{}, "one constant");
    @memset(nums[1500..], 123_456_789_012);
    _ = try expectRecovers(i64, &nums, .{ .paging_spec = .{ .equal_pages_up_to = 1500 } }, "a constant per chunk");
    _ = try expectRecovers(i64, &nums, .{ .paging_spec = .{ .equal_pages_up_to = 1000 } }, "a chunk of two constants");
    for (&nums, 0..) |*num, i| num.* = @as(i64, @intCast(i)) * 1000 - 77;
    inline for (.{ 1, 2, 3 }) |order| {
        _ = try expectRecovers(i64, &nums, .{ .delta_spec = .{ .try_consecutive = order } }, "constant step");
    }
    _ = try expectRecovers(i64, &nums, .{ .delta_spec = .try_lookback }, "constant step by lookback");
    var prng: std.Random.DefaultPrng = .init(0xc0f1);
    for (nums[0..700]) |*num| num.* = prng.random().int(i64);
    @memset(nums[700..], 5);
    _ = try expectRecovers(i64, &nums, .{ .paging_spec = .{ .equal_pages_up_to = 700 } }, "noise, then a constant");
    // The same constant in chunks of another type reuses nothing of this.
    const narrow: [3000]u16 = @splat(5);
    _ = try expectRecovers(u16, &narrow, .{}, "one constant, 16 bits");
}

/// A hash of what every build must write for chunks whose values are few
/// for their range: short files, last chunks, small `--chunk-n`. How the
/// histogram of such latents is built differs from build to build (counted
/// or partitioned, with vectors or without); the bins must not.
fn hashOfShortChunks() !u64 {
    var sha: std.crypto.hash.sha2.Sha256 = .init(.{});
    var prng: std.Random.DefaultPrng = .init(0x5ea1);
    const random = prng.random();
    const configs = [_]ChunkConfig{
        .{},
        .{ .mode_spec = .classic, .delta_spec = .no_op },
        .{ .mode_spec = .classic, .delta_spec = .no_op, .compression_level = 12 },
        .{ .compression_level = 4 },
    };
    inline for (.{ u16, u32, i32, u64, i64, f32, f64 }) |T| {
        for ([_]usize{ 40, 1000, 4096, 9000 }) |n| {
            // Values per number: counted by every build, by some, by none.
            for ([_]usize{ 1, 3, 6, 12, 40, 400 }) |sparsity| {
                const nums = try gpa.alloc(T, n);
                defer gpa.free(nums);
                const span: u64 = @min(n * sparsity, 60_000);
                for (nums) |*num| {
                    // Skewed, so that the bins have something to gain. Drawn
                    // as u64, which takes the same random bits on every
                    // machine, where usize would not.
                    const value = @min(random.uintLessThan(u64, span), random.uintLessThan(u64, span));
                    num.* = if (@typeInfo(T) == .float) @floatFromInt(value) else @intCast(value);
                }
                for (configs) |config| {
                    // The chunks alone: the constant predates the index.
                    const compressed = try pcodec.standalone.compress(T, gpa, nums, &config, .{ .index = false });
                    defer gpa.free(compressed);
                    sha.update(compressed);
                }
            }
        }
    }
    var digest: [32]u8 = undefined;
    sha.final(&digest);
    return std.mem.readInt(u64, digest[0..8], .little);
}

test "every build writes the same bytes for chunks short for their range of values" {
    // The same constant in the builds for AVX2, for plain x86-64, by Zig's
    // own backend, for AArch64, for 32-bit machines and big-endian ones.
    try std.testing.expectEqual(@as(u64, 2800176303785470943), try hashOfShortChunks());
}
