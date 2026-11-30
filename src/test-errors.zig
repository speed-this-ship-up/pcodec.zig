//! Tests of the public declarations of `errors.zig`.

const std = @import("std");
const errors = @import("errors.zig");
const Diagnostics = errors.Diagnostics;
const Reason = errors.Reason;
const corruption = errors.corruption;
const invalidArgument = errors.invalidArgument;

test "Diagnostics.set ignores a null target and records into a real one" {
    Diagnostics.set(null, .bad_magic, 3);
    var diag: Diagnostics = .{};
    Diagnostics.set(&diag, .bad_magic, 3);
    try std.testing.expectEqual(Reason.bad_magic, diag.reason);
    try std.testing.expectEqual(@as(?u64, 3), diag.byte_offset);
}

test "corruption and invalidArgument record the reason" {
    var diag: Diagnostics = .{};
    try std.testing.expectEqual(error.Corruption, corruption(&diag, .unknown_mode));
    try std.testing.expectEqual(Reason.unknown_mode, diag.reason);
    try std.testing.expectEqual(error.InvalidArgument, invalidArgument(&diag, .empty_chunk));
    try std.testing.expectEqual(Reason.empty_chunk, diag.reason);
    try std.testing.expectEqual(error.Corruption, corruption(null, .unknown_mode));
}
