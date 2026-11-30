//! AArch64 instructions that Zig cannot express: the table lookup by
//! run-time indices and the CRC-32C steps.
//!
//! The portable code calls these only when `has_neon` or `has_crc` is true,
//! which is known at compile time.
//!
//! NEON has no compress and no permutation by run-time indices as such, but
//! one `tbl` moves any sixteen bytes of a vector anywhere. That packs the
//! lanes of a partitioning step (`compress/sort_utils.zig`).
//!
//! Little else on this target is assembly, and not for want of trying. The
//! cores this was tuned on (Neoverse V3AE, see `docs/benchmarks.md`) run six
//! scalar operations per cycle but two vector ones, and move a value between
//! the two kinds of registers about twice per cycle. What wins there is
//! scalar code with few instructions and short chains, which the compiler
//! writes well once the source is arranged for it.

const std = @import("std");
const builtin = @import("builtin");
const cpu = @import("../cpu.zig");
const number = @import("../number.zig");

/// Whether the compiler backend assembles the instructions used here; only
/// the LLVM backend is relied on for that.
pub const assembles = builtin.zig_backend == .stage2_llvm;

/// Whether the NEON paths can be used: a little-endian AArch64 target with
/// NEON, and a backend that assembles it. The paths index the bytes of a
/// vector, so they are written for one byte order.
pub const has_neon = builtin.cpu.arch == .aarch64 and assembles and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .neon);

/// Whether the CRC-32C instructions can be used.
pub const has_crc = builtin.cpu.arch == .aarch64 and assembles and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .crc);

pub inline fn usePmull() bool {
    return builtin.cpu.arch == .aarch64 and assembles and cpu.hasArmPmull();
}

pub inline fn useSve2() bool {
    return builtin.cpu.arch == .aarch64 and assembles and cpu.hasArmSve2();
}

/// Byte `i` of the result is byte `idx[i]` of `table`, or zero when
/// `idx[i]` is 16 or more.
pub inline fn lookup16(table: @Vector(16, u8), idx: @Vector(16, u8)) @Vector(16, u8) {
    return asm ("tbl %[out].16b, {%[table].16b}, %[idx].16b"
        : [out] "=w" (-> @Vector(16, u8)),
        : [table] "w" (table),
          [idx] "w" (idx),
    );
}

/// One step of CRC-32C over the eight bytes of `word`, lowest first.
pub inline fn crc32c64(crc: u32, word: u64) u32 {
    return asm ("crc32cx %[out:w], %[crc:w], %[word]"
        : [out] "=r" (-> u32),
        : [crc] "r" (crc),
          [word] "r" (word),
    );
}

/// One step of CRC-32C over four bytes.
pub inline fn crc32c32(crc: u32, word: u32) u32 {
    return asm ("crc32cw %[out:w], %[crc:w], %[word:w]"
        : [out] "=r" (-> u32),
        : [crc] "r" (crc),
          [word] "r" (word),
    );
}

/// One step of CRC-32C over two bytes.
pub inline fn crc32c16(crc: u32, word: u16) u32 {
    return asm ("crc32ch %[out:w], %[crc:w], %[word:w]"
        : [out] "=r" (-> u32),
        : [crc] "r" (crc),
          [word] "r" (@as(u32, word)),
    );
}

/// One step of CRC-32C over one byte.
pub inline fn crc32c8(crc: u32, byte: u8) u32 {
    return asm ("crc32cb %[out:w], %[crc:w], %[byte:w]"
        : [out] "=r" (-> u32),
        : [crc] "r" (crc),
          [byte] "r" (@as(u32, byte)),
    );
}

