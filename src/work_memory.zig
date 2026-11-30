//! The working memory of a thread that compresses chunk after chunk.
//!
//! An arena frees nothing until it is reset, so a chunk takes the sum of
//! everything it allocates, though most of it is freed again long before
//! the chunk is done. Giving freed memory back to the system instead costs
//! page faults with every chunk. `WorkMemory` keeps the memory it takes from
//! its backing allocator and hands out what is freed again: cut to the size
//! asked for, and joined with its free neighbours when it comes back. A
//! thread then holds about the most its chunks hold at one moment, maps it
//! once, and an allocation gets memory that was in use a moment ago and may
//! still be in the cache.
//!
//! For one thread at a time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Every part handed out starts at a multiple of its pool's granule and is a
/// multiple of it long, so that a part's extent follows from its length alone.
/// Large allocations use 64-byte granules for cache-line and AVX2/AVX-512
/// alignment without carving small gaps.
const small_granule: Alignment = .@"16";
const large_granule: Alignment = .@"64";
const page_size: usize = 4096;

/// From this size up, an allocation comes from the regions of large ones.
/// Smaller ones share regions of at least this size and do not cut into the
/// large free parts.
pub const large_min: usize = 64 * 1024;

inline fn isLargeLen(len: usize) bool {
    return len >= large_min;
}

inline fn granuleFor(is_large: bool) Alignment {
    return if (is_large) large_granule else small_granule;
}

/// `len` rounded up to a multiple of `alignment`, or null if that overflows.
fn roundUp(len: usize, alignment: Alignment) ?usize {
    const sum = std.math.add(usize, len, alignment.toByteUnits() - 1) catch return null;
    return alignment.backward(sum);
}

/// A free part of a region.
const Extent = struct {
    start: usize,
    len: usize,

    fn end(extent: Extent) usize {
        return extent.start + extent.len;
    }
};

/// One block from the backing allocator, from which parts are cut.
const Region = struct {
    memory: []u8,
    alignment: Alignment,
    /// The free parts, by address; no two touch. As the parts in use lie
    /// between them, there are at most `used_n + 1`, and the capacity is
    /// kept above that: freeing never allocates.
    free: std.ArrayList(Extent),
    /// Largest free extent length in `free`; 0 when none.
    max_free: usize,
    /// How many parts are in use.
    used_n: usize = 0,

    fn startAddr(region: *const Region) usize {
        return @intFromPtr(region.memory.ptr);
    }

    fn contains(region: *const Region, address: usize) bool {
        const start = region.startAddr();
        return address >= start and address < start + region.memory.len;
    }

    fn refreshMaxFree(region: *Region) void {
        var max: usize = 0;
        for (region.free.items) |extent| max = @max(max, extent.len);
        region.max_free = max;
    }

    /// The index of the first free part after `address`.
    fn freeIndexAfter(region: *const Region, address: usize) usize {
        var lo: usize = 0;
        var hi: usize = region.free.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (region.free.items[mid].start <= address) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Returns `[start, start + len)` to the free parts, joined with the
    /// free parts it touches.
    fn release(region: *Region, start: usize, len: usize) void {
        const items = region.free.items;
        const next = region.freeIndexAfter(start);
        const joins_prev = next > 0 and items[next - 1].end() == start;
        const joins_next = next < items.len and start + len == items[next].start;
        if (joins_prev and joins_next) {
            items[next - 1].len += len + items[next].len;
            region.max_free = @max(region.max_free, items[next - 1].len);
            _ = region.free.orderedRemove(next);
        } else if (joins_prev) {
            items[next - 1].len += len;
            region.max_free = @max(region.max_free, items[next - 1].len);
        } else if (joins_next) {
            items[next].start = start;
            items[next].len += len;
            region.max_free = @max(region.max_free, items[next].len);
        } else {
            region.free.insertAssumeCapacity(next, .{ .start = start, .len = len });
            region.max_free = @max(region.max_free, len);
        }
    }
};

/// The regions of allocations of one size class, kept sorted by start address.
const Pool = struct {
    regions: std.ArrayList(Region) = .empty,
    /// The least size of a new region.
    min_region_len: usize,
    /// Alignment and size rounding unit of parts in this pool.
    granule: Alignment,

    fn findRegion(pool: *Pool, address: usize) ?*Region {
        const items = pool.regions.items;
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const region = &items[mid];
            const start = region.startAddr();
            if (address < start) {
                hi = mid;
            } else if (address >= start + region.memory.len) {
                lo = mid + 1;
            } else {
                return region;
            }
        }
        return null;
    }

    fn insertSorted(pool: *Pool, region: Region) *Region {
        const addr = region.startAddr();
        var pos: usize = 0;
        while (pos < pool.regions.items.len and pool.regions.items[pos].startAddr() < addr) : (pos += 1) {}
        pool.regions.insertAssumeCapacity(pos, region);
        return &pool.regions.items[pos];
    }
};

