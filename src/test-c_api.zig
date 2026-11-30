//! Tests of the public declarations of `c_api.zig`: the exported functions,
//! called as C would call them.

const std = @import("std");
const c_api = @import("c_api.zig");
const constants = @import("constants.zig");
const standalone = @import("standalone.zig");
const NumberType = @import("number.zig").NumberType;
const build_options = @import("build_options");
const Status = c_api.Status;
const expectEqual = std.testing.expectEqual;

extern fn pcodec_abi_version() u32;
extern fn pcodec_chunk_config_init(config: ?*c_api.Config) void;
extern fn pcodec_status_message(status: c_int) [*:0]const u8;
extern fn pcodec_standalone_max_compressed_size(n: usize, number_type: u8, config: ?*const c_api.Config, size_out: ?*usize) Status;
extern fn pcodec_standalone_compress(nums: ?*const anyopaque, n: usize, number_type: u8, config: ?*const c_api.Config, dst: ?*anyopaque, dst_cap: usize, written_out: ?*usize) Status;
extern fn pcodec_standalone_decompress(src: ?*const anyopaque, src_len: usize, number_type: u8, dst: ?*anyopaque, dst_cap: usize, n_out: ?*usize) Status;
extern fn pcodec_standalone_peek(src: ?*const anyopaque, src_len: usize, number_type_out: ?*u8, n_hint_out: ?*u64) Status;
extern fn pcodec_last_error(info: ?*c_api.ErrorInfo) Status;
extern fn pcodec_standalone_decompress_threads(src: ?*const anyopaque, src_len: usize, number_type: u8, threads: u32, dst: ?*anyopaque, dst_cap: usize, n_out: ?*usize) Status;
extern fn pcodec_compressor_new(number_type: u8, config: ?*const c_api.Config, n_hint: u64, writer: ?*const c_api.Writer, out: ?*?*c_api.Compressor) Status;
extern fn pcodec_compressor_write(compressor: ?*c_api.Compressor, nums: ?*const anyopaque, n: usize) Status;
extern fn pcodec_compressor_finish(compressor: ?*c_api.Compressor) Status;
extern fn pcodec_compressor_free(compressor: ?*c_api.Compressor) void;
extern fn pcodec_decompressor_new(reader: ?*const c_api.Reader, out: ?*?*c_api.Decompressor) Status;
extern fn pcodec_decompressor_info(decompressor: ?*c_api.Decompressor, number_type_out: ?*u8, n_hint_out: ?*u64) Status;
extern fn pcodec_decompressor_read(decompressor: ?*c_api.Decompressor, number_type: u8, dst: ?*anyopaque, dst_cap: usize, n_out: ?*usize) Status;
extern fn pcodec_decompressor_free(decompressor: ?*c_api.Decompressor) void;
extern fn pcodec_wrapped_header_size() usize;
extern fn pcodec_wrapped_write_header(dst: ?*anyopaque, dst_cap: usize, written_out: ?*usize) Status;
extern fn pcodec_wrapped_max_chunk_size(n: usize, number_type: u8, size_out: ?*usize) Status;
extern fn pcodec_wrapped_chunk_new(nums: ?*const anyopaque, n: usize, number_type: u8, config: ?*const c_api.Config, out: ?*?*c_api.WrappedChunk) Status;
extern fn pcodec_wrapped_chunk_page_count(chunk: ?*const c_api.WrappedChunk, count_out: ?*usize) Status;
extern fn pcodec_wrapped_chunk_page_n(chunk: ?*const c_api.WrappedChunk, page: usize, n_out: ?*usize) Status;
extern fn pcodec_wrapped_chunk_write_meta(chunk: ?*const c_api.WrappedChunk, dst: ?*anyopaque, dst_cap: usize, written_out: ?*usize) Status;
extern fn pcodec_wrapped_chunk_write_page(chunk: ?*const c_api.WrappedChunk, page: usize, dst: ?*anyopaque, dst_cap: usize, written_out: ?*usize) Status;
extern fn pcodec_wrapped_chunk_free(chunk: ?*c_api.WrappedChunk) void;
extern fn pcodec_wrapped_reader_new(header: ?*const anyopaque, header_len: usize, consumed_out: ?*usize, out: ?*?*c_api.WrappedReader) Status;
extern fn pcodec_wrapped_reader_free(reader: ?*c_api.WrappedReader) void;
extern fn pcodec_wrapped_chunk_reader_new(reader: ?*const c_api.WrappedReader, number_type: u8, meta: ?*const anyopaque, meta_len: usize, consumed_out: ?*usize, out: ?*?*c_api.WrappedChunkReader) Status;
extern fn pcodec_wrapped_chunk_reader_decode_page(chunk: ?*const c_api.WrappedChunkReader, page: ?*const anyopaque, page_len: usize, n: usize, dst: ?*anyopaque, dst_cap: usize, consumed_out: ?*usize) Status;
extern fn pcodec_wrapped_chunk_reader_free(chunk: ?*c_api.WrappedChunkReader) void;

const f64_type = NumberType.f64.toByte();

fn sampleNumbers(comptime n: usize) [n]f64 {
    var nums: [n]f64 = undefined;
    for (&nums, 0..) |*num, i| num.* = @as(f64, @floatFromInt(i % 53)) * 0.5;
    return nums;
}

