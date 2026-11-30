//! The wrapped format: the building blocks a wrapping format embeds.
//!
//! A wrapped stream has three kinds of components, which the wrapping format
//! may store wherever it likes: one header per file, the metadata of each
//! chunk, and the pages of each chunk. The count of numbers in a page is not
//! stored; the wrapping format must supply it.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const constants = @import("constants.zig");
const errors = @import("errors.zig");
const number = @import("number.zig");
const chunk_compressor = @import("compress/chunk_compressor.zig");
pub const Carry = chunk_compressor.Carry;
const chunk_core = @import("decompress/chunk.zig");
const join = @import("decompress/join.zig");
const classic = @import("mode/classic.zig");
const ChunkMeta = @import("meta/chunk_meta.zig").ChunkMeta;
const FormatVersion = @import("meta/format_version.zig").FormatVersion;
const BitWriter = @import("io/bit_writer.zig").BitWriter;
const ChunkConfig = @import("chunk_config.zig").ChunkConfig;
const Progress = @import("progress.zig").Progress;
const Source = @import("io/source.zig").Source;
const Diagnostics = errors.Diagnostics;
const NumberType = number.NumberType;
const full_batch_n = constants.full_batch_n;

pub const FileCompressor = struct {
    format_version: FormatVersion = .current,

    pub const Options = struct {
        /// Writes the extended format version, which permits the pcodec.zig
        /// format extensions and which the reference implementation cannot
        /// read.
        extended_format: bool = false,
    };

    pub fn init(options: Options) FileCompressor {
        return .{ .format_version = if (options.extended_format) .extended else .current };
    }

    /// Writes the header of a wrapped file.
    pub fn writeHeader(self: *const FileCompressor, writer: *std.Io.Writer) errors.CompressError!void {
        var bit_writer: BitWriter = .init(writer);
        try bit_writer.reserve(FormatVersion.max_encoded_size);
        self.format_version.write(&bit_writer);
        try bit_writer.flush();
    }

    /// Does the bulk of the work of compressing a chunk. Release the result
    /// with `deinit`.
    pub fn chunkCompressor(
        self: *const FileCompressor,
        comptime T: type,
        gpa: Allocator,
        nums: []const T,
        config: *const ChunkConfig,
        diag: ?*Diagnostics,
    ) errors.CompressError!ChunkCompressor {
        return self.chunkCompressorCarrying(T, gpa, nums, config, .{}, diag);
    }

    /// `chunkCompressor` that first tries the decisions an earlier chunk of
    /// the same data made, and reports its own: see `Carry` and
    /// `standalone.DecisionLog`.
    pub fn chunkCompressorCarrying(
        self: *const FileCompressor,
        comptime T: type,
        gpa: Allocator,
        nums: []const T,
        config: *const ChunkConfig,
        carry: Carry(T),
        diag: ?*Diagnostics,
    ) errors.CompressError!ChunkCompressor {
        return .{ .core = try chunk_compressor.ChunkCompressor.init(T, gpa, nums, config, self.format_version, carry, diag) };
    }

    /// `chunkCompressorCarrying` that borrows `nums` without copying when `T`
    /// is unsigned and `classic` + `no_op` is chosen; `nums` must outlive the
    /// compressor.
    pub fn chunkCompressorBorrowing(
        self: *const FileCompressor,
        comptime T: type,
        gpa: Allocator,
        nums: []const T,
        config: *const ChunkConfig,
        carry: Carry(T),
        diag: ?*Diagnostics,
    ) errors.CompressError!ChunkCompressor {
        return .{ .core = try chunk_compressor.ChunkCompressor.initBorrowing(T, gpa, nums, config, self.format_version, carry, diag) };
    }
};

