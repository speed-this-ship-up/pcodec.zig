//! Bins and the metadata of one latent variable of a chunk.
//!
//! A bin covers the latents `[lower, lower + 2^offset_bits)`. A latent is
//! stored as the tANS symbol of its bin followed by `offset_bits` raw bits.

const std = @import("std");
const Allocator = std.mem.Allocator;
const constants = @import("../constants.zig");
const errors = @import("../errors.zig");
const number = @import("../number.zig");
const bits = @import("../bits.zig");
const BitReader = @import("../io/bit_reader.zig").BitReader;
const BitWriter = @import("../io/bit_writer.zig").BitWriter;
const Source = @import("../io/source.zig").Source;
const LatentVarDelta = @import("delta_encoding.zig").LatentVarDelta;
const Bitlen = constants.Bitlen;
const Weight = constants.Weight;
const Diagnostics = errors.Diagnostics;
const LatentType = number.LatentType;

/// Bins read or written per view.
const bin_batch_n = 128;

pub fn Bin(comptime L: type) type {
    return struct {
        /// How many of the tANS table's states belong to this bin.
        weight: Weight,
        lower: L,
        offset_bits: Bitlen,

        /// Bits one bin occupies in the chunk metadata.
        pub fn exactBitSize(ans_size_log: Bitlen) Bitlen {
            return ans_size_log + @bitSizeOf(L) + bits.bitsToEncodeOffsetBits(L);
        }

        /// The most bits a latent of this bin can cost.
        pub fn worstCaseBitsPerLatent(self: @This(), ans_size_log: Bitlen) Bitlen {
            return self.offset_bits + ans_size_log - std.math.log2_int(Weight, self.weight);
        }
    };
}

/// Bins of a run-time latent type. The slice is owned.
pub const DynBins = union(LatentType) {
    u8: []Bin(u8),
    u16: []Bin(u16),
    u32: []Bin(u32),
    u64: []Bin(u64),

    pub fn init(comptime L: type, values: []Bin(L)) DynBins {
        return @unionInit(DynBins, @tagName(LatentType.of(L)), values);
    }

    pub fn get(self: DynBins, comptime L: type) []Bin(L) {
        return @field(self, @tagName(LatentType.of(L)));
    }

    pub fn latentType(self: DynBins) LatentType {
        return std.meta.activeTag(self);
    }

    pub fn len(self: DynBins) usize {
        return switch (self) {
            inline else => |values| values.len,
        };
    }

    pub fn deinit(self: *DynBins, gpa: Allocator) void {
        switch (self.*) {
            inline else => |*values| {
                gpa.free(values.*);
                values.* = &.{};
            },
        }
    }
};

/// The metadata of one latent variable: its tANS table size and its bins.
pub const ChunkLatentVarMeta = struct {
    ans_size_log: Bitlen,
    bins: DynBins,

    pub const ReadError = errors.ReadError || Allocator.Error;

    const header_bits = constants.bits_to_encode_ans_size_log + constants.bits_to_encode_n_bins;

    pub fn deinit(self: *ChunkLatentVarMeta, gpa: Allocator) void {
        self.bins.deinit(gpa);
    }

    pub fn latentType(self: *const ChunkLatentVarMeta) LatentType {
        return self.bins.latentType();
    }

    pub fn read(gpa: Allocator, src: *Source, latent_type: LatentType, diag: ?*Diagnostics) ReadError!ChunkLatentVarMeta {
        var reader = try src.begin((header_bits + 7) / 8 + constants.overshoot_padding);
        const ans_size_log = reader.readUint(Bitlen, constants.bits_to_encode_ans_size_log);
        const n_bins = reader.readUint(u32, constants.bits_to_encode_n_bins);
        try src.end(&reader);

        if (ans_size_log > constants.max_ans_bits) return errors.corruption(diag, .ans_size_log_too_large);
        // A table needs a state per bin, and a single bin needs no table.
        if ((@as(u32, 1) << @intCast(ans_size_log)) < n_bins or (n_bins == 1 and ans_size_log > 0)) {
            return errors.corruption(diag, .ans_size_log_too_small);
        }
        switch (latent_type) {
            inline else => |tag| {
                const bins = try readBins(tag.Type(), gpa, src, ans_size_log, n_bins, diag);
                return .{ .ans_size_log = ans_size_log, .bins = .init(tag.Type(), bins) };
            },
        }
    }

    pub fn write(self: *const ChunkLatentVarMeta, writer: *BitWriter) BitWriter.Error!void {
        try writer.reserve((header_bits + 7) / 8 + 1);
        writer.writeUint(Bitlen, self.ans_size_log, constants.bits_to_encode_ans_size_log);
        writer.writeUint(u32, @intCast(self.bins.len()), constants.bits_to_encode_n_bins);
        switch (self.bins) {
            inline else => |values, tag| try writeBins(tag.Type(), values, self.ans_size_log, writer),
        }
    }

    /// The exact size of this metadata in bits.
    pub fn exactBitSize(self: *const ChunkLatentVarMeta) usize {
        const per_bin: usize = switch (self.bins) {
            inline else => |_, tag| Bin(tag.Type()).exactBitSize(self.ans_size_log),
        };
        return header_bits + self.bins.len() * per_bin;
    }

    /// The exact size in bits of this variable's share of a page's metadata:
    /// the delta state and the final tANS states.
    pub fn exactPageMetaBitSize(self: *const ChunkLatentVarMeta, delta: LatentVarDelta) usize {
        return @as(usize, self.ans_size_log) * constants.ans_interleaving +
            @as(usize, self.latentType().bits()) * delta.nLatentsPerState();
    }
};

