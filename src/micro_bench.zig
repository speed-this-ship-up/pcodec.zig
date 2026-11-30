//! Micro-benchmarks of the codec's hot kernels, for tuning them one at a
//! time: `zig build micro -Doptimize=ReleaseFast [-- <name filter> [rounds]]`.
//!
//! Each kernel runs on a batch of 256 elements, as it does inside the codec,
//! and the time per element is the best of several rounds. The outputs are
//! made to escape after every batch, so that no part of a kernel is
//! optimized away. More rounds than the default make a kernel run long
//! enough for a profiler. On a hybrid CPU pin the run to one kind of core
//! (`taskset -c 0 zig-out/bin/pcodec-micro`): the kernels behave differently
//! on performance and efficiency cores.

const std = @import("std");
const ans = @import("ans.zig");
const checksum = @import("checksum.zig");
const constants = @import("constants.zig");
const latent = @import("decompress/latent.zig");
const consecutive = @import("delta/consecutive.zig");
const conv1 = @import("delta/conv1.zig");
const lookback = @import("delta/lookback.zig");
const bin_meta = @import("meta/bin.zig");
const delta_meta = @import("meta/delta_encoding.zig");
const bin_optimization = @import("compress/bin_optimization.zig");
const histogram = @import("compress/histogram.zig");
const latent_compressor = @import("compress/latent_compressor.zig");
const sort_utils = @import("compress/sort_utils.zig");
const table_mod = @import("compress/table.zig");
const classic = @import("mode/classic.zig");
const float_mult = @import("mode/float_mult.zig");
const float_quant = @import("mode/float_quant.zig");
const int_mult = @import("mode/int_mult.zig");
const number = @import("number.zig");
const BitReader = @import("io/bit_reader.zig").BitReader;
const Io = std.Io;

const batch_n = constants.full_batch_n;
const batches_per_round = 4000;
const default_rounds = 7;

const Context = struct {
    io: Io,
    out: *Io.Writer,
    filter: ?[]const u8,
    rounds: usize,

    /// A generator of its own for every kernel, so that a kernel sees the
    /// same data whether it runs alone or after others.
    fn seeded(name: []const u8) std.Random.DefaultPrng {
        return .init(std.hash.Wyhash.hash(0x1c20, name));
    }

    fn wants(self: *const Context, name: []const u8) bool {
        const filter = self.filter orelse return true;
        return std.mem.indexOf(u8, name, filter) != null;
    }

    /// Times `batches_per_round` calls of `run` and reports nanoseconds per
    /// element.
    fn report(self: *const Context, name: []const u8, state: anytype, comptime run: fn (@TypeOf(state)) void) !void {
        return self.reportSized(name, state, run, batch_n);
    }

    /// Like `report`, for a `run` that handles `elements_per_run` elements.
    fn reportSized(self: *const Context, name: []const u8, state: anytype, comptime run: fn (@TypeOf(state)) void, elements_per_run: usize) !void {
        const runs_per_round = @max(1, batches_per_round * batch_n / elements_per_run);
        var best: u64 = std.math.maxInt(u64);
        for (0..self.rounds) |_| {
            const start = Io.Clock.now(.awake, self.io).nanoseconds;
            for (0..runs_per_round) |_| run(state);
            const elapsed: u64 = @intCast(Io.Clock.now(.awake, self.io).nanoseconds - start);
            best = @min(best, elapsed);
        }
        const per_element = @as(f64, @floatFromInt(best)) / @as(f64, @floatFromInt(runs_per_round * elements_per_run));
        try self.out.print("{s:<34} {d:>7.3} ns/element\n", .{ name, per_element });
        try self.out.flush();
    }
};

fn OffsetsState(comptime L: type) type {
    return struct {
        src: [batch_n * 8 + 64]u8,
        scratch: latent.Scratch,
        read: latent.OffsetRead,

        fn init(random: std.Random, width: u32) @This() {
            var state: @This() = .{ .src = undefined, .scratch = .{}, .read = .choose(width) };
            random.bytes(&state.src);
            for (&state.scratch.offset_bits, &state.scratch.offset_bits_csum, 0..) |*bits, *csum, i| {
                bits.* = @intCast(width);
                csum.* = @intCast(i * width);
            }
            return state;
        }

        fn run(state: *@This()) void {
            var reader: BitReader = .init(&state.src, state.src.len, 3);
            switch (state.read) {
                .none => {},
                inline else => |read| latent.readOffsets(L, read, &reader, &state.scratch, batch_n),
            }
            std.mem.doNotOptimizeAway(&state.scratch);
        }
    };
}

