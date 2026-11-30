//! Number types, their latent types and the order-preserving maps between
//! them.
//!
//! Every supported number type `T` maps bijectively onto an unsigned "latent"
//! integer of the same width such that the numeric order is preserved. All of
//! the heavy machinery works on latents only, which keeps the count of generic
//! instantiations at four.

const std = @import("std");
const constants = @import("constants.zig");
const Bitlen = constants.Bitlen;

/// The number types pco can compress. The tag value is the byte that
/// identifies the type in a standalone file.
pub const NumberType = enum(u8) {
    u32 = 1,
    u64 = 2,
    i32 = 3,
    i64 = 4,
    f32 = 5,
    f64 = 6,
    u16 = 7,
    i16 = 8,
    f16 = 9,
    u8 = 10,
    i8 = 11,

    pub const all = [_]NumberType{ .u32, .u64, .i32, .i64, .f32, .f64, .u16, .i16, .f16, .u8, .i8 };

    /// Parses the type byte of a standalone file. Returns null for an unknown
    /// byte, including the termination byte 0.
    pub fn fromByte(byte: u8) ?NumberType {
        return switch (byte) {
            1...11 => @fromBackingInt(byte),
            else => null,
        };
    }

    pub fn toByte(self: NumberType) u8 {
        return @backingInt(self);
    }

    /// The tag of a supported Zig type; a compile error for any other type.
    pub fn of(comptime T: type) NumberType {
        return switch (T) {
            u32 => .u32,
            u64 => .u64,
            i32 => .i32,
            i64 => .i64,
            f32 => .f32,
            f64 => .f64,
            u16 => .u16,
            i16 => .i16,
            f16 => .f16,
            u8 => .u8,
            i8 => .i8,
            else => @compileError("pcodec does not support the number type " ++ @typeName(T)),
        };
    }

    pub fn Type(comptime self: NumberType) type {
        return switch (self) {
            .u32 => u32,
            .u64 => u64,
            .i32 => i32,
            .i64 => i64,
            .f32 => f32,
            .f64 => f64,
            .u16 => u16,
            .i16 => i16,
            .f16 => f16,
            .u8 => u8,
            .i8 => i8,
        };
    }

    pub fn latentType(self: NumberType) LatentType {
        return switch (self) {
            .u8, .i8 => .u8,
            .u16, .i16, .f16 => .u16,
            .u32, .i32, .f32 => .u32,
            .u64, .i64, .f64 => .u64,
        };
    }

    pub fn bits(self: NumberType) Bitlen {
        return self.latentType().bits();
    }

    pub fn byteSize(self: NumberType) usize {
        return self.bits() / 8;
    }

    pub fn isFloat(self: NumberType) bool {
        return switch (self) {
            .f16, .f32, .f64 => true,
            else => false,
        };
    }

    pub fn name(self: NumberType) []const u8 {
        return @tagName(self);
    }

    /// Parses a type name such as "f32". Returns null for an unknown name.
    pub fn parse(text: []const u8) ?NumberType {
        return std.meta.stringToEnum(NumberType, text);
    }
};

/// The unsigned integer types latents are stored in.
pub const LatentType = enum(u2) {
    u8,
    u16,
    u32,
    u64,

    pub const all = [_]LatentType{ .u8, .u16, .u32, .u64 };

    pub fn of(comptime L: type) LatentType {
        return switch (L) {
            u8 => .u8,
            u16 => .u16,
            u32 => .u32,
            u64 => .u64,
            else => @compileError(@typeName(L) ++ " is not a latent type"),
        };
    }

    pub fn Type(comptime self: LatentType) type {
        return switch (self) {
            .u8 => u8,
            .u16 => u16,
            .u32 => u32,
            .u64 => u64,
        };
    }

    pub fn bits(self: LatentType) Bitlen {
        return @as(Bitlen, 8) << @backingInt(self);
    }

    pub fn byteSize(self: LatentType) usize {
        return @as(usize, 1) << @backingInt(self);
    }
};