/// Where a part can be cut.
const Fit = struct {
    region: *Region,
    index: usize,
    start: usize,
};

pub const WorkMemory = struct {
    backing: Allocator,
    small: Pool = .{ .min_region_len = large_min, .granule = small_granule },
    large: Pool = .{ .min_region_len = 0, .granule = large_granule },

    /// `backing` need not be thread-safe if only this thread uses it, and
    /// must outlive the result.
    pub fn init(backing: Allocator) WorkMemory {
        return .{ .backing = backing };
    }

    /// Returns all memory to the backing allocator, also parts still in use.
    pub fn deinit(self: *WorkMemory) void {
        for ([_]*Pool{ &self.small, &self.large }) |pool| {
            for (pool.regions.items) |*region| self.freeRegion(region);
            pool.regions.deinit(self.backing);
        }
        self.* = undefined;
    }

    pub fn allocator(self: *WorkMemory) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// How much memory is taken from the backing allocator.
    pub fn heldBytes(self: *const WorkMemory) usize {
        var sum: usize = 0;
        for ([_]*const Pool{ &self.small, &self.large }) |pool| {
            for (pool.regions.items) |region| sum += region.memory.len;
        }
        return sum;
    }

    /// How many allocations are not freed.
    pub fn usedCount(self: *const WorkMemory) usize {
        var sum: usize = 0;
        for ([_]*const Pool{ &self.small, &self.large }) |pool| {
            for (pool.regions.items) |region| sum += region.used_n;
        }
        return sum;
    }

    fn freeRegion(self: *WorkMemory, region: *Region) void {
        region.free.deinit(self.backing);
        self.backing.rawFree(region.memory, region.alignment, @returnAddress());
    }

    fn regionIn(self: *WorkMemory, is_large: bool, address: usize) *Region {
        const pool = if (is_large) &self.large else &self.small;
        return pool.findRegion(address) orelse unreachable;
    }

    /// The smallest free part that holds `len` bytes at `alignment`.
    fn bestFit(pool: *Pool, len: usize, alignment: Alignment) ?Fit {
        var best: ?Fit = null;
        var best_len: usize = std.math.maxInt(usize);
        for (pool.regions.items) |*region| {
            if (region.max_free < len) continue;
            // Exact whole-region reuse: skip extent scanning when the region matches directly.
            if (region.used_n == 0 and region.memory.len == len and alignment.check(region.startAddr())) {
                return .{ .region = region, .index = 0, .start = region.startAddr() };
            }
            for (region.free.items, 0..) |extent, index| {
                if (extent.len >= best_len or extent.len < len) continue;
                const start = alignment.forward(extent.start);
                if (start - extent.start > extent.len or extent.end() - start < len) continue;
                best = .{ .region = region, .index = index, .start = start };
                best_len = extent.len;
            }
        }
        return best;
    }

    /// Takes `[fit.start, fit.start + len)` out of its free part.
    fn cut(self: *WorkMemory, fit: Fit, len: usize) ?[*]u8 {
        const region = fit.region;
        region.free.ensureTotalCapacity(self.backing, region.used_n + 2) catch return null;
        const extent = region.free.items[fit.index];
        const before = fit.start - extent.start;
        const after = extent.end() - (fit.start + len);
        const was_max = extent.len == region.max_free;
        if (before == 0 and after == 0) {
            if (region.free.items.len == 1) {
                region.free.items.len = 0;
                region.max_free = 0;
                region.used_n += 1;
                return @ptrFromInt(fit.start);
            }
            _ = region.free.orderedRemove(fit.index);
        } else if (after == 0) {
            region.free.items[fit.index].len = before;
        } else if (before == 0) {
            region.free.items[fit.index] = .{ .start = fit.start + len, .len = after };
        } else {
            region.free.items[fit.index].len = before;
            region.free.insertAssumeCapacity(fit.index + 1, .{ .start = fit.start + len, .len = after });
        }
        if (was_max) region.refreshMaxFree();
        region.used_n += 1;
        return @ptrFromInt(fit.start);
    }

    /// Adds a region that holds `len` bytes at `alignment`. The regions of
    /// the pool that are wholly free are too small, or the part would have
    /// been cut from one: they are returned to the backing allocator, and
    /// the new region is at least as large as they were together, so that
    /// it can serve what they served. The memory held grows only by what
    /// they lacked.
    fn grow(self: *WorkMemory, pool: *Pool, len: usize, alignment: Alignment) ?Fit {
        var released: usize = 0;
        var index = pool.regions.items.len;
        while (index > 0) {
            index -= 1;
            const region = &pool.regions.items[index];
            if (region.used_n != 0) continue;
            released += region.memory.len;
            self.freeRegion(region);
            _ = pool.regions.orderedRemove(index);
        }
        pool.regions.ensureUnusedCapacity(self.backing, 1) catch return null;
        const base_len = roundUp(@max(len, pool.min_region_len, released), pool.granule) orelse return null;
        const region_alignment = alignment.max(pool.granule);
        // Round large regions up to OS page boundaries so sub-page chunk size
        // drift does not trigger repeated munmap/mmap cycles while exact MiB
        // requests stay exact.
        var region_len = base_len;
        var memory: ?[*]u8 = null;
        if (pool.min_region_len == 0) {
            const aligned_len = roundUp(base_len, Alignment.fromByteUnits(page_size)) orelse base_len;
            if (aligned_len > base_len) {
                if (self.backing.rawAlloc(aligned_len, region_alignment, @returnAddress())) |ptr| {
                    region_len = aligned_len;
                    memory = ptr;
                }
            }
        }
        const ptr = memory orelse self.backing.rawAlloc(base_len, region_alignment, @returnAddress()) orelse return null;
        var region: Region = .{ .memory = ptr[0..region_len], .alignment = region_alignment, .free = .empty, .max_free = region_len };
        region.free.ensureTotalCapacity(self.backing, 2) catch {
            self.backing.rawFree(region.memory, region_alignment, @returnAddress());
            return null;
        };
        region.free.appendAssumeCapacity(.{ .start = @intFromPtr(ptr), .len = region.memory.len });
        const inserted = pool.insertSorted(region);
        return .{ .region = inserted, .index = 0, .start = @intFromPtr(ptr) };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self: *WorkMemory = @ptrCast(@alignCast(ctx));
        const is_large = isLargeLen(len);
        const pool = if (is_large) &self.large else &self.small;
        const rounded = roundUp(len, pool.granule) orelse return null;
        const part_alignment = alignment.max(pool.granule);
        const fit = bestFit(pool, rounded, part_alignment) orelse self.grow(pool, rounded, part_alignment) orelse return null;
        return self.cut(fit, rounded);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        _ = alignment;
        _ = ret_addr;
        const self: *WorkMemory = @ptrCast(@alignCast(ctx));
        const is_large = isLargeLen(memory.len);
        // Never move an allocation's size class across the small/large boundary
        // in place, so `free` always finds the owning pool in O(1) pool lookup.
        if (isLargeLen(new_len) != is_large) return false;
        const g = granuleFor(is_large);
        const start = @intFromPtr(memory.ptr);
        const old_len = g.forward(memory.len);
        const new_rounded = roundUp(new_len, g) orelse return false;
        if (new_rounded == old_len) return true;
        const region = self.regionIn(is_large, start);
        if (new_rounded < old_len) {
            region.release(start + new_rounded, old_len - new_rounded);
            return true;
        }
        // Grows only into a free part that follows.
        const next = region.freeIndexAfter(start);
        if (next == region.free.items.len) return false;
        const following = &region.free.items[next];
        const extra = new_rounded - old_len;
        if (following.start != start + old_len or following.len < extra) return false;
        const was_max = following.len == region.max_free;
        if (following.len == extra) {
            _ = region.free.orderedRemove(next);
        } else {
            following.start += extra;
            following.len -= extra;
        }
        if (was_max) region.refreshMaxFree();
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        _ = alignment;
        _ = ret_addr;
        const self: *WorkMemory = @ptrCast(@alignCast(ctx));
        const is_large = isLargeLen(memory.len);
        const g = granuleFor(is_large);
        const start = @intFromPtr(memory.ptr);
        const region = self.regionIn(is_large, start);
        if (region.used_n == 1) {
            region.used_n = 0;
            region.free.items.len = 1;
            region.free.items[0] = .{ .start = region.startAddr(), .len = region.memory.len };
            region.max_free = region.memory.len;
            return;
        }
        region.release(start, g.forward(memory.len));
        region.used_n -= 1;
    }
};