/// Decodes 256 (64 groups of 4) interleaved tANS symbols in AArch64 GPRs:
/// loads one `ans.Node` per instruction (`ldr x` for `<=32`-bit or `ldp` for `u64`),
/// eliminates stack reloads, and coalesces `scratch` stores.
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
    const s_ptr: [*]u32 = state_idxs;
    const nodes_ptr: [*]const u8 = @ptrCast(nodes);
    const csum_disp = std.fmt.comptimePrint("{d}", .{off_csum});
    const obits_disp = std.fmt.comptimePrint("{d}", .{off_obits});
    const latents_disp = std.fmt.comptimePrint("{d}", .{off_latents});

    comptime var body: []const u8 =
        \\ldp w19, w20, [%[states]]
        \\ldp w21, w22, [%[states], #8]
        \\mov x24, #64
        \\mov x25, #1
        \\add x23, %[scratch], #
    ++ latents_disp ++ "\n";
    if (track_offsets) {
        body = body ++
            (if (off_csum == 0) "mov x26, %[scratch]\n" else "add x26, %[scratch], #" ++ csum_disp ++ "\n") ++
            "add x27, %[scratch], #" ++ obits_disp ++ "\n" ++
            "mov x17, #0\n";
    }
    body = body ++ "1:\n";
    if (L == u64) {
        body = body ++
            \\lsr x14, %[bit_idx], #3
            \\ldr x13, [%[src], x14]
            \\add x14, %[nodes], x19, lsl #4
            \\add x15, %[nodes], x20, lsl #4
            \\ldp x9, x14, [x14]
            \\add x16, %[nodes], x21, lsl #4
            \\ldp x10, x15, [x15]
            \\stp x14, x15, [x23]
            \\add x14, %[nodes], x22, lsl #4
            \\ldp x11, x16, [x16]
            \\ldp x12, x14, [x14]
            \\stp x16, x14, [x23, #16]
            \\add x23, x23, #32
            \\and x15, %[bit_idx], #7
            \\lsr x13, x13, x15
            \\
        ;
    } else {
        body = body ++
            \\ldr x9,  [%[nodes], x19, lsl #3]
            \\ldr x10, [%[nodes], x20, lsl #3]
            \\ldr x11, [%[nodes], x21, lsl #3]
            \\ldr x12, [%[nodes], x22, lsl #3]
            \\lsr x14, %[bit_idx], #3
            \\ldr x13, [%[src], x14]
            \\and x15, %[bit_idx], #7
            \\lsr x13, x13, x15
            \\
        ;
    }
    body = body ++
        // Lane 0 (x9 -> w19, x13 -> x16 next window)
        \\ubfx x14, x9, #24, #8
        \\add %[bit_idx], %[bit_idx], x14
        \\lsl x15, x25, x14
        \\lsr x16, x13, x14
        \\sub x15, x15, #1
        \\and x13, x13, x15
        \\uxth w19, w9
        \\add w19, w19, w13
        // Lane 1 (x10 -> w20, x16 -> x13 next window)
        \\ubfx x14, x10, #24, #8
        \\add %[bit_idx], %[bit_idx], x14
        \\lsl x15, x25, x14
        \\lsr x13, x16, x14
        \\sub x15, x15, #1
        \\and x16, x16, x15
        \\uxth w20, w10
        \\add w20, w20, w16
        // Lane 2 (x11 -> w21, x13 -> x16 next window)
        \\ubfx x14, x11, #24, #8
        \\add %[bit_idx], %[bit_idx], x14
        \\lsl x15, x25, x14
        \\lsr x16, x13, x14
        \\sub x15, x15, #1
        \\and x13, x13, x15
        \\uxth w21, w11
        \\add w21, w21, w13
        // Lane 3 (x12 -> w22)
        \\ubfx x14, x12, #24, #8
        \\add %[bit_idx], %[bit_idx], x14
        \\lsl x15, x25, x14
        \\sub x15, x15, #1
        \\and x16, x16, x15
        \\uxth w22, w12
        \\add w22, w22, w16
        \\
    ;
    if (track_offsets) {
        body = body ++
            \\ubfx x13, x9, #16, #8
            \\ubfx x14, x10, #16, #8
            \\add x15, x17, x13
            \\add x16, x15, x14
            \\orr w13, w13, w14, lsl #8
            \\ubfx x14, x11, #16, #8
            \\bfi x17, x15, #16, #16
            \\add x15, x16, x14
            \\bfi x17, x16, #32, #16
            \\ubfx x16, x12, #16, #8
            \\bfi x17, x15, #48, #16
            \\orr w14, w14, w16, lsl #8
            \\str x17, [x26], #8
            \\add x17, x15, x16
            \\orr w13, w13, w14, lsl #16
            \\str w13, [x27], #4
            \\
        ;
    }
    switch (L) {
        u64 => {},
        u32 => {
            body = body ++
                \\lsr x13, x9, #32
                \\lsr x14, x10, #32
                \\lsr x15, x11, #32
                \\lsr x16, x12, #32
                \\stp w13, w14, [x23]
                \\stp w15, w16, [x23, #8]
                \\add x23, x23, #16
                \\
            ;
        },
        u16 => {
            body = body ++
                \\lsr x13, x9, #32
                \\lsr x14, x10, #32
                \\lsr x15, x11, #32
                \\lsr x16, x12, #32
                \\bfi x13, x14, #16, #16
                \\bfi x13, x15, #32, #16
                \\bfi x13, x16, #48, #16
                \\str x13, [x23], #8
                \\
            ;
        },
        u8 => {
            body = body ++
                \\lsr x13, x9, #32
                \\lsr x14, x10, #32
                \\lsr x15, x11, #32
                \\lsr x16, x12, #32
                \\bfi w13, w14, #8, #8
                \\bfi w13, w15, #16, #8
                \\bfi w13, w16, #24, #8
                \\str w13, [x23], #4
                \\
            ;
        },
        else => @compileError("unsupported latent type"),
    }
    body = body ++
        \\subs x24, x24, #1
        \\b.ne 1b
        \\stp w19, w20, [%[states]]
        \\stp w21, w22, [%[states], #8]
        \\
    ;

    if (track_offsets) {
        asm volatile (body
            : [bit_idx] "+r" (bit_idx),
            : [src] "r" (src),
              [nodes] "r" (nodes_ptr),
              [scratch] "r" (scratch),
              [states] "r" (s_ptr),
            : .{
              .x9 = true,
              .x10 = true,
              .x11 = true,
              .x12 = true,
              .x13 = true,
              .x14 = true,
              .x15 = true,
              .x16 = true,
              .x17 = true,
              .x19 = true,
              .x20 = true,
              .x21 = true,
              .x22 = true,
              .x23 = true,
              .x24 = true,
              .x25 = true,
              .x26 = true,
              .x27 = true,
              .nzcv = true,
              .memory = true,
            });
    } else {
        asm volatile (body
            : [bit_idx] "+r" (bit_idx),
            : [src] "r" (src),
              [nodes] "r" (nodes_ptr),
              [scratch] "r" (scratch),
              [states] "r" (s_ptr),
            : .{
              .x9 = true,
              .x10 = true,
              .x11 = true,
              .x12 = true,
              .x13 = true,
              .x14 = true,
              .x15 = true,
              .x16 = true,
              .x19 = true,
              .x20 = true,
              .x21 = true,
              .x22 = true,
              .x23 = true,
              .x24 = true,
              .x25 = true,
              .nzcv = true,
              .memory = true,
            });
    }

    return @intCast(bit_idx);
}

/// 4-way unrolled AArch64 GPR offset reader for wide `.bits57` and `.bits64`:
/// batches `offset_bits_csum` (1 `ldr x`) and `offset_bits` (1 `ldr w`), uses
/// branchless `csinv` for 0..64 bit masks and paired `ldp`/`stp` on `latents`.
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
    const groups = (end - start) >> 2;
    if (groups == 0) return start;
    const done = start + (groups << 2);
    var p_csum: [*]const u8 = scratch + off_csum + start * 2;
    var p_obits: [*]const u8 = scratch + off_obits + start;
    var p_latents: [*]u8 = scratch + off_latents + start * @sizeOf(L);
    var cnt: u64 = groups;
    const base: u64 = base_bit_idx;

    comptime var body: []const u8 =
        \\mov x24, #1
        \\mov x25, #56
        \\1:
        \\ldr x9, [%[p_csum]], #8
        \\ldr w10, [%[p_obits]], #4
        \\add x11, %[base], w9, uxth
        \\ubfx x12, x9, #16, #16
        \\add x12, %[base], x12
        \\ubfx x13, x9, #32, #16
        \\add x13, %[base], x13
        \\lsr x14, x9, #48
        \\add x14, %[base], x14
        \\lsr x15, x11, #3
        \\and x11, x11, #7
        \\lsr x16, x12, #3
        \\and x12, x12, #7
        \\lsr x17, x13, #3
        \\and x13, x13, #7
        \\lsr x19, x14, #3
        \\and x14, x14, #7
        \\
    ;
    if (!is_bits64) {
        body = body ++
            \\ldr x15, [%[src], x15]
            \\ldr x16, [%[src], x16]
            \\ldr x17, [%[src], x17]
            \\ldr x19, [%[src], x19]
            \\lsr x15, x15, x11
            \\lsr x16, x16, x12
            \\lsr x17, x17, x13
            \\lsr x19, x19, x14
            \\ubfx x20, x10, #0, #8
            \\ubfx x21, x10, #8, #8
            \\ubfx x22, x10, #16, #8
            \\ubfx x23, x10, #24, #8
            \\lsl x20, x24, x20
            \\lsl x21, x24, x21
            \\lsl x22, x24, x22
            \\lsl x23, x24, x23
            \\sub x20, x20, #1
            \\sub x21, x21, #1
            \\sub x22, x22, #1
            \\sub x23, x23, #1
            \\and x15, x15, x20
            \\and x16, x16, x21
            \\and x17, x17, x22
            \\and x19, x19, x23
            \\
        ;
    } else {
        inline for (.{ .{ "x15", "x11", "0" }, .{ "x16", "x12", "8" }, .{ "x17", "x13", "16" }, .{ "x19", "x14", "24" } }) |tup| {
            const dst_r = tup[0];
            const sh_r = tup[1];
            const ob_sh = tup[2];
            body = body ++
                "add " ++ dst_r ++ ", %[src], " ++ dst_r ++ "\n" ++
                "ldr x20, [" ++ dst_r ++ "]\n" ++
                "ldr x21, [" ++ dst_r ++ ", #7]\n" ++
                "lsr x20, x20, " ++ sh_r ++ "\n" ++
                "sub x22, x25, " ++ sh_r ++ "\n" ++
                "lsl x21, x21, x22\n" ++
                "orr " ++ dst_r ++ ", x20, x21\n" ++
                "ubfx x20, x10, #" ++ ob_sh ++ ", #8\n" ++
                "lsl x21, x24, x20\n" ++
                "sub x21, x21, #1\n" ++
                "cmp w20, #64\n" ++
                "csinv x21, x21, xzr, lo\n" ++
                "and " ++ dst_r ++ ", " ++ dst_r ++ ", x21\n";
        }
    }
    if (L == u64) {
        body = body ++
            \\ldp x20, x21, [%[p_latents]]
            \\ldp x22, x23, [%[p_latents], #16]
            \\add x20, x20, x15
            \\add x21, x21, x16
            \\add x22, x22, x17
            \\add x23, x23, x19
            \\stp x20, x21, [%[p_latents]]
            \\stp x22, x23, [%[p_latents], #16]
            \\add %[p_latents], %[p_latents], #32
            \\
        ;
    } else {
        body = body ++
            \\ldp w20, w21, [%[p_latents]]
            \\ldp w22, w23, [%[p_latents], #8]
            \\add w20, w20, w15
            \\add w21, w21, w16
            \\add w22, w22, w17
            \\add w23, w23, w19
            \\stp w20, w21, [%[p_latents]]
            \\stp w22, w23, [%[p_latents], #8]
            \\add %[p_latents], %[p_latents], #16
            \\
        ;
    }
    body = body ++
        \\subs %[cnt], %[cnt], #1
        \\b.ne 1b
        \\
    ;

    asm volatile (body
        : [p_csum] "+r" (p_csum),
          [p_obits] "+r" (p_obits),
          [p_latents] "+r" (p_latents),
          [cnt] "+r" (cnt),
        : [src] "r" (src),
          [base] "r" (base),
        : .{
          .x9 = true,
          .x10 = true,
          .x11 = true,
          .x12 = true,
          .x13 = true,
          .x14 = true,
          .x15 = true,
          .x16 = true,
          .x17 = true,
          .x19 = true,
          .x20 = true,
          .x21 = true,
          .x22 = true,
          .x23 = true,
          .x24 = true,
          .x25 = true,
          .nzcv = true,
          .memory = true,
        });
    return done;
}

/// Pure-GPR 4-grouped offset reader on AArch64 (for `.bits14` and `.bits19` / `.bits7`
/// fallback): loads `csum`/`widths`/`src` ONCE for 4 offsets and avoids `fmov` +
/// `mov v.h[k]` GPR->NEON penalties completely. Returns the new `start`.
pub fn readOffsetsGroup4Asm(
    comptime L: type,
    src: [*]const u8,
    scratch: [*]u8,
    base_bit_idx: u32,
    start: usize,
    end: usize,
    comptime off_csum: comptime_int,
    comptime off_obits: comptime_int,
    comptime off_latents: comptime_int,
) usize {
    const groups = (end - start) >> 2;
    if (groups == 0) return start;
    const done = start + (groups << 2);
    var p_csum: [*]const u8 = scratch + off_csum + start * 2;
    var p_obits: [*]const u8 = scratch + off_obits + start;
    var p_latents: [*]u8 = scratch + off_latents + start * @sizeOf(L);
    var cnt: u64 = groups;
    const base: u64 = base_bit_idx;

    comptime var body: []const u8 =
        \\mov x24, #1
        \\1:
        \\ldr x9, [%[p_csum]], #8
        \\ldr w10, [%[p_obits]], #4
        \\uxth w11, w9
        \\add x12, %[base], x11
        \\lsr x13, x12, #3
        \\ldr x15, [%[src], x13]
        \\and x12, x12, #7
        \\lsr x15, x15, x12
        // Extract relative offsets s1, s2, s3 in x12, x13, x14 (keep x15 intact!)
        \\ubfx x12, x9, #16, #16
        \\ubfx x13, x9, #32, #16
        \\lsr x14, x9, #48
        \\sub x12, x12, x11
        \\sub x13, x13, x11
        \\sub x14, x14, x11
        \\lsr x16, x15, x12
        \\lsr x17, x15, x13
        \\lsr x19, x15, x14
        // Extract widths and build (1 << w) - 1 masks
        \\ubfx x20, x10, #0, #8
        \\ubfx x21, x10, #8, #8
        \\ubfx x22, x10, #16, #8
        \\ubfx x23, x10, #24, #8
        \\lsl x20, x24, x20
        \\lsl x21, x24, x21
        \\lsl x22, x24, x22
        \\lsl x23, x24, x23
        \\sub x20, x20, #1
        \\sub x21, x21, #1
        \\sub x22, x22, #1
        \\sub x23, x23, #1
        \\and x15, x15, x20
        \\and x16, x16, x21
        \\and x17, x17, x22
        \\and x19, x19, x23
        \\
    ;
    switch (L) {
        u64 => {
            body = body ++
                \\ldp x20, x21, [%[p_latents]]
                \\ldp x22, x23, [%[p_latents], #16]
                \\add x20, x20, x15
                \\add x21, x21, x16
                \\add x22, x22, x17
                \\add x23, x23, x19
                \\stp x20, x21, [%[p_latents]]
                \\stp x22, x23, [%[p_latents], #16]
                \\add %[p_latents], %[p_latents], #32
                \\
            ;
        },
        u32 => {
            body = body ++
                \\ldp w20, w21, [%[p_latents]]
                \\ldp w22, w23, [%[p_latents], #8]
                \\add w20, w20, w15
                \\add w21, w21, w16
                \\add w22, w22, w17
                \\add w23, w23, w19
                \\stp w20, w21, [%[p_latents]]
                \\stp w22, w23, [%[p_latents], #8]
                \\add %[p_latents], %[p_latents], #16
                \\
            ;
        },
        u16 => {
            body = body ++
                \\orr x15, x15, x16, lsl #16
                \\orr x17, x17, x19, lsl #16
                \\bfi x15, x17, #32, #32
                \\ldr d0, [%[p_latents]]
                \\fmov d1, x15
                \\add v0.4h, v0.4h, v1.4h
                \\str d0, [%[p_latents]], #8
                \\
            ;
        },
        u8 => {
            body = body ++
                \\ldrb w20, [%[p_latents]]
                \\ldrb w21, [%[p_latents], #1]
                \\ldrb w22, [%[p_latents], #2]
                \\ldrb w23, [%[p_latents], #3]
                \\add w20, w20, w15
                \\add w21, w21, w16
                \\add w22, w22, w17
                \\add w23, w23, w19
                \\bfi w20, w21, #8, #8
                \\bfi w20, w22, #16, #8
                \\bfi w20, w23, #24, #8
                \\str w20, [%[p_latents]], #4
                \\
            ;
        },
        else => @compileError("unsupported latent type"),
    }
    body = body ++
        \\subs %[cnt], %[cnt], #1
        \\b.ne 1b
        \\
    ;

    asm volatile (body
        : [p_csum] "+r" (p_csum),
          [p_obits] "+r" (p_obits),
          [p_latents] "+r" (p_latents),
          [cnt] "+r" (cnt),
        : [src] "r" (src),
          [base] "r" (base),
        : .{
          .x9 = true,
          .x10 = true,
          .x11 = true,
          .x12 = true,
          .x13 = true,
          .x14 = true,
          .x15 = true,
          .x16 = true,
          .x17 = true,
          .x19 = true,
          .x20 = true,
          .x21 = true,
          .x22 = true,
          .x23 = true,
          .x24 = true,
          .v0 = L == u16,
          .v1 = L == u16,
          .nzcv = true,
          .memory = true,
        });
    return done;
}

/// Pure-NEON `ext` + `add` cumulative/inclusive scan for `u8` (16-lane) and
/// `u16` (2x8-lane pipelined = 16 elements/iter), avoiding LLVM's `tbl`+`zip1`.
/// Updates `ptr` in place and returns `{ done, moment }`.
pub fn consecutiveSumNeonAsm(
    comptime L: type,
    comptime inclusive: bool,
    comptime centered: bool,
    start: L,
    ptr: [*]L,
    n: usize,
) struct { done: usize, moment: L } {
    comptime std.debug.assert(L == u8 or L == u16);
    const lanes = 16;
    const groups = n >> 4;
    if (groups == 0) return .{ .done = 0, .moment = start };

    var p = ptr;
    var cnt: u64 = groups;
    var carry: u64 = start;

    comptime var body: []const u8 = if (L == u16)
        \\movi v0.16b, #0
        \\movi v1.8h, #0x80, lsl #8
        \\mov x9, %[carry]
        \\dup v2.8h, w9
        \\1:
        \\ldp q3, q7, [%[p]]
        \\
    else
        \\movi v0.16b, #0
        \\movi v1.16b, #0x80
        \\mov x9, %[carry]
        \\dup v2.16b, w9
        \\1:
        \\ldr q3, [%[p]]
        \\
    ;
    if (L == u16) {
        if (centered) {
            body = body ++
                \\eor v3.16b, v3.16b, v1.16b
                \\eor v7.16b, v7.16b, v1.16b
                \\
            ;
        }
        body = body ++
            \\ext v4.16b, v0.16b, v3.16b, #14
            \\ext v16.16b, v0.16b, v7.16b, #14
            \\add v5.8h, v3.8h, v4.8h
            \\add v17.8h, v7.8h, v16.8h
            \\ext v4.16b, v0.16b, v5.16b, #12
            \\ext v16.16b, v0.16b, v17.16b, #12
            \\add v5.8h, v5.8h, v4.8h
            \\add v17.8h, v17.8h, v16.8h
            \\ext v4.16b, v0.16b, v5.16b, #8
            \\ext v16.16b, v0.16b, v17.16b, #8
            \\add v5.8h, v5.8h, v4.8h
            \\add v17.8h, v17.8h, v16.8h
            \\dup v6.8h, v5.h[7]
            \\dup v18.8h, v17.h[7]
            \\
        ;
        if (inclusive) {
            body = body ++
                \\add v4.8h, v5.8h, v2.8h
                \\add v2.8h, v2.8h, v6.8h
                \\add v16.8h, v17.8h, v2.8h
                \\add v2.8h, v2.8h, v18.8h
                \\stp q4, q16, [%[p]], #32
                \\
            ;
        } else {
            body = body ++
                \\ext v4.16b, v0.16b, v5.16b, #14
                \\ext v16.16b, v0.16b, v17.16b, #14
                \\add v4.8h, v4.8h, v2.8h
                \\add v2.8h, v2.8h, v6.8h
                \\add v16.8h, v16.8h, v2.8h
                \\add v2.8h, v2.8h, v18.8h
                \\stp q4, q16, [%[p]], #32
                \\
            ;
        }
        body = body ++
            \\subs %[cnt], %[cnt], #1
            \\b.ne 1b
            \\umov w9, v2.h[0]
            \\mov %[carry], x9
            \\
        ;
    } else {
        if (centered) {
            body = body ++
                \\eor v3.16b, v3.16b, v1.16b
                \\
            ;
        }
        body = body ++
            \\ext v4.16b, v0.16b, v3.16b, #15
            \\add v5.16b, v3.16b, v4.16b
            \\ext v4.16b, v0.16b, v5.16b, #14
            \\add v5.16b, v5.16b, v4.16b
            \\ext v4.16b, v0.16b, v5.16b, #12
            \\add v5.16b, v5.16b, v4.16b
            \\ext v4.16b, v0.16b, v5.16b, #8
            \\add v5.16b, v5.16b, v4.16b
            \\dup v6.16b, v5.b[15]
            \\
        ;
        if (inclusive) {
            body = body ++
                \\add v4.16b, v5.16b, v2.16b
                \\add v2.16b, v2.16b, v6.16b
                \\str q4, [%[p]], #16
                \\
            ;
        } else {
            body = body ++
                \\ext v4.16b, v0.16b, v5.16b, #15
                \\add v4.16b, v4.16b, v2.16b
                \\add v2.16b, v2.16b, v6.16b
                \\str q4, [%[p]], #16
                \\
            ;
        }
        body = body ++
            \\subs %[cnt], %[cnt], #1
            \\b.ne 1b
            \\umov w9, v2.b[0]
            \\mov %[carry], x9
            \\
        ;
    }

    asm volatile (body
        : [p] "+r" (p),
          [cnt] "+r" (cnt),
          [carry] "+r" (carry),
        :
        : .{
          .x9 = true,
          .v0 = true,
          .v1 = true,
          .v2 = true,
          .v3 = true,
          .v4 = true,
          .v5 = true,
          .v6 = true,
          .v7 = L == u16,
          .v16 = L == u16,
          .v17 = L == u16,
          .v18 = L == u16,
          .nzcv = true,
          .memory = true,
        });
    return .{ .done = groups * lanes, .moment = @truncate(carry) };
}

/// Block-parallel 4-element AArch64 GPR kernel for order-2 consecutive deltas
/// (`m1` advances once per 4 elements via `sum_d`, `m0` advances once via `4*m1 + c0`).
/// Returns elements decoded (a multiple of 4); caller finishes any tail and stores `moments`.
pub fn decodeOrder2ConsecutiveAsm(
    comptime L: type,
    moments: *[2]L,
    ptr: [*]L,
    n: usize,
) usize {
    const groups = n >> 2;
    if (groups == 0) return 0;

    var p = ptr;
    var cnt: u64 = groups;
    const mid: u64 = switch (L) {
        u8 => 0x80808080,
        u16 => 0x8000_8000_8000_8000,
        u32 => 0x80000000,
        u64 => 0x8000_0000_0000_0000,
        else => @compileError("unsupported latent type"),
    };
    const r = if (L == u64) "x" else "w";
    const r14 = r ++ "14";
    const r15 = r ++ "15";
    const r16 = r ++ "16";
    const r17 = r ++ "17";
    const r19 = r ++ "19";
    const r20 = r ++ "20";
    const r21 = r ++ "21";
    const r22 = r ++ "22";
    const r23 = r ++ "23";
    const r24 = r ++ "24";
    const r25 = r ++ "25";
    const r26 = r ++ "26";

    comptime var body: []const u8 = switch (L) {
        u64 =>
            \\ldp x25, x26, [%[m]]
            \\1:
            \\ldp x14, x15, [%[p]]
            \\ldp x16, x17, [%[p], #16]
            \\eor x14, x14, %[mid]
            \\eor x15, x15, %[mid]
            \\eor x16, x16, %[mid]
            \\eor x17, x17, %[mid]
            \\
        ,
        u32 =>
            \\ldp w25, w26, [%[m]]
            \\1:
            \\ldp w14, w15, [%[p]]
            \\ldp w16, w17, [%[p], #8]
            \\eor w14, w14, #0x80000000
            \\eor w15, w15, #0x80000000
            \\eor w16, w16, #0x80000000
            \\eor w17, w17, #0x80000000
            \\
        ,
        u16 =>
            \\ldrh w25, [%[m]]
            \\ldrh w26, [%[m], #2]
            \\1:
            \\ldr x14, [%[p]]
            \\eor x14, x14, %[mid]
            \\lsr x15, x14, #16
            \\lsr x16, x14, #32
            \\lsr x17, x14, #48
            \\
        ,
        u8 =>
            \\ldrb w25, [%[m]]
            \\ldrb w26, [%[m], #1]
            \\1:
            \\ldr w14, [%[p]]
            \\eor w14, w14, #0x80808080
            \\lsr w15, w14, #8
            \\lsr w16, w14, #16
            \\lsr w17, w14, #24
            \\
        ,
        else => unreachable,
    };

    // r25 = m0, r26 = m1; compute s01, sum_d, c0 = 3*d0 + 2*d1 + d2, y1..y3.
    body = body ++
        "add " ++ r19 ++ ", " ++ r14 ++ ", " ++ r15 ++ "\n" ++ // s01 = d0 + d1
        "add " ++ r20 ++ ", " ++ r16 ++ ", " ++ r17 ++ "\n" ++ // s23 = d2 + d3
        "add " ++ r20 ++ ", " ++ r19 ++ ", " ++ r20 ++ "\n" ++ // sum_d
        "add " ++ r21 ++ ", " ++ r14 ++ ", " ++ r19 ++ ", lsl #1\n" ++ // 3*d0 + 2*d1
        "add " ++ r21 ++ ", " ++ r21 ++ ", " ++ r16 ++ "\n" ++ // c0 = 3*d0 + 2*d1 + d2
        "add " ++ r22 ++ ", " ++ r25 ++ ", " ++ r26 ++ "\n" ++ // y1 = m0 + m1
        "add " ++ r23 ++ ", " ++ r14 ++ ", " ++ r26 ++ ", lsl #1\n" ++ // 2*m1 + d0
        "add " ++ r24 ++ ", " ++ r25 ++ ", " ++ r23 ++ "\n" ++ // y2 = m0 + 2*m1 + d0
        "add " ++ r23 ++ ", " ++ r23 ++ ", " ++ r26 ++ "\n" ++ // 3*m1 + d0
        "add " ++ r23 ++ ", " ++ r23 ++ ", " ++ r19 ++ "\n" ++ // 3*m1 + 2*d0 + d1
        "add " ++ r23 ++ ", " ++ r25 ++ ", " ++ r23 ++ "\n" ++ // y3
        "add " ++ r21 ++ ", " ++ r21 ++ ", " ++ r26 ++ ", lsl #2\n" ++ // 4*m1 + c0
        "add " ++ r26 ++ ", " ++ r26 ++ ", " ++ r20 ++ "\n"; // m1_4 = m1 + sum_d

    body = body ++ switch (L) {
        u64 =>
            \\stp x25, x22, [%[p]]
            \\stp x24, x23, [%[p], #16]
            \\add %[p], %[p], #32
            \\
        ,
        u32 =>
            \\stp w25, w22, [%[p]]
            \\stp w24, w23, [%[p], #8]
            \\add %[p], %[p], #16
            \\
        ,
        u16 =>
            \\ubfx x19, x25, #0, #16
            \\bfi x19, x22, #16, #16
            \\bfi x19, x24, #32, #16
            \\bfi x19, x23, #48, #16
            \\str x19, [%[p]], #8
            \\
        ,
        u8 =>
            \\ubfx w19, w25, #0, #8
            \\bfi w19, w22, #8, #8
            \\bfi w19, w24, #16, #8
            \\bfi w19, w23, #24, #8
            \\str w19, [%[p]], #4
            \\
        ,
        else => unreachable,
    };

    body = body ++
        "add " ++ r25 ++ ", " ++ r25 ++ ", " ++ r21 ++ "\n" ++ // m0_4 = m0 + 4*m1 + c0
        "subs %[cnt], %[cnt], #1\n" ++
        "b.ne 1b\n" ++
        switch (L) {
            u64 => "stp x25, x26, [%[m]]\n",
            u32 => "stp w25, w26, [%[m]]\n",
            u16 => "strh w25, [%[m]]\nstrh w26, [%[m], #2]\n",
            u8 => "strb w25, [%[m]]\nstrb w26, [%[m], #1]\n",
            else => unreachable,
        };

    asm volatile (body
        : [p] "+r" (p),
          [cnt] "+r" (cnt),
        : [m] "r" (moments),
          [mid] "r" (mid),
        : .{
          .x14 = true,
          .x15 = true,
          .x16 = true,
          .x17 = true,
          .x19 = true,
          .x20 = true,
          .x21 = true,
          .x22 = true,
          .x23 = true,
          .x24 = true,
          .x25 = true,
          .x26 = true,
          .nzcv = true,
          .memory = true,
        });
    return groups << 2;
}

/// Block-parallel 4-element AArch64 GPR kernel for order-3 consecutive deltas
/// (`m2`, `m1`, `m0` advance in 1–2 cycles per 4 elements, eliminating LLVM's
/// 2-cycle/element `m2 + mid + x` critical path).
pub fn decodeOrder3ConsecutiveAsm(
    comptime L: type,
    moments: *[3]L,
    ptr: [*]L,
    n: usize,
) usize {
    const groups = n >> 2;
    if (groups == 0) return 0;

    var p = ptr;
    var cnt: u64 = groups;
    const mid: u64 = switch (L) {
        u8 => 0x80808080,
        u16 => 0x8000_8000_8000_8000,
        u32 => 0x80000000,
        u64 => 0x8000_0000_0000_0000,
        else => @compileError("unsupported latent type"),
    };
    const r = if (L == u64) "x" else "w";
    const r9 = r ++ "9";
    const r10 = r ++ "10";
    const r11 = r ++ "11";
    const r12 = r ++ "12";
    const r13 = r ++ "13";
    const r14 = r ++ "14";
    const r15 = r ++ "15";
    const r16 = r ++ "16";
    const r17 = r ++ "17";
    const r20 = r ++ "20";
    const r22 = r ++ "22";
    const r24 = r ++ "24";
    const r25 = r ++ "25";
    const r26 = r ++ "26";
    const r27 = r ++ "27";

    comptime var body: []const u8 = switch (L) {
        u64 =>
            \\ldp x25, x26, [%[m]]
            \\ldr x27, [%[m], #16]
            \\1:
            \\ldp x14, x15, [%[p]]
            \\ldp x16, x17, [%[p], #16]
            \\eor x14, x14, %[mid]
            \\eor x15, x15, %[mid]
            \\eor x16, x16, %[mid]
            \\eor x17, x17, %[mid]
            \\
        ,
        u32 =>
            \\ldp w25, w26, [%[m]]
            \\ldr w27, [%[m], #8]
            \\1:
            \\ldp w14, w15, [%[p]]
            \\ldp w16, w17, [%[p], #8]
            \\eor w14, w14, #0x80000000
            \\eor w15, w15, #0x80000000
            \\eor w16, w16, #0x80000000
            \\eor w17, w17, #0x80000000
            \\
        ,
        u16 =>
            \\ldrh w25, [%[m]]
            \\ldrh w26, [%[m], #2]
            \\ldrh w27, [%[m], #4]
            \\1:
            \\ldr x14, [%[p]]
            \\eor x14, x14, %[mid]
            \\lsr x15, x14, #16
            \\lsr x16, x14, #32
            \\lsr x17, x14, #48
            \\
        ,
        u8 =>
            \\ldrb w25, [%[m]]
            \\ldrb w26, [%[m], #1]
            \\ldrb w27, [%[m], #2]
            \\1:
            \\ldr w14, [%[p]]
            \\eor w14, w14, #0x80808080
            \\lsr w15, w14, #8
            \\lsr w16, w14, #16
            \\lsr w17, w14, #24
            \\
        ,
        else => unreachable,
    };

    // r25 = m0, r26 = m1, r27 = m2
    body = body ++
        "add " ++ r9 ++ ", " ++ r14 ++ ", " ++ r15 ++ "\n" ++ // d0 + d1
        "add " ++ r10 ++ ", " ++ r16 ++ ", " ++ r17 ++ "\n" ++ // d2 + d3
        "add " ++ r10 ++ ", " ++ r9 ++ ", " ++ r10 ++ "\n" ++ // sum_d
        "add " ++ r9 ++ ", " ++ r9 ++ ", " ++ r14 ++ ", lsl #1\n" ++ // c0 = 3*d0 + d1
        "add " ++ r11 ++ ", " ++ r15 ++ ", " ++ r16 ++ "\n" ++ // d1 + d2
        "add " ++ r11 ++ ", " ++ r9 ++ ", " ++ r11 ++ "\n" ++ // c1 = 3*d0 + 2*d1 + d2
        "add " ++ r12 ++ ", " ++ r26 ++ ", " ++ r27 ++ "\n" ++ // m1 + m2
        "add " ++ r13 ++ ", " ++ r12 ++ ", " ++ r26 ++ "\n" ++ // 2*m1 + m2
        "add " ++ r12 ++ ", " ++ r12 ++ ", " ++ r12 ++ ", lsl #1\n" ++ // 3*m1 + 3*m2
        "add " ++ r15 ++ ", " ++ r12 ++ ", " ++ r14 ++ "\n" ++ // y3_rel = 3*m1 + 3*m2 + d0
        "add " ++ r24 ++ ", " ++ r25 ++ ", " ++ r15 ++ "\n" ++ // y3
        "add " ++ r20 ++ ", " ++ r25 ++ ", " ++ r26 ++ "\n" ++ // y1 = m0 + m1
        "add " ++ r22 ++ ", " ++ r25 ++ ", " ++ r13 ++ "\n"; // y2 = m0 + 2*m1 + m2

    body = body ++ switch (L) {
        u64 =>
            \\stp x25, x20, [%[p]]
            \\stp x22, x24, [%[p], #16]
            \\add %[p], %[p], #32
            \\
        ,
        u32 =>
            \\stp w25, w20, [%[p]]
            \\stp w22, w24, [%[p], #8]
            \\add %[p], %[p], #16
            \\
        ,
        u16 =>
            \\ubfx x19, x25, #0, #16
            \\bfi x19, x20, #16, #16
            \\bfi x19, x22, #32, #16
            \\bfi x19, x24, #48, #16
            \\str x19, [%[p]], #8
            \\
        ,
        u8 =>
            \\ubfx w19, w25, #0, #8
            \\bfi w19, w20, #8, #8
            \\bfi w19, w22, #16, #8
            \\bfi w19, w24, #24, #8
            \\str w19, [%[p]], #4
            \\
        ,
        else => unreachable,
    };

    body = body ++
        "add " ++ r16 ++ ", " ++ r27 ++ ", " ++ r27 ++ ", lsl #1\n" ++ // 3*m2
        "add " ++ r16 ++ ", " ++ r16 ++ ", " ++ r26 ++ "\n" ++ // m1 + 3*m2
        "add " ++ r12 ++ ", " ++ r12 ++ ", " ++ r16 ++ "\n" ++ // 4*m1 + 6*m2
        "add " ++ r12 ++ ", " ++ r12 ++ ", " ++ r9 ++ "\n" ++ // delta_m0 = 4*m1 + 6*m2 + c0
        "add " ++ r25 ++ ", " ++ r25 ++ ", " ++ r12 ++ "\n" ++ // m0_4
        "add " ++ r11 ++ ", " ++ r11 ++ ", " ++ r27 ++ ", lsl #2\n" ++ // 4*m2 + c1
        "add " ++ r26 ++ ", " ++ r26 ++ ", " ++ r11 ++ "\n" ++ // m1_4
        "add " ++ r27 ++ ", " ++ r27 ++ ", " ++ r10 ++ "\n" ++ // m2_4
        "subs %[cnt], %[cnt], #1\n" ++
        "b.ne 1b\n" ++
        switch (L) {
            u64 => "stp x25, x26, [%[m]]\nstr x27, [%[m], #16]\n",
            u32 => "stp w25, w26, [%[m]]\nstr w27, [%[m], #8]\n",
            u16 => "strh w25, [%[m]]\nstrh w26, [%[m], #2]\nstrh w27, [%[m], #4]\n",
            u8 => "strb w25, [%[m]]\nstrb w26, [%[m], #1]\nstrb w27, [%[m], #2]\n",
            else => unreachable,
        };

    asm volatile (body
        : [p] "+r" (p),
          [cnt] "+r" (cnt),
        : [m] "r" (moments),
          [mid] "r" (mid),
        : .{
          .x9 = true,
          .x10 = true,
          .x11 = true,
          .x12 = true,
          .x13 = true,
          .x14 = true,
          .x15 = true,
          .x16 = true,
          .x17 = true,
          .x19 = true,
          .x20 = true,
          .x22 = true,
          .x24 = true,
          .x25 = true,
          .x26 = true,
          .x27 = true,
          .nzcv = true,
          .memory = true,
        });
    return groups << 2;
}

/// 2-vector NEON `asm` kernel for `float_mult.split` (`f32` x8 / `f64` x4).
/// Uses `frinta` + `fcvtas` directly when finite and `|mult| < exact_end`
/// (checked once per 4/8 elements via `facgt` + `uminv` + `cmn`), bypassing the
/// scalar `fmov`/2^52 workaround completely.
pub fn floatMultSplitNeonAsm(
    comptime F: type,
    base: F,
    inv_base: F,
    nums_ptr: [*]const F,
    prim_ptr: [*]number.Latent(F),
    sec_ptr: [*]number.Latent(F),
    n: usize,
) usize {
    comptime std.debug.assert(F == f32 or F == f64);
    const L = number.Latent(F);
    const lanes = 16 / @sizeOf(L);
    const step_elems = 2 * lanes;
    const groups = n / step_elems;
    if (groups == 0) return 0;

    const prec = std.math.floatMantissaBits(F) - 1;
    const exact_end: L = @as(L, 1) << @intCast(prec + 1);
    const sign: L = @as(L, 1) << (@bitSizeOf(L) - 1);
    const gpi_f: F = @floatFromInt(exact_end);
    const gpi_bits: L = @bitCast(gpi_f);
    const Vec = [lanes]L;
    const Consts = extern struct {
        inv_base_v: Vec align(16),
        base_v: Vec align(16),
        sign_v: Vec align(16),
        gpi_f_v: Vec align(16),
        gpi_off_v: Vec align(16),
    };
    const consts: Consts = .{
        .inv_base_v = @splat(@bitCast(inv_base)),
        .base_v = @splat(@bitCast(base)),
        .sign_v = @splat(sign),
        .gpi_f_v = @splat(gpi_bits),
        .gpi_off_v = @splat(exact_end -% gpi_bits),
    };

    var nums = nums_ptr;
    var prim = prim_ptr;
    var sec = sec_ptr;
    var cnt: u64 = groups;

    const s = if (F == f64) ".2d" else ".4s";
    const sh = if (F == f64) "63" else "31";

    const body =
        "ldp q0, q1, [%[consts]]\n" ++
        "ldp q2, q3, [%[consts], #32]\n" ++
        "ldr q4, [%[consts], #64]\n" ++
        "1:\n" ++
        "ldp q16, q17, [%[nums]], #32\n" ++
        "fmul v18" ++ s ++ ", v16" ++ s ++ ", v0" ++ s ++ "\n" ++
        "fmul v19" ++ s ++ ", v17" ++ s ++ ", v0" ++ s ++ "\n" ++
        "frinta v22" ++ s ++ ", v18" ++ s ++ "\n" ++
        "frinta v23" ++ s ++ ", v19" ++ s ++ "\n" ++
        "facgt v24" ++ s ++ ", v3" ++ s ++ ", v22" ++ s ++ "\n" ++
        "facgt v25" ++ s ++ ", v3" ++ s ++ ", v23" ++ s ++ "\n" ++
        "and v24.16b, v24.16b, v25.16b\n" ++
        "uminv s24, v24.4s\n" ++
        "fmov w9, s24\n" ++
        "cmn w9, #1\n" ++
        "b.ne 2f\n" ++
        "fcvtas v20" ++ s ++ ", v22" ++ s ++ "\n" ++
        "fcvtas v21" ++ s ++ ", v23" ++ s ++ "\n" ++
        "sshr v26" ++ s ++ ", v22" ++ s ++ ", #" ++ sh ++ "\n" ++
        "sshr v27" ++ s ++ ", v23" ++ s ++ ", #" ++ sh ++ "\n" ++
        "eor v20.16b, v20.16b, v2.16b\n" ++
        "eor v21.16b, v21.16b, v2.16b\n" ++
        "add v20" ++ s ++ ", v20" ++ s ++ ", v26" ++ s ++ "\n" ++
        "add v21" ++ s ++ ", v21" ++ s ++ ", v27" ++ s ++ "\n" ++
        "3:\n" ++
        "stp q20, q21, [%[prim]], #32\n" ++
        "fmul v22" ++ s ++ ", v22" ++ s ++ ", v1" ++ s ++ "\n" ++
        "fmul v23" ++ s ++ ", v23" ++ s ++ ", v1" ++ s ++ "\n" ++
        "sshr v26" ++ s ++ ", v22" ++ s ++ ", #" ++ sh ++ "\n" ++
        "sshr v27" ++ s ++ ", v23" ++ s ++ ", #" ++ sh ++ "\n" ++
        "sshr v28" ++ s ++ ", v16" ++ s ++ ", #" ++ sh ++ "\n" ++
        "sshr v29" ++ s ++ ", v17" ++ s ++ ", #" ++ sh ++ "\n" ++
        "orr v26.16b, v26.16b, v2.16b\n" ++
        "orr v27.16b, v27.16b, v2.16b\n" ++
        "orr v28.16b, v28.16b, v2.16b\n" ++
        "orr v29.16b, v29.16b, v2.16b\n" ++
        "eor v22.16b, v22.16b, v26.16b\n" ++
        "eor v23.16b, v23.16b, v27.16b\n" ++
        "eor v16.16b, v16.16b, v28.16b\n" ++
        "eor v17.16b, v17.16b, v29.16b\n" ++
        "sub v16" ++ s ++ ", v16" ++ s ++ ", v22" ++ s ++ "\n" ++
        "sub v17" ++ s ++ ", v17" ++ s ++ ", v23" ++ s ++ "\n" ++
        "eor v16.16b, v16.16b, v2.16b\n" ++
        "eor v17.16b, v17.16b, v2.16b\n" ++
        "stp q16, q17, [%[sec]], #32\n" ++
        "subs %[cnt], %[cnt], #1\n" ++
        "b.ne 1b\n" ++
        "b 4f\n" ++
        "2:\n" ++
        "fabs v24" ++ s ++ ", v22" ++ s ++ "\n" ++
        "fabs v25" ++ s ++ ", v23" ++ s ++ "\n" ++
        "fcmgt v26" ++ s ++ ", v3" ++ s ++ ", v24" ++ s ++ "\n" ++
        "fcmgt v27" ++ s ++ ", v3" ++ s ++ ", v25" ++ s ++ "\n" ++
        "and v28.16b, v24.16b, v26.16b\n" ++
        "and v29.16b, v25.16b, v27.16b\n" ++
        "fcvtzu v28" ++ s ++ ", v28" ++ s ++ "\n" ++
        "fcvtzu v29" ++ s ++ ", v29" ++ s ++ "\n" ++
        "add v24" ++ s ++ ", v24" ++ s ++ ", v4" ++ s ++ "\n" ++
        "add v25" ++ s ++ ", v25" ++ s ++ ", v4" ++ s ++ "\n" ++
        "bit v24.16b, v28.16b, v26.16b\n" ++
        "bit v25.16b, v29.16b, v27.16b\n" ++
        "cmlt v26" ++ s ++ ", v22" ++ s ++ ", #0\n" ++
        "cmlt v27" ++ s ++ ", v23" ++ s ++ ", #0\n" ++
        "eor v26.16b, v26.16b, v2.16b\n" ++
        "eor v27.16b, v27.16b, v2.16b\n" ++
        "eor v20.16b, v24.16b, v26.16b\n" ++
        "eor v21.16b, v25.16b, v27.16b\n" ++
        "b 3b\n" ++
        "4:\n";

    asm volatile (body
        : [nums] "+r" (nums),
          [prim] "+r" (prim),
          [sec] "+r" (sec),
          [cnt] "+r" (cnt),
        : [consts] "r" (&consts),
        : .{
          .x9 = true,
          .v0 = true,
          .v1 = true,
          .v2 = true,
          .v3 = true,
          .v4 = true,
          .v16 = true,
          .v17 = true,
          .v18 = true,
          .v19 = true,
          .v20 = true,
          .v21 = true,
          .v22 = true,
          .v23 = true,
          .v24 = true,
          .v25 = true,
          .v26 = true,
          .v27 = true,
          .v28 = true,
          .v29 = true,
          .nzcv = true,
          .memory = true,
        });
    return groups * step_elems;
}

/// 2-vector NEON `asm` kernel for `float_quant.join` (`f32` x8 / `f64` x4).
pub fn floatQuantJoinNeonAsm(
    comptime F: type,
    k: u8,
    prim_ptr: [*]const number.Latent(F),
    sec_ptr: [*]const number.Latent(F),
    dst_ptr: [*]F,
    n: usize,
) usize {
    comptime std.debug.assert(F == f32 or F == f64);
    const L = number.Latent(F);
    const lanes = 16 / @sizeOf(L);
    const step_elems = 2 * lanes;
    const groups = n / step_elems;
    if (groups == 0) return 0;

    const shift: std.math.Log2Int(L) = @intCast(k);
    const mid: L = @as(L, 1) << (@bitSizeOf(L) - 1);
    const sign_cutoff: L = mid >> shift;
    const high_mask: L = ~((@as(L, 1) << shift) - 1);
    const Vec = [lanes]L;
    const Consts = extern struct {
        sh_v: Vec align(16),
        cutoff_v: Vec align(16),
        hi_mask_v: Vec align(16),
        mid_v: Vec align(16),
    };
    const consts: Consts = .{
        .sh_v = @splat(k),
        .cutoff_v = @splat(sign_cutoff),
        .hi_mask_v = @splat(high_mask),
        .mid_v = @splat(mid),
    };

    var prim = prim_ptr;
    var sec = sec_ptr;
    var dst = dst_ptr;
    var cnt: u64 = groups;

    const s = if (F == f64) ".2d" else ".4s";
    const body =
        "ldp q0, q1, [%[consts]]\n" ++
        "ldp q2, q3, [%[consts], #32]\n" ++
        "1:\n" ++
        "ldp q16, q17, [%[prim]], #32\n" ++
        "ldp q18, q19, [%[sec]], #32\n" ++
        "cmhi v20" ++ s ++ ", v1" ++ s ++ ", v16" ++ s ++ "\n" ++
        "cmhi v21" ++ s ++ ", v1" ++ s ++ ", v17" ++ s ++ "\n" ++
        "ushl v16" ++ s ++ ", v16" ++ s ++ ", v0" ++ s ++ "\n" ++
        "ushl v17" ++ s ++ ", v17" ++ s ++ ", v0" ++ s ++ "\n" ++
        "bsl v20.16b, v2.16b, v3.16b\n" ++
        "bsl v21.16b, v2.16b, v3.16b\n" ++
        "eor v16.16b, v16.16b, v18.16b\n" ++
        "eor v17.16b, v17.16b, v19.16b\n" ++
        "eor v16.16b, v16.16b, v20.16b\n" ++
        "eor v17.16b, v17.16b, v21.16b\n" ++
        "stp q16, q17, [%[dst]], #32\n" ++
        "subs %[cnt], %[cnt], #1\n" ++
        "b.ne 1b\n";

    asm volatile (body
        : [prim] "+r" (prim),
          [sec] "+r" (sec),
          [dst] "+r" (dst),
          [cnt] "+r" (cnt),
        : [consts] "r" (&consts),
        : .{
          .v0 = true,
          .v1 = true,
          .v2 = true,
          .v3 = true,
          .v16 = true,
          .v17 = true,
          .v18 = true,
          .v19 = true,
          .v20 = true,
          .v21 = true,
          .nzcv = true,
          .memory = true,
        });
    return groups * step_elems;
}

/// 4-way unrolled AArch64 GPR Barrett `int_mult.split` kernel for `u64`/`i64`
/// (`base` not a power of two): hides `umulh` latency with independent pairs.
pub fn intMultSplitU64Asm(
    comptime signed: bool,
    nums_ptr: [*]const u64,
    prim_ptr: [*]u64,
    sec_ptr: [*]u64,
    n: usize,
    fd_mul: u64,
    base: u64,
    shift2: u6,
) usize {
    const groups = n >> 2;
    if (groups == 0) return 0;

    var nums = nums_ptr;
    var prim = prim_ptr;
    var sec = sec_ptr;
    var cnt: u64 = groups;
    const neg_base: u64 = 0 -% base;
    const sh2: u64 = shift2;

    const tog = if (signed)
        \\eor x10, x10, #0x8000000000000000
        \\eor x11, x11, #0x8000000000000000
        \\eor x12, x12, #0x8000000000000000
        \\eor x13, x13, #0x8000000000000000
        \\
    else
        "";

    const body =
        "1:\n" ++
        "ldp x10, x11, [%[nums]]\n" ++
        "ldp x12, x13, [%[nums], #16]\n" ++
        "add %[nums], %[nums], #32\n" ++
        tog ++
        "umulh x14, x10, %[mul]\n" ++
        "umulh x15, x11, %[mul]\n" ++
        "umulh x16, x12, %[mul]\n" ++
        "umulh x17, x13, %[mul]\n" ++
        "sub x19, x10, x14\n" ++
        "sub x20, x11, x15\n" ++
        "sub x21, x12, x16\n" ++
        "sub x22, x13, x17\n" ++
        "add x14, x14, x19, lsr #1\n" ++
        "add x15, x15, x20, lsr #1\n" ++
        "add x16, x16, x21, lsr #1\n" ++
        "add x17, x17, x22, lsr #1\n" ++
        "lsr x14, x14, %[sh2]\n" ++
        "lsr x15, x15, %[sh2]\n" ++
        "lsr x16, x16, %[sh2]\n" ++
        "lsr x17, x17, %[sh2]\n" ++
        "stp x14, x15, [%[prim]]\n" ++
        "stp x16, x17, [%[prim], #16]\n" ++
        "add %[prim], %[prim], #32\n" ++
        "madd x10, x14, %[neg_base], x10\n" ++
        "madd x11, x15, %[neg_base], x11\n" ++
        "madd x12, x16, %[neg_base], x12\n" ++
        "madd x13, x17, %[neg_base], x13\n" ++
        "stp x10, x11, [%[sec]]\n" ++
        "stp x12, x13, [%[sec], #16]\n" ++
        "add %[sec], %[sec], #32\n" ++
        "subs %[cnt], %[cnt], #1\n" ++
        "b.ne 1b\n";

    asm volatile (body
        : [nums] "+r" (nums),
          [prim] "+r" (prim),
          [sec] "+r" (sec),
          [cnt] "+r" (cnt),
        : [mul] "r" (fd_mul),
          [neg_base] "r" (neg_base),
          [sh2] "r" (sh2),
        : .{
          .x10 = true,
          .x11 = true,
          .x12 = true,
          .x13 = true,
          .x14 = true,
          .x15 = true,
          .x16 = true,
          .x17 = true,
          .x19 = true,
          .x20 = true,
          .x21 = true,
          .x22 = true,
          .nzcv = true,
          .memory = true,
        });
    return groups << 2;
}

/// 8-way concurrent binary-search kernel (`u16`/`u32`/`u64`) in pure AArch64 GPRs:
/// holds all 8 search values and 8 indices in registers across the entire search,
/// coalesces `u16` index stores into a single `stp`, and avoids stack spills.
pub fn tableBinarySearchU16Asm(
    comptime L: type,
    uppers: [*]const L,
    latents_ptr: [*]const L,
    dst_ptr: [*]u16,
    top_step: u32,
    n: usize,
) usize {
    comptime std.debug.assert(L == u16 or L == u32 or L == u64);
    const groups = n >> 3;
    if (groups == 0) return 0;

    var lat = latents_ptr;
    var dst = dst_ptr;
    var cnt: u64 = groups;
    var step: u64 = 0;
    const tstep: u64 = top_step;

    const vr = if (L == u64) "x" else "w";
    const ldr_op = switch (L) {
        u16 => "ldrh",
        u32 => "ldr",
        u64 => "ldr",
        else => unreachable,
    };
    const sh_s = switch (L) {
        u16 => "1",
        u32 => "2",
        u64 => "3",
        else => unreachable,
    };
    const tmp_r = if (L == u64) "x27" else "w27";

    comptime var body: []const u8 = "1:\n";
    body = body ++ switch (L) {
        u64 =>
            \\ldp x9, x10, [%[lat]]
            \\ldp x11, x12, [%[lat], #16]
            \\ldp x13, x14, [%[lat], #32]
            \\ldp x15, x16, [%[lat], #48]
            \\add %[lat], %[lat], #64
            \\
        ,
        u32 =>
            \\ldp w9, w10, [%[lat]]
            \\ldp w11, w12, [%[lat], #8]
            \\ldp w13, w14, [%[lat], #16]
            \\ldp w15, w16, [%[lat], #24]
            \\add %[lat], %[lat], #32
            \\
        ,
        u16 =>
            \\ldp x9, x13, [%[lat]], #16
            \\ubfx x10, x9, #16, #16
            \\ubfx x11, x9, #32, #16
            \\lsr x12, x9, #48
            \\uxth w9, w9
            \\ubfx x14, x13, #16, #16
            \\ubfx x15, x13, #32, #16
            \\lsr x16, x13, #48
            \\uxth w13, w13
            \\
        ,
        else => unreachable,
    };
    body = body ++
        \\mov x17, #0
        \\mov x19, #0
        \\mov x20, #0
        \\mov x21, #0
        \\mov x22, #0
        \\mov x23, #0
        \\mov x24, #0
        \\mov x25, #0
        \\mov %[step], %[tstep]
        \\2:
        \\
    ;
    inline for (.{ .{ "9", "17" }, .{ "10", "19" }, .{ "11", "20" }, .{ "12", "21" }, .{ "13", "22" }, .{ "14", "23" }, .{ "15", "24" }, .{ "16", "25" } }) |pair| {
        const v_reg = vr ++ pair[0];
        const i_reg = "x" ++ pair[1];
        body = body ++
            "add x26, %[step], " ++ i_reg ++ "\n" ++
            ldr_op ++ " " ++ tmp_r ++ ", [%[up], x26, lsl #" ++ sh_s ++ "]\n" ++
            "cmp " ++ v_reg ++ ", " ++ tmp_r ++ "\n" ++
            "csel " ++ i_reg ++ ", x26, " ++ i_reg ++ ", hi\n";
    }
    body = body ++
        \\lsr %[step], %[step], #1
        \\cbnz %[step], 2b
        \\bfi x17, x19, #16, #16
        \\bfi x17, x20, #32, #16
        \\bfi x17, x21, #48, #16
        \\bfi x22, x23, #16, #16
        \\bfi x22, x24, #32, #16
        \\bfi x22, x25, #48, #16
        \\stp x17, x22, [%[dst]], #16
        \\subs %[cnt], %[cnt], #1
        \\b.ne 1b
        \\
    ;

    asm volatile (body
        : [lat] "+r" (lat),
          [dst] "+r" (dst),
          [cnt] "+r" (cnt),
          [step] "+r" (step),
        : [up] "r" (uppers),
          [tstep] "r" (tstep),
        : .{
          .x9 = true,
          .x10 = true,
          .x11 = true,
          .x12 = true,
          .x13 = true,
          .x14 = true,
          .x15 = true,
          .x16 = true,
          .x17 = true,
          .x19 = true,
          .x20 = true,
          .x21 = true,
          .x22 = true,
          .x23 = true,
          .x24 = true,
          .x25 = true,
          .x26 = true,
          .x27 = true,
          .nzcv = true,
          .memory = true,
        });
    return groups << 3;
}

/// 2-way AArch64 scalar GPR `conv1` prediction batch kernel for `u32` (`order`
/// 1..8): eliminates LLVM's 96-op emulated NEON `i64` vector multiplies and pins
/// `weights`, `bias`, and `quant` in `x19..x27` using 64-bit `madd`.
pub fn conv1PredictBatchU32Asm(
    comptime ord: usize,
    weights: [*]const i64,
    bias: i64,
    quant: u6,
    rest_ptr: [*]const u32,
    out_ptr: [*]u32,
    n: usize,
) usize {
    comptime std.debug.assert(ord >= 1 and ord <= 8);
    @setEvalBranchQuota(50_000);
    const groups = n >> 1;
    if (groups == 0) return 0;

    var inp: [*]const u8 = @ptrCast(rest_ptr);
    var outp: [*]u8 = @ptrCast(out_ptr);
    var cnt: u64 = groups;
    const q_u64: u64 = quant;

    comptime var body: []const u8 = "";
    inline for (0..ord) |k| {
        const off = std.fmt.comptimePrint("{d}", .{k * 8});
        const wr = std.fmt.comptimePrint("x{d}", .{19 + k});
        body = body ++ "ldr " ++ wr ++ ", [%[w], #" ++ off ++ "]\n";
    }
    body = body ++
        \\1:
        \\mov x9, %[bias]
        \\mov x10, %[bias]
        \\
    ;
    // Load pair `(rest[i+k], rest[i+k+1])` with `w` zero-extending into `x`.
    inline for (0..ord) |k| {
        const wr = std.fmt.comptimePrint("x{d}", .{19 + k});
        const off = std.fmt.comptimePrint("{d}", .{k * 4});
        body = body ++
            "ldp w11, w12, [%[inp], #" ++ off ++ "]\n" ++
            "madd x9, x11, " ++ wr ++ ", x9\n" ++
            "madd x10, x12, " ++ wr ++ ", x10\n";
    }
    body = body ++
        \\cmp x9, #0
        \\csel x9, x9, xzr, gt
        \\cmp x10, #0
        \\csel x10, x10, xzr, gt
        \\asr x9, x9, %[q]
        \\asr x10, x10, %[q]
        \\stp w9, w10, [%[outp]], #8
        \\add %[inp], %[inp], #8
        \\subs %[cnt], %[cnt], #1
        \\b.ne 1b
        \\
    ;

    asm volatile (body
        : [inp] "+r" (inp),
          [outp] "+r" (outp),
          [cnt] "+r" (cnt),
        : [w] "r" (weights),
          [bias] "r" (bias),
          [q] "r" (q_u64),
        : .{
          .x9 = true,
          .x10 = true,
          .x11 = true,
          .x12 = true,
          .x19 = true,
          .x20 = ord >= 2,
          .x21 = ord >= 3,
          .x22 = ord >= 4,
          .x23 = ord >= 5,
          .x24 = ord >= 6,
          .x25 = ord >= 7,
          .x26 = ord >= 8,
          .nzcv = true,
          .memory = true,
        });
    return groups << 1;
}

/// Computes CRC-32C using simultaneous 4-way NEON `pmull`/`pmull2` (`0..2048` B)
/// and 4-way `crc32cx` (`2048..4096` B) per 4 KiB block (`128` B/iter dual-pipe),
/// plus `4x128`/`4x64` `crc32cx` + `pmull` combine and scalar tail.
/// `pmull_table`: `[k64, k32, k16]`;
/// `comb_consts`: `[k2048, k1536, k1024, k512, k384, k256, k128, k192, k64]`.
pub fn crc32cArmv8HybridAsm(
    initial: u32,
    bytes_ptr: [*]const u8,
    len: usize,
    pmull_table: *const [3][2]u64,
    comb_consts: *const [9]u64,
) u32 {
    var crc: u64 = initial;
    var p = bytes_ptr;
    var n = len;
    var t0: u64 = undefined;
    asm volatile (
        \\.arch_extension aes
        \\.arch_extension crc
        \\cmp %[n], #4096
        \\b.lo 3f
        \\ldp q16, q17, [%[kt]]         // k64, k32
        \\ldr q18, [%[kt], #32]         // k16
        \\ldp q24, q25, [%[kc]]         // [k2048, k1536], [k1024, k512]
        \\0:
        \\ldp q0, q1, [%[p]]
        \\ldp q2, q3, [%[p], #32]
        \\fmov s4, %[crc:w]
        \\eor v0.16b, v0.16b, v4.16b
        \\add x14, %[p], #2048
        \\add x15, x14, #512
        \\add x16, x15, #512
        \\add x17, x16, #512
        \\add %[p], %[p], #64
        \\mov w10, wzr
        \\mov w11, wzr
        \\mov w12, wzr
        \\mov w13, wzr
        \\ldp x9, %[t0], [x14], #16
        \\crc32cx w10, w10, x9
        \\crc32cx w10, w10, %[t0]
        \\ldp x9, %[t0], [x15], #16
        \\crc32cx w11, w11, x9
        \\crc32cx w11, w11, %[t0]
        \\ldp x9, %[t0], [x16], #16
        \\crc32cx w12, w12, x9
        \\crc32cx w12, w12, %[t0]
        \\ldp x9, %[t0], [x17], #16
        \\crc32cx w13, w13, x9
        \\crc32cx w13, w13, %[t0]
        \\mov w8, #31
        \\1:
        \\ldp q4, q5, [%[p]]
        \\ldp q6, q7, [%[p], #32]
        \\add %[p], %[p], #64
        \\pmull v20.1q, v0.1d, v16.1d
        \\pmull2 v0.1q, v0.2d, v16.2d
        \\pmull v21.1q, v1.1d, v16.1d
        \\pmull2 v1.1q, v1.2d, v16.2d
        \\ldp x9, %[t0], [x14], #16
        \\crc32cx w10, w10, x9
        \\crc32cx w10, w10, %[t0]
        \\pmull v22.1q, v2.1d, v16.1d
        \\pmull2 v2.1q, v2.2d, v16.2d
        \\pmull v23.1q, v3.1d, v16.1d
        \\pmull2 v3.1q, v3.2d, v16.2d
        \\ldp x9, %[t0], [x15], #16
        \\crc32cx w11, w11, x9
        \\crc32cx w11, w11, %[t0]
        \\eor v4.16b, v4.16b, v20.16b
        \\eor v5.16b, v5.16b, v21.16b
        \\eor v6.16b, v6.16b, v22.16b
        \\eor v7.16b, v7.16b, v23.16b
        \\ldp x9, %[t0], [x16], #16
        \\crc32cx w12, w12, x9
        \\crc32cx w12, w12, %[t0]
        \\eor v0.16b, v0.16b, v4.16b
        \\eor v1.16b, v1.16b, v5.16b
        \\eor v2.16b, v2.16b, v6.16b
        \\eor v3.16b, v3.16b, v7.16b
        \\ldp x9, %[t0], [x17], #16
        \\crc32cx w13, w13, x9
        \\crc32cx w13, w13, %[t0]
        \\subs w8, w8, #1
        \\b.ne 1b
        \\pmull v20.1q, v0.1d, v17.1d
        \\pmull2 v0.1q, v0.2d, v17.2d
        \\pmull v21.1q, v1.1d, v17.1d
        \\pmull2 v1.1q, v1.2d, v17.2d
        \\eor v2.16b, v2.16b, v20.16b
        \\eor v3.16b, v3.16b, v21.16b
        \\eor v2.16b, v2.16b, v0.16b
        \\eor v3.16b, v3.16b, v1.16b
        \\pmull v20.1q, v2.1d, v18.1d
        \\pmull2 v2.1q, v2.2d, v18.2d
        \\eor v3.16b, v3.16b, v20.16b
        \\eor v0.16b, v3.16b, v2.16b
        \\fmov x9, d0
        \\umov %[t0], v0.d[1]
        \\crc32cx %[crc:w], wzr, x9
        \\crc32cx %[crc:w], %[crc:w], %[t0]
        \\fmov d4, %[crc]
        \\mov v4.d[1], x10
        \\fmov d5, x11
        \\mov v5.d[1], x12
        \\pmull v6.1q, v4.1d, v24.1d
        \\pmull2 v4.1q, v4.2d, v24.2d
        \\pmull v7.1q, v5.1d, v25.1d
        \\pmull2 v5.1q, v5.2d, v25.2d
        \\eor v6.8b, v6.8b, v4.8b
        \\eor v7.8b, v7.8b, v5.8b
        \\eor v6.8b, v6.8b, v7.8b
        \\fmov x9, d6
        \\crc32cx %[crc:w], wzr, x9
        \\eor %[crc:w], %[crc:w], w13
        \\mov %[p], x17
        \\sub %[n], %[n], #4096
        \\cmp %[n], #4096
        \\b.hs 0b
        \\3:
        \\cmp %[n], #512
        \\b.lo 5f
        \\ldp d16, d17, [%[kc], #32]    // k384, k256
        \\ldr d18, [%[kc], #48]         // k128
        \\4:
        \\mov w10, wzr
        \\mov w11, wzr
        \\mov w12, wzr
        \\mov x13, xzr
        \\add x14, %[p], #128
        \\add x15, %[p], #256
        \\add x16, %[p], #384
        \\41:
        \\ldr x9, [%[p], x13]
        \\crc32cx %[crc:w], %[crc:w], x9
        \\ldr x9, [x14, x13]
        \\crc32cx w10, w10, x9
        \\ldr x9, [x15, x13]
        \\crc32cx w11, w11, x9
        \\ldr x9, [x16, x13]
        \\crc32cx w12, w12, x9
        \\add x13, x13, #8
        \\cmp x13, #128
        \\b.lo 41b
        \\fmov d0, %[crc]
        \\fmov d1, x10
        \\fmov d2, x11
        \\pmull v0.1q, v0.1d, v16.1d
        \\pmull v1.1q, v1.1d, v17.1d
        \\pmull v2.1q, v2.1d, v18.1d
        \\eor v0.8b, v0.8b, v1.8b
        \\eor v0.8b, v0.8b, v2.8b
        \\fmov x9, d0
        \\crc32cx %[crc:w], wzr, x9
        \\eor %[crc:w], %[crc:w], w12
        \\add %[p], %[p], #512
        \\sub %[n], %[n], #512
        \\cmp %[n], #512
        \\b.hs 4b
        \\5:
        \\cmp %[n], #256
        \\b.lo 6f
        \\mov w10, wzr
        \\mov w11, wzr
        \\mov w12, wzr
        \\mov x13, xzr
        \\add x14, %[p], #64
        \\add x15, %[p], #128
        \\add x16, %[p], #192
        \\51:
        \\ldr x9, [%[p], x13]
        \\crc32cx %[crc:w], %[crc:w], x9
        \\ldr x9, [x14, x13]
        \\crc32cx w10, w10, x9
        \\ldr x9, [x15, x13]
        \\crc32cx w11, w11, x9
        \\ldr x9, [x16, x13]
        \\crc32cx w12, w12, x9
        \\add x13, x13, #8
        \\cmp x13, #64
        \\b.lo 51b
        \\ldr d16, [%[kc], #56]        // k192
        \\ldr d17, [%[kc], #48]        // k128
        \\ldr d18, [%[kc], #64]        // k64
        \\fmov d0, %[crc]
        \\fmov d1, x10
        \\fmov d2, x11
        \\pmull v0.1q, v0.1d, v16.1d
        \\pmull v1.1q, v1.1d, v17.1d
        \\pmull v2.1q, v2.1d, v18.1d
        \\eor v0.8b, v0.8b, v1.8b
        \\eor v0.8b, v0.8b, v2.8b
        \\fmov x9, d0
        \\crc32cx %[crc:w], wzr, x9
        \\eor %[crc:w], %[crc:w], w12
        \\add %[p], %[p], #256
        \\sub %[n], %[n], #256
        \\6:
        \\cmp %[n], #8
        \\b.lo 7f
        \\61:
        \\ldr x9, [%[p]], #8
        \\sub %[n], %[n], #8
        \\crc32cx %[crc:w], %[crc:w], x9
        \\cmp %[n], #8
        \\b.hs 61b
        \\7:
        \\tbz %[n], #2, 8f
        \\ldr w9, [%[p]], #4
        \\crc32cw %[crc:w], %[crc:w], w9
        \\8:
        \\tbz %[n], #1, 9f
        \\ldrh w9, [%[p]], #2
        \\crc32ch %[crc:w], %[crc:w], w9
        \\9:
        \\tbz %[n], #0, 99f
        \\ldrb w9, [%[p]]
        \\crc32cb %[crc:w], %[crc:w], w9
        \\99:
        : [crc] "+r" (crc),
          [p] "+r" (p),
          [n] "+r" (n),
          [t0] "=&r" (t0),
        : [kt] "r" (pmull_table),
          [kc] "r" (comb_consts),
        : .{
          .x8 = true,
          .x9 = true,
          .x10 = true,
          .x11 = true,
          .x12 = true,
          .x13 = true,
          .x14 = true,
          .x15 = true,
          .x16 = true,
          .x17 = true,
          .v0 = true,
          .v1 = true,
          .v2 = true,
          .v3 = true,
          .v4 = true,
          .v5 = true,
          .v6 = true,
          .v7 = true,
          .v16 = true,
          .v17 = true,
          .v18 = true,
          .v20 = true,
          .v21 = true,
          .v22 = true,
          .v23 = true,
          .v24 = true,
          .v25 = true,
          .nzcv = true,
          .memory = true,
        });
    return @truncate(crc);
}
