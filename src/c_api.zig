//! The C interface. `include/pcodec.h` declares it:
//!
//!   * one-call compression and decompression of standalone files between
//!     buffers the caller owns, on one thread or several (this file);
//!   * streaming compression and decompression through the program's own
//!     write and read functions, chunk by chunk (`c_stream.zig`);
//!   * the wrapped format, whose header, chunk metadata and pages the
//!     program stores where it likes (`c_wrapped.zig`).
//!
//! Rules of this boundary:
//!   * every pointer and length is checked before use: a null pointer with a
//!     nonzero length, a misaligned array of numbers, overlapping buffers
//!     and sizes that overflow are invalid arguments, not undefined
//!     behaviour;
//!   * every kind of failure has its own status, so a destination that is
//!     too small is never mistaken for corrupt data;
//!   * nothing is forced on the caller: 8-bit numbers need `enable_8_bit`,
//!     as they do in the Zig interface, and threads are started only when
//!     the caller asks for more than one;
//!   * the process is the program's: no signal disposition is touched, the
//!     library's threads block the asynchronous signals, and the program's
//!     read and write functions are called on the program's own thread
//!     (`c_io.zig`);
//!   * nothing unwinds. Working memory comes from the host's `malloc`
//!     and is released before a function returns, or with its handle.

const std = @import("std");
const build_options = @import("build_options");
const constants = @import("constants.zig");
const errors = @import("errors.zig");
const standalone = @import("standalone.zig");
const parallel = @import("parallel.zig");
const c_io = @import("c_io.zig");
const c_stream = @import("c_stream.zig");
const c_wrapped = @import("c_wrapped.zig");
const ChunkConfig = @import("chunk_config.zig").ChunkConfig;
const NumberType = @import("number.zig").NumberType;
const Source = @import("io/source.zig").Source;

/// A library does not write to the standard error of its host: only errors
/// would be logged, and this library logs none.
pub const std_options: std.Options = .{ .log_level = .err };

/// Drop the DWARF unwinder and 256 KiB signal stack from the C libraries.
pub const panic = if (@import("builtin").is_test)
    std.debug.FullPanic(std.debug.defaultPanic)
else
    std.debug.no_panic;

/// The functions of `include/pcodec.h`.
pub const exported = .{
    "pcodec_abi_version",
    "pcodec_chunk_config_init",
    "pcodec_status_message",
    "pcodec_last_error",
    "pcodec_standalone_max_compressed_size",
    "pcodec_standalone_compress",
    "pcodec_standalone_decompress",
    "pcodec_standalone_decompress_threads",
    "pcodec_standalone_peek",
    "pcodec_compressor_new",
    "pcodec_compressor_write",
    "pcodec_compressor_finish",
    "pcodec_compressor_free",
    "pcodec_decompressor_new",
    "pcodec_decompressor_info",
    "pcodec_decompressor_read",
    "pcodec_decompressor_free",
    "pcodec_wrapped_header_size",
    "pcodec_wrapped_write_header",
    "pcodec_wrapped_max_chunk_size",
    "pcodec_wrapped_chunk_new",
    "pcodec_wrapped_chunk_page_count",
    "pcodec_wrapped_chunk_page_n",
    "pcodec_wrapped_chunk_write_meta",
    "pcodec_wrapped_chunk_write_page",
    "pcodec_wrapped_chunk_free",
    "pcodec_wrapped_reader_new",
    "pcodec_wrapped_reader_free",
    "pcodec_wrapped_chunk_reader_new",
    "pcodec_wrapped_chunk_reader_decode_page",
    "pcodec_wrapped_chunk_reader_free",
};

comptime {
    // A library with one copy of the codec exports the functions from here.
    // One with a copy per processor level exports them from
    // `dispatch/c.zig`, which calls the copy for the processor it runs on.
    if (build_options.c_exports) {
        for (exported) |name| @export(&@field(@This(), name), .{ .name = name });
    }
}

/// Raised when a function or a struct changes incompatibly.
pub const abi_version: u32 = 1;

