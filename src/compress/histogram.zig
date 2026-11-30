//! Builds a histogram of a chunk's latents: up to `2^n_bins_log` bins of
//! roughly equal count, each with a tight range and an exact count.
//!
//! A full sort would do, but it is needlessly slow: the latents inside a bin
//! need no order. A quicksort that stops recursing as soon as a slice falls
//! into a single bin does a fraction of the work.
//!
//! Latents that span few distinct values (bytes, 16-bit samples, small
//! deltas) are not even partitioned: counting how often each value occurs
//! gives the same bins several times faster. Both ways depend only on the
//! sorted order of the latents, so they agree bin for bin.

const std = @import("std");
const Allocator = std.mem.Allocator;
const constants = @import("../constants.zig");
const sort_utils = @import("sort_utils.zig");
const simd = @import("../simd.zig");
const Bitlen = constants.Bitlen;

pub fn HistogramBin(comptime L: type) type {
    return struct {
        count: usize,
        lower: L,
        upper: L,
    };
}

/// What is known about the range of a slice: a loose bound holds for every
/// latent, a tight one is also attained.
fn Bound(comptime L: type) type {
    return union(enum) {
        loose: L,
        tight: L,

        fn value(self: @This()) L {
            return switch (self) {
                inline else => |v| v,
            };
        }
    };
}

