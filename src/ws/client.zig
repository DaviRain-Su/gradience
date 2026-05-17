//! WebSocket client over TCP and TLS.
//!
//! Supports `ws://` and `wss://` URLs. Performs the HTTP/1.1 Upgrade
//! handshake (RFC 6455 § 4) and exposes a frame-level send/receive API.
//!
//! Wire layers (innermost to outermost):
//!   1. plaintext bytes (your application data)
//!   2. WebSocket frames (this module's `frame` submodule)
//!   3. optional TLS (`std.crypto.tls.Client`)
//!   4. TCP (`std.Io.net.Stream`)
//!
//! ## TLS backend selection
//!
//! Two backends, chosen via `ConnectOptions.tls_backend`:
//!
//! 1. **`openssl_proxy`** (default) — spawns `openssl s_client` as a TLS
//!    terminator subprocess and tunnels frames through its stdin/stdout.
//!    Verified end-to-end against Phoenix's `wss://perp-api.phoenix.trade/v1/ws`
//!    (subscribes, receives real-time L2 book updates). Requires
//!    `openssl` on PATH.
//!
//! 2. **`in_process`** — uses the vendored `../tls/Client.zig` (stdlib's
//!    `std.crypto.tls.Client` patched with ALPN support). TLS 1.3
//!    handshake completes correctly against any tested server, but the
//!    very first application-data record over a WS-Upgrade request gets
//!    an empty response from AWS-ALB-protected endpoints (see
//!    `../tls/Client.zig` comments). Use only when openssl isn't
//!    available. Stdlib upstream needs a fix here; we don't.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const frame = @import("frame.zig");
const tls = @import("../tls.zig");
const tls_proxy_mod = @import("tls_proxy.zig");
const Certificate = std.crypto.Certificate;

pub const Url = struct {
    secure: bool,
    host: []const u8,
    port: u16,
    path: []const u8,

    pub fn parse(url: []const u8) !Url {
        var secure = false;
        var rest = url;
        if (std.mem.startsWith(u8, rest, "wss://")) {
            secure = true;
            rest = rest[6..];
        } else if (std.mem.startsWith(u8, rest, "ws://")) {
            rest = rest[5..];
        } else return error.InvalidScheme;

        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const authority = rest[0..slash];
        const path = if (slash < rest.len) rest[slash..] else "/";

        var host = authority;
        var port: u16 = if (secure) 443 else 80;
        if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
            host = authority[0..colon];
            port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return error.InvalidPort;
        }

        return .{ .secure = secure, .host = host, .port = port, .path = path };
    }
};

pub const CaMode = union(enum) {
    /// Skip server certificate verification. Use for local testing only.
    no_verification,
    /// Auto-load system root certificates (the common case for wss://).
    system_roots,
};

/// Which TLS implementation to use.
pub const TlsBackend = enum {
    /// In-process TLS via vendored `std.crypto.tls.Client` (with ALPN).
    /// Currently has a wire-level issue with some AWS-ALB-style servers
    /// during WS upgrade; use `openssl_proxy` for those.
    in_process,
    /// Spawn `openssl s_client` as a TLS terminator subprocess. Works
    /// against all observed servers but requires `openssl` on PATH.
    openssl_proxy,
};

pub const ConnectOptions = struct {
    ca_mode: CaMode = .system_roots,
    tls_backend: TlsBackend = .openssl_proxy,
    /// Extra HTTP headers to send during the Upgrade handshake (one per slot,
    /// already formatted as "Name: value").
    extra_headers: []const []const u8 = &.{},
};

