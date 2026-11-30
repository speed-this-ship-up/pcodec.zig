//! A corrupt, truncated or hostile input must be rejected with an error (or
//! decode to garbage): it must never crash, and never make the decoder
//! allocate for data that is not there. Everything the decoder reads is
//! attacker-controlled.

const std = @import("std");
const pcodec = @import("root.zig");
const standalone = pcodec.standalone;
const ChunkConfig = pcodec.ChunkConfig;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;

/// Decompresses `bytes` expecting any outcome but a crash; a success must
/// stay within `limit` numbers.
fn decompressAnyOutcome(comptime T: type, bytes: []const u8, limit: usize) !void {
    const result = standalone.decompress(T, gpa, bytes, .limited(limit), .{}) catch |err| switch (err) {
        error.Corruption, error.InsufficientData, error.OutputLimitExceeded => return,
        else => |unexpected| return unexpected,
    };
    defer gpa.free(result);
    try std.testing.expect(result.len <= limit);
}

fn compressFor(comptime T: type, nums: []const T, config: ChunkConfig, checksums: bool) ![]u8 {
    // The chunks alone: these tests damage and cut the chunks.
    return standalone.compress(T, gpa, nums, &config, .{ .chunk_checksums = checksums, .index = false });
}

const robustness_configs = [_]ChunkConfig{
    .{ .mode_spec = .classic },
    .{ .delta_spec = .{ .try_consecutive = 1 } },
    .{ .delta_spec = .try_lookback },
    .{ .mode_spec = .{ .try_int_mult = 7 } },
    .{ .mode_spec = .try_dict },
    .{ .delta_spec = .{ .try_grid = .{ .row_len = 20 } } },
};

fn testInts() [400]i64 {
    var nums: [400]i64 = undefined;
    for (&nums, 0..) |*num, i| num.* = @intCast((i * 3) % 97);
    return nums;
}

test "every truncation of a file is reported as insufficient data" {
    const nums = testInts();
    for (robustness_configs) |config| {
        for ([_]bool{ false, true }) |checksums| {
            const valid = try compressFor(i64, &nums, config, checksums);
            defer gpa.free(valid);
            for (0..valid.len) |len| {
                try expectError(error.InsufficientData, standalone.decompress(i64, gpa, valid[0..len], .unlimited, .{}));
            }
        }
    }
}

test "every truncation of wide and sparse data is reported as insufficient data" {
    // One bin of 64 offset bits.
    var wide: [1000]u64 = undefined;
    for (&wide, 0..) |*num, i| num.* = (std.math.maxInt(u64) / 1000) * @as(u64, i);
    const wide_bytes = try compressFor(u64, &wide, .{ .mode_spec = .classic, .delta_spec = .no_op }, false);
    defer gpa.free(wide_bytes);
    for (0..wide_bytes.len) |len| {
        try expectError(error.InsufficientData, standalone.decompress(u64, gpa, wide_bytes[0..len], .unlimited, .{}));
    }
    // Two bins without offsets: the body is pure tANS.
    var sparse: [5000]u32 = @splat(1);
    sparse[0] = 0;
    const sparse_bytes = try compressFor(u32, &sparse, .{ .mode_spec = .classic, .delta_spec = .no_op }, false);
    defer gpa.free(sparse_bytes);
    for (0..sparse_bytes.len) |len| {
        try expectError(error.InsufficientData, standalone.decompress(u32, gpa, sparse_bytes[0..len], .unlimited, .{}));
    }
}

/// Every single-bit flip of a byte plus the two saturated values: cheaper
/// than all 256 values and it hits the same narrow header fields.
fn corruptValues(original: u8) [10]?u8 {
    var values: [10]?u8 = undefined;
    for (0..8) |bit| values[bit] = original ^ (@as(u8, 1) << @intCast(bit));
    values[8] = if (original != 0x00) 0x00 else null;
    values[9] = if (original != 0xff) 0xff else null;
    return values;
}

