//! Phoenix instruction builders.
//!
//! Mirrors the Rust `phoenix-ix` crate. Each builder takes typed params
//! and returns an owned `sol.Instruction`. The caller is responsible for
//! freeing the allocated `accounts` and `data` slices.
//!
//! Accounts that vary by market (orderbook, perp_asset_map, spline
//! collection, global_trader_index, active_trader_buffer) come from the
//! Phoenix HTTP API: `client.exchanges().get_market(symbol)` and
//! `client.exchanges().get_snapshot()`.

const std = @import("std");
const sol = @import("../sol.zig");
const constants = @import("constants.zig");
const order_packet = @import("order_packet.zig");
const types = @import("types.zig");

const Pubkey = sol.Pubkey;
const AccountMeta = sol.AccountMeta;
const Instruction = sol.Instruction;

const C = constants;
const D = constants.Discriminators;

// ---------------------------------------------------------------------------
// register_trader
// ---------------------------------------------------------------------------

pub const RegisterTraderParams = struct {
    payer: Pubkey,
    trader: Pubkey,
    trader_account: Pubkey,
    /// 128 for cross-margin, 1 for isolated.
    max_positions: u64,
    /// 0..=255
    trader_pda_index: u8,
    /// 0 cross-margin; 1..=100 isolated.
    subaccount_index: u8,
};