/// Compresses `nums` with `config` into `buffer` and returns the file.
fn compressed(nums: []const f64, config: ?*const c_api.Config, buffer: []u8) ![]u8 {
    var written: usize = 0;
    try expectEqual(Status.ok, pcodec_standalone_compress(nums.ptr, nums.len, f64_type, config, buffer.ptr, buffer.len, &written));
    return buffer[0..written];
}

test "the version and the defaults are what the header says" {
    try expectEqual(@as(u32, 1), pcodec_abi_version());
    var config: c_api.Config = undefined;
    @memset(std.mem.asBytes(&config), 0xAA);
    pcodec_chunk_config_init(&config);
    try expectEqual(c_api.Config{}, config);
    try expectEqual(@as(u32, 24), config.struct_size);
    try expectEqual(@as(u32, constants.default_compression_level), config.compression_level);
    pcodec_chunk_config_init(null);
}

test "status messages cover every status and survive unknown ones" {
    for (std.enums.values(Status)) |status| {
        try std.testing.expect(std.mem.len(pcodec_status_message(@backingInt(status))) > 0);
    }
    try std.testing.expectEqualStrings("success", std.mem.span(pcodec_status_message(0)));
    try std.testing.expectEqualStrings("unknown status", std.mem.span(pcodec_status_message(-1)));
    try std.testing.expectEqualStrings("unknown status", std.mem.span(pcodec_status_message(1000)));
}

test "compress and decompress round-trip every number type" {
    inline for (comptime std.enums.values(NumberType)) |tag| {
        const T = tag.Type();
        var nums: [3000]T = undefined;
        for (&nums, 0..) |*num, i| {
            num.* = if (@typeInfo(T) == .float) @floatFromInt(i % 100) else @intCast(i % 100);
        }
        var config: c_api.Config = .{ .enable_8_bit = 1, .max_page_n = 1000 };
        var cap: usize = 0;
        try expectEqual(Status.ok, pcodec_standalone_max_compressed_size(nums.len, tag.toByte(), &config, &cap));
        const file = try std.testing.allocator.alloc(u8, cap);
        defer std.testing.allocator.free(file);
        var written: usize = 0;
        try expectEqual(Status.ok, pcodec_standalone_compress(&nums, nums.len, tag.toByte(), &config, file.ptr, file.len, &written));
        try std.testing.expect(written > 0 and written <= cap);

        var number_type: u8 = 0;
        var n_hint: u64 = 0;
        try expectEqual(Status.ok, pcodec_standalone_peek(file.ptr, written, &number_type, &n_hint));
        try expectEqual(tag.toByte(), number_type);
        try expectEqual(@as(u64, nums.len), n_hint);

        var back: [3000]T = undefined;
        var n: usize = 0;
        try expectEqual(Status.ok, pcodec_standalone_decompress(file.ptr, written, tag.toByte(), &back, back.len, &n));
        try expectEqual(nums.len, n);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&nums), std.mem.sliceAsBytes(&back));
    }
}

test "8-bit numbers are refused unless the configuration enables them" {
    const bytes: [100]u8 = @splat(7);
    var file: [4096]u8 = undefined;
    var written: usize = 99;
    const u8_type = NumberType.u8.toByte();
    try expectEqual(Status.invalid_argument, pcodec_standalone_compress(&bytes, bytes.len, u8_type, null, &file, file.len, &written));
    try expectEqual(@as(usize, 0), written);
    var cap: usize = 99;
    try expectEqual(Status.invalid_argument, pcodec_standalone_max_compressed_size(bytes.len, u8_type, null, &cap));
    try expectEqual(@as(usize, 0), cap);
    const config: c_api.Config = .{ .enable_8_bit = 1 };
    try expectEqual(Status.ok, pcodec_standalone_compress(&bytes, bytes.len, u8_type, &config, &file, file.len, &written));
}

test "null, misaligned and overlapping buffers are invalid arguments" {
    const nums = sampleNumbers(64);
    var file: [4096]u8 = undefined;
    var written: usize = 0;
    var n: usize = 0;
    var back: [64]f64 = undefined;
    try expectEqual(Status.invalid_argument, pcodec_standalone_compress(null, nums.len, f64_type, null, &file, file.len, &written));
    try expectEqual(Status.invalid_argument, pcodec_standalone_compress(&nums, nums.len, f64_type, null, null, file.len, &written));
    try expectEqual(Status.invalid_argument, pcodec_standalone_compress(&nums, nums.len, f64_type, null, &file, file.len, null));
    try expectEqual(Status.invalid_argument, pcodec_standalone_compress(&nums, nums.len, 0, null, &file, file.len, &written));
    try expectEqual(Status.invalid_argument, pcodec_standalone_compress(&nums, nums.len, 12, null, &file, file.len, &written));
    // Off by one byte: misaligned for a float of any size, where four
    // bytes would align an f64 on i386.
    const odd: *const anyopaque = @ptrFromInt(@intFromPtr(&nums) + 1);
    try expectEqual(Status.invalid_argument, pcodec_standalone_compress(odd, 8, f64_type, null, &file, file.len, &written));
    // Source and destination share memory.
    try expectEqual(Status.invalid_argument, pcodec_standalone_compress(&back, back.len, f64_type, null, &back, @sizeOf(@TypeOf(back)), &written));
    try expectEqual(Status.invalid_argument, pcodec_standalone_compress(&nums, std.math.maxInt(usize) / 4, f64_type, null, &file, file.len, &written));

    const good = try compressed(&nums, null, &file);
    try expectEqual(Status.invalid_argument, pcodec_standalone_decompress(null, good.len, f64_type, &back, back.len, &n));
    try expectEqual(Status.invalid_argument, pcodec_standalone_decompress(good.ptr, good.len, f64_type, null, back.len, &n));
    try expectEqual(Status.invalid_argument, pcodec_standalone_decompress(good.ptr, good.len, f64_type, &back, back.len, null));
    try expectEqual(Status.invalid_argument, pcodec_standalone_decompress(good.ptr, good.len, 200, &back, back.len, &n));
    try expectEqual(Status.invalid_argument, pcodec_standalone_decompress(good.ptr, good.len, f64_type, good.ptr, good.len / 8, &n));
    try expectEqual(Status.invalid_argument, pcodec_standalone_peek(null, 5, null, null));
}

