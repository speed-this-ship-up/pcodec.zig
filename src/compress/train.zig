//! Trains the bins of one latent variable: histogram, optimal merging,
//! and quantization of the bin counts to tANS weights.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ans = @import("../ans.zig");
const constants = @import("../constants.zig");
const bin_optimization = @import("bin_optimization.zig");
const histogram_mod = @import("histogram.zig");
const BinSpec = @import("../chunk_config.zig").BinSpec;
const Bitlen = constants.Bitlen;
const Weight = constants.Weight;

pub fn Trained(comptime L: type) type {
    return struct {
        /// The bins, ascending, with tANS weights.
        infos: []bin_optimization.BinCompressionInfo(L),
        ans_size_log: Bitlen,
        /// How many latents fell into each bin.
        counts: []Weight,

        pub fn deinit(self: *@This(), gpa: Allocator) void {
            gpa.free(self.infos);
            gpa.free(self.counts);
            self.* = .{ .infos = &.{}, .ans_size_log = 0, .counts = &.{} };
        }
    };
}

/// The tANS table size to aim for: small enough to stay in the L1 or L2
/// cache and to keep the bits per symbol predictably few.
fn estimateAnsSizeLog(n_latents: usize, unoptimized_bins_log: Bitlen) Bitlen {
    const n_log_ceil: Bitlen = if (n_latents <= 1) 0 else std.math.log2_int_ceil(usize, n_latents);
    return @min(unoptimized_bins_log + 2, constants.max_compression_level, n_log_ceil);
}

/// Finer bins than these are not worth merging by cost: with a handful of
/// bins every boundary counts, and the merged ones come out worse as often
/// as better.
const min_refined_bins_log: Bitlen = 3;
/// How much finer the histogram that is merged by cost is.
const refinement_bins_log: Bitlen = 2;

/// log2 of the count of bins to make before merging by cost; the same as
/// `bins_log` if there is nothing to refine.
fn fineBinsLog(n_latents: usize, bins_log: Bitlen) Bitlen {
    if (bins_log < min_refined_bins_log) return bins_log;
    // A fine bin should still hold a few latents.
    const n_log: Bitlen = std.math.log2_int(usize, n_latents);
    return @max(bins_log, @min(bins_log + refinement_bins_log, n_log -| 2));
}

fn sameBins(comptime L: type, a: []const histogram_mod.HistogramBin(L), b: []const histogram_mod.HistogramBin(L)) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.count != y.count or x.lower != y.lower or x.upper != y.upper) return false;
    }
    return true;
}

/// The final bins of `latents`. Where the bins are proposed by cost and the
/// plain ones of equal count were made on the way, both are optimized and
/// the cheaper kept: merging a finer histogram by shares of the cost can
/// join a narrow bin that holds most latents to its wide neighbours, which
/// the optimal partitioning that follows cannot undo. The latents after a
/// lookback, half of them zero and the rest anything, came out at twice the
/// size so (8192 identifiers: 67803 bytes against the reference's 34837).
fn trainBinsFromProposal(comptime L: type, out_gpa: Allocator, work_gpa: Allocator, proposal: Proposal(L), ans_size_log: Bitlen) Allocator.Error![]bin_optimization.BinCompressionInfo(L) {
    defer work_gpa.free(proposal.bins_buf);
    defer if (proposal.plain) |plain| work_gpa.free(plain);
    const bins = proposal.bins_buf[0..proposal.bins_len];
    var cost: f32 = undefined;
    const plain = proposal.plain orelse return bin_optimization.optimizeBinsCostedInto(L, out_gpa, work_gpa, bins, ans_size_log, &cost);
    if (sameBins(L, plain, bins)) return bin_optimization.optimizeBinsCostedInto(L, out_gpa, work_gpa, bins, ans_size_log, &cost);
    // Optimize both candidates in `work_gpa` so the discarded one never leaks
    // into `out_gpa` when `out_gpa` is an arena (`ChunkMemory`).
    const infos = try bin_optimization.optimizeBinsCosted(L, work_gpa, bins, ans_size_log, &cost);
    errdefer work_gpa.free(infos);
    var plain_cost: f32 = undefined;
    const plain_infos = try bin_optimization.optimizeBinsCosted(L, work_gpa, plain, ans_size_log, &plain_cost);
    const chosen = if (plain_cost < cost) blk: {
        work_gpa.free(infos);
        break :blk plain_infos;
    } else blk: {
        work_gpa.free(plain_infos);
        break :blk infos;
    };
    if (out_gpa.ptr == work_gpa.ptr and out_gpa.vtable == work_gpa.vtable) return chosen;
    defer work_gpa.free(chosen);
    return out_gpa.dupe(bin_optimization.BinCompressionInfo(L), chosen);
}

