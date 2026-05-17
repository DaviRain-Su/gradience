//! RFC 6455 frame encoder / decoder.
//!
//! This is the framing layer only — establishing the connection
//! (HTTP/1.1 Upgrade handshake, TLS for wss://) is left to the caller.
//! Wire it up by reading/writing bytes through whatever socket/stream
//! you have (std.Io.net for TCP, std.crypto.tls.Client for TLS).

const std = @import("std");

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
    _,

    pub fn is_control(self: Opcode) bool {
        return @intFromEnum(self) & 0x8 != 0;
    }
};

pub const Frame = struct {
    fin: bool,
    opcode: Opcode,
    /// Payload AFTER unmasking if the frame was masked, owned by the caller.
    payload: []const u8,
};

/// Parse a single WebSocket frame from `buf`. Returns the frame and the
/// number of bytes consumed. If `buf` is incomplete, returns
/// `error.NeedMoreData`.
pub fn parse_frame(buf: []const u8, scratch: []u8) !struct { frame: Frame, consumed: usize } {
    if (buf.len < 2) return error.NeedMoreData;
    const b0 = buf[0];
    const b1 = buf[1];

    const fin = b0 & 0x80 != 0;
    const opcode: Opcode = @enumFromInt(@as(u4, @intCast(b0 & 0x0f)));
    const masked = b1 & 0x80 != 0;
    var payload_len: u64 = b1 & 0x7f;
    var pos: usize = 2;

    if (payload_len == 126) {
        if (buf.len < pos + 2) return error.NeedMoreData;
        payload_len = std.mem.readInt(u16, buf[pos..][0..2], .big);
        pos += 2;
    } else if (payload_len == 127) {
        if (buf.len < pos + 8) return error.NeedMoreData;
        payload_len = std.mem.readInt(u64, buf[pos..][0..8], .big);
        pos += 8;
    }

    var mask_key: [4]u8 = undefined;
    if (masked) {
        if (buf.len < pos + 4) return error.NeedMoreData;
        @memcpy(&mask_key, buf[pos..][0..4]);
        pos += 4;
    }

    if (buf.len < pos + payload_len) return error.NeedMoreData;
    if (scratch.len < payload_len) return error.ScratchTooSmall;

    const raw = buf[pos .. pos + @as(usize, @intCast(payload_len))];
    if (masked) {
        for (raw, 0..) |c, i| scratch[i] = c ^ mask_key[i % 4];
    } else if (scratch.ptr == buf.ptr) {
        // Caller used the same buffer for input and scratch — payload is
        // already at scratch[pos..pos+payload_len]. Use memmove to slide
        // it down to scratch[0..payload_len].
        std.mem.copyForwards(u8, scratch[0..raw.len], raw);
    } else {
        @memcpy(scratch[0..raw.len], raw);
    }

    return .{
        .frame = .{
            .fin = fin,
            .opcode = opcode,
            .payload = scratch[0..@as(usize, @intCast(payload_len))],
        },
        .consumed = pos + @as(usize, @intCast(payload_len)),
    };
}

/// Encode a frame. `mask_key` must be non-null for client→server frames.
/// Returns the slice of `out` that was written.
pub fn write_frame(
    out: []u8,
    fin: bool,
    opcode: Opcode,
    payload: []const u8,
    mask_key: ?[4]u8,
) ![]u8 {
    var pos: usize = 0;
    if (out.len < 2) return error.BufferTooSmall;

    var b0: u8 = @intFromEnum(opcode);
    if (fin) b0 |= 0x80;
    out[0] = b0;

    var b1: u8 = if (mask_key != null) 0x80 else 0;
    if (payload.len < 126) {
        b1 |= @intCast(payload.len);
        out[1] = b1;
        pos = 2;
    } else if (payload.len <= 0xffff) {
        b1 |= 126;
        out[1] = b1;
        if (out.len < 4) return error.BufferTooSmall;
        std.mem.writeInt(u16, out[2..4], @intCast(payload.len), .big);
        pos = 4;
    } else {
        b1 |= 127;
        out[1] = b1;
        if (out.len < 10) return error.BufferTooSmall;
        std.mem.writeInt(u64, out[2..10], payload.len, .big);
        pos = 10;
    }

    if (mask_key) |key| {
        if (out.len < pos + 4) return error.BufferTooSmall;
        @memcpy(out[pos..][0..4], &key);
        pos += 4;
        if (out.len < pos + payload.len) return error.BufferTooSmall;
        for (payload, 0..) |c, i| out[pos + i] = c ^ key[i % 4];
        pos += payload.len;
    } else {
        if (out.len < pos + payload.len) return error.BufferTooSmall;
        @memcpy(out[pos..][0..payload.len], payload);
        pos += payload.len;
    }
    return out[0..pos];
}

/// Build a Sec-WebSocket-Accept hash for a given client `Sec-WebSocket-Key`.
/// Used by both client (to validate the server's handshake response) and
/// server implementations.
pub fn compute_accept_key(client_key: []const u8, out: []u8) ![]u8 {
    const GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    var sha1 = std.crypto.hash.Sha1.init(.{});
    sha1.update(client_key);
    sha1.update(GUID);
    var digest: [20]u8 = undefined;
    sha1.final(&digest);
    const enc = std.base64.standard.Encoder;
    if (out.len < enc.calcSize(digest.len)) return error.BufferTooSmall;
    _ = enc.encode(out, &digest);
    return out[0..enc.calcSize(digest.len)];
}

test "encode + parse round trip (unmasked, short)" {
    var buf: [64]u8 = undefined;
    const payload = "hello";
    const written = try write_frame(&buf, true, .text, payload, null);

    var scratch: [64]u8 = undefined;
    const r = try parse_frame(written, &scratch);
    try std.testing.expect(r.frame.fin);
    try std.testing.expectEqual(Opcode.text, r.frame.opcode);
    try std.testing.expectEqualStrings(payload, r.frame.payload);
}

test "encode + parse round trip (masked, 16-bit length)" {
    var buf: [4096]u8 = undefined;
    var payload: [200]u8 = undefined;
    for (&payload, 0..) |*c, i| c.* = @intCast(i & 0xff);
    const key: [4]u8 = .{ 0xde, 0xad, 0xbe, 0xef };
    const written = try write_frame(&buf, true, .binary, &payload, key);

    var scratch: [4096]u8 = undefined;
    const r = try parse_frame(written, &scratch);
    try std.testing.expectEqual(Opcode.binary, r.frame.opcode);
    try std.testing.expectEqualSlices(u8, &payload, r.frame.payload);
}

test "compute_accept_key matches RFC 6455 example" {
    var buf: [32]u8 = undefined;
    const acc = try compute_accept_key("dGhlIHNhbXBsZSBub25jZQ==", &buf);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", acc);
}