fn Builder(comptime L: type) type {
    return struct {
        n: u64,
        /// Exact ceiling reciprocal `ceil(2^64 / n)` for `n >= 2` (exact for
        /// all chunk counts `n <= 2^24` and `n_bins_log <= 12`).
        n_recip: u64,
        n_bins_log: Bitlen,
        /// Latents applied so far; they are applied in ascending order.
        n_applied: usize = 0,
        next_avail_bin_idx: usize = 0,
        /// Incremental target bin and its full cumulative count: avoids
        /// hardware division in `applyCounted` and `applyQuicksortRecurse`.
        target_bin_idx: usize = 0,
        target_c_count: usize = 0,
        incomplete_bin: ?HistogramBin(L) = null,
        /// Has room for every bin up front.
        dst: std.ArrayList(HistogramBin(L)),

        const Self = @This();
        const BoundL = Bound(L);

        fn init(gpa: Allocator, n: usize, n_bins_log: Bitlen) Allocator.Error!Self {
            return initWithCap(gpa, n, @min(n, @as(usize, 1) << @intCast(n_bins_log)), n_bins_log);
        }

        fn initWithCap(gpa: Allocator, n: usize, max_bins: usize, n_bins_log: Bitlen) Allocator.Error!Self {
            const n64: u64 = n;
            const n_recip: u64 = if (n64 >= 2) @intCast(((@as(u128, 1) << 64) + n64 - 1) / n64) else 0;
            var self: Self = .{
                .n = n64,
                .n_recip = n_recip,
                .n_bins_log = n_bins_log,
                .dst = try .initCapacity(gpa, max_bins),
            };
            if (n > 0) self.target_c_count = self.cCount(0);
            return self;
        }

        /// Adds `count` latents of the range `[lower, upper]` to the open
        /// bin, opening it if need be. `lower` only matters to a new bin.
        fn extendOpenBin(self: *Self, count: usize, lower: L, upper: L) void {
            if (self.incomplete_bin) |*bin| {
                bin.upper = upper;
                bin.count += count;
            } else {
                self.incomplete_bin = .{ .count = count, .lower = lower, .upper = upper };
            }
            self.n_applied += count;
        }

        /// Adds a slice to the open bin. Every latent of the slice is at
        /// least as large as all the latents applied before.
        fn applyIncomplete(self: *Self, latents: []const L, lower: BoundL, upper: BoundL) void {
            if (latents.len == 0) return;
            const tight_upper = switch (upper) {
                .loose => Extremes(L).one(.max, latents),
                .tight => |v| v,
            };
            const tight_lower: L = if (self.incomplete_bin != null) 0 else switch (lower) {
                .loose => Extremes(L).one(.min, latents),
                .tight => |v| v,
            };
            self.extendOpenBin(latents.len, tight_lower, tight_upper);
        }

        /// Closes the open bin, if any, as bin `bin_idx`. Returns whether
        /// there was one.
        fn completeBin(self: *Self, bin_idx: usize) bool {
            const bin = self.incomplete_bin orelse return false;
            std.debug.assert(bin_idx >= self.next_avail_bin_idx);
            self.next_avail_bin_idx = bin_idx + 1;
            self.dst.appendAssumeCapacity(bin);
            self.incomplete_bin = null;
            return true;
        }

        /// The bin the latent of cumulative count `c_count` belongs to.
        inline fn binIdx(self: *const Self, c_count: usize) usize {
            if (self.n <= 1) return 0;
            const num = @as(u64, c_count) << @intCast(self.n_bins_log);
            // Exact for all `n <= 2^24` and `n_bins_log <= 12` (`num < 2^36`).
            if (self.n <= (1 << 24) and self.n_bins_log <= 12) {
                return @intCast((@as(u128, num) * self.n_recip) >> 64);
            }
            return @intCast(num / self.n);
        }

        /// The cumulative count at which bin `bin_idx` is full:
        /// `ceil((bin_idx + 1) * n / n_bins)`.
        inline fn cCount(self: *const Self, bin_idx: usize) usize {
            const n_bins = @as(u64, 1) << @intCast(self.n_bins_log);
            return @intCast((@as(u64, bin_idx + 1) * self.n + n_bins - 1) >> @intCast(self.n_bins_log));
        }

        inline fn advanceTarget(self: *Self) void {
            if (self.n_applied >= self.n) return;
            while (self.target_c_count <= self.n_applied) {
                self.target_bin_idx += 1;
                self.target_c_count = self.cCount(self.target_bin_idx);
            }
        }

        /// Applies a run of `count` latents equal to `value`. A run is
        /// never split across bins: it goes to the bin its middle falls into.
        fn applyRun(self: *Self, value: L, count: usize) void {
            const start = self.n_applied;
            var bin_idx = self.binIdx(start + count / 2);
            if (bin_idx > self.next_avail_bin_idx) {
                // The previous index is free: close what is open under it,
                // or else take it for this run.
                if (!self.completeBin(bin_idx - 1)) bin_idx -= 1;
            }
            self.extendOpenBin(count, value, value);
            if (start + count >= self.cCount(bin_idx)) _ = self.completeBin(bin_idx);
            if (self.n_applied < self.n) {
                self.target_bin_idx = self.binIdx(self.n_applied);
                self.target_c_count = self.cCount(self.target_bin_idx);
            }
        }

        /// Applies all `count` latents equal to `value`, the next value in
        /// ascending order, exactly as the quicksort ends up applying them:
        /// to the open bin if they fit into it, as a run otherwise.
        inline fn applyCounted(self: *Self, value: L, count: usize) void {
            const target_c_count = self.target_c_count;
            const end = self.n_applied + count;
            if (end > target_c_count) return self.applyRun(value, count);
            self.extendOpenBin(count, value, value);
            if (end == target_c_count) {
                _ = self.completeBin(self.target_bin_idx);
                self.advanceTarget();
            }
        }

        /// Applies a sorted slice of whole runs run by run, which is what
        /// the quicksort amounts to. The bins are thus a function of the latents alone,
        /// whichever way they were ordered. (Upstream pco applies sorted
        /// slices by a rule of their own, so there the bins also depend on
        /// whether bad pivots forced the heapsort.)
        fn applySorted(self: *Self, sorted: []const L) void {
            var start: usize = 0;
            while (start < sorted.len) {
                var end = start + 1;
                while (end < sorted.len and sorted[end] == sorted[start]) end += 1;
                self.applyCounted(sorted[start], end - start);
                start = end;
            }
        }

        /// Recursion depth is bounded: a good pivot shrinks the slice by at
        /// least an eighth, and after `bad_pivot_limit` bad ones the slice is
        /// heapsorted instead.
        fn applyQuicksortRecurse(self: *Self, latents: []L, lower: BoundL, upper: BoundL, bad_pivot_limit: u32) void {
            if (latents.len == 0) return;
            const target_c_count = self.target_c_count;
            const end = self.n_applied + latents.len;
            if (end <= target_c_count) {
                // The whole slice lies in one bin: no need to order it.
                self.applyIncomplete(latents, lower, upper);
                if (end == target_c_count) {
                    _ = self.completeBin(self.target_bin_idx);
                    self.advanceTarget();
                }
                return;
            }
            const loose_lower = lower.value();
            if (loose_lower == upper.value() or latents.len == 1) return self.applyRun(latents[0], latents.len);

            const tentative_pivot = sort_utils.choosePivot(L, latents);
            // A pivot equal to the lower bound would leave the left side
            // empty, so then the split is "equal to the pivot" against "above".
            const pivot_is_above = tentative_pivot > loose_lower;
            const pivot = if (pivot_is_above) tentative_pivot else tentative_pivot + 1;
            const left_upper: BoundL = if (pivot_is_above) .{ .loose = tentative_pivot - 1 } else .{ .tight = tentative_pivot };
            const right_lower: BoundL = if (pivot_is_above) .{ .tight = tentative_pivot } else .{ .loose = tentative_pivot + 1 };
            const split = sort_utils.partition(L, latents, pivot);
            const left = latents[0..split.left_n];
            const right = latents[split.left_n..];
            var limit = bad_pivot_limit;
            if (split.was_bad_pivot) {
                limit -= 1;
                if (limit == 0) {
                    sort_utils.heapsort(L, left);
                    sort_utils.heapsort(L, right);
                    return self.applySorted(latents);
                }
                sort_utils.breakPatterns(L, left);
                sort_utils.breakPatterns(L, right);
            }
            self.applyQuicksortRecurse(left, lower, left_upper, limit);
            self.applyQuicksortRecurse(right, right_lower, upper, limit);
        }
    };
}

