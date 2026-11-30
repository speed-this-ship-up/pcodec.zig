//! Command-line parsing of the `pcodec` tool. Pure: nothing here touches the
//! file system, so every rule is unit tested.

const std = @import("std");
const pcodec = @import("pcodec");
const ChunkConfig = pcodec.ChunkConfig;
const DeltaSpec = pcodec.DeltaSpec;
const ModeSpec = pcodec.ModeSpec;
const NumberType = pcodec.NumberType;

pub const usage =
    \\Usage:
    \\  pcodec compress [--dtype <type>] [options] <input> <output.pco>
    \\  pcodec decompress [--dtype <type>] [options] <input.pco> <output>
    \\  pcodec inspect <input.pco>
    \\  pcodec media-compress [--level <n>] <input.pgm|.ppm|.wav> <output.pcom>
    \\  pcodec media-decompress <input.pcom> <output>
    \\  pcodec help | version
    \\
    \\Numbers are raw little-endian values of one type:
    \\  f16 f32 f64 i8 i16 i32 i64 u8 u16 u32 u64
    \\compress also reads a NumPy .npy file, whose header gives the type, and
    \\one column of a CSV file. A file named - is the standard input or
    \\output; write ./- for a file of that name.
    \\
    \\Options of compress:
    \\  --dtype <type>    the type of the numbers; required but for .npy input
    \\  --input-format <raw|npy|csv>
    \\                    the format of the input (default: by its extension,
    \\                    .npy or .csv, else raw)
    \\  --column <n|name> the column of a CSV file, by number from 0 or by the
    \\                    name in its header (default 0); the first record is
    \\                    a header if it names the column or holds no number
    \\  --delimiter <c>   the field separator of a CSV file: one character, or
    \\                    tab (default ,)
    \\  --level <0..12>   compression level (default 8)
    \\  --mode <spec>     auto | classic | dict | imult:<base> | fmult:<base> | fquant:<k>
    \\  --delta <spec>    auto | none | consec:<order> | lookback | conv1:<order>
    \\                    | grid:<row_len>[:<stride>[:plane|med]]   (extension)
    \\  --bins <spec>     cost-balanced (default) | equal-count (as the reference pco)
    \\  --chunk-n <n>     numbers per chunk, 1..16777216 (default 262144)
    \\  --threads <n>     chunks compressed concurrently (default 1)
    \\  --checksum        store a CRC-32C per chunk (extension)
    \\  --no-index        leave out the chunk index after the end of the file
    \\  --decide-every-chunk  choose mode and delta encoding afresh for each
    \\                    chunk, instead of keeping those of an earlier
    \\                    chunk while they still fit (slower)
    \\
    \\Options of decompress:
    \\  --first <n>       start at number n, counted from 0 (default 0)
    \\  --count <n>       write at most n numbers (default all)
    \\  --threads <n>     chunks decompressed concurrently (default 1)
    \\  --max-numbers <n> refuse to write more than n numbers
    \\  With the chunk index of a file, --first and --count read only the
    \\  chunks they need and --threads decodes several at a time; without it,
    \\  or from a pipe, the file is read from the start on one thread.
    \\
    \\Files that use an extension cannot be read by the reference pco.
    \\
;

pub const InputFormat = enum { raw, npy, csv };

/// A column of a CSV file.
pub const Column = union(enum) {
    index: usize,
    name: []const u8,
};

/// The format of `path` by its extension; raw for anything else, the
/// standard input among it.
pub fn formatOf(path: []const u8) InputFormat {
    const extension = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(extension, ".npy")) return .npy;
    if (std.ascii.eqlIgnoreCase(extension, ".csv")) return .csv;
    return .raw;
}

pub const Compress = struct {
    /// Null for a `.npy` input without `--dtype`: its header says.
    number_type: ?NumberType,
    input_format: InputFormat = .raw,
    column: Column = .{ .index = 0 },
    delimiter: u8 = ',',
    config: ChunkConfig = .{ .enable_8_bit = true },
    chunk_n: usize = pcodec.constants.default_max_page_n,
    threads: usize = 1,
    checksum: bool = false,
    index: bool = true,
    reuse_decisions: bool = true,
    input: []const u8,
    output: []const u8,
};

