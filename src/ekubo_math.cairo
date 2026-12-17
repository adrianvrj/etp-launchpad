// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (C) 2026 Adrián Vargas Rodríguez (@0xAdrianvrj)
//! Ekubo price maths needed to place the graduation position.
//! Ekubo prices are token1/token0 as sqrt ratios in 128.128 fixed point, and a
//! tick is a power of 1.000001.

use core::num::traits::Sqrt;
use crate::interfaces::i129;
use crate::math::mul_div;

pub const TWO_POW_128: u256 = 0x100000000000000000000000000000000;
pub const MAX_TICK: u128 = 88722883;
/// Tick spacing of every graduation pool (0.02%).
pub const TICK_SPACING: u128 = 200;
pub const MIN_SQRT_RATIO: u256 = 18447191164202170524;
pub const MAX_SQRT_RATIO: u256 = 6277100250585753475930931601400621808602321654880405518632;

/// 2^128 / sqrt(1.000001)^(2^i)
fn factors() -> Span<u256> {
    array![
        0xfffff79c8499329c7cbb2510d893283a, 0xffffef390978c398134b4ff3764fe40f,
        0xffffde72140b00a354bd3dc828e976c9, 0xffffbce42c7be6c998ad6318193c0b18,
        0xffff79c86a8f6150a32d9778eceef97b, 0xfffef3911b7cff24ba1b3dbb5f8f5974,
        0xfffde72350725cc4ea8feece3b5f13c7, 0xfffbce4b06c196e9247ac87695d53c5f,
        0xfff79ca7a4d1bf1ee8556cea23cdbaa5, 0xffef3995a5b6a6267530f207142a5763,
        0xffde7444b28145508125d10077ba83b8, 0xffbceceeb791747f10df216f2e53ec56,
        0xff79eb706b9a64c6431d76e63531e929, 0xfef41d1a5f2ae3a20676bec6f7f94599,
        0xfde95287d26d81bea159c37073122c73, 0xfbd701c7cbc4c8a6bb81efd232d1e4e7,
        0xf7bf5211c72f5185f372aeb1d48f937d, 0xefc2bf59df33ecc28125cf78ec4f167f,
        0xe08d35706200796273f0b3a981d90cfd, 0xc4f76b68947482dc198a48a54348c4ed,
        0x978bcb9894317807e5fa4498eee7c0fa, 0x59b63684b86e9f486ec54727371ba6c9,
        0x1f703399d88f6aa83a28b22d4a1f56e3, 0x3dc5dac7376e20fc8679758d1bcdcfb,
        0xee7e32d61fdb0a5e622b820f681d0, 0xde2ee4bc381afa7089aa84bb65, 0xc0d55d4d7152c25fb139,
    ]
        .span()
}

/// sqrt(1.000001^tick) * 2^128.
pub fn tick_to_sqrt_ratio(tick: i129) -> u256 {
    assert(tick.mag <= MAX_TICK, 'tick out of range');
    let mut ratio = TWO_POW_128;
    let mut bits = tick.mag;
    let mut table = factors();
    while bits != 0 {
        let factor = *table.pop_front().unwrap();
        if bits % 2 == 1 {
            ratio = mul_div(ratio, factor, TWO_POW_128);
        }
        bits /= 2;
    }
    if tick.sign || tick.mag == 0 {
        ratio
    } else {
        mul_div(TWO_POW_128, TWO_POW_128, ratio)
    }
}

/// 1.000001^tick * 2^128. Only valid while the price is below 2^128.
pub fn tick_to_price_x128(tick: i129) -> u256 {
    let sqrt_ratio = tick_to_sqrt_ratio(tick);
    mul_div(sqrt_ratio, sqrt_ratio, TWO_POW_128)
}

/// sqrt(numerator / denominator) * 2^128, accurate to roughly 1e-11 or better.
pub fn sqrt_ratio_of(numerator: u256, denominator: u256) -> u256 {
    let scaled = mul_div(numerator, TWO_POW_128, denominator);
    let root: u128 = scaled.sqrt();
    root.into() * 0x10000000000000000
}

pub fn tick_sub(tick: i129, amount: u128) -> i129 {
    if tick.sign {
        i129 { mag: tick.mag + amount, sign: true }
    } else if tick.mag >= amount {
        i129 { mag: tick.mag - amount, sign: false }
    } else {
        i129 { mag: amount - tick.mag, sign: true }
    }
}

pub fn tick_neg(tick: i129) -> i129 {
    i129 { mag: tick.mag, sign: !tick.sign && tick.mag != 0 }
}

/// Lowest tick on the graduation spacing whose price is at or above `price_x128`
/// (a price below 1, times 2^128). This is where a market's Ekubo position starts.
pub fn start_tick_for(price_x128: u256) -> i129 {
    assert(price_x128 <= TWO_POW_128, 'price above one');
    // prices fall as the magnitude grows; find the largest magnitude still at or above
    let mut low: u128 = 0;
    let mut high: u128 = MAX_TICK / TICK_SPACING;
    while low < high {
        let mid = (low + high + 1) / 2;
        if tick_to_price_x128(i129 { mag: mid * TICK_SPACING, sign: true }) >= price_x128 {
            low = mid;
        } else {
            high = mid - 1;
        }
    }
    i129 { mag: low * TICK_SPACING, sign: low != 0 }
}

/// Whether `tick` is exactly `start_tick_for` of that price.
pub fn is_start_tick(tick: i129, price_x128: u256) -> bool {
    tick.mag % TICK_SPACING == 0
        && tick_to_price_x128(tick) >= price_x128
        && tick_to_price_x128(tick_sub(tick, TICK_SPACING)) < price_x128
}

/// Most liquidity that `amount0` and `amount1` can fund over [`lower`, `upper`] at the price
/// `sqrt_ratio`, all sqrt ratios. Standard concentrated-liquidity maths: token0 funds the part of
/// the range above the price, token1 the part below. Rounded down, so Core never asks for more
/// than the amounts.
pub fn liquidity_for_amounts(
    sqrt_ratio: u256, lower: u256, upper: u256, amount0: u256, amount1: u256,
) -> u128 {
    assert(lower < upper, 'empty range');
    let price = core::cmp::min(core::cmp::max(sqrt_ratio, lower), upper);
    let from0 = if price < upper {
        // amount0 = L * (upper - price) / (price * upper), in 2^128 units
        Option::Some(mul_div(mul_div(amount0, price, TWO_POW_128), upper, upper - price))
    } else {
        Option::None
    };
    let from1 = if price > lower {
        // amount1 = L * (price - lower)
        Option::Some(mul_div(amount1, TWO_POW_128, price - lower))
    } else {
        Option::None
    };
    let liquidity = match (from0, from1) {
        (Option::Some(a), Option::Some(b)) => core::cmp::min(a, b),
        (Option::Some(a), Option::None) => a,
        (Option::None, Option::Some(b)) => b,
        (Option::None, Option::None) => 0,
    };
    liquidity.try_into().expect('liquidity overflow')
}

/// What `amount` of token0 is worth in token1 at `sqrt_ratio`, or of token1 in token0.
pub fn value_at(sqrt_ratio: u256, amount: u256, token0_to_1: bool) -> u256 {
    if token0_to_1 {
        mul_div(mul_div(amount, sqrt_ratio, TWO_POW_128), sqrt_ratio, TWO_POW_128)
    } else {
        mul_div(mul_div(amount, TWO_POW_128, sqrt_ratio), TWO_POW_128, sqrt_ratio)
    }
}