fn AnsState(comptime L: type) type {
    return struct {
        src: [batch_n * 2 + 64]u8,
        scratch: latent.Scratch = .{},
        nodes: []ans.Node(L),
        states: [4]u32 = @splat(0),

        fn run(state: *@This()) void {
            var reader: BitReader = .init(&state.src, state.src.len, 0);
            latent.decodeAnsFull(L, state.nodes, &state.states, &reader, &state.scratch);
            std.mem.doNotOptimizeAway(&state.scratch);
        }
    };
}

fn benchAns(comptime L: type, ctx: *const Context, gpa: std.mem.Allocator, name: []const u8) !void {
    if (!ctx.wants(name)) return;
    // 64 bins with weights of 1, 2, 4 and 8 in a table of 2^10 states.
    var weights: [64]u32 = undefined;
    var bins: [64]ans.DecoderBin(L) = undefined;
    var total: u32 = 0;
    for (&weights, &bins, 0..) |*weight, *bin, i| {
        weight.* = @as(u32, 1) << @intCast(i % 4);
        total += weight.*;
        bin.* = .{ .lower = @intCast(i), .offset_bits = @intCast(i % 5) };
    }
    weights[63] += 1024 - total;
    var spec = try ans.Spec.fromWeights(gpa, 10, &weights);
    defer spec.deinit(gpa);
    var state: AnsState(L) = .{ .src = undefined, .nodes = try ans.buildDecoder(L, gpa, &spec, &bins) };
    defer gpa.free(state.nodes);
    var prng = Context.seeded(name);
    prng.random().bytes(&state.src);
    try ctx.report(name, &state, AnsState(L).run);
}

fn JoinState(comptime T: type) type {
    const L = number.Latent(T);
    return struct {
        primary: [batch_n]L align(64),
        secondary: [batch_n]L align(64),
        dst: [batch_n]T align(64) = undefined,
        moments: [3]L = @splat(1),

        fn init(random: std.Random, primary_bits: u32, secondary_bits: u32) @This() {
            var state: @This() = .{ .primary = undefined, .secondary = undefined };
            for (&state.primary, &state.secondary) |*p, *s| {
                p.* = number.mid(L) +% (random.int(L) >> @intCast(@bitSizeOf(L) - primary_bits));
                s.* = number.mid(L) +% (random.int(L) >> @intCast(@bitSizeOf(L) - secondary_bits));
            }
            return state;
        }

        fn classicJoin(state: *@This()) void {
            classic.join(T, &state.primary, &state.dst);
            std.mem.doNotOptimizeAway(&state.dst);
        }

        fn intMultJoin(state: *@This()) void {
            int_mult.join(T, 100, &state.primary, &state.secondary, &state.dst);
            std.mem.doNotOptimizeAway(&state.dst);
        }

        fn floatMultJoin(state: *@This()) void {
            float_mult.join(T, 0.01, &state.primary, &state.secondary, &state.dst);
            std.mem.doNotOptimizeAway(&state.dst);
        }

        fn floatQuantJoin(state: *@This()) void {
            float_quant.join(T, 8, &state.primary, &state.secondary, &state.dst);
            std.mem.doNotOptimizeAway(&state.dst);
        }

        fn consecutive1(state: *@This()) void {
            consecutive.decodeInPlace(L, state.moments[0..1], &state.primary);
            std.mem.doNotOptimizeAway(&state.primary);
        }

        fn consecutive3(state: *@This()) void {
            consecutive.decodeInPlace(L, &state.moments, &state.primary);
            std.mem.doNotOptimizeAway(&state.primary);
        }
    };
}

