//! Table-based asymmetric numeral systems (tANS).
//!
//! A `Spec` fixes which symbol each table state stands for; it is derived
//! deterministically from the bin weights, so the compressor and every
//! decompressor build the same table. `Decoder` and `Encoder` are the lookup
//! structures derived from a `Spec`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const constants = @import("constants.zig");
const Bitlen = constants.Bitlen;
const Weight = constants.Weight;
const AnsState = constants.AnsState;
const Symbol = constants.Symbol;

/// Which symbol every state of the table stands for.
pub const Spec = struct {
    /// log2 of the table size.
    size_log: Bitlen,
    /// The symbol of each state; `1 << size_log` entries.
    state_symbols: []u16,
    /// How many states each symbol owns; never empty.
    symbol_weights: []Weight,

    pub const Error = error{ OutOfMemory, WeightsMismatch };

    /// Builds the spec for the given weights. An empty weight list stands for
    /// a single symbol of weight 1. Fails with `WeightsMismatch` unless the
    /// weights sum to `1 << size_log`.
    pub fn fromWeights(gpa: Allocator, size_log: Bitlen, weights: []const Weight) Error!Spec {
        std.debug.assert(size_log <= constants.max_ans_bits);
        const table_size = @as(usize, 1) << @intCast(size_log);
        const effective: []const Weight = if (weights.len == 0) &.{1} else weights;
        var total: u64 = 0;
        for (effective) |weight| total += weight;
        if (total != table_size or effective.len > table_size) {
            @branchHint(.cold);
            return error.WeightsMismatch;
        }

        const symbol_weights = try gpa.dupe(Weight, effective);
        errdefer gpa.free(symbol_weights);
        const state_symbols = try gpa.alloc(u16, table_size);
        errdefer gpa.free(state_symbols);
        spreadStateSymbols(symbol_weights, state_symbols);
        return .{ .size_log = size_log, .state_symbols = state_symbols, .symbol_weights = symbol_weights };
    }

    pub fn deinit(self: *Spec, gpa: Allocator) void {
        gpa.free(self.state_symbols);
        gpa.free(self.symbol_weights);
        self.state_symbols = &.{};
        self.symbol_weights = &.{};
    }

    pub fn tableSize(self: *const Spec) usize {
        return self.state_symbols.len;
    }
};

/// An odd stride near 3/5 of the table size spreads rare symbols evenly: a
/// symbol of weight 2 lands near [0, 0.6], weight 3 near [0, 0.2, 0.6], and
/// so on.
fn chooseStride(table_size: u32) u32 {
    return ((3 * table_size) / 5) | 1;
}

/// This is part of the format and must stay bit-for-bit stable.
fn spreadStateSymbols(symbol_weights: []const Weight, state_symbols: []u16) void {
    const table_size: u32 = @intCast(state_symbols.len);
    const stride = chooseStride(table_size);
    const mask = table_size - 1;
    // The state of step k is `stride * k` modulo the table size: one
    // addition from the last, not a multiplication.
    var state: u32 = 0;
    for (symbol_weights, 0..) |weight, symbol| {
        for (0..weight) |_| {
            state_symbols[state] = @intCast(symbol);
            state = (state +% stride) & mask;
        }
    }
}

/// One state of the decoding table for latent type `L`. Besides the tANS
/// transition it carries the bin of the state's symbol, so decoding a latent
/// touches a single table entry.
///
/// An entry is 8 bytes, or 16 for 64-bit latents, never 6: the address of
/// the next entry is on the path from one state to the next, and for a size
/// that is a power of two it takes a shift, not a multiplication.
pub fn Node(comptime L: type) type {
    return extern struct {
        /// The next state index is this plus the bits read.
        next_state_idx_base: u16 align(@max(8, @alignOf(L))),
        /// Offset bits of the symbol's bin.
        offset_bits: u8,
        /// How many bits the transition consumes.
        bits_to_read: u8,
        /// Lower bound of the symbol's bin.
        lower: L align(@max(4, @alignOf(L))),
    };
}

