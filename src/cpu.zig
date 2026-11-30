//! What the processor the program runs on can execute: the highest of the
//! levels of `cpu_levels.zig` it supports, and whether its gathers are worth
//! using.
//!
//! x86-64 is asked with CPUID, and the operating system with XGETBV whether
//! it saves the vector registers a level needs. AArch64 is asked through
//! the ID registers, which Linux lets programs read; on other systems only
//! the first level is used.

const std = @import("std");
const builtin = @import("builtin");
const cpu_levels = @import("cpu_levels.zig");

pub const Level = cpu_levels.Level;

/// The levels of the architecture this is compiled for; empty where there
/// is a single copy.
pub const levels = cpu_levels.levels(builtin.cpu.arch);

/// The index in `levels` of the highest level this processor supports.
/// Found on the first call and kept; any thread may call it.
pub fn best() usize {
    const State = struct {
        // 0: not yet found; otherwise the index plus one.
        var found: std.atomic.Value(usize) = .init(0);
    };
    const known = State.found.load(.monotonic);
    if (known != 0) return known - 1;
    var index: usize = 0;
    for (levels, 0..) |level, i| {
        if (i > 0 and supports(level)) index = i;
    }
    State.found.store(index + 1, .monotonic);
    return index;
}

/// The index in `levels` of the level whose model is named `model`, if this
/// processor supports it.
pub fn find(model: []const u8) ?usize {
    for (levels, 0..) |level, i| {
        if (std.mem.eql(u8, level.model, model)) return if (i == 0 or supports(level)) i else null;
    }
    return null;
}

/// Whether this processor has every feature `level` requires.
pub fn supports(level: Level) bool {
    return switch (builtin.cpu.arch) {
        .x86_64 => x86.supports(level.required),
        .aarch64 => aarch64.supports(level.required),
        else => level.required.len == 0,
    };
}

/// Whether gathers (AVX2 `vpgatherdd` and `vpgatherdq`) are faster than
/// loads one by one on this processor. They are on Intel cores from Skylake
/// on and on AMD from Zen 3 on. They are not on Haswell and Broadwell, on
/// Zen 1 and 2, nor on processors made of efficiency cores only, where 64-bit
/// gathers were measured 25 to 75 % slower (`docs/benchmarks.md`). A
/// processor with both kinds of cores gains more on the performance cores
/// than it loses on the others.
pub fn gathersAreFast() bool {
    if (builtin.cpu.arch != .x86_64) return false;
    const id = x86.identify();
    return switch (id.vendor) {
        .intel => !(id.family == 6 and (isIn(id.model, &x86.haswell_broadwell) or isIn(id.model, &x86.efficiency_only))),
        .amd => id.family >= 0x19,
        .other => false,
    };
}

/// Whether this x86-64 processor is a hybrid (P-core + E-core) design where
/// 64-bit gathers are fast on P-cores but slow on E-cores.
pub fn isHybrid() bool {
    if (builtin.cpu.arch != .x86_64) return false;
    return x86.has(.{ .leaf = 7, .register = .edx, .bit = 15 });
}

/// Whether the core currently executing this thread is an Intel Atom /
/// efficiency core (CPUID leaf 0x1A EAX[31:24] == 0x20).
pub fn currentCoreIsEfficiency() bool {
    if (builtin.cpu.arch != .x86_64) return false;
    if (x86.cpuid(0, 0).eax < 0x1A) return false;
    const core_type = x86.cpuid(0x1A, 0).eax >> 24;
    return core_type == 0x20;
}

/// Whether the host CPU supports x86 PCLMULQDQ (`CPUID leaf 1 ECX[1]`).
pub fn hasPclmul() bool {
    if (builtin.cpu.arch != .x86_64) return false;
    if (comptime std.Target.x86.featureSetHas(builtin.cpu.features, .pclmul)) return true;
    return (x86.runtimeCryptoMask() & x86.mask_pclmul) != 0;
}

