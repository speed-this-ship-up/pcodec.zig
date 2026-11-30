//! Joins the latents of one batch into numbers, according to the mode.

const std = @import("std");
const number = @import("../number.zig");
const chunk_core = @import("chunk.zig");
const classic = @import("../mode/classic.zig");
const dict = @import("../mode/dict.zig");
const float_mult = @import("../mode/float_mult.zig");
const float_quant = @import("../mode/float_quant.zig");
const int_mult = @import("../mode/int_mult.zig");
const Mode = @import("../meta/mode.zig").Mode;

/// Writes `dst.len` numbers from the first `dst.len` latents of the scratch.
/// The mode must be valid for `T`, which chunk metadata validation ensures.
/// Fails with `Corruption` on a dictionary index out of range.
pub fn joinBatch(
    comptime T: type,
    mode: *const Mode,
    dict_values: ?[]const T,
    dict_bounds_proven: bool,
    scratch: *const chunk_core.PageScratch,
    dst: []T,
) error{Corruption}!void {
    const L = number.Latent(T);
    const is_float = @typeInfo(T) == .float;
    const primary = scratch.primary.constLatentsAs(L)[0..dst.len];
    const secondary = scratch.secondary.constLatentsAs(L)[0..dst.len];
    switch (mode.*) {
        .classic => classic.join(T, primary, dst),
        .dict => |values| {
            const indices = scratch.primary.constLatentsAs(u32)[0..dst.len];
            if (dict_values) |decoded| {
                try dict.joinDecoded(T, decoded, indices, dict_bounds_proven, dst);
            } else if (@typeInfo(T) == .int and @typeInfo(T).int.signedness == .unsigned) {
                try dict.joinDecoded(T, @ptrCast(values.get(L)), indices, dict_bounds_proven, dst);
            } else {
                try dict.join(T, values.get(L), indices, dst);
            }
        },
        .int_mult => |base| {
            if (is_float) unreachable;
            int_mult.join(T, base.get(L), primary, secondary, dst);
        },
        .float_mult => |base| {
            if (!is_float) unreachable;
            const fbase = number.fromLatentOrdered(T, base.get(L));
            if (scratch.secondary.filled_with == number.mid(L)) {
                float_mult.joinNoAdj(T, fbase, primary, dst);
            } else {
                float_mult.join(T, fbase, primary, secondary, dst);
            }
        },
        .float_quant => |k| {
            if (!is_float) unreachable;
            float_quant.join(T, k, primary, secondary, dst);
        },
    }
}