pub const Status = enum(c_int) {
    ok = 0,
    /// A null pointer with a nonzero length, a misaligned or overlapping
    /// buffer, an unknown number type or an invalid configuration.
    invalid_argument = 1,
    out_of_memory = 2,
    /// The destination cannot hold the result. What was written is valid.
    dst_too_small = 3,
    /// The input is not a pco file, or is damaged.
    corrupt = 4,
    /// The input ends before the file does.
    insufficient_data = 5,
    /// The file holds numbers of another type than asked for.
    type_mismatch = 6,
    /// The program's read or write function reported a failure.
    io_error = 7,
};

/// `pcodec_chunk_config` of the header.
pub const Config = extern struct {
    /// `sizeof(pcodec_chunk_config)` as the caller was compiled with: how
    /// the library tells which fields it may read.
    struct_size: u32 = @sizeOf(Config),
    compression_level: u32 = constants.default_compression_level,
    /// Numbers per chunk; 0 for the default.
    max_page_n: u64 = 0,
    enable_8_bit: u8 = 0,
    chunk_checksums: u8 = 0,
    /// 0: cost-balanced bins; 1: bins of equal count, as the reference pco.
    bins: u8 = 0,
    /// 1 to write no chunk index. It was reserved and zero in the first
    /// layout, so programs built before it existed get the index.
    omit_index: u8 = 0,
    /// Threads for compression, the caller's included: 0 and 1 mean one.
    /// It was reserved and zero in the first layout, so programs built
    /// before it existed get one thread.
    threads: u32 = 0,
};

comptime {
    // Aligned as `uint64_t` in a C struct: to 8 bytes, to 4 on i386.
    std.debug.assert(@sizeOf(Config) == 24 and @alignOf(Config) == @alignOf(u64));
    std.debug.assert(@offsetOf(Config, "threads") == 20);
}

/// The most threads a call may ask for.
pub const max_threads = 1024;

/// `pcodec_writer`: where streaming compression puts its bytes.
pub const Writer = extern struct {
    context: ?*anyopaque,
    /// Takes all `len` bytes; returns 0, or nonzero for a failure.
    write: ?*const fn (context: ?*anyopaque, bytes: ?*const anyopaque, len: usize) callconv(.c) c_int,
};

/// `pcodec_reader`: where streaming decompression takes its bytes from.
pub const Reader = extern struct {
    context: ?*anyopaque,
    /// Reads up to `cap` bytes into `buffer`: returns how many, 0 at the end
    /// of the input, or a negative number for a failure.
    read: ?*const fn (context: ?*anyopaque, buffer: ?*anyopaque, cap: usize) callconv(.c) isize,
};

/// `pcodec_error_info`: the last failure of a call on this thread.
pub const ErrorInfo = extern struct {
    /// `sizeof(pcodec_error_info)` as the caller was compiled with.
    struct_size: u32 = @sizeOf(ErrorInfo),
    /// The status the call returned; `PCODEC_OK` if none failed yet.
    status: c_int = 0,
    /// A `pcodec_reason`: `errors.Reason` by number.
    reason: u32 = 0,
    reserved: u32 = 0,
    /// The offset in bytes from the start of the input at which the problem
    /// was noticed, or -1.
    byte_offset: i64 = -1,
    /// The chunk being read, counted from 0, or -1.
    chunk: i64 = -1,
    /// The name of the reason, as `checksum_mismatch`; never null.
    reason_name: [*:0]const u8 = "none",
};

/// The last failure of a call on this thread, for `pcodec_last_error`. Each
/// copy of the codec in a library has its own, and the dispatcher sends
/// every call of a process to the same copy.
threadlocal var last_error: struct { status: Status, diag: errors.Diagnostics } = .{ .status = .ok, .diag = .{} };