/// The latent type of the number type `T`.
pub fn Latent(comptime T: type) type {
    return NumberType.of(T).latentType().Type();
}

/// The signed accumulator type of the conv1 delta encoding for latent `L`.
/// 64-bit latents have no wide enough efficient accumulator; conv1 rejects
/// them before this type is ever used with them.
pub fn Conv(comptime L: type) type {
    return switch (L) {
        u8 => i16,
        u16 => i32,
        u32, u64 => i64,
        else => @compileError(@typeName(L) ++ " is not a latent type"),
    };
}

/// The middle of the latent range, e.g. 2^31 for `u32`.
pub fn mid(comptime L: type) L {
    return @as(L, 1) << (@bitSizeOf(L) - 1);
}

/// Maps a number onto its latent such that order is preserved.
pub inline fn toLatentOrdered(comptime T: type, x: T) Latent(T) {
    const L = Latent(T);
    switch (@typeInfo(T)) {
        .int => |info| {
            if (info.signedness == .unsigned) return x;
            return @as(L, @bitCast(x)) ^ mid(L);
        },
        .float => {
            const S = @Int(.signed, @bitSizeOf(L));
            const mem_layout: L = @bitCast(x);
            // Flip every bit of a negative float, only the sign of the others.
            const flip_all: L = @bitCast(@as(S, @bitCast(mem_layout)) >> (@bitSizeOf(L) - 1));
            return mem_layout ^ (flip_all | mid(L));
        },
        else => unreachable,
    }
}

/// The inverse of `toLatentOrdered`.
pub inline fn fromLatentOrdered(comptime T: type, l: Latent(T)) T {
    const L = Latent(T);
    switch (@typeInfo(T)) {
        .int => |info| {
            if (info.signedness == .unsigned) return l;
            return @bitCast(l ^ mid(L));
        },
        .float => {
            const S = @Int(.signed, @bitSizeOf(L));
            // The top bit set means a positive float: flip only that bit.
            const sign_mask: L = @bitCast(@as(S, @bitCast(l)) >> (@bitSizeOf(L) - 1));
            return @bitCast(l ^ (~sign_mask | mid(L)));
        },
        else => unreachable,
    }
}

/// `toLatentOrdered` on `lanes` numbers at once.
pub inline fn toLatentOrderedVector(comptime T: type, comptime lanes: comptime_int, x: @Vector(lanes, T)) @Vector(lanes, Latent(T)) {
    const L = Latent(T);
    const V = @Vector(lanes, L);
    const mem_layout: V = @bitCast(x);
    switch (@typeInfo(T)) {
        .int => |info| return if (info.signedness == .unsigned) mem_layout else mem_layout ^ @as(V, @splat(mid(L))),
        .float => {
            const S = @Int(.signed, @bitSizeOf(L));
            const SV = @Vector(lanes, S);
            const top: @Vector(lanes, std.math.Log2Int(L)) = @splat(@bitSizeOf(L) - 1);
            const flip_all: V = @bitCast(@as(SV, @bitCast(mem_layout)) >> top);
            return mem_layout ^ (flip_all | @as(V, @splat(mid(L))));
        },
        else => unreachable,
    }
}

/// `fromLatentOrdered` on `lanes` latents at once.
pub inline fn fromLatentOrderedVector(comptime T: type, comptime lanes: comptime_int, l: @Vector(lanes, Latent(T))) @Vector(lanes, T) {
    const L = Latent(T);
    const V = @Vector(lanes, L);
    switch (@typeInfo(T)) {
        .int => |info| return @bitCast(if (info.signedness == .unsigned) l else l ^ @as(V, @splat(mid(L)))),
        .float => {
            const S = @Int(.signed, @bitSizeOf(L));
            const SV = @Vector(lanes, S);
            const top: @Vector(lanes, std.math.Log2Int(L)) = @splat(@bitSizeOf(L) - 1);
            const sign_mask: V = @bitCast(@as(SV, @bitCast(l)) >> top);
            return @bitCast(l ^ (~sign_mask | @as(V, @splat(mid(L)))));
        },
        else => unreachable,
    }
}

