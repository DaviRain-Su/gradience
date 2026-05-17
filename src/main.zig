//! Example CLI for the Rise / Phoenix Zig SDK.
//!
//! Usage:
//!   gradience_bot                       # fetches exchange status + SOL-PERP book
//!   gradience_bot orderbook SYMBOL      # L2 book for a symbol
//!   gradience_bot exchange              # raw exchange snapshot

const std = @import("std");
const Io = std.Io;
const rise = @import("gradience_bot");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    var stdout_buf: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout = &stdout_file_writer.interface;
    defer stdout.flush() catch {};

    const args = try init.minimal.args.toSlice(arena);
    const command = if (args.len > 1) args[1] else "default";
    const arg = if (args.len > 2) args[2] else "SOL-PERP";

    var client: rise.PhoenixHttpClient = try .init(gpa, io, .{});
    defer client.deinit();

    try stdout.print("Phoenix API: {s}\n", .{client.transport.base_url});

    if (std.mem.eql(u8, command, "orderbook")) {
        try print_orderbook(&client, stdout, arg);
    } else if (std.mem.eql(u8, command, "exchange")) {
        try print_json(&client, stdout, "exchange snapshot", .exchange_snapshot, null);
    } else if (std.mem.eql(u8, command, "market")) {
        try print_json(&client, stdout, "market", .market, arg);
    } else if (std.mem.eql(u8, command, "trader")) {
        try print_json(&client, stdout, "trader state", .trader, arg);
    } else if (std.mem.eql(u8, command, "blockhash")) {
        try print_blockhash(gpa, io, stdout);
    } else if (std.mem.eql(u8, command, "register-dry")) {
        try register_trader_dry_run(gpa, io, stdout);
    } else if (std.mem.eql(u8, command, "limit-dry")) {
        try place_limit_dry_run(gpa, io, stdout, arg);
    } else if (std.mem.eql(u8, command, "simulate-limit")) {
        try simulate_place_limit(gpa, io, stdout, arg);
    } else if (std.mem.eql(u8, command, "simulate-register")) {
        try simulate_register(gpa, io, stdout);
    } else if (std.mem.eql(u8, command, "https-test")) {
        try https_test(gpa, io, stdout);
    } else if (std.mem.eql(u8, command, "ws")) {
        try ws_demo(gpa, io, stdout, arg);
    } else {
        try stdout.writeAll("\n== exchange status ==\n");
        try print_json(&client, stdout, "exchange status", .exchange_status, null);
        try stdout.writeAll("\n== SOL-PERP book ==\n");
        try print_orderbook(&client, stdout, "SOL-PERP");
    }
}

const Cmd = enum { exchange_snapshot, exchange_status, market, trader };

fn print_json(
    client: *rise.PhoenixHttpClient,
    stdout: *Io.Writer,
    label: []const u8,
    cmd: Cmd,
    arg: ?[]const u8,
) !void {
    var parsed = switch (cmd) {
        .exchange_snapshot => client.exchanges().get_snapshot(),
        .exchange_status => client.exchanges().get_status(),
        .market => client.markets_api().get_market(arg.?),
        .trader => client.traders_api().get_trader_state_snapshot(arg.?, null),
    } catch |err| {
        try print_error(client, stdout, label, err);
        return;
    };
    defer parsed.deinit();

    try stdout.print("{s}: ", .{label});
    try std.json.Stringify.value(parsed.value, .{ .whitespace = .indent_2 }, stdout);
    try stdout.writeByte('\n');
}

fn print_orderbook(
    client: *rise.PhoenixHttpClient,
    stdout: *Io.Writer,
    symbol: []const u8,
) !void {
    var parsed = client.orderbooks().get_orderbook(symbol, .{}) catch |err| {
        try print_error(client, stdout, "orderbook", err);
        return;
    };
    defer parsed.deinit();
    const ob = parsed.value;

    try stdout.print(
        "symbol={s} slot={d} mid={?d} bids={d} asks={d}\n",
        .{ ob.symbol, ob.slot, ob.mid, ob.bids.len, ob.asks.len },
    );

    const max_levels: usize = @min(5, @min(ob.bids.len, ob.asks.len));
    try stdout.writeAll("  bid (px x sz)            |  ask (px x sz)\n");
    for (0..max_levels) |i| {
        try stdout.print(
            "  {d:>10.4} x {d:<10.4} |  {d:>10.4} x {d:<10.4}\n",
            .{ ob.bids[i][0], ob.bids[i][1], ob.asks[i][0], ob.asks[i][1] },
        );
    }
}

