//! Minimal Borsh encoder helpers — just enough for Phoenix instruction data.
//!
//! Borsh wire format:
//!   - Integers: little-endian, fixed width.
//!   - bool: 0x00 or 0x01.
//!   - Option<T>: 0x00 (none) or 0x01 followed by T.
//!   - Fixed arrays: raw concatenation, no length prefix.
//!   - Slices / Vec<T>: u32 LE length + items.
//!
//! Why a thin `Writer` over an `ArrayList(u8)` and not a direct
//! `std.Io.Writer`: instruction payloads are tiny (≤ a few hundred bytes)
//! and built up in scattered short calls. Growable byte list keeps the
//! API trivial and stays allocation-free in practice for the sizes we
//! emit (Phoenix instructions max out around 400 bytes).

const std = @import("std");
const assert = std.debug.assert;

pub const Writer = struct {
    list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,

    pub fn write_u8(self: *Writer, value: u8) !void {
        try self.list.append(self.allocator, value);
    }

    pub fn write_u16_le(self: *Writer, value: u16) !void {
        var buf: [@sizeOf(u16)]u8 = undefined;
        std.mem.writeInt(u16, &buf, value, .little);
        try self.list.appendSlice(self.allocator, &buf);
    }

    pub fn write_u32_le(self: *Writer, value: u32) !void {
        var buf: [@sizeOf(u32)]u8 = undefined;
        std.mem.writeInt(u32, &buf, value, .little);
        try self.list.appendSlice(self.allocator, &buf);
    }

    pub fn write_u64_le(self: *Writer, value: u64) !void {
        var buf: [@sizeOf(u64)]u8 = undefined;
        std.mem.writeInt(u64, &buf, value, .little);
        try self.list.appendSlice(self.allocator, &buf);
    }

    pub fn write_i64_le(self: *Writer, value: i64) !void {
        var buf: [@sizeOf(i64)]u8 = undefined;
        std.mem.writeInt(i64, &buf, value, .little);
        try self.list.appendSlice(self.allocator, &buf);
    }

    pub fn write_bool(self: *Writer, value: bool) !void {
        try self.write_u8(if (value) 1 else 0);
    }

    pub fn write_bytes(self: *Writer, bytes: []const u8) !void {
        // Sanity-check that the writer hasn't been mis-wired (e.g. a stale
        // pointer from a moved ArrayList). Capacity may be 0 if we have
        // never appended — that's fine, just makes sure items.len is sane.
        assert(bytes.len <= self.list.capacity or self.list.capacity == 0);
        try self.list.appendSlice(self.allocator, bytes);
    }

    pub fn write_option_present(self: *Writer) !void {
        try self.write_u8(1);
    }

    pub fn write_option_absent(self: *Writer) !void {
        try self.write_u8(0);
    }
};

pub fn writer(list: *std.ArrayList(u8), allocator: std.mem.Allocator) Writer {
    return .{ .list = list, .allocator = allocator };
}

test "borsh primitives" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    var w = writer(&list, std.testing.allocator);

    try w.write_u8(0xab);
    try w.write_u16_le(0xbeef);
    try w.write_u32_le(0xdeadbeef);
    try w.write_u64_le(0x0123456789abcdef);
    try w.write_bool(true);
    try w.write_bytes(&.{ 0x11, 0x22 });

    try std.testing.expectEqualSlices(u8, &.{
        0xab,
        0xef,
        0xbe,
        0xef,
        0xbe,
        0xad,
        0xde,
        0xef,
        0xcd,
        0xab,
        0x89,
        0x67,
        0x45,
        0x23,
        0x01,
        0x01,
        0x11,
        0x22,
    }, list.items);
}

test "option tags" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    var w = writer(&list, std.testing.allocator);

    try w.write_option_absent();
    try w.write_option_present();
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x01 }, list.items);
}

test "i64 round-trips negatives correctly" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    var w = writer(&list, std.testing.allocator);

    try w.write_i64_le(-1);
    // -1 as i64 LE = 0xff repeated 8 times.
    const expected: [8]u8 = @splat(0xff);
    try std.testing.expectEqualSlices(u8, &expected, list.items);
}