/// Explicit vectors for minima and maxima: AVX2 has no unsigned 64-bit
/// minimum or maximum, and for want of one the compiler leaves a plain loop
/// scalar. Several accumulators take turns, because a 64-bit minimum is a
/// comparison and a blend, and one accumulator would wait for itself.
pub fn Extremes(comptime L: type) type {
    return struct {
        const lanes = simd.lanes(L) orelse 1;
        const V = @Vector(lanes, L);
        const accumulators = 4;
        const step = accumulators * lanes;

        /// The smallest or the largest latent of a non-empty slice.
        pub fn one(comptime which: enum { min, max }, latents: []const L) L {
            const start: L = if (which == .min) std.math.maxInt(L) else 0;
            var result = start;
            var i: usize = 0;
            if (latents.len >= step) {
                var best: [accumulators]V = @splat(@splat(start));
                while (i + step <= latents.len) : (i += step) {
                    inline for (&best, 0..) |*acc, j| {
                        const chunk: V = latents[i + j * lanes ..][0..lanes].*;
                        acc.* = if (which == .min) @min(acc.*, chunk) else @max(acc.*, chunk);
                    }
                }
                inline for (best) |acc| {
                    const reduced = @reduce(if (which == .min) .Min else .Max, acc);
                    result = if (which == .min) @min(result, reduced) else @max(result, reduced);
                }
            }
            for (latents[i..]) |latent| result = if (which == .min) @min(result, latent) else @max(result, latent);
            return result;
        }

        /// The smallest and the largest latent of a non-empty slice, in one
        /// pass.
        pub fn both(latents: []const L) struct { min: L, max: L } {
            var min: L = std.math.maxInt(L);
            var max: L = 0;
            var i: usize = 0;
            if (latents.len >= step) {
                var lows: [accumulators]V = @splat(@splat(std.math.maxInt(L)));
                var highs: [accumulators]V = @splat(@splat(0));
                while (i + step <= latents.len) : (i += step) {
                    inline for (&lows, &highs, 0..) |*low, *high, j| {
                        const chunk: V = latents[i + j * lanes ..][0..lanes].*;
                        low.* = @min(low.*, chunk);
                        high.* = @max(high.*, chunk);
                    }
                }
                inline for (lows, highs) |low, high| {
                    min = @min(min, @reduce(.Min, low));
                    max = @max(max, @reduce(.Max, high));
                }
            }
            for (latents[i..]) |latent| {
                min = @min(min, latent);
                max = @max(max, latent);
            }
            return .{ .min = min, .max = max };
        }
    };
}

/// Computes the histogram of `latents`, reordering them in the process.
/// Each bin has a tight range; ranges do not overlap and ascend. The caller
/// owns the result.
pub noinline fn histogram(comptime L: type, gpa: Allocator, latents: []L, n_bins_log: Bitlen) Allocator.Error![]HistogramBin(L) {
    return histogramBy(L, gpa, latents, n_bins_log, .of(latents));
}

/// What a bin costs to encode into, up to a constant factor: its count
/// times the bits of an offset within it, and at least one bit, so that a
/// bin of a single value still weighs by its count.
fn binCost(comptime L: type, bin: HistogramBin(L)) f64 {
    const offset_bits: u32 = @as(u32, @bitSizeOf(L)) - @clz(bin.upper - bin.lower);
    return @as(f64, @floatFromInt(bin.count)) * @as(f64, @floatFromInt(@max(offset_bits, 1)));
}