fn trainBins(comptime L: type, out_gpa: Allocator, work_gpa: Allocator, latents: []L, bins_log: Bitlen, bin_spec: BinSpec, ans_size_log: Bitlen, method: histogram_mod.Method(L)) Allocator.Error![]bin_optimization.BinCompressionInfo(L) {
    const proposal = try propose(L, work_gpa, latents, bins_log, bin_spec, method, method.isDense(latents.len));
    return trainBinsFromProposal(L, out_gpa, work_gpa, proposal, ans_size_log);
}

/// The bins to choose the final ones from, at most `1 << bins_log` of them,
/// built by `method`; and, beside bins by cost, the plain ones of equal
/// count (null where `bins` are the plain ones). Which bins come out depends on the latents
/// and on `dense`, which is a fact about them, and not on the method: every
/// build must write the same file, and builds differ in the method they
/// find fastest.
fn Proposal(comptime L: type) type {
    return struct {
        bins_buf: []histogram_mod.HistogramBin(L),
        bins_len: usize,
        plain: ?[]histogram_mod.HistogramBin(L),
    };
}

fn proposeFromCountTable(
    comptime L: type,
    gpa: Allocator,
    n_latents: usize,
    bins_log: Bitlen,
    bin_spec: BinSpec,
    range: histogram_mod.CountedRange(L),
    table: *const histogram_mod.CountTable,
) Allocator.Error!Proposal(L) {
    const fine_log = fineBinsLog(n_latents, bins_log);
    const plain = try table.buildHistogram(L, gpa, n_latents, bins_log, range);
    if (bin_spec == .equal_count or fine_log == bins_log) {
        return .{ .bins_buf = plain, .bins_len = plain.len, .plain = null };
    }
    errdefer gpa.free(plain);
    const max_bins = @as(usize, 1) << @intCast(bins_log);
    const dense = range.isDense(n_latents);
    if (!dense and (plain.len <= 1 or plain.len > max_bins - max_bins / 8)) {
        return .{ .bins_buf = plain, .bins_len = plain.len, .plain = null };
    }
    const fine = try table.buildHistogram(L, gpa, n_latents, fine_log, range);
    const merged_n = histogram_mod.mergeByCost(L, fine, max_bins);
    return .{ .bins_buf = fine, .bins_len = merged_n, .plain = plain };
}

fn propose(
    comptime L: type,
    gpa: Allocator,
    latents: []L,
    bins_log: Bitlen,
    bin_spec: BinSpec,
    method: histogram_mod.Method(L),
    dense: bool,
) Allocator.Error!Proposal(L) {
    const fine_log = fineBinsLog(latents.len, bins_log);
    if (bin_spec == .equal_count or fine_log == bins_log) {
        const bins = try histogram_mod.histogramBy(L, gpa, latents, bins_log, method);
        return .{ .bins_buf = bins, .bins_len = bins.len, .plain = null };
    }
    const max_bins = @as(usize, 1) << @intCast(bins_log);
    switch (method) {
        .counting => |range| {
            if (range.n_values == 1) {
                const bins = try histogram_mod.histogramBy(L, gpa, latents, bins_log, method);
                return .{ .bins_buf = bins, .bins_len = bins.len, .plain = null };
            }
            var table = try histogram_mod.CountTable.init(L, gpa, latents, range);
            defer table.deinit(gpa);
            const plain = try table.buildHistogram(L, gpa, latents.len, bins_log, range);
            errdefer gpa.free(plain);
            if (!dense and (plain.len <= 1 or plain.len > max_bins - max_bins / 8)) {
                return .{ .bins_buf = plain, .bins_len = plain.len, .plain = null };
            }
            const fine = try table.buildHistogram(L, gpa, latents.len, fine_log, range);
            const merged_n = histogram_mod.mergeByCost(L, fine, max_bins);
            return .{ .bins_buf = fine, .bins_len = merged_n, .plain = plain };
        },
        .quicksort => {
            const plain = try histogram_mod.histogramBy(L, gpa, latents, bins_log, method);
            errdefer gpa.free(plain);
            if (!dense and (plain.len <= 1 or plain.len > max_bins - max_bins / 8)) {
                return .{ .bins_buf = plain, .bins_len = plain.len, .plain = null };
            }
            // `latents` is already partitioned into `plain`'s bins, so refine
            // each L1-resident slice by 2 levels instead of re-partitioning from 0.
            const fine = try histogram_mod.refineBins(L, gpa, latents, plain, fine_log);
            const merged_n = histogram_mod.mergeByCost(L, fine, max_bins);
            return .{ .bins_buf = fine, .bins_len = merged_n, .plain = plain };
        },
    }
}

