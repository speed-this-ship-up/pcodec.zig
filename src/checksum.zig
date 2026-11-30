//! CRC-32C (Castagnoli), the checksum of the chunk-checksum format extension.
//!
//! Uses the CRC instructions of the build target where it has them, the
//! SSE4.2 `crc32` on x86-64 and `crc32cx` on AArch64, and a table-driven
//! fallback otherwise. All produce identical values.

const std = @import("std");
const builtin = @import("builtin");
const aarch64 = @import("arch/aarch64.zig");
const x86_64 = @import("arch/x86_64.zig");

/// Which instructions compute the checksum. They are written in assembly,
/// which is left to the LLVM backend: Zig's own backends know only a part of
/// the instruction sets.
const Hardware = enum { none, sse42, armv8 };

const hardware: Hardware = if (builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm and
    std.Target.x86.featureSetHas(builtin.cpu.features, .crc32))
    .sse42
else if (aarch64.has_crc)
    .armv8
else
    .none;

/// Reflected CRC-32C polynomial.
const polynomial: u32 = 0x82F63B78;

/// Slice-by-8 lookup tables for the portable fallback.
const slice_tables: [8][256]u32 = blk: {
    @setEvalBranchQuota(20_000);
    var entries: [8][256]u32 = undefined;
    for (&entries[0], 0..) |*entry, i| {
        var crc: u32 = @intCast(i);
        for (0..8) |_| crc = if (crc & 1 != 0) (crc >> 1) ^ polynomial else crc >> 1;
        entry.* = crc;
    }
    for (1..8) |t| {
        for (0..256) |i| {
            const prev = entries[t - 1][i];
            entries[t][i] = entries[0][@as(u8, @truncate(prev))] ^ (prev >> 8);
        }
    }
    break :blk entries;
};

fn gf2MatrixTimes(mat: *const [32]u32, vec: u32) u32 {
    var sum: u32 = 0;
    var v = vec;
    while (v != 0) {
        const bit = @ctz(v);
        sum ^= mat[bit];
        v &= v - 1;
    }
    return sum;
}

fn gf2MatrixSquare(mat: *const [32]u32) [32]u32 {
    var out: [32]u32 = undefined;
    for (&out, 0..) |*row, i| row.* = gf2MatrixTimes(mat, mat[i]);
    return out;
}

/// Builds a 4x256 byte lookup table that shifts a CRC-32C state by `2^log2_bytes`
/// zero bytes in 4 loads + 3 XORs (~5 cycles instead of ~300 cycles).
fn makeShiftTable(comptime log2_bytes: comptime_int) [4][256]u32 {
    @setEvalBranchQuota(200_000);
    var mat: [32]u32 = undefined;
    for (0..32) |b| {
        const s: u32 = @as(u32, 1) << @intCast(b);
        mat[b] = slice_tables[0][@as(u8, @truncate(s))] ^ (s >> 8);
    }
    for (0..log2_bytes) |_| mat = gf2MatrixSquare(&mat);
    var table: [4][256]u32 = undefined;
    for (0..4) |byte_idx| {
        for (0..256) |v| {
            table[byte_idx][v] = gf2MatrixTimes(&mat, @as(u32, @intCast(v)) << @intCast(byte_idx * 8));
        }
    }
    return table;
}

const shift_1024 = makeShiftTable(10);
const shift_128 = makeShiftTable(7);

fn gf2MulReflected(a: u32, b: u32) u32 {
    var res: u32 = 0;
    var cur = a;
    var k: usize = 0;
    while (k < 32) : (k += 1) {
        if (((b >> @intCast(31 - k)) & 1) != 0) res ^= cur;
        cur = if (cur & 1 != 0) (cur >> 1) ^ polynomial else cur >> 1;
    }
    return res;
}

/// Computes `x^exp mod CRC32C(x)` in reflected representation
/// (bit `31 - k` holds coefficient of `x^k`).
fn shiftPoly(comptime exp: usize) u32 {
    @setEvalBranchQuota(50_000);
    var res: u32 = @as(u32, 1) << 31;
    var base: u32 = @as(u32, 1) << 30;
    var e = exp;
    while (e > 0) : (e >>= 1) {
        if (e & 1 != 0) res = gf2MulReflected(res, base);
        base = gf2MulReflected(base, base);
    }
    return res;
}

