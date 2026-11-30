//! Tests of the public declarations of `args.zig`.

const std = @import("std");
const args = @import("args.zig");
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn expectUsageError(argv: []const []const u8, message: []const u8) !void {
    var problem: args.Problem = .{};
    try std.testing.expectError(error.InvalidUsage, args.parse(argv, &problem));
    try expectEqualStrings(message, problem.message);
}

test "parseDecimal accepts digits only" {
    try expectEqual(@as(?u64, 0), args.parseDecimal("0"));
    try expectEqual(@as(?u64, 262144), args.parseDecimal("262144"));
    try expectEqual(@as(?u64, std.math.maxInt(u64)), args.parseDecimal("18446744073709551615"));
    try expectEqual(@as(?u64, null), args.parseDecimal("18446744073709551616"));
    for ([_][]const u8{ "", "+1", "-1", "1_000", " 1", "1 ", "0x10", "1e3", "１" }) |text| {
        try expectEqual(@as(?u64, null), args.parseDecimal(text));
    }
}

test "parseModeSpec parses every mode and rejects malformed ones" {
    try expectEqual(@as(?@TypeOf(args.parseModeSpec("auto").?), .auto), args.parseModeSpec("auto"));
    try std.testing.expect(args.parseModeSpec("classic").? == .classic);
    try std.testing.expect(args.parseModeSpec("dict").? == .try_dict);
    try expectEqual(@as(u64, 100), args.parseModeSpec("imult:100").?.try_int_mult);
    try expectEqual(@as(f64, 0.01), args.parseModeSpec("fmult:0.01").?.try_float_mult);
    try expectEqual(@as(u32, 29), args.parseModeSpec("fquant:29").?.try_float_quant);
    for ([_][]const u8{ "", "Auto", "imult", "imult:", "imult:-1", "imult:1_0", "fmult:1_0.0", "fmult:x", "fquant:4294967296", "zstd:3" }) |text| {
        try std.testing.expect(args.parseModeSpec(text) == null);
    }
}

test "parseDeltaSpec parses every encoding and rejects malformed ones" {
    try std.testing.expect(args.parseDeltaSpec("auto").? == .auto);
    try std.testing.expect(args.parseDeltaSpec("none").? == .no_op);
    try std.testing.expect(args.parseDeltaSpec("lookback").? == .try_lookback);
    try expectEqual(@as(usize, 3), args.parseDeltaSpec("consec:3").?.try_consecutive);
    try expectEqual(@as(usize, 6), args.parseDeltaSpec("conv1:6").?.try_conv1);
    const plain = args.parseDeltaSpec("grid:640").?.try_grid;
    try expectEqual(@as(u32, 640), plain.row_len);
    try expectEqual(@as(u32, 1), plain.stride);
    try std.testing.expect(plain.predictor == null);
    const full = args.parseDeltaSpec("grid:1920:3:med").?.try_grid;
    try expectEqual(@as(u32, 3), full.stride);
    try std.testing.expect(full.predictor.? == .med);
    for ([_][]const u8{ "", "consec", "consec:", "consec:1:2", "conv1:x", "grid", "grid:", "grid:4:", "grid:4:1:paeth", "grid:4:1:med:x", "grid:4294967296" }) |text| {
        try std.testing.expect(args.parseDeltaSpec(text) == null);
    }
}

test "parseBinSpec knows both strategies and nothing else" {
    try std.testing.expect(args.parseBinSpec("cost-balanced").? == .cost_balanced);
    try std.testing.expect(args.parseBinSpec("equal-count").? == .equal_count);
    for ([_][]const u8{ "", "equal_count", "Equal-Count", "equal-count ", "cost" }) |text| {
        try std.testing.expect(args.parseBinSpec(text) == null);
    }
}

test "parse compress takes the bin strategy" {
    var problem: args.Problem = .{};
    const by_default = (try args.parse(&.{ "compress", "--dtype", "u16", "in.bin", "out.pco" }, &problem)).compress;
    try std.testing.expect(by_default.config.bin_spec == .cost_balanced);
    const reference = (try args.parse(&.{ "compress", "--dtype", "u16", "--bins", "equal-count", "in.bin", "out.pco" }, &problem)).compress;
    try std.testing.expect(reference.config.bin_spec == .equal_count);
    try expectUsageError(&.{ "compress", "--dtype", "u16", "--bins", "widest", "in.bin", "out.pco" }, "invalid bins");
}

test "parse compress with defaults and with every option" {
    var problem: args.Problem = .{};
    const minimal = (try args.parse(&.{ "compress", "--dtype", "f32", "in.bin", "out.pco" }, &problem)).compress;
    try expectEqual(@as(?@import("pcodec").NumberType, .f32), minimal.number_type);
    try expectEqual(@as(usize, 8), minimal.config.compression_level);
    try expectEqual(@as(usize, 262144), minimal.chunk_n);
    try expectEqual(@as(usize, 1), minimal.threads);
    try std.testing.expect(!minimal.checksum);
    try expectEqualStrings("in.bin", minimal.input);
    try expectEqualStrings("out.pco", minimal.output);

    const full = (try args.parse(&.{ "compress", "in", "--level", "12", "--mode", "classic", "--checksum", "--delta", "consec:2", "--chunk-n", "1000", "--threads", "4", "out", "--dtype", "i64" }, &problem)).compress;
    try expectEqual(@as(usize, 12), full.config.compression_level);
    try std.testing.expect(full.config.mode_spec == .classic);
    try expectEqual(@as(usize, 2), full.config.delta_spec.try_consecutive);
    try expectEqual(@as(usize, 1000), full.chunk_n);
    try expectEqual(@as(usize, 4), full.threads);
    try std.testing.expect(full.checksum);
    try expectEqualStrings("out", full.output);
}