/// Merges neighbouring bins in place into at most `max_bins` groups of
/// about equal cost and returns how many there are. Wide bins thus stay
/// apart, where a boundary saves the most, and narrow ones merge.
pub fn mergeByCost(comptime L: type, bins: []HistogramBin(L), max_bins: usize) usize {
    std.debug.assert(max_bins > 0);
    if (bins.len <= max_bins) return bins.len;
    var total: f64 = 0.0;
    for (bins) |bin| total += binCost(L, bin);
    const share_n: f64 = @floatFromInt(max_bins);
    var merged_n: usize = 0;
    var spent: f64 = 0.0;
    var open: ?HistogramBin(L) = null;
    for (bins) |bin| {
        if (open) |*group| {
            group.count += bin.count;
            group.upper = bin.upper;
        } else {
            open = bin;
        }
        spent += binCost(L, bin);
        // A group closes once the cost so far reaches its share of the
        // total. The last bin brings the cost to the total exactly, so it
        // closes a group, the `max_bins`-th at the latest.
        if (spent * share_n >= total * @as(f64, @floatFromInt(merged_n + 1))) {
            bins[merged_n] = open.?;
            merged_n += 1;
            open = null;
        }
    }
    std.debug.assert(open == null and merged_n <= max_bins);
    return merged_n;
}

pub fn ExtremesRange(comptime L: type) type {
    return struct {
        min: L,
        max: L,
    };
}

/// How the histogram of some latents is built. Both ways give the same
/// bins; which is faster shows at one look at the latents, and differs from
/// build to build. Whatever shapes the output must therefore not go by the
/// method, only by `isDense`.
pub fn Method(comptime L: type) type {
    return union(enum) {
        /// Partition until every slice falls into one bin. Each doubling of
        /// the count of bins costs another pass. Optionally carries already-
        /// known tight `(min, max)` bounds.
        quicksort: ?ExtremesRange(L),
        /// Count how often each value of a narrow range occurs. The count
        /// of bins hardly matters to the time.
        counting: CountedRange(L),

        pub fn of(latents: []const L) @This() {
            if (latents.len == 0) return .{ .quicksort = null };
            const extremes = Extremes(L).both(latents);
            return fromExtremes(latents.len, extremes.min, extremes.max);
        }

        pub fn fromExtremes(n_latents: usize, min: L, max: L) @This() {
            if (CountedRange(L).fromExtremes(n_latents, min, max)) |range| {
                return .{ .counting = range };
            }
            return .{ .quicksort = .{ .min = min, .max = max } };
        }

        /// Whether the `n_latents` latents this method was found for are
        /// counted in every build; see `CountedRange.isDense`.
        pub fn isDense(self: @This(), n_latents: usize) bool {
            return switch (self) {
                .quicksort => false,
                .counting => |range| range.isDense(n_latents),
            };
        }
    };
}

/// `histogram` by a method found earlier with `Method(L).of` for the same
/// latents, in whatever order they are by now.
pub fn histogramBy(comptime L: type, gpa: Allocator, latents: []L, n_bins_log: Bitlen, method: Method(L)) Allocator.Error![]HistogramBin(L) {
    var builder = try Builder(L).init(gpa, latents.len, n_bins_log);
    errdefer builder.dst.deinit(gpa);
    switch (method) {
        .quicksort => |known| {
            const bad_pivot_limit = 1 + std.math.log2_int(usize, latents.len + 1);
            const lo: Bound(L) = if (known) |r| .{ .tight = r.min } else .{ .loose = 0 };
            const hi: Bound(L) = if (known) |r| .{ .tight = r.max } else .{ .loose = std.math.maxInt(L) };
            builder.applyQuicksortRecurse(latents, lo, hi, bad_pivot_limit);
        },
        .counting => |range| try applyByCounting(L, gpa, &builder, latents, range),
    }
    std.debug.assert(builder.incomplete_bin == null);
    return builder.dst.toOwnedSlice(gpa);
}

/// Refines an already-partitioned histogram `coarse` (produced by `.quicksort`
/// on `latents`) to `fine_log` bins by partitioning each L1-resident bin
/// slice in place instead of re-partitioning all of `latents` from level 0.
pub fn refineBins(
    comptime L: type,
    gpa: Allocator,
    latents: []L,
    coarse: []const HistogramBin(L),
    fine_log: Bitlen,
) Allocator.Error![]HistogramBin(L) {
    var builder = try Builder(L).init(gpa, latents.len, fine_log);
    errdefer builder.dst.deinit(gpa);
    var offset: usize = 0;
    for (coarse) |bin| {
        const slice = latents[offset .. offset + bin.count];
        offset += bin.count;
        if (bin.lower == bin.upper) {
            builder.applyCounted(bin.lower, bin.count);
        } else {
            const bad_pivot_limit = 1 + std.math.log2_int(usize, slice.len + 1);
            builder.applyQuicksortRecurse(slice, .{ .tight = bin.lower }, .{ .tight = bin.upper }, bad_pivot_limit);
        }
    }
    std.debug.assert(offset == latents.len and builder.incomplete_bin == null);
    return builder.dst.toOwnedSlice(gpa);
}