/// The exported function of `impl`, whose last parameter takes the
/// diagnostics of the call: the same parameters but that one, and a failure
/// remembered for `pcodec_last_error`.
pub fn Settled(comptime impl: anytype) type {
    const info = @typeInfo(@TypeOf(impl)).@"fn";
    const P = struct {
        fn of(comptime i: usize) type {
            return info.param_types[i].?;
        }
    }.of;
    return struct {
        fn call(args: anytype) Status {
            var diag: errors.Diagnostics = .{};
            const status: Status = @bitCast(@backingInt(@call(.auto, impl, args ++ .{&diag})));
            if (status != .ok) last_error = .{ .status = status, .diag = diag };
            return status;
        }

        pub const function = switch (info.param_types.len - 1) {
            1 => struct {
                fn f(a: P(0)) callconv(.c) Status {
                    return call(.{a});
                }
            }.f,
            2 => struct {
                fn f(a: P(0), b: P(1)) callconv(.c) Status {
                    return call(.{ a, b });
                }
            }.f,
            3 => struct {
                fn f(a: P(0), b: P(1), c: P(2)) callconv(.c) Status {
                    return call(.{ a, b, c });
                }
            }.f,
            4 => struct {
                fn f(a: P(0), b: P(1), c: P(2), d: P(3)) callconv(.c) Status {
                    return call(.{ a, b, c, d });
                }
            }.f,
            5 => struct {
                fn f(a: P(0), b: P(1), c: P(2), d: P(3), e: P(4)) callconv(.c) Status {
                    return call(.{ a, b, c, d, e });
                }
            }.f,
            6 => struct {
                fn f(a: P(0), b: P(1), c: P(2), d: P(3), e: P(4), g: P(5)) callconv(.c) Status {
                    return call(.{ a, b, c, d, e, g });
                }
            }.f,
            7 => struct {
                fn f(a: P(0), b: P(1), c: P(2), d: P(3), e: P(4), g: P(5), h: P(6)) callconv(.c) Status {
                    return call(.{ a, b, c, d, e, g, h });
                }
            }.f,
            else => @compileError("add an arity"),
        };
    };
}

/// Fills `info` with the last failure of a call on this thread: its status,
/// reason and place. Calls that succeed leave it as it is.
pub fn pcodec_last_error(info: ?*ErrorInfo) callconv(.c) Status {
    const out = info orelse return .invalid_argument;
    // Bytewise, as the configuration: nothing is read before the size.
    const bytes: [*]const u8 = @ptrCast(out);
    if (std.mem.readInt(u32, bytes[0..4], @import("builtin").cpu.arch.endian()) != @sizeOf(ErrorInfo)) return .invalid_argument;
    const last = last_error;
    out.* = .{
        .status = @backingInt(last.status),
        .reason = @backingInt(last.diag.reason),
        .byte_offset = if (last.diag.byte_offset) |offset| std.math.cast(i64, offset) orelse -1 else -1,
        .chunk = if (last.diag.chunk) |chunk| std.math.cast(i64, chunk) orelse -1 else -1,
        .reason_name = @tagName(last.diag.reason),
    };
    return .ok;
}

/// The handles of the header, opaque to the program.
pub const Compressor = opaque {};
pub const Decompressor = opaque {};
pub const WrappedChunk = opaque {};
pub const WrappedReader = opaque {};
pub const WrappedChunkReader = opaque {};

/// The `malloc` of the host, which every program that takes a C library
/// has, thread-safe, and which a host that replaces it accounts for, as a
/// database that tracks the memory of its queries does. Zig's own
/// allocator maps the working memory of every call afresh from 64 KB up:
/// half again the time of decompressing a block of 8192 numbers went to
/// those page faults. In the tests, the testing allocator: a handle that is
/// not freed, or memory a call keeps, fails the test.
pub const work_allocator = if (@import("builtin").is_test) std.testing.allocator else std.heap.c_allocator;

pub const Settings = struct {
    config: ChunkConfig,
    options: standalone.CompressOptions,
    /// At least one.
    threads: u32,
};

