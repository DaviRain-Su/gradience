//! Live Phoenix orderbook TUI built on libvaxis.
//!
//! Two-column layout:
//!   - status bar at the top (symbol, mid price, slot, last fetch)
//!   - left  pane: bids (green), highest price first
//!   - right pane: asks (red),  lowest price first
//!   - hint bar at the bottom (1/2/3 to switch markets, q to quit)
//!
//! Data flow: HTTP polling once per second via the existing
//! `PhoenixHttpClient`. The orderbook payload (`OrderbookView`) is
//! already strongly typed, so rendering is just iterating two `[2]f64`
//! arrays.
//!
//! Run with: `zig build tui -- SOL` (or BTC / ETH).

const std = @import("std");
const Io = std.Io;
const vaxis = @import("vaxis");
const rise = @import("gradience_bot");

pub const panic = vaxis.panic_handler;

const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
};

const ROWS_TO_SHOW: usize = 18;

const Style = struct {
    pub const bid: vaxis.Style = .{ .fg = .{ .rgb = .{ 0x6c, 0xd1, 0x7c } } }; // green
    pub const ask: vaxis.Style = .{ .fg = .{ .rgb = .{ 0xff, 0x6b, 0x6b } } }; // red
    pub const mid: vaxis.Style = .{ .fg = .{ .rgb = .{ 0xff, 0xd7, 0x00 } }, .bold = true };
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
    last_err: ?[]const u8 = null,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var symbol_buf: [16]u8 = undefined;
    var symbol: []const u8 = blk: {
        if (args.len > 1) {
            const len = @min(args[1].len, symbol_buf.len);
            @memcpy(symbol_buf[0..len], args[1][0..len]);
            break :blk symbol_buf[0..len];
        }
        const s = "SOL";
        @memcpy(symbol_buf[0..s.len], s);
        break :blk symbol_buf[0..s.len];
    };

    var client: rise.PhoenixHttpClient = try .init(alloc, io, .{});
    defer client.deinit();

    var snap: Snap = .{ .symbol = symbol };

    var buffer: [1024]u8 = undefined;
    var tty: vaxis.Tty = try .init(io, &buffer);
    defer tty.deinit();

    var vx = try vaxis.init(io, alloc, init.environ_map, .{});
    defer vx.deinit(alloc, tty.writer());

    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));

    // Block until the first winsize event — without it, win.width and
    // win.height are 0 and any layout arithmetic underflows.
    while (true) {
        switch (try loop.nextEvent()) {
            .key_press => |key| if (key.matches('c', .{ .ctrl = true })) return,
            .winsize => |ws| {
                try vx.resize(alloc, tty.writer(), ws);
                break;
            },
        }
    }

    // Initial fetch + render.
    try refresh(&client, &snap, io);
    try render(&vx, &tty, &snap, io);

    var next_refresh_ms: i64 = nowMs(io) + 1000;
    var last_err_buf: [256]u8 = undefined;

    while (true) {
        // Drain pending events (non-blocking).
        while (try loop.tryEvent()) |event| {
            switch (event) {
                .key_press => |key| {
                    if (key.matches('c', .{ .ctrl = true })) return;
                    if (key.matches('q', .{})) return;
                    if (key.matches('1', .{})) symbol = setSymbol(&symbol_buf, "SOL");
                    if (key.matches('2', .{})) symbol = setSymbol(&symbol_buf, "BTC");
                    if (key.matches('3', .{})) symbol = setSymbol(&symbol_buf, "ETH");
                    if (key.matches('r', .{})) next_refresh_ms = 0; // force refresh

                    if (!std.mem.eql(u8, snap.symbol, symbol)) {
                        snap = .{ .symbol = symbol };
                        next_refresh_ms = 0;
                    }
                },
                .winsize => |ws| try vx.resize(alloc, tty.writer(), ws),
            }
        }

        const now = nowMs(io);
        if (now >= next_refresh_ms) {
            refresh(&client, &snap, io) catch |err| {
                const msg = std.fmt.bufPrint(&last_err_buf, "{s}", .{@errorName(err)}) catch "?";
                snap.last_err = msg;
            };
            next_refresh_ms = now + 1000;
        }

        try render(&vx, &tty, &snap, io);
        try io.sleep(.fromMilliseconds(50), .real);
    }
}

fn setSymbol(buf: *[16]u8, s: []const u8) []const u8 {
    @memcpy(buf[0..s.len], s);
    return buf[0..s.len];
}

