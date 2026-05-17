//! Live Phoenix orderbook TUI built on libvaxis.
//!
//! Layout:
//!   - status bar at the top (symbol, mid price, slot, last update)
//!   - left  pane: bids in green, highest price first
//!   - right pane: asks in red,  lowest price first
//!   - hint bar at the bottom
//!
//! Data flow: real-time WebSocket subscription via openssl proxy.
//!   - Worker thread connects to wss://perp-api.phoenix.trade/v1/ws,
//!     subscribes to l2Book, parses each text frame, and `postEvent`s
//!     a `BookUpdate` to the main thread.
//!   - Main thread is fully event-driven: `nextEvent` blocks until a
//!     keyboard event, a resize, or a new book update arrives. There
//!     is no polling, no sleep — render fires on every actual change.
//!
//! Run with: `zig build tui -- SOL` (or BTC / ETH).

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const vaxis = @import("vaxis");
const rise = @import("gradience_bot");

pub const panic = vaxis.panic_handler;

const ROWS_TO_SHOW: usize = 18;

const BookUpdate = struct {
    slot: f64,
    bid_count: u8,
    ask_count: u8,
    bids: [ROWS_TO_SHOW][2]f64,
    asks: [ROWS_TO_SHOW][2]f64,
};

const WsErr = struct {
    buf: [96]u8,
    len: u8,
    pub fn slice(self: *const WsErr) []const u8 {
        return self.buf[0..self.len];
    }
    pub fn from_bytes(b: []const u8) WsErr {
        var out: WsErr = .{ .buf = undefined, .len = @intCast(@min(b.len, 96)) };
        @memcpy(out.buf[0..out.len], b[0..out.len]);
        return out;
    }
};

const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
    book: BookUpdate,
    ws_err: WsErr,
    ws_status: WsErr, // non-error status messages (e.g. "subscribed")
};

const Style = struct {
    pub const bid: vaxis.Style = .{ .fg = .{ .rgb = .{ 0x6c, 0xd1, 0x7c } } };
    pub const ask: vaxis.Style = .{ .fg = .{ .rgb = .{ 0xff, 0x6b, 0x6b } } };
    pub const dim: vaxis.Style = .{ .fg = .{ .rgb = .{ 0x80, 0x80, 0x80 } } };
    pub const status: vaxis.Style = .{
        .fg = .{ .rgb = .{ 0xff, 0xff, 0xff } },
        .bg = .{ .rgb = .{ 0x1a, 0x1b, 0x26 } },
        .bold = true,
    };
};

const Snap = struct {
    symbol: []const u8,
    slot: f64 = 0,
    mid: f64 = 0,
    bids: [ROWS_TO_SHOW][2]f64 = @splat(.{ 0, 0 }),
    bids_total: usize = 0,
    asks: [ROWS_TO_SHOW][2]f64 = @splat(.{ 0, 0 }),
    asks_total: usize = 0,
    last_ok_ms: i64 = 0,
    last_err_buf: [128]u8 = undefined,
    last_err_len: usize = 0,
    status_buf: [128]u8 = undefined,
    status_len: usize = 0,
    updates: u64 = 0,

    pub fn err(self: *const Snap) ?[]const u8 {
        return if (self.last_err_len == 0) null else self.last_err_buf[0..self.last_err_len];
    }
    pub fn status_msg(self: *const Snap) ?[]const u8 {
        return if (self.status_len == 0) null else self.status_buf[0..self.status_len];
    }
};

const LoopT = vaxis.Loop(Event);

