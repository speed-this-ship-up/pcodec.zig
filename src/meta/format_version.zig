//! The version of the wrapped format, written once per file.

const std = @import("std");
const BitReader = @import("../io/bit_reader.zig").BitReader;
const BitWriter = @import("../io/bit_writer.zig").BitWriter;
const errors = @import("../errors.zig");
const Diagnostics = errors.Diagnostics;

/// A decompressor that supports `a.b` reading a file of version `c.d`:
/// * `a < c`: it cannot read the file;
/// * `a == c, b < d`: it might, unless the file uses an addition it lacks;
/// * otherwise it can.
pub const FormatVersion = struct {
    major: u8,
    minor: u8,

    /// The version this library writes unless an extension is requested.
    /// Readable by the reference implementation.
    pub const current: FormatVersion = .{ .major = 4, .minor = 1 };
    /// The pcodec.zig dialect: `current` plus the additions documented in
    /// `docs/format-extensions.md`. Never written unless an extension is
    /// explicitly enabled; the reference implementation rejects it.
    pub const extended: FormatVersion = .{ .major = 4, .minor = extension_bit | extension_revision };

    /// Set in the minor version of every extended file.
    pub const extension_bit: u8 = 0x80;
    /// The newest revision of the extensions this library reads and writes.
    pub const extension_revision: u8 = 1;
    pub const max_encoded_size = 2;

    pub fn isExtended(self: FormatVersion) bool {
        return self.major == current.major and self.minor & extension_bit != 0;
    }

    /// Versions before 3 stored only a consecutive delta order.
    pub fn supportsDeltaVariants(self: FormatVersion) bool {
        return self.major >= 3;
    }

    /// Version 0 had a different encoding of the GCD mode that is no longer
    /// readable.
    pub fn usedOldGcds(self: FormatVersion) bool {
        return self.major == 0;
    }

    pub fn eql(a: FormatVersion, b: FormatVersion) bool {
        return a.major == b.major and a.minor == b.minor;
    }

    /// Reads the version from an aligned reader with at least
    /// `max_encoded_size` readable bytes. Fails with `Corruption` on a major
    /// version or a revision of the extensions this library cannot read.
    pub fn read(reader: *BitReader, diag: ?*Diagnostics) error{ InsufficientData, Corruption }!FormatVersion {
        const major = (try reader.readAlignedBytes(1))[0];
        const minor = if (major >= 4) (try reader.readAlignedBytes(1))[0] else 0;
        if (major > current.major) return errors.corruption(diag, .unsupported_format_version);
        const version: FormatVersion = .{ .major = major, .minor = minor };
        // A newer minor version of the base format is read as far as it
        // goes, as the format intends. A newer revision of the extensions
        // is not: nothing says its additions can be told apart.
        if (version.isExtended() and !isKnownRevision(minor)) return errors.corruption(diag, .unsupported_format_version);
        return version;
    }

    /// Whether the low bits of an extended version byte name a revision
    /// this library reads.
    pub fn isKnownRevision(version_byte: u8) bool {
        const revision = version_byte & ~extension_bit;
        return revision >= 1 and revision <= extension_revision;
    }

    /// Writes the two version bytes. Room for them must be reserved.
    pub fn write(self: FormatVersion, writer: *BitWriter) void {
        std.debug.assert(self.major >= 4);
        writer.writeUint(u8, self.major, 8);
        writer.writeUint(u8, self.minor, 8);
    }
};
