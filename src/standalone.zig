//! The standalone format: a self-contained `.pco` file.
//!
//! A file is a header, any number of chunks of one page each, and a
//! termination byte. `decompress` and `decompressInto` cover the common
//! cases; `FileDecompressor` reads chunk by chunk from a `Source`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const constants = @import("constants.zig");
const errors = @import("errors.zig");
const number = @import("number.zig");
const wrapped = @import("wrapped.zig");
const chunk_compressor = @import("compress/chunk_compressor.zig");
const BitReader = @import("io/bit_reader.zig").BitReader;
const BitWriter = @import("io/bit_writer.zig").BitWriter;
const ChunkConfig = @import("chunk_config.zig").ChunkConfig;
const PagingSpec = @import("chunk_config.zig").PagingSpec;
const Crc32c = @import("checksum.zig").Crc32c;
const ChunkMeta = @import("meta/chunk_meta.zig").ChunkMeta;
const FormatVersion = @import("meta/format_version.zig").FormatVersion;
const Progress = @import("progress.zig").Progress;
const Source = @import("io/source.zig").Source;
const WorkMemory = @import("work_memory.zig").WorkMemory;
const chunk_core = @import("decompress/chunk.zig");
pub const PageScratch = chunk_core.PageScratch;
const latent = @import("decompress/latent.zig");
const chunk_index = @import("chunk_index.zig");
const decisions = @import("decisions.zig");
pub const DecisionLog = decisions.DecisionLog;
const Diagnostics = errors.Diagnostics;
const NumberType = number.NumberType;
const full_batch_n = constants.full_batch_n;

/// ASCII "pco!".
pub const magic_header = [4]u8{ 112, 99, 111, 33 };
pub const magic_termination_byte: u8 = 0;
/// The standalone version this library writes unless an extension is
/// requested.
pub const current_standalone_version: u8 = 3;
/// Set in the standalone version of files that use a pcodec.zig extension.
pub const extension_bit: u8 = 0x80;
/// The newest revision of the standalone extensions.
pub const extension_revision: u8 = 1;
pub const bits_to_encode_n_entries = 24;
const bits_to_encode_varint_power = 6;
/// Bytes of the header after the magic: version, uniform type, the size
/// hint (6 + up to 64 bits) and the extension flags.
const header_rest_size = 1 + 1 + 9 + 1;

/// Per-file options of the extended standalone format.
pub const Flags = packed struct(u8) {
    /// Every chunk is followed by the CRC-32C of its bytes.
    chunk_checksums: bool = false,
    _reserved: u7 = 0,
};

pub const DecompressError = errors.DecompressError || error{
    /// The data holds more numbers than the caller's limit allows.
    OutputLimitExceeded,
};

pub const DecompressOptions = struct {
    diagnostics: ?*Diagnostics = null,
};

pub const CompressOptions = struct {
    diagnostics: ?*Diagnostics = null,
    /// Extension: follow every chunk with the CRC-32C of its bytes, so that
    /// corruption is reported instead of decoding to wrong numbers. The
    /// reference implementation cannot read such files.
    chunk_checksums: bool = false,
    /// Write the chunk index after the end of the file (`chunk_index.zig`):
    /// 16 bytes per chunk and 36 more, with which the chunks can be decoded
    /// on several threads and a range read on its own. The reference
    /// implementation reads such files and ignores the index.
    index: bool = true,
    /// Let a chunk take over the mode and delta encoding an earlier chunk
    /// chose, while they still fit its numbers (`decisions.zig`): 10 to
    /// 38 % less time for data that stays alike. The bytes still do not
    /// depend on threads.
    reuse_decisions: bool = true,
};

pub const FileCompressor = struct {
    inner: wrapped.FileCompressor,
    n_hint: u64,
    uniform_type: ?NumberType,
    flags: Flags,

    pub const Options = struct {
        /// The total count of numbers that will be written, if known.
        n_hint: u64 = 0,
        /// The number type every chunk will have, if there is only one.
        uniform_type: ?NumberType = null,
        /// See `CompressOptions.chunk_checksums`.
        chunk_checksums: bool = false,
        /// See `wrapped.FileCompressor.Options.extended_format`.
        extended_format: bool = false,
    };

    pub fn init(options: Options) FileCompressor {
        return .{
            .inner = .init(.{ .extended_format = options.extended_format }),
            .n_hint = options.n_hint,
            .uniform_type = options.uniform_type,
            .flags = .{ .chunk_checksums = options.chunk_checksums },
        };
    }

    fn standaloneVersion(self: *const FileCompressor) u8 {
        const has_flags = @as(u8, @bitCast(self.flags)) != 0;
        return if (has_flags) extension_bit | extension_revision else current_standalone_version;
    }

    /// The size in bytes of the header `writeHeader` writes.
    pub fn headerSize(self: *const FileCompressor) u64 {
        var buffer: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        self.writeHeader(&writer) catch unreachable; // fits
        return writer.end;
    }

    /// Writes the header of a standalone file.
    pub fn writeHeader(self: *const FileCompressor, writer: *std.Io.Writer) errors.CompressError!void {
        var bit_writer: BitWriter = .init(writer);
        try bit_writer.reserve(magic_header.len + header_rest_size + FormatVersion.max_encoded_size);
        const version = self.standaloneVersion();
        for (magic_header) |byte| bit_writer.writeUint(u8, byte, 8);
        bit_writer.writeUint(u8, version, 8);
        bit_writer.writeUint(u8, if (self.uniform_type) |t| t.toByte() else magic_termination_byte, 8);
        const power: u32 = if (self.n_hint == 0) 1 else @as(u32, std.math.log2_int(u64, self.n_hint)) + 1;
        bit_writer.writeUint(u32, power - 1, bits_to_encode_varint_power);
        bit_writer.writeUint(u64, self.n_hint, power);
        bit_writer.finishByte();
        if (version & extension_bit != 0) bit_writer.writeUint(u8, @bitCast(self.flags), 8);
        self.inner.format_version.write(&bit_writer);
        try bit_writer.flush();
    }

    /// Does the bulk of the work of compressing `nums` as one chunk. The
    /// paging of `config` is ignored: a standalone chunk has one page.
    /// Release the result with `deinit`.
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

    /// `chunkCompressor` with the decisions of an earlier chunk to try
    /// first; see `wrapped.Carry` and `DecisionLog`.
    pub fn chunkCompressorCarrying(
        self: *const FileCompressor,
        comptime T: type,
        gpa: Allocator,
        nums: []const T,
        config: *const ChunkConfig,
        carry: wrapped.Carry(T),
        diag: ?*Diagnostics,
    ) errors.CompressError!ChunkCompressor {
        return self.chunkCompressorWith(T, gpa, nums, config, carry, false, diag);
    }

    /// Like `chunkCompressorCarrying`, borrowing `nums` until `deinit` when `T`
    /// is unsigned and `classic` + `no_op` is chosen.
    pub fn chunkCompressorBorrowing(
        self: *const FileCompressor,
        comptime T: type,
        gpa: Allocator,
        nums: []const T,
        config: *const ChunkConfig,
        carry: wrapped.Carry(T),
        diag: ?*Diagnostics,
    ) errors.CompressError!ChunkCompressor {
        return self.chunkCompressorWith(T, gpa, nums, config, carry, true, diag);
    }

    fn chunkCompressorWith(
        self: *const FileCompressor,
        comptime T: type,
        gpa: Allocator,
        nums: []const T,
        config: *const ChunkConfig,
        carry: wrapped.Carry(T),
        borrow_nums: bool,
        diag: ?*Diagnostics,
    ) errors.CompressError!ChunkCompressor {
        const number_type = NumberType.of(T);
        if (self.uniform_type) |uniform| {
            if (uniform != number_type) return errors.invalidArgument(diag, .number_type_mismatch);
        }
        var chunk_config = config.*;
        chunk_config.paging_spec = .{ .exact = &.{nums.len} };
        var inner = if (borrow_nums)
            try self.inner.chunkCompressorBorrowing(T, gpa, nums, &chunk_config, carry, diag)
        else
            try self.inner.chunkCompressorCarrying(T, gpa, nums, &chunk_config, carry, diag);
        errdefer inner.deinit();
        return .{
            .inner = inner,
            // Asked for here, where an error has somewhere to go.
            .page_size_hint = try inner.pageSizeHint(0),
            .number_type = number_type,
            .n = nums.len,
            .has_checksum = self.flags.chunk_checksums,
        };
    }

    /// Writes the termination byte that ends a standalone file.
    pub fn writeFooter(self: *const FileCompressor, writer: *std.Io.Writer) errors.CompressError!void {
        _ = self;
        try writer.writeByte(magic_termination_byte);
    }
};

