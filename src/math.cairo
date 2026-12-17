// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (C) 2026 Adrián Vargas Rodríguez (@0xAdrianvrj)
use core::integer::u512_safe_div_rem_by_u256;
use core::num::traits::{WideMul, Zero};

/// Fixed total supply of every launched token (1e9 tokens, 18 decimals).
pub const SUPPLY: u256 = 1_000_000_000_000000000000000000;
/// Tokens sold on the curve. The remaining 261M seed the Ekubo position at graduation.
pub const CURVE_SUPPLY: u256 = 739_000_000_000000000000000000;
pub const BPS: u256 = 10_000;

/// floor(a * b / d) with a 512-bit intermediate.
pub fn mul_div(a: u256, b: u256, d: u256) -> u256 {
    let (q, _) = u512_safe_div_rem_by_u256(a.wide_mul(b), d.try_into().expect('div by zero'));
    assert(q.limb2 == 0 && q.limb3 == 0, 'mul_div overflow');
    u256 { low: q.limb0, high: q.limb1 }
}

/// ceil(a * b / d) with a 512-bit intermediate.
pub fn mul_div_up(a: u256, b: u256, d: u256) -> u256 {
    let (q, r) = u512_safe_div_rem_by_u256(a.wide_mul(b), d.try_into().expect('div by zero'));
    assert(q.limb2 == 0 && q.limb3 == 0, 'mul_div overflow');
    let floor = u256 { low: q.limb0, high: q.limb1 };
    if r.is_zero() {
        floor
    } else {
        floor + 1
    }
}

// The curve is constant product over (quote, token) reserves where the token reserve
// starts at the full SUPPLY and the quote reserve starts at a virtual amount. That is
// exactly an Ekubo position on [start price, max], so graduation has no price jump.
// `vq` below is always virtual quote + real quote reserve. Rounding favours the curve.

/// Tokens received for `quote_in` (net of fees).
pub fn buy_out(vq: u256, sold: u256, quote_in: u256) -> u256 {
    mul_div(SUPPLY - sold, quote_in, vq + quote_in)
}

/// Net quote needed to buy exactly `tokens`.
pub fn buy_cost(vq: u256, sold: u256, tokens: u256) -> u256 {
    mul_div_up(vq, tokens, SUPPLY - sold - tokens)
}

/// Gross quote released for selling `tokens` back.
pub fn sell_out(vq: u256, sold: u256, tokens: u256) -> u256 {
    mul_div(vq, tokens, SUPPLY - sold + tokens)
}
