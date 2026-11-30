//! The numbers `pcodec compress` reads: raw little-endian values, a NumPy
//! `.npy` file, or one column of a CSV file. Each comes out as native
//! numbers of one type, whatever the byte order of the input and of the
//! machine.

const std = @import("std");
const builtin = @import("builtin");
const pcodec = @import("pcodec");
const args_mod = @import("args.zig");
const NumberType = pcodec.NumberType;
const Io = std.Io;

pub const Format = args_mod.InputFormat;

pub const formatOf = args_mod.formatOf;

/// Why the input could not be read; the message names the place.
pub const Error = error{ BadInput, ReadFailed, OutOfMemory };

/// The message of the last `error.BadInput`.
pub const Problem = struct {
    buffer: [256]u8 = undefined,
    message: []const u8 = "",

    fn set(problem: *Problem, comptime format: []const u8, values: anytype) error{BadInput} {
        problem.message = std.fmt.bufPrint(&problem.buffer, format, values) catch problem.buffer[0..];
        return error.BadInput;
    }
};

/// Reverses the bytes of every number using SIMD lanes where available.
pub fn swapBytes(comptime T: type, nums: []T) void {
    const U = @Int(.unsigned, @bitSizeOf(T));
    if (@sizeOf(T) == 1) return;
    const raw: []U = @ptrCast(nums);
    const lanes = 16 / @sizeOf(T);
    const V = @Vector(lanes, U);
    var i: usize = 0;
    while (i + lanes <= raw.len) : (i += lanes) {
        const v: V = raw[i..][0..lanes].*;
        raw[i..][0..lanes].* = @byteSwap(v);
    }
    for (raw[i..]) |*num| num.* = @byteSwap(num.*);
}

// ── .npy ────────────────────────────────────────────────────────────────

/// What the header of a `.npy` file says about its array.
pub const NpyHeader = struct {
    number_type: NumberType,
    endian: std.builtin.Endian,
    /// The count of numbers: the product of the shape.
    count: u64,
};

const npy_magic = "\x93NUMPY";

/// Reads the header of a `.npy` file; the numbers follow in the reader.
/// Arrays of one numeric type are read, in the order they are stored
/// (`fortran_order` is the reader's business). Structured, boolean,
/// complex and object arrays are refused.
pub fn readNpyHeader(reader: *Io.Reader, problem: *Problem) Error!NpyHeader {
    const preamble = reader.takeArray(npy_magic.len + 2) catch |err| return npyRead(err, problem);
    if (!std.mem.eql(u8, preamble[0..npy_magic.len], npy_magic)) return problem.set("not a .npy file: no \\x93NUMPY at the start", .{});
    const major = preamble[npy_magic.len];
    const len: usize = switch (major) {
        1 => std.mem.readInt(u16, (reader.takeArray(2) catch |err| return npyRead(err, problem))[0..2], .little),
        2, 3 => std.mem.readInt(u32, (reader.takeArray(4) catch |err| return npyRead(err, problem))[0..4], .little),
        else => return problem.set(".npy version {d} is not known", .{major}),
    };
    var text_buffer: [1 << 12]u8 = undefined;
    if (len > text_buffer.len) return problem.set(".npy header of {d} bytes is too long", .{len});
    const text = text_buffer[0..len];
    reader.readSliceAll(text) catch |err| return npyRead(err, problem);
    return parseNpyHeader(text, problem);
}

fn npyRead(err: anyerror, problem: *Problem) Error {
    return switch (err) {
        error.EndOfStream => problem.set(".npy file ends inside its header", .{}),
        else => error.ReadFailed,
    };
}

