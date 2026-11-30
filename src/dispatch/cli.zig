//! The command-line tool with a copy of the codec for each processor level
//! of `cpu_levels.zig`. It runs in the copy for the highest level the
//! processor supports. `PCODEC_CPU=<model>` chooses another level the
//! processor supports, for tests and measurements.

const std = @import("std");
const builtin = @import("builtin");
const cpu = @import("cpu");
/// The `cli/main.zig` of every copy, lowest level first.
const copies = @import("copies").cli;

pub const panic = if (builtin.mode == .fast or builtin.mode == .small)
    std.debug.no_panic
else
    std.debug.FullPanic(std.debug.defaultPanic);

comptime {
    if (copies.len != cpu.levels.len) @compileError("one copy per processor level");
}

pub fn main(init: std.process.Init) u8 {
    const level = choose(init.environ_map) orelse return 2;
    switch (level) {
        inline 0...copies.len - 1 => |index| return copies[index].main(init),
        else => unreachable,
    }
}

fn choose(environ: *const std.process.Environ.Map) ?usize {
    const wanted = environ.get("PCODEC_CPU") orelse return cpu.best();
    if (cpu.find(wanted)) |index| return index;
    std.debug.print("pcodec: PCODEC_CPU={s} is not a level of this build that this processor supports; the levels:", .{wanted});
    for (cpu.levels) |level| std.debug.print(" {s}", .{level.model});
    std.debug.print("\n", .{});
    return null;
}
