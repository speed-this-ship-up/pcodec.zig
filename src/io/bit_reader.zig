//! Little-endian bit reader over a padded byte slice.
//!
//! A `BitReader` never checks bounds per read: its creator hands it a slice
//! that is readable for every byte a bounded sequence of reads can touch
//! (see `Source.begin`), and `Source.end` then checks that the reads stayed
//! inside the real, unpadded data.

const std = @import("std");
const bits = @import("../bits.zig");
const constants = @import("../constants.zig");
const Bitlen = constants.Bitlen;

pub const BitReader = struct {
    /// Readable bytes; past `unpadded_bit_size` they are padding.
    src: []const u8,
    /// Bits of real data in `src`.
    unpadded_bit_size: usize,
    /// Position of the next unread bit.
    bit_idx: usize,
    /// The offset in the whole input of `src[0]`, for the place of an error.
    origin: u64 = 0,

    pub fn init(src: []const u8, unpadded_byte_size: usize, bits_past_byte: Bitlen) BitReader {
        std.debug.assert(unpadded_byte_size <= src.len);
        std.debug.assert(bits_past_byte < 8);
        return .{ .src = src, .unpadded_bit_size = unpadded_byte_size * 8, .bit_idx = bits_past_byte };
    }

    /// The offset in the whole input of the byte that holds the next unread
    /// bit.
    pub fn byteOffset(self: *const BitReader) u64 {
        return self.origin + self.bit_idx / 8;
    }

    /// Reads `n` bits as a `U`. `n` must not exceed the width of `U`, and the
    /// slice must be readable for 8 bytes (15 for a 64-bit `U`) from the
    /// current byte.
    pub inline fn readUint(self: *BitReader, comptime U: type, n: Bitlen) U {
        std.debug.assert(n <= @bitSizeOf(U));
        const byte_idx = self.bit_idx >> 3;
        const shift: u6 = @intCast(self.bit_idx & 7);
        self.bit_idx += n;
        const first = bits.loadU64(self.src, byte_idx) >> shift;
        if (@bitSizeOf(U) <= 57) return @truncate(bits.lowestBitsFast(u64, first, n));
        // A second load 7 bytes ahead overlaps the first by one byte, which
        // keeps the left shift below 64 even when the read starts aligned.
        const second = bits.loadU64(self.src, byte_idx + 7) << (56 - shift);
        return @truncate(bits.lowestBits(u64, first | second, n));
    }

    pub inline fn readBool(self: *BitReader) bool {
        return self.readUint(u1, 1) != 0;
    }

    pub fn isAligned(self: *const BitReader) bool {
        return self.bit_idx & 7 == 0;
    }

    /// Returns the next `n` whole bytes. The reader must be byte-aligned.
    pub fn readAlignedBytes(self: *BitReader, n: usize) error{InsufficientData}![]const u8 {
        std.debug.assert(self.isAligned());
        const byte_idx = self.bit_idx >> 3;
        if (byte_idx > self.unpadded_bit_size / 8 or n > self.unpadded_bit_size / 8 - byte_idx) {
            @branchHint(.cold);
            return error.InsufficientData;
        }
        self.bit_idx += n * 8;
        return self.src[byte_idx..][0..n];
    }

    /// Fails unless `n_bits` more bits of real data are available. Checking
    /// before an allocation sized by the input keeps a truncated stream from
    /// costing memory.
    pub fn checkAvailable(self: *const BitReader, n_bits: usize) error{InsufficientData}!void {
        if (self.bit_idx > self.unpadded_bit_size or n_bits > self.unpadded_bit_size - self.bit_idx) {
            @branchHint(.cold);
            return error.InsufficientData;
        }
    }

    pub fn checkInBounds(self: *const BitReader) error{InsufficientData}!void {
        if (self.bit_idx > self.unpadded_bit_size) {
            @branchHint(.cold);
            return error.InsufficientData;
        }
    }

    /// Skips to the next byte boundary. The skipped bits must be zero, since
    /// every component of the format ends zero-padded.
    pub fn drainEmptyByte(self: *BitReader) error{ InsufficientData, Corruption }!void {
        try self.checkInBounds();
        const shift: u3 = @intCast(self.bit_idx & 7);
        if (shift == 0) return;
        if (self.src[self.bit_idx >> 3] >> shift != 0) {
            @branchHint(.cold);
            return error.Corruption;
        }
        self.bit_idx += @as(usize, 8) - shift;
    }
};