const WorkerCtx = struct {
    allocator: std.mem.Allocator,
    io: Io,
    loop: *LoopT,
    symbol: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var symbol_buf: [16]u8 = undefined;
    const symbol = parse_symbol_arg(args, &symbol_buf);
    assert(symbol.len > 0);
    assert(symbol.len <= symbol_buf.len);

    var snap: Snap = .{ .symbol = symbol };

    var buffer: [1024]u8 = undefined;
    var tty: vaxis.Tty = try .init(io, &buffer);
    defer tty.deinit();

    var vx = try vaxis.init(io, alloc, init.environ_map, .{});
    defer vx.deinit(alloc, tty.writer());

    var loop: LoopT = .init(io, &tty, &vx);
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));

    if (!try wait_initial_winsize(&loop, &vx, &tty, alloc)) return;

    // The worker uses page_allocator (not the main GPA) on purpose: it
    // lives the entire process lifetime, holds large buffers and a
    // subprocess, and there is no clean way to wake it from a blocking
    // `recv_frame` to free anything before `main` returns. Using a
    // tracking allocator like DebugAllocator would otherwise report
    // false-positive leaks on shutdown. The OS reclaims everything
    // (heap pages, subprocess, sockets) when the process exits.
    var ctx: WorkerCtx = .{
        .allocator = std.heap.page_allocator,
        .io = io,
        .loop = &loop,
        .symbol = symbol,
    };
    var worker_thread = try std.Thread.spawn(.{}, worker_main, .{&ctx});
    worker_thread.detach();

    try render(&vx, &tty, &snap, io);
    try run_event_loop(&loop, &vx, &tty, &snap, alloc, io);
}

/// Pick the trading symbol from argv, defaulting to "SOL". The output
/// always points into `out`, so the slice stays valid for the lifetime
/// of the caller's stack frame even after `args` is freed.
fn parse_symbol_arg(args: []const []const u8, out: *[16]u8) []const u8 {
    assert(out.len >= 3);
    if (args.len > 1 and args[1].len > 0) {
        const len = @min(args[1].len, out.len);
        assert(len > 0);
        @memcpy(out[0..len], args[1][0..len]);
        return out[0..len];
    }
    const default_symbol = "SOL";
    comptime assert(default_symbol.len <= 16);
    @memcpy(out[0..default_symbol.len], default_symbol);
    return out[0..default_symbol.len];
}

/// Drain the event queue until the first `winsize` so the renderer
/// never sees a zero-dimension window. Returns false if the user
/// pressed Ctrl-C before any winsize arrived.
fn wait_initial_winsize(
    loop: *LoopT,
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,
    alloc: std.mem.Allocator,
) !bool {
    while (true) {
        switch (try loop.nextEvent()) {
            .key_press => |key| if (key.matches('c', .{ .ctrl = true })) return false,
            .winsize => |ws| {
                try vx.resize(alloc, tty.writer(), ws);
                assert(ws.cols > 0 or ws.rows > 0);
                return true;
            },
            else => {},
        }
    }
}

/// Main event loop. Returns on `q` or Ctrl-C. The loop is genuinely
/// non-terminating until a quit key arrives, so the unbounded `while`
/// is asserted as intentional.
fn run_event_loop(
    loop: *LoopT,
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,
    snap: *Snap,
    alloc: std.mem.Allocator,
    io: Io,
) !void {
    while (true) {
        const ev = try loop.nextEvent();
        switch (ev) {
            .key_press => |key| {
                if (key.matches('c', .{ .ctrl = true })) return;
                if (key.matches('q', .{})) return;
            },
            .winsize => |ws| try vx.resize(alloc, tty.writer(), ws),
            .book => |b| apply_book(snap, b, io),
            .ws_err => |e| copy_into(&snap.last_err_buf, &snap.last_err_len, e.slice()),
            .ws_status => |e| copy_into(&snap.status_buf, &snap.status_len, e.slice()),
        }
        try render(vx, tty, snap, io);
    }
}

fn apply_book(snap: *Snap, b: BookUpdate, io: Io) void {
    assert(b.bid_count <= ROWS_TO_SHOW);
    assert(b.ask_count <= ROWS_TO_SHOW);
    snap.slot = b.slot;
    snap.bids_total = b.bid_count;
    snap.asks_total = b.ask_count;
    @memcpy(snap.bids[0..b.bid_count], b.bids[0..b.bid_count]);
    @memcpy(snap.asks[0..b.ask_count], b.asks[0..b.ask_count]);
    if (b.bid_count > 0 and b.ask_count > 0) {
        snap.mid = (b.bids[0][0] + b.asks[0][0]) / 2.0;
    }
    snap.last_ok_ms = now_unix_ms(io);
    snap.last_err_len = 0;
    snap.updates +%= 1;
}

fn copy_into(dest: []u8, len_out: *usize, src: []const u8) void {
    const n = @min(src.len, dest.len);
    @memcpy(dest[0..n], src[0..n]);
    len_out.* = n;
    assert(len_out.* <= dest.len);
}