/// A compressed chunk, ready to be written: its metadata once, and each of
/// its pages wherever the wrapping format wants them.
pub const ChunkCompressor = struct {
    core: chunk_compressor.ChunkCompressor,

    pub fn deinit(self: *ChunkCompressor) void {
        self.core.deinit();
    }

    pub fn meta(self: *const ChunkCompressor) *const ChunkMeta {
        return &self.core.meta;
    }

    pub fn pageCount(self: *const ChunkCompressor) usize {
        return self.core.pageCount();
    }

    /// The count of numbers in page `page_idx`, which the wrapping format
    /// must store.
    pub fn pageN(self: *const ChunkCompressor, page_idx: usize) error{InvalidArgument}!usize {
        return self.core.pageN(page_idx);
    }

    /// An upper bound of the size of the chunk metadata in bytes.
    pub fn metaSizeHint(self: *const ChunkCompressor) usize {
        return self.core.metaSizeHint();
    }

    /// An estimate of the size of a page in bytes.
    pub fn pageSizeHint(self: *const ChunkCompressor, page_idx: usize) error{InvalidArgument}!usize {
        return self.core.pageSizeHint(page_idx);
    }

    pub fn writeMeta(self: *const ChunkCompressor, writer: *std.Io.Writer) errors.CompressError!void {
        var bit_writer: BitWriter = .init(writer);
        try self.core.writeMeta(&bit_writer);
    }

    /// Writes page `page_idx`. `gpa` is used for working memory only.
    pub fn writePage(self: *const ChunkCompressor, gpa: Allocator, page_idx: usize, writer: *std.Io.Writer) errors.CompressError!void {
        var bit_writer: BitWriter = .init(writer);
        try self.core.writePage(gpa, page_idx, &bit_writer);
    }
};

/// Upper bounds of compressed sizes, for sizing buffers ahead of time.
pub const guarantee = struct {
    pub fn headerSize() usize {
        return FormatVersion.max_encoded_size;
    }

    /// The most bytes a chunk of `n` numbers of `number_type` can take, its
    /// metadata and all of its pages included, however it is paged.
    pub fn chunkSize(number_type: NumberType, n: usize) usize {
        return chunk_compressor.guaranteedChunkSize(number_type.latentType(), n);
    }
};

pub const FileDecompressor = struct {
    format_version: FormatVersion,

    /// Reads the header of a wrapped file.
    pub fn init(src: *Source, diag: ?*Diagnostics) errors.ReadError!FileDecompressor {
        const start = src.bytesConsumed();
        return readHeader(src, diag) catch |err| {
            errors.locate(diag, err, start);
            return err;
        };
    }

    fn readHeader(src: *Source, diag: ?*Diagnostics) errors.ReadError!FileDecompressor {
        var reader = try src.begin(FormatVersion.max_encoded_size + constants.overshoot_padding);
        const format_version = try FormatVersion.read(&reader, diag);
        try src.end(&reader);
        return .{ .format_version = format_version };
    }

    /// Reads the metadata of a chunk of `T` numbers and prepares to
    /// decompress its pages. Release the result with `deinit`.
    pub fn chunkDecompressor(
        self: *const FileDecompressor,
        comptime T: type,
        gpa: Allocator,
        src: *Source,
        diag: ?*Diagnostics,
    ) errors.DecompressError!ChunkDecompressor(T) {
        const start = src.bytesConsumed();
        return self.readChunkMeta(T, gpa, src, diag) catch |err| {
            errors.locate(diag, err, start);
            return err;
        };
    }

    fn readChunkMeta(self: *const FileDecompressor, comptime T: type, gpa: Allocator, src: *Source, diag: ?*Diagnostics) errors.DecompressError!ChunkDecompressor(T) {
        var meta = try ChunkMeta.read(gpa, src, self.format_version, .of(T), diag);
        errdefer meta.deinit(gpa);
        var dict_values: ?[]T = null;
        if (meta.mode == .dict and !(@typeInfo(T) == .int and @typeInfo(T).int.signedness == .unsigned)) {
            const raw = meta.mode.dict.get(number.Latent(T));
            const decoded = try gpa.alloc(T, raw.len);
            classic.join(T, raw, decoded);
            dict_values = decoded;
        }
        errdefer if (dict_values) |vals| gpa.free(vals);
        const core = try gpa.create(chunk_core.ChunkCore);
        errdefer gpa.destroy(core);
        core.* = chunk_core.ChunkCore.init(gpa, meta) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Corruption => return errors.corruption(diag, .ans_weights_mismatch),
        };
        return .{ .core = core, .dict_values = dict_values };
    }
};

