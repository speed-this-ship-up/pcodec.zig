//! A model of the format. A chunk gets random but valid metadata and a page
//! of random bytes; a slow reader written from the format's description
//! decodes the page bit by bit, and the library must give the same numbers,
//! or both must find the page corrupt. The same file is also read into a
//! destination of another length, through a reader that hands out a few
//! bytes at a time, and cut short.
//!
//! Started from a harness of the review, kept in `tmp/review-tests/`. The
//! model builds its tANS tables with `ans.zig`, the one part it shares with
//! the library; `tools/difftest.sh` checks those against the reference.

const std = @import("std");
const pcodec = @import("root.zig");
const ans = @import("ans.zig");
const bin_meta = @import("meta/bin.zig");
const delta_meta = @import("meta/delta_encoding.zig");
const dyn = @import("meta/dyn.zig");
const fuzz_tests = @import("test-fuzz.zig");
const BitWriter = @import("io/bit_writer.zig").BitWriter;
const standalone = pcodec.standalone;
const Source = pcodec.Source;
const Smith = std.testing.Smith;
const Allocator = std.mem.Allocator;
const Random = std.Random;
const gpa = std.testing.allocator;

/// Reads a page bit by bit, least significant bit first.
const Bits = struct {
    bytes: []u8,
    pos: usize = 0,

    fn read(self: *Bits, n: u32) u64 {
        var value: u64 = 0;
        for (0..n) |k| {
            const at = self.pos + k;
            value |= @as(u64, (self.bytes[at / 8] >> @intCast(at % 8)) & 1) << @intCast(k);
        }
        self.pos += n;
        return value;
    }

    /// Moves to the next whole byte. The bits passed over are padding,
    /// which a valid page has as zeros: they are made so.
    fn alignZero(self: *Bits) void {
        while (self.pos % 8 != 0) : (self.pos += 1) {
            self.bytes[self.pos / 8] &= ~(@as(u8, 1) << @intCast(self.pos % 8));
        }
    }
};

fn mid(comptime L: type) L {
    return @as(L, 1) << (@bitSizeOf(L) - 1);
}

