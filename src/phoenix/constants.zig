//! Phoenix program IDs, well-known accounts, and PDA derivations.
//!
//! Mirrors `rust/ix/src/constants.rs` in the Rise repo.

const std = @import("std");
const sol = @import("../sol.zig");
const Pubkey = sol.Pubkey;

pub const PHOENIX_PROGRAM_ID =
    Pubkey.comptime_from_base58("EtrnLzgbS7nMMy5fbD42kXiUzGg8XQzJ972Xtk1cjWih");
pub const PHOENIX_LOG_AUTHORITY =
    Pubkey.comptime_from_base58("GdxfTLSsdSY37G6fZoYtdGDSfgFnbT2EmRpuePZxWShS");
pub const PHOENIX_GLOBAL_CONFIGURATION =
    Pubkey.comptime_from_base58("2zskx2iyCvb6Stg7RBZkt1f6MrF4dpYtMG3yMvKwqtUZ");
pub const EMBER_PROGRAM_ID =
    Pubkey.comptime_from_base58("EMBERpYNE6ehWmXymZZS2skiFmCa9V5dp14e1iduM5qy");
pub const USDC_MINT =
    Pubkey.comptime_from_base58("EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v");
pub const SPL_TOKEN_PROGRAM_ID =
    Pubkey.comptime_from_base58("TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA");
pub const ASSOCIATED_TOKEN_PROGRAM_ID =
    Pubkey.comptime_from_base58("ATokenGPvbdGVxr1b2hvZbsiqW5xWH25efTNsLJA8knL");
pub const SYSTEM_PROGRAM_ID =
    Pubkey.comptime_from_base58("11111111111111111111111111111111");

/// Compute SHA-256("global:" ++ name)[0..8] — Anchor-style discriminator.
pub fn discriminator(comptime name: []const u8) [8]u8 {
    @setEvalBranchQuota(100_000);
    var digest: [32]u8 = undefined;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("global:");
    hasher.update(name);
    hasher.final(&digest);
    var out: [8]u8 = undefined;
    @memcpy(&out, digest[0..8]);
    return out;
}

pub const Discriminators = struct {
    pub const register_trader = discriminator("register_trader");
    pub const place_limit_order = discriminator("place_limit_order");
    pub const place_market_order = discriminator("place_market_order");
    pub const cancel_orders_by_id = discriminator("cancel_orders_by_id");
    pub const cancel_stop_loss = discriminator("cancel_stop_loss");
    pub const deposit_funds = discriminator("deposit_funds");
    pub const withdraw_funds = discriminator("withdraw_funds");
    pub const ember_deposit = discriminator("deposit");
    pub const ember_withdraw = discriminator("withdraw");
    pub const transfer_collateral = discriminator("transfer_collateral");
    pub const transfer_collateral_child_to_parent =
        discriminator("transfer_collateral_child_to_parent");
    pub const sync_parent_to_child = discriminator("sync_parent_to_child");
    pub const place_multi_limit_order = discriminator("place_multi_limit_order");
    pub const create_conditional_orders_account =
        discriminator("create_conditional_orders_account");
    pub const place_position_conditional_order = discriminator("place_position_conditional_order");
    pub const cancel_conditional_order = discriminator("cancel_conditional_order");
    pub const place_attached_conditional_order = discriminator("place_attached_conditional_order");
    pub const place_limit_order_with_conditionals =
        discriminator("place_limit_order_with_conditionals");
};

// ---------------------------------------------------------------------------
// PDA derivations
// ---------------------------------------------------------------------------

/// Seeds: ["stoploss", trader_account, asset_id_le_bytes]
pub fn stop_loss_address(trader_account: Pubkey, asset_id: u64) !sol.pda.Result {
    var asset_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &asset_buf, asset_id, .little);
    return sol.pda.find_program_address(
        &.{ "stoploss", &trader_account.bytes, &asset_buf },
        PHOENIX_PROGRAM_ID,
    );
}

/// Seeds: ["conditional_orders", trader_account]
pub fn conditional_orders_address(trader_account: Pubkey) !sol.pda.Result {
    return sol.pda.find_program_address(
        &.{ "conditional_orders", &trader_account.bytes },
        PHOENIX_PROGRAM_ID,
    );
}

/// Seeds: ["spline", market_address]
pub fn spline_collection_address(market: Pubkey) !sol.pda.Result {
    return sol.pda.find_program_address(
        &.{ "spline", &market.bytes },
        PHOENIX_PROGRAM_ID,
    );
}

/// Seeds (against Ember program): [phoenix_program_id, "state"]
pub fn ember_state_address() !sol.pda.Result {
    return sol.pda.find_program_address(
        &.{ &PHOENIX_PROGRAM_ID.bytes, "state" },
        EMBER_PROGRAM_ID,
    );
}

/// Seeds (against Ember program): [phoenix_program_id, "vault"]
pub fn ember_vault_address() !sol.pda.Result {
    return sol.pda.find_program_address(
        &.{ &PHOENIX_PROGRAM_ID.bytes, "vault" },
        EMBER_PROGRAM_ID,
    );
}

/// Seeds: ["vault", mint]
pub fn global_vault_address(mint: Pubkey) !sol.pda.Result {
    return sol.pda.find_program_address(
        &.{ "vault", &mint.bytes },
        PHOENIX_PROGRAM_ID,
    );
}

/// SPL Associated Token Account derivation.
/// Seeds (against ATA program): [owner, SPL_TOKEN_PROGRAM_ID, mint]
pub fn associated_token_address(owner: Pubkey, mint: Pubkey) !sol.pda.Result {
    return sol.pda.find_program_address(
        &.{ &owner.bytes, &SPL_TOKEN_PROGRAM_ID.bytes, &mint.bytes },
        ASSOCIATED_TOKEN_PROGRAM_ID,
    );
}

test "Discriminators match instructions.json prefix" {
    // instructions.json snippet (from repo): RegisterTrader = "4bf3e0a701053320..."
    const expected = [_]u8{ 0x4b, 0xf3, 0xe0, 0xa7, 0x01, 0x05, 0x33, 0x20 };
    try std.testing.expectEqualSlices(u8, &expected, &Discriminators.register_trader);
}

test "PlaceLimitOrder discriminator matches" {
    // "6cb021ba92e501c5..."
    const expected = [_]u8{ 0x6c, 0xb0, 0x21, 0xba, 0x92, 0xe5, 0x01, 0xc5 };
    try std.testing.expectEqualSlices(u8, &expected, &Discriminators.place_limit_order);
}

test "PDAs are deterministic" {
    const market = try Pubkey.from_base58("71Si24E4uc3oCaPbPZTozC1ptSNNqygjjebxSmErSsC2");
    const r1 = try spline_collection_address(market);
    const r2 = try spline_collection_address(market);
    try std.testing.expect(r1.address.eql(r2.address));
}
