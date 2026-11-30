//! Human-readable descriptions of chunk metadata, for inspection tools and
//! logs.

const std = @import("std");
const number = @import("number.zig");
const ChunkMeta = @import("meta/chunk_meta.zig").ChunkMeta;
const DeltaEncoding = @import("meta/delta_encoding.zig").DeltaEncoding;
const Mode = @import("meta/mode.zig").Mode;
const LatentVarKey = @import("meta/per_latent_var.zig").LatentVarKey;
const NumberType = number.NumberType;
const Writer = std.Io.Writer;

/// Writes the mode with its parameter in terms of the number type, e.g.
/// `float_mult(base=0.01)`.
pub fn writeMode(writer: *Writer, mode: Mode, number_type: NumberType) Writer.Error!void {
    switch (mode) {
        .classic => try writer.writeAll("classic"),
        .int_mult => |base| try writer.print("int_mult(base={d})", .{base.toU64()}),
        .float_quant => |k| try writer.print("float_quant(k={d})", .{k}),
        .dict => |dict| try writer.print("dict(len={d})", .{dict.len()}),
        .float_mult => |base| switch (number_type) {
            inline .f16, .f32, .f64 => |tag| {
                const F = tag.Type();
                const value = number.fromLatentOrdered(F, base.get(number.Latent(F)));
                try writer.print("float_mult(base={d})", .{value});
            },
            else => try writer.writeAll("float_mult(invalid)"),
        },
    }
}

pub fn writeDeltaEncoding(writer: *Writer, delta: DeltaEncoding) Writer.Error!void {
    switch (delta) {
        .no_op => try writer.writeAll("none"),
        .consecutive => |c| try writer.print("consecutive(order={d})", .{c.order}),
        .lookback => |l| try writer.print("lookback(window=2^{d}, state=2^{d})", .{ l.config.window_n_log, l.config.state_n_log }),
        .conv1 => |c| try writer.print("conv1(order={d}, quantization={d})", .{ c.order, c.quantization }),
        .grid => |g| try writer.print("grid(row_len={d}, stride={d}, predictor={t})", .{ g.config.row_len, g.config.stride, g.config.predictor }),
    }
}

/// Writes a multi-line description of a chunk's metadata, each line prefixed
/// with `indent`.
pub fn writeChunkMeta(writer: *Writer, meta: *const ChunkMeta, number_type: NumberType, indent: []const u8) Writer.Error!void {
    try writer.print("{s}mode: ", .{indent});
    try writeMode(writer, meta.mode, number_type);
    try writer.print("\n{s}delta: ", .{indent});
    try writeDeltaEncoding(writer, meta.delta_encoding);
    try writer.writeByte('\n');
    for (LatentVarKey.all) |key| {
        const latent_var = meta.per_latent_var.get(key) orelse continue;
        try writer.print("{s}{t} latent: {d} bins, tANS table 2^{d}\n", .{ indent, key, latent_var.bins.len(), latent_var.ans_size_log });
    }
}
