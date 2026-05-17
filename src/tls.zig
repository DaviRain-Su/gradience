//! Vendored TLS client namespace mirroring `std.crypto.tls`. Use
//! `tls.Client` exactly like `std.crypto.tls.Client` — but with one
//! addition: `Client.Options.application_layer_protocols`. See
//! `tls/Client.zig` for the rationale.

const std = @import("std");

pub const Client = @import("tls/Client.zig");

// Re-export commonly used items from stdlib's tls namespace, so callers
// don't need a separate `std.crypto.tls` import alongside this.
pub const max_ciphertext_record_len = std.crypto.tls.max_ciphertext_record_len;
pub const Alert = std.crypto.tls.Alert;
