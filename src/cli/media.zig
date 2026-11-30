//! Media wrappers: binary PGM/PPM images and PCM WAV audio stored as pco.
//!
//! A `.pcom` file keeps everything of the original file that is not sample
//! data verbatim (the header before the samples and whatever follows them)
//! and the samples as an extended pco stream: images with the grid delta
//! over rows and channels, audio with a per-channel delta. Decompression
//! restores the original file bit for bit.
//!
//! Layout (integers little-endian):
//!
//!     "pcom", version u8 = 1, kind u8, number type u8, bytes per sample u8,
//!     sample endianness u8 (0 little, 1 big), 3 reserved zero bytes,
//!     prefix length u32, prefix, suffix length u32, suffix,
//!     sample count u64, CRC-32C u32 of everything before it,
//!     standalone pco stream with a checksum per chunk
//!
//! With the two checksums a damaged `.pcom` file is an error, never another
//! file than the original.

const std = @import("std");
const pcodec = @import("pcodec");
const args_mod = @import("args.zig");
const main_mod = @import("main.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const NumberType = pcodec.NumberType;
const RunError = main_mod.RunError;

pub const magic = "pcom";
pub const container_version: u8 = 1;
const fixed_header_len = 12;
/// CRC-32C, the checksum of the chunks as well.
const Crc32c = pcodec.checksum.Crc32c;
/// Media files are processed in memory; larger ones are refused.
pub const max_file_bytes: usize = 1 << 30;

pub const Kind = enum(u8) { netpbm = 1, wav = 2 };
pub const Endian = enum(u8) { little = 0, big = 1 };

/// How the samples of a media file are laid out.
pub const Layout = struct {
    kind: Kind,
    /// The number type the samples are compressed as.
    number_type: NumberType,
    /// Bytes of one sample in the original file.
    source_bytes: u8,
    endian: Endian,
    /// Where the samples start and how many bytes of them there are.
    data_start: usize,
    data_len: usize,
    /// Interleaved channels.
    channels: u32,
    /// Samples per image row (width times channels); 0 for audio.
    row_len: u32,

    pub fn sampleCount(self: Layout) usize {
        return self.data_len / self.source_bytes;
    }
};

pub const ParseError = error{UnsupportedMedia};

/// Recognizes a binary PGM/PPM or a PCM WAV file.
pub fn parse(bytes: []const u8) ParseError!Layout {
    if (std.mem.startsWith(u8, bytes, "P5") or std.mem.startsWith(u8, bytes, "P6")) return parseNetpbm(bytes);
    if (std.mem.startsWith(u8, bytes, "RIFF")) return parseWav(bytes);
    return error.UnsupportedMedia;
}

/// Reads the next decimal field of a netpbm header, skipping whitespace and
/// `#` comments before it.
fn netpbmField(bytes: []const u8, pos: *usize) ParseError!u32 {
    var i = pos.*;
    while (i < bytes.len) {
        if (bytes[i] == '#') {
            while (i < bytes.len and bytes[i] != '\n') i += 1;
        } else if (std.ascii.isWhitespace(bytes[i])) {
            i += 1;
        } else break;
    }
    const start = i;
    while (i < bytes.len and bytes[i] >= '0' and bytes[i] <= '9') i += 1;
    const value = args_mod.parseDecimal(bytes[start..i]) orelse return error.UnsupportedMedia;
    pos.* = i;
    return std.math.cast(u32, value) orelse error.UnsupportedMedia;
}

fn parseNetpbm(bytes: []const u8) ParseError!Layout {
    const channels: u32 = if (bytes[1] == '5') 1 else 3;
    var pos: usize = 2;
    const width = try netpbmField(bytes, &pos);
    const height = try netpbmField(bytes, &pos);
    const max_value = try netpbmField(bytes, &pos);
    // Exactly one whitespace byte separates the header from the samples.
    if (pos >= bytes.len or !std.ascii.isWhitespace(bytes[pos])) return error.UnsupportedMedia;
    pos += 1;
    if (width == 0 or height == 0 or max_value == 0 or max_value > 65535) return error.UnsupportedMedia;
    const source_bytes: u8 = if (max_value < 256) 1 else 2;
    const row_len = std.math.mul(u32, width, channels) catch return error.UnsupportedMedia;
    const data_len = std.math.mul(usize, @as(usize, row_len) * source_bytes, height) catch return error.UnsupportedMedia;
    if (data_len > bytes.len - pos) return error.UnsupportedMedia;
    return .{
        .kind = .netpbm,
        .number_type = if (source_bytes == 1) .u8 else .u16,
        .source_bytes = source_bytes,
        .endian = .big,
        .data_start = pos,
        .data_len = data_len,
        .channels = channels,
        .row_len = row_len,
    };
}

const wave_format_pcm = 1;
const wave_format_float = 3;
const wave_format_extensible = 0xFFFE;

fn parseWav(bytes: []const u8) ParseError!Layout {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.UnsupportedMedia;
    var pos: usize = 12;
    var format_tag: u16 = 0;
    var channels: u16 = 0;
    var bits: u16 = 0;
    while (bytes.len - pos >= 8) {
        const id = bytes[pos..][0..4];
        const size: usize = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        const body = pos + 8;
        if (std.mem.eql(u8, id, "fmt ")) {
            if (size < 16 or size > bytes.len - body) return error.UnsupportedMedia;
            format_tag = std.mem.readInt(u16, bytes[body..][0..2], .little);
            channels = std.mem.readInt(u16, bytes[body + 2 ..][0..2], .little);
            bits = std.mem.readInt(u16, bytes[body + 14 ..][0..2], .little);
            // The extensible format keeps the real tag in its sub-format.
            if (format_tag == wave_format_extensible and size >= 26) format_tag = std.mem.readInt(u16, bytes[body + 24 ..][0..2], .little);
        } else if (std.mem.eql(u8, id, "data")) {
            return wavLayout(format_tag, channels, bits, body, @min(size, bytes.len - body));
        }
        // Chunks are padded to an even size.
        const padded = size + (size & 1);
        if (padded > bytes.len - body) return error.UnsupportedMedia;
        pos = body + padded;
    }
    return error.UnsupportedMedia;
}

fn wavLayout(format_tag: u16, channels: u16, bits: u16, data_start: usize, available: usize) ParseError!Layout {
    if (channels == 0 or channels > 256) return error.UnsupportedMedia;
    const number_type: NumberType = switch (format_tag) {
        wave_format_pcm => switch (bits) {
            8 => .u8,
            16 => .i16,
            24, 32 => .i32,
            else => return error.UnsupportedMedia,
        },
        wave_format_float => switch (bits) {
            32 => .f32,
            64 => .f64,
            else => return error.UnsupportedMedia,
        },
        else => return error.UnsupportedMedia,
    };
    const source_bytes: u8 = @intCast(bits / 8);
    // A partial final frame stays in the suffix.
    const frame_bytes = @as(usize, source_bytes) * channels;
    return .{
        .kind = .wav,
        .number_type = number_type,
        .source_bytes = source_bytes,
        .endian = .little,
        .data_start = data_start,
        .data_len = available / frame_bytes * frame_bytes,
        .channels = channels,
        .row_len = 0,
    };
}

fn matchesHostLayout(comptime T: type, layout: Layout) bool {
    const native = @import("builtin").cpu.arch.endian();
    return switch (T) {
        u8 => true,
        u16 => (layout.endian == .little) == (native == .little),
        i16, f32, f64 => native == .little,
        i32 => layout.source_bytes == 4 and native == .little,
        else => false,
    };
}

/// Decodes samples of `source_bytes` bytes each into numbers.
fn samplesToNums(comptime T: type, layout: Layout, data: []const u8, nums: []T) void {
    const width = layout.source_bytes;
    if (comptime T == u8 or T == i16 or T == f32 or T == f64 or T == u16 or T == i32) {
        if (matchesHostLayout(T, layout)) {
            @memcpy(std.mem.sliceAsBytes(nums), data);
            return;
        }
        if (T == u16 and width == 2) {
            @memcpy(std.mem.sliceAsBytes(nums), data);
            for (nums) |*num| num.* = @byteSwap(num.*);
            return;
        }
    }
    for (nums, 0..) |*num, i| {
        const sample = data[i * width ..][0..width];
        num.* = switch (T) {
            u8 => sample[0],
            u16 => std.mem.readInt(u16, sample[0..2], if (layout.endian == .big) .big else .little),
            i16 => std.mem.readInt(i16, sample[0..2], .little),
            i32 => if (width == 3) std.mem.readInt(i24, sample[0..3], .little) else std.mem.readInt(i32, sample[0..4], .little),
            f32 => @bitCast(std.mem.readInt(u32, sample[0..4], .little)),
            f64 => @bitCast(std.mem.readInt(u64, sample[0..8], .little)),
            else => unreachable,
        };
    }
}

/// The inverse of `samplesToNums`. Fails if a number does not fit the
/// sample width, which only a corrupt file can cause.
fn numsToSamples(comptime T: type, layout: Layout, nums: []const T, data: []u8) error{Corruption}!void {
    const width = layout.source_bytes;
    if (matchesHostLayout(T, layout)) {
        @memcpy(data, std.mem.sliceAsBytes(nums));
        return;
    }
    if (T == u16 and width == 2) {
        const out_u16: []align(1) u16 = @ptrCast(data);
        for (nums, out_u16) |num, *dst| dst.* = @byteSwap(num);
        return;
    }
    for (nums, 0..) |num, i| {
        const sample = data[i * width ..][0..width];
        switch (T) {
            u8 => sample[0] = num,
            u16 => std.mem.writeInt(u16, sample[0..2], num, if (layout.endian == .big) .big else .little),
            i16 => std.mem.writeInt(i16, sample[0..2], num, .little),
            i32 => if (width == 3) {
                std.mem.writeInt(i24, sample[0..3], std.math.cast(i24, num) orelse return error.Corruption, .little);
            } else std.mem.writeInt(i32, sample[0..4], num, .little),
            f32 => std.mem.writeInt(u32, sample[0..4], @bitCast(num), .little),
            f64 => std.mem.writeInt(u64, sample[0..8], @bitCast(num), .little),
            else => unreachable,
        }
    }
}

/// The delta encoding that suits the layout: the grid over rows and channels
/// for images, a per-channel prediction for interleaved audio, and the
/// automatic choice for mono audio.
fn deltaSpecFor(layout: Layout) pcodec.DeltaSpec {
    // A row longer than the grid delta reaches back, an image some sixteen
    // million samples wide, is left to the automatic choice.
    if (layout.kind == .netpbm and layout.row_len > max_grid_row_len) return .auto;
    if (layout.kind == .netpbm) return .{ .try_grid = .{ .row_len = layout.row_len, .stride = layout.channels } };
    if (layout.channels == 1) return .auto;
    // Left and upper neighbour coincide: the previous sample of the channel.
    return .{ .try_grid = .{ .row_len = layout.channels, .stride = layout.channels } };
}

const max_grid_row_len = @FieldType(pcodec.DeltaEncoding.Grid, "config").max_row_len;

pub const EncodeError = Allocator.Error || error{ UnsupportedMedia, WriteFailed, InvalidArgument };

/// Writes the `.pcom` form of a media file.
pub fn encode(gpa: Allocator, bytes: []const u8, level: usize, writer: *Io.Writer) EncodeError!void {
    return encodeImpl(false, {}, gpa, bytes, level, writer);
}

fn encodeWithIo(io: Io, gpa: Allocator, bytes: []const u8, level: usize, writer: *Io.Writer) EncodeError!void {
    return encodeImpl(true, io, gpa, bytes, level, writer);
}

fn encodeImpl(comptime use_io: bool, io: if (use_io) Io else void, gpa: Allocator, bytes: []const u8, level: usize, writer: *Io.Writer) EncodeError!void {
    const layout = try parse(bytes);
    const prefix = bytes[0..layout.data_start];
    const data = bytes[layout.data_start..][0..layout.data_len];
    const suffix = bytes[layout.data_start + layout.data_len ..];
    const prefix_len = std.math.cast(u32, prefix.len) orelse return error.UnsupportedMedia;
    const suffix_len = std.math.cast(u32, suffix.len) orelse return error.UnsupportedMedia;

    var crc: Crc32c = .{};
    var counts: [8]u8 = undefined;
    const fixed: [fixed_header_len]u8 = (magic ++ [_]u8{ container_version, @backingInt(layout.kind), layout.number_type.toByte(), layout.source_bytes, @backingInt(layout.endian), 0, 0, 0 }).*;
    std.mem.writeInt(u32, counts[0..4], prefix_len, .little);
    std.mem.writeInt(u32, counts[4..8], suffix_len, .little);
    for ([_][]const u8{ &fixed, counts[0..4], prefix, counts[4..8], suffix }) |part| {
        crc.update(part);
        try writer.writeAll(part);
    }
    std.mem.writeInt(u64, &counts, layout.sampleCount(), .little);
    crc.update(&counts);
    try writer.writeAll(&counts);
    try writer.writeInt(u32, crc.final(), .little);
    switch (layout.number_type) {
        inline .u8, .u16, .i16, .i32, .f32, .f64 => |tag| try encodeSamples(tag.Type(), use_io, io, gpa, layout, data, level, writer),
        else => unreachable,
    }
}

fn encodeSamples(comptime T: type, comptime use_io: bool, io: if (use_io) Io else void, gpa: Allocator, layout: Layout, data: []const u8, level: usize, writer: *Io.Writer) EncodeError!void {
    const config: pcodec.ChunkConfig = .{ .compression_level = level, .delta_spec = deltaSpecFor(layout), .enable_8_bit = true };
    const sample_count = layout.sampleCount();
    const borrow_ok = matchesHostLayout(T, layout) and (@intFromPtr(data.ptr) % @alignOf(T) == 0);
    var owned: ?[]T = null;
    defer if (owned) |buf| gpa.free(buf);
    const nums: []const T = if (borrow_ok)
        std.mem.bytesAsSlice(T, @as([]align(@alignOf(T)) const u8, @alignCast(data)))
    else blk: {
        const buf = try gpa.alloc(T, sample_count);
        owned = buf;
        samplesToNums(T, layout, data, buf);
        break :blk buf;
    };
    // The container checks that the stream ends where it says: no index,
    // which only a whole `.pco` file has use for.
    if (comptime use_io) {
        const chunks = if (sample_count == 0) 1 else (sample_count - 1) / pcodec.constants.default_max_page_n + 1;
        const threads = @min(std.Thread.getCpuCount() catch 1, chunks);
        pcodec.parallel.compressInto(T, io, gpa, nums, &config, writer, .{
            .chunk_checksums = true,
            .index = false,
            .max_concurrent_chunks = threads,
        }) catch |err| switch (err) {
            error.Canceled => unreachable,
            else => |other| return other,
        };
    } else {
        try pcodec.standalone.compressInto(T, gpa, nums, &config, writer, .{ .chunk_checksums = true, .index = false });
    }
}

pub const DecodeError = Allocator.Error || error{ Corruption, InsufficientData, WriteFailed };

/// Restores the original media file from its `.pcom` form.
pub fn decode(gpa: Allocator, bytes: []const u8, writer: *Io.Writer) DecodeError!void {
    if (bytes.len < fixed_header_len) return error.InsufficientData;
    if (!std.mem.eql(u8, bytes[0..4], magic) or bytes[4] != container_version) return error.Corruption;
    const kind = std.enums.fromInt(Kind, bytes[5]) orelse return error.Corruption;
    const number_type = NumberType.fromByte(bytes[6]) orelse return error.Corruption;
    const source_bytes = bytes[7];
    const endian = std.enums.fromInt(Endian, bytes[8]) orelse return error.Corruption;
    if (bytes[9] != 0 or bytes[10] != 0 or bytes[11] != 0) return error.Corruption;

    var rest = bytes[fixed_header_len..];
    const prefix = try takeBlock(&rest);
    const suffix = try takeBlock(&rest);
    if (rest.len < 8 + 4) return error.InsufficientData;
    const sample_count = std.math.cast(usize, std.mem.readInt(u64, rest[0..8], .little)) orelse return error.Corruption;
    // Before anything is believed: every byte up to here is under the
    // checksum, and the samples are under those of their chunks.
    const header_len = bytes.len - rest.len + 8;
    if (std.mem.readInt(u32, rest[8..12], .little) != Crc32c.hash(bytes[0..header_len])) return error.Corruption;
    const layout: Layout = .{ .kind = kind, .number_type = number_type, .source_bytes = source_bytes, .endian = endian, .data_start = 0, .data_len = 0, .channels = 1, .row_len = 0 };
    if (!isConsistent(layout)) return error.Corruption;
    // No file that `encode` took had more: a count beyond that is a claim
    // on memory the samples would not fill.
    if (sample_count > max_file_bytes / source_bytes) return error.Corruption;

    try writer.writeAll(prefix);
    switch (number_type) {
        inline .u8, .u16, .i16, .i32, .f32, .f64 => |tag| try decodeSamples(tag.Type(), gpa, layout, rest[12..], sample_count, writer),
        else => return error.Corruption,
    }
    try writer.writeAll(suffix);
}

/// Splits a length-prefixed block off the front of `rest`.
fn takeBlock(rest: *[]const u8) error{InsufficientData}![]const u8 {
    if (rest.len < 4) return error.InsufficientData;
    const len: usize = std.mem.readInt(u32, rest.*[0..4], .little);
    if (len > rest.len - 4) return error.InsufficientData;
    const block = rest.*[4..][0..len];
    rest.* = rest.*[4 + len ..];
    return block;
}

/// Whether the sample width and endianness are ones `encode` produces for
/// the number type.
fn isConsistent(layout: Layout) bool {
    return switch (layout.number_type) {
        .u8 => layout.source_bytes == 1,
        .u16 => layout.source_bytes == 2 and layout.kind == .netpbm,
        .i16 => layout.source_bytes == 2 and layout.endian == .little,
        .i32 => (layout.source_bytes == 3 or layout.source_bytes == 4) and layout.endian == .little,
        .f32 => layout.source_bytes == 4 and layout.endian == .little,
        .f64 => layout.source_bytes == 8 and layout.endian == .little,
        else => false,
    };
}

fn decodeSamples(comptime T: type, gpa: Allocator, layout: Layout, stream: []const u8, sample_count: usize, writer: *Io.Writer) DecodeError!void {
    // Decode chunk by chunk and stream directly to `writer` so neither full
    // decoded numbers nor full raw sample bytes need to sit in RAM at once.
    var work: pcodec.WorkMemory = .init(gpa);
    defer work.deinit();
    const chunk_gpa = work.allocator();
    var nums: std.ArrayList(T) = .empty;
    defer nums.deinit(gpa);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var src: pcodec.Source = .initSlice(stream);
    const file = pcodec.standalone.FileDecompressor.init(&src, null) catch |err| return streamError(err);
    var page_scratch: pcodec.PageScratch = undefined;
    var done: usize = 0;
    while (true) {
        var chunk = (file.chunkDecompressorWithScratch(T, chunk_gpa, &page_scratch, &src, sample_count - done, null) catch |err| return streamError(err)) orelse break;
        defer chunk.deinit(chunk_gpa);
        if (chunk.n > sample_count - done) return error.Corruption;
        try nums.resize(gpa, chunk.n);
        _ = chunk.read(nums.items) catch |err| return streamError(err);
        if (matchesHostLayout(T, layout)) {
            try writer.writeAll(std.mem.sliceAsBytes(nums.items));
        } else {
            const out_bytes = std.math.mul(usize, chunk.n, layout.source_bytes) catch return error.Corruption;
            try data.resize(gpa, out_bytes);
            try numsToSamples(T, layout, nums.items, data.items);
            try writer.writeAll(data.items);
        }
        done += chunk.n;
    }
    if (done != sample_count) return error.Corruption;
    if ((src.peekByte() catch return error.Corruption) != null) return error.Corruption;
}

/// What a failure to read the pco stream of a container is to its reader.
fn streamError(err: pcodec.errors.DecompressError) DecodeError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InsufficientData => error.InsufficientData,
        error.Corruption, error.InvalidArgument, error.ReadFailed => error.Corruption,
    };
}

