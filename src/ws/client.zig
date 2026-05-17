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
            port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch
                return error.InvalidPort;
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
        const f = frame.write_frame(&buf, true, .close, &.{}, .{ 0, 0, 0, 0 }) catch null;
        if (f) |bytes| {
            self.write_all_raw(bytes) catch {};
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
    pub fn send_text(self: *Connection, payload: []const u8) !void {
        try self.send_frame(.text, payload);
    }

    pub fn send_binary(self: *Connection, payload: []const u8) !void {
        try self.send_frame(.binary, payload);
    }

    pub fn send_ping(self: *Connection, payload: []const u8) !void {
        try self.send_frame(.ping, payload);
    }

    fn send_frame(self: *Connection, opcode: frame.Opcode, payload: []const u8) !void {
        // Generate a random mask key per RFC 6455.
        var mask_key: [4]u8 = undefined;
        try Io.randomSecure(self.io, &mask_key);

        const header_max = 14; // 2 + 8 length + 4 mask
        const buf = try self.allocator.alloc(u8, header_max + payload.len);
        defer self.allocator.free(buf);
        const written = try frame.write_frame(buf, true, opcode, payload, mask_key);
        try self.write_all_raw(written);
    }

    /// Receive the next non-control frame. Returns a slice into the
    /// connection's internal scratch buffer; valid until the next call.
    /// Ping frames are automatically answered with Pong. Close frames
    /// cause an `error.ConnectionClosed` after replying.
    pub fn recv_frame(self: *Connection) !frame.Frame {
        while (true) {
            const f = try self.read_one_frame();
            switch (f.opcode) {
                .ping => {
                    try self.send_frame(.pong, f.payload);
                    continue;
                },
                .pong => continue,
                .close => {
                    self.send_frame(.close, f.payload) catch {};
                    return error.ConnectionClosed;
                },
                else => return f,
            }
        }
    }

    fn read_one_frame(self: *Connection) !frame.Frame {
        // Buffered read into recv_scratch[0..]; expand as needed.
        var have: usize = 0;
        while (true) {
            const buf = self.recv_scratch[0..have];
            const parsed = frame.parse_frame(buf, self.recv_scratch) catch |err| switch (err) {
                error.NeedMoreData => {
                    if (have == self.recv_scratch.len) return error.PayloadTooLarge;
                    const n = try self.read_some(self.recv_scratch[have..]);
                    if (n == 0) return error.ConnectionClosed;
                    have += n;
                    continue;
                },
                else => return err,
            };
            return parsed.frame;
        }
    }

    fn read_some(self: *Connection, dst: []u8) !usize {
        const r = self.active_reader();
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

    fn write_all_raw(self: *Connection, bytes: []const u8) !void {
        const w = self.active_writer();
        try w.writeAll(bytes);
        try w.flush();
        // TLS-in-process only flushes plaintext into the TCP writer; the
        // TCP layer still buffers, so push it out explicitly. (Proxy mode
        // already writes directly to the openssl stdin pipe.)
        if (self.proxy == null and self.tls_client != null) {
            try self.tcp_writer.interface.flush();
        }
    }

    fn active_reader(self: *Connection) *Io.Reader {
        if (self.proxy) |p| return p.reader_interface();
        if (self.tls_client) |tc| return &tc.reader;
        return &self.tcp_reader.interface;
    }

    fn active_writer(self: *Connection) *Io.Writer {
        if (self.proxy) |p| return p.writer_interface();
        if (self.tls_client) |tc| return &tc.writer;
        return &self.tcp_writer.interface;
    }
};

/// Establish a WebSocket connection. The returned `*Connection` must be
/// freed with `conn.close()` — never with `allocator.destroy` directly.
/// Establish a WebSocket connection. The returned `*Connection` must be
/// freed with `conn.close()` — never with `allocator.destroy` directly.
pub fn connect(
    allocator: Allocator,
    io: Io,
    url: []const u8,
    options: ConnectOptions,
) !*Connection {
    const parsed = try Url.parse(url);
    if (parsed.secure and options.tls_backend == .openssl_proxy) {
        return connect_via_proxy(allocator, io, parsed, options);
    }
    return connect_in_process(allocator, io, parsed, options);
}

/// In-process TLS path: TCP + vendored `tls.Client`. Used for `ws://`
/// (plaintext) and `wss://` when `tls_backend == .in_process`.
fn connect_in_process(
    allocator: Allocator,
    io: Io,
    parsed: Url,
    options: ConnectOptions,
) !*Connection {
    const conn = try allocator.create(Connection);
    errdefer allocator.destroy(conn);

    const buffers = try allocate_tcp_buffers(allocator);
    errdefer free_tcp_buffers(allocator, buffers);

    const host_name = try Io.net.HostName.init(parsed.host);
    var stream = try Io.net.HostName.connect(host_name, io, parsed.port, .{ .mode = .stream });
    errdefer stream.close(io);

    conn.* = .{
        .allocator = allocator,
        .io = io,
        .secure = parsed.secure,
        .stream = stream,
        .tcp_read_buf = buffers.read_buf,
        .tcp_write_buf = buffers.write_buf,
        .tcp_reader = .init(stream, io, buffers.read_buf),
        .tcp_writer = .init(stream, io, buffers.write_buf),
        .recv_scratch = buffers.recv_scratch,
    };

    // Re-init with stable pointers into the heap-allocated conn.
    conn.tcp_reader = .init(conn.stream.?, io, conn.tcp_read_buf);
    conn.tcp_writer = .init(conn.stream.?, io, conn.tcp_write_buf);

    if (parsed.secure) try install_tls_client(allocator, io, conn, parsed.host, options);

    errdefer cleanup_tls_state(allocator, conn);
    try perform_handshake(conn, parsed, options);
    return conn;
}

const TcpBuffers = struct {
    read_buf: []u8,
    write_buf: []u8,
    recv_scratch: []u8,
};

/// Mirror std.http.Client buffer sizing: TCP read/write each get one
/// ciphertext record, and recv_scratch is 1 MiB (max frame size we'll
/// accept).
fn allocate_tcp_buffers(allocator: Allocator) !TcpBuffers {
    const tls_record = tls.Client.min_buffer_len;
    const read_buf = try allocator.alloc(u8, tls_record);
    errdefer allocator.free(read_buf);
    const write_buf = try allocator.alloc(u8, tls_record);
    errdefer allocator.free(write_buf);
    const recv_scratch = try allocator.alloc(u8, 1024 * 1024);
    return .{ .read_buf = read_buf, .write_buf = write_buf, .recv_scratch = recv_scratch };
}

fn free_tcp_buffers(allocator: Allocator, b: TcpBuffers) void {
    allocator.free(b.read_buf);
    allocator.free(b.write_buf);
    allocator.free(b.recv_scratch);
}

/// Allocate plaintext TLS buffers, build a `tls.Client`, and install
/// it on `conn`. Mirrors std.http.Client's sizing.
fn install_tls_client(
    allocator: Allocator,
    io: Io,
    conn: *Connection,
    host: []const u8,
    options: ConnectOptions,
) !void {
    const tc = try allocator.create(tls.Client);
    errdefer allocator.destroy(tc);

    conn.tls_read_buf = try allocator.alloc(u8, tls.Client.min_buffer_len + 8192);
    errdefer allocator.free(conn.tls_read_buf);
    conn.tls_write_buf = try allocator.alloc(u8, 1024);
    errdefer allocator.free(conn.tls_write_buf);

    var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
    try Io.randomSecure(io, &entropy);
    const realtime = Io.Clock.now(.real, io);

    tc.* = try build_tls_client(allocator, io, conn, host, options, &entropy, realtime);
    conn.tls_client = tc;
}

fn build_tls_client(
    allocator: Allocator,
    io: Io,
    conn: *Connection,
    host: []const u8,
    options: ConnectOptions,
    entropy: *const [tls.Client.Options.entropy_len]u8,
    realtime: Io.Timestamp,
) !tls.Client {
    return switch (options.ca_mode) {
        .no_verification => try tls.Client.init(
            &conn.tcp_reader.interface,
            &conn.tcp_writer.interface,
            .{
                .host = .{ .explicit = host },
                .ca = .no_verification,
                .write_buffer = conn.tls_write_buf,
                .read_buffer = conn.tls_read_buf,
                .entropy = entropy,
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
                    .host = .{ .explicit = host },
                    .ca = .{ .bundle = .{
                        .gpa = allocator,
                        .io = io,
                        .lock = &conn.ca_lock,
                        .bundle = &conn.ca_bundle.?,
                    } },
                    .write_buffer = conn.tls_write_buf,
                    .read_buffer = conn.tls_read_buf,
                    .entropy = entropy,
                    .realtime_now = realtime,
                    .allow_truncation_attacks = true,
                    .application_layer_protocols = &.{"http/1.1"},
                },
            );
        },
    };
}