pub const Decompress = struct {
    number_type: ?NumberType = null,
    max_numbers: ?u64 = null,
    first: u64 = 0,
    count: ?u64 = null,
    threads: usize = 1,
    input: []const u8,
    output: []const u8,
};

pub const Command = union(enum) {
    compress: Compress,
    decompress: Decompress,
    inspect: []const u8,
    media_compress: MediaCompress,
    media_decompress: MediaDecompress,
    help,
    version,
};

pub const MediaCompress = struct {
    level: usize = pcodec.constants.default_compression_level,
    input: []const u8,
    output: []const u8,
};

pub const MediaDecompress = struct {
    input: []const u8,
    output: []const u8,
};

pub const Error = error{InvalidUsage};

/// Why parsing failed; valid when `parse` returns `error.InvalidUsage`.
pub const Problem = struct {
    message: []const u8 = "",
    argument: []const u8 = "",
};

fn fail(problem: *Problem, message: []const u8, argument: []const u8) Error {
    problem.* = .{ .message = message, .argument = argument };
    return error.InvalidUsage;
}

/// Parses a decimal number: digits only, no sign, separator or whitespace,
/// which the standard integer parsers tolerate.
pub fn parseDecimal(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    var value: u64 = 0;
    for (text) |char| {
        if (char < '0' or char > '9') return null;
        value = std.math.mul(u64, value, 10) catch return null;
        value = std.math.add(u64, value, char - '0') catch return null;
    }
    return value;
}

fn parseUsize(text: []const u8) ?usize {
    return std.math.cast(usize, parseDecimal(text) orelse return null);
}

pub fn parseModeSpec(text: []const u8) ?ModeSpec {
    if (std.mem.eql(u8, text, "auto")) return .auto;
    if (std.mem.eql(u8, text, "classic")) return .classic;
    if (std.mem.eql(u8, text, "dict")) return .try_dict;
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return null;
    const name = text[0..colon];
    const argument = text[colon + 1 ..];
    if (std.mem.eql(u8, name, "imult")) return .{ .try_int_mult = parseDecimal(argument) orelse return null };
    if (std.mem.eql(u8, name, "fquant")) {
        return .{ .try_float_quant = std.math.cast(u32, parseDecimal(argument) orelse return null) orelse return null };
    }
    if (std.mem.eql(u8, name, "fmult")) {
        // The float parser accepts digit separators; a base never needs one.
        if (std.mem.indexOfScalar(u8, argument, '_') != null) return null;
        return .{ .try_float_mult = std.fmt.parseFloat(f64, argument) catch return null };
    }
    return null;
}

pub fn parseBinSpec(text: []const u8) ?pcodec.BinSpec {
    if (std.mem.eql(u8, text, "cost-balanced")) return .cost_balanced;
    if (std.mem.eql(u8, text, "equal-count")) return .equal_count;
    return null;
}

pub fn parseDeltaSpec(text: []const u8) ?DeltaSpec {
    if (std.mem.eql(u8, text, "auto")) return .auto;
    if (std.mem.eql(u8, text, "none")) return .no_op;
    if (std.mem.eql(u8, text, "lookback")) return .try_lookback;
    var parts = std.mem.splitScalar(u8, text, ':');
    const name = parts.first();
    const first = parts.next() orelse return null;
    if (std.mem.eql(u8, name, "consec")) return if (parts.next() == null) .{ .try_consecutive = parseUsize(first) orelse return null } else null;
    if (std.mem.eql(u8, name, "conv1")) return if (parts.next() == null) .{ .try_conv1 = parseUsize(first) orelse return null } else null;
    if (!std.mem.eql(u8, name, "grid")) return null;
    var grid: DeltaSpec.Grid = .{ .row_len = std.math.cast(u32, parseDecimal(first) orelse return null) orelse return null };
    if (parts.next()) |stride| grid.stride = std.math.cast(u32, parseDecimal(stride) orelse return null) orelse return null;
    if (parts.next()) |predictor| {
        grid.predictor = if (std.mem.eql(u8, predictor, "plane")) .plane else if (std.mem.eql(u8, predictor, "med")) .med else return null;
    }
    return if (parts.next() == null) .{ .try_grid = grid } else null;
}

