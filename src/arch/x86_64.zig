//! x86-64 instructions that Zig cannot express: AVX2 gathers, the
//! permutation by run-time indices, and a conditional move that stays one.
//!
//! The portable code calls these only when `has_avx2` is true, which is
//! known at compile time, and the gathers only when `useGather()` is.
//!
//! Gathers pay off on cores with fast gather hardware. Measured on a Core
//! Ultra 9 275HX (see `docs/benchmarks.md`): reading the offsets of a batch
//! is 1.6 to 3.4 times faster on the performance cores, on a par for 32-bit
//! loads on the efficiency cores and 25 to 75 % slower there for 64-bit
//! loads. So they are used where `cpu.gathersAreFast` says the processor
//! has such hardware, unless the build says otherwise with `-Dgather`.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const cpu = @import("../cpu.zig");

/// Whether the compiler backend assembles the instructions used here. Zig's
/// own x86-64 backend, the default of Debug builds, knows only a part of the
/// instruction set; with it the portable paths are taken instead.
pub const assembles = builtin.zig_backend == .stage2_llvm;

/// Whether the AVX2 paths can be used: the target has AVX2 and the backend
/// assembles it.
pub const has_avx2 = builtin.cpu.arch == .x86_64 and assembles and
    std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);

pub const has_avx512f = has_avx2 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx512f);
pub const has_avx512cd = has_avx512f and std.Target.x86.featureSetHas(builtin.cpu.features, .avx512cd);
pub const has_avx512dq = has_avx512f and std.Target.x86.featureSetHas(builtin.cpu.features, .avx512dq);
pub const has_avx512bw = has_avx512f and std.Target.x86.featureSetHas(builtin.cpu.features, .avx512bw);
pub const has_avx512vl = has_avx512f and std.Target.x86.featureSetHas(builtin.cpu.features, .avx512vl);
pub const has_bmi2 = builtin.cpu.arch == .x86_64 and assembles and std.Target.x86.featureSetHas(builtin.cpu.features, .bmi2);
pub const has_crc32 = builtin.cpu.arch == .x86_64 and assembles and std.Target.x86.featureSetHas(builtin.cpu.features, .crc32);
pub const has_pclmul = builtin.cpu.arch == .x86_64 and assembles and std.Target.x86.featureSetHas(builtin.cpu.features, .pclmul);
pub const has_vpclmulqdq = has_avx2 and std.Target.x86.featureSetHas(builtin.cpu.features, .vpclmulqdq);

pub inline fn usePclmul() bool {
    return builtin.cpu.arch == .x86_64 and assembles and (has_pclmul or cpu.hasPclmul());
}

pub inline fn useVpclmulqdq() bool {
    return has_avx2 and (has_vpclmulqdq or cpu.hasVpclmulqdq());
}

/// Whether the build allows the gathers: `-Dgather=false` leaves them out.
pub const can_gather = has_avx2 and build_options.gather != false;

/// Whether to use the gathers: as `-Dgather` says, or else as the
/// processor is found to be on the first call.
pub inline fn useGather() bool {
    if (!can_gather) return false;
    return switch (gather_choice.load(.monotonic)) {
        .on_all, .on_hybrid => true,
        .off => false,
        .unknown => chooseGather() != .off,
    };
}

/// Whether to use 64-bit gathers (`vpgatherdq`) on the core executing the
/// current page: on hybrid Intel CPUs, E-cores pay a 25–75 % penalty on 64-bit
/// gathers, so skip them when running on an efficiency core. Call once per
/// page rather than per batch (CPUID is serializing).
pub inline fn useGather64OnCurrentCore() bool {
    if (!can_gather) return false;
    const choice = switch (gather_choice.load(.monotonic)) {
        .unknown => chooseGather(),
        else => |known| known,
    };
    return switch (choice) {
        .on_all => true,
        .off => false,
        .on_hybrid => !cpu.currentCoreIsEfficiency(),
        .unknown => unreachable,
    };
}

const GatherChoice = enum(u8) { unknown, off, on_all, on_hybrid };
var gather_choice: std.atomic.Value(GatherChoice) = .init(.unknown);

fn chooseGather() GatherChoice {
    @branchHint(.cold);
    const choice: GatherChoice = if (build_options.gather) |forced|
        if (forced) .on_all else .off
    else if (!cpu.gathersAreFast())
        .off
    else if (cpu.isHybrid())
        .on_hybrid
    else
        .on_all;
    gather_choice.store(choice, .monotonic);
    return choice;
}

/// Loads eight unaligned little-endian 32-bit words, one from each byte
/// offset `idx[i]` past `base`. Offsets are below 2^31.
pub inline fn gather32x8(base: [*]const u8, idx: @Vector(8, u32)) @Vector(8, u32) {
    // The gather clears its mask as it completes each element. Zeroing `out`
    // via `vpxor` breaks the false dependency on stale destination registers.
    var mask: @Vector(8, u32) = @splat(0xFFFF_FFFF);
    var out: @Vector(8, u32) = undefined;
    asm (
        \\vpxor %[out], %[out], %[out]
        \\vpgatherdd %[mask], (%[base],%[idx],1), %[out]
        : [out] "=&x" (out),
          [mask] "+x" (mask),
        : [base] "r" (base),
          [idx] "x" (idx),
          [mem] "*m" (base),
    );
    return out;
}

/// Loads four unaligned little-endian 64-bit words, one from each byte
/// offset `idx[i]` past `base`. Offsets are below 2^31.
pub inline fn gather64x4(base: [*]const u8, idx: @Vector(4, u32)) @Vector(4, u64) {
    var mask: @Vector(4, u64) = @splat(0xFFFF_FFFF_FFFF_FFFF);
    var out: @Vector(4, u64) = undefined;
    asm (
        \\vpxor %[out], %[out], %[out]
        \\vpgatherdq %[mask], (%[base],%[idx],1), %[out]
        : [out] "=&x" (out),
          [mask] "+x" (mask),
        : [base] "r" (base),
          [idx] "x" (idx),
          [mem] "*m" (base),
    );
    return out;
}

