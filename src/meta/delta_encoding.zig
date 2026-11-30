//! How the latents of a chunk are delta encoded.
//!
//! Delta encoding always applies to the primary latent variable and, when the
//! encoding says so, to the secondary one. The lookback encoding adds a latent
//! variable of its own (the lookbacks), which is never delta encoded.

const std = @import("std");
const constants = @import("../constants.zig");
const errors = @import("../errors.zig");
const number = @import("../number.zig");
const BitReader = @import("../io/bit_reader.zig").BitReader;
const BitWriter = @import("../io/bit_writer.zig").BitWriter;
const FormatVersion = @import("format_version.zig").FormatVersion;
const LatentVarKey = @import("per_latent_var.zig").LatentVarKey;
const Bitlen = constants.Bitlen;
const Diagnostics = errors.Diagnostics;
const LatentType = number.LatentType;

pub const LookbackConfig = struct {
    /// log2 of the count of latents stored raw at the start of each page.
    state_n_log: Bitlen,
    /// log2 of how far back a lookback may reach.
    window_n_log: Bitlen,

    pub fn stateN(self: LookbackConfig) usize {
        return @as(usize, 1) << @intCast(self.state_n_log);
    }

    pub fn windowN(self: LookbackConfig) usize {
        return @as(usize, 1) << @intCast(self.window_n_log);
    }
};

/// A latent is predicted as
/// `max(0, bias + sum(weights[j] * previous[j])) >> quantization`.
pub const Conv1Config = struct {
    quantization: Bitlen,
    bias: i64,
    /// Count of weights in use.
    order: u8,
    weights: [constants.max_conv1_delta_order]i32 = @splat(0),

    pub fn weightSlice(self: *const Conv1Config) []const i32 {
        return self.weights[0..self.order];
    }
};

/// Extension: prediction from the left, upper and upper-left neighbours of a
/// row-major grid. See `docs/format-extensions.md`.
pub const GridConfig = struct {
    /// Count of latents per row, i.e. the distance to the upper neighbour.
    row_len: u32,
    /// Distance to the left neighbour: the count of interleaved channels.
    stride: u32,
    predictor: Predictor,

    pub const Predictor = enum(u2) {
        /// `left + up - up_left`.
        plane = 0,
        /// The median edge detector of LOCO-I: the median of `left`, `up`
        /// and `left + up - up_left`.
        med = 1,
    };

    pub const max_row_len: u32 = 1 << bits_to_encode_row_len;
    pub const max_stride: u32 = 1 << bits_to_encode_stride;
    const bits_to_encode_row_len = 24;
    const bits_to_encode_stride = 8;
    const bits_to_encode_predictor = 2;

    pub fn isValid(self: GridConfig) bool {
        return self.stride >= 1 and self.stride <= max_stride and
            self.row_len >= self.stride and self.row_len <= max_row_len;
    }

    /// The farthest a prediction reaches back.
    pub fn reach(self: GridConfig) usize {
        return @as(usize, self.row_len) + self.stride;
    }
};

/// The delta encoding of one latent variable.
pub const LatentVarDelta = union(enum) {
    no_op,
    /// The order.
    consecutive: usize,
    lookback: LookbackConfig,
    conv1: Conv1Config,
    grid: GridConfig,

    /// How many latents are stored raw at the start of each page.
    pub fn nLatentsPerState(self: LatentVarDelta) usize {
        return switch (self) {
            .no_op, .grid => 0,
            .consecutive => |order| order,
            .lookback => |config| config.stateN(),
            .conv1 => |config| config.order,
        };
    }
};