/// Whether the host CPU and OS support VPCLMULQDQ over AVX2 (`CPUID leaf 7 ECX[10]` + XSAVE YMM).
pub fn hasVpclmulqdq() bool {
    if (builtin.cpu.arch != .x86_64) return false;
    if (comptime std.Target.x86.featureSetHas(builtin.cpu.features, .vpclmulqdq)) return true;
    return (x86.runtimeCryptoMask() & x86.mask_vpclmul) != 0;
}

/// Whether the AArch64 host supports `pmull`/`pmull2` (`ID_AA64ISAR0_EL1.AES >= 2`).
pub fn hasArmPmull() bool {
    if (builtin.cpu.arch != .aarch64) return false;
    return (aarch64.runtimeCryptoMask() & aarch64.mask_pmull) != 0;
}

/// Whether the AArch64 host and OS support SVE2.
pub fn hasArmSve2() bool {
    if (builtin.cpu.arch != .aarch64) return false;
    return (aarch64.runtimeCryptoMask() & aarch64.mask_sve2) != 0;
}

fn isIn(value: u32, list: []const u32) bool {
    return std.mem.indexOfScalar(u32, list, value) != null;
}

const x86 = struct {
    const Register = enum { eax, ebx, ecx, edx };

    /// Where CPUID reports a feature.
    const Bit = struct { leaf: u32, register: Register, bit: u5 };

    const Registers = struct { eax: u32, ebx: u32, ecx: u32, edx: u32 };

    /// Intel family 6 models of Haswell and Broadwell, whose gathers are
    /// microcoded.
    const haswell_broadwell = [_]u32{ 0x3c, 0x3f, 0x45, 0x46, 0x3d, 0x47, 0x4f, 0x56 };
    /// Intel family 6 models made of efficiency cores only: Alder Lake-N,
    /// Sierra Forest, Grand Ridge, Clearwater Forest.
    const efficiency_only = [_]u32{ 0x96, 0x9c, 0xbe, 0xaf, 0xb6, 0xdd };

    fn cpuid(leaf: u32, subleaf: u32) Registers {
        var eax: u32 = undefined;
        var ebx: u32 = undefined;
        var ecx: u32 = undefined;
        var edx: u32 = undefined;
        asm volatile ("cpuid"
            : [eax] "={eax}" (eax),
              [ebx] "={ebx}" (ebx),
              [ecx] "={ecx}" (ecx),
              [edx] "={edx}" (edx),
            : [leaf] "{eax}" (leaf),
              [subleaf] "{ecx}" (subleaf),
        );
        return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
    }

    /// The state components the operating system saves (XCR0).
    fn savedState() u32 {
        var eax: u32 = undefined;
        var edx: u32 = undefined;
        asm volatile ("xgetbv"
            : [eax] "={eax}" (eax),
              [edx] "={edx}" (edx),
            : [index] "{ecx}" (@as(u32, 0)),
        );
        return eax;
    }

    fn bitOf(name: []const u8) Bit {
        const table = .{
            .{ "sse3", Bit{ .leaf = 1, .register = .ecx, .bit = 0 } },
            .{ "ssse3", Bit{ .leaf = 1, .register = .ecx, .bit = 9 } },
            .{ "fma", Bit{ .leaf = 1, .register = .ecx, .bit = 12 } },
            .{ "cx16", Bit{ .leaf = 1, .register = .ecx, .bit = 13 } },
            .{ "sse4_1", Bit{ .leaf = 1, .register = .ecx, .bit = 19 } },
            .{ "sse4_2", Bit{ .leaf = 1, .register = .ecx, .bit = 20 } },
            // The CRC-32 instruction came with SSE 4.2.
            .{ "crc32", Bit{ .leaf = 1, .register = .ecx, .bit = 20 } },
            .{ "movbe", Bit{ .leaf = 1, .register = .ecx, .bit = 22 } },
            .{ "popcnt", Bit{ .leaf = 1, .register = .ecx, .bit = 23 } },
            .{ "xsave", Bit{ .leaf = 1, .register = .ecx, .bit = 26 } },
            .{ "avx", Bit{ .leaf = 1, .register = .ecx, .bit = 28 } },
            .{ "f16c", Bit{ .leaf = 1, .register = .ecx, .bit = 29 } },
            .{ "bmi", Bit{ .leaf = 7, .register = .ebx, .bit = 3 } },
            .{ "avx2", Bit{ .leaf = 7, .register = .ebx, .bit = 5 } },
            .{ "bmi2", Bit{ .leaf = 7, .register = .ebx, .bit = 8 } },
            .{ "avx512f", Bit{ .leaf = 7, .register = .ebx, .bit = 16 } },
            .{ "avx512dq", Bit{ .leaf = 7, .register = .ebx, .bit = 17 } },
            .{ "avx512cd", Bit{ .leaf = 7, .register = .ebx, .bit = 28 } },
            .{ "avx512bw", Bit{ .leaf = 7, .register = .ebx, .bit = 30 } },
            .{ "avx512vl", Bit{ .leaf = 7, .register = .ebx, .bit = 31 } },
            .{ "sahf", Bit{ .leaf = 0x8000_0001, .register = .ecx, .bit = 0 } },
            .{ "lzcnt", Bit{ .leaf = 0x8000_0001, .register = .ecx, .bit = 5 } },
        };
        inline for (table) |entry| {
            if (std.mem.eql(u8, entry[0], name)) return entry[1];
        }
        unreachable; // a feature of `cpu_levels.zig` without its bit
    }

    fn has(bit: Bit) bool {
        const max_leaf = cpuid(bit.leaf & 0x8000_0000, 0).eax;
        if (bit.leaf > max_leaf) return false;
        const registers = cpuid(bit.leaf, 0);
        const value = switch (bit.register) {
            .eax => registers.eax,
            .ebx => registers.ebx,
            .ecx => registers.ecx,
            .edx => registers.edx,
        };
        return (value >> bit.bit) & 1 == 1;
    }

    fn supports(required: []const []const u8) bool {
        var needs_vectors = false;
        var needs_avx512 = false;
        for (required) |name| {
            if (!has(bitOf(name))) return false;
            needs_vectors = needs_vectors or std.mem.startsWith(u8, name, "avx");
            needs_avx512 = needs_avx512 or std.mem.startsWith(u8, name, "avx512");
        }
        if (!needs_vectors) return true;
        // The system must save the vector registers: XMM and YMM (bits 1
        // and 2), and for AVX-512 the masks and the upper registers (5 to 7).
        const osxsave: Bit = .{ .leaf = 1, .register = .ecx, .bit = 27 };
        if (!has(osxsave)) return false;
        const wanted: u32 = if (needs_avx512) 0xe6 else 0x06;
        return savedState() & wanted == wanted;
    }

    const mask_probed: u8 = 1;
    const mask_pclmul: u8 = 2;
    const mask_vpclmul: u8 = 4;
    var crypto_cache: std.atomic.Value(u8) = .init(0);

    fn runtimeCryptoMask() u8 {
        const cached = crypto_cache.load(.monotonic);
        if (cached != 0) return cached;
        var m: u8 = mask_probed;
        if (has(.{ .leaf = 1, .register = .ecx, .bit = 1 })) {
            m |= mask_pclmul;
            const osxsave = has(.{ .leaf = 1, .register = .ecx, .bit = 27 });
            const has_avx2 = has(.{ .leaf = 7, .register = .ebx, .bit = 5 });
            const has_vpcl = has(.{ .leaf = 7, .register = .ecx, .bit = 10 });
            if (osxsave and has_avx2 and has_vpcl and (savedState() & 0x06) == 0x06) {
                m |= mask_vpclmul;
            }
        }
        crypto_cache.store(m, .monotonic);
        return m;
    }

    const Vendor = enum { intel, amd, other };

    fn identify() struct { vendor: Vendor, family: u32, model: u32 } {
        const vendor_regs = cpuid(0, 0);
        var name: [12]u8 = undefined;
        std.mem.writeInt(u32, name[0..4], vendor_regs.ebx, .little);
        std.mem.writeInt(u32, name[4..8], vendor_regs.edx, .little);
        std.mem.writeInt(u32, name[8..12], vendor_regs.ecx, .little);
        const vendor: Vendor = if (std.mem.eql(u8, &name, "GenuineIntel")) .intel else if (std.mem.eql(u8, &name, "AuthenticAMD")) .amd else .other;
        const signature = cpuid(1, 0).eax;
        const base_family = (signature >> 8) & 0xf;
        const family = if (base_family == 0xf) base_family + ((signature >> 20) & 0xff) else base_family;
        const base_model = (signature >> 4) & 0xf;
        const model = if (base_family == 6 or base_family == 0xf) base_model | (((signature >> 16) & 0xf) << 4) else base_model;
        return .{ .vendor = vendor, .family = family, .model = model };
    }
};

