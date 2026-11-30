//! The processor levels that the tool and the C libraries carry a copy of
//! the codec for. `build.zig` builds one copy per level from the same
//! sources, each for the level's processor model; `cpu.zig` finds at run
//! time the highest level the processor can execute.
//!
//! Plain data, shared by the build script and the library.

const std = @import("std");

pub const Level = struct {
    /// The processor model in Zig's terms, as `-Dcpu` names it.
    model: []const u8,
    /// The features the model has beyond the first level's that compiled
    /// code may use: the processor must have every one of them.
    required: []const []const u8,
    /// The model's other features beyond the first level's: they tune code
    /// generation or concern the operating system, and programs do not
    /// execute them. A test checks that `required` and `ignored` together
    /// are exactly what the model adds, so that a new version of Zig that
    /// changes a model stops the build instead of the program.
    ignored: []const []const u8 = &.{},
};

/// The levels for `arch`, lowest first; the first runs on every processor
/// of the architecture. Empty where there is a single copy.
pub fn levels(arch: std.Target.Cpu.Arch) []const Level {
    return switch (arch) {
        .x86_64 => &x86_64,
        .aarch64 => &aarch64,
        else => &.{},
    };
}

const x86_64_v3_required = [_][]const u8{
    "avx",   "avx2",  "bmi",    "bmi2", "crc32", "cx16",   "f16c",   "fma",
    "lzcnt", "movbe", "popcnt", "sahf", "sse3",  "sse4_1", "sse4_2", "ssse3",
    "xsave",
};
const x86_64_v3_ignored = [_][]const u8{
    "allow_light_256_bit", "false_deps_lzcnt_tzcnt", "false_deps_popcnt",               "fast_15bytenop",
    "fast_scalar_fsqrt",   "fast_shld_rotate",       "fast_variable_crosslane_shuffle", "fast_variable_perlane_shuffle",
};

const x86_64 = [_]Level{
    .{ .model = "x86_64", .required = &.{} },
    // AVX2: the gathers and the vector paths of the codec.
    .{ .model = "x86_64_v3", .required = &x86_64_v3_required, .ignored = &x86_64_v3_ignored },
    // AVX-512: wider and masked vectors where the compiler finds use for
    // them. Checked under an emulator only: no machine with AVX-512 was
    // at hand to measure it on.
    .{
        .model = "x86_64_v4",
        .required = &(x86_64_v3_required ++ [_][]const u8{ "avx512bw", "avx512cd", "avx512dq", "avx512f", "avx512vl" }),
        .ignored = &.{
            "allow_light_256_bit", "false_deps_popcnt", "fast_15bytenop",                  "fast_gather",
            "fast_scalar_fsqrt",   "fast_shld_rotate",  "fast_variable_crosslane_shuffle", "fast_variable_perlane_shuffle",
            "fast_vector_fsqrt",   "prefer_256_bit",
        },
    },
};

const aarch64 = [_]Level{
    .{ .model = "generic", .required = &.{} },
    // Armv8.2 cores from the Neoverse N1 on (Graviton 2, Ampere Altra,
    // Cortex-A76 and later). A build for the cores of the AArch64 machine
    // of `docs/benchmarks.md` is 1 to 2 % faster than this one there, the
    // generic one 10 % slower.
    .{
        .model = "neoverse_n1",
        .required = &.{ "aes", "crc", "dotprod", "fullfp16", "lse", "rcpc", "rdm", "sha2" },
        .ignored = &.{
            "addr_lsl_slow_14", "alu_lsl_fast", "ccpp",    "contextidr_el2",               "el2vmsa", "el3", "lor",
            "pan",              "pan_rwv",      "perfmon", "predictable_select_expensive", "ras",     "spe", "ssbs",
            "uaops",            "v8_1a",        "v8_2a",   "v8a",                          "vh",
        },
    },
};

fn featureSet(arch: std.Target.Cpu.Arch, model: []const u8) std.Target.Cpu.Feature.Set {
    var set = (arch.parseCpuModel(model) orelse unreachable).features;
    set.populateDependencies(arch.allFeaturesList());
    return set;
}

test "the required and ignored features of every level are exactly what its model adds" {
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const all = levels(arch);
        const base = featureSet(arch, all[0].model);
        for (all[1..]) |level| {
            const added = featureSet(arch, level.model);
            for (arch.allFeaturesList(), 0..) |feature, i| {
                const index: std.Target.Cpu.Feature.Set.Index = @intCast(i);
                const is_added = added.isEnabled(index) and !base.isEnabled(index);
                var listed = false;
                for ([_][]const []const u8{ level.required, level.ignored }) |names| {
                    for (names) |name| listed = listed or std.mem.eql(u8, name, feature.name);
                }
                std.testing.expectEqual(is_added, listed) catch |err| {
                    std.debug.print("{s}: feature {s} added {}, listed {}\n", .{ level.model, feature.name, is_added, listed });
                    return err;
                };
            }
        }
    }
}
