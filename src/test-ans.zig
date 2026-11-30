//! Tests of the public declarations of `ans.zig`.

const std = @import("std");
const ans = @import("ans.zig");
const constants = @import("constants.zig");
const Weight = constants.Weight;
const AnsState = constants.AnsState;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const gpa = std.testing.allocator;

fn expectStateSymbols(size_log: u32, weights: []const Weight, expected: []const u16) !void {
    var spec = try ans.Spec.fromWeights(gpa, size_log, weights);
    defer spec.deinit(gpa);
    try expectEqualSlices(u16, expected, spec.state_symbols);
    try expectEqual(expected.len, spec.tableSize());
}

test "Spec.fromWeights spreads symbols like the reference" {
    try expectStateSymbols(4, &.{ 1, 1, 3, 11 }, &.{ 0, 3, 2, 3, 2, 3, 3, 3, 3, 1, 3, 2, 3, 3, 3, 3 });
    try expectStateSymbols(0, &.{1}, &.{0});
    try expectStateSymbols(1, &.{2}, &.{ 0, 0 });
}

test "Spec.fromWeights treats no weights as one symbol of weight 1" {
    var spec = try ans.Spec.fromWeights(gpa, 0, &.{});
    defer spec.deinit(gpa);
    try expectEqualSlices(Weight, &.{1}, spec.symbol_weights);
    try expectEqualSlices(u16, &.{0}, spec.state_symbols);
}

test "Spec.fromWeights rejects weights that do not fill the table" {
    try std.testing.expectError(error.WeightsMismatch, ans.Spec.fromWeights(gpa, 3, &.{ 3, 3, 1 }));
    try std.testing.expectError(error.WeightsMismatch, ans.Spec.fromWeights(gpa, 1, &.{ 2, 1 }));
    try std.testing.expectError(error.WeightsMismatch, ans.Spec.fromWeights(gpa, 2, &.{}));
    try std.testing.expectError(error.WeightsMismatch, ans.Spec.fromWeights(gpa, 14, &.{std.math.maxInt(Weight)}));
}

test "Spec.fromWeights frees everything on allocation failure" {
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var spec = try ans.Spec.fromWeights(allocator, 3, &.{ 3, 3, 2 });
            spec.deinit(allocator);
        }
    }.run, .{});
}

/// Encodes `symbols`, then walks the decoder table over the emitted bits and
/// checks that the same symbols come back in the same number of bytes.
fn expectRecovers(size_log: u32, weights: []const Weight, symbols: []const u32, expected_byte_len: usize) !void {
    var spec = try ans.Spec.fromWeights(gpa, size_log, weights);
    defer spec.deinit(gpa);
    var encoder = try ans.Encoder.init(gpa, &spec);
    defer encoder.deinit(gpa);

    const Emitted = struct { value: AnsState, bits: u32 };
    const emitted = try gpa.alloc(Emitted, symbols.len);
    defer gpa.free(emitted);
    var state = encoder.defaultState();
    var i = symbols.len;
    while (i > 0) {
        i -= 1;
        const step = encoder.encode(state, symbols[i]);
        emitted[i] = .{ .value = state & ((@as(AnsState, 1) << @intCast(step.bits)) - 1), .bits = step.bits };
        state = step.state;
    }

    var bit_count: usize = 0;
    for (emitted) |item| bit_count += item.bits;
    try expectEqual(expected_byte_len, (bit_count + 7) / 8);

    const bins = try gpa.alloc(ans.DecoderBin(u32), weights.len);
    defer gpa.free(bins);
    for (bins, 0..) |*bin, symbol| bin.* = .{ .lower = @intCast(symbol), .offset_bits = 0 };
    const nodes = try ans.buildDecoder(u32, gpa, &spec, bins);
    defer gpa.free(nodes);

    var state_idx = state - encoder.defaultState();
    for (symbols, emitted) |symbol, item| {
        const node = nodes[state_idx];
        try expectEqual(symbol, node.lower);
        try expectEqual(item.bits, @as(u32, node.bits_to_read));
        state_idx = node.next_state_idx_base + item.value;
    }
}