fn readWhole(io: Io, gpa: Allocator, path: []const u8) RunError![]u8 {
    if (main_mod.isStandard(path)) {
        var buffer: [1 << 16]u8 = undefined;
        var reader = Io.File.stdin().readerStreaming(io, &buffer);
        return reader.interface.allocRemaining(gpa, .limited(max_file_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return main_mod.failInput("{s}: larger than the supported {d} bytes", .{ path, max_file_bytes }),
            error.ReadFailed => return main_mod.failFile(path, reader.err orelse error.ReadFailed),
        };
    }
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return main_mod.failInput("{s}: larger than the supported {d} bytes", .{ path, max_file_bytes }),
        else => return main_mod.failFile(path, err),
    };
}

pub fn compressFile(io: Io, gpa: Allocator, options: *const args_mod.MediaCompress) RunError!void {
    if (options.level > pcodec.constants.max_compression_level) return main_mod.failInput("compression level must be at most {d}", .{pcodec.constants.max_compression_level});
    const bytes = try readWhole(io, gpa, options.input);
    defer gpa.free(bytes);
    var out_buffer: [1 << 16]u8 = undefined;
    var output: main_mod.Output = undefined;
    try output.init(io, options.output, &out_buffer, options.input);
    defer output.deinit(io);
    encodeWithIo(io, gpa, bytes, options.level, output.interface()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedMedia => return main_mod.failInput("{s}: not a binary PGM/PPM image or a PCM WAV file", .{options.input}),
        error.WriteFailed => return output.failWrite(),
        error.InvalidArgument => return main_mod.failInput("{s}: cannot be compressed with these settings", .{options.input}),
    };
    try output.commit(io);
}