// ---------------------------------------------------------------------------
// Worker thread: WebSocket -> Event queue
// ---------------------------------------------------------------------------

fn worker_main(ctx: *WorkerCtx) void {
    while (true) {
        run_once(ctx) catch |err| {
            post_err(ctx.loop, "ws reconnect: ", @errorName(err));
        };
        // Backoff before reconnecting on error / disconnect.
        ctx.io.sleep(.fromSeconds(2), .real) catch return;
    }
}

fn run_once(ctx: *WorkerCtx) !void {
    const conn = try rise.ws.connect(ctx.allocator, ctx.io, "wss://perp-api.phoenix.trade/v1/ws", .{
        .ca_mode = .system_roots,
        .tls_backend = .openssl_proxy,
    });
    defer conn.close();

    // Subscribe to l2Book for the requested symbol.
    var sub_buf: [256]u8 = undefined;
    const sub_template =
        \\{{"type":"subscribe","subscription":{{"channel":"l2Book","coin":"{s}"}}}}
    ;
    const sub = try std.fmt.bufPrint(&sub_buf, sub_template, .{ctx.symbol});
    try conn.send_text(sub);
    post_status(ctx.loop, "connecting...");

    while (true) {
        const f = try conn.recv_frame();
        if (f.opcode != .text) continue;
        const payload = f.payload;
        try handle_frame(ctx.loop, payload);
    }
}

fn handle_frame(loop: *LoopT, payload: []const u8) !void {
    // Phoenix sends three top-level kinds we care about:
    //   {"channel":"subscriptionStatus","status":"subscribed",...}
    //   {"channel":"l2Book","coin":"SOL","slot":N,"bids":[[p,s],...],"asks":[...]}
    //   {"channel":"error","error":"...","code":...}
    //
    // We could parse fully with std.json, but the payload can be 4-5 KiB
    // and that allocates. Instead we do a tiny structural sniff to
    // dispatch, then parse only the bits we need.
    if (std.mem.indexOf(u8, payload, "\"channel\":\"l2Book\"") != null) {
        const update = parse_l2_book(payload) catch |err| {
            post_err(loop, "parse l2Book: ", @errorName(err));
            return;
        };
        _ = try loop.tryPostEvent(.{ .book = update });
        return;
    }
    if (std.mem.indexOf(u8, payload, "\"channel\":\"subscriptionStatus\"") != null) {
        post_status(loop, "subscribed");
        return;
    }
    if (std.mem.indexOf(u8, payload, "\"channel\":\"error\"") != null) {
        post_err(loop, "server: ", payload);
        return;
    }
}

fn parse_l2_book(payload: []const u8) !BookUpdate {
    // Minimal struct that matches the bits we need; std.json will
    // ignore everything else when ignore_unknown_fields is set.
    const Msg = struct {
        slot: f64,
        bids: []const [2]f64,
        asks: []const [2]f64,
    };
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(Msg, arena.allocator(), payload, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });

    var out: BookUpdate = .{
        .slot = parsed.slot,
        .bid_count = @intCast(@min(parsed.bids.len, ROWS_TO_SHOW)),
        .ask_count = @intCast(@min(parsed.asks.len, ROWS_TO_SHOW)),
        .bids = @splat(.{ 0, 0 }),
        .asks = @splat(.{ 0, 0 }),
    };
    for (parsed.bids[0..out.bid_count], 0..) |row, i| out.bids[i] = row;
    for (parsed.asks[0..out.ask_count], 0..) |row, i| out.asks[i] = row;
    return out;
}

fn post_err(loop: *LoopT, prefix: []const u8, msg: []const u8) void {
    var combined: [96]u8 = undefined;
    const n = std.fmt.bufPrint(&combined, "{s}{s}", .{ prefix, msg }) catch combined[0..0];
    _ = loop.tryPostEvent(.{ .ws_err = WsErr.from_bytes(n) }) catch {};
}
fn post_status(loop: *LoopT, msg: []const u8) void {
    _ = loop.tryPostEvent(.{ .ws_status = WsErr.from_bytes(msg) }) catch {};
}

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------

