//! Centering of delta-encoded latents.
//!
//! Deltas are signed quantities stored in unsigned latents: without
//! centering, deltas in [-5, 5] would split into two far-apart ranges around
//! 0 and the maximum. Adding the middle of the latent range (with wrapping)
//! puts zero in the middle; the same addition undoes it.

const number = @import("../number.zig");
const simd = @import("../simd.zig");

pub inline fn toggle(comptime L: type, latent: L) L {
    return latent ^ number.mid(L);
}

pub fn toggleInPlace(comptime L: type, latents: []L) void {
    var done: usize = 0;
    if (comptime simd.lanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        while (done + lanes <= latents.len) : (done += lanes) {
            const chunk = latents[done..][0..lanes];
            chunk.* = @as(V, chunk.*) ^ @as(V, @splat(number.mid(L)));
        }
    }
    for (latents[done..]) |*latent| latent.* ^= number.mid(L);
}

pub fn copyToggled(comptime L: type, dst: []L, src: []const L) void {
    var done: usize = 0;
    if (comptime simd.lanes(L)) |lanes| {
        const V = @Vector(lanes, L);
        while (done + lanes <= dst.len) : (done += lanes) {
            dst[done..][0..lanes].* = @as(V, src[done..][0..lanes].*) ^ @as(V, @splat(number.mid(L)));
        }
    }
    for (dst[done..], src[done..dst.len]) |*d, s| d.* = s ^ number.mid(L);
}
