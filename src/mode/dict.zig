//! Dict mode: the latent is an index into a dictionary of the chunk's unique
//! values, ordered by descending frequency so that binning works well.

const std = @import("std");
const Allocator = std.mem.Allocator;
const number = @import("../number.zig");
const simd = @import("../simd.zig");
const x86_64 = @import("../arch/x86_64.zig");

/// The dictionary of a chunk and every number's index into it. Both slices
/// are owned by the caller.
pub fn Built(comptime L: type) type {
    return struct { dict: []L, indices: []u32 };
}

inline fn dictHash(comptime L: type, key: L, mask: usize) usize {
    const k: u64 = @intCast(key);
    const h = k *% 0x9e3779b97f4a7c15;
    return @as(usize, @truncate((h >> 32) ^ h)) & mask;
}

/// Builds the dictionary of `nums`. Entries of equal frequency are ordered by
/// first appearance, which makes the output deterministic.
pub fn build(comptime T: type, gpa: Allocator, nums: []const T) Allocator.Error!Built(number.Latent(T)) {
    return buildInto(T, gpa, gpa, nums);
}

/// `build` separating `out_gpa` (for returned `dict` and `indices`) from
/// `work_gpa` (for temporary hash tables and sort keys).
pub noinline fn buildInto(comptime T: type, out_gpa: Allocator, work_gpa: Allocator, nums: []const T) Allocator.Error!Built(number.Latent(T)) {
    const L = number.Latent(T);
    const Entry = struct { raw: L, count: u32 };
    const indices = try out_gpa.alloc(u32, nums.len);
    errdefer out_gpa.free(indices);

    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(work_gpa);

    // First pass: number every unique raw value by first appearance, deferring
    // `toLatentOrdered` until only `unique` dictionary entries remain.
    if (comptime L == u8) {
        const empty: u32 = std.math.maxInt(u32);
        var slot_by_val: [256]u32 = @splat(empty);
        var entries_buf: [256]Entry = undefined;
        var unique: usize = 0;
        for (nums, indices) |num, *index| {
            const raw: u8 = @bitCast(num);
            var slot = slot_by_val[raw];
            if (slot == empty) {
                slot = @intCast(unique);
                slot_by_val[raw] = slot;
                entries_buf[unique] = .{ .raw = raw, .count = 0 };
                unique += 1;
            }
            index.* = slot;
            entries_buf[slot].count += 1;
        }
        try entries.appendSlice(work_gpa, entries_buf[0..unique]);
    } else if (comptime L == u16) {
        if (nums.len >= 4096) {
            const empty: u32 = std.math.maxInt(u32);
            const slot_by_val = try work_gpa.alloc(u32, 65536);
            defer work_gpa.free(slot_by_val);
            @memset(slot_by_val, empty);
            for (nums, indices) |num, *index| {
                const raw: u16 = @bitCast(num);
                var slot = slot_by_val[raw];
                if (slot == empty) {
                    slot = @intCast(entries.items.len);
                    slot_by_val[raw] = slot;
                    try entries.append(work_gpa, .{ .raw = raw, .count = 0 });
                }
                index.* = slot;
                entries.items[slot].count += 1;
            }
        } else {
            try collectHashed(T, L, Entry, work_gpa, nums, indices, &entries);
        }
    } else {
        try collectHashed(T, L, Entry, work_gpa, nums, indices, &entries);
    }

    const unique = entries.items.len;
    // Pack `(count, ~slot)` into `u64` keys so sorting descending needs zero
    // indirect memory accesses into `entries` and breaks ties by first appearance.
    const sort_keys = try work_gpa.alloc(u64, unique);
    defer work_gpa.free(sort_keys);
    for (entries.items, sort_keys, 0..) |entry, *key, slot| {
        key.* = (@as(u64, entry.count) << 32) | (@as(u64, 0xFFFF_FFFF) - @as(u64, @intCast(slot)));
    }
    std.sort.pdq(u64, sort_keys, {}, std.sort.desc(u64));

    const rank = try work_gpa.alloc(u32, unique);
    defer work_gpa.free(rank);
    const dict = try out_gpa.alloc(L, unique);
    for (sort_keys, 0..) |key, position| {
        const slot: u32 = @intCast(@as(u64, 0xFFFF_FFFF) - (key & 0xFFFF_FFFF));
        rank[slot] = @intCast(position);
        dict[position] = number.toLatentOrdered(T, @as(T, @bitCast(entries.items[slot].raw)));
    }
    var i: usize = 0;
    while (i + 4 <= indices.len) : (i += 4) {
        indices[i + 0] = rank[indices[i + 0]];
        indices[i + 1] = rank[indices[i + 1]];
        indices[i + 2] = rank[indices[i + 2]];
        indices[i + 3] = rank[indices[i + 3]];
    }
    for (indices[i..]) |*index| index.* = rank[index.*];
    return .{ .dict = dict, .indices = indices };
}