/// One compressed chunk of a standalone file.
pub const ChunkCompressor = struct {
    inner: wrapped.ChunkCompressor,
    /// The size estimate of the chunk's one page.
    page_size_hint: usize,
    number_type: NumberType,
    n: usize,
    has_checksum: bool,

    pub fn deinit(self: *ChunkCompressor) void {
        self.inner.deinit();
    }

    pub fn meta(self: *const ChunkCompressor) *const ChunkMeta {
        return self.inner.meta();
    }

    /// An estimate of the size of the chunk in bytes, usually an
    /// overestimate.
    pub fn sizeHint(self: *const ChunkCompressor) usize {
        const checksum: usize = if (self.has_checksum) Crc32c.size else 0;
        return 1 + bits_to_encode_n_entries / 8 + self.inner.metaSizeHint() + self.page_size_hint + checksum;
    }

    /// Writes the whole chunk. `gpa` is used for working memory only.
    pub fn write(self: *const ChunkCompressor, gpa: Allocator, writer: *std.Io.Writer) errors.CompressError!void {
        _ = try self.writeCounted(gpa, writer);
    }

    /// `write`, returning how many bytes the chunk took.
    pub fn writeCounted(self: *const ChunkCompressor, gpa: Allocator, writer: *std.Io.Writer) errors.CompressError!u64 {
        var bit_writer: BitWriter = .init(writer);
        if (self.has_checksum) try bit_writer.startChecksum();
        try bit_writer.reserve(1 + bits_to_encode_n_entries / 8);
        bit_writer.writeUint(u8, self.number_type.toByte(), 8);
        bit_writer.writeUint(u32, @intCast(self.n - 1), bits_to_encode_n_entries);
        try self.inner.core.writeMeta(&bit_writer);
        try self.inner.core.writePage(gpa, 0, &bit_writer);
        if (self.has_checksum) {
            const checksum = try bit_writer.finishChecksum();
            try bit_writer.reserve(Crc32c.size);
            bit_writer.writeUint(u32, checksum, 32);
            try bit_writer.flush();
        }
        return bit_writer.bytes_written;
    }
};

/// Compresses `nums` into a standalone file written to `writer`. The paging
/// of `config` decides how the numbers are divided into chunks.
pub fn compressInto(
    comptime T: type,
    gpa: Allocator,
    nums: []const T,
    config: *const ChunkConfig,
    writer: *std.Io.Writer,
    options: CompressOptions,
) errors.CompressError!void {
    const diag = options.diagnostics;
    const file: FileCompressor = .init(.{
        .n_hint = nums.len,
        .uniform_type = .of(T),
        .chunk_checksums = options.chunk_checksums,
        .extended_format = config.delta_spec.isExtension(),
    });
    try config.validate(.of(T), diag);
    try file.writeHeader(writer);
    var page_stack: [32]usize = undefined;
    const pages = try config.paging_spec.pageSizes(&page_stack, gpa, nums.len, diag);
    defer pages.deinit(gpa);
    const n_per_chunk = pages.items;
    var index: chunk_index.Builder = .init(file.headerSize());
    defer index.deinit(gpa);
    const use_decisions = options.reuse_decisions and n_per_chunk.len > decisions.group_n;
    var log: DecisionLog(T) = .{};
    defer log.deinit(gpa);
    if (use_decisions) try log.reserve(gpa, n_per_chunk.len);
    // The working memory of a chunk is recycled for the next one. For a single
    // chunk there is nothing to recycle, so bypass WorkMemory's 64 KiB region
    // and let small allocations hit the host allocator's per-thread cache.
    var work: ?WorkMemory = if (n_per_chunk.len > 1) .init(gpa) else null;
    defer if (work) |*w| w.deinit();
    const chunk_gpa = if (work) |*w| w.allocator() else gpa;
    var start: usize = 0;
    for (n_per_chunk, 0..) |chunk_n, k| {
        const is_head = use_decisions and decisions.isHead(k);
        var made: ?DecisionLog(T).Decision = null;
        const carry: wrapped.Carry(T) = if (use_decisions) .{ .hint = log.hint(k), .made = if (is_head) &made else null } else .{};
        const bytes = try compressChunkInto(T, chunk_gpa, &file, nums[start..][0..chunk_n], config, carry, writer, diag);
        if (is_head) log.record(k, made);
        if (options.index) try index.add(gpa, bytes, chunk_n);
        start += chunk_n;
    }
    try file.writeFooter(writer);
    if (options.index) try index.write(writer);
}