/// Loads sixteen unaligned little-endian 32-bit words (AVX-512F).
pub inline fn gather32x16(base: [*]const u8, idx: @Vector(16, u32)) @Vector(16, u32) {
    var out: @Vector(16, u32) = undefined;
    var clobber_k1: u16 = undefined;
    asm (
        \\kxnorw %%k1, %%k1, %%k1
        \\vpxord %[out], %[out], %[out]
        \\vpgatherdd (%[base],%[idx],1), %[out] {%%k1}
        : [out] "=&v" (out),
          [clobber_k1] "=&{k1}" (clobber_k1),
        : [base] "r" (base),
          [idx] "v" (idx),
          [mem] "*m" (base),
    );
    return out;
}

/// Loads eight unaligned little-endian 64-bit words (AVX-512F).
pub inline fn gather64x8(base: [*]const u8, idx: @Vector(8, u32)) @Vector(8, u64) {
    var out: @Vector(8, u64) = undefined;
    var clobber_k1: u16 = undefined;
    asm (
        \\kxnorw %%k1, %%k1, %%k1
        \\vpxorq %[out], %[out], %[out]
        \\vpgatherdq (%[base],%[idx],1), %[out] {%%k1}
        : [out] "=&v" (out),
          [clobber_k1] "=&{k1}" (clobber_k1),
        : [base] "r" (base),
          [idx] "v" (idx),
          [mem] "*m" (base),
    );
    return out;
}

/// Reorders the eight 32-bit lanes of `values`: lane `i` of the result is
/// lane `idx[i]` of `values`. Only the low three bits of an index count.
pub inline fn permute32x8(values: @Vector(8, u32), idx: @Vector(8, u32)) @Vector(8, u32) {
    var out: @Vector(8, u32) = undefined;
    asm ("vpermd %[values], %[idx], %[out]"
        : [out] "=x" (out),
        : [values] "x" (values),
          [idx] "x" (idx),
    );
    return out;
}

/// Byte `i` of the result is byte `idx[i]` of `table`, or zero when bit 7 of
/// `idx[i]` is set.
pub inline fn shuffleBytes16(table: @Vector(16, u8), idx: @Vector(16, u8)) @Vector(16, u8) {
    return asm ("vpshufb %[idx], %[table], %[out]"
        : [out] "=x" (-> @Vector(16, u8)),
        : [table] "x" (table),
          [idx] "x" (idx),
    );
}

/// Compresses active 32-bit lanes of `vec` into the low lanes of the returned vector.
pub inline fn compress32x16(mask: u16, vec: @Vector(16, u32)) @Vector(16, u32) {
    var out: @Vector(16, u32) = @splat(0);
    var clobber_k1: u16 = undefined;
    asm (
        \\kmovw %[mask], %%k1
        \\vpcompressd %[vec], %[out] {%%k1}{z}
        : [out] "=&v" (out),
          [clobber_k1] "=&{k1}" (clobber_k1),
        : [mask] "r" (@as(u32, mask)),
          [vec] "v" (vec),
    );
    return out;
}

/// Compresses active 64-bit lanes of `vec` into the low lanes of the returned vector.
pub inline fn compress64x8(mask: u8, vec: @Vector(8, u64)) @Vector(8, u64) {
    var out: @Vector(8, u64) = @splat(0);
    var clobber_k1: u16 = undefined;
    asm (
        \\kmovw %[mask], %%k1
        \\vpcompressq %[vec], %[out] {%%k1}{z}
        : [out] "=&v" (out),
          [clobber_k1] "=&{k1}" (clobber_k1),
        : [mask] "r" (@as(u32, mask)),
          [vec] "v" (vec),
    );
    return out;
}

/// Stores the active 32-bit lanes of `vec` at `dst` (masked 1-uop `vmovdqu32`).
pub inline fn maskedStore32x16(dst: [*]u32, mask: u16, vec: @Vector(16, u32)) void {
    var clobber_k1: u16 = undefined;
    asm volatile (
        \\kmovw %[mask], %%k1
        \\vmovdqu32 %[vec], (%[dst]) {%%k1}
        : [clobber_k1] "=&{k1}" (clobber_k1),
        : [dst] "r" (dst),
          [mask] "r" (@as(u32, mask)),
          [vec] "v" (vec),
        : .{ .memory = true });
}

/// Stores the active 64-bit lanes of `vec` at `dst` (masked 1-uop `vmovdqu64`).
pub inline fn maskedStore64x8(dst: [*]u64, mask: u8, vec: @Vector(8, u64)) void {
    var clobber_k1: u16 = undefined;
    asm volatile (
        \\kmovw %[mask], %%k1
        \\vmovdqu64 %[vec], (%[dst]) {%%k1}
        : [clobber_k1] "=&{k1}" (clobber_k1),
        : [dst] "r" (dst),
          [mask] "r" (@as(u32, mask)),
          [vec] "v" (vec),
        : .{ .memory = true });
}