/// A connected WebSocket. After `close()` the struct is left in
/// `undefined` state.
pub const Connection = struct {
    allocator: Allocator,
    io: Io,
    secure: bool,

    // Either: in-process TCP+TLS path (these are valid when proxy==null)
    stream: ?Io.net.Stream = null,
    tcp_read_buf: []u8 = &.{},
    tcp_write_buf: []u8 = &.{},
    tcp_reader: Io.net.Stream.Reader = undefined,
    tcp_writer: Io.net.Stream.Writer = undefined,
    tls_client: ?*tls.Client = null,
    ca_bundle: ?Certificate.Bundle = null,
    ca_lock: Io.RwLock = .init,
    tls_read_buf: []u8 = &.{},
    tls_write_buf: []u8 = &.{},

    // Or: openssl-subprocess proxy (used when proxy != null).
    proxy: ?*tls_proxy_mod.TlsProxy = null,

    // Frame scratch buffer for received payloads.
    recv_scratch: []u8,

    pub fn close(self: *Connection) void {
        // Best-effort close frame.
        var buf: [16]u8 = undefined;
        const f = frame.writeFrame(&buf, true, .close, &.{}, .{ 0, 0, 0, 0 }) catch null;
        if (f) |bytes| {
            self.writeAllRaw(bytes) catch {};
        }
        const a = self.allocator;
        if (self.proxy) |p| {
            p.close();
            a.free(self.recv_scratch);
            a.destroy(self);
            return;
        }
        if (self.tls_client) |tc| a.destroy(tc);
        if (self.ca_bundle) |*b| {
            var bundle = b.*;
            bundle.deinit(a);
        }
        if (self.stream) |s| s.close(self.io);
        if (self.tcp_read_buf.len > 0) a.free(self.tcp_read_buf);
        if (self.tcp_write_buf.len > 0) a.free(self.tcp_write_buf);
        if (self.tls_read_buf.len > 0) a.free(self.tls_read_buf);
        if (self.tls_write_buf.len > 0) a.free(self.tls_write_buf);
        a.free(self.recv_scratch);
        a.destroy(self);
    }

    /// Send a text frame. Caller's `payload` must be valid UTF-8.
    pub fn sendText(self: *Connection, payload: []const u8) !void {
        try self.sendFrame(.text, payload);
    }

    pub fn sendBinary(self: *Connection, payload: []const u8) !void {
        try self.sendFrame(.binary, payload);
    }

    pub fn sendPing(self: *Connection, payload: []const u8) !void {
        try self.sendFrame(.ping, payload);
    }

    fn sendFrame(self: *Connection, opcode: frame.Opcode, payload: []const u8) !void {
        // Generate a random mask key per RFC 6455.
        var mask_key: [4]u8 = undefined;
        try Io.randomSecure(self.io, &mask_key);

        const header_max = 14; // 2 + 8 length + 4 mask
        const buf = try self.allocator.alloc(u8, header_max + payload.len);
        defer self.allocator.free(buf);
        const written = try frame.writeFrame(buf, true, opcode, payload, mask_key);
        try self.writeAllRaw(written);
    }

    /// Receive the next non-control frame. Returns a slice into the
    /// connection's internal scratch buffer; valid until the next call.
    /// Ping frames are automatically answered with Pong. Close frames
    /// cause an `error.ConnectionClosed` after replying.
    pub fn recvFrame(self: *Connection) !frame.Frame {
        while (true) {
            const f = try self.readOneFrame();
            switch (f.opcode) {
                .ping => {
                    try self.sendFrame(.pong, f.payload);
                    continue;
                },
                .pong => continue,
                .close => {
                    self.sendFrame(.close, f.payload) catch {};
                    return error.ConnectionClosed;
                },
                else => return f,
            }
        }
    }

    fn readOneFrame(self: *Connection) !frame.Frame {
        // Buffered read into recv_scratch[0..]; expand as needed.
        var have: usize = 0;
        while (true) {
            const parsed = frame.parseFrame(self.recv_scratch[0..have], self.recv_scratch) catch |err| switch (err) {
                error.NeedMoreData => {
                    if (have == self.recv_scratch.len) return error.PayloadTooLarge;
                    const n = try self.readSome(self.recv_scratch[have..]);
                    if (n == 0) return error.ConnectionClosed;
                    have += n;
                    continue;
                },
                else => return err,
            };
            return parsed.frame;
        }
    }

    fn readSome(self: *Connection, dst: []u8) !usize {
        const r = self.activeReader();
        // fillMore is allowed to return without adding bytes — that is
        // NOT an EOF condition (see std.Io.Reader.fillMore docs). Loop
        // until we either get bytes or hit a real EndOfStream.
        while (r.buffered().len == 0) {
            r.fillMore() catch |err| switch (err) {
                error.EndOfStream => return 0,
                else => return err,
            };
        }
        const buffered = r.buffered();
        const n = @min(buffered.len, dst.len);
        @memcpy(dst[0..n], buffered[0..n]);
        r.toss(n);
        return n;
    }

    fn writeAllRaw(self: *Connection, bytes: []const u8) !void {
        const w = self.activeWriter();
        try w.writeAll(bytes);
        try w.flush();
        // TLS-in-process only flushes plaintext into the TCP writer; the
        // TCP layer still buffers, so push it out explicitly. (Proxy mode
        // already writes directly to the openssl stdin pipe.)
        if (self.proxy == null and self.tls_client != null) {
            try self.tcp_writer.interface.flush();
        }
    }

    fn activeReader(self: *Connection) *Io.Reader {
        if (self.proxy) |p| return p.readerInterface();
        if (self.tls_client) |tc| return &tc.reader;
        return &self.tcp_reader.interface;
    }

    fn activeWriter(self: *Connection) *Io.Writer {
        if (self.proxy) |p| return p.writerInterface();
        if (self.tls_client) |tc| return &tc.writer;
        return &self.tcp_writer.interface;
    }
};

