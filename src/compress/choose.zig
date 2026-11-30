//! The compressor's decisions: which mode splits the numbers into latents,
//! and which delta encoding follows. Automatic choices are made on samples.
//!
//! A decision can be taken over by a later chunk of the same data: `decide`
//! with a hint keeps the hinted delta encoding where the chunk chose the
//! same mode, the encoding costs within 2 % per number of what it cost
//! where it was made, and neither neighbour of it costs less. Choosing the
//! delta encoding afresh takes 6 to 25 % of the time of a chunk at the
//! default level, the lookback trial the most. The mode is chosen afresh
//! for every chunk: amounts in cents cost about as much per number in the
//! classic mode as normal noise does, and a classic mode taken over from
//! the noise cost them a quarter of their size.

const std = @import("std");
const Allocator = std.mem.Allocator;
const constants = @import("../constants.zig");
const number = @import("../number.zig");
const bin_meta = @import("../meta/bin.zig");
const chunk_meta = @import("../meta/chunk_meta.zig");
const delta_meta = @import("../meta/delta_encoding.zig");
const dyn = @import("../meta/dyn.zig");
const sampling = @import("sampling.zig");
const train = @import("train.zig");
const classic = @import("../mode/classic.zig");
const dict = @import("../mode/dict.zig");
const float_mult = @import("../mode/float_mult.zig");
const float_quant = @import("../mode/float_quant.zig");
const int_mult = @import("../mode/int_mult.zig");
const consecutive = @import("../delta/consecutive.zig");
const center = @import("../delta/center.zig");
const conv1 = @import("../delta/conv1.zig");
const grid = @import("../delta/grid.zig");
const lookback = @import("../delta/lookback.zig");
const ChunkConfig = @import("../chunk_config.zig").ChunkConfig;
const Mode = @import("../meta/mode.zig").Mode;
const SplitLatents = @import("chunk_compressor.zig").SplitLatents;
const Bitlen = constants.Bitlen;
const DeltaEncoding = delta_meta.DeltaEncoding;
const DynLatents = dyn.DynLatents;

const log = std.log.scoped(.pcodec);

/// A hinted decision is kept while its estimated cost per number stays
/// within this share of the cost it had where it was made, either way: a
/// chunk that costs much less with it is likely of other data too, for
/// which another decision may be much better.
const carried_tolerance: f32 = 0.02;

fn withinTolerance(cost: f32, carried: f32) bool {
    return @abs(cost - carried) <= carried * carried_tolerance;
}

/// Lookback must save at least this many bytes per number over the best
/// alternative: it decompresses more slowly.
const lookback_required_byte_savings_per_n: f32 = 0.25;

/// Splits the numbers in classic mode. Allocates from `a`.
pub fn splitClassic(comptime T: type, a: Allocator, nums: []const T) Allocator.Error!SplitLatents {
    const L = number.Latent(T);
    const primary = try a.alloc(L, nums.len);
    classic.split(T, nums, primary);
    return .{ .mode = .classic, .primary = .init(L, primary) };
}

/// Chooses the mode the config asks for and splits the numbers into latents.
/// The config must have been validated for `T`. The result is allocated
/// from `a`; `gpa` serves the temporaries.
pub noinline fn chooseModeAndSplit(comptime T: type, a: Allocator, gpa: Allocator, nums: []const T, config: *const ChunkConfig) Allocator.Error!SplitLatents {
    const L = number.Latent(T);
    if (config.mode_spec == .try_dict) {
        const built = try dict.buildInto(T, a, gpa, nums);
        return .{ .mode = .{ .dict = .init(L, built.dict) }, .primary = .init(u32, built.indices) };
    }
    return splitBy(T, a, nums, try choosePlan(T, gpa, nums, config));
}

noinline fn choosePlan(comptime T: type, gpa: Allocator, nums: []const T, config: *const ChunkConfig) Allocator.Error!Plan(T) {
    return if (@typeInfo(T) == .float) planFloat(T, gpa, nums, config) else planInt(T, gpa, nums, config);
}