/// `if (a > b) if_above else otherwise` as a branchless `cmp` + `cmova` pair.
/// Prevents LLVM's `X86CmovConverter` from turning unpredictable binary-search
/// comparisons into mispredicted branches.
pub inline fn selectIfAbove(comptime L: type, a: L, b: L, if_above: u32, otherwise: u32) u32 {
    var out = otherwise;
    switch (L) {
        u64 => asm (
            \\cmpq %[b], %[a]
            \\cmoval %[if_above], %[out]
            : [out] "+r" (out),
            : [a] "r" (a),
              [b] "rm" (b),
              [if_above] "r" (if_above),
            : .{ .cc = true }),
        u32 => asm (
            \\cmpl %[b], %[a]
            \\cmoval %[if_above], %[out]
            : [out] "+r" (out),
            : [a] "r" (a),
              [b] "rm" (b),
              [if_above] "r" (if_above),
            : .{ .cc = true }),
        u16 => asm (
            \\cmpw %[b], %[a]
            \\cmoval %[if_above], %[out]
            : [out] "+r" (out),
            : [a] "r" (a),
              [b] "rm" (b),
              [if_above] "r" (if_above),
            : .{ .cc = true }),
        else => @compileError("unsupported latent type"),
    }
    return out;
}

/// `if (condition) a else b` as a conditional move. For a choice that
/// depends on unpredictable data in a hot loop: there the compiler may turn
/// an ordinary `if` into a branch, and every other guess would be wrong.
pub inline fn select(condition: bool, a: usize, b: usize) usize {
    var out = b;
    asm (
        \\testq %[condition], %[condition]
        \\cmovneq %[a], %[out]
        : [out] "+r" (out),
        : [condition] "r" (@as(usize, @intFromBool(condition))),
          [a] "r" (a),
        : .{ .cc = true });
    return out;
}

/// Decodes `batch_n` (`256`, 64 groups of 4) interleaved tANS symbols in registers
/// with zero stack spills (BMI2 `shrx`/`bzhi`). Caller guarantees `batch_n == 256`
/// and sufficient `overshoot_padding` in `src`.
pub fn decodeAnsFullAsm(
    comptime L: type,
    comptime track_offsets: bool,
    src: [*]const u8,
    nodes: anytype,
    scratch: [*]u8,
    state_idxs: *[4]u32,
    bit_idx_in: usize,
    comptime off_csum: comptime_int,
    comptime off_obits: comptime_int,
    comptime off_latents: comptime_int,
) usize {
    const Node = @typeInfo(@TypeOf(nodes)).pointer.child;
    comptime {
        std.debug.assert(@offsetOf(Node, "next_state_idx_base") == 0);
        std.debug.assert(@offsetOf(Node, "offset_bits") == 2);
        std.debug.assert(@offsetOf(Node, "bits_to_read") == 3);
        if (L == u64) {
            std.debug.assert(@sizeOf(Node) == 16 and @offsetOf(Node, "lower") == 8);
        } else {
            std.debug.assert(@sizeOf(Node) == 8 and @offsetOf(Node, "lower") == 4);
        }
    }
    var bit_idx: u64 = @intCast(bit_idx_in);
    var s0: u64 = state_idxs[0];
    var s1: u64 = state_idxs[1];
    var s2: u64 = state_idxs[2];
    var s3: u64 = state_idxs[3];
    var idx: u64 = 0;
    var obit: u64 = 0;
    var word: u64 = undefined;
    var t0: u64 = undefined;
    var t1: u64 = undefined;

    comptime var body: []const u8 =
        \\1:
        \\movq %[bit_idx], %[t0]
        \\shrq $3, %[t0]
        \\movq (%[src], %[t0]), %[word]
        \\movl %[bit_idx:k], %[t0:k]
        \\andl $7, %[t0:k]
        \\shrxq %[t0], %[word], %[word]
        \\
    ;
    inline for (.{ "s0", "s1", "s2", "s3" }, 0..) |s_name, j| {
        const sc = std.fmt.comptimePrint("{d}", .{@sizeOf(L)});
        const csum_disp = std.fmt.comptimePrint("{d}", .{off_csum + j * 2});
        const ob_disp = std.fmt.comptimePrint("{d}", .{off_obits + j});
        const lat_disp = std.fmt.comptimePrint("{d}", .{off_latents + j * @sizeOf(L)});
        const st_insn = switch (L) {
            u8 => "movb %[t0:b], " ++ lat_disp ++ "(%[scratch], %[idx], " ++ sc ++ ")\n",
            u16 => "movw %[t0:w], " ++ lat_disp ++ "(%[scratch], %[idx], " ++ sc ++ ")\n",
            u32 => "movl %[t0:k], " ++ lat_disp ++ "(%[scratch], %[idx], " ++ sc ++ ")\n",
            u64 => "movq %[t0], " ++ lat_disp ++ "(%[scratch], %[idx], " ++ sc ++ ")\n",
            else => @compileError("unsupported latent type"),
        };
        if (L == u64) {
            body = body ++
                "shlq $4, %[" ++ s_name ++ "]\n" ++
                "movq 8(%[nodes], %[" ++ s_name ++ "], 1), %[t0]\n" ++
                st_insn ++
                "movl (%[nodes], %[" ++ s_name ++ "], 1), %[t0:k]\n" ++
                "movl %[t0:k], %[t1:k]\n" ++
                "shrl $24, %[t1:k]\n" ++
                "addq %[t1], %[bit_idx]\n" ++
                "bzhil %[t1:k], %[word:k], %[" ++ s_name ++ ":k]\n" ++
                (if (j < 3) "shrxq %[t1], %[word], %[word]\n" else "") ++
                "movzwl %[t0:w], %[t1:k]\n" ++
                "addl %[t1:k], %[" ++ s_name ++ ":k]\n";
            if (track_offsets) {
                body = body ++
                    "shrl $16, %[t0:k]\n" ++
                    "movzbl %[t0:b], %[t0:k]\n" ++
                    "movw %[obit:w], " ++ csum_disp ++ "(%[scratch], %[idx], 2)\n" ++
                    "movb %[t0:b], " ++ ob_disp ++ "(%[scratch], %[idx], 1)\n" ++
                    "addl %[t0:k], %[obit:k]\n";
            }
        } else {
            body = body ++
                "movq (%[nodes], %[" ++ s_name ++ "], 8), %[t0]\n" ++
                "movl %[t0:k], %[t1:k]\n" ++
                "shrl $24, %[t1:k]\n" ++
                "addq %[t1], %[bit_idx]\n" ++
                "bzhil %[t1:k], %[word:k], %[" ++ s_name ++ ":k]\n" ++
                (if (j < 3) "shrxq %[t1], %[word], %[word]\n" else "") ++
                "movzwl %[t0:w], %[t1:k]\n" ++
                "addl %[t1:k], %[" ++ s_name ++ ":k]\n";
            if (track_offsets) {
                body = body ++
                    "movl %[t0:k], %[t1:k]\n" ++
                    "shrl $16, %[t1:k]\n" ++
                    "movzbl %[t1:b], %[t1:k]\n" ++
                    "movw %[obit:w], " ++ csum_disp ++ "(%[scratch], %[idx], 2)\n" ++
                    "movb %[t1:b], " ++ ob_disp ++ "(%[scratch], %[idx], 1)\n" ++
                    "addl %[t1:k], %[obit:k]\n";
            }
            body = body ++
                "shrq $32, %[t0]\n" ++
                st_insn;
        }
    }
    body = body ++
        \\addq $4, %[idx]
        \\cmpq $256, %[idx]
        \\jb 1b
        \\
    ;

    if (track_offsets) {
        asm volatile (body
            : [bit_idx] "+r" (bit_idx),
              [s0] "+r" (s0),
              [s1] "+r" (s1),
              [s2] "+r" (s2),
              [s3] "+r" (s3),
              [idx] "+r" (idx),
              [obit] "+r" (obit),
              [word] "=&r" (word),
              [t0] "=&r" (t0),
              [t1] "=&r" (t1),
            : [src] "r" (src),
              [nodes] "r" (@as([*]const u8, @ptrCast(nodes))),
              [scratch] "r" (scratch),
            : .{ .cc = true, .memory = true });
    } else {
        asm volatile (body
            : [bit_idx] "+r" (bit_idx),
              [s0] "+r" (s0),
              [s1] "+r" (s1),
              [s2] "+r" (s2),
              [s3] "+r" (s3),
              [idx] "+r" (idx),
              [word] "=&r" (word),
              [t0] "=&r" (t0),
              [t1] "=&r" (t1),
            : [src] "r" (src),
              [nodes] "r" (@as([*]const u8, @ptrCast(nodes))),
              [scratch] "r" (scratch),
            : .{ .cc = true, .memory = true });
    }

    state_idxs[0] = @intCast(s0);
    state_idxs[1] = @intCast(s1);
    state_idxs[2] = @intCast(s2);
    state_idxs[3] = @intCast(s3);
    return @intCast(bit_idx);
}

