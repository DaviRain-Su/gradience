//! Bindings for `/v1/view/orderbook/{symbol}`.

const std = @import("std");
const http = @import("../http.zig");

const Transport = http.Transport;
const Error = http.Error;

/// L2 orderbook view. `bids`/`asks` are `[price, size]` tuples.
pub const OrderbookView = struct {
    slot: f64,
    symbol: []const u8,
    bids: []const [2]f64,
    asks: []const [2]f64,
    mid: ?f64 = null,
    // splines intentionally omitted — variable shape, fetch as Value if needed.
};

pub const QueryParams = struct {
    include_splines: ?bool = null,
    bypass_execution_band: ?bool = null,
};

pub const Client = struct {
    transport: *Transport,

    pub fn get_orderbook(
        self: Client,
        symbol: []const u8,
        params: QueryParams,
    ) Error!std.json.Parsed(OrderbookView) {
        var path: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer path.deinit();
        path.writer.writeAll("/v1/view/orderbook/") catch return error.OutOfMemory;
        encodePath(&path.writer, symbol) catch return error.OutOfMemory;

        var ps_buf: [2]http.Param = undefined;
        var ps_len: usize = 0;
        if (params.include_splines) |b| {
            ps_buf[ps_len] = .{ .name = "includeSplines", .value = .{ .boolean = b } };
            ps_len += 1;
        }
        if (params.bypass_execution_band) |b| {
            ps_buf[ps_len] = .{ .name = "bypassExecutionBand", .value = .{ .boolean = b } };
            ps_len += 1;
        }

        return self.transport.send_json(
            OrderbookView,
            .GET,
            path.written(),
            .{ .params = ps_buf[0..ps_len] },
        );
    }

    /// Raw form when callers want spline data or extra fields not modeled above.
    pub fn get_orderbook_raw(
        self: Client,
        symbol: []const u8,
        params: QueryParams,
    ) Error!std.json.Parsed(std.json.Value) {
        var path: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer path.deinit();
        path.writer.writeAll("/v1/view/orderbook/") catch return error.OutOfMemory;
        encodePath(&path.writer, symbol) catch return error.OutOfMemory;

        var ps_buf: [2]http.Param = undefined;
        var ps_len: usize = 0;
        if (params.include_splines) |b| {
            ps_buf[ps_len] = .{ .name = "includeSplines", .value = .{ .boolean = b } };
            ps_len += 1;
        }
        if (params.bypass_execution_band) |b| {
            ps_buf[ps_len] = .{ .name = "bypassExecutionBand", .value = .{ .boolean = b } };
            ps_len += 1;
        }

        return self.transport.send_json(
            std.json.Value,
            .GET,
            path.written(),
            .{ .params = ps_buf[0..ps_len] },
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

test "OrderbookView parses tuples" {
    const json =
        \\{
        \\  "slot": 12345,
        \\  "symbol": "SOL-PERP",
        \\  "bids": [[150.5, 1.0], [150.4, 2.5]],
        \\  "asks": [[150.6, 0.5]],
        \\  "mid": 150.55
        \\}
    ;
    var parsed = try std.json.parseFromSlice(
        OrderbookView,
        std.testing.allocator,
        json,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("SOL-PERP", parsed.value.symbol);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.bids.len);
    try std.testing.expectEqual(@as(f64, 150.5), parsed.value.bids[0][0]);
    try std.testing.expectEqual(@as(f64, 150.55), parsed.value.mid.?);
}