/// Decompresses the pages of one chunk of `T` numbers. Immutable once
/// created: several page decompressors of the same chunk may be used at the
/// same time, also from different threads.
pub fn ChunkDecompressor(comptime T: type) type {
    comptime _ = NumberType.of(T);
    return struct {
        /// On the heap so that page decompressors can keep pointing at it
        /// when this value is moved.
        core: *chunk_core.ChunkCore,
        /// Pre-decoded dictionary values when `core.meta.mode == .dict` and
        /// `fromLatentOrdered(T, ...)` is not identity.
        dict_values: ?[]T = null,

        const Self = @This();

        pub fn deinit(self: *Self, gpa: Allocator) void {
            if (self.dict_values) |vals| gpa.free(vals);
            self.core.deinit(gpa);
            gpa.destroy(self.core);
        }

        pub fn meta(self: *const Self) *const ChunkMeta {
            return &self.core.meta;
        }

        /// Reads the metadata of a page of `n` numbers and prepares to
        /// decompress it. The chunk decompressor and `src` must outlive the
        /// result, which is released with `deinit`.
        pub fn pageDecompressor(
            self: *const Self,
            gpa: Allocator,
            src: *Source,
            n: usize,
            diag: ?*Diagnostics,
        ) errors.DecompressError!PageDecompressor(T) {
            return self.pageDecompressorUpTo(gpa, src, n, n, diag);
        }

        /// `pageDecompressor` for a reader that will take at most
        /// `read_limit` numbers of the page. Use it when `n` comes from
        /// data you do not trust: the working memory of some delta
        /// encodings grows with the length of the page, and this bounds it
        /// by the limit instead. Reading past the limit, beyond the batch
        /// it falls into, is `error.InvalidArgument`.
        pub fn pageDecompressorUpTo(
            self: *const Self,
            gpa: Allocator,
            src: *Source,
            n: usize,
            read_limit: usize,
            diag: ?*Diagnostics,
        ) errors.DecompressError!PageDecompressor(T) {
            if (n > constants.max_entries) return errors.invalidArgument(diag, .chunk_too_large);
            const start = src.bytesConsumed();
            const core = chunk_core.PageCore.init(gpa, src, self.core, n, read_limit, diag) catch |err| {
                errors.locate(diag, err, start);
                return err;
            };
            return .{ .chunk = self.core, .dict_values = self.dict_values, .src = src, .core = core, .diag = diag };
        }

        /// Like `pageDecompressorUpTo`, storing batch scratch in caller-owned
        /// `scratch` so pages decoded sequentially avoid heap allocation.
        pub fn pageDecompressorWithScratch(
            self: *const Self,
            gpa: Allocator,
            scratch: *chunk_core.PageScratch,
            src: *Source,
            n: usize,
            read_limit: usize,
            diag: ?*Diagnostics,
        ) errors.DecompressError!PageDecompressor(T) {
            if (n > constants.max_entries) return errors.invalidArgument(diag, .chunk_too_large);
            const start = src.bytesConsumed();
            const core = chunk_core.PageCore.initWithScratch(gpa, scratch, src, self.core, n, read_limit, diag) catch |err| {
                errors.locate(diag, err, start);
                return err;
            };
            return .{ .chunk = self.core, .dict_values = self.dict_values, .src = src, .core = core, .diag = diag };
        }
    };
}

/// Whether a batch asks for the lines of its numbers before it decodes
/// them. On the Neoverse cores the hardware prefetcher learns the streams of
/// the instructions that write them, and, depending on how the code happens
/// to be laid out, sometimes fails to: decoding into memory not in the
/// caches was then up to half again as slow. Not for a chunk whose batches
/// read no bits (`ChunkCore.readsBits`): its numbers are written as fast as
/// memory takes them, and a line asked for before it is written is first
/// read, which doubles what goes through the memory.
pub const prefetch_output = builtin.cpu.arch.isAARCH64();

/// Asks for the cache lines of `batch` to be written, at `locality` as
/// `@prefetch` takes it.
fn prefetchForWrite(batch: anytype, comptime locality: u2) void {
    const bytes = std.mem.sliceAsBytes(batch);
    var at: usize = 0;
    while (at < bytes.len) : (at += 64) @prefetch(bytes.ptr + at, .{ .rw = .write, .locality = locality, .cache = .data });
}

