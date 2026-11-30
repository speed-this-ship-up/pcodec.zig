//! Benchmark and dataset tool.
//!
//!   pcodec-bench list
//!   pcodec-bench gen <dataset> <n> <out.bin>
//!   pcodec-bench run [--n <n>] [--level <l>] [--iters <k>] [--bins <spec>] [--fresh-memory] [name filter ...]
//!   pcodec-bench file <dtype> <level> <mode> <delta> <chunk_n> <iters> <in.bin>
//!   pcodec-bench threads <dtype> <level> <mode> <delta> <chunk_n> <iters> <in.bin> <concurrent chunks> ...
//!   pcodec-bench cloop <dtype> <level> <mode> <delta> <chunk_n> <iters> <in.bin>
//!   pcodec-bench dloop <dtype> <iters> <in.pco>
//!
//! `run` times the library on the synthetic datasets; `file` times it on a
//! file of raw numbers and prints one JSON line, the same line the reference
//! harness (`tools/rust-ref`) prints, so the two can be compared directly.
//! `threads` times `parallel.compress` on such a file with each of the given
//! numbers of chunks compressed at the same time.
//!
//! By default the working memory is kept from one iteration to the next, as
//! a long-running program with a retaining allocator (glibc malloc, an
//! arena) would have it. `--fresh-memory` makes every iteration map fresh
//! pages instead, which shows the cost of the page faults.

const std = @import("std");
const pcodec = @import("pcodec");
const datasets = @import("datasets.zig");
const args_mod = @import("cli_args");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const NumberType = pcodec.NumberType;

const usage =
    \\Usage:
    \\  pcodec-bench list
    \\  pcodec-bench gen <dataset> <n> <out.bin>
    \\  pcodec-bench run [--n <n>] [--level <l>] [--iters <k>] [--bins <spec>] [--fresh-memory] [name filter ...]
    \\  pcodec-bench file <dtype> <level> <mode> <delta> <chunk_n> <iters> <in.bin> [--no-index]
    \\  pcodec-bench threads <dtype> <level> <mode> <delta> <chunk_n> <iters> <in.bin> <concurrent chunks> ...
    \\  pcodec-bench cloop <dtype> <level> <mode> <delta> <chunk_n> <iters> <in.bin>
    \\  pcodec-bench dloop <dtype> <iters> <in.pco>
    \\
    \\file --no-index writes no chunk index, as a stream embedded in another
    \\format would be written (one block of a database column).
    \\cloop and dloop only compress or only decompress, repeatedly: for profilers.
    \\Working memory is reused between iterations unless --fresh-memory is given.
    \\
;

/// Where the working memory of an iteration comes from.
const Memory = enum {
    /// Kept from the previous iteration.
    retained,
    /// Mapped anew, page faults included.
    fresh,
};

const Timing = struct {
    compressed_bytes: usize,
    compress_ns: u64,
    decompress_ns: u64,
};

fn nowNs(io: Io) u64 {
    return @intCast(Io.Clock.now(.awake, io).nanoseconds);
}

/// Compresses and decompresses `iters` times and keeps the best times.
/// Decompression writes into a buffer allocated once, so that the timing
/// covers the codec and not the allocator or page faults.
fn measure(comptime T: type, io: Io, gpa: Allocator, nums: []const T, config: *const pcodec.ChunkConfig, iters: usize, memory: Memory, options: pcodec.standalone.CompressOptions) !Timing {
    var timing: Timing = .{ .compressed_bytes = 0, .compress_ns = std.math.maxInt(u64), .decompress_ns = std.math.maxInt(u64) };
    const decompressed = try gpa.dupe(T, nums);
    defer gpa.free(decompressed);
    // Retained: an arena that is reset keeps the pages of the previous run.
    // Fresh: the general-purpose allocator maps large blocks anew every
    // time, as it does for a program that makes one call; an arena that
    // frees everything would sit between it and the library's own
    // recycling and give back nothing until the run is over.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..@max(iters, 1)) |_| {
        _ = arena.reset(.retain_capacity);
        const work = if (memory == .retained) arena.allocator() else gpa;
        var start = nowNs(io);
        const compressed = try pcodec.standalone.compress(T, work, nums, config, options);
        defer if (memory == .fresh) gpa.free(compressed);
        timing.compress_ns = @min(timing.compress_ns, nowNs(io) - start);
        timing.compressed_bytes = compressed.len;

        @memset(std.mem.sliceAsBytes(decompressed), 0);
        start = nowNs(io);
        const progress = try pcodec.standalone.decompressInto(T, work, compressed, decompressed, .{});
        timing.decompress_ns = @min(timing.decompress_ns, nowNs(io) - start);
        if (progress.n_processed != nums.len or !std.mem.eql(u8, std.mem.sliceAsBytes(nums), std.mem.sliceAsBytes(decompressed))) return error.RoundTripMismatch;
    }
    return timing;
}