fn expectCorruptionNeverCrashes(comptime T: type, valid: []const u8, limit: usize) !void {
    const corrupt = try gpa.dupe(u8, valid);
    defer gpa.free(corrupt);
    for (valid, 0..) |original, idx| {
        for (corruptValues(original)) |maybe_value| {
            corrupt[idx] = maybe_value orelse continue;
            try decompressAnyOutcome(T, corrupt, limit);
        }
        corrupt[idx] = original;
    }
}

test "single-byte corruption of integer files never crashes" {
    const nums = testInts();
    for (robustness_configs) |config| {
        const valid = try compressFor(i64, &nums, config, false);
        defer gpa.free(valid);
        try expectCorruptionNeverCrashes(i64, valid, 1 << 16);
    }
}

test "single-byte corruption of float files never crashes" {
    var nums: [400]f64 = undefined;
    for (&nums, 0..) |*num, i| num.* = @as(f64, @floatFromInt(i)) * 0.25;
    const configs = [_]ChunkConfig{
        .{ .mode_spec = .classic },
        .{ .mode_spec = .{ .try_float_quant = 20 } },
        .{ .mode_spec = .{ .try_float_mult = 0.25 } },
    };
    for (configs) |config| {
        const valid = try compressFor(f64, &nums, config, false);
        defer gpa.free(valid);
        try expectCorruptionNeverCrashes(f64, valid, 1 << 16);
    }
    var singles: [400]f32 = undefined;
    for (&singles, 0..) |*num, i| num.* = @floatFromInt(i * i % 1000);
    const conv = try compressFor(f32, &singles, .{ .delta_spec = .{ .try_conv1 = 6 } }, false);
    defer gpa.free(conv);
    try expectCorruptionNeverCrashes(f32, conv, 1 << 16);
}

/// Every value of each of the first `metadata_len` bytes, where the narrow
/// fields of the chunk metadata are: a field of several bits reaches its
/// largest legal value only by more than one flipped bit.
fn expectMetadataNeverCrashes(comptime T: type, valid: []const u8, metadata_len: usize, limit: usize) !void {
    const corrupt = try gpa.dupe(u8, valid);
    defer gpa.free(corrupt);
    for (valid[0..@min(metadata_len, valid.len)], 0..) |original, idx| {
        for (0..256) |value| {
            corrupt[idx] = @intCast(value);
            try decompressAnyOutcome(T, corrupt, limit);
        }
        corrupt[idx] = original;
    }
}

test "no value of a metadata byte crashes the decoder, for narrow and wide types" {
    const configs = [_]ChunkConfig{
        .{ .delta_spec = .{ .try_conv1 = 1 }, .enable_8_bit = true },
        .{ .delta_spec = .{ .try_conv1 = 6 }, .enable_8_bit = true },
        .{ .delta_spec = .try_lookback, .enable_8_bit = true },
        .{ .mode_spec = .{ .try_int_mult = 3 }, .delta_spec = .{ .try_consecutive = 2 }, .enable_8_bit = true },
    };
    // The accumulators of conv1 are 16, 32 and 64 bits wide by the type.
    inline for (.{ u8, i16, u32, i64 }) |T| {
        var nums: [300]T = undefined;
        for (&nums, 0..) |*num, i| num.* = @intCast((i * 7 + i / 5) % 100);
        for (configs) |config| {
            if (T == i64 and config.delta_spec == .try_conv1) continue;
            const valid = try compressFor(T, &nums, config, false);
            defer gpa.free(valid);
            try expectMetadataNeverCrashes(T, valid, 48, 1 << 12);
        }
    }
    var halves: [300]f16 = undefined;
    for (&halves, 0..) |*num, i| num.* = @floatFromInt((i * 3) % 50);
    for ([_]ChunkConfig{ .{ .mode_spec = .{ .try_float_quant = 4 } }, .{ .mode_spec = .{ .try_float_mult = 0.5 } }, .{ .delta_spec = .{ .try_conv1 = 6 } } }) |config| {
        const valid = try compressFor(f16, &halves, config, false);
        defer gpa.free(valid);
        try expectMetadataNeverCrashes(f16, valid, 48, 1 << 12);
    }
}