pub fn register_trader(
    allocator: std.mem.Allocator,
    p: RegisterTraderParams,
) !Instruction {
    if (p.max_positions == 0 or p.max_positions > 128) return error.InvalidMaxPositions;
    if (p.subaccount_index > 100) return error.InvalidSubaccountIndex;

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    var w = sol.borsh.writer(&data, allocator);
    try w.write_bytes(&D.register_trader);
    try w.write_u64_le(p.max_positions);
    try w.write_u8(p.trader_pda_index);
    try w.write_u8(p.subaccount_index);

    var accounts: std.ArrayList(AccountMeta) = .empty;
    errdefer accounts.deinit(allocator);
    try accounts.append(allocator, AccountMeta.readonly(C.PHOENIX_PROGRAM_ID));
    try accounts.append(allocator, AccountMeta.readonly(C.PHOENIX_LOG_AUTHORITY));
    try accounts.append(allocator, AccountMeta.readonly(C.PHOENIX_GLOBAL_CONFIGURATION));
    try accounts.append(allocator, AccountMeta.writable_signer(p.payer));
    try accounts.append(allocator, AccountMeta.readonly(p.trader));
    try accounts.append(allocator, AccountMeta.writable(p.trader_account));
    try accounts.append(allocator, AccountMeta.readonly(C.SYSTEM_PROGRAM_ID));

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try accounts.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// Shared "market-action" accounts (limit/market/cancel share the same shape)
// ---------------------------------------------------------------------------

pub const MarketActionAccounts = struct {
    trader: Pubkey,
    trader_account: Pubkey,
    perp_asset_map: Pubkey,
    orderbook: Pubkey,
    spline_collection: Pubkey,
    /// 1+ writable accounts looked up from the Phoenix `exchange/snapshot`
    /// response (`exchangeKeys.globalTraderIndex`).
    global_trader_index: []const Pubkey,
    /// 1+ writable accounts from the market config
    /// (`activeTraderBuffer`).
    active_trader_buffer: []const Pubkey,
};

fn append_market_action_accounts(
    allocator: std.mem.Allocator,
    accounts: *std.ArrayList(AccountMeta),
    a: MarketActionAccounts,
) !void {
    try accounts.append(allocator, AccountMeta.readonly(C.PHOENIX_PROGRAM_ID));
    try accounts.append(allocator, AccountMeta.readonly(C.PHOENIX_LOG_AUTHORITY));
    try accounts.append(allocator, AccountMeta.writable(C.PHOENIX_GLOBAL_CONFIGURATION));
    try accounts.append(allocator, AccountMeta.readonly_signer(a.trader));
    try accounts.append(allocator, AccountMeta.writable(a.trader_account));
    try accounts.append(allocator, AccountMeta.writable(a.perp_asset_map));
    for (a.global_trader_index) |pk| try accounts.append(allocator, AccountMeta.writable(pk));
    for (a.active_trader_buffer) |pk| try accounts.append(allocator, AccountMeta.writable(pk));
    try accounts.append(allocator, AccountMeta.writable(a.orderbook));
    try accounts.append(allocator, AccountMeta.writable(a.spline_collection));
}

// ---------------------------------------------------------------------------
// place_limit_order
// ---------------------------------------------------------------------------

pub fn place_limit_order(
    allocator: std.mem.Allocator,
    accounts: MarketActionAccounts,
    limit: order_packet.Limit,
) !Instruction {
    if (accounts.global_trader_index.len == 0) return error.EmptyGlobalTraderIndex;
    if (accounts.active_trader_buffer.len == 0) return error.EmptyActiveTraderBuffer;

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    try data.appendSlice(allocator, &D.place_limit_order);
    const encoded = try (order_packet.OrderPacket{ .limit = limit }).encode(allocator);
    defer allocator.free(encoded);
    try data.appendSlice(allocator, encoded);

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try append_market_action_accounts(allocator, &acc, accounts);

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// place_market_order (= ImmediateOrCancel)
// ---------------------------------------------------------------------------

pub fn place_market_order(
    allocator: std.mem.Allocator,
    accounts: MarketActionAccounts,
    ioc: order_packet.ImmediateOrCancel,
) !Instruction {
    if (accounts.global_trader_index.len == 0) return error.EmptyGlobalTraderIndex;
    if (accounts.active_trader_buffer.len == 0) return error.EmptyActiveTraderBuffer;

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    try data.appendSlice(allocator, &D.place_market_order);
    const encoded = try (order_packet.OrderPacket{ .ioc = ioc }).encode(allocator);
    defer allocator.free(encoded);
    try data.appendSlice(allocator, encoded);

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try append_market_action_accounts(allocator, &acc, accounts);

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// cancel_orders_by_id
// ---------------------------------------------------------------------------

pub fn cancel_orders_by_id(
    allocator: std.mem.Allocator,
    accounts: MarketActionAccounts,
    order_ids: []const types.CancelId,
) !Instruction {
    if (accounts.global_trader_index.len == 0) return error.EmptyGlobalTraderIndex;
    if (accounts.active_trader_buffer.len == 0) return error.EmptyActiveTraderBuffer;

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    var w = sol.borsh.writer(&data, allocator);
    try w.write_bytes(&D.cancel_orders_by_id);
    try w.write_u32_le(@intCast(order_ids.len));
    for (order_ids) |c| {
        try w.write_u32_le(c.node_pointer);
        try w.write_u64_le(c.order_id.price_in_ticks);
        try w.write_u64_le(c.order_id.order_sequence_number);
    }

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try append_market_action_accounts(allocator, &acc, accounts);

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// deposit_funds
// ---------------------------------------------------------------------------

pub const DepositFundsParams = struct {
    trader: Pubkey,
    trader_token_account: Pubkey,
    trader_account: Pubkey,
    global_vault: Pubkey,
    amount: u64,
    global_trader_index: []const Pubkey,
    active_trader_buffer: []const Pubkey,
    permission_account: ?Pubkey = null,
};

pub fn deposit_funds(
    allocator: std.mem.Allocator,
    p: DepositFundsParams,
) !Instruction {
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    var w = sol.borsh.writer(&data, allocator);
    try w.write_bytes(&D.deposit_funds);
    try w.write_u64_le(p.amount);

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_PROGRAM_ID));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_LOG_AUTHORITY));
    try acc.append(allocator, AccountMeta.writable(C.PHOENIX_GLOBAL_CONFIGURATION));
    try acc.append(allocator, AccountMeta.readonly_signer(p.trader));
    try acc.append(allocator, AccountMeta.writable(p.trader_token_account));
    try acc.append(allocator, AccountMeta.writable(p.trader_account));
    try acc.append(allocator, AccountMeta.writable(p.global_vault));
    try acc.append(allocator, AccountMeta.readonly(C.SPL_TOKEN_PROGRAM_ID));
    for (p.global_trader_index) |pk| try acc.append(allocator, AccountMeta.writable(pk));
    for (p.active_trader_buffer) |pk| try acc.append(allocator, AccountMeta.writable(pk));
    if (p.permission_account) |pk| try acc.append(allocator, AccountMeta.writable(pk));

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// withdraw_funds (same account shape as deposit)
// ---------------------------------------------------------------------------

pub fn withdraw_funds(
    allocator: std.mem.Allocator,
    p: DepositFundsParams,
) !Instruction {
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    var w = sol.borsh.writer(&data, allocator);
    try w.write_bytes(&D.withdraw_funds);
    try w.write_u64_le(p.amount);

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_PROGRAM_ID));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_LOG_AUTHORITY));
    try acc.append(allocator, AccountMeta.writable(C.PHOENIX_GLOBAL_CONFIGURATION));
    try acc.append(allocator, AccountMeta.readonly_signer(p.trader));
    try acc.append(allocator, AccountMeta.writable(p.trader_token_account));
    try acc.append(allocator, AccountMeta.writable(p.trader_account));
    try acc.append(allocator, AccountMeta.writable(p.global_vault));
    try acc.append(allocator, AccountMeta.readonly(C.SPL_TOKEN_PROGRAM_ID));
    for (p.global_trader_index) |pk| try acc.append(allocator, AccountMeta.writable(pk));
    for (p.active_trader_buffer) |pk| try acc.append(allocator, AccountMeta.writable(pk));
    if (p.permission_account) |pk| try acc.append(allocator, AccountMeta.writable(pk));

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// place_multi_limit_order
// ---------------------------------------------------------------------------