pub fn decompressFile(io: Io, gpa: Allocator, options: *const args_mod.MediaDecompress) RunError!void {
    const bytes = try readWhole(io, gpa, options.input);
    defer gpa.free(bytes);
    var out_buffer: [1 << 16]u8 = undefined;
    var output: main_mod.Output = undefined;
    try output.init(io, options.output, &out_buffer, options.input);
    defer output.deinit(io);
    decode(gpa, bytes, output.interface()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WriteFailed => return output.failWrite(),
        error.Corruption, error.InsufficientData => return main_mod.failInput("{s}: {t}: not a valid .pcom file", .{ options.input, err }),
    };
    try output.commit(io);
}

test "netpbmField skips whitespace and comments" {
    const header = "P5 # a comment\n  12\t# another\n345 ";
    var pos: usize = 2;
    try std.testing.expectEqual(@as(u32, 12), try netpbmField(header, &pos));
    try std.testing.expectEqual(@as(u32, 345), try netpbmField(header, &pos));
    try std.testing.expectError(error.UnsupportedMedia, netpbmField(header, &pos));
    var bad: usize = 0;
    try std.testing.expectError(error.UnsupportedMedia, netpbmField("x", &bad));
    try std.testing.expectError(error.UnsupportedMedia, netpbmField("99999999999", &bad));
}