/// Splits the numbers as `plan` says. Allocates from `a`.
noinline fn splitBy(comptime T: type, a: Allocator, nums: []const T, plan: Plan(T)) Allocator.Error!SplitLatents {
    const L = number.Latent(T);
    if (plan == .classic) return splitClassic(T, a, nums);
    const primary = try a.alloc(L, nums.len);
    const secondary = try a.alloc(L, nums.len);
    const mode: Mode = switch (plan) {
        .classic => unreachable,
        .int_mult => |base| blk: {
            if (@typeInfo(T) == .float) unreachable;
            int_mult.split(T, nums, base, primary, secondary);
            break :blk .{ .int_mult = .init(L, base) };
        },
        .float_mult => |mult_config| blk: {
            if (@typeInfo(T) != .float) unreachable;
            float_mult.split(T, nums, mult_config, primary, secondary);
            break :blk .{ .float_mult = .init(L, number.toLatentOrdered(T, mult_config.base)) };
        },
        .float_quant => |k| blk: {
            if (@typeInfo(T) != .float) unreachable;
            float_quant.split(T, nums, k, primary, secondary);
            break :blk .{ .float_quant = k };
        },
    };
    return .{ .mode = mode, .primary = .init(L, primary), .secondary = .init(L, secondary) };
}

/// What a chunk decided, for later chunks of the same data to take over:
/// the plan of the mode, the delta encoding, and their estimated cost in
/// bytes per number on a sample of the chunk.
pub fn Decision(comptime T: type) type {
    return struct {
        plan: Plan(T),
        delta: DeltaEncoding,
        cost: f32,
    };
}

pub fn Decided(comptime T: type) type {
    return struct {
        split: SplitLatents,
        delta: DeltaEncoding,
        /// What other chunks may take over; null where nothing is worth
        /// taking over, or nothing could be estimated.
        decision: ?Decision(T),
    };
}

/// Chooses the mode and the delta encoding and splits the numbers, as
/// `chooseModeAndSplit` and `chooseDeltaEncoding` do, but keeps the delta
/// encoding of `hint` where that holds up (see the top of the file).
pub fn decide(comptime T: type, a: Allocator, gpa: Allocator, nums: []const T, config: *const ChunkConfig, bins_log: Bitlen, hint: ?Decision(T)) Allocator.Error!Decided(T) {
    return decideWith(T, a, gpa, nums, config, bins_log, hint, false, true);
}

/// `decide` that borrows `nums` without copying when `T` is unsigned and
/// the chunk ends up using `classic` mode with `no_op` delta, and skips
/// computing `Decision` (including secondary sampling/training) when
/// `want_decision` is false.
pub noinline fn decideWith(
    comptime T: type,
    a: Allocator,
    gpa: Allocator,
    nums: []const T,
    config: *const ChunkConfig,
    bins_log: Bitlen,
    hint: ?Decision(T),
    borrow_nums: bool,
    want_decision: bool,
) Allocator.Error!Decided(T) {
    const L = number.Latent(T);
    const is_unsigned = @typeInfo(T) == .int and @typeInfo(T).int.signedness == .unsigned;
    const can_borrow = borrow_nums and is_unsigned;
    if (config.mode_spec == .try_dict) {
        const split = try chooseModeAndSplit(T, a, gpa, nums, config);
        return .{ .split = split, .delta = try chooseDeltaEncoding(gpa, &split, config, bins_log), .decision = null };
    }
    const plan = try choosePlan(T, gpa, nums, config);
    if (config.delta_spec != .auto) {
        if (plan == .classic and is_unsigned) {
            const delta = try chooseDeltaEncodingFor(L, gpa, nums, config, bins_log);
            const split: SplitLatents = if (delta == .no_op and can_borrow)
                .{ .mode = .classic, .primary = .init(L, @constCast(nums)), .owns_primary = false }
            else
                try splitClassic(T, a, nums);
            return .{ .split = split, .delta = delta, .decision = null };
        }
        const split = try splitBy(T, a, nums, plan);
        return .{ .split = split, .delta = try chooseDeltaEncoding(gpa, &split, config, bins_log), .decision = null };
    }

    // Defer classic conversion for all types until delta encoding is chosen:
    // sampling transforms only ~2.5% of the chunk up front, and `primary` is
    // then materialized warm in cache immediately before `deltaEncodePages`.
    const lazy_classic = plan == .classic;
    var split: ?SplitLatents = if (lazy_classic) null else try splitBy(T, a, nums, plan);
    const secondary_const: ?[]const L = if (split) |s| if (s.secondary) |sec| sec.get(L) else null else null;

    const sample: []L = if (lazy_classic) blk: {
        if (is_unsigned) {
            break :blk try sampling.chooseDeltaSample(L, gpa, nums) orelse {
                const final_split: SplitLatents = if (can_borrow)
                    .{ .mode = .classic, .primary = .init(L, @constCast(nums)), .owns_primary = false }
                else
                    try splitClassic(T, a, nums);
                return .{ .split = final_split, .delta = .no_op, .decision = null };
            };
        }
        const raw_sample = try sampling.chooseDeltaSample(T, gpa, nums) orelse {
            return .{ .split = try splitClassic(T, a, nums), .delta = .no_op, .decision = null };
        };
        defer gpa.free(raw_sample);
        const converted = try gpa.alloc(L, raw_sample.len);
        classic.split(T, raw_sample, converted);
        break :blk converted;
    } else try sampling.chooseDeltaSample(L, gpa, split.?.primary.get(L)) orelse {
        return .{ .split = split.?, .delta = .no_op, .decision = null };
    };
    defer gpa.free(sample);
    const resolved = try resolveDeltaFor(
        L,
        gpa,
        sample,
        secondary_const,
        nums.len,
        bins_log,
        if (hint) |carried| if (std.meta.eql(plan, carried.plan)) .{ .delta = carried.delta, .cost = carried.cost } else null else null,
        hint != null,
        want_decision,
    );
    const decision: ?Decision(T) = if (want_decision) .{ .plan = plan, .delta = resolved.delta, .cost = resolved.cost } else null;
    const final_split = split orelse if (resolved.delta == .no_op and can_borrow)
        SplitLatents{ .mode = .classic, .primary = .init(L, @constCast(nums)), .owns_primary = false }
    else
        try splitClassic(T, a, nums);
    return .{ .split = final_split, .delta = resolved.delta, .decision = decision };
}