fn print_error(
    client: *rise.PhoenixHttpClient,
    stdout: *Io.Writer,
    label: []const u8,
    err: anyerror,
) !void {
    try stdout.print("[{s}] error: {s}\n", .{ label, @errorName(err) });
    if (client.last_error()) |srv| {
        try stdout.print(
            "  status={d} code={?s} message={?s}\n",
            .{ srv.status, srv.code, srv.message },
        );
        if (srv.body.len > 0 and srv.body.len < 512) {
            try stdout.print("  body: {s}\n", .{srv.body});
        }
    }
}

/// 对照测试：用 std.http.Client 对 Phoenix WS 端点做 HTTP/1.1 Upgrade GET，
/// 看 stdlib 自己能不能成功握手。如果也失败 → ALPN 缺失等 stdlib 限制；
/// 如果成功 → 我们 ws/client.zig 还有 bug。
fn https_test(gpa: std.mem.Allocator, io: Io, stdout: *Io.Writer) !void {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    const result = client.fetch(.{
        .location = .{ .url = "https://perp-api.phoenix.trade/exchange/status" },
        .method = .GET,
        .response_writer = &body.writer,
        .extra_headers = &.{},
    }) catch |err| {
        try stdout.print("https-test fetch error: {s}\n", .{@errorName(err)});
        return;
    };
    try stdout.print("https-test status: {d}, body bytes: {d}\n", .{
        @intFromEnum(result.status), body.written().len,
    });
    if (body.written().len < 500) {
        try stdout.print("body: {s}\n", .{body.written()});
    }
}

/// 用 Solana `simulateTransaction` 验证 PlaceLimitOrder 的字节布局。
/// 用 Phoenix `globalConfig`（链上确定存在的账户）当 payer，配合
/// `sigVerify:false`，跳过账户存在性 / fee / 签名校验，让模拟器真正
/// 走进 Phoenix 程序。program logs 会告诉我们字节是否被正确解析。
fn simulate_place_limit(
    gpa: std.mem.Allocator,
    io: Io,
    stdout: *Io.Writer,
    symbol: []const u8,
) !void {
    const sol = rise.sol;
    const phoenix = rise.phoenix;

    var client: rise.PhoenixHttpClient = try .init(gpa, io, .{});
    defer client.deinit();
    var snap = try client.exchanges().get_snapshot_typed();
    defer snap.deinit();

    const scale = try phoenix.snapshot.market_scale_for(snap.value, symbol);
    const price_ticks = phoenix.math.price_usd_to_ticks(80.00, scale);
    const lots = phoenix.math.base_units_to_lots(0.25, scale);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const kp: sol.Keypair = .generate(io);

    // 用 currentAuthorities.rootAuthority 当占位 payer/trader —— 它是普通
    // wallet 不是 PDA、必定有余额、Solana 不会因为 PDA-as-payer 拒绝。
    // 真签名由 dummy 全零代替（sigVerify:false 时合法）。
    const root_authority_b58 = snap.value.exchange.currentAuthorities.rootAuthority;
    const placeholder = try sol.Pubkey.from_base58(root_authority_b58);

    const market_accs = try phoenix.snapshot.market_action_accounts_for(
        arena.allocator(),
        snap.value,
        symbol,
        placeholder,
        placeholder,
    );
    const ix = try phoenix.ixs.place_limit_order(gpa, market_accs, .{
        .side = .bid,
        .price_in_ticks = price_ticks,
        .num_base_lots = lots,
    });
    defer phoenix.ixs.free_instruction(gpa, ix);

    const payer = placeholder;
    _ = kp;

    var rpc = try sol.rpc.Client.init(gpa, io, sol.rpc.default_rpc_url);
    defer rpc.deinit();
    var bh = try rpc.get_latest_blockhash(.confirmed);
    defer bh.deinit();
    const blockhash = try sol.Hash.from_base58(bh.value.blockhash);

    var msg = try sol.compile_message(gpa, payer, &.{ix}, blockhash);
    defer msg.deinit();
    var tx = try sol.dummy_sign_transaction(gpa, msg);
    defer tx.deinit();

    try stdout.print(
        \\=== simulate PlaceLimitOrder ({s} @ $80 × 0.25) ===
        \\payer (placeholder): rootAuthority (real wallet, dummy-signed)
        \\price_in_ticks={d} num_base_lots={d}
        \\
    , .{ symbol, price_ticks, lots });

    var sim = rpc.simulate_transaction(tx) catch |err| {
        try stdout.print("simulate error: {s}\n", .{@errorName(err)});
        if (client.last_error()) |le| {
            try stdout.print("  last server err: code={?s} msg={?s}\n", .{ le.code, le.message });
        }
        return;
    };
    defer sim.deinit();

    try print_sim_result(stdout, sim.value);
}

