//! Solana instruction types — exactly the shape that goes into a Message.

const std = @import("std");
const Pubkey = @import("pubkey.zig").Pubkey;

pub const AccountMeta = struct {
    pubkey: Pubkey,
    is_signer: bool,
    is_writable: bool,

    pub fn readonly(pk: Pubkey) AccountMeta {
        return .{ .pubkey = pk, .is_signer = false, .is_writable = false };
    }
    pub fn writable(pk: Pubkey) AccountMeta {
        return .{ .pubkey = pk, .is_signer = false, .is_writable = true };
    }
    pub fn readonly_signer(pk: Pubkey) AccountMeta {
        return .{ .pubkey = pk, .is_signer = true, .is_writable = false };
    }
    pub fn writable_signer(pk: Pubkey) AccountMeta {
        return .{ .pubkey = pk, .is_signer = true, .is_writable = true };
    }
};

pub const Instruction = struct {
    program_id: Pubkey,
    accounts: []const AccountMeta,
    data: []const u8,
};

test "AccountMeta helpers" {
    const pk: Pubkey = .zero;
    try std.testing.expect(AccountMeta.writable_signer(pk).is_signer);
    try std.testing.expect(AccountMeta.writable_signer(pk).is_writable);
    try std.testing.expect(!AccountMeta.readonly(pk).is_signer);
    try std.testing.expect(!AccountMeta.readonly(pk).is_writable);
    try std.testing.expect(AccountMeta.writable(pk).is_writable);
    try std.testing.expect(!AccountMeta.writable(pk).is_signer);
    try std.testing.expect(AccountMeta.readonly_signer(pk).is_signer);
    try std.testing.expect(!AccountMeta.readonly_signer(pk).is_writable);
}