test "an empty input gives an empty file, with null pointers allowed" {
    var file: [64]u8 = undefined;
    var written: usize = 0;
    try expectEqual(Status.ok, pcodec_standalone_compress(null, 0, f64_type, null, &file, file.len, &written));
    try std.testing.expect(written > 0);
    var n: usize = 99;
    try expectEqual(Status.ok, pcodec_standalone_decompress(&file, written, f64_type, null, 0, &n));
    try expectEqual(@as(usize, 0), n);
    var number_type: u8 = 99;
    try expectEqual(Status.ok, pcodec_standalone_peek(&file, written, &number_type, null));
    try expectEqual(f64_type, number_type);
}

test "a small destination is told apart from every other failure" {
    const nums = sampleNumbers(1000);
    var file: [16384]u8 = undefined;
    const good = try compressed(&nums, null, &file);

    // Compression into too little space.
    var small: [16384]u8 = undefined;
    var written: usize = 99;
    for ([_]usize{ 0, 1, good.len / 2, good.len - 1 }) |cap| {
        try expectEqual(Status.dst_too_small, pcodec_standalone_compress(&nums, nums.len, f64_type, null, &small, cap, &written));
        try expectEqual(@as(usize, 0), written);
    }
    try expectEqual(Status.ok, pcodec_standalone_compress(&nums, nums.len, f64_type, null, &small, good.len, &written));

    // Decompression into too few numbers: what fits is written.
    var back: [1000]f64 = undefined;
    var n: usize = 0;
    for ([_]usize{ 0, 1, 255, 256, 257, 999 }) |cap| {
        @memset(&back, -1.0);
        try expectEqual(Status.dst_too_small, pcodec_standalone_decompress(good.ptr, good.len, f64_type, &back, cap, &n));
        try expectEqual(cap, n);
        try std.testing.expectEqualSlices(f64, nums[0..cap], back[0..cap]);
        for (back[cap..]) |untouched| try expectEqual(@as(f64, -1.0), untouched);
    }
    try expectEqual(Status.ok, pcodec_standalone_decompress(good.ptr, good.len, f64_type, &back, 1000, &n));

    try expectEqual(Status.type_mismatch, pcodec_standalone_decompress(good.ptr, good.len, NumberType.i64.toByte(), &back, 1000, &n));
    try expectEqual(@as(usize, 0), n);
    try expectEqual(Status.insufficient_data, pcodec_standalone_decompress(good.ptr, good.len / 2, f64_type, &back, 1000, &n));
    try expectEqual(Status.insufficient_data, pcodec_standalone_peek(good.ptr, 2, null, null));
    const garbage = "this is not a pco file at all, not even close";
    try expectEqual(Status.corrupt, pcodec_standalone_decompress(garbage.ptr, garbage.len, f64_type, &back, 1000, &n));
    try expectEqual(Status.corrupt, pcodec_standalone_peek(garbage.ptr, garbage.len, null, null));
}

test "damaged files never decode silently when chunks carry checksums" {
    const nums = sampleNumbers(2000);
    var file: [16384]u8 = undefined;
    const config: c_api.Config = .{ .chunk_checksums = 1 };
    const good = try compressed(&nums, &config, &file);
    var back: [2000]f64 = undefined;
    var n: usize = 0;
    for (0..good.len) |i| {
        good[i] ^= 0x10;
        defer good[i] ^= 0x10;
        const status = pcodec_standalone_decompress(good.ptr, good.len, f64_type, &back, back.len, &n);
        // The header precedes the checksummed chunks; a flip there may
        // still describe the same numbers.
        if (status == .ok) try std.testing.expectEqualSlices(f64, &nums, back[0..n]);
    }
}

test "the size bound holds for every paging and reports overflow" {
    const gpa = std.testing.allocator;
    const nums = sampleNumbers(5000);
    var previous: usize = 0;
    for ([_]u64{ 0, 5000, 1000, 100, 7, 1 }) |max_page_n| {
        const config: c_api.Config = .{ .max_page_n = max_page_n, .compression_level = 0 };
        var bound: usize = 0;
        try expectEqual(Status.ok, pcodec_standalone_max_compressed_size(nums.len, f64_type, &config, &bound));
        // More chunks, more bytes.
        try std.testing.expect(bound >= previous);
        previous = bound;
        // A buffer of exactly the bound always suffices.
        const file = try gpa.alloc(u8, bound);
        defer gpa.free(file);
        _ = try compressed(&nums, &config, file);
    }
    var file: [4096]u8 = undefined;
    var cap: usize = 99;
    try expectEqual(Status.invalid_argument, pcodec_standalone_max_compressed_size(std.math.maxInt(usize), f64_type, null, &cap));
    try expectEqual(@as(usize, 0), cap);
    try expectEqual(Status.invalid_argument, pcodec_standalone_max_compressed_size(10, f64_type, null, null));
    try expectEqual(Status.invalid_argument, pcodec_standalone_max_compressed_size(10, 0, null, &cap));
    const bad: c_api.Config = .{ .compression_level = 13 };
    try expectEqual(Status.invalid_argument, pcodec_standalone_max_compressed_size(10, f64_type, &bad, &cap));
    var written: usize = 0;
    try expectEqual(Status.invalid_argument, pcodec_standalone_compress(&nums, nums.len, f64_type, &bad, &file, file.len, &written));
}

