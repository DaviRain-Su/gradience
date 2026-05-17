//! Bindings for `/exchange/*` and `/v1/exchange/*` endpoints.
//!
//! Two flavors:
//!   - `getSnapshot()`         — raw `std.json.Value` (forward-compat).
//!   - `getSnapshotTyped()`    — typed `ExchangeSnapshot` with only the
//!                               fields the SDK actually uses for trading,
//!                               plus helpers that produce inputs ready for
//!                               `phoenix.ixs.*` builders.

const std = @import("std");
const http = @import("../http.zig");

const Transport = http.Transport;
const Error = http.Error;

// ---------------------------------------------------------------------------
// Typed snapshot — only trading-critical fields. Unknown fields ignored.
// ---------------------------------------------------------------------------

pub const Authorities = struct {
    @"rootAuthority": []const u8,
    @"riskAuthority": []const u8,
    @"marketAuthority": []const u8,
    @"oracleAuthority": []const u8,
};

pub const Exchange = struct {
    @"programId": []const u8,
    @"globalConfig": []const u8,
    @"perpAssetMap": []const u8,
    @"globalTraderIndex": []const []const u8,
    @"activeTraderBuffer": []const []const u8,
    @"canonicalMint": []const u8,
    @"usdcMint": []const u8,
    @"globalVault": []const u8,
    @"currentAuthorities": Authorities,
    @"active": bool,
};

pub const Market = struct {
    symbol: []const u8,
    @"assetId": u32,
    @"marketStatus": []const u8,
    @"marketPubkey": []const u8,
    @"splinePubkey": []const u8,
    @"tickSize": u64,
    @"baseLotsDecimals": i8,
    @"takerFee": f64,
    @"makerFee": f64,
};

pub const ExchangeSnapshot = struct {
    version: u32,
    slot: u64,
    exchange: Exchange,
    markets: []const Market,

    pub fn findMarket(self: ExchangeSnapshot, symbol: []const u8) ?Market {
        for (self.markets) |m| {
            if (std.mem.eql(u8, m.symbol, symbol)) return m;
        }
        return null;
    }
};

pub const Client = struct {
    transport: *Transport,

    pub fn getExchange(self: Client) Error!std.json.Parsed(std.json.Value) {
        return self.transport.send_json(std.json.Value, .GET, "/exchange", .{});
    }

    pub fn getSnapshot(self: Client) Error!std.json.Parsed(std.json.Value) {
        return self.transport.send_json(std.json.Value, .GET, "/v1/exchange/snapshot", .{});
    }

    pub fn getSnapshotTyped(self: Client) Error!std.json.Parsed(ExchangeSnapshot) {
        return self.transport.send_json(ExchangeSnapshot, .GET, "/v1/exchange/snapshot", .{});
    }

    pub fn getStatus(self: Client) Error!std.json.Parsed(std.json.Value) {
        return self.transport.send_json(std.json.Value, .GET, "/exchange/status", .{});
    }

    pub fn getKeys(self: Client) Error!std.json.Parsed(std.json.Value) {
        return self.transport.send_json(std.json.Value, .GET, "/exchange/keys", .{});
    }

    pub fn getMarkets(self: Client) Error!std.json.Parsed(std.json.Value) {
        return self.transport.send_json(std.json.Value, .GET, "/exchange/markets", .{});
    }

    pub fn getMarket(
        self: Client,
        symbol: []const u8,
    ) Error!std.json.Parsed(std.json.Value) {
        var buf: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer buf.deinit();
        buf.writer.writeAll("/exchange/market/") catch return error.OutOfMemory;
        encodePath(&buf.writer, symbol) catch return error.OutOfMemory;
        return self.transport.send_json(std.json.Value, .GET, buf.written(), .{});
    }
};

fn encodePath(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        const safe = (c >= 'A' and c <= 'Z') or
            (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '-' or c == '_' or c == '.' or c == '~';
        if (safe) {
            try w.writeByte(c);
        } else {
            try w.print("%{X:0>2}", .{c});
        }
    }
}