/// The bin data a decoder table is built from.
pub fn DecoderBin(comptime L: type) type {
    return struct { lower: L, offset_bits: Bitlen };
}

/// Builds the decoding table. `bins` holds one entry per symbol, or none in
/// the degenerate case of a latent variable without bins.
pub fn buildDecoder(
    comptime L: type,
    gpa: Allocator,
    spec: *const Spec,
    bins: []const DecoderBin(L),
) Allocator.Error![]Node(L) {
    std.debug.assert(bins.len == 0 or bins.len == spec.symbol_weights.len);
    const table_size: u32 = @intCast(spec.tableSize());
    const nodes = try gpa.alloc(Node(L), table_size);
    errdefer gpa.free(nodes);
    // `x_s` of Jarek Duda's paper: the next state of each symbol.
    const symbol_x_s = try gpa.dupe(Weight, spec.symbol_weights);
    defer gpa.free(symbol_x_s);

    for (nodes, spec.state_symbols) |*node, symbol| {
        const x_s = symbol_x_s[symbol];
        const bits_to_read = @clz(x_s) - @clz(table_size);
        const next_state_base = x_s << @intCast(bits_to_read);
        const bin: DecoderBin(L) = if (bins.len == 0) .{ .lower = 0, .offset_bits = 0 } else bins[symbol];
        node.* = .{
            .next_state_idx_base = @intCast(next_state_base - table_size),
            .offset_bits = @intCast(bin.offset_bits),
            .bits_to_read = @intCast(bits_to_read),
            .lower = bin.lower,
        };
        symbol_x_s[symbol] = x_s + 1;
    }
    return nodes;
}

/// The inverse of an odd `x` modulo 2^32: `x * inverse(x)` is 1 there.
fn oddInverse(x: u32) u32 {
    std.debug.assert(x & 1 == 1);
    // Newton's iteration doubles the correct low bits: 3, 6, 12, 24, 48.
    var inverse = x;
    for (0..4) |_| inverse *%= 2 -% x *% inverse;
    return inverse;
}

