//! Solana's "short_vec" compact-u16 encoding for message vector lengths.
//!
//! Each byte holds 7 bits; the MSB indicates a continuation byte.
//! Encoded length is 1..3 bytes for values 0..65535.
//!
//! Notable difference from LEB128: only u16 range, distinct from regular varint.

const std = @import("std");

pub fn encode(value: u16, out: []u8) ![]u8 {
    if (value < 0x80) {
        if (out.len < 1) return error.BufferTooSmall;
        out[0] = @intCast(value);
        return out[0..1];
    }
    if (value < 0x4000) {
        if (out.len < 2) return error.BufferTooSmall;
        out[0] = @as(u8, @intCast(value & 0x7f)) | 0x80;
        out[1] = @intCast((value >> 7) & 0x7f);
        return out[0..2];
    }
    if (out.len < 3) return error.BufferTooSmall;
    out[0] = @as(u8, @intCast(value & 0x7f)) | 0x80;
    out[1] = @as(u8, @intCast((value >> 7) & 0x7f)) | 0x80;
    out[2] = @intCast((value >> 14) & 0x03); // top 2 bits only
    return out[0..3];
}

pub fn encodedLen(value: u16) usize {
    if (value < 0x80) return 1;
    if (value < 0x4000) return 2;
    return 3;
}

pub const Decoded = struct {
    value: u16,
    consumed: usize,
};

pub fn decode(input: []const u8) !Decoded {
    if (input.len == 0) return error.UnexpectedEnd;
    const b0 = input[0];
    if (b0 & 0x80 == 0) return .{ .value = b0, .consumed = 1 };

    if (input.len < 2) return error.UnexpectedEnd;
    const b1 = input[1];
    if (b1 & 0x80 == 0) {
        return .{
            .value = @as(u16, b0 & 0x7f) | (@as(u16, b1) << 7),
            .consumed = 2,
        };
    }

    if (input.len < 3) return error.UnexpectedEnd;
    const b2 = input[2];
    if (b2 & 0xfc != 0) return error.InvalidShortVec; // bits 2..7 must be zero
    return .{
        .value = @as(u16, b0 & 0x7f) | (@as(u16, b1 & 0x7f) << 7) | (@as(u16, b2) << 14),
        .consumed = 3,
    };
}

test "short_vec round trip across boundaries" {
    var buf: [3]u8 = undefined;
    const cases = [_]u16{ 0, 1, 0x7f, 0x80, 0xff, 0x3fff, 0x4000, 0xffff };
    for (cases) |v| {
        const enc = try encode(v, &buf);
        try std.testing.expectEqual(encodedLen(v), enc.len);
        const dec = try decode(enc);
        try std.testing.expectEqual(v, dec.value);
        try std.testing.expectEqual(enc.len, dec.consumed);
    }
}

test "short_vec known encodings" {
    var buf: [3]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{0x00}, try encode(0, &buf));
    try std.testing.expectEqualSlices(u8, &.{0x7f}, try encode(127, &buf));
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0x01 }, try encode(128, &buf));
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 0x03 }, try encode(65535, &buf));
}
