//! Borsh-encoded OrderPacket — mirrors `rust/ix/src/order_packet.rs`.
//!
//! Wire layout (all little-endian):
//!   kind: u8 (0=PostOnly, 1=Limit, 2=ImmediateOrCancel)
//!   ...kind-specific fields, with Borsh Option<T> = u8 tag + payload.

const std = @import("std");
const sol = @import("../sol.zig");
const types = @import("types.zig");

const Side = types.Side;
const OrderFlags = types.OrderFlags;
const SelfTradeBehavior = types.SelfTradeBehavior;

pub const Limit = struct {
    side: Side,
    price_in_ticks: u64,
    num_base_lots: u64,
    self_trade_behavior: SelfTradeBehavior = .abort,
    match_limit: ?u64 = null,
    client_order_id: [16]u8 = @splat(0),
    last_valid_slot: ?u64 = null,
    order_flags: OrderFlags = .none,
    cancel_existing: bool = false,
};

pub const PostOnly = struct {
    side: Side,
    price_in_ticks: u64,
    num_base_lots: u64,
    client_order_id: [16]u8 = @splat(0),
    slide: bool = false,
    last_valid_slot: ?u64 = null,
    order_flags: OrderFlags = .none,
    cancel_existing: bool = false,
};

pub const ImmediateOrCancel = struct {
    side: Side,
    /// `null` for market orders; the program walks the book without
    /// price protection.
    price_in_ticks: ?u64 = null,
    num_base_lots: u64,
    num_quote_lots: ?u64 = null,
    min_base_lots_to_fill: u64 = 0,
    min_quote_lots_to_fill: u64 = 0,
    self_trade_behavior: SelfTradeBehavior = .abort,
    match_limit: ?u64 = null,
    client_order_id: [16]u8 = @splat(0),
    last_valid_slot: ?u64 = null,
    order_flags: OrderFlags = .none,
    cancel_existing: bool = false,
};

pub const OrderPacket = union(enum) {
    post_only: PostOnly,
    limit: Limit,
    ioc: ImmediateOrCancel,

    pub fn encode(self: OrderPacket, allocator: std.mem.Allocator) ![]u8 {
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(allocator);
        var w = sol.borsh.writer(&list, allocator);

        switch (self) {
            .post_only => |p| {
                try w.write_u8(0);
                try w.write_u8(@intFromEnum(p.side));
                try w.write_u64_le(p.price_in_ticks);
                try w.write_u64_le(p.num_base_lots);
                try w.write_bytes(&p.client_order_id);
                try w.write_bool(p.slide);
                try write_option_u64(&w, p.last_valid_slot);
                try w.write_u8(@intFromEnum(p.order_flags));
                try w.write_bool(p.cancel_existing);
            },
            .limit => |l| {
                try w.write_u8(1);
                try w.write_u8(@intFromEnum(l.side));
                try w.write_u64_le(l.price_in_ticks);
                try w.write_u64_le(l.num_base_lots);
                try w.write_u8(@intFromEnum(l.self_trade_behavior));
                try write_option_u64(&w, l.match_limit);
                try w.write_bytes(&l.client_order_id);
                try write_option_u64(&w, l.last_valid_slot);
                try w.write_u8(@intFromEnum(l.order_flags));
                try w.write_bool(l.cancel_existing);
            },
            .ioc => |ioc| {
                try w.write_u8(2);
                try w.write_u8(@intFromEnum(ioc.side));
                try write_option_u64(&w, ioc.price_in_ticks);
                try w.write_u64_le(ioc.num_base_lots);
                try write_option_u64(&w, ioc.num_quote_lots);
                try w.write_u64_le(ioc.min_base_lots_to_fill);
                try w.write_u64_le(ioc.min_quote_lots_to_fill);
                try w.write_u8(@intFromEnum(ioc.self_trade_behavior));
                try write_option_u64(&w, ioc.match_limit);
                try w.write_bytes(&ioc.client_order_id);
                try write_option_u64(&w, ioc.last_valid_slot);
                try w.write_u8(@intFromEnum(ioc.order_flags));
                try w.write_bool(ioc.cancel_existing);
            },
        }
        return list.toOwnedSlice(allocator);
    }
};

fn write_option_u64(w: *sol.borsh.Writer, value: ?u64) !void {
    if (value) |v| {
        try w.write_option_present();
        try w.write_u64_le(v);
    } else {
        try w.write_option_absent();
    }
}

test "IOC with absent price encodes Option<u64>=None" {
    const packet: OrderPacket = .{ .ioc = .{
        .side = .bid,
        .price_in_ticks = null,
        .num_base_lots = 1000,
    } };
    const bytes = try packet.encode(std.testing.allocator);
    defer std.testing.allocator.free(bytes);

    // kind(2) side(0) option_tag(0)
    try std.testing.expectEqual(@as(u8, 2), bytes[0]);
    try std.testing.expectEqual(@as(u8, 0), bytes[1]); // side=Bid
    try std.testing.expectEqual(@as(u8, 0), bytes[2]); // price = None
}

test "Limit packet encodes side and price" {
    const packet: OrderPacket = .{ .limit = .{
        .side = .ask,
        .price_in_ticks = 0xdeadbeef,
        .num_base_lots = 5,
    } };
    const bytes = try packet.encode(std.testing.allocator);
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqual(@as(u8, 1), bytes[0]); // kind=Limit
    try std.testing.expectEqual(@as(u8, 1), bytes[1]); // side=Ask
    var price_buf: [8]u8 = undefined;
    @memcpy(&price_buf, bytes[2..10]);
    try std.testing.expectEqual(@as(u64, 0xdeadbeef), std.mem.readInt(u64, &price_buf, .little));
}
