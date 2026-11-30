//! Decompression through the chunk index of a file: only the chunks the
//! range of `--first` and `--count` needs are read, and `--threads` of them
//! decoded at a time. The input must be a file that can be read at any
//! position and that has an index; anything else is read as a stream.

const std = @import("std");
const pcodec = @import("pcodec");
const main = @import("main.zig");
const args_mod = @import("args.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const standalone = pcodec.standalone;
const chunk_index = pcodec.chunk_index;
const Output = main.Output;
const RunError = main.RunError;

/// Floor and ceiling on numbers per round of chunks so wide-core CPUs stay
/// saturated while memory remains bounded.
const min_round_numbers: u64 = 1 << 22;
const max_round_numbers: u64 = 1 << 25;

/// Decompresses the range `options` asks for through the chunk index.
/// Returns false, having written nothing, if `input` is not a file with an
/// index.
pub fn decompress(io: Io, gpa: Allocator, input: Io.File, output: *Output, options: *const args_mod.Decompress) RunError!bool {
    var diag: pcodec.Diagnostics = .{};
    const path = options.input;
    const stat = input.stat(io) catch return false;
    if (stat.kind != .file) return false;
    const size = stat.size;
    var head: [64]u8 = undefined;
    const head_len = input.readPositionalAll(io, &head, 0) catch |err| return main.failFile(path, err);
    var src: pcodec.Source = .initSlice(head[0..head_len]);
    const file = standalone.FileDecompressor.init(&src, &diag) catch |err| return main.failCodec(path, err, &diag);
    const header_end = src.bytesConsumed();
    if (size < header_end + 1 + chunk_index.footer_size) return false;
    var footer_bytes: [chunk_index.footer_size]u8 = undefined;
    _ = input.readPositionalAll(io, &footer_bytes, size - chunk_index.footer_size) catch |err| return main.failFile(path, err);
    const footer_at = size - chunk_index.footer_size;
    const footer = (chunk_index.Footer.parse(&footer_bytes, &diag) catch |err| {
        pcodec.errors.locate(&diag, err, footer_at);
        return main.failCodec(path, err, &diag);
    }) orelse return false;
    // What the footer claims is checked against the size of the file before
    // anything is allocated for it.
    if (header_end + 1 + chunk_index.footer_size + footer.entriesSize() > size) return failIndex(path, footer_at);
    // The termination byte, then the entries.
    const tail = try gpa.alloc(u8, @intCast(1 + footer.entriesSize()));
    defer gpa.free(tail);
    const tail_at = size - chunk_index.footer_size - tail.len;
    const got = input.readPositionalAll(io, tail, tail_at) catch |err| return main.failFile(path, err);
    if (got != tail.len) return failIndex(path, tail_at);
    if (tail[0] != 0) return failIndex(path, tail_at);
    const index = chunk_index.Index.check(tail[1..], footer, size, header_end, &diag) catch |err| return main.failCodec(path, err, &diag);
    const number_type = options.number_type orelse file.uniform_type orelse try firstChunkType(io, input, index, path);
    switch (number_type) {
        inline else => |tag| try decompressAs(tag.Type(), io, gpa, input, output, options, &file, index),
    }
    return true;
}

fn failIndex(path: []const u8, byte_offset: u64) RunError {
    return main.failCodec(path, error.Corruption, &.{ .reason = .invalid_index, .byte_offset = byte_offset });
}

/// The type of the first chunk, for a file that declares none; any type
/// will do for a file without chunks.
fn firstChunkType(io: Io, input: Io.File, index: chunk_index.Index, path: []const u8) RunError!pcodec.NumberType {
    if (index.chunkCount() == 0) return .u8;
    var byte: [1]u8 = undefined;
    _ = input.readPositionalAll(io, &byte, index.entry(0).offset) catch |err| return main.failFile(path, err);
    return pcodec.NumberType.fromByte(byte[0]) orelse main.failCodec(path, error.Corruption, &.{ .reason = .unknown_number_type });
}

const ReadRoundResult = struct {
    got: usize = 0,
    err: ?anyerror = null,
};

fn readRoundWork(io: Io, input: Io.File, buf: []u8, offset: u64, res: *ReadRoundResult) void {
    if (input.readPositionalAll(io, buf, offset)) |got| {
        res.* = .{ .got = got, .err = null };
    } else |err| {
        res.* = .{ .got = 0, .err = err };
    }
}

fn WriteRound(comptime T: type) type {
    return struct {
        fn work(output: *Output, slice: []T, out_err: *?RunError) void {
            if (main.writeNumbers(T, output, slice)) |_| {
                out_err.* = null;
            } else |err| {
                out_err.* = err;
            }
        }
    };
}

fn decompressAs(
    comptime T: type,
    io: Io,
    gpa: Allocator,
    input: Io.File,
    output: *Output,
    options: *const args_mod.Decompress,
    file: *const standalone.FileDecompressor,
    index: chunk_index.Index,
) RunError!void {
    var diag: pcodec.Diagnostics = .{};
    const path = options.input;
    const range: main.Range = .of(options);
    const total = index.numberCount();
    const first = @min(range.first, total);
    const end = @min(range.end, total);
    if (options.max_numbers) |limit| {
        if (end - first > limit) return main.failInput("{s}: holds more than the allowed {d} numbers", .{ path, limit });
    }
    if (first == end) return;
    const last = index.chunkOf(end - 1) + 1;
    var chunk = index.chunkOf(first);
    const threads = @min(options.threads, @max(1, last - chunk));
    var slots: pcodec.parallel.DecompressSlots = try .init(gpa, threads);
    defer slots.deinit();

    var bytes_bufs = [2]std.ArrayList(u8){ .empty, .empty };
    defer for (&bytes_bufs) |*b| b.deinit(gpa);
    var nums_bufs = [2]std.ArrayList(T){ .empty, .empty };
    defer for (&nums_bufs) |*b| b.deinit(gpa);

    var cur: usize = 0;
    var round_end = roundEnd(index, chunk, last, threads);
    {
        const start0 = index.entry(chunk);
        const stop0 = index.entry(round_end);
        try bytes_bufs[0].resize(gpa, @intCast(stop0.offset - start0.offset));
        const got0 = input.readPositionalAll(io, bytes_bufs[0].items, start0.offset) catch |err| return main.failFile(path, err);
        if (got0 != bytes_bufs[0].items.len) return main.failCodec(path, error.InsufficientData, &diag);
    }

    var write_task: ?Io.Future(void) = null;
    var write_err: ?RunError = null;
    defer if (write_task) |*wt| wt.await(io);

    while (chunk < last) {
        const other = 1 - cur;
        const start = index.entry(chunk);
        const stop = index.entry(round_end);

        // Overlap positional read of the next round with decoding the current round.
        var next_round_end: usize = round_end;
        var read_task: ?Io.Future(void) = null;
        var read_res: ReadRoundResult = .{};
        defer if (read_task) |*rt| rt.await(io);
        if (round_end < last) {
            next_round_end = roundEnd(index, round_end, last, threads);
            const next_start = index.entry(round_end);
            const next_stop = index.entry(next_round_end);
            try bytes_bufs[other].resize(gpa, @intCast(next_stop.offset - next_start.offset));
            if (threads > 1) {
                read_task = io.concurrent(readRoundWork, .{ io, input, bytes_bufs[other].items, next_start.offset, &read_res }) catch null;
            }
        }

        try nums_bufs[cur].resize(gpa, @intCast(stop.first - start.first));
        pcodec.parallel.decompressChunksWith(T, io, &slots, file, bytes_bufs[cur].items, start.offset, index, chunk, round_end, nums_bufs[cur].items, &diag) catch |err| return main.failCodec(path, err, &diag);

        // Ensure the previous round's write finished before starting this round's write.
        if (write_task) |*wt| {
            wt.await(io);
            write_task = null;
            if (write_err) |err| return err;
        }
        const lo: usize = @intCast(@max(first, start.first) - start.first);
        const hi: usize = @intCast(@min(end, stop.first) - start.first);
        if (round_end < last and threads > 1) {
            write_err = null;
            write_task = io.concurrent(WriteRound(T).work, .{ output, nums_bufs[cur].items[lo..hi], &write_err }) catch null;
            if (write_task == null) try main.writeNumbers(T, output, nums_bufs[cur].items[lo..hi]);
        } else {
            try main.writeNumbers(T, output, nums_bufs[cur].items[lo..hi]);
        }

        if (round_end < last) {
            if (read_task) |*rt| {
                rt.await(io);
                read_task = null;
            } else {
                const next_start = index.entry(round_end);
                readRoundWork(io, input, bytes_bufs[other].items, next_start.offset, &read_res);
            }
            if (read_res.err) |err| return main.failFile(path, err);
            if (read_res.got != bytes_bufs[other].items.len) return main.failCodec(path, error.InsufficientData, &diag);
        }

        chunk = round_end;
        round_end = next_round_end;
        cur = other;
    }

    if (write_task) |*wt| {
        wt.await(io);
        write_task = null;
        if (write_err) |err| return err;
    }
}

/// Where a round of chunks from `chunk` ends: at least two full waves across
/// `threads` (accounting for pair decoding on AArch64), capped so memory stays
/// bounded, and always at least one chunk.
fn roundEnd(index: chunk_index.Index, chunk: usize, last: usize, threads: usize) usize {
    const step: usize = if (standalone.pair_decoding) 2 else 1;
    const target_chunks = 2 * step * threads;
    const target_nums: u64 = @as(u64, target_chunks) * pcodec.constants.default_max_page_n;
    const limit_nums = @min(max_round_numbers, @max(min_round_numbers, target_nums));
    const base = index.entry(chunk).first;
    var end = chunk + 1;
    while (end < last and end - chunk < target_chunks and index.entry(end + 1).first - base <= limit_nums) end += 1;
    return end;
}