const HintedDelta = struct {
    delta: DeltaEncoding,
    cost: f32,
};

/// Evaluates an optional hinted delta or chooses the automatic delta encoding
/// on `sample`. Parameterized only by latent type `L` (4 instantiations
/// instead of 11 number types).
noinline fn resolveDeltaFor(
    comptime L: type,
    gpa: Allocator,
    sample: []const L,
    secondary_const: ?[]const L,
    total_n: usize,
    bins_log: Bitlen,
    matched_hint: ?HintedDelta,
    had_hint: bool,
    want_decision: bool,
) Allocator.Error!HintedDelta {
    const work_buf = try gpa.alloc(L, sample.len);
    defer gpa.free(work_buf);
    var sec_bytes_cache: ?usize = null;

    if (matched_hint) |carried| {
        const own_bytes = try estimateSizeWith(L, gpa, sample, work_buf, forLength(carried.delta, sample.len), bins_log);
        const sec_bytes = try cachedSecondaryNoOpBytes(L, gpa, secondary_const, bins_log, work_buf, &sec_bytes_cache);
        const cost = @as(f32, @floatFromInt(own_bytes + sec_bytes)) / @as(f32, @floatFromInt(sample.len));
        if (withinTolerance(cost, carried.cost)) {
            const lookback_penalty = lookback_required_byte_savings_per_n * @as(f32, @floatFromInt(sample.len));
            const own_price = @as(f32, @floatFromInt(own_bytes)) + (if (carried.delta == .lookback) lookback_penalty else 0.0);
            var holds = true;
            for (neighbours(carried.delta)) |maybe| {
                const neighbour = maybe orelse continue;
                if (try priceOnWith(L, gpa, sample, work_buf, neighbour, bins_log, lookback_penalty) < own_price) {
                    holds = false;
                    break;
                }
            }
            if (holds) {
                return .{ .delta = forLength(carried.delta, total_n), .cost = carried.cost };
            }
        }
    }
    if (had_hint) log.debug("chunk of {d}: the delta encoding of an earlier chunk does not hold, deciding afresh", .{total_n});

    const auto = try chooseAutoDeltaWith(L, gpa, sample, work_buf, total_n, bins_log);
    const cost: f32 = if (want_decision) blk: {
        const sec_bytes = try cachedSecondaryNoOpBytes(L, gpa, secondary_const, bins_log, work_buf, &sec_bytes_cache);
        break :blk @as(f32, @floatFromInt(auto.primary_bytes + sec_bytes)) / @as(f32, @floatFromInt(sample.len));
    } else 0.0;
    return .{ .delta = auto.delta, .cost = cost };
}

