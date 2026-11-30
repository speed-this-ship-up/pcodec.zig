//! The chunk index of a standalone file: where each chunk starts and which
//! number it starts with. With it the chunks can be decoded on several
//! threads, and a range of numbers read without the chunks before it; the
//! format itself records neither, so without it a chunk's end is found only
//! by decoding it.
//!
//! The index follows the termination byte. The reference implementation
//! stops at that byte and reads such a file as it would one without the
//! index. A reader finds the index from the end of the file:
//!
//!   entries    chunks + 1 entries of 16 bytes, little-endian u64 each:
//!              the offset of the chunk in the file, then the index of its
//!              first number; the last entry gives the offset of the
//!              termination byte and the count of numbers in the file
//!   checksum   u32, the CRC-32C of the entries
//!   count      u32, the number of entries
//!   version    u8, 1
//!   reserved   3 bytes of zero
//!   magic      the 8 bytes "pcoindex"
//!
//! An index that is there is checked against the file in full, and one
//! that does not fit is corruption: the reader never goes where a damaged
//! index points.

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("errors.zig");
const Crc32c = @import("checksum.zig").Crc32c;
const Diagnostics = errors.Diagnostics;

pub const magic = "pcoindex".*;
pub const version: u8 = 1;
pub const entry_size = 16;
pub const footer_size = 20;
/// The most numbers a standalone chunk holds (24 bits of count).
const max_chunk_n: u64 = 1 << 24;
/// The fewest bytes a standalone chunk takes: its type byte and count.
const min_chunk_size = 4;

/// The size of the index of a file of `chunk_count` chunks, or null if it
/// does not fit a `usize`.
pub fn size(chunk_count: usize) ?usize {
    const entries = std.math.mul(usize, std.math.add(usize, chunk_count, 1) catch return null, entry_size) catch return null;
    return std.math.add(usize, entries, footer_size) catch null;
}

pub const Entry = struct {
    /// Where the chunk starts in the file.
    offset: u64,
    /// The index of its first number in the file.
    first: u64,
};

/// Collects the entries while the chunks are written, and writes the index
/// after the termination byte.
pub const Builder = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// Where the next chunk starts, and its first number.
    next: Entry,

    /// For a file whose header takes `header_size` bytes.
    pub fn init(header_size: u64) Builder {
        return .{ .next = .{ .offset = header_size, .first = 0 } };
    }

    pub fn deinit(self: *Builder, gpa: Allocator) void {
        self.entries.deinit(gpa);
        self.* = undefined;
    }

    /// Records the chunk just written: `n` numbers in `bytes` bytes.
    pub fn add(self: *Builder, gpa: Allocator, bytes: u64, n: u64) Allocator.Error!void {
        try self.entries.append(gpa, self.next);
        self.next.offset += bytes;
        self.next.first += n;
    }

    /// Writes the index. The termination byte must come right before it.
    pub fn write(self: *const Builder, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var crc: Crc32c = .{};
        for (self.entries.items) |entry| try writeEntry(writer, &crc, entry);
        try writeEntry(writer, &crc, self.next);
        var footer: [footer_size]u8 = @splat(0);
        std.mem.writeInt(u32, footer[0..4], crc.final(), .little);
        std.mem.writeInt(u32, footer[4..8], @intCast(self.entries.items.len + 1), .little);
        footer[8] = version;
        footer[12..20].* = magic;
        try writer.writeAll(&footer);
    }

    fn writeEntry(writer: *std.Io.Writer, crc: *Crc32c, entry: Entry) std.Io.Writer.Error!void {
        var bytes: [entry_size]u8 = undefined;
        std.mem.writeInt(u64, bytes[0..8], entry.offset, .little);
        std.mem.writeInt(u64, bytes[8..16], entry.first, .little);
        crc.update(&bytes);
        try writer.writeAll(&bytes);
    }
};

/// The last bytes of a file that has an index.
pub const Footer = struct {
    checksum: u32,
    entry_count: u32,

    /// The footer in the last `footer_size` bytes of a file, or null if the
    /// file has no index there. The caller knows where the footer is, and
    /// `errors.locate`s a failure there.
    pub fn parse(bytes: *const [footer_size]u8, diag: ?*Diagnostics) error{Corruption}!?Footer {
        if (!std.mem.eql(u8, bytes[12..20], &magic)) return null;
        if (bytes[8] != version or !std.mem.allEqual(u8, bytes[9..12], 0)) return errors.corruption(diag, .invalid_index);
        const footer: Footer = .{
            .checksum = std.mem.readInt(u32, bytes[0..4], .little),
            .entry_count = std.mem.readInt(u32, bytes[4..8], .little),
        };
        if (footer.entry_count == 0) return errors.corruption(diag, .invalid_index);
        return footer;
    }

    /// The bytes of the entries, which come right before the footer.
    pub fn entriesSize(self: Footer) u64 {
        return @as(u64, self.entry_count) * entry_size;
    }
};