fn compressChunkInto(
    comptime T: type,
    gpa: Allocator,
    file: *const FileCompressor,
    nums: []const T,
    config: *const ChunkConfig,
    carry: wrapped.Carry(T),
    writer: *std.Io.Writer,
    diag: ?*Diagnostics,
) errors.CompressError!u64 {
    var chunk = try file.chunkCompressorBorrowing(T, gpa, nums, config, carry, diag);
    defer chunk.deinit();
    return chunk.writeCounted(gpa, writer);
}

/// Compresses `nums` into a newly allocated standalone file. The caller owns
/// the result.
pub fn compress(comptime T: type, gpa: Allocator, nums: []const T, config: *const ChunkConfig, options: CompressOptions) errors.CompressError![]u8 {
    // A guess that spares most of the regrowth: half the size of the input.
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, guarantee.headerSize(options) + nums.len * @sizeOf(T) / 2);
    defer out.deinit();
    compressInto(T, gpa, nums, config, &out.writer, options) catch |err| switch (err) {
        // The only way an allocating writer fails.
        error.WriteFailed => return error.OutOfMemory,
        else => |other| return other,
    };
    return out.toOwnedSlice();
}

/// Upper bounds of compressed sizes, for sizing buffers ahead of time.
pub const guarantee = struct {
    pub fn headerSize(options: CompressOptions) usize {
        const flags: usize = @intFromBool(options.chunk_checksums);
        return magic_header.len + 2 + (bits_to_encode_varint_power + 64 + 7) / 8 + flags + wrapped.guarantee.headerSize();
    }

    /// The most bytes a standalone chunk of `n` numbers can take.
    pub fn chunkSize(number_type: NumberType, n: usize, options: CompressOptions) usize {
        const checksum: usize = if (options.chunk_checksums) Crc32c.size else 0;
        return 1 + bits_to_encode_n_entries / 8 + wrapped.guarantee.chunkSize(number_type, n) + checksum;
    }

    /// The most bytes `compress` can produce for `n` numbers with the given
    /// paging, the chunk index included if `options.index`. Does not
    /// allocate.
    pub fn fileSize(number_type: NumberType, n: usize, paging_spec: PagingSpec, options: CompressOptions) error{InvalidArgument}!usize {
        const diag = options.diagnostics;
        var bound: Bound = .{ .number_type = number_type, .options = options, .size = headerSize(options) + 1 };
        var n_chunks: usize = 0;
        switch (paging_spec) {
            .equal_pages_up_to => |max_page_n| {
                if (max_page_n == 0) return errors.invalidArgument(diag, .invalid_paging);
                if (n > 0) {
                    // As `PagingSpec.nPerPage` divides the numbers.
                    n_chunks = (n - 1) / max_page_n + 1;
                    const low = n / n_chunks;
                    const n_high = n % n_chunks;
                    bound.add(n_high, low + 1);
                    bound.add(n_chunks - n_high, low);
                }
            },
            .exact => |chunks| {
                var sum: usize = 0;
                for (chunks) |chunk_n| {
                    if (chunk_n == 0) return errors.invalidArgument(diag, .invalid_paging);
                    sum = std.math.add(usize, sum, chunk_n) catch return errors.invalidArgument(diag, .invalid_paging);
                    bound.add(1, chunk_n);
                }
                if (sum != n) return errors.invalidArgument(diag, .invalid_paging);
                n_chunks = chunks.len;
            },
        }
        if (options.index) bound.addBytes(chunk_index.size(n_chunks));
        return if (bound.overflowed) errors.invalidArgument(diag, .size_overflow) else bound.size;
    }

    /// A running sum of chunk sizes that notes an overflow instead of
    /// wrapping.
    const Bound = struct {
        number_type: NumberType,
        options: CompressOptions,
        size: usize,
        overflowed: bool = false,

        fn addBytes(bound: *Bound, bytes: ?usize) void {
            bound.size = std.math.add(usize, bound.size, bytes orelse {
                bound.overflowed = true;
                return;
            }) catch {
                bound.overflowed = true;
                return;
            };
        }

        fn add(bound: *Bound, n_chunks: usize, chunk_n: usize) void {
            const chunks_size = std.math.mul(usize, n_chunks, chunkSize(bound.number_type, chunk_n, bound.options)) catch {
                bound.overflowed = true;
                return;
            };
            bound.size = std.math.add(usize, bound.size, chunks_size) catch {
                bound.overflowed = true;
                return;
            };
        }
    };
};

