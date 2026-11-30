//! Aggregates every test of the library: the in-file tests of private
//! declarations, then the sibling `test-*.zig` files.

test {
    _ = @import("ans.zig");
    _ = @import("arch/aarch64.zig");
    _ = @import("arch/x86_64.zig");
    _ = @import("bits.zig");
    _ = @import("c_api.zig");
    _ = @import("checksum.zig");
    _ = @import("chunk_index.zig");
    _ = @import("constants.zig");
    _ = @import("cpu.zig");
    _ = @import("cpu_levels.zig");
    _ = @import("decisions.zig");
    _ = @import("describe.zig");
    _ = @import("errors.zig");
    _ = @import("number.zig");
    _ = @import("simd.zig");
    _ = @import("io/bit_reader.zig");
    _ = @import("io/bit_writer.zig");
    _ = @import("io/source.zig");
    _ = @import("meta/bin.zig");
    _ = @import("meta/chunk_meta.zig");
    _ = @import("meta/delta_encoding.zig");
    _ = @import("meta/dyn.zig");
    _ = @import("meta/format_version.zig");
    _ = @import("meta/mode.zig");
    _ = @import("meta/page_meta.zig");
    _ = @import("meta/per_latent_var.zig");
    _ = @import("delta/center.zig");
    _ = @import("delta/consecutive.zig");
    _ = @import("delta/conv1.zig");
    _ = @import("delta/grid.zig");
    _ = @import("delta/lookback.zig");
    _ = @import("chunk_config.zig");
    _ = @import("compress/bin_optimization.zig");
    _ = @import("compress/choose.zig");
    _ = @import("compress/chunk_compressor.zig");
    _ = @import("compress/chunk_memory.zig");
    _ = @import("compress/latent_compressor.zig");
    _ = @import("compress/table.zig");
    _ = @import("compress/train.zig");
    _ = @import("compress/histogram.zig");
    _ = @import("compress/sampling.zig");
    _ = @import("compress/sort_utils.zig");
    _ = @import("decompress/chunk.zig");
    _ = @import("decompress/join.zig");
    _ = @import("decompress/latent.zig");
    _ = @import("mode/classic.zig");
    _ = @import("mode/dict.zig");
    _ = @import("mode/entropy.zig");
    _ = @import("mode/float_mult.zig");
    _ = @import("mode/float_quant.zig");
    _ = @import("mode/int_mult.zig");
    _ = @import("parallel.zig");
    _ = @import("progress.zig");
    _ = @import("root.zig");
    _ = @import("standalone.zig");
    _ = @import("work_memory.zig");
    _ = @import("wrapped.zig");
}

test {
    _ = @import("arch/test-aarch64.zig");
    _ = @import("arch/test-x86_64.zig");
    _ = @import("test-ans.zig");
    _ = @import("test-bits.zig");
    _ = @import("test-c_api.zig");
    _ = @import("test-diagnostics.zig");
    _ = @import("test-pairs.zig");
    _ = @import("test-checksum.zig");
    _ = @import("test-chunk_index.zig");
    _ = @import("test-compat.zig");
    _ = @import("test-decisions.zig");
    _ = @import("test-describe.zig");
    _ = @import("test-errors.zig");
    _ = @import("test-examples.zig");
    _ = @import("test-fuzz.zig");
    _ = @import("test-model.zig");
    _ = @import("test-number.zig");
    _ = @import("io/test-bit_reader.zig");
    _ = @import("io/test-bit_writer.zig");
    _ = @import("io/test-source.zig");
    _ = @import("delta/test-consecutive.zig");
    _ = @import("delta/test-conv1.zig");
    _ = @import("delta/test-grid.zig");
    _ = @import("delta/test-lookback.zig");
    _ = @import("compress/test-bin_optimization.zig");
    _ = @import("compress/test-histogram.zig");
    _ = @import("compress/test-sampling.zig");
    _ = @import("mode/test-entropy.zig");
    _ = @import("mode/test-float_mult.zig");
    _ = @import("mode/test-float_quant.zig");
    _ = @import("mode/test-int_mult.zig");
    _ = @import("compress/test-sort_utils.zig");
    _ = @import("compress/test-table.zig");
    _ = @import("compress/test-chunk_memory.zig");
    _ = @import("compress/test-train.zig");
    _ = @import("test-chunk_config.zig");
    _ = @import("test-robustness.zig");
    _ = @import("test-roundtrip.zig");
    _ = @import("test-work_memory.zig");
    _ = @import("test-wrapped.zig");
}

test {
    // Left out where the tests run under a tool that cannot follow threads
    // (`-Dtest-threads=false`, `tools/sde-test.sh`).
    if (@import("build_options").test_threads) _ = @import("test-parallel.zig");
}