/// `buildDecoder` of the spec `Spec.fromWeights` would make of the weights
/// of `bins`, with their lower bounds and offset widths, in one pass and
/// without the spec: the same table. `bins` is a slice of anything with
/// the fields `weight`, `lower` and `offset_bits`, or empty for a single
/// state without a bin.
///
/// Building the table is most of what decoding a small chunk costs beyond
/// its symbols (2 of the 3 microseconds of a chunk of 8192 numbers with a
/// table of 1024 states on a Neoverse core, as two passes), so each state
/// is worked out where it is written: its spreading step is the state times
/// the inverse of the stride, its symbol that of the step, and the parts of
/// its entry that only depend on the symbol are ready in a template, one
/// load and one store of a whole entry.
pub fn buildDecoderFromBins(comptime L: type, gpa: Allocator, size_log: Bitlen, bins: anytype) (Allocator.Error || error{WeightsMismatch})![]Node(L) {
    std.debug.assert(size_log <= constants.max_ans_bits);
    const table_size: u32 = @as(u32, 1) << @intCast(size_log);
    const n_symbols: usize = @max(bins.len, 1);
    var total: u64 = 0;
    for (bins) |bin| total += bin.weight;
    if (bins.len == 0) total = 1;
    if (total != table_size or n_symbols > table_size) {
        @branchHint(.cold);
        return error.WeightsMismatch;
    }
    const nodes = try gpa.alloc(Node(L), table_size);
    errdefer gpa.free(nodes);

    // Stack-backed SoA scratch for the common case (level <= 8: table_size <= 1024,
    // n_symbols <= 256) so small chunks pay zero temporary allocations and keep
    // read-only templates separated from mutable `x_s` counters.
    var stack_templates: [256]Node(L) = undefined;
    const heap_templates = n_symbols > stack_templates.len;
    const templates: []Node(L) = if (heap_templates) try gpa.alloc(Node(L), n_symbols) else stack_templates[0..n_symbols];
    defer if (heap_templates) gpa.free(templates);

    var stack_x_s: [256]u16 = undefined;
    const heap_x_s = n_symbols > stack_x_s.len;
    const symbol_x_s: []u16 = if (heap_x_s) try gpa.alloc(u16, n_symbols) else stack_x_s[0..n_symbols];
    defer if (heap_x_s) gpa.free(symbol_x_s);

    const mask = table_size - 1;
    const inverse_stride = oddInverse(chooseStride(table_size));
    const one_word = @sizeOf(Node(L)) == 8 and builtin.cpu.arch.endian() == .little;
    const table_clz = @clz(table_size);

    if (n_symbols <= 256) {
        var stack_steps: [1024]u8 = undefined;
        const heap_steps = table_size > stack_steps.len;
        const step_symbols: []u8 = if (heap_steps) try gpa.alloc(u8, table_size) else stack_steps[0..table_size];
        defer if (heap_steps) gpa.free(step_symbols);
        if (bins.len == 0) {
            step_symbols[0] = 0;
            templates[0] = .{ .next_state_idx_base = 0, .offset_bits = 0, .bits_to_read = 0, .lower = 0 };
            symbol_x_s[0] = 1;
        } else {
            var spread: usize = 0;
            for (bins, templates, symbol_x_s, 0..) |bin, *tmpl, *xs, i| {
                @memset(step_symbols[spread..][0..bin.weight], @intCast(i));
                spread += bin.weight;
                tmpl.* = .{ .next_state_idx_base = 0, .offset_bits = @intCast(bin.offset_bits), .bits_to_read = 0, .lower = bin.lower };
                xs.* = @intCast(bin.weight);
            }
        }
        var step: u32 = 0;
        for (nodes) |*node| {
            const sym = step_symbols[step];
            step = (step +% inverse_stride) & mask;
            const x_s: u32 = symbol_x_s[sym];
            const bits_to_read = @clz(x_s) - table_clz;
            const next_state_idx_base: u16 = @intCast((x_s << @intCast(bits_to_read)) - table_size);
            if (one_word) {
                const template: *const u64 = @ptrCast(&templates[sym]);
                @as(*u64, @ptrCast(node)).* = template.* | next_state_idx_base | @as(u64, bits_to_read) << 24;
            } else {
                var entry = templates[sym];
                entry.next_state_idx_base = next_state_idx_base;
                entry.bits_to_read = @intCast(bits_to_read);
                node.* = entry;
            }
            symbol_x_s[sym] = @intCast(x_s + 1);
        }
    } else {
        var stack_steps: [1024]u16 = undefined;
        const heap_steps = table_size > stack_steps.len;
        const step_symbols: []u16 = if (heap_steps) try gpa.alloc(u16, table_size) else stack_steps[0..table_size];
        defer if (heap_steps) gpa.free(step_symbols);
        var spread: usize = 0;
        for (bins, templates, symbol_x_s, 0..) |bin, *tmpl, *xs, i| {
            @memset(step_symbols[spread..][0..bin.weight], @intCast(i));
            spread += bin.weight;
            tmpl.* = .{ .next_state_idx_base = 0, .offset_bits = @intCast(bin.offset_bits), .bits_to_read = 0, .lower = bin.lower };
            xs.* = @intCast(bin.weight);
        }
        var step: u32 = 0;
        for (nodes) |*node| {
            const sym = step_symbols[step];
            step = (step +% inverse_stride) & mask;
            const x_s: u32 = symbol_x_s[sym];
            const bits_to_read = @clz(x_s) - table_clz;
            const next_state_idx_base: u16 = @intCast((x_s << @intCast(bits_to_read)) - table_size);
            if (one_word) {
                const template: *const u64 = @ptrCast(&templates[sym]);
                @as(*u64, @ptrCast(node)).* = template.* | next_state_idx_base | @as(u64, bits_to_read) << 24;
            } else {
                var entry = templates[sym];
                entry.next_state_idx_base = next_state_idx_base;
                entry.bits_to_read = @intCast(bits_to_read);
                node.* = entry;
            }
            symbol_x_s[sym] = @intCast(x_s + 1);
        }
    }
    return nodes;
}