/// A range of latent values narrow enough to count each value of.
pub fn CountedRange(comptime L: type) type {
    return struct {
        min: L,
        /// The count of values in the range, `max - min + 1`.
        n_values: usize,

        /// Counting pays for itself from a few dozen latents on.
        const min_latents = 32;
        /// Keeps the counters within the L2 cache.
        const max_values = 1 << 16;
        /// Clearing and scanning the counters must stay cheap next to the
        /// passes of the quicksort over the latents, which are several
        /// times cheaper where the partitioning is vectorized. For 16-bit
        /// latents `isDense` keeps 16 across all builds so decisions and
        /// compressed bytes remain cross-build identical.
        const max_values_per_latent = if (@bitSizeOf(L) > 16 and sort_utils.hasVectorPartition(L)) 4 else 16;
        /// The strictest that limit is in any build: 8 and 16-bit latents
        /// keep 16 across every build, while wider ones use 4 where some
        /// builds partition with vectors. Latents within it are counted by
        /// every build, which makes it a fact about the data and not about
        /// the build.
        const dense_values_per_latent = if (@bitSizeOf(L) <= 16) 16 else 4;

        comptime {
            std.debug.assert(dense_values_per_latent <= max_values_per_latent);
        }

        /// Whether `n_latents` latents fill the range so densely that every
        /// build counts them.
        pub fn isDense(self: @This(), n_latents: usize) bool {
            return n_latents >= min_latents and (self.n_values - 1) / dense_values_per_latent < n_latents;
        }

        pub fn fromExtremes(n_latents: usize, min: L, max: L) ?@This() {
            if (n_latents < min_latents) return null;
            const span = max - min;
            if (span >= max_values or span / max_values_per_latent >= n_latents) return null;
            return .{ .min = min, .n_values = @as(usize, @intCast(span)) + 1 };
        }

        /// The range of `latents` if counting beats partitioning for them.
        fn of(latents: []const L) ?@This() {
            if (latents.len < min_latents) return null;
            const extremes = Extremes(L).both(latents);
            return fromExtremes(latents.len, extremes.min, extremes.max);
        }
    };
}