fn foldPair(comptime dist_bytes: usize) [2]u64 {
    return .{
        shiftPoly(8 * dist_bytes + 31),
        shiftPoly(8 * (dist_bytes - 8) + 31),
    };
}

fn foldPair256(comptime dist_bytes: usize) [4]u64 {
    const p = foldPair(dist_bytes);
    return .{ p[0], p[1], p[0], p[1] };
}

fn combineConst(comptime stripe_bytes: usize) u64 {
    return shiftPoly(8 * stripe_bytes - 33);
}

const vpclmul_table: [4][4]u64 align(32) = .{
    foldPair256(128),
    foldPair256(64),
    foldPair256(32),
    foldPair256(16),
};

const sse42_comb_consts: [5]u64 align(16) = .{
    combineConst(2048),
    combineConst(1024),
    combineConst(256),
    combineConst(128),
    combineConst(64),
};

const pmull_table: [3][2]u64 align(16) = .{
    foldPair(64),
    foldPair(32),
    foldPair(16),
};

const armv8_hybrid_consts: [9]u64 align(16) = .{
    combineConst(2048),
    combineConst(1536),
    combineConst(1024),
    combineConst(512),
    combineConst(384),
    combineConst(256),
    combineConst(128),
    combineConst(192),
    combineConst(64),
};

inline fn shiftBy(comptime table: *const [4][256]u32, crc: u32) u32 {
    return table[0][crc & 0xff] ^
        table[1][(crc >> 8) & 0xff] ^
        table[2][(crc >> 16) & 0xff] ^
        table[3][crc >> 24];
}

pub const Crc32c = struct {
    state: u32 = 0xFFFF_FFFF,

    /// Bytes of an encoded checksum.
    pub const size = 4;

    pub fn update(self: *Crc32c, bytes: []const u8) void {
        self.state = switch (hardware) {
            .none => updateTable(self.state, bytes),
            .sse42 => updateSse42(self.state, bytes),
            .armv8 => updateArmv8(self.state, bytes),
        };
    }

    pub fn final(self: Crc32c) u32 {
        return ~self.state;
    }

    /// The checksum of `bytes` alone.
    pub fn hash(bytes: []const u8) u32 {
        var crc: Crc32c = .{};
        crc.update(bytes);
        return crc.final();
    }
};

fn updateTable(initial: u32, bytes: []const u8) u32 {
    var crc = initial;
    var rest = bytes;
    while (rest.len >= 8) : (rest = rest[8..]) {
        const lo = crc ^ std.mem.readInt(u32, rest[0..4], .little);
        const hi = std.mem.readInt(u32, rest[4..8], .little);
        crc = slice_tables[7][lo & 0xff] ^
            slice_tables[6][(lo >> 8) & 0xff] ^
            slice_tables[5][(lo >> 16) & 0xff] ^
            slice_tables[4][lo >> 24] ^
            slice_tables[3][hi & 0xff] ^
            slice_tables[2][(hi >> 8) & 0xff] ^
            slice_tables[1][(hi >> 16) & 0xff] ^
            slice_tables[0][hi >> 24];
    }
    for (rest) |byte| crc = slice_tables[0][@as(u8, @truncate(crc)) ^ byte] ^ (crc >> 8);
    return crc;
}

inline fn sse42Step64(crc: u64, word: u64) u64 {
    var wide = crc;
    asm ("crc32q %[word], %[crc]"
        : [crc] "+r" (wide),
        : [word] "rm" (word),
    );
    return wide;
}

inline fn sse42Step32(crc: u32, word: u32) u32 {
    var out = crc;
    asm ("crc32l %[word], %[crc]"
        : [crc] "+r" (out),
        : [word] "rm" (word),
    );
    return out;
}

inline fn sse42Step16(crc: u32, word: u16) u32 {
    var out = crc;
    asm ("crc32w %[word], %[crc]"
        : [crc] "+r" (out),
        : [word] "rm" (word),
    );
    return out;
}

