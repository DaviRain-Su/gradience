//! Legacy Solana Message + Transaction. Sufficient for Phoenix instructions.
//!
//! Wire format reference: https://solana.com/docs/core/transactions
//!
//! Message layout:
//!   header: { num_required_signatures: u8,
//!             num_readonly_signed: u8,
//!             num_readonly_unsigned: u8 }
//!   account_keys: short_vec<Pubkey>            // 1..N
//!   recent_blockhash: Hash                     // 32 bytes
//!   instructions: short_vec<CompiledInstruction>
//!
//! CompiledInstruction:
//!   program_id_index: u8
//!   accounts: short_vec<u8>                    // indexes into account_keys
//!   data: short_vec<u8>                        // raw instruction data
//!
//! Transaction wire format:
//!   signatures: short_vec<Signature>           // N × 64 bytes
//!   message: <Message bytes>

const std = @import("std");
const Pubkey = @import("pubkey.zig").Pubkey;
const Hash = @import("pubkey.zig").Hash;
const Signature = @import("pubkey.zig").Signature;
const Keypair = @import("keypair.zig").Keypair;
const Instruction = @import("instruction.zig").Instruction;
const AccountMeta = @import("instruction.zig").AccountMeta;
const short_vec = @import("short_vec.zig");

pub const MessageHeader = struct {
    num_required_signatures: u8,
    num_readonly_signed_accounts: u8,
    num_readonly_unsigned_accounts: u8,
};

pub const CompiledInstruction = struct {
    program_id_index: u8,
    accounts: []const u8,
    data: []const u8,
};

pub const Message = struct {
    header: MessageHeader,
    account_keys: []const Pubkey,
    recent_blockhash: Hash,
    instructions: []const CompiledInstruction,
    /// Heap allocations backing the slices above. Free with `deinit`.
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Message) void {
        self.arena.deinit();
    }

    /// Serialize this message to its canonical wire bytes (used as the
    /// signing payload AND as the message portion of a Transaction).
    pub fn serialize(self: Message, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        try out.append(allocator, self.header.num_required_signatures);
        try out.append(allocator, self.header.num_readonly_signed_accounts);
        try out.append(allocator, self.header.num_readonly_unsigned_accounts);

        try writeShortVec(&out, allocator, @intCast(self.account_keys.len));
        for (self.account_keys) |pk| try out.appendSlice(allocator, &pk.bytes);

        try out.appendSlice(allocator, &self.recent_blockhash.bytes);

        try writeShortVec(&out, allocator, @intCast(self.instructions.len));
        for (self.instructions) |ix| {
            try out.append(allocator, ix.program_id_index);
            try writeShortVec(&out, allocator, @intCast(ix.accounts.len));
            try out.appendSlice(allocator, ix.accounts);
            try writeShortVec(&out, allocator, @intCast(ix.data.len));
            try out.appendSlice(allocator, ix.data);
        }

        return out.toOwnedSlice(allocator);
    }
};

