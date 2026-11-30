//! Fuzz tests. `zig build test-pcodec --fuzz=<iterations>` explores them
//! with coverage feedback, and `tools/fuzz.sh` does so for a given time with
//! a corpus kept between runs; in an ordinary test run each executes once.
//! An input that `tools/fuzz.sh` saved from a failure is replayed with
//! `zig build test-pcodec -Dtest-filter='<test name>' -Dfuzz-input=<file>`.
//!
//! The decoder is fed valid files that the fuzzer damages, which gets it
//! past the magic bytes and deep into the metadata; the compressor is fed
//! arbitrary numbers and settings and must give them back.

const std = @import("std");
const pcodec = @import("root.zig");
const c_api = @import("c_api.zig");
const standalone = pcodec.standalone;
const Smith = std.testing.Smith;
const gpa = std.testing.allocator;

/// The input given with `-Dfuzz-input`, which every fuzz test runs first.
const saved_input = @embedFile("fuzz_input");
pub const corpus: []const []const u8 = if (saved_input.len == 0) &.{} else &.{saved_input};

/// The most numbers a fuzzed file may decode to.
const number_limit = 4096;
const chunk_index_entry_size = pcodec.chunk_index.entry_size;
const max_file_len = 2048;

/// The types of the seed files: one of each width of latent, and signed,
/// unsigned and float among them.
const SeedType = enum(u2) {
    u8,
    i16,
    f32,
    i64,

    fn Type(comptime self: SeedType) type {
        return switch (self) {
            .u8 => u8,
            .i16 => i16,
            .f32 => f32,
            .i64 => i64,
        };
    }
};

/// Valid files of every mode and delta encoding and of every seed type,
/// made once.
const Seeds = struct {
    files: [seed_types.len][kinds.len][max_file_len]u8 = undefined,
    lens: [seed_types.len][kinds.len]usize = @splat(@splat(0)),
    ready: bool = false,

    const seed_types = std.enums.values(SeedType);
    const kinds = [_]enum { auto, classic, dict, mult, quant, consecutive, lookback, conv1, grid, pages }{
        .auto, .classic, .dict, .mult, .quant, .consecutive, .lookback, .conv1, .grid, .pages,
    };

    /// The settings of seed `kind` for numbers of type `T`, as far as they
    /// apply to it.
    fn config(comptime T: type, kind: @TypeOf(kinds[0])) pcodec.ChunkConfig {
        const is_float = @typeInfo(T) == .float;
        var result: pcodec.ChunkConfig = .{ .enable_8_bit = true };
        switch (kind) {
            .auto => {},
            .classic => result.mode_spec = .classic,
            .dict => result.mode_spec = .try_dict,
            .mult => result.mode_spec = if (is_float) .{ .try_float_mult = 0.25 } else .{ .try_int_mult = 3 },
            .quant => if (is_float) {
                result.mode_spec = .{ .try_float_quant = 8 };
            },
            .consecutive => result.delta_spec = .{ .try_consecutive = 3 },
            .lookback => result.delta_spec = .try_lookback,
            .conv1 => if (@bitSizeOf(T) < 64) {
                result.delta_spec = .{ .try_conv1 = 4 };
                result.compression_level = 4;
            },
            .grid => result.delta_spec = .{ .try_grid = .{ .row_len = 16, .stride = 2 } },
            .pages => {
                result.paging_spec = .{ .equal_pages_up_to = 60 };
                result.compression_level = 12;
            },
        }
        if (kind == .classic or kind == .dict) result.delta_spec = .no_op;
        return result;
    }

    fn build(self: *Seeds) !void {
        inline for (seed_types) |seed_type| {
            const T = seed_type.Type();
            var nums: [200]T = undefined;
            for (&nums, 0..) |*num, i| num.* = seedNumber(T, i);
            for (kinds, &self.files[@backingInt(seed_type)], &self.lens[@backingInt(seed_type)], 0..) |kind, *file, *len, i| {
                const bytes = try standalone.compress(T, gpa, &nums, &config(T, kind), .{ .chunk_checksums = i % 3 == 0 });
                defer gpa.free(bytes);
                if (bytes.len > file.len) return error.SeedTooLong;
                @memcpy(file[0..bytes.len], bytes);
                len.* = bytes.len;
            }
        }
        self.ready = true;
    }

    /// Numbers with repeats, steps and a slow trend, which every mode and
    /// delta encoding has something to find in.
    fn seedNumber(comptime T: type, i: usize) T {
        const step: i64 = @intCast(i * 37 % 41);
        const trend: i64 = @intCast(i / 16);
        return switch (@typeInfo(T)) {
            .float => @as(T, @floatFromInt(step)) * 0.25 + @as(T, @floatFromInt(trend)),
            else => @intCast(@mod(step * 3 + trend, std.math.maxInt(T))),
        };
    }
};
var seeds: Seeds = .{};

