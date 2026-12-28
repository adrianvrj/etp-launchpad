// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (C) 2026 Adrián Vargas Rodríguez (@0xAdrianvrj)
//! The slice of Ekubo's ABI the launchpad calls.

use starknet::ContractAddress;
use crate::interfaces::i129;

#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct PoolKey {
    pub token0: ContractAddress,
    pub token1: ContractAddress,
    pub fee: u128,
    pub tick_spacing: u128,
    pub extension: ContractAddress,
}

#[derive(Copy, Drop, Serde)]
pub struct Bounds {
    pub lower: i129,
    pub upper: i129,
}

#[derive(Copy, Drop, Serde)]
pub struct Delta {
    pub amount0: i129,
    pub amount1: i129,
}

#[derive(Copy, Drop, Serde)]
pub struct PoolPrice {
    pub sqrt_ratio: u256,
    pub tick: i129,
}

#[derive(Copy, Drop, Serde)]
pub struct RouteNode {
    pub pool_key: PoolKey,
    pub sqrt_ratio_limit: u256,
    pub skip_ahead: u128,
}

#[derive(Copy, Drop, Serde)]
pub struct TokenAmount {
    pub token: ContractAddress,
    pub amount: i129,
}

/// The moments at which Core calls a pool's extension.
#[derive(Copy, Drop, Serde)]
pub struct CallPoints {
    pub before_initialize_pool: bool,
    pub after_initialize_pool: bool,
    pub before_swap: bool,
    pub after_swap: bool,
    pub before_update_position: bool,
    pub after_update_position: bool,
    pub before_collect_fees: bool,
    pub after_collect_fees: bool,
}

#[starknet::interface]
pub trait ICore<T> {
    /// Registers the caller as an extension. Core does not call an extension about
    /// its own actions.
    fn set_call_points(ref self: T, call_points: CallPoints);
    /// Opens the pool at `initial_tick` and returns its sqrt ratio.
    fn initialize_pool(ref self: T, pool_key: PoolKey, initial_tick: i129) -> u256;
    fn get_pool_price(self: @T, pool_key: PoolKey) -> PoolPrice;
    fn get_pool_liquidity(self: @T, pool_key: PoolKey) -> u128;
}

/// The one extension hook the launchpad registers for.
#[starknet::interface]
pub trait IExtension<T> {
    fn before_initialize_pool(
        ref self: T, caller: ContractAddress, pool_key: PoolKey, initial_tick: i129,
    );
}

/// The hooks launchpad v2 registers for.
#[starknet::interface]
pub trait IExtensionV2<T> {
    fn before_initialize_pool(
        ref self: T, caller: ContractAddress, pool_key: PoolKey, initial_tick: i129,
    );
    /// `delta` is the pool's side of the swap: positive is what it received.
    fn after_swap(
        ref self: T,
        caller: ContractAddress,
        pool_key: PoolKey,
        params: SwapParameters,
        delta: Delta,
    );
}

/// The hooks launchpad v3 answers. Core calls none of them about the extension's own actions.
#[starknet::interface]
pub trait IExtensionV3<T> {
    fn before_initialize_pool(
        ref self: T, caller: ContractAddress, pool_key: PoolKey, initial_tick: i129,
    );
    fn before_update_position(
        ref self: T, caller: ContractAddress, pool_key: PoolKey, params: UpdatePositionParameters,
    );
    fn after_swap(
        ref self: T,
        caller: ContractAddress,
        pool_key: PoolKey,
        params: SwapParameters,
        delta: Delta,
    );
}

#[starknet::interface]
pub trait IPositions<T> {
    /// Deposits the tokens already sent to Positions. The NFT goes to the caller.
    fn mint_and_deposit(
        ref self: T, pool_key: PoolKey, bounds: Bounds, min_liquidity: u128,
    ) -> (u64, u128);
    /// Sends the fees, net of Ekubo's share, to the caller.
    fn collect_fees(ref self: T, id: u64, pool_key: PoolKey, bounds: Bounds) -> (u128, u128);
    /// Returns whatever Positions still holds of `token` to the caller.
    fn clear(ref self: T, token: ContractAddress) -> u256;
}