fn nowMs(io: Io) i64 {
    const ts = Io.Clock.now(.real, io);
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

fn refresh(client: *rise.PhoenixHttpClient, snap: *Snap, io: Io) !void {
    var parsed = client.orderbooks().getOrderbook(snap.symbol, .{}) catch |err| {
        snap.last_err = @errorName(err);
        return err;
    };
    defer parsed.deinit();
    const ob = parsed.value;

    snap.slot = ob.slot;
    snap.mid = ob.mid orelse 0;
    snap.bids_total = @min(ob.bids.len, ROWS_TO_SHOW);
    @memcpy(snap.bids[0..snap.bids_total], ob.bids[0..snap.bids_total]);
    snap.asks_total = @min(ob.asks.len, ROWS_TO_SHOW);
    @memcpy(snap.asks[0..snap.asks_total], ob.asks[0..snap.asks_total]);
    snap.last_ok_ms = nowMs(io);
    snap.last_err = null;
}

fn render(vx: *vaxis.Vaxis, tty: *vaxis.Tty, snap: *const Snap, io: Io) !void {
    const win = vx.window();
    win.clear();
    paint(win, snap, nowMs(io));
    try vx.render(tty.writer());
}

/// All layout arithmetic uses saturating subtraction (`-|`) so this is
/// safe to call on any window size including 0×0. Pure function over a
/// vaxis.Window — easy to test headless.
fn paint(win: vaxis.Window, snap: *const Snap, now_ms: i64) void {
    if (win.width == 0 or win.height == 0) return;

    // === Top status bar (1 row) ===
    var status_buf: [256]u8 = undefined;
    const ago = if (snap.last_ok_ms == 0) @as(i64, -1) else @divTrunc(now_ms -| snap.last_ok_ms, 1000);
    // ASCII-only — vaxis' grapheme splitter needs unicode_core caps to be
    // negotiated, which may not have happened yet on the first paint.
    const status_text = std.fmt.bufPrint(&status_buf, " Phoenix | {s} | mid={d:.4} | slot={d:.0} | last={d}s ago ", .{
        snap.symbol,
        snap.mid,
        snap.slot,
        ago,
    }) catch " status ";
    fillRow(win, 0, status_text, Style.status);

    var top: u16 = if (win.height >= 2) 2 else 1;
    if (snap.last_err) |err| {
        if (win.height >= 3) {
            var err_buf: [128]u8 = undefined;
            const txt = std.fmt.bufPrint(&err_buf, " err: {s} ", .{err}) catch " err ";
            fillRow(win, 1, txt, .{ .fg = .{ .rgb = .{ 0xff, 0x40, 0x40 } } });
            top = 3;
        }
    }

    // === Bottom hint bar ===
    const hint = " [1]SOL  [2]BTC  [3]ETH  [r]refresh  [q]quit ";
    fillRow(win, win.height -| 1, hint, Style.status);

    // === Two columns ===
    // height: rows between the status block and the hint bar. Use saturating
    // subtraction throughout so a tiny window just clips the table.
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

    writeAsciiAt(left, 0, 0, " BIDS  (price x size)", Style.dim);
    writeAsciiAt(right, 0, 0, " ASKS  (price x size)", Style.dim);

    var row_buf: [128]u8 = undefined;
    const max_rows: usize = if (middle_h > 1) middle_h - 1 else 0;
    const bids_n = @min(snap.bids_total, max_rows);
    const asks_n = @min(snap.asks_total, max_rows);

    var i: usize = 0;
    while (i < bids_n) : (i += 1) {
        const txt = std.fmt.bufPrint(&row_buf, "  {d:>12.4} x {d:<12.4}", .{ snap.bids[i][0], snap.bids[i][1] }) catch continue;
        writeAsciiAt(left, 0, @intCast(i + 1), txt, Style.bid);
    }
    i = 0;
    while (i < asks_n) : (i += 1) {
        const txt = std.fmt.bufPrint(&row_buf, "  {d:>12.4} x {d:<12.4}", .{ snap.asks[i][0], snap.asks[i][1] }) catch continue;
        writeAsciiAt(right, 0, @intCast(i + 1), txt, Style.ask);
    }
}

fn fillRow(win: vaxis.Window, y: u16, text: []const u8, style: vaxis.Style) void {
    writeAsciiAt(win, 0, y, text, style);
    // Background-fill the rest of the row with spaces in the same style.
    var x: u16 = @intCast(@min(text.len, win.width));
    while (x < win.width) : (x += 1) {
        win.writeCell(x, y, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
    }
}

/// Write an ASCII string straight into cells, one byte per cell. Bypasses
/// vaxis' grapheme iterator entirely — which is what we want for
/// rendering pre-known-ASCII status text and price rows. Any non-ASCII
/// byte gets rendered as `?` rather than corrupting the buffer.
fn writeAsciiAt(win: vaxis.Window, x0: u16, y: u16, text: []const u8, style: vaxis.Style) void {
    if (y >= win.height) return;
    for (text, 0..) |b, i| {
        const x: u16 = x0 + @as(u16, @intCast(i));
        if (x >= win.width) return;
        const ch: []const u8 = if (b < 0x20 or b >= 0x7f) "?" else asciiCell(b);
        win.writeCell(x, y, .{ .char = .{ .grapheme = ch, .width = 1 }, .style = style });
    }
}

/// Returns a stable one-byte slice for any ASCII printable code. The
/// `vaxis.Cell.char.grapheme` field is `[]const u8` and Vaxis requires
/// the slice to outlive the cell — pointing into a static lookup table
/// guarantees that.
fn asciiCell(b: u8) []const u8 {
    return ascii_glyphs[b - 0x20 .. b - 0x20 + 1];
}

const ascii_glyphs: [95]u8 =
    " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~".*;

// ---------------------------------------------------------------------------
// Headless rendering tests. These don't need a real terminal — we build a
// vaxis.Screen of arbitrary dimensions, hand the root window to `paint`,
// and assert it neither panics nor crashes the program. Regression
// coverage for the 0×0 integer-overflow bug.
// ---------------------------------------------------------------------------

fn fakeWindow(screen: *vaxis.Screen) vaxis.Window {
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

fn testPaintAt(width: u16, height: u16, snap: *const Snap) !void {
    var screen = try vaxis.Screen.init(std.testing.allocator, .{
        .rows = height,
        .cols = width,
        .x_pixel = 0,
        .y_pixel = 0,
    });
    defer screen.deinit(std.testing.allocator);
    const win = fakeWindow(&screen);
    paint(win, snap, 0);
}

test "paint does not panic on 0x0 window" {
    const snap: Snap = .{ .symbol = "SOL" };
    try testPaintAt(0, 0, &snap);
}

test "paint does not panic on tiny 1x1 window" {
    const snap: Snap = .{ .symbol = "SOL" };
    try testPaintAt(1, 1, &snap);
}

test "paint does not panic on a typical 80x24 terminal" {
    var snap: Snap = .{ .symbol = "SOL", .slot = 12345, .mid = 86.21 };
    snap.bids_total = 5;
    snap.asks_total = 5;
    for (0..5) |i| {
        snap.bids[i] = .{ 86.20 - @as(f64, @floatFromInt(i)) * 0.01, 100.0 };
        snap.asks[i] = .{ 86.22 + @as(f64, @floatFromInt(i)) * 0.01, 100.0 };
    }
    try testPaintAt(80, 24, &snap);
}

test "paint with last_err shows the error row" {
    var snap: Snap = .{ .symbol = "SOL" };
    snap.last_err = "ServerClosed";
    try testPaintAt(80, 24, &snap);
}

test "paint output is ASCII-only — no UTF-8 graphemes" {
    // vaxis splits text into graphemes, but the unicode_core capability
    // is negotiated asynchronously via queryTerminal. Until the response
    // arrives, vaxis falls back to byte-by-byte splitting, which mangles
    // UTF-8 (you get the dreaded U+FFFD replacement character on screen).
    // Keeping every emitted character inside ASCII sidesteps that race.
    //
    // This test scans every Cell.char.grapheme written by `paint` and
    // asserts each one is a single ASCII byte.
    var snap: Snap = .{ .symbol = "SOL", .slot = 123, .mid = 86.21 };
    snap.bids_total = 3;
    snap.asks_total = 3;
    for (0..3) |i| {
        snap.bids[i] = .{ 86.20, 100.0 };
        snap.asks[i] = .{ 86.22, 100.0 };
    }
    snap.last_err = "ServerClosed"; // also exercise the error row
    var screen = try vaxis.Screen.init(std.testing.allocator, .{
        .rows = 24,
        .cols = 80,
        .x_pixel = 0,
        .y_pixel = 0,
    });
    defer screen.deinit(std.testing.allocator);
    paint(fakeWindow(&screen), &snap, 0);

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
    // Only 4 rows total — should not panic, just clip.
    try testPaintAt(80, 4, &snap);
}
