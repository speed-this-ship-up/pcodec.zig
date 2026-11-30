//! The metadata at the start of a page: per latent variable, the delta state
//! and the final tANS states.

const std = @import("std");
const constants = @import("../constants.zig");
const errors = @import("../errors.zig");
const BitWriter = @import("../io/bit_writer.zig").BitWriter;
const Source = @import("../io/source.zig").Source;
const AnsState = constants.AnsState;
const Bitlen = constants.Bitlen;

/// Latents of delta state read or written per view.
const state_batch_n = 256;

pub const AnsStates = [constants.ans_interleaving]AnsState;

/// Reads `dst.len` latents of delta state, stored raw in full width.
pub fn readDeltaState(comptime L: type, src: *Source, dst: []L) errors.ReadError!void {
    var start: usize = 0;
    while (start < dst.len) : (start += state_batch_n) {
        const batch = dst[start..@min(start + state_batch_n, dst.len)];
        var reader = try src.begin(batch.len * @sizeOf(L) + 1 + constants.overshoot_padding);
        for (batch) |*latent| latent.* = reader.readUint(L, @bitSizeOf(L));
        try src.end(&reader);
    }
}

/// Reads the tANS state indices a page starts decoding from. Each is below
/// the table size by construction, being `ans_size_log` bits wide.
pub fn readAnsStates(src: *Source, ans_size_log: Bitlen) errors.ReadError!AnsStates {
    var reader = try src.begin(constants.ans_interleaving * 2 + constants.overshoot_padding);
    var states: AnsStates = undefined;
    for (&states) |*state| state.* = reader.readUint(AnsState, ans_size_log);
    try src.end(&reader);
    return states;
}

/// Skips the zero bits that pad a page's metadata or body to a whole byte.
pub fn drainPadding(src: *Source, diag: ?*errors.Diagnostics) errors.ReadError!void {
    var reader = try src.begin(1 + constants.overshoot_padding);
    reader.drainEmptyByte() catch |err| switch (err) {
        error.Corruption => return errors.corruption(diag, .nonzero_padding),
        error.InsufficientData => return error.InsufficientData,
    };
    try src.end(&reader);
}

pub fn writeDeltaState(comptime L: type, state: []const L, writer: *BitWriter) BitWriter.Error!void {
    var start: usize = 0;
    while (start < state.len) : (start += state_batch_n) {
        const batch = state[start..@min(start + state_batch_n, state.len)];
        try writer.reserve(batch.len * @sizeOf(L) + 1);
        for (batch) |latent| writer.writeUint(L, latent, @bitSizeOf(L));
    }
}

pub fn writeAnsStates(states: AnsStates, ans_size_log: Bitlen, writer: *BitWriter) BitWriter.Error!void {
    try writer.reserve(constants.ans_interleaving * 2 + 1);
    for (states) |state| writer.writeUint(AnsState, state, ans_size_log);
}
