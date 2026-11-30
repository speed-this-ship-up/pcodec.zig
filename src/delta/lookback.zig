//! Lookback delta encoding: each latent is stored relative to an earlier
//! latent chosen by a per-latent "lookback" distance, which forms a latent
//! variable of its own. It is LZ77 in spirit, with match offsets but no match
//! lengths.

const std = @import("std");
const Allocator = std.mem.Allocator;
const constants = @import("../constants.zig");
const center = @import("center.zig");
const simd = @import("../simd.zig");
const x86_64 = @import("../arch/x86_64.zig");
const LookbackConfig = @import("../meta/delta_encoding.zig").LookbackConfig;
const DeltaLookback = constants.DeltaLookback;
const Bitlen = constants.Bitlen;
const full_batch_n = constants.full_batch_n;

// The encoder proposes three kinds of lookbacks for every latent:
// * brute force: the most recent few latents;
// * repeating: the lookbacks that were most recently chosen;
// * hash: recent latents with a similar value.
const proposed_lookbacks = 16;
const brute_lookbacks = 6;
const repeating_lookbacks = 4;
/// Latents are hashed at these right shifts, so that values equal up to the
/// low bits are found as well.
const coarsenesses = [_]u6{ 0, 8 };

/// What the encoder emits; the reader accepts up to
/// `constants.max_delta_lookback_window_n_log`.
pub const encoding_max_window_n_log: Bitlen = 15;
pub const encoding_min_window_n_log: Bitlen = 4;

comptime {
    std.debug.assert(brute_lookbacks + repeating_lookbacks + 3 * coarsenesses.len == proposed_lookbacks);
    std.debug.assert((1 << encoding_min_window_n_log) >= proposed_lookbacks);
}

/// The configuration the encoder uses for a chunk of `n` latents.
pub fn chooseConfig(n: usize) LookbackConfig {
    const needed: Bitlen = if (n <= 1) 0 else std.math.log2_int_ceil(usize, n);
    return .{
        .window_n_log = std.math.clamp(needed, encoding_min_window_n_log, encoding_max_window_n_log),
        .state_n_log = 0,
    };
}

fn hash(value: u64, mask: usize) usize {
    // The constant is about 2^64 / phi.
    var x = (value ^ (value >> 32)) *% 11400714819323197441;
    x ^= x >> 32;
    return @as(usize, @truncate(x)) & mask;
}

/// Proposes the distance to the last latent whose value hashed like `latent`
/// or one of its neighbours, per coarseness, and records `i` in the table.
inline fn hashLookup(latent: u64, i: usize, hash_table_n: usize, window_n: usize, idx_hash_table: []u32, proposals: *[proposed_lookbacks]u32) void {
    const mask = hash_table_n - 1;
    var proposal_idx: usize = brute_lookbacks + repeating_lookbacks;
    var table = idx_hash_table;
    inline for (coarsenesses) |coarseness| {
        const bucket = latent >> coarseness;
        const h0 = hash(bucket -% 1, mask);
        const h1 = hash(bucket, mask);
        const h2 = hash(bucket +% 1, mask);
        const hashes = [3]usize{ h0, h1, h2 };
        inline for (hashes) |h| {
            const lookback = i - table[h];
            proposals[proposal_idx] = @intCast(if (lookback <= window_n) lookback else @min(proposal_idx, i));
            proposal_idx += 1;
        }
        table[h1] = @intCast(i);
        table = table[hash_table_n..];
    }
}

inline fn prefetchHash(latent: u64, hash_table_n: usize, idx_hash_table: []const u32) void {
    const mask = hash_table_n - 1;
    inline for (coarsenesses, 0..) |coarseness, ci| {
        const bucket = latent >> coarseness;
        const base = ci * hash_table_n;
        @prefetch(&idx_hash_table[base + hash(bucket -% 1, mask)], .{ .rw = .read, .locality = 1, .cache = .data });
        @prefetch(&idx_hash_table[base + hash(bucket, mask)], .{ .rw = .read, .locality = 1, .cache = .data });
        @prefetch(&idx_hash_table[base + hash(bucket +% 1, mask)], .{ .rw = .read, .locality = 1, .cache = .data });
    }
}

