//! The `pcodec` command-line tool: compresses raw binary numbers into
//! standalone `.pco` files, decompresses them and inspects them.
//!
//! Input is streamed, so memory does not grow with the file: compression
//! holds `--chunk-n` times `--threads` times `rounds_in_memory` numbers at
//! most, decompression one chunk. Output goes to a temporary file that
//! replaces the destination only on success: a failed run never leaves a
//! truncated file behind, and a killed one removes its temporary file.

const std = @import("std");
const builtin = @import("builtin");
const pcodec = @import("pcodec");
const args_mod = @import("args.zig");
const media = @import("media.zig");
const indexed = @import("indexed.zig");
const input_mod = @import("input.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const NumberType = pcodec.NumberType;
const standalone = pcodec.standalone;

pub const version = "0.1.0";
const io_buffer_size = 1 << 18;

pub const panic = if (!builtin.is_test and (builtin.mode == .fast or builtin.mode == .small))
    std.debug.no_panic
else
    std.debug.FullPanic(std.debug.defaultPanic);

/// What can go wrong while running a command, beyond bad usage.
pub const RunError = error{
    /// The input is not what the command expects; a message was printed.
    BadInput,
    OutOfMemory,
    /// Reading or writing a file failed; a message was printed.
    FileFailed,
};

pub fn main(init: std.process.Init) u8 {
    const argv = init.minimal.args.toSlice(init.arena.allocator()) catch {
        std.debug.print("pcodec: out of memory\n", .{});
        return 1;
    };
    var problem: args_mod.Problem = .{};
    const command = args_mod.parse(argv[@min(1, argv.len)..], &problem) catch {
        std.debug.print("pcodec: {s}", .{problem.message});
        if (problem.argument.len > 0) std.debug.print(": {s}", .{problem.argument});
        std.debug.print("\n\n{s}", .{args_mod.usage});
        return 2;
    };
    run(init.io, init.gpa, command) catch |err| switch (err) {
        error.OutOfMemory => {
            std.debug.print("pcodec: out of memory\n", .{});
            return 1;
        },
        error.BadInput, error.FileFailed => return 1,
    };
    return 0;
}

fn run(io: Io, gpa: Allocator, command: args_mod.Command) RunError!void {
    switch (command) {
        .help => try printStdout(io, args_mod.usage),
        // The processor the running code is compiled for: one of the levels
        // of `cpu_levels.zig` when the tool carries a copy for each.
        .version => try printStdout(io, "pcodec " ++ version ++ " (" ++ builtin.cpu.model.name ++ ")\n"),
        .compress => |options| try compressCommand(io, gpa, &options),
        .decompress => |options| try decompressFile(io, gpa, &options),
        .inspect => |path| try inspectFile(io, gpa, path),
        .media_compress => |options| try media.compressFile(io, gpa, &options),
        .media_decompress => |options| try media.decompressFile(io, gpa, &options),
    }
}

fn printStdout(io: Io, text: []const u8) RunError!void {
    var buffer: [1024]u8 = undefined;
    var writer = Io.File.stdout().writer(io, &buffer);
    writer.interface.writeAll(text) catch return error.FileFailed;
    writer.interface.flush() catch return error.FileFailed;
}

pub fn failInput(comptime format: []const u8, values: anytype) RunError {
    std.debug.print("pcodec: " ++ format ++ "\n", values);
    return error.BadInput;
}

pub fn failFile(path: []const u8, err: anyerror) RunError {
    std.debug.print("pcodec: {s}: {t}\n", .{ path, err });
    return error.FileFailed;
}

/// The file `path`, or the standard input for `-`. Close it with
/// `closeInput`.
pub fn openInput(io: Io, path: []const u8) RunError!Io.File {
    if (isStandard(path)) return Io.File.stdin();
    return Io.Dir.cwd().openFile(io, path, .{}) catch |err| return failFile(path, err);
}

pub fn closeInput(io: Io, path: []const u8, file: Io.File) void {
    if (!isStandard(path)) file.close(io);
}

/// Whether `path` names the standard input or output.
pub fn isStandard(path: []const u8) bool {
    return std.mem.eql(u8, path, "-");
}

/// Writes native numbers as the little-endian values of the tool's output.
/// Swaps `nums` in place where the machine is big-endian.
pub fn writeNumbers(comptime T: type, output: *Output, nums: []T) RunError!void {
    input_mod.toLittleEndian(T, nums);
    output.interface().writeAll(std.mem.sliceAsBytes(nums)) catch return output.failWrite();
}

/// An output file that only appears under its name once `commit` succeeds.
///
/// A destination that is there already and is not a regular file, a pipe, a
/// device or a symbolic link, is written in place instead: a new file moved
/// over it would replace the thing itself.
pub const Output = struct {
    target: union(enum) { atomic: Io.File.Atomic, in_place: Io.File, stdout },
    writer: Io.File.Writer,
    path: []const u8,

    /// `buffer` backs the writer and must outlive the output. The new file
    /// gets the permissions of the file it replaces, else those of the
    /// input at `like_path`: what was private stays private.
    pub fn init(self: *Output, io: Io, path: []const u8, buffer: []u8, like_path: []const u8) RunError!void {
        self.path = path;
        if (isStandard(path)) {
            self.target = .stdout;
            self.writer = Io.File.stdout().writerStreaming(io, buffer);
            return;
        }
        const cwd = Io.Dir.cwd();
        const existing: ?Io.File.Stat = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return failFile(path, err),
        };
        if (existing) |stat| if (stat.kind != .file) {
            const file = cwd.createFile(io, path, .{}) catch |err| return failFile(path, err);
            self.target = .{ .in_place = file };
            self.writer = file.writerStreaming(io, buffer);
            return;
        };
        const permissions: Io.File.Permissions = if (existing) |stat| stat.permissions else blk: {
            const stat = cwd.statFile(io, like_path, .{}) catch break :blk .default_file;
            break :blk if (stat.kind == .file) stat.permissions else .default_file;
        };
        self.target = .{ .atomic = cwd.createFileAtomic(io, path, .{ .replace = true, .permissions = permissions }) catch |err| return failFile(path, err) };
        unfinished.arm(&self.target.atomic);
        self.writer = self.target.atomic.file.writer(io, buffer);
    }

    pub fn deinit(self: *Output, io: Io) void {
        switch (self.target) {
            .atomic => |*atomic| {
                unfinished.disarm();
                atomic.deinit(io);
            },
            .in_place => |file| file.close(io),
            .stdout => {},
        }
    }

    pub fn interface(self: *Output) *Io.Writer {
        return &self.writer.interface;
    }

    /// The failure of the last write, by its own name.
    pub fn failWrite(self: *const Output) RunError {
        return failFile(self.path, self.writer.err orelse error.WriteFailed);
    }

    /// Flushes and moves the file into place.
    pub fn commit(self: *Output, io: Io) RunError!void {
        self.writer.interface.flush() catch return self.failWrite();
        switch (self.target) {
            .atomic => |*atomic| {
                // From here on the file is the destination, not a leftover.
                unfinished.disarm();
                atomic.replace(io) catch |err| return failFile(self.path, err);
            },
            .in_place, .stdout => {},
        }
    }
};