inline fn sse42Step8(crc: u32, byte: u8) u32 {
    var out = crc;
    asm ("crc32b %[byte], %[crc]"
        : [crc] "+r" (out),
        : [byte] "rm" (byte),
    );
    return out;
}

fn updateSse42(initial: u32, bytes: []const u8) u32 {
    if (x86_64.useVpclmulqdq()) {
        return x86_64.crc32cVpclmulAsm(initial, bytes.ptr, bytes.len, &vpclmul_table);
    }
    if (x86_64.has_avx2 and x86_64.usePclmul()) {
        return x86_64.crc32cSse42PclmulAsm(initial, bytes.ptr, bytes.len, &sse42_comb_consts);
    }
    return updateSse42Scalar(initial, bytes);
}

fn updateSse42Scalar(initial: u32, bytes: []const u8) u32 {
    var state = initial;
    var rest = bytes;
    // 3-way ILP over fixed 1024-byte cache-resident stripes (3072 B / block).
    while (rest.len >= 3 * 1024) {
        const s0 = rest[0..1024];
        const s1 = rest[1024..2048];
        const s2 = rest[2048..3072];
        var c0: u64 = state;
        var c1: u64 = 0;
        var c2: u64 = 0;
        var i: usize = 0;
        while (i < 1024) : (i += 8) {
            c0 = sse42Step64(c0, std.mem.readInt(u64, s0[i..][0..8], .little));
            c1 = sse42Step64(c1, std.mem.readInt(u64, s1[i..][0..8], .little));
            c2 = sse42Step64(c2, std.mem.readInt(u64, s2[i..][0..8], .little));
        }
        state = shiftBy(&shift_1024, shiftBy(&shift_1024, @truncate(c0)) ^ @as(u32, @truncate(c1))) ^ @as(u32, @truncate(c2));
        rest = rest[3 * 1024 ..];
    }
    while (rest.len >= 3 * 128) {
        const s0 = rest[0..128];
        const s1 = rest[128..256];
        const s2 = rest[256..384];
        var c0: u64 = state;
        var c1: u64 = 0;
        var c2: u64 = 0;
        var i: usize = 0;
        while (i < 128) : (i += 8) {
            c0 = sse42Step64(c0, std.mem.readInt(u64, s0[i..][0..8], .little));
            c1 = sse42Step64(c1, std.mem.readInt(u64, s1[i..][0..8], .little));
            c2 = sse42Step64(c2, std.mem.readInt(u64, s2[i..][0..8], .little));
        }
        state = shiftBy(&shift_128, shiftBy(&shift_128, @truncate(c0)) ^ @as(u32, @truncate(c1))) ^ @as(u32, @truncate(c2));
        rest = rest[3 * 128 ..];
    }
    var wide: u64 = state;
    while (rest.len >= 8) : (rest = rest[8..]) {
        wide = sse42Step64(wide, std.mem.readInt(u64, rest[0..8], .little));
    }
    var crc: u32 = @truncate(wide);
    if (rest.len >= 4) {
        crc = sse42Step32(crc, std.mem.readInt(u32, rest[0..4], .little));
        rest = rest[4..];
    }
    if (rest.len >= 2) {
        crc = sse42Step16(crc, std.mem.readInt(u16, rest[0..2], .little));
        rest = rest[2..];
    }
    if (rest.len == 1) crc = sse42Step8(crc, rest[0]);
    return crc;
}

fn updateArmv8(initial: u32, bytes: []const u8) u32 {
    if (aarch64.usePmull()) {
        return aarch64.crc32cArmv8HybridAsm(initial, bytes.ptr, bytes.len, &pmull_table, &armv8_hybrid_consts);
    }
    return updateArmv8Scalar(initial, bytes);
}