/// Converts a float to an integer the way a saturating cast does: NaN becomes
/// 0 and out-of-range values clamp. `@intFromFloat` alone is undefined there.
pub fn saturatingIntFromFloat(comptime Int: type, x: anytype) Int {
    const F = @TypeOf(x);
    if (x != x) return 0;
    const min_int = std.math.minInt(Int);
    const max_int = std.math.maxInt(Int);
    if (x <= @as(F, @floatFromInt(min_int))) return min_int;
    // The float of `max_int` may round up past it, so compare with `>=`.
    if (x >= @as(F, @floatFromInt(max_int))) return max_int;
    return @intFromFloat(x);
}

/// Helpers for the float number types `f16`, `f32` and `f64`.
pub fn Float(comptime F: type) type {
    switch (F) {
        f16, f32, f64 => {},
        else => @compileError(@typeName(F) ++ " is not a supported float type"),
    }
    return struct {
        pub const L = Latent(F);
        /// Bits of the significand, excluding the implicit leading bit.
        pub const precision_bits: Bitlen = std.math.floatFractionalBits(F);
        pub const bits: Bitlen = @bitSizeOf(F);
        const exponent_offset: i32 = (1 << (std.math.floatExponentBits(F) - 1)) - 1;
        const sign_mask: L = mid(L);
        /// The greatest power of two below which every integer is exactly
        /// representable.
        const gpi: L = @as(L, 1) << (precision_bits + 1);
        /// Samples above this are not used to learn a mode.
        pub const max_for_sampling: F = std.math.floatMax(F) * 0.5;

        pub inline fn toBits(x: F) L {
            return @bitCast(x);
        }

        pub inline fn fromBits(l: L) F {
            return @bitCast(l);
        }

        pub inline fn abs(x: F) F {
            return fromBits(toBits(x) & ~sign_mask);
        }

        pub inline fn isSignPositive(x: F) bool {
            return toBits(x) & sign_mask == 0;
        }

        /// The unbiased exponent, e.g. 0 for 1.0 and -1 for 0.5.
        pub inline fn exponent(x: F) i32 {
            return @as(i32, @intCast(toBits(abs(x)) >> precision_bits)) - exponent_offset;
        }

        /// `2^power`, exact down to the smallest subnormal.
        pub inline fn exp2(power: i32) F {
            return std.math.ldexp(@as(F, 1.0), power);
        }

        pub inline fn trailingZeros(x: F) Bitlen {
            return @ctz(toBits(x));
        }

        /// Maps e.g. the latent 7 to the float 7.0.
        pub inline fn fromLatentNumerical(l: L) F {
            return @floatFromInt(l);
        }

        /// Surjectively maps the latent onto the integers of this float type
        /// (3.0, infinity and NaN are "int floats", 3.5 is not). Written
        /// without branches on the sign so batches vectorize.
        pub inline fn intFloatFromLatent(l: L) F {
            const abs_mask = sign_mask - 1;
            // Above `gpi` int floats continue linearly in bit space.
            const gpi_bits_offset = toBits(fromLatentNumerical(gpi)) -% gpi;
            const neg = ~(@as(L, 0) -% (l >> (bits - 1)));
            const abs_int = (l ^ neg) & abs_mask;
            const abs_float = if (abs_int < gpi)
                fromLatentNumerical(abs_int)
            else
                fromBits(abs_int +% gpi_bits_offset);
            return fromBits(toBits(abs_float) | (neg & sign_mask));
        }

        /// The inverse of `intFloatFromLatent` on integer-valued floats.
        pub inline fn intFloatToLatent(x: F) L {
            const magnitude = abs(x);
            const gpi_float = fromLatentNumerical(gpi);
            const abs_int: L = if (magnitude < gpi_float)
                @intFromFloat(magnitude)
            else
                gpi +% (toBits(magnitude) -% toBits(gpi_float));
            // -1 so that -0.0 stays distinct from +0.0.
            return if (isSignPositive(x)) sign_mask +% abs_int else sign_mask -% 1 -% abs_int;
        }
    };
}