/// The temporary file of the output in progress, for the signal handler: a
/// run that is interrupted or terminated takes it along. Linux only; on
/// other systems such a run leaves the file, under a name of sixteen
/// hexadecimal digits beside the destination.
const unfinished = struct {
    const supported = builtin.os.tag == .linux;
    var armed: std.atomic.Value(bool) = .init(false);
    var dir: std.posix.fd_t = undefined;
    var name: [16:0]u8 = undefined;

    fn arm(atomic: *const Io.File.Atomic) void {
        if (!supported) return;
        dir = atomic.dir.handle;
        name = std.fmt.hex(atomic.file_basename_hex) ++ [_:0]u8{};
        armed.store(true, .release);
        const action: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
        for ([_]std.posix.SIG{ .INT, .TERM, .HUP }) |signal| std.posix.sigaction(signal, &action, null);
        // Past the limit of the file size a write then fails, with a
        // message and the file removed, instead of the process being
        // killed where it stands.
        const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(.XFSZ, &ignore, null);
    }

    fn disarm() void {
        if (supported) armed.store(false, .release);
    }

    /// Only what a signal handler may do: one system call, then the exit a
    /// shell expects of a signaled program.
    fn onSignal(signal: std.posix.SIG) callconv(.c) void {
        if (armed.swap(false, .acq_rel)) _ = std.os.linux.unlinkat(dir, &name, 0);
        std.os.linux.exit_group(128 + @as(i32, @intCast(@backingInt(signal))));
    }
};

