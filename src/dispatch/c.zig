//! The C libraries that carry a copy of the codec for each processor level
//! of `cpu_levels.zig`. Every function of `include/pcodec.h` is exported
//! here and runs in the copy for the highest level the processor supports,
//! found on the first call. A handle is made and used by that one copy.

const std = @import("std");
const cpu = @import("cpu");
/// The `c_api.zig` of every copy, lowest level first.
const copies = @import("copies").c_api;
const first = copies[0];

comptime {
    if (copies.len != cpu.levels.len) @compileError("one copy per processor level");
}

/// A library does not write to the standard error of its host.
pub const std_options: std.Options = .{ .log_level = .err };

/// Drop the DWARF unwinder and 256 KiB signal stack from the C libraries.
pub const panic = std.debug.no_panic;

comptime {
    for (first.exported) |name| @export(&Forward(name).function, .{ .name = name });
}

/// The exported function `name`: the signature of the first copy's, the
/// body a call of the chosen copy's. The copies declare the same types,
/// each its own, so the arguments and the result are converted between
/// them: pointers by casting, enums by value.
fn Forward(comptime name: []const u8) type {
    const info = @typeInfo(@TypeOf(@field(first, name))).@"fn";
    const R = info.return_type.?;
    const P = struct {
        fn of(comptime i: usize) type {
            return info.param_types[i].?;
        }
    }.of;
    return struct {
        fn call(args: anytype) R {
            switch (cpu.best()) {
                inline 0...copies.len - 1 => |level| {
                    const target = @field(copies[level], name);
                    const Target = @typeInfo(@TypeOf(target)).@"fn";
                    var converted: std.meta.ArgsTuple(@TypeOf(target)) = undefined;
                    inline for (&converted, args, 0..) |*slot, arg, i| slot.* = convert(Target.param_types[i].?, arg);
                    return convert(R, @call(.auto, target, converted));
                },
                else => unreachable,
            }
        }

        const function = switch (info.param_types.len) {
            0 => struct {
                fn f() callconv(.c) R {
                    return call(.{});
                }
            }.f,
            1 => struct {
                fn f(a: P(0)) callconv(.c) R {
                    return call(.{a});
                }
            }.f,
            2 => struct {
                fn f(a: P(0), b: P(1)) callconv(.c) R {
                    return call(.{ a, b });
                }
            }.f,
            3 => struct {
                fn f(a: P(0), b: P(1), c: P(2)) callconv(.c) R {
                    return call(.{ a, b, c });
                }
            }.f,
            4 => struct {
                fn f(a: P(0), b: P(1), c: P(2), d: P(3)) callconv(.c) R {
                    return call(.{ a, b, c, d });
                }
            }.f,
            5 => struct {
                fn f(a: P(0), b: P(1), c: P(2), d: P(3), e: P(4)) callconv(.c) R {
                    return call(.{ a, b, c, d, e });
                }
            }.f,
            6 => struct {
                fn f(a: P(0), b: P(1), c: P(2), d: P(3), e: P(4), g: P(5)) callconv(.c) R {
                    return call(.{ a, b, c, d, e, g });
                }
            }.f,
            7 => struct {
                fn f(a: P(0), b: P(1), c: P(2), d: P(3), e: P(4), g: P(5), h: P(6)) callconv(.c) R {
                    return call(.{ a, b, c, d, e, g, h });
                }
            }.f,
            else => @compileError("add an arity for " ++ name),
        };
    };
}

/// `value` as the same C type declared in another copy.
fn convert(comptime To: type, value: anytype) To {
    const From = @TypeOf(value);
    if (From == To) return value;
    return switch (@typeInfo(To)) {
        .pointer, .optional => @ptrCast(@alignCast(value)),
        .@"enum" => @fromBackingInt(@backingInt(value)),
        else => @compileError("cannot pass " ++ @typeName(From) ++ " as " ++ @typeName(To)),
    };
}
