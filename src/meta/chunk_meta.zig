//! The metadata of a chunk: its mode, its delta encoding and the bins of each
//! latent variable.
//!
//! Everything read here is untrusted. `ChunkMeta.read` returns only metadata
//! that passed `ChunkMeta.validate`, the single place where cross-field rules
//! are enforced; the decoder relies on these invariants:
//!
//! * the mode is valid for the number type (`Mode.isValidFor`);
//! * a latent variable exists exactly when the mode and delta encoding call
//!   for it, with the latent type they call for;
//! * `ans_size_log <= max_ans_bits`, every `offset_bits` fits the latent
//!   type, and the bin weights sum to the tANS table size;
//! * lookback bins start inside `[1, window_n]`;
//! * conv1 is used with latents of at most 32 bits and cannot overflow its
//!   accumulator;
//! * a grid delta appears only in the extended format version.

const std = @import("std");
const Allocator = std.mem.Allocator;
const constants = @import("../constants.zig");
const errors = @import("../errors.zig");
const number = @import("../number.zig");
const bin_mod = @import("bin.zig");
const delta_mod = @import("delta_encoding.zig");
const per_latent_var = @import("per_latent_var.zig");
const page_meta = @import("page_meta.zig");
const BitWriter = @import("../io/bit_writer.zig").BitWriter;
const Source = @import("../io/source.zig").Source;
const FormatVersion = @import("format_version.zig").FormatVersion;
const Mode = @import("mode.zig").Mode;
const Diagnostics = errors.Diagnostics;
const Reason = errors.Reason;
const NumberType = number.NumberType;
const LatentType = number.LatentType;
const Weight = constants.Weight;
const ChunkLatentVarMeta = bin_mod.ChunkLatentVarMeta;
const DeltaEncoding = delta_mod.DeltaEncoding;
const LatentVarKey = per_latent_var.LatentVarKey;
const PerLatentVar = per_latent_var.PerLatentVar;

pub const ChunkMeta = struct {
    mode: Mode,
    delta_encoding: DeltaEncoding,
    per_latent_var: PerLatentVar(ChunkLatentVarMeta),

    pub const ReadError = errors.ReadError || Allocator.Error;

    pub fn deinit(self: *ChunkMeta, gpa: Allocator) void {
        self.mode.deinit(gpa);
        for (LatentVarKey.all) |key| {
            if (self.per_latent_var.getMut(key)) |latent_var| latent_var.deinit(gpa);
        }
    }

    /// Reads and validates the metadata of a chunk of `number_type` numbers.
    pub fn read(
        gpa: Allocator,
        src: *Source,
        version: FormatVersion,
        number_type: NumberType,
        diag: ?*Diagnostics,
    ) ReadError!ChunkMeta {
        const latent_type = number_type.latentType();
        var mode = try Mode.read(gpa, src, version, latent_type, diag);
        errdefer mode.deinit(gpa);

        var reader = try src.begin(DeltaEncoding.max_read_size);
        const delta_encoding = try DeltaEncoding.read(&reader, version, diag);
        try src.end(&reader);

        var delta: ?ChunkLatentVarMeta = null;
        errdefer if (delta) |*latent_var| latent_var.deinit(gpa);
        if (delta_encoding.latentType()) |delta_type| delta = try ChunkLatentVarMeta.read(gpa, src, delta_type, diag);

        var primary = try ChunkLatentVarMeta.read(gpa, src, mode.primaryLatentType(latent_type), diag);
        errdefer primary.deinit(gpa);

        var secondary: ?ChunkLatentVarMeta = null;
        errdefer if (secondary) |*latent_var| latent_var.deinit(gpa);
        if (mode.secondaryLatentType(latent_type)) |secondary_type| secondary = try ChunkLatentVarMeta.read(gpa, src, secondary_type, diag);

        try page_meta.drainPadding(src, diag);
        const meta: ChunkMeta = .{
            .mode = mode,
            .delta_encoding = delta_encoding,
            .per_latent_var = .{ .delta = delta, .primary = primary, .secondary = secondary },
        };
        if (meta.validate(number_type, version)) |reason| return errors.corruption(diag, reason);
        return meta;
    }

    /// Writes the metadata and pads it to a whole byte.
    pub fn write(self: *const ChunkMeta, writer: *BitWriter) BitWriter.Error!void {
        try self.mode.write(writer);
        try writer.reserve(DeltaEncoding.max_read_size);
        self.delta_encoding.write(writer);
        for (LatentVarKey.all) |key| {
            if (self.per_latent_var.get(key)) |latent_var| try latent_var.write(writer);
        }
        try writer.reserve(1);
        writer.finishByte();
        try writer.flush();
    }

    /// An upper bound of the encoded size in bytes.
    pub fn maxSize(self: *const ChunkMeta) usize {
        var n_bits: usize = self.mode.maxBitSize() + DeltaEncoding.max_bit_size;
        for (LatentVarKey.all) |key| {
            if (self.per_latent_var.get(key)) |latent_var| n_bits += latent_var.exactBitSize();
        }
        return (n_bits + 7) / 8;
    }

    /// The exact size in bytes of the metadata of each page of this chunk.
    pub fn exactPageMetaSize(self: *const ChunkMeta) usize {
        var n_bits: usize = 0;
        for (LatentVarKey.all) |key| {
            if (self.per_latent_var.get(key)) |latent_var| {
                n_bits += latent_var.exactPageMetaBitSize(self.delta_encoding.forLatentVar(key));
            }
        }
        return (n_bits + 7) / 8;
    }

    /// How many numbers at the start of each page are stored as delta state
    /// rather than in the page body.
    pub fn nLatentsPerDeltaState(self: *const ChunkMeta) usize {
        return self.delta_encoding.forLatentVar(.primary).nLatentsPerState();
    }

    /// Checks every cross-field rule of the format. Returns the first
    /// violation, or null for metadata the decoder can rely on. The
    /// compressor runs the same check on what it is about to write.
    pub fn validate(self: *const ChunkMeta, number_type: NumberType, version: FormatVersion) ?Reason {
        const latent_type = number_type.latentType();
        if (!self.mode.isValidFor(number_type)) return .invalid_mode_for_type;
        if (self.delta_encoding.isExtension() and !version.isExtended()) return .unknown_delta_encoding;
        if (self.validateShape(latent_type)) |reason| return reason;
        for (LatentVarKey.all) |key| {
            if (self.per_latent_var.get(key)) |latent_var| {
                if (validateLatentVar(latent_var)) |reason| return reason;
            }
        }
        return switch (self.delta_encoding) {
            .no_op, .consecutive => null,
            .lookback => |lookback| validateLookbackBins(&self.per_latent_var.delta.?, lookback.config),
            .conv1 => |config| validateConv1(self.per_latent_var.primary.latentType(), config),
            .grid => |grid| if (grid.config.isValid()) null else .invalid_grid_config,
        };
    }

    /// The latent variables present and their types must be the ones the
    /// mode and delta encoding call for.
    fn validateShape(self: *const ChunkMeta, latent_type: LatentType) ?Reason {
        const vars = &self.per_latent_var;
        if (vars.primary.latentType() != self.mode.primaryLatentType(latent_type)) return .invalid_mode_for_type;
        const secondary_type: ?LatentType = if (vars.secondary) |*s| s.latentType() else null;
        if (secondary_type != self.mode.secondaryLatentType(latent_type)) return .invalid_mode_for_type;
        const delta_type: ?LatentType = if (vars.delta) |*d| d.latentType() else null;
        if (delta_type != self.delta_encoding.latentType()) return .invalid_lookback_config;
        switch (self.delta_encoding) {
            .consecutive => |c| if (c.order < 1 or c.order > constants.max_consecutive_delta_order) return .invalid_delta_order,
            .lookback => |l| {
                const config = l.config;
                if (config.window_n_log < 1 or config.window_n_log > constants.max_delta_lookback_window_n_log or
                    config.state_n_log > config.window_n_log) return .invalid_lookback_config;
            },
            else => {},
        }
        return null;
    }
};

