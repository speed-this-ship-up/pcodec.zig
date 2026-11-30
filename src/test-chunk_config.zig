//! Tests of the public declarations of `chunk_config.zig`.

const std = @import("std");
const chunk_config = @import("chunk_config.zig");
const errors = @import("errors.zig");
const ChunkConfig = chunk_config.ChunkConfig;
const PagingSpec = chunk_config.PagingSpec;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;

fn expectPages(spec: PagingSpec, n: usize, expected: []const usize) !void {
    const pages = try spec.nPerPage(gpa, n, null);
    defer gpa.free(pages);
    try std.testing.expectEqualSlices(usize, expected, pages);
}

test "PagingSpec.nPerPage makes as few equal pages as possible" {
    try expectPages(.{ .equal_pages_up_to = 100_000 }, 150_000, &.{ 75_000, 75_000 });
    try expectPages(.{ .equal_pages_up_to = 10 }, 31, &.{ 8, 8, 8, 7 });
    try expectPages(.{ .equal_pages_up_to = 10 }, 10, &.{10});
    try expectPages(.{ .equal_pages_up_to = 1 }, 3, &.{ 1, 1, 1 });
    try expectPages(.{ .equal_pages_up_to = std.math.maxInt(usize) }, 5, &.{5});
    try expectPages(.default, 0, &.{});
}

test "PagingSpec.nPerPage checks exact pages" {
    try expectPages(.{ .exact = &.{ 3, 2 } }, 5, &.{ 3, 2 });
    try expectPages(.{ .exact = &.{} }, 0, &.{});
    var diag: errors.Diagnostics = .{};
    try expectError(error.InvalidArgument, (PagingSpec{ .exact = &.{ 3, 2 } }).nPerPage(gpa, 6, &diag));
    try expectEqual(errors.Reason.invalid_paging, diag.reason);
    try expectError(error.InvalidArgument, (PagingSpec{ .exact = &.{ 5, 0 } }).nPerPage(gpa, 5, null));
    try expectError(error.InvalidArgument, (PagingSpec{ .exact = &.{ std.math.maxInt(usize), 2 } }).nPerPage(gpa, 1, null));
}

test "PagingSpec.nPerPage rejects a page size of zero instead of dividing by it" {
    try expectError(error.InvalidArgument, (PagingSpec{ .equal_pages_up_to = 0 }).nPerPage(gpa, 5, null));
    try expectError(error.InvalidArgument, (PagingSpec{ .equal_pages_up_to = 0 }).nPerPage(gpa, 0, null));
}

test "PagingSpec.nPerPage frees on allocation failure" {
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator) !void {
            allocator.free(try (PagingSpec{ .equal_pages_up_to = 4 }).nPerPage(allocator, 9, null));
            allocator.free(try (PagingSpec{ .exact = &.{ 4, 5 } }).nPerPage(allocator, 9, null));
        }
    }.run, .{});
}

fn expectInvalid(config: ChunkConfig, number_type: @import("number.zig").NumberType, reason: errors.Reason) !void {
    var diag: errors.Diagnostics = .{};
    try expectError(error.InvalidArgument, config.validate(number_type, &diag));
    try expectEqual(reason, diag.reason);
}

test "ChunkConfig.validate accepts the defaults and every in-range option" {
    const default: ChunkConfig = .{};
    try default.validate(.f64, null);
    try default.validate(.i32, null);
    try (ChunkConfig{ .compression_level = 12, .delta_spec = .{ .try_consecutive = 7 } }).validate(.u16, null);
    try (ChunkConfig{ .compression_level = 0, .delta_spec = .{ .try_conv1 = 32 }, .enable_8_bit = true }).validate(.i8, null);
    try (ChunkConfig{ .mode_spec = .{ .try_float_quant = 23 } }).validate(.f32, null);
    try (ChunkConfig{ .mode_spec = .{ .try_float_mult = 0.01 } }).validate(.f16, null);
    try (ChunkConfig{ .mode_spec = .{ .try_int_mult = 65535 } }).validate(.u16, null);
    try (ChunkConfig{ .mode_spec = .{ .try_int_mult = std.math.maxInt(u64) } }).validate(.i64, null);
    try (ChunkConfig{ .mode_spec = .try_dict, .delta_spec = .try_lookback }).validate(.u64, null);
    try (ChunkConfig{ .delta_spec = .{ .try_grid = .{ .row_len = 640, .stride = 3 } } }).validate(.u16, null);
}

test "ChunkConfig.validate rejects out-of-range levels, orders and paging" {
    try expectInvalid(.{ .compression_level = 13 }, .f32, .invalid_compression_level);
    try expectInvalid(.{ .delta_spec = .{ .try_consecutive = 8 } }, .f32, .invalid_delta_order);
    try expectInvalid(.{ .delta_spec = .{ .try_conv1 = 33 } }, .f32, .invalid_delta_order);
    try expectInvalid(.{ .delta_spec = .{ .try_conv1 = 2 } }, .f64, .conv1_on_64_bit);
    try expectInvalid(.{ .paging_spec = .{ .equal_pages_up_to = 0 } }, .f32, .invalid_paging);
    try expectInvalid(.{ .delta_spec = .{ .try_grid = .{ .row_len = 0 } } }, .u16, .invalid_grid_config);
    try expectInvalid(.{ .delta_spec = .{ .try_grid = .{ .row_len = 4, .stride = 5 } } }, .u16, .invalid_grid_config);
    try expectInvalid(.{ .delta_spec = .{ .try_grid = .{ .row_len = 1 << 25 } } }, .u16, .invalid_grid_config);
}

test "ChunkConfig.validate refuses 8-bit types unless enabled" {
    try expectInvalid(.{}, .u8, .eight_bit_disabled);
    try expectInvalid(.{}, .i8, .eight_bit_disabled);
    try (ChunkConfig{ .enable_8_bit = true }).validate(.u8, null);
}

test "ChunkConfig.validate matches modes to number types" {
    try expectInvalid(.{ .mode_spec = .{ .try_float_mult = 0.1 } }, .i32, .invalid_mode_for_type);
    try expectInvalid(.{ .mode_spec = .{ .try_float_quant = 3 } }, .u64, .invalid_mode_for_type);
    try expectInvalid(.{ .mode_spec = .{ .try_int_mult = 10 } }, .f64, .invalid_mode_for_type);
    try expectInvalid(.{ .mode_spec = .{ .try_int_mult = 0 } }, .i32, .invalid_mode_for_type);
    try expectInvalid(.{ .mode_spec = .{ .try_int_mult = 65536 } }, .u16, .invalid_mode_for_type);
    // k is a shift width: it must be rejected before any latent is split.
    for ([_]u32{ 0, 24, 32, 64, 255, std.math.maxInt(u32) }) |k| {
        try expectInvalid(.{ .mode_spec = .{ .try_float_quant = k } }, .f32, .invalid_mode_for_type);
    }
    try expectInvalid(.{ .mode_spec = .{ .try_float_quant = 53 } }, .f64, .invalid_mode_for_type);
    for ([_]f64{ 0.0, -0.0, std.math.inf(f64), std.math.nan(f64) }) |base| {
        try expectInvalid(.{ .mode_spec = .{ .try_float_mult = base } }, .f64, .invalid_mode_for_type);
    }
}
