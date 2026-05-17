//! Solana's "short_vec" compact-u16 encoding for message vector lengths.
//!
//! Wire format: each byte carries 7 bits of payload; MSB=1 means "another
//! byte follows". Encoded length is 1..3 bytes for values 0..65535.
//!
//! Distinct from LEB128: u16-only range, fixed third byte (just 2 payload bits).

const std = @import("std");
const assert = std.debug.assert;

/// Maximum bytes in a short-vec encoding (u16 -> at most 3 bytes).
pub const encoded_bytes_max: usize = 3;

/// Encode `value` into `out`. Returns the slice that was written.
/// Asserts: `out.len >= encoded_bytes_max` so we never need to check
/// per-branch length — callers in this codebase always pass a 3-byte buffer.
pub fn encode(value: u16, out: []u8) []u8 {
    assert(out.len >= encoded_bytes_max);

    if (value < 0x80) {
        out[0] = @intCast(value);
        assert(out[0] & 0x80 == 0); // single-byte form: MSB must be clear
        return out[0..1];
    }
    if (value < 0x4000) {
        out[0] = @as(u8, @intCast(value & 0x7f)) | 0x80;
        out[1] = @intCast((value >> 7) & 0x7f);
        assert(out[0] & 0x80 != 0 and out[1] & 0x80 == 0);
        return out[0..2];
    }
    out[0] = @as(u8, @intCast(value & 0x7f)) | 0x80;
    out[1] = @as(u8, @intCast((value >> 7) & 0x7f)) | 0x80;
    out[2] = @intCast((value >> 14) & 0x03); // top 2 bits only
    assert(out[0] & 0x80 != 0 and out[1] & 0x80 != 0 and out[2] & 0xfc == 0);
    return out[0..3];
}

/// Bytes required to encode `value`.
pub fn encoded_len(value: u16) usize {
    if (value < 0x80) return 1;
    if (value < 0x4000) return 2;
    return 3;
}

pub const Decoded = struct {
    value: u16,
    bytes_consumed: usize,
};

pub const DecodeError = error{
    UnexpectedEnd,
    InvalidShortVec,
};

/// Decode a short-vec from the front of `input`.
pub fn decode(input: []const u8) DecodeError!Decoded {
    if (input.len == 0) return error.UnexpectedEnd;

    const b0 = input[0];
    if (b0 & 0x80 == 0) {
        const out: Decoded = .{ .value = b0, .bytes_consumed = 1 };
        assert(out.value < 0x80);
        return out;
    }

    if (input.len < 2) return error.UnexpectedEnd;
    const b1 = input[1];
    if (b1 & 0x80 == 0) {
        const value: u16 = @as(u16, b0 & 0x7f) | (@as(u16, b1) << 7);
        const out: Decoded = .{ .value = value, .bytes_consumed = 2 };
        assert(out.value >= 0x80 and out.value < 0x4000);
        return out;
    }

    if (input.len < 3) return error.UnexpectedEnd;
    const b2 = input[2];
    if (b2 & 0xfc != 0) return error.InvalidShortVec; // bits 2..7 must be zero
    const value: u16 = @as(u16, b0 & 0x7f) |
        (@as(u16, b1 & 0x7f) << 7) |
        (@as(u16, b2) << 14);
    const out: Decoded = .{ .value = value, .bytes_consumed = 3 };
    assert(out.value >= 0x4000);
    return out;
}

test "short_vec round trip across boundaries" {
    var buf: [encoded_bytes_max]u8 = undefined;
    const cases = [_]u16{ 0, 1, 0x7f, 0x80, 0xff, 0x3fff, 0x4000, 0xffff };
    for (cases) |v| {
        const enc = encode(v, &buf);
        try std.testing.expectEqual(encoded_len(v), enc.len);
        const dec = try decode(enc);
        try std.testing.expectEqual(v, dec.value);
        try std.testing.expectEqual(enc.len, dec.bytes_consumed);
    }
}

test "short_vec known encodings" {
    var buf: [encoded_bytes_max]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{0x00}, encode(0, &buf));
    try std.testing.expectEqualSlices(u8, &.{0x7f}, encode(127, &buf));
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0x01 }, encode(128, &buf));
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 0x03 }, encode(65535, &buf));
}

test "decode rejects malformed third byte" {
    // Third byte has bits 2..7 set — must reject.
    const bad = [_]u8{ 0x80, 0x80, 0xff };
    try std.testing.expectError(error.InvalidShortVec, decode(&bad));
}

test "decode rejects truncated input" {
    try std.testing.expectError(error.UnexpectedEnd, decode(&.{}));
    try std.testing.expectError(error.UnexpectedEnd, decode(&.{0x80}));
    try std.testing.expectError(error.UnexpectedEnd, decode(&.{ 0x80, 0x80 }));
}