test "chunk checksums turn every single-byte corruption of a chunk into an error" {
    const nums = testInts();
    const valid = try compressFor(i64, &nums, .{}, true);
    defer gpa.free(valid);
    const corrupt = try gpa.dupe(u8, valid);
    defer gpa.free(corrupt);
    // Past the file header, every byte but the terminator is checksummed.
    var header: std.Io.Writer.Allocating = .init(gpa);
    defer header.deinit();
    const file: standalone.FileCompressor = .init(.{ .n_hint = nums.len, .uniform_type = .i64, .chunk_checksums = true });
    try file.writeHeader(&header.writer);
    const header_len = header.written().len;
    try std.testing.expectEqualSlices(u8, header.written(), valid[0..header_len]);
    for (header_len..valid.len - 1) |idx| {
        corrupt[idx] ^= 0x10;
        if (standalone.decompress(i64, gpa, corrupt, .limited(1 << 16), .{})) |result| {
            gpa.free(result);
            std.debug.print("corruption at byte {d} of {d} went unnoticed\n", .{ idx, valid.len });
            return error.TestExpectedError;
        } else |err| try std.testing.expect(err == error.Corruption or err == error.InsufficientData or err == error.OutputLimitExceeded);
        corrupt[idx] = valid[idx];
    }
}

test "random garbage after a valid header never crashes" {
    var prng: std.Random.DefaultPrng = .init(0x6a5ba6e);
    const random = prng.random();
    const header = [_]u8{ 'p', 'c', 'o', '!', 3, 0, 0, 4, 1 };
    var bytes: [600]u8 = undefined;
    @memcpy(bytes[0..header.len], &header);
    for (0..3000) |_| {
        random.bytes(bytes[header.len..]);
        // Bias the first bytes toward plausible chunk starts.
        bytes[header.len] = random.intRangeAtMost(u8, 0, 12);
        const len = random.intRangeAtMost(usize, header.len, bytes.len);
        inline for (.{ u8, f16, u32, f32, i64, f64 }) |T| {
            try decompressAnyOutcome(T, bytes[0..len], 1 << 12);
        }
    }
}

test "the size hint of a header is not trusted for allocation" {
    // A tiny file that announces 2^63 numbers and holds one.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const file: standalone.FileCompressor = .init(.{ .n_hint = 1 << 63 });
    try file.writeHeader(&out.writer);
    var chunk = try file.chunkCompressor(i64, gpa, &.{7}, &.{}, null);
    defer chunk.deinit();
    try chunk.write(gpa, &out.writer);
    try file.writeFooter(&out.writer);

    var counting: std.testing.FailingAllocator = .init(gpa, .{});
    const nums = try standalone.decompress(i64, counting.allocator(), out.written(), .unlimited, .{});
    defer counting.allocator().free(nums);
    try std.testing.expectEqualSlices(i64, &.{7}, nums);
    try std.testing.expect(counting.allocated_bytes < 1 << 20);
}

test "a header declaring a huge dictionary without data allocates almost nothing" {
    // Standalone header, a u64 chunk of 2^24 numbers, dict mode with the
    // largest length the field can hold, and then nothing.
    var bytes = [_]u8{ 'p', 'c', 'o', '!', 3, 0, 0, 4, 1, 2, 0xff, 0xff, 0xff } ++ [_]u8{ 0xf4, 0xff, 0xff, 0x1f };
    for ([_]usize{ 0, 8, 2000 }) |payload| {
        const input = try gpa.alloc(u8, bytes.len + payload);
        defer gpa.free(input);
        @memcpy(input[0..bytes.len], &bytes);
        @memset(input[bytes.len..], 0xab);
        var counting: std.testing.FailingAllocator = .init(gpa, .{});
        const result = standalone.decompress(u64, counting.allocator(), input, .unlimited, .{});
        if (result) |nums| {
            counting.allocator().free(nums);
            return error.TestExpectedError;
        } else |err| try std.testing.expect(err == error.InsufficientData or err == error.Corruption);
        try std.testing.expect(counting.allocated_bytes < 64 * 1024);
    }
    // A dictionary length within the field but over the format's maximum.
    bytes[13] = 0x14;
    bytes[16] = 0x10;
    var diag: pcodec.Diagnostics = .{};
    try expectError(error.Corruption, standalone.decompress(u64, gpa, &bytes, .unlimited, .{ .diagnostics = &diag }));
}