/// Checks and translates the caller's configuration; null stands for the
/// defaults. Returns null if it is invalid.
pub fn readSettings(config: ?*const Config) ?Settings {
    var c: Config = .{};
    if (config) |ptr| {
        // Bytewise: nothing is assumed about the pointer or the size of
        // what it points to before the size has been read.
        const bytes: [*]const u8 = @ptrCast(ptr);
        if (std.mem.readInt(u32, bytes[0..4], @import("builtin").cpu.arch.endian()) != @sizeOf(Config)) return null;
        @memcpy(std.mem.asBytes(&c), bytes[0..@sizeOf(Config)]);
    }
    if (c.enable_8_bit > 1 or c.chunk_checksums > 1 or c.bins > 1 or c.omit_index > 1) return null;
    if (c.max_page_n > constants.max_entries) return null;
    if (c.threads > max_threads) return null;
    return .{
        .config = .{
            .compression_level = c.compression_level,
            .paging_spec = .{ .equal_pages_up_to = if (c.max_page_n == 0) constants.default_max_page_n else @intCast(c.max_page_n) },
            .bin_spec = if (c.bins == 0) .cost_balanced else .equal_count,
            .enable_8_bit = c.enable_8_bit == 1,
        },
        .options = .{ .chunk_checksums = c.chunk_checksums == 1, .index = c.omit_index == 0 },
        .threads = @max(c.threads, 1),
    };
}

/// A caller's buffer as an address range, or null if the pointer and the
/// length cannot describe one. An empty buffer may have any pointer.
pub const Span = struct {
    start: usize,
    len: usize,

    pub fn of(ptr: ?*const anyopaque, count: usize, item_size: usize, alignment: usize) ?Span {
        if (count == 0) return .{ .start = 0, .len = 0 };
        const start = @intFromPtr(ptr orelse return null);
        if (start % alignment != 0) return null;
        const len = std.math.mul(usize, count, item_size) catch return null;
        _ = std.math.add(usize, start, len) catch return null;
        return .{ .start = start, .len = len };
    }

    pub fn overlaps(a: Span, b: Span) bool {
        if (a.len == 0 or b.len == 0) return false;
        return a.start < b.start + b.len and b.start < a.start + a.len;
    }

    pub fn bytes(span: Span) []u8 {
        if (span.len == 0) return &.{};
        return @as([*]u8, @ptrFromInt(span.start))[0..span.len];
    }

    pub fn numbers(span: Span, comptime T: type) []T {
        if (span.len == 0) return &.{};
        return @as([*]T, @ptrFromInt(span.start))[0 .. span.len / @sizeOf(T)];
    }
};

pub fn decompressStatus(err: errors.DecompressError, reason: errors.Reason) Status {
    return switch (err) {
        error.Corruption => if (reason == .number_type_mismatch) .type_mismatch else .corrupt,
        error.InsufficientData => .insufficient_data,
        // A slice cannot fail to be read; a reader of the program's can.
        error.ReadFailed => .io_error,
        error.InvalidArgument => if (reason == .number_type_mismatch) .type_mismatch else .invalid_argument,
        error.OutOfMemory => .out_of_memory,
    };
}

pub fn pcodec_abi_version() callconv(.c) u32 {
    return abi_version;
}

/// Fills `config` with the defaults.
pub fn pcodec_chunk_config_init(config: ?*Config) callconv(.c) void {
    if (config) |ptr| ptr.* = .{};
}

/// A short description of a status, never null.
pub fn pcodec_status_message(status: c_int) callconv(.c) [*:0]const u8 {
    const known = std.enums.fromInt(Status, status) orelse return "unknown status";
    return switch (known) {
        .ok => "success",
        .invalid_argument => "invalid argument",
        .out_of_memory => "out of memory",
        .dst_too_small => "destination too small",
        .corrupt => "corrupt or unsupported data",
        .insufficient_data => "input ends too early",
        .type_mismatch => "number type mismatch",
        .io_error => "read or write function failed",
    };
}

/// The most bytes `pcodec_standalone_compress` can write for `n` numbers
/// with `config`, its paging included.
pub const pcodec_standalone_max_compressed_size = Settled(impl_standalone_max_compressed_size).function;