/// An index whose entries were checked against the file.
pub const Index = struct {
    /// The entries as the file stores them.
    entries: []const u8,

    pub fn chunkCount(self: Index) usize {
        return self.entries.len / entry_size - 1;
    }

    /// Entry `i`; `chunkCount()` gives the end of the last chunk.
    pub fn entry(self: Index, i: usize) Entry {
        const bytes = self.entries[i * entry_size ..][0..entry_size];
        return .{ .offset = std.mem.readInt(u64, bytes[0..8], .little), .first = std.mem.readInt(u64, bytes[8..16], .little) };
    }

    /// The count of numbers in the file.
    pub fn numberCount(self: Index) u64 {
        return self.entry(self.chunkCount()).first;
    }

    /// The chunk that holds number `number`, which is below `numberCount()`.
    pub fn chunkOf(self: Index, number: u64) usize {
        std.debug.assert(number < self.numberCount());
        var lo: usize = 0;
        var hi: usize = self.chunkCount();
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (self.entry(mid).first <= number) lo = mid else hi = mid;
        }
        return lo;
    }

    /// Checks `entries` against a file of `file_size` bytes whose header
    /// ends at `header_end`: every chunk lies between the header and the
    /// termination byte, holds between 1 and 2^24 numbers, and follows the
    /// one before it. The caller has checked that the byte before the
    /// entries is the termination byte.
    pub fn check(entries: []const u8, footer: Footer, file_size: u64, header_end: u64, diag: ?*Diagnostics) error{Corruption}!Index {
        const index_start = file_size -| footer.entriesSize() -| footer_size;
        if (entries.len != footer.entriesSize()) return errors.corruptionAt(diag, .invalid_index, index_start);
        if (Crc32c.hash(entries) != footer.checksum) return errors.corruptionAt(diag, .invalid_index, index_start);
        const index: Index = .{ .entries = entries };
        var previous: Entry = .{ .offset = header_end, .first = 0 };
        for (0..index.chunkCount() + 1) |i| {
            const current = index.entry(i);
            const is_first = i == 0;
            const chunk_ok = if (is_first)
                current.offset == header_end and current.first == 0
            else
                current.offset -| previous.offset >= min_chunk_size and current.offset > previous.offset and
                    current.first > previous.first and current.first - previous.first <= max_chunk_n;
            if (!chunk_ok) return errors.corruptionAt(diag, .invalid_index, index_start + i * entry_size);
            previous = current;
        }
        // The last entry is the termination byte, right before the index.
        if (previous.offset + 1 != index_start) return errors.corruptionAt(diag, .invalid_index, index_start + index.chunkCount() * entry_size);
        return index;
    }
};

/// The index of `file`, a whole standalone file whose header ends at
/// `header_end`, or null if it has none.
pub fn find(file: []const u8, header_end: u64, diag: ?*Diagnostics) error{Corruption}!?Index {
    if (file.len < footer_size) return null;
    const footer_at = file.len - footer_size;
    const footer = Footer.parse(file[footer_at..][0..footer_size], diag) catch |err| {
        errors.locate(diag, err, footer_at);
        return err;
    } orelse return null;
    // The header, the termination byte, the entries and the footer.
    const needed = std.math.add(u64, header_end + 1 + footer_size, footer.entriesSize()) catch return errors.corruptionAt(diag, .invalid_index, footer_at);
    if (needed > file.len) return errors.corruptionAt(diag, .invalid_index, footer_at);
    // No more than the file, which is in memory.
    const entries_size: usize = @intCast(footer.entriesSize());
    const entries_start = file.len - footer_size - entries_size;
    if (file[entries_start - 1] != 0) return errors.corruptionAt(diag, .invalid_index, entries_start - 1);
    return try Index.check(file[entries_start..][0..entries_size], footer, file.len, header_end, diag);
}

test "an index written by the builder is found and read back" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const header = "HEADER";
    try out.writer.writeAll(header);
    var builder: Builder = .init(header.len);
    defer builder.deinit(gpa);
    for ([_]u64{ 10, 7, 300 }, [_]u64{ 5, 1, 1000 }) |bytes, n| {
        try out.writer.splatByteAll('c', @intCast(bytes));
        try builder.add(gpa, bytes, n);
    }
    try out.writer.writeByte(0);
    try builder.write(&out.writer);
    try std.testing.expectEqual(size(3).?, out.written().len - header.len - 317 - 1);

    const index = (try find(out.written(), header.len, null)).?;
    try std.testing.expectEqual(@as(usize, 3), index.chunkCount());
    try std.testing.expectEqual(@as(u64, 1006), index.numberCount());
    try std.testing.expectEqual(Entry{ .offset = 6 + 10, .first = 5 }, index.entry(1));
    for ([_]u64{ 0, 4, 5, 6, 1005 }, [_]usize{ 0, 0, 1, 2, 2 }) |number, chunk| try std.testing.expectEqual(chunk, index.chunkOf(number));
    // A file without one, and one whose index was damaged anywhere.
    try std.testing.expectEqual(@as(?Index, null), try find(out.written()[0 .. header.len + 318], header.len, null));
    const bytes = try gpa.dupe(u8, out.written());
    defer gpa.free(bytes);
    for (header.len + 318..bytes.len - 8) |at| {
        bytes[at] ^= 0x10;
        defer bytes[at] ^= 0x10;
        try std.testing.expectError(error.Corruption, find(bytes, header.len, null));
    }
}