/// What the model knows of one latent variable, and what it read of it.
fn LatentVar(comptime L: type) type {
    return struct {
        present: bool = false,
        ans_size_log: u32 = 0,
        bins: []bin_meta.Bin(L) = &.{},
        nodes: []ans.Node(L) = &.{},
        delta: delta_meta.LatentVarDelta = .no_op,
        ans_states: [4]u32 = @splat(0),
        delta_state: []L = &.{},
        /// The latents as stored, before delta decoding.
        stored: std.ArrayList(L) = .empty,

        const Self = @This();

        fn buildTable(self: *Self, arena: Allocator) !void {
            const weights = try arena.alloc(u32, self.bins.len);
            const decoder_bins = try arena.alloc(ans.DecoderBin(L), self.bins.len);
            for (self.bins, weights, decoder_bins) |bin, *weight, *decoder_bin| {
                weight.* = bin.weight;
                decoder_bin.* = .{ .lower = bin.lower, .offset_bits = bin.offset_bits };
            }
            var spec = try ans.Spec.fromWeights(arena, self.ans_size_log, weights);
            self.nodes = try ans.buildDecoder(L, arena, &spec, decoder_bins);
        }

        fn readPageMeta(self: *Self, arena: Allocator, bits: *Bits) !void {
            self.delta_state = try arena.alloc(L, self.delta.nLatentsPerState());
            for (self.delta_state) |*latent| latent.* = @intCast(bits.read(@bitSizeOf(L)));
            for (&self.ans_states) |*state| state.* = @intCast(bits.read(self.ans_size_log));
        }

        /// Reads `count` latents of a batch: first every tANS symbol, then
        /// every offset.
        fn readBatch(self: *Self, arena: Allocator, bits: *Bits, count: usize) !void {
            var lowers: [256]L = undefined;
            var widths: [256]u32 = undefined;
            for (0..count) |i| {
                if (self.bins.len > 1) {
                    const node = self.nodes[self.ans_states[i % 4]];
                    const ans_value: u32 = @intCast(bits.read(node.bits_to_read));
                    self.ans_states[i % 4] = node.next_state_idx_base + ans_value;
                    lowers[i] = node.lower;
                    widths[i] = node.offset_bits;
                } else if (self.bins.len == 1) {
                    lowers[i] = self.bins[0].lower;
                    widths[i] = self.bins[0].offset_bits;
                } else {
                    lowers[i] = 0;
                    widths[i] = 0;
                }
            }
            for (0..count) |i| try self.stored.append(arena, lowers[i] +% @as(L, @truncate(bits.read(widths[i]))));
        }

        /// The `n` latents of the page. Fails for a lookback out of range.
        fn decodeDelta(self: *Self, arena: Allocator, n: usize, lookbacks: []const u32) ![]L {
            return switch (self.delta) {
                .no_op => self.stored.items[0..n],
                .consecutive => |order| self.decodeConsecutive(arena, n, order),
                .lookback => |config| self.decodeLookback(arena, n, config, lookbacks),
                .conv1 => |config| self.decodeConv1(arena, n, &config),
                .grid => |config| self.decodeGrid(arena, n, config),
            };
        }

        fn decodeConsecutive(self: *Self, arena: Allocator, n: usize, order: usize) ![]L {
            const latents = try arena.alloc(L, n);
            @memset(latents, 0);
            for (self.stored.items, 0..) |stored, i| latents[i] = stored +% mid(L);
            var level = order;
            while (level > 0) {
                level -= 1;
                var sum = self.delta_state[level];
                for (latents) |*latent| {
                    const difference = latent.*;
                    latent.* = sum;
                    sum +%= difference;
                }
            }
            return latents;
        }

        fn decodeLookback(self: *Self, arena: Allocator, n: usize, config: delta_meta.LookbackConfig, lookbacks: []const u32) ![]L {
            const state_n = config.stateN();
            const latents = try arena.alloc(L, state_n + self.stored.items.len);
            @memcpy(latents[0..state_n], self.delta_state);
            for (self.stored.items, 0..) |stored, i| {
                const lookback: usize = lookbacks[i];
                if (lookback == 0 or lookback > config.windowN()) return error.Corruption;
                const at = state_n + i;
                const previous: L = if (lookback <= at) latents[at - lookback] else 0;
                latents[at] = (stored +% mid(L)) +% previous;
            }
            return latents[0..n];
        }

        fn decodeConv1(self: *Self, arena: Allocator, n: usize, config: *const delta_meta.Conv1Config) ![]L {
            const order: usize = config.order;
            const latents = try arena.alloc(L, order + self.stored.items.len);
            @memcpy(latents[0..order], self.delta_state);
            for (self.stored.items, 0..) |stored, i| {
                var sum: i128 = config.bias;
                for (0..order) |j| sum += @as(i128, config.weights[j]) * @as(i128, latents[i + j]);
                const prediction: u128 = @intCast(@max(sum, 0) >> @intCast(config.quantization));
                latents[order + i] = (stored +% mid(L)) +% @as(L, @truncate(prediction));
            }
            return latents[0..n];
        }

        fn decodeGrid(self: *Self, arena: Allocator, n: usize, config: delta_meta.GridConfig) ![]L {
            const latents = try arena.alloc(L, n);
            const stride: usize = config.stride;
            const row: usize = config.row_len;
            for (self.stored.items, 0..) |stored, i| {
                const left: L = if (i >= stride) latents[i - stride] else 0;
                const up: L = if (i >= row) latents[i - row] else 0;
                const up_left: L = if (i >= row + stride) latents[i - row - stride] else 0;
                const plane = left +% up -% up_left;
                const prediction: L = switch (config.predictor) {
                    .plane => plane,
                    .med => if (up_left >= @max(left, up)) @min(left, up) else if (up_left <= @min(left, up)) @max(left, up) else plane,
                };
                latents[i] = (stored +% mid(L)) +% prediction;
            }
            return latents;
        }
    };
}

/// Widths of offsets near the edges of words and of the latent types.
const offset_edges = [_]u32{ 0, 0, 1, 3, 7, 8, 13, 14, 15, 24, 25, 26, 31, 32, 33, 56, 57, 58, 63, 64 };