fn impl_standalone_max_compressed_size(n: usize, number_type: u8, config: ?*const Config, size_out: ?*usize, diag: *errors.Diagnostics) Status {
    const out = size_out orelse return .invalid_argument;
    out.* = 0;
    const settings = readSettings(config) orelse return .invalid_argument;
    const tag = NumberType.fromByte(number_type) orelse return .invalid_argument;
    settings.config.validate(tag, diag) catch return .invalid_argument;
    out.* = standalone.guarantee.fileSize(tag, n, settings.config.paging_spec, settings.options) catch {
        diag.reason = .size_overflow;
        return .invalid_argument;
    };
    return .ok;
}

/// Compresses `n` numbers at `nums` into a standalone file at `dst`, on
/// `config.threads` threads.
pub const pcodec_standalone_compress = Settled(impl_standalone_compress).function;

fn impl_standalone_compress(
    nums: ?*const anyopaque,
    n: usize,
    number_type: u8,
    config: ?*const Config,
    dst: ?*anyopaque,
    dst_cap: usize,
    written_out: ?*usize,
    diag: *errors.Diagnostics,
) Status {
    const out = written_out orelse return .invalid_argument;
    out.* = 0;
    const settings = readSettings(config) orelse return .invalid_argument;
    const tag = NumberType.fromByte(number_type) orelse return .invalid_argument;
    const dst_span = Span.of(dst, dst_cap, 1, 1) orelse return .invalid_argument;
    switch (tag) {
        inline else => |known| {
            const T = known.Type();
            const src_span = Span.of(nums, n, @sizeOf(T), @alignOf(T)) orelse return .invalid_argument;
            if (src_span.overlaps(dst_span)) return .invalid_argument;
            var writer: std.Io.Writer = .fixed(dst_span.bytes());
            compressAs(T, src_span.numbers(T), &settings, &writer, diag) catch |err| return switch (err) {
                error.InvalidArgument => .invalid_argument,
                error.OutOfMemory => .out_of_memory,
                // The only way a fixed writer fails.
                error.WriteFailed => .dst_too_small,
                // Nothing here cancels.
                error.Canceled => unreachable,
            };
            out.* = writer.buffered().len;
            return .ok;
        },
    }
}

fn compressAs(comptime T: type, nums: []const T, settings: *const Settings, writer: *std.Io.Writer, diag: *errors.Diagnostics) parallel.Error!void {
    if (settings.threads == 1) {
        var options = settings.options;
        options.diagnostics = diag;
        return standalone.compressInto(T, work_allocator, nums, &settings.config, writer, options);
    }
    var shield: c_io.SignalShield = .raise();
    defer shield.lower();
    var threaded = c_io.threadedIo(settings.threads);
    defer threaded.deinit();
    return parallel.compressInto(T, threaded.io(), work_allocator, nums, &settings.config, writer, .{
        .diagnostics = diag,
        .chunk_checksums = settings.options.chunk_checksums,
        .index = settings.options.index,
        .reuse_decisions = settings.options.reuse_decisions,
        .max_concurrent_chunks = settings.threads,
    });
}

/// Decompresses the standalone file at `src` into up to `dst_cap` numbers
/// at `dst`.
pub const pcodec_standalone_decompress = Settled(impl_standalone_decompress).function;

fn impl_standalone_decompress(
    src: ?*const anyopaque,
    src_len: usize,
    number_type: u8,
    dst: ?*anyopaque,
    dst_cap: usize,
    n_out: ?*usize,
    diag: *errors.Diagnostics,
) Status {
    return impl_standalone_decompress_threads(src, src_len, number_type, 1, dst, dst_cap, n_out, diag);
}

/// `pcodec_standalone_decompress` that decodes up to `threads` chunks at a
/// time, where the file has a chunk index.
pub const pcodec_standalone_decompress_threads = Settled(impl_standalone_decompress_threads).function;