/// Establish a WebSocket connection. The returned `*Connection` must be
/// freed with `conn.close()` — never with `allocator.destroy` directly.
pub fn connect(
    allocator: Allocator,
    io: Io,
    url: []const u8,
    options: ConnectOptions,
) !*Connection {
    const parsed = try Url.parse(url);

    // Branch on TLS backend. The openssl-proxy path is much simpler — no
    // in-process TLS state, just a subprocess pipe.
    if (parsed.secure and options.tls_backend == .openssl_proxy) {
        return connectViaProxy(allocator, io, parsed, options);
    }

    const conn = try allocator.create(Connection);
    errdefer allocator.destroy(conn);

    // Mirror std.http.Client buffer sizing exactly. The TCP write buffer
    // matches `tls_buffer_size` (one ciphertext record), the TCP read
    // buffer matches `tls_buffer_size`, and the TLS plaintext write
    // buffer is small (1 KiB) to encourage frequent drains.
    const tls_record = tls.Client.min_buffer_len; // 16645
    const tcp_read_buf = try allocator.alloc(u8, tls_record);
    errdefer allocator.free(tcp_read_buf);
    const tcp_write_buf = try allocator.alloc(u8, tls_record);
    errdefer allocator.free(tcp_write_buf);
    const recv_scratch = try allocator.alloc(u8, 1024 * 1024); // 1 MiB max frame
    errdefer allocator.free(recv_scratch);

    const host_name = try Io.net.HostName.init(parsed.host);
    var stream = try Io.net.HostName.connect(host_name, io, parsed.port, .{ .mode = .stream });
    errdefer stream.close(io);

    conn.* = .{
        .allocator = allocator,
        .io = io,
        .secure = parsed.secure,
        .stream = stream,
        .tcp_read_buf = tcp_read_buf,
        .tcp_write_buf = tcp_write_buf,
        .tcp_reader = .init(stream, io, tcp_read_buf),
        .tcp_writer = .init(stream, io, tcp_write_buf),
        .recv_scratch = recv_scratch,
    };

    // Reinitialize TCP reader/writer with stable pointers into the heap conn.
    conn.tcp_reader = .init(conn.stream.?, io, conn.tcp_read_buf);
    conn.tcp_writer = .init(conn.stream.?, io, conn.tcp_write_buf);

    if (parsed.secure) {
        const tc = try allocator.create(tls.Client);
        errdefer allocator.destroy(tc);

        // Match std.http.Client: TLS read_buffer = tls_buffer_size +
        // http_read_buffer_size (8 KiB). TLS plaintext write_buffer is
        // 1 KiB to force frequent drains during handshake/data writes.
        conn.tls_read_buf = try allocator.alloc(u8, tls.Client.min_buffer_len + 8192);
        errdefer allocator.free(conn.tls_read_buf);
        conn.tls_write_buf = try allocator.alloc(u8, 1024);
        errdefer allocator.free(conn.tls_write_buf);

        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        try Io.randomSecure(io, &entropy);
        const realtime = Io.Clock.now(.real, io);

        tc.* = switch (options.ca_mode) {
            .no_verification => try tls.Client.init(
                &conn.tcp_reader.interface,
                &conn.tcp_writer.interface,
                .{
                    .host = .{ .explicit = parsed.host },
                    .ca = .no_verification,
                    .write_buffer = conn.tls_write_buf,
                    .read_buffer = conn.tls_read_buf,
                    .entropy = &entropy,
                    .realtime_now = realtime,
                    .allow_truncation_attacks = true,
                    .application_layer_protocols = &.{"http/1.1"},
                },
            ),
            .system_roots => blk: {
                conn.ca_bundle = .empty;
                try conn.ca_bundle.?.rescan(allocator, io, realtime);
                errdefer {
                    var b = conn.ca_bundle.?;
                    b.deinit(allocator);
                    conn.ca_bundle = null;
                }
                break :blk try tls.Client.init(
                    &conn.tcp_reader.interface,
                    &conn.tcp_writer.interface,
                    .{
                        .host = .{ .explicit = parsed.host },
                        .ca = .{ .bundle = .{
                            .gpa = allocator,
                            .io = io,
                            .lock = &conn.ca_lock,
                            .bundle = &conn.ca_bundle.?,
                        } },
                        .write_buffer = conn.tls_write_buf,
                        .read_buffer = conn.tls_read_buf,
                        .entropy = &entropy,
                        .realtime_now = realtime,
                        .allow_truncation_attacks = true,
                        .application_layer_protocols = &.{"http/1.1"},
                    },
                );
            },
        };
        conn.tls_client = tc;
    }

    // After this point any error must close() the connection fully,
    // since tls_client + ca_bundle are now installed on conn.
    errdefer {
        if (conn.tls_client) |c| allocator.destroy(c);
        if (conn.ca_bundle) |*b| {
            var bb = b.*;
            bb.deinit(allocator);
        }
    }
    try performHandshake(conn, parsed, options);
    return conn;
}