/// Encoding tables. Encoding runs in reverse over the symbols, see
/// `Encoder.encode`.
pub const Encoder = struct {
    size_log: Bitlen,
    symbols: []SymbolInfo,
    /// The next state for every (symbol, `x_s`) pair, grouped by symbol.
    next_states: []u16,

    pub const SymbolInfo = extern struct {
        /// FSE bit-count bias: `(state + delta_nb_bits) >> 16` yields
        /// `min_renorm_bits + @intFromBool(state >= renorm_bit_cutoff)`.
        delta_nb_bits: u32,
        /// Added to `x_s` to index `next_states`.
        next_states_bias: i32,

        comptime {
            std.debug.assert(@sizeOf(@This()) == 8);
        }
    };

    pub fn init(gpa: Allocator, spec: *const Spec) Allocator.Error!Encoder {
        return initFrom(gpa, gpa, spec.size_log, spec.symbol_weights, spec.state_symbols);
    }

    pub fn initFromWeights(out_gpa: Allocator, work_gpa: Allocator, size_log: Bitlen, weights: []const Weight) Spec.Error!Encoder {
        std.debug.assert(size_log <= constants.max_ans_bits);
        const table_size = @as(usize, 1) << @intCast(size_log);
        const effective: []const Weight = if (weights.len == 0) &.{1} else weights;
        var total: u64 = 0;
        for (effective) |weight| total += weight;
        if (total != table_size or effective.len > table_size) {
            @branchHint(.cold);
            return error.WeightsMismatch;
        }
        var stack_state_symbols: [4096]u16 = undefined;
        const heap_state_symbols = if (table_size > stack_state_symbols.len) try work_gpa.alloc(u16, table_size) else null;
        defer if (heap_state_symbols) |buf| work_gpa.free(buf);
        const state_symbols = heap_state_symbols orelse stack_state_symbols[0..table_size];
        spreadStateSymbols(effective, state_symbols);
        return initFrom(out_gpa, work_gpa, size_log, effective, state_symbols);
    }

    fn initFrom(out_gpa: Allocator, work_gpa: Allocator, size_log: Bitlen, symbol_weights: []const Weight, state_symbols: []const u16) Allocator.Error!Encoder {
        const table_size: u32 = @intCast(state_symbols.len);
        const symbols = try out_gpa.alloc(SymbolInfo, symbol_weights.len);
        errdefer out_gpa.free(symbols);
        const next_states = try out_gpa.alloc(u16, table_size);
        errdefer out_gpa.free(next_states);
        var stack_cursors: [256]u16 = undefined;
        const heap_cursors = if (symbol_weights.len > stack_cursors.len) try work_gpa.alloc(u16, symbol_weights.len) else null;
        defer if (heap_cursors) |buf| work_gpa.free(buf);
        const cursors = heap_cursors orelse stack_cursors[0..symbol_weights.len];

        var start: u32 = 0;
        for (symbols, cursors, symbol_weights) |*info, *cursor, weight| {
            // With weight 3 in a table of 16, `x_s` ranges over [3, 6). The
            // power of two in that range (4) fixes the minimum count of
            // renormalization bits, log2(16) - log2(4) = 2, and states from
            // 2 * 3 * 2^2 = 24 on need one more.
            const max_x_s = 2 * weight - 1;
            const min_renorm_bits = size_log - std.math.log2_int(u32, max_x_s);
            const renorm_bit_cutoff: u32 = (2 * weight) << @intCast(min_renorm_bits);
            info.* = .{
                .delta_nb_bits = ((@as(u32, min_renorm_bits) + 1) << 16) - renorm_bit_cutoff,
                .next_states_bias = @as(i32, @intCast(start)) - @as(i32, @intCast(weight)),
            };
            cursor.* = @intCast(start);
            start += weight;
        }
        for (state_symbols, 0..) |symbol, state_idx| {
            next_states[cursors[symbol]] = @intCast(table_size + state_idx);
            cursors[symbol] += 1;
        }
        return .{ .size_log = size_log, .symbols = symbols, .next_states = next_states };
    }

    pub fn deinit(self: *Encoder, gpa: Allocator) void {
        gpa.free(self.symbols);
        gpa.free(self.next_states);
        self.symbols = &.{};
        self.next_states = &.{};
    }

    /// The state encoding starts from: the smallest one, which tends to cost
    /// the fewest bits for the first symbol.
    pub fn defaultState(self: *const Encoder) AnsState {
        return @as(AnsState, 1) << @intCast(self.size_log);
    }

    pub const Step = struct {
        /// The state after encoding the symbol.
        state: AnsState,
        /// How many low bits of the previous state must be written out.
        bits: Bitlen,
    };

    /// Encodes `symbol` on top of `state`. ANS is last-in first-out, so the
    /// caller encodes the symbols in reverse and writes the emitted bits in
    /// forward order.
    pub inline fn encode(self: *const Encoder, state: AnsState, symbol: Symbol) Step {
        const info = self.symbols[symbol];
        const renorm_bits: Bitlen = (state + info.delta_nb_bits) >> 16;
        const x_s: i32 = @intCast(state >> @intCast(renorm_bits));
        return .{ .state = self.next_states[@intCast(info.next_states_bias + x_s)], .bits = renorm_bits };
    }
};