pub const DeltaEncoding = union(enum) {
    no_op,
    consecutive: Consecutive,
    lookback: Lookback,
    conv1: Conv1Config,
    grid: Grid,

    pub const Consecutive = struct { order: u8, secondary_uses_delta: bool = false };
    pub const Lookback = struct { config: LookbackConfig, secondary_uses_delta: bool = false };
    pub const Grid = struct { config: GridConfig, secondary_uses_delta: bool = false };

    /// Bits of the largest encoding, a conv1 of the maximum order.
    pub const max_bit_size: usize = constants.bits_to_encode_delta_encoding_variant +
        constants.bits_to_encode_delta_conv_quantization + constants.bits_to_encode_delta_conv_n_weights +
        64 + constants.max_conv1_delta_order * 32;
    /// Bytes a reader needs to parse any delta encoding.
    pub const max_read_size = (max_bit_size + 7) / 8 + constants.overshoot_padding;

    /// The variant of the grid extension, taken from the top of the reserved
    /// range so that it stays clear of future variants of the base format.
    const grid_variant = 15;

    pub const ReadError = error{ InsufficientData, Corruption };

    /// Reads a delta encoding. The reader must be readable for
    /// `max_read_size` bytes.
    pub fn read(reader: *BitReader, version: FormatVersion, diag: ?*Diagnostics) ReadError!DeltaEncoding {
        if (!version.supportsDeltaVariants()) return readPreV3(reader);
        const variant = reader.readUint(u32, constants.bits_to_encode_delta_encoding_variant);
        return switch (variant) {
            0 => .no_op,
            1 => readConsecutive(reader, diag),
            2 => readLookback(reader, diag),
            3 => readConv1(reader),
            grid_variant => if (version.isExtended()) readGrid(reader, diag) else corruptAt(reader, diag, .unknown_delta_encoding),
            else => corruptAt(reader, diag, .unknown_delta_encoding),
        };
    }

    fn readPreV3(reader: *BitReader) DeltaEncoding {
        const order = reader.readUint(u8, constants.bits_to_encode_delta_encoding_order);
        return if (order == 0) .no_op else .{ .consecutive = .{ .order = order } };
    }

    fn readConsecutive(reader: *BitReader, diag: ?*Diagnostics) ReadError!DeltaEncoding {
        const order = reader.readUint(u8, constants.bits_to_encode_delta_encoding_order);
        if (order == 0) return corruptAt(reader, diag, .invalid_delta_order);
        return .{ .consecutive = .{ .order = order, .secondary_uses_delta = reader.readBool() } };
    }

    fn readLookback(reader: *BitReader, diag: ?*Diagnostics) ReadError!DeltaEncoding {
        const window_n_log = 1 + reader.readUint(Bitlen, constants.bits_to_encode_delta_lookback_window_n_log);
        const state_n_log = reader.readUint(Bitlen, constants.bits_to_encode_delta_lookback_state_n_log);
        // The window buffer is sized from this, so an oversized value is an
        // allocation the data has not earned.
        if (window_n_log > constants.max_delta_lookback_window_n_log or state_n_log > window_n_log) {
            return corruptAt(reader, diag, .invalid_lookback_config);
        }
        return .{ .lookback = .{
            .config = .{ .window_n_log = window_n_log, .state_n_log = state_n_log },
            .secondary_uses_delta = reader.readBool(),
        } };
    }

    fn readConv1(reader: *BitReader) DeltaEncoding {
        var config: Conv1Config = .{
            .quantization = reader.readUint(Bitlen, constants.bits_to_encode_delta_conv_quantization),
            .bias = number.fromLatentOrdered(i64, reader.readUint(u64, 64)),
            .order = 1 + reader.readUint(u8, constants.bits_to_encode_delta_conv_n_weights),
        };
        for (config.weights[0..config.order]) |*weight| {
            weight.* = number.fromLatentOrdered(i32, reader.readUint(u32, 32));
        }
        return .{ .conv1 = config };
    }

    fn readGrid(reader: *BitReader, diag: ?*Diagnostics) ReadError!DeltaEncoding {
        const row_len = 1 + reader.readUint(u32, GridConfig.bits_to_encode_row_len);
        const stride = 1 + reader.readUint(u32, GridConfig.bits_to_encode_stride);
        const predictor = reader.readUint(u32, GridConfig.bits_to_encode_predictor);
        const secondary_uses_delta = reader.readBool();
        if (predictor > 1 or stride > row_len) return corruptAt(reader, diag, .invalid_grid_config);
        return .{ .grid = .{
            .config = .{ .row_len = row_len, .stride = stride, .predictor = @fromBackingInt(@intCast(predictor)) },
            .secondary_uses_delta = secondary_uses_delta,
        } };
    }

    /// Writes the encoding. `max_read_size` bytes must be reserved.
    pub fn write(self: DeltaEncoding, writer: *BitWriter) void {
        writer.writeUint(u32, self.variantCode(), constants.bits_to_encode_delta_encoding_variant);
        switch (self) {
            .no_op => {},
            .consecutive => |c| {
                writer.writeUint(u8, c.order, constants.bits_to_encode_delta_encoding_order);
                writer.writeBool(c.secondary_uses_delta);
            },
            .lookback => |l| {
                writer.writeUint(Bitlen, l.config.window_n_log - 1, constants.bits_to_encode_delta_lookback_window_n_log);
                writer.writeUint(Bitlen, l.config.state_n_log, constants.bits_to_encode_delta_lookback_state_n_log);
                writer.writeBool(l.secondary_uses_delta);
            },
            .conv1 => |config| {
                writer.writeUint(Bitlen, config.quantization, constants.bits_to_encode_delta_conv_quantization);
                writer.writeUint(u64, number.toLatentOrdered(i64, config.bias), 64);
                writer.writeUint(u8, config.order - 1, constants.bits_to_encode_delta_conv_n_weights);
                for (config.weightSlice()) |weight| writer.writeUint(u32, number.toLatentOrdered(i32, weight), 32);
            },
            .grid => |g| {
                writer.writeUint(u32, g.config.row_len - 1, GridConfig.bits_to_encode_row_len);
                writer.writeUint(u32, g.config.stride - 1, GridConfig.bits_to_encode_stride);
                writer.writeUint(u32, @backingInt(g.config.predictor), GridConfig.bits_to_encode_predictor);
                writer.writeBool(g.secondary_uses_delta);
            },
        }
    }

    fn variantCode(self: DeltaEncoding) u32 {
        return switch (self) {
            .no_op => 0,
            .consecutive => 1,
            .lookback => 2,
            .conv1 => 3,
            .grid => grid_variant,
        };
    }

    /// Whether writing this encoding requires the extended format version.
    pub fn isExtension(self: DeltaEncoding) bool {
        return self == .grid;
    }

    /// The type of the delta latent variable, if the encoding has one.
    pub fn latentType(self: DeltaEncoding) ?LatentType {
        return switch (self) {
            .lookback => .u32,
            else => null,
        };
    }

    /// The delta encoding of one latent variable. The delta latent variable
    /// itself is never delta encoded.
    pub fn forLatentVar(self: DeltaEncoding, key: LatentVarKey) LatentVarDelta {
        if (key == .delta) return .no_op;
        const is_primary = key == .primary;
        return switch (self) {
            .no_op => .no_op,
            .consecutive => |c| if (is_primary or c.secondary_uses_delta) .{ .consecutive = c.order } else .no_op,
            .lookback => |l| if (is_primary or l.secondary_uses_delta) .{ .lookback = l.config } else .no_op,
            .conv1 => |config| if (is_primary) .{ .conv1 = config } else .no_op,
            .grid => |g| if (is_primary or g.secondary_uses_delta) .{ .grid = g.config } else .no_op,
        };
    }
};

/// Reports `reason` unless the reader already ran past the data, in which
/// case the data is merely incomplete.
fn corruptAt(reader: *const BitReader, diag: ?*Diagnostics, reason: errors.Reason) DeltaEncoding.ReadError {
    reader.checkInBounds() catch return error.InsufficientData;
    return errors.corruptionAt(diag, reason, reader.byteOffset());
}
