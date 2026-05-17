//! Bindings for `/trader/*` and `/v1/trader*` endpoints.

const std = @import("std");
const http = @import("../http.zig");

const Transport = http.Transport;
const Error = http.Error;

pub const HistoricalValuesRequest = struct {
    resolution: []const u8,
    start_time: ?i64 = null,
    end_time: ?i64 = null,
    limit: ?u32 = null,
    include_earliest: ?bool = null,
    include_latest: ?bool = null,
};

pub const TraderMarketPnLQueryParams = struct {
    resolution: []const u8,
    start_time: ?i64 = null,
    end_time: ?i64 = null,
    limit: ?u32 = null,
    symbols: []const []const u8 = &.{},
};

pub const Client = struct {
    transport: *Transport,

    pub fn get_trader(
        self: Client,
        pubkey: []const u8,
    ) Error!std.json.Parsed(std.json.Value) {
        var path: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer path.deinit();
        path.writer.writeAll("/v1/view/trader/") catch return error.OutOfMemory;
        path.writer.writeAll(pubkey) catch return error.OutOfMemory;
        return self.transport.send_json(std.json.Value, .GET, path.written(), .{});
    }

    pub fn get_trader_state(
        self: Client,
        authority: []const u8,
        pda_index: ?u32,
    ) Error!std.json.Parsed(std.json.Value) {
        var path: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer path.deinit();
        path.writer.writeAll("/trader/") catch return error.OutOfMemory;
        encodePath(&path.writer, authority) catch return error.OutOfMemory;
        path.writer.writeAll("/state") catch return error.OutOfMemory;

        var ps_buf: [1]http.Param = undefined;
        var n: usize = 0;
        if (pda_index) |idx| {
            ps_buf[n] = .{ .name = "pdaIndex", .value = .{ .uint = idx } };
            n += 1;
        }

        return self.transport.send_json(
            std.json.Value,
            .GET,
            path.written(),
            .{ .params = ps_buf[0..n] },
        );
    }

    /// `/v1/trader/state/{authority}` — preferred "snapshot" form.
    pub fn get_trader_state_snapshot(
        self: Client,
        authority: []const u8,
        trader_pda_index: ?u32,
    ) Error!std.json.Parsed(std.json.Value) {
        var path: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer path.deinit();
        path.writer.writeAll("/v1/trader/state/") catch return error.OutOfMemory;
        encodePath(&path.writer, authority) catch return error.OutOfMemory;

        var ps_buf: [1]http.Param = undefined;
        var n: usize = 0;
        if (trader_pda_index) |idx| {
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

    pub fn get_trader_pnl(
        self: Client,
        authority: []const u8,
        request: HistoricalValuesRequest,
    ) Error!std.json.Parsed(std.json.Value) {
        var path: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer path.deinit();
        path.writer.writeAll("/trader/") catch return error.OutOfMemory;
        encodePath(&path.writer, authority) catch return error.OutOfMemory;
        path.writer.writeAll("/pnl") catch return error.OutOfMemory;

        var ps_buf: [6]http.Param = undefined;
        const n = buildHistoricalParams(&ps_buf, request);
        return self.transport.send_json(
            std.json.Value,
            .GET,
            path.written(),
            .{ .params = ps_buf[0..n] },
        );
    }

    pub fn get_trader_portfolio_values(
        self: Client,
        pubkey: []const u8,
        request: HistoricalValuesRequest,
    ) Error!std.json.Parsed(std.json.Value) {
        var path: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer path.deinit();
        path.writer.writeAll("/v1/traders/") catch return error.OutOfMemory;
        encodePath(&path.writer, pubkey) catch return error.OutOfMemory;
        path.writer.writeAll("/portfolio-values") catch return error.OutOfMemory;

        var ps_buf: [6]http.Param = undefined;
        const n = buildHistoricalParams(&ps_buf, request);
        return self.transport.send_json(
            std.json.Value,
            .GET,
            path.written(),
            .{ .params = ps_buf[0..n] },
        );
    }

    pub fn get_trader_capabilities(self: Client) Error!std.json.Parsed(std.json.Value) {
        return self.transport.send_json(
            std.json.Value,
            .GET,
            "/v1/view/trader-capabilities",
            .{},
        );
    }

    pub fn get_trader_market_pnl(
        self: Client,
        pubkey: []const u8,
        request: TraderMarketPnLQueryParams,
    ) Error!std.json.Parsed(std.json.Value) {
        var path: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer path.deinit();
        path.writer.writeAll("/v1/traders/") catch return error.OutOfMemory;
        encodePath(&path.writer, pubkey) catch return error.OutOfMemory;
        path.writer.writeAll("/pnl/markets") catch return error.OutOfMemory;

        var ps_buf: [5]http.Param = undefined;
        var n: usize = 0;
        ps_buf[n] = .{ .name = "resolution", .value = .{ .string = request.resolution } };
        n += 1;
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
        if (request.symbols.len > 0) {
            ps_buf[n] = .{ .name = "symbols", .value = .{ .string_list = request.symbols } };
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

fn buildHistoricalParams(
    buf: *[6]http.Param,
    request: HistoricalValuesRequest,
) usize {
    var n: usize = 0;
    buf[n] = .{ .name = "resolution", .value = .{ .string = request.resolution } };
    n += 1;
    if (request.start_time) |t| {
        buf[n] = .{ .name = "startTime", .value = .{ .int = t } };
        n += 1;
    }
    if (request.end_time) |t| {
        buf[n] = .{ .name = "endTime", .value = .{ .int = t } };
        n += 1;
    }
    if (request.limit) |l| {
        buf[n] = .{ .name = "limit", .value = .{ .uint = l } };
        n += 1;
    }
    if (request.include_earliest) |b| {
        buf[n] = .{ .name = "includeEarliest", .value = .{ .boolean = b } };
        n += 1;
    }
    if (request.include_latest) |b| {
        buf[n] = .{ .name = "includeLatest", .value = .{ .boolean = b } };
        n += 1;
    }
    return n;
}

fn encodePath(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        const safe = (c >= 'A' and c <= 'Z') or
            (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '-' or c == '_' or c == '.' or c == '~';
        if (safe) try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
    }
}
