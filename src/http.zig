//! HTTP transport for the Rise / Phoenix perp API.
//!
//! Thin wrapper over `std.http.Client.fetch` that:
//!   - builds query strings from a list of param values
//!   - JSON-encodes POST bodies
//!   - captures the response body into a buffer
//!   - parses non-2xx responses into a structured `PhoenixHttpError`
//!
//! The transport owns its own `std.http.Client` for connection pooling.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const errors = @import("errors.zig");
pub const Error = errors.Error;
pub const PhoenixHttpError = errors.PhoenixHttpError;

pub const DEFAULT_API_URL = "https://perp-api.phoenix.trade";

pub const ParamValue = union(enum) {
    string: []const u8,
    int: i64,
    uint: u64,
    float: f64,
    boolean: bool,
    string_list: []const []const u8,
    int_list: []const i64,
};

pub const Param = struct {
    name: []const u8,
    value: ParamValue,
};

pub const Method = enum {
    GET,
    POST,
    PUT,
    PATCH,
    DELETE,

    fn toStd(self: Method) std.http.Method {
        return switch (self) {
            .GET => .GET,
            .POST => .POST,
            .PUT => .PUT,
            .PATCH => .PATCH,
            .DELETE => .DELETE,
        };
    }
};

pub const RequestOptions = struct {
    params: []const Param = &.{},
    /// Already-serialized JSON body. If non-null, will set
    /// Content-Type: application/json automatically.
    json_body: ?[]const u8 = null,
    /// Extra headers, copied verbatim.
    extra_headers: []const std.http.Header = &.{},
};

pub const Response = struct {
    status: u16,
    body: []u8,
    allocator: Allocator,

    pub fn deinit(self: *Response) void {
        self.allocator.free(self.body);
    }

    pub fn ok(self: Response) bool {
        return self.status >= 200 and self.status < 300;
    }
};

pub const Transport = struct {
    allocator: Allocator,
    io: Io,
    /// Base URL with no trailing slash.
    base_url: []const u8,
    /// Owned heap copy of `base_url`.
    base_url_owned: []u8,
    client: std.http.Client,
    /// If the most recent request produced a structured server error, it
    /// lives here until the next call. Owned by `error_arena`.
    last_error: ?PhoenixHttpError = null,
    error_arena: std.heap.ArenaAllocator,

    pub fn init(allocator: Allocator, io: Io, api_url: []const u8) !Transport {
        const trimmed = normalizeUrl(api_url);
        const owned = try allocator.dupe(u8, trimmed);
        return .{
            .allocator = allocator,
            .io = io,
            .base_url = owned,
            .base_url_owned = owned,
            .client = .{ .allocator = allocator, .io = io },
            .error_arena = .init(allocator),
        };
    }

    pub fn deinit(self: *Transport) void {
        self.client.deinit();
        self.error_arena.deinit();
        self.allocator.free(self.base_url_owned);
        self.* = undefined;
    }

    /// Send a request. The caller owns `response.body`.
    /// On non-2xx, returns `error.PhoenixHttpFailure` and populates
    /// `self.last_error` with the parsed payload.
    pub fn send(
        self: *Transport,
        method: Method,
        endpoint: []const u8,
        options: RequestOptions,
    ) Error!Response {
        const url = try self.buildUrl(endpoint, options.params);
        defer self.allocator.free(url);

        var body_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer body_buf.deinit();

        var fetch_opts: std.http.Client.FetchOptions = .{
            .location = .{ .url = url },
            .method = method.toStd(),
            .response_writer = &body_buf.writer,
            .extra_headers = options.extra_headers,
        };

        if (options.json_body) |payload| {
            fetch_opts.payload = payload;
            fetch_opts.headers = .{ .content_type = .{ .override = "application/json" } };
        }

        const result = self.client.fetch(fetch_opts) catch return error.NetworkFailure;

        const owned_body = body_buf.toOwnedSlice() catch return error.OutOfMemory;
        const status = @intFromEnum(result.status);
        const response: Response = .{
            .status = @intCast(status),
            .body = owned_body,
            .allocator = self.allocator,
        };

        if (!response.ok()) {
            self.captureError(method, endpoint, response) catch {};
            // Free body — we've already preserved the bits we need in last_error.
            self.allocator.free(owned_body);
            return error.PhoenixHttpFailure;
        }

        return response;
    }

    /// Convenience: send + parse JSON into `T` using `std.json.parseFromSlice`.
    /// Caller must `deinit()` the returned `std.json.Parsed(T)`.
    pub fn sendJson(
        self: *Transport,
        comptime T: type,
        method: Method,
        endpoint: []const u8,
        options: RequestOptions,
    ) Error!std.json.Parsed(T) {
        var response = try self.send(method, endpoint, options);
        defer response.deinit();

        return std.json.parseFromSlice(T, self.allocator, response.body, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return error.JsonDecode;
    }

    fn captureError(
        self: *Transport,
        method: Method,
        endpoint: []const u8,
        response: Response,
    ) !void {
        _ = method;
        _ = endpoint;
        _ = self.error_arena.reset(.retain_capacity);
        const arena = self.error_arena.allocator();

        var err: PhoenixHttpError = .{
            .status = response.status,
            .body = try arena.dupe(u8, response.body),
        };

        if (response.body.len > 0) {
            const parsed = std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                response.body,
                .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
            ) catch {
                self.last_error = err;
                return;
            };
            if (parsed == .object) {
                if (parsed.object.get("error")) |v| if (v == .string) {
                    err.code = try arena.dupe(u8, v.string);
                };
                if (parsed.object.get("message")) |v| if (v == .string) {
                    err.message = try arena.dupe(u8, v.string);
                };
            }
        }
        self.last_error = err;
    }

    fn buildUrl(
        self: *Transport,
        endpoint: []const u8,
        params: []const Param,
    ) Error![]u8 {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();

        buf.writer.writeAll(self.base_url) catch return error.OutOfMemory;
        if (!std.mem.startsWith(u8, endpoint, "/")) {
            buf.writer.writeByte('/') catch return error.OutOfMemory;
        }
        buf.writer.writeAll(endpoint) catch return error.OutOfMemory;

        var written: usize = 0;
        for (params) |p| {
            switch (p.value) {
                .string_list => |list| for (list) |s| {
                    if (s.len == 0) continue;
                    try writeParamSep(&buf.writer, &written);
                    try writeEncoded(&buf.writer, p.name);
                    buf.writer.writeByte('=') catch return error.OutOfMemory;
                    try writeEncoded(&buf.writer, s);
                },
                .int_list => |list| for (list) |n| {
                    try writeParamSep(&buf.writer, &written);
                    try writeEncoded(&buf.writer, p.name);
                    buf.writer.print("={d}", .{n}) catch return error.OutOfMemory;
                },
                else => {
                    try writeParamSep(&buf.writer, &written);
                    try writeEncoded(&buf.writer, p.name);
                    buf.writer.writeByte('=') catch return error.OutOfMemory;
                    try writeParamScalar(&buf.writer, p.value);
                },
            }
        }

        return buf.toOwnedSlice() catch error.OutOfMemory;
    }
};

