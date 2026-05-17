//! Top-level Phoenix HTTP client.
//!
//! Mirrors the TypeScript SDK's `PhoenixHttpClient` and Rust's
//! `phoenix_rise::PhoenixHttpClient`. Holds one `Transport` plus typed
//! handles for each route family.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const http = @import("http.zig");

pub const Transport = http.Transport;
pub const Error = http.Error;
pub const PhoenixHttpError = http.PhoenixHttpError;
pub const DEFAULT_API_URL = http.default_api_url;

pub const invite = @import("api/invite.zig");
pub const exchange = @import("api/exchange.zig");
pub const markets = @import("api/markets.zig");
pub const orderbook = @import("api/orderbook.zig");
pub const traders = @import("api/traders.zig");
pub const funding = @import("api/funding.zig");

pub const Options = struct {
    api_url: []const u8 = DEFAULT_API_URL,
};

pub const PhoenixHttpClient = struct {
    transport: Transport,

    pub fn init(allocator: Allocator, io: Io, options: Options) !PhoenixHttpClient {
        return .{ .transport = try Transport.init(allocator, io, options.api_url) };
    }

    pub fn deinit(self: *PhoenixHttpClient) void {
        self.transport.deinit();
    }

    pub fn invites(self: *PhoenixHttpClient) invite.Client {
        return .{ .transport = &self.transport };
    }
    pub fn exchanges(self: *PhoenixHttpClient) exchange.Client {
        return .{ .transport = &self.transport };
    }
    pub fn markets_api(self: *PhoenixHttpClient) markets.Client {
        return .{ .transport = &self.transport };
    }
    pub fn orderbooks(self: *PhoenixHttpClient) orderbook.Client {
        return .{ .transport = &self.transport };
    }
    pub fn traders_api(self: *PhoenixHttpClient) traders.Client {
        return .{ .transport = &self.transport };
    }
    pub fn fundings(self: *PhoenixHttpClient) funding.Client {
        return .{ .transport = &self.transport };
    }

    /// Last structured server error, if the most recent call failed with
    /// `error.PhoenixHttpFailure`. Borrowed; valid until the next request.
    pub fn last_error(self: *PhoenixHttpClient) ?PhoenixHttpError {
        return self.transport.last_error;
    }
};