fn megabytesPerSecond(bytes: usize, ns: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / 1.0e6 / (@as(f64, @floatFromInt(@max(ns, 1))) / 1.0e9);
}

fn runDataset(comptime T: type, io: Io, gpa: Allocator, dataset: datasets.Dataset, n: usize, config: *const pcodec.ChunkConfig, iters: usize, memory: Memory, out: *Io.Writer) !void {
    const nums = try gpa.alloc(T, n);
    defer gpa.free(nums);
    datasets.fill(T, dataset.name, nums);
    const timing = try measure(T, io, gpa, nums, config, iters, memory, .{});
    const raw_bytes = n * @sizeOf(T);
    try out.print("{s:<16} {d:>9.3} {d:>11.1} {d:>13.1}\n", .{
        dataset.name,
        @as(f64, @floatFromInt(raw_bytes)) / @as(f64, @floatFromInt(timing.compressed_bytes)),
        megabytesPerSecond(raw_bytes, timing.compress_ns),
        megabytesPerSecond(raw_bytes, timing.decompress_ns),
    });
    try out.flush();
}

fn commandRun(io: Io, gpa: Allocator, argv: []const []const u8, out: *Io.Writer) !void {
    var n: usize = 1_000_000;
    var level: usize = pcodec.constants.default_compression_level;
    var iters: usize = 5;
    var memory: Memory = .retained;
    var bin_spec: pcodec.BinSpec = .cost_balanced;
    var filters: std.ArrayList([]const u8) = .empty;
    defer filters.deinit(gpa);
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        const target: ?*usize = if (std.mem.eql(u8, arg, "--n")) &n else if (std.mem.eql(u8, arg, "--level")) &level else if (std.mem.eql(u8, arg, "--iters")) &iters else null;
        if (target) |value| {
            i += 1;
            if (i == argv.len) return error.InvalidUsage;
            value.* = std.math.cast(usize, args_mod.parseDecimal(argv[i]) orelse return error.InvalidUsage) orelse return error.InvalidUsage;
        } else if (std.mem.eql(u8, arg, "--fresh-memory")) {
            memory = .fresh;
        } else if (std.mem.eql(u8, arg, "--bins")) {
            i += 1;
            if (i == argv.len) return error.InvalidUsage;
            bin_spec = args_mod.parseBinSpec(argv[i]) orelse return error.InvalidUsage;
        } else try filters.append(gpa, arg);
    }
    if (n == 0 or n > pcodec.constants.max_entries * 64 or level > pcodec.constants.max_compression_level) return error.InvalidUsage;

    const config: pcodec.ChunkConfig = .{ .compression_level = level, .bin_spec = bin_spec, .enable_8_bit = true };
    try out.print("level {d}, bins {t}, {d} numbers per dataset, best of {d}, working memory {t}\n", .{ level, bin_spec, n, iters, memory });
    try out.print("{s:<16} {s:>9} {s:>11} {s:>13}\n", .{ "dataset", "ratio", "comp MB/s", "decomp MB/s" });
    for (datasets.all) |dataset| {
        if (filters.items.len > 0) {
            var matched = false;
            for (filters.items) |filter| matched = matched or std.mem.indexOf(u8, dataset.name, filter) != null;
            if (!matched) continue;
        }
        switch (dataset.number_type) {
            inline .i64, .i32, .u32, .u64, .u16, .u8, .i16, .f64, .f32, .f16 => |tag| try runDataset(tag.Type(), io, gpa, dataset, n, &config, iters, memory, out),
            else => unreachable,
        }
    }
}