pub const FileDecompressor = struct {
    inner: wrapped.FileDecompressor,
    standalone_version: u8,
    /// The number type every chunk must have, if the file declares one.
    uniform_type: ?NumberType,
    /// The total count of numbers the writer announced, or 0 if unknown.
    /// A hint only: never trust it for sizing.
    n_hint: u64,
    flags: Flags,

    /// Reads the header of a standalone file.
    pub fn init(src: *Source, diag: ?*Diagnostics) errors.ReadError!FileDecompressor {
        const start = src.bytesConsumed();
        return readHeader(src, diag) catch |err| {
            errors.locate(diag, err, start);
            return err;
        };
    }

    fn readHeader(src: *Source, diag: ?*Diagnostics) errors.ReadError!FileDecompressor {
        var magic_reader = try src.begin(magic_header.len + constants.overshoot_padding);
        const magic = try magic_reader.readAlignedBytes(magic_header.len);
        if (!std.mem.eql(u8, magic, &magic_header)) return errors.corruptionAt(diag, .bad_magic, magic_reader.origin);
        try src.end(&magic_reader);

        var reader = try src.begin(header_rest_size + constants.overshoot_padding);
        const version = reader.readUint(u8, 8);
        // Versions 0 and 1 had no standalone version: the byte just read is
        // the wrapped header's, so it is left unconsumed.
        var rest: HeaderRest = .{};
        if (version >= 2) {
            rest = try readHeaderRest(version, &reader, diag);
            try src.end(&reader);
        }
        return .{
            .inner = try wrapped.FileDecompressor.init(src, diag),
            .standalone_version = version,
            .uniform_type = rest.uniform_type,
            .n_hint = rest.n_hint,
            .flags = rest.flags,
        };
    }

    const HeaderRest = struct {
        uniform_type: ?NumberType = null,
        n_hint: u64 = 0,
        flags: Flags = .{},
    };

    fn readHeaderRest(version: u8, reader: *BitReader, diag: ?*Diagnostics) error{ InsufficientData, Corruption }!HeaderRest {
        const is_extended = version & extension_bit != 0;
        const is_known = if (is_extended) FormatVersion.isKnownRevision(version) else version <= current_standalone_version;
        if (!is_known) return corruptAt(reader, diag, .unsupported_standalone_version);
        var rest: HeaderRest = .{};
        if (version >= 3) {
            const type_byte = reader.readUint(u8, 8);
            if (type_byte != magic_termination_byte) {
                rest.uniform_type = NumberType.fromByte(type_byte) orelse return corruptAt(reader, diag, .unknown_number_type);
            }
        }
        const power = 1 + reader.readUint(u32, bits_to_encode_varint_power);
        rest.n_hint = reader.readUint(u64, power);
        reader.drainEmptyByte() catch |err| switch (err) {
            error.InsufficientData => return error.InsufficientData,
            error.Corruption => return errors.corruption(diag, .nonzero_padding),
        };
        if (is_extended) {
            rest.flags = @bitCast(reader.readUint(u8, 8));
            if (rest.flags._reserved != 0) return corruptAt(reader, diag, .unsupported_standalone_version);
        }
        return rest;
    }

    pub fn formatVersion(self: *const FileDecompressor) FormatVersion {
        return self.inner.format_version;
    }

    /// The number type of the next chunk, or null if the file ends there.
    /// Does not consume anything.
    pub fn peekNumberType(self: *const FileDecompressor, src: *Source, diag: ?*Diagnostics) errors.ReadError!?NumberType {
        _ = self;
        const at = src.bytesConsumed();
        const byte = (src.peekByte() catch |err| {
            errors.locate(diag, err, at);
            return err;
        }) orelse {
            errors.locate(diag, error.InsufficientData, at);
            return error.InsufficientData;
        };
        if (byte == magic_termination_byte) return null;
        return NumberType.fromByte(byte) orelse errors.corruptionAt(diag, .unknown_number_type, at);
    }

    /// Prepares to decompress the next chunk, or returns null after
    /// consuming the termination byte at the end of the file. Release the
    /// result with `deinit`.
    pub fn chunkDecompressor(
        self: *const FileDecompressor,
        comptime T: type,
        gpa: Allocator,
        src: *Source,
        diag: ?*Diagnostics,
    ) errors.DecompressError!?ChunkDecompressor(T) {
        return self.chunkDecompressorUpTo(T, gpa, src, std.math.maxInt(usize), diag);
    }

    /// `chunkDecompressor` for a reader that will take at most `read_limit`
    /// numbers of the chunk. A chunk declares its own length, up to 2^24
    /// numbers in a few bytes, and the working memory of some delta
    /// encodings grows with it; the limit bounds that memory by what the
    /// reader will actually take. See `wrapped.pageDecompressorUpTo`.
    pub fn chunkDecompressorUpTo(
        self: *const FileDecompressor,
        comptime T: type,
        gpa: Allocator,
        src: *Source,
        read_limit: usize,
        diag: ?*Diagnostics,
    ) errors.DecompressError!?ChunkDecompressor(T) {
        const start = src.bytesConsumed();
        return self.openChunk(T, gpa, null, src, read_limit, diag) catch |err| {
            errors.locate(diag, err, start);
            return err;
        };
    }

    /// Like `chunkDecompressorUpTo`, storing batch scratch in caller-owned
    /// `scratch` so chunks decoded sequentially avoid heap allocation.
    pub fn chunkDecompressorWithScratch(
        self: *const FileDecompressor,
        comptime T: type,
        gpa: Allocator,
        scratch: *chunk_core.PageScratch,
        src: *Source,
        read_limit: usize,
        diag: ?*Diagnostics,
    ) errors.DecompressError!?ChunkDecompressor(T) {
        const start = src.bytesConsumed();
        return self.openChunk(T, gpa, scratch, src, read_limit, diag) catch |err| {
            errors.locate(diag, err, start);
            return err;
        };
    }

    fn openChunk(self: *const FileDecompressor, comptime T: type, gpa: Allocator, scratch_opt: ?*chunk_core.PageScratch, src: *Source, read_limit: usize, diag: ?*Diagnostics) errors.DecompressError!?ChunkDecompressor(T) {
        const start = src.bytesConsumed();
        const n = try self.readChunkPreamble(src, NumberType.of(T), diag) orelse return null;
        var chunk = try self.inner.chunkDecompressor(T, gpa, src, diag);
        errdefer chunk.deinit(gpa);
        const page = if (scratch_opt) |scratch|
            try chunk.pageDecompressorWithScratch(gpa, scratch, src, n, read_limit, diag)
        else
            try chunk.pageDecompressorUpTo(gpa, src, n, read_limit, diag);
        return .{ .chunk = chunk, .page = page, .n = n, .has_checksum = self.flags.chunk_checksums, .start = start, .diag = diag };
    }

    /// Reads the type byte and count of a chunk. Returns null at the
    /// termination byte.
    fn readChunkPreamble(self: *const FileDecompressor, src: *Source, expected: NumberType, diag: ?*Diagnostics) errors.ReadError!?usize {
        if (self.flags.chunk_checksums) src.startChecksum();
        errdefer src.crc = null;
        var reader = try src.begin(1 + bits_to_encode_n_entries / 8 + constants.overshoot_padding);
        const type_byte = (try reader.readAlignedBytes(1))[0];
        if (type_byte == magic_termination_byte) {
            try src.end(&reader);
            src.crc = null;
            return null;
        }
        if (self.uniform_type) |uniform| {
            if (uniform.toByte() != type_byte) return errors.corruptionAt(diag, .number_type_mismatch, reader.origin);
        }
        // Most likely the caller asked for the wrong type, but a corrupt
        // byte looks the same.
        if (type_byte != expected.toByte()) {
            const reason: errors.Reason = if (NumberType.fromByte(type_byte) == null) .unknown_number_type else .number_type_mismatch;
            return errors.corruptionAt(diag, reason, reader.origin);
        }
        const n = @as(usize, reader.readUint(u32, bits_to_encode_n_entries)) + 1;
        try src.end(&reader);
        return n;
    }
};