/// Compile a flat instruction list into a Message.
///
/// `payer` becomes account index 0 and is always a writable signer.
/// All other accounts are deduplicated, ordered as:
///   1) writable signers (other than payer)
///   2) readonly signers
///   3) writable non-signers
///   4) readonly non-signers (including program ids)
pub fn compileMessage(
    allocator: std.mem.Allocator,
    payer: Pubkey,
    instructions: []const Instruction,
    recent_blockhash: Hash,
) !Message {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const A = arena.allocator();

    // Collect all distinct accounts (including program ids) along with
    // their cumulative (signer, writable) flags.
    var keys: std.ArrayList(Pubkey) = .empty;
    var is_signer: std.ArrayList(bool) = .empty;
    var is_writable: std.ArrayList(bool) = .empty;

    // Payer is always first, writable signer.
    try keys.append(A, payer);
    try is_signer.append(A, true);
    try is_writable.append(A, true);

    const upsert = struct {
        fn run(
            alloc: std.mem.Allocator,
            ks: *std.ArrayList(Pubkey),
            ss: *std.ArrayList(bool),
            ws: *std.ArrayList(bool),
            pk: Pubkey,
            signer: bool,
            writable: bool,
        ) !void {
            for (ks.items, 0..) |existing, i| {
                if (existing.eql(pk)) {
                    if (signer) ss.items[i] = true;
                    if (writable) ws.items[i] = true;
                    return;
                }
            }
            try ks.append(alloc, pk);
            try ss.append(alloc, signer);
            try ws.append(alloc, writable);
        }
    }.run;

    for (instructions) |ix| {
        for (ix.accounts) |meta| {
            try upsert(A, &keys, &is_signer, &is_writable, meta.pubkey, meta.is_signer, meta.is_writable);
        }
        // Program ID is always readonly non-signer.
        try upsert(A, &keys, &is_signer, &is_writable, ix.program_id, false, false);
    }

    // Re-order to: writable_signers, readonly_signers, writable_nonsigners, readonly_nonsigners.
    // Payer (index 0) must remain first.
    const Entry = struct { pk: Pubkey, signer: bool, writable: bool, orig_index: usize };
    var entries: std.ArrayList(Entry) = .empty;
    for (keys.items, 0..) |pk, i| {
        try entries.append(A, .{
            .pk = pk,
            .signer = is_signer.items[i],
            .writable = is_writable.items[i],
            .orig_index = i,
        });
    }

    // Stable sort by category, with payer pinned at index 0.
    const less = struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            if (a.orig_index == 0) return true;
            if (b.orig_index == 0) return false;
            return categoryRank(a) < categoryRank(b);
        }
        fn categoryRank(e: Entry) u8 {
            // 0: writable signer, 1: readonly signer, 2: writable non-signer, 3: readonly non-signer
            if (e.signer and e.writable) return 0;
            if (e.signer) return 1;
            if (e.writable) return 2;
            return 3;
        }
    }.lt;
    std.mem.sort(Entry, entries.items, {}, less);

    var num_required_sigs: u8 = 0;
    var num_readonly_signed: u8 = 0;
    var num_readonly_unsigned: u8 = 0;
    const sorted_keys = try A.alloc(Pubkey, entries.items.len);
    for (entries.items, 0..) |e, i| {
        sorted_keys[i] = e.pk;
        if (e.signer) {
            num_required_sigs += 1;
            if (!e.writable) num_readonly_signed += 1;
        } else if (!e.writable) {
            num_readonly_unsigned += 1;
        }
    }

    const indexOf = struct {
        fn run(ks: []const Pubkey, pk: Pubkey) u8 {
            for (ks, 0..) |k, i| if (k.eql(pk)) return @intCast(i);
            unreachable;
        }
    }.run;

    // Compile each instruction against the new key ordering.
    const compiled = try A.alloc(CompiledInstruction, instructions.len);
    for (instructions, 0..) |ix, i| {
        const account_indexes = try A.alloc(u8, ix.accounts.len);
        for (ix.accounts, 0..) |meta, j| {
            account_indexes[j] = indexOf(sorted_keys, meta.pubkey);
        }
        compiled[i] = .{
            .program_id_index = indexOf(sorted_keys, ix.program_id),
            .accounts = account_indexes,
            .data = try A.dupe(u8, ix.data),
        };
    }

    return .{
        .header = .{
            .num_required_signatures = num_required_sigs,
            .num_readonly_signed_accounts = num_readonly_signed,
            .num_readonly_unsigned_accounts = num_readonly_unsigned,
        },
        .account_keys = sorted_keys,
        .recent_blockhash = recent_blockhash,
        .instructions = compiled,
        .arena = arena,
    };
}

/// Signed Solana transaction ready for `sendTransaction`.
pub const Transaction = struct {
    signatures: []const Signature,
    message_bytes: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Transaction) void {
        self.allocator.free(self.message_bytes);
        self.allocator.free(self.signatures);
    }

    pub fn serialize(self: Transaction, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        try writeShortVec(&out, allocator, @intCast(self.signatures.len));
        for (self.signatures) |sig| try out.appendSlice(allocator, &sig.bytes);
        try out.appendSlice(allocator, self.message_bytes);

        return out.toOwnedSlice(allocator);
    }

    /// Convenience: base64-encode for the JSON-RPC `sendTransaction` body.
    pub fn toBase64(self: Transaction, allocator: std.mem.Allocator) ![]u8 {
        const raw = try self.serialize(allocator);
        defer allocator.free(raw);
        const enc = std.base64.standard.Encoder;
        const out = try allocator.alloc(u8, enc.calcSize(raw.len));
        _ = enc.encode(out, raw);
        return out;
    }
};