fn cachedSecondaryNoOpBytes(comptime L: type, gpa: Allocator, secondary: ?[]const L, bins_log: Bitlen, work_buf: []L, cache: *?usize) Allocator.Error!usize {
    if (cache.*) |bytes| return bytes;
    const sec = secondary orelse {
        cache.* = 0;
        return 0;
    };
    const sec_sample = (try sampling.chooseDeltaSample(L, gpa, sec)).?;
    defer gpa.free(sec_sample);
    @memcpy(work_buf[0..sec_sample.len], sec_sample);
    const bytes = try estimateSizeNoOpBuf(L, gpa, work_buf[0..sec_sample.len], 0, bins_log);
    cache.* = bytes;
    return bytes;
}

/// What `chooseAutoDeltaEncoding` weighs `delta` at on `sample`.
fn priceOnWith(comptime L: type, gpa: Allocator, sample: []const L, work_buf: []L, delta: DeltaEncoding, bins_log: Bitlen, lookback_penalty: f32) Allocator.Error!f32 {
    const bytes: f32 = @floatFromInt(try estimateSizeWith(L, gpa, sample, work_buf, forLength(delta, sample.len), bins_log));
    return if (delta == .lookback) bytes + lookback_penalty else bytes;
}

fn neighbours(delta: DeltaEncoding) [2]?DeltaEncoding {
    return switch (delta) {
        .no_op => .{ .{ .consecutive = .{ .order = 1 } }, null },
        .consecutive => |c| .{
            if (c.order == 1) .no_op else .{ .consecutive = .{ .order = c.order - 1 } },
            if (c.order < constants.max_consecutive_delta_order) .{ .consecutive = .{ .order = c.order + 1 } } else null,
        },
        .lookback => .{ .no_op, null },
        .conv1, .grid => .{ null, null },
    };
}

/// `delta` for `n` latents: a lookback window follows the count.
fn forLength(delta: DeltaEncoding, n: usize) DeltaEncoding {
    return switch (delta) {
        .lookback => |carried| .{ .lookback = .{ .config = lookback.chooseConfig(n), .secondary_uses_delta = carried.secondary_uses_delta } },
        else => delta,
    };
}

/// How the numbers will be split; carries what the mode alone does not,
/// such as the reciprocal of a float base.
fn Plan(comptime T: type) type {
    const is_float = @typeInfo(T) == .float;
    return union(enum) {
        classic,
        int_mult: number.Latent(T),
        float_mult: if (is_float) float_mult.Config(T) else void,
        float_quant: Bitlen,
    };
}

noinline fn planInt(comptime T: type, gpa: Allocator, nums: []const T, config: *const ChunkConfig) Allocator.Error!Plan(T) {
    return switch (config.mode_spec) {
        // IntMult is only proposed when it is already known to pay off.
        .auto => if (try int_mult.chooseBase(T, gpa, nums)) |base| .{ .int_mult = base } else .classic,
        .classic => .classic,
        .try_int_mult => |base| .{ .int_mult = @intCast(base) },
        .try_dict, .try_float_mult, .try_float_quant => unreachable, // handled earlier or rejected by validate
    };
}

noinline fn planFloat(comptime F: type, gpa: Allocator, nums: []const F, config: *const ChunkConfig) Allocator.Error!Plan(F) {
    switch (config.mode_spec) {
        .classic => return .classic,
        .try_float_mult => |base| return .{ .float_mult = .fromRequestedBase(@floatCast(base)) },
        .try_float_quant => |k| return .{ .float_quant = k },
        .try_dict, .try_int_mult => unreachable, // handled earlier or rejected by validate
        .auto => {},
    }
    const sample = try sampling.chooseModeSample(F, F, gpa, nums, float_mult.filterSample(F)) orelse return .classic;
    defer gpa.free(sample);
    var tally: sampling.TallyScratch = .{};
    defer tally.deinit(gpa);
    // The bid that saves the most bits wins; classic bids zero, and of equal
    // bids the later one is taken.
    var plan: Plan(F) = .classic;
    var best_saved: f64 = 0.0;
    if (try float_mult.computeBidWithScratch(F, gpa, &tally, sample)) |bid| {
        if (bid.bits_saved_per_num >= best_saved) {
            plan = .{ .float_mult = bid.config };
            best_saved = bid.bits_saved_per_num;
        }
    }
    if (try float_quant.computeBidWithScratch(F, gpa, &tally, sample)) |bid| {
        if (bid.bits_saved_per_num >= best_saved) plan = .{ .float_quant = bid.k };
    }
    return plan;
}