/// Decompresses one chunk of a standalone file.
pub fn ChunkDecompressor(comptime T: type) type {
    return struct {
        chunk: wrapped.ChunkDecompressor(T),
        page: wrapped.PageDecompressor(T),
        /// The count of numbers in the chunk.
        n: usize,
        has_checksum: bool,
        /// Where the chunk starts in its source: the place of a checksum
        /// that does not match, for the damage may be anywhere in it.
        start: u64,
        diag: ?*Diagnostics,

        const Self = @This();

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.page.deinit(gpa);
            self.chunk.deinit(gpa);
        }

        pub fn meta(self: *const Self) *const ChunkMeta {
            return self.chunk.meta();
        }

        pub fn nRemaining(self: *const Self) usize {
            return self.page.nRemaining();
        }

        /// Reads up to `dst.len` numbers; see `wrapped.PageDecompressor.read`
        /// for the lengths accepted. When the chunk ends and the file has
        /// chunk checksums, the checksum is verified.
        pub fn read(self: *Self, dst: []T) errors.DecompressError!Progress {
            const at = self.page.src.bytesConsumed();
            return self.readOn(dst) catch |err| {
                errors.locate(self.diag, err, at);
                return err;
            };
        }

        fn readOn(self: *Self, dst: []T) errors.DecompressError!Progress {
            const was_finished = self.page.nRemaining() == 0;
            const progress = try self.page.read(dst);
            if (progress.finished and !was_finished and self.has_checksum) try self.verifyChecksum();
            return progress;
        }

        /// `wrapped.PageDecompressor.readPair` of the pages of two chunks,
        /// with the checksum of a chunk it reads to the end.
        pub fn readPair(a: *Self, dst_a: []T, b: *Self, dst_b: []T, failed: *chunk_core.Side) errors.DecompressError!usize {
            const a_was_finished = a.page.nRemaining() == 0;
            const b_was_finished = b.page.nRemaining() == 0;
            const n = try a.page.readPair(dst_a, &b.page, dst_b, failed);
            failed.* = .a;
            if (!a_was_finished and a.page.nRemaining() == 0 and a.has_checksum) try a.verifyChecksum();
            failed.* = .b;
            if (!b_was_finished and b.page.nRemaining() == 0 and b.has_checksum) try b.verifyChecksum();
            return n;
        }

        fn verifyChecksum(self: *Self) errors.ReadError!void {
            const src = self.page.src;
            const actual = src.finishChecksum();
            var reader = try src.begin(Crc32c.size + constants.overshoot_padding);
            const stored = std.mem.readInt(u32, (try reader.readAlignedBytes(Crc32c.size))[0..4], .little);
            try src.end(&reader);
            if (stored != actual) return errors.corruptionAt(self.diag, .checksum_mismatch, self.start);
        }
    };
}

/// Decompresses a whole standalone file into a newly allocated slice of at
/// most `limit` numbers. The caller owns the result.
pub fn decompress(comptime T: type, gpa: Allocator, src_bytes: []const u8, limit: std.Io.Limit, options: DecompressOptions) DecompressError![]T {
    const diag = options.diagnostics;
    var src: Source = .initSlice(src_bytes);
    const file = try FileDecompressor.init(&src, diag);
    const header_end = src.bytesConsumed();
    const max_n = limit.toInt() orelse std.math.maxInt(usize);
    if (chunk_index.find(src_bytes, header_end, null) catch null) |index| {
        const total = index.numberCount();
        if (total <= max_n) {
            const nums = try gpa.alloc(T, @intCast(total));
            const progress = decompressIntoWith(T, gpa, src_bytes, &file, header_end, index, nums, options) catch |err| {
                gpa.free(nums);
                return err;
            };
            if (progress.finished and progress.n_processed == nums.len) return nums;
            gpa.free(nums);
        }
    }
    var nums: std.ArrayList(T) = .empty;
    errdefer nums.deinit(gpa);
    // The working memory of a chunk is recycled for the next one.
    var work: WorkMemory = .init(gpa);
    defer work.deinit();
    const chunk_gpa = work.allocator();
    var scratch: chunk_core.PageScratch = undefined;
    var chunk_i: u64 = 0;
    while (true) : (chunk_i += 1) {
        // Bounded by the limit before the chunk can claim any memory.
        const allowed = max_n - nums.items.len;
        var chunk = (file.chunkDecompressorWithScratch(T, chunk_gpa, &scratch, &src, allowed, diag) catch |err| return inChunk(diag, chunk_i, err)) orelse break;
        defer chunk.deinit(chunk_gpa);
        if (chunk.n > allowed) {
            Diagnostics.set(diag, .limit_exceeded, src.bytesConsumed());
            errors.locateChunk(diag, chunk_i);
            return error.OutputLimitExceeded;
        }
        const new_len = nums.items.len + chunk.n;
        try nums.ensureTotalCapacity(gpa, hintedCapacity(new_len, file.n_hint));
        const progress = chunk.read(nums.unusedCapacitySlice()[0..chunk.n]) catch |err| return inChunk(diag, chunk_i, err);
        std.debug.assert(progress.finished and progress.n_processed == chunk.n);
        nums.items.len = new_len;
    }
    return nums.toOwnedSlice(gpa);
}

/// The size hint is untrusted: follow it only up to twice the count of
/// numbers the chunks read so far have actually claimed.
/// `err`, recorded as a failure in chunk `chunk` of the file.
fn inChunk(diag: ?*Diagnostics, chunk: u64, err: anytype) @TypeOf(err) {
    errors.locateChunk(diag, chunk);
    return err;
}

/// `inChunk` for a chunk read from a source of its own, which counts its
/// places from the chunk's start, at `offset` in the file.
pub fn inIndexedChunk(diag: ?*Diagnostics, chunk: u64, offset: u64, err: anytype) @TypeOf(err) {
    locateIndexedChunk(diag, chunk, offset);
    return err;
}

/// Records chunk `chunk`, read from a source of its own that started at
/// `offset` in the file, and moves the place into the file.
pub fn locateIndexedChunk(diag: ?*Diagnostics, chunk: u64, offset: u64) void {
    if (diag) |d| {
        if (d.chunk == null) {
            if (d.byte_offset) |*place| place.* += offset;
        }
    }
    errors.locateChunk(diag, chunk);
}

fn hintedCapacity(needed: usize, n_hint: u64) usize {
    const doubled = std.math.mul(usize, needed, 2) catch needed;
    return std.math.clamp(std.math.cast(usize, n_hint) orelse doubled, needed, doubled);
}

/// Decompresses a standalone file into `dst`, stopping when `dst` is full or
/// the file ends. `finished` reports whether the whole file was read.
pub fn decompressInto(comptime T: type, gpa: Allocator, src_bytes: []const u8, dst: []T, options: DecompressOptions) errors.DecompressError!Progress {
    var src: Source = .initSlice(src_bytes);
    const file = try FileDecompressor.init(&src, options.diagnostics);
    const header_end = src.bytesConsumed();
    const maybe_index = if (latent.pair_decoding) chunk_index.find(src_bytes, header_end, null) catch null else null;
    return decompressIntoWith(T, gpa, src_bytes, &file, header_end, maybe_index, dst, options);
}

fn decompressIntoWith(
    comptime T: type,
    gpa: Allocator,
    src_bytes: []const u8,
    file: *const FileDecompressor,
    header_end: u64,
    maybe_index: ?chunk_index.Index,
    dst: []T,
    options: DecompressOptions,
) errors.DecompressError!Progress {
    if (latent.pair_decoding) {
        if (maybe_index) |index| {
            // Two chunks at a time where the index says where they are. Should
            // that fail, the file is read again one chunk after the other, for
            // the same error, in the same place, as where chunks are not paired.
            if (decompressIntoPairedWith(T, gpa, src_bytes, file, index, dst, .where_gains)) |progress| return progress else |_| {}
        }
    }
    return decompressIntoInOrderWith(T, gpa, src_bytes, file, header_end, dst, options);
}