test "peek reads the type of the first chunk when the header does not say" {
    // As the reference implementation writes files: no uniform type.
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const file: standalone.FileCompressor = .init(.{});
    try file.writeHeader(&out.writer);
    const nums = [_]i32{ 1, 2, 3, 4 };
    var chunk = try file.chunkCompressor(i32, gpa, &nums, &.{}, null);
    defer chunk.deinit();
    try chunk.write(gpa, &out.writer);
    try file.writeFooter(&out.writer);

    var number_type: u8 = 0;
    var n_hint: u64 = 99;
    const bytes = out.written();
    try expectEqual(Status.ok, pcodec_standalone_peek(bytes.ptr, bytes.len, &number_type, &n_hint));
    try expectEqual(NumberType.i32.toByte(), number_type);
    try expectEqual(@as(u64, 0), n_hint);
}

/// Numbers that change from piece to piece, so that chunks differ.
fn varied(nums: []i64) void {
    var prng: std.Random.DefaultPrng = .init(0xc5);
    for (nums, 0..) |*num, i| {
        const index: i64 = @intCast(i);
        num.* = switch (i / 6000 % 3) {
            0 => index * 7 + prng.random().intRangeAtMost(i64, -3, 3),
            1 => @as(i64, prng.random().intRangeAtMost(i32, 0, 5000)) * 100,
            else => prng.random().int(i32),
        };
    }
}

const i64_type = NumberType.i64.toByte();

/// A `pcodec_writer` that collects the bytes, or fails once it would hold
/// more than `limit`.
const Sink = struct {
    bytes: std.ArrayList(u8) = .empty,
    limit: usize = std.math.maxInt(usize),
    calls: usize = 0,

    fn write(context: ?*anyopaque, bytes: ?*const anyopaque, len: usize) callconv(.c) c_int {
        const self: *Sink = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (self.bytes.items.len + len > self.limit) return 1;
        self.bytes.appendSlice(std.testing.allocator, @as([*]const u8, @ptrCast(bytes.?))[0..len]) catch return 1;
        return 0;
    }

    fn writer(self: *Sink) c_api.Writer {
        return .{ .context = self, .write = write };
    }

    fn deinit(self: *Sink) void {
        self.bytes.deinit(std.testing.allocator);
    }
};

/// A `pcodec_reader` over `bytes` that hands out at most `step` bytes a
/// call and fails at `fail_at`, if set.
const Feed = struct {
    bytes: []const u8,
    pos: usize = 0,
    step: usize = std.math.maxInt(usize),
    fail_at: ?usize = null,

    fn read(context: ?*anyopaque, buffer: ?*anyopaque, cap: usize) callconv(.c) isize {
        const self: *Feed = @ptrCast(@alignCast(context.?));
        if (self.fail_at) |at| if (self.pos >= at) return -1;
        const n = @min(cap, self.step, self.bytes.len - self.pos);
        @memcpy(@as([*]u8, @ptrCast(buffer.?))[0..n], self.bytes[self.pos..][0..n]);
        self.pos += n;
        return @intCast(n);
    }

    fn reader(self: *Feed) c_api.Reader {
        return .{ .context = self, .read = read };
    }
};

/// Compresses `nums` through a compressor handle, `piece` numbers a call.
fn streamCompress(nums: []const i64, config: *const c_api.Config, n_hint: u64, piece: usize, sink: *Sink) !void {
    var compressor: ?*c_api.Compressor = null;
    try expectEqual(Status.ok, pcodec_compressor_new(i64_type, config, n_hint, &sink.writer(), &compressor));
    defer pcodec_compressor_free(compressor);
    var start: usize = 0;
    while (start < nums.len) : (start += piece) {
        const n = @min(piece, nums.len - start);
        try expectEqual(Status.ok, pcodec_compressor_write(compressor, nums[start..].ptr, n));
    }
    try expectEqual(Status.ok, pcodec_compressor_finish(compressor));
}

test "a stream written in one piece is the file of the one call, to the byte" {
    const gpa = std.testing.allocator;
    const nums = try gpa.alloc(i64, 20_000);
    defer gpa.free(nums);
    varied(nums);
    const config: c_api.Config = .{ .max_page_n = 3000 };
    var cap: usize = 0;
    try expectEqual(Status.ok, pcodec_standalone_max_compressed_size(nums.len, i64_type, &config, &cap));
    const file = try gpa.alloc(u8, cap);
    defer gpa.free(file);
    var written: usize = 0;
    try expectEqual(Status.ok, pcodec_standalone_compress(nums.ptr, nums.len, i64_type, &config, file.ptr, file.len, &written));

    var sink: Sink = .{};
    defer sink.deinit();
    try streamCompress(nums, &config, nums.len, nums.len, &sink);
    try std.testing.expectEqualSlices(u8, file[0..written], sink.bytes.items);
}

