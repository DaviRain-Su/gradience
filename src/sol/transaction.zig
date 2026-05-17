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
const assert = std.debug.assert;
const pubkey = @import("pubkey.zig");
const Pubkey = pubkey.Pubkey;
const Hash = pubkey.Hash;
const Signature = pubkey.Signature;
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
        assert(self.account_keys.len > 0);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        try out.append(allocator, self.header.num_required_signatures);
        try out.append(allocator, self.header.num_readonly_signed_accounts);
        try out.append(allocator, self.header.num_readonly_unsigned_accounts);

        try write_short_vec(&out, allocator, @intCast(self.account_keys.len));
        for (self.account_keys) |pk| try out.appendSlice(allocator, &pk.bytes);

        try out.appendSlice(allocator, &self.recent_blockhash.bytes);

        try write_short_vec(&out, allocator, @intCast(self.instructions.len));
        for (self.instructions) |ix| {
            try out.append(allocator, ix.program_id_index);
            try write_short_vec(&out, allocator, @intCast(ix.accounts.len));
            try out.appendSlice(allocator, ix.accounts);
            try write_short_vec(&out, allocator, @intCast(ix.data.len));
            try out.appendSlice(allocator, ix.data);
        }

        const result = try out.toOwnedSlice(allocator);
        assert(result.len > 0);
        return result;
    }
};

/// Per-account scratch entry used during message compilation.
const AccountEntry = struct {
    pk: Pubkey,
    signer: bool,
    writable: bool,
    /// Original insertion order. Index 0 is the payer and must stay first.
    original_index: usize,
};

/// Compile a flat instruction list into a Message.
///
/// `payer` becomes account index 0 and is always a writable signer.
/// All other accounts are deduplicated, then ordered as:
///   1) writable signers (other than payer)
///   2) readonly signers
///   3) writable non-signers
///   4) readonly non-signers (including program ids)
pub fn compile_message(
    allocator: std.mem.Allocator,
    payer: Pubkey,
    instructions: []const Instruction,
    recent_blockhash: Hash,
) !Message {
    assert(instructions.len > 0 or true); // empty allowed; assert below
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const entries = try collect_account_entries(a, payer, instructions);
    sort_account_entries(entries.items);

    const header = derive_header(entries.items);
    const sorted_keys = try take_sorted_keys(a, entries.items);
    const compiled = try compile_instructions(a, instructions, sorted_keys);

    assert(sorted_keys.len == entries.items.len);
    assert(sorted_keys[0].eql(payer));
    assert(compiled.len == instructions.len);

    return .{
        .header = header,
        .account_keys = sorted_keys,
        .recent_blockhash = recent_blockhash,
        .instructions = compiled,
        .arena = arena,
    };
}

/// Walk every (instruction, account) pair, deduping by pubkey and OR-ing
/// signer/writable flags. Payer is seeded at index 0 as a writable signer.
fn collect_account_entries(
    a: std.mem.Allocator,
    payer: Pubkey,
    instructions: []const Instruction,
) !std.ArrayList(AccountEntry) {
    var entries: std.ArrayList(AccountEntry) = .empty;
    try entries.append(a, .{
        .pk = payer,
        .signer = true,
        .writable = true,
        .original_index = 0,
    });
    for (instructions) |ix| {
        for (ix.accounts) |meta| {
            try upsert_entry(a, &entries, meta.pubkey, meta.is_signer, meta.is_writable);
        }
        // Program IDs are always readonly non-signers.
        try upsert_entry(a, &entries, ix.program_id, false, false);
    }
    assert(entries.items.len > 0);
    return entries;
}

fn upsert_entry(
    a: std.mem.Allocator,
    entries: *std.ArrayList(AccountEntry),
    pk: Pubkey,
    signer: bool,
    writable: bool,
) !void {
    for (entries.items) |*e| {
        if (e.pk.eql(pk)) {
            if (signer) e.signer = true;
            if (writable) e.writable = true;
            return;
        }
    }
    try entries.append(a, .{
        .pk = pk,
        .signer = signer,
        .writable = writable,
        .original_index = entries.items.len,
    });
}

