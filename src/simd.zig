//! Vector lengths for the elementwise loops of the codec.
//!
//! The compiler this is written for, Zig 0.17, does not turn a loop over a
//! slice into vector code on any target: `for (xs) |*x| x.* +%= c` adds one
//! element at a time. The loops that run once per number are therefore
//! written over vectors by hand, each followed by a scalar loop for what is
//! left of the slice.

const std = @import("std");
const builtin = @import("builtin");

/// How many elements of the integer type `Element` a loop should handle at
/// once: as many as one vector register of the target holds, or null to
/// stay scalar.
///
/// On AArch64 that is null for 64-bit elements. A NEON register holds two of
/// them, and the cores this was measured on (Neoverse V3AE) run two vector
/// operations per cycle against six scalar ones: a loop with three
/// operations per element is a third slower over vectors there.
pub fn lanes(comptime Element: type) ?comptime_int {
    comptime std.debug.assert(@typeInfo(Element) == .int);
    if (builtin.cpu.arch.isAARCH64() and @bitSizeOf(Element) >= 64) return null;
    return registerLanes(Element);
}

/// How many elements of `Element` one vector register of the target holds,
/// or null if it has no vector registers for them.
///
/// This module may be built for a higher processor level than the program
/// around it: the tool and the C libraries carry a copy for each level
/// (`cpu_levels.zig`). `std.simd.suggestVectorLength` answers for the
/// program's target, so the target of this module is asked instead.
pub fn registerLanes(comptime Element: type) ?comptime_int {
    return std.simd.suggestVectorLengthForCpu(Element, builtin.cpu);
}

test "lanes fills one register" {
    const narrow = lanes(u8) orelse return;
    try std.testing.expectEqual(narrow, 2 * lanes(u16).?);
    try std.testing.expectEqual(narrow, 4 * lanes(u32).?);
    if (lanes(u64)) |wide| try std.testing.expectEqual(narrow, 8 * wide);
}