test "samplesToNums and numsToSamples are inverse for every sample format" {
    const cases = [_]struct { NumberType, u8, Endian }{
        .{ .u8, 1, .big }, .{ .u16, 2, .big }, .{ .i16, 2, .little }, .{ .i32, 3, .little }, .{ .i32, 4, .little }, .{ .f32, 4, .little }, .{ .f64, 8, .little },
    };
    var prng: std.Random.DefaultPrng = .init(0x5a3);
    inline for (cases) |case| {
        const T = case[0].Type();
        const layout: Layout = .{ .kind = .wav, .number_type = case[0], .source_bytes = case[1], .endian = case[2], .data_start = 0, .data_len = 0, .channels = 1, .row_len = 0 };
        const len = 40 * @as(usize, case[1]);
        var data: [40 * 8]u8 = undefined;
        prng.random().bytes(&data);
        var nums: [40]T = undefined;
        samplesToNums(T, layout, data[0..len], &nums);
        var back: [40 * 8]u8 = undefined;
        try numsToSamples(T, layout, &nums, back[0..len]);
        try std.testing.expectEqualSlices(u8, data[0..len], back[0..len]);
    }
    const layout24: Layout = .{ .kind = .wav, .number_type = .i32, .source_bytes = 3, .endian = .little, .data_start = 0, .data_len = 0, .channels = 1, .row_len = 0 };
    var three: [3]u8 = undefined;
    try std.testing.expectError(error.Corruption, numsToSamples(i32, layout24, &.{1 << 23}, &three));
}

