//! The two functions of the C interface of ClickHouse's `PCO` codec
//! (`contrib/pcodec-cmake/include/pco.h` in ClickHouse), implemented with
//! pcodec.zig, for `tools/clickhouse-bench.sh`. They behave as ClickHouse's
//! Rust wrapper does, so that its tests and its codec run on either:
//!
//! * `pco_compress` writes one standalone stream without the chunk index,
//!   at the given level, 8-bit numbers allowed; `PCO_WONT_FIT` when it would
//!   not fit the destination;
//! * `pco_decompress` takes the stream's own number type, which must be
//!   `expected_number_type` unless that is 0 and must have the declared
//!   width, and requires exactly `n_values` numbers and nothing after the
//!   end of the stream; an empty stream only for no numbers;
//! * either buffer may be unaligned; every failure is `PCO_ERROR`.
//!
//! The names carry `shim_options.prefix`: the codec of a ClickHouse built
//! with both implementations calls them through a dispatcher, and the tests
//! of the Rust wrapper link them by their own names. Working memory comes
//! from the host's `malloc`, as the Rust wrapper's does.

const std = @import("std");
const pcodec = @import("pcodec");
const prefix = @import("shim_options").prefix;

const standalone = pcodec.standalone;
const NumberType = pcodec.NumberType;
const Source = pcodec.Source;

pub const panic = std.debug.no_panic;

const pco_ok: i32 = 0;
const pco_wont_fit: i32 = 1;
const pco_error: i32 = -1;

const gpa = std.heap.c_allocator;

comptime {
    @export(&compress, .{ .name = prefix ++ "pco_compress" });
    @export(&decompress, .{ .name = prefix ++ "pco_decompress" });
}

fn compress(number_type: u8, src: ?[*]const u8, n_values: u64, compression_level: i32, dst: ?[*]u8, dst_capacity: u64, out_size: ?*u64) callconv(.c) i32 {
    const src_ptr = src orelse return pco_error;
    const dst_ptr = dst orelse return pco_error;
    const out = out_size orelse return pco_error;
    if (compression_level < 0) return pco_error;
    const nt = NumberType.fromByte(number_type) orelse return pco_error;
    const n = std.math.cast(usize, n_values) orelse return pco_error;
    const cap = std.math.cast(usize, dst_capacity) orelse return pco_error;
    switch (nt) {
        inline else => |tag| return compressTyped(tag.Type(), src_ptr, n, @intCast(compression_level), dst_ptr[0..cap], out),
    }
}

fn compressTyped(comptime T: type, src: [*]const u8, n: usize, level: usize, dst: []u8, out_size: *u64) i32 {
    const bytes = src[0 .. n * @sizeOf(T)];
    // An unaligned source is copied into an aligned buffer first.
    var owned: ?[]T = null;
    defer if (owned) |copy| gpa.free(copy);
    const nums: []const T = if (@intFromPtr(src) % @alignOf(T) == 0)
        @as([*]const T, @ptrCast(@alignCast(src)))[0..n]
    else blk: {
        const copy = gpa.alloc(T, n) catch return pco_error;
        @memcpy(std.mem.sliceAsBytes(copy), bytes);
        owned = copy;
        break :blk copy;
    };
    const config: pcodec.ChunkConfig = .{ .compression_level = level, .enable_8_bit = @sizeOf(T) == 1 };
    var writer: std.Io.Writer = .fixed(dst);
    standalone.compressInto(T, gpa, nums, &config, &writer, .{ .index = false, .reuse_decisions = false }) catch |err| return switch (err) {
        error.WriteFailed => pco_wont_fit,
        else => pco_error,
    };
    out_size.* = writer.end;
    return pco_ok;
}

fn decompress(element_width: u32, expected_number_type: u8, src: ?[*]const u8, src_size: u64, dst: ?[*]u8, n_values: u64, dst_capacity: u64) callconv(.c) i32 {
    const src_ptr = src orelse return pco_error;
    const dst_ptr = dst orelse return pco_error;
    const n = std.math.cast(usize, n_values) orelse return pco_error;
    const cap = std.math.cast(usize, dst_capacity) orelse return pco_error;
    const len = std.math.cast(usize, src_size) orelse return pco_error;
    const bytes = src_ptr[0..len];

    var source: Source = .initSlice(bytes);
    const file = standalone.FileDecompressor.init(&source, null) catch return pco_error;
    const nt = (file.peekNumberType(&source, null) catch return pco_error) orelse {
        // A well-formed empty stream ends right at the termination byte, and
        // only no numbers come from it.
        return if (n == 0 and len - source.bytesConsumed() == 1) pco_ok else pco_error;
    };
    if (expected_number_type != 0 and @backingInt(nt) != expected_number_type) return pco_error;
    if (nt.byteSize() != element_width) return pco_error;
    switch (nt) {
        inline else => |tag| return decompressTyped(tag.Type(), &file, &source, bytes.len, dst_ptr, n, cap),
    }
}

fn decompressTyped(comptime T: type, file: *const standalone.FileDecompressor, source: *Source, src_len: usize, dst: [*]u8, n: usize, cap: usize) i32 {
    const needed = std.math.mul(usize, n, @sizeOf(T)) catch return pco_error;
    if (needed > cap) return pco_error;
    // An unaligned destination gets the numbers through an aligned buffer.
    const aligned = @intFromPtr(dst) % @alignOf(T) == 0;
    const out: []T = if (aligned)
        @as([*]T, @ptrCast(@alignCast(dst)))[0..n]
    else
        gpa.alloc(T, n) catch return pco_error;
    defer if (!aligned) gpa.free(out);

    // Straight from `malloc`: a block of a column is one chunk, and the
    // working memory of a chunk recycled for the next (`WorkMemory`) only
    // cost a region of 64 KB per call, which the allocators of databases
    // (jemalloc in ClickHouse) do not keep per thread as they do small ones.
    const chunk_gpa = gpa;
    var scratch: standalone.PageScratch = undefined;
    var rest = out;
    while (true) {
        var chunk = (file.chunkDecompressorWithScratch(T, chunk_gpa, &scratch, source, rest.len, null) catch return pco_error) orelse break;
        defer chunk.deinit(chunk_gpa);
        // More numbers than asked for: a mismatched block.
        if (chunk.n > rest.len) return pco_error;
        const progress = chunk.read(rest[0..chunk.n]) catch return pco_error;
        if (!progress.finished or progress.n_processed != chunk.n) return pco_error;
        rest = rest[chunk.n..];
    }
    // Fewer numbers than asked for, or bytes after the end of the stream.
    if (rest.len != 0 or source.bytesConsumed() != src_len) return pco_error;
    if (!aligned) @memcpy(dst[0..needed], std.mem.sliceAsBytes(out));
    return pco_ok;
}
