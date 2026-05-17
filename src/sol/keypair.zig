//! Solana keypair = Ed25519 (seed || public). Compatible with solana-cli
//! JSON array files (`[u8; 64]`).

const std = @import("std");
const assert = std.debug.assert;
const Ed25519 = std.crypto.sign.Ed25519;
const pubkey = @import("pubkey.zig");
const Pubkey = pubkey.Pubkey;
const Signature = pubkey.Signature;

pub const seed_bytes_len: usize = 32;
pub const wallet_bytes_len: usize = 64; // seed || public_key

pub const Keypair = struct {
    inner: Ed25519.KeyPair,

    /// Generate a fresh keypair using the provided Io's entropy source.
    pub fn generate(io: std.Io) Keypair {
        return .{ .inner = Ed25519.KeyPair.generate(io) };
    }

    /// Deterministic generation from a 32-byte seed.
    pub fn from_seed(seed: [seed_bytes_len]u8) !Keypair {
        return .{ .inner = try Ed25519.KeyPair.generateDeterministic(seed) };
    }

    /// Load from the 64-byte concatenation of (seed || public_key) that
    /// solana-cli stores in `id.json`.
    pub fn from_bytes(bytes: [wallet_bytes_len]u8) !Keypair {
        var seed: [seed_bytes_len]u8 = undefined;
        @memcpy(&seed, bytes[0..seed_bytes_len]);
        return from_seed(seed);
    }

    /// Parse a JSON array of 64 numbers (the solana-cli wallet format).
    pub fn from_json_array(
        allocator: std.mem.Allocator,
        json: []const u8,
    ) !Keypair {
        assert(json.len > 0);
        const parsed = try std.json.parseFromSlice([]u8, allocator, json, .{});
        defer parsed.deinit();
        if (parsed.value.len != wallet_bytes_len) return error.InvalidLength;
        var bytes: [wallet_bytes_len]u8 = undefined;
        @memcpy(&bytes, parsed.value[0..wallet_bytes_len]);
        return from_bytes(bytes);
    }

    pub fn pubkey(self: Keypair) Pubkey {
        return .{ .bytes = self.inner.public_key.toBytes() };
    }

    pub fn sign(self: Keypair, msg: []const u8) !Signature {
        assert(msg.len > 0);
        const sig = try self.inner.sign(msg, null);
        return .{ .bytes = sig.toBytes() };
    }
};

test "Keypair deterministic from seed" {
    const seed: [seed_bytes_len]u8 = @splat(7);
    const kp1 = try Keypair.from_seed(seed);
    const kp2 = try Keypair.from_seed(seed);
    try std.testing.expect(kp1.pubkey().eql(kp2.pubkey()));
}

test "Keypair sign produces a 64-byte signature" {
    const seed: [seed_bytes_len]u8 = @splat(3);
    const kp = try Keypair.from_seed(seed);
    const sig = try kp.sign("hello solana");
    try std.testing.expectEqual(@as(usize, 64), sig.bytes.len);
}

test "Different seeds yield different pubkeys" {
    const a = try Keypair.from_seed(@splat(1));
    const b = try Keypair.from_seed(@splat(2));
    try std.testing.expect(!a.pubkey().eql(b.pubkey()));
}