/// Picks the proposal with the best "goodness": how often the lookback was
/// used so far (in bits) plus how many leading zeros the delta would have.
inline fn findBestLookback(comptime L: type, latents: []const L, i: usize, proposals: *const [proposed_lookbacks]u32, goodnesses: []const u8) u32 {
    const latent = latents[i];
    const tie_bonus = [proposed_lookbacks]u16{ 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16 };
    if (comptime x86_64.has_avx512cd and (@bitSizeOf(L) == 32 or @bitSizeOf(L) == 64)) {
        var others: [proposed_lookbacks]L = undefined;
        var g: [proposed_lookbacks]u8 = undefined;
        inline for (0..proposed_lookbacks) |k| {
            const lb = proposals[k];
            others[k] = latents[i - lb];
            g[k] = goodnesses[lb - 1];
        }
        const V = @Vector(proposed_lookbacks, L);
        const lat_v: V = @splat(latent);
        const oth_v: V = others;
        const deltas = @min(lat_v -% oth_v, oth_v -% lat_v);
        const clz_v: @Vector(proposed_lookbacks, u16) = @clz(deltas);
        const g_v: @Vector(proposed_lookbacks, u16) = @as(@Vector(proposed_lookbacks, u8), g);
        const scores = ((g_v + clz_v) << @splat(5)) | @as(@Vector(proposed_lookbacks, u16), tie_bonus);
        const best_score = @reduce(.Max, scores);
        return proposals[31 - (best_score & 31)];
    }
    // 4-way GPR tournament max: avoids AVX2 emulated vector `@clz` and
    // AArch64 GPR->NEON transfer stalls while exposing 4-way ILP.
    var best0: u16 = 0;
    var best1: u16 = 0;
    var best2: u16 = 0;
    var best3: u16 = 0;
    inline for (0..4) |g_idx| {
        const k0 = g_idx * 4 + 0;
        const k1 = g_idx * 4 + 1;
        const k2 = g_idx * 4 + 2;
        const k3 = g_idx * 4 + 3;
        const lb0 = proposals[k0];
        const lb1 = proposals[k1];
        const lb2 = proposals[k2];
        const lb3 = proposals[k3];
        const o0 = latents[i - lb0];
        const o1 = latents[i - lb1];
        const o2 = latents[i - lb2];
        const o3 = latents[i - lb3];
        const s0: u16 = ((@as(u16, goodnesses[lb0 - 1]) + @as(u16, @clz(@min(latent -% o0, o0 -% latent)))) << 5) | tie_bonus[k0];
        const s1: u16 = ((@as(u16, goodnesses[lb1 - 1]) + @as(u16, @clz(@min(latent -% o1, o1 -% latent)))) << 5) | tie_bonus[k1];
        const s2: u16 = ((@as(u16, goodnesses[lb2 - 1]) + @as(u16, @clz(@min(latent -% o2, o2 -% latent)))) << 5) | tie_bonus[k2];
        const s3: u16 = ((@as(u16, goodnesses[lb3 - 1]) + @as(u16, @clz(@min(latent -% o3, o3 -% latent)))) << 5) | tie_bonus[k3];
        best0 = @max(best0, s0);
        best1 = @max(best1, s1);
        best2 = @max(best2, s2);
        best3 = @max(best3, s3);
    }
    const best_score = @max(@max(best0, best1), @max(best2, best3));
    return proposals[31 - (best_score & 31)];
}

/// Reusable scratch buffers for `chooseLookbacksWith` across pages and trials.
pub const Workspace = struct {
    counts: []u32 = &.{},
    goodnesses: []u8 = &.{},
    idx_hash_table: []u32 = &.{},

    pub fn deinit(self: *Workspace, gpa: Allocator) void {
        gpa.free(self.counts);
        gpa.free(self.goodnesses);
        gpa.free(self.idx_hash_table);
        self.* = .{};
    }

    fn ensure(self: *Workspace, gpa: Allocator, n_lookbacks: usize, total_hash: usize) Allocator.Error!void {
        if (self.counts.len < n_lookbacks) {
            gpa.free(self.counts);
            self.counts = &.{};
            self.counts = try gpa.alloc(u32, n_lookbacks);
        }
        if (self.goodnesses.len < n_lookbacks) {
            gpa.free(self.goodnesses);
            self.goodnesses = &.{};
            self.goodnesses = try gpa.alloc(u8, n_lookbacks);
        }
        if (self.idx_hash_table.len < total_hash) {
            gpa.free(self.idx_hash_table);
            self.idx_hash_table = &.{};
            self.idx_hash_table = try gpa.alloc(u32, total_hash);
        }
    }
};

