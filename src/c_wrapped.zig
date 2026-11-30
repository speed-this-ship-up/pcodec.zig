//! The wrapped format through the C interface: the pieces a container
//! format stores where it likes, between buffers of the program's. A file
//! header once; for each chunk its metadata and its pages, the count of
//! numbers of each page kept by the container. Reading takes the same
//! pieces back.
//!
//! A compressed chunk and a chunk reader do not change once made: several
//! pages of one chunk may be written, or decoded, on several threads at the
//! same time.

const std = @import("std");
const c_api = @import("c_api.zig");
const errors = @import("errors.zig");
const wrapped = @import("wrapped.zig");
const chunk_core = @import("decompress/chunk.zig");
const NumberType = @import("number.zig").NumberType;
const Source = @import("io/source.zig").Source;
const Status = c_api.Status;
const Span = c_api.Span;
const gpa = c_api.work_allocator;

/// The most bytes `pcodec_wrapped_write_header` writes.
pub fn pcodec_wrapped_header_size() callconv(.c) usize {
    return wrapped.guarantee.headerSize();
}

/// Writes the header of a wrapped file to `dst`.
pub const pcodec_wrapped_write_header = c_api.Settled(impl_wrapped_write_header).function;

fn impl_wrapped_write_header(dst: ?*anyopaque, dst_cap: usize, written_out: ?*usize, diag: *errors.Diagnostics) Status {
    _ = diag;
    const out = written_out orelse return .invalid_argument;
    out.* = 0;
    const span = Span.of(dst, dst_cap, 1, 1) orelse return .invalid_argument;
    var writer: std.Io.Writer = .fixed(span.bytes());
    const file: wrapped.FileCompressor = .init(.{});
    file.writeHeader(&writer) catch |err| return writeStatus(err);
    out.* = writer.buffered().len;
    return .ok;
}

/// The most bytes the metadata and all pages of a chunk of `n` numbers of
/// `number_type` take together, however it is paged; a bound for each of
/// them too.
pub const pcodec_wrapped_max_chunk_size = c_api.Settled(impl_wrapped_max_chunk_size).function;

fn impl_wrapped_max_chunk_size(n: usize, number_type: u8, size_out: ?*usize, diag: *errors.Diagnostics) Status {
    _ = diag;
    const out = size_out orelse return .invalid_argument;
    out.* = 0;
    const tag = NumberType.fromByte(number_type) orelse return .invalid_argument;
    out.* = wrapped.guarantee.chunkSize(tag, n);
    return .ok;
}

fn writeStatus(err: errors.CompressError) Status {
    return switch (err) {
        error.InvalidArgument => .invalid_argument,
        error.OutOfMemory => .out_of_memory,
        // The only way a fixed writer fails.
        error.WriteFailed => .dst_too_small,
    };
}

const Chunk = struct {
    inner: wrapped.ChunkCompressor,
};

fn chunkOf(handle: ?*const c_api.WrappedChunk) ?*const Chunk {
    return @ptrCast(@alignCast(handle orelse return null));
}

/// Compresses the `n >= 1` numbers at `nums` as one chunk, in pages of up
/// to `config.max_page_n`.
pub const pcodec_wrapped_chunk_new = c_api.Settled(impl_wrapped_chunk_new).function;

fn impl_wrapped_chunk_new(
    nums: ?*const anyopaque,
    n: usize,
    number_type: u8,
    config: ?*const c_api.Config,
    out: ?*?*c_api.WrappedChunk,
    diag: *errors.Diagnostics,
) Status {
    const result = out orelse return .invalid_argument;
    result.* = null;
    const settings = c_api.readSettings(config) orelse return .invalid_argument;
    // Checksums are of the standalone format; a container has its own.
    if (settings.options.chunk_checksums) return .invalid_argument;
    const tag = NumberType.fromByte(number_type) orelse return .invalid_argument;
    if (n == 0) return .invalid_argument;
    switch (tag) {
        inline else => |known| {
            const T = known.Type();
            const span = Span.of(nums, n, @sizeOf(T), @alignOf(T)) orelse return .invalid_argument;
            const file: wrapped.FileCompressor = .init(.{});
            var inner = file.chunkCompressor(T, gpa, span.numbers(T), &settings.config, diag) catch |err| return writeStatus(err);
            const chunk = gpa.create(Chunk) catch {
                inner.deinit();
                return .out_of_memory;
            };
            chunk.* = .{ .inner = inner };
            result.* = @ptrCast(chunk);
            return .ok;
        },
    }
}