/// Parses the Python dictionary of a `.npy` header, such as
/// `{'descr': '<f8', 'fortran_order': False, 'shape': (3, 4), }`.
pub fn parseNpyHeader(text: []const u8, problem: *Problem) Error!NpyHeader {
    var parser: DictParser = .{ .text = text };
    var descr: ?[]const u8 = null;
    var count: ?u64 = null;
    var has_order = false;
    parser.skipSpace();
    if (!parser.eat('{')) return problem.set(".npy header is not a dictionary", .{});
    while (true) {
        parser.skipSpace();
        if (parser.eat('}')) break;
        const key = parser.string() orelse return problem.set(".npy header: a key is not a string", .{});
        parser.skipSpace();
        if (!parser.eat(':')) return problem.set(".npy header: no ':' after '{s}'", .{key});
        parser.skipSpace();
        if (std.mem.eql(u8, key, "descr")) {
            descr = parser.string() orelse return problem.set(".npy arrays of structured types are not supported", .{});
        } else if (std.mem.eql(u8, key, "fortran_order")) {
            if (!parser.word("True") and !parser.word("False")) return problem.set(".npy header: fortran_order is not True or False", .{});
            has_order = true;
        } else if (std.mem.eql(u8, key, "shape")) {
            count = parser.shapeCount() orelse return problem.set(".npy header: the shape is not a tuple of counts", .{});
        } else return problem.set(".npy header: unknown key '{s}'", .{key});
        parser.skipSpace();
        if (!parser.eat(',')) {
            parser.skipSpace();
            if (!parser.eat('}')) return problem.set(".npy header: no ',' or '}}' after '{s}'", .{key});
            break;
        }
    }
    const type_text = descr orelse return problem.set(".npy header has no descr", .{});
    if (!has_order or count == null) return problem.set(".npy header lacks fortran_order or shape", .{});
    const parsed = parseDescr(type_text) orelse return problem.set(".npy arrays of type '{s}' are not supported: only integers and floats", .{type_text});
    return .{ .number_type = parsed.number_type, .endian = parsed.endian, .count = count.? };
}

/// A NumPy type string: byte order, kind and size, as `<f8` or `|u1`.
fn parseDescr(text: []const u8) ?struct { number_type: NumberType, endian: std.builtin.Endian } {
    if (text.len < 3) return null;
    const endian: std.builtin.Endian = switch (text[0]) {
        '<' => .little,
        '>' => .big,
        // Native, or one byte, where the order does not matter.
        '=', '|' => builtin.cpu.arch.endian(),
        else => return null,
    };
    const size = std.fmt.parseInt(u8, text[2..], 10) catch return null;
    const number_type: NumberType = switch (text[1]) {
        'f' => switch (size) {
            2 => .f16,
            4 => .f32,
            8 => .f64,
            else => return null,
        },
        'i' => switch (size) {
            1 => .i8,
            2 => .i16,
            4 => .i32,
            8 => .i64,
            else => return null,
        },
        'u' => switch (size) {
            1 => .u8,
            2 => .u16,
            4 => .u32,
            8 => .u64,
            else => return null,
        },
        else => return null,
    };
    if (size > 1 and text[0] == '|') return null;
    return .{ .number_type = number_type, .endian = endian };
}

const DictParser = struct {
    text: []const u8,
    pos: usize = 0,

    fn skipSpace(p: *DictParser) void {
        while (p.pos < p.text.len and std.ascii.isWhitespace(p.text[p.pos])) p.pos += 1;
    }

    fn eat(p: *DictParser, char: u8) bool {
        if (p.pos < p.text.len and p.text[p.pos] == char) {
            p.pos += 1;
            return true;
        }
        return false;
    }

    fn word(p: *DictParser, expected: []const u8) bool {
        if (!std.mem.startsWith(u8, p.text[p.pos..], expected)) return false;
        p.pos += expected.len;
        return true;
    }

    /// A string in single or double quotes, without escapes.
    fn string(p: *DictParser) ?[]const u8 {
        if (p.pos >= p.text.len) return null;
        const quote = p.text[p.pos];
        if (quote != '\'' and quote != '"') return null;
        const end = std.mem.indexOfScalarPos(u8, p.text, p.pos + 1, quote) orelse return null;
        defer p.pos = end + 1;
        return p.text[p.pos + 1 .. end];
    }

    /// The product of a tuple of counts: `()`, `(5,)`, `(3, 4)`.
    fn shapeCount(p: *DictParser) ?u64 {
        if (!p.eat('(')) return null;
        var product: u64 = 1;
        while (true) {
            p.skipSpace();
            if (p.eat(')')) return product;
            const start = p.pos;
            while (p.pos < p.text.len and std.ascii.isDigit(p.text[p.pos])) p.pos += 1;
            // Python 2 wrote counts as longs: `3L`.
            const digits = p.text[start..p.pos];
            _ = p.eat('L');
            const dim = args_mod.parseDecimal(digits) orelse return null;
            product = std.math.mul(u64, product, dim) catch return null;
            p.skipSpace();
            if (!p.eat(',')) {
                p.skipSpace();
                return if (p.eat(')')) product else null;
            }
        }
    }
};

