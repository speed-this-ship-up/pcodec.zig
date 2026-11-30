const std = @import("std");
const builtin = @import("builtin");
const cpu_levels = @import("src/cpu_levels.zig");

// The project builds with the Zig 0.17 release line only. `build.zig.zon`'s
// `.minimum_zig_version` is not enforced for the root package, so the check
// lives here and fails with an actionable message instead of stdlib errors.
const supported_zig_version = "0.17.1";

comptime {
    const supported = std.SemanticVersion.parse(supported_zig_version) catch unreachable;
    const found = builtin.zig_version;
    if (found.major != supported.major or found.minor != supported.minor or found.order(supported) == .lt) {
        @compileError("pcodec requires Zig " ++ supported_zig_version ++ " (the 0.17 release line), found " ++
            builtin.zig_version_string);
    }
}

/// On an x86-64 host the default target is the x86-64-v3 level (AVX2, BMI2,
/// LZCNT): the SIMD and assembly paths are selected at compile time from the
/// target features. `-Dcpu=` and `-Dtarget=` override it; other architectures
/// build the portable paths. The tool and the C libraries are built for
/// every level of `src/cpu_levels.zig` instead, unless `-Dcpu` is given.
fn defaultTargetQuery() std.Target.Query {
    if (builtin.cpu.arch != .x86_64) return .{};
    return .{ .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 } };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = defaultTargetQuery() });
    const optimize = b.standardOptimizeOption(.{});
    const test_filters = b.option([]const []const u8, "test-filter", "Run only tests whose name contains this") orelse &.{};
    const gather = b.option(bool, "gather", "Use AVX2 gathers (true) or not (false); by default where the processor has fast ones");
    // The assembly paths need the LLVM backend; without it the library
    // falls back to its portable paths, which this option lets one test.
    const use_llvm = b.option(bool, "llvm", "Build with the LLVM backend (default: true); without it the assembly paths are left out") orelse true;
    // An input that `tools/fuzz.sh` saved from a failing run, replayed by
    // every fuzz test before anything else.
    const fuzz_input = b.option([]const u8, "fuzz-input", "Run the fuzz tests on this input first (one that tools/fuzz.sh saved)");
    const test_threads = b.option(bool, "test-threads", "Include the tests that start threads (default: true); false for an emulator that cannot follow them") orelse true;
    // Refused before anything is compiled: on a Jetson AGX Thor the aarch64
    // backend of Zig 0.17.1 took over 100 GB compiling this library, until
    // the kernel killed it for want of memory.
    if (!use_llvm and target.result.cpu.arch.isAARCH64()) {
        std.process.fatal("-Dllvm=false is refused for aarch64: the aarch64 backend of Zig " ++ supported_zig_version ++
            " runs out of memory compiling pcodec", .{});
    }
    const options = buildOptions(b, gather, true);
    // The tool and the C libraries carry a copy of the codec for each
    // processor level and choose one at run time, unless `-Dcpu` names the
    // processor. The copies need the LLVM backend.
    const copies = b.option(bool, "copies", "Build the tool and the C libraries with a copy of the codec for each processor level (default: unless -Dcpu is given)") orelse
        (b.user_input_options.get("cpu") == null);
    const levels: []const cpu_levels.Level = if (copies and use_llvm) levelsOf(target.result) else &.{};
    // One module for all copies: a file belongs to one module of a program.
    const copy_options = buildOptions(b, gather, false).createModule();

    const lib_mod = b.addModule("pcodec", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_mod.addOptions("build_options", options);

    // ── command-line tool ──────────────────────────────────────────────────
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_mod.addImport("pcodec", lib_mod);
    const cli_root = if (levels.len == 0) cli_mod else dispatchModule(b, "src/dispatch/cli.zig", target, optimize, levels, addCopies(b, target, optimize, levels, copy_options, .cli));
    const cli = b.addExecutable(.{ .name = "pcodec", .root_module = cli_root, .use_llvm = use_llvm });
    b.installArtifact(cli);
    // The tool alone, for the builds of other platforms (`tools/cross-test.sh`).
    const cli_step = b.step("cli", "Build and install the command-line tool only");
    cli_step.dependOn(&b.addInstallArtifact(cli, .{}).step);

    // ── C libraries ────────────────────────────────────────────────────────
    const c_root = if (levels.len == 0) cModule(b, target, optimize, options) else dispatchModule(b, "src/dispatch/c.zig", target, optimize, levels, addCopies(b, target, optimize, levels, copy_options, .c_api));
    // The library's threads are the C library's own, so that the program's
    // C library knows them (thread-local storage, signal handlers).
    c_root.link_libc = true;
    const static_lib = addCLibrary(b, .static, c_root, use_llvm);
    const shared_lib = addCLibrary(b, .dynamic, c_root, use_llvm);
    static_lib.installHeader(b.path("include/pcodec.h"), "pcodec.h");
    b.installArtifact(static_lib);
    b.installArtifact(shared_lib);

    // ── benchmark and dataset tool ─────────────────────────────────────────
    const cli_args_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/args.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_args_mod.addImport("pcodec", lib_mod);
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_mod.addImport("pcodec", lib_mod);
    bench_mod.addImport("cli_args", cli_args_mod);
    const bench = b.addExecutable(.{ .name = "pcodec-bench", .root_module = bench_mod, .use_llvm = use_llvm });
    b.installArtifact(bench);
    const run_bench = b.addRunArtifact(bench);
    run_bench.addArg("run");
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run the benchmarks on the synthetic datasets (build with -Doptimize=ReleaseFast)");
    bench_step.dependOn(&run_bench.step);

    // ── micro-benchmarks of the hot kernels ────────────────────────────────
    const micro_mod = b.createModule(.{
        .root_source_file = b.path("src/micro_bench.zig"),
        .target = target,
        .optimize = optimize,
    });
    micro_mod.addOptions("build_options", options);
    const micro = b.addExecutable(.{ .name = "pcodec-micro", .root_module = micro_mod, .use_llvm = use_llvm });
    b.installArtifact(micro);
    const run_micro = b.addRunArtifact(micro);
    run_micro.addPassthruArgs();
    const micro_step = b.step("micro", "Run the micro-benchmarks of the hot kernels (build with -Doptimize=ReleaseFast)");
    micro_step.dependOn(&run_micro.step);

    // ── unit tests ─────────────────────────────────────────────────────────
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/test-root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const test_options = buildOptions(b, gather, true);
    test_options.addOption(bool, "test_threads", test_threads);
    test_mod.addOptions("build_options", test_options);
    addCompatFixtures(b, test_mod);
    // The numbering of `pcodec_reason`, which a test holds against the
    // reasons of the library.
    test_mod.addAnonymousImport("pcodec_h", .{ .root_source_file = b.path("include/pcodec.h") });
    addFuzzInput(b, test_mod, fuzz_input);
    const unit_tests = b.addTest(.{
        .name = "test-pcodec",
        .root_module = test_mod,
        .filters = test_filters,
        .use_llvm = use_llvm,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    // A test that needs a real file makes `.zig-cache/tmp` where it runs:
    // inside the cache then, not in the root of the repository.
    run_unit_tests.setCwd(.cache_root);
    const cli_tests = b.addTest(.{ .name = "test-pcodec-cli", .root_module = cli_mod, .filters = test_filters, .use_llvm = use_llvm });
    const run_cli_tests = b.addRunArtifact(cli_tests);

    // A C program built against the header and linked with the static
    // library: the layout and numbering the header promises.
    const c_test_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    c_test_mod.addCSourceFile(.{ .file = b.path("src/test-c_api.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Wpedantic", "-Werror" } });
    c_test_mod.addIncludePath(b.path("include"));
    c_test_mod.linkLibrary(static_lib);
    const c_test = b.addExecutable(.{ .name = "test-pcodec-c", .root_module = c_test_mod, .use_llvm = use_llvm });
    const run_c_test = b.addRunArtifact(c_test);
    run_c_test.expectStdOutEqual("C interface: ok\n");

    // The threaded code under ThreadSanitizer: a data race fails the run.
    const race_mod = b.createModule(.{
        .root_source_file = b.path("src/test-root.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = true,
    });
    race_mod.addOptions("build_options", test_options);
    addCompatFixtures(b, race_mod);
    race_mod.addAnonymousImport("pcodec_h", .{ .root_source_file = b.path("include/pcodec.h") });
    addFuzzInput(b, race_mod, null);
    const race_tests = b.addTest(.{
        .name = "test-race",
        .root_module = race_mod,
        .filters = &.{ "test-parallel", "test-chunk_index", "test-decisions", "test-c_api" },
        .use_llvm = use_llvm,
    });
    const run_race_tests = b.addRunArtifact(race_tests);
    run_race_tests.setCwd(.cache_root);
    const race_step = b.step("test-race", "Run the tests of the threaded code under ThreadSanitizer");
    race_step.dependOn(&run_race_tests.step);

    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_cli_tests.step);
    test_step.dependOn(&run_c_test.step);
    const test_c_step = b.step("test-pcodec-c", "Run the C program that checks the header against the library");
    test_c_step.dependOn(&run_c_test.step);
    const test_lib_step = b.step("test-pcodec", "Run the tests of the library");
    test_lib_step.dependOn(&run_unit_tests.step);
    // For a target this machine cannot run, such as `-Dcpu=x86_64_v4`
    // under an emulator (`tools/sde-test.sh`).
    const install_tests = b.addInstallArtifact(unit_tests, .{});
    const install_tests_step = b.step("test-pcodec-bin", "Install the tests of the library into the prefix without running them");
    install_tests_step.dependOn(&install_tests.step);
    const test_cli_step = b.step("test-pcodec-cli", "Run the tests of the command-line tool");
    test_cli_step.dependOn(&run_cli_tests.step);
}

/// The library behind `include/pcodec.h`, as an archive or a shared object.
fn addCLibrary(b: *std.Build, linkage: std.builtin.LinkMode, root: *std.Build.Module, use_llvm: bool) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = "pcodec",
        .linkage = linkage,
        .root_module = root,
        .version = .{ .major = 0, .minor = 1, .patch = 0 },
        .use_llvm = use_llvm,
    });
    // The shared object carries Zig's runtime helpers inside, unexported. The
    // archive must not: they are weak definitions of `cos`, `exp`, `memcpy`
    // and some 460 more, and a linker takes them from an archive before it
    // looks in libm and libc, so the host program's own calls would land in
    // them. The archive defines the `pcodec_*` functions and nothing else,
    // and leaves the helpers to the runtime of the program's C compiler.
    lib.bundle_compiler_rt = linkage == .dynamic;
    return lib;
}