/// 4-way unrolled BMI2 (`shrxq` + `bzhiq`) offset reader for wide `.bits57` and
/// `.bits64` batches (`start..end` in multiples of 4). Eliminates `%cl` shifts,
/// branchy `width == 64` masks, and stack spills. Returns the new `start`.
pub fn readOffsetsWide4Asm(
    comptime L: type,
    comptime is_bits64: bool,
    src: [*]const u8,
    scratch: [*]u8,
    base_bit_idx: u32,
    start: usize,
    end: usize,
    comptime off_csum: comptime_int,
    comptime off_obits: comptime_int,
    comptime off_latents: comptime_int,
) usize {
    comptime std.debug.assert(L == u64 or (L == u32 and !is_bits64));
    var idx: u64 = @intCast(start);
    const limit: u64 = @intCast(end);
    if (idx + 4 > limit) return start;
    const base: u64 = base_bit_idx;
    const c_limit: u64 = limit - 3;

    var t0: u64 = undefined;
    var t1: u64 = undefined;
    var t2: u64 = undefined;
    var t3: u64 = undefined;
    var t4: u64 = undefined;

    comptime var body: []const u8 = "1:\n";
    inline for (0..4) |j| {
        const sc = std.fmt.comptimePrint("{d}", .{@sizeOf(L)});
        const csum_disp = std.fmt.comptimePrint("{d}", .{off_csum + j * 2});
        const ob_disp = std.fmt.comptimePrint("{d}", .{off_obits + j});
        const lat_disp = std.fmt.comptimePrint("{d}", .{off_latents + j * @sizeOf(L)});
        body = body ++
            "movzwl " ++ csum_disp ++ "(%[scratch], %[idx], 2), %[t0:k]\n" ++
            "addq %[base], %[t0]\n" ++
            "movq %[t0], %[t1]\n" ++
            "shrq $3, %[t1]\n" ++
            "andl $7, %[t0:k]\n" ++
            "movq (%[src], %[t1]), %[t2]\n" ++
            "shrxq %[t0], %[t2], %[t2]\n";
        if (is_bits64) {
            body = body ++
                "movq 7(%[src], %[t1]), %[t3]\n" ++
                "movl $56, %[t4:k]\n" ++
                "subl %[t0:k], %[t4:k]\n" ++
                "shlxq %[t4], %[t3], %[t3]\n" ++
                "orq %[t3], %[t2]\n";
        }
        body = body ++
            "movzbl " ++ ob_disp ++ "(%[scratch], %[idx], 1), %[t0:k]\n" ++
            "bzhiq %[t0], %[t2], %[t2]\n" ++
            (if (L == u64)
                "addq %[t2], " ++ lat_disp ++ "(%[scratch], %[idx], " ++ sc ++ ")\n"
            else
                "addl %[t2:k], " ++ lat_disp ++ "(%[scratch], %[idx], " ++ sc ++ ")\n");
    }
    body = body ++
        \\addq $4, %[idx]
        \\cmpq %[limit], %[idx]
        \\jb 1b
        \\
    ;

    if (is_bits64) {
        asm volatile (body
            : [idx] "+r" (idx),
              [t0] "=&r" (t0),
              [t1] "=&r" (t1),
              [t2] "=&r" (t2),
              [t3] "=&r" (t3),
              [t4] "=&r" (t4),
            : [src] "r" (src),
              [scratch] "r" (scratch),
              [base] "r" (base),
              [limit] "r" (c_limit),
            : .{ .cc = true, .memory = true });
    } else {
        asm volatile (body
            : [idx] "+r" (idx),
              [t0] "=&r" (t0),
              [t1] "=&r" (t1),
              [t2] "=&r" (t2),
            : [src] "r" (src),
              [scratch] "r" (scratch),
              [base] "r" (base),
              [limit] "r" (c_limit),
            : .{ .cc = true, .memory = true });
    }
    return @intCast(idx);
}

