//! Values and slices whose latent type is only known at run time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const number = @import("../number.zig");
const LatentType = number.LatentType;
const BitReader = @import("../io/bit_reader.zig").BitReader;
const BitWriter = @import("../io/bit_writer.zig").BitWriter;
const constants = @import("../constants.zig");
const Bitlen = constants.Bitlen;

/// A single latent of a run-time type.
pub const DynLatent = union(LatentType) {
    u8: u8,
    u16: u16,
    u32: u32,
    u64: u64,

    pub fn init(comptime L: type, value: L) DynLatent {
        return @unionInit(DynLatent, @tagName(LatentType.of(L)), value);
    }

    /// The value as an `L`. The latent type must be `L`.
    pub fn get(self: DynLatent, comptime L: type) L {
        return @field(self, @tagName(LatentType.of(L)));
    }

    pub fn latentType(self: DynLatent) LatentType {
        return std.meta.activeTag(self);
    }

    pub fn toU64(self: DynLatent) u64 {
        return switch (self) {
            inline else => |value| value,
        };
    }

    /// Reads a latent stored uncompressed in its full width.
    pub fn read(reader: *BitReader, latent_type: LatentType) DynLatent {
        switch (latent_type) {
            inline else => |tag| {
                const L = tag.Type();
                return init(L, reader.readUint(L, @bitSizeOf(L)));
            },
        }
    }

    pub fn write(self: DynLatent, writer: *BitWriter) void {
        switch (self) {
            inline else => |value| writer.writeUint(@TypeOf(value), value, @bitSizeOf(@TypeOf(value))),
        }
    }
};

/// An owned slice of latents of a run-time type.
pub const DynLatents = union(LatentType) {
    u8: []u8,
    u16: []u16,
    u32: []u32,
    u64: []u64,

    pub fn init(comptime L: type, values: []L) DynLatents {
        return @unionInit(DynLatents, @tagName(LatentType.of(L)), values);
    }

    pub fn empty(latent_type: LatentType) DynLatents {
        return switch (latent_type) {
            inline else => |tag| init(tag.Type(), &.{}),
        };
    }

    /// The slice as `[]L`. The latent type must be `L`.
    pub fn get(self: DynLatents, comptime L: type) []L {
        return @field(self, @tagName(LatentType.of(L)));
    }

    pub fn latentType(self: DynLatents) LatentType {
        return std.meta.activeTag(self);
    }

    pub fn len(self: DynLatents) usize {
        return switch (self) {
            inline else => |values| values.len,
        };
    }

    pub fn exactBitSize(self: DynLatents) usize {
        return self.len() * self.latentType().bits();
    }

    pub fn deinit(self: *DynLatents, gpa: Allocator) void {
        switch (self.*) {
            inline else => |*values| {
                gpa.free(values.*);
                values.* = &.{};
            },
        }
    }

    pub fn eql(a: DynLatents, b: DynLatents) bool {
        if (a.latentType() != b.latentType()) return false;
        return switch (a) {
            inline else => |values, tag| std.mem.eql(tag.Type(), values, @field(b, @tagName(tag))),
        };
    }
};