fn impl_standalone_decompress_threads(
    src: ?*const anyopaque,
    src_len: usize,
    number_type: u8,
    threads: u32,
    dst: ?*anyopaque,
    dst_cap: usize,
    n_out: ?*usize,
    diag: *errors.Diagnostics,
) Status {
    const out = n_out orelse return .invalid_argument;
    out.* = 0;
    if (threads > max_threads) return .invalid_argument;
    const tag = NumberType.fromByte(number_type) orelse return .invalid_argument;
    const src_span = Span.of(src, src_len, 1, 1) orelse return .invalid_argument;
    switch (tag) {
        inline else => |known| {
            const T = known.Type();
            const dst_span = Span.of(dst, dst_cap, @sizeOf(T), @alignOf(T)) orelse return .invalid_argument;
            if (src_span.overlaps(dst_span)) return .invalid_argument;
            const progress = decompressAs(T, src_span.bytes(), dst_span.numbers(T), @max(threads, 1), diag) catch |err| {
                return decompressStatus(err, diag.reason);
            };
            out.* = progress.n_processed;
            return if (progress.finished) .ok else .dst_too_small;
        },
    }
}

fn decompressAs(comptime T: type, src: []const u8, dst: []T, threads: u32, diag: *errors.Diagnostics) errors.DecompressError!@import("progress.zig").Progress {
    if (threads == 1) return standalone.decompressInto(T, work_allocator, src, dst, .{ .diagnostics = diag });
    var shield: c_io.SignalShield = .raise();
    defer shield.lower();
    var threaded = c_io.threadedIo(threads);
    defer threaded.deinit();
    return parallel.decompressInto(T, threaded.io(), work_allocator, src, dst, .{ .diagnostics = diag, .max_concurrent_chunks = threads });
}

/// Reads the header of the standalone file at `src`: the type of its
/// numbers (0 if it does not say and has no chunk) and the count of numbers
/// its writer announced. The count is a hint that a hostile file can set to
/// anything: use it to size a first buffer, never trust it.
pub const pcodec_standalone_peek = Settled(impl_standalone_peek).function;

fn impl_standalone_peek(src: ?*const anyopaque, src_len: usize, number_type_out: ?*u8, n_hint_out: ?*u64, diag: *errors.Diagnostics) Status {
    if (number_type_out) |out| out.* = 0;
    if (n_hint_out) |out| out.* = 0;
    const span = Span.of(src, src_len, 1, 1) orelse return .invalid_argument;
    var source: Source = .initSlice(span.bytes());
    const file = standalone.FileDecompressor.init(&source, diag) catch |err| return decompressStatus(err, diag.reason);
    const number_type = file.uniform_type orelse (file.peekNumberType(&source, diag) catch |err| return decompressStatus(err, diag.reason));
    if (number_type_out) |out| out.* = if (number_type) |known| known.toByte() else 0;
    if (n_hint_out) |out| out.* = file.n_hint;
    return .ok;
}

pub const pcodec_compressor_new = c_stream.pcodec_compressor_new;
pub const pcodec_compressor_write = c_stream.pcodec_compressor_write;
pub const pcodec_compressor_finish = c_stream.pcodec_compressor_finish;
pub const pcodec_compressor_free = c_stream.pcodec_compressor_free;
pub const pcodec_decompressor_new = c_stream.pcodec_decompressor_new;
pub const pcodec_decompressor_info = c_stream.pcodec_decompressor_info;
pub const pcodec_decompressor_read = c_stream.pcodec_decompressor_read;
pub const pcodec_decompressor_free = c_stream.pcodec_decompressor_free;