pub const CondensedOrder = struct {
    price_in_ticks: u64,
    size_in_base_lots: u64,
    last_valid_slot: ?u64 = null,
};

pub const MultiLimitOrderParams = struct {
    accounts: MarketActionAccounts,
    bids: []const CondensedOrder,
    asks: []const CondensedOrder,
    client_order_id: ?[16]u8 = null,
    slide: bool = false,
};

pub fn place_multi_limit_order(
    allocator: std.mem.Allocator,
    p: MultiLimitOrderParams,
) !Instruction {
    if (p.accounts.global_trader_index.len == 0) return error.EmptyGlobalTraderIndex;
    if (p.accounts.active_trader_buffer.len == 0) return error.EmptyActiveTraderBuffer;

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    var w = sol.borsh.writer(&data, allocator);
    try w.write_bytes(&D.place_multi_limit_order);

    // MultipleOrderPacket: bids: Vec<CondensedOrder>, asks: Vec<CondensedOrder>,
    //   client_order_id: Option<[u8;16]>, slide: bool
    try w.write_u32_le(@intCast(p.bids.len));
    for (p.bids) |b| try write_condensed_order(&w, b);
    try w.write_u32_le(@intCast(p.asks.len));
    for (p.asks) |a| try write_condensed_order(&w, a);
    if (p.client_order_id) |id| {
        try w.write_option_present();
        try w.write_bytes(&id);
    } else {
        try w.write_option_absent();
    }
    try w.write_bool(p.slide);

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try append_market_action_accounts(allocator, &acc, p.accounts);

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

fn write_condensed_order(w: *sol.borsh.Writer, o: CondensedOrder) !void {
    try w.write_u64_le(o.price_in_ticks);
    try w.write_u64_le(o.size_in_base_lots);
    if (o.last_valid_slot) |s| {
        try w.write_option_present();
        try w.write_u64_le(s);
    } else {
        try w.write_option_absent();
    }
}

// ---------------------------------------------------------------------------
// cancel_stop_loss
// ---------------------------------------------------------------------------

pub const CancelStopLossParams = struct {
    funder: Pubkey,
    trader_account: Pubkey,
    position_authority: Pubkey,
    asset_id: u64,
    execution_direction: types.Direction,
};

pub fn cancel_stop_loss(
    allocator: std.mem.Allocator,
    p: CancelStopLossParams,
) !Instruction {
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    try data.appendSlice(allocator, &D.cancel_stop_loss);
    try data.append(allocator, @intFromEnum(p.execution_direction));

    const stop_loss = try @import("constants.zig").stop_loss_address(p.trader_account, p.asset_id);
    const stop_loss_pda = stop_loss.address;

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_PROGRAM_ID));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_LOG_AUTHORITY));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_GLOBAL_CONFIGURATION));
    try acc.append(allocator, AccountMeta.writable_signer(p.funder));
    try acc.append(allocator, AccountMeta.readonly(p.trader_account));
    try acc.append(allocator, AccountMeta.readonly_signer(p.position_authority));
    try acc.append(allocator, AccountMeta.writable(stop_loss_pda));
    try acc.append(allocator, AccountMeta.readonly(C.SYSTEM_PROGRAM_ID));

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// transfer_collateral
// ---------------------------------------------------------------------------

pub const TransferCollateralParams = struct {
    trader: Pubkey,
    src_trader_account: Pubkey,
    dst_trader_account: Pubkey,
    perp_asset_map: Pubkey,
    amount: u64,
    global_trader_index: []const Pubkey,
    active_trader_buffer: []const Pubkey,
};

pub fn transfer_collateral(
    allocator: std.mem.Allocator,
    p: TransferCollateralParams,
) !Instruction {
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    var w = sol.borsh.writer(&data, allocator);
    try w.write_bytes(&D.transfer_collateral);
    try w.write_u64_le(p.amount);

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_PROGRAM_ID));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_LOG_AUTHORITY));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_GLOBAL_CONFIGURATION));
    try acc.append(allocator, AccountMeta.readonly_signer(p.trader));
    try acc.append(allocator, AccountMeta.writable(p.src_trader_account));
    try acc.append(allocator, AccountMeta.writable(p.dst_trader_account));
    try acc.append(allocator, AccountMeta.readonly(p.perp_asset_map));
    for (p.global_trader_index) |pk| try acc.append(allocator, AccountMeta.writable(pk));
    for (p.active_trader_buffer) |pk| try acc.append(allocator, AccountMeta.writable(pk));

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