/// Splits the arguments after the command into options and positionals.
const Scanner = struct {
    args: []const []const u8,
    idx: usize = 0,
    positionals: [2][]const u8 = .{ "", "" },
    n_positionals: usize = 0,

    const Item = union(enum) { option: []const u8, done };

    /// Returns the next option; positionals are collected along the way.
    fn next(self: *Scanner, problem: *Problem) Error!Item {
        while (self.idx < self.args.len) {
            const arg = self.args[self.idx];
            self.idx += 1;
            if (std.mem.startsWith(u8, arg, "--") and arg.len > 2) return .{ .option = arg };
            if (self.n_positionals == self.positionals.len) return fail(problem, "unexpected argument", arg);
            self.positionals[self.n_positionals] = arg;
            self.n_positionals += 1;
        }
        return .done;
    }

    fn value(self: *Scanner, option: []const u8, problem: *Problem) Error![]const u8 {
        if (self.idx == self.args.len) return fail(problem, "missing value for option", option);
        defer self.idx += 1;
        return self.args[self.idx];
    }

    fn expectPositionals(self: *const Scanner, n: usize, problem: *Problem) Error!void {
        if (self.n_positionals != n) return fail(problem, "wrong number of file arguments", "");
    }
};

/// Parses the arguments after the program name.
pub fn parse(args: []const []const u8, problem: *Problem) Error!Command {
    if (args.len == 0) return fail(problem, "missing command", "");
    const command = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) return .help;
    if (std.mem.eql(u8, command, "version") or std.mem.eql(u8, command, "--version")) return .version;
    if (std.mem.eql(u8, command, "compress")) return .{ .compress = try parseCompress(rest, problem) };
    if (std.mem.eql(u8, command, "decompress")) return .{ .decompress = try parseDecompress(rest, problem) };
    if (std.mem.eql(u8, command, "media-compress")) return .{ .media_compress = try parseMediaCompress(rest, problem) };
    var scanner: Scanner = .{ .args = rest };
    if (std.mem.eql(u8, command, "inspect")) {
        if (try scanner.next(problem) != .done) return fail(problem, "inspect takes no options", "");
        try scanner.expectPositionals(1, problem);
        return .{ .inspect = scanner.positionals[0] };
    }
    if (std.mem.eql(u8, command, "media-decompress")) {
        if (try scanner.next(problem) != .done) return fail(problem, "media-decompress takes no options", "");
        try scanner.expectPositionals(2, problem);
        return .{ .media_decompress = .{ .input = scanner.positionals[0], .output = scanner.positionals[1] } };
    }
    return fail(problem, "unknown command", command);
}

