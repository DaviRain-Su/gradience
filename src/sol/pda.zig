//! Program Derived Address (PDA) derivation.
//!
//! Equivalent to Solana's `Pubkey::find_program_address(seeds, program_id)`:
//! iterate `bump` from 255 down to 0, build
//! `sha256(seeds | bump | program_id | "ProgramDerivedAddress")`, and
//! return the first candidate that is NOT a valid Edwards25519 curve
//! point. There is no keypair that signs for off-curve addresses, which
//! is what makes them "derived" and safe for programs to own.

const std = @import("std");
const assert = std.debug.assert;
const pubkey = @import("pubkey.zig");
const Pubkey = pubkey.Pubkey;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Edwards25519 = std.crypto.ecc.Edwards25519;

pub const pda_marker = "ProgramDerivedAddress";

/// Maximum number of seeds allowed by the Solana runtime.
pub const seeds_max: usize = 16;
/// Maximum length of any single seed in bytes.
pub const seed_bytes_max: usize = 32;

pub const Result = struct {
    address: Pubkey,
    bump: u8,
};

pub const Error = error{
    /// No bump in 0..256 produced an off-curve address. Statistically
    /// impossible; if you ever see this the seed inputs are degenerate.
    NoBumpFound,
    InvalidSeed,
};

/// Find a PDA. Each seed must be ≤ 32 bytes; up to 16 seeds allowed.
/// The bump seed (1 byte) is appended to the seed list automatically.
pub fn find_program_address(
    seeds: []const []const u8,
    program_id: Pubkey,
) Error!Result {
    if (seeds.len > seeds_max) return error.InvalidSeed;
    for (seeds) |s| if (s.len > seed_bytes_max) return error.InvalidSeed;
    assert(seeds.len <= seeds_max);

    var bump: u8 = 255;
    var iterations: u16 = 0;
    while (true) : ({
        bump -%= 1;
        iterations += 1;
    }) {
        assert(iterations <= 256); // statically bounded loop
        const candidate = try create_program_address(seeds, &.{bump}, program_id);
        if (candidate) |addr| {
            return .{ .address = addr, .bump = bump };
        }
        if (bump == 0) return error.NoBumpFound;
    }
}

/// Build a single candidate PDA from explicit seeds + bump bytes.
/// Returns `null` if the resulting point lies on the curve (i.e. it
/// could be a real keypair), which `find_program_address` interprets as
/// "try the next bump".
pub fn create_program_address(
    seeds: []const []const u8,
    bump_seed: []const u8,
    program_id: Pubkey,
) Error!?Pubkey {
    assert(seeds.len <= seeds_max);
    assert(bump_seed.len <= seed_bytes_max);

    var hasher = Sha256.init(.{});
    for (seeds) |s| hasher.update(s);
    hasher.update(bump_seed);
    hasher.update(&program_id.bytes);
    hasher.update(pda_marker);

    var digest: [pubkey.pubkey_bytes_len]u8 = undefined;
    hasher.final(&digest);

    // If the digest decompresses to a valid Edwards25519 point, it is
    // on-curve — reject this bump and let the caller try another.
    _ = Edwards25519.fromBytes(digest) catch {
        return Pubkey{ .bytes = digest };
    };
    return null;
}

test "find_program_address is deterministic" {
    const program_id = try Pubkey.from_base58("EtrnLzgbS7nMMy5fbD42kXiUzGg8XQzJ972Xtk1cjWih");
    const seeds: []const []const u8 = &.{ "trader", "abc" };
    const r1 = try find_program_address(seeds, program_id);
    const r2 = try find_program_address(seeds, program_id);
    try std.testing.expect(r1.address.eql(r2.address));
    try std.testing.expectEqual(r1.bump, r2.bump);
}

test "create_program_address returns null for at least one on-curve digest" {
    // We can't easily craft a guaranteed on-curve case without solving the
    // discrete log, but we can verify that *some* bump in 0..256 yields
    // null (otherwise find_program_address would always pick bump=255).
    const program_id: Pubkey = .zero;
    var saw_null: bool = false;
    var saw_pda: bool = false;
    var bump: u16 = 0;
    while (bump < 256) : (bump += 1) {
        const b: u8 = @intCast(bump);
        const r = try create_program_address(&.{"x"}, &.{b}, program_id);
        if (r == null) saw_null = true else saw_pda = true;
        if (saw_null and saw_pda) break;
    }
    try std.testing.expect(saw_null);
    try std.testing.expect(saw_pda);
}

test "find_program_address rejects too many seeds" {
    var many: [seeds_max + 1][]const u8 = @splat("a");
    try std.testing.expectError(
        error.InvalidSeed,
        find_program_address(&many, .zero),
    );
}

test "find_program_address rejects oversized seed" {
    const big: [seed_bytes_max + 1]u8 = @splat('x');
    const seeds = [_][]const u8{&big};
    try std.testing.expectError(
        error.InvalidSeed,
        find_program_address(&seeds, .zero),
    );
}
