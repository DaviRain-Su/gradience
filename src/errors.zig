const std = @import("std");

pub const PhoenixHttpError = struct {
    status: u16,
    /// Server-supplied `error` code (camelCase string), if present.
    code: ?[]const u8 = null,
    /// Server-supplied `message` field, if present.
    message: ?[]const u8 = null,
    /// Raw response body (always owned by the error's arena).
    body: []const u8 = "",
    /// Seconds suggested by the server's `Retry-After` header.
    retry_after_seconds: ?u32 = null,

    pub fn format(
        self: PhoenixHttpError,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try writer.print("PhoenixHttpError({d})", .{self.status});
        if (self.code) |c| try writer.print(" code={s}", .{c});
        if (self.message) |m| try writer.print(" message={s}", .{m});
    }
};

pub const Error = error{
    /// Server returned a non-2xx response. Inspect `last_error` on the transport
    /// for the full structured payload.
    PhoenixHttpFailure,
    /// JSON could not be decoded against the expected schema.
    JsonDecode,
    /// Networking, TLS, or IO failure before a response arrived.
    NetworkFailure,
    OutOfMemory,
    InvalidUrl,
};
