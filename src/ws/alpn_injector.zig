//! ALPN 注入 Writer.
//!
//! ## 历史 (DO NOT USE)
//!
//! 这里曾经尝试用 Writer 装饰器在 TLS Client 输出的 ClientHello 末尾
//! 注入 ALPN 扩展。结果：TLS 握手 server 端能进展到 ServerHello，但
//! **客户端 MAC 校验失败**(`TlsBadRecordMac`)。原因是 TLS 1.3 的
//! handshake transcript hash 把客户端发出的 ClientHello 字节作为输入；
//! stdlib 内部计算 hash 用的是「没 ALPN」版本，服务器算 hash 用的是
//! 「有 ALPN」版本（即我们注入后的），两边 finished MAC 不一致。
//!
//! 这是 TLS 1.3 的反 MITM 设计 — 任何外部 wrapper 都改不了 transcript。
//! 唯一可行方案：在 stdlib `tls.Client.init` 内部增加 ALPN，让 ClientHello
//! 字节本身就含 ALPN。见 `tls_vendored/Client.zig` (TODO)。
//!
//! 本文件保留只作为参考实现，build 系统不再链入它，导出仅留下
//! `ALPN_HTTP_1_1_EXT` 字节常量。

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// 默认 ALPN 协议字节串："http/1.1" 长度前缀编码后的 `protocol_name_list`
/// 字段内容。
const ALPN_HTTP_1_1: []const u8 = &[_]u8{ 0x08, 'h', 't', 't', 'p', '/', '1', '.', '1' };

/// 构造完整的 ALPN extension 字节：
///   uint16 extension_type = 0x0010
///   uint16 extension_length
///   uint16 protocol_name_list_length
///   protocol_name_list bytes (each: u8 len + bytes)
fn buildAlpnExt(comptime list: []const u8) [list.len + 6]u8 {
    var out: [list.len + 6]u8 = undefined;
    std.mem.writeInt(u16, out[0..2], 0x0010, .big); // extension_type
    std.mem.writeInt(u16, out[2..4], @intCast(list.len + 2), .big); // ext payload len
    std.mem.writeInt(u16, out[4..6], @intCast(list.len), .big); // proto list len
    @memcpy(out[6..], list);
    return out;
}

pub const ALPN_HTTP_1_1_EXT: [ALPN_HTTP_1_1.len + 6]u8 = buildAlpnExt(ALPN_HTTP_1_1);