const aarch64 = struct {
    const DetectedCpu = @typeInfo(@TypeOf(std.zig.system.linux.detectNativeCpuAndFeatures(std.Io.failing))).optional.child;

    const mask_probed: u8 = 1;
    const mask_pmull: u8 = 2;
    const mask_sve2: u8 = 4;
    var crypto_cache: std.atomic.Value(u8) = .init(0);

    fn runtimeCryptoMask() u8 {
        const cached = crypto_cache.load(.monotonic);
        if (cached != 0) return cached;
        var m: u8 = mask_probed;
        if (builtin.os.tag == .linux) {
            // Linux exposes ID_AA64ISAR0_EL1 safely in EL0 (`FEAT_PMULL` => bits [7:4] >= 2).
            const isar0 = if (builtin.zig_backend == .stage2_llvm) asm ("mrs %[ret], ID_AA64ISAR0_EL1"
                : [ret] "=r" (-> u64),
            ) else 0;
            if (((isar0 >> 4) & 0xf) >= 2) m |= mask_pmull;
            // AT_HWCAP2 (26): bit 1 = HWCAP2_SVE2 when kernel + hardware enable SVE2.
            const hwcap2 = std.os.linux.getauxval(std.elf.AT.HWCAP2);
            if ((hwcap2 & (1 << 1)) != 0) m |= mask_sve2;
        } else if (comptime std.Target.aarch64.featureSetHas(builtin.cpu.features, .aes)) {
            m |= mask_pmull;
        }
        crypto_cache.store(m, .monotonic);
        return m;
    }

    var init_state: std.atomic.Value(u8) = .init(0);
    var cached_cpu: DetectedCpu = undefined;

    fn getDetected() ?*const DetectedCpu {
        while (true) {
            switch (init_state.load(.acquire)) {
                0 => {
                    if (init_state.cmpxchgWeak(0, 1, .acq_rel, .acquire) == null) {
                        if (std.zig.system.linux.detectNativeCpuAndFeatures(std.Io.failing)) |cpu| {
                            cached_cpu = cpu;
                            init_state.store(3, .release);
                            return &cached_cpu;
                        } else {
                            init_state.store(2, .release);
                            return null;
                        }
                    }
                },
                1 => std.atomic.spinLoopHint(),
                2 => return null,
                3 => return &cached_cpu,
                else => unreachable,
            }
        }
    }

    fn supports(required: []const []const u8) bool {
        if (required.len == 0) return true;
        // Linux lets programs read the ID registers; elsewhere only the
        // first level is used.
        if (builtin.os.tag != .linux) return false;
        // The detection of AArch64 does no input or output.
        const detected = getDetected() orelse return false;
        for (required) |name| {
            const feature = std.meta.stringToEnum(std.Target.aarch64.Feature, name) orelse unreachable;
            if (!detected.features.isEnabled(@backingInt(feature))) return false;
        }
        return true;
    }
};

test "the first level is always supported and the best is one of the levels" {
    if (levels.len == 0) return error.SkipZigTest;
    try std.testing.expect(supports(levels[0]));
    try std.testing.expect(best() < levels.len);
    try std.testing.expectEqual(best(), best());
    try std.testing.expectEqual(@as(?usize, 0), find(levels[0].model));
    try std.testing.expectEqual(@as(?usize, null), find("no_such_model"));
    // The level this test is compiled for runs here, so the processor
    // supports it, and the best level is at least as high.
    for (levels, 0..) |level, i| {
        if (std.mem.eql(u8, level.model, builtin.cpu.model.name)) try std.testing.expect(best() >= i);
    }
}

test "every feature a level requires can be asked for" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    for (levels) |level| {
        for (level.required) |name| _ = x86.bitOf(name);
    }
}