/// One pass of the histogram's quicksort over a slice of random latents.
fn PartitionState(comptime L: type, comptime n: usize) type {
    return struct {
        source: [n]L,
        work: [n]L,
        pivot: L,

        fn init(random: std.Random) @This() {
            var state: @This() = undefined;
            random.bytes(std.mem.sliceAsBytes(&state.source));
            state.pivot = sort_utils.choosePivot(L, &state.source);
            return state;
        }

        /// The copy that undoes the previous pass is part of what is timed.
        fn run(state: *@This()) void {
            state.work = state.source;
            const result = sort_utils.partition(L, &state.work, state.pivot);
            std.mem.doNotOptimizeAway(result.left_n);
            std.mem.doNotOptimizeAway(&state.work);
        }

        fn copyOnly(state: *@This()) void {
            state.work = state.source;
            std.mem.doNotOptimizeAway(&state.work);
        }
    };
}

fn BinarySearchState(comptime L: type, comptime n_bins: usize) type {
    return struct {
        table: table_mod.CompressionTable(L),
        latents: [batch_n]L align(64),
        out: [batch_n]u16 align(64) = undefined,
        infos: [n_bins]bin_optimization.BinCompressionInfo(L),

        fn init(gpa: std.mem.Allocator, random: std.Random) !*@This() {
            const self = try gpa.create(@This());
            errdefer gpa.destroy(self);
            const span: u64 = (@as(u64, 1) << (@bitSizeOf(L) - 1)) / n_bins;
            for (&self.infos, 0..) |*info, i| {
                const lower: L = @intCast(i * span);
                const upper: L = if (i + 1 == n_bins) std.math.maxInt(L) else @intCast((i + 1) * span - 1);
                info.* = .{ .weight = 1, .lower = lower, .upper = upper, .offset_bits = 4, .symbol = @intCast(i) };
            }
            self.table = try table_mod.CompressionTable(L).init(gpa, &self.infos);
            for (&self.latents) |*v| v.* = random.int(L);
            return self;
        }

        fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
            self.table.deinit(gpa);
            gpa.destroy(self);
        }

        fn run(state: *@This()) void {
            state.table.binarySearchU16(&state.latents, &state.out);
            std.mem.doNotOptimizeAway(&state.out);
        }
    };
}

fn CrcState(comptime len: usize) type {
    return struct {
        buf: [len]u8 align(64),

        fn init(gpa: std.mem.Allocator, random: std.Random) !*@This() {
            const self = try gpa.create(@This());
            random.bytes(&self.buf);
            return self;
        }

        fn run(state: *@This()) void {
            std.mem.doNotOptimizeAway(checksum.Crc32c.hash(&state.buf));
        }
    };
}

fn EncodeAnsState(comptime L: type) type {
    _ = L;
    return struct {
        encoder: ans.Encoder,
        syms: [batch_n]u16 align(64),
        words: [batch_n / 4]u64 align(64) = undefined,
        widths: [batch_n / 4]u8 align(64) = undefined,
        states: [constants.ans_interleaving]constants.AnsState = undefined,

        fn run(state: *@This()) void {
            @memset(&state.states, state.encoder.defaultState());
            const tail = latent_compressor.encodeAnsPacked(&state.encoder, &state.syms, &state.words, &state.widths, &state.states);
            std.mem.doNotOptimizeAway(&state.words);
            std.mem.doNotOptimizeAway(&state.widths);
            std.mem.doNotOptimizeAway(&state.states);
            std.mem.doNotOptimizeAway(tail);
        }
    };
}

fn benchEncodeAns(comptime L: type, ctx: *const Context, gpa: std.mem.Allocator, name: []const u8) !void {
    if (!ctx.wants(name)) return;
    var weights: [64]u32 = undefined;
    var total: u32 = 0;
    for (&weights, 0..) |*w, i| {
        w.* = @as(u32, 1) << @intCast(i % 4);
        total += w.*;
    }
    weights[63] += 1024 - total;
    var encoder = try ans.Encoder.initFromWeights(gpa, gpa, 10, &weights);
    defer encoder.deinit(gpa);
    var state: EncodeAnsState(L) = .{ .encoder = encoder, .syms = undefined };
    var prng = Context.seeded(name);
    for (&state.syms) |*s| s.* = @intCast(prng.random().uintLessThan(u32, 64));
    try ctx.report(name, &state, EncodeAnsState(L).run);
}