test "the output limit stops decompression bombs before they allocate" {
    // A constant chunk: 2^20 numbers in a few bytes.
    const nums = try gpa.alloc(u64, 1 << 20);
    defer gpa.free(nums);
    @memset(nums, 12345);
    const bomb = try standalone.compress(u64, gpa, nums, &.{}, .{});
    defer gpa.free(bomb);
    try std.testing.expect(bomb.len < 200);

    var diag: pcodec.Diagnostics = .{};
    var counting: std.testing.FailingAllocator = .init(gpa, .{});
    try expectError(error.OutputLimitExceeded, standalone.decompress(u64, counting.allocator(), bomb, .limited(1000), .{ .diagnostics = &diag }));
    try expectEqual(pcodec.errors.Reason.limit_exceeded, diag.reason);
    // Far below the 8 MB the chunk claims: the tables of the chunk, in the
    // first region of 64 KB the working memory takes for small parts.
    try std.testing.expect(counting.allocated_bytes < 256 * 1024);
    try expectError(error.OutputLimitExceeded, standalone.decompress(u64, gpa, bomb, .nothing, .{}));
    const exact = try standalone.decompress(u64, gpa, bomb, .limited(1 << 20), .{});
    defer gpa.free(exact);
    try expectEqual(@as(usize, 1 << 20), exact.len);
}

test "decompressing with the wrong number type is an error, not garbage" {
    const bytes = try standalone.compress(f32, gpa, &.{ 1.0, 2.0 }, &.{}, .{});
    defer gpa.free(bytes);
    var diag: pcodec.Diagnostics = .{};
    try expectError(error.Corruption, standalone.decompress(u32, gpa, bytes, .unlimited, .{ .diagnostics = &diag }));
    try expectEqual(pcodec.errors.Reason.number_type_mismatch, diag.reason);
    try expectError(error.Corruption, standalone.decompress(f64, gpa, bytes, .unlimited, .{}));
}

test "bad magic and unknown standalone versions are rejected" {
    var diag: pcodec.Diagnostics = .{};
    try expectError(error.Corruption, standalone.decompress(u32, gpa, "pcx!\x03\x00\x00\x04\x01\x00", .unlimited, .{ .diagnostics = &diag }));
    try expectEqual(pcodec.errors.Reason.bad_magic, diag.reason);
    try expectError(error.Corruption, standalone.decompress(u32, gpa, "pco!\x04\x00\x00\x04\x01\x00", .unlimited, .{ .diagnostics = &diag }));
    try expectEqual(pcodec.errors.Reason.unsupported_standalone_version, diag.reason);
    try expectError(error.Corruption, standalone.decompress(u32, gpa, "pco!\x03\x0c\x00\x04\x01\x00", .unlimited, .{ .diagnostics = &diag }));
    try expectEqual(pcodec.errors.Reason.unknown_number_type, diag.reason);
    try expectError(error.InsufficientData, standalone.decompress(u32, gpa, "", .unlimited, .{}));
    try expectError(error.InsufficientData, standalone.decompress(u32, gpa, "pco", .unlimited, .{}));
    // Unknown extension flags must not be ignored.
    try expectError(error.Corruption, standalone.decompress(u32, gpa, "pco!\x81\x00\x00\x02\x04\x81\x00", .unlimited, .{ .diagnostics = &diag }));
    try expectEqual(pcodec.errors.Reason.unsupported_standalone_version, diag.reason);
    // Nor may a revision of the extensions this library does not know be
    // read by the rules of the one it does: the next one, and none at all.
    for ([_][]const u8{ "pco!\x82\x00\x00\x00\x04\x81\x00", "pco!\x80\x00\x00\x00\x04\x81\x00" }) |bytes| {
        diag = .{};
        try expectError(error.Corruption, standalone.decompress(u32, gpa, bytes, .unlimited, .{ .diagnostics = &diag }));
        try expectEqual(pcodec.errors.Reason.unsupported_standalone_version, diag.reason);
    }
    for ([_][]const u8{ "pco!\x81\x00\x00\x00\x04\x82\x00", "pco!\x81\x00\x00\x00\x04\x80\x00", "pco!\x03\x00\x00\x04\xff\x00" }) |bytes| {
        diag = .{};
        try expectError(error.Corruption, standalone.decompress(u32, gpa, bytes, .unlimited, .{ .diagnostics = &diag }));
        try expectEqual(pcodec.errors.Reason.unsupported_format_version, diag.reason);
    }
    // The known revision, and a newer minor version of the base format.
    const empty_extended = try standalone.decompress(u32, gpa, "pco!\x81\x00\x00\x00\x04\x81\x00", .unlimited, .{});
    try expectEqual(@as(usize, 0), empty_extended.len);
    const empty_newer = try standalone.decompress(u32, gpa, "pco!\x03\x00\x00\x04\x7f\x00", .unlimited, .{});
    try expectEqual(@as(usize, 0), empty_newer.len);
}