pub const pcodec_wrapped_chunk_page_count = c_api.Settled(impl_wrapped_chunk_page_count).function;

fn impl_wrapped_chunk_page_count(handle: ?*const c_api.WrappedChunk, count_out: ?*usize, diag: *errors.Diagnostics) Status {
    _ = diag;
    const out = count_out orelse return .invalid_argument;
    out.* = 0;
    const chunk = chunkOf(handle) orelse return .invalid_argument;
    out.* = chunk.inner.pageCount();
    return .ok;
}

/// The count of numbers of page `page`, which the container must keep.
pub const pcodec_wrapped_chunk_page_n = c_api.Settled(impl_wrapped_chunk_page_n).function;

fn impl_wrapped_chunk_page_n(handle: ?*const c_api.WrappedChunk, page: usize, n_out: ?*usize, diag: *errors.Diagnostics) Status {
    _ = diag;
    const out = n_out orelse return .invalid_argument;
    out.* = 0;
    const chunk = chunkOf(handle) orelse return .invalid_argument;
    out.* = chunk.inner.pageN(page) catch return .invalid_argument;
    return .ok;
}

pub const pcodec_wrapped_chunk_write_meta = c_api.Settled(impl_wrapped_chunk_write_meta).function;

fn impl_wrapped_chunk_write_meta(handle: ?*const c_api.WrappedChunk, dst: ?*anyopaque, dst_cap: usize, written_out: ?*usize, diag: *errors.Diagnostics) Status {
    _ = diag;
    const out = written_out orelse return .invalid_argument;
    out.* = 0;
    const chunk = chunkOf(handle) orelse return .invalid_argument;
    const span = Span.of(dst, dst_cap, 1, 1) orelse return .invalid_argument;
    var writer: std.Io.Writer = .fixed(span.bytes());
    chunk.inner.writeMeta(&writer) catch |err| return writeStatus(err);
    out.* = writer.buffered().len;
    return .ok;
}

pub const pcodec_wrapped_chunk_write_page = c_api.Settled(impl_wrapped_chunk_write_page).function;

fn impl_wrapped_chunk_write_page(handle: ?*const c_api.WrappedChunk, page: usize, dst: ?*anyopaque, dst_cap: usize, written_out: ?*usize, diag: *errors.Diagnostics) Status {
    _ = diag;
    const out = written_out orelse return .invalid_argument;
    out.* = 0;
    const chunk = chunkOf(handle) orelse return .invalid_argument;
    if (page >= chunk.inner.pageCount()) return .invalid_argument;
    const span = Span.of(dst, dst_cap, 1, 1) orelse return .invalid_argument;
    var writer: std.Io.Writer = .fixed(span.bytes());
    chunk.inner.writePage(gpa, page, &writer) catch |err| return writeStatus(err);
    out.* = writer.buffered().len;
    return .ok;
}

pub fn pcodec_wrapped_chunk_free(handle: ?*c_api.WrappedChunk) callconv(.c) void {
    const chunk: *Chunk = @constCast(chunkOf(handle) orelse return);
    chunk.inner.deinit();
    gpa.destroy(chunk);
}

fn readerOf(handle: ?*const c_api.WrappedReader) ?*const wrapped.FileDecompressor {
    return @ptrCast(@alignCast(handle orelse return null));
}

/// Reads the header of a wrapped file; `consumed_out` gets its length.
pub const pcodec_wrapped_reader_new = c_api.Settled(impl_wrapped_reader_new).function;

fn impl_wrapped_reader_new(header: ?*const anyopaque, header_len: usize, consumed_out: ?*usize, out: ?*?*c_api.WrappedReader, diag: *errors.Diagnostics) Status {
    if (consumed_out) |consumed| consumed.* = 0;
    const result = out orelse return .invalid_argument;
    result.* = null;
    const span = Span.of(header, header_len, 1, 1) orelse return .invalid_argument;
    var source: Source = .initSlice(span.bytes());
    const file = wrapped.FileDecompressor.init(&source, diag) catch |err| return c_api.decompressStatus(err, diag.reason);
    const ptr = gpa.create(wrapped.FileDecompressor) catch return .out_of_memory;
    ptr.* = file;
    if (consumed_out) |consumed| consumed.* = @intCast(source.bytesConsumed());
    result.* = @ptrCast(ptr);
    return .ok;
}

pub fn pcodec_wrapped_reader_free(handle: ?*c_api.WrappedReader) callconv(.c) void {
    const file: *wrapped.FileDecompressor = @constCast(readerOf(handle) orelse return);
    gpa.destroy(file);
}