/// Same idea but for RegisterTrader. Easier to interpret because the account
/// list is smaller (no orderbook/spline) so the program reaches further into
/// validation before bailing.
fn simulate_register(gpa: std.mem.Allocator, io: Io, stdout: *Io.Writer) !void {
    const sol = rise.sol;
    const phoenix = rise.phoenix;

    var client: rise.PhoenixHttpClient = try .init(gpa, io, .{});
    defer client.deinit();
    var snap = try client.exchanges().get_snapshot_typed();
    defer snap.deinit();
    const payer = try sol.Pubkey.from_base58(snap.value.exchange.currentAuthorities.rootAuthority);

    var rpc = try sol.rpc.Client.init(gpa, io, sol.rpc.default_rpc_url);
    defer rpc.deinit();
    var bh = try rpc.get_latest_blockhash(.confirmed);
    defer bh.deinit();
    const blockhash = try sol.Hash.from_base58(bh.value.blockhash);

    const ix = try phoenix.ixs.register_trader(gpa, .{
        .payer = payer,
        .trader = payer,
        .trader_account = payer,
        .max_positions = 128,
        .trader_pda_index = 0,
        .subaccount_index = 0,
    });
    defer phoenix.ixs.free_instruction(gpa, ix);

    var msg = try sol.compile_message(gpa, payer, &.{ix}, blockhash);
    defer msg.deinit();
    var tx = try sol.dummy_sign_transaction(gpa, msg);
    defer tx.deinit();

    try stdout.print("=== simulate RegisterTrader (rootAuthority payer) ===\n", .{});
    var sim = rpc.simulate_transaction(tx) catch |err| {
        try stdout.print("simulate error: {s}\n", .{@errorName(err)});
        return;
    };
    defer sim.deinit();
    try print_sim_result(stdout, sim.value);
}

fn print_sim_result(stdout: *Io.Writer, v: std.json.Value) !void {
    // sim 的 result 形如 {"context":{...},"value":{"err":...,"logs":[...],"unitsConsumed":...}}
    if (v != .object) {
        try stdout.writeAll("(non-object result)\n");
        return;
    }
    const value = v.object.get("value") orelse {
        try stdout.writeAll("(no value field)\n");
        return;
    };
    if (value != .object) return;

    if (value.object.get("err")) |e| {
        try stdout.writeAll("err: ");
        try std.json.Stringify.value(e, .{}, stdout);
        try stdout.writeByte('\n');
    }
    if (value.object.get("unitsConsumed")) |u| {
        try stdout.writeAll("unitsConsumed: ");
        try std.json.Stringify.value(u, .{}, stdout);
        try stdout.writeByte('\n');
    }
    if (value.object.get("logs")) |logs| {
        if (logs == .array) {
            try stdout.writeAll("logs:\n");
            for (logs.array.items, 0..) |line, i| {
                if (i >= 25) {
                    try stdout.print("  ... ({d} more)\n", .{logs.array.items.len - i});
                    break;
                }
                if (line == .string) try stdout.print("  {s}\n", .{line.string});
            }
        }
    }
}