fn compressAndFree(allocator: std.mem.Allocator, config: ChunkConfig) !void {
    var nums: [700]f32 = undefined;
    for (&nums, 0..) |*num, i| num.* = @as(f32, @floatFromInt(i * 37 % 500)) * 0.01;
    const bytes = try standalone.compress(f32, allocator, &nums, &config, .{});
    allocator.free(bytes);
}

test "compression releases everything when any allocation fails" {
    const configs = [_]ChunkConfig{
        .{},
        .{ .mode_spec = .classic, .delta_spec = .no_op, .compression_level = 0 },
        .{ .mode_spec = .try_dict },
        .{ .delta_spec = .try_lookback },
        .{ .delta_spec = .{ .try_conv1 = 6 } },
        .{ .mode_spec = .{ .try_float_quant = 9 }, .delta_spec = .{ .try_consecutive = 2 }, .paging_spec = .{ .equal_pages_up_to = 300 } },
        .{ .delta_spec = .{ .try_grid = .{ .row_len = 25 } } },
    };
    for (configs) |config| {
        try std.testing.checkAllAllocationFailures(gpa, compressAndFree, .{config});
    }
}

fn decompressAndFree(allocator: std.mem.Allocator, bytes: []const u8) !void {
    const nums = try standalone.decompress(f32, allocator, bytes, .unlimited, .{});
    allocator.free(nums);
}

fn decompressIntoBuffer(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var dst: [700]f32 = undefined;
    _ = try standalone.decompressInto(f32, allocator, bytes, &dst, .{});
}

test "decompression releases everything when any allocation fails" {
    var nums: [700]f32 = undefined;
    for (&nums, 0..) |*num, i| num.* = @as(f32, @floatFromInt(i * 37 % 500)) * 0.01;
    const configs = [_]ChunkConfig{
        .{},
        .{ .mode_spec = .try_dict },
        .{ .delta_spec = .try_lookback },
        .{ .delta_spec = .{ .try_conv1 = 6 }, .paging_spec = .{ .equal_pages_up_to = 300 } },
        .{ .delta_spec = .{ .try_grid = .{ .row_len = 25, .predictor = .med } } },
    };
    for (configs) |config| {
        const bytes = try standalone.compress(f32, gpa, &nums, &config, .{ .chunk_checksums = true });
        defer gpa.free(bytes);
        try std.testing.checkAllAllocationFailures(gpa, decompressAndFree, .{bytes});
        try std.testing.checkAllAllocationFailures(gpa, decompressIntoBuffer, .{bytes});
    }
}

