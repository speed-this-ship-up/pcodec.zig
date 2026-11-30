//! Bit-level input cursor over a byte slice or a `std.Io.Reader`.
//!
//! The decoder reads with unaligned 8-byte loads and therefore needs every
//! byte it may touch to be readable, even past the end of the data. A
//! `Source` hands out such views:
//!
//! * directly out of the slice or the reader's buffer while enough bytes are
//!   buffered there (no copy);
//! * out of its own zero-padded window near the end of the stream, or when
//!   the reader's buffer is smaller than the request.
//!
//! No request size is ever derived from the input: callers pass compile-time
//! bounded sizes, so a reader of any buffer capacity works and nothing in
//! here can trip an assertion of `std.Io.Reader`.
//!
//! One `Source` owns the position of one contiguous byte stream. Bytes it
//! pulled into its window are not handed back to the reader.

const std = @import("std");
const constants = @import("../constants.zig");
const BitReader = @import("bit_reader.zig").BitReader;
const Crc32c = @import("../checksum.zig").Crc32c;

pub const Source = struct {
    backing: Backing,
    /// Running checksum of every consumed byte while one is being taken.
    crc: ?Crc32c = null,
    /// When non-null, we are in `.slice` fast mode with a deferred checksum:
    /// all bytes from `crc_slice_start` up to `backing.slice.ptr` are hashed
    /// in a single ILP `crc.update` call at `enterWindow()` or `finishChecksum()`.
    crc_slice_start: ?[*]const u8 = null,
    /// Whole bytes consumed so far.
    consumed: u64 = 0,
    /// Bits consumed of the current byte.
    bits_past_byte: u3 = 0,
    /// True once the unconsumed bytes live in `window`.
    in_window: bool = false,
    /// True once the backing has no more bytes; only tracked in window mode,
    /// where `window[window_end..zeroed_to]` is then all zeros.
    at_end: bool = false,
    window_start: usize = 0,
    window_end: usize = 0,
    /// At the end, the bytes after the data are zeroed up to here, as far
    /// as a view has reached: zeroing the whole window every time cost a
    /// tenth of decoding a small chunk.
    zeroed_to: usize = 0,
    window: [window_capacity]u8 = undefined,

    const Backing = union(enum) {
        slice: []const u8,
        reader: *std.Io.Reader,
    };

    /// The largest view `begin` accepts.
    pub const max_view_len = 4096;
    const window_capacity = max_view_len;

    comptime {
        std.debug.assert(constants.max_batch_latent_var_size <= max_view_len);
    }

    pub const Error = error{ReadFailed};

    pub fn initSlice(bytes: []const u8) Source {
        return .{ .backing = .{ .slice = bytes } };
    }

    /// The bytes of `bytes` from `offset` on, the places of what is read
    /// counted from the start of `bytes`: a part of a file read on its own.
    pub fn initSliceAt(bytes: []const u8, offset: usize) Source {
        return .{ .backing = .{ .slice = bytes[offset..] }, .consumed = offset };
    }

    pub fn initReader(reader: *std.Io.Reader) Source {
        return .{ .backing = .{ .reader = reader } };
    }

    /// Starts a checksum over the bytes consumed from here on.
    pub fn startChecksum(self: *Source) void {
        std.debug.assert(self.isAligned());
        self.crc = .{};
        self.crc_slice_start = if (!self.in_window and self.backing == .slice) self.backing.slice.ptr else null;
    }

    inline fn flushDeferredChecksum(self: *Source) void {
        if (self.crc_slice_start) |start_ptr| {
            const end_ptr = self.backing.slice.ptr;
            const len = @intFromPtr(end_ptr) - @intFromPtr(start_ptr);
            self.crc.?.update(start_ptr[0..len]);
            self.crc_slice_start = null;
        }
    }

    /// Ends the checksum started by `startChecksum` and returns its value.
    pub fn finishChecksum(self: *Source) u32 {
        self.flushDeferredChecksum();
        const value = self.crc.?.final();
        self.crc = null;
        return value;
    }

    /// Whole bytes consumed since initialization.
    pub fn bytesConsumed(self: *const Source) u64 {
        return self.consumed;
    }

    pub fn isAligned(self: *const Source) bool {
        return self.bits_past_byte == 0;
    }

    /// Starts a bounded sequence of bit reads. The returned reader may touch
    /// `n_bytes` bytes from the current byte; `n_bytes` must cover everything
    /// the sequence can consume plus `constants.overshoot_padding`.
    pub inline fn begin(self: *Source, n_bytes: usize) Error!BitReader {
        std.debug.assert(n_bytes <= max_view_len);
        if (!self.in_window) {
            if (self.backing == .slice) {
                const bytes = self.backing.slice;
                if (bytes.len >= n_bytes) {
                    var reader = BitReader.init(bytes, bytes.len, self.bits_past_byte);
                    reader.origin = self.consumed;
                    return reader;
                }
            }
        }
        return self.beginSlow(n_bytes);
    }

    noinline fn beginSlow(self: *Source, n_bytes: usize) Error!BitReader {
        var reader = try self.view(n_bytes);
        reader.origin = self.consumed;
        return reader;
    }

    fn view(self: *Source, n_bytes: usize) Error!BitReader {
        if (!self.in_window) {
            if (try self.directView(n_bytes)) |bytes| return .init(bytes, bytes.len, self.bits_past_byte);
            self.enterWindow();
        }
        return self.windowView(n_bytes);
    }

    /// Ends the sequence started by `begin`: checks that it stayed inside the
    /// real data and consumes what it read.
    pub inline fn end(self: *Source, reader: *const BitReader) error{InsufficientData}!void {
        if (!self.in_window and self.backing == .slice) {
            if (reader.bit_idx > reader.unpadded_bit_size) {
                @branchHint(.cold);
                return error.InsufficientData;
            }
            const n_bytes = reader.bit_idx >> 3;
            self.bits_past_byte = @intCast(reader.bit_idx & 7);
            self.consumed += n_bytes;
            self.backing.slice = self.backing.slice[n_bytes..];
            return;
        }
        return self.endSlow(reader);
    }

    noinline fn endSlow(self: *Source, reader: *const BitReader) error{InsufficientData}!void {
        try reader.checkInBounds();
        const n_bytes = reader.bit_idx >> 3;
        self.bits_past_byte = @intCast(reader.bit_idx & 7);
        if (self.crc) |*crc| crc.update(reader.src[0..n_bytes]);
        self.consumed += n_bytes;
        if (self.in_window) {
            self.window_start += n_bytes;
            return;
        }
        switch (self.backing) {
            .slice => |*bytes| bytes.* = bytes.*[n_bytes..],
            .reader => |reader_ptr| reader_ptr.toss(n_bytes),
        }
    }

    /// Returns the next byte without consuming it, or null at the end of the
    /// stream. The source must be byte-aligned.
    pub fn peekByte(self: *Source) Error!?u8 {
        std.debug.assert(self.isAligned());
        const reader = try self.begin(1);
        return if (reader.unpadded_bit_size == 0) null else reader.src[0];
    }

    /// A view straight into the backing when it already holds `n_bytes`.
    fn directView(self: *Source, n_bytes: usize) Error!?[]const u8 {
        switch (self.backing) {
            .slice => |bytes| return if (bytes.len >= n_bytes) bytes else null,
            .reader => |reader| {
                if (reader.bufferedLen() >= n_bytes) return reader.buffered();
                // `fill` asserts on a too small buffer, so only ask for what
                // the buffer can hold.
                if (reader.buffer.len < n_bytes) return null;
                reader.fill(n_bytes) catch |err| switch (err) {
                    error.EndOfStream => return null,
                    error.ReadFailed => return error.ReadFailed,
                };
                return reader.buffered();
            },
        }
    }

    /// Moves the bytes buffered in the backing into the window.
    fn enterWindow(self: *Source) void {
        self.flushDeferredChecksum();
        const buffered: []const u8 = switch (self.backing) {
            .slice => |bytes| bytes,
            .reader => |reader| reader.buffered(),
        };
        std.debug.assert(buffered.len <= window_capacity);
        @memcpy(self.window[0..buffered.len], buffered);
        self.window_start = 0;
        self.window_end = buffered.len;
        self.in_window = true;
        switch (self.backing) {
            .slice => |*bytes| {
                bytes.* = bytes.*[bytes.len..];
                self.markEnd();
            },
            .reader => |reader| reader.tossBuffered(),
        }
    }

    fn markEnd(self: *Source) void {
        self.at_end = true;
        self.zeroed_to = self.window_end;
    }

    fn windowView(self: *Source, n_bytes: usize) Error!BitReader {
        if (self.window_start + n_bytes > window_capacity) self.compact();
        if (!self.at_end and self.window_end - self.window_start < n_bytes) try self.pull(n_bytes);
        const unpadded = self.window_end - self.window_start;
        const len = @max(unpadded, n_bytes);
        const view_end = self.window_start + len;
        if (self.at_end and self.zeroed_to < view_end) {
            @memset(self.window[self.zeroed_to..view_end], 0);
            self.zeroed_to = view_end;
        }
        return .init(self.window[self.window_start..][0..len], unpadded, self.bits_past_byte);
    }

    fn compact(self: *Source) void {
        const len = self.window_end - self.window_start;
        const old_end = self.window_end;
        @memmove(self.window[0..len], self.window[self.window_start..self.window_end]);
        self.window_start = 0;
        self.window_end = len;
        // What was data behind the new end is zeros again; what was zeros
        // behind the old end still is.
        if (self.at_end) @memset(self.window[len..old_end], 0);
    }

    /// Reads from the reader until the window holds `n_bytes` or the stream
    /// ends.
    fn pull(self: *Source, n_bytes: usize) Error!void {
        const reader = self.backing.reader;
        const dst = self.window[self.window_end .. self.window_start + n_bytes];
        const got = try reader.readSliceShort(dst);
        self.window_end += got;
        if (got < dst.len) self.markEnd();
    }
};
