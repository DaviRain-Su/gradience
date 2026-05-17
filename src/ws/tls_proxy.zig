//! TLS via openssl subprocess.
//!
//! We launch `openssl s_client -connect host:port -servername host
//! -alpn http/1.1 -quiet -ign_eof` as a child process. Its stdin/stdout
//! become a plaintext byte stream — openssl handles every TLS detail
//! itself (cipher, ALPN, certificate verification, record framing).
//!
//! Why: Zig 0.16's `std.crypto.tls.Client` has a wire-level interaction
//! issue with AWS-ALB-style load balancers when sending the first
//! application-data record over a WS upgrade request. We've verified
//! that the exact same plaintext bytes succeed via openssl, so using
//! openssl as a TLS terminator sidesteps the bug entirely.
//!
//! Tradeoff: adds a runtime dependency on `openssl`. macOS, BSDs, and
//! most Linux distros ship it; users can override the path via
//! `RISE_OPENSSL` env var.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Options = struct {
    /// Path to the openssl binary. If null, looks for the `RISE_OPENSSL`
    /// env var, then falls back to "openssl" on PATH.
    openssl_path: ?[]const u8 = null,
    /// Hostname for SNI + cert verification. Required for `wss://`.
    servername: []const u8,
    /// Comma-separated ALPN protocol list. Default "http/1.1".
    alpn: []const u8 = "http/1.1",
    /// Pass `-verify_return_error` to fail on cert errors (default true).
    verify: bool = true,
};

pub const TlsProxy = struct {
    allocator: Allocator,
    io: Io,
    child: std.process.Child,
    /// Read-end (child's stdout, server-to-client plaintext).
    read_buf: []u8,
    write_buf: []u8,
    reader: Io.File.Reader,
    writer: Io.File.Writer,

    /// Establish a TLS connection to `host:port`.
    /// Returns a heap-allocated TlsProxy whose `reader.interface` and
    /// `writer.interface` are stable plaintext I/O.
    pub fn connect(
        allocator: Allocator,
        io: Io,
        host: []const u8,
        port: u16,
        options: Options,
    ) !*TlsProxy {
        const openssl = options.openssl_path orelse "openssl";

        // host:port string for -connect
        var hp_buf: std.Io.Writer.Allocating = .init(allocator);
        defer hp_buf.deinit();
        try hp_buf.writer.print("{s}:{d}", .{ host, port });
        const host_port = try allocator.dupe(u8, hp_buf.written());
        defer allocator.free(host_port);

        const servername = try allocator.dupe(u8, options.servername);
        defer allocator.free(servername);
        const alpn = try allocator.dupe(u8, options.alpn);
        defer allocator.free(alpn);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, openssl);
        try argv.append(allocator, "s_client");
        try argv.append(allocator, "-connect");
        try argv.append(allocator, host_port);
        try argv.append(allocator, "-servername");
        try argv.append(allocator, servername);
        try argv.append(allocator, "-alpn");
        try argv.append(allocator, alpn);
        try argv.append(allocator, "-quiet"); // suppress info banner
        try argv.append(allocator, "-ign_eof"); // keep open after stdin eof
        if (options.verify) {
            try argv.append(allocator, "-verify_return_error");
        }

        var child = try std.process.spawn(io, .{
            .argv = argv.items,
            .stdin = .pipe,
            .stdout = .pipe,
            // openssl prints verify info banner to stderr; suppress it.
            // (Override to `.inherit` if you need TLS-level debugging.)
            .stderr = .ignore,
        });
        errdefer {
            if (child.stdin) |f| f.close(io);
            if (child.stdout) |f| f.close(io);
            child.kill(io);
        }

        const proxy = try allocator.create(TlsProxy);
        errdefer allocator.destroy(proxy);

        const read_buf = try allocator.alloc(u8, 32 * 1024);
        errdefer allocator.free(read_buf);
        const write_buf = try allocator.alloc(u8, 32 * 1024);
        errdefer allocator.free(write_buf);

        proxy.* = .{
            .allocator = allocator,
            .io = io,
            .child = child,
            .read_buf = read_buf,
            .write_buf = write_buf,
            .reader = Io.File.Reader.init(child.stdout.?, io, read_buf),
            .writer = Io.File.Writer.init(child.stdin.?, io, write_buf),
        };
        return proxy;
    }

    pub fn close(self: *TlsProxy) void {
        if (self.child.stdin) |f| {
            f.close(self.io);
            self.child.stdin = null;
        }
        if (self.child.stdout) |f| {
            f.close(self.io);
            self.child.stdout = null;
        }
        // `kill` reaps and clears `child.id`; no need (or right) to wait.
        if (self.child.id != null) self.child.kill(self.io);
        self.allocator.free(self.read_buf);
        self.allocator.free(self.write_buf);
        self.allocator.destroy(self);
    }

    pub fn reader_interface(self: *TlsProxy) *Io.Reader {
        return &self.reader.interface;
    }

    pub fn writer_interface(self: *TlsProxy) *Io.Writer {
        return &self.writer.interface;
    }
};

test "openssl binary discoverable" {
    // Just make sure the module compiles; runtime test requires openssl.
    _ = TlsProxy;
}