test "decompressInto fills a destination of any length" {
    var nums: [1000]u16 = undefined;
    for (&nums, 0..) |*num, i| num.* = @intCast(i * 7 % 600);
    const bytes = try standalone.compress(u16, gpa, &nums, &.{ .paging_spec = .{ .equal_pages_up_to = 400 } }, .{});
    defer gpa.free(bytes);
    var dst: [1200]u16 = undefined;
    for ([_]usize{ 0, 1, 255, 256, 257, 333, 334, 700, 999, 1000, 1200 }) |len| {
        @memset(&dst, 0xffff);
        const progress = try standalone.decompressInto(u16, gpa, bytes, dst[0..len], .{});
        const n = @min(len, nums.len);
        try expectEqual(n, progress.n_processed);
        // Finished means the whole file was read, terminator included.
        try expectEqual(len >= nums.len, progress.finished);
        try std.testing.expectEqualSlices(u16, nums[0..n], dst[0..n]);
        // Nothing past the requested length is touched.
        for (dst[len..]) |untouched| try expectEqual(@as(u16, 0xffff), untouched);
    }
}

test "decompressInto with a full destination does not read the chunk that follows" {
    var nums: [600]u16 = undefined;
    for (&nums, 0..) |*num, i| num.* = @intCast(i * 7 % 600);
    const bytes = try standalone.compress(u16, gpa, &nums, &.{ .paging_spec = .{ .equal_pages_up_to = 300 } }, .{ .index = false });
    defer gpa.free(bytes);
    // Where the second chunk starts: where reading the first one stops.
    var src: pcodec.Source = .initSlice(bytes);
    const file = try standalone.FileDecompressor.init(&src, null);
    var first = (try file.chunkDecompressor(u16, gpa, &src, null)).?;
    defer first.deinit(gpa);
    var first_nums: [300]u16 = undefined;
    _ = try first.read(&first_nums);
    const second_start: usize = @intCast(src.bytesConsumed());

    var dst: [600]u16 = undefined;
    // Cut anywhere inside the second chunk, the first 300 numbers are all
    // there, and so is the news that more follow.
    for (second_start + 1..bytes.len) |len| {
        const progress = try standalone.decompressInto(u16, gpa, bytes[0..len], dst[0..300], .{});
        try expectEqual(pcodec.Progress{ .n_processed = 300, .finished = false }, progress);
        try std.testing.expectEqualSlices(u16, nums[0..300], dst[0..300]);
    }
    // Cut before it, nothing says whether the file ends there.
    try expectError(error.InsufficientData, standalone.decompressInto(u16, gpa, bytes[0..second_start], dst[0..300], .{}));
    // A destination of exactly the file's length sees the end.
    try expectEqual(pcodec.Progress{ .n_processed = 600, .finished = true }, try standalone.decompressInto(u16, gpa, bytes, &dst, .{}));
    try expectError(error.InsufficientData, standalone.decompressInto(u16, gpa, bytes[0 .. bytes.len - 1], &dst, .{}));
}

/// A valid standalone file of a few dozen bytes that holds the most numbers
/// a chunk can, `3 * (i + first)` for `i` from 0: one bin without offset
/// bits per latent variable, so that its page body is empty. `delta` is a
/// lookback or a grid delta reaching as far back as the format allows.
fn writeDeltaBomb(delta: pcodec.DeltaEncoding, out: *std.Io.Writer) !void {
    const BitWriter = @import("io/bit_writer.zig").BitWriter;
    const bin_meta = @import("meta/bin.zig");
    const page_meta = @import("meta/page_meta.zig");
    const mid = pcodec.number.mid(u64);

    const file: standalone.FileCompressor = .init(.{ .extended_format = delta.isExtension() });
    try file.writeHeader(out);
    var writer: BitWriter = .init(out);
    try writer.reserve(4);
    writer.writeUint(u8, pcodec.NumberType.u64.toByte(), 8);
    writer.writeUint(u32, pcodec.constants.max_entries - 1, standalone.bits_to_encode_n_entries);

    // Every lookback is 1, and every number is 3 above the one before it.
    var lookback_bins = [_]bin_meta.Bin(u32){.{ .weight = 1, .lower = 1, .offset_bits = 0 }};
    var primary_bins = [_]bin_meta.Bin(u64){.{ .weight = 1, .lower = mid + 3, .offset_bits = 0 }};
    const meta: pcodec.ChunkMeta = .{
        .mode = .classic,
        .delta_encoding = delta,
        .per_latent_var = .{
            .delta = if (delta == .lookback) .{ .ans_size_log = 0, .bins = .init(u32, &lookback_bins) } else null,
            .primary = .{ .ans_size_log = 0, .bins = .init(u64, &primary_bins) },
            .secondary = null,
        },
    };
    try meta.write(&writer);
    // The page: the lookback state, one number, and no tANS state bits.
    if (delta == .lookback) try page_meta.writeDeltaState(u64, &.{3}, &writer);
    try writer.reserve(1);
    writer.finishByte();
    try writer.flush();
    try file.writeFooter(out);
}

