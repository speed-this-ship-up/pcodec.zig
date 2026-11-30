//! Sampling for the compressor's heuristics: which mode and which delta
//! encoding suit a chunk is decided on a sample, not on every number.

const std = @import("std");
const Allocator = std.mem.Allocator;
const constants = @import("../constants.zig");

/// Fewer numbers than this are not worth sampling.
pub const min_sample = 10;
/// One in this many numbers goes into the sample.
const sample_ratio = 40;
/// A primary latent is "infrequent" if it occurs at most once in this many
/// numbers: a classic chunk could not have memorized it with its bins.
const classic_memorizable_bins: f64 = @floatFromInt(1 << constants.classic_memorizable_bins_log);
const delta_target_group_n = 200;

/// The sample size for `n` numbers, or null if there are too few to sample.
pub fn calcSampleN(n: usize) ?usize {
    if (n < min_sample) return null;
    return min_sample + (n - min_sample) / sample_ratio;
}

/// xoroshiro128++ seeded through SplitMix64, the generator the reference
/// implementation samples with. Using the same one makes both draw the same
/// sample, so their mode decisions can be compared directly.
pub const Xoroshiro128PlusPlus = struct {
    s0: u64,
    s1: u64,

    pub fn init(seed: u64) Xoroshiro128PlusPlus {
        var state = seed;
        const s0 = splitMix64(&state);
        const s1 = splitMix64(&state);
        return .{ .s0 = s0, .s1 = s1 };
    }

    fn splitMix64(state: *u64) u64 {
        state.* +%= 0x9e3779b97f4a7c15;
        var z = state.*;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    pub fn next(self: *Xoroshiro128PlusPlus) u64 {
        const s0 = self.s0;
        var s1 = self.s1;
        const result = std.math.rotl(u64, s0 +% s1, 17) +% s0;
        s1 ^= s0;
        self.s0 = std.math.rotl(u64, s0, 49) ^ s1 ^ (s1 << 21);
        self.s1 = std.math.rotl(u64, s1, 28);
        return result;
    }
};

/// Draws a sample of `nums` without replacement (Floyd's algorithm) and maps
/// it through `filter`, which may drop numbers the heuristics cannot learn
/// from. Returns null when fewer than `min_sample` numbers survive. A larger
/// sample starts with the same numbers as a smaller one, which keeps noise
/// manageable. The caller owns the result.
pub noinline fn chooseModeSample(
    comptime T: type,
    comptime S: type,
    gpa: Allocator,
    nums: []const T,
    comptime filter: fn (T) ?S,
) Allocator.Error!?[]S {
    const n = nums.len;
    const target_n = calcSampleN(n) orelse return null;
    const visited_bytes = (n + 7) / 8;
    var stack_visited: [4096]u8 = undefined;
    const heap_visited = if (visited_bytes > stack_visited.len) try gpa.alloc(u8, visited_bytes) else null;
    defer if (heap_visited) |buf| gpa.free(buf);
    const visited = heap_visited orelse stack_visited[0..visited_bytes];
    @memset(visited, 0);
    var sample: std.ArrayList(S) = try .initCapacity(gpa, target_n);
    errdefer sample.deinit(gpa);

    var rng: Xoroshiro128PlusPlus = .init(0);
    // Generate 8 indices ahead, prefetch `nums[idx]` to hide L3/DRAM latency,
    // then filter in exact original order.
    var j = n - target_n;
    while (j + 8 <= n) : (j += 8) {
        var idxs: [8]usize = undefined;
        inline for (0..8) |k| {
            const cur = j + k;
            const candidate: usize = @intCast(rng.next() % (@as(u64, cur) + 1));
            const is_visited = visited[candidate >> 3] & (@as(u8, 1) << @intCast(candidate & 7)) != 0;
            const idx = if (is_visited) cur else candidate;
            visited[idx >> 3] |= @as(u8, 1) << @intCast(idx & 7);
            idxs[k] = idx;
            @prefetch(&nums[idx], .{ .rw = .read, .locality = 0, .cache = .data });
        }
        inline for (idxs) |idx| {
            if (filter(nums[idx])) |value| sample.appendAssumeCapacity(value);
        }
    }
    while (j < n) : (j += 1) {
        const candidate: usize = @intCast(rng.next() % (@as(u64, j) + 1));
        const is_visited = visited[candidate >> 3] & (@as(u8, 1) << @intCast(candidate & 7)) != 0;
        const idx = if (is_visited) j else candidate;
        visited[idx >> 3] |= @as(u8, 1) << @intCast(idx & 7);
        if (filter(nums[idx])) |value| sample.appendAssumeCapacity(value);
    }
    if (sample.items.len < min_sample) {
        sample.deinit(gpa);
        return null;
    }
    return try sample.toOwnedSlice(gpa);
}

/// Copies `n_groups` evenly spread runs of `group_n` consecutive latents.
fn chooseDeltaSampleInner(comptime L: type, gpa: Allocator, latents: []const L, group_n: usize, n_groups: usize) Allocator.Error![]L {
    const n = latents.len;
    const nominal_n = n_groups * group_n;
    const group_stride = group_n + (n -| nominal_n) / (@max(n_groups, 2) - 1);
    const sample = try gpa.alloc(L, nominal_n);
    for (0..n_groups) |i| {
        @memcpy(sample[i * group_n ..][0..group_n], latents[group_stride * i ..][0..group_n]);
    }
    return sample;
}

/// Samples large contiguous groups of latents: delta encodings need
/// neighbours, and few unnatural jumps between groups. Returns null when the
/// chunk is too short to sample. The caller owns the result.
pub fn chooseDeltaSample(comptime L: type, gpa: Allocator, latents: []const L) Allocator.Error!?[]L {
    const n = latents.len;
    const target_n = calcSampleN(n) orelse return null;
    const n_groups = (target_n + delta_target_group_n - 1) / delta_target_group_n;
    return try chooseDeltaSampleInner(L, gpa, latents, @min(delta_target_group_n, n), n_groups);
}

/// The bits a mode saves on one sampled number.
pub const BitsSaved = union(enum) {
    /// The same for every number.
    constant: f64,
    /// One value per sampled number.
    per_item: []const f64,

    fn at(self: BitsSaved, i: usize) f64 {
        return switch (self) {
            .constant => |value| value,
            .per_item => |values| values[i],
        };
    }
};

/// Reusable flat AoS hash-table buffer for `estBitsSavedPerNumWithScratch`.
pub const TallyScratch = struct {
    buf: []align(8) u8 = &.{},

    pub fn deinit(self: *TallyScratch, gpa: Allocator) void {
        gpa.free(self.buf);
        self.* = .{};
    }

    fn allocTable(self: *TallyScratch, comptime Entry: type, gpa: Allocator, cap: usize) Allocator.Error![]Entry {
        const need_bytes = cap * @sizeOf(Entry);
        if (self.buf.len < need_bytes) {
            gpa.free(self.buf);
            self.buf = &.{};
            self.buf = try gpa.alignedAlloc(u8, .@"8", need_bytes);
        }
        return @as([*]Entry, @ptrCast(@alignCast(self.buf.ptr)))[0..cap];
    }
};

inline fn hashSlot(comptime L: type, key: L, mask: usize) usize {
    const k: u64 = @intCast(key);
    const h = k *% 0x9e3779b97f4a7c15;
    return @as(usize, @truncate((h >> 32) ^ h)) & mask;
}

fn ConstEntry(comptime L: type) type {
    return struct { key: L, count: u32 };
}

fn ItemEntry(comptime L: type) type {
    return struct { key: L, count: u32, saved: f64 };
}

fn tallyConstant(comptime L: type, table: []ConstEntry(L), primaries: []const L, c: f64, infrequent_cutoff: usize) f64 {
    @memset(table, .{ .key = 0, .count = 0 });
    const mask = table.len - 1;
    for (primaries) |p| {
        var pos = hashSlot(L, p, mask);
        while (true) {
            const entry = &table[pos];
            if (entry.count == 0) {
                entry.key = p;
                entry.count = 1;
                break;
            }
            if (entry.key == p) {
                entry.count += 1;
                break;
            }
            pos = (pos + 1) & mask;
        }
    }
    var infrequent_count: usize = 0;
    for (table) |entry| {
        if (entry.count != 0 and entry.count <= infrequent_cutoff) infrequent_count += entry.count;
    }
    return @as(f64, @floatFromInt(infrequent_count)) * c;
}

fn tallyPerItem(comptime L: type, table: []ItemEntry(L), primaries: []const L, values: []const f64, infrequent_cutoff: usize) f64 {
    @memset(table, .{ .key = 0, .count = 0, .saved = 0.0 });
    const mask = table.len - 1;
    for (primaries, values) |p, v| {
        var pos = hashSlot(L, p, mask);
        while (true) {
            const entry = &table[pos];
            if (entry.count == 0) {
                entry.key = p;
                entry.count = 1;
                entry.saved = v;
                break;
            }
            if (entry.key == p) {
                entry.count += 1;
                entry.saved += v;
                break;
            }
            pos = (pos + 1) & mask;
        }
    }
    var total: f64 = 0.0;
    for (table) |entry| {
        if (entry.count != 0 and entry.count <= infrequent_cutoff) total += entry.saved;
    }
    return total;
}

/// Estimates the bits per number a mode saves over classic, given the
/// primary latent the mode would produce for every sampled number. Savings
/// only count where the primary latent is infrequent: frequent values could
/// be memorized by classic bins anyway.
pub fn estBitsSavedPerNum(comptime L: type, gpa: Allocator, primaries: []const L, bits_saved: BitsSaved) Allocator.Error!f64 {
    var scratch: TallyScratch = .{};
    defer scratch.deinit(gpa);
    return estBitsSavedPerNumWithScratch(L, gpa, &scratch, primaries, bits_saved);
}

/// Like `estBitsSavedPerNum`, reusing `scratch` across repeated bids.
pub fn estBitsSavedPerNumWithScratch(comptime L: type, gpa: Allocator, scratch: *TallyScratch, primaries: []const L, bits_saved: BitsSaved) Allocator.Error!f64 {
    if (primaries.len == 0) return 0.0;
    const sample_n: f64 = @floatFromInt(primaries.len);
    const infrequent_cutoff: usize = @max(1, @as(usize, @intFromFloat(sample_n / classic_memorizable_bins)));

    if (L == u8) {
        var counts: [256]u32 = @splat(0);
        var order: [256]u8 = undefined;
        var unique: usize = 0;
        switch (bits_saved) {
            .constant => |c| {
                for (primaries) |p| {
                    if (counts[p] == 0) {
                        order[unique] = p;
                        unique += 1;
                    }
                    counts[p] += 1;
                }
                var infrequent_count: usize = 0;
                for (order[0..unique]) |p| {
                    if (counts[p] <= infrequent_cutoff) infrequent_count += counts[p];
                }
                return @as(f64, @floatFromInt(infrequent_count)) * c / sample_n;
            },
            .per_item => |values| {
                var saved: [256]f64 = undefined;
                for (primaries, values) |p, v| {
                    if (counts[p] == 0) {
                        order[unique] = p;
                        unique += 1;
                        saved[p] = v;
                    } else {
                        saved[p] += v;
                    }
                    counts[p] += 1;
                }
                var total: f64 = 0.0;
                for (order[0..unique]) |p| {
                    if (counts[p] <= infrequent_cutoff) total += saved[p];
                }
                return total / sample_n;
            },
        }
    }

    const table_len = std.math.ceilPowerOfTwo(usize, primaries.len * 2) catch return error.OutOfMemory;
    switch (bits_saved) {
        .constant => |c| {
            if (table_len <= 512) {
                var stack_table: [512]ConstEntry(L) = undefined;
                return tallyConstant(L, stack_table[0..table_len], primaries, c, infrequent_cutoff) / sample_n;
            }
            const table = try scratch.allocTable(ConstEntry(L), gpa, table_len);
            return tallyConstant(L, table, primaries, c, infrequent_cutoff) / sample_n;
        },
        .per_item => |values| {
            if (table_len <= 512) {
                var stack_table: [512]ItemEntry(L) = undefined;
                return tallyPerItem(L, stack_table[0..table_len], primaries, values, infrequent_cutoff) / sample_n;
            }
            const table = try scratch.allocTable(ItemEntry(L), gpa, table_len);
            return tallyPerItem(L, table, primaries, values, infrequent_cutoff) / sample_n;
        },
    }
}

test "chooseDeltaSampleInner spreads groups over the latents" {
    const gpa = std.testing.allocator;
    const two = [_]u32{ 0, 1 };
    const whole = try chooseDeltaSampleInner(u32, gpa, &two, 2, 1);
    defer gpa.free(whole);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, whole);
    const singles = try chooseDeltaSampleInner(u32, gpa, &two, 1, 2);
    defer gpa.free(singles);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, singles);

    var long: [300]u32 = undefined;
    for (&long, 0..) |*latent, i| latent.* = @intCast(i);
    const ends = try chooseDeltaSampleInner(u32, gpa, &long, 100, 2);
    defer gpa.free(ends);
    try std.testing.expectEqual(@as(usize, 200), ends.len);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, ends[0..3]);
    try std.testing.expectEqualSlices(u32, &.{ 297, 298, 299 }, ends[197..]);

    const eight = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7 };
    const three = try chooseDeltaSampleInner(u32, gpa, &eight, 2, 3);
    defer gpa.free(three);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 3, 4, 6, 7 }, three);
}