fn commandGen(io: Io, gpa: Allocator, argv: []const []const u8) !void {
    if (argv.len != 3) return error.InvalidUsage;
    const dataset = datasets.find(argv[0]) orelse return error.InvalidUsage;
    const n = std.math.cast(usize, args_mod.parseDecimal(argv[1]) orelse return error.InvalidUsage) orelse return error.InvalidUsage;
    if (n > 1 << 30) return error.InvalidUsage;
    switch (dataset.number_type) {
        inline .i64, .i32, .u32, .u64, .u16, .u8, .i16, .f64, .f32, .f16 => |tag| {
            const nums = try gpa.alloc(tag.Type(), n);
            defer gpa.free(nums);
            datasets.fill(tag.Type(), dataset.name, nums);
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = argv[2], .data = std.mem.sliceAsBytes(nums) });
        },
        else => unreachable,
    }
}

fn fileBench(comptime T: type, io: Io, gpa: Allocator, config: *const pcodec.ChunkConfig, iters: usize, path: []const u8, options: pcodec.standalone.CompressOptions, out: *Io.Writer) !void {
    const bytes = try Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .limited(1 << 32), .of(T), null);
    defer gpa.free(bytes);
    if (bytes.len % @sizeOf(T) != 0) return error.InvalidUsage;
    const nums = std.mem.bytesAsSlice(T, bytes);
    const timing = try measure(T, io, gpa, nums, config, iters, .retained, options);
    try out.print("{{\"n\":{d},\"compressed_bytes\":{d},\"compress_ns\":{d},\"decompress_ns\":{d}}}\n", .{ nums.len, timing.compressed_bytes, timing.compress_ns, timing.decompress_ns });
}

fn commandFile(io: Io, gpa: Allocator, argv: []const []const u8, out: *Io.Writer) !void {
    if (argv.len != 7 and !(argv.len == 8 and std.mem.eql(u8, argv[7], "--no-index"))) return error.InvalidUsage;
    const options: pcodec.standalone.CompressOptions = .{ .index = argv.len == 7 };
    const number_type = NumberType.parse(argv[0]) orelse return error.InvalidUsage;
    const config = try parseConfig(argv[1..5]);
    const iters = std.math.cast(usize, args_mod.parseDecimal(argv[5]) orelse return error.InvalidUsage) orelse return error.InvalidUsage;
    switch (number_type) {
        inline else => |tag| try fileBench(tag.Type(), io, gpa, &config, iters, argv[6], options, out),
    }
}

/// Times `parallel.compress` with each of `counts` chunks compressed at the
/// same time, best of `iters`, and prints one JSON line per count. Every
/// call takes its working memory from `gpa` anew, as a caller's would.
fn threadsBench(comptime T: type, io: Io, gpa: Allocator, config: *const pcodec.ChunkConfig, iters: usize, path: []const u8, counts: []const []const u8, out: *Io.Writer) !void {
    const bytes = try Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .limited(1 << 32), .of(T), null);
    defer gpa.free(bytes);
    if (bytes.len % @sizeOf(T) != 0) return error.InvalidUsage;
    const nums = std.mem.bytesAsSlice(T, bytes);
    for (counts) |text| {
        const concurrent = std.math.cast(usize, args_mod.parseDecimal(text) orelse return error.InvalidUsage) orelse return error.InvalidUsage;
        if (concurrent == 0) return error.InvalidUsage;
        var best_ns: u64 = std.math.maxInt(u64);
        var compressed_bytes: usize = 0;
        for (0..@max(iters, 1)) |_| {
            const start = nowNs(io);
            const compressed = try pcodec.parallel.compress(T, io, gpa, nums, config, .{ .max_concurrent_chunks = concurrent });
            best_ns = @min(best_ns, nowNs(io) - start);
            compressed_bytes = compressed.len;
            gpa.free(compressed);
        }
        const kept_ns = try keptMemoryNs(T, io, gpa, nums, config, concurrent, iters);
        const decompress_ns = try parallelDecompressNs(T, io, gpa, nums, config, concurrent, iters);
        try out.print("{{\"threads\":{d},\"n\":{d},\"compressed_bytes\":{d},\"compress_ns\":{d},\"kept_memory_ns\":{d},\"decompress_ns\":{d}}}\n", .{ concurrent, nums.len, compressed_bytes, best_ns, kept_ns, decompress_ns });
        try out.flush();
    }
}

