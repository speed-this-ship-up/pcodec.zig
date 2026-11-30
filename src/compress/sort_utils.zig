//! Partial sorting primitives used to build histograms without sorting
//! whole chunks. Adapted from the pattern-defeating quicksort of the Rust
//! standard library.

const std = @import("std");
const aarch64 = @import("../arch/aarch64.zig");
const x86_64 = @import("../arch/x86_64.zig");

/// Picks a pivot near the median: the median of three for short slices, the
/// median of three medians of three from 50 elements on. Works for any type
/// ordered by `<`.
pub fn choosePivot(comptime T: type, values: []const T) T {
    const len = values.len;
    std.debug.assert(len > 0);
    var a = len / 4;
    var b = len / 2;
    var c = (len * 3) / 4;
    if (len >= 8) {
        if (len >= 50) {
            a = medianIndex(T, values, a - 1, a, a + 1);
            b = medianIndex(T, values, b - 1, b, b + 1);
            c = medianIndex(T, values, c - 1, c, c + 1);
        }
        b = medianIndex(T, values, a, b, c);
    }
    return values[b];
}

/// The index, among the three, of the median value. Ties resolve exactly as
/// three compare-and-swap steps on the indices would.
fn medianIndex(comptime T: type, values: []const T, first: usize, second: usize, third: usize) usize {
    var a = first;
    var b = second;
    var c = third;
    if (values[b] < values[a]) std.mem.swap(usize, &a, &b);
    if (values[c] < values[b]) std.mem.swap(usize, &b, &c);
    if (values[b] < values[a]) std.mem.swap(usize, &a, &b);
    return b;
}

/// Scatters a few elements to break patterns that cause unbalanced
/// partitions.
pub fn breakPatterns(comptime T: type, values: []T) void {
    @branchHint(.cold);
    const len = values.len;
    if (len < 8) return;
    // Xorshift generator from "Xorshift RNGs" by George Marsaglia.
    var seed: u64 = len;
    const modulus = std.math.ceilPowerOfTwoAssert(usize, len);
    const pos = len / 4 * 2;
    for (0..3) |i| {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        var other = @as(usize, @truncate(seed)) & (modulus - 1);
        if (other >= len) other -= len;
        std.mem.swap(T, &values[pos - 1 + i], &values[other]);
    }
}

pub const Partition = struct {
    /// Count of elements below the pivot, now at the front.
    left_n: usize,
    /// Whether the split was so lopsided that the pivot was a poor choice.
    was_bad_pivot: bool,
};

/// Whether `partition` runs a vector at a time for `T` on this target.
pub fn hasVectorPartition(comptime T: type) bool {
    return BlockPartition(T).packing != .one_by_one;
}

/// Moves the elements below `pivot` to the front. The relative order within
/// each side is not preserved, and differs between targets.
pub fn partition(comptime T: type, values: []T, pivot: T) Partition {
    const left_n = BlockPartition(T).run(values, pivot);
    const smaller_side = @min(left_n, values.len - left_n);
    return .{ .left_n = left_n, .was_bad_pivot = 1 + smaller_side < values.len / 8 };
}

