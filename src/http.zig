//! HTTP transport for the Rise / Phoenix perp API.
//!
//! Thin wrapper over `std.http.Client.fetch` that:
//!   - builds query strings from a list of param values
//!   - JSON-encodes POST bodies
//!   - captures the response body into a buffer
//!   - parses non-2xx responses into a structured `PhoenixHttpError`
//!
//! The transport owns its own `std.http.Client` for connection pooling.
//!
//! Allocation note: this module knowingly performs dynamic allocation
//! per request (URL string, response body, error metadata). Strict
//! TigerStyle calls for static allocation, but a generic HTTP client
//! does not know request body sizes a priori. The cost is bounded by
//! `Allocator` discipline: every alloc has a clear ownership chain
//! (`Response.deinit`, `Transport.deinit`, error-arena reset).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const errors = @import("errors.zig");
pub const Error = errors.Error;
pub const PhoenixHttpError = errors.PhoenixHttpError;

pub const default_api_url = "https://perp-api.phoenix.trade";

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

    fn to_std(self: Method) std.http.Method {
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
    /// Already-serialized JSON body. If non-null, sets
    /// `Content-Type: application/json` automatically.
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

    pub fn init(
        allocator: Allocator,
        io: Io,
        api_url: []const u8,
    ) !Transport {
        assert(api_url.len > 0);
        const trimmed = normalize_url(api_url);
        assert(trimmed.len > 0);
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
        assert(endpoint.len > 0);

        const url = try self.build_url(endpoint, options.params);
        defer self.allocator.free(url);

        var body_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer body_buf.deinit();

        const result = self.fetch_into(method, url, options, &body_buf) catch
            return error.NetworkFailure;

        const owned_body = body_buf.toOwnedSlice() catch return error.OutOfMemory;
        const status: u16 = @intCast(@intFromEnum(result.status));
        const response: Response = .{
            .status = status,
            .body = owned_body,
            .allocator = self.allocator,
        };

        if (!response.ok()) {
            self.capture_error(response) catch {};
            self.allocator.free(owned_body);
            return error.PhoenixHttpFailure;
        }
        assert(response.status >= 200 and response.status < 300);
        return response;
    }

    /// Convenience: send + parse JSON into `T` using `std.json.parseFromSlice`.
    /// Caller must `deinit()` the returned `std.json.Parsed(T)`.
    pub fn send_json(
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

    fn fetch_into(
        self: *Transport,
        method: Method,
        url: []const u8,
        options: RequestOptions,
        body_buf: *std.Io.Writer.Allocating,
    ) !std.http.Client.FetchResult {
        var fetch_opts: std.http.Client.FetchOptions = .{
            .location = .{ .url = url },
            .method = method.to_std(),
            .response_writer = &body_buf.writer,
            .extra_headers = options.extra_headers,
        };
        if (options.json_body) |payload| {
            fetch_opts.payload = payload;
            fetch_opts.headers = .{ .content_type = .{ .override = "application/json" } };
        }
        return self.client.fetch(fetch_opts);
    }

    fn capture_error(self: *Transport, response: Response) !void {
        assert(response.status < 200 or response.status >= 300);
        _ = self.error_arena.reset(.retain_capacity);
        const arena = self.error_arena.allocator();

        var err: PhoenixHttpError = .{
            .status = response.status,
            .body = try arena.dupe(u8, response.body),
        };
        if (response.body.len > 0) {
            try fill_error_fields_from_json(&err, arena, response.body);
        }
        self.last_error = err;
    }

    fn build_url(
        self: *Transport,
        endpoint: []const u8,
        params: []const Param,
    ) Error![]u8 {
        assert(endpoint.len > 0);
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();

        buf.writer.writeAll(self.base_url) catch return error.OutOfMemory;
        if (!std.mem.startsWith(u8, endpoint, "/")) {
            buf.writer.writeByte('/') catch return error.OutOfMemory;
        }
        buf.writer.writeAll(endpoint) catch return error.OutOfMemory;

        var written: usize = 0;
        for (params) |p| try write_param(&buf.writer, &written, p);

        return buf.toOwnedSlice() catch error.OutOfMemory;
    }
};

fn fill_error_fields_from_json(
    err: *PhoenixHttpError,
    arena: std.mem.Allocator,
    body: []const u8,
) !void {
    assert(body.len > 0);
    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        body,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    ) catch return; // non-JSON body is fine, leave fields null
    if (parsed != .object) return;
    if (parsed.object.get("error")) |v| if (v == .string) {
        err.code = try arena.dupe(u8, v.string);
    };
    if (parsed.object.get("message")) |v| if (v == .string) {
        err.message = try arena.dupe(u8, v.string);
    };
}

fn write_param(w: *std.Io.Writer, written: *usize, p: Param) Error!void {
    switch (p.value) {
        .string_list => |list| for (list) |s| {
            if (s.len == 0) continue;
            try write_param_sep(w, written);
            try write_encoded(w, p.name);
            w.writeByte('=') catch return error.OutOfMemory;
            try write_encoded(w, s);
        },
        .int_list => |list| for (list) |n| {
            try write_param_sep(w, written);
            try write_encoded(w, p.name);
            w.print("={d}", .{n}) catch return error.OutOfMemory;
        },
        else => {
            try write_param_sep(w, written);
            try write_encoded(w, p.name);
            w.writeByte('=') catch return error.OutOfMemory;
            try write_param_scalar(w, p.value);
        },
    }
}

fn write_param_sep(w: *std.Io.Writer, written: *usize) Error!void {
    const sep: u8 = if (written.* == 0) '?' else '&';
    w.writeByte(sep) catch return error.OutOfMemory;
    written.* += 1;
}

fn write_param_scalar(w: *std.Io.Writer, v: ParamValue) Error!void {
    switch (v) {
        .string => |s| try write_encoded(w, s),
        .int => |n| w.print("{d}", .{n}) catch return error.OutOfMemory,
        .uint => |n| w.print("{d}", .{n}) catch return error.OutOfMemory,
        .float => |f| w.print("{d}", .{f}) catch return error.OutOfMemory,
        .boolean => |b| w.writeAll(if (b) "true" else "false") catch return error.OutOfMemory,
        else => unreachable, // lists are handled at the call site
    }
}

/// Percent-encode any byte not in the RFC 3986 unreserved set.
fn write_encoded(w: *std.Io.Writer, s: []const u8) Error!void {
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

fn normalize_url(url: []const u8) []const u8 {
    var trimmed = std.mem.trim(u8, url, " \t\r\n");
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    return trimmed;
}

test "normalize_url strips trailing slash and whitespace" {
    try std.testing.expectEqualStrings(
        "https://example.com",
        normalize_url("  https://example.com//  "),
    );
}

test "write_encoded percent-encodes reserved chars" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try write_encoded(&w, "abc 123/?&=");
    try std.testing.expectEqualStrings("abc%20123%2F%3F%26%3D", w.buffered());
}

test "write_encoded preserves unreserved set" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try write_encoded(&w, "Az09-_.~");
    try std.testing.expectEqualStrings("Az09-_.~", w.buffered());
}