/// `c_api.zig` as the root of a C library with one copy of the codec.
fn cModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, options: *std.Build.Step.Options) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        // Linkable into position-independent executables too.
        .pic = true,
        .link_libc = true,
    });
    module.addOptions("build_options", options);
    return module;
}

/// The settings the library reads at compile time. `c_exports`: whether
/// `c_api.zig` exports the C functions itself, as it does unless it is one
/// of several copies.
fn buildOptions(b: *std.Build, gather: ?bool, c_exports: bool) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption(?bool, "gather", gather);
    options.addOption(bool, "c_exports", c_exports);
    return options;
}

/// The processor levels to carry a copy of the codec for on `target`; none
/// where one copy is all there is. AArch64 processors are asked for their
/// features only on Linux.
fn levelsOf(target: std.Target) []const cpu_levels.Level {
    if (target.cpu.arch == .aarch64 and target.os.tag != .linux) return &.{};
    return cpu_levels.levels(target.cpu.arch);
}

/// `target` with the processor model of `level`.
fn levelTarget(b: *std.Build, target: std.Build.ResolvedTarget, level: cpu_levels.Level) std.Build.ResolvedTarget {
    var query = target.query;
    query.cpu_model = .{ .explicit = target.result.cpu.arch.parseCpuModel(level.model) orelse unreachable };
    query.cpu_features_add = .empty;
    query.cpu_features_sub = .empty;
    return b.resolveTargetQuery(query);
}