/// `decompressInto` one chunk after the other.
fn decompressIntoInOrderWith(
    comptime T: type,
    gpa: Allocator,
    src_bytes: []const u8,
    file: *const FileDecompressor,
    header_end: u64,
    dst: []T,
    options: DecompressOptions,
) errors.DecompressError!Progress {
    const diag = options.diagnostics;
    var src: Source = .initSliceAt(src_bytes, @intCast(header_end));
    // The working memory of a chunk is recycled starting from the second chunk
    // so single-chunk streams do not pay for a 64 KiB WorkMemory region.
    var work: ?WorkMemory = null;
    defer if (work) |*w| w.deinit();
    var scratch: chunk_core.PageScratch = undefined;
    var rest = dst;
    var chunk_i: u64 = 0;
    while (true) : (chunk_i += 1) {
        // A full destination has no use for the next chunk: only whether
        // there is one. Reading it would fail for damage that lies beyond
        // every number the caller asked for.
        if (rest.len == 0) {
            const next_type = file.peekNumberType(&src, diag) catch |err| return inChunk(diag, chunk_i, err);
            return .{ .n_processed = dst.len, .finished = next_type == null };
        }
        if (chunk_i == 1) work = .init(gpa);
        const chunk_gpa = if (work) |*w| w.allocator() else gpa;
        var chunk = (file.chunkDecompressorWithScratch(T, chunk_gpa, &scratch, &src, rest.len, diag) catch |err| return inChunk(diag, chunk_i, err)) orelse {
            return .{ .n_processed = dst.len - rest.len, .finished = true };
        };
        defer chunk.deinit(chunk_gpa);
        if (rest.len >= chunk.n) {
            _ = chunk.read(rest[0..chunk.n]) catch |err| return inChunk(diag, chunk_i, err);
            rest = rest[chunk.n..];
            continue;
        }
        // The chunk does not fit: take whole batches, then one last batch
        // through a buffer.
        const whole = rest.len / full_batch_n * full_batch_n;
        _ = chunk.read(rest[0..whole]) catch |err| return inChunk(diag, chunk_i, err);
        rest = rest[whole..];
        if (rest.len > 0) {
            var tail: [full_batch_n]T = undefined;
            const progress = chunk.read(&tail) catch |err| return inChunk(diag, chunk_i, err);
            const n_copied = @min(rest.len, progress.n_processed);
            @memcpy(rest[0..n_copied], tail[0..n_copied]);
            rest = rest[n_copied..];
        }
        return .{ .n_processed = dst.len - rest.len, .finished = false };
    }
}

/// When two chunks are decoded together.
pub const Pairing = enum {
    /// Where both gain from it (`ChunkCore.pairsWith`); others one after
    /// the other. A file whose first two chunks gain nothing fails with
    /// `error.NoGain`, to be read in order from the start: what a file
    /// holds is likely alike throughout.
    where_gains,
    /// Wherever two chunks fit, gain or not: for tests of the pairs.
    always,
};

/// `decompressInto` of a file with an index, its chunks two at a time with
/// their tANS steps in one loop (`latent.pair_decoding`), as long as two
/// whole chunks fit `dst`, and the rest as usual. `error.NoIndex` for a file
/// without one.
pub fn decompressIntoPaired(comptime T: type, gpa: Allocator, src_bytes: []const u8, dst: []T, pairing: Pairing) (errors.DecompressError || error{ NoIndex, NoGain })!Progress {
    var src: Source = .initSlice(src_bytes);
    const file = try FileDecompressor.init(&src, null);
    const index = try chunk_index.find(src_bytes, src.bytesConsumed(), null) orelse return error.NoIndex;
    return decompressIntoPairedWith(T, gpa, src_bytes, &file, index, dst, pairing);
}

fn decompressIntoPairedWith(
    comptime T: type,
    gpa: Allocator,
    src_bytes: []const u8,
    file: *const FileDecompressor,
    index: chunk_index.Index,
    dst: []T,
    pairing: Pairing,
) (errors.DecompressError || error{ NoIndex, NoGain })!Progress {
    var work: WorkMemory = .init(gpa);
    defer work.deinit();
    const chunk_gpa = work.allocator();
    var scratch_a: chunk_core.PageScratch = undefined;
    var scratch_b: chunk_core.PageScratch = undefined;
    var k: usize = 0;
    var filled: usize = 0;
    while (k + 2 <= index.chunkCount()) : (k += 2) {
        const offsets = [3]u64{ index.entry(k).offset, index.entry(k + 1).offset, index.entry(k + 2).offset };
        const n_a: usize = @intCast(index.entry(k + 1).first - index.entry(k).first);
        const n_b: usize = @intCast(index.entry(k + 2).first - index.entry(k + 1).first);
        if (filled + n_a + n_b > dst.len) break;
        const when: PairWhen = switch (pairing) {
            .always => .always,
            .where_gains => if (k == 0) .gain_or_fail else .where_gains,
        };
        try decompressChunkPairAtWithScratch(T, chunk_gpa, file, src_bytes, 0, offsets, dst[filled..][0..n_a], dst[filled + n_a ..][0..n_b], when, &scratch_a, &scratch_b);
        filled += n_a + n_b;
    }
    // The rest one by one, from where the pairs end.
    var rest = dst[filled..];
    var src: Source = .initSliceAt(src_bytes, @intCast(index.entry(k).offset));
    while (true) {
        if (rest.len == 0) {
            const next_type = try file.peekNumberType(&src, null);
            return .{ .n_processed = dst.len, .finished = next_type == null };
        }
        var chunk = try file.chunkDecompressorWithScratch(T, chunk_gpa, &scratch_a, &src, rest.len, null) orelse {
            return .{ .n_processed = dst.len - rest.len, .finished = true };
        };
        defer chunk.deinit(chunk_gpa);
        if (rest.len >= chunk.n) {
            _ = try chunk.read(rest[0..chunk.n]);
            rest = rest[chunk.n..];
            continue;
        }
        try readPart(T, &chunk, 0, rest);
        return .{ .n_processed = dst.len, .finished = false };
    }
}

/// Whether two chunks are decoded together (`latent.pair_decoding`).
pub const pair_decoding = latent.pair_decoding;