/// The bins `propose` proposes for `bin_spec`.
fn proposeBinsBy(
    comptime L: type,
    gpa: Allocator,
    latents: []L,
    bins_log: Bitlen,
    bin_spec: BinSpec,
    method: histogram_mod.Method(L),
    dense: bool,
) Allocator.Error![]histogram_mod.HistogramBin(L) {
    const proposal = try propose(L, gpa, latents, bins_log, bin_spec, method, dense);
    if (proposal.plain) |plain| gpa.free(plain);
    return gpa.realloc(proposal.bins_buf, proposal.bins_len);
}

/// Trains bins for `latents`, which are reordered in the process. No latents
/// give no bins. The result is allocated with `gpa` and owned by the caller.
pub noinline fn trainInfos(comptime L: type, gpa: Allocator, latents: []L, unoptimized_bins_log: Bitlen, bin_spec: BinSpec) Allocator.Error!Trained(L) {
    return trainInfosInto(L, gpa, gpa, latents, unoptimized_bins_log, bin_spec);
}

/// Lightweight result for `choose.estimateVar`: omits the `counts` allocation.
pub fn TrainedEstimate(comptime L: type) type {
    return struct {
        infos: []bin_optimization.BinCompressionInfo(L),
        ans_size_log: Bitlen,

        pub fn deinit(self: *@This(), gpa: Allocator) void {
            gpa.free(self.infos);
            self.* = .{ .infos = &.{}, .ans_size_log = 0 };
        }
    };
}

/// Trains equal-count bins for delta cost estimation without allocating `counts`.
pub noinline fn trainInfosForEstimate(comptime L: type, gpa: Allocator, latents: []L, unoptimized_bins_log: Bitlen) Allocator.Error!TrainedEstimate(L) {
    if (latents.len == 0) return .{ .infos = &.{}, .ans_size_log = 0 };
    const estimated_ans_size_log = estimateAnsSizeLog(latents.len, unoptimized_bins_log);
    const infos = try trainBins(L, gpa, gpa, latents, unoptimized_bins_log, .equal_count, estimated_ans_size_log, .of(latents));
    errdefer gpa.free(infos);

    var stack_counts: [256]Weight = undefined;
    var stack_weights: [256]Weight = undefined;
    const heap_counts = if (infos.len > stack_counts.len) try gpa.alloc(Weight, infos.len) else null;
    defer if (heap_counts) |buf| gpa.free(buf);
    const heap_weights = if (infos.len > stack_weights.len) try gpa.alloc(Weight, infos.len) else null;
    defer if (heap_weights) |buf| gpa.free(buf);
    const counts = heap_counts orelse stack_counts[0..infos.len];
    const weights = heap_weights orelse stack_weights[0..infos.len];
    for (counts, infos) |*count, info| count.* = info.weight;
    const ans_size_log = try ans.quantizeWeights(gpa, counts, latents.len, estimated_ans_size_log, weights);
    for (infos, weights) |*info, weight| info.weight = weight;
    return .{ .infos = infos, .ans_size_log = ans_size_log };
}

/// `trainInfos` separating `out_gpa` (for the returned `Trained` slices) from
/// `work_gpa` (for temporaries).
pub noinline fn trainInfosInto(comptime L: type, out_gpa: Allocator, work_gpa: Allocator, latents: []L, unoptimized_bins_log: Bitlen, bin_spec: BinSpec) Allocator.Error!Trained(L) {
    if (latents.len == 0) return .{ .infos = &.{}, .ans_size_log = 0, .counts = &.{} };
    return trainInfosIntoWithMethod(L, out_gpa, work_gpa, latents, unoptimized_bins_log, bin_spec, .of(latents));
}

/// Trains bins directly from a pre-populated `CountTable` (multi-page chunks
/// with `.counting` avoid copying all pages into a contiguous buffer).
pub noinline fn trainInfosFromCountTable(
    comptime L: type,
    out_gpa: Allocator,
    work_gpa: Allocator,
    n_latents: usize,
    unoptimized_bins_log: Bitlen,
    bin_spec: BinSpec,
    range: histogram_mod.CountedRange(L),
    table: *const histogram_mod.CountTable,
) Allocator.Error!Trained(L) {
    if (n_latents == 0) return .{ .infos = &.{}, .ans_size_log = 0, .counts = &.{} };
    const estimated_ans_size_log = estimateAnsSizeLog(n_latents, unoptimized_bins_log);
    const proposal = try proposeFromCountTable(L, work_gpa, n_latents, unoptimized_bins_log, bin_spec, range, table);
    const infos = try trainBinsFromProposal(L, out_gpa, work_gpa, proposal, estimated_ans_size_log);
    errdefer out_gpa.free(infos);
    return finalizeTrained(L, out_gpa, work_gpa, infos, n_latents, estimated_ans_size_log);
}