pub const TransferCollateralChildToParentParams = struct {
    trader: Pubkey,
    child_trader_account: Pubkey,
    parent_trader_account: Pubkey,
    perp_asset_map: Pubkey,
    global_trader_index: []const Pubkey,
    active_trader_buffer: []const Pubkey,
};

pub fn transfer_collateral_child_to_parent(
    allocator: std.mem.Allocator,
    p: TransferCollateralChildToParentParams,
) !Instruction {
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    try data.appendSlice(allocator, &D.transfer_collateral_child_to_parent);

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_PROGRAM_ID));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_LOG_AUTHORITY));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_GLOBAL_CONFIGURATION));
    try acc.append(allocator, AccountMeta.readonly_signer(p.trader));
    try acc.append(allocator, AccountMeta.writable(p.child_trader_account));
    try acc.append(allocator, AccountMeta.writable(p.parent_trader_account));
    try acc.append(allocator, AccountMeta.readonly(p.perp_asset_map));
    for (p.global_trader_index) |pk| try acc.append(allocator, AccountMeta.writable(pk));
    for (p.active_trader_buffer) |pk| try acc.append(allocator, AccountMeta.writable(pk));

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// sync_parent_to_child
// ---------------------------------------------------------------------------

pub const SyncParentToChildParams = struct {
    trader_wallet: Pubkey,
    parent_trader_account: Pubkey,
    child_trader_account: Pubkey,
    global_trader_index: []const Pubkey,
};

pub fn sync_parent_to_child(
    allocator: std.mem.Allocator,
    p: SyncParentToChildParams,
) !Instruction {
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    try data.appendSlice(allocator, &D.sync_parent_to_child);

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_PROGRAM_ID));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_LOG_AUTHORITY));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_GLOBAL_CONFIGURATION));
    try acc.append(allocator, AccountMeta.readonly_signer(p.trader_wallet));
    try acc.append(allocator, AccountMeta.readonly(p.parent_trader_account));
    try acc.append(allocator, AccountMeta.writable(p.child_trader_account));
    for (p.global_trader_index) |pk| try acc.append(allocator, AccountMeta.writable(pk));

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// ember_deposit  (program_id = EMBER_PROGRAM_ID)
// ---------------------------------------------------------------------------

pub const EmberParams = struct {
    trader: Pubkey,
    usdc_mint: Pubkey,
    canonical_mint: Pubkey,
    trader_usdc_account: Pubkey,
    trader_phoenix_account: Pubkey,
};

