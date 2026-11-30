//! Tests of `input.zig`: the .npy header, CSV columns, byte order.

const std = @import("std");
const builtin = @import("builtin");
const input = @import("input.zig");
const expectEqual = std.testing.expectEqual;
const gpa = std.testing.allocator;

fn header(text: []const u8) !input.NpyHeader {
    var problem: input.Problem = .{};
    return input.parseNpyHeader(text, &problem);
}

/// The message of the header's failure, kept in `problem`.
fn headerProblem(text: []const u8, problem: *input.Problem) ![]const u8 {
    try std.testing.expectError(error.BadInput, input.parseNpyHeader(text, problem));
    return problem.message;
}

test "the .npy header gives the type, the byte order and the count" {
    const plain = try header("{'descr': '<f8', 'fortran_order': False, 'shape': (3, 4), }          \n");
    try expectEqual(@import("pcodec").NumberType.f64, plain.number_type);
    try expectEqual(std.builtin.Endian.little, plain.endian);
    try expectEqual(@as(u64, 12), plain.count);
    const big = try header("{\"descr\":\">i2\",\"fortran_order\":True,\"shape\":(7,)}");
    try expectEqual(@import("pcodec").NumberType.i16, big.number_type);
    try expectEqual(std.builtin.Endian.big, big.endian);
    try expectEqual(@as(u64, 7), big.count);
    try expectEqual(@as(u64, 1), (try header("{'descr': '|u1', 'fortran_order': False, 'shape': ()}")).count);
    try expectEqual(@as(u64, 0), (try header("{'descr': '<u4', 'fortran_order': False, 'shape': (5, 0)}")).count);
    try expectEqual(@as(u64, 6), (try header("{'descr': '<i8', 'fortran_order': False, 'shape': (2L, 3L)}")).count);

    var problem: input.Problem = .{};
    try std.testing.expect(std.mem.indexOf(u8, try headerProblem("{'descr': '|b1', 'fortran_order': False, 'shape': (3,)}", &problem), "not supported") != null);
    try std.testing.expect(std.mem.indexOf(u8, try headerProblem("{'descr': '<c16', 'fortran_order': False, 'shape': (3,)}", &problem), "not supported") != null);
    try std.testing.expect(std.mem.indexOf(u8, try headerProblem("{'descr': [('a', '<f8')], 'fortran_order': False, 'shape': (3,)}", &problem), "structured") != null);
    _ = try headerProblem("{'descr': '<f8', 'shape': (3,)}", &problem);
    _ = try headerProblem("{'descr': '<f8', 'fortran_order': False, 'shape': (99999999999, 99999999999)}", &problem);
    _ = try headerProblem("{'descr': '<f8', 'fortran_order': False, 'shape': (3,), 'extra': 1}", &problem);
    _ = try headerProblem("[1, 2]", &problem);
}

test "a whole .npy file reads through its header" {
    const head = "{'descr': '<u2', 'fortran_order': False, 'shape': (3,), }";
    var bytes: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try writer.writeAll("\x93NUMPY\x01\x00");
    try writer.writeInt(u16, head.len, .little);
    try writer.writeAll(head);
    try writer.writeAll(&.{ 1, 0, 2, 0, 0, 1 });
    var reader: std.Io.Reader = .fixed(writer.buffered());
    var problem: input.Problem = .{};
    const npy = try input.readNpyHeader(&reader, &problem);
    var numbers: input.Numbers(u16) = .{ .reader = &reader, .kind = .{ .npy = .{ .endian = npy.endian, .remaining = npy.count } } };
    var nums: [8]u16 = undefined;
    try expectEqual(@as(usize, 3), try numbers.read(&nums));
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 256 }, nums[0..3]);

    // Fewer numbers than the shape, or more: both are errors.
    var short: std.Io.Reader = .fixed(&.{ 1, 0 });
    numbers = .{ .reader = &short, .kind = .{ .npy = .{ .endian = .little, .remaining = 3 } } };
    try std.testing.expectError(error.BadInput, numbers.read(&nums));
    var long: std.Io.Reader = .fixed(&.{ 1, 0, 2, 0 });
    numbers = .{ .reader = &long, .kind = .{ .npy = .{ .endian = .little, .remaining = 1 } } };
    try std.testing.expectError(error.BadInput, numbers.read(&nums));
    // Big-endian values come out native.
    var swapped: std.Io.Reader = .fixed(&.{ 1, 2 });
    numbers = .{ .reader = &swapped, .kind = .{ .npy = .{ .endian = .big, .remaining = 1 } } };
    try expectEqual(@as(usize, 1), try numbers.read(&nums));
    try expectEqual(@as(u16, 0x0102), nums[0]);
}