/// Bins of random weights, lowers and offsets that fill the tANS table. For
/// the lookbacks of a window of `lookback_window`, bins that mostly stay in
/// the window.
fn genBins(comptime L: type, random: Random, arena: Allocator, latent_var: *LatentVar(L), lookback_window: ?usize, allow_empty: bool) !void {
    const counts = [_]usize{ 1, 1, 1, 2, 2, 3, 4, 5, 7, 16, 33, 200, 1000 };
    var n_bins = counts[random.uintLessThan(usize, counts.len)];
    if (allow_empty and random.uintLessThan(u8, 3) == 0) n_bins = 0;
    if (@bitSizeOf(L) == 8) n_bins = @min(n_bins, 200);
    latent_var.present = true;
    latent_var.bins = try arena.alloc(bin_meta.Bin(L), n_bins);
    latent_var.ans_size_log = 0;
    if (n_bins > 1) {
        const min_log: u32 = std.math.log2_int_ceil(usize, n_bins);
        latent_var.ans_size_log = if (random.boolean()) min_log else random.intRangeAtMost(u32, min_log, 14);
    }
    var weight_left: u32 = (@as(u32, 1) << @intCast(latent_var.ans_size_log)) - @as(u32, @intCast(@max(n_bins, 1)));
    const widest: u32 = @min(offset_edges[random.uintLessThan(usize, offset_edges.len)], @bitSizeOf(L));
    for (latent_var.bins, 0..) |*bin, i| {
        var extra: u32 = 0;
        if (i + 1 == n_bins) {
            extra = weight_left;
        } else if (weight_left > 0 and random.boolean()) {
            extra = random.intRangeAtMost(u32, 0, weight_left);
            if (random.boolean()) extra = @min(extra, 3);
        }
        weight_left -= extra;
        bin.* = .{
            .weight = 1 + extra,
            .lower = random.int(L),
            .offset_bits = if (random.uintLessThan(u8, 3) == 0) widest else random.intRangeAtMost(u32, 0, widest),
        };
        if (lookback_window) |window_n| {
            bin.offset_bits = if (window_n >= 16) random.intRangeAtMost(u32, 0, 2) else 0;
            const top = window_n - ((@as(usize, 1) << @intCast(bin.offset_bits)) - 1);
            bin.lower = @intCast(random.intRangeAtMost(usize, 1, top));
            // Now and then a lookback out of range.
            if (random.uintLessThan(u16, 400) == 0) bin.offset_bits += 1;
        }
    }
    try latent_var.buildTable(arena);
}

/// A delta encoding for primary latents of type `P`, at times near the
/// limits the format allows.
fn genDelta(comptime P: type, random: Random) pcodec.DeltaEncoding {
    while (true) {
        switch (random.uintLessThan(u8, 6)) {
            0 => return .no_op,
            1 => return .{ .consecutive = .{ .order = random.intRangeAtMost(u8, 1, 7), .secondary_uses_delta = random.boolean() } },
            2, 3 => {
                const window_n_log: u32 = if (random.uintLessThan(u8, 8) == 0) random.intRangeAtMost(u32, 11, 24) else random.intRangeAtMost(u32, 1, 10);
                const state_n_log = random.intRangeAtMost(u32, 0, @min(window_n_log, @as(u32, if (random.uintLessThan(u8, 6) == 0) 15 else 10)));
                return .{ .lookback = .{
                    .config = .{ .window_n_log = window_n_log, .state_n_log = if (random.boolean()) 0 else state_n_log },
                    .secondary_uses_delta = random.boolean(),
                } };
            },
            4 => if (@bitSizeOf(P) <= 32) return .{ .conv1 = genConv1(P, random) },
            else => {
                var row_len = if (random.boolean()) random.intRangeAtMost(u32, 1, 40) else random.intRangeAtMost(u32, 1, 3000);
                if (random.uintLessThan(u8, 10) == 0) row_len = random.intRangeAtMost(u32, 1 << 16, 1 << 24);
                return .{ .grid = .{
                    .config = .{
                        .row_len = row_len,
                        .stride = random.intRangeAtMost(u32, 1, @min(row_len, 256)),
                        .predictor = if (random.boolean()) .plane else .med,
                    },
                    .secondary_uses_delta = random.boolean(),
                } };
            },
        }
    }
}