/// Frequency table produced by `CountTable.init`: uses `u16` counters when
/// `n_latents < 65536`, stack storage when `n_values <= 256`, and a single
/// table when `n_values > 4096` so 16-bit tables stay inside L2 cache.
pub const CountTable = struct {
    storage: union(enum) {
        stack_u16: struct { buf: [512]u16, len: usize },
        stack_u32: struct { buf: [512]u32, len: usize },
        heap_u16: []u16,
        heap_u32: []u32,
    },
    dual: bool,
    n_values: usize,

    const stack_max_values = 256;
    const dual_max_values = 4096;

    pub fn deinit(self: *CountTable, gpa: Allocator) void {
        switch (self.storage) {
            .heap_u16 => |buf| gpa.free(buf),
            .heap_u32 => |buf| gpa.free(buf),
            .stack_u16, .stack_u32 => {},
        }
        self.* = undefined;
    }

    pub fn init(comptime L: type, gpa: Allocator, latents: []const L, range: CountedRange(L)) Allocator.Error!CountTable {
        const dual = range.n_values <= dual_max_values;
        const total_len = if (dual) 2 * range.n_values else range.n_values;
        const small_count = latents.len <= std.math.maxInt(u16);
        var table: CountTable = .{
            .storage = if (range.n_values <= stack_max_values)
                if (small_count) .{ .stack_u16 = .{ .buf = undefined, .len = total_len } } else .{ .stack_u32 = .{ .buf = undefined, .len = total_len } }
            else if (small_count)
                .{ .heap_u16 = try gpa.alloc(u16, total_len) }
            else
                .{ .heap_u32 = try gpa.alloc(u32, total_len) },
            .dual = dual,
            .n_values = range.n_values,
        };
        table.zero();
        table.addSlice(L, latents, range.min);
        return table;
    }

    pub fn initEmpty(gpa: Allocator, n_latents: usize, n_values: usize) Allocator.Error!CountTable {
        const dual = n_values <= dual_max_values;
        const total_len = if (dual) 2 * n_values else n_values;
        const small_count = n_latents <= std.math.maxInt(u16);
        var table: CountTable = .{
            .storage = if (n_values <= stack_max_values)
                if (small_count) .{ .stack_u16 = .{ .buf = undefined, .len = total_len } } else .{ .stack_u32 = .{ .buf = undefined, .len = total_len } }
            else if (small_count)
                .{ .heap_u16 = try gpa.alloc(u16, total_len) }
            else
                .{ .heap_u32 = try gpa.alloc(u32, total_len) },
            .dual = dual,
            .n_values = n_values,
        };
        table.zero();
        return table;
    }

    fn zero(self: *CountTable) void {
        switch (self.storage) {
            .stack_u16 => |*s| @memset(s.buf[0..s.len], 0),
            .stack_u32 => |*s| @memset(s.buf[0..s.len], 0),
            .heap_u16 => |buf| @memset(buf, 0),
            .heap_u32 => |buf| @memset(buf, 0),
        }
    }

    pub fn addSlice(self: *CountTable, comptime L: type, latents: []const L, min: L) void {
        switch (self.storage) {
            .stack_u16 => |*s| countInto(L, u16, s.buf[0..s.len], self.n_values, self.dual, latents, min),
            .stack_u32 => |*s| countInto(L, u32, s.buf[0..s.len], self.n_values, self.dual, latents, min),
            .heap_u16 => |buf| countInto(L, u16, buf, self.n_values, self.dual, latents, min),
            .heap_u32 => |buf| countInto(L, u32, buf, self.n_values, self.dual, latents, min),
        }
    }

    pub fn buildHistogram(self: *const CountTable, comptime L: type, gpa: Allocator, n_latents: usize, n_bins_log: Bitlen, range: CountedRange(L)) Allocator.Error![]HistogramBin(L) {
        var builder = try Builder(L).init(gpa, n_latents, n_bins_log);
        errdefer builder.dst.deinit(gpa);
        self.applyTo(L, &builder, range);
        std.debug.assert(builder.incomplete_bin == null);
        return builder.dst.toOwnedSlice(gpa);
    }

    fn applyTo(self: *const CountTable, comptime L: type, builder: *Builder(L), range: CountedRange(L)) void {
        switch (self.storage) {
            .stack_u16 => |*s| applyTypedCounts(L, u16, builder, range, s.buf[0..s.len], self.dual),
            .stack_u32 => |*s| applyTypedCounts(L, u32, builder, range, s.buf[0..s.len], self.dual),
            .heap_u16 => |buf| applyTypedCounts(L, u16, builder, range, buf, self.dual),
            .heap_u32 => |buf| applyTypedCounts(L, u32, builder, range, buf, self.dual),
        }
    }
};

fn countInto(comptime L: type, comptime C: type, counts: []C, n_values: usize, dual: bool, latents: []const L, min: L) void {
    if (dual) {
        const even = counts[0..n_values];
        const odd = counts[n_values..];
        var i: usize = 0;
        while (i + 2 <= latents.len) : (i += 2) {
            even[@intCast(latents[i] - min)] += 1;
            odd[@intCast(latents[i + 1] - min)] += 1;
        }
        if (i < latents.len) even[@intCast(latents[i] - min)] += 1;
    } else {
        for (latents) |latent| counts[@intCast(latent - min)] += 1;
    }
}

fn applyTypedCounts(comptime L: type, comptime C: type, builder: *Builder(L), range: CountedRange(L), counts: []const C, dual: bool) void {
    const n = range.n_values;
    const vec_lanes = simd.registerLanes(C) orelse 1;
    if (dual) {
        const even = counts[0..n];
        const odd = counts[n..];
        var offset: usize = 0;
        if (vec_lanes > 1) {
            const V = @Vector(vec_lanes, C);
            while (offset + vec_lanes <= n) : (offset += vec_lanes) {
                const e: V = even[offset..][0..vec_lanes].*;
                const o: V = odd[offset..][0..vec_lanes].*;
                if (@reduce(.Or, e | o) == 0) continue;
                for (0..vec_lanes) |k| {
                    const count = @as(usize, even[offset + k]) + odd[offset + k];
                    if (count != 0) builder.applyCounted(range.min + @as(L, @intCast(offset + k)), count);
                }
            }
        }
        while (offset < n) : (offset += 1) {
            const count = @as(usize, even[offset]) + odd[offset];
            if (count != 0) builder.applyCounted(range.min + @as(L, @intCast(offset)), count);
        }
    } else {
        var offset: usize = 0;
        if (vec_lanes > 1) {
            const V = @Vector(vec_lanes, C);
            while (offset + vec_lanes <= n) : (offset += vec_lanes) {
                const v: V = counts[offset..][0..vec_lanes].*;
                if (@reduce(.Or, v) == 0) continue;
                for (0..vec_lanes) |k| {
                    const count: usize = counts[offset + k];
                    if (count != 0) builder.applyCounted(range.min + @as(L, @intCast(offset + k)), count);
                }
            }
        }
        while (offset < n) : (offset += 1) {
            const count: usize = counts[offset];
            if (count != 0) builder.applyCounted(range.min + @as(L, @intCast(offset)), count);
        }
    }
}

