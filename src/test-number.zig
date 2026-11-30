//! Tests of the public declarations of `number.zig`.

const std = @import("std");
const number = @import("number.zig");
const NumberType = number.NumberType;
const LatentType = number.LatentType;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "NumberType bytes match the standalone format table" {
    const expected = [_]struct { NumberType, u8 }{
        .{ .f16, 9 }, .{ .f32, 5 }, .{ .f64, 6 }, .{ .i8, 11 }, .{ .i16, 8 }, .{ .i32, 3 },
        .{ .i64, 4 }, .{ .u8, 10 }, .{ .u16, 7 }, .{ .u32, 1 }, .{ .u64, 2 },
    };
    for (expected) |entry| {
        try expectEqual(entry[1], entry[0].toByte());
        try expectEqual(@as(?NumberType, entry[0]), NumberType.fromByte(entry[1]));
    }
    try expectEqual(expected.len, NumberType.all.len);
}

test "NumberType.fromByte rejects the termination byte and unknown bytes" {
    try expectEqual(@as(?NumberType, null), NumberType.fromByte(0));
    try expectEqual(@as(?NumberType, null), NumberType.fromByte(12));
    try expectEqual(@as(?NumberType, null), NumberType.fromByte(255));
}

test "NumberType.of, Type and latentType agree for every type" {
    inline for (NumberType.all) |number_type| {
        const T = number_type.Type();
        try expectEqual(number_type, NumberType.of(T));
        try expectEqual(@as(u32, @bitSizeOf(T)), number_type.bits());
        try expectEqual(@as(usize, @sizeOf(T)), number_type.byteSize());
        try expectEqual(number_type.latentType(), LatentType.of(number.Latent(T)));
        try expectEqual(@typeInfo(T) == .float, number_type.isFloat());
    }
}

test "NumberType.parse and name round-trip" {
    for (NumberType.all) |number_type| {
        try expectEqual(@as(?NumberType, number_type), NumberType.parse(number_type.name()));
    }
    try expectEqual(@as(?NumberType, null), NumberType.parse("f128"));
    try expectEqual(@as(?NumberType, null), NumberType.parse(""));
}

test "LatentType sizes" {
    inline for (LatentType.all) |latent_type| {
        const L = latent_type.Type();
        try expectEqual(latent_type, LatentType.of(L));
        try expectEqual(@as(u32, @bitSizeOf(L)), latent_type.bits());
        try expectEqual(@as(usize, @sizeOf(L)), latent_type.byteSize());
    }
}

test "Conv and mid" {
    try expectEqual(i16, number.Conv(u8));
    try expectEqual(i32, number.Conv(u16));
    try expectEqual(i64, number.Conv(u32));
    try expectEqual(i64, number.Conv(u64));
    try expectEqual(@as(u8, 0x80), number.mid(u8));
    try expectEqual(@as(u64, 1 << 63), number.mid(u64));
}

test "toLatentOrdered of signed integers preserves order" {
    try expectEqual(@as(u32, 0), number.toLatentOrdered(i32, std.math.minInt(i32)));
    try expectEqual(@as(u32, (1 << 31) - 1), number.toLatentOrdered(i32, -1));
    try expectEqual(@as(u32, 1 << 31), number.toLatentOrdered(i32, 0));
    try expectEqual(@as(u32, std.math.maxInt(u32)), number.toLatentOrdered(i32, std.math.maxInt(i32)));
    try expectEqual(@as(u8, 0), number.toLatentOrdered(i8, -128));
    try expectEqual(@as(u8, 255), number.toLatentOrdered(i8, 127));
    try expectEqual(@as(u16, 77), number.toLatentOrdered(u16, 77));
}

test "toLatentOrdered of floats preserves order including signed zeros" {
    inline for (.{ f16, f32, f64 }) |F| {
        const values = [_]F{
            -std.math.inf(F), -std.math.floatMax(F), -1.0, -std.math.floatMin(F), -0.0,
            0.0,              std.math.floatMin(F),  1.0,  std.math.floatMax(F),  std.math.inf(F),
        };
        var previous = number.toLatentOrdered(F, values[0]);
        for (values[1..]) |value| {
            const latent = number.toLatentOrdered(F, value);
            try expect(previous < latent);
            previous = latent;
        }
    }
}

test "fromLatentOrdered inverts toLatentOrdered bit for bit" {
    var prng: std.Random.DefaultPrng = .init(0xbeef);
    const random = prng.random();
    inline for (NumberType.all) |number_type| {
        const T = number_type.Type();
        const L = number.Latent(T);
        for (0..2000) |_| {
            const latent = random.int(L);
            const value = number.fromLatentOrdered(T, latent);
            try expectEqual(latent, number.toLatentOrdered(T, value));
        }
        try expectEqual(@as(L, 0), number.toLatentOrdered(T, number.fromLatentOrdered(T, 0)));
        const max = std.math.maxInt(L);
        try expectEqual(@as(L, max), number.toLatentOrdered(T, number.fromLatentOrdered(T, max)));
    }
}