/// When `decompressChunkPair` decodes its two chunks together.
pub const PairWhen = enum {
    /// Where both gain from it; else one after the other.
    where_gains,
    /// Where both gain from it; else `error.NoGain`, with nothing read.
    gain_or_fail,
    /// Always, gain or not: for tests of the pairs.
    always,
};

/// Decodes the two chunks whose bytes lie between `offsets`, each into its
/// destination of exactly its numbers, with their tANS steps paired.
fn decompressChunkPair(comptime T: type, gpa: Allocator, file: *const FileDecompressor, src_bytes: []const u8, offsets: [3]u64, dst_a: []T, dst_b: []T, when: PairWhen) (errors.DecompressError || error{NoGain})!void {
    return decompressChunkPairAt(T, gpa, file, src_bytes, 0, offsets, dst_a, dst_b, when);
}

/// `decompressChunkPair` where `bytes` holds the file from `bytes_offset`
/// on. Any failure is `error.Corruption` or the like with nothing recorded:
/// the caller decodes the chunks again one by one to learn what it was.
pub fn decompressChunkPairAt(comptime T: type, gpa: Allocator, file: *const FileDecompressor, bytes: []const u8, bytes_offset: u64, offsets: [3]u64, dst_a: []T, dst_b: []T, when: PairWhen) (errors.DecompressError || error{NoGain})!void {
    var scratch_a: chunk_core.PageScratch = undefined;
    var scratch_b: chunk_core.PageScratch = undefined;
    return decompressChunkPairAtWithScratch(T, gpa, file, bytes, bytes_offset, offsets, dst_a, dst_b, when, &scratch_a, &scratch_b);
}

pub fn decompressChunkPairAtWithScratch(
    comptime T: type,
    gpa: Allocator,
    file: *const FileDecompressor,
    bytes: []const u8,
    bytes_offset: u64,
    offsets: [3]u64,
    dst_a: []T,
    dst_b: []T,
    when: PairWhen,
    scratch_a: *chunk_core.PageScratch,
    scratch_b: *chunk_core.PageScratch,
) (errors.DecompressError || error{NoGain})!void {
    const rel = [3]usize{ @intCast(offsets[0] - bytes_offset), @intCast(offsets[1] - bytes_offset), @intCast(offsets[2] - bytes_offset) };
    var src_a: Source = .initSliceAt(bytes[0..rel[1]], rel[0]);
    var src_b: Source = .initSliceAt(bytes[0..rel[2]], rel[1]);
    const start_a = src_a.bytesConsumed();
    const n_a = try file.readChunkPreamble(&src_a, NumberType.of(T), null) orelse return error.Corruption;
    const start_b = src_b.bytesConsumed();
    const n_b = try file.readChunkPreamble(&src_b, NumberType.of(T), null) orelse return error.Corruption;
    if (n_a != dst_a.len or n_b != dst_b.len) return error.Corruption;
    var chunk_a = try file.inner.chunkDecompressor(T, gpa, &src_a, null);
    defer chunk_a.deinit(gpa);
    var chunk_b = try file.inner.chunkDecompressor(T, gpa, &src_b, null);
    defer chunk_b.deinit(gpa);
    const paired = when == .always or chunk_a.core.pairsWith(chunk_b.core);
    if (!paired and when == .gain_or_fail) return error.NoGain;
    if (paired) {
        var a: ChunkDecompressor(T) = .{
            .chunk = chunk_a,
            .page = try chunk_a.pageDecompressorWithScratch(gpa, scratch_a, &src_a, n_a, dst_a.len, null),
            .n = n_a,
            .has_checksum = file.flags.chunk_checksums,
            .start = start_a,
            .diag = null,
        };
        defer a.page.deinit(gpa);
        var b: ChunkDecompressor(T) = .{
            .chunk = chunk_b,
            .page = try chunk_b.pageDecompressorWithScratch(gpa, scratch_b, &src_b, n_b, dst_b.len, null),
            .n = n_b,
            .has_checksum = file.flags.chunk_checksums,
            .start = start_b,
            .diag = null,
        };
        defer b.page.deinit(gpa);
        var failed: chunk_core.Side = .a;
        const n = try a.readPair(dst_a, &b, dst_b, &failed);
        _ = try a.read(dst_a[n..]);
        _ = try b.read(dst_b[n..]);
    } else {
        {
            var a: ChunkDecompressor(T) = .{
                .chunk = chunk_a,
                .page = try chunk_a.pageDecompressorWithScratch(gpa, scratch_a, &src_a, n_a, dst_a.len, null),
                .n = n_a,
                .has_checksum = file.flags.chunk_checksums,
                .start = start_a,
                .diag = null,
            };
            defer a.page.deinit(gpa);
            _ = try a.read(dst_a);
        }
        {
            var b: ChunkDecompressor(T) = .{
                .chunk = chunk_b,
                .page = try chunk_b.pageDecompressorWithScratch(gpa, scratch_a, &src_b, n_b, dst_b.len, null),
                .n = n_b,
                .has_checksum = file.flags.chunk_checksums,
                .start = start_b,
                .diag = null,
            };
            defer b.page.deinit(gpa);
            _ = try b.read(dst_b);
        }
    }
    if (src_a.bytesConsumed() != rel[1] or src_b.bytesConsumed() != rel[2]) return error.Corruption;
}

/// The chunk index at the end of `src_bytes`, a whole standalone file, if it
/// has one (see `CompressOptions.index`). An index that does not fit the
/// file is corruption.
pub fn readIndex(src_bytes: []const u8, options: DecompressOptions) errors.ReadError!?chunk_index.Index {
    var src: Source = .initSlice(src_bytes);
    _ = try FileDecompressor.init(&src, options.diagnostics);
    return chunk_index.find(src_bytes, src.bytesConsumed(), options.diagnostics);
}

/// Decompresses one whole chunk from `chunk`, exactly its bytes as the
/// index gives them, into `dst`, exactly its numbers. A chunk that is not
/// what the index says it is, is corruption. The places of `diag` count
/// from the start of `chunk`: `inIndexedChunk` moves them into the file.
pub fn decompressChunk(comptime T: type, gpa: Allocator, file: *const FileDecompressor, chunk: []const u8, dst: []T, diag: ?*Diagnostics) errors.DecompressError!void {
    var scratch: chunk_core.PageScratch = undefined;
    return decompressChunkWithScratch(T, gpa, &scratch, file, chunk, dst, diag);
}

