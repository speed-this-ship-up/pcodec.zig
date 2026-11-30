//! Classic mode: the single latent is the ordered image of the number.

const builtin = @import("builtin");
const number = @import("../number.zig");
const simd = @import("../simd.zig");

pub noinline fn split(comptime T: type, nums: []const T, primary: []number.Latent(T)) void {
    if (comptime @typeInfo(T) == .int and @typeInfo(T).int.signedness == .unsigned) {
        @memcpy(primary[0..nums.len], nums);
        return;
    }
    var done: usize = 0;
    if (comptime simd.lanes(number.Latent(T))) |lanes| {
        while (done + lanes <= nums.len) : (done += lanes) {
            primary[done..][0..lanes].* = number.toLatentOrderedVector(T, lanes, nums[done..][0..lanes].*);
        }
    } else if (comptime builtin.cpu.arch.isAARCH64()) {
        while (done + 4 <= nums.len) : (done += 4) {
            inline for (0..4) |k| primary[done + k] = number.toLatentOrdered(T, nums[done + k]);
        }
    }
    for (nums[done..], primary[done..nums.len]) |num, *latent| latent.* = number.toLatentOrdered(T, num);
}

pub fn join(comptime T: type, primary: []const number.Latent(T), dst: []T) void {
    if (comptime @typeInfo(T) == .int and @typeInfo(T).int.signedness == .unsigned) {
        @memcpy(dst, primary[0..dst.len]);
        return;
    }
    var done: usize = 0;
    if (comptime simd.lanes(number.Latent(T))) |lanes| {
        while (done + lanes <= dst.len) : (done += lanes) {
            dst[done..][0..lanes].* = number.fromLatentOrderedVector(T, lanes, primary[done..][0..lanes].*);
        }
    } else if (comptime builtin.cpu.arch.isAARCH64()) {
        while (done + 4 <= dst.len) : (done += 4) {
            inline for (0..4) |k| dst[done + k] = number.fromLatentOrdered(T, primary[done + k]);
        }
    }
    for (primary[done..dst.len], dst[done..]) |latent, *num| num.* = number.fromLatentOrdered(T, latent);
}