/// Fails unless the free parts of every region are in order, inside the
/// region, cut at whole granules, apart from one another, and fewer than
/// the room kept for them.
fn expectConsistent(self: *const WorkMemory) !void {
    for ([_]*const Pool{ &self.small, &self.large }) |pool| {
        for (pool.regions.items) |*region| {
            const start = @intFromPtr(region.memory.ptr);
            try std.testing.expect(region.free.items.len <= region.used_n + 1);
            try std.testing.expect(region.free.capacity >= region.used_n + 1);
            var previous_end: ?usize = null;
            for (region.free.items) |extent| {
                try std.testing.expect(extent.len > 0 and pool.granule.check(extent.start) and pool.granule.check(extent.len));
                try std.testing.expect(extent.start >= start and extent.end() <= start + region.memory.len);
                if (previous_end) |end| try std.testing.expect(end < extent.start);
                previous_end = extent.end();
            }
        }
    }
}

const Live = struct { bytes: []u8, alignment: Alignment, tag: u8 };

fn expectTagged(live: Live) !void {
    for (live.bytes) |byte| try std.testing.expectEqual(live.tag, byte);
}

/// Allocates, frees and resizes at random, every part filled with a byte of
/// its own: a part that overlapped another would be found changed.
fn randomRun(self: *WorkMemory, seed: u64, ops: usize) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    const a = self.allocator();
    var lives: [48]?Live = @splat(null);
    defer for (&lives) |*slot| if (slot.*) |live| a.rawFree(live.bytes, live.alignment, 0);
    for (0..ops) |op| {
        const slot = &lives[random.uintLessThan(usize, lives.len)];
        if (slot.*) |*live| {
            try expectTagged(live.*);
            if (random.boolean()) {
                a.rawFree(live.bytes, live.alignment, 0);
                slot.* = null;
            } else {
                const new_len = 1 + random.uintLessThan(usize, live.bytes.len * 2);
                if (a.rawResize(live.bytes, live.alignment, new_len, 0)) {
                    live.bytes = live.bytes.ptr[0..new_len];
                    @memset(live.bytes, live.tag);
                }
            }
        } else {
            const len = switch (random.uintLessThan(u8, 3)) {
                0 => 1 + random.uintLessThan(usize, 200),
                1 => 1 + random.uintLessThan(usize, 20_000),
                else => large_min + random.uintLessThan(usize, 300_000),
            };
            const alignment: Alignment = @fromBackingInt(@intCast(random.uintLessThan(u6, 13)));
            const ptr = a.rawAlloc(len, alignment, 0) orelse continue;
            try std.testing.expect(alignment.check(@intFromPtr(ptr)));
            slot.* = .{ .bytes = ptr[0..len], .alignment = alignment, .tag = @truncate(op) };
            @memset(slot.*.?.bytes, slot.*.?.tag);
        }
        try expectConsistent(self);
    }
    for (&lives) |*slot| if (slot.*) |live| {
        try expectTagged(live);
        a.rawFree(live.bytes, live.alignment, 0);
        slot.* = null;
    };
    try std.testing.expectEqual(@as(usize, 0), self.usedCount());
    try expectConsistent(self);
}

test "random allocations keep their bytes and the free parts stay in order" {
    var work: WorkMemory = .init(std.testing.allocator);
    defer work.deinit();
    for (0..4) |seed| try randomRun(&work, seed, 3000);
    // Everything was freed: each region is one free part again.
    for ([_]*const Pool{ &work.small, &work.large }) |pool| {
        for (pool.regions.items) |region| try std.testing.expectEqual(@as(usize, 1), region.free.items.len);
    }
}

test "running out of memory anywhere leaves the allocator consistent" {
    for (0..200) |fail_index| {
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = fail_index });
        var work: WorkMemory = .init(failing.allocator());
        defer work.deinit();
        try randomRun(&work, 7, 400);
    }
}