test "Encoder and buildDecoder round-trip a dense distribution" {
    // The symbols cost log2(8/3) = 1.415 bits for the first two and 2 bits
    // for the third, so nine of them take about 15 bits.
    try expectRecovers(3, &.{ 3, 3, 2 }, &.{ 2, 0, 1, 1, 1, 0, 0, 1, 2 }, 2);
    var symbols: [600]u32 = undefined;
    for (&symbols, 0..) |*symbol, i| symbol.* = @intCast(i % 3);
    try expectRecovers(3, &.{ 3, 3, 2 }, &symbols, 125);
}

test "Encoder and buildDecoder round-trip a sparse distribution" {
    // 700 symbols at log2(8/7) = 0.19 bits and 100 at 3 bits: about 55 bytes,
    // where a Huffman code would need 100.
    var symbols: [800]u32 = undefined;
    for (&symbols, 0..) |*symbol, i| symbol.* = @intFromBool(i % 8 == 7);
    try expectRecovers(3, &.{ 7, 1 }, &symbols, 50);
}

test "buildDecoder gives a bin-less table zero offset bits" {
    var spec = try ans.Spec.fromWeights(gpa, 0, &.{});
    defer spec.deinit(gpa);
    const nodes = try ans.buildDecoder(u64, gpa, &spec, &.{});
    defer gpa.free(nodes);
    try expectEqual(@as(usize, 1), nodes.len);
    try expectEqual(@as(u64, 0), nodes[0].lower);
    try expectEqual(@as(u8, 0), nodes[0].offset_bits);
    try expectEqual(@as(u8, 0), nodes[0].bits_to_read);
}

test "Node keeps one state within a few bytes" {
    try expectEqual(@as(usize, 8), @sizeOf(ans.Node(u8)));
    try expectEqual(@as(usize, 8), @sizeOf(ans.Node(u16)));
    try expectEqual(@as(usize, 8), @sizeOf(ans.Node(u32)));
    // Aligned to at least 8 bytes on every architecture so indexing uses a power-of-two stride.
    try expectEqual(@as(usize, 16), @sizeOf(ans.Node(u64)));
}

test "quantizeWeights matches the reference values" {
    var weights: [2]Weight = undefined;
    try expectEqual(@as(u32, 4), try ans.quantizeWeights(gpa, &.{ 77, 100 }, 177, 4, &weights));
    try expectEqualSlices(Weight, &.{ 7, 9 }, &weights);
    // Equal counts reduce to the smallest table.
    try expectEqual(@as(u32, 1), try ans.quantizeWeights(gpa, &.{ 77, 77 }, 154, 4, &weights));
    try expectEqualSlices(Weight, &.{ 1, 1 }, &weights);
}

test "quantizeWeights gives a single bin weight 1 in a table of size 1" {
    var weights: [1]Weight = undefined;
    try expectEqual(@as(u32, 0), try ans.quantizeWeights(gpa, &.{777}, 777, 9, &weights));
    try expectEqualSlices(Weight, &.{1}, &weights);
}

test "quantizeWeights grows the table when there are more bins than states" {
    var weights: [5]Weight = undefined;
    const size_log = try ans.quantizeWeights(gpa, &.{ 1, 1, 1, 1, 1000 }, 1004, 1, &weights);
    try expectEqual(@as(u32, 3), size_log);
    var total: Weight = 0;
    for (weights) |weight| {
        try std.testing.expect(weight >= 1);
        total += weight;
    }
    try expectEqual(@as(Weight, 8), total);
}

