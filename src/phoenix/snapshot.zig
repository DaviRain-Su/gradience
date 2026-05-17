//! Helpers that turn an `api.exchange.ExchangeSnapshot` directly into the
//! inputs `phoenix.ixs.*` builders expect.
//!
//! This is the bridge between "HTTP API response" and "Solana instruction":
//!   1. Fetch snapshot via `client.exchanges().get_snapshot_typed()`.
//!   2. Call `market_action_accounts_for(snapshot, symbol)` to get
//!      `MarketActionAccounts` (orderbook, spline, perp_asset_map, the two
//!      arena lists, etc.) plus the per-market trader/payer fields.
//!   3. Call `market_scale_for(snapshot, symbol)` to get the `MarketScale`
//!      used by `phoenix.math.price_usd_to_ticks` / `base_units_to_lots`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sol = @import("../sol.zig");
const api_exchange = @import("../api/exchange.zig");
const ixs = @import("ixs.zig");
const math = @import("math.zig");
const Pubkey = sol.Pubkey;

pub const Error = error{
    UnknownSymbol,
    InvalidPubkey,
    OutOfMemory,
};

/// Build the `MarketActionAccounts` skeleton from the snapshot. The caller
/// supplies `trader` (wallet) and `trader_account` (PDA); everything else
/// comes from the snapshot and is owned by `arena`.
pub fn market_action_accounts_for(
    arena: Allocator,
    snapshot: api_exchange.ExchangeSnapshot,
    symbol: []const u8,
    trader: Pubkey,
    trader_account: Pubkey,
) Error!ixs.MarketActionAccounts {
    const market = snapshot.find_market(symbol) orelse return error.UnknownSymbol;

    const orderbook = Pubkey.from_base58(market.marketPubkey) catch return error.InvalidPubkey;
    const spline = Pubkey.from_base58(market.splinePubkey) catch return error.InvalidPubkey;
    const perp_asset_map_b58 = snapshot.exchange.perpAssetMap;
    const perp_asset_map = Pubkey.from_base58(perp_asset_map_b58) catch return error.InvalidPubkey;

    const gti = try arena.alloc(Pubkey, snapshot.exchange.globalTraderIndex.len);
    for (snapshot.exchange.globalTraderIndex, 0..) |s, i| {
        gti[i] = Pubkey.from_base58(s) catch return error.InvalidPubkey;
    }
    const atb = try arena.alloc(Pubkey, snapshot.exchange.activeTraderBuffer.len);
    for (snapshot.exchange.activeTraderBuffer, 0..) |s, i| {
        atb[i] = Pubkey.from_base58(s) catch return error.InvalidPubkey;
    }

    return .{
        .trader = trader,
        .trader_account = trader_account,
        .perp_asset_map = perp_asset_map,
        .orderbook = orderbook,
        .spline_collection = spline,
        .global_trader_index = gti,
        .active_trader_buffer = atb,
    };
}

/// Extract the price/size scale parameters for a symbol.
pub fn market_scale_for(
    snapshot: api_exchange.ExchangeSnapshot,
    symbol: []const u8,
) Error!math.MarketScale {
    const market = snapshot.find_market(symbol) orelse return error.UnknownSymbol;
    return .{
        .tick_size = market.tickSize,
        .base_lots_decimals = market.baseLotsDecimals,
    };
}