fn cleanup_tls_state(allocator: Allocator, conn: *Connection) void {
    if (conn.tls_client) |c| allocator.destroy(c);
    if (conn.ca_bundle) |*b| {
        var bb = b.*;
        bb.deinit(allocator);
    }
}

/// Alternative connect path: launch `openssl s_client` as a TLS
/// terminator and tunnel the WebSocket through its stdin/stdout. Used
/// when stdlib TLS produces wire-incompatible application_data for some
/// servers.
fn connect_via_proxy(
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

    try perform_handshake(conn, parsed, options);
    return conn;
}

fn perform_handshake(
    conn: *Connection,
    url: Url,
    options: ConnectOptions,
) !void {
    const key_b64 = try generate_websocket_key(conn.io);

    var req: std.Io.Writer.Allocating = .init(conn.allocator);
    defer req.deinit();
    try write_upgrade_request(&req.writer, url, key_b64.slice(), options);

    try conn.write_all_raw(req.written());

    var response_buf: [4096]u8 = undefined;
    const header_blob = try read_response_headers(conn, &response_buf);
    try validate_upgrade_response(header_blob, key_b64.slice());
}

const KeyB64 = struct {
    buf: [32]u8,
    len: usize,
    pub fn slice(self: *const KeyB64) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Generate a 16-byte client key and base64-encode it for the
/// `Sec-WebSocket-Key` header.
fn generate_websocket_key(io: Io) !KeyB64 {
    var raw_key: [16]u8 = undefined;
    try Io.randomSecure(io, &raw_key);
    var out: KeyB64 = .{ .buf = undefined, .len = 0 };
    const enc = std.base64.standard.Encoder;
    _ = enc.encode(&out.buf, &raw_key);
    out.len = enc.calcSize(raw_key.len);
    return out;
}

/// Format the HTTP/1.1 Upgrade request into `w`. We omit the port when
/// it matches the scheme default — some servers (Phoenix's AWS ALB
/// included) reject requests whose `Host` header carries an explicit
/// default port.
fn write_upgrade_request(
    w: *std.Io.Writer,
    url: Url,
    key_b64: []const u8,
    options: ConnectOptions,
) !void {
    const default_port: u16 = if (url.secure) 443 else 80;
    if (url.port == default_port) {
        try w.print(
            "GET {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: curl/8.0\r\n" ++
                "Accept: */*\r\nAccept-Encoding: deflate, gzip\r\n" ++
                "Upgrade: websocket\r\nConnection: Upgrade\r\n" ++
                "Sec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n",
            .{ url.path, url.host, key_b64 },
        );
    } else {
        try w.print(
            "GET {s} HTTP/1.1\r\nHost: {s}:{d}\r\n" ++
                "User-Agent: rise-zig-sdk/0.0.1\r\nAccept: */*\r\n" ++
                "Upgrade: websocket\r\nConnection: Upgrade\r\n" ++
                "Sec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n",
            .{ url.path, url.host, url.port, key_b64 },
        );
    }
    for (options.extra_headers) |h| try w.print("{s}\r\n", .{h});
    try w.writeAll("\r\n");
}

/// Slurp bytes from the connection until we see `\r\n\r\n`. Returns the
/// full header block as a sub-slice of `buf`.
fn read_response_headers(conn: *Connection, buf: []u8) ![]const u8 {
    var total: usize = 0;
    while (true) {
        if (total == buf.len) return error.HeaderTooLarge;
        const n = try conn.read_some(buf[total..]);
        if (n == 0) return error.ConnectionClosed;
        total += n;
        if (std.mem.indexOf(u8, buf[0..total], "\r\n\r\n")) |_| return buf[0..total];
    }
}

/// Check that the response is 101 and that Sec-WebSocket-Accept matches
/// the expected hash of `key_b64`.
fn validate_upgrade_response(header_blob: []const u8, key_b64: []const u8) !void {
    if (!std.mem.startsWith(u8, header_blob, "HTTP/1.1 101")) return error.UpgradeFailed;
    var expected_buf: [32]u8 = undefined;
    const expected = try frame.compute_accept_key(key_b64, &expected_buf);
    const needle = "Sec-WebSocket-Accept:";
    const pos = std.ascii.indexOfIgnoreCase(header_blob, needle) orelse
        return error.MissingAcceptHeader;
    var i = pos + needle.len;
    while (i < header_blob.len and (header_blob[i] == ' ' or header_blob[i] == '\t')) : (i += 1) {}
    const line_end = std.mem.indexOfScalarPos(u8, header_blob, i, '\r') orelse header_blob.len;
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