pub fn decompressChunkWithScratch(
    comptime T: type,
    gpa: Allocator,
    scratch: *chunk_core.PageScratch,
    file: *const FileDecompressor,
    chunk: []const u8,
    dst: []T,
    diag: ?*Diagnostics,
) errors.DecompressError!void {
    var src: Source = .initSlice(chunk);
    var decompressor = try file.chunkDecompressorWithScratch(T, gpa, scratch, &src, dst.len, diag) orelse return errors.corruptionAt(diag, .invalid_index, 0);
    defer decompressor.deinit(gpa);
    if (decompressor.n != dst.len) return errors.corruptionAt(diag, .invalid_index, 0);
    _ = try decompressor.read(dst);
    if (src.bytesConsumed() != chunk.len) return errors.corruptionAt(diag, .invalid_index, src.bytesConsumed());
}

/// Decompresses the numbers of a standalone file from number `first` on
/// into `dst`, and returns how many there were: `dst.len`, or fewer where
/// the file ends. With a chunk index only the chunks that hold them are
/// read; without one, every chunk from the start.
pub fn decompressRange(comptime T: type, gpa: Allocator, src_bytes: []const u8, first: u64, dst: []T, options: DecompressOptions) errors.DecompressError!usize {
    const diag = options.diagnostics;
    var src: Source = .initSlice(src_bytes);
    const file = try FileDecompressor.init(&src, diag);
    var work: ?WorkMemory = null;
    defer if (work) |*w| w.deinit();
    var scratch: chunk_core.PageScratch = undefined;
    const index = try chunk_index.find(src_bytes, src.bytesConsumed(), diag) orelse {
        work = .init(gpa);
        return decompressRangeInOrder(T, work.?.allocator(), &scratch, &file, &src, first, dst, diag);
    };
    if (first >= index.numberCount()) return 0;
    var filled: usize = 0;
    var chunk_i = index.chunkOf(first);
    var chunks_decoded: usize = 0;
    while (filled < dst.len and chunk_i < index.chunkCount()) : ({
        chunk_i += 1;
        chunks_decoded += 1;
    }) {
        if (chunks_decoded == 1) work = .init(gpa);
        const chunk_gpa = if (work) |*w| w.allocator() else gpa;
        const start = index.entry(chunk_i);
        const end = index.entry(chunk_i + 1);
        const skip: usize = @intCast(first + filled - start.first);
        const take = @min(end.first - start.first - skip, dst.len - filled);
        var chunk_src: Source = .initSlice(src_bytes[@intCast(start.offset)..@intCast(end.offset)]);
        var chunk = (file.chunkDecompressorWithScratch(T, chunk_gpa, &scratch, &chunk_src, skip + take, diag) catch |err| return inIndexedChunk(diag, chunk_i, start.offset, err)) orelse
            return inIndexedChunk(diag, chunk_i, start.offset, errors.corruptionAt(diag, .invalid_index, 0));
        defer chunk.deinit(chunk_gpa);
        if (chunk.n != end.first - start.first) return inIndexedChunk(diag, chunk_i, start.offset, errors.corruptionAt(diag, .invalid_index, 0));
        readPart(T, &chunk, skip, dst[filled..][0..take]) catch |err| return inIndexedChunk(diag, chunk_i, start.offset, err);
        filled += take;
    }
    return filled;
}

fn decompressRangeInOrder(comptime T: type, gpa: Allocator, scratch: *chunk_core.PageScratch, file: *const FileDecompressor, src: *Source, first: u64, dst: []T, diag: ?*Diagnostics) errors.DecompressError!usize {
    var chunk_first: u64 = 0;
    var filled: usize = 0;
    var chunk_i: u64 = 0;
    while (filled < dst.len) : (chunk_i += 1) {
        // What the range needs of the chunk bounds its working memory.
        const needed = std.math.cast(usize, first + dst.len - chunk_first) orelse std.math.maxInt(usize);
        var chunk = (file.chunkDecompressorWithScratch(T, gpa, scratch, src, needed, diag) catch |err| return inChunk(diag, chunk_i, err)) orelse break;
        defer chunk.deinit(gpa);
        const skip: usize = @intCast(@min(first + filled - chunk_first, chunk.n));
        if (skip == chunk.n) {
            // Before the range: read to its end all the same, for that is
            // where the next chunk starts. It holds no more numbers than
            // the range needs read, so its working memory is bounded too.
            var skip_buf: [full_batch_n]T = undefined;
            while (chunk.nRemaining() > 0) _ = chunk.read(&skip_buf) catch |err| return inChunk(diag, chunk_i, err);
            chunk_first += chunk.n;
            continue;
        }
        const take = @min(chunk.n - skip, dst.len - filled);
        readPart(T, &chunk, skip, dst[filled..][0..take]) catch |err| return inChunk(diag, chunk_i, err);
        filled += take;
        chunk_first += chunk.n;
        // A chunk read only in part leaves the source inside it.
        if (skip + take < chunk.n) break;
    }
    return filled;
}

/// Reads numbers `skip` to `skip + dst.len` of `chunk` into `dst`, the ones
/// before them into a scratch batch.
pub fn readPart(comptime T: type, chunk: *ChunkDecompressor(T), skip: usize, dst: []T) errors.DecompressError!void {
    var scratch: [full_batch_n]T = undefined;
    var to_skip = skip;
    var rest = dst;
    while (rest.len > 0) {
        if (to_skip == 0 and rest.len >= full_batch_n) {
            const whole = rest.len / full_batch_n * full_batch_n;
            _ = try chunk.read(rest[0..whole]);
            rest = rest[whole..];
            continue;
        }
        // A batch of which only a part is wanted.
        const progress = try chunk.read(&scratch);
        const skipped = @min(to_skip, progress.n_processed);
        to_skip -= skipped;
        const copied = @min(rest.len, progress.n_processed - skipped);
        @memcpy(rest[0..copied], scratch[skipped..][0..copied]);
        rest = rest[copied..];
        if (progress.n_processed == 0) return error.InsufficientData;
    }
}

/// Reports `reason` unless the reader already ran past the data, in which
/// case the data is merely incomplete.
fn corruptAt(reader: *const BitReader, diag: ?*Diagnostics, reason: errors.Reason) error{ InsufficientData, Corruption } {
    reader.checkInBounds() catch return error.InsufficientData;
    return errors.corruptionAt(diag, reason, reader.byteOffset());
}

test "hintedCapacity follows the hint only within a factor of two" {
    try std.testing.expectEqual(@as(usize, 100), hintedCapacity(100, 0));
    try std.testing.expectEqual(@as(usize, 150), hintedCapacity(100, 150));
    try std.testing.expectEqual(@as(usize, 200), hintedCapacity(100, std.math.maxInt(u64)));
    try std.testing.expectEqual(@as(usize, 0), hintedCapacity(0, 1 << 40));
    const huge = std.math.maxInt(usize) - 3;
    try std.testing.expectEqual(huge, hintedCapacity(huge, std.math.maxInt(u64)));
}