pub const Injector = struct {
    allocator: Allocator,
    inner: *Writer,
    /// 内部 buffer — Writer interface 要求一块连续 buffer 给上层做累积。
    /// 32 KiB 足够装下任何 ClientHello。
    buf: [32 * 1024]u8 = undefined,
    interface: Writer,
    done: bool = false, // true 之后所有写入原样透传
    alpn_ext: []const u8,

    pub fn init(allocator: Allocator, inner: *Writer) Injector {
        return .{
            .allocator = allocator,
            .inner = inner,
            .alpn_ext = &ALPN_HTTP_1_1_EXT,
            .interface = .{
                .vtable = &.{
                    .drain = drain,
                    .sendFile = Writer.unimplementedSendFile,
                },
                .buffer = &.{}, // 在 init() 之后被调用方替换；见下面的注释
            },
        };
    }

    /// 用 buf 字段建立 interface.buffer 的指针。必须在 inject 实例放到
    /// stable 内存位置之后调用（heap 上 ok，stack 上 ok 只要不 move）。
    pub fn bind_buffer(self: *Injector) void {
        self.interface.buffer = &self.buf;
    }

    fn drain(io_w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *Injector = @alignCast(@fieldParentPtr("interface", io_w));

        if (self.done) {
            // 透传模式。先把 io_w 自己 buffer 里的 (来自 writeVecAll 等
            // 操作的) buffered 字节 forward 出去，然后顺序处理 data 各段
            // 并按 splat 重复最后一段。
            const buffered = io_w.buffered();
            if (buffered.len > 0) {
                try self.inner.writeAll(buffered);
                io_w.end = 0;
            }
            var written_new: usize = 0;
            for (data, 0..) |chunk, i| {
                const repeats: usize = if (i + 1 == data.len) splat else 1;
                var k: usize = 0;
                while (k < repeats) : (k += 1) {
                    try self.inner.writeAll(chunk);
                    written_new += chunk.len;
                }
            }
            // 同样要 flush 透传 — 上层 output.flush() 不会下沉到 inner。
            try self.inner.flush();
            return written_new;
        }

        // ClientHello 阶段。io_w.buffer 就是 self.buf — io_w.end 之前的
        // 字节是 stdlib 已经 buffered 写进来的。我们要做的是把 data 各
        // chunk **追加**到 buf 末尾、更新 end，然后看能不能 inject。
        var pos: usize = io_w.end;
        var new_bytes: usize = 0;
        for (data, 0..) |chunk, i| {
            const repeats: usize = if (i + 1 == data.len) splat else 1;
            var r: usize = 0;
            while (r < repeats) : (r += 1) {
                if (pos + chunk.len > self.buf.len) return error.WriteFailed;
                @memcpy(self.buf[pos..][0..chunk.len], chunk);
                pos += chunk.len;
                new_bytes += chunk.len;
            }
        }
        io_w.end = pos;

        if (try self.try_inject(pos)) {
            self.done = true;
            io_w.end = 0; // 已全部写出 inner，清空 buffer
        }
        // drain 返回值是 data 这边新写入字节数；buffered 部分由 w.end 反映。
        return new_bytes;
    }

    /// 如果 self.buf[0..have] 含一个完整的 ClientHello TLS record，
    /// 注入 ALPN 后写出到 inner，并清空 buffer，返回 true。
    /// 如果数据还不够（部分 ClientHello），返回 false（等待更多写入）。
    fn try_inject(self: *Injector, have: usize) Writer.Error!bool {
        if (have < 5) return false; // TLS record header 5 字节
        if (self.buf[0] != 0x16) {
            // 不是 handshake record — 不该出现在第一次写入，但保守地原样透传。
            try self.inner.writeAll(self.buf[0..have]);
            return true;
        }
        const record_len = std.mem.readInt(u16, self.buf[3..5], .big);
        const record_total = 5 + @as(usize, record_len);
        if (have < record_total) return false; // record 还不完整

        // 检查 handshake message: byte 5 = handshake_type, 应该是 0x01 (ClientHello)
        if (have < 5 + 4) return false;
        if (self.buf[5] != 0x01) {
            try self.inner.writeAll(self.buf[0..have]);
            return true;
        }
        const msg_len_bytes = self.buf[6..9];
        const msg_len: u32 =
            (@as(u32, msg_len_bytes[0]) << 16) |
            (@as(u32, msg_len_bytes[1]) << 8) |
            @as(u32, msg_len_bytes[2]);
        if (5 + 4 + msg_len > record_total) return false;

        // 找 extensions block 起始偏移。
        // ClientHello body 从 self.buf[9] 开始：
        //   2 bytes: legacy_version
        //   32 bytes: random
        //   1 byte: session_id_len + session_id
        //   2 bytes: cipher_suites_len + cipher_suites
        //   1 byte: compression_methods_len + compression_methods
        //   2 bytes: extensions_len + extensions
        var p: usize = 9 + 2 + 32; // 跳过 legacy_version + random
        if (p >= have) return error.WriteFailed;
        const session_id_len = self.buf[p];
        p += 1 + session_id_len;
        if (p + 2 > have) return error.WriteFailed;
        const cipher_suites_len = std.mem.readInt(u16, self.buf[p..][0..2], .big);
        p += 2 + cipher_suites_len;
        if (p + 1 > have) return error.WriteFailed;
        const compression_methods_len = self.buf[p];
        p += 1 + compression_methods_len;
        if (p + 2 > have) return error.WriteFailed;
        const extensions_len_off = p;
        const extensions_len = std.mem.readInt(u16, self.buf[p..][0..2], .big);
        const extensions_start = p + 2;
        const extensions_end = extensions_start + extensions_len;
        if (extensions_end != record_total) {
            // 多余 trailing 字节 — 异常情况，原样发。
            try self.inner.writeAll(self.buf[0..have]);
            return true;
        }

        // 注入：在 extensions_end 处插入 alpn_ext。这意味着所有后续字节都
        // 没有 — extensions 本来就在 ClientHello 末尾。我们只需要：
        //   1) 把三个长度字段都增加 alpn_ext.len
        //   2) 在 extensions_end 处 append alpn_ext
        const delta: u16 = @intCast(self.alpn_ext.len);
        // 修 extensions_len
        std.mem.writeInt(u16, self.buf[extensions_len_off..][0..2], extensions_len + delta, .big);
        // 修 handshake message length (3 字节)
        const new_msg_len = msg_len + delta;
        self.buf[6] = @intCast((new_msg_len >> 16) & 0xff);
        self.buf[7] = @intCast((new_msg_len >> 8) & 0xff);
        self.buf[8] = @intCast(new_msg_len & 0xff);
        // 修 TLS record length
        std.mem.writeInt(u16, self.buf[3..5][0..2], record_len + delta, .big);

        // 写出修正后的 ClientHello + ALPN extension。
        try self.inner.writeAll(self.buf[0..extensions_end]);
        try self.inner.writeAll(self.alpn_ext);

        // 如果 record_total 之后还有多余字节（after-record data），也透传。
        if (have > record_total) {
            try self.inner.writeAll(self.buf[record_total..have]);
        }
        // stdlib 的 output.flush() 只会 drain 我们这一层；inner TCP writer
        // 的 buffer 还没 push 到 socket。这里显式 flush，让 ClientHello
        // 真正发到服务器。
        try self.inner.flush();
        return true;
    }
};

test "ALPN extension bytes for http/1.1" {
    // 期待：00 10 00 0b 00 09 08 'h' 't' 't' 'p' '/' '1' '.' '1' = 15 字节
    try std.testing.expectEqual(@as(usize, 15), ALPN_HTTP_1_1_EXT.len);
    try std.testing.expectEqual(@as(u8, 0x00), ALPN_HTTP_1_1_EXT[0]);
    try std.testing.expectEqual(@as(u8, 0x10), ALPN_HTTP_1_1_EXT[1]);
    try std.testing.expectEqual(@as(u8, 0x00), ALPN_HTTP_1_1_EXT[2]);
    try std.testing.expectEqual(@as(u8, 0x0b), ALPN_HTTP_1_1_EXT[3]);
    try std.testing.expectEqual(@as(u8, 0x00), ALPN_HTTP_1_1_EXT[4]);
    try std.testing.expectEqual(@as(u8, 0x09), ALPN_HTTP_1_1_EXT[5]);
    try std.testing.expectEqual(@as(u8, 0x08), ALPN_HTTP_1_1_EXT[6]);
    try std.testing.expectEqualStrings("http/1.1", ALPN_HTTP_1_1_EXT[7..]);
}