/// Weights and a bias of ordinary size, or half the time as large as the
/// validation lets them be.
fn genConv1(comptime P: type, random: Random) delta_meta.Conv1Config {
    const sum_bits: u32 = 2 * @bitSizeOf(P);
    const wild = random.boolean();
    var config: delta_meta.Conv1Config = .{
        .quantization = if (wild) random.intRangeAtMost(u32, 0, @min(31, sum_bits - 1)) else random.intRangeAtMost(u32, 0, if (@bitSizeOf(P) == 8) 9 else 14),
        .bias = random.intRangeAtMost(i64, -2000, 2000),
        .order = if (random.boolean()) 6 else random.intRangeAtMost(u8, 1, 32),
    };
    const max_weight: i32 = if (@bitSizeOf(P) == 8) 3 else 700;
    for (config.weights[0..config.order]) |*weight| weight.* = random.intRangeAtMost(i32, -max_weight, max_weight);
    if (!wild) return config;
    const budget_bits: u6 = @intCast(sum_bits - 1 - @bitSizeOf(P) - 1);
    var budget_left: i64 = (@as(i64, 1) << budget_bits) - 1;
    @memset(&config.weights, 0);
    for (config.weights[0..config.order]) |*weight| {
        const magnitude = random.intRangeAtMost(i64, 0, @min(budget_left, std.math.maxInt(i32)));
        budget_left -= magnitude;
        weight.* = @intCast(if (random.boolean()) magnitude else -magnitude);
    }
    const bias_max: i64 = (@as(i64, 1) << @intCast(sum_bits - 2)) - 1;
    config.bias = random.intRangeAtMost(i64, -bias_max, bias_max);
    return config;
}

const ModeKind = enum { classic, int_mult, dict };

