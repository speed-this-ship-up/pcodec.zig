//! Tests of the public declarations of `lookback.zig`.

const std = @import("std");
const lookback = @import("lookback.zig");
const LookbackConfig = @import("../meta/delta_encoding.zig").LookbackConfig;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const gpa = std.testing.allocator;

test "chooseConfig clamps the window to what the encoder emits" {
    try expectEqual(@as(u32, 4), lookback.chooseConfig(0).window_n_log);
    try expectEqual(@as(u32, 4), lookback.chooseConfig(1).window_n_log);
    try expectEqual(@as(u32, 4), lookback.chooseConfig(16).window_n_log);
    try expectEqual(@as(u32, 5), lookback.chooseConfig(17).window_n_log);
    try expectEqual(@as(u32, 15), lookback.chooseConfig(1 << 15).window_n_log);
    try expectEqual(@as(u32, 15), lookback.chooseConfig(1 << 24).window_n_log);
    try expectEqual(@as(u32, 0), lookback.chooseConfig(1000).state_n_log);
}

fn referenceLatents() [100]u32 {
    var latents: [100]u32 = @splat(100);
    latents[1] = 200;
    latents[2] = 201;
    latents[3] = 202;
    latents[5] = 203;
    latents[15] = 204;
    latents[50] = 205;
    return latents;
}

test "lookback encode and decode match the reference example" {
    const original = referenceLatents();
    const config: LookbackConfig = .{ .window_n_log = 4, .state_n_log = 1 };
    const lookbacks = try lookback.chooseLookbacks(u32, gpa, config, &original);
    defer gpa.free(lookbacks);
    try expectEqual(@as(usize, 98), lookbacks.len);
    try expectEqual(@as(u32, 1), lookbacks[0]); // 201 -> 200
    try expectEqual(@as(u32, 4), lookbacks[2]); // 100 -> 100
    try expectEqual(@as(u32, 10), lookbacks[13]); // 204 -> 203
    try expectEqual(@as(u32, 1), lookbacks[48]); // 204 is outside the window

    var deltas = original;
    var state: [2]u32 = undefined;
    lookback.encodeInPlace(u32, config, lookbacks, &deltas, &state);
    try expectEqualSlices(u32, &.{ 100, 200 }, &state);

    var to_decode: [100]u32 = @splat(1337);
    @memcpy(to_decode[0..98], deltas[2..]);
    var decoder = try lookback.Decoder(u32).init(gpa, config, original.len);
    defer decoder.deinit(gpa);
    @memcpy(decoder.stateSlice(), &state);
    // 98 lookbacks for 100 latents: the last two only pad the batch.
    try expect(!decoder.decodeInPlace(lookbacks, &to_decode));
    try expectEqualSlices(u32, &original, &to_decode);
}

test "chooseLookbacks returns nothing for a page no longer than the state" {
    const config: LookbackConfig = .{ .window_n_log = 4, .state_n_log = 2 };
    const latents = [_]u64{ 5, 6, 7, 8 };
    try expectEqual(@as(usize, 0), (try lookback.chooseLookbacks(u64, gpa, config, &latents)).len);
    try expectEqual(@as(usize, 0), (try lookback.chooseLookbacks(u64, gpa, config, latents[0..1])).len);
    var short = [_]u64{ 5, 6 };
    var state: [4]u64 = undefined;
    lookback.encodeInPlace(u64, config, &.{}, &short, &state);
    try expectEqualSlices(u64, &.{ 0, 0, 5, 6 }, &state);
}

test "chooseLookbacks frees its tables on allocation failure" {
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const latents = referenceLatents();
            const lookbacks = try lookback.chooseLookbacks(u32, allocator, .{ .window_n_log = 4, .state_n_log = 0 }, &latents);
            allocator.free(lookbacks);
        }
    }.run, .{});
}