/// Damages `bytes[0..len]` as the fuzzer directs and returns the new length.
fn mutate(smith: *Smith, bytes: *[max_file_len]u8, start_len: usize) usize {
    var len = start_len;
    while (!smith.eosWeightedSimple(3, 1)) {
        switch (smith.value(enum(u3) { flip, set, truncate, splice, append, zero })) {
            .flip => if (len > 0) {
                bytes[smith.valueRangeLessThan(u16, 0, @intCast(len))] ^= @as(u8, 1) << smith.value(u3);
            },
            .set => if (len > 0) {
                bytes[smith.valueRangeLessThan(u16, 0, @intCast(len))] = smith.value(u8);
            },
            .truncate => len = smith.valueRangeAtMost(u16, 0, @intCast(len)),
            .splice => if (len > 0) {
                const at = smith.valueRangeLessThan(u16, 0, @intCast(len));
                _ = smith.slice(bytes[at..@min(len, at + 16)]);
            },
            .append => len += smith.slice(bytes[len..@min(bytes.len, len + 64)]),
            .zero => if (len > 0) {
                const at = smith.valueRangeLessThan(u16, 0, @intCast(len));
                @memset(bytes[at..@min(len, at + 8)], 0);
            },
        }
    }
    return len;
}

/// Decodes `bytes` every way the library offers. Any error is fine; a crash,
/// a leak or more numbers than allowed is not.
fn decodeEveryWay(comptime T: type, smith: *Smith, bytes: []const u8, dst_n: usize) !void {
    if (standalone.decompress(T, gpa, bytes, .limited(number_limit), .{})) |nums| {
        defer gpa.free(nums);
        try std.testing.expect(nums.len <= number_limit);
    } else |err| try expectCorruptOrShort(err);

    var dst: [600]T = undefined;
    if (standalone.decompressInto(T, gpa, bytes, dst[0..dst_n], .{})) |progress| {
        try std.testing.expect(progress.n_processed <= dst_n);
    } else |err| try expectCorruptOrShort(err);

    try decodeStreaming(T, smith, bytes);
    try decodeByIndex(T, smith, bytes);

    var number_type: u8 = 0;
    var n_hint: u64 = 0;
    _ = c_api.pcodec_standalone_peek(bytes.ptr, bytes.len, &number_type, &n_hint);
}

fn expectCorruptOrShort(err: anyerror) !void {
    switch (err) {
        error.Corruption, error.InsufficientData, error.OutputLimitExceeded => {},
        else => return err,
    }
}

/// Reads the chunk index, a range the fuzzer chooses, and the whole file
/// through the index; on the caller alone, as a thread per input would
/// slow the fuzzer down.
fn decodeByIndex(comptime T: type, smith: *Smith, bytes: []const u8) !void {
    if (standalone.readIndex(bytes, .{})) |maybe_index| {
        if (maybe_index) |index| try std.testing.expect(index.chunkCount() * chunk_index_entry_size < bytes.len);
    } else |err| try expectCorruptOrShort(err);
    var dst: [600]T = undefined;
    const first = smith.valueRangeAtMost(u16, 0, number_limit);
    const len = smith.valueRangeAtMost(u16, 0, dst.len);
    if (standalone.decompressRange(T, gpa, bytes, first, dst[0..len], .{})) |n| {
        try std.testing.expect(n <= len);
    } else |err| try expectCorruptOrShort(err);
    if (pcodec.parallel.decompress(T, std.testing.io, gpa, bytes, .limited(number_limit), .{ .max_concurrent_chunks = 1 })) |nums| {
        defer gpa.free(nums);
        try std.testing.expect(nums.len <= number_limit);
    } else |err| try expectCorruptOrShort(err);
}

/// Reads `bytes` as a stream: from a reader that hands them out a few at a
/// time into a buffer of the fuzzer's size, chunk by chunk, each with a
/// limit on how many numbers will be taken.
fn decodeStreaming(comptime T: type, smith: *Smith, bytes: []const u8) !void {
    var buffer: [700]u8 = undefined;
    var reader: std.testing.Reader = .init(buffer[0..smith.valueRangeAtMost(u16, 0, buffer.len)], &.{.{ .buffer = bytes }});
    reader.artificial_limit = .limited(smith.valueRangeAtMost(u16, 1, 800));
    var src: pcodec.Source = .initReader(&reader.interface);
    const file = standalone.FileDecompressor.init(&src, null) catch |err| return expectCorruptOrShort(err);
    var nums: [number_limit]T = undefined;
    for (0..4) |_| {
        const read_limit = smith.valueRangeAtMost(u16, 0, number_limit);
        var chunk = (file.chunkDecompressorUpTo(T, gpa, &src, read_limit, null) catch |err| return expectCorruptOrShort(err)) orelse return;
        defer chunk.deinit(gpa);
        // Whole batches, or all there is.
        const taken = @min(chunk.n, read_limit / pcodec.full_batch_n * pcodec.full_batch_n);
        const progress = chunk.read(nums[0..taken]) catch |err| return expectCorruptOrShort(err);
        try std.testing.expect(progress.n_processed <= taken);
        if (taken < chunk.n) return;
    }
}

