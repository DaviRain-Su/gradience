//! Bindings for `/v1/funding/*`, `/v1/users/{pubkey}/funding-hourly`,
//! and `/trader/{authority}/funding-history`.

const std = @import("std");
const http = @import("../http.zig");

const Transport = http.Transport;
const Error = http.Error;

pub const FundingRateHistoryRequest = struct {
    start_time: ?i64 = null,
    end_time: ?i64 = null,
    limit: ?u32 = null,
};

pub const FundingOverviewRequest = struct {
    start_time: ?i64 = null,
    end_time: ?i64 = null,
    per_market_limit: ?u32 = null,
};

pub const FundingHourlyRequest = struct {
    symbol: ?[]const u8 = null,
    limit: ?u32 = null,
    cursor: ?[]const u8 = null,
    trader_pda_index: ?u32 = null,
};

pub const TraderFundingHistoryRequest = struct {
    pda_index: ?u32 = null,
    symbol: ?[]const u8 = null,
    start_time: ?i64 = null,
    end_time: ?i64 = null,
    limit: ?u32 = null,
    cursor: ?[]const u8 = null,
    resolution: ?[]const u8 = null,
};

pub const Client = struct {
    transport: *Transport,

    pub fn get_funding_rate_history(
        self: Client,
        symbol: []const u8,
        request: FundingRateHistoryRequest,
    ) Error!std.json.Parsed(std.json.Value) {
        var path: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer path.deinit();
        path.writer.writeAll("/v1/funding/") catch return error.OutOfMemory;
        encodePath(&path.writer, symbol) catch return error.OutOfMemory;
        path.writer.writeAll("/rates") catch return error.OutOfMemory;

        var ps_buf: [3]http.Param = undefined;
        var n: usize = 0;
        if (request.start_time) |t| {
            ps_buf[n] = .{ .name = "startTime", .value = .{ .int = t } };
            n += 1;
        }
        if (request.end_time) |t| {
            ps_buf[n] = .{ .name = "endTime", .value = .{ .int = t } };
            n += 1;
        }
        if (request.limit) |l| {
            ps_buf[n] = .{ .name = "limit", .value = .{ .uint = l } };
            n += 1;
        }

        return self.transport.send_json(
            std.json.Value,
            .GET,
            path.written(),
            .{ .params = ps_buf[0..n] },
        );
    }

    pub fn get_funding_overview(
        self: Client,
        request: FundingOverviewRequest,
    ) Error!std.json.Parsed(std.json.Value) {
        var ps_buf: [3]http.Param = undefined;
        var n: usize = 0;
        if (request.start_time) |t| {
            ps_buf[n] = .{ .name = "startTime", .value = .{ .int = t } };
            n += 1;
        }
        if (request.end_time) |t| {
            ps_buf[n] = .{ .name = "endTime", .value = .{ .int = t } };
            n += 1;
        }
        if (request.per_market_limit) |l| {
            ps_buf[n] = .{ .name = "perMarketLimit", .value = .{ .uint = l } };
            n += 1;
        }

        return self.transport.send_json(
            std.json.Value,
            .GET,
            "/v1/funding/overview",
            .{ .params = ps_buf[0..n] },
        );
    }

    pub fn get_user_funding_hourly(
        self: Client,
        user_pubkey: []const u8,
        request: FundingHourlyRequest,
    ) Error!std.json.Parsed(std.json.Value) {
        var path: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer path.deinit();
        path.writer.writeAll("/v1/users/") catch return error.OutOfMemory;
        encodePath(&path.writer, user_pubkey) catch return error.OutOfMemory;
        path.writer.writeAll("/funding-hourly") catch return error.OutOfMemory;

        var ps_buf: [4]http.Param = undefined;
        var n: usize = 0;
        if (request.symbol) |s| {
            ps_buf[n] = .{ .name = "symbol", .value = .{ .string = s } };
            n += 1;
        }
        if (request.limit) |l| {
            ps_buf[n] = .{ .name = "limit", .value = .{ .uint = l } };
            n += 1;
        }
        if (request.cursor) |c| {
            ps_buf[n] = .{ .name = "cursor", .value = .{ .string = c } };
            n += 1;
        }
        if (request.trader_pda_index) |idx| {
            ps_buf[n] = .{ .name = "traderPdaIndex", .value = .{ .uint = idx } };
            n += 1;
        }

        return self.transport.send_json(
            std.json.Value,
            .GET,
            path.written(),
            .{ .params = ps_buf[0..n] },
        );
    }

    pub fn get_trader_funding_history(
        self: Client,
        authority: []const u8,
        request: TraderFundingHistoryRequest,
    ) Error!std.json.Parsed(std.json.Value) {
        var path: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer path.deinit();
        path.writer.writeAll("/trader/") catch return error.OutOfMemory;
        encodePath(&path.writer, authority) catch return error.OutOfMemory;
        path.writer.writeAll("/funding-history") catch return error.OutOfMemory;

        var ps_buf: [7]http.Param = undefined;
        var n: usize = 0;
        if (request.pda_index) |idx| {
            ps_buf[n] = .{ .name = "traderPdaIndex", .value = .{ .uint = idx } };
            n += 1;
        }
        if (request.symbol) |s| {
            ps_buf[n] = .{ .name = "symbol", .value = .{ .string = s } };
            n += 1;
        }
        if (request.start_time) |t| {
            ps_buf[n] = .{ .name = "startTime", .value = .{ .int = t } };
            n += 1;
        }
        if (request.end_time) |t| {
            ps_buf[n] = .{ .name = "endTime", .value = .{ .int = t } };
            n += 1;
        }
        if (request.limit) |l| {
            ps_buf[n] = .{ .name = "limit", .value = .{ .uint = l } };
            n += 1;
        }
        if (request.cursor) |c| {
            ps_buf[n] = .{ .name = "cursor", .value = .{ .string = c } };
            n += 1;
        }
        if (request.resolution) |r| {
            ps_buf[n] = .{ .name = "resolution", .value = .{ .string = r } };
            n += 1;
        }

        return self.transport.send_json(
            std.json.Value,
            .GET,
            path.written(),
            .{ .params = ps_buf[0..n] },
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