test "a stream written in pieces reads back through any read size" {
    const gpa = std.testing.allocator;
    const nums = try gpa.alloc(i64, 30_000);
    defer gpa.free(nums);
    varied(nums);
    const config: c_api.Config = .{ .max_page_n = 4000, .chunk_checksums = 1 };
    var sink: Sink = .{};
    defer sink.deinit();
    try streamCompress(nums, &config, 0, 7001, &sink);

    // The one-call decompressor reads it.
    const back = try gpa.alloc(i64, nums.len);
    defer gpa.free(back);
    var n: usize = 0;
    try expectEqual(Status.ok, pcodec_standalone_decompress(sink.bytes.items.ptr, sink.bytes.items.len, i64_type, back.ptr, back.len, &n));
    try std.testing.expectEqualSlices(i64, nums, back[0..n]);

    for ([_]usize{ 1, 7, 255, 256, 257, 1000, 4096, nums.len + 5 }) |read_n| {
        for ([_]usize{ 1, 13, std.math.maxInt(usize) }) |step| {
            var feed: Feed = .{ .bytes = sink.bytes.items, .step = step };
            var decompressor: ?*c_api.Decompressor = null;
            try expectEqual(Status.ok, pcodec_decompressor_new(&feed.reader(), &decompressor));
            defer pcodec_decompressor_free(decompressor);
            var number_type: u8 = 0;
            var n_hint: u64 = 99;
            try expectEqual(Status.ok, pcodec_decompressor_info(decompressor, &number_type, &n_hint));
            try expectEqual(i64_type, number_type);
            try expectEqual(@as(u64, 0), n_hint);
            @memset(back, 0);
            var done: usize = 0;
            while (true) {
                const want = @min(read_n, back.len - done);
                try expectEqual(Status.ok, pcodec_decompressor_read(decompressor, i64_type, back[done..].ptr, want, &n));
                done += n;
                if (n < want or want == 0) break;
            }
            try expectEqual(nums.len, done);
            try std.testing.expectEqualSlices(i64, nums, back);
            // At the end: nothing more, and no type.
            try expectEqual(Status.ok, pcodec_decompressor_read(decompressor, i64_type, back.ptr, back.len, &n));
            try expectEqual(@as(usize, 0), n);
            try expectEqual(Status.ok, pcodec_decompressor_info(decompressor, &number_type, null));
            try expectEqual(@as(u8, 0), number_type);
        }
    }
}

test "streaming reports the program's failures and misuse with their own status" {
    const gpa = std.testing.allocator;
    const nums = try gpa.alloc(i64, 10_000);
    defer gpa.free(nums);
    varied(nums);
    const config: c_api.Config = .{ .max_page_n = 2000 };

    // The writer fails: the file is broken off for good.
    var failing: Sink = .{ .limit = 3000 };
    defer failing.deinit();
    var compressor: ?*c_api.Compressor = null;
    try expectEqual(Status.ok, pcodec_compressor_new(i64_type, &config, 0, &failing.writer(), &compressor));
    try expectEqual(Status.io_error, pcodec_compressor_write(compressor, nums.ptr, nums.len));
    try expectEqual(Status.io_error, pcodec_compressor_write(compressor, nums.ptr, 10));
    try expectEqual(Status.io_error, pcodec_compressor_finish(compressor));
    pcodec_compressor_free(compressor);

    // Calls after the end, and handles that are not there.
    var sink: Sink = .{};
    defer sink.deinit();
    try expectEqual(Status.ok, pcodec_compressor_new(i64_type, &config, 0, &sink.writer(), &compressor));
    try expectEqual(Status.ok, pcodec_compressor_write(compressor, null, 0));
    try expectEqual(Status.ok, pcodec_compressor_write(compressor, nums.ptr, nums.len));
    try expectEqual(Status.invalid_argument, pcodec_compressor_write(compressor, null, 5));
    try expectEqual(Status.ok, pcodec_compressor_finish(compressor));
    try expectEqual(Status.invalid_argument, pcodec_compressor_write(compressor, nums.ptr, 1));
    try expectEqual(Status.invalid_argument, pcodec_compressor_finish(compressor));
    pcodec_compressor_free(compressor);
    pcodec_compressor_free(null);
    try expectEqual(Status.invalid_argument, pcodec_compressor_write(null, nums.ptr, 1));
    try expectEqual(Status.invalid_argument, pcodec_compressor_new(i64_type, &config, 0, null, &compressor));
    try expectEqual(@as(?*c_api.Compressor, null), compressor);
    const no_function: c_api.Writer = .{ .context = null, .write = null };
    try expectEqual(Status.invalid_argument, pcodec_compressor_new(i64_type, &config, 0, &no_function, &compressor));
    try expectEqual(Status.invalid_argument, pcodec_compressor_new(NumberType.u8.toByte(), &config, 0, &sink.writer(), &compressor));

    const file = sink.bytes.items;
    var back: [10_000]i64 = undefined;
    var n: usize = 0;
    var decompressor: ?*c_api.Decompressor = null;

    // The wrong type is refused and nothing is taken: the right one reads.
    var feed: Feed = .{ .bytes = file };
    try expectEqual(Status.ok, pcodec_decompressor_new(&feed.reader(), &decompressor));
    try expectEqual(Status.type_mismatch, pcodec_decompressor_read(decompressor, NumberType.u64.toByte(), &back, back.len, &n));
    try expectEqual(Status.ok, pcodec_decompressor_read(decompressor, i64_type, &back, back.len, &n));
    try expectEqual(nums.len, n);
    pcodec_decompressor_free(decompressor);

    // The reader fails in the middle, or the input ends early.
    feed = .{ .bytes = file, .fail_at = file.len / 2, .step = 100 };
    try expectEqual(Status.ok, pcodec_decompressor_new(&feed.reader(), &decompressor));
    try expectEqual(Status.io_error, pcodec_decompressor_read(decompressor, i64_type, &back, back.len, &n));
    try expectEqual(Status.io_error, pcodec_decompressor_read(decompressor, i64_type, &back, back.len, &n));
    pcodec_decompressor_free(decompressor);
    feed = .{ .bytes = file[0 .. file.len / 2] };
    try expectEqual(Status.ok, pcodec_decompressor_new(&feed.reader(), &decompressor));
    try expectEqual(Status.insufficient_data, pcodec_decompressor_read(decompressor, i64_type, &back, back.len, &n));
    pcodec_decompressor_free(decompressor);
    feed = .{ .bytes = "not pco" };
    try expectEqual(Status.corrupt, pcodec_decompressor_new(&feed.reader(), &decompressor));
    try expectEqual(@as(?*c_api.Decompressor, null), decompressor);
    pcodec_decompressor_free(null);
    try expectEqual(Status.invalid_argument, pcodec_decompressor_read(null, i64_type, &back, back.len, &n));
}