/// 4-way unrolled 32-bit GPR kernel for order-2 consecutive deltas (`u32`).
/// Beats 128-bit XMM shift-add chains on both P- and E-cores cleanly.
pub fn decodeOrder2ConsecutiveAsm(
    comptime L: type,
    moments: *[2]L,
    ptr: [*]L,
    n: usize,
) usize {
    comptime std.debug.assert(L == u32);
    const groups = n >> 2;
    if (groups == 0) return 0;

    var p = ptr;
    var cnt: u64 = groups;
    var m0: u32 = moments[0];
    var m1: u32 = moments[1];
    const mid: u32 = 0x80000000;
    var d0: u32 = undefined;
    var d1: u32 = undefined;

    const body =
        \\1:
        \\movl (%[p]), %[d0]
        \\movl 4(%[p]), %[d1]
        \\xorl %[mid], %[d0]
        \\movl %[m0], (%[p])
        \\addl %[m1], %[m0]
        \\addl %[d0], %[m1]
        \\movl 8(%[p]), %[d0]
        \\xorl %[mid], %[d1]
        \\movl %[m0], 4(%[p])
        \\addl %[m1], %[m0]
        \\addl %[d1], %[m1]
        \\movl 12(%[p]), %[d1]
        \\xorl %[mid], %[d0]
        \\movl %[m0], 8(%[p])
        \\addl %[m1], %[m0]
        \\addl %[d0], %[m1]
        \\xorl %[mid], %[d1]
        \\movl %[m0], 12(%[p])
        \\addl %[m1], %[m0]
        \\addl %[d1], %[m1]
        \\addq $16, %[p]
        \\decq %[cnt]
        \\jne 1b
        \\
    ;

    asm volatile (body
        : [p] "+r" (p),
          [cnt] "+r" (cnt),
          [m0] "+r" (m0),
          [m1] "+r" (m1),
          [d0] "=&r" (d0),
          [d1] "=&r" (d1),
        : [mid] "r" (mid),
        : .{ .cc = true, .memory = true });

    moments[0] = m0;
    moments[1] = m1;
    return groups << 2;
}

/// 4-way unrolled 32-bit GPR kernel for order-3 consecutive deltas (`u32`).
/// Matches `u64` scalar recurrence speed (~1 cy/elem) on both P- and E-cores,
/// eliminating the 27-insn XMM prefix cascade.
pub fn decodeOrder3ConsecutiveAsm(
    comptime L: type,
    moments: *[3]L,
    ptr: [*]L,
    n: usize,
) usize {
    comptime std.debug.assert(L == u32);
    const groups = n >> 2;
    if (groups == 0) return 0;

    var p = ptr;
    var cnt: u64 = groups;
    var m0: u32 = moments[0];
    var m1: u32 = moments[1];
    var m2: u32 = moments[2];
    const mid: u32 = 0x80000000;
    var d0: u32 = undefined;
    var d1: u32 = undefined;

    const body =
        \\1:
        \\movl (%[p]), %[d0]
        \\movl 4(%[p]), %[d1]
        \\xorl %[mid], %[d0]
        \\movl %[m0], (%[p])
        \\addl %[m1], %[m0]
        \\addl %[m2], %[m1]
        \\addl %[d0], %[m2]
        \\movl 8(%[p]), %[d0]
        \\xorl %[mid], %[d1]
        \\movl %[m0], 4(%[p])
        \\addl %[m1], %[m0]
        \\addl %[m2], %[m1]
        \\addl %[d1], %[m2]
        \\movl 12(%[p]), %[d1]
        \\xorl %[mid], %[d0]
        \\movl %[m0], 8(%[p])
        \\addl %[m1], %[m0]
        \\addl %[m2], %[m1]
        \\addl %[d0], %[m2]
        \\xorl %[mid], %[d1]
        \\movl %[m0], 12(%[p])
        \\addl %[m1], %[m0]
        \\addl %[m2], %[m1]
        \\addl %[d1], %[m2]
        \\addq $16, %[p]
        \\decq %[cnt]
        \\jne 1b
        \\
    ;

    asm volatile (body
        : [p] "+r" (p),
          [cnt] "+r" (cnt),
          [m0] "+r" (m0),
          [m1] "+r" (m1),
          [m2] "+r" (m2),
          [d0] "=&r" (d0),
          [d1] "=&r" (d1),
        : [mid] "r" (mid),
        : .{ .cc = true, .memory = true });

    moments[0] = m0;
    moments[1] = m1;
    moments[2] = m2;
    return groups << 2;
}