fn updateArmv8Scalar(initial: u32, bytes: []const u8) u32 {
    var crc = initial;
    var rest = bytes;
    // 4-way ILP saturates Neoverse V3AE's dual 2-cycle `crc32cx` pipelines.
    while (rest.len >= 4 * 1024) {
        const s0 = rest[0..1024];
        const s1 = rest[1024..2048];
        const s2 = rest[2048..3072];
        const s3 = rest[3072..4096];
        var c0: u32 = crc;
        var c1: u32 = 0;
        var c2: u32 = 0;
        var c3: u32 = 0;
        var i: usize = 0;
        while (i < 1024) : (i += 8) {
            c0 = aarch64.crc32c64(c0, std.mem.readInt(u64, s0[i..][0..8], .little));
            c1 = aarch64.crc32c64(c1, std.mem.readInt(u64, s1[i..][0..8], .little));
            c2 = aarch64.crc32c64(c2, std.mem.readInt(u64, s2[i..][0..8], .little));
            c3 = aarch64.crc32c64(c3, std.mem.readInt(u64, s3[i..][0..8], .little));
        }
        const m01 = shiftBy(&shift_1024, c0) ^ c1;
        const m012 = shiftBy(&shift_1024, m01) ^ c2;
        crc = shiftBy(&shift_1024, m012) ^ c3;
        rest = rest[4 * 1024 ..];
    }
    while (rest.len >= 4 * 128) {
        const s0 = rest[0..128];
        const s1 = rest[128..256];
        const s2 = rest[256..384];
        const s3 = rest[384..512];
        var c0: u32 = crc;
        var c1: u32 = 0;
        var c2: u32 = 0;
        var c3: u32 = 0;
        var i: usize = 0;
        while (i < 128) : (i += 8) {
            c0 = aarch64.crc32c64(c0, std.mem.readInt(u64, s0[i..][0..8], .little));
            c1 = aarch64.crc32c64(c1, std.mem.readInt(u64, s1[i..][0..8], .little));
            c2 = aarch64.crc32c64(c2, std.mem.readInt(u64, s2[i..][0..8], .little));
            c3 = aarch64.crc32c64(c3, std.mem.readInt(u64, s3[i..][0..8], .little));
        }
        const m01 = shiftBy(&shift_128, c0) ^ c1;
        const m012 = shiftBy(&shift_128, m01) ^ c2;
        crc = shiftBy(&shift_128, m012) ^ c3;
        rest = rest[4 * 128 ..];
    }
    while (rest.len >= 8) : (rest = rest[8..]) {
        crc = aarch64.crc32c64(crc, std.mem.readInt(u64, rest[0..8], .little));
    }
    if (rest.len >= 4) {
        crc = aarch64.crc32c32(crc, std.mem.readInt(u32, rest[0..4], .little));
        rest = rest[4..];
    }
    if (rest.len >= 2) {
        crc = aarch64.crc32c16(crc, std.mem.readInt(u16, rest[0..2], .little));
        rest = rest[2..];
    }
    if (rest.len == 1) crc = aarch64.crc32c8(crc, rest[0]);
    return crc;
}

fn updateReference(initial: u32, bytes: []const u8) u32 {
    var crc = initial;
    for (bytes) |byte| crc = slice_tables[0][@as(u8, @truncate(crc)) ^ byte] ^ (crc >> 8);
    return crc;
}

test "the table and the instructions agree on every length up to 64 and across ILP thresholds" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    var data: [5000]u8 = undefined;
    prng.random().bytes(&data);
    for (0..265) |len| {
        const expected = updateReference(0xFFFF_FFFF, data[0..len]);
        try std.testing.expectEqual(expected, updateTable(0xFFFF_FFFF, data[0..len]));
        switch (hardware) {
            .none => {},
            .sse42 => try std.testing.expectEqual(expected, updateSse42(0xFFFF_FFFF, data[0..len])),
            .armv8 => try std.testing.expectEqual(expected, updateArmv8(0xFFFF_FFFF, data[0..len])),
        }
        try std.testing.expectEqual(~expected, Crc32c.hash(data[0..len]));
    }
    for ([_]usize{ 383, 384, 385, 511, 512, 513, 1024, 3071, 3072, 3073, 4095, 4096, 4097, 5000 }) |len| {
        const expected = updateReference(0xFFFF_FFFF, data[0..len]);
        try std.testing.expectEqual(expected, updateTable(0xFFFF_FFFF, data[0..len]));
        try std.testing.expectEqual(~expected, Crc32c.hash(data[0..len]));
    }
}