/// In-place partitioning from both ends, a block at a time.
///
/// Every element is read once and written once or twice, to the left write
/// position if it is below the pivot and below the right write position if
/// not. Nothing is swapped, so no write waits for a read of the same slot,
/// and nothing branches on the data.
///
/// The free slots that the writes land on come from reading ahead. Two
/// blocks at each end are set aside at the start, which frees four blocks.
/// A further block may be read from the left while the right keeps a block
/// of free slots, and the other way around; with four blocks free, one of
/// the two always holds. Blocks are read from alternating sides, which makes
/// the next read independent of the data, except when the side whose turn it
/// is not is short of free slots: with a pivot off the median that happens
/// regularly, and predictably. What was set aside is placed last, into the
/// one gap that is left.
///
/// How a block is placed depends on the target:
///
/// * AVX2 and NEON, for 32-bit elements, and AVX2 for 64-bit ones: a vector
///   is compared with the pivot and one permutation packs its elements below
///   the pivot into the low lanes and the others into the high lanes. The
///   packed vector is stored twice, at the left write position, where the
///   low lanes count, and right below the right write position, where the
///   high lanes count. The lanes that do not count land on free slots and
///   are overwritten later.
/// * Everywhere else: one element at a time, stored once, at an address
///   selected without a branch. On the AArch64 cores this was measured on
///   (Neoverse V3AE) that beats the vectors for 64-bit elements, of which a
///   NEON vector holds only two.
fn BlockPartition(comptime T: type) type {
    return struct {
        /// What places a block: `vpcompress*` on AVX-512, `vpermd` over 32-bit
        /// words or `vpshufb` over 128-bit bytes on AVX2, `tbl` on NEON, or
        /// one element after the other.
        const Packing = enum { avx512, avx2, avx2_128, neon, one_by_one };
        pub const packing: Packing = if (x86_64.has_avx512f and x86_64.has_avx512vl and (T == u32 or T == u64))
            .avx512
        else if (x86_64.has_avx2 and (T == u32 or T == u64))
            .avx2
        else if (x86_64.has_avx2 and T == u16)
            .avx2_128
        else if (aarch64.has_neon and (T == u32 or T == u16))
            .neon
        else
            .one_by_one;
        /// How many units the permutation moves, words or bytes.
        const unit_n = if (packing == .neon or packing == .avx2_128) 16 else 8;
        const lanes = switch (packing) {
            .avx512 => 512 / @bitSizeOf(T),
            .avx2 => 256 / @bitSizeOf(T),
            .avx2_128, .neon => 128 / @bitSizeOf(T),
            .one_by_one => 1,
        };
        const V = @Vector(lanes, T);
        const Mask = @Int(.unsigned, lanes);
        /// The choice of the side costs a mispredicted branch now and then,
        /// and a long block spreads that over many elements. Capping vector
        /// blocks at `8 * lanes` keeps NEON `u32` (8 vectors) inside caller-
        /// saved registers without spilling `v8..v15`.
        const block_n = if (packing != .one_by_one) 8 * lanes else 64;
        const block_vectors = block_n / lanes;
        const aside_blocks_per_side = 2;
        const aside_side_n = aside_blocks_per_side * block_n;

        /// For every outcome of the comparison, where each unit of the
        /// packed vector comes from: the elements below the pivot in
        /// ascending order, then the others.
        const pack_table = if (packing == .avx2 or packing == .avx2_128 or packing == .neon) blk: {
            @setEvalBranchQuota(200_000);
            const lane_units = unit_n / lanes;
            var table: [1 << lanes][unit_n]u8 = undefined;
            for (&table, 0..) |*entry, outcome| {
                var filled: usize = 0;
                for ([_]u1{ 1, 0 }) |wanted| {
                    for (0..lanes) |lane| {
                        if ((outcome >> lane) & 1 != wanted) continue;
                        for (0..lane_units) |unit| entry[filled * lane_units + unit] = lane * lane_units + unit;
                        filled += 1;
                    }
                }
            }
            break :blk table;
        } else {};

        /// Which lanes are below the pivot, and how many.
        const Outcome = struct {
            below: Mask,
            below_n: usize,

            /// On NEON, lane `i` weighs `1 << i` for the mask and
            /// `1 << lanes` for the count, so that one sum across the
            /// vector yields both.
            const weights: V = blk: {
                var lane_weights: [lanes]T = undefined;
                for (&lane_weights, 0..) |*weight, lane| weight.* = (1 << lane) | (1 << lanes);
                break :blk lane_weights;
            };

            inline fn of(vector: V, pivots: V) Outcome {
                if (packing != .neon) {
                    const below: Mask = @bitCast(vector < pivots);
                    return .{ .below = below, .below_n = @popCount(below) };
                }
                // AArch64 counts bits in its vector registers only, and a
                // table of counts would put a load between one write
                // position and the next.
                const sum = @reduce(.Add, @select(T, vector < pivots, weights, @as(V, @splat(0))));
                return .{ .below = @truncate(sum), .below_n = @intCast(sum >> lanes) };
            }
        };

        inline fn pack(vector: V, below: Mask) V {
            return switch (packing) {
                .one_by_one, .avx512 => comptime unreachable,
                .avx2 => @bitCast(x86_64.permute32x8(@bitCast(vector), @as(@Vector(8, u8), pack_table[below]))),
                .avx2_128 => @bitCast(x86_64.shuffleBytes16(@bitCast(vector), pack_table[below])),
                .neon => @bitCast(aarch64.lookup16(@bitCast(vector), pack_table[below])),
            };
        }

        /// Where the next elements below the pivot go, and the end of where
        /// the next others go. Everything in between is free or unread.
        const Cursor = struct {
            left: usize,
            right: usize,

            /// Stores a vector to both sides. Each side needs `lanes` free
            /// slots, or the two sides `2 * lanes` free slots between them.
            inline fn place(cursor: *Cursor, values: []T, vector: V, pivots: V) void {
                const outcome: Outcome = .of(vector, pivots);
                if (packing == .avx512) {
                    const above_n = lanes - outcome.below_n;
                    if (T == u32) {
                        values[cursor.left..][0..lanes].* = x86_64.compress32x16(outcome.below, vector);
                        const hi = x86_64.compress32x16(~outcome.below, vector);
                        const hi_mask: u16 = @truncate((@as(u32, 1) << @intCast(above_n)) - 1);
                        x86_64.maskedStore32x16(values.ptr + cursor.right - above_n, hi_mask, hi);
                    } else {
                        values[cursor.left..][0..lanes].* = x86_64.compress64x8(outcome.below, vector);
                        const hi = x86_64.compress64x8(~outcome.below, vector);
                        const hi_mask: u8 = @truncate((@as(u16, 1) << @intCast(above_n)) - 1);
                        x86_64.maskedStore64x8(values.ptr + cursor.right - above_n, hi_mask, hi);
                    }
                    cursor.left += outcome.below_n;
                    cursor.right -= above_n;
                    return;
                }
                const packed_vector = pack(vector, outcome.below);
                values[cursor.left..][0..lanes].* = packed_vector;
                values[cursor.right - lanes ..][0..lanes].* = packed_vector;
                cursor.left += outcome.below_n;
                cursor.right -= lanes - outcome.below_n;
            }

            /// Stores one element to both sides; only one of the two
            /// positions moves on. Both slots must be free.
            inline fn placeOne(cursor: *Cursor, values: []T, value: T, pivot: T) void {
                values[cursor.left] = value;
                values[cursor.right - 1] = value;
                const below = @intFromBool(value < pivot);
                cursor.left += below;
                cursor.right -= 1 - below;
            }
        };

        fn run(values: []T, pivot: T) usize {
            const pivots: V = @splat(pivot);
            var aside: [(2 * aside_blocks_per_side + 1) * block_n]T = undefined;
            var aside_n = values.len;
            var cursor: Cursor = .{ .left = 0, .right = values.len };
            if (values.len < aside.len) {
                // Short enough to set aside as a whole.
                @memcpy(aside[0..values.len], values);
            } else {
                aside[0..aside_side_n].* = values[0..aside_side_n].*;
                aside[aside_side_n..][0..aside_side_n].* = values[values.len - aside_side_n ..][0..aside_side_n].*;
                const placed = placeBlocks(values, pivots);
                cursor = placed.cursor;
                @memcpy(aside[2 * aside_side_n ..][0..placed.rest.len], placed.rest);
                aside_n = 2 * aside_side_n + placed.rest.len;
            }
            // One gap is left, as long as what was set aside. A vector fits
            // while its two stores cannot touch each other's elements.
            if (packing == .one_by_one) {
                placeAscending(values, aside[0..aside_n], pivot, &cursor);
            } else {
                var i: usize = 0;
                while (cursor.right - cursor.left >= 2 * lanes) : (i += lanes) {
                    cursor.place(values, aside[i..][0..lanes].*, pivots);
                }
                for (aside[i..aside_n]) |value| cursor.placeOne(values, value, pivot);
            }
            std.debug.assert(cursor.left == cursor.right);
            return cursor.left;
        }

        const Placed = struct {
            cursor: Cursor,
            /// Less than a block in the middle, left unread.
            rest: []const T,
        };

        /// Partitions all of `values` but the blocks at both ends, which the
        /// caller has set aside, and a rest in the middle.
        fn placeBlocks(values: []T, pivots: V) Placed {
            var cursor: Cursor = .{ .left = 0, .right = values.len };
            // Unread elements are `[read_l, read_r)`.
            var read_l: usize = aside_side_n;
            var read_r: usize = values.len - aside_side_n;
            var take_left = false;
            while (read_r - read_l >= block_n) {
                take_left = !take_left;
                const other_is_short = if (take_left) cursor.right - read_r < block_n else read_l - cursor.left < block_n;
                if (other_is_short) {
                    @branchHint(.unlikely);
                    take_left = !take_left;
                }
                const src = if (take_left) read_l else read_r - block_n;
                if (take_left) read_l += block_n else read_r -= block_n;
                if (packing == .one_by_one) {
                    const block = values[src..][0..block_n];
                    if (take_left) placeAscending(values, block, pivots[0], &cursor) else placeDescending(values, block, pivots[0], &cursor);
                } else if (other_is_short) {
                    // Out of line on purpose. With nothing but arithmetic on
                    // this path the compiler makes the choice of the side a
                    // conditional move, and then the address of every read
                    // waits for the comparisons of the block before it.
                    @branchHint(.unlikely);
                    cursor = placeBlockOutOfTurn(values, src, pivots, cursor);
                } else {
                    placeBlock(values, src, pivots, &cursor);
                }
            }
            return .{ .cursor = cursor, .rest = values[read_l..read_r] };
        }

        inline fn placeBlock(values: []T, src: usize, pivots: V, cursor: *Cursor) void {
            // Loaded as a whole first: the stores may reach into the block's
            // own slots.
            var block: [block_vectors]V = undefined;
            inline for (&block, 0..) |*vector, j| vector.* = values[src + j * lanes ..][0..lanes].*;
            inline for (block) |vector| cursor.place(values, vector, pivots);
        }

        noinline fn placeBlockOutOfTurn(values: []T, src: usize, pivots: V, start: Cursor) Cursor {
            var cursor = start;
            placeBlock(values, src, pivots, &cursor);
            return cursor;
        }

        /// Places `source` lowest element first, each element stored once:
        /// at the left write position or on the right. For a block read
        /// from the left of `values`, whose left write position is at or
        /// below the slot an element came from, while the right keeps a
        /// block of slots free; and for elements from elsewhere, when as
        /// many slots are free as there are elements.
        ///
        /// Only the left position is carried along. After `j` elements the
        /// right one is behind by `j` minus those that went left, which
        /// leaves one addition per element where a second position would
        /// take a second selection. Which side an element falls on is as
        /// unpredictable as the data, so the slot is selected, not branched
        /// to.
        inline fn placeAscending(values: []T, source: []const T, pivot: T, cursor: *Cursor) void {
            const left_start = cursor.left;
            var left = left_start;
            // The slot of an element that does not go left is this, minus
            // its index in `source`, plus `left`.
            const right_slot = cursor.right -% 1 -% left_start;
            for (source, 0..) |value, j| {
                const below = value < pivot;
                values[if (below) left else right_slot -% j +% left] = value;
                left += @intFromBool(below);
            }
            cursor.right -= source.len - (left - left_start);
            cursor.left = left;
        }

        /// Places a block read from the right of `values`, highest element
        /// first, for the mirrored reason: only the right position is
        /// carried along.
        inline fn placeDescending(values: []T, block: *const [block_n]T, pivot: T, cursor: *Cursor) void {
            const right_start = cursor.right;
            var right = right_start;
            // The slot of an element that goes left is this, plus its
            // count from the top of the block, plus `right`.
            const left_slot = cursor.left -% right_start;
            for (0..block_n) |j| {
                const value = block[block_n - 1 - j];
                const below = value < pivot;
                values[if (below) left_slot +% j +% right else right -% 1] = value;
                right -= @intFromBool(!below);
            }
            cursor.left += block_n - (right_start - right);
            cursor.right = right;
        }
    };
}