#[starknet::interface]
pub trait IRouter<T> {
    /// Swaps tokens already sent to the router; outputs stay there until `clear`.
    fn swap(ref self: T, node: RouteNode, token_amount: TokenAmount) -> Delta;
    fn clear(ref self: T, token: ContractAddress) -> u256;
    /// Sends all the router holds of `token` to `recipient`; reverts below `minimum` unless it is
    /// 0.
    fn clear_minimum_to_recipient(
        ref self: T, token: ContractAddress, minimum: u256, recipient: ContractAddress,
    ) -> u256;
}

#[derive(Copy, Drop, Serde)]
pub struct Depth {
    pub token0: u128,
    pub token1: u128,
}

#[starknet::interface]
pub trait IDepth<T> {
    /// Amount of each token the pool trades within `percent_64x64` of its price.
    fn get_market_depth_v2(ref self: T, pool_key: PoolKey, percent_64x64: u128) -> Depth;
}

#[starknet::interface]
pub trait IOracle<T> {
    /// Time-weighted price of `base_token` in `quote_token` raw units, times 2^128.
    fn get_price_x128_over_last(
        self: @T, base_token: ContractAddress, quote_token: ContractAddress, period: u64,
    ) -> u256;
}

/// One swap on Core, inside a lock: `amount` positive is an exact input of token1 when
/// `is_token1`, else of token0; the price moves no further than `sqrt_ratio_limit`.
#[derive(Copy, Drop, Serde)]
pub struct SwapParameters {
    pub amount: i129,
    pub is_token1: bool,
    pub sqrt_ratio_limit: u256,
    pub skip_ahead: u128,
}

/// A change to the caller's own liquidity in a pool. Positive `liquidity_delta` adds.
#[derive(Copy, Drop, Serde)]
pub struct UpdatePositionParameters {
    pub salt: felt252,
    pub bounds: Bounds,
    pub liquidity_delta: i129,
}

/// A balance Core keeps for `owner`. Only `owner` can take it back out.
#[derive(Copy, Drop, Serde)]
pub struct SavedBalanceKey {
    pub owner: ContractAddress,
    pub token: ContractAddress,
    pub salt: felt252,
}

#[derive(Copy, Drop, Serde)]
pub struct PositionKey {
    pub salt: felt252,
    pub owner: ContractAddress,
    pub bounds: Bounds,
}

#[derive(Copy, Drop, Serde)]
pub struct FeesPerLiquidity {
    pub value0: felt252,
    pub value1: felt252,
}

#[derive(Copy, Drop, Serde)]
pub struct Position {
    pub liquidity: u128,
    pub fees_per_liquidity_inside_last: FeesPerLiquidity,
}

#[derive(Copy, Drop, Serde)]
pub struct GetPositionWithFeesResult {
    pub position: Position,
    pub fees0: u128,
    pub fees1: u128,
    pub fees_per_liquidity_inside_current: FeesPerLiquidity,
}

/// Trading on Core directly. Core calls back the caller of `lock`, which may then swap; every
/// token's balance between them must be settled, by `withdraw` and `pay`, before `lock` returns.
#[starknet::interface]
pub trait ICoreLock<T> {
    fn lock(ref self: T, data: Span<felt252>) -> Span<felt252>;
    /// Returns what the pool owes (negative) and is owed (positive), per token.
    fn swap(ref self: T, pool_key: PoolKey, params: SwapParameters) -> Delta;
    /// Changes the locker's own position; the delta is what the locker owes (positive).
    fn update_position(ref self: T, pool_key: PoolKey, params: UpdatePositionParameters) -> Delta;
    /// Credits the locker with its position's fees, as negative deltas.
    fn collect_fees(ref self: T, pool_key: PoolKey, salt: felt252, bounds: Bounds) -> Delta;
    /// Leaves `amount` the locker is owed in Core under `key`.
    fn save(ref self: T, key: SavedBalanceKey, amount: u128) -> u128;
    fn get_position_with_fees(
        self: @T, pool_key: PoolKey, position_key: PositionKey,
    ) -> GetPositionWithFeesResult;
    fn get_saved_balance(self: @T, key: SavedBalanceKey) -> u128;
    /// Sends `amount` of what Core owes the locker to `recipient`.
    fn withdraw(
        ref self: T, token_address: ContractAddress, recipient: ContractAddress, amount: u128,
    );
    /// Takes all the locker has approved of `token_address` toward what it owes Core.
    fn pay(ref self: T, token_address: ContractAddress);
}

#[starknet::interface]
pub trait ILocker<T> {
    fn locked(ref self: T, id: u32, data: Span<felt252>) -> Span<felt252>;
}