/// Alternative connect path: launch `openssl s_client` as a TLS
/// terminator and tunnel the WebSocket through its stdin/stdout. Used
/// when stdlib TLS produces wire-incompatible application_data for some
/// servers.
fn connectViaProxy(
    allocator: Allocator,
    io: Io,
    parsed: Url,
    options: ConnectOptions,
) !*Connection {
    const conn = try allocator.create(Connection);
    errdefer allocator.destroy(conn);

    const recv_scratch = try allocator.alloc(u8, 1024 * 1024);
    errdefer allocator.free(recv_scratch);

    const proxy = try tls_proxy_mod.TlsProxy.connect(allocator, io, parsed.host, parsed.port, .{
        .servername = parsed.host,
        .alpn = "http/1.1",
        .verify = options.ca_mode == .system_roots,
    });
    errdefer proxy.close();

    conn.* = .{
        .allocator = allocator,
        .io = io,
        .secure = true,
        .proxy = proxy,
        .recv_scratch = recv_scratch,
    };

    try performHandshake(conn, parsed, options);
    return conn;
}

fn performHandshake(conn: *Connection, url: Url, options: ConnectOptions) !void {
    // Generate a 16-byte client key, base64-encode it.
    var raw_key: [16]u8 = undefined;
    try Io.randomSecure(conn.io, &raw_key);
    var key_b64_buf: [32]u8 = undefined;
    const enc = std.base64.standard.Encoder;
    _ = enc.encode(&key_b64_buf, &raw_key);
    const key_b64 = key_b64_buf[0..enc.calcSize(raw_key.len)];

    var req: std.Io.Writer.Allocating = .init(conn.allocator);
    defer req.deinit();
    // Host: omit the port when it matches the scheme default — some
    // servers (Phoenix included) reject requests where the Host header
    // carries an explicit default port.
    const default_port: u16 = if (url.secure) 443 else 80;
    if (url.port == default_port) {
        try req.writer.print(
            "GET {s} HTTP/1.1\r\n" ++
                "Host: {s}\r\n" ++
                "User-Agent: curl/8.0\r\n" ++
                "Accept: */*\r\n" ++
                "Accept-Encoding: deflate, gzip\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Key: {s}\r\n" ++
                "Sec-WebSocket-Version: 13\r\n",
            .{ url.path, url.host, key_b64 },
        );
    } else {
        try req.writer.print(
            "GET {s} HTTP/1.1\r\n" ++
                "Host: {s}:{d}\r\n" ++
                "User-Agent: rise-zig-sdk/0.0.1\r\n" ++
                "Accept: */*\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Key: {s}\r\n" ++
                "Sec-WebSocket-Version: 13\r\n",
            .{ url.path, url.host, url.port, key_b64 },
        );
    }
    for (options.extra_headers) |h| {
        try req.writer.print("{s}\r\n", .{h});
    }
    try req.writer.writeAll("\r\n");

    try conn.writeAllRaw(req.written());

    // Read and validate the response — must be 101 with matching
    // Sec-WebSocket-Accept.
    var response_buf: [4096]u8 = undefined;
    var total: usize = 0;
    while (true) {
        if (total == response_buf.len) return error.HeaderTooLarge;
        const n = try conn.readSome(response_buf[total..]);
        if (n == 0) return error.ConnectionClosed;
        total += n;
        if (std.mem.indexOf(u8, response_buf[0..total], "\r\n\r\n")) |_| break;
    }
    const header_blob = response_buf[0..total];
    if (!std.mem.startsWith(u8, header_blob, "HTTP/1.1 101")) return error.UpgradeFailed;

    // Verify Sec-WebSocket-Accept.
    var expected_buf: [32]u8 = undefined;
    const expected = try frame.computeAcceptKey(key_b64, &expected_buf);
    const needle = "Sec-WebSocket-Accept:";
    const pos = std.ascii.indexOfIgnoreCase(header_blob, needle) orelse
        return error.MissingAcceptHeader;
    var i = pos + needle.len;
    while (i < header_blob.len and (header_blob[i] == ' ' or header_blob[i] == '\t')) : (i += 1) {}
    const line_end = std.mem.indexOfScalarPos(u8, header_blob, i, '\r') orelse total;
    const got = std.mem.trim(u8, header_blob[i..line_end], " \t");
    if (!std.mem.eql(u8, got, expected)) return error.BadAcceptKey;
}

test "Url.parse handles both schemes" {
    const a = try Url.parse("wss://api.example.com/socket");
    try std.testing.expect(a.secure);
    try std.testing.expectEqualStrings("api.example.com", a.host);
    try std.testing.expectEqual(@as(u16, 443), a.port);
    try std.testing.expectEqualStrings("/socket", a.path);

    const b = try Url.parse("ws://localhost:9001/");
    try std.testing.expect(!b.secure);
    try std.testing.expectEqual(@as(u16, 9001), b.port);
}