/// Reads `n_bins` bins. The list grows with the bins actually read, so a
/// truncated stream cannot make it allocate for bins that are not there.
fn readBins(
    comptime L: type,
    gpa: Allocator,
    src: *Source,
    ans_size_log: Bitlen,
    n_bins: usize,
    diag: ?*Diagnostics,
) ChunkLatentVarMeta.ReadError![]Bin(L) {
    const bin_bits = Bin(L).exactBitSize(ans_size_log);
    if (n_bins <= bin_batch_n) {
        const view_len = (n_bins * bin_bits + 7) / 8 + 1 + constants.overshoot_padding;
        var reader = try src.begin(view_len);
        // A partially consumed byte may precede the bins.
        try reader.checkAvailable(n_bins * bin_bits);
        const out = try gpa.alloc(Bin(L), n_bins);
        errdefer gpa.free(out);
        for (out) |*dst| {
            const weight = reader.readUint(Weight, ans_size_log) + 1;
            const lower = reader.readUint(L, @bitSizeOf(L));
            const offset_bits = reader.readUint(Bitlen, bits.bitsToEncodeOffsetBits(L));
            if (offset_bits > @bitSizeOf(L)) return errors.corruption(diag, .offset_bits_too_large);
            dst.* = .{ .weight = weight, .lower = lower, .offset_bits = offset_bits };
        }
        try src.end(&reader);
        return out;
    }
    var list: std.ArrayList(Bin(L)) = .empty;
    errdefer list.deinit(gpa);
    while (list.items.len < n_bins) {
        const batch_n: usize = @min(bin_batch_n, n_bins - list.items.len);
        const view_len = (batch_n * bin_bits + 7) / 8 + 1 + constants.overshoot_padding;
        var reader = try src.begin(view_len);
        // A partially consumed byte may precede the bins.
        try reader.checkAvailable(batch_n * bin_bits);
        try list.ensureUnusedCapacity(gpa, batch_n);
        for (0..batch_n) |_| {
            const weight = reader.readUint(Weight, ans_size_log) + 1;
            const lower = reader.readUint(L, @bitSizeOf(L));
            const offset_bits = reader.readUint(Bitlen, bits.bitsToEncodeOffsetBits(L));
            if (offset_bits > @bitSizeOf(L)) return errors.corruption(diag, .offset_bits_too_large);
            list.appendAssumeCapacity(.{ .weight = weight, .lower = lower, .offset_bits = offset_bits });
        }
        try src.end(&reader);
    }
    return list.toOwnedSlice(gpa);
}

fn writeBins(comptime L: type, values: []const Bin(L), ans_size_log: Bitlen, writer: *BitWriter) BitWriter.Error!void {
    const bytes_per_bin = (Bin(L).exactBitSize(ans_size_log) + 7) / 8;
    var start: usize = 0;
    while (start < values.len) : (start += bin_batch_n) {
        const batch = values[start..@min(start + bin_batch_n, values.len)];
        try writer.reserve(batch.len * bytes_per_bin + 1);
        for (batch) |bin| {
            writer.writeUint(Weight, bin.weight - 1, ans_size_log);
            writer.writeUint(L, bin.lower, @bitSizeOf(L));
            writer.writeUint(Bitlen, bin.offset_bits, bits.bitsToEncodeOffsetBits(L));
        }
    }
}

/// Whether a page of this variable has an empty body: no bins, or one bin
/// that needs no offset bits.
pub fn areTrivial(comptime L: type, values: []const Bin(L)) bool {
    return values.len == 0 or (values.len == 1 and values[0].offset_bits == 0);
}

pub fn maxOffsetBits(comptime L: type, values: []const Bin(L)) Bitlen {
    var max: Bitlen = 0;
    for (values) |bin| max = @max(max, bin.offset_bits);
    return max;
}

/// Exact `log2(w)` lookup table for `w in 1..256`: eliminates libm `log2`
/// calls in `avgBitsPerLatent` and `choose.estimateVar` while remaining
/// bit-identical to `@log2(@as(f64, @floatFromInt(w)))`.
const log2_u16_lut: [257]f64 = blk: {
    @setEvalBranchQuota(10_000);
    var table: [257]f64 = undefined;
    table[0] = 0.0;
    for (1..257) |w| table[w] = @log2(@as(f64, @floatFromInt(w)));
    break :blk table;
};

pub inline fn exactLog2Weight(weight: Weight) f64 {
    if (weight < log2_u16_lut.len) return log2_u16_lut[weight];
    return @log2(@as(f64, @floatFromInt(weight)));
}

/// The expected bits per latent under the bins' own distribution.
pub fn avgBitsPerLatent(comptime L: type, values: []const Bin(L), ans_size_log: Bitlen) f64 {
    const inv_total_weight: f64 = 1.0 / @as(f64, @floatFromInt(@as(u64, 1) << @intCast(ans_size_log)));
    const log_f: f64 = @floatFromInt(ans_size_log);
    var sum: f64 = 0.0;
    for (values) |bin| {
        const weight: f64 = @floatFromInt(bin.weight);
        const ans_bits = log_f - exactLog2Weight(bin.weight);
        sum += (ans_bits + @as(f64, @floatFromInt(bin.offset_bits))) * weight;
    }
    return sum * inv_total_weight;
}