/// What a chunk reader handle points at; the decompressor of the chunk's
/// type lies around it.
const ChunkReaderHeader = struct {
    number_type: NumberType,
};

fn ChunkReaderOf(comptime T: type) type {
    return struct {
        header: ChunkReaderHeader = .{ .number_type = .of(T) },
        inner: wrapped.ChunkDecompressor(T),
    };
}

fn chunkReaderHeaderOf(handle: ?*const c_api.WrappedChunkReader) ?*const ChunkReaderHeader {
    return @ptrCast(@alignCast(handle orelse return null));
}

/// Reads the metadata of a chunk of `number_type` numbers; `consumed_out`
/// gets its length.
pub const pcodec_wrapped_chunk_reader_new = c_api.Settled(impl_wrapped_chunk_reader_new).function;

fn impl_wrapped_chunk_reader_new(
    file_handle: ?*const c_api.WrappedReader,
    number_type: u8,
    meta: ?*const anyopaque,
    meta_len: usize,
    consumed_out: ?*usize,
    out: ?*?*c_api.WrappedChunkReader,
    diag: *errors.Diagnostics,
) Status {
    if (consumed_out) |consumed| consumed.* = 0;
    const result = out orelse return .invalid_argument;
    result.* = null;
    const file = readerOf(file_handle) orelse return .invalid_argument;
    const tag = NumberType.fromByte(number_type) orelse return .invalid_argument;
    const span = Span.of(meta, meta_len, 1, 1) orelse return .invalid_argument;
    switch (tag) {
        inline else => |known| {
            const T = known.Type();
            var source: Source = .initSlice(span.bytes());
            var inner = file.chunkDecompressor(T, gpa, &source, diag) catch |err| return c_api.decompressStatus(err, diag.reason);
            const reader = gpa.create(ChunkReaderOf(T)) catch {
                inner.deinit(gpa);
                return .out_of_memory;
            };
            reader.* = .{ .inner = inner };
            if (consumed_out) |consumed| consumed.* = @intCast(source.bytesConsumed());
            result.* = @ptrCast(&reader.header);
            return .ok;
        },
    }
}

/// Decodes a whole page of `n` numbers from `page` into `dst`, which must
/// hold them; `consumed_out` gets the length of the page.
pub const pcodec_wrapped_chunk_reader_decode_page = c_api.Settled(impl_wrapped_chunk_reader_decode_page).function;

fn impl_wrapped_chunk_reader_decode_page(
    handle: ?*const c_api.WrappedChunkReader,
    page: ?*const anyopaque,
    page_len: usize,
    n: usize,
    dst: ?*anyopaque,
    dst_cap: usize,
    consumed_out: ?*usize,
    diag: *errors.Diagnostics,
) Status {
    if (consumed_out) |consumed| consumed.* = 0;
    const header = chunkReaderHeaderOf(handle) orelse return .invalid_argument;
    const page_span = Span.of(page, page_len, 1, 1) orelse return .invalid_argument;
    switch (header.number_type) {
        inline else => |known| {
            const T = known.Type();
            const reader: *const ChunkReaderOf(T) = @alignCast(@fieldParentPtr("header", header));
            const dst_span = Span.of(dst, dst_cap, @sizeOf(T), @alignOf(T)) orelse return .invalid_argument;
            if (page_span.overlaps(dst_span)) return .invalid_argument;
            if (dst_cap < n) return .dst_too_small;
            var source: Source = .initSlice(page_span.bytes());
            var scratch: chunk_core.PageScratch = undefined;
            var page_decompressor = reader.inner.pageDecompressorWithScratch(gpa, &scratch, &source, n, n, diag) catch |err| return c_api.decompressStatus(err, diag.reason);
            defer page_decompressor.deinit(gpa);
            _ = page_decompressor.read(dst_span.numbers(T)[0..n]) catch |err| return c_api.decompressStatus(err, diag.reason);
            if (consumed_out) |consumed| consumed.* = @intCast(source.bytesConsumed());
            return .ok;
        },
    }
}

pub fn pcodec_wrapped_chunk_reader_free(handle: ?*c_api.WrappedChunkReader) callconv(.c) void {
    const header = chunkReaderHeaderOf(handle) orelse return;
    switch (header.number_type) {
        inline else => |known| {
            const T = known.Type();
            const reader: *ChunkReaderOf(T) = @constCast(@as(*const ChunkReaderOf(T), @alignCast(@fieldParentPtr("header", header))));
            reader.inner.deinit(gpa);
            gpa.destroy(reader);
        },
    }
}