test "saturatingIntFromFloat clamps and maps NaN to zero" {
    try expectEqual(@as(i64, 0), number.saturatingIntFromFloat(i64, std.math.nan(f64)));
    try expectEqual(@as(i64, std.math.maxInt(i64)), number.saturatingIntFromFloat(i64, std.math.inf(f64)));
    try expectEqual(@as(i64, std.math.minInt(i64)), number.saturatingIntFromFloat(i64, -std.math.inf(f64)));
    try expectEqual(@as(i64, std.math.maxInt(i64)), number.saturatingIntFromFloat(i64, @as(f64, 9.3e18)));
    try expectEqual(@as(i32, -7), number.saturatingIntFromFloat(i32, @as(f64, -7.9)));
    try expectEqual(@as(i32, std.math.maxInt(i32)), number.saturatingIntFromFloat(i32, @as(f32, 3.0e9)));
    try expectEqual(@as(u8, 0), number.saturatingIntFromFloat(u8, @as(f32, -1.0)));
    try expectEqual(@as(u8, 255), number.saturatingIntFromFloat(u8, @as(f32, 255.5)));
}

test "Float.exponent and exp2" {
    try expectEqual(@as(i32, 0), number.Float(f32).exponent(1.0));
    try expectEqual(@as(i32, 0), number.Float(f64).exponent(1.0));
    try expectEqual(@as(i32, 1), number.Float(f32).exponent(2.0));
    try expectEqual(@as(i32, 1), number.Float(f32).exponent(-3.3333));
    try expectEqual(@as(i32, -2), number.Float(f32).exponent(0.3333));
    try expectEqual(@as(i32, 4), number.Float(f16).exponent(31.0));
    inline for (.{ f16, f32, f64 }) |F| {
        try expectEqual(@as(F, 1.0), number.Float(F).exp2(0));
        try expectEqual(@as(F, 2.0), number.Float(F).exp2(1));
        try expectEqual(@as(F, 0.5), number.Float(F).exp2(-1));
        try expectEqual(@as(F, 4.0), number.Float(F).exp2(2));
    }
    try expectEqual(@as(u32, 23), number.Float(f32).precision_bits);
    try expectEqual(@as(u32, 52), number.Float(f64).precision_bits);
    try expectEqual(@as(u32, 10), number.Float(f16).precision_bits);
}

test "Float.abs, isSignPositive and trailingZeros work on bits" {
    const F = number.Float(f32);
    try expectEqual(@as(f32, 1.5), F.abs(-1.5));
    try expect(F.isSignPositive(0.0));
    try expect(!F.isSignPositive(-0.0));
    try expect(!F.isSignPositive(-std.math.nan(f32)));
    try expectEqual(@as(u32, 23), F.trailingZeros(1.0));
    try expectEqual(@as(u32, 32), F.trailingZeros(0.0));
    try expectEqual(@as(f32, 7.0), F.fromLatentNumerical(7));
}

test "Float.intFloatToLatent and intFloatFromLatent invert each other" {
    inline for (.{ f16, f32, f64 }) |F| {
        const helpers = number.Float(F);
        const values = [_]F{
            -std.math.nan(F), -std.math.inf(F), -std.math.floatMax(F), -1.0,            -0.0,
            0.0,              3.0,              std.math.floatMax(F),  std.math.inf(F), std.math.nan(F),
        };
        var previous: ?helpers.L = null;
        for (values) |value| {
            const latent = helpers.intFloatToLatent(value);
            try expectEqual(helpers.toBits(value), helpers.toBits(helpers.intFloatFromLatent(latent)));
            // The latents are ordered like the floats.
            if (previous) |p| try expect(p < latent);
            previous = latent;
        }
    }
}

test "Float.intFloatFromLatent covers the integers around the precision limit" {
    const F = number.Float(f32);
    const gpi: f32 = 16777216.0;
    for ([_]f32{ gpi - 1.0, gpi, gpi + 2.0, -gpi - 2.0, 1.0e20 }) |value| {
        try expectEqual(value, F.intFloatFromLatent(F.intFloatToLatent(value)));
    }
    try expectEqual(@as(f32, 0.0), F.intFloatFromLatent(number.mid(u32)));
    try expectEqual(F.toBits(-0.0), F.toBits(F.intFloatFromLatent(number.mid(u32) - 1)));
}

test "the vector forms of the ordered mapping agree with the scalar ones" {
    var prng: std.Random.DefaultPrng = .init(0x0bde);
    const random = prng.random();
    inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64, f16, f32, f64 }) |T| {
        const L = number.Latent(T);
        const lanes = 8;
        // Random bit patterns, with the extremes and both zeros among them.
        var latents: [lanes]L = undefined;
        for (&latents) |*latent| latent.* = random.int(L);
        latents[0] = 0;
        latents[1] = std.math.maxInt(L);
        latents[2] = number.mid(L);
        latents[3] = number.mid(L) - 1;
        var nums: [lanes]T = undefined;
        for (&nums, latents) |*num, latent| num.* = number.fromLatentOrdered(T, latent);

        const nums_from_vector: [lanes]T = number.fromLatentOrderedVector(T, lanes, latents);
        const latents_from_vector: [lanes]L = number.toLatentOrderedVector(T, lanes, nums);
        // Compared as bits: NaN payloads count.
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&nums), std.mem.asBytes(&nums_from_vector));
        try std.testing.expectEqualSlices(L, &latents, &latents_from_vector);
    }
}
