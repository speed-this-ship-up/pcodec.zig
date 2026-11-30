//! Maps latents to their bins during compression.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const constants = @import("../constants.zig");
const aarch64 = @import("../arch/aarch64.zig");
const x86_64 = @import("../arch/x86_64.zig");
const BinCompressionInfo = @import("bin_optimization.zig").BinCompressionInfo;
const full_batch_n = constants.full_batch_n;

inline fn selectBin(comptime L: type, val: L, upper: L, probe: u32, idx: u32) u32 {
    if (comptime builtin.cpu.arch == .x86_64 and x86_64.assembles) {
        return x86_64.selectIfAbove(L, val, upper, probe, idx);
    }
    return if (val > upper) probe else idx;
}

/// Compact power-of-two bin layout for offset packing: keeps `lower` and
/// `offset_bits` in one cache line with a shift-only index calculation.
pub fn PackBin(comptime L: type) type {
    return struct {
        lower: L,
        offset_bits: u8,
    };
}

pub fn CompressionTable(comptime L: type) type {
    return struct {
        /// log2 of the size of `search_uppers`.
        search_size_log: u32,
        /// Shifted upper bounds: `search_uppers[i + 1] = infos[i].upper`,
        /// padded with `maxInt(L)`. Searching `l > search_uppers[idx + step]`
        /// lands directly on the exact bin without any `clamp_last`.
        search_uppers: []L,
        /// Compact bin descriptors for offset bit-packing.
        pack_bins: []PackBin(L),
        /// Borrowed; ascending by lower bound.
        infos: []const BinCompressionInfo(L),
        /// Direct lookup table for `u8` latents; zero-cost when `L != u8`.
        lut: if (L == u8) [256]u8 else void,

        const Self = @This();

        pub fn init(gpa: Allocator, infos: []const BinCompressionInfo(L)) Allocator.Error!Self {
            const search_size_log: u32 = if (infos.len <= 1) 0 else std.math.log2_int_ceil(usize, infos.len);
            const search_uppers: []L = if (L != u8 and infos.len > 1) blk: {
                const table_len = @as(usize, 1) << @intCast(search_size_log);
                const buf = try gpa.alloc(L, table_len);
                @memset(buf, std.math.maxInt(L));
                buf[0] = 0;
                for (infos, 0..) |info, i| {
                    std.debug.assert(i == 0 or infos[i - 1].lower < info.lower);
                    std.debug.assert(info.symbol == i);
                    // `l > (infos[i].lower - 1)` is identical to `l >= infos[i].lower`,
                    // and padding with `maxInt(L)` makes `l > maxInt(L)` always false
                    // even when `l == maxInt(L)`, eliminating `clamp_last`.
                    if (i > 0) buf[i] = info.lower - 1;
                }
                break :blk buf;
            } else &.{};
            errdefer gpa.free(search_uppers);

            const pack_bins: []PackBin(L) = if (infos.len > 1) blk: {
                const pb = try gpa.alloc(PackBin(L), infos.len);
                for (pb, infos) |*dst, info| {
                    dst.* = .{ .lower = info.lower, .offset_bits = @intCast(info.offset_bits) };
                }
                break :blk pb;
            } else &.{};
            errdefer gpa.free(pack_bins);

            const lut: if (L == u8) [256]u8 else void = if (L == u8) blk: {
                var table: [256]u8 = @splat(0);
                if (infos.len > 0) {
                    std.debug.assert(infos.len <= 256);
                    for (0..infos.len) |i| {
                        const start: usize = if (i == 0) 0 else infos[i].lower;
                        const end: usize = if (i + 1 < infos.len) infos[i + 1].lower else 256;
                        @memset(table[start..end], @intCast(i));
                    }
                }
                break :blk table;
            } else {};
            return .{
                .search_size_log = search_size_log,
                .search_uppers = search_uppers,
                .pack_bins = pack_bins,
                .infos = infos,
                .lut = lut,
            };
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            gpa.free(self.search_uppers);
            gpa.free(self.pack_bins);
            self.search_uppers = &.{};
            self.pack_bins = &.{};
        }

        /// Whether there is at most one bin, so that no search is needed.
        pub fn isTrivial(self: *const Self) bool {
            return self.infos.len <= 1;
        }

        /// Writes the index of the bin of every latent. Each latent must lie
        /// in some bin.
        pub fn binarySearch(self: *const Self, latents: []const L, search_idxs: *[full_batch_n]u32) void {
            std.debug.assert(latents.len <= full_batch_n);
            var tmp: [full_batch_n]u16 = undefined;
            self.binarySearchU16(latents, tmp[0..latents.len]);
            for (tmp[0..latents.len], search_idxs[0..latents.len]) |v, *dst| dst.* = v;
        }

        /// Writes 16-bit symbol indices directly for every latent in a batch.
        pub noinline fn binarySearchU16(self: *const Self, latents: []const L, bin_idxs: []u16) void {
            std.debug.assert(latents.len == bin_idxs.len and latents.len <= full_batch_n);
            if (comptime L == u8) {
                for (latents, bin_idxs) |v, *dst| dst.* = self.lut[v];
                return;
            }
            if (self.search_size_log == 0) {
                @memset(bin_idxs, 0);
                return;
            }
            const uppers = self.search_uppers;
            const top_step = @as(u32, 1) << @intCast(self.search_size_log - 1);
            const top_pivot = uppers[top_step];

            var i: usize = 0;
            if (comptime builtin.cpu.arch == .x86_64 and x86_64.assembles) {
                i = x86_64.tableBinarySearchU16Asm(L, uppers.ptr, latents.ptr, bin_idxs.ptr, top_step, latents.len);
            } else if (comptime builtin.cpu.arch == .aarch64 and aarch64.assembles) {
                i = aarch64.tableBinarySearchU16Asm(L, uppers.ptr, latents.ptr, bin_idxs.ptr, top_step, latents.len);
            } else {
                // 4-way unroll fits in x86-64's 15 GPRs without stack spills;
                // AArch64's 31 GPRs sustain 8 concurrent searches in registers.
                const group = comptime if (builtin.cpu.arch == .x86_64) 4 else 8;
                while (i + group <= latents.len) : (i += group) {
                    var vals: [group]L = undefined;
                    var idxs: [group]u32 = undefined;
                    inline for (0..group) |k| {
                        vals[k] = latents[i + k];
                        idxs[k] = selectBin(L, vals[k], top_pivot, top_step, 0);
                    }
                    var step = top_step >> 1;
                    while (step > 0) : (step >>= 1) {
                        inline for (0..group) |k| {
                            const probe = idxs[k] + step;
                            idxs[k] = selectBin(L, vals[k], uppers[probe], probe, idxs[k]);
                        }
                    }
                    inline for (0..group) |k| {
                        bin_idxs[i + k] = @intCast(idxs[k]);
                    }
                }
            }
            for (latents[i..], bin_idxs[i..]) |latent, *dst| {
                var idx: u32 = selectBin(L, latent, top_pivot, top_step, 0);
                var step = top_step >> 1;
                while (step > 0) : (step >>= 1) {
                    const probe = idx + step;
                    idx = selectBin(L, latent, uppers[probe], probe, idx);
                }
                dst.* = @intCast(idx);
            }
        }
    };
}