/// 4-way concurrent binary-search kernel (`u16`/`u32`/`u64`): direct memory `cmp`
/// against `uppers[probe]` eliminates LLVM's `-0x50(%rbp)` probe stack spills,
/// holding all 4 search values and 4 indices in 12 GPRs across the inner loop.
pub fn tableBinarySearchU16Asm(
    comptime L: type,
    uppers: [*]const L,
    latents_ptr: [*]const L,
    dst_ptr: [*]u16,
    top_step: u32,
    n: usize,
) usize {
    comptime std.debug.assert(L == u16 or L == u32 or L == u64);
    const groups = n >> 2;
    if (groups == 0) return 0;

    const State = extern struct {
        lat: [*]const L,
        dst: [*]u16,
        groups: u64,
        top_step: u64,
    };
    var st: State = .{
        .lat = latents_ptr,
        .dst = dst_ptr,
        .groups = groups,
        .top_step = top_step,
    };

    const sz = @sizeOf(L);
    const sc = switch (L) {
        u16 => "2",
        u32 => "4",
        u64 => "8",
        else => unreachable,
    };
    const cmp_op = switch (L) {
        u16 => "cmpw",
        u32 => "cmpl",
        u64 => "cmpq",
        else => unreachable,
    };
    const load_op = switch (L) {
        u16 => "movzwl",
        u32 => "movl",
        u64 => "movq",
        else => unreachable,
    };
    const vmod = switch (L) {
        u16 => ":w",
        u32 => ":k",
        u64 => "",
        else => unreachable,
    };
    const lvmod = switch (L) {
        u16 => ":k",
        u32 => ":k",
        u64 => "",
        else => unreachable,
    };

    var step: u64 = undefined;
    var pr: u64 = undefined;
    var v0: u64 = undefined;
    var v1: u64 = undefined;
    var v2: u64 = undefined;
    var v3: u64 = undefined;
    var idx0: u64 = undefined;
    var idx1: u64 = undefined;
    var idx2: u64 = undefined;
    var idx3: u64 = undefined;

    comptime var body: []const u8 =
        "1:\n" ++
        "movq (%[st]), %[pr]\n" ++
        load_op ++ " (%[pr]), %[v0" ++ lvmod ++ "]\n" ++
        load_op ++ " " ++ std.fmt.comptimePrint("{d}", .{1 * sz}) ++ "(%[pr]), %[v1" ++ lvmod ++ "]\n" ++
        load_op ++ " " ++ std.fmt.comptimePrint("{d}", .{2 * sz}) ++ "(%[pr]), %[v2" ++ lvmod ++ "]\n" ++
        load_op ++ " " ++ std.fmt.comptimePrint("{d}", .{3 * sz}) ++ "(%[pr]), %[v3" ++ lvmod ++ "]\n" ++
        "addq $" ++ std.fmt.comptimePrint("{d}", .{4 * sz}) ++ ", %[pr]\n" ++
        "movq %[pr], (%[st])\n" ++
        "xorl %[idx0:k], %[idx0:k]\n" ++
        "xorl %[idx1:k], %[idx1:k]\n" ++
        "xorl %[idx2:k], %[idx2:k]\n" ++
        "xorl %[idx3:k], %[idx3:k]\n" ++
        "movl 24(%[st]), %[step:k]\n" ++
        "2:\n";
    inline for (.{ "0", "1", "2", "3" }) |k| {
        const ik = "%[idx" ++ k ++ ":k]";
        const iq = "%[idx" ++ k ++ "]";
        const vk = "%[v" ++ k ++ vmod ++ "]";
        body = body ++
            "leal (%[step], " ++ iq ++ ", 1), %[pr:k]\n" ++
            cmp_op ++ " (%[up], %[pr], " ++ sc ++ "), " ++ vk ++ "\n" ++
            "cmoval %[pr:k], " ++ ik ++ "\n";
    }
    body = body ++
        \\shrl $1, %[step:k]
        \\jne 2b
        \\movq 8(%[st]), %[pr]
        \\movw %[idx0:w], (%[pr])
        \\movw %[idx1:w], 2(%[pr])
        \\movw %[idx2:w], 4(%[pr])
        \\movw %[idx3:w], 6(%[pr])
        \\addq $8, %[pr]
        \\movq %[pr], 8(%[st])
        \\decq 16(%[st])
        \\jne 1b
        \\
    ;

    asm volatile (body
        : [step] "=&r" (step),
          [pr] "=&r" (pr),
          [v0] "=&r" (v0),
          [v1] "=&r" (v1),
          [v2] "=&r" (v2),
          [v3] "=&r" (v3),
          [idx0] "=&r" (idx0),
          [idx1] "=&r" (idx1),
          [idx2] "=&r" (idx2),
          [idx3] "=&r" (idx3),
        : [up] "r" (uppers),
          [st] "r" (&st),
        : .{ .cc = true, .memory = true });
    return groups << 2;
}