const CopyKind = enum { cli, c_api };

/// A copy of the sources for each level, each compiled for its processor,
/// and a module that lists the copies' `kind` modules, lowest level first:
/// `@import("copies").cli` or `.c_api`.
fn addCopies(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    levels: []const cpu_levels.Level,
    options: *std.Build.Module,
    kind: CopyKind,
) *std.Build.Module {
    var list: std.ArrayList(u8) = .empty;
    list.print(b.allocator, "pub const {t} = .{{", .{kind}) catch @panic("OOM");
    for (0..levels.len) |i| list.print(b.allocator, " @import(\"{t}_{d}\"),", .{ kind, i }) catch @panic("OOM");
    list.appendSlice(b.allocator, " };\n") catch @panic("OOM");
    const listing = b.addWriteFiles();
    const copies = b.createModule(.{
        .root_source_file = listing.add("copies.zig", list.items),
        .target = sharedTarget(b, target, levels),
        .optimize = optimize,
        .pic = true,
    });
    for (levels, 0..) |level, i| {
        // A file belongs to one module of a program, so every copy needs
        // files of its own. The trees would be equal and share a directory
        // of the cache without the file that names the level.
        const tree = b.addWriteFiles();
        _ = tree.addCopyDirectory(b.path("src"), "src", .{});
        _ = tree.add("level.txt", level.model);
        const src = tree.getDirectory().path(b, "src");
        const level_target = levelTarget(b, target, level);
        // The legacy x86_64 v1 fallback (pre-AVX2, 2003 SSE2) only runs on
        // pre-2013 processors; optimizing it for size trims ~500 KiB from the
        // multi-level binaries while x86_64_v3, x86_64_v4, and all AArch64
        // levels stay at full `optimize`.
        const level_optimize: std.builtin.OptimizeMode = if (optimize == .fast and target.result.cpu.arch == .x86_64 and i == 0)
            .small
        else
            optimize;
        const root = switch (kind) {
            .cli => "cli/main.zig",
            .c_api => "c_api.zig",
        };
        const module = b.createModule(.{ .root_source_file = src.path(b, root), .target = level_target, .optimize = level_optimize, .pic = true, .link_libc = kind == .c_api });
        module.addImport("build_options", options);
        if (kind == .cli) {
            const lib = b.createModule(.{ .root_source_file = src.path(b, "root.zig"), .target = level_target, .optimize = level_optimize, .pic = true });
            lib.addImport("build_options", options);
            module.addImport("pcodec", lib);
        }
        copies.addImport(b.fmt("{t}_{d}", .{ kind, i }), module);
    }
    return copies;
}

