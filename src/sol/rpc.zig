//! Minimal Solana JSON-RPC client.
//!
//! Only the methods needed to send Phoenix orders end-to-end:
//!   - getLatestBlockhash
//!   - sendTransaction (base64 encoding)
//!   - simulateTransaction
//!   - getAccountInfo (handy for debugging trader account state)
//!
//! Reuses the same `http.Transport` plumbing as the Phoenix HTTP client,
//! so any TLS/connection-pool/retry behavior added later applies here too.

const std = @import("std");
const http = @import("../http.zig");
const pubkey_mod = @import("pubkey.zig");
const transaction_mod = @import("transaction.zig");

const Allocator = std.mem.Allocator;
const Transport = http.Transport;
const Pubkey = pubkey_mod.Pubkey;
const Hash = pubkey_mod.Hash;
const Transaction = transaction_mod.Transaction;

pub const DEFAULT_RPC_URL = "https://api.mainnet-beta.solana.com";

pub const Commitment = enum {
    processed,
    confirmed,
    finalized,

    pub fn toString(self: Commitment) []const u8 {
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

    pub fn init(allocator: Allocator, io: std.Io, rpc_url: []const u8) !Client {
        return .{
            .transport = try Transport.init(allocator, io, rpc_url),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Client) void {
        self.transport.deinit();
    }

    fn nextId(self: *Client) u64 {
        self.request_id += 1;
        return self.request_id;
    }

    /// Build the JSON-RPC body string. Caller owns the result.
    fn buildRequest(
        self: *Client,
        method: []const u8,
        params_json: []const u8,
    ) ![]u8 {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        try buf.writer.print(
            \\{{"jsonrpc":"2.0","id":{d},"method":"{s}","params":{s}}}
        , .{ self.nextId(), method, params_json });
        return buf.toOwnedSlice();
    }

    /// Generic call: encode request, send POST, parse and return the
    /// `.result` subtree as a `std.json.Parsed(T)`.
    pub fn call(
        self: *Client,
        comptime T: type,
        method: []const u8,
        params_json: []const u8,
    ) !std.json.Parsed(T) {
        const body = try self.buildRequest(method, params_json);
        defer self.allocator.free(body);

        var response = try self.transport.send(.POST, "", .{ .json_body = body });
        defer response.deinit();

        // Parse {"jsonrpc":..,"id":..,"result":<T>}  OR  {"error":{...}}
        const Envelope = struct {
            jsonrpc: ?[]const u8 = null,
            id: ?std.json.Value = null,
            result: ?T = null,
            @"error": ?std.json.Value = null,
        };

        var parsed = std.json.parseFromSlice(Envelope, self.allocator, response.body, .{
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

        // Repack: hand back a Parsed(T) whose arena owns the result subtree.
        return .{
            .arena = parsed.arena,
            .value = parsed.value.result.?,
        };
    }

    // ---------------- typed conveniences ----------------

    pub const Blockhash = struct {
        blockhash: []const u8,
        last_valid_block_height: u64,
    };

    /// `getLatestBlockhash` — handy for stamping a transaction.
    pub fn getLatestBlockhash(
        self: *Client,
        commitment: Commitment,
    ) !std.json.Parsed(Blockhash) {
        var params_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer params_buf.deinit();
        try params_buf.writer.print(
            \\[{{"commitment":"{s}"}}]
        , .{commitment.toString()});

        const Wrapped = struct {
            context: std.json.Value,
            value: struct {
                blockhash: []const u8,
                lastValidBlockHeight: u64,
            },
        };
        var parsed = try self.call(Wrapped, "getLatestBlockhash", params_buf.written());
        defer parsed.deinit();

        // Repack into our nicer struct (snake_case + slice copy).
        const arena_ptr = try self.allocator.create(std.heap.ArenaAllocator);
        arena_ptr.* = .init(self.allocator);
        const a = arena_ptr.allocator();
        const owned: Blockhash = .{
            .blockhash = try a.dupe(u8, parsed.value.value.blockhash),
            .last_valid_block_height = parsed.value.value.lastValidBlockHeight,
        };
        return .{ .arena = arena_ptr, .value = owned };
    }

    /// `sendTransaction` — submits a signed Transaction. Returns the tx
    /// signature as a base58 string.
    pub fn sendTransaction(
        self: *Client,
        tx: Transaction,
    ) !std.json.Parsed([]const u8) {
        const b64 = try tx.to_base64(self.allocator);
        defer self.allocator.free(b64);

        var params_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer params_buf.deinit();
        try params_buf.writer.print(
            \\["{s}",{{"encoding":"base64","skipPreflight":false}}]
        , .{b64});

        return self.call([]const u8, "sendTransaction", params_buf.written());
    }

    /// `simulateTransaction` — returns the raw simulation response. Useful
    /// for catching errors before paying for blockspace. We ask the server
    /// to (a) skip signature verification and (b) refresh the blockhash, so
    /// stale-blockhash failures don't mask real instruction errors.
    pub fn simulateTransaction(
        self: *Client,
        tx: Transaction,
    ) !std.json.Parsed(std.json.Value) {
        const b64 = try tx.to_base64(self.allocator);
        defer self.allocator.free(b64);

        var params_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer params_buf.deinit();
        try params_buf.writer.print(
            \\["{s}",{{"encoding":"base64","sigVerify":false,"replaceRecentBlockhash":true}}]
        , .{b64});

        return self.call(std.json.Value, "simulateTransaction", params_buf.written());
    }

    /// `getAccountInfo` — raw response with `{context, value}` shape.
    pub fn getAccountInfo(
        self: *Client,
        account: Pubkey,
        commitment: Commitment,
    ) !std.json.Parsed(std.json.Value) {
        var key_buf: [64]u8 = undefined;
        const key_str = try account.to_base58(&key_buf);

        var params_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer params_buf.deinit();
        try params_buf.writer.print(
            \\["{s}",{{"encoding":"base64","commitment":"{s}"}}]
        , .{ key_str, commitment.toString() });

        return self.call(std.json.Value, "getAccountInfo", params_buf.written());
    }
};