/// Maps a library error to a printed message: the error, its reason, and
/// where in the input it was noticed.
pub fn failCodec(path: []const u8, err: anyerror, diag: *const pcodec.Diagnostics) RunError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    std.debug.print("pcodec: {s}: {t}", .{ path, err });
    if (diag.reason != .none) std.debug.print(" ({t})", .{diag.reason});
    if (diag.chunk) |chunk| std.debug.print(" in chunk {d}", .{chunk});
    if (diag.byte_offset) |offset| std.debug.print(" at byte {d}", .{offset});
    std.debug.print("\n", .{});
    return error.BadInput;
}

/// Opens the input of `compress`, reads the header of a `.npy` file to
/// learn the number type, and compresses as that type.
fn compressCommand(io: Io, gpa: Allocator, options: *const args_mod.Compress) RunError!void {
    const input = try openInput(io, options.input);
    defer closeInput(io, options.input, input);
    var in_buffer: [io_buffer_size]u8 = undefined;
    var reader = input.readerStreaming(io, &in_buffer);
    var problem: input_mod.Problem = .{};
    const npy: ?input_mod.NpyHeader = if (options.input_format == .npy)
        input_mod.readNpyHeader(&reader.interface, &problem) catch |err| return failRead(options.input, err, &problem, &reader)
    else
        null;
    const number_type = if (npy) |header| blk: {
        if (options.number_type) |asked| {
            if (asked != header.number_type) return failInput("{s}: holds {t} numbers, not {t}", .{ options.input, header.number_type, asked });
        }
        break :blk header.number_type;
    } else options.number_type.?;
    var diag: pcodec.Diagnostics = .{};
    options.config.validate(number_type, &diag) catch return failInput("{s}: the options do not go together for its {t} numbers ({t})", .{ options.input, number_type, diag.reason });
    // The size is only a hint, for the header and for the memory to take:
    // pipes report none, a file may grow while it is read, and a CSV file
    // says nothing about its count.
    const size: u64 = switch (options.input_format) {
        .raw => if (input.stat(io)) |stat| stat.size else |_| 0,
        .npy, .csv => 0,
    };
    switch (number_type) {
        inline else => |tag| {
            const T = tag.Type();
            const n_hint: u64 = if (npy) |header| header.count else size / @sizeOf(T);
            var numbers: input_mod.Numbers(T) = .{ .reader = &reader.interface, .kind = switch (options.input_format) {
                .raw => .raw,
                .npy => .{ .npy = .{ .endian = npy.?.endian, .remaining = npy.?.count } },
                .csv => .{ .csv = .{ .reader = &reader.interface, .gpa = gpa, .delimiter = options.delimiter, .column = options.column } },
            } };
            defer numbers.deinit();
            try compressFile(T, io, gpa, options, &numbers, &reader, n_hint);
        },
    }
}