test "parse rejects bad compress invocations with a reason" {
    try expectUsageError(&.{}, "missing command");
    try expectUsageError(&.{"frobnicate"}, "unknown command");
    try expectUsageError(&.{ "compress", "in", "out" }, "compress requires --dtype");
    try expectUsageError(&.{ "compress", "--dtype", "f128", "in", "out" }, "unknown number type");
    try expectUsageError(&.{ "compress", "--dtype", "f32", "in" }, "wrong number of file arguments");
    try expectUsageError(&.{ "compress", "--dtype", "f32", "a", "b", "c" }, "unexpected argument");
    try expectUsageError(&.{ "compress", "--dtype", "f32", "a", "b", "--level" }, "missing value for option");
    try expectUsageError(&.{ "compress", "--dtype", "f32", "--frob", "1", "a", "b" }, "unknown option");
    // A chunk size of zero used to divide by zero; it is refused up front.
    try expectUsageError(&.{ "compress", "--dtype", "f32", "--chunk-n", "0", "a", "b" }, "chunk size must be between 1 and 16777216");
    try expectUsageError(&.{ "compress", "--dtype", "f32", "--chunk-n", "16777217", "a", "b" }, "chunk size must be between 1 and 16777216");
    try expectUsageError(&.{ "compress", "--dtype", "f32", "--threads", "0", "a", "b" }, "thread count must be between 1 and 1024");
    try expectUsageError(&.{ "compress", "--dtype", "f32", "--level", "8x", "a", "b" }, "invalid compression level");
}

test "parse decompress, inspect, media and informational commands" {
    var problem: args.Problem = .{};
    const plain = (try args.parse(&.{ "decompress", "a.pco", "a.bin" }, &problem)).decompress;
    try std.testing.expect(plain.number_type == null and plain.max_numbers == null);
    const limited = (try args.parse(&.{ "decompress", "--max-numbers", "500", "--dtype", "u16", "a.pco", "a.bin" }, &problem)).decompress;
    try expectEqual(@as(?u64, 500), limited.max_numbers);
    try expectEqualStrings("x.pco", (try args.parse(&.{ "inspect", "x.pco" }, &problem)).inspect);
    const media = (try args.parse(&.{ "media-compress", "--level", "3", "a.pgm", "a.pcom" }, &problem)).media_compress;
    try expectEqual(@as(usize, 3), media.level);
    try expectEqualStrings("b", (try args.parse(&.{ "media-decompress", "a", "b" }, &problem)).media_decompress.output);
    try std.testing.expect((try args.parse(&.{"help"}, &problem)) == .help);
    try std.testing.expect((try args.parse(&.{"--version"}, &problem)) == .version);
    try expectUsageError(&.{ "inspect", "--x", "a" }, "inspect takes no options");
    try expectUsageError(&.{"inspect"}, "wrong number of file arguments");
    try expectUsageError(&.{ "decompress", "--max-numbers", "1_0", "a", "b" }, "invalid number limit");
    try expectUsageError(&.{ "media-compress", "--mode", "x", "a", "b" }, "unknown option");
}

test "parse compress takes the input format from the extension or the option" {
    var problem: args.Problem = .{};
    const npy = (try args.parse(&.{ "compress", "data.NPY", "out.pco" }, &problem)).compress;
    try std.testing.expect(npy.input_format == .npy and npy.number_type == null);
    const piped = (try args.parse(&.{ "compress", "--input-format", "npy", "-", "-" }, &problem)).compress;
    try std.testing.expect(piped.input_format == .npy);
    try expectEqualStrings("-", piped.input);
    const raw = (try args.parse(&.{ "compress", "--dtype", "u8", "-", "out.pco" }, &problem)).compress;
    try std.testing.expect(raw.input_format == .raw);

    const csv = (try args.parse(&.{ "compress", "--dtype", "f64", "table.csv", "out.pco" }, &problem)).compress;
    try std.testing.expect(csv.input_format == .csv and csv.column.index == 0 and csv.delimiter == ',');
    const named = (try args.parse(&.{ "compress", "--dtype", "f64", "--column", "price", "--delimiter", ";", "table.csv", "out.pco" }, &problem)).compress;
    try expectEqualStrings("price", named.column.name);
    try expectEqual(@as(u8, ';'), named.delimiter);
    const tabs = (try args.parse(&.{ "compress", "--dtype", "i32", "--input-format", "csv", "--column", "3", "--delimiter", "tab", "-", "out.pco" }, &problem)).compress;
    try expectEqual(@as(usize, 3), tabs.column.index);
    try expectEqual(@as(u8, '\t'), tabs.delimiter);

    try expectUsageError(&.{ "compress", "table.csv", "out.pco" }, "compress requires --dtype");
    try expectUsageError(&.{ "compress", "--dtype", "f64", "--column", "1", "in.bin", "out.pco" }, "--column and --delimiter are for CSV input");
    try expectUsageError(&.{ "compress", "--dtype", "f64", "--input-format", "xls", "in", "out" }, "unknown input format");
    try expectUsageError(&.{ "compress", "--dtype", "f64", "--delimiter", ";;", "t.csv", "out" }, "the delimiter must be one character other than a quote or a line break, or tab");
    try expectUsageError(&.{ "compress", "--dtype", "f64", "--delimiter", "\"", "t.csv", "out" }, "the delimiter must be one character other than a quote or a line break, or tab");
    // The options are checked against the type at once where it is given.
    try expectUsageError(&.{ "compress", "--dtype", "i32", "--mode", "fmult:0.5", "a.npy", "out" }, "these options do not go together for this number type");
}