fn parseCompress(args: []const []const u8, problem: *Problem) Error!Compress {
    var scanner: Scanner = .{ .args = args };
    var number_type: ?NumberType = null;
    var input_format: ?InputFormat = null;
    var column: ?Column = null;
    var delimiter: ?u8 = null;
    var result: Compress = .{ .number_type = null, .input = "", .output = "" };
    while (true) {
        const option = switch (try scanner.next(problem)) {
            .done => break,
            .option => |name| name,
        };
        if (std.mem.eql(u8, option, "--checksum")) {
            result.checksum = true;
            continue;
        }
        if (std.mem.eql(u8, option, "--no-index")) {
            result.index = false;
            continue;
        }
        if (std.mem.eql(u8, option, "--decide-every-chunk")) {
            result.reuse_decisions = false;
            continue;
        }
        const text = try scanner.value(option, problem);
        if (std.mem.eql(u8, option, "--dtype")) {
            number_type = NumberType.parse(text) orelse return fail(problem, "unknown number type", text);
        } else if (std.mem.eql(u8, option, "--level")) {
            result.config.compression_level = parseUsize(text) orelse return fail(problem, "invalid compression level", text);
        } else if (std.mem.eql(u8, option, "--mode")) {
            result.config.mode_spec = parseModeSpec(text) orelse return fail(problem, "invalid mode", text);
        } else if (std.mem.eql(u8, option, "--delta")) {
            result.config.delta_spec = parseDeltaSpec(text) orelse return fail(problem, "invalid delta", text);
        } else if (std.mem.eql(u8, option, "--bins")) {
            result.config.bin_spec = parseBinSpec(text) orelse return fail(problem, "invalid bins", text);
        } else if (std.mem.eql(u8, option, "--chunk-n")) {
            result.chunk_n = parseUsize(text) orelse return fail(problem, "invalid chunk size", text);
        } else if (std.mem.eql(u8, option, "--threads")) {
            result.threads = parseUsize(text) orelse return fail(problem, "invalid thread count", text);
        } else if (std.mem.eql(u8, option, "--input-format")) {
            input_format = std.meta.stringToEnum(InputFormat, text) orelse return fail(problem, "unknown input format", text);
        } else if (std.mem.eql(u8, option, "--column")) {
            if (text.len == 0) return fail(problem, "empty column name", "");
            column = if (parseUsize(text)) |index| .{ .index = index } else .{ .name = text };
        } else if (std.mem.eql(u8, option, "--delimiter")) {
            delimiter = if (std.mem.eql(u8, text, "tab")) '\t' else if (text.len == 1 and text[0] != '"' and text[0] != '\n' and text[0] != '\r') text[0] else return fail(problem, "the delimiter must be one character other than a quote or a line break, or tab", text);
        } else return fail(problem, "unknown option", option);
    }
    try scanner.expectPositionals(2, problem);
    result.input_format = input_format orelse formatOf(scanner.positionals[0]);
    if (result.input_format != .csv and (column != null or delimiter != null)) return fail(problem, "--column and --delimiter are for CSV input", "");
    if (column) |c| result.column = c;
    if (delimiter) |d| result.delimiter = d;
    result.number_type = number_type;
    if (number_type == null and result.input_format != .npy) return fail(problem, "compress requires --dtype", "");
    if (result.chunk_n == 0 or result.chunk_n > pcodec.constants.max_entries) return fail(problem, "chunk size must be between 1 and 16777216", "");
    if (result.threads == 0 or result.threads > 1024) return fail(problem, "thread count must be between 1 and 1024", "");
    // Values that parse but that the type or the format does not allow are
    // bad usage as well: a level of 13, a float mode for integers. Where
    // the type comes from the file, the tool checks once it has read it.
    if (number_type) |known| {
        var diag: pcodec.Diagnostics = .{};
        result.config.validate(known, &diag) catch return fail(problem, "these options do not go together for this number type", @tagName(diag.reason));
    }
    result.input = scanner.positionals[0];
    result.output = scanner.positionals[1];
    return result;
}

fn parseDecompress(args: []const []const u8, problem: *Problem) Error!Decompress {
    var scanner: Scanner = .{ .args = args };
    var result: Decompress = .{ .input = "", .output = "" };
    while (true) {
        const option = switch (try scanner.next(problem)) {
            .done => break,
            .option => |name| name,
        };
        const text = try scanner.value(option, problem);
        if (std.mem.eql(u8, option, "--dtype")) {
            result.number_type = NumberType.parse(text) orelse return fail(problem, "unknown number type", text);
        } else if (std.mem.eql(u8, option, "--max-numbers")) {
            result.max_numbers = parseDecimal(text) orelse return fail(problem, "invalid number limit", text);
        } else if (std.mem.eql(u8, option, "--first")) {
            result.first = parseDecimal(text) orelse return fail(problem, "invalid first number", text);
        } else if (std.mem.eql(u8, option, "--count")) {
            result.count = parseDecimal(text) orelse return fail(problem, "invalid count", text);
        } else if (std.mem.eql(u8, option, "--threads")) {
            result.threads = parseUsize(text) orelse return fail(problem, "invalid thread count", text);
        } else return fail(problem, "unknown option", option);
    }
    try scanner.expectPositionals(2, problem);
    if (result.threads == 0 or result.threads > 1024) return fail(problem, "thread count must be between 1 and 1024", "");
    result.input = scanner.positionals[0];
    result.output = scanner.positionals[1];
    return result;
}

fn parseMediaCompress(args: []const []const u8, problem: *Problem) Error!MediaCompress {
    var scanner: Scanner = .{ .args = args };
    var result: MediaCompress = .{ .input = "", .output = "" };
    while (true) {
        const option = switch (try scanner.next(problem)) {
            .done => break,
            .option => |name| name,
        };
        const text = try scanner.value(option, problem);
        if (!std.mem.eql(u8, option, "--level")) return fail(problem, "unknown option", option);
        result.level = parseUsize(text) orelse return fail(problem, "invalid compression level", text);
    }
    try scanner.expectPositionals(2, problem);
    result.input = scanner.positionals[0];
    result.output = scanner.positionals[1];
    return result;
}