pub fn ember_deposit(
    allocator: std.mem.Allocator,
    p: EmberParams,
    amount: u64,
) !Instruction {
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    var w = sol.borsh.writer(&data, allocator);
    try w.write_bytes(&D.ember_deposit);
    try w.write_u64_le(amount);

    const ember_state = (try @import("constants.zig").ember_state_address()).address;
    const ember_vault = (try @import("constants.zig").ember_vault_address()).address;

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try acc.append(allocator, AccountMeta.readonly_signer(p.trader));
    try acc.append(allocator, AccountMeta.readonly(ember_state));
    try acc.append(allocator, AccountMeta.readonly(p.usdc_mint));
    try acc.append(allocator, AccountMeta.writable(p.canonical_mint));
    try acc.append(allocator, AccountMeta.writable(p.trader_usdc_account));
    try acc.append(allocator, AccountMeta.writable(p.trader_phoenix_account));
    try acc.append(allocator, AccountMeta.writable(ember_vault));
    try acc.append(allocator, AccountMeta.readonly(C.SPL_TOKEN_PROGRAM_ID));

    return .{
        .program_id = C.EMBER_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

/// `amount = null` withdraws the full balance.
pub fn ember_withdraw(
    allocator: std.mem.Allocator,
    p: EmberParams,
    amount: ?u64,
) !Instruction {
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    var w = sol.borsh.writer(&data, allocator);
    try w.write_bytes(&D.ember_withdraw);
    if (amount) |a| {
        try w.write_option_present();
        try w.write_u64_le(a);
    } else {
        try w.write_option_absent();
    }

    const ember_state = (try @import("constants.zig").ember_state_address()).address;
    const ember_vault = (try @import("constants.zig").ember_vault_address()).address;

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try acc.append(allocator, AccountMeta.readonly_signer(p.trader));
    try acc.append(allocator, AccountMeta.readonly(ember_state));
    try acc.append(allocator, AccountMeta.readonly(p.usdc_mint));
    try acc.append(allocator, AccountMeta.writable(p.canonical_mint));
    try acc.append(allocator, AccountMeta.writable(p.trader_usdc_account));
    try acc.append(allocator, AccountMeta.writable(p.trader_phoenix_account));
    try acc.append(allocator, AccountMeta.writable(ember_vault));
    try acc.append(allocator, AccountMeta.readonly(C.SPL_TOKEN_PROGRAM_ID));

    return .{
        .program_id = C.EMBER_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// create_conditional_orders_account
// ---------------------------------------------------------------------------

pub const CreateConditionalOrdersAccountParams = struct {
    payer: Pubkey,
    trader_wallet: Pubkey,
    trader_account: Pubkey,
    trader_conditional_orders: Pubkey,
    /// Account slot capacity (must be > 0).
    capacity: u8,
};

pub fn create_conditional_orders_account(
    allocator: std.mem.Allocator,
    p: CreateConditionalOrdersAccountParams,
) !Instruction {
    if (p.capacity == 0) return error.InvalidConditionalOrdersCapacity;

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    try data.appendSlice(allocator, &D.create_conditional_orders_account);
    try data.append(allocator, p.capacity);

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_PROGRAM_ID));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_LOG_AUTHORITY));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_GLOBAL_CONFIGURATION));
    try acc.append(allocator, AccountMeta.writable_signer(p.payer));
    try acc.append(allocator, AccountMeta.readonly(p.trader_wallet));
    try acc.append(allocator, AccountMeta.readonly(p.trader_account));
    try acc.append(allocator, AccountMeta.writable(p.trader_conditional_orders));
    try acc.append(allocator, AccountMeta.readonly(C.SYSTEM_PROGRAM_ID));

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// place_position_conditional_order
// ---------------------------------------------------------------------------

pub const PlacePositionConditionalOrderParams = struct {
    payer: Pubkey,
    trader_account: Pubkey,
    perp_asset_map: Pubkey,
    orderbook: Pubkey,
    spline_collection: Pubkey,
    global_trader_index: []const Pubkey,
    active_trader_buffer: []const Pubkey,
    trader_wallet: Pubkey,
    trader_conditional_orders: Pubkey,
    asset_id: u32,
    greater_trigger_order: ?types.TriggerOrderParams = null,
    less_trigger_order: ?types.TriggerOrderParams = null,
    /// Exactly one of size_base_lots or size_percent must be set.
    size_base_lots: ?u64 = null,
    /// 0..=100. Used when sizing relative to existing position.
    size_percent: ?u8 = null,
};

pub fn place_position_conditional_order(
    allocator: std.mem.Allocator,
    p: PlacePositionConditionalOrderParams,
) !Instruction {
    if (p.greater_trigger_order == null and p.less_trigger_order == null) {
        return error.MissingTrigger;
    }
    if ((p.size_base_lots == null) == (p.size_percent == null)) {
        return error.SizingAmbiguous;
    }
    if (p.global_trader_index.len == 0) return error.EmptyGlobalTraderIndex;
    if (p.active_trader_buffer.len == 0) return error.EmptyActiveTraderBuffer;

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    var w = sol.borsh.writer(&data, allocator);
    try w.write_bytes(&D.place_position_conditional_order);
    try w.write_u32_le(p.asset_id);
    try write_option_trigger(&w, p.greater_trigger_order);
    try write_option_trigger(&w, p.less_trigger_order);
    try write_option_u64(&w, p.size_base_lots);
    if (p.size_percent) |pct| {
        try w.write_option_present();
        try w.write_u8(pct);
    } else {
        try w.write_option_absent();
    }

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_PROGRAM_ID));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_LOG_AUTHORITY));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_GLOBAL_CONFIGURATION));
    try acc.append(allocator, AccountMeta.writable_signer(p.payer));
    try acc.append(allocator, AccountMeta.writable(p.trader_account));
    try acc.append(allocator, AccountMeta.writable(p.perp_asset_map));
    for (p.global_trader_index) |pk| try acc.append(allocator, AccountMeta.writable(pk));
    for (p.active_trader_buffer) |pk| try acc.append(allocator, AccountMeta.writable(pk));
    try acc.append(allocator, AccountMeta.writable(p.orderbook));
    try acc.append(allocator, AccountMeta.writable(p.spline_collection));
    try acc.append(allocator, AccountMeta.readonly_signer(p.trader_wallet));
    try acc.append(allocator, AccountMeta.writable(p.trader_conditional_orders));
    try acc.append(allocator, AccountMeta.readonly(C.SYSTEM_PROGRAM_ID));

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// place_attached_conditional_order  (attaches triggers to a resting order)
// ---------------------------------------------------------------------------