/// Stable sort: payer pinned at index 0; everyone else by category rank.
fn sort_account_entries(entries: []AccountEntry) void {
    assert(entries.len > 0);
    const cmp = struct {
        fn lt(_: void, a: AccountEntry, b: AccountEntry) bool {
            if (a.original_index == 0) return true;
            if (b.original_index == 0) return false;
            return category_rank(a) < category_rank(b);
        }
    }.lt;
    std.mem.sort(AccountEntry, entries, {}, cmp);
    assert(entries[0].original_index == 0); // payer still first
}

/// 0: writable signer, 1: readonly signer, 2: writable non-signer, 3: readonly non-signer.
fn category_rank(e: AccountEntry) u8 {
    if (e.signer and e.writable) return 0;
    if (e.signer) return 1;
    if (e.writable) return 2;
    return 3;
}

/// Sum signer / readonly counts straight off the sorted entry list.
fn derive_header(entries: []const AccountEntry) MessageHeader {
    assert(entries.len > 0);
    var num_required_sigs: u8 = 0;
    var num_readonly_signed: u8 = 0;
    var num_readonly_unsigned: u8 = 0;
    for (entries) |e| {
        if (e.signer) {
            num_required_sigs += 1;
            if (!e.writable) num_readonly_signed += 1;
        } else if (!e.writable) {
            num_readonly_unsigned += 1;
        }
    }
    assert(num_required_sigs >= 1); // payer is always a signer
    return .{
        .num_required_signatures = num_required_sigs,
        .num_readonly_signed_accounts = num_readonly_signed,
        .num_readonly_unsigned_accounts = num_readonly_unsigned,
    };
}

fn take_sorted_keys(
    a: std.mem.Allocator,
    entries: []const AccountEntry,
) ![]Pubkey {
    const keys = try a.alloc(Pubkey, entries.len);
    for (entries, 0..) |e, i| keys[i] = e.pk;
    return keys;
}

/// Compile each instruction against the new key ordering, looking up
/// each pubkey's index in the sorted key array.
fn compile_instructions(
    a: std.mem.Allocator,
    instructions: []const Instruction,
    sorted_keys: []const Pubkey,
) ![]CompiledInstruction {
    const compiled = try a.alloc(CompiledInstruction, instructions.len);
    for (instructions, 0..) |ix, i| {
        const account_indexes = try a.alloc(u8, ix.accounts.len);
        for (ix.accounts, 0..) |meta, j| {
            account_indexes[j] = index_of(sorted_keys, meta.pubkey);
        }
        compiled[i] = .{
            .program_id_index = index_of(sorted_keys, ix.program_id),
            .accounts = account_indexes,
            .data = try a.dupe(u8, ix.data),
        };
    }
    return compiled;
}

fn index_of(keys: []const Pubkey, pk: Pubkey) u8 {
    for (keys, 0..) |k, i| if (k.eql(pk)) return @intCast(i);
    unreachable; // every referenced pubkey must have been collected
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
        assert(self.signatures.len > 0);
        assert(self.message_bytes.len > 0);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        try write_short_vec(&out, allocator, @intCast(self.signatures.len));
        for (self.signatures) |sig| try out.appendSlice(allocator, &sig.bytes);
        try out.appendSlice(allocator, self.message_bytes);

        return out.toOwnedSlice(allocator);
    }

    /// Convenience: base64-encode for the JSON-RPC `sendTransaction` body.
    pub fn to_base64(self: Transaction, allocator: std.mem.Allocator) ![]u8 {
        const raw = try self.serialize(allocator);
        defer allocator.free(raw);
        const enc = std.base64.standard.Encoder;
        const out = try allocator.alloc(u8, enc.calcSize(raw.len));
        _ = enc.encode(out, raw);
        assert(out.len >= raw.len);
        return out;
    }
};

