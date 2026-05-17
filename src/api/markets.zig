//! Bindings for `/exchange/markets`, `/exchange/market/{symbol}`,
//! `/v1/market/{symbol}/stats`, `/v1/market/next-commodity-market-transition`.

const std = @import("std");
const http = @import("../http.zig");

const Transport = http.Transport;
const Error = http.Error;

pub const StatsHistoryParams = struct {
    resolution: ?[]const u8 = null,
    start_time: ?i64 = null,
    end_time: ?i64 = null,
    limit: ?u32 = null,
};

/// Strongly-typed subset of `/exchange/market/{symbol}` — the fields you
/// actually need to drive instruction builders. Unknown fields are ignored.
pub const MarketConfig = struct {
    symbol: []const u8,
    @"assetId": u32,
    @"marketStatus": []const u8,
    @"marketPubkey": []const u8,
    @"splinePubkey": []const u8,
    @"tickSize": u64,
    @"baseLotsDecimals": u8,
    @"takerFee": f64,
    @"makerFee": f64,
    @"fundingIntervalSeconds": u64,
    @"fundingPeriodSeconds": u64,
    @"maxFundingRatePerInterval": u64,
    @"isolatedOnly": bool,
};

pub const Client = struct {
    transport: *Transport,

    pub fn get_markets(self: Client) Error!std.json.Parsed(std.json.Value) {
        return self.transport.send_json(std.json.Value, .GET, "/exchange/markets", .{});
    }

    pub fn get_market(
        self: Client,
        symbol: []const u8,
    ) Error!std.json.Parsed(std.json.Value) {
        var buf: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer buf.deinit();
        buf.writer.writeAll("/exchange/market/") catch return error.OutOfMemory;
        encodePath(&buf.writer, symbol) catch return error.OutOfMemory;
        return self.transport.send_json(std.json.Value, .GET, buf.written(), .{});
    }

    /// Typed view of `/exchange/market/{symbol}` — only the trading-critical
    /// fields. Use `get_market` if you need the full payload.
    pub fn get_market_config(
        self: Client,
        symbol: []const u8,
    ) Error!std.json.Parsed(MarketConfig) {
        var buf: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer buf.deinit();
        buf.writer.writeAll("/exchange/market/") catch return error.OutOfMemory;
        encodePath(&buf.writer, symbol) catch return error.OutOfMemory;
        return self.transport.send_json(MarketConfig, .GET, buf.written(), .{});
    }

    pub fn get_market_stats_history(
        self: Client,
        symbol: []const u8,
        params: StatsHistoryParams,
    ) Error!std.json.Parsed(std.json.Value) {
        var buf: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer buf.deinit();
        buf.writer.writeAll("/v1/market/") catch return error.OutOfMemory;
        encodePath(&buf.writer, symbol) catch return error.OutOfMemory;
        buf.writer.writeAll("/stats") catch return error.OutOfMemory;

        var ps_buf: [4]http.Param = undefined;
        var n: usize = 0;
        if (params.resolution) |r| {
            ps_buf[n] = .{ .name = "resolution", .value = .{ .string = r } };
            n += 1;
        }
        if (params.start_time) |t| {
            ps_buf[n] = .{ .name = "startTime", .value = .{ .int = t } };
            n += 1;
        }
        if (params.end_time) |t| {
            ps_buf[n] = .{ .name = "endTime", .value = .{ .int = t } };
            n += 1;
        }
        if (params.limit) |l| {
            ps_buf[n] = .{ .name = "limit", .value = .{ .uint = l } };
            n += 1;
        }

        return self.transport.send_json(
            std.json.Value,
            .GET,
            buf.written(),
            .{ .params = ps_buf[0..n] },
        );
    }

    pub fn get_next_commodity_market_transition(
        self: Client,
    ) Error!std.json.Parsed(std.json.Value) {
        return self.transport.send_json(
            std.json.Value,
            .GET,
            "/v1/market/next-commodity-market-transition",
            .{},
        );
    }
};

fn encodePath(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        const safe = (c >= 'A' and c <= 'Z') or
            (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '-' or c == '_' or c == '.' or c == '~';
        if (safe) try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
    }
}