fn fuzzDecoder(_: void, smith: *Smith) !void {
    if (!seeds.ready) try seeds.build();
    var bytes: [max_file_len]u8 = undefined;
    var len: usize = 0;
    var decode_as = smith.value(SeedType);
    if (smith.value(bool)) {
        const seed_type = smith.value(SeedType);
        const kind = smith.valueRangeLessThan(u8, 0, Seeds.kinds.len);
        len = seeds.lens[@backingInt(seed_type)][kind];
        @memcpy(bytes[0..len], seeds.files[@backingInt(seed_type)][kind][0..len]);
        // Mostly as the type the file holds, which gets past the type check
        // and into the metadata; now and then as another.
        if (smith.boolWeighted(1, 7)) decode_as = seed_type;
    }
    len = mutate(smith, &bytes, len);
    const dst_n = smith.valueRangeAtMost(u16, 0, 600);
    switch (decode_as) {
        inline else => |tag| try decodeEveryWay(tag.Type(), smith, bytes[0..len], dst_n),
    }
}

test "fuzz: damaged and arbitrary files never crash, leak or exceed the limit" {
    try std.testing.fuzz({}, fuzzDecoder, .{ .corpus = corpus });
}

const FuzzedConfig = struct {
    level: u4,
    mode: enum(u3) { auto, classic, dict, mult },
    delta: enum(u3) { auto, none, consecutive, lookback, conv1, grid },
    order: u3,
    bins: pcodec.BinSpec,
    page_n: u8,
    checksums: bool,
};

fn chunkConfig(comptime T: type, fuzzed: FuzzedConfig) pcodec.ChunkConfig {
    const is_float = @typeInfo(T) == .float;
    const order: usize = @as(usize, fuzzed.order) + 1;
    return .{
        .compression_level = @min(fuzzed.level, pcodec.constants.max_compression_level),
        .mode_spec = switch (fuzzed.mode) {
            .auto => .auto,
            .classic => .classic,
            .dict => .try_dict,
            .mult => if (is_float) .{ .try_float_mult = 0.5 } else .{ .try_int_mult = 10 },
        },
        .delta_spec = switch (fuzzed.delta) {
            .auto => .auto,
            .none => .no_op,
            .consecutive => .{ .try_consecutive = @min(order, pcodec.constants.max_consecutive_delta_order) },
            .lookback => .try_lookback,
            // Not defined for 64-bit numbers.
            .conv1 => if (@bitSizeOf(T) == 64) .auto else .{ .try_conv1 = order },
            .grid => .{ .try_grid = .{ .row_len = 8 * @as(u32, @intCast(order)), .stride = @intCast(order) } },
        },
        .paging_spec = .{ .equal_pages_up_to = @as(usize, fuzzed.page_n) + 1 },
        .bin_spec = fuzzed.bins,
        .enable_8_bit = true,
    };
}

/// Compresses numbers made of the fuzzer's bytes and expects the same bits
/// back, NaN payloads and negative zeros included.
fn roundTrip(comptime T: type, smith: *Smith) !void {
    var storage: [512]T = undefined;
    const raw = std.mem.sliceAsBytes(&storage);
    const n = smith.slice(raw) / @sizeOf(T);
    const nums = storage[0..n];
    const fuzzed = smith.value(FuzzedConfig);
    const config = chunkConfig(T, fuzzed);

    const bytes = standalone.compress(T, gpa, nums, &config, .{ .chunk_checksums = fuzzed.checksums }) catch |err| switch (err) {
        // Only for settings that `validate` rejects on its own too.
        error.InvalidArgument => return std.testing.expectError(error.InvalidArgument, config.validate(.of(T), null)),
        else => |other| return other,
    };
    defer gpa.free(bytes);
    try std.testing.expect(bytes.len <= try standalone.guarantee.fileSize(.of(T), n, config.paging_spec, .{ .chunk_checksums = fuzzed.checksums }));
    const back = try standalone.decompress(T, gpa, bytes, .limited(n), .{});
    defer gpa.free(back);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(nums), std.mem.sliceAsBytes(back));
}

fn fuzzRoundTrip(_: void, smith: *Smith) !void {
    switch (smith.value(pcodec.NumberType)) {
        inline else => |tag| try roundTrip(tag.Type(), smith),
    }
}

test "fuzz: any numbers under any settings round-trip within the size bound" {
    try std.testing.fuzz({}, fuzzRoundTrip, .{ .corpus = corpus });
}
