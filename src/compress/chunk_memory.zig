//! The memory a chunk compressor keeps until it is released: small parts in
//! an arena, large ones each on its own from the caller's allocator.
//!
//! An arena alone takes every new block half again as large as all it took
//! before, so the latents of a chunk, its largest parts, sat in blocks of
//! one and a half to two and a half times their size.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// From this size up, an allocation is a large part.
pub const large_min: usize = 64 * 1024;

const Large = struct {
    memory: []u8,
    alignment: Alignment,
};

pub const ChunkMemory = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    /// Inline slots for the 1–3 large buffers a chunk normally allocates,
    /// avoiding a separate heap `ArrayList` allocation per chunk.
    inline_large: [8]Large = undefined,
    inline_len: u8 = 0,
    /// Overflow list when a chunk allocates more than 8 large parts.
    extra_large: std.ArrayList(Large) = .empty,

    pub fn init(gpa: Allocator) ChunkMemory {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *ChunkMemory) void {
        for (self.inline_large[0..self.inline_len]) |part| self.gpa.rawFree(part.memory, part.alignment, @returnAddress());
        for (self.extra_large.items) |part| self.gpa.rawFree(part.memory, part.alignment, @returnAddress());
        self.extra_large.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    /// The allocator stays valid while `self` does not move.
    pub fn allocator(self: *ChunkMemory) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    const Found = union(enum) {
        inlined: usize,
        extra: usize,
    };

    fn findLarge(self: *const ChunkMemory, ptr: [*]u8) ?Found {
        var i: usize = self.inline_len;
        while (i > 0) {
            i -= 1;
            if (self.inline_large[i].memory.ptr == ptr) return .{ .inlined = i };
        }
        var j = self.extra_large.items.len;
        while (j > 0) {
            j -= 1;
            if (self.extra_large.items[j].memory.ptr == ptr) return .{ .extra = j };
        }
        return null;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ChunkMemory = @ptrCast(@alignCast(ctx));
        if (len < large_min) return self.arena.allocator().rawAlloc(len, alignment, ret_addr);
        if (self.inline_len < self.inline_large.len) {
            const ptr = self.gpa.rawAlloc(len, alignment, ret_addr) orelse return null;
            self.inline_large[self.inline_len] = .{ .memory = ptr[0..len], .alignment = alignment };
            self.inline_len += 1;
            return ptr;
        }
        self.extra_large.ensureUnusedCapacity(self.gpa, 1) catch return null;
        const ptr = self.gpa.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.extra_large.appendAssumeCapacity(.{ .memory = ptr[0..len], .alignment = alignment });
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ChunkMemory = @ptrCast(@alignCast(ctx));
        const found = self.findLarge(memory.ptr) orelse return self.arena.allocator().rawResize(memory, alignment, new_len, ret_addr);
        if (!self.gpa.rawResize(memory, alignment, new_len, ret_addr)) return false;
        switch (found) {
            .inlined => |i| self.inline_large[i].memory = memory.ptr[0..new_len],
            .extra => |j| self.extra_large.items[j].memory = memory.ptr[0..new_len],
        }
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ChunkMemory = @ptrCast(@alignCast(ctx));
        const found = self.findLarge(memory.ptr) orelse return self.arena.allocator().rawRemap(memory, alignment, new_len, ret_addr);
        const ptr = self.gpa.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        switch (found) {
            .inlined => |i| self.inline_large[i].memory = ptr[0..new_len],
            .extra => |j| self.extra_large.items[j].memory = ptr[0..new_len],
        }
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *ChunkMemory = @ptrCast(@alignCast(ctx));
        const found = self.findLarge(memory.ptr) orelse return self.arena.allocator().rawFree(memory, alignment, ret_addr);
        self.gpa.rawFree(memory, alignment, ret_addr);
        switch (found) {
            .inlined => |i| {
                self.inline_len -= 1;
                self.inline_large[i] = self.inline_large[self.inline_len];
            },
            .extra => |j| _ = self.extra_large.swapRemove(j),
        }
    }
};
