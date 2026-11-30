//! Little-endian bit writer that stages output in a small buffer and drains
//! it into a `std.Io.Writer`.
//!
//! Bits of the unfinished byte live in an accumulator, so the staging buffer
//! never needs to be zeroed and a flush may happen at any bit position.

const std = @import("std");
const builtin = @import("builtin");
const bits = @import("../bits.zig");
const constants = @import("../constants.zig");
const Crc32c = @import("../checksum.zig").Crc32c;
const Bitlen = constants.Bitlen;

pub const BitWriter = struct {
    out: *std.Io.Writer,
    /// Running checksum of every byte handed to `out` while one is being
    /// taken.
    crc: ?Crc32c = null,
    /// Total bytes handed to `out`.
    bytes_written: u64 = 0,
    /// Complete bytes staged in `buf`.
    pos: usize = 0,
    /// The bits of the unfinished byte, in the low `bits_past_byte` bits.
    acc: u64 = 0,
    bits_past_byte: Bitlen = 0,
    buf: [capacity]u8 = undefined,

    /// Slack past the reserved bytes: every write stores a whole 8-byte word.
    const store_slack = 8;
    pub const capacity = 4096 + store_slack;
    /// The largest reservation `reserve` accepts.
    pub const max_reserve = capacity - store_slack;

    pub const Error = error{WriteFailed};

    pub fn init(out: *std.Io.Writer) BitWriter {
        return .{ .out = out };
    }

    /// Starts a checksum over the bytes written from here on. The writer
    /// must be byte-aligned.
    pub fn startChecksum(self: *BitWriter) Error!void {
        std.debug.assert(self.isAligned());
        try self.flush();
        self.crc = .{};
    }

    /// Ends the checksum started by `startChecksum` and returns its value.
    /// The writer must be byte-aligned.
    pub fn finishChecksum(self: *BitWriter) Error!u32 {
        std.debug.assert(self.isAligned());
        try self.flush();
        const value = self.crc.?.final();
        self.crc = null;
        return value;
    }

    /// Guarantees room for `n_bytes` more bytes of writes, flushing staged
    /// bytes if necessary.
    pub fn reserve(self: *BitWriter, n_bytes: usize) Error!void {
        std.debug.assert(n_bytes <= max_reserve);
        if (self.pos + n_bytes > max_reserve) try self.flush();
    }

    /// Stages the low `n` bits of `x`; the higher bits of `x` must be zero.
    /// Room must have been reserved.
    pub inline fn writeUint(self: *BitWriter, comptime U: type, x: U, n: Bitlen) void {
        std.debug.assert(n <= @bitSizeOf(U));
        if (@bitSizeOf(U) > 56 and n > 56) {
            self.writeShort(@as(u32, @truncate(x)), 32);
            self.writeShort(@as(u64, x) >> 32, n - 32);
        } else {
            self.writeShort(x, n);
        }
    }

    inline fn writeShort(self: *BitWriter, x: u64, n: Bitlen) void {
        std.debug.assert(n <= 56);
        std.debug.assert(bits.lowestBits(u64, x, n) == x);
        self.acc |= x << @intCast(self.bits_past_byte);
        bits.storeU64(&self.buf, self.pos, self.acc);
        const total = self.bits_past_byte + n;
        self.pos += total >> 3;
        self.acc >>= @intCast(total & ~@as(Bitlen, 7));
        self.bits_past_byte = total & 7;
    }

    /// Appends `bit_len` pre-packed little-endian bits from `bytes`.
    /// `bytes` must have at least `(bit_len + 7) / 8 + 8` readable bytes,
    /// unused high bits in the final partial byte must be zero, and the caller
    /// must have reserved `(bit_len + 7) / 8 + 1` bytes.
    pub fn writePackedBits(self: *BitWriter, bytes: []const u8, bit_len: usize) void {
        if (bit_len == 0) return;
        const full_bytes = bit_len >> 3;
        const rem_bits: Bitlen = @intCast(bit_len & 7);
        var pos = self.pos;
        var bits_past_byte = self.bits_past_byte;
        if (bits_past_byte == 0) {
            if (full_bytes > 0) {
                @memcpy(self.buf[pos..][0..full_bytes], bytes[0..full_bytes]);
                pos += full_bytes;
            }
            self.pos = pos;
            self.acc = if (rem_bits != 0) bytes[full_bytes] else 0;
            self.bits_past_byte = rem_bits;
            return;
        }
        var acc = self.acc;
        const shift: u6 = @intCast(bits_past_byte);
        const rshift: u6 = @intCast(64 - bits_past_byte);
        var off: usize = 0;
        while (off + 8 <= full_bytes) : (off += 8) {
            const word = bits.loadU64(bytes, off);
            bits.storeU64(&self.buf, pos, acc | (word << shift));
            acc = word >> rshift;
            pos += 8;
        }
        const rem_total_bits = bit_len - off * 8;
        if (rem_total_bits > 0) {
            const tail = bits.lowestBits(u64, bits.loadU64(bytes, off), @intCast(rem_total_bits));
            const low = acc | (tail << shift);
            bits.storeU64(&self.buf, pos, low);
            const total = bits_past_byte + @as(Bitlen, @intCast(rem_total_bits));
            const advance = total >> 3;
            pos += advance;
            acc = if (advance == 8) tail >> rshift else low >> @intCast(total & 56);
            bits_past_byte = total & 7;
        }
        self.pos = pos;
        self.acc = acc;
        self.bits_past_byte = bits_past_byte;
    }

    /// Stages one value per width; a width of zero writes nothing. Every
    /// `group` consecutive widths, counted from the start, must sum to at
    /// most 56 bits: such a group is joined first and takes one step of the
    /// accumulator and one store, and the steps are what the next write
    /// waits for. `group` is 1 for values of up to 56 bits. Keeps the
    /// accumulator in registers across the whole batch. Room for every
    /// value plus 8 bytes must have been reserved.
    inline fn joinGroup2(v0: u64, w0: Bitlen, v1: u64, w1: Bitlen) struct { u64, Bitlen } {
        return .{ v0 | (v1 << @intCast(w0)), w0 + w1 };
    }

    inline fn joinGroup4(v: [4]u64, w: [4]Bitlen) struct { u64, Bitlen } {
        const p0, const w01 = joinGroup2(v[0], w[0], v[1], w[1]);
        const p1, const w23 = joinGroup2(v[2], w[2], v[3], w[3]);
        return .{ p0 | (p1 << @intCast(w01)), w01 + w23 };
    }

    inline fn joinGroup8(v: [8]u64, w: [8]Bitlen) struct { u64, Bitlen } {
        const q0, const w03 = joinGroup4(v[0..4].*, w[0..4].*);
        const q1, const w47 = joinGroup4(v[4..8].*, w[4..8].*);
        return .{ q0 | (q1 << @intCast(w03)), w03 + w47 };
    }

    pub noinline fn writeBatchShort(self: *BitWriter, comptime V: type, comptime group: comptime_int, values: []const V, widths: []const u8) void {
        var pos = self.pos;
        var acc = self.acc;
        var bits_past_byte = self.bits_past_byte;
        var i: usize = 0;
        if (group > 1) {
            while (i + group <= values.len) : (i += group) {
                var joined: u64 = 0;
                var joined_width: Bitlen = 0;
                switch (group) {
                    2 => {
                        joined, joined_width = joinGroup2(values[i], widths[i], values[i + 1], widths[i + 1]);
                    },
                    4 => {
                        var v: [4]u64 = undefined;
                        var w: [4]Bitlen = undefined;
                        inline for (0..4) |j| {
                            v[j] = values[i + j];
                            w[j] = widths[i + j];
                        }
                        joined, joined_width = joinGroup4(v, w);
                    },
                    8 => {
                        var v: [8]u64 = undefined;
                        var w: [8]Bitlen = undefined;
                        inline for (0..8) |j| {
                            v[j] = values[i + j];
                            w[j] = widths[i + j];
                        }
                        joined, joined_width = joinGroup8(v, w);
                    },
                    else => inline for (0..group) |j| {
                        joined |= @as(u64, values[i + j]) << @intCast(joined_width);
                        joined_width += widths[i + j];
                    },
                }
                std.debug.assert(joined_width <= 56);
                acc |= joined << @intCast(bits_past_byte);
                bits.storeU64(&self.buf, pos, acc);
                const total = bits_past_byte + joined_width;
                pos += total >> 3;
                acc >>= @intCast(total & ~@as(Bitlen, 7));
                bits_past_byte = total & 7;
            }
        }
        for (values[i..], widths[i..]) |value, width| {
            std.debug.assert(width <= 56);
            acc |= @as(u64, value) << @intCast(bits_past_byte);
            bits.storeU64(&self.buf, pos, acc);
            const total = bits_past_byte + width;
            pos += total >> 3;
            acc >>= @intCast(total & ~@as(Bitlen, 7));
            bits_past_byte = total & 7;
        }
        self.pos = pos;
        self.acc = acc;
        self.bits_past_byte = bits_past_byte;
    }

    /// Writes `latents[k] - infos[bin_idxs[k]].lower` at width
    /// `infos[bin_idxs[k]].offset_bits` without staging stack arrays.
    pub noinline fn writeBatchFromBins(self: *BitWriter, comptime L: type, comptime group: comptime_int, latents: []const L, bin_idxs: []const u16, infos: anytype) void {
        var pos = self.pos;
        var acc = self.acc;
        var bits_past_byte = self.bits_past_byte;
        var i: usize = 0;
        if (group > 1) {
            while (i + group <= latents.len) : (i += group) {
                var v: [group]u64 = undefined;
                var w: [group]Bitlen = undefined;
                inline for (0..group) |j| {
                    const info = &infos[bin_idxs[i + j]];
                    v[j] = @intCast(latents[i + j] - info.lower);
                    w[j] = info.offset_bits;
                }
                const joined, const joined_width = switch (group) {
                    2 => joinGroup2(v[0], w[0], v[1], w[1]),
                    4 => joinGroup4(v, w),
                    8 => joinGroup8(v, w),
                    else => unreachable,
                };
                std.debug.assert(joined_width <= 56);
                acc |= joined << @intCast(bits_past_byte);
                bits.storeU64(&self.buf, pos, acc);
                const total = bits_past_byte + joined_width;
                pos += total >> 3;
                acc >>= @intCast(total & ~@as(Bitlen, 7));
                bits_past_byte = total & 7;
            }
        }
        for (latents[i..], bin_idxs[i..]) |latent, bin_idx| {
            const info = &infos[bin_idx];
            const width = info.offset_bits;
            std.debug.assert(width <= 56);
            acc |= @as(u64, @intCast(latent - info.lower)) << @intCast(bits_past_byte);
            bits.storeU64(&self.buf, pos, acc);
            const total = bits_past_byte + width;
            pos += total >> 3;
            acc >>= @intCast(total & ~@as(Bitlen, 7));
            bits_past_byte = total & 7;
        }
        self.pos = pos;
        self.acc = acc;
        self.bits_past_byte = bits_past_byte;
    }

    pub noinline fn writeBatchFromBinsLong(self: *BitWriter, latents: []const u64, bin_idxs: []const u16, infos: anytype) void {
        var pos = self.pos;
        var acc = self.acc;
        var bits_past_byte = self.bits_past_byte;
        for (latents, bin_idxs) |latent, bin_idx| {
            const info = &infos[bin_idx];
            const value = latent - info.lower;
            const width = info.offset_bits;
            std.debug.assert(width <= 64);
            const low = acc | (value << @intCast(bits_past_byte));
            bits.storeU64(&self.buf, pos, low);
            const total = bits_past_byte + width;
            const advance = total >> 3;
            pos += advance;
            const high = (value >> 1) >> @intCast(63 - bits_past_byte);
            const kept = low >> @intCast(total & 56);
            acc = if (advance == 8) high else kept;
            bits_past_byte = total & 7;
        }
        self.pos = pos;
        self.acc = acc;
        self.bits_past_byte = bits_past_byte;
    }

    /// Writes `latents[k] - lower` at constant width `width` without staging stack arrays.
    pub noinline fn writeBatchFixed(self: *BitWriter, comptime L: type, comptime group: comptime_int, latents: []const L, lower: L, width: Bitlen) void {
        if (comptime builtin.cpu.arch.endian() == .little) {
            if (lower == 0 and width == @bitSizeOf(L)) {
                const raw = std.mem.sliceAsBytes(latents);
                if (self.bits_past_byte == 0) {
                    @memcpy(self.buf[self.pos..][0..raw.len], raw);
                    self.pos += raw.len;
                    return;
                }
                var pos = self.pos;
                var acc = self.acc;
                const shift: u6 = @intCast(self.bits_past_byte);
                const rshift: u6 = @intCast(64 - self.bits_past_byte);
                var off: usize = 0;
                while (off + 8 <= raw.len) : (off += 8) {
                    const word = bits.loadU64(raw, off);
                    bits.storeU64(&self.buf, pos, acc | (word << shift));
                    acc = word >> rshift;
                    pos += 8;
                }
                while (off < raw.len) : (off += 1) {
                    acc |= @as(u64, raw[off]) << shift;
                    self.buf[pos] = @truncate(acc);
                    acc >>= 8;
                    pos += 1;
                }
                self.pos = pos;
                self.acc = acc;
                return;
            }
        }
        var pos = self.pos;
        var acc = self.acc;
        var bits_past_byte = self.bits_past_byte;
        var i: usize = 0;
        if (group > 1) {
            const joined_width = width * group;
            std.debug.assert(joined_width <= 56);
            while (i + group <= latents.len) : (i += group) {
                var v: [group]u64 = undefined;
                inline for (0..group) |j| v[j] = @intCast(latents[i + j] - lower);
                var joined: u64 = 0;
                switch (group) {
                    2 => joined = v[0] | (v[1] << @intCast(width)),
                    4 => joined = (v[0] | (v[1] << @intCast(width))) | ((v[2] | (v[3] << @intCast(width))) << @intCast(2 * width)),
                    8 => {
                        const w2 = 2 * width;
                        const w4 = 4 * width;
                        const q0 = (v[0] | (v[1] << @intCast(width))) | ((v[2] | (v[3] << @intCast(width))) << @intCast(w2));
                        const q1 = (v[4] | (v[5] << @intCast(width))) | ((v[6] | (v[7] << @intCast(width))) << @intCast(w2));
                        joined = q0 | (q1 << @intCast(w4));
                    },
                    else => unreachable,
                }
                acc |= joined << @intCast(bits_past_byte);
                bits.storeU64(&self.buf, pos, acc);
                const total = bits_past_byte + joined_width;
                pos += total >> 3;
                acc >>= @intCast(total & ~@as(Bitlen, 7));
                bits_past_byte = total & 7;
            }
        }
        for (latents[i..]) |latent| {
            std.debug.assert(width <= 56);
            acc |= @as(u64, @intCast(latent - lower)) << @intCast(bits_past_byte);
            bits.storeU64(&self.buf, pos, acc);
            const total = bits_past_byte + width;
            pos += total >> 3;
            acc >>= @intCast(total & ~@as(Bitlen, 7));
            bits_past_byte = total & 7;
        }
        self.pos = pos;
        self.acc = acc;
        self.bits_past_byte = bits_past_byte;
    }

    pub noinline fn writeBatchFixedLong(self: *BitWriter, latents: []const u64, lower: u64, width: Bitlen) void {
        if (comptime builtin.cpu.arch.endian() == .little) {
            if (lower == 0 and width == 64) {
                const raw = std.mem.sliceAsBytes(latents);
                if (self.bits_past_byte == 0) {
                    @memcpy(self.buf[self.pos..][0..raw.len], raw);
                    self.pos += raw.len;
                    return;
                }
                var pos = self.pos;
                var acc = self.acc;
                const shift: u6 = @intCast(self.bits_past_byte);
                const rshift: u6 = @intCast(64 - self.bits_past_byte);
                for (latents) |word| {
                    bits.storeU64(&self.buf, pos, acc | (word << shift));
                    acc = word >> rshift;
                    pos += 8;
                }
                self.pos = pos;
                self.acc = acc;
                return;
            }
        }
        var pos = self.pos;
        var acc = self.acc;
        var bits_past_byte = self.bits_past_byte;
        for (latents) |latent| {
            const value = latent - lower;
            std.debug.assert(width <= 64);
            const low = acc | (value << @intCast(bits_past_byte));
            bits.storeU64(&self.buf, pos, low);
            const total = bits_past_byte + width;
            const advance = total >> 3;
            pos += advance;
            const high = (value >> 1) >> @intCast(63 - bits_past_byte);
            const kept = low >> @intCast(total & 56);
            acc = if (advance == 8) high else kept;
            bits_past_byte = total & 7;
        }
        self.pos = pos;
        self.acc = acc;
        self.bits_past_byte = bits_past_byte;
    }

    /// How many values of up to `max_width` bits `writeBatchShort` may join.
    pub fn groupFor(max_width: Bitlen) enum { one, two, four, eight } {
        return switch (max_width) {
            0...7 => .eight,
            8...14 => .four,
            15...28 => .two,
            else => .one,
        };
    }

    /// Like `writeBatchShort` for 64-bit values of up to 64 bits each.
    pub noinline fn writeBatchLong(self: *BitWriter, values: []const u64, widths: []const u8) void {
        var pos = self.pos;
        var acc = self.acc;
        var bits_past_byte = self.bits_past_byte;
        for (values, widths) |value, width| {
            std.debug.assert(width <= 64);
            const low = acc | (value << @intCast(bits_past_byte));
            bits.storeU64(&self.buf, pos, low);
            // Up to 71 bits are pending, and the store took 64 of them.
            const total = bits_past_byte + width;
            const advance = total >> 3;
            pos += advance;
            // When all 8 stored bytes are complete, what is left are the
            // bits of the value that did not fit the word. Otherwise the
            // value did fit, and what is left is the unfinished byte.
            const high = (value >> 1) >> @intCast(63 - bits_past_byte);
            const kept = low >> @intCast(total & 56);
            acc = if (advance == 8) high else kept;
            bits_past_byte = total & 7;
        }
        self.pos = pos;
        self.acc = acc;
        self.bits_past_byte = bits_past_byte;
    }

    pub inline fn writeBool(self: *BitWriter, value: bool) void {
        self.writeUint(u1, @intFromBool(value), 1);
    }

    pub fn isAligned(self: *const BitWriter) bool {
        return self.bits_past_byte == 0;
    }

    /// Pads the unfinished byte with zero bits.
    pub fn finishByte(self: *BitWriter) void {
        if (self.bits_past_byte == 0) return;
        self.buf[self.pos] = @truncate(self.acc);
        self.pos += 1;
        self.acc = 0;
        self.bits_past_byte = 0;
    }

    /// Writes whole bytes. The writer must be byte-aligned.
    pub fn writeAlignedBytes(self: *BitWriter, bytes: []const u8) Error!void {
        std.debug.assert(self.isAligned());
        if (bytes.len <= max_reserve) {
            try self.reserve(bytes.len);
            @memcpy(self.buf[self.pos..][0..bytes.len], bytes);
            self.pos += bytes.len;
            return;
        }
        try self.flush();
        try self.emit(bytes);
    }

    /// Hands every complete staged byte to the output. The bits of an
    /// unfinished byte stay staged.
    pub fn flush(self: *BitWriter) Error!void {
        if (self.pos == 0) return;
        try self.emit(self.buf[0..self.pos]);
        self.pos = 0;
    }

    fn emit(self: *BitWriter, bytes: []const u8) Error!void {
        try self.out.writeAll(bytes);
        if (self.crc) |*crc| crc.update(bytes);
        self.bytes_written += bytes.len;
    }
};