/// A chunk of `n` numbers of type `T`, whose primary latents have type `P`:
/// the number type itself, or `u32` for dictionary indices.
fn Chunk(comptime T: type, comptime P: type) type {
    return struct {
        n: usize,
        mode_kind: ModeKind,
        mode: pcodec.Mode = .classic,
        base: T = 1,
        dict_values: []T = &.{},
        delta: pcodec.DeltaEncoding,
        lookbacks: LatentVar(u32) = .{},
        primary: LatentVar(P),
        secondary: LatentVar(T),

        const Self = @This();

        fn generate(arena: Allocator, random: Random, mode_kind: ModeKind, n: usize) !Self {
            const delta = genDelta(P, random);
            var self: Self = .{
                .n = n,
                .mode_kind = mode_kind,
                .delta = delta,
                .primary = .{ .delta = delta.forLatentVar(.primary) },
                .secondary = .{ .delta = delta.forLatentVar(.secondary) },
            };
            const body_empty = n <= self.primary.delta.nLatentsPerState();
            if (delta == .lookback) try genBins(u32, random, arena, &self.lookbacks, delta.lookback.config.windowN(), body_empty);
            try genBins(P, random, arena, &self.primary, null, body_empty);
            switch (mode_kind) {
                .classic => {},
                .int_mult => {
                    self.base = @max(1, random.int(T) >> @intCast(random.uintLessThan(u8, @bitSizeOf(T))));
                    self.mode = .{ .int_mult = dyn.DynLatent.init(T, self.base) };
                    try genBins(T, random, arena, &self.secondary, null, body_empty and self.secondary.delta.nLatentsPerState() >= n);
                },
                .dict => try self.genDict(arena, random),
            }
            return self;
        }

        /// A dictionary, and indices into it that are mostly in range.
        fn genDict(self: *Self, arena: Allocator, random: Random) !void {
            self.dict_values = try arena.alloc(T, random.intRangeAtMost(usize, 1, 600));
            for (self.dict_values) |*value| value.* = random.int(T);
            self.mode = .{ .dict = dyn.DynLatents.init(T, self.dict_values) };
            for (self.primary.bins) |*bin| {
                bin.offset_bits = @min(bin.offset_bits, 3);
                bin.lower = @truncate(random.uintLessThan(u32, @intCast(@max(1, self.dict_values.len -| 8))));
            }
            if (self.primary.bins.len > 0 and random.uintLessThan(u16, 300) == 0) self.primary.bins[0].lower = @truncate(self.dict_values.len);
            try self.primary.buildTable(arena);
        }

        fn meta(self: *const Self) pcodec.ChunkMeta {
            return .{
                .mode = self.mode,
                .delta_encoding = self.delta,
                .per_latent_var = .{
                    .delta = if (self.lookbacks.present) .{ .ans_size_log = self.lookbacks.ans_size_log, .bins = .init(u32, self.lookbacks.bins) } else null,
                    .primary = .{ .ans_size_log = self.primary.ans_size_log, .bins = .init(P, self.primary.bins) },
                    .secondary = if (self.secondary.present) .{ .ans_size_log = self.secondary.ans_size_log, .bins = .init(T, self.secondary.bins) } else null,
                },
            };
        }

        /// Random bytes made into a page: the model reads them, and zeroes
        /// the padding. Returns the page.
        fn readPage(self: *Self, arena: Allocator, random: Random) ![]u8 {
            const primary_state_n = self.primary.delta.nLatentsPerState();
            const bytes = try arena.alloc(u8, 64 + (primary_state_n + self.secondary.delta.nLatentsPerState()) * 8 + self.n * 30 + 4096);
            random.bytes(bytes);
            if (random.uintLessThan(u8, 8) == 0) @memset(bytes, 0);
            var bits: Bits = .{ .bytes = bytes };
            if (self.lookbacks.present) try self.lookbacks.readPageMeta(arena, &bits);
            try self.primary.readPageMeta(arena, &bits);
            if (self.secondary.present) try self.secondary.readPageMeta(arena, &bits);
            bits.alignZero();
            var n_left = self.n;
            while (n_left > 0) {
                const batch_n = @min(n_left, 256);
                if (self.lookbacks.present) try self.lookbacks.readBatch(arena, &bits, @min(n_left -| primary_state_n, batch_n));
                try self.primary.readBatch(arena, &bits, @min(256, n_left -| primary_state_n));
                if (self.secondary.present) try self.secondary.readBatch(arena, &bits, @min(256, n_left -| self.secondary.delta.nLatentsPerState()));
                n_left -= batch_n;
            }
            bits.alignZero();
            return bytes[0 .. bits.pos / 8];
        }

        /// The numbers the page holds, or null if it is corrupt.
        fn expected(self: *Self, arena: Allocator) !?[]T {
            const lookbacks = self.lookbacks.stored.items;
            const primary = self.primary.decodeDelta(arena, self.n, lookbacks) catch return null;
            const nums = try arena.alloc(T, self.n);
            switch (self.mode_kind) {
                .classic => if (P == T) @memcpy(nums, primary) else unreachable,
                .int_mult => if (P == T) {
                    const secondary = self.secondary.decodeDelta(arena, self.n, lookbacks) catch return null;
                    for (nums, primary, secondary) |*num, multiple, rest| num.* = multiple *% self.base +% rest;
                } else unreachable,
                .dict => for (nums, primary) |*num, index| {
                    if (index >= self.dict_values.len) return null;
                    num.* = self.dict_values[@intCast(index)];
                },
            }
            return nums;
        }
    };
}

/// A standalone file of one chunk with `meta` and one page.
fn writeFile(comptime T: type, arena: Allocator, meta: *const pcodec.ChunkMeta, n: usize, page: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const file: standalone.FileCompressor = .init(.{ .extended_format = meta.delta_encoding.isExtension() });
    try file.writeHeader(&out.writer);
    var writer: BitWriter = .init(&out.writer);
    try writer.reserve(4);
    writer.writeUint(u8, pcodec.NumberType.of(T).toByte(), 8);
    writer.writeUint(u32, @intCast(n - 1), standalone.bits_to_encode_n_entries);
    try meta.write(&writer);
    try writer.flush();
    try out.writer.writeAll(page);
    try out.writer.writeByte(standalone.magic_termination_byte);
    return out.written();
}

