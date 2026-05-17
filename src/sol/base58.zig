//! Base58 (Bitcoin alphabet) used by Solana for Pubkey, Signature, Hash.
//!
//! Encodes by repeated big-integer division by 58. Leading zero bytes map
//! to leading '1' characters and vice-versa.
//!
//! Why this implementation: pre-allocated scratch on the stack, no heap.
//! Solana keys are 32 bytes, signatures 64 bytes — fits trivially in the
//! 128-byte internal buffers used by `decode`. `encode` works directly in
//! the caller's `out` slice plus a `[encoded_len_upper_bound(64)]` stack
//! buffer for digit accumulation.

const std = @import("std");
const assert = std.debug.assert;

pub const ALPHABET = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";

pub const DecodeError = error{
    InvalidCharacter,
    OutputBufferTooSmall,
};

pub const EncodeError = error{
    OutputBufferTooSmall,
};

/// Largest base58 input we accept without heap allocation. Solana
/// pubkeys / signatures fit in 64 bytes; this leaves margin for ed25519
/// signatures (64) and the longest field anyone would reasonably encode.
pub const input_bytes_max: usize = 64;

/// Comptime inverse alphabet (-1 marks "not a base58 character").
const inverse: [128]i8 = blk: {
    var table: [128]i8 = @splat(-1);
    var i: u8 = 0;
    while (i < ALPHABET.len) : (i += 1) {
        table[ALPHABET[i]] = @intCast(i);
    }
    break :blk table;
};

/// Upper bound on encoded length: log(256)/log(58) ≈ 1.366, so 138/100 + 1.
pub fn encoded_len_upper_bound(input_len: usize) usize {
    return (input_len * 138) / 100 + 1;
}

/// Upper bound on decoded length: each base58 char decodes to ≤ 1 byte.
pub fn decoded_len_upper_bound(input_len: usize) usize {
    return input_len;
}

/// Encode `input` to base58 into `out`. Returns the slice that was
/// written. `out.len` must be at least `encoded_len_upper_bound(input.len)`.
pub fn encode(input: []const u8, out: []u8) EncodeError![]u8 {
    if (input.len == 0) return out[0..0];
    if (input.len > input_bytes_max) return error.OutputBufferTooSmall;

    var leading_zeros: usize = 0;
    while (leading_zeros < input.len and input[leading_zeros] == 0) {
        leading_zeros += 1;
    }
    assert(leading_zeros <= input.len);

    const upper_bound = encoded_len_upper_bound(input.len);
    if (out.len < upper_bound) return error.OutputBufferTooSmall;

    var digits: [encoded_len_upper_bound(input_bytes_max)]u8 = undefined;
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
            // Shift the existing digits right by one slot.
            var j: usize = digit_len;
            while (j > 0) : (j -= 1) digits[j] = digits[j - 1];
            digits[0] = @intCast(carry % 58);
            carry /= 58;
            digit_len += 1;
            assert(digit_len <= digits.len);
        }
    }

    var pos: usize = 0;
    while (pos < leading_zeros) : (pos += 1) out[pos] = ALPHABET[0];
    var k: usize = 0;
    while (k < digit_len) : (k += 1) {
        out[pos] = ALPHABET[digits[k]];
        pos += 1;
    }
    assert(pos == leading_zeros + digit_len);
    assert(pos <= out.len);
    return out[0..pos];
}

/// Decode base58 `input` into `out`. Returns the slice that was written.
pub fn decode(input: []const u8, out: []u8) DecodeError![]u8 {
    if (input.len == 0) return out[0..0];

    var leading_ones: usize = 0;
    while (leading_ones < input.len and input[leading_ones] == ALPHABET[0]) {
        leading_ones += 1;
    }
    assert(leading_ones <= input.len);

    var bytes_buf: [128]u8 = undefined;
    if (decoded_len_upper_bound(input.len) > bytes_buf.len) {
        return error.OutputBufferTooSmall;
    }
    var byte_len: usize = 0;

    for (input) |c| {
        if (c >= inverse.len) return error.InvalidCharacter;
        const v = inverse[c];
        if (v < 0) return error.InvalidCharacter;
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
            assert(byte_len <= bytes_buf.len);
        }
    }

    const total_len = leading_ones + byte_len;
    if (out.len < total_len) return error.OutputBufferTooSmall;

    var pos: usize = 0;
    while (pos < leading_ones) : (pos += 1) out[pos] = 0;
    @memcpy(out[pos..][0..byte_len], bytes_buf[0..byte_len]);
    assert(pos + byte_len == total_len);
    return out[0..total_len];
}

test "encode/decode round-trip" {
    var enc_buf: [encoded_len_upper_bound(64)]u8 = undefined;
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
    // SystemProgram is 32 zero bytes -> 32 leading '1' chars.
    var enc_buf: [encoded_len_upper_bound(64)]u8 = undefined;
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

test "decode Phoenix program id is 32 bytes" {
    var dec_buf: [32]u8 = undefined;
    const decoded = try decode(
        "EtrnLzgbS7nMMy5fbD42kXiUzGg8XQzJ972Xtk1cjWih",
        &dec_buf,
    );
    try std.testing.expectEqual(@as(usize, 32), decoded.len);
}

test "decode rejects invalid characters" {
    var dec_buf: [32]u8 = undefined;
    // '0', 'O', 'I', 'l' are excluded from the base58 alphabet.
    try std.testing.expectError(error.InvalidCharacter, decode("0abc", &dec_buf));
    try std.testing.expectError(error.InvalidCharacter, decode("aOaa", &dec_buf));
}

test "encode rejects oversized input" {
    var enc_buf: [256]u8 = undefined;
    var huge: [input_bytes_max + 1]u8 = @splat(0);
    huge[0] = 1;
    try std.testing.expectError(error.OutputBufferTooSmall, encode(&huge, &enc_buf));
}