fn SolvePartitionState(comptime L: type, comptime n_bins: usize) type {
    const lanes = bin_optimization.cost_lanes;
    const LowerT = if (L == u64) u64 else u32;
    return struct {
        bins: [n_bins]histogram.HistogramBin(L),
        c_counts: [n_bins + 1 + lanes]u32,
        lowers: [n_bins + lanes]LowerT,
        best_costs: [n_bins + 1 + lanes]f32,
        best_firsts: [n_bins]u16,
        meta_cost: f32,
        total_log2: f32,

        fn init(gpa: std.mem.Allocator, random: std.Random) !*@This() {
            const self = try gpa.create(@This());
            @memset(&self.c_counts, 0);
            @memset(&self.lowers, 0);
            @memset(&self.best_costs, 0.0);
            const span: u64 = (@as(u64, 1) << (@bitSizeOf(L) - 2)) / n_bins;
            for (&self.bins, 0..) |*b, i| {
                const lo: L = @intCast(i * span);
                b.* = .{ .count = 16 + random.uintLessThan(usize, 500), .lower = lo, .upper = lo + @as(L, @intCast(span / 2)) };
                self.c_counts[i + 1] = self.c_counts[i] + @as(u32, @intCast(b.count));
                self.lowers[i] = lo;
            }
            self.meta_cost = @floatFromInt(bin_meta.Bin(L).exactBitSize(10));
            self.total_log2 = bin_optimization.log2Approx(@floatFromInt(self.c_counts[n_bins]));
            return self;
        }

        fn run(state: *@This()) void {
            const c = bin_optimization.solvePartitioning(L, &state.bins, &state.c_counts, &state.lowers, state.meta_cost, state.total_log2, &state.best_costs, &state.best_firsts);
            std.mem.doNotOptimizeAway(c);
            std.mem.doNotOptimizeAway(&state.best_firsts);
        }
    };
}

fn LookbackState(comptime L: type, comptime n: usize) type {
    return struct {
        gpa: std.mem.Allocator,
        latents: [n]L align(64),
        ws: lookback.Workspace = .{},
        config: delta_meta.LookbackConfig = lookback.chooseConfig(n),

        fn init(gpa: std.mem.Allocator, random: std.Random) !*@This() {
            const self = try gpa.create(@This());
            self.gpa = gpa;
            self.ws = .{};
            self.config = lookback.chooseConfig(n);
            for (&self.latents, 0..) |*v, i| {
                const base = (i % 17) *% 1000003;
                v.* = @truncate(base +% random.uintLessThan(u32, 32));
            }
            return self;
        }

        fn deinit(self: *@This()) void {
            self.ws.deinit(self.gpa);
            self.gpa.destroy(self);
        }

        fn run(state: *@This()) void {
            const lbs = lookback.chooseLookbacksWith(L, state.gpa, state.gpa, &state.ws, state.config, &state.latents) catch unreachable;
            defer state.gpa.free(lbs);
            std.mem.doNotOptimizeAway(lbs.ptr);
        }
    };
}

fn SplitState(comptime T: type) type {
    const L = number.Latent(T);
    return struct {
        nums: [batch_n]T align(64),
        primary: [batch_n]L align(64) = undefined,
        secondary: [batch_n]L align(64) = undefined,
        fcfg: if (@typeInfo(T) == .float) float_mult.Config(T) else void,

        fn init(random: std.Random) @This() {
            var self: @This() = .{
                .nums = undefined,
                .fcfg = if (@typeInfo(T) == .float) float_mult.Config(T).fromBase(0.01) else {},
            };
            for (&self.nums) |*v| {
                v.* = if (@typeInfo(T) == .float)
                    @floatFromInt(@as(i32, @intCast(random.uintLessThan(u32, 200_000))) - 100_000)
                else
                    random.int(T);
                if (@typeInfo(T) == .float) v.* *= 0.01;
            }
            return self;
        }

        fn splitIntMult(state: *@This()) void {
            int_mult.split(T, &state.nums, 100, &state.primary, &state.secondary);
            std.mem.doNotOptimizeAway(&state.primary);
            std.mem.doNotOptimizeAway(&state.secondary);
        }

        fn splitFloatMult(state: *@This()) void {
            float_mult.split(T, &state.nums, state.fcfg, &state.primary, &state.secondary);
            std.mem.doNotOptimizeAway(&state.primary);
            std.mem.doNotOptimizeAway(&state.secondary);
        }
    };
}

