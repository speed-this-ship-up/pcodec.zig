//! Error sets and the optional diagnostics record.
//!
//! Zig errors carry no payload, so the reason behind `error.Corruption` or
//! `error.InvalidArgument` is reported through an optional `Diagnostics` that
//! the caller owns. Nothing here allocates.

const std = @import("std");

/// The data violates the format: it is corrupt, it was written by a newer
/// library version, or it is not pco data at all.
pub const CorruptionError = error{Corruption};

/// Errors of every decompression entry point that does not allocate.
pub const ReadError = error{
    /// The data is inconsistent with the format.
    Corruption,
    /// The input ended before the requested numbers were decoded.
    InsufficientData,
    /// The underlying `std.Io.Reader` failed.
    ReadFailed,
};

pub const DecompressError = ReadError || error{
    /// A caller-supplied parameter is invalid (wrong number type, a
    /// destination of an unusable length, a limit that the data exceeds).
    InvalidArgument,
    OutOfMemory,
};

pub const CompressError = error{
    /// The configuration or the input is invalid for this number type.
    InvalidArgument,
    OutOfMemory,
    /// The underlying `std.Io.Writer` failed.
    WriteFailed,
};

/// Why an operation failed. The numbers of the values are part of the C
/// interface (`pcodec_reason` of `include/pcodec.h`): new reasons go at the
/// end, and none is removed.
pub const Reason = enum(u16) {
    none,
    // format level
    bad_magic,
    unsupported_format_version,
    unsupported_standalone_version,
    unknown_number_type,
    number_type_mismatch,
    nonzero_padding,
    checksum_mismatch,
    invalid_index,
    // chunk metadata
    unknown_mode,
    invalid_mode_for_type,
    unsupported_gcd_mode,
    dict_too_long,
    unknown_delta_encoding,
    invalid_delta_order,
    invalid_lookback_config,
    invalid_lookback_bin,
    invalid_conv1_config,
    conv1_on_64_bit,
    invalid_grid_config,
    ans_size_log_too_large,
    ans_size_log_too_small,
    ans_weights_mismatch,
    offset_bits_too_large,
    // page level
    no_bins_for_page,
    ans_state_out_of_range,
    lookback_out_of_range,
    dict_index_out_of_range,
    // arguments
    invalid_compression_level,
    invalid_paging,
    zero_concurrent_chunks,
    eight_bit_disabled,
    chunk_too_large,
    empty_chunk,
    extension_not_enabled,
    destination_length,
    limit_exceeded,
    size_overflow,
    page_index_out_of_range,
    // the input itself
    /// The input ends inside the part at `Diagnostics.byte_offset`.
    input_ends,
    /// The reader of the input failed.
    read_failed,
};

/// Optional detail about the most recent failure. Pass a pointer in the
/// options of an entry point; it is written only when an error is returned.
/// A failure to decode has a reason and a place; an invalid argument has a
/// reason, and a place only where the input is to blame.
pub const Diagnostics = struct {
    reason: Reason = .none,
    /// The offset in bytes from the start of the input at which the problem
    /// was noticed: the very byte where the code that read it knew it, else
    /// the start of the part being read (the header, the metadata of a
    /// chunk, a batch of a page, the chunk index).
    byte_offset: ?u64 = null,
    /// The chunk being read, counted from 0 at the start of the file, where
    /// the code that read it knew it.
    chunk: ?u64 = null,

    pub fn set(diag: ?*Diagnostics, reason: Reason, byte_offset: ?u64) void {
        if (diag) |d| d.* = .{ .reason = reason, .byte_offset = byte_offset };
    }
};

/// Records `reason` and returns `error.Corruption`.
pub fn corruption(diag: ?*Diagnostics, reason: Reason) CorruptionError {
    @branchHint(.cold);
    Diagnostics.set(diag, reason, null);
    return error.Corruption;
}

/// Records `reason` at `byte_offset` and returns `error.Corruption`.
pub fn corruptionAt(diag: ?*Diagnostics, reason: Reason, byte_offset: u64) CorruptionError {
    @branchHint(.cold);
    Diagnostics.set(diag, reason, byte_offset);
    return error.Corruption;
}

/// Completes the record of `err` on its way up, where `byte_offset` is the
/// start of the part being read: an error without a reason of its own (the
/// end of the input, a failed reader) gets one, and a place, unless code
/// closer to the problem gave a more exact one.
pub fn locate(diag: ?*Diagnostics, err: anyerror, byte_offset: u64) void {
    @branchHint(.cold);
    const d = diag orelse return;
    const own: ?Reason = switch (err) {
        error.InsufficientData => .input_ends,
        error.ReadFailed => .read_failed,
        else => null,
    };
    if (own) |reason| {
        if (d.reason != reason) d.* = .{ .reason = reason };
    }
    // An invalid argument has a place only where it came from the input.
    if (err == error.InvalidArgument or err == error.OutOfMemory) return;
    if (d.byte_offset == null) d.byte_offset = byte_offset;
}

/// Records that the failure happened in chunk `chunk` of the file, unless a
/// closer caller said so already.
pub fn locateChunk(diag: ?*Diagnostics, chunk: u64) void {
    @branchHint(.cold);
    if (diag) |d| {
        if (d.chunk == null) d.chunk = chunk;
    }
}

/// Records `reason` and returns `error.InvalidArgument`.
pub fn invalidArgument(diag: ?*Diagnostics, reason: Reason) error{InvalidArgument} {
    @branchHint(.cold);
    Diagnostics.set(diag, reason, null);
    return error.InvalidArgument;
}