test "a chunk that claims 2^24 numbers gets working memory for what its reader takes" {
    // Lookback and grid deltas keep a history as long as the page allows:
    // 256 MiB here, if the page were taken at its word.
    const bombs = [_]pcodec.DeltaEncoding{
        .{ .lookback = .{ .config = .{ .window_n_log = 24, .state_n_log = 0 } } },
        .{ .grid = .{ .config = .{ .row_len = 1 << 24, .stride = 1, .predictor = .plane } } },
    };
    for (bombs) |delta| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try writeDeltaBomb(delta, &out.writer);
        const bomb = out.written();
        try std.testing.expect(bomb.len < 64);

        // Refused by the limit, at the cost of a small allocation.
        var diag: pcodec.Diagnostics = .{};
        var counting: std.testing.FailingAllocator = .init(gpa, .{});
        try expectError(error.OutputLimitExceeded, standalone.decompress(u64, counting.allocator(), bomb, .limited(1000), .{ .diagnostics = &diag }));
        try expectEqual(pcodec.errors.Reason.limit_exceeded, diag.reason);
        try std.testing.expect(counting.allocated_bytes < 128 * 1024);

        // A small destination gets its numbers, as cheaply.
        for ([_]usize{ 0, 1, 300, 5000 }) |dst_n| {
            const dst = try gpa.alloc(u64, dst_n);
            defer gpa.free(dst);
            counting = .init(gpa, .{});
            const progress = try standalone.decompressInto(u64, counting.allocator(), bomb, dst, .{});
            try expectEqual(dst_n, progress.n_processed);
            try std.testing.expect(!progress.finished);
            for (dst, 1..) |num, i| try expectEqual(@as(u64, 3 * i), num);
            try std.testing.expect(counting.allocated_bytes < 128 * 1024 + 32 * dst_n);
        }
    }
}

test "reading a page past the limit it was opened with is refused" {
    var nums: [3000]u32 = undefined;
    for (&nums, 0..) |*num, i| num.* = @intCast(i * i % 977);
    const config: ChunkConfig = .{ .delta_spec = .try_lookback };
    const bytes = try standalone.compress(u32, gpa, &nums, &config, .{});
    defer gpa.free(bytes);

    var src: pcodec.Source = .initSlice(bytes);
    const file = try standalone.FileDecompressor.init(&src, null);
    var diag: pcodec.Diagnostics = .{};
    var chunk = (try file.chunkDecompressorUpTo(u32, gpa, &src, 600, &diag)).?;
    defer chunk.deinit(gpa);
    try expectEqual(@as(usize, 3000), chunk.n);
    // The limit covers the batch it falls into: 768 numbers.
    var dst: [1024]u32 = undefined;
    _ = try chunk.read(dst[0..512]);
    _ = try chunk.read(dst[512..768]);
    try std.testing.expectEqualSlices(u32, nums[0..768], dst[0..768]);
    try expectError(error.InvalidArgument, chunk.read(dst[0..256]));
    try expectEqual(pcodec.errors.Reason.limit_exceeded, diag.reason);
}
