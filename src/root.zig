//! Public entry point for the Rise / Phoenix Zig SDK.
//!
//! The SDK ports the HTTP surface of `@ellipsis-labs/rise` and the Rust
//! `phoenix-rise` crate to Zig 0.16. Coverage:
//!
//!   * Invite activation (access codes + referrals)
//!   * Exchange snapshot, market configs, status, keys
//!   * Orderbook (typed L2 view)
//!   * Markets stats history, next commodity transition
//!   * Trader state, PnL, portfolio values, capabilities
//!   * Funding rate history, overview, hourly history
//!
//! Solana transaction signing and websocket streams are out of scope for
//! this first cut. Add an `ix` module on top once you wire up a Solana
//! primitives library (ed25519, base58, borsh).

const std = @import("std");

pub const http = @import("http.zig");
pub const errors = @import("errors.zig");

/// Low-level Solana primitives (base58, borsh, short_vec, pubkey, …).
pub const sol = @import("sol.zig");

/// Phoenix on-chain layer: program IDs, instruction builders, math.
pub const phoenix = @import("phoenix.zig");

/// WebSocket support (frame codec today; connection driver TODO).
pub const ws = @import("ws.zig");

const client_mod = @import("client.zig");
pub const PhoenixHttpClient = client_mod.PhoenixHttpClient;
pub const Options = client_mod.Options;
pub const Transport = client_mod.Transport;
pub const Error = client_mod.Error;
pub const PhoenixHttpError = client_mod.PhoenixHttpError;
pub const DEFAULT_API_URL = client_mod.DEFAULT_API_URL;

pub const invite = client_mod.invite;
pub const exchange = client_mod.exchange;
pub const markets = client_mod.markets;
pub const orderbook = client_mod.orderbook;
pub const traders = client_mod.traders;
pub const funding = client_mod.funding;

test {
    std.testing.refAllDecls(@This());
    _ = http;
    _ = errors;
    _ = sol;
    _ = phoenix;
    _ = ws;
    _ = client_mod;
    _ = invite;
    _ = exchange;
    _ = markets;
    _ = orderbook;
    _ = traders;
    _ = funding;
}
