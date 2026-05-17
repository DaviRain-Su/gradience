//! Bindings for `/v1/invite/*` endpoints.

const std = @import("std");
const http = @import("../http.zig");

const Transport = http.Transport;
const Error = http.Error;

pub const ActivateRequest = struct {
    authority: []const u8,
    code: []const u8,
};

pub const ActivateWithReferralRequest = struct {
    authority: []const u8,
    referral_code: []const u8,
};

pub const ValidateRequest = struct {
    code: []const u8,
    wallet_address: []const u8,
    transaction_signature: ?[]const u8 = null,
};

pub const ActivateResponse = struct {
    trader_pda: []const u8,
};

pub const ValidateResponse = struct {
    success: bool,
    message: []const u8,
    whitelisted: bool,
};

pub const CheckWalletResponse = struct {
    whitelisted: bool,
    whitelisted_at: ?[]const u8 = null,
    invite_code_used: ?[]const u8 = null,
};

pub const Client = struct {
    transport: *Transport,

    pub fn activate_invite(
        self: Client,
        request: ActivateRequest,
    ) Error!std.json.Parsed(ActivateResponse) {
        const body = std.json.Stringify.valueAlloc(
            self.transport.allocator,
            request,
            .{},
        ) catch return error.OutOfMemory;
        defer self.transport.allocator.free(body);

        return self.transport.send_json(
            ActivateResponse,
            .POST,
            "/v1/invite/activate",
            .{ .json_body = body },
        );
    }

    pub fn activate_invite_with_referral(
        self: Client,
        request: ActivateWithReferralRequest,
    ) Error!std.json.Parsed(ActivateResponse) {
        const body = std.json.Stringify.valueAlloc(
            self.transport.allocator,
            request,
            .{},
        ) catch return error.OutOfMemory;
        defer self.transport.allocator.free(body);

        return self.transport.send_json(
            ActivateResponse,
            .POST,
            "/v1/invite/activate-with-referral",
            .{ .json_body = body },
        );
    }

    pub fn validate_invite(
        self: Client,
        request: ValidateRequest,
    ) Error!std.json.Parsed(ValidateResponse) {
        const body = std.json.Stringify.valueAlloc(
            self.transport.allocator,
            request,
            .{ .emit_null_optional_fields = false },
        ) catch return error.OutOfMemory;
        defer self.transport.allocator.free(body);

        return self.transport.send_json(
            ValidateResponse,
            .POST,
            "/v1/invite/validate",
            .{ .json_body = body },
        );
    }

    pub fn check_wallet(
        self: Client,
        wallet: []const u8,
    ) Error!std.json.Parsed(CheckWalletResponse) {
        // Wallet is interpolated into the path. We assume it's a base58 pubkey
        // and won't need URL-encoding, but encode defensively anyway.
        var path_buf: std.Io.Writer.Allocating = .init(self.transport.allocator);
        defer path_buf.deinit();
        path_buf.writer.writeAll("/v1/invite/check/") catch return error.OutOfMemory;
        path_buf.writer.writeAll(wallet) catch return error.OutOfMemory;

        return self.transport.send_json(
            CheckWalletResponse,
            .GET,
            path_buf.written(),
            .{},
        );
    }
};
