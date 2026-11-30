//! Tests of the public declarations of `checksum.zig`.

const std = @import("std");
const Crc32c = @import("checksum.zig").Crc32c;
const expectEqual = std.testing.expectEqual;

test "Crc32c.hash matches the published check values" {
    // The CRC-32C check value of the catalogue of parametrised CRC algorithms.
    try expectEqual(@as(u32, 0xE3069283), Crc32c.hash("123456789"));
    // RFC 3720 appendix B.4: 32 bytes of zeros and 32 bytes of ones.
    const zeros: [32]u8 = @splat(0);
    const ones: [32]u8 = @splat(0xff);
    try expectEqual(@as(u32, 0x8A9136AA), Crc32c.hash(&zeros));
    try expectEqual(@as(u32, 0x62A8AB43), Crc32c.hash(&ones));
}

test "Crc32c of empty input is zero" {
    try expectEqual(@as(u32, 0), Crc32c.hash(""));
    const crc: Crc32c = .{};
    try expectEqual(@as(u32, 0), crc.final());
}

test "Crc32c.update is independent of how the input is split" {
    const text = "the quick brown fox jumps over the lazy dog, twice over";
    const whole = Crc32c.hash(text);
    for (0..text.len + 1) |split| {
        var crc: Crc32c = .{};
        crc.update(text[0..split]);
        crc.update(text[split..]);
        try expectEqual(whole, crc.final());
    }
    try expectEqual(@as(usize, 4), Crc32c.size);
}