fn Conv1EncodeState(comptime L: type, comptime n: usize) type {
    return struct {
        source: [n]L align(64),
        work: [n]L align(64) = undefined,
        state_buf: [6]L = undefined,
        cfg: delta_meta.Conv1Config = .{ .quantization = 10, .bias = 0, .order = 6 },

        fn init(random: std.Random) @This() {
            var self: @This() = .{ .source = undefined };
            self.cfg.weights[0..6].* = .{ 600, -250, 120, -40, 20, -10 };
            for (&self.source) |*v| v.* = number.mid(L) +% (random.int(L) & 0x0FFF);
            return self;
        }

        fn run(state: *@This()) void {
            state.work = state.source;
            conv1.encodeInPlace(L, &state.cfg, &state.work, &state.state_buf);
            std.mem.doNotOptimizeAway(&state.work);
            std.mem.doNotOptimizeAway(&state.state_buf);
        }
    };
}

/// Keeps the core busy for a moment: the first kernel would otherwise be
/// timed while the processor is still raising its clock.
fn warmUp(io: Io) void {
    const warm_up_ns = 200 * std.time.ns_per_ms;
    const start = Io.Clock.now(.awake, io).nanoseconds;
    var x: u64 = 1;
    while (Io.Clock.now(.awake, io).nanoseconds - start < warm_up_ns) {
        for (0..10_000) |_| x = x *% 6364136223846793005 +% 1442695040888963407;
        std.mem.doNotOptimizeAway(x);
    }
}