test "threads give the same file, and the caller's signal mask is left as it was" {
    if (!build_options.test_threads) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const nums = try gpa.alloc(i64, 60_000);
    defer gpa.free(nums);
    varied(nums);
    var cap: usize = 0;
    const one: c_api.Config = .{ .max_page_n = 2500 };
    try expectEqual(Status.ok, pcodec_standalone_max_compressed_size(nums.len, i64_type, &one, &cap));
    const file = try gpa.alloc(u8, cap);
    defer gpa.free(file);
    const again = try gpa.alloc(u8, cap);
    defer gpa.free(again);
    var written: usize = 0;
    var written_again: usize = 0;
    try expectEqual(Status.ok, pcodec_standalone_compress(nums.ptr, nums.len, i64_type, &one, file.ptr, file.len, &written));

    const mask_before = currentMask();
    const two: c_api.Config = .{ .max_page_n = 2500, .threads = 2 };
    try expectEqual(Status.ok, pcodec_standalone_compress(nums.ptr, nums.len, i64_type, &two, again.ptr, again.len, &written_again));
    try std.testing.expectEqualSlices(u8, file[0..written], again[0..written_again]);
    const four: c_api.Config = .{ .max_page_n = 2500, .threads = 4 };
    try expectEqual(Status.ok, pcodec_standalone_compress(nums.ptr, nums.len, i64_type, &four, again.ptr, again.len, &written_again));
    try std.testing.expectEqualSlices(u8, file[0..written], again[0..written_again]);

    var sink: Sink = .{};
    defer sink.deinit();
    try streamCompress(nums, &four, nums.len, nums.len, &sink);
    try std.testing.expectEqualSlices(u8, file[0..written], sink.bytes.items);

    const back = try gpa.alloc(i64, nums.len);
    defer gpa.free(back);
    var n: usize = 0;
    try expectEqual(Status.ok, pcodec_standalone_decompress_threads(file.ptr, written, i64_type, 2, back.ptr, back.len, &n));
    try std.testing.expectEqualSlices(i64, nums, back[0..n]);
    try expectEqual(Status.ok, pcodec_standalone_decompress_threads(file.ptr, written, i64_type, 4, back.ptr, back.len, &n));
    try std.testing.expectEqualSlices(i64, nums, back[0..n]);
    try std.testing.expectEqual(mask_before, currentMask());

    try expectEqual(Status.dst_too_small, pcodec_standalone_decompress_threads(file.ptr, written, i64_type, 3, back.ptr, 1000, &n));
    try expectEqual(@as(usize, 1000), n);
    try expectEqual(Status.invalid_argument, pcodec_standalone_decompress_threads(file.ptr, written, i64_type, c_api.max_threads + 1, back.ptr, back.len, &n));
    const too_many: c_api.Config = .{ .threads = c_api.max_threads + 1 };
    try expectEqual(Status.invalid_argument, pcodec_standalone_compress(nums.ptr, nums.len, i64_type, &too_many, again.ptr, again.len, &written_again));

    const one_no_index: c_api.Config = .{ .max_page_n = 2500, .omit_index = 1, .chunk_checksums = 1 };
    const four_no_index: c_api.Config = .{ .max_page_n = 2500, .omit_index = 1, .chunk_checksums = 1, .threads = 4 };
    var written_no_idx_1: usize = 0;
    var written_no_idx_4: usize = 0;
    try expectEqual(Status.ok, pcodec_standalone_compress(nums.ptr, nums.len, i64_type, &one_no_index, file.ptr, file.len, &written_no_idx_1));
    try expectEqual(Status.ok, pcodec_standalone_compress(nums.ptr, nums.len, i64_type, &four_no_index, again.ptr, again.len, &written_no_idx_4));
    try std.testing.expectEqualSlices(u8, file[0..written_no_idx_1], again[0..written_no_idx_4]);
    try std.testing.expect(written_no_idx_1 < written);
}