/// Decompresses one page.
pub fn PageDecompressor(comptime T: type) type {
    return struct {
        chunk: *const chunk_core.ChunkCore,
        dict_values: ?[]const T = null,
        src: *Source,
        core: chunk_core.PageCore,
        diag: ?*Diagnostics,

        const Self = @This();

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.core.deinit(gpa);
        }

        /// Numbers of the page not yet read.
        pub fn nRemaining(self: *const Self) usize {
            return self.core.n_remaining;
        }

        /// Reads up to `dst.len` numbers. `dst.len` must be a multiple of
        /// `full_batch_n` or at least the count of numbers remaining. After
        /// an error the page decompressor and the source are unusable, and
        /// `dst` may be partially overwritten.
        pub fn read(self: *Self, dst: []T) errors.DecompressError!Progress {
            const n_remaining = self.core.n_remaining;
            if (dst.len % full_batch_n != 0 and dst.len < n_remaining) {
                return errors.invalidArgument(self.diag, .destination_length);
            }
            const n_to_process = @min(dst.len, n_remaining);
            if (n_to_process > self.core.n_decodable) return errors.invalidArgument(self.diag, .limit_exceeded);
            if (n_to_process > 0) {
                if (self.chunk.constantClassicValue(T)) |val| {
                    const start = self.src.bytesConsumed();
                    @memset(dst[0..n_to_process], val);
                    self.core.finishBatch(self.src, n_to_process, self.diag) catch |err| {
                        errors.locate(self.diag, err, start);
                        return err;
                    };
                    return .{ .n_processed = n_to_process, .finished = self.core.n_remaining == 0 };
                }
            }
            const do_prefetch = prefetch_output and self.chunk.reads_bits and n_to_process * @sizeOf(T) > 64 * 1024;
            var n_processed: usize = 0;
            while (n_processed < n_to_process) {
                const batch = dst[n_processed..@min(n_processed + full_batch_n, n_to_process)];
                // Where the batch starts: the place of what goes wrong in it.
                const start = self.src.bytesConsumed();
                self.readBatch(batch, do_prefetch) catch |err| {
                    errors.locate(self.diag, err, start);
                    return err;
                };
                n_processed += batch.len;
            }
            return .{ .n_processed = n_processed, .finished = self.core.n_remaining == 0 };
        }

        /// Reads two pages of two chunks together, `a` into `dst_a` and `b`
        /// into `dst_b`, a full batch of each at a time, while both have
        /// one and both destinations take one (`latent.pair_decoding`).
        /// Returns how many numbers each got, the same for both; the rest
        /// of each page is for `read`. On an error, `failed` says which
        /// page it was.
        pub fn readPair(a: *Self, dst_a: []T, b: *Self, dst_b: []T, failed: *chunk_core.Side) errors.DecompressError!usize {
            var n: usize = 0;
            while (n + full_batch_n <= @min(dst_a.len, dst_b.len) and a.core.canPair(a.chunk) and b.core.canPair(b.chunk)) : (n += full_batch_n) {
                const start_a = a.src.bytesConsumed();
                const start_b = b.src.bytesConsumed();
                readBatchPair(a, dst_a[n..][0..full_batch_n], b, dst_b[n..][0..full_batch_n], failed) catch |err| {
                    errors.locate(if (failed.* == .a) a.diag else b.diag, err, if (failed.* == .a) start_a else start_b);
                    return err;
                };
            }
            return n;
        }

        fn readBatchPair(a: *Self, batch_a: []T, b: *Self, batch_b: []T, failed: *chunk_core.Side) errors.ReadError!void {
            if (prefetch_output) {
                if (a.chunk.readsBits()) prefetchForWrite(batch_a, 2);
                if (b.chunk.readsBits()) prefetchForWrite(batch_b, 2);
            }
            try chunk_core.PageCore.readBatchPair(&a.core, a.src, a.chunk, a.diag, &b.core, b.src, b.chunk, b.diag, failed);
            inline for (.{ .{ a, batch_a, chunk_core.Side.a }, .{ b, batch_b, chunk_core.Side.b } }) |one| {
                failed.* = one[2];
                join.joinBatch(T, &one[0].chunk.meta.mode, one[0].dict_values, one[0].chunk.dict_bounds_proven, one[0].core.scratch, one[1]) catch {
                    return errors.corruption(one[0].diag, .dict_index_out_of_range);
                };
                try one[0].core.finishBatch(one[0].src, full_batch_n, one[0].diag);
            }
        }

        fn readBatch(self: *Self, batch: []T, do_prefetch: bool) errors.ReadError!void {
            if (do_prefetch) prefetchForWrite(batch, 3);
            try self.core.readBatch(self.src, self.chunk, batch.len, self.diag);
            join.joinBatch(T, &self.chunk.meta.mode, self.dict_values, self.chunk.dict_bounds_proven, self.core.scratch, batch) catch {
                return errors.corruption(self.diag, .dict_index_out_of_range);
            };
            try self.core.finishBatch(self.src, batch.len, self.diag);
        }
    };
}
