//! Price / size conversions between human units and Phoenix lots.
//!
//! Derived from `rise/ts/src/orderPackets.ts` to match the TypeScript SDK
//! byte-for-byte.
//!
//! The relationship is:
//!   total_quote_atoms = price_in_ticks × tick_size × num_base_lots
//!
//! Where:
//!   - `quote_atoms` is the smallest USDC unit (10⁻⁶ USDC).
//!   - `tick_size` and `base_lots_decimals` come from the market config
//!     (`GET /exchange/market/{symbol}`).
//!   - `num_base_lots = base_units × 10^base_lots_decimals` for
//!     `base_lots_decimals ≥ 0` (the common case).
//!
//! Worked example for SOL (`tick_size=100`, `base_lots_decimals=2`):
//!   priceUSD = 86.21
//!   price_in_ticks = (86.21 × 10⁶) / (100 × 10²) = 8621
//!   baseUnits = 0.25 → num_base_lots = 0.25 × 10² = 25
//!   total_quote_atoms = 8621 × 100 × 25 = 21_552_500
//!     = $21.5525 USDC ✓

const std = @import("std");

pub const MICRO_USD: u64 = 1_000_000;

pub const MarketScale = struct {
    tick_size: u64,
    /// Signed: positive = lot count is fractional (lot smaller than unit);
    /// negative = lot bigger than unit. Almost always non-negative in
    /// practice.
    base_lots_decimals: i8,
};

/// Convert a USD price to `price_in_ticks` using the same arithmetic as
/// the TS SDK. Input is given as `numerator × 10^-scale_decimals` so we
/// can match the SDK exactly without going through f64.
pub fn price_usd_to_ticks_exact(
    price_numerator: u128,
    price_scale_decimals: u8,
    market: MarketScale,
) u64 {
    const scale: u128 = pow10u128(price_scale_decimals);
    const price_micros = (price_numerator * @as(u128, MICRO_USD)) / scale;

    var numerator = price_micros;
    var denominator: u128 = market.tick_size;
    const abs_d: u8 = @intCast(@abs(market.base_lots_decimals));
    const decimal_scale: u128 = pow10u128(abs_d);
    if (market.base_lots_decimals >= 0) {
        denominator *= decimal_scale;
    } else {
        numerator *= decimal_scale;
    }
    return @intCast(numerator / denominator);
}

/// Convenience for floating-point inputs. Loses precision for very large
/// or very small prices; use `price_usd_to_ticks_exact` when you have decimal
/// numerator/scale already (e.g. from a string parser).
pub fn price_usd_to_ticks(price_usd: f64, market: MarketScale) u64 {
    if (price_usd <= 0) return 0;
    // Convert to (numerator, 9-decimal-scale) for >= ~6 sig figs.
    const scale_decimals: u8 = 9;
    const numerator: u128 = @intFromFloat(@round(price_usd * 1_000_000_000));
    return price_usd_to_ticks_exact(numerator, scale_decimals, market);
}

pub fn ticks_to_price_usd(ticks: u64, market: MarketScale) f64 {
    const denom_d: u8 = @intCast(@abs(market.base_lots_decimals));
    const decimal_scale: f64 = std.math.pow(f64, 10, @floatFromInt(denom_d));
    var numerator = @as(f64, @floatFromInt(ticks)) * @as(f64, @floatFromInt(market.tick_size));
    var denominator: f64 = @as(f64, @floatFromInt(MICRO_USD));
    if (market.base_lots_decimals >= 0) {
        numerator *= decimal_scale;
    } else {
        denominator *= decimal_scale;
    }
    return numerator / denominator;
}

pub fn base_units_to_lots_exact(
    units_numerator: u128,
    units_scale_decimals: u8,
    market: MarketScale,
) u64 {
    const scale: u128 = pow10u128(units_scale_decimals);
    const abs_d: u8 = @intCast(@abs(market.base_lots_decimals));
    const decimal_scale: u128 = pow10u128(abs_d);
    const lots: u128 = if (market.base_lots_decimals >= 0)
        (units_numerator * decimal_scale) / scale
    else
        units_numerator / (scale * decimal_scale);
    return @intCast(lots);
}

pub fn base_units_to_lots(base_units: f64, market: MarketScale) u64 {
    if (base_units <= 0) return 0;
    const scale_decimals: u8 = 9;
    const numerator: u128 = @intFromFloat(@round(base_units * 1_000_000_000));
    return base_units_to_lots_exact(numerator, scale_decimals, market);
}

pub fn base_lots_to_units(lots: u64, market: MarketScale) f64 {
    const decimals = market.base_lots_decimals;
    const abs_d: u8 = @intCast(@abs(decimals));
    const decimal_scale: f64 = std.math.pow(f64, 10, @floatFromInt(abs_d));
    return if (decimals >= 0)
        @as(f64, @floatFromInt(lots)) / decimal_scale
    else
        @as(f64, @floatFromInt(lots)) * decimal_scale;
}

fn pow10u128(n: u8) u128 {
    var v: u128 = 1;
    var i: u8 = 0;
    while (i < n) : (i += 1) v *= 10;
    return v;
}

test "price_usd_to_ticks matches TS SDK for SOL @ $86.21" {
    const sol: MarketScale = .{ .tick_size = 100, .base_lots_decimals = 2 };
    // Exact form: 86.21 = numerator=8621, scale_decimals=2
    try std.testing.expectEqual(@as(u64, 8621), price_usd_to_ticks_exact(8621, 2, sol));
    // f64 form should round-trip too
    try std.testing.expectEqual(@as(u64, 8621), price_usd_to_ticks(86.21, sol));
}

test "ticks_to_price_usd inverse" {
    const sol: MarketScale = .{ .tick_size = 100, .base_lots_decimals = 2 };
    try std.testing.expectApproxEqAbs(@as(f64, 86.21), ticks_to_price_usd(8621, sol), 0.0001);
}

test "base_units_to_lots matches TS SDK for SOL 0.25" {
    const sol: MarketScale = .{ .tick_size = 100, .base_lots_decimals = 2 };
    try std.testing.expectEqual(@as(u64, 25), base_units_to_lots_exact(25, 2, sol));
    try std.testing.expectEqual(@as(u64, 25), base_units_to_lots(0.25, sol));
}

test "total quote atoms reconciles" {
    const sol: MarketScale = .{ .tick_size = 100, .base_lots_decimals = 2 };
    const price_ticks = price_usd_to_ticks(86.21, sol);
    const lots = base_units_to_lots(0.25, sol);
    const total_quote_atoms = @as(u128, price_ticks) * @as(u128, sol.tick_size) * @as(u128, lots);
    // $86.21 × 0.25 = $21.5525 → 21_552_500 quote atoms
    try std.testing.expectEqual(@as(u128, 21_552_500), total_quote_atoms);
}