// ── CSV ─────────────────────────────────────────────────────────────────

/// Reads one column of a CSV file: fields split by `delimiter`, records by
/// a line feed (with or without a carriage return), fields optionally in
/// double quotes, in which delimiters, line breaks and doubled quotes
/// stand for themselves. The first record is a header if the column is
/// chosen by name, or if its field there is not a number of the type.
/// Non-generic CSV scanner shared by all `CsvReader(T)` instantiations so the
/// scanning state machine is compiled once instead of once per number type.
const CsvScanner = struct {
    reader: *Io.Reader,
    gpa: std.mem.Allocator,
    delimiter: u8,
    record: *u64,
    field: *std.ArrayList(u8),
    done: *bool,

    const End = enum { field, record };
    const Part = struct { end: ?End, saw_bytes: bool, slice: ?[]const u8 = null };

    noinline fn nextRecordFields(self: *CsvScanner, fields: *std.ArrayList([]const u8), problem: *Problem) Error!void {
        var column: usize = 0;
        while (true) {
            const part = try self.nextPart(true, problem);
            const text = part.slice orelse self.field.items;
            if (part.end == null) {
                if (column == 0 and !part.saw_bytes) return;
                try fields.append(self.gpa, try self.gpa.dupe(u8, trim(text)));
                return;
            }
            try fields.append(self.gpa, try self.gpa.dupe(u8, trim(text)));
            column += 1;
            if (part.end.? == .record) return;
        }
    }

    noinline fn nextField(self: *CsvScanner, index: usize, scratch: *[64]u8, problem: *Problem) Error!?[]const u8 {
        var column: usize = 0;
        while (column < index) {
            const part = try self.nextPart(false, problem);
            if (part.end == null and column == 0 and !part.saw_bytes) return null;
            column += 1;
            if (part.end == null or part.end.? == .record) {
                return problem.set("record {d} has {d} field(s), no column {d}", .{ self.record.*, column, index });
            }
        }
        const wanted = try self.nextPart(true, problem);
        if (wanted.end == null and column == 0 and !wanted.saw_bytes) return null;
        if (wanted.end == null or wanted.end.? == .record) {
            return trim(wanted.slice orelse self.field.items);
        }
        var saved: []const u8 = undefined;
        if (wanted.slice) |s| {
            const t = trim(s);
            if (t.len <= scratch.len) {
                @memcpy(scratch[0..t.len], t);
                saved = scratch[0..t.len];
            } else {
                self.field.clearRetainingCapacity();
                try self.field.appendSlice(self.gpa, t);
                saved = self.field.items;
            }
        } else {
            saved = trim(self.field.items);
        }
        try self.skipToEol(problem);
        return saved;
    }

    fn skipToEol(self: *CsvScanner, problem: *Problem) Error!void {
        while (true) {
            const buf = self.reader.buffered();
            if (buf.len == 0) {
                self.reader.fillMore() catch |err| switch (err) {
                    error.EndOfStream => {
                        self.done.* = true;
                        self.record.* += 1;
                        return;
                    },
                    error.ReadFailed => return error.ReadFailed,
                };
                continue;
            }
            if (findQuoteOrEol(buf)) |pos| {
                const hit = buf[pos];
                if (hit == '\n') {
                    self.reader.toss(pos + 1);
                    self.record.* += 1;
                    return;
                }
                if (hit == '\r') {
                    self.reader.toss(pos + 1);
                    const next_byte = self.reader.peekByte() catch |err| switch (err) {
                        error.EndOfStream => 0,
                        error.ReadFailed => return error.ReadFailed,
                    };
                    if (next_byte == '\n') {
                        self.reader.toss(1);
                        self.record.* += 1;
                        return;
                    }
                    continue;
                }
                self.reader.toss(pos);
                while (true) {
                    const part = try self.nextPart(false, problem);
                    if (part.end == null or part.end.? == .record) return;
                }
            }
            self.reader.toss(buf.len);
        }
    }

    fn nextPart(self: *CsvScanner, comptime collect: bool, problem: *Problem) Error!Part {
        if (self.done.*) return .{ .end = null, .saw_bytes = false };
        var saw_bytes = false;
        var quoted = false;
        var at_start = true;
        var used_field = false;
        while (true) {
            const buf = self.reader.buffered();
            if (buf.len == 0) {
                self.reader.fillMore() catch |err| switch (err) {
                    error.EndOfStream => {
                        if (quoted) return problem.set("record {d}: a quote is not closed", .{self.record.* + 1});
                        self.done.* = true;
                        if (!at_start or saw_bytes) self.record.* += 1;
                        if (collect and !used_field) self.field.clearRetainingCapacity();
                        return .{ .end = null, .saw_bytes = saw_bytes };
                    },
                    error.ReadFailed => return error.ReadFailed,
                };
                continue;
            }
            if (quoted) {
                if (std.mem.indexOfScalar(u8, buf, '"')) |pos| {
                    if (pos > 0) {
                        if (collect) try self.field.appendSlice(self.gpa, buf[0..pos]);
                        saw_bytes = true;
                    }
                    self.reader.toss(pos + 1);
                    const next_byte = self.reader.peekByte() catch |err| switch (err) {
                        error.EndOfStream => 0,
                        error.ReadFailed => return error.ReadFailed,
                    };
                    if (next_byte == '"') {
                        self.reader.toss(1);
                        if (collect) try self.field.append(self.gpa, '"');
                        saw_bytes = true;
                    } else {
                        quoted = false;
                    }
                } else {
                    if (collect) try self.field.appendSlice(self.gpa, buf);
                    saw_bytes = true;
                    self.reader.toss(buf.len);
                }
                continue;
            }
            if (at_start) {
                at_start = false;
                if (buf[0] == '"') {
                    if (collect) {
                        self.field.clearRetainingCapacity();
                        used_field = true;
                    }
                    quoted = true;
                    self.reader.toss(1);
                    continue;
                }
                if (findDelimiterOrEol(buf, self.delimiter)) |pos| {
                    const hit = buf[pos];
                    if (hit == self.delimiter) {
                        self.reader.toss(pos + 1);
                        return .{ .end = .field, .saw_bytes = pos > 0, .slice = if (collect) buf[0..pos] else null };
                    }
                    if (hit == '\n') {
                        self.reader.toss(pos + 1);
                        self.record.* += 1;
                        return .{ .end = .record, .saw_bytes = pos > 0, .slice = if (collect) buf[0..pos] else null };
                    }
                    if (pos + 1 < buf.len and buf[pos + 1] == '\n') {
                        self.reader.toss(pos + 2);
                        self.record.* += 1;
                        return .{ .end = .record, .saw_bytes = pos > 0, .slice = if (collect) buf[0..pos] else null };
                    }
                }
                if (collect) {
                    self.field.clearRetainingCapacity();
                    used_field = true;
                }
            }
            if (findDelimiterOrEol(buf, self.delimiter)) |pos| {
                const hit = buf[pos];
                if (pos > 0) {
                    if (collect) try self.field.appendSlice(self.gpa, buf[0..pos]);
                    saw_bytes = true;
                }
                self.reader.toss(pos + 1);
                if (hit == self.delimiter) return .{ .end = .field, .saw_bytes = saw_bytes };
                if (hit == '\n') {
                    self.record.* += 1;
                    return .{ .end = .record, .saw_bytes = saw_bytes };
                }
                const next_byte = self.reader.peekByte() catch |err| switch (err) {
                    error.EndOfStream => 0,
                    error.ReadFailed => return error.ReadFailed,
                };
                if (next_byte == '\n') {
                    self.reader.toss(1);
                    self.record.* += 1;
                    return .{ .end = .record, .saw_bytes = saw_bytes };
                }
                if (collect) try self.field.append(self.gpa, '\r');
                saw_bytes = true;
                continue;
            }
            if (collect) try self.field.appendSlice(self.gpa, buf);
            saw_bytes = true;
            self.reader.toss(buf.len);
        }
    }
};