pub const PlaceAttachedConditionalOrderParams = struct {
    trader_account: Pubkey,
    trader_wallet: Pubkey,
    orderbook: Pubkey,
    trader_conditional_orders: Pubkey,
    payer: Pubkey,
    global_trader_index: []const Pubkey,
    active_trader_buffer: []const Pubkey,
    order_id: types.FifoOrderId,
    asset_id: u32,
    greater_trigger_order: ?types.TriggerOrderParams = null,
    less_trigger_order: ?types.TriggerOrderParams = null,
};

pub fn place_attached_conditional_order(
    allocator: std.mem.Allocator,
    p: PlaceAttachedConditionalOrderParams,
) !Instruction {
    if (p.greater_trigger_order == null and p.less_trigger_order == null) {
        return error.MissingTrigger;
    }
    if (p.global_trader_index.len == 0) return error.EmptyGlobalTraderIndex;
    if (p.active_trader_buffer.len == 0) return error.EmptyActiveTraderBuffer;

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    var w = sol.borsh.writer(&data, allocator);
    try w.write_bytes(&D.place_attached_conditional_order);
    // FifoOrderId: price_in_ticks (u64) + order_sequence_number (u64)
    try w.write_u64_le(p.order_id.price_in_ticks);
    try w.write_u64_le(p.order_id.order_sequence_number);
    try w.write_u32_le(p.asset_id);
    try write_option_trigger(&w, p.greater_trigger_order);
    try write_option_trigger(&w, p.less_trigger_order);

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_PROGRAM_ID));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_LOG_AUTHORITY));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_GLOBAL_CONFIGURATION));
    try acc.append(allocator, AccountMeta.writable(p.trader_account));
    try acc.append(allocator, AccountMeta.readonly_signer(p.trader_wallet));
    try acc.append(allocator, AccountMeta.writable(p.orderbook));
    try acc.append(allocator, AccountMeta.writable(p.trader_conditional_orders));
    try acc.append(allocator, AccountMeta.writable_signer(p.payer));
    for (p.global_trader_index) |pk| try acc.append(allocator, AccountMeta.writable(pk));
    for (p.active_trader_buffer) |pk| try acc.append(allocator, AccountMeta.writable(pk));
    try acc.append(allocator, AccountMeta.readonly(C.SYSTEM_PROGRAM_ID));

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// place_limit_order_with_conditionals  (limit + bracket triggers atomic)
// ---------------------------------------------------------------------------

pub const PlaceLimitOrderWithConditionalsParams = struct {
    trader_wallet: Pubkey,
    trader_account: Pubkey,
    perp_asset_map: Pubkey,
    orderbook: Pubkey,
    spline_collection: Pubkey,
    global_trader_index: []const Pubkey,
    active_trader_buffer: []const Pubkey,
    payer: Pubkey,
    trader_conditional_orders: Pubkey,
    order_packet: order_packet.OrderPacket,
    slot: u64 = 0,
    greater_trigger_order: ?types.TriggerOrderParams = null,
    less_trigger_order: ?types.TriggerOrderParams = null,
};

pub fn place_limit_order_with_conditionals(
    allocator: std.mem.Allocator,
    p: PlaceLimitOrderWithConditionalsParams,
) !Instruction {
    if (p.greater_trigger_order == null and p.less_trigger_order == null) {
        return error.MissingTrigger;
    }
    if (p.global_trader_index.len == 0) return error.EmptyGlobalTraderIndex;
    if (p.active_trader_buffer.len == 0) return error.EmptyActiveTraderBuffer;

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    try data.appendSlice(allocator, &D.place_limit_order_with_conditionals);
    // OrderPacket encoded inline.
    const packet_bytes = try p.order_packet.encode(allocator);
    defer allocator.free(packet_bytes);
    try data.appendSlice(allocator, packet_bytes);

    var w = sol.borsh.writer(&data, allocator);
    try w.write_u64_le(p.slot);
    try write_option_trigger(&w, p.greater_trigger_order);
    try write_option_trigger(&w, p.less_trigger_order);

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_PROGRAM_ID));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_LOG_AUTHORITY));
    try acc.append(allocator, AccountMeta.writable(C.PHOENIX_GLOBAL_CONFIGURATION));
    try acc.append(allocator, AccountMeta.readonly_signer(p.trader_wallet));
    try acc.append(allocator, AccountMeta.writable(p.trader_account));
    try acc.append(allocator, AccountMeta.writable(p.perp_asset_map));
    for (p.global_trader_index) |pk| try acc.append(allocator, AccountMeta.writable(pk));
    for (p.active_trader_buffer) |pk| try acc.append(allocator, AccountMeta.writable(pk));
    try acc.append(allocator, AccountMeta.writable(p.orderbook));
    try acc.append(allocator, AccountMeta.writable(p.spline_collection));
    try acc.append(allocator, AccountMeta.writable_signer(p.payer));
    try acc.append(allocator, AccountMeta.writable(p.trader_conditional_orders));
    try acc.append(allocator, AccountMeta.readonly(C.SYSTEM_PROGRAM_ID));

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// cancel_conditional_order
// ---------------------------------------------------------------------------