/// The target of what the copies share: the root, and with it the standard
/// library. Its processor is the first level's without the features some
/// other level lacks. LLVM inlines a function into a caller on AArch64 only
/// if the caller has every feature of the function, tuning ones included;
/// the generic processor has two that the Neoverse N1 does not, and with
/// them the copy for the N1 called small functions of the standard library
/// instead of inlining them and compressed 17 % slower than the generic
/// copy.
fn sharedTarget(b: *std.Build, target: std.Build.ResolvedTarget, levels: []const cpu_levels.Level) std.Build.ResolvedTarget {
    const arch = target.result.cpu.arch;
    const all = arch.allFeaturesList();
    var shared = (arch.parseCpuModel(levels[0].model) orelse unreachable).features;
    shared.populateDependencies(all);
    var lacking: std.Target.Cpu.Feature.Set = .empty;
    for (levels[1..]) |level| {
        var features = (arch.parseCpuModel(level.model) orelse unreachable).features;
        features.populateDependencies(all);
        for (0..all.len) |i| {
            const index: std.Target.Cpu.Feature.Set.Index = @intCast(i);
            if (shared.isEnabled(index) and !features.isEnabled(index)) lacking.addFeature(index);
        }
    }
    var query = levelTarget(b, target, levels[0]).query;
    query.cpu_features_sub = lacking;
    return b.resolveTargetQuery(query);
}

/// The root of a program or library with copies: `root`, which finds the
/// level of the processor with `src/cpu.zig` and calls into its copy. It is
/// compiled for what every level shares, which every processor runs.
fn dispatchModule(
    b: *std.Build,
    root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    levels: []const cpu_levels.Level,
    copies: *std.Build.Module,
) *std.Build.Module {
    const first = sharedTarget(b, target, levels);
    const cpu = b.createModule(.{ .root_source_file = b.path("src/cpu.zig"), .target = first, .optimize = optimize, .pic = true });
    const module = b.createModule(.{ .root_source_file = b.path(root), .target = first, .optimize = optimize, .pic = true });
    module.addImport("cpu", cpu);
    module.addImport("copies", copies);
    return module;
}

/// Files written by released versions of the reference implementation; the
/// decoder must keep reading them.
const compat_fixtures = [_][]const u8{
    "v0_0_0_classic.pco",
    "v0_0_0_delta_float_mult.pco",
    "v0_1_0_delta_int_mult.pco",
    "v0_1_1_standalone_versioned.pco",
    "v0_3_0_f16.pco",
    "v0_3_0_float_quant.pco",
    "v0_4_0_lookback_delta.pco",
    "v0_4_5_uniform_type.pco",
    "v0_4_8_minor_version.pco",
    "v1_0_0_conv1.pco",
    "v1_0_0_dict.pco",
    "v1_0_0_i8.pco",
    "v1_0_0_u8.pco",
};

fn addCompatFixtures(b: *std.Build, module: *std.Build.Module) void {
    for (compat_fixtures) |name| {
        module.addAnonymousImport(b.fmt("compat/{s}", .{name}), .{
            .root_source_file = b.path(b.fmt("testdata/compat/{s}", .{name})),
        });
    }
}

/// The input of `-Dfuzz-input`, or an empty one, as `@embedFile("fuzz_input")`.
fn addFuzzInput(b: *std.Build, module: *std.Build.Module, path: ?[]const u8) void {
    const file: std.Build.LazyPath = if (path) |p| .{ .cwd_relative = p } else b.addWriteFiles().add("fuzz-input", "");
    module.addAnonymousImport("fuzz_input", .{ .root_source_file = file });
}
