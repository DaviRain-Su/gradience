//! Base58 (Bitcoin alphabet) used by Solana for Pubkey, Signature, Hash.
//!
//! Encodes by repeated big-integer division by 58. Leading zero bytes map to
//! leading '1' characters and vice-versa.

const std = @import("std");

pub const ALPHABET = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";

pub const DecodeError = error{
    InvalidCharacter,
    OutputBufferTooSmall,
};

/// Build the inverse alphabet at comptime.
const inverse: [128]i8 = blk: {
    var tbl: [128]i8 = @splat(-1);
    var i: u8 = 0;
    while (i < ALPHABET.len) : (i += 1) {
        tbl[ALPHABET[i]] = @intCast(i);
    }
    break :blk tbl;
};

/// Encode `input` to base58 into `out`. Returns the slice of `out` that
/// was written. `out.len` must be at least `encodedLenUpperBound(input.len)`.
pub fn encode(input: []const u8, out: []u8) ![]u8 {
    if (input.len == 0) return out[0..0];

    // Count leading zeros — each becomes a leading '1'.
    var leading_zeros: usize = 0;
    while (leading_zeros < input.len and input[leading_zeros] == 0) : (leading_zeros += 1) {}

    const upper_bound = encodedLenUpperBound(input.len);
    if (out.len < upper_bound) return DecodeError.OutputBufferTooSmall;

    // Temporary digit buffer for base-58 representation, most-significant first.
    var digits: [encodedLenUpperBound(64)]u8 = undefined; // up to 64 input bytes
    if (input.len > 64) {
        // For larger inputs, fall back to heap path — not used by Solana,
        // but keep API honest.
        return error.OutputBufferTooSmall;
    }
    var digit_len: usize = 0;

    for (input[leading_zeros..]) |byte_in| {
        var carry: u32 = byte_in;
        var i: usize = 0;
        while (i < digit_len) : (i += 1) {
            const idx = digit_len - 1 - i;
            const v: u32 = @as(u32, digits[idx]) * 256 + carry;
            digits[idx] = @intCast(v % 58);
            carry = v / 58;
        }
        while (carry > 0) {
            // Shift right to make room at the front.
            var j: usize = digit_len;
            while (j > 0) : (j -= 1) digits[j] = digits[j - 1];
            digits[0] = @intCast(carry % 58);
            carry /= 58;
            digit_len += 1;
        }
    }

    var pos: usize = 0;
    while (pos < leading_zeros) : (pos += 1) out[pos] = ALPHABET[0];
    var k: usize = 0;
    while (k < digit_len) : (k += 1) {
        out[pos] = ALPHABET[digits[k]];
        pos += 1;
    }
    return out[0..pos];
}

pub fn encodedLenUpperBound(input_len: usize) usize {
    // log(256)/log(58) ≈ 1.366. Use 138/100 for safety.
    return (input_len * 138) / 100 + 1;
}

/// Decode base58 `input` into `out`. Returns the slice of `out` that was
/// written. `out.len` must be at least `decodedLenUpperBound(input.len)`.
pub fn decode(input: []const u8, out: []u8) ![]u8 {
    if (input.len == 0) return out[0..0];

    var leading_ones: usize = 0;
    while (leading_ones < input.len and input[leading_ones] == ALPHABET[0]) : (leading_ones += 1) {}

    var bytes_buf: [128]u8 = undefined; // sufficient for any Solana-size key
    if (decodedLenUpperBound(input.len) > bytes_buf.len) {
        return DecodeError.OutputBufferTooSmall;
    }
    var byte_len: usize = 0;

    for (input) |c| {
        if (c >= inverse.len) return DecodeError.InvalidCharacter;
        const v = inverse[c];
        if (v < 0) return DecodeError.InvalidCharacter;
        var carry: u32 = @intCast(v);

        var i: usize = 0;
        while (i < byte_len) : (i += 1) {
            const idx = byte_len - 1 - i;
            const x: u32 = @as(u32, bytes_buf[idx]) * 58 + carry;
            bytes_buf[idx] = @intCast(x & 0xff);
            carry = x >> 8;
        }
        while (carry > 0) {
            var j: usize = byte_len;
            while (j > 0) : (j -= 1) bytes_buf[j] = bytes_buf[j - 1];
            bytes_buf[0] = @intCast(carry & 0xff);
            carry >>= 8;
            byte_len += 1;
        }
    }

    const total_len = leading_ones + byte_len;
    if (out.len < total_len) return DecodeError.OutputBufferTooSmall;

    var pos: usize = 0;
    while (pos < leading_ones) : (pos += 1) out[pos] = 0;
    @memcpy(out[pos..][0..byte_len], bytes_buf[0..byte_len]);
    return out[0..total_len];
}

pub fn decodedLenUpperBound(input_len: usize) usize {
    return input_len; // bytes-per-base58-char ≤ 1
}

test "encode/decode round-trip" {
    var enc_buf: [64]u8 = undefined;
    var dec_buf: [64]u8 = undefined;
    const cases = [_][]const u8{
        "",
        "\x00",
        "\x00\x00\x00abc",
        "hello world",
        &[_]u8{ 0xde, 0xad, 0xbe, 0xef, 0xfe, 0xed, 0xfa, 0xce },
    };
    for (cases) |raw| {
        const encoded = try encode(raw, &enc_buf);
        const decoded = try decode(encoded, &dec_buf);
        try std.testing.expectEqualSlices(u8, raw, decoded);
    }
}

test "encode known Solana pubkey vector" {
    // System Program ID is 32 zero bytes → "11111111111111111111111111111111"
    var enc_buf: [64]u8 = undefined;
    const zeros: [32]u8 = @splat(0);
    const encoded = try encode(&zeros, &enc_buf);
    try std.testing.expectEqualStrings("11111111111111111111111111111111", encoded);
}

test "decode known Solana pubkey vector" {
    var dec_buf: [32]u8 = undefined;
    const decoded = try decode(
        "11111111111111111111111111111111",
        &dec_buf,
    );
    try std.testing.expectEqual(@as(usize, 32), decoded.len);
    for (decoded) |b| try std.testing.expectEqual(@as(u8, 0), b);
}

test "decode Phoenix program id" {
    // EtrnLzgbS7nMMy5fbD42kXiUzGg8XQzJ972Xtk1cjWih should decode to 32 bytes.
    var dec_buf: [32]u8 = undefined;
    const decoded = try decode(
        "EtrnLzgbS7nMMy5fbD42kXiUzGg8XQzJ972Xtk1cjWih",
        &dec_buf,
    );
    try std.testing.expectEqual(@as(usize, 32), decoded.len);
}