/// Like `signTransaction` but skips actual signing — every required
/// signature is filled with 64 zero bytes. Useful for `simulateTransaction`
/// with `sigVerify:false`, where account loading happens but signature
/// validation is skipped. Do NOT use for `sendTransaction`.
pub fn dummySignTransaction(
    allocator: std.mem.Allocator,
    message: Message,
) !Transaction {
    const msg_bytes = try message.serialize(allocator);
    errdefer allocator.free(msg_bytes);

    const num_sigs = message.header.num_required_signatures;
    const sigs = try allocator.alloc(Signature, num_sigs);
    for (sigs) |*sig| sig.bytes = @splat(0);

    return .{
        .signatures = sigs,
        .message_bytes = msg_bytes,
        .allocator = allocator,
    };
}

/// Build & sign a Transaction. Keypairs must cover every signer in the
/// compiled message (in any order; we look them up by pubkey).
pub fn signTransaction(
    allocator: std.mem.Allocator,
    message: Message,
    keypairs: []const Keypair,
) !Transaction {
    const msg_bytes = try message.serialize(allocator);
    errdefer allocator.free(msg_bytes);

    const num_sigs = message.header.num_required_signatures;
    if (keypairs.len < num_sigs) return error.NotEnoughSigners;

    const sigs = try allocator.alloc(Signature, num_sigs);
    errdefer allocator.free(sigs);

    var i: usize = 0;
    while (i < num_sigs) : (i += 1) {
        const required = message.account_keys[i];
        // Find a keypair whose pubkey matches.
        var signed = false;
        for (keypairs) |kp| {
            if (kp.pubkey().eql(required)) {
                sigs[i] = try kp.sign(msg_bytes);
                signed = true;
                break;
            }
        }
        if (!signed) return error.MissingSigner;
    }

    return .{
        .signatures = sigs,
        .message_bytes = msg_bytes,
        .allocator = allocator,
    };
}

fn writeShortVec(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u16) !void {
    var buf: [short_vec.encoded_bytes_max]u8 = undefined;
    const encoded = short_vec.encode(value, &buf);
    try out.appendSlice(allocator, encoded);
}

test "compileMessage payer is first writable signer" {
    const payer = try Pubkey.from_base58("11111111111111111111111111111112");
    const other = try Pubkey.from_base58("11111111111111111111111111111113");
    const program: Pubkey = .zero;

    var msg = try compileMessage(
        std.testing.allocator,
        payer,
        &.{.{
            .program_id = program,
            .accounts = &.{
                AccountMeta.writable(other),
            },
            .data = &.{},
        }},
        Hash{ .bytes = @splat(0xab) },
    );
    defer msg.deinit();

    try std.testing.expect(msg.account_keys[0].eql(payer));
    try std.testing.expectEqual(@as(u8, 1), msg.header.num_required_signatures);
    try std.testing.expectEqual(@as(usize, 3), msg.account_keys.len); // payer + other + program
}

test "signTransaction produces 64-byte signature" {
    const seed: [32]u8 = @splat(11);
    const kp = try Keypair.from_seed(seed);
    const payer = kp.pubkey();
    const program: Pubkey = .zero;

    var msg = try compileMessage(
        std.testing.allocator,
        payer,
        &.{.{
            .program_id = program,
            .accounts = &.{},
            .data = &.{ 0x01, 0x02, 0x03 },
        }},
        Hash{ .bytes = @splat(0x55) },
    );
    defer msg.deinit();

    var tx = try signTransaction(std.testing.allocator, msg, &.{kp});
    defer tx.deinit();
    try std.testing.expectEqual(@as(usize, 1), tx.signatures.len);

    const b64 = try tx.toBase64(std.testing.allocator);
    defer std.testing.allocator.free(b64);
    try std.testing.expect(b64.len > 0);
}
