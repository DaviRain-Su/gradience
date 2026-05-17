//! Low-level Solana primitives used by the Rise SDK.
//!
//! Layout:
//!   - `base58`   : Bitcoin-alphabet base58 codec.
//!   - `borsh`    : Borsh writer for instruction-data encoding.
//!   - `short_vec`: Solana compact-u16 used in transaction wire format.
//!
//! Higher-level types (`Pubkey`, `Keypair`, `Instruction`, `Transaction`)
//! will be added as Phase 2 lands.

const std = @import("std");

pub const base58 = @import("sol/base58.zig");
pub const borsh = @import("sol/borsh.zig");
pub const short_vec = @import("sol/short_vec.zig");
pub const pubkey = @import("sol/pubkey.zig");
pub const keypair = @import("sol/keypair.zig");
pub const pda = @import("sol/pda.zig");
pub const instruction = @import("sol/instruction.zig");
pub const transaction = @import("sol/transaction.zig");
pub const rpc = @import("sol/rpc.zig");

// Conveniences:
pub const Pubkey = pubkey.Pubkey;
pub const Hash = pubkey.Hash;
pub const Signature = pubkey.Signature;
pub const Keypair = keypair.Keypair;
pub const AccountMeta = instruction.AccountMeta;
pub const Instruction = instruction.Instruction;
pub const Message = transaction.Message;
pub const Transaction = transaction.Transaction;
pub const compile_message = transaction.compile_message;
pub const sign_transaction = transaction.sign_transaction;
pub const dummy_sign_transaction = transaction.dummy_sign_transaction;

test {
    std.testing.refAllDecls(@This());
    _ = base58;
    _ = borsh;
    _ = short_vec;
    _ = pubkey;
    _ = keypair;
    _ = pda;
    _ = instruction;
    _ = transaction;
    _ = rpc;
}