/// Computes CRC-32C using 4x256-bit AVX2 `vpclmulqdq` folding (`128` B/iter),
/// `16` B `vpclmulqdq` tail folding, and direct-memory `crc32q/l/w/b` reduction.
/// `k_table` entries: `[0] = k128`, `[1] = k64`, `[2] = k32`, `[3] = k16`.
pub fn crc32cVpclmulAsm(
    initial: u32,
    bytes_ptr: [*]const u8,
    len: usize,
    k_table: *const [4][4]u64,
) u32 {
    var crc: u64 = initial;
    var p = bytes_ptr;
    var n = len;
    var t0: u64 = undefined;
    var t1: u64 = undefined;
    asm volatile (
        \\cmpq $128, %[n]
        \\jb 5f
        \\vmovdqu (%[p]), %%ymm0
        \\vmovdqu 32(%[p]), %%ymm1
        \\vmovdqu 64(%[p]), %%ymm2
        \\vmovdqu 96(%[p]), %%ymm3
        \\vmovd %[crc:k], %%xmm4
        \\vpxor %%ymm4, %%ymm0, %%ymm0
        \\addq $128, %[p]
        \\subq $128, %[n]
        \\cmpq $128, %[n]
        \\jb 2f
        \\vmovdqu (%[kt]), %%ymm8
        \\1:
        \\vpclmulqdq $0x00, %%ymm8, %%ymm0, %%ymm4
        \\vpclmulqdq $0x11, %%ymm8, %%ymm0, %%ymm0
        \\vpclmulqdq $0x00, %%ymm8, %%ymm1, %%ymm5
        \\vpclmulqdq $0x11, %%ymm8, %%ymm1, %%ymm1
        \\vpclmulqdq $0x00, %%ymm8, %%ymm2, %%ymm6
        \\vpclmulqdq $0x11, %%ymm8, %%ymm2, %%ymm2
        \\vpclmulqdq $0x00, %%ymm8, %%ymm3, %%ymm7
        \\vpclmulqdq $0x11, %%ymm8, %%ymm3, %%ymm3
        \\vpxor (%[p]), %%ymm4, %%ymm4
        \\vpxor 32(%[p]), %%ymm5, %%ymm5
        \\vpxor 64(%[p]), %%ymm6, %%ymm6
        \\vpxor 96(%[p]), %%ymm7, %%ymm7
        \\vpxor %%ymm4, %%ymm0, %%ymm0
        \\vpxor %%ymm5, %%ymm1, %%ymm1
        \\vpxor %%ymm6, %%ymm2, %%ymm2
        \\vpxor %%ymm7, %%ymm3, %%ymm3
        \\addq $128, %[p]
        \\subq $128, %[n]
        \\cmpq $128, %[n]
        \\jae 1b
        \\2:
        \\vmovdqu 32(%[kt]), %%ymm8
        \\vpclmulqdq $0x00, %%ymm8, %%ymm0, %%ymm4
        \\vpclmulqdq $0x11, %%ymm8, %%ymm0, %%ymm0
        \\vpclmulqdq $0x00, %%ymm8, %%ymm1, %%ymm5
        \\vpclmulqdq $0x11, %%ymm8, %%ymm1, %%ymm1
        \\vpxor %%ymm4, %%ymm2, %%ymm2
        \\vpxor %%ymm0, %%ymm2, %%ymm2
        \\vpxor %%ymm5, %%ymm3, %%ymm3
        \\vpxor %%ymm1, %%ymm3, %%ymm3
        \\vmovdqu 64(%[kt]), %%ymm8
        \\vpclmulqdq $0x00, %%ymm8, %%ymm2, %%ymm4
        \\vpclmulqdq $0x11, %%ymm8, %%ymm2, %%ymm2
        \\vpxor %%ymm4, %%ymm3, %%ymm3
        \\vpxor %%ymm2, %%ymm3, %%ymm3
        \\vextracti128 $1, %%ymm3, %%xmm0
        \\vmovdqu 96(%[kt]), %%xmm8
        \\vpclmulqdq $0x00, %%xmm8, %%xmm3, %%xmm4
        \\vpclmulqdq $0x11, %%xmm8, %%xmm3, %%xmm3
        \\vpxor %%xmm4, %%xmm0, %%xmm0
        \\vpxor %%xmm3, %%xmm0, %%xmm0
        \\cmpq $16, %[n]
        \\jb 4f
        \\3:
        \\vpclmulqdq $0x00, %%xmm8, %%xmm0, %%xmm4
        \\vpclmulqdq $0x11, %%xmm8, %%xmm0, %%xmm0
        \\vpxor (%[p]), %%xmm4, %%xmm4
        \\vpxor %%xmm4, %%xmm0, %%xmm0
        \\addq $16, %[p]
        \\subq $16, %[n]
        \\cmpq $16, %[n]
        \\jae 3b
        \\4:
        \\vmovq %%xmm0, %[t0]
        \\vpextrq $1, %%xmm0, %[t1]
        \\xorl %[crc:k], %[crc:k]
        \\crc32q %[t0], %[crc]
        \\crc32q %[t1], %[crc]
        \\5:
        \\cmpq $8, %[n]
        \\jb 6f
        \\51:
        \\crc32q (%[p]), %[crc]
        \\addq $8, %[p]
        \\subq $8, %[n]
        \\cmpq $8, %[n]
        \\jae 51b
        \\6:
        \\testl $4, %[n:k]
        \\jz 7f
        \\crc32l (%[p]), %[crc:k]
        \\addq $4, %[p]
        \\7:
        \\testl $2, %[n:k]
        \\jz 8f
        \\crc32w (%[p]), %[crc:k]
        \\addq $2, %[p]
        \\8:
        \\testl $1, %[n:k]
        \\jz 9f
        \\crc32b (%[p]), %[crc:k]
        \\9:
        : [crc] "+r" (crc),
          [p] "+r" (p),
          [n] "+r" (n),
          [t0] "=&r" (t0),
          [t1] "=&r" (t1),
        : [kt] "r" (k_table),
        : .{ .ymm0 = true, .ymm1 = true, .ymm2 = true, .ymm3 = true, .ymm4 = true, .ymm5 = true, .ymm6 = true, .ymm7 = true, .ymm8 = true, .cc = true, .memory = true });
    return @truncate(crc);
}