test "takeBlock checks the length against the data" {
    var rest: []const u8 = &.{ 2, 0, 0, 0, 'a', 'b', 9 };
    try std.testing.expectEqualStrings("ab", try takeBlock(&rest));
    try std.testing.expectEqual(@as(usize, 1), rest.len);
    try std.testing.expectError(error.InsufficientData, takeBlock(&rest));
    var lying: []const u8 = &.{ 0xff, 0xff, 0xff, 0xff, 'a' };
    try std.testing.expectError(error.InsufficientData, takeBlock(&lying));
}

test "deltaSpecFor matches the sample layout" {
    const image: Layout = .{ .kind = .netpbm, .number_type = .u8, .source_bytes = 1, .endian = .big, .data_start = 0, .data_len = 0, .channels = 3, .row_len = 1920 };
    try std.testing.expectEqual(@as(u32, 1920), deltaSpecFor(image).try_grid.row_len);
    try std.testing.expectEqual(@as(u32, 3), deltaSpecFor(image).try_grid.stride);
    var audio = image;
    audio.kind = .wav;
    audio.channels = 2;
    try std.testing.expectEqual(@as(u32, 2), deltaSpecFor(audio).try_grid.row_len);
    audio.channels = 1;
    try std.testing.expect(deltaSpecFor(audio) == .auto);
}