fn column(comptime T: type, text: []const u8, which: @import("args.zig").Column, delimiter: u8, chunk: usize) ![]T {
    var reader: std.Io.Reader = .fixed(text);
    var numbers: input.Numbers(T) = .{ .reader = &reader, .kind = .{ .csv = .{ .reader = &reader, .gpa = gpa, .delimiter = delimiter, .column = which } } };
    defer numbers.deinit();
    var all: std.ArrayList(T) = .empty;
    errdefer all.deinit(gpa);
    const buffer = try gpa.alloc(T, chunk);
    defer gpa.free(buffer);
    while (true) {
        const n = try numbers.read(buffer);
        try all.appendSlice(gpa, buffer[0..n]);
        if (n < buffer.len) break;
    }
    return all.toOwnedSlice(gpa);
}

fn columnProblem(comptime T: type, text: []const u8, which: @import("args.zig").Column) ![]const u8 {
    var reader: std.Io.Reader = .fixed(text);
    var numbers: input.Numbers(T) = .{ .reader = &reader, .kind = .{ .csv = .{ .reader = &reader, .gpa = gpa, .delimiter = ',', .column = which } } };
    defer numbers.deinit();
    var buffer: [16]T = undefined;
    while (true) {
        const n = numbers.read(&buffer) catch |err| {
            try expectEqual(error.BadInput, err);
            return gpa.dupe(u8, numbers.problem.message);
        };
        if (n < buffer.len) return error.TestExpectedError;
    }
}

test "a CSV column by number or by name, with or without a header" {
    const text = "time,value,note\n1,2.5,a\n2,-3e2,\"b, c\"\r\n3, 7 ,\"say \"\"hi\"\"\"\n";
    for ([_]usize{ 1, 2, 100 }) |chunk| {
        const by_name = try column(f64, text, .{ .name = "value" }, ',', chunk);
        defer gpa.free(by_name);
        try std.testing.expectEqualSlices(f64, &.{ 2.5, -300.0, 7.0 }, by_name);
        const by_index = try column(i32, text, .{ .index = 0 }, ',', chunk);
        defer gpa.free(by_index);
        try std.testing.expectEqualSlices(i32, &.{ 1, 2, 3 }, by_index);
    }
    // No header: the first record is a number; tabs; no final line break.
    const plain = try column(u8, "5\t1\n6\t2\n7\t3", .{ .index = 1 }, '\t', 2);
    defer gpa.free(plain);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, plain);
    const empty = try column(f32, "", .{ .index = 0 }, ',', 4);
    defer gpa.free(empty);
    try expectEqual(@as(usize, 0), empty.len);
    const only_header = try column(f32, "a,b\n", .{ .name = "b" }, ',', 4);
    defer gpa.free(only_header);
    try expectEqual(@as(usize, 0), only_header.len);
    const special = try column(f32, "x\ninf\n-nan\n1e-3\n", .{ .index = 0 }, ',', 4);
    defer gpa.free(special);
    try std.testing.expect(std.math.isInf(special[0]) and std.math.isNan(special[1]) and special[2] == 1e-3);
}

test "a CSV field that is not a number says which record" {
    const cases = .{
        .{ "a\n1\n2.5\n", "record 3: '2.5' is not a i32" },
        .{ "1\n\n2\n", "record 2: '' is not a i32" },
        .{ "1\n1_000\n", "record 2: '1_000' is not a i32" },
        .{ "1\n99999999999\n", "record 2: '99999999999' is not a i32" },
        .{ "1,2\n3\n", "record 2 has 1 field(s), no column 1" },
        .{ "1\n\"2\n", "record 2: a quote is not closed" },
    };
    inline for (cases, 0..) |case, i| {
        const message = try columnProblem(i32, case[0], .{ .index = if (i == 4) 1 else 0 });
        defer gpa.free(message);
        try std.testing.expectEqualStrings(case[1], message);
    }
    const missing = try columnProblem(i32, "a,b\n1,2\n", .{ .name = "c" });
    defer gpa.free(missing);
    try std.testing.expectEqualStrings("no column named 'c' in the header", missing);
}

test "raw numbers are little-endian on every machine" {
    var reader: std.Io.Reader = .fixed(&.{ 0x34, 0x12, 0x78, 0x56 });
    var numbers: input.Numbers(u16) = .{ .reader = &reader, .kind = .raw };
    var nums: [4]u16 = undefined;
    try expectEqual(@as(usize, 2), try numbers.read(&nums));
    try std.testing.expectEqualSlices(u16, &.{ 0x1234, 0x5678 }, nums[0..2]);
    input.toLittleEndian(u16, nums[0..2]);
    try std.testing.expectEqualSlices(u8, &.{ 0x34, 0x12, 0x78, 0x56 }, std.mem.sliceAsBytes(nums[0..2]));
    var ragged: std.Io.Reader = .fixed(&.{ 1, 2, 3 });
    numbers = .{ .reader = &ragged, .kind = .raw };
    try std.testing.expectError(error.BadInput, numbers.read(&nums));
}