fn validateLatentVar(latent_var: *const ChunkLatentVarMeta) ?Reason {
    const ans_size_log = latent_var.ans_size_log;
    if (ans_size_log > constants.max_ans_bits) return .ans_size_log_too_large;
    const table_size = @as(u64, 1) << @intCast(ans_size_log);
    const n_bins = latent_var.bins.len();
    if (n_bins > table_size or (n_bins == 1 and ans_size_log > 0)) return .ans_size_log_too_small;
    switch (latent_var.bins) {
        inline else => |bins, tag| {
            var total: u64 = 0;
            for (bins) |bin| {
                if (bin.offset_bits > @bitSizeOf(tag.Type())) return .offset_bits_too_large;
                if (bin.weight < 1) return .ans_weights_mismatch;
                total += bin.weight;
            }
            // No bins at all stand for a single state that is never used.
            if (n_bins > 0 and total != table_size) return .ans_weights_mismatch;
            if (n_bins == 0 and ans_size_log != 0) return .ans_weights_mismatch;
        },
    }
    return null;
}

/// A lookback of 0 or beyond the window is never valid; a bin that starts
/// outside `[1, window_n]` could only produce such lookbacks.
fn validateLookbackBins(latent_var: *const ChunkLatentVarMeta, config: delta_mod.LookbackConfig) ?Reason {
    const window_n = config.windowN();
    for (latent_var.bins.get(constants.DeltaLookback)) |bin| {
        if (bin.lower < 1 or bin.lower > window_n) return .invalid_lookback_bin;
    }
    return null;
}

/// Conv1 accumulates in a signed type twice as wide as the latent; the
/// weights and bias must not be able to overflow it.
pub fn validateConv1(latent_type: LatentType, config: delta_mod.Conv1Config) ?Reason {
    const conv_bits: i32 = switch (latent_type) {
        .u8 => 16,
        .u16 => 32,
        .u32 => 64,
        .u64 => return .conv1_on_64_bit,
    };
    if (config.order < 1 or config.order > constants.max_conv1_delta_order) return .invalid_conv1_config;
    const max_quantization = @min(constants.max_conv1_delta_quantization, @as(u32, @intCast(conv_bits - 1)));
    if (config.quantization > max_quantization) return .invalid_conv1_config;

    var abs_weight_sum: f64 = 0.0;
    for (config.weightSlice()) |weight| abs_weight_sum += @abs(@as(f64, @floatFromInt(weight)));
    const latent_bits: i32 = @intCast(latent_type.bits());
    const max_prediction = @abs(@as(f64, @floatFromInt(config.bias))) + std.math.ldexp(@as(f64, 1.0), latent_bits) * abs_weight_sum;
    if (!(max_prediction < std.math.ldexp(@as(f64, 1.0), conv_bits - 1))) return .invalid_conv1_config;
    return null;
}