/// What a case may do besides comparing with the model.
const Options = struct {
    /// Now and then tens of thousands of numbers.
    large: bool,
    /// Damage the file and read it every way.
    damage: bool,
};

/// One random chunk of numbers of type `T`, checked against the model.
fn runCase(comptime T: type, random: Random, options: Options) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mode_kind: ModeKind = switch (random.uintLessThan(u8, 5)) {
        0, 1, 2 => .classic,
        3 => .int_mult,
        else => if (@bitSizeOf(T) >= 32) .dict else .classic,
    };
    const edges = [_]usize{ 1, 2, 3, 4, 5, 7, 8, 9, 31, 32, 33, 254, 255, 256, 257, 258, 259, 260, 263, 264, 511, 512, 513, 519, 767, 768, 769, 1023, 1024, 1025, 1300 };
    var n = if (random.boolean()) edges[random.uintLessThan(usize, edges.len)] else random.intRangeAtMost(usize, 1, 1400);
    if (options.large and random.uintLessThan(u8, 60) == 0) n = random.intRangeAtMost(usize, 5000, 70000);
    switch (mode_kind) {
        .dict => try runChunk(T, u32, arena, random, mode_kind, n, options),
        else => try runChunk(T, T, arena, random, mode_kind, n, options),
    }
}

fn runChunk(comptime T: type, comptime P: type, arena: Allocator, random: Random, mode_kind: ModeKind, n: usize, options: Options) !void {
    var chunk: Chunk(T, P) = try .generate(arena, random, mode_kind, n);
    const meta = chunk.meta();
    const version: pcodec.FormatVersion = if (meta.delta_encoding.isExtension()) .extended else .current;
    // Random bins may break a rule of the format; such metadata is not
    // what this test is about.
    if (meta.validate(.of(T), version) != null) return;
    const page = try chunk.readPage(arena, random);
    const want = try chunk.expected(arena);
    const file = try writeFile(T, arena, &meta, n, page);
    if (want) |nums| try expectDecodes(T, arena, random, file, nums) else try expectCorrupt(T, file, n);
    if (options.damage) try damagedNeverCrash(T, arena, random, file, n);
}

/// The file decodes to `want`: whole, into a destination of another
/// length, and through a reader; cut short, it lacks data.
fn expectDecodes(comptime T: type, arena: Allocator, random: Random, file: []const u8, want: []const T) !void {
    const n = want.len;
    const got = try standalone.decompress(T, gpa, file, .limited(n), .{});
    defer gpa.free(got);
    try std.testing.expectEqualSlices(T, want, got);

    const dst = try arena.alloc(T, random.intRangeAtMost(usize, 0, n + 5));
    const progress = try standalone.decompressInto(T, gpa, file, dst, .{});
    const taken = @min(dst.len, n);
    try std.testing.expectEqual(taken, progress.n_processed);
    try std.testing.expectEqualSlices(T, want[0..taken], dst[0..taken]);

    const buffer = try arena.alloc(u8, random.intRangeAtMost(usize, 0, 6000));
    var reader: std.testing.Reader = .init(buffer, &.{.{ .buffer = file }});
    reader.artificial_limit = .limited(random.intRangeAtMost(usize, 1, 5000));
    var src: Source = .initReader(&reader.interface);
    const decompressor = try standalone.FileDecompressor.init(&src, null);
    var chunk = (try decompressor.chunkDecompressor(T, gpa, &src, null)).?;
    defer chunk.deinit(gpa);
    const streamed = try arena.alloc(T, n);
    _ = try chunk.read(streamed);
    try std.testing.expectEqualSlices(T, want, streamed);
    try std.testing.expect(try decompressor.chunkDecompressor(T, gpa, &src, null) == null);

    const cut = random.uintLessThan(usize, file.len);
    if (standalone.decompress(T, gpa, file[0..cut], .limited(n), .{})) |nums| {
        gpa.free(nums);
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.InsufficientData, err);
}

fn expectCorrupt(comptime T: type, file: []const u8, n: usize) !void {
    if (standalone.decompress(T, gpa, file, .limited(n), .{})) |nums| {
        gpa.free(nums);
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.Corruption, err);
}