/// Counts how often each value occurs and applies the values in ascending
/// order.
fn applyByCounting(comptime L: type, gpa: Allocator, builder: *Builder(L), latents: []const L, range: CountedRange(L)) Allocator.Error!void {
    if (range.n_values == 1) return builder.applyCounted(range.min, latents.len);
    var table = try CountTable.init(L, gpa, latents, range);
    defer table.deinit(gpa);
    table.applyTo(L, builder, range);
}

const TestBin = HistogramBin(u32);

fn testBin(count: usize, lower: u32, upper: u32) TestBin {
    return .{ .count = count, .lower = lower, .upper = upper };
}

fn expectSorted(slices: []const []const u32, n: usize, n_bins_log: Bitlen, expected: []const TestBin, incomplete: ?TestBin) !void {
    var builder = try Builder(u32).initWithCap(std.testing.allocator, n, @max(n, 16), n_bins_log);
    defer builder.dst.deinit(std.testing.allocator);
    for (slices) |slice| builder.applySorted(slice);
    try std.testing.expectEqualSlices(TestBin, expected, builder.dst.items);
    try std.testing.expectEqual(incomplete, builder.incomplete_bin);
}

test "Builder.binIdx and cCount" {
    var builder = try Builder(u32).init(std.testing.allocator, 41, 2);
    defer builder.dst.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), builder.binIdx(0));
    try std.testing.expectEqual(@as(usize, 0), builder.binIdx(10));
    try std.testing.expectEqual(@as(usize, 1), builder.binIdx(11));
    try std.testing.expectEqual(@as(usize, 11), builder.cCount(0));
    try std.testing.expectEqual(@as(usize, 2), builder.binIdx(30));
    try std.testing.expectEqual(@as(usize, 3), builder.binIdx(31));
    try std.testing.expectEqual(@as(usize, 3), builder.binIdx(40));
    try std.testing.expectEqual(@as(usize, 41), builder.cCount(3));
}

test "Builder.applySorted on single slices" {
    try expectSorted(&.{&.{}}, 0, 2, &.{}, null);
    try expectSorted(&.{&.{8}}, 1, 0, &.{testBin(1, 8, 8)}, null);
    try expectSorted(&.{&.{ 1, 2, 3, 4, 5, 6, 7, 8, 9 }}, 9, 2, &.{ testBin(3, 1, 3), testBin(2, 4, 5), testBin(2, 6, 7), testBin(2, 8, 9) }, null);
    try expectSorted(&.{&(@as([11]u32, @splat(8)))}, 11, 2, &.{testBin(11, 8, 8)}, null);
    try expectSorted(&.{&.{ 0, 0, 0, 1, 2, 2, 2, 2 }}, 8, 3, &.{ testBin(3, 0, 0), testBin(1, 1, 1), testBin(4, 2, 2) }, null);
    try expectSorted(&.{&.{ 0, 0, 1, 2, 2, 2, 2, 2 }}, 8, 3, &.{ testBin(2, 0, 0), testBin(1, 1, 1), testBin(5, 2, 2) }, null);
}

test "Builder.applySorted across slices keeps the open bin" {
    try expectSorted(&.{ &.{ 1, 2 }, &.{ 3, 4, 5 }, &.{ 6, 7 }, &.{8} }, 16, 3, &.{ testBin(2, 1, 2), testBin(2, 3, 4), testBin(2, 5, 6), testBin(2, 7, 8) }, null);
    try expectSorted(&.{ &.{ 1, 2, 3, 3, 3, 3, 3, 3, 3, 4 }, &.{ 5, 5, 5, 5 } }, 16, 2, &.{ testBin(2, 1, 2), testBin(7, 3, 3), testBin(1, 4, 4) }, testBin(4, 5, 5));
    try expectSorted(&.{&.{ 1, 1, 2 }}, 16, 2, &.{}, testBin(3, 1, 2));
}

