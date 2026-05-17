//! Phoenix shared types — mirrors `rust/ix/src/types.rs`.

const std = @import("std");

pub const Side = enum(u8) {
    bid = 0,
    ask = 1,
};

pub const OrderFlags = enum(u8) {
    none = 0,
    reduce_only = 128, // 1 << 7
};

pub const SelfTradeBehavior = enum(u8) {
    abort = 0,
    cancel_provide = 1,
    decrement_take = 2,
};

pub const Direction = enum(u8) {
    greater_than = 0,
    less_than = 1,
};

pub const StopLossOrderKind = enum(u8) {
    ioc = 0,
    limit = 1,
};

pub const FifoOrderId = struct {
    price_in_ticks: u64,
    order_sequence_number: u64,
};

pub const CancelId = struct {
    node_pointer: u32 = 0,
    order_id: FifoOrderId,

    pub fn new(price_in_ticks: u64, order_sequence_number: u64) CancelId {
        return .{
            .node_pointer = 0,
            .order_id = .{
                .price_in_ticks = price_in_ticks,
                .order_sequence_number = order_sequence_number,
            },
        };
    }
};

/// 16-byte client order ID (typically a u128 little-endian).
pub fn client_order_id_from_u128(id: u128) [16]u8 {
    var out: [16]u8 = undefined;
    std.mem.writeInt(u128, &out, id, .little);
    return out;
}

/// Per-leg trigger for conditional / stop-loss / take-profit orders.
/// Borsh layout: 1 + 1 + 1 + 8 + 8 = 19 bytes.
pub const TriggerOrderParams = struct {
    trigger_direction: Direction,
    trade_side: Side,
    order_kind: StopLossOrderKind,
    trigger_price: u64,
    execution_price: u64,
};

pub const MAX_CONDITIONAL_ORDER_INDEX: u8 = 191;