fn writeParamSep(w: *std.Io.Writer, written: *usize) Error!void {
    const sep: u8 = if (written.* == 0) '?' else '&';
    w.writeByte(sep) catch return error.OutOfMemory;
    written.* += 1;
}

fn writeParamScalar(w: *std.Io.Writer, v: ParamValue) Error!void {
    switch (v) {
        .string => |s| try writeEncoded(w, s),
        .int => |n| w.print("{d}", .{n}) catch return error.OutOfMemory,
        .uint => |n| w.print("{d}", .{n}) catch return error.OutOfMemory,
        .float => |f| w.print("{d}", .{f}) catch return error.OutOfMemory,
        .boolean => |b| w.writeAll(if (b) "true" else "false") catch return error.OutOfMemory,
        else => unreachable, // lists handled at caller
    }
}

/// Percent-encode reserved characters per RFC 3986 unreserved set.
fn writeEncoded(w: *std.Io.Writer, s: []const u8) Error!void {
    for (s) |c| {
        const unreserved = (c >= 'A' and c <= 'Z') or
            (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '-' or c == '_' or c == '.' or c == '~';
        if (unreserved) {
            w.writeByte(c) catch return error.OutOfMemory;
        } else {
            w.print("%{X:0>2}", .{c}) catch return error.OutOfMemory;
        }
    }
}

fn normalizeUrl(url: []const u8) []const u8 {
    var trimmed = std.mem.trim(u8, url, " \t\r\n");
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    return trimmed;
}

test "normalizeUrl strips trailing slash and whitespace" {
    try std.testing.expectEqualStrings(
        "https://example.com",
        normalizeUrl("  https://example.com//  "),
    );
}

test "writeEncoded percent-encodes reserved chars" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeEncoded(&w, "abc 123/?&=");
    try std.testing.expectEqualStrings("abc%20123%2F%3F%26%3D", w.buffered());
}