/// The result of `quantizeWeights`.
pub const Quantized = struct {
    size_log: Bitlen,
};

/// Turns the bin counts into tANS weights that sum to a power of two, written
/// to `weights`. Tries a table of `2^max_size_log` states, grows it when
/// there are more bins than that, and shrinks it when every weight shares a
/// power-of-two factor. Returns the table size log.
pub fn quantizeWeights(
    gpa: Allocator,
    counts: []const Weight,
    total_count: usize,
    max_size_log: Bitlen,
    weights: []Weight,
) Allocator.Error!Bitlen {
    std.debug.assert(counts.len >= 1 and counts.len == weights.len);
    if (counts.len == 1) {
        weights[0] = 1;
        return 0;
    }
    const min_size_log: Bitlen = std.math.log2_int_ceil(usize, counts.len);
    var size_log = @max(min_size_log, max_size_log);
    try quantizeWeightsTo(gpa, counts, total_count, size_log, weights);

    var power_of_2: Bitlen = std.math.maxInt(Bitlen);
    for (weights) |weight| power_of_2 = @min(power_of_2, @ctz(weight));
    size_log -= power_of_2;
    for (weights) |*weight| weight.* >>= @intCast(power_of_2);
    return size_log;
}

/// Quantizes to exactly `1 << size_log` total weight with every weight at
/// least 1. Requires `counts.len <= 1 << size_log` and `size_log >= 1`.
fn quantizeWeightsTo(
    gpa: Allocator,
    counts: []const Weight,
    total_count: usize,
    size_log: Bitlen,
    weights: []Weight,
) Allocator.Error!void {
    const required_weight_sum = @as(Weight, 1) << @intCast(size_log);
    std.debug.assert(counts.len <= required_weight_sum);
    var stack_float_weights: [256]f32 = undefined;
    const heap_float_weights = if (counts.len > stack_float_weights.len) try gpa.alloc(f32, counts.len) else null;
    defer if (heap_float_weights) |buf| gpa.free(buf);
    const float_weights = heap_float_weights orelse stack_float_weights[0..counts.len];

    const multiplier = @as(f32, @floatFromInt(required_weight_sum)) / @as(f32, @floatFromInt(total_count));
    // Every bin gets a weight of at least 1; the rest is shared out in
    // proportion to how much each bin wants above 1.
    var desired_surplus: f32 = 0.0;
    for (float_weights, counts) |*surplus, count| {
        surplus.* = @max(@as(f32, @floatFromInt(count)) * multiplier - 1.0, 0.0);
        desired_surplus += surplus.*;
    }
    const required_surplus: f32 = @floatFromInt(required_weight_sum - @as(Weight, @intCast(counts.len)));
    const surplus_mult: f32 = if (desired_surplus == 0.0) 0.0 else required_surplus / desired_surplus;

    var weight_sum: Weight = 0;
    for (float_weights, weights) |*float_weight, *weight| {
        float_weight.* = 1.0 + float_weight.* * surplus_mult;
        weight.* = @max(1, saturatingWeight(@round(float_weight.*), required_weight_sum));
        weight_sum += weight.*;
    }
    settleWeightSum(weights, float_weights, weight_sum, required_weight_sum);
}