pub const CancelConditionalOrderParams = struct {
    trader_account: Pubkey,
    trader_wallet: Pubkey,
    orderbook: Pubkey,
    trader_conditional_orders: Pubkey,
    /// 0..=191 (`MAX_CONDITIONAL_ORDER_INDEX`).
    conditional_order_index: u8,
    /// At least one of `disable_first`/`disable_second` must be true.
    disable_first: bool = false,
    disable_second: bool = false,
};

pub fn cancel_conditional_order(
    allocator: std.mem.Allocator,
    p: CancelConditionalOrderParams,
) !Instruction {
    if (p.conditional_order_index > types.MAX_CONDITIONAL_ORDER_INDEX) {
        return error.InvalidConditionalOrderIndex;
    }
    if (!p.disable_first and !p.disable_second) {
        return error.MissingDisableFlag;
    }

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    var w = sol.borsh.writer(&data, allocator);
    try w.write_bytes(&D.cancel_conditional_order);
    try w.write_u8(p.conditional_order_index);
    try w.write_bool(p.disable_first);
    try w.write_bool(p.disable_second);

    var acc: std.ArrayList(AccountMeta) = .empty;
    errdefer acc.deinit(allocator);
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_PROGRAM_ID));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_LOG_AUTHORITY));
    try acc.append(allocator, AccountMeta.readonly(C.PHOENIX_GLOBAL_CONFIGURATION));
    try acc.append(allocator, AccountMeta.writable(p.trader_account));
    try acc.append(allocator, AccountMeta.readonly_signer(p.trader_wallet));
    try acc.append(allocator, AccountMeta.writable(p.orderbook));
    try acc.append(allocator, AccountMeta.writable(p.trader_conditional_orders));

    return .{
        .program_id = C.PHOENIX_PROGRAM_ID,
        .accounts = try acc.toOwnedSlice(allocator),
        .data = try data.toOwnedSlice(allocator),
    };
}

// ---------------------------------------------------------------------------
// Borsh helpers used by conditional-order builders
// ---------------------------------------------------------------------------

fn write_option_u64(w: *sol.borsh.Writer, value: ?u64) !void {
    if (value) |v| {
        try w.write_option_present();
        try w.write_u64_le(v);
    } else {
        try w.write_option_absent();
    }
}

fn write_option_trigger(w: *sol.borsh.Writer, value: ?types.TriggerOrderParams) !void {
    if (value) |t| {
        try w.write_option_present();
        try w.write_u8(@intFromEnum(t.trigger_direction));
        try w.write_u8(@intFromEnum(t.trade_side));
        try w.write_u8(@intFromEnum(t.order_kind));
        try w.write_u64_le(t.trigger_price);
        try w.write_u64_le(t.execution_price);
    } else {
        try w.write_option_absent();
    }
}

/// Free an instruction returned by any builder above.
pub fn free_instruction(allocator: std.mem.Allocator, ix: Instruction) void {
    allocator.free(ix.accounts);
    allocator.free(ix.data);
}

test "register_trader data layout" {
    const payer = try Pubkey.from_base58("11111111111111111111111111111112");
    const trader = payer;
    const trader_account = payer;

    var ix = try register_trader(std.testing.allocator, .{
        .payer = payer,
        .trader = trader,
        .trader_account = trader_account,
        .max_positions = 128,
        .trader_pda_index = 0,
        .subaccount_index = 5,
    });
    defer free_instruction(std.testing.allocator, ix);

    try std.testing.expectEqual(@as(usize, 18), ix.data.len);
    try std.testing.expectEqualSlices(u8, &D.register_trader, ix.data[0..8]);
    try std.testing.expectEqual(@as(u8, 5), ix.data[17]); // subaccount index
    try std.testing.expectEqual(@as(usize, 7), ix.accounts.len);
}

