//! WebSocket support for the SDK.
//!
//! What is here today:
//!   - `frame`: RFC 6455 frame encoder/decoder + masking + Accept-Key.
//!
//! What is NOT yet here:
//!   - TLS handshake (wss://) — std.crypto.tls.Client wiring.
//!   - HTTP/1.1 Upgrade handshake driver.
//!   - High-level subscriber for Phoenix message channels (l2book, fills).
//!
//! The frame layer is reusable across any byte stream you can read/write,
//! so a follow-up can plug it into a TLS connection without touching this
//! module.

const std = @import("std");

pub const frame = @import("ws/frame.zig");
pub const client = @import("ws/client.zig");
pub const alpn_injector = @import("ws/alpn_injector.zig");
pub const tls_proxy = @import("ws/tls_proxy.zig");

pub const connect = client.connect;
pub const Connection = client.Connection;
pub const ConnectOptions = client.ConnectOptions;
pub const Url = client.Url;
pub const CaMode = client.CaMode;

test {
    std.testing.refAllDecls(@This());
    _ = frame;
    _ = client;
    _ = alpn_injector;
    _ = tls_proxy;
}
