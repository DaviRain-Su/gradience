//! Phoenix-specific layer: program IDs, instruction builders, order math.

const std = @import("std");

pub const constants = @import("phoenix/constants.zig");
pub const types = @import("phoenix/types.zig");
pub const order_packet = @import("phoenix/order_packet.zig");
pub const ixs = @import("phoenix/ixs.zig");
pub const math = @import("phoenix/math.zig");
pub const snapshot = @import("phoenix/snapshot.zig");

pub const PHOENIX_PROGRAM_ID = constants.PHOENIX_PROGRAM_ID;
pub const Side = types.Side;
pub const OrderFlags = types.OrderFlags;
pub const SelfTradeBehavior = types.SelfTradeBehavior;
pub const CancelId = types.CancelId;
pub const OrderPacket = order_packet.OrderPacket;
pub const Limit = order_packet.Limit;
pub const ImmediateOrCancel = order_packet.ImmediateOrCancel;
pub const PostOnly = order_packet.PostOnly;
pub const MarketScale = math.MarketScale;

test {
    std.testing.refAllDecls(@This());
    _ = constants;
    _ = types;
    _ = order_packet;
    _ = ixs;
    _ = math;
    _ = snapshot;
}