test "transfer_collateral data layout" {
    const pk: Pubkey = .zero;
    var ix = try transfer_collateral(std.testing.allocator, .{
        .trader = pk,
        .src_trader_account = pk,
        .dst_trader_account = pk,
        .perp_asset_map = pk,
        .amount = 1_000_000,
        .global_trader_index = &.{pk},
        .active_trader_buffer = &.{pk},
    });
    defer free_instruction(std.testing.allocator, ix);
    try std.testing.expectEqual(@as(usize, 16), ix.data.len);
    try std.testing.expectEqualSlices(u8, &D.transfer_collateral, ix.data[0..8]);
}

test "ember_withdraw None has Option=0" {
    const pk: Pubkey = .zero;
    const ix = try ember_withdraw(std.testing.allocator, .{
        .trader = pk,
        .usdc_mint = pk,
        .canonical_mint = pk,
        .trader_usdc_account = pk,
        .trader_phoenix_account = pk,
    }, null);
    defer free_instruction(std.testing.allocator, ix);
    try std.testing.expectEqual(@as(usize, 9), ix.data.len);
    try std.testing.expectEqual(@as(u8, 0), ix.data[8]);
}

test "cancel_conditional_order data layout" {
    const pk: Pubkey = .zero;
    const ix = try cancel_conditional_order(std.testing.allocator, .{
        .trader_account = pk,
        .trader_wallet = pk,
        .orderbook = pk,
        .trader_conditional_orders = pk,
        .conditional_order_index = 5,
        .disable_first = true,
        .disable_second = false,
    });
    defer free_instruction(std.testing.allocator, ix);
    // 8 disc + 1 index + 1 bool + 1 bool = 11
    try std.testing.expectEqual(@as(usize, 11), ix.data.len);
    try std.testing.expectEqualSlices(u8, &D.cancel_conditional_order, ix.data[0..8]);
    try std.testing.expectEqual(@as(u8, 5), ix.data[8]);
    try std.testing.expectEqual(@as(u8, 1), ix.data[9]);
    try std.testing.expectEqual(@as(u8, 0), ix.data[10]);
}

test "place_attached_conditional_order discriminator + size" {
    const pk: Pubkey = .zero;
    const ix = try place_attached_conditional_order(std.testing.allocator, .{
        .trader_account = pk,
        .trader_wallet = pk,
        .orderbook = pk,
        .trader_conditional_orders = pk,
        .payer = pk,
        .global_trader_index = &.{pk},
        .active_trader_buffer = &.{pk},
        .order_id = .{ .price_in_ticks = 100, .order_sequence_number = 7 },
        .asset_id = 0,
        .greater_trigger_order = .{
            .trigger_direction = .greater_than,
            .trade_side = .ask,
            .order_kind = .ioc,
            .trigger_price = 200,
            .execution_price = 199,
        },
    });
    defer free_instruction(std.testing.allocator, ix);
    // 8 disc + 16 (FifoOrderId) + 4 (asset_id) + 1 + 19 (Some trigger) + 1 (None) = 49
    try std.testing.expectEqual(@as(usize, 49), ix.data.len);
    try std.testing.expectEqualSlices(u8, &D.place_attached_conditional_order, ix.data[0..8]);
}

test "create_conditional_orders_account carries capacity" {
    const pk: Pubkey = .zero;
    const ix = try create_conditional_orders_account(std.testing.allocator, .{
        .payer = pk,
        .trader_wallet = pk,
        .trader_account = pk,
        .trader_conditional_orders = pk,
        .capacity = 10,
    });
    defer free_instruction(std.testing.allocator, ix);
    try std.testing.expectEqual(@as(usize, 9), ix.data.len);
    try std.testing.expectEqual(@as(u8, 10), ix.data[8]);
}

test "sync_parent_to_child discriminator-only" {
    const pk: Pubkey = .zero;
    const ix = try sync_parent_to_child(std.testing.allocator, .{
        .trader_wallet = pk,
        .parent_trader_account = pk,
        .child_trader_account = pk,
        .global_trader_index = &.{pk},
    });
    defer free_instruction(std.testing.allocator, ix);
    try std.testing.expectEqual(@as(usize, 8), ix.data.len);
    try std.testing.expectEqualSlices(u8, &D.sync_parent_to_child, ix.data);
}

test "place_limit_order discriminator prefix" {
    const pk: Pubkey = .zero;
    var ix = try place_limit_order(std.testing.allocator, .{
        .trader = pk,
        .trader_account = pk,
        .perp_asset_map = pk,
        .orderbook = pk,
        .spline_collection = pk,
        .global_trader_index = &.{pk},
        .active_trader_buffer = &.{pk},
    }, .{
        .side = .bid,
        .price_in_ticks = 100,
        .num_base_lots = 1,
    });
    defer free_instruction(std.testing.allocator, ix);
    try std.testing.expectEqualSlices(u8, &D.place_limit_order, ix.data[0..8]);
}
