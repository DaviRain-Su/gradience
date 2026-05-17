//! Solana keypair = Ed25519 (seed | public). Compatible with solana-cli
//! JSON array files (`[u8; 64]`).

const std = @import("std");
const Ed25519 = std.crypto.sign.Ed25519;
const Pubkey = @import("pubkey.zig").Pubkey;
const Signature = @import("pubkey.zig").Signature;

pub const Keypair = struct {
    inner: Ed25519.KeyPair,

    /// Generate a fresh keypair using the provided Io's entropy source.
    pub fn generate(io: std.Io) Keypair {
        return .{ .inner = Ed25519.KeyPair.generate(io) };
    }

    /// Deterministic generation from a 32-byte seed.
    pub fn fromSeed(seed: [32]u8) !Keypair {
        return .{ .inner = try Ed25519.KeyPair.generateDeterministic(seed) };
    }

    /// Load from the 64-byte concatenation of (seed || public_key) that
    /// solana-cli stores in `id.json`.
    pub fn fromBytes(bytes: [64]u8) !Keypair {
        var seed: [32]u8 = undefined;
        @memcpy(&seed, bytes[0..32]);
        return fromSeed(seed);
    }

    /// Parse a JSON array of 64 numbers (the solana-cli wallet format).
    pub fn fromJsonArray(allocator: std.mem.Allocator, json: []const u8) !Keypair {
        const parsed = try std.json.parseFromSlice([]u8, allocator, json, .{});
        defer parsed.deinit();
        if (parsed.value.len != 64) return error.InvalidLength;
        var bytes: [64]u8 = undefined;
        @memcpy(&bytes, parsed.value[0..64]);
        return fromBytes(bytes);
    }

    pub fn pubkey(self: Keypair) Pubkey {
        return .{ .bytes = self.inner.public_key.toBytes() };
    }

    pub fn sign(self: Keypair, msg: []const u8) !Signature {
        const sig = try self.inner.sign(msg, null);
        return .{ .bytes = sig.toBytes() };
    }
};

test "Keypair deterministic from seed" {
    const seed: [32]u8 = @splat(7);
    const kp1 = try Keypair.fromSeed(seed);
    const kp2 = try Keypair.fromSeed(seed);
    try std.testing.expect(kp1.pubkey().eql(kp2.pubkey()));
}

test "Keypair sign produces 64-byte signature" {
    const seed: [32]u8 = @splat(3);
    const kp = try Keypair.fromSeed(seed);
    const sig = try kp.sign("hello solana");
    try std.testing.expectEqual(@as(usize, 64), sig.bytes.len);
}