/// Chooses a lookback for every latent of a page after the first
/// `config.stateN()`. The result is owned by the caller.
pub fn chooseLookbacks(comptime L: type, gpa: Allocator, config: LookbackConfig, latents: []const L) Allocator.Error![]DeltaLookback {
    return chooseLookbacksInto(L, gpa, gpa, config, latents);
}

/// `chooseLookbacks` allocating the returned slice from `out_gpa` and
/// temporaries from `work_gpa`.
pub fn chooseLookbacksInto(comptime L: type, out_gpa: Allocator, work_gpa: Allocator, config: LookbackConfig, latents: []const L) Allocator.Error![]DeltaLookback {
    var ws: Workspace = .{};
    defer ws.deinit(work_gpa);
    return chooseLookbacksWith(L, out_gpa, work_gpa, &ws, config, latents);
}

/// `chooseLookbacksInto` reusing scratch buffers held in `ws`.
pub fn chooseLookbacksWith(
    comptime L: type,
    out_gpa: Allocator,
    work_gpa: Allocator,
    ws: *Workspace,
    config: LookbackConfig,
    latents: []const L,
) Allocator.Error![]DeltaLookback {
    const state_n = config.stateN();
    if (latents.len <= state_n) return &.{};
    const window_n = config.windowN();
    std.debug.assert(window_n >= proposed_lookbacks);
    const hash_table_n = window_n * 2;
    const n_lookbacks = @min(window_n, latents.len);
    const total_hash = coarsenesses.len * hash_table_n;

    const lookbacks = try out_gpa.alloc(DeltaLookback, latents.len - state_n);
    errdefer out_gpa.free(lookbacks);

    const stack_win_cap = 1024;
    var stack_counts: [stack_win_cap]u32 = undefined;
    var stack_goodnesses: [stack_win_cap]u8 = undefined;
    var stack_hash: [coarsenesses.len * stack_win_cap * 2]u32 = undefined;
    const use_stack = n_lookbacks <= stack_win_cap and total_hash <= stack_hash.len;
    if (!use_stack) try ws.ensure(work_gpa, n_lookbacks, total_hash);
    const counts = if (use_stack) stack_counts[0..n_lookbacks] else ws.counts[0..n_lookbacks];
    const goodnesses = if (use_stack) stack_goodnesses[0..n_lookbacks] else ws.goodnesses[0..n_lookbacks];
    const idx_hash_table = if (use_stack) stack_hash[0..total_hash] else ws.idx_hash_table[0..total_hash];
    @memset(counts, 1);
    @memset(goodnesses, 1);
    @memset(idx_hash_table, 0);

    var proposals: [proposed_lookbacks]u32 = undefined;
    for (&proposals, 1..) |*proposal, k| proposal.* = @intCast(@min(k, state_n));
    var best: u32 = 1;
    var repeating_idx: usize = 0;

    // Warmup while `i < proposed_lookbacks` populates brute-force slots.
    const warmup_end = @min(latents.len, proposed_lookbacks);
    for (state_n..warmup_end) |i| {
        const brute: u32 = @intCast(i);
        proposals[brute - 1] = brute;
        hashLookup(latents[i], i, hash_table_n, window_n, idx_hash_table, &proposals);
        const new_best = findBestLookback(L, latents, i, &proposals, goodnesses);
        if (new_best != best) repeating_idx += 1;
        proposals[brute_lookbacks + (repeating_idx & (repeating_lookbacks - 1))] = new_best;
        best = new_best;
        lookbacks[i - state_n] = best;
        const c = counts[best - 1] + 1;
        counts[best - 1] = c;
        goodnesses[best - 1] += @intFromBool((c & (c - 1)) == 0);
    }

    const do_prefetch = L != u8 and total_hash > 4096;
    const lookahead = 4;
    for (warmup_end..latents.len) |i| {
        if (do_prefetch and i + lookahead < latents.len) {
            prefetchHash(latents[i + lookahead], hash_table_n, idx_hash_table);
        }
        hashLookup(latents[i], i, hash_table_n, window_n, idx_hash_table, &proposals);
        const new_best = findBestLookback(L, latents, i, &proposals, goodnesses);
        if (new_best != best) repeating_idx += 1;
        proposals[brute_lookbacks + (repeating_idx & (repeating_lookbacks - 1))] = new_best;
        best = new_best;
        lookbacks[i - state_n] = best;
        const c = counts[best - 1] + 1;
        counts[best - 1] = c;
        goodnesses[best - 1] += @intFromBool((c & (c - 1)) == 0);
    }
    return lookbacks;
}