fn finalizeTrained(
    comptime L: type,
    out_gpa: Allocator,
    work_gpa: Allocator,
    infos: []bin_optimization.BinCompressionInfo(L),
    n_latents: usize,
    estimated_ans_size_log: Bitlen,
) Allocator.Error!Trained(L) {
    const counts = try out_gpa.alloc(Weight, infos.len);
    errdefer out_gpa.free(counts);
    for (counts, infos) |*count, info| count.* = info.weight;
    var stack_weights: [256]Weight = undefined;
    const heap_weights = if (infos.len > stack_weights.len) try work_gpa.alloc(Weight, infos.len) else null;
    defer if (heap_weights) |buf| work_gpa.free(buf);
    const weights = heap_weights orelse stack_weights[0..infos.len];
    const ans_size_log = try ans.quantizeWeights(work_gpa, counts, n_latents, estimated_ans_size_log, weights);
    for (infos, weights) |*info, weight| info.weight = weight;
    return .{ .infos = infos, .ans_size_log = ans_size_log, .counts = counts };
}

/// `trainInfosInto` using a histogram method already determined for `latents`.
/// When `method == .counting`, `latents` is never mutated.
pub noinline fn trainInfosIntoWithMethod(
    comptime L: type,
    out_gpa: Allocator,
    work_gpa: Allocator,
    latents: []L,
    unoptimized_bins_log: Bitlen,
    bin_spec: BinSpec,
    method: histogram_mod.Method(L),
) Allocator.Error!Trained(L) {
    if (latents.len == 0) return .{ .infos = &.{}, .ans_size_log = 0, .counts = &.{} };
    const estimated_ans_size_log = estimateAnsSizeLog(latents.len, unoptimized_bins_log);
    const infos = try trainBins(L, out_gpa, work_gpa, latents, unoptimized_bins_log, bin_spec, estimated_ans_size_log, method);
    errdefer out_gpa.free(infos);
    return finalizeTrained(L, out_gpa, work_gpa, infos, latents.len, estimated_ans_size_log);
}

test "proposeBins gives the same bins whichever way the histograms are built" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0xb175);
    const random = prng.random();
    inline for (.{ u16, u32, u64 }) |L| {
        // Values per latent: counted by every build, by some, by none.
        for ([_]usize{ 1, 3, 6, 12, 40 }) |sparsity| {
            for ([_]usize{ 40, 700, 5000 }) |n| {
                const latents = try gpa.alloc(L, n);
                defer gpa.free(latents);
                const span = @min(n * sparsity, 60_000);
                for (latents) |*latent| latent.* = @intCast(1000 + @min(random.uintLessThan(usize, span), random.uintLessThan(usize, span)));
                const copy = try gpa.dupe(L, latents);
                defer gpa.free(copy);
                const min = std.mem.min(L, latents);
                const range: histogram_mod.CountedRange(L) = .{ .min = min, .n_values = @as(usize, @intCast(std.mem.max(L, latents) - min)) + 1 };
                const dense = range.isDense(n);
                for ([_]Bitlen{ 2, 5, 8 }) |bins_log| {
                    const counted = try proposeBinsBy(L, gpa, latents, bins_log, .cost_balanced, .{ .counting = range }, dense);
                    defer gpa.free(counted);
                    const partitioned = try proposeBinsBy(L, gpa, copy, bins_log, .cost_balanced, .{ .quicksort = null }, dense);
                    defer gpa.free(partitioned);
                    try std.testing.expectEqualSlices(histogram_mod.HistogramBin(L), partitioned, counted);
                }
            }
        }
    }
}

test "fineBinsLog refines only where there is something to refine" {
    try std.testing.expectEqual(@as(Bitlen, 10), fineBinsLog(1 << 18, 8));
    // Too few bins to merge, and too few latents for finer ones.
    try std.testing.expectEqual(@as(Bitlen, 2), fineBinsLog(1 << 18, 2));
    try std.testing.expectEqual(@as(Bitlen, 8), fineBinsLog(1000, 8));
    try std.testing.expectEqual(@as(Bitlen, 9), fineBinsLog(1 << 11, 8));
    try std.testing.expectEqual(@as(Bitlen, 8), fineBinsLog(1, 8));
}

test "estimateAnsSizeLog is capped by the level, the bins and the data" {
    try std.testing.expectEqual(@as(Bitlen, 0), estimateAnsSizeLog(1, 8));
    try std.testing.expectEqual(@as(Bitlen, 1), estimateAnsSizeLog(2, 8));
    try std.testing.expectEqual(@as(Bitlen, 10), estimateAnsSizeLog(1 << 20, 8));
    try std.testing.expectEqual(@as(Bitlen, 12), estimateAnsSizeLog(1 << 20, 12));
    try std.testing.expectEqual(@as(Bitlen, 7), estimateAnsSizeLog(100, 12));
    try std.testing.expectEqual(@as(Bitlen, 2), estimateAnsSizeLog(1 << 20, 0));
}