/// In-place heapsort: O(n log n) in the worst case, used once quicksort
/// keeps choosing bad pivots.
pub fn heapsort(comptime T: type, values: []T) void {
    @branchHint(.cold);
    var i = values.len / 2;
    while (i > 0) {
        i -= 1;
        siftDown(T, values, i);
    }
    var end = values.len;
    while (end > 1) {
        end -= 1;
        std.mem.swap(T, &values[0], &values[end]);
        siftDown(T, values[0..end], 0);
    }
}

/// Restores the max-heap property below `start`.
fn siftDown(comptime T: type, heap: []T, start: usize) void {
    var node = start;
    while (true) {
        var child = 2 * node + 1;
        if (child >= heap.len) break;
        if (child + 1 < heap.len) child += @intFromBool(heap[child] < heap[child + 1]);
        if (!(heap[node] < heap[child])) break;
        std.mem.swap(T, &heap[node], &heap[child]);
        node = child;
    }
}

test "medianIndex returns the index of the middle value" {
    const values = [_]u32{ 30, 10, 20, 20 };
    try std.testing.expectEqual(@as(usize, 2), medianIndex(u32, &values, 0, 1, 2));
    try std.testing.expectEqual(@as(usize, 2), medianIndex(u32, &values, 2, 1, 0));
    try std.testing.expectEqual(@as(usize, 2), medianIndex(u32, &values, 1, 2, 3));
    try std.testing.expectEqual(@as(usize, 1), medianIndex(u32, &values, 1, 1, 1));
}

test "siftDown restores the heap" {
    var heap = [_]u32{ 1, 9, 8, 4, 5 };
    siftDown(u32, &heap, 0);
    try std.testing.expectEqualSlices(u32, &.{ 9, 5, 8, 4, 1 }, &heap);
    var single = [_]u32{3};
    siftDown(u32, &single, 0);
    try std.testing.expectEqual(@as(u32, 3), single[0]);
}