/// Delta encodes one page in place given its lookbacks and writes the
/// `config.stateN()` state latents, right-aligned and zero-padded when the
/// page is shorter than the state. Leaves junk in the first state latents.
pub noinline fn encodeInPlace(comptime L: type, config: LookbackConfig, lookbacks: []const DeltaLookback, latents: []L, state: []L) void {
    const state_n = config.stateN();
    std.debug.assert(state.len == state_n);
    const real_state_n = @min(latents.len, state_n);
    var i = latents.len;
    while (i >= real_state_n + 4) {
        inline for (0..4) |_| {
            i -= 1;
            latents[i] = center.toggle(L, latents[i] -% latents[i - lookbacks[i - state_n]]);
        }
    }
    while (i > real_state_n) {
        i -= 1;
        latents[i] = center.toggle(L, latents[i] -% latents[i - lookbacks[i - state_n]]);
    }
    @memset(state[0 .. state_n - real_state_n], 0);
    @memcpy(state[state_n - real_state_n ..], latents[0..real_state_n]);
    center.toggleInPlace(L, latents[0..real_state_n]);
}

/// Decodes the lookback delta of one page, batch by batch.
///
/// The format lets a lookback reach `window_n` latents back, even before the
/// start of the page, where the latents read as zero. The decoder therefore
/// conceptually keeps a window of `window_n` latents, but sizes its buffer by
/// what the page can actually reference: `min(window_n, page length)` latents
/// plus one zero that stands for everything earlier.
pub fn Decoder(comptime L: type) type {
    return struct {
        buf: []L,
        /// Index in `buf` of the next latent to decode.
        pos: usize,
        /// How many latents before `pos` are kept when the buffer cycles;
        /// lookbacks are clamped to this.
        retained: usize,
        window_n: usize,
        state_n: usize,
        /// True when chunk metadata proves every decoded lookback is in `[1, window_n]`
        /// and `retained > window_n`.
        bounds_proven: bool = false,

        const Self = @This();

        /// `page_n` is the count of numbers in the page. The state starts
        /// out as zeros; fill `stateSlice` with the page's state latents
        /// before decoding.
        pub fn init(gpa: Allocator, config: LookbackConfig, page_n: usize) Allocator.Error!Self {
            const state_n = config.stateN();
            const window_n = config.windowN();
            // Every latent ever decoded for this page, state included.
            const history_cap = @max(page_n, state_n);
            const retained = @min(window_n, history_cap) + 1;
            const buf = try gpa.alloc(L, 2 * @max(retained, full_batch_n));
            @memset(buf[0..retained], 0);
            return .{ .buf = buf, .pos = retained, .retained = retained, .window_n = window_n, .state_n = state_n };
        }

        /// Where the page's `config.stateN()` state latents belong. Only
        /// valid before the first batch is decoded.
        pub fn stateSlice(self: *Self) []L {
            return self.buf[self.retained - self.state_n .. self.retained];
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            gpa.free(self.buf);
            self.buf = &.{};
        }

        /// Decodes one batch in place. `lookbacks` holds the lookbacks of
        /// the leading latents; the final batches of a page have fewer
        /// lookbacks than latents, and the latents past them only pad the
        /// batch (their results are never output). Returns true if any
        /// lookback was 0 or exceeded the window, in which case the data is
        /// corrupt and the output is garbage, though no memory outside the
        /// buffer was touched.
        fn lookbacksInBounds(lookbacks: []const DeltaLookback, window_n: usize) bool {
            const win: u32 = @intCast(window_n);
            var i: usize = 0;
            if (comptime simd.lanes(u32)) |lanes| {
                const V = @Vector(lanes, u32);
                const one: V = @splat(1);
                var max_m1: V = @splat(0);
                while (i + lanes <= lookbacks.len) : (i += lanes) {
                    const v: V = lookbacks[i..][0..lanes].*;
                    max_m1 = @max(max_m1, v -% one);
                }
                if (i > 0 and @reduce(.Max, max_m1) >= win) return false;
            }
            for (lookbacks[i..]) |lb| {
                if (lb -% 1 >= win) return false;
            }
            return true;
        }

        pub noinline fn decodeInPlace(self: *Self, lookbacks: []const DeltaLookback, latents: []L) bool {
            std.debug.assert(latents.len <= full_batch_n);
            if (self.pos + latents.len > self.buf.len) {
                @memmove(self.buf[0..self.retained], self.buf[self.pos - self.retained .. self.pos]);
                self.pos = self.retained;
            }
            const buf = self.buf;
            const start = self.pos;
            const n_real = @min(lookbacks.len, latents.len);
            const checked_ok = self.bounds_proven or (self.retained > self.window_n and lookbacksInBounds(lookbacks[0..n_real], self.window_n));
            if (checked_ok) {
                std.debug.assert(self.retained > self.window_n);
                if (self.state_n == 1) {
                    var prev = buf[start - 1];
                    for (latents[0..n_real], lookbacks[0..n_real], start..) |*latent, lookback, i| {
                        const val = center.toggle(L, latent.*) +% buf[i - lookback];
                        buf[i] = val;
                        latent.* = prev;
                        prev = val;
                    }
                    for (buf[start + n_real ..][0 .. latents.len - n_real], latents[n_real..]) |*padding, *latent| {
                        const val = center.toggle(L, latent.*);
                        padding.* = val;
                        latent.* = prev;
                        prev = val;
                    }
                    self.pos = start + latents.len;
                    return false;
                }
                for (latents[0..n_real], lookbacks[0..n_real], start..) |latent, lookback, i| {
                    buf[i] = center.toggle(L, latent) +% buf[i - lookback];
                }
                for (buf[start + n_real ..][0 .. latents.len - n_real], latents[n_real..]) |*padding, latent| {
                    padding.* = center.toggle(L, latent);
                }
                const end = start + latents.len;
                @memcpy(latents, buf[start - self.state_n .. end - self.state_n]);
                self.pos = end;
                return false;
            }
            var corrupt = false;
            for (latents[0..n_real], lookbacks[0..n_real], start..) |latent, raw_lookback, i| {
                const invalid = raw_lookback -% 1 >= self.window_n;
                corrupt = corrupt or invalid;
                const lookback = @min(if (invalid) 1 else raw_lookback, self.retained);
                // The centering is undone on the way: a pass of its own
                // would read and write every latent once more.
                buf[i] = center.toggle(L, latent) +% buf[i - lookback];
            }
            for (buf[start + n_real ..][0 .. latents.len - n_real], latents[n_real..]) |*padding, latent| {
                padding.* = center.toggle(L, latent);
            }
            const end = start + latents.len;
            // The output lags the decoded position by the state.
            @memcpy(latents, buf[start - self.state_n .. end - self.state_n]);
            self.pos = end;
            return corrupt;
        }
    };
}

