//! Solana 32-byte public keys, blockhashes, and signatures.
//!
//! All three are just N bytes (32 or 64) wrapped in nominal types so
//! you can't accidentally pass a hash where a pubkey is expected.

const std = @import("std");
const assert = std.debug.assert;
const base58 = @import("base58.zig");

pub const pubkey_bytes_len: usize = 32;
pub const hash_bytes_len: usize = 32;
pub const signature_bytes_len: usize = 64;

/// Largest base58 representation of any of the above.
pub const base58_bytes_max: usize = base58.encoded_len_upper_bound(signature_bytes_len);

pub const ParseError = error{
    InvalidLength,
} || base58.DecodeError;

pub const Pubkey = struct {
    bytes: [pubkey_bytes_len]u8,

    pub const zero: Pubkey = .{ .bytes = @splat(0) };

    /// Parse a base58-encoded pubkey string (32–44 chars).
    pub fn from_base58(s: []const u8) ParseError!Pubkey {
        assert(s.len <= base58_bytes_max);
        var out: [pubkey_bytes_len]u8 = undefined;
        const decoded = try base58.decode(s, &out);
        if (decoded.len != pubkey_bytes_len) return error.InvalidLength;
        return .{ .bytes = out };
    }

    /// Comptime convenience matching Rust's `pubkey!()` macro.
    pub fn comptime_from_base58(comptime s: []const u8) Pubkey {
        @setEvalBranchQuota(100_000);
        return comptime from_base58(s) catch
            @compileError("invalid base58 pubkey: " ++ s);
    }

    pub fn from_bytes(b: [pubkey_bytes_len]u8) Pubkey {
        return .{ .bytes = b };
    }

    pub fn eql(a: Pubkey, b: Pubkey) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }

    /// Base58-encode into `out`. `out` must be at least `base58_bytes_max`.
    pub fn to_base58(self: Pubkey, out: []u8) base58.EncodeError![]u8 {
        assert(out.len >= base58_bytes_max);
        return base58.encode(&self.bytes, out);
    }

    pub fn format(
        self: Pubkey,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        var buf: [base58_bytes_max]u8 = undefined;
        const s = base58.encode(&self.bytes, &buf) catch {
            try writer.writeAll("<pubkey:encode-failed>");
            return;
        };
        try writer.writeAll(s);
    }
};

pub const Hash = struct {
    bytes: [hash_bytes_len]u8,

    pub fn from_base58(s: []const u8) ParseError!Hash {
        assert(s.len <= base58_bytes_max);
        var out: [hash_bytes_len]u8 = undefined;
        const decoded = try base58.decode(s, &out);
        if (decoded.len != hash_bytes_len) return error.InvalidLength;
        return .{ .bytes = out };
    }

    pub fn to_base58(self: Hash, out: []u8) base58.EncodeError![]u8 {
        assert(out.len >= base58_bytes_max);
        return base58.encode(&self.bytes, out);
    }
};

pub const Signature = struct {
    bytes: [signature_bytes_len]u8,

    pub fn from_base58(s: []const u8) ParseError!Signature {
        assert(s.len <= base58_bytes_max);
        var out: [signature_bytes_len]u8 = undefined;
        const decoded = try base58.decode(s, &out);
        if (decoded.len != signature_bytes_len) return error.InvalidLength;
        return .{ .bytes = out };
    }

    pub fn to_base58(self: Signature, out: []u8) base58.EncodeError![]u8 {
        assert(out.len >= base58_bytes_max);
        return base58.encode(&self.bytes, out);
    }
};

test "Pubkey base58 round-trip" {
    const original = "EtrnLzgbS7nMMy5fbD42kXiUzGg8XQzJ972Xtk1cjWih";
    const pk = try Pubkey.from_base58(original);
    var buf: [base58_bytes_max]u8 = undefined;
    const encoded = try pk.to_base58(&buf);
    try std.testing.expectEqualStrings(original, encoded);
}

test "Pubkey equality" {
    const a = try Pubkey.from_base58("11111111111111111111111111111111");
    const b: Pubkey = .zero;
    try std.testing.expect(a.eql(b));
}

test "Pubkey rejects wrong-length input" {
    // 31-byte decoded value would be 42 base58 chars (rough estimate)
    // — use a short string that decodes to less than 32 bytes.
    try std.testing.expectError(
        error.InvalidLength,
        Pubkey.from_base58("abc"),
    );
}

test "Signature base58 round-trip" {
    var sig: Signature = .{ .bytes = undefined };
    for (&sig.bytes, 0..) |*b, i| b.* = @intCast(i & 0xff);
    var buf: [base58_bytes_max]u8 = undefined;
    const encoded = try sig.to_base58(&buf);
    const parsed = try Signature.from_base58(encoded);
    try std.testing.expectEqualSlices(u8, &sig.bytes, &parsed.bytes);
}