/// The best time of compressing `nums` with the working memory of the
/// threads and the output buffer kept from one run to the next, as a
/// program that compresses a stream piece by piece has them. The difference
/// to a call of `parallel.compress` is what mapping that memory costs.
fn keptMemoryNs(comptime T: type, io: Io, gpa: Allocator, nums: []const T, config: *const pcodec.ChunkConfig, concurrent: usize, iters: usize) !u64 {
    const file: pcodec.standalone.FileCompressor = .init(.{ .n_hint = nums.len, .uniform_type = .of(T) });
    const n_per_chunk = try config.paging_spec.nPerPage(gpa, nums.len, null);
    defer gpa.free(n_per_chunk);
    var slots: pcodec.parallel.Slots = try .init(gpa, @max(1, @min(concurrent, n_per_chunk.len)));
    defer slots.deinit();
    // Any input fits: the format never expands numbers by much.
    const output = try gpa.alloc(u8, std.mem.sliceAsBytes(nums).len + nums.len / 8 + (1 << 20));
    defer gpa.free(output);
    var best_ns: u64 = std.math.maxInt(u64);
    // One run more than asked for: the first maps the memory.
    for (0..@max(iters, 1) + 1) |_| {
        var writer: Io.Writer = .fixed(output);
        const start = nowNs(io);
        try file.writeHeader(&writer);
        try pcodec.parallel.compressChunksWith(T, io, &slots, &file, nums, n_per_chunk, config, &writer, null, null, null);
        try file.writeFooter(&writer);
        best_ns = @min(best_ns, nowNs(io) - start);
    }
    return best_ns;
}

/// The best time of decompressing `nums`, compressed with the chunk index,
/// with `parallel.decompressInto` on `concurrent` chunks at a time, into a
/// destination allocated once.
fn parallelDecompressNs(comptime T: type, io: Io, gpa: Allocator, nums: []const T, config: *const pcodec.ChunkConfig, concurrent: usize, iters: usize) !u64 {
    const compressed = try pcodec.parallel.compress(T, io, gpa, nums, config, .{ .max_concurrent_chunks = @max(concurrent, 8) });
    defer gpa.free(compressed);
    const dst = try gpa.alloc(T, nums.len);
    defer gpa.free(dst);
    @memset(std.mem.sliceAsBytes(dst), 0);
    var best_ns: u64 = std.math.maxInt(u64);
    for (0..@max(iters, 1)) |_| {
        const start = nowNs(io);
        const progress = try pcodec.parallel.decompressInto(T, io, gpa, compressed, dst, .{ .max_concurrent_chunks = concurrent });
        best_ns = @min(best_ns, nowNs(io) - start);
        if (progress.n_processed != nums.len) return error.RoundTripMismatch;
    }
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(nums), std.mem.sliceAsBytes(dst))) return error.RoundTripMismatch;
    return best_ns;
}

fn commandThreads(io: Io, gpa: Allocator, argv: []const []const u8, out: *Io.Writer) !void {
    if (argv.len < 8) return error.InvalidUsage;
    const number_type = NumberType.parse(argv[0]) orelse return error.InvalidUsage;
    const config = try parseConfig(argv[1..5]);
    const iters = std.math.cast(usize, args_mod.parseDecimal(argv[5]) orelse return error.InvalidUsage) orelse return error.InvalidUsage;
    switch (number_type) {
        inline else => |tag| try threadsBench(tag.Type(), io, gpa, &config, iters, argv[6], argv[7..], out),
    }
}

