//! Small bit-twiddling helpers shared by the bit reader, the bit writer and the
//! bin logic.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const Bitlen = constants.Bitlen;

/// The lowest `n` bits of `x`. Requires `n` below the bit width of `U`.
pub inline fn lowestBitsFast(comptime U: type, x: U, n: Bitlen) U {
    std.debug.assert(n < @bitSizeOf(U));
    const shift: std.math.Log2Int(U) = @intCast(n);
    if (comptime builtin.cpu.arch.isAARCH64()) {
        return x & ~(~@as(U, 0) << shift);
    }
    return x & ((@as(U, 1) << shift) - 1);
}

/// The lowest `n` bits of `x`; `n` at or above the bit width returns `x`.
pub inline fn lowestBits(comptime U: type, x: U, n: Bitlen) U {
    comptime std.debug.assert(std.math.isPowerOfTwo(@bitSizeOf(U)));
    const full = n >= @bitSizeOf(U);
    const shift: std.math.Log2Int(U) = @truncate(n);
    const mask = (@as(U, @intFromBool(!full)) << shift) -% 1;
    return x & mask;
}

/// Bits needed to store any offset in `[0, max_offset]`.
pub inline fn bitsToEncodeOffset(comptime L: type, max_offset: L) Bitlen {
    return @as(Bitlen, @bitSizeOf(L)) - @clz(max_offset);
}

/// Width of the field that stores a bin's offset bit count, e.g. 7 for a
/// 64-bit latent (the count ranges over `[0, 64]`).
pub fn bitsToEncodeOffsetBits(comptime L: type) Bitlen {
    return std.math.log2_int(Bitlen, @bitSizeOf(L)) + 1;
}

/// `ceil(a / b)` for a positive `b`.
pub inline fn divCeil(a: usize, b: usize) usize {
    return (a + b - 1) / b;
}

/// Unaligned little-endian load of 8 bytes at `byte_idx`.
pub inline fn loadU64(src: []const u8, byte_idx: usize) u64 {
    return std.mem.readInt(u64, src[byte_idx..][0..8], .little);
}

/// Unaligned little-endian load of 4 bytes at `byte_idx`.
pub inline fn loadU32(src: []const u8, byte_idx: usize) u32 {
    return std.mem.readInt(u32, src[byte_idx..][0..4], .little);
}

/// Unaligned little-endian store of 8 bytes at `byte_idx`.
pub inline fn storeU64(dst: []u8, byte_idx: usize, value: u64) void {
    std.mem.writeInt(u64, dst[byte_idx..][0..8], value, .little);
}