test "hashLookup proposes the distance to the last similar latent" {
    var table: [2 * 32]u32 = @splat(0);
    var proposals: [proposed_lookbacks]u32 = @splat(99);
    hashLookup(1000, 5, 32, 16, &table, &proposals);
    // Nothing was recorded: every hash proposal points at index 0.
    for (proposals[10..]) |proposal| try std.testing.expectEqual(@as(u32, 5), proposal);
    hashLookup(1000, 9, 32, 16, &table, &proposals);
    try std.testing.expectEqual(@as(u32, 4), proposals[11]);
    try std.testing.expectEqual(@as(u32, 4), proposals[14]);
    // Beyond the window the proposal falls back to a small default.
    hashLookup(1000, 30, 32, 16, &table, &proposals);
    try std.testing.expectEqual(@as(u32, 11), proposals[11]);
    try std.testing.expectEqual(@as(u32, 99), proposals[0]);
}

test "findBestLookback prefers the closest value, then the most used lookback" {
    const latents = [_]u32{ 500, 10, 503, 20, 30, 501 };
    var proposals: [proposed_lookbacks]u32 = @splat(1);
    proposals[3] = 3;
    proposals[7] = 5;
    var goodnesses: [5]u8 = @splat(1);
    try std.testing.expectEqual(@as(u32, 5), findBestLookback(u32, &latents, 5, &proposals, &goodnesses));
    // A well used lookback outweighs one more matching bit.
    goodnesses[2] = 3;
    try std.testing.expectEqual(@as(u32, 3), findBestLookback(u32, &latents, 5, &proposals, &goodnesses));
}
