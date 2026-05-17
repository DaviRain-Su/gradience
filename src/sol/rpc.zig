//! Minimal Solana JSON-RPC client.
//!
//! Only the methods needed to send Phoenix orders end-to-end:
//!   - get_latest_blockhash
//!   - send_transaction       (base64-encoded payload)
//!   - simulate_transaction
//!   - get_account_info       (handy for debugging trader state)
//!
//! Reuses `http.Transport` so any TLS / pool / retry behavior added
//! there applies here too.

const std = @import("std");
const assert = std.debug.assert;
const http = @import("../http.zig");
const pubkey_mod = @import("pubkey.zig");
const transaction_mod = @import("transaction.zig");

const Allocator = std.mem.Allocator;
const Transport = http.Transport;
const Pubkey = pubkey_mod.Pubkey;
const Transaction = transaction_mod.Transaction;

pub const default_rpc_url = "https://api.mainnet-beta.solana.com";

pub const Commitment = enum {
    processed,
    confirmed,
    finalized,

    pub fn to_string(self: Commitment) []const u8 {
        return switch (self) {
            .processed => "processed",
            .confirmed => "confirmed",
            .finalized => "finalized",
        };
    }
};

pub const Client = struct {
    transport: Transport,
    allocator: Allocator,
    request_id: u64 = 0,

    pub fn init(
        allocator: Allocator,
        io: std.Io,
        rpc_url: []const u8,
    ) !Client {
        assert(rpc_url.len > 0);
        return .{
            .transport = try Transport.init(allocator, io, rpc_url),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Client) void {
        self.transport.deinit();
    }

    fn next_id(self: *Client) u64 {
        self.request_id += 1;
        assert(self.request_id > 0);
        return self.request_id;
    }

    /// Build the JSON-RPC body string. Caller owns the result.
    fn build_request(
        self: *Client,
        method: []const u8,
        params_json: []const u8,
    ) ![]u8 {
        assert(method.len > 0);
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        try buf.writer.print(
            \\{{"jsonrpc":"2.0","id":{d},"method":"{s}","params":{s}}}
        , .{ self.next_id(), method, params_json });
        return buf.toOwnedSlice();
    }

    /// Generic call: encode the request, POST it, return the `.result`
    /// subtree as a `std.json.Parsed(T)`.
    pub fn call(
        self: *Client,
        comptime T: type,
        method: []const u8,
        params_json: []const u8,
    ) !std.json.Parsed(T) {
        assert(method.len > 0);

        const body = try self.build_request(method, params_json);
        defer self.allocator.free(body);

        var response = try self.transport.send(.POST, "", .{ .json_body = body });
        defer response.deinit();

        return parse_envelope(T, self.allocator, response.body);
    }

    // ---------------- typed conveniences ----------------

    pub const Blockhash = struct {
        blockhash: []const u8,
        last_valid_block_height: u64,
    };

    /// `getLatestBlockhash` — handy for stamping a transaction.
    pub fn get_latest_blockhash(
        self: *Client,
        commitment: Commitment,
    ) !std.json.Parsed(Blockhash) {
        var params_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer params_buf.deinit();
        try params_buf.writer.print(
            \\[{{"commitment":"{s}"}}]
        , .{commitment.to_string()});

        const Wrapped = struct {
            context: std.json.Value,
            value: struct {
                blockhash: []const u8,
                lastValidBlockHeight: u64,
            },
        };
        var parsed = try self.call(Wrapped, "getLatestBlockhash", params_buf.written());
        defer parsed.deinit();

        const blockhash_b58 = parsed.value.value.blockhash;
        const last_valid = parsed.value.value.lastValidBlockHeight;
        return repack_blockhash(self.allocator, blockhash_b58, last_valid);
    }

    /// `sendTransaction` — submits a signed Transaction. Returns the tx
    /// signature as a base58 string.
    pub fn send_transaction(
        self: *Client,
        tx: Transaction,
    ) !std.json.Parsed([]const u8) {
        const b64 = try tx.to_base64(self.allocator);
        defer self.allocator.free(b64);
        assert(b64.len > 0);

        var params_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer params_buf.deinit();
        try params_buf.writer.print(
            \\["{s}",{{"encoding":"base64","skipPreflight":false}}]
        , .{b64});

        return self.call([]const u8, "sendTransaction", params_buf.written());
    }

    /// `simulateTransaction` — server-side dry run. We ask the server
    /// to skip signature verification and refresh the blockhash so
    /// stale-blockhash failures don't mask real instruction errors.
    pub fn simulate_transaction(
        self: *Client,
        tx: Transaction,
    ) !std.json.Parsed(std.json.Value) {
        const b64 = try tx.to_base64(self.allocator);
        defer self.allocator.free(b64);
        assert(b64.len > 0);

        var params_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer params_buf.deinit();
        try params_buf.writer.print(
            \\["{s}",{{"encoding":"base64","sigVerify":false,"replaceRecentBlockhash":true}}]
        , .{b64});

        return self.call(std.json.Value, "simulateTransaction", params_buf.written());
    }

    /// `getAccountInfo` — raw response with `{context, value}` shape.
    pub fn get_account_info(
        self: *Client,
        account: Pubkey,
        commitment: Commitment,
    ) !std.json.Parsed(std.json.Value) {
        var key_buf: [pubkey_mod.base58_bytes_max]u8 = undefined;
        const key_str = try account.to_base58(&key_buf);

        var params_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer params_buf.deinit();
        try params_buf.writer.print(
            \\["{s}",{{"encoding":"base64","commitment":"{s}"}}]
        , .{ key_str, commitment.to_string() });

        return self.call(std.json.Value, "getAccountInfo", params_buf.written());
    }
};

/// Parse the JSON-RPC envelope `{jsonrpc, id, result|error}` into a
/// `Parsed(T)` whose arena owns the `.result` subtree.
fn parse_envelope(
    comptime T: type,
    allocator: Allocator,
    body: []const u8,
) !std.json.Parsed(T) {
    assert(body.len > 0);
    const Envelope = struct {
        jsonrpc: ?[]const u8 = null,
        id: ?std.json.Value = null,
        result: ?T = null,
        @"error": ?std.json.Value = null,
    };
    var parsed = std.json.parseFromSlice(Envelope, allocator, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.JsonDecode;
    errdefer parsed.deinit();

    if (parsed.value.@"error") |_| {
        parsed.deinit();
        return error.RpcError;
    }
    if (parsed.value.result == null) {
        parsed.deinit();
        return error.RpcMissingResult;
    }
    return .{ .arena = parsed.arena, .value = parsed.value.result.? };
}

/// Repack the upstream `lastValidBlockHeight` into our snake_case
/// struct, copying `blockhash` into a fresh arena so the caller's
/// `Parsed.deinit()` cleans both up together.
fn repack_blockhash(
    allocator: Allocator,
    blockhash: []const u8,
    last_valid_block_height: u64,
) !std.json.Parsed(Client.Blockhash) {
    assert(blockhash.len > 0);
    const arena_ptr = try allocator.create(std.heap.ArenaAllocator);
    arena_ptr.* = .init(allocator);
    const a = arena_ptr.allocator();
    const owned: Client.Blockhash = .{
        .blockhash = try a.dupe(u8, blockhash),
        .last_valid_block_height = last_valid_block_height,
    };
    return .{ .arena = arena_ptr, .value = owned };
}