/// 真实场景演练：
///   - 拉 exchange snapshot（含全部 PDA accounts）
///   - 拉 SOL 市场参数
///   - 计算 SOL @ $80 限价单的 price_in_ticks / num_base_lots
///   - 构造完整的 PlaceLimitOrder 指令
///   - 用临时 keypair 签名（payer == trader == trader_account 占位，
///     真上链时换成实际的 Trader PDA）
fn place_limit_dry_run(
    gpa: std.mem.Allocator,
    io: Io,
    stdout: *Io.Writer,
    symbol: []const u8,
) !void {
    const sol = rise.sol;
    const phoenix = rise.phoenix;

    var client: rise.PhoenixHttpClient = try .init(gpa, io, .{});
    defer client.deinit();

    var snap = try client.exchanges().get_snapshot_typed();
    defer snap.deinit();

    const market = snap.value.find_market(symbol) orelse {
        try stdout.print("symbol {s} not found in snapshot\n", .{symbol});
        return;
    };
    try stdout.print(
        "market {s}: orderbook={s} tickSize={d} baseLotsDecimals={d}\n",
        .{ market.symbol, market.marketPubkey, market.tickSize, market.baseLotsDecimals },
    );

    const scale = try phoenix.snapshot.market_scale_for(snap.value, symbol);
    const price_ticks = phoenix.math.price_usd_to_ticks(80.00, scale);
    const lots = phoenix.math.base_units_to_lots(0.25, scale);
    try stdout.print(
        "  $80 × 0.25 → price_in_ticks={d} num_base_lots={d}\n",
        .{ price_ticks, lots },
    );

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const arena_a = arena.allocator();

    const kp: sol.Keypair = .generate(io);
    const payer = kp.pubkey();

    const market_accs = try phoenix.snapshot.market_action_accounts_for(
        arena_a,
        snap.value,
        symbol,
        payer, // 占位 trader
        payer, // 占位 trader_account
    );

    const ix = try phoenix.ixs.place_limit_order(gpa, market_accs, .{
        .side = .bid,
        .price_in_ticks = price_ticks,
        .num_base_lots = lots,
    });
    defer phoenix.ixs.free_instruction(gpa, ix);

    var rpc = try sol.rpc.Client.init(gpa, io, sol.rpc.default_rpc_url);
    defer rpc.deinit();
    var bh = try rpc.get_latest_blockhash(.confirmed);
    defer bh.deinit();
    const blockhash = try sol.Hash.from_base58(bh.value.blockhash);

    var msg = try sol.compile_message(gpa, payer, &.{ix}, blockhash);
    defer msg.deinit();
    var tx = try sol.sign_transaction(gpa, msg, &.{kp});
    defer tx.deinit();
    const b64 = try tx.to_base64(gpa);
    defer gpa.free(b64);

    const wire_bytes = tx.message_bytes.len + tx.signatures.len * 64 + 4;
    const b64_preview = b64[0..@min(120, b64.len)];
    try stdout.print(
        \\=== place_limit_order dry-run ===
        \\accounts: {d} keys, ix.data: {d} bytes
        \\transaction wire bytes: {d}
        \\transaction (base64, first 120 chars): {s}...
        \\
    , .{ msg.account_keys.len, ix.data.len, wire_bytes, b64_preview });
}