test "quantizeWeights always fills the table exactly" {
    var prng: std.Random.DefaultPrng = .init(0xa115);
    const random = prng.random();
    var counts: [300]Weight = undefined;
    var weights: [300]Weight = undefined;
    for (0..2000) |iteration| {
        const n = random.intRangeAtMost(usize, 2, counts.len);
        var total_count: usize = 0;
        for (counts[0..n]) |*count| {
            count.* = if (random.boolean()) 1 else random.intRangeAtMost(Weight, 1, 5000);
            total_count += count.*;
        }
        const max_size_log = random.intRangeAtMost(u32, 0, 12);
        const size_log = try ans.quantizeWeights(gpa, counts[0..n], total_count, max_size_log, weights[0..n]);
        var total: u64 = 0;
        for (weights[0..n]) |weight| {
            if (weight == 0) {
                std.debug.print("seed 0xa115 iteration {d}: zero weight\n", .{iteration});
                return error.TestUnexpectedResult;
            }
            total += weight;
        }
        if (total != @as(u64, 1) << @intCast(size_log)) {
            std.debug.print("seed 0xa115 iteration {d}: sum {d} for size log {d}\n", .{ iteration, total, size_log });
            return error.TestUnexpectedResult;
        }
    }
}

test "quantizeWeights frees its scratch on allocation failure" {
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var weights: [3]Weight = undefined;
            _ = try ans.quantizeWeights(allocator, &.{ 5, 9, 2 }, 16, 3, &weights);
        }
    }.run, .{});
}

test "buildDecoderFromBins builds the table buildDecoder builds" {
    var prng: std.Random.DefaultPrng = .init(0x7ab1e);
    const random = prng.random();
    inline for (.{ u8, u16, u32, u64 }) |L| {
        for (0..200) |round| {
            const size_log: u32 = @intCast(round % 13);
            const table_size = @as(u32, 1) << @intCast(size_log);
            const n_symbols = 1 + random.uintLessThan(u32, @min(table_size, 300));
            const weights = try gpa.alloc(Weight, n_symbols);
            defer gpa.free(weights);
            // Weight 1 each, the rest of the table to random symbols.
            @memset(weights, 1);
            for (0..table_size - n_symbols) |_| weights[random.uintLessThan(usize, n_symbols)] += 1;
            const bins = try gpa.alloc(ans.DecoderBin(L), n_symbols);
            defer gpa.free(bins);
            for (bins) |*bin| bin.* = .{ .lower = random.int(L), .offset_bits = random.uintLessThan(u32, @bitSizeOf(L) + 1) };
            var spec = try ans.Spec.fromWeights(gpa, size_log, weights);
            defer spec.deinit(gpa);
            const want = try ans.buildDecoder(L, gpa, &spec, bins);
            defer gpa.free(want);
            const Bin = struct { weight: Weight, lower: L, offset_bits: u32 };
            const full = try gpa.alloc(Bin, n_symbols);
            defer gpa.free(full);
            for (full, weights, bins) |*b, weight, bin| b.* = .{ .weight = weight, .lower = bin.lower, .offset_bits = bin.offset_bits };
            const got = try ans.buildDecoderFromBins(L, gpa, size_log, full);
            defer gpa.free(got);
            for (want, got) |a, b| {
                try std.testing.expectEqual(a.next_state_idx_base, b.next_state_idx_base);
                try std.testing.expectEqual(a.offset_bits, b.offset_bits);
                try std.testing.expectEqual(a.bits_to_read, b.bits_to_read);
                try std.testing.expectEqual(a.lower, b.lower);
            }
        }
    }
    const Bin = struct { weight: Weight, lower: u32, offset_bits: u32 };
    try std.testing.expectError(error.WeightsMismatch, ans.buildDecoderFromBins(u32, gpa, 3, @as([]const Bin, &.{ .{ .weight = 3, .lower = 0, .offset_bits = 0 }, .{ .weight = 3, .lower = 1, .offset_bits = 0 }, .{ .weight = 1, .lower = 2, .offset_bits = 0 } })));
    // No bins: a single state.
    const lone = try ans.buildDecoderFromBins(u32, gpa, 0, @as([]const Bin, &.{}));
    defer gpa.free(lone);
    try std.testing.expectEqual(@as(usize, 1), lone.len);
    try std.testing.expectEqual(@as(u32, 0), lone[0].lower);
}