pub fn CsvReader(comptime T: type) type {
    return struct {
        reader: *Io.Reader,
        gpa: std.mem.Allocator,
        delimiter: u8,
        column: args_mod.Column,
        /// The index of the column, once the header has been looked at.
        index: ?usize = null,
        /// The record being read, counted from 1, for messages.
        record: u64 = 0,
        field: std.ArrayList(u8) = .empty,
        /// A number of the first record, which was not a header.
        pending: ?T = null,
        done: bool = false,

        const Self = @This();

        fn scanner(self: *Self) CsvScanner {
            return .{ .reader = self.reader, .gpa = self.gpa, .delimiter = self.delimiter, .record = &self.record, .field = &self.field, .done = &self.done };
        }

        pub fn deinit(self: *Self) void {
            self.field.deinit(self.gpa);
        }

        /// Fills `nums` from the column; fewer only at the end.
        pub fn read(self: *Self, nums: []T, problem: *Problem) Error!usize {
            var n: usize = 0;
            if (self.index == null) try self.readHeader(problem);
            if (self.pending) |num| {
                if (nums.len == 0) return 0;
                nums[0] = num;
                n = 1;
                self.pending = null;
            }
            var scan = self.scanner();
            while (n < nums.len and !self.done) {
                var scratch: [64]u8 = undefined;
                const text = try scan.nextField(self.index.?, &scratch, problem) orelse break;
                nums[n] = parseNumber(T, text) orelse return problem.set("record {d}: '{s}' is not a {t}", .{ self.record, clip(text), NumberType.of(T) });
                n += 1;
            }
            return n;
        }

        /// Looks at the first record: the header, or the first number.
        fn readHeader(self: *Self, problem: *Problem) Error!void {
            var names: std.ArrayList([]const u8) = .empty;
            defer {
                for (names.items) |name| self.gpa.free(name);
                names.deinit(self.gpa);
            }
            var scan = self.scanner();
            try scan.nextRecordFields(&names, problem);
            if (self.done and names.items.len == 0) {
                self.index = 0;
                return;
            }
            switch (self.column) {
                .name => |wanted| {
                    for (names.items, 0..) |name, i| {
                        if (std.mem.eql(u8, name, wanted)) {
                            self.index = i;
                            return;
                        }
                    }
                    return problem.set("no column named '{s}' in the header", .{clip(wanted)});
                },
                .index => |i| {
                    if (i >= names.items.len) return problem.set("record 1 has {d} field(s), no column {d}", .{ names.items.len, i });
                    self.index = i;
                    // A number there: no header, and the first number.
                    self.pending = parseNumber(T, names.items[i]);
                },
            }
        }
    };
}