fn saturatingWeight(x: f32, max: Weight) Weight {
    if (!(x >= 1.0)) return 1;
    if (x >= @as(f32, @floatFromInt(max))) return max;
    return @intFromFloat(x);
}

/// Moves single units of weight until the sum is exact: first to and from the
/// bins whose rounding went the other way, then, should rounding noise leave
/// no such bin, to and from any bin that can take it. Every pass over the bins
/// makes progress, so this always terminates.
fn settleWeightSum(weights: []Weight, float_weights: []const f32, initial_sum: Weight, required: Weight) void {
    var weight_sum = initial_sum;
    var prefer_rounded = true;
    while (weight_sum != required) {
        const before = weight_sum;
        for (weights, float_weights) |*weight, float_weight| {
            if (weight_sum == required) break;
            const as_float: f32 = @floatFromInt(weight.*);
            if (weight_sum > required) {
                if (weight.* > 1 and (!prefer_rounded or as_float > float_weight)) {
                    weight.* -= 1;
                    weight_sum -= 1;
                }
            } else if (!prefer_rounded or as_float < float_weight) {
                weight.* += 1;
                weight_sum += 1;
            }
        }
        // A pass without progress means rounding noise hid every candidate.
        if (weight_sum == before) prefer_rounded = false;
    }
}

test "chooseStride is odd and near three fifths" {
    try std.testing.expectEqual(@as(u32, 1), chooseStride(1));
    try std.testing.expectEqual(@as(u32, 1), chooseStride(2));
    try std.testing.expectEqual(@as(u32, 9), chooseStride(16));
    try std.testing.expectEqual(@as(u32, 615), chooseStride(1024));
}

test "quantizeWeightsTo matches the reference values" {
    const gpa = std.testing.allocator;
    var w2: [2]Weight = undefined;
    try quantizeWeightsTo(gpa, &.{ 777, 1 }, 778, 1, &w2);
    try std.testing.expectEqualSlices(Weight, &.{ 1, 1 }, &w2);
    try quantizeWeightsTo(gpa, &.{ 777, 1 }, 778, 2, &w2);
    try std.testing.expectEqualSlices(Weight, &.{ 3, 1 }, &w2);
    try quantizeWeightsTo(gpa, &.{ 1, 1 }, 2, 1, &w2);
    try std.testing.expectEqualSlices(Weight, &.{ 1, 1 }, &w2);
    var w5: [5]Weight = undefined;
    try quantizeWeightsTo(gpa, &.{ 2, 3, 6, 5, 1 }, 17, 3, &w5);
    try std.testing.expectEqualSlices(Weight, &.{ 1, 1, 3, 2, 1 }, &w5);
}

test "settleWeightSum terminates when no bin was rounded the needed way" {
    // The sum is too high although no weight exceeds its float weight, and
    // too low although none is below it: the fallback pass must settle both.
    var high = [_]Weight{ 3, 3, 3 };
    settleWeightSum(&high, &.{ 3.0, 3.0, 3.0 }, 9, 8);
    try std.testing.expectEqualSlices(Weight, &.{ 2, 3, 3 }, &high);
    var low = [_]Weight{ 2, 2, 2 };
    settleWeightSum(&low, &.{ 2.0, 2.0, 2.0 }, 6, 8);
    try std.testing.expectEqualSlices(Weight, &.{ 3, 3, 2 }, &low);
    var floor = [_]Weight{ 1, 1, 5 };
    settleWeightSum(&floor, &.{ 1.0, 1.0, 5.0 }, 7, 4);
    try std.testing.expectEqualSlices(Weight, &.{ 1, 1, 2 }, &floor);
}