fn collectHashed(
    comptime T: type,
    comptime L: type,
    comptime Entry: type,
    work_gpa: Allocator,
    nums: []const T,
    indices: []u32,
    entries: *std.ArrayList(Entry),
) Allocator.Error!void {
    const empty: u32 = std.math.maxInt(u32);
    const init_n: usize = @min(nums.len, 1024);
    var table_len: usize = @max(@as(usize, 64), std.math.ceilPowerOfTwo(usize, init_n * 2) catch 2048);
    var slots = try work_gpa.alloc(u32, table_len);
    defer work_gpa.free(slots);
    @memset(slots, empty);
    var mask = table_len - 1;
    var grow_at = table_len / 2;

    for (nums, indices) |num, *index| {
        const raw: L = @bitCast(num);
        if (entries.items.len >= grow_at) {
            const new_len = table_len * 2;
            const new_slots = try work_gpa.alloc(u32, new_len);
            @memset(new_slots, empty);
            const new_mask = new_len - 1;
            for (entries.items, 0..) |entry, slot_idx| {
                var pos = dictHash(L, entry.raw, new_mask);
                while (new_slots[pos] != empty) pos = (pos + 1) & new_mask;
                new_slots[pos] = @intCast(slot_idx);
            }
            work_gpa.free(slots);
            slots = new_slots;
            table_len = new_len;
            mask = new_mask;
            grow_at = new_len / 2;
        }
        var pos = dictHash(L, raw, mask);
        while (true) {
            const slot = slots[pos];
            if (slot == empty) {
                const new_slot: u32 = @intCast(entries.items.len);
                try entries.append(work_gpa, .{ .raw = raw, .count = 1 });
                slots[pos] = new_slot;
                index.* = new_slot;
                break;
            }
            if (entries.items[slot].raw == raw) {
                entries.items[slot].count += 1;
                index.* = slot;
                break;
            }
            pos = (pos + 1) & mask;
        }
    }
}

fn checkBounds(dict_len: usize, indices: []const u32) error{Corruption}!void {
    if (indices.len == 0) return;
    if (dict_len == 0) {
        @branchHint(.cold);
        return error.Corruption;
    }
    if (dict_len > std.math.maxInt(u32)) return;
    const limit: u32 = @intCast(dict_len);
    var i: usize = 0;
    if (comptime simd.lanes(u32)) |lanes| {
        const V = @Vector(lanes, u32);
        var max_v: V = @splat(0);
        while (i + lanes <= indices.len) : (i += lanes) {
            max_v = @max(max_v, @as(V, indices[i..][0..lanes].*));
        }
        if (i > 0 and @reduce(.Max, max_v) >= limit) {
            @branchHint(.cold);
            return error.Corruption;
        }
    }
    for (indices[i..]) |idx| {
        if (idx >= limit) {
            @branchHint(.cold);
            return error.Corruption;
        }
    }
}

/// Looks every index up in an already decoded dictionary. When `bounds_proven`
/// is true, chunk metadata guarantees every index is in range.
pub fn joinDecoded(comptime T: type, dict: []const T, indices: []const u32, bounds_proven: bool, dst: []T) error{Corruption}!void {
    if (!bounds_proven) try checkBounds(dict.len, indices);
    var i: usize = 0;
    if (comptime x86_64.can_gather and (@sizeOf(T) == 4 or @sizeOf(T) == 8)) {
        if (x86_64.useGather() and dict.len <= (1 << 28)) {
            const base: [*]const u8 = @ptrCast(dict.ptr);
            if (comptime @sizeOf(T) == 4) {
                while (i + 8 <= dst.len) : (i += 8) {
                    const idxs: @Vector(8, u32) = indices[i..][0..8].*;
                    dst[i..][0..8].* = @bitCast(x86_64.gather32x8(base, idxs << @splat(2)));
                }
            } else {
                while (i + 4 <= dst.len) : (i += 4) {
                    const idxs: @Vector(4, u32) = indices[i..][0..4].*;
                    dst[i..][0..4].* = @bitCast(x86_64.gather64x4(base, idxs << @splat(3)));
                }
            }
        }
    }
    while (i + 4 <= dst.len) : (i += 4) {
        dst[i + 0] = dict[indices[i + 0]];
        dst[i + 1] = dict[indices[i + 1]];
        dst[i + 2] = dict[indices[i + 2]];
        dst[i + 3] = dict[indices[i + 3]];
    }
    for (indices[i..dst.len], dst[i..]) |index, *num| num.* = dict[index];
}

/// Looks every index up in the dictionary. Fails with `Corruption` when an
/// index is out of range.
pub fn join(comptime T: type, dict: []const number.Latent(T), indices: []const u32, dst: []T) error{Corruption}!void {
    try checkBounds(dict.len, indices);
    for (indices, dst) |index, *num| num.* = number.fromLatentOrdered(T, dict[index]);
}