fn findQuoteOrEol(buf: []const u8) ?usize {
    var i: usize = 0;
    const V = @Vector(16, u8);
    const qv: V = @splat('"');
    const nlv: V = @splat('\n');
    const crv: V = @splat('\r');
    while (i + 16 <= buf.len) : (i += 16) {
        const chunk: V = buf[i..][0..16].*;
        const hits = (chunk == qv) | (chunk == nlv) | (chunk == crv);
        if (std.simd.firstTrue(hits)) |pos| return i + pos;
    }
    for (buf[i..], i..) |b, pos| {
        if (b == '"' or b == '\n' or b == '\r') return pos;
    }
    return null;
}

fn findDelimiterOrEol(buf: []const u8, delimiter: u8) ?usize {
    var i: usize = 0;
    const V = @Vector(16, u8);
    const dv: V = @splat(delimiter);
    const nlv: V = @splat('\n');
    const crv: V = @splat('\r');
    while (i + 16 <= buf.len) : (i += 16) {
        const chunk: V = buf[i..][0..16].*;
        const hits = (chunk == dv) | (chunk == nlv) | (chunk == crv);
        if (std.simd.firstTrue(hits)) |pos| return i + pos;
    }
    for (buf[i..], i..) |b, pos| {
        if (b == delimiter or b == '\n' or b == '\r') return pos;
    }
    return null;
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t");
}

/// At most 40 bytes of `text`, for a message.
fn clip(text: []const u8) []const u8 {
    return text[0..@min(text.len, 40)];
}

