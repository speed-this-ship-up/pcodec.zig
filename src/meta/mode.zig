//! How the numbers of a chunk are split into latent variables.
//!
//! * `classic`: the numbers come from one smooth distribution; the primary
//!   latent is the ordered image of the number.
//! * `int_mult`: `number = primary * base + secondary`.
//! * `float_mult`: `number = primary * base` adjusted by `secondary` units in
//!   the last place.
//! * `float_quant`: the lowest `k` bits of the float go to the secondary
//!   latent, the rest to the primary.
//! * `dict`: the primary latent indexes a dictionary of unique values.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const constants = @import("../constants.zig");
const errors = @import("../errors.zig");
const number = @import("../number.zig");
const dyn = @import("dyn.zig");
const BitReader = @import("../io/bit_reader.zig").BitReader;
const BitWriter = @import("../io/bit_writer.zig").BitWriter;
const Source = @import("../io/source.zig").Source;
const FormatVersion = @import("format_version.zig").FormatVersion;
const Bitlen = constants.Bitlen;
const Diagnostics = errors.Diagnostics;
const DynLatent = dyn.DynLatent;
const DynLatents = dyn.DynLatents;
const LatentType = number.LatentType;
const NumberType = number.NumberType;

/// Latents read or written per view while streaming a dictionary.
const dict_batch_n = 256;

pub const Mode = union(enum) {
    classic,
    /// The base, in the number's latent type.
    int_mult: DynLatent,
    /// The base as the ordered latent of the float.
    float_mult: DynLatent,
    /// `k`, the count of quantized low bits.
    float_quant: Bitlen,
    /// The dictionary, ordered latents of the unique numbers. Owned.
    dict: DynLatents,

    pub const ReadError = errors.ReadError || Allocator.Error;

    /// Bytes the fixed part of a mode can occupy: variant, then the widest
    /// payload (a 64-bit base), plus padding.
    const fixed_read_size = 2 + 8 + constants.overshoot_padding;

    pub fn deinit(self: *Mode, gpa: Allocator) void {
        switch (self.*) {
            .dict => |*dict| dict.deinit(gpa),
            else => {},
        }
        self.* = .classic;
    }

    /// Reads a mode for numbers whose latent type is `latent_type`.
    pub fn read(
        gpa: Allocator,
        src: *Source,
        version: FormatVersion,
        latent_type: LatentType,
        diag: ?*Diagnostics,
    ) ReadError!Mode {
        var reader = try src.begin(fixed_read_size);
        const variant = reader.readUint(u32, constants.bits_to_encode_mode_variant);
        const mode: Mode = switch (variant) {
            0 => .classic,
            1 => blk: {
                if (version.usedOldGcds()) return corruptAt(&reader, diag, .unsupported_gcd_mode);
                break :blk .{ .int_mult = .read(&reader, latent_type) };
            },
            2 => .{ .float_mult = .read(&reader, latent_type) },
            3 => .{ .float_quant = reader.readUint(Bitlen, constants.bits_to_encode_quantize_k) },
            4 => {
                const n_unique = reader.readUint(u32, constants.bits_to_encode_dict_len);
                // The values are byte-aligned so that they can be read fast.
                reader.drainEmptyByte() catch |err| switch (err) {
                    error.Corruption => return errors.corruption(diag, .nonzero_padding),
                    error.InsufficientData => return error.InsufficientData,
                };
                try src.end(&reader);
                if (n_unique > constants.max_entries) return errors.corruption(diag, .dict_too_long);
                return .{ .dict = try readDict(gpa, src, latent_type, n_unique) };
            },
            else => return corruptAt(&reader, diag, .unknown_mode),
        };
        try src.end(&reader);
        return mode;
    }

    /// Writes the mode. Flushes as needed, so a dictionary of any length
    /// works.
    pub fn write(self: Mode, writer: *BitWriter) BitWriter.Error!void {
        try writer.reserve(fixed_read_size);
        writer.writeUint(u32, self.variantCode(), constants.bits_to_encode_mode_variant);
        switch (self) {
            .classic => {},
            .int_mult, .float_mult => |base| base.write(writer),
            .float_quant => |k| writer.writeUint(Bitlen, k, constants.bits_to_encode_quantize_k),
            .dict => |dict| {
                writer.writeUint(u32, @intCast(dict.len()), constants.bits_to_encode_dict_len);
                writer.finishByte();
                try writeDict(dict, writer);
            },
        }
    }

    fn variantCode(self: Mode) u32 {
        return switch (self) {
            .classic => 0,
            .int_mult => 1,
            .float_mult => 2,
            .float_quant => 3,
            .dict => 4,
        };
    }

    pub fn primaryLatentType(self: Mode, number_latent_type: LatentType) LatentType {
        return switch (self) {
            .dict => .u32,
            else => number_latent_type,
        };
    }

    pub fn secondaryLatentType(self: Mode, number_latent_type: LatentType) ?LatentType {
        return switch (self) {
            .classic, .dict => null,
            .int_mult, .float_mult, .float_quant => number_latent_type,
        };
    }

    /// An upper bound of the encoded size in bits; exact except for the up
    /// to 7 alignment bits of a dictionary.
    pub fn maxBitSize(self: Mode) usize {
        const payload: usize = switch (self) {
            .classic => 0,
            .int_mult, .float_mult => |base| base.latentType().bits(),
            .float_quant => constants.bits_to_encode_quantize_k,
            .dict => |dict| constants.bits_to_encode_dict_len + 7 + dict.exactBitSize(),
        };
        return constants.bits_to_encode_mode_variant + payload;
    }

    /// Whether numbers of `number_type` can be stored in this mode.
    pub fn isValidFor(self: Mode, number_type: NumberType) bool {
        const latent_type = number_type.latentType();
        switch (self) {
            .classic => return true,
            .dict => |dict| return dict.latentType() == latent_type and dict.len() <= constants.max_entries,
            .int_mult => |base| return !number_type.isFloat() and base.latentType() == latent_type and base.toU64() > 0,
            .float_quant => |k| {
                if (!number_type.isFloat()) return false;
                return k > 0 and k <= precisionBits(number_type);
            },
            .float_mult => |base| {
                if (!number_type.isFloat() or base.latentType() != latent_type) return false;
                return isUsableFloatBase(number_type, base);
            },
        }
    }
};