fn parseConfig(argv: []const []const u8) !pcodec.ChunkConfig {
    return .{
        .compression_level = std.math.cast(usize, args_mod.parseDecimal(argv[0]) orelse return error.InvalidUsage) orelse return error.InvalidUsage,
        .mode_spec = args_mod.parseModeSpec(argv[1]) orelse return error.InvalidUsage,
        .delta_spec = args_mod.parseDeltaSpec(argv[2]) orelse return error.InvalidUsage,
        .paging_spec = .{ .equal_pages_up_to = std.math.cast(usize, args_mod.parseDecimal(argv[3]) orelse return error.InvalidUsage) orelse return error.InvalidUsage },
        .enable_8_bit = true,
    };
}

fn compressLoop(comptime T: type, io: Io, gpa: Allocator, config: *const pcodec.ChunkConfig, iters: usize, path: []const u8) !void {
    const bytes = try Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .limited(1 << 32), .of(T), null);
    defer gpa.free(bytes);
    if (bytes.len % @sizeOf(T) != 0) return error.InvalidUsage;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..iters) |_| {
        _ = arena.reset(.retain_capacity);
        const compressed = try pcodec.standalone.compress(T, arena.allocator(), std.mem.bytesAsSlice(T, bytes), config, .{});
        std.mem.doNotOptimizeAway(compressed.ptr);
    }
}

fn decompressLoop(comptime T: type, io: Io, gpa: Allocator, iters: usize, path: []const u8) !void {
    const compressed = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 32));
    defer gpa.free(compressed);
    const nums = try pcodec.standalone.decompress(T, gpa, compressed, .unlimited, .{});
    defer gpa.free(nums);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..iters) |_| {
        _ = arena.reset(.retain_capacity);
        const progress = try pcodec.standalone.decompressInto(T, arena.allocator(), compressed, nums, .{});
        std.mem.doNotOptimizeAway(progress.n_processed);
    }
}

fn commandLoop(io: Io, gpa: Allocator, argv: []const []const u8, compress: bool) !void {
    if (argv.len != @as(usize, if (compress) 7 else 3)) return error.InvalidUsage;
    const number_type = NumberType.parse(argv[0]) orelse return error.InvalidUsage;
    const iters = std.math.cast(usize, args_mod.parseDecimal(argv[argv.len - 2]) orelse return error.InvalidUsage) orelse return error.InvalidUsage;
    const path = argv[argv.len - 1];
    if (compress) {
        const config = try parseConfig(argv[1..5]);
        switch (number_type) {
            inline else => |tag| try compressLoop(tag.Type(), io, gpa, &config, iters, path),
        }
    } else switch (number_type) {
        inline else => |tag| try decompressLoop(tag.Type(), io, gpa, iters, path),
    }
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;
    const command: []const u8 = if (argv.len > 1) argv[1] else "";
    const rest = argv[@min(2, argv.len)..];
    const result = if (std.mem.eql(u8, command, "list")) blk: {
        for (datasets.all) |dataset| try out.print("{s:<16} {s:<4} {s}\n", .{ dataset.name, dataset.number_type.name(), dataset.about });
        break :blk {};
    } else if (std.mem.eql(u8, command, "gen"))
        commandGen(io, init.gpa, rest)
    else if (std.mem.eql(u8, command, "run"))
        commandRun(io, init.gpa, rest, out)
    else if (std.mem.eql(u8, command, "file"))
        commandFile(io, init.gpa, rest, out)
    else if (std.mem.eql(u8, command, "threads"))
        commandThreads(io, init.gpa, rest, out)
    else if (std.mem.eql(u8, command, "cloop"))
        commandLoop(io, init.gpa, rest, true)
    else if (std.mem.eql(u8, command, "dloop"))
        commandLoop(io, init.gpa, rest, false)
    else
        error.InvalidUsage;
    result catch |err| switch (err) {
        error.InvalidUsage => {
            std.debug.print("{s}", .{usage});
            return 2;
        },
        else => {
            std.debug.print("pcodec-bench: {t}\n", .{err});
            return 1;
        },
    };
    try out.flush();
    return 0;
}