/// A number of type `T` in decimal, or a float in any form the standard
/// parser takes (`1e-3`, `inf`, `nan`). Digit separators are refused: a
/// CSV file does not use them, and `1_000` is more likely damage.
pub fn parseNumber(comptime T: type, text: []const u8) ?T {
    if (text.len == 0) return null;
    return switch (@typeInfo(T)) {
        .int => |info| blk: {
            var i: usize = 0;
            var neg = false;
            if (text[0] == '-') {
                if (info.signedness == .unsigned) break :blk null;
                neg = true;
                i = 1;
            } else if (text[0] == '+') {
                i = 1;
            }
            if (i == text.len) break :blk null;
            const U = @Int(.unsigned, info.bits);
            const limit: U = if (info.signedness == .unsigned)
                std.math.maxInt(U)
            else if (neg)
                @as(U, 1) << (info.bits - 1)
            else
                (@as(U, 1) << (info.bits - 1)) - 1;
            const mul_limit: U = limit / 10;
            var acc: U = 0;
            for (text[i..]) |c| {
                if (c < '0' or c > '9') break :blk null;
                const d: U = c - '0';
                if (acc > mul_limit) break :blk null;
                acc *= 10;
                if (d > limit - acc) break :blk null;
                acc += d;
            }
            if (info.signedness == .unsigned) break :blk acc;
            if (neg) {
                if (acc == (@as(U, 1) << (info.bits - 1))) break :blk std.math.minInt(T);
                break :blk -@as(T, @intCast(acc));
            }
            break :blk @as(T, @intCast(acc));
        },
        .float => if (std.mem.indexOfScalar(u8, text, '_') != null) null else std.fmt.parseFloat(T, text) catch null,
        else => @compileError("not a number type"),
    };
}

// ── The numbers, in any format ──────────────────────────────────────────

/// Where `pcodec compress` takes its numbers from.
pub fn Numbers(comptime T: type) type {
    return struct {
        reader: *Io.Reader,
        kind: union(Format) {
            /// Little-endian values.
            raw,
            npy: struct { endian: std.builtin.Endian, remaining: u64 },
            csv: CsvReader(T),
        },
        problem: Problem = .{},

        const Self = @This();
        const native = builtin.cpu.arch.endian();

        pub fn deinit(self: *Self) void {
            switch (self.kind) {
                .csv => |*csv| csv.deinit(),
                else => {},
            }
        }

        /// Fills `nums`; fewer only at the end of the input.
        pub fn read(self: *Self, nums: []T) Error!usize {
            switch (self.kind) {
                .raw => {
                    const n = try readWhole(T, self.reader, nums, &self.problem);
                    if (native != .little) swapBytes(T, nums[0..n]);
                    return n;
                },
                .npy => |*npy| {
                    const wanted: usize = @intCast(@min(@as(u64, nums.len), npy.remaining));
                    const n = try readWhole(T, self.reader, nums[0..wanted], &self.problem);
                    npy.remaining -= n;
                    if (n < wanted) return self.problem.set(".npy file ends {d} numbers short of its shape", .{npy.remaining});
                    if (npy.remaining == 0) {
                        if (self.reader.peekByte()) |_| {
                            return self.problem.set(".npy file has more data than its shape holds", .{});
                        } else |err| switch (err) {
                            error.EndOfStream => {},
                            error.ReadFailed => return error.ReadFailed,
                        }
                    }
                    if (npy.endian != native) swapBytes(T, nums[0..n]);
                    return n;
                },
                .csv => |*csv| return csv.read(nums, &self.problem),
            }
        }
    };
}

/// Reads as many whole numbers as fit `nums` or remain. Bytes that do not
/// form a whole number are an error, never dropped.
fn readWhole(comptime T: type, reader: *Io.Reader, nums: []T, problem: *Problem) Error!usize {
    const bytes = std.mem.sliceAsBytes(nums);
    const got = reader.readSliceShort(bytes) catch return error.ReadFailed;
    if (got % @sizeOf(T) != 0) return problem.set("size is not a multiple of {d} bytes: {d} trailing byte(s)", .{ @sizeOf(T), got % @sizeOf(T) });
    return got / @sizeOf(T);
}

/// Native numbers as the little-endian values the tool writes, in place.
pub fn toLittleEndian(comptime T: type, nums: []T) void {
    if (builtin.cpu.arch.endian() != .little) swapBytes(T, nums);
}