fn currentMask() if (@import("builtin").os.tag == .windows) void else std.posix.sigset_t {
    if (@import("builtin").os.tag == .windows) return {};
    var mask: std.posix.sigset_t = std.mem.zeroes(std.posix.sigset_t);
    std.posix.sigprocmask(std.posix.SIG.BLOCK, null, &mask);
    return mask;
}

test "the wrapped format round-trips through the program's buffers, page by page" {
    const gpa = std.testing.allocator;
    const nums = try gpa.alloc(i64, 9000);
    defer gpa.free(nums);
    varied(nums);

    var header: [16]u8 = undefined;
    var header_len: usize = 0;
    try std.testing.expect(pcodec_wrapped_header_size() <= header.len);
    try expectEqual(Status.ok, pcodec_wrapped_write_header(&header, header.len, &header_len));
    try expectEqual(Status.dst_too_small, pcodec_wrapped_write_header(&header, 0, &header_len));
    try expectEqual(Status.ok, pcodec_wrapped_write_header(&header, header.len, &header_len));

    const config: c_api.Config = .{ .max_page_n = 2000 };
    var chunk: ?*c_api.WrappedChunk = null;
    try expectEqual(Status.ok, pcodec_wrapped_chunk_new(nums.ptr, nums.len, i64_type, &config, &chunk));
    defer pcodec_wrapped_chunk_free(chunk);
    var bound: usize = 0;
    try expectEqual(Status.ok, pcodec_wrapped_max_chunk_size(nums.len, i64_type, &bound));
    const buffer = try gpa.alloc(u8, bound);
    defer gpa.free(buffer);

    var meta_len: usize = 0;
    try expectEqual(Status.ok, pcodec_wrapped_chunk_write_meta(chunk, buffer.ptr, buffer.len, &meta_len));
    const meta = try gpa.dupe(u8, buffer[0..meta_len]);
    defer gpa.free(meta);
    var page_count: usize = 0;
    try expectEqual(Status.ok, pcodec_wrapped_chunk_page_count(chunk, &page_count));
    try expectEqual(@as(usize, 5), page_count);

    var reader: ?*c_api.WrappedReader = null;
    var consumed: usize = 0;
    try expectEqual(Status.ok, pcodec_wrapped_reader_new(&header, header_len, &consumed, &reader));
    try expectEqual(header_len, consumed);
    var chunk_reader: ?*c_api.WrappedChunkReader = null;
    try expectEqual(Status.ok, pcodec_wrapped_chunk_reader_new(reader, i64_type, meta.ptr, meta.len, &consumed, &chunk_reader));
    defer pcodec_wrapped_chunk_reader_free(chunk_reader);
    try expectEqual(meta.len, consumed);
    // The chunk reader does not need the file reader any more.
    pcodec_wrapped_reader_free(reader);

    const back = try gpa.alloc(i64, nums.len);
    defer gpa.free(back);
    var start: usize = 0;
    for (0..page_count) |page| {
        var page_n: usize = 0;
        try expectEqual(Status.ok, pcodec_wrapped_chunk_page_n(chunk, page, &page_n));
        var page_len: usize = 0;
        try expectEqual(Status.ok, pcodec_wrapped_chunk_write_page(chunk, page, buffer.ptr, buffer.len, &page_len));
        try expectEqual(Status.dst_too_small, pcodec_wrapped_chunk_write_page(chunk, page, buffer.ptr, page_len - 1, &consumed));
        try expectEqual(Status.dst_too_small, pcodec_wrapped_chunk_reader_decode_page(chunk_reader, buffer.ptr, page_len, page_n, back[start..].ptr, page_n - 1, &consumed));
        try expectEqual(Status.ok, pcodec_wrapped_chunk_reader_decode_page(chunk_reader, buffer.ptr, page_len, page_n, back[start..].ptr, page_n, &consumed));
        try expectEqual(page_len, consumed);
        start += page_n;
    }
    try expectEqual(nums.len, start);
    try std.testing.expectEqualSlices(i64, nums, back);

    // What the format does not offer, or what is not there.
    var page_n: usize = 0;
    try expectEqual(Status.invalid_argument, pcodec_wrapped_chunk_page_n(chunk, page_count, &page_n));
    try expectEqual(Status.invalid_argument, pcodec_wrapped_chunk_write_page(chunk, page_count, buffer.ptr, buffer.len, &page_n));
    var other: ?*c_api.WrappedChunk = null;
    const checksums: c_api.Config = .{ .chunk_checksums = 1 };
    try expectEqual(Status.invalid_argument, pcodec_wrapped_chunk_new(nums.ptr, nums.len, i64_type, &checksums, &other));
    try expectEqual(Status.invalid_argument, pcodec_wrapped_chunk_new(nums.ptr, 0, i64_type, null, &other));
    try expectEqual(@as(?*c_api.WrappedChunk, null), other);
    var no_reader: ?*c_api.WrappedChunkReader = null;
    try expectEqual(Status.invalid_argument, pcodec_wrapped_chunk_reader_new(null, i64_type, meta.ptr, meta.len, null, &no_reader));
    try expectEqual(@as(?*c_api.WrappedChunkReader, null), no_reader);
    pcodec_wrapped_chunk_free(null);
    pcodec_wrapped_reader_free(null);
    pcodec_wrapped_chunk_reader_free(null);
}