/// Chooses the delta encoding the config asks for. The config must have been
/// validated.
pub fn chooseDeltaEncoding(gpa: Allocator, split: *const SplitLatents, config: *const ChunkConfig, bins_log: Bitlen) Allocator.Error!DeltaEncoding {
    switch (split.primary) {
        inline else => |latents, tag| return chooseDeltaEncodingFor(tag.Type(), gpa, latents, config, bins_log),
    }
}

noinline fn chooseDeltaEncodingFor(comptime L: type, gpa: Allocator, latents: []const L, config: *const ChunkConfig, bins_log: Bitlen) Allocator.Error!DeltaEncoding {
    const n = latents.len;
    switch (config.delta_spec) {
        .auto => return chooseAutoDeltaEncoding(gpa, .init(L, @constCast(latents)), bins_log),
        .no_op => return .no_op,
        .try_consecutive => |order| return if (order == 0) .no_op else .{ .consecutive = .{ .order = @intCast(order) } },
        .try_lookback => return .{ .lookback = .{ .config = lookback.chooseConfig(n) } },
        .try_conv1 => |order| return if (order == 0) .no_op else chooseConv1For(L, gpa, order, latents),
        .try_grid => |spec| {
            const predictor = spec.predictor orelse grid.choosePredictor(L, spec.row_len, spec.stride, latents);
            return .{ .grid = .{ .config = .{ .row_len = spec.row_len, .stride = spec.stride, .predictor = predictor } } };
        },
    }
}

/// The weights are fit on the whole chunk; a fit that is unusable falls back
/// to no delta encoding.
noinline fn chooseConv1For(comptime L: type, gpa: Allocator, order: usize, latents: []const L) Allocator.Error!DeltaEncoding {
    const tag = comptime number.LatentType.of(L);
    if (comptime tag == .u64) unreachable; // rejected by ChunkConfig.validate
    const config = try conv1.chooseConfig(L, gpa, order, latents) orelse return .no_op;
    if (chunk_meta.validateConv1(tag, config)) |reason| {
        log.debug("conv1 fit rejected ({t}), using no delta encoding", .{reason});
        return .no_op;
    }
    return .{ .conv1 = config };
}

const AutoDelta = struct {
    delta: DeltaEncoding,
    primary_bytes: usize,
};

/// Tries no delta, lookback and consecutive orders 1 to 7 on a sample and
/// returns the one with the smallest estimated size. Lookback competes with
/// no delta; the consecutive orders then compete with the winner, each with
/// the order before it.
///
/// The lookback trial is by far the dearest, so it is skipped when it
/// cannot matter: lookback always costs more than its penalty, and where
/// the first order costs no more than that, the first order beats it.
noinline fn chooseAutoDeltaEncoding(gpa: Allocator, primary: DynLatents, bins_log: Bitlen) Allocator.Error!DeltaEncoding {
    switch (primary) {
        inline else => |latents, tag| {
            const L = tag.Type();
            const sample = try sampling.chooseDeltaSample(L, gpa, latents) orelse return .no_op;
            defer gpa.free(sample);
            const work_buf = try gpa.alloc(L, sample.len);
            defer gpa.free(work_buf);
            return (try chooseAutoDeltaWith(L, gpa, sample, work_buf, latents.len, bins_log)).delta;
        },
    }
}