pub fn main(init: std.process.Init) !void {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [1024]u8 = undefined;
    var stdout = Io.File.stdout().writer(init.io, &buffer);
    const rounds = if (argv.len > 2) try std.fmt.parseInt(usize, argv[2], 10) else default_rounds;
    const ctx: Context = .{ .io = init.io, .out = &stdout.interface, .filter = if (argv.len > 1) argv[1] else null, .rounds = @max(rounds, 1) };
    warmUp(init.io);

    inline for (.{ .{ u8, 5 }, .{ u16, 12 }, .{ u32, 12 }, .{ u32, 25 }, .{ u32, 32 }, .{ u64, 12 }, .{ u64, 40 }, .{ u64, 57 }, .{ u64, 64 } }) |case| {
        const name = std.fmt.comptimePrint("read_offsets {s} {d} bits", .{ @typeName(case[0]), case[1] });
        if (ctx.wants(name)) {
            var prng = Context.seeded(name);
            var state = OffsetsState(case[0]).init(prng.random(), case[1]);
            try ctx.report(name, &state, OffsetsState(case[0]).run);
        }
    }
    inline for (.{ u8, u16, u32, u64 }) |L| try benchAns(L, &ctx, init.gpa, "decode_ans " ++ @typeName(L));
    inline for (.{ .{ u16, 4096 }, .{ u32, 256 }, .{ u32, 4096 }, .{ u64, 256 }, .{ u64, 4096 }, .{ u64, 65536 } }) |case| {
        const S = PartitionState(case[0], case[1]);
        const name = std.fmt.comptimePrint("partition {s} x{d}", .{ @typeName(case[0]), case[1] });
        if (ctx.wants(name)) {
            const state = try init.gpa.create(S);
            defer init.gpa.destroy(state);
            var prng = Context.seeded(name);
            state.* = S.init(prng.random());
            try ctx.reportSized(name, state, S.run, case[1]);
            try ctx.reportSized(name ++ " (copy alone)", state, S.copyOnly, case[1]);
        }
    }
    inline for (.{ u8, i16, u32, i64, f32, f64 }) |T| {
        const S = JoinState(T);
        const t = @typeName(T);
        var prng = Context.seeded("join " ++ t);
        var state = S.init(prng.random(), @min(@bitSizeOf(T), 20), @min(@bitSizeOf(T), 4));
        // The delta kernels decode in place: they get latents of their own
        // and leave those of the joins as they were made.
        var delta_state = state;
        if (ctx.wants("delta consecutive1 " ++ t)) try ctx.report("delta consecutive1 " ++ t, &delta_state, S.consecutive1);
        if (ctx.wants("delta consecutive3 " ++ t)) try ctx.report("delta consecutive3 " ++ t, &delta_state, S.consecutive3);
        if (ctx.wants("join classic " ++ t)) try ctx.report("join classic " ++ t, &state, S.classicJoin);
        if (@typeInfo(T) == .float) {
            if (ctx.wants("join float_mult " ++ t)) try ctx.report("join float_mult " ++ t, &state, S.floatMultJoin);
            if (ctx.wants("join float_quant " ++ t)) try ctx.report("join float_quant " ++ t, &state, S.floatQuantJoin);
        } else if (ctx.wants("join int_mult " ++ t)) try ctx.report("join int_mult " ++ t, &state, S.intMultJoin);
    }

    inline for (.{ .{ u16, 512 }, .{ u32, 512 }, .{ u64, 512 } }) |case| {
        const name = std.fmt.comptimePrint("binary_search {s} {d}", .{ @typeName(case[0]), case[1] });
        if (ctx.wants(name)) {
            const S = BinarySearchState(case[0], case[1]);
            var prng = Context.seeded(name);
            const state = try S.init(init.gpa, prng.random());
            defer state.deinit(init.gpa);
            try ctx.report(name, state, S.run);
        }
    }
    inline for (.{ 256, 4096, 65536 }) |len| {
        const name = std.fmt.comptimePrint("crc32c {d}", .{len});
        if (ctx.wants(name)) {
            const S = CrcState(len);
            var prng = Context.seeded(name);
            const state = try S.init(init.gpa, prng.random());
            defer init.gpa.destroy(state);
            try ctx.reportSized(name, state, S.run, len);
        }
    }
    inline for (.{ u8, u16, u32, u64 }) |L| try benchEncodeAns(L, &ctx, init.gpa, "encode_ans " ++ @typeName(L));
    inline for (.{ .{ u32, 256 }, .{ u64, 256 }, .{ u32, 512 } }) |case| {
        const name = std.fmt.comptimePrint("solve_partition {s} {d}", .{ @typeName(case[0]), case[1] });
        if (ctx.wants(name)) {
            const S = SolvePartitionState(case[0], case[1]);
            var prng = Context.seeded(name);
            const state = try S.init(init.gpa, prng.random());
            defer init.gpa.destroy(state);
            try ctx.reportSized(name, state, S.run, case[1]);
        }
    }
    inline for (.{ u32, u64 }) |L| {
        const name = "lookback " ++ @typeName(L);
        if (ctx.wants(name)) {
            const S = LookbackState(L, 1024);
            var prng = Context.seeded(name);
            const state = try S.init(init.gpa, prng.random());
            defer state.deinit();
            try ctx.reportSized(name, state, S.run, 1024);
        }
    }
    inline for (.{ u8, u32, u64 }) |T| {
        const name = "split int_mult " ++ @typeName(T);
        if (ctx.wants(name)) {
            const S = SplitState(T);
            var prng = Context.seeded(name);
            var state = S.init(prng.random());
            try ctx.report(name, &state, S.splitIntMult);
        }
    }
    inline for (.{ f32, f64 }) |T| {
        const name = "split float_mult " ++ @typeName(T);
        if (ctx.wants(name)) {
            const S = SplitState(T);
            var prng = Context.seeded(name);
            var state = S.init(prng.random());
            try ctx.report(name, &state, S.splitFloatMult);
        }
    }
    inline for (.{ i16, i32 }) |T| {
        const L = number.Latent(T);
        const name = "conv1 encode " ++ @typeName(T);
        if (ctx.wants(name)) {
            const S = Conv1EncodeState(L, 512);
            var prng = Context.seeded(name);
            var state = S.init(prng.random());
            try ctx.reportSized(name, &state, S.run, 512);
        }
    }
}