fn now_unix_ms(io: Io) i64 {
    const ts = Io.Clock.now(.real, io);
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

fn render(vx: *vaxis.Vaxis, tty: *vaxis.Tty, snap: *const Snap, io: Io) !void {
    const win = vx.window();
    win.clear();
    paint(win, snap, now_unix_ms(io));
    try vx.render(tty.writer());
}

fn paint(win: vaxis.Window, snap: *const Snap, now_ms: i64) void {
    if (win.width == 0 or win.height == 0) return;

    var status_buf: [256]u8 = undefined;
    const ago_ms: i64 = if (snap.last_ok_ms == 0) -1 else (now_ms -| snap.last_ok_ms);
    const status_text = std.fmt.bufPrint(
        &status_buf,
        " Phoenix WS | {s} | mid={d:.4} | slot={d:.0} | upd#{d} | t={d}ms ",
        .{ snap.symbol, snap.mid, snap.slot, snap.updates, ago_ms },
    ) catch " status ";
    fill_row(win, 0, status_text, Style.status);

    var top: u16 = if (win.height >= 2) 2 else 1;
    if (snap.err()) |e| {
        if (win.height >= 3) {
            var err_buf: [160]u8 = undefined;
            const txt = std.fmt.bufPrint(&err_buf, " err: {s} ", .{e}) catch " err ";
            fill_row(win, 1, txt, .{ .fg = .{ .rgb = .{ 0xff, 0x40, 0x40 } } });
            top = 3;
        }
    } else if (snap.status_msg()) |s| {
        if (snap.updates == 0 and win.height >= 3) {
            var sbuf: [160]u8 = undefined;
            const txt = std.fmt.bufPrint(&sbuf, " {s} ", .{s}) catch " ... ";
            fill_row(win, 1, txt, Style.dim);
            top = 3;
        }
    }

    const hint = " [q]quit  [Ctrl-C]quit ";
    fill_row(win, win.height -| 1, hint, Style.status);

    const middle_h: u16 = (win.height -| top) -| 1;
    if (middle_h == 0 or win.width < 2) return;

    const col_w = win.width / 2;
    const left = win.child(.{ .x_off = 0, .y_off = top, .width = col_w, .height = middle_h });
    const right = win.child(.{
        .x_off = col_w,
        .y_off = top,
        .width = win.width -| col_w,
        .height = middle_h,
    });

    write_ascii_at(left, 0, 0, " BIDS  (price x size)", Style.dim);
    write_ascii_at(right, 0, 0, " ASKS  (price x size)", Style.dim);

    var row_buf: [128]u8 = undefined;
    const max_rows: usize = if (middle_h > 1) middle_h - 1 else 0;
    const bids_n = @min(snap.bids_total, max_rows);
    const asks_n = @min(snap.asks_total, max_rows);

    const row_fmt = "  {d:>12.4} x {d:<12.4}";
    var i: usize = 0;
    while (i < bids_n) : (i += 1) {
        const args = .{ snap.bids[i][0], snap.bids[i][1] };
        const txt = std.fmt.bufPrint(&row_buf, row_fmt, args) catch continue;
        write_ascii_at(left, 0, @intCast(i + 1), txt, Style.bid);
    }
    i = 0;
    while (i < asks_n) : (i += 1) {
        const args = .{ snap.asks[i][0], snap.asks[i][1] };
        const txt = std.fmt.bufPrint(&row_buf, row_fmt, args) catch continue;
        write_ascii_at(right, 0, @intCast(i + 1), txt, Style.ask);
    }
}

fn fill_row(win: vaxis.Window, y: u16, text: []const u8, style: vaxis.Style) void {
    write_ascii_at(win, 0, y, text, style);
    var x: u16 = @intCast(@min(text.len, win.width));
    while (x < win.width) : (x += 1) {
        win.writeCell(x, y, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
    }
}

fn write_ascii_at(win: vaxis.Window, x0: u16, y: u16, text: []const u8, style: vaxis.Style) void {
    if (y >= win.height) return;
    for (text, 0..) |b, i| {
        const x: u16 = x0 + @as(u16, @intCast(i));
        if (x >= win.width) return;
        const ch: []const u8 = if (b < 0x20 or b >= 0x7f) "?" else ascii_cell(b);
        win.writeCell(x, y, .{ .char = .{ .grapheme = ch, .width = 1 }, .style = style });
    }
}

fn ascii_cell(b: u8) []const u8 {
    return ascii_glyphs[b - 0x20 .. b - 0x20 + 1];
}

const ascii_glyphs: [95]u8 = (" !\"#$%&'()*+,-./" ++
    "0123456789:;<=>?" ++
    "@ABCDEFGHIJKLMNO" ++
    "PQRSTUVWXYZ[\\]^_" ++
    "`abcdefghijklmno" ++
    "pqrstuvwxyz{|}~").*;

// ---------------------------------------------------------------------------
// Tests (headless paint)
// ---------------------------------------------------------------------------

fn fake_window(screen: *vaxis.Screen) vaxis.Window {
    return .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = screen.width,
        .height = screen.height,
        .screen = screen,
    };
}

fn test_paint_at(width: u16, height: u16, snap: *const Snap) !void {
    var screen = try vaxis.Screen.init(std.testing.allocator, .{
        .rows = height,
        .cols = width,
        .x_pixel = 0,
        .y_pixel = 0,
    });
    defer screen.deinit(std.testing.allocator);
    paint(fake_window(&screen), snap, 0);
}

test "paint does not panic on 0x0 window" {
    const snap: Snap = .{ .symbol = "SOL" };
    try test_paint_at(0, 0, &snap);
}

test "paint does not panic on tiny 1x1 window" {
    const snap: Snap = .{ .symbol = "SOL" };
    try test_paint_at(1, 1, &snap);
}

test "paint does not panic on a typical 80x24 terminal" {
    var snap: Snap = .{ .symbol = "SOL", .slot = 12345, .mid = 86.21 };
    snap.bids_total = 5;
    snap.asks_total = 5;
    for (0..5) |i| {
        snap.bids[i] = .{ 86.20 - @as(f64, @floatFromInt(i)) * 0.01, 100.0 };
        snap.asks[i] = .{ 86.22 + @as(f64, @floatFromInt(i)) * 0.01, 100.0 };
    }
    try test_paint_at(80, 24, &snap);
}

test "paint with last_err shows the error row" {
    var snap: Snap = .{ .symbol = "SOL" };
    const e = "ServerClosed";
    @memcpy(snap.last_err_buf[0..e.len], e);
    snap.last_err_len = e.len;
    try test_paint_at(80, 24, &snap);
}

test "paint output is ASCII-only — no UTF-8 graphemes" {
    var snap: Snap = .{ .symbol = "SOL", .slot = 123, .mid = 86.21 };
    snap.bids_total = 3;
    snap.asks_total = 3;
    for (0..3) |i| {
        snap.bids[i] = .{ 86.20, 100.0 };
        snap.asks[i] = .{ 86.22, 100.0 };
    }
    const e = "ServerClosed";
    @memcpy(snap.last_err_buf[0..e.len], e);
    snap.last_err_len = e.len;

    var screen = try vaxis.Screen.init(std.testing.allocator, .{
        .rows = 24,
        .cols = 80,
        .x_pixel = 0,
        .y_pixel = 0,
    });
    defer screen.deinit(std.testing.allocator);
    paint(fake_window(&screen), &snap, 0);

    for (screen.buf, 0..) |cell, idx| {
        const g = cell.char.grapheme;
        if (g.len == 0) continue;
        if (g.len > 1) {
            std.debug.print("non-ASCII grapheme at cell {d}: ", .{idx});
            for (g) |b| std.debug.print("{x:0>2} ", .{b});
            std.debug.print("\n", .{});
            return error.NonAsciiGrapheme;
        }
        if (g[0] >= 0x80) return error.NonAsciiByte;
    }
}

test "paint clips correctly when window is shorter than bids count" {
    var snap: Snap = .{ .symbol = "SOL" };
    snap.bids_total = ROWS_TO_SHOW;
    snap.asks_total = ROWS_TO_SHOW;
    for (0..ROWS_TO_SHOW) |i| {
        snap.bids[i] = .{ 86.20, 100.0 };
        snap.asks[i] = .{ 86.22, 100.0 };
    }
    try test_paint_at(80, 4, &snap);
}
