//! Which chunk takes over the decisions of which, so that a file is the
//! same bytes however many threads compress its chunks, in whatever order.
//!
//! The chunks are counted from the start of the file and grouped by
//! `group_n`. The first chunk of a group decides afresh, and its decision
//! is the hint of every other chunk of the next group (`choose.decide`).
//! A chunk depends so on the data of one chunk at a fixed place before it
//! and on nothing else; the chunks of the first group decide afresh. A
//! hint from the group before, not from its own, lets threads start the
//! chunks of a group without waiting for its first one to decide.

const std = @import("std");
const Allocator = std.mem.Allocator;
const choose = @import("compress/choose.zig");

/// Chunks per group. A fresh decision every 16 chunks: 4 million numbers
/// at the default chunk size.
pub const group_n = 16;

/// Whether chunk `k` of a file is the first of its group, which decides
/// afresh.
pub fn isHead(k: usize) bool {
    return k % group_n == 0;
}

pub fn DecisionLog(comptime T: type) type {
    return struct {
        /// What the first chunk of each group decided, by group.
        heads: std.ArrayList(Head) = .empty,
        /// How many chunks of the file have been handed out: the place in
        /// the file of the next chunk. After a call that failed the count
        /// is off, and the log must not be used any more.
        chunk_count: usize = 0,

        const Self = @This();
        pub const Decision = choose.Decision(T);
        const Head = union(enum) {
            pending,
            /// It made no decision worth taking over, or failed.
            none,
            decided: Decision,
        };

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.heads.deinit(gpa);
            self.* = undefined;
        }

        /// Makes room for the heads of chunks up to `end_chunk`, so that
        /// `record` never allocates.
        pub fn reserve(self: *Self, gpa: Allocator, end_chunk: usize) Allocator.Error!void {
            const groups = (end_chunk + group_n - 1) / group_n;
            try self.heads.ensureTotalCapacity(gpa, groups);
            while (self.heads.items.len < groups) self.heads.appendAssumeCapacity(.pending);
        }

        /// Whether the hint of chunk `k` is known.
        pub fn ready(self: *const Self, k: usize) bool {
            if (isHead(k) or k < group_n) return true;
            return self.heads.items[k / group_n - 1] != .pending;
        }

        /// The hint of chunk `k`, which must be `ready`.
        pub fn hint(self: *const Self, k: usize) ?Decision {
            if (isHead(k) or k < group_n) return null;
            return switch (self.heads.items[k / group_n - 1]) {
                .pending => unreachable,
                .none => null,
                .decided => |decision| decision,
            };
        }

        /// Records what chunk `k`, the first of its group, decided. The
        /// room must have been reserved.
        pub fn record(self: *Self, k: usize, decision: ?Decision) void {
            std.debug.assert(isHead(k));
            self.heads.items[k / group_n] = if (decision) |d| .{ .decided = d } else .none;
        }
    };
}

test "a chunk takes the decision of the first chunk of the group before" {
    const gpa = std.testing.allocator;
    var log: DecisionLog(u32) = .{};
    defer log.deinit(gpa);
    try log.reserve(gpa, 50);
    // The first group decides afresh, and so does every first chunk.
    for ([_]usize{ 0, 1, 15, 16, 32 }) |k| {
        try std.testing.expect(log.ready(k));
        try std.testing.expectEqual(@as(?DecisionLog(u32).Decision, null), log.hint(k));
    }
    try std.testing.expect(!log.ready(17));
    const decision: DecisionLog(u32).Decision = .{ .plan = .classic, .delta = .no_op, .cost = 1.5 };
    log.record(0, decision);
    try std.testing.expect(log.ready(17) and log.ready(31));
    try std.testing.expectEqual(@as(f32, 1.5), log.hint(31).?.cost);
    try std.testing.expect(!log.ready(33));
    log.record(16, null);
    try std.testing.expect(log.ready(33));
    try std.testing.expectEqual(@as(?DecisionLog(u32).Decision, null), log.hint(33));
}