pub const pcodec_wrapped_header_size = c_wrapped.pcodec_wrapped_header_size;
pub const pcodec_wrapped_write_header = c_wrapped.pcodec_wrapped_write_header;
pub const pcodec_wrapped_max_chunk_size = c_wrapped.pcodec_wrapped_max_chunk_size;
pub const pcodec_wrapped_chunk_new = c_wrapped.pcodec_wrapped_chunk_new;
pub const pcodec_wrapped_chunk_page_count = c_wrapped.pcodec_wrapped_chunk_page_count;
pub const pcodec_wrapped_chunk_page_n = c_wrapped.pcodec_wrapped_chunk_page_n;
pub const pcodec_wrapped_chunk_write_meta = c_wrapped.pcodec_wrapped_chunk_write_meta;
pub const pcodec_wrapped_chunk_write_page = c_wrapped.pcodec_wrapped_chunk_write_page;
pub const pcodec_wrapped_chunk_free = c_wrapped.pcodec_wrapped_chunk_free;
pub const pcodec_wrapped_reader_new = c_wrapped.pcodec_wrapped_reader_new;
pub const pcodec_wrapped_reader_free = c_wrapped.pcodec_wrapped_reader_free;
pub const pcodec_wrapped_chunk_reader_new = c_wrapped.pcodec_wrapped_chunk_reader_new;
pub const pcodec_wrapped_chunk_reader_decode_page = c_wrapped.pcodec_wrapped_chunk_reader_decode_page;
pub const pcodec_wrapped_chunk_reader_free = c_wrapped.pcodec_wrapped_chunk_reader_free;

test "readSettings rejects what it cannot honour" {
    try std.testing.expect(readSettings(null) != null);
    var config: Config = .{};
    try std.testing.expect(readSettings(&config) != null);
    config.struct_size = 16;
    try std.testing.expect(readSettings(&config) == null);
    config = .{ .enable_8_bit = 2 };
    try std.testing.expect(readSettings(&config) == null);
    config = .{ .bins = 7 };
    try std.testing.expect(readSettings(&config) == null);
    config = .{ .max_page_n = constants.max_entries + 1 };
    try std.testing.expect(readSettings(&config) == null);
    config = .{ .omit_index = 2 };
    try std.testing.expect(readSettings(&config) == null);
    config = .{ .omit_index = 1 };
    try std.testing.expect(!readSettings(&config).?.options.index);
    try std.testing.expect(readSettings(null).?.options.index);
    config = .{ .threads = max_threads + 1 };
    try std.testing.expect(readSettings(&config) == null);

    config = .{ .max_page_n = 1000, .chunk_checksums = 1, .bins = 1, .enable_8_bit = 1, .compression_level = 3, .threads = 4 };
    const settings = readSettings(&config).?;
    try std.testing.expectEqual(@as(usize, 1000), settings.config.paging_spec.equal_pages_up_to);
    try std.testing.expectEqual(@as(usize, 3), settings.config.compression_level);
    try std.testing.expect(settings.config.enable_8_bit and settings.options.chunk_checksums);
    try std.testing.expect(settings.config.bin_spec == .equal_count);
    try std.testing.expectEqual(@as(u32, 4), settings.threads);
    try std.testing.expectEqual(@as(u32, 1), readSettings(null).?.threads);
}

test "Span.of checks null, alignment and overflow; overlaps is exact" {
    var words: [4]u64 = undefined;
    try std.testing.expect(Span.of(null, 0, 8, 8) != null);
    try std.testing.expect(Span.of(null, 1, 8, 8) == null);
    try std.testing.expect(Span.of(&words, 4, 8, 8) != null);
    const odd: *const anyopaque = @ptrFromInt(@intFromPtr(&words) + 1);
    try std.testing.expect(Span.of(odd, 1, 8, 8) == null);
    try std.testing.expect(Span.of(odd, 1, 1, 1) != null);
    try std.testing.expect(Span.of(&words, std.math.maxInt(usize) / 4, 8, 8) == null);
    try std.testing.expect(Span.of(&words, std.math.maxInt(usize) / 8, 8, 8) == null);

    const a: Span = .{ .start = 100, .len = 10 };
    try std.testing.expect(a.overlaps(.{ .start = 109, .len = 5 }));
    try std.testing.expect(!a.overlaps(.{ .start = 110, .len = 5 }));
    try std.testing.expect(!a.overlaps(.{ .start = 90, .len = 10 }));
    try std.testing.expect(a.overlaps(.{ .start = 90, .len = 11 }));
    try std.testing.expect(!a.overlaps(.{ .start = 105, .len = 0 }));
}
