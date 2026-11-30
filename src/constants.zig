//! Format constants shared by the compressor and the decompressor.
//!
//! Everything named `bits_to_encode_*` is the width of a field on the wire and
//! must never change; the `max_*` limits are what this implementation accepts.

const std = @import("std");

/// A count of bits. Wide enough for every field width and bit offset inside a
/// batch.
pub const Bitlen = u32;
/// The weight of a bin in a tANS table.
pub const Weight = u32;
/// A tANS state, in `[table_size, 2 * table_size)` while encoding and in
/// `[0, table_size)` on the wire.
pub const AnsState = u32;
/// Index of a bin.
pub const Symbol = u32;
/// A lookback distance of the lookback delta encoding.
pub const DeltaLookback = u32;

// ── field widths ────────────────────────────────────────────────────────────
pub const bits_to_encode_ans_size_log: Bitlen = 4;
pub const bits_to_encode_mode_variant: Bitlen = 4;
pub const bits_to_encode_delta_encoding_variant: Bitlen = 4;
pub const bits_to_encode_delta_encoding_order: Bitlen = 3;
pub const bits_to_encode_delta_conv_quantization: Bitlen = 5;
pub const bits_to_encode_delta_conv_n_weights: Bitlen = 5;
pub const bits_to_encode_delta_lookback_window_n_log: Bitlen = 5;
pub const bits_to_encode_delta_lookback_state_n_log: Bitlen = 4;
pub const bits_to_encode_n_bins: Bitlen = 15;
pub const bits_to_encode_quantize_k: Bitlen = 8;
pub const bits_to_encode_dict_len: Bitlen = 25;

// ── format invariants ───────────────────────────────────────────────────────
/// Count of interleaved tANS streams per latent variable.
pub const ans_interleaving = 4;
/// The count of numbers per batch, the smallest unit of decompression. Only the
/// final batch of a page may hold fewer.
pub const full_batch_n = 256;
/// The largest count of numbers in one chunk.
pub const max_entries: usize = 1 << 24;
pub const max_ans_bits: Bitlen = 14;
pub const max_consecutive_delta_order = 7;
pub const max_conv1_delta_order = 32;
pub const max_conv1_delta_quantization: Bitlen = (1 << bits_to_encode_delta_conv_quantization) - 1;
/// The window field on the wire is wider than any window worth allocating: a
/// chunk holds at most `max_entries` numbers.
pub const max_delta_lookback_window_n_log: Bitlen = std.math.log2_int(usize, max_entries);
/// The widest latent type.
pub const max_latent_bits: Bitlen = 64;

// ── compressor tuning ───────────────────────────────────────────────────────
pub const max_compression_level = 12;
pub const default_compression_level = 8;
/// The maximum page size used by the default paging.
pub const default_max_page_n: usize = 1 << 18;
pub const limited_unoptimized_bins_log: Bitlen = 6;
pub const mult_required_bits_saved_per_num: f64 = 0.5;
pub const quant_required_bits_saved_per_num: f64 = 1.5;
pub const classic_memorizable_bins_log: Bitlen = 8;

// ── IO sizing ───────────────────────────────────────────────────────────────
/// Bytes a bit reader may touch past the last bit it consumes: a value of up
/// to 64 bits starting 7 bits into a byte spans 9 bytes, and it is fetched
/// with two overlapping 8-byte loads covering 15 bytes.
pub const overshoot_padding = 16;
/// Upper bound of the bytes one latent variable occupies in one batch: the tANS
/// bits plus the offset bits of `full_batch_n` latents.
pub const max_batch_latent_var_size: usize =
    (full_batch_n * (max_ans_bits + max_latent_bits) + 7) / 8 + overshoot_padding;

comptime {
    // One 64-bit load must serve all interleaved tANS streams of one step.
    std.debug.assert(ans_interleaving * max_ans_bits <= 57);
    std.debug.assert((1 << bits_to_encode_delta_encoding_order) > max_consecutive_delta_order);
    std.debug.assert((1 << bits_to_encode_delta_conv_n_weights) >= max_conv1_delta_order);
    std.debug.assert((1 << bits_to_encode_dict_len) > max_entries);
    std.debug.assert((1 << bits_to_encode_n_bins) > (1 << max_ans_bits));
}
