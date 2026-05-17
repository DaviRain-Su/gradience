//! Solana 32-byte public keys, blockhashes, and signatures.
//!
//! All three are just 32 (or 64) bytes wrapped in nominal types so
//! you can't accidentally pass a hash where a pubkey is expected.

const std = @import("std");
const base58 = @import("base58.zig");

pub const Pubkey = struct {
    bytes: [32]u8,

    pub const zero: Pubkey = .{ .bytes = @splat(0) };

    /// Parse a base58-encoded pubkey string (32–44 chars).
    pub fn fromBase58(s: []const u8) !Pubkey {
        var out: [32]u8 = undefined;
        const decoded = try base58.decode(s, &out);
        if (decoded.len != 32) return error.InvalidLength;
        return .{ .bytes = out };
    }

    /// Comptime convenience matching Rust's `pubkey!()` macro.
    pub fn comptimeFromBase58(comptime s: []const u8) Pubkey {
        @setEvalBranchQuota(100_000);
        return comptime fromBase58(s) catch @compileError("invalid base58 pubkey: " ++ s);
    }

    pub fn fromBytes(b: [32]u8) Pubkey {
        return .{ .bytes = b };
    }

    pub fn eql(a: Pubkey, b: Pubkey) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }

    /// Base58-encode into `out`. Returns the encoded slice. `out` must be
    /// at least 44 bytes.
    pub fn toBase58(self: Pubkey, out: []u8) ![]u8 {
        return base58.encode(&self.bytes, out);
    }

    pub fn format(
        self: Pubkey,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        var buf: [64]u8 = undefined;
        const s = base58.encode(&self.bytes, &buf) catch {
            try writer.writeAll("<pubkey:encode-failed>");
            return;
        };
        try writer.writeAll(s);
    }
};

pub const Hash = struct {
    bytes: [32]u8,

    pub fn fromBase58(s: []const u8) !Hash {
        var out: [32]u8 = undefined;
        const decoded = try base58.decode(s, &out);
        if (decoded.len != 32) return error.InvalidLength;
        return .{ .bytes = out };
    }

    pub fn toBase58(self: Hash, out: []u8) ![]u8 {
        return base58.encode(&self.bytes, out);
    }
};

pub const Signature = struct {
    bytes: [64]u8,

    pub fn fromBase58(s: []const u8) !Signature {
        var out: [64]u8 = undefined;
        const decoded = try base58.decode(s, &out);
        if (decoded.len != 64) return error.InvalidLength;
        return .{ .bytes = out };
    }

    pub fn toBase58(self: Signature, out: []u8) ![]u8 {
        return base58.encode(&self.bytes, out);
    }
};

test "Pubkey base58 round-trip" {
    const original = "EtrnLzgbS7nMMy5fbD42kXiUzGg8XQzJ972Xtk1cjWih";
    const pk = try Pubkey.fromBase58(original);
    var buf: [64]u8 = undefined;
    const encoded = try pk.toBase58(&buf);
    try std.testing.expectEqualStrings(original, encoded);
}

test "Pubkey equality" {
    const a = try Pubkey.fromBase58("11111111111111111111111111111111");
    const b: Pubkey = .zero;
    try std.testing.expect(a.eql(b));
}