/// Computes CRC-32C using 3-way direct-memory `crc32q` stripes and AVX `vpclmulqdq`
/// stream combination (eliminates stack spills and 4 KiB LUT loads).
/// `comb_consts`: `[k2048, k1024, k256, k128, k64]`.
pub fn crc32cSse42PclmulAsm(
    initial: u32,
    bytes_ptr: [*]const u8,
    len: usize,
    comb_consts: *const [5]u64,
) u32 {
    var crc: u64 = initial;
    var p = bytes_ptr;
    var n = len;
    var c1: u64 = undefined;
    var c2: u64 = undefined;
    var idx: u64 = undefined;
    asm volatile (
        \\cmpq $3072, %[n]
        \\jb 3f
        \\1:
        \\xorl %[c1:k], %[c1:k]
        \\xorl %[c2:k], %[c2:k]
        \\xorl %[idx:k], %[idx:k]
        \\2:
        \\crc32q (%[p], %[idx]), %[crc]
        \\crc32q 1024(%[p], %[idx]), %[c1]
        \\crc32q 2048(%[p], %[idx]), %[c2]
        \\crc32q 8(%[p], %[idx]), %[crc]
        \\crc32q 1032(%[p], %[idx]), %[c1]
        \\crc32q 2056(%[p], %[idx]), %[c2]
        \\addq $16, %[idx]
        \\cmpq $1024, %[idx]
        \\jb 2b
        \\vmovq %[crc], %%xmm0
        \\vmovq (%[kc]), %%xmm1
        \\vmovq %[c1], %%xmm2
        \\vmovq 8(%[kc]), %%xmm3
        \\vpclmulqdq $0x00, %%xmm1, %%xmm0, %%xmm0
        \\vpclmulqdq $0x00, %%xmm3, %%xmm2, %%xmm2
        \\vpxor %%xmm2, %%xmm0, %%xmm0
        \\vmovq %%xmm0, %[crc]
        \\xorl %[idx:k], %[idx:k]
        \\crc32q %[crc], %[idx]
        \\xorq %[idx], %[c2]
        \\movl %[c2:k], %[crc:k]
        \\addq $3072, %[p]
        \\subq $3072, %[n]
        \\cmpq $3072, %[n]
        \\jae 1b
        \\3:
        \\cmpq $384, %[n]
        \\jb 5f
        \\4:
        \\xorl %[c1:k], %[c1:k]
        \\xorl %[c2:k], %[c2:k]
        \\xorl %[idx:k], %[idx:k]
        \\41:
        \\crc32q (%[p], %[idx]), %[crc]
        \\crc32q 128(%[p], %[idx]), %[c1]
        \\crc32q 256(%[p], %[idx]), %[c2]
        \\crc32q 8(%[p], %[idx]), %[crc]
        \\crc32q 136(%[p], %[idx]), %[c1]
        \\crc32q 264(%[p], %[idx]), %[c2]
        \\addq $16, %[idx]
        \\cmpq $128, %[idx]
        \\jb 41b
        \\vmovq %[crc], %%xmm0
        \\vmovq 16(%[kc]), %%xmm1
        \\vmovq %[c1], %%xmm2
        \\vmovq 24(%[kc]), %%xmm3
        \\vpclmulqdq $0x00, %%xmm1, %%xmm0, %%xmm0
        \\vpclmulqdq $0x00, %%xmm3, %%xmm2, %%xmm2
        \\vpxor %%xmm2, %%xmm0, %%xmm0
        \\vmovq %%xmm0, %[crc]
        \\xorl %[idx:k], %[idx:k]
        \\crc32q %[crc], %[idx]
        \\xorq %[idx], %[c2]
        \\movl %[c2:k], %[crc:k]
        \\addq $384, %[p]
        \\subq $384, %[n]
        \\cmpq $384, %[n]
        \\jae 4b
        \\5:
        \\cmpq $192, %[n]
        \\jb 6f
        \\xorl %[c1:k], %[c1:k]
        \\xorl %[c2:k], %[c2:k]
        \\xorl %[idx:k], %[idx:k]
        \\51:
        \\crc32q (%[p], %[idx]), %[crc]
        \\crc32q 64(%[p], %[idx]), %[c1]
        \\crc32q 128(%[p], %[idx]), %[c2]
        \\crc32q 8(%[p], %[idx]), %[crc]
        \\crc32q 72(%[p], %[idx]), %[c1]
        \\crc32q 136(%[p], %[idx]), %[c2]
        \\addq $16, %[idx]
        \\cmpq $64, %[idx]
        \\jb 51b
        \\vmovq %[crc], %%xmm0
        \\vmovq 24(%[kc]), %%xmm1
        \\vmovq %[c1], %%xmm2
        \\vmovq 32(%[kc]), %%xmm3
        \\vpclmulqdq $0x00, %%xmm1, %%xmm0, %%xmm0
        \\vpclmulqdq $0x00, %%xmm3, %%xmm2, %%xmm2
        \\vpxor %%xmm2, %%xmm0, %%xmm0
        \\vmovq %%xmm0, %[crc]
        \\xorl %[idx:k], %[idx:k]
        \\crc32q %[crc], %[idx]
        \\xorq %[idx], %[c2]
        \\movl %[c2:k], %[crc:k]
        \\addq $192, %[p]
        \\subq $192, %[n]
        \\6:
        \\cmpq $8, %[n]
        \\jb 7f
        \\61:
        \\crc32q (%[p]), %[crc]
        \\addq $8, %[p]
        \\subq $8, %[n]
        \\cmpq $8, %[n]
        \\jae 61b
        \\7:
        \\testl $4, %[n:k]
        \\jz 8f
        \\crc32l (%[p]), %[crc:k]
        \\addq $4, %[p]
        \\8:
        \\testl $2, %[n:k]
        \\jz 9f
        \\crc32w (%[p]), %[crc:k]
        \\addq $2, %[p]
        \\9:
        \\testl $1, %[n:k]
        \\jz 0f
        \\crc32b (%[p]), %[crc:k]
        \\0:
        : [crc] "+r" (crc),
          [p] "+r" (p),
          [n] "+r" (n),
          [c1] "=&r" (c1),
          [c2] "=&r" (c2),
          [idx] "=&r" (idx),
        : [kc] "r" (comb_consts),
        : .{ .xmm0 = true, .xmm1 = true, .xmm2 = true, .xmm3 = true, .cc = true, .memory = true });
    return @truncate(crc);
}