test "Decoder flags a zero or oversized lookback without touching foreign memory" {
    const config: LookbackConfig = .{ .window_n_log = 2, .state_n_log = 0 };
    inline for (.{ [4]u32{ 5, 1, 1, 1 }, [4]u32{ 1, 0, 1, 1 }, [4]u32{ 1, 1, 1, std.math.maxInt(u32) } }) |bad| {
        var decoder = try lookback.Decoder(u32).init(gpa, config, 4);
        defer decoder.deinit(gpa);
        try expectEqual(@as(usize, 1), decoder.stateSlice().len);
        var latents = [_]u32{ 1, 2, 3, 4 };
        try expect(decoder.decodeInPlace(&bad, &latents));
    }
    var decoder = try lookback.Decoder(u32).init(gpa, config, 4);
    defer decoder.deinit(gpa);
    var latents = [_]u32{ 1, 2, 3, 4 };
    try expect(!decoder.decodeInPlace(&.{ 4, 4, 1, 2 }, &latents));
}

test "Decoder reads zeros before the start of a page with a bounded buffer" {
    // The window allows lookbacks of up to 2^24, but the page has 6 latents.
    const config: LookbackConfig = .{ .window_n_log = 24, .state_n_log = 0 };
    var decoder = try lookback.Decoder(u16).init(gpa, config, 6);
    defer decoder.deinit(gpa);
    decoder.stateSlice()[0] = 7;
    try expect(decoder.buf.len <= 2 * 256);
    const mid: u16 = 0x8000;
    // Deltas of 1, 2, 3, ... relative to: the state, far before the page
    // (zero), the previous latent, and the exact start of history.
    var latents = [_]u16{ mid +% 1, mid +% 2, mid +% 3, mid +% 4, mid +% 5, 0 };
    const lookbacks = [_]u32{ 1, 1 << 24, 1, 4, 1000, 1 };
    try expect(!decoder.decodeInPlace(&lookbacks, &latents));
    try expectEqualSlices(u16, &.{ 7, 8, 2, 5, 11, 5 }, latents[0..6]);
}

test "Decoder keeps its window across many batches and buffer cycles" {
    var prng: std.Random.DefaultPrng = .init(0x100c);
    const random = prng.random();
    const n = 5000;
    inline for (.{ u8, u32, u64 }) |L| {
        const config: LookbackConfig = .{ .window_n_log = 6, .state_n_log = 3 };
        const original = try gpa.alloc(L, n);
        defer gpa.free(original);
        for (original, 0..) |*latent, i| latent.* = if (i >= 40 and random.boolean()) original[i - 37] else random.int(L);
        const lookbacks = try lookback.chooseLookbacks(L, gpa, config, original);
        defer gpa.free(lookbacks);
        const deltas = try gpa.dupe(L, original);
        defer gpa.free(deltas);
        var state: [8]L = undefined;
        lookback.encodeInPlace(L, config, lookbacks, deltas, &state);

        var decoder = try lookback.Decoder(L).init(gpa, config, n);
        defer decoder.deinit(gpa);
        @memcpy(decoder.stateSlice(), &state);
        var start: usize = 0;
        while (start < n) : (start += 256) {
            const batch_n = @min(256, n - start);
            var batch: [256]L = @splat(0);
            var batch_lookbacks: [256]u32 = @splat(1);
            const body_n = @min(batch_n, (n - 8) -| start);
            @memcpy(batch[0..body_n], deltas[8 + start ..][0..body_n]);
            @memcpy(batch_lookbacks[0..body_n], lookbacks[start..][0..body_n]);
            try expect(!decoder.decodeInPlace(batch_lookbacks[0..body_n], batch[0..batch_n]));
            try expectEqualSlices(L, original[start..][0..batch_n], batch[0..batch_n]);
        }
    }
}

test "Decoder ignores the padding latents past the last lookback" {
    const config: LookbackConfig = .{ .window_n_log = 4, .state_n_log = 0 };
    var decoder = try lookback.Decoder(u32).init(gpa, config, 1);
    defer decoder.deinit(gpa);
    decoder.stateSlice()[0] = 42;
    // A page of one number: it is the state, and there is no lookback.
    var latents = [_]u32{0};
    try expect(!decoder.decodeInPlace(&.{}, &latents));
    try expectEqual(@as(u32, 42), latents[0]);
}