fn acceptable(err: anyerror) !void {
    switch (err) {
        error.Corruption, error.InsufficientData, error.OutputLimitExceeded => {},
        else => return err,
    }
}

/// A few bytes of the file changed, mostly in the metadata, or its end
/// moved: every way of reading it gives an error or numbers, never a crash.
fn damagedNeverCrash(comptime T: type, arena: Allocator, random: Random, file: []const u8, n: usize) !void {
    const bytes = try arena.alloc(u8, file.len + 64);
    @memcpy(bytes[0..file.len], file);
    random.bytes(bytes[file.len..]);
    var len = file.len;
    for (0..random.intRangeAtMost(usize, 1, 3)) |_| {
        if (len == 0) break;
        const at = if (random.uintLessThan(u8, 4) != 0) random.uintLessThan(usize, @min(len, 160)) else random.uintLessThan(usize, len);
        switch (random.uintLessThan(u8, 5)) {
            0, 1 => bytes[at] ^= @as(u8, 1) << random.int(u3),
            2 => bytes[at] = random.int(u8),
            3 => bytes[at] = if (random.boolean()) 0 else 0xff,
            else => len = if (random.boolean()) random.intRangeAtMost(usize, at, len) else @min(bytes.len, len + random.uintLessThan(usize, 64)),
        }
    }
    const limit = if (random.boolean()) n + 300 else random.intRangeAtMost(usize, 0, 5000);
    if (standalone.decompress(T, gpa, bytes[0..len], .limited(limit), .{})) |nums| {
        defer gpa.free(nums);
        try std.testing.expect(nums.len <= limit);
    } else |err| try acceptable(err);
    const dst = try arena.alloc(T, random.intRangeAtMost(usize, 0, 1500));
    if (standalone.decompressInto(T, gpa, bytes[0..len], dst, .{})) |progress| {
        try std.testing.expect(progress.n_processed <= dst.len);
    } else |err| try acceptable(err);
}

const LatentKind = enum { u8, u16, u32, u64 };

fn runCaseOf(kind: LatentKind, random: Random, options: Options) !void {
    switch (kind) {
        .u8 => try runCase(u8, random, options),
        .u16 => try runCase(u16, random, options),
        .u32 => try runCase(u32, random, options),
        .u64 => try runCase(u64, random, options),
    }
}

test "random valid metadata with random pages decodes as the bit-by-bit model says" {
    for (0..2000) |case| {
        var prng: Random.DefaultPrng = .init(case);
        runCaseOf(@fromBackingInt(@intCast(case % 4)), prng.random(), .{ .large = true, .damage = case % 5 == 0 }) catch |err| {
            std.debug.print("model case {d} failed\n", .{case});
            return err;
        };
    }
}

/// A `std.Random` whose bytes the fuzzer chooses. They are mixed with a
/// fixed stream, which leaves the fuzzer every bit to choose: once its input
/// runs out it gives zeros, and on zeros alone `uintLessThan` would retry
/// for ever.
const SmithRandom = struct {
    smith: *Smith,
    stream: Random.DefaultPrng = .init(0x6d6f64656c),

    fn fill(self: *SmithRandom, buf: []u8) void {
        self.smith.bytes(buf);
        var mix: [64]u8 = undefined;
        var start: usize = 0;
        while (start < buf.len) : (start += mix.len) {
            const part = buf[start..@min(buf.len, start + mix.len)];
            self.stream.random().bytes(mix[0..part.len]);
            for (part, mix[0..part.len]) |*byte, other| byte.* ^= other;
        }
    }

    fn random(self: *SmithRandom) Random {
        return .init(self, fill);
    }
};

fn fuzzModel(_: void, smith: *Smith) !void {
    const kind = smith.value(LatentKind);
    var source: SmithRandom = .{ .smith = smith };
    try runCaseOf(kind, source.random(), .{ .large = false, .damage = true });
}

test "fuzz: random valid metadata decodes as the bit-by-bit model says" {
    try std.testing.fuzz({}, fuzzModel, .{ .corpus = fuzz_tests.corpus });
}