test "CountedRange.of accepts narrow ranges only" {
    var narrow: [100]u64 = undefined;
    for (&narrow, 0..) |*latent, i| latent.* = @as(u64, 1) << 40 | (i * 7 % 300);
    const range = CountedRange(u64).of(&narrow).?;
    try std.testing.expectEqual(@as(u64, 1 << 40), range.min);
    try std.testing.expectEqual(@as(usize, 296), range.n_values);

    // Too few latents, too wide for the latents there are, too wide at all.
    try std.testing.expectEqual(null, CountedRange(u64).of(narrow[0..31]));
    narrow[5] = (1 << 40) + 1600;
    try std.testing.expect(CountedRange(u64).of(&narrow) == null);
    const wide = try std.testing.allocator.alloc(u32, 1 << 16);
    defer std.testing.allocator.free(wide);
    for (wide, 0..) |*latent, i| latent.* = @intCast(i);
    try std.testing.expect(CountedRange(u32).of(wide) != null);
    wide[1] = 1 << 16;
    try std.testing.expect(CountedRange(u32).of(wide) == null);

    var bytes: [64]u8 = @splat(255);
    bytes[9] = 0;
    try std.testing.expectEqual(@as(usize, 256), CountedRange(u8).of(&bytes).?.n_values);
}

test "counting and sorting give the bins of the quicksort" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0xc0a7);
    const random = prng.random();
    inline for (.{ u8, u16, u32, u64 }) |L| {
        for (0..300) |round| {
            // Runs of every length against bins of every size.
            const n = 32 + random.uintLessThan(usize, 700);
            const n_values = 1 + random.uintLessThan(usize, if (round % 3 == 0) 4 else 200);
            const base: L = if (L == u8) 3 else random.int(L) >> 1;
            const latents = try gpa.alloc(L, n);
            defer gpa.free(latents);
            for (latents) |*latent| {
                // Skewed, so that some runs span several bins.
                const pick = @min(random.uintLessThan(usize, n_values), random.uintLessThan(usize, n_values));
                latent.* = base + @as(L, @intCast(pick));
            }
            const copy = try gpa.dupe(L, latents);
            defer gpa.free(copy);
            const n_bins_log: Bitlen = @intCast(round % 9);

            // Whether or not counting would be chosen for them.
            const min = std.mem.min(L, latents);
            const range: CountedRange(L) = .{ .min = min, .n_values = @as(usize, @intCast(std.mem.max(L, latents) - min)) + 1 };
            const counted = try histogramBy(L, gpa, latents, n_bins_log, .{ .counting = range });
            defer gpa.free(counted);
            const quick = try histogramBy(L, gpa, copy, n_bins_log, .{ .quicksort = null });
            defer gpa.free(quick);
            try std.testing.expectEqualSlices(HistogramBin(L), quick, counted);

            // The fallback for bad pivots: a full sort, applied in pieces.
            std.mem.sort(L, copy, {}, std.sort.asc(L));
            var builder = try Builder(L).init(gpa, n, n_bins_log);
            defer builder.dst.deinit(gpa);
            // Slices never split a run: partitioning keeps equals together.
            var cut = random.uintLessThan(usize, n + 1);
            while (cut > 0 and cut < n and copy[cut] == copy[cut - 1]) cut += 1;
            builder.applySorted(copy[0..cut]);
            builder.applySorted(copy[cut..]);
            try std.testing.expectEqual(null, builder.incomplete_bin);
            try std.testing.expectEqualSlices(HistogramBin(L), quick, builder.dst.items);
        }
    }
}

test "Extremes finds the minimum and the maximum of every length" {
    var prng: std.Random.DefaultPrng = .init(0xe87);
    const random = prng.random();
    inline for (.{ u8, u16, u32, u64 }) |L| {
        var latents: [300]L = undefined;
        for (1..latents.len + 1) |len| {
            for (latents[0..len]) |*latent| latent.* = random.int(L);
            if (len % 7 == 0) latents[random.uintLessThan(usize, len)] = std.math.maxInt(L);
            if (len % 5 == 0) latents[random.uintLessThan(usize, len)] = 0;
            const min = std.mem.min(L, latents[0..len]);
            const max = std.mem.max(L, latents[0..len]);
            try std.testing.expectEqual(min, Extremes(L).one(.min, latents[0..len]));
            try std.testing.expectEqual(max, Extremes(L).one(.max, latents[0..len]));
            const both = Extremes(L).both(latents[0..len]);
            try std.testing.expectEqual(min, both.min);
            try std.testing.expectEqual(max, both.max);
        }
    }
}
