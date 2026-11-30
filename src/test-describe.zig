//! Tests of the public declarations of `describe.zig`.

const std = @import("std");
const describe = @import("describe.zig");
const pcodec = @import("root.zig");
const Mode = pcodec.Mode;
const DeltaEncoding = pcodec.DeltaEncoding;
const gpa = std.testing.allocator;

fn expectMode(expected: []const u8, mode: Mode, number_type: pcodec.NumberType) !void {
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try describe.writeMode(&writer, mode, number_type);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

fn expectDelta(expected: []const u8, delta: DeltaEncoding) !void {
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try describe.writeDeltaEncoding(&writer, delta);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "writeMode names every mode with its parameter" {
    try expectMode("classic", .classic, .i32);
    try expectMode("int_mult(base=100)", .{ .int_mult = .init(u32, 100) }, .i32);
    try expectMode("float_quant(k=29)", .{ .float_quant = 29 }, .f64);
    try expectMode("float_mult(base=0.25)", .{ .float_mult = .init(u64, pcodec.number.toLatentOrdered(f64, 0.25)) }, .f64);
    try expectMode("float_mult(invalid)", .{ .float_mult = .init(u32, 7) }, .u32);
    var values = [_]u16{ 1, 2, 3 };
    try expectMode("dict(len=3)", .{ .dict = .init(u16, &values) }, .i16);
}

test "writeDeltaEncoding names every encoding" {
    try expectDelta("none", .no_op);
    try expectDelta("consecutive(order=3)", .{ .consecutive = .{ .order = 3 } });
    try expectDelta("lookback(window=2^15, state=2^0)", .{ .lookback = .{ .config = .{ .window_n_log = 15, .state_n_log = 0 } } });
    try expectDelta("conv1(order=2, quantization=7)", .{ .conv1 = .{ .quantization = 7, .bias = 0, .order = 2 } });
    try expectDelta("grid(row_len=640, stride=3, predictor=med)", .{ .grid = .{ .config = .{ .row_len = 640, .stride = 3, .predictor = .med } } });
}

test "writeMode reports a full destination" {
    var buffer: [3]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try std.testing.expectError(error.WriteFailed, describe.writeMode(&writer, .classic, .i32));
}

test "writeChunkMeta lists the latent variables of a real chunk" {
    var nums: [300]f32 = undefined;
    for (&nums, 0..) |*num, i| num.* = @as(f32, @floatFromInt(i)) * 0.25;
    const file: pcodec.wrapped.FileCompressor = .init(.{});
    var chunk = try file.chunkCompressor(f32, gpa, &nums, &.{ .mode_spec = .{ .try_float_mult = 0.25 }, .delta_spec = .try_lookback }, null);
    defer chunk.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try describe.writeChunkMeta(&out.writer, chunk.meta(), .f32, "  ");
    const text = out.written();
    try std.testing.expect(std.mem.startsWith(u8, text, "  mode: float_mult(base=0.25)\n  delta: lookback("));
    try std.testing.expect(std.mem.indexOf(u8, text, "  delta latent: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  primary latent: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  secondary latent: ") != null);
}