fn precisionBits(number_type: NumberType) Bitlen {
    return switch (number_type) {
        .f16 => number.Float(f16).precision_bits,
        .f32 => number.Float(f32).precision_bits,
        .f64 => number.Float(f64).precision_bits,
        else => 0,
    };
}

/// A float mult base must be finite and nonzero.
fn isUsableFloatBase(number_type: NumberType, base_latent: DynLatent) bool {
    switch (number_type) {
        inline .f16, .f32, .f64 => |tag| {
            const F = tag.Type();
            const base = number.fromLatentOrdered(F, base_latent.get(number.Latent(F)));
            return std.math.isFinite(base) and base != 0.0;
        },
        else => return false,
    }
}

/// Reports `reason` unless the reader already ran past the data, in which
/// case the data is merely incomplete.
fn corruptAt(reader: *const BitReader, diag: ?*Diagnostics, reason: errors.Reason) error{ InsufficientData, Corruption } {
    reader.checkInBounds() catch return error.InsufficientData;
    return errors.corruptionAt(diag, reason, reader.byteOffset());
}

/// Reads `n_unique` raw latents. The dictionary grows with the data actually
/// read: a header that declares a huge dictionary without supplying its bytes
/// fails with `InsufficientData` before any large allocation.
fn readDict(gpa: Allocator, src: *Source, latent_type: LatentType, n_unique: usize) Mode.ReadError!DynLatents {
    switch (latent_type) {
        inline else => |tag| {
            const L = tag.Type();
            var values: std.ArrayList(L) = .empty;
            errdefer values.deinit(gpa);
            while (values.items.len < n_unique) {
                const batch_n: usize = @min(dict_batch_n, n_unique - values.items.len);
                var reader = try src.begin(dict_batch_n * @sizeOf(L) + constants.overshoot_padding);
                try reader.checkAvailable(batch_n * @bitSizeOf(L));
                try values.ensureUnusedCapacity(gpa, batch_n);
                for (0..batch_n) |_| values.appendAssumeCapacity(reader.readUint(L, @bitSizeOf(L)));
                try src.end(&reader);
            }
            return .init(L, try values.toOwnedSlice(gpa));
        },
    }
}

fn writeDict(dict: DynLatents, writer: *BitWriter) BitWriter.Error!void {
    switch (dict) {
        inline else => |values| {
            if (comptime builtin.cpu.arch.endian() == .little) {
                try writer.writeAlignedBytes(std.mem.sliceAsBytes(values));
                return;
            }
            const L = @TypeOf(values[0]);
            var start: usize = 0;
            while (start < values.len) : (start += dict_batch_n) {
                const batch = values[start..@min(start + dict_batch_n, values.len)];
                try writer.reserve(batch.len * @sizeOf(L));
                for (batch) |value| writer.writeUint(L, value, @bitSizeOf(L));
            }
        },
    }
}