/// The message of a failure to read the input.
fn failRead(path: []const u8, err: input_mod.Error, problem: *const input_mod.Problem, reader: *const Io.File.Reader) RunError {
    return switch (err) {
        error.BadInput => failInput("{s}: {s}", .{ path, problem.message }),
        error.ReadFailed => failFile(path, reader.err orelse error.ReadFailed),
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn compressFile(
    comptime T: type,
    io: Io,
    gpa: Allocator,
    options: *const args_mod.Compress,
    numbers: *input_mod.Numbers(T),
    reader: *const Io.File.Reader,
    n_hint: u64,
) RunError!void {
    var diag: pcodec.Diagnostics = .{};
    var out_buffer: [io_buffer_size]u8 = undefined;
    var output: Output = undefined;
    try output.init(io, options.output, &out_buffer, options.input);
    defer output.deinit(io);
    const writer = output.interface();

    const file: standalone.FileCompressor = .init(.{
        .n_hint = n_hint,
        .uniform_type = .of(T),
        .chunk_checksums = options.checksum,
        .extended_format = options.config.delta_spec.isExtension(),
    });
    file.writeHeader(writer) catch return output.failWrite();
    var index: pcodec.chunk_index.Builder = .init(file.headerSize());
    defer index.deinit(gpa);
    var log: standalone.DecisionLog(T) = .{};
    defer log.deinit(gpa);

    // More threads than processors, or than chunks, would only take memory.
    const chunks_hint = std.math.cast(usize, n_hint / options.chunk_n + 1) orelse std.math.maxInt(usize);
    const threads = @min(options.threads, std.Thread.getCpuCount() catch options.threads, chunks_hint);
    var slots: pcodec.parallel.Slots = try .init(gpa, threads);
    defer slots.deinit();

    pcodec.parallel.compressStreamWith(
        T,
        io,
        &slots,
        &file,
        options.chunk_n,
        numbers,
        &options.config,
        writer,
        if (options.index) &index else null,
        if (options.reuse_decisions) &log else null,
        &diag,
    ) catch |err| switch (err) {
        error.BadInput, error.ReadFailed => |read_err| return failRead(options.input, read_err, &numbers.problem, reader),
        error.WriteFailed => return output.failWrite(),
        else => return failCodec(options.input, err, &diag),
    };
    file.writeFooter(writer) catch return output.failWrite();
    if (options.index) index.write(writer) catch return output.failWrite();
    try output.commit(io);
}

fn decompressFile(io: Io, gpa: Allocator, options: *const args_mod.Decompress) RunError!void {
    const input = try openInput(io, options.input);
    defer closeInput(io, options.input, input);
    var out_buffer: [io_buffer_size]u8 = undefined;
    var output: Output = undefined;
    try output.init(io, options.output, &out_buffer, options.input);
    defer output.deinit(io);
    // The chunk index pays where only some chunks are wanted, or several at
    // a time; a whole file on one thread is read as a stream, which also
    // checks the index against the chunks.
    const by_index = options.threads > 1 or options.first > 0 or options.count != null;
    if (!by_index or !try indexed.decompress(io, gpa, input, &output, options)) {
        try decompressStream(io, gpa, input, &output, options);
    }
    try output.commit(io);
}

/// The numbers to write: from `first` to `end`.
pub const Range = struct {
    first: u64,
    end: u64,

    pub fn of(options: *const args_mod.Decompress) Range {
        return .{ .first = options.first, .end = if (options.count) |count| options.first +| count else std.math.maxInt(u64) };
    }

    /// Whether the whole file is wanted.
    fn isAll(range: Range) bool {
        return range.first == 0 and range.end == std.math.maxInt(u64);
    }
};

/// Reads the file chunk after chunk from the start, for a range too.
fn decompressStream(io: Io, gpa: Allocator, input: Io.File, output: *Output, options: *const args_mod.Decompress) RunError!void {
    var diag: pcodec.Diagnostics = .{};
    var in_buffer: [io_buffer_size]u8 = undefined;
    var reader = input.readerStreaming(io, &in_buffer);
    var src: pcodec.Source = .initReader(&reader.interface);
    const file = standalone.FileDecompressor.init(&src, &diag) catch |err| return failCodec(options.input, err, &diag);
    // What the chunk index of the file must say, if it has one.
    var seen: pcodec.chunk_index.Builder = .init(src.bytesConsumed());
    defer seen.deinit(gpa);

    const range: Range = .of(options);
    // Raw output has one number type: the requested one, else the file's.
    var number_type = options.number_type orelse file.uniform_type;
    // The numbers of a chunk, in memory kept from one chunk to the next:
    // allocated anew for each, they cost a page fault per 4 KiB, and on the
    // AArch64 machine more system time than the decoding took.
    var scratch: std.ArrayList(u64) = .empty;
    defer scratch.deinit(gpa);
    // So is the working memory of the decoder of a chunk.
    var work: pcodec.WorkMemory = .init(gpa);
    defer work.deinit();
    var page_scratch: pcodec.PageScratch = undefined;
    var n_read: u64 = 0;
    var chunk_i: u64 = 0;
    while (true) : (chunk_i += 1) {
        const next_type = (file.peekNumberType(&src, &diag) catch |err| {
            pcodec.errors.locateChunk(&diag, chunk_i);
            return failCodec(options.input, err, &diag);
        }) orelse break;
        // Past the range: the rest need not be read.
        if (n_read >= range.end) return;
        const chunk_type = number_type orelse next_type;
        number_type = chunk_type;
        const start = src.bytesConsumed();
        const n = switch (chunk_type) {
            inline else => |tag| try decompressChunk(tag.Type(), gpa, work.allocator(), &page_scratch, &file, &src, output, options, range, n_read, chunk_i, &scratch, &diag),
        };
        try seen.add(gpa, src.bytesConsumed() - start, n);
        n_read += n;
    }
    _ = try expectEnd(gpa, &file, &src, options.input, &diag, &seen);
}

/// Consumes the termination byte that `peekNumberType` found and refuses
/// anything after it but the chunk index of the chunks `seen`, byte for
/// byte. What follows the end of a file would be dropped without a word,
/// and the likely case is two files joined into one, whose second half of
/// numbers would be lost. Returns whether the index was there.
fn expectEnd(gpa: Allocator, file: *const standalone.FileDecompressor, src: *pcodec.Source, path: []const u8, diag: *pcodec.Diagnostics, seen: *const pcodec.chunk_index.Builder) RunError!bool {
    // Any number type will do: at the termination byte no chunk is made.
    const chunk = file.chunkDecompressor(u32, gpa, src, diag) catch |err| return failCodec(path, err, diag);
    std.debug.assert(chunk == null);
    const end = src.bytesConsumed();
    const next = src.peekByte() catch |err| return failCodec(path, err, diag);
    if (next == null) return false;
    var expected: std.Io.Writer.Allocating = .init(gpa);
    defer expected.deinit();
    seen.write(&expected.writer) catch return error.OutOfMemory;
    const is_index = restIs(src, expected.written()) catch |err| return failCodec(path, err, diag);
    if (!is_index) return failInput("{s}: the file ends at byte {d} and what follows is not its chunk index; files joined together are not supported", .{ path, end });
    return true;
}

/// Whether the stream holds exactly `expected` from here to its end.
fn restIs(src: *pcodec.Source, expected: []const u8) pcodec.Source.Error!bool {
    var rest = expected;
    while (rest.len > 0) {
        const piece = @min(rest.len, 1024);
        var reader = try src.begin(piece + pcodec.constants.overshoot_padding);
        const bytes = reader.readAlignedBytes(piece) catch return false;
        if (!std.mem.eql(u8, bytes, rest[0..piece])) return false;
        src.end(&reader) catch return false;
        rest = rest[piece..];
    }
    return try src.peekByte() == null;
}

/// Decompresses the next chunk, which `peekNumberType` announced, and
/// writes what of it lies in `range`. Returns its count of numbers.
fn decompressChunk(
    comptime T: type,
    gpa: Allocator,
    /// For the decoder of the chunk, whose memory is recycled.
    chunk_gpa: Allocator,
    page_scratch: *pcodec.PageScratch,
    file: *const standalone.FileDecompressor,
    src: *pcodec.Source,
    output: *Output,
    options: *const args_mod.Decompress,
    range: Range,
    n_before: u64,
    chunk_i: u64,
    scratch: *std.ArrayList(u64),
    diag: *pcodec.Diagnostics,
) RunError!u64 {
    // Reading the whole file, the limit also bounds the working memory a
    // chunk can claim.
    const allowed: usize = if (options.max_numbers != null and range.isAll()) std.math.cast(usize, options.max_numbers.? -| n_before) orelse std.math.maxInt(usize) else std.math.maxInt(usize);
    var chunk = file.chunkDecompressorWithScratch(T, chunk_gpa, page_scratch, src, allowed, diag) catch |err| {
        pcodec.errors.locateChunk(diag, chunk_i);
        return failCodec(options.input, err, diag);
    };
    // Not the termination byte: the caller has looked.
    var decompressor = chunk.?;
    _ = &chunk;
    defer decompressor.deinit(chunk_gpa);
    const lo: usize = @intCast(@min(range.first -| n_before, decompressor.n));
    const hi: usize = @intCast(@min(range.end -| n_before, decompressor.n));
    if (options.max_numbers) |limit| {
        const written_before = @min(@max(n_before, range.first), range.end) - range.first;
        if (written_before + (hi -| lo) > limit) return failInput("{s}: holds more than the allowed {d} numbers", .{ options.input, limit });
    }
    try scratch.resize(gpa, (decompressor.n * @sizeOf(T) + 7) / 8);
    const nums = std.mem.bytesAsSlice(T, std.mem.sliceAsBytes(scratch.items))[0..decompressor.n];
    _ = decompressor.read(nums) catch |err| {
        pcodec.errors.locateChunk(diag, chunk_i);
        return failCodec(options.input, err, diag);
    };
    if (hi > lo) try writeNumbers(T, output, nums[lo..hi]);
    return decompressor.n;
}

fn inspectFile(io: Io, gpa: Allocator, path: []const u8) RunError!void {
    var diag: pcodec.Diagnostics = .{};
    const input = try openInput(io, path);
    defer closeInput(io, path, input);
    var in_buffer: [io_buffer_size]u8 = undefined;
    var reader = input.readerStreaming(io, &in_buffer);
    var src: pcodec.Source = .initReader(&reader.interface);
    const file = standalone.FileDecompressor.init(&src, &diag) catch |err| return failCodec(path, err, &diag);

    var out_buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &out_buffer);
    const out = &stdout.interface;
    const result = inspectInto(gpa, &file, &src, out, path, &diag);
    // What was found before a failure is shown all the same.
    out.flush() catch return error.FileFailed;
    result catch |err| switch (err) {
        error.WriteFailed => return error.FileFailed,
        error.BadInput, error.OutOfMemory, error.FileFailed => |other| return other,
    };
}

fn inspectInto(
    gpa: Allocator,
    file: *const standalone.FileDecompressor,
    src: *pcodec.Source,
    out: *Io.Writer,
    path: []const u8,
    diag: *pcodec.Diagnostics,
) (RunError || Io.Writer.Error)!void {
    const format = file.formatVersion();
    try out.print("standalone version: {d}{s}\n", .{ file.standalone_version & 0x7f, if (file.standalone_version & standalone.extension_bit != 0) " (extended)" else "" });
    try out.print("format version: {d}.{d}{s}\n", .{ format.major, format.minor & 0x7f, if (format.isExtended()) " (extended)" else "" });
    try out.print("uniform type: {s}\n", .{if (file.uniform_type) |t| t.name() else "none"});
    try out.print("size hint: {d} numbers\n", .{file.n_hint});
    try out.print("chunk checksums: {s}\n", .{if (file.flags.chunk_checksums) "yes" else "no"});

    var seen: pcodec.chunk_index.Builder = .init(src.bytesConsumed());
    defer seen.deinit(gpa);
    var total_n: u64 = 0;
    var uncompressed_bytes: u64 = 0;
    var chunk_idx: usize = 0;
    while (true) : (chunk_idx += 1) {
        const number_type = (file.peekNumberType(src, diag) catch |err| return failCodec(path, err, diag)) orelse break;
        const start = src.bytesConsumed();
        const n = switch (number_type) {
            inline else => |tag| try inspectChunk(tag.Type(), gpa, file, src, out, path, chunk_idx, diag),
        };
        try out.print("  compressed size: {d} bytes\n", .{src.bytesConsumed() - start});
        try seen.add(gpa, src.bytesConsumed() - start, n);
        total_n += n;
        uncompressed_bytes += n * number_type.byteSize();
    }
    // The termination byte that ended the loop was looked at, not consumed.
    const compressed_bytes = src.bytesConsumed() + 1;
    try out.print("total: {d} numbers in {d} chunk(s), {d} bytes compressed, {d} bytes raw", .{ total_n, chunk_idx, compressed_bytes, uncompressed_bytes });
    if (compressed_bytes > 0 and uncompressed_bytes > 0) {
        try out.print(", ratio {d:.3}", .{@as(f64, @floatFromInt(uncompressed_bytes)) / @as(f64, @floatFromInt(compressed_bytes))});
    }
    try out.writeByte('\n');
    // Printed before the end is checked: a failure there shows after it.
    try out.flush();
    if (try expectEnd(gpa, file, src, path, diag, &seen)) {
        try out.print("chunk index: {d} bytes, matches the chunks\n", .{pcodec.chunk_index.size(chunk_idx).?});
    } else try out.print("chunk index: none\n", .{});
}

/// Describes one chunk and decodes it, which is the only way to find where
/// it ends. Returns its count of numbers.
fn inspectChunk(
    comptime T: type,
    gpa: Allocator,
    file: *const standalone.FileDecompressor,
    src: *pcodec.Source,
    out: *Io.Writer,
    path: []const u8,
    chunk_idx: usize,
    diag: *pcodec.Diagnostics,
) (RunError || Io.Writer.Error)!u64 {
    var chunk = (file.chunkDecompressor(T, gpa, src, diag) catch |err| return failCodec(path, err, diag)).?;
    defer chunk.deinit(gpa);
    try out.print("chunk {d}: {d} numbers of {s}\n", .{ chunk_idx, chunk.n, @typeName(T) });
    try pcodec.describe.writeChunkMeta(out, chunk.meta(), .of(T), "  ");
    var scratch: [pcodec.full_batch_n * 16]T = undefined;
    while (chunk.nRemaining() > 0) {
        _ = chunk.read(&scratch) catch |err| return failCodec(path, err, diag);
    }
    return chunk.n;
}

test "inspectInto describes every chunk and accounts for every byte" {
    const gpa = std.testing.allocator;
    var nums: [900]i32 = undefined;
    for (&nums, 0..) |*num, i| num.* = @intCast(i * 3);
    const config: pcodec.ChunkConfig = .{ .paging_spec = .{ .equal_pages_up_to = 300 } };
    const bytes = try standalone.compress(i32, gpa, &nums, &config, .{ .chunk_checksums = true });
    defer gpa.free(bytes);

    var src: pcodec.Source = .initSlice(bytes);
    var diag: pcodec.Diagnostics = .{};
    const file = try standalone.FileDecompressor.init(&src, &diag);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try inspectInto(gpa, &file, &src, &out.writer, "test", &diag);

    const report = out.written();
    try std.testing.expect(std.mem.indexOf(u8, report, "standalone version: 1 (extended)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "format version: 4.1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "uniform type: i32\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "chunk checksums: yes\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "chunk 2: 300 numbers of i32\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "chunk 3:") == null);
    // The total is the size of the file, termination byte included, but
    // for the chunk index after it.
    var expected: [128]u8 = undefined;
    const index_size = pcodec.chunk_index.size(3).?;
    const total = try std.fmt.bufPrint(&expected, "total: 900 numbers in 3 chunk(s), {d} bytes compressed, 3600 bytes raw, ratio ", .{bytes.len - index_size});
    try std.testing.expect(std.mem.indexOf(u8, report, total) != null);
    const index_line = try std.fmt.bufPrint(&expected, "chunk index: {d} bytes, matches the chunks\n", .{index_size});
    try std.testing.expect(std.mem.indexOf(u8, report, index_line) != null);
}

test {
    _ = @import("test-args.zig");
    _ = @import("test-media.zig");
    _ = @import("test-input.zig");
}