/// Like `sign_transaction` but skips actual signing — every required
/// signature is filled with 64 zero bytes. Useful for
/// `simulateTransaction` with `sigVerify:false`. Do NOT use for
/// `sendTransaction`.
pub fn dummy_sign_transaction(
    allocator: std.mem.Allocator,
    message: Message,
) !Transaction {
    const num_sigs = message.header.num_required_signatures;
    assert(num_sigs >= 1);

    const msg_bytes = try message.serialize(allocator);
    errdefer allocator.free(msg_bytes);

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
pub fn sign_transaction(
    allocator: std.mem.Allocator,
    message: Message,
    keypairs: []const Keypair,
) !Transaction {
    const num_sigs = message.header.num_required_signatures;
    assert(num_sigs >= 1);
    if (keypairs.len < num_sigs) return error.NotEnoughSigners;

    const msg_bytes = try message.serialize(allocator);
    errdefer allocator.free(msg_bytes);

    const sigs = try allocator.alloc(Signature, num_sigs);
    errdefer allocator.free(sigs);

    try fill_signatures(sigs, msg_bytes, message.account_keys, keypairs);

    return .{
        .signatures = sigs,
        .message_bytes = msg_bytes,
        .allocator = allocator,
    };
}

fn fill_signatures(
    sigs: []Signature,
    msg_bytes: []const u8,
    required_keys: []const Pubkey,
    keypairs: []const Keypair,
) !void {
    assert(sigs.len <= required_keys.len);
    assert(msg_bytes.len > 0);
    for (sigs, 0..) |*sig, i| {
        const required = required_keys[i];
        sig.* = (try sign_for(required, msg_bytes, keypairs)) orelse return error.MissingSigner;
    }
}

fn sign_for(
    required: Pubkey,
    msg_bytes: []const u8,
    keypairs: []const Keypair,
) !?Signature {
    for (keypairs) |kp| {
        if (kp.pubkey().eql(required)) return try kp.sign(msg_bytes);
    }
    return null;
}

fn write_short_vec(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    value: u16,
) !void {
    var buf: [short_vec.encoded_bytes_max]u8 = undefined;
    const encoded = short_vec.encode(value, &buf);
    try out.appendSlice(allocator, encoded);
}

test "compile_message payer is first writable signer" {
    const payer = try Pubkey.from_base58("11111111111111111111111111111112");
    const other = try Pubkey.from_base58("11111111111111111111111111111113");
    const program: Pubkey = .zero;

    var msg = try compile_message(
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
    try std.testing.expectEqual(@as(usize, 3), msg.account_keys.len);
}

test "sign_transaction produces a 64-byte signature" {
    const seed: [32]u8 = @splat(11);
    const kp = try Keypair.from_seed(seed);
    const payer = kp.pubkey();
    const program: Pubkey = .zero;

    var msg = try compile_message(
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

    var tx = try sign_transaction(std.testing.allocator, msg, &.{kp});
    defer tx.deinit();
    try std.testing.expectEqual(@as(usize, 1), tx.signatures.len);

    const b64 = try tx.to_base64(std.testing.allocator);
    defer std.testing.allocator.free(b64);
    try std.testing.expect(b64.len > 0);
}

test "sign_transaction errors when caller forgot a signer" {
    const seed: [32]u8 = @splat(11);
    const kp = try Keypair.from_seed(seed);
    const payer = kp.pubkey();

    var msg = try compile_message(
        std.testing.allocator,
        payer,
        &.{.{
            .program_id = .zero,
            .accounts = &.{},
            .data = &.{},
        }},
        Hash{ .bytes = @splat(0) },
    );
    defer msg.deinit();

    try std.testing.expectError(
        error.NotEnoughSigners,
        sign_transaction(std.testing.allocator, msg, &.{}),
    );
}

test "dummy_sign_transaction fills zero signatures" {
    const payer = try Pubkey.from_base58("11111111111111111111111111111112");
    var msg = try compile_message(
        std.testing.allocator,
        payer,
        &.{.{ .program_id = .zero, .accounts = &.{}, .data = &.{0} }},
        Hash{ .bytes = @splat(0) },
    );
    defer msg.deinit();

    var tx = try dummy_sign_transaction(std.testing.allocator, msg);
    defer tx.deinit();
    try std.testing.expectEqual(@as(usize, 1), tx.signatures.len);
    for (tx.signatures[0].bytes) |b| try std.testing.expectEqual(@as(u8, 0), b);
}