/// End-to-end Solana pipeline rehearsal:
///   - generate a throwaway keypair
///   - fetch a real blockhash from Solana mainnet
///   - build a register_trader instruction
///   - compile into a Message and sign
///   - print the base64 wire transaction (you could `solana simulate <b64>`)
fn register_trader_dry_run(gpa: std.mem.Allocator, io: Io, stdout: *Io.Writer) !void {
    const sol = rise.sol;
    const phoenix = rise.phoenix;

    const kp: sol.Keypair = .generate(io);
    const payer = kp.pubkey();

    var rpc = try sol.rpc.Client.init(gpa, io, sol.rpc.default_rpc_url);
    defer rpc.deinit();
    var bh = try rpc.get_latest_blockhash(.confirmed);
    defer bh.deinit();
    const blockhash = try sol.Hash.from_base58(bh.value.blockhash);

    // Trader PDA would normally come from server-side derivation; here we
    // just use the payer as a stand-in to demonstrate the byte layout.
    const ix = try phoenix.ixs.register_trader(gpa, .{
        .payer = payer,
        .trader = payer,
        .trader_account = payer,
        .max_positions = 128,
        .trader_pda_index = 0,
        .subaccount_index = 0,
    });
    defer phoenix.ixs.free_instruction(gpa, ix);

    var msg = try sol.compile_message(gpa, payer, &.{ix}, blockhash);
    defer msg.deinit();

    var tx = try sol.sign_transaction(gpa, msg, &.{kp});
    defer tx.deinit();

    const b64 = try tx.to_base64(gpa);
    defer gpa.free(b64);

    var pk_buf: [64]u8 = undefined;
    try stdout.print(
        \\=== register_trader dry-run ===
        \\payer (random): {s}
        \\blockhash:      {s}
        \\instruction.data len: {d} bytes
        \\transaction wire bytes: {d}
        \\transaction (base64): {s}
        \\
    , .{
        try payer.to_base58(&pk_buf),
        bh.value.blockhash,
        ix.data.len,
        tx.message_bytes.len + tx.signatures.len * 64 + 4,
        b64,
    });
}

/// Connect to the Phoenix WebSocket, subscribe to L2 book for a symbol,
/// print the first few messages, then close.
fn ws_demo(gpa: std.mem.Allocator, io: Io, stdout: *Io.Writer, symbol: []const u8) !void {
    const target = if (std.mem.eql(u8, symbol, "echo"))
        "wss://echo.websocket.events"
    else if (std.mem.eql(u8, symbol, "binance"))
        "wss://stream.binance.com:9443/ws/btcusdt@trade"
    else if (std.mem.eql(u8, symbol, "ws-http"))
        // 测试我们的 ws/client 能不能跟 Phoenix HTTPS API（不是 ws）握手。
        // 如果能拿到 HTTP 响应（哪怕是 4xx），说明 ws/client 框架 OK；
        // 如果还是 0 bytes，说明问题在 ws/client 自己。
        "wss://perp-api.phoenix.trade/exchange/status"
    else
        "wss://perp-api.phoenix.trade/v1/ws";
    try stdout.print("ws target: {s}\n", .{target});

    const conn = try rise.ws.connect(
        gpa,
        io,
        target,
        .{ .ca_mode = .system_roots },
    );
    defer conn.close();

    try stdout.writeAll("ws connected; subscribing to l2Book...\n");
    try stdout.flush();

    var sub_buf: std.Io.Writer.Allocating = .init(gpa);
    defer sub_buf.deinit();
    try sub_buf.writer.print(
        \\{{"type":"subscribe","subscription":{{"channel":"l2Book","coin":"{s}"}}}}
    , .{symbol});
    try conn.send_text(sub_buf.written());
    try stdout.print("subscribe sent: {s}\n", .{sub_buf.written()});
    try stdout.flush();

    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const f = conn.recv_frame() catch |err| {
            try stdout.print("recv error: {s}\n", .{@errorName(err)});
            try stdout.flush();
            return;
        };
        const max = @min(f.payload.len, 200);
        try stdout.print("[{d}] opcode={s} bytes={d}: {s}{s}\n", .{
            i,
            @tagName(f.opcode),
            f.payload.len,
            f.payload[0..max],
            if (max < f.payload.len) "..." else "",
        });
        try stdout.flush();
    }
}

fn print_blockhash(gpa: std.mem.Allocator, io: Io, stdout: *Io.Writer) !void {
    var rpc = try rise.sol.rpc.Client.init(gpa, io, rise.sol.rpc.default_rpc_url);
    defer rpc.deinit();
    var parsed = try rpc.get_latest_blockhash(.confirmed);
    defer parsed.deinit();
    try stdout.print(
        "blockhash={s} lastValidBlockHeight={d}\n",
        .{ parsed.value.blockhash, parsed.value.last_valid_block_height },
    );
}

test "default api url is reachable shape" {
    try std.testing.expectEqualStrings(
        "https://perp-api.phoenix.trade",
        rise.DEFAULT_API_URL,
    );
}