fn lastError() !c_api.ErrorInfo {
    var info: c_api.ErrorInfo = .{};
    try expectEqual(Status.ok, pcodec_last_error(&info));
    return info;
}

test "the last error of a thread names the reason, the chunk and the byte" {
    const nums = sampleNumbers(4000);
    var file: [65536]u8 = undefined;
    const config: c_api.Config = .{ .chunk_checksums = 1, .max_page_n = 1000 };
    const good = try compressed(&nums, &config, &file);
    var back: [4000]f64 = undefined;
    var n: usize = 0;

    // Damage in the third chunk, through the index of the file.
    const index = (try standalone.readIndex(good, .{})).?;
    const start = index.entry(2).offset;
    const end = index.entry(3).offset;
    const at: usize = @intCast((start + end) / 2);
    good[at] ^= 0x10;
    try expectEqual(Status.corrupt, pcodec_standalone_decompress(good.ptr, good.len, f64_type, &back, back.len, &n));
    good[at] ^= 0x10;
    const info = try lastError();
    try expectEqual(@as(c_int, @backingInt(Status.corrupt)), info.status);
    try expectEqual(@as(i64, 2), info.chunk);
    try std.testing.expect(info.byte_offset >= start and info.byte_offset <= end);
    try std.testing.expect(info.reason != 0);
    try std.testing.expectEqualStrings(@tagName(@as(@import("errors.zig").Reason, @fromBackingInt(@as(u16, @intCast(info.reason))))), std.mem.span(info.reason_name));

    // A call that succeeds leaves the record.
    try expectEqual(Status.ok, pcodec_standalone_decompress(good.ptr, good.len, f64_type, &back, back.len, &n));
    try expectEqual(@as(i64, 2), (try lastError()).chunk);

    // The input ends early.
    try expectEqual(Status.insufficient_data, pcodec_standalone_decompress(good.ptr, @intCast(start + 5), f64_type, &back, back.len, &n));
    const short = try lastError();
    try std.testing.expectEqualStrings("input_ends", std.mem.span(short.reason_name));
    try expectEqual(@as(i64, 2), short.chunk);

    // An argument the status explains: no reason, no place.
    try expectEqual(Status.invalid_argument, pcodec_standalone_decompress(null, 5, f64_type, &back, back.len, &n));
    const argument = try lastError();
    try expectEqual(@as(u32, 0), argument.reason);
    try expectEqual(@as(i64, -1), argument.byte_offset);
    try expectEqual(@as(i64, -1), argument.chunk);

    var wrong: c_api.ErrorInfo = .{ .struct_size = 8 };
    try expectEqual(Status.invalid_argument, pcodec_last_error(&wrong));
    try expectEqual(Status.invalid_argument, pcodec_last_error(null));
}

test "streaming and wrapped failures leave their record too" {
    const gpa = std.testing.allocator;
    const nums = try gpa.alloc(i64, 5000);
    defer gpa.free(nums);
    varied(nums);
    var sink: Sink = .{};
    defer sink.deinit();
    try streamCompress(nums, &.{ .max_page_n = 1000 }, 0, nums.len, &sink);
    var back: [5000]i64 = undefined;
    var n: usize = 0;
    var feed: Feed = .{ .bytes = sink.bytes.items, .fail_at = sink.bytes.items.len / 2, .step = 64 };
    var decompressor: ?*c_api.Decompressor = null;
    try expectEqual(Status.ok, pcodec_decompressor_new(&feed.reader(), &decompressor));
    defer pcodec_decompressor_free(decompressor);
    try expectEqual(Status.io_error, pcodec_decompressor_read(decompressor, i64_type, &back, back.len, &n));
    var info = try lastError();
    try std.testing.expectEqualStrings("read_failed", std.mem.span(info.reason_name));
    // The source reads ahead, so the failure shows where it pulled.
    try std.testing.expect(info.chunk >= 0 and info.byte_offset > 0);
    // Asked again, the broken stream gives the same record.
    try expectEqual(Status.io_error, pcodec_decompressor_read(decompressor, i64_type, &back, back.len, &n));
    try std.testing.expectEqual(info.chunk, (try lastError()).chunk);

    var reader: ?*c_api.WrappedReader = null;
    try expectEqual(Status.corrupt, pcodec_wrapped_reader_new("\xff\xff", 2, null, &reader));
    info = try lastError();
    try std.testing.expectEqualStrings("unsupported_format_version", std.mem.span(info.reason_name));
    try expectEqual(@as(i64, 0), info.byte_offset);
}

test "every thread has its own last error" {
    if (!build_options.test_threads) return error.SkipZigTest;
    var n: usize = 0;
    var back: [8]f64 = undefined;
    try expectEqual(Status.corrupt, pcodec_standalone_decompress("not pco at all", 14, f64_type, &back, back.len, &n));
    const mine = try lastError();
    const other = try std.Thread.spawn(.{}, struct {
        fn run() void {
            var m: usize = 0;
            var b: [8]f64 = undefined;
            _ = pcodec_standalone_decompress(null, 3, f64_type, &b, b.len, &m);
        }
    }.run, .{});
    other.join();
    const after = try lastError();
    try expectEqual(mine.status, after.status);
    try expectEqual(mine.reason, after.reason);
}
