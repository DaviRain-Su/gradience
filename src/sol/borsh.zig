//! Minimal Borsh encoder helpers — just enough for Phoenix instruction data.
//!
//! Borsh wire format:
//!   - Integers: little-endian, fixed width.
//!   - bool: 0x00 or 0x01.
//!   - Option<T>: 0x00 (none) or 0x01 followed by T.
//!   - Fixed arrays: raw concatenation, no length prefix.
//!   - Slices / Vec<T>: u32 LE length + items.
//!
//! We expose a thin Writer that appends to an `ArrayList(u8)`.

const std = @import("std");

pub const Writer = struct {
    list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,

    pub fn writeU8(self: *Writer, v: u8) !void {
        try self.list.append(self.allocator, v);
    }

    pub fn writeU16Le(self: *Writer, v: u16) !void {
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, v, .little);
        try self.list.appendSlice(self.allocator, &buf);
    }

    pub fn writeU32Le(self: *Writer, v: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, v, .little);
        try self.list.appendSlice(self.allocator, &buf);
    }

    pub fn writeU64Le(self: *Writer, v: u64) !void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, v, .little);
        try self.list.appendSlice(self.allocator, &buf);
    }

    pub fn writeI64Le(self: *Writer, v: i64) !void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(i64, &buf, v, .little);
        try self.list.appendSlice(self.allocator, &buf);
    }

    pub fn writeBool(self: *Writer, v: bool) !void {
        try self.writeU8(if (v) 1 else 0);
    }

    pub fn writeBytes(self: *Writer, bytes: []const u8) !void {
        try self.list.appendSlice(self.allocator, bytes);
    }

    pub fn writeOptionPresent(self: *Writer) !void {
        try self.writeU8(1);
    }

    pub fn writeOptionAbsent(self: *Writer) !void {
        try self.writeU8(0);
    }
};

pub fn writer(list: *std.ArrayList(u8), allocator: std.mem.Allocator) Writer {
    return .{ .list = list, .allocator = allocator };
}

test "borsh primitives" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    var w = writer(&list, std.testing.allocator);

    try w.writeU8(0xab);
    try w.writeU16Le(0xbeef);
    try w.writeU32Le(0xdeadbeef);
    try w.writeU64Le(0x0123456789abcdef);
    try w.writeBool(true);
    try w.writeBytes(&.{ 0x11, 0x22 });

    try std.testing.expectEqualSlices(u8, &.{
        0xab,
        0xef, 0xbe,
        0xef, 0xbe, 0xad, 0xde,
        0xef, 0xcd, 0xab, 0x89, 0x67, 0x45, 0x23, 0x01,
        0x01,
        0x11, 0x22,
    }, list.items);
}