noinline fn chooseAutoDeltaWith(comptime L: type, gpa: Allocator, sample: []const L, work_buf: []L, latents_len: usize, bins_log: Bitlen) Allocator.Error!AutoDelta {
    const diff_buf = try gpa.alloc(L, sample.len);
    defer gpa.free(diff_buf);

    @memcpy(work_buf, sample);
    var best: DeltaEncoding = .no_op;
    var best_bytes = try estimateSizeNoOpBuf(L, gpa, work_buf, 0, bins_log);
    var best_cost: f32 = @floatFromInt(best_bytes);

    @memcpy(diff_buf, sample);
    consecutive.differencesInPlace(L, diff_buf);
    const first_state_n = @min(@as(usize, 1), diff_buf.len);
    center.copyToggled(L, work_buf[0 .. diff_buf.len - first_state_n], diff_buf[first_state_n..]);
    const first_bytes = try estimateSizeNoOpBuf(L, gpa, work_buf[0 .. diff_buf.len - first_state_n], 1, bins_log);
    const first_cost: f32 = @floatFromInt(first_bytes);

    const lookback_penalty = lookback_required_byte_savings_per_n * @as(f32, @floatFromInt(sample.len));
    if (best_cost > lookback_penalty and first_cost > lookback_penalty) {
        const lb_bytes = try estimateSizeWith(L, gpa, sample, work_buf, .{ .lookback = .{ .config = lookback.chooseConfig(sample.len) } }, bins_log);
        const lb_cost = @as(f32, @floatFromInt(lb_bytes)) + lookback_penalty;
        if (lb_cost < best_cost) {
            best = .{ .lookback = .{ .config = lookback.chooseConfig(latents_len) } };
            best_cost = lb_cost;
            best_bytes = lb_bytes;
        }
    }
    for (1..constants.max_consecutive_delta_order + 1) |order| {
        const order_bytes = if (order == 1) first_bytes else blk: {
            const prev_state_n = @min(order - 1, diff_buf.len);
            consecutive.differencesInPlace(L, diff_buf[prev_state_n..]);
            const state_n = @min(order, diff_buf.len);
            center.copyToggled(L, work_buf[0 .. diff_buf.len - state_n], diff_buf[state_n..]);
            break :blk try estimateSizeNoOpBuf(L, gpa, work_buf[0 .. diff_buf.len - state_n], order, bins_log);
        };
        const cost: f32 = @floatFromInt(order_bytes);
        // The cost is almost always convex in the order.
        if (!(cost < best_cost)) break;
        best = .{ .consecutive = .{ .order = @intCast(order) } };
        best_cost = cost;
        best_bytes = order_bytes;
    }
    return .{ .delta = best, .primary_bytes = best_bytes };
}

/// The bits a trained latent variable contributes to an estimate.
const VarEstimate = struct {
    meta_bits: usize,
    page_meta_bits: usize,
    body_bits: usize,
};

/// Trains bins for `stored` (reordering it) and prices the variable.
fn estimateVar(comptime L: type, gpa: Allocator, stored: []L, state_n: usize, bins_log: Bitlen) Allocator.Error!VarEstimate {
    // Plain bins: an estimate needs no more, and choices then match the
    // reference implementation's.
    var trained = try train.trainInfosForEstimate(L, gpa, stored, bins_log);
    defer trained.deinit(gpa);
    const inv_total_weight: f64 = 1.0 / @as(f64, @floatFromInt(@as(u64, 1) << @intCast(trained.ans_size_log)));
    const log_f: f64 = @floatFromInt(trained.ans_size_log);
    var sum: f64 = 0.0;
    for (trained.infos) |info| {
        const weight: f64 = @floatFromInt(info.weight);
        const ans_bits = log_f - bin_meta.exactLog2Weight(info.weight);
        sum += (ans_bits + @as(f64, @floatFromInt(info.offset_bits))) * weight;
    }
    const avg_bits = sum * inv_total_weight;
    const header_bits = constants.bits_to_encode_ans_size_log + constants.bits_to_encode_n_bins;
    return .{
        .meta_bits = header_bits + trained.infos.len * @as(usize, bin_meta.Bin(L).exactBitSize(trained.ans_size_log)),
        .page_meta_bits = @as(usize, trained.ans_size_log) * constants.ans_interleaving + state_n * @bitSizeOf(L),
        .body_bits = @intFromFloat(@ceil(@as(f64, @floatFromInt(stored.len)) * avg_bits)),
    };
}

fn estimateSizeNoOpBuf(comptime L: type, gpa: Allocator, stored: []L, state_n: usize, bins_log: Bitlen) Allocator.Error!usize {
    const meta_bits: usize = constants.bits_to_encode_mode_variant + DeltaEncoding.max_bit_size;
    const estimate = try estimateVar(L, gpa, stored, state_n, bins_log);
    return (meta_bits + estimate.meta_bits + 7) / 8 + (estimate.page_meta_bits + 7) / 8 + (estimate.body_bits + 7) / 8;
}

/// Estimates the bytes `sample` would take as a one-page classic chunk with
/// the given delta encoding: metadata, page metadata and body. Only the bins
/// are trained; no encoder is built.
noinline fn estimateSize(comptime L: type, gpa: Allocator, sample: []const L, delta_encoding: DeltaEncoding, bins_log: Bitlen) Allocator.Error!usize {
    const latents = try gpa.alloc(L, sample.len);
    defer gpa.free(latents);
    return estimateSizeWith(L, gpa, sample, latents, delta_encoding, bins_log);
}

noinline fn estimateSizeWith(comptime L: type, gpa: Allocator, sample: []const L, latents: []L, delta_encoding: DeltaEncoding, bins_log: Bitlen) Allocator.Error!usize {
    @memcpy(latents, sample);
    const delta = delta_encoding.forLatentVar(.primary);
    const state_n = delta.nLatentsPerState();
    var state: [constants.max_consecutive_delta_order]L = undefined;
    var meta_bits: usize = constants.bits_to_encode_mode_variant + DeltaEncoding.max_bit_size;
    var page_meta_bits: usize = 0;
    var body_bits: usize = 0;

    switch (delta) {
        .no_op => {},
        .consecutive => consecutive.encodeInPlace(L, latents, state[0..state_n]),
        .lookback => |config| {
            const lookbacks = try lookback.chooseLookbacks(L, gpa, config, latents);
            defer gpa.free(lookbacks);
            lookback.encodeInPlace(L, config, lookbacks, latents, state[0..state_n]);
            const estimate = try estimateVar(constants.DeltaLookback, gpa, lookbacks, 0, bins_log);
            meta_bits += estimate.meta_bits;
            page_meta_bits += estimate.page_meta_bits;
            body_bits += estimate.body_bits;
        },
        .conv1, .grid => unreachable, // never tried automatically
    }
    const estimate = try estimateVar(L, gpa, latents[@min(state_n, latents.len)..], state_n, bins_log);
    meta_bits += estimate.meta_bits;
    page_meta_bits += estimate.page_meta_bits;
    body_bits += estimate.body_bits;
    return (meta_bits + 7) / 8 + (page_meta_bits + 7) / 8 + (body_bits + 7) / 8;
}

test "estimateSize prefers the delta encoding that fits the data" {
    const gpa = std.testing.allocator;
    var line: [400]u32 = undefined;
    for (&line, 0..) |*latent, i| latent.* = @intCast(1_000_000 + 37 * i);
    const flat = try estimateSize(u32, gpa, &line, .no_op, 6);
    const first = try estimateSize(u32, gpa, &line, .{ .consecutive = .{ .order = 1 } }, 6);
    try std.testing.expect(first < flat);

    var prng: std.Random.DefaultPrng = .init(0xe57);
    var noise: [400]u32 = undefined;
    for (&noise) |*latent| latent.* = prng.random().int(u32);
    const noise_flat = try estimateSize(u32, gpa, &noise, .no_op, 6);
    const noise_first = try estimateSize(u32, gpa, &noise, .{ .consecutive = .{ .order = 1 } }, 6);
    try std.testing.expect(noise_flat <= noise_first);
    // Raw 32-bit noise cannot shrink.
    try std.testing.expect(noise_flat >= 400 * 4);
}

test "chooseAutoDeltaEncoding picks consecutive for lines and nothing for noise" {
    const gpa = std.testing.allocator;
    var line: [4000]u64 = undefined;
    for (&line, 0..) |*latent, i| latent.* = 5_000_000_000 + 1001 * @as(u64, i);
    const for_line = try chooseAutoDeltaEncoding(gpa, .init(u64, &line), 8);
    try std.testing.expect(for_line == .consecutive);
    try std.testing.expectEqual(@as(u8, 1), for_line.consecutive.order);

    var prng: std.Random.DefaultPrng = .init(0xa070);
    var noise: [4000]u64 = undefined;
    for (&noise) |*latent| latent.* = prng.random().int(u64);
    try std.testing.expect((try chooseAutoDeltaEncoding(gpa, .init(u64, &noise), 8)) == .no_op);
    try std.testing.expect((try chooseAutoDeltaEncoding(gpa, .init(u64, noise[0..9]), 8)) == .no_op);

    // A long repeating pattern without local structure: lookback.
    var pattern: [4000]u64 = undefined;
    for (&pattern, 0..) |*latent, i| latent.* = noise[i % 50];
    try std.testing.expect((try chooseAutoDeltaEncoding(gpa, .init(u64, &pattern), 8)) == .lookback);
}
