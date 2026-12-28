// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (C) 2026 Adrián Vargas Rodríguez (@0xAdrianvrj)
use starknet::{ClassHash, ContractAddress};

/// Subset of ERC20 used to talk to quote tokens. camelCase selectors are the
/// ones every Starknet token exposes.
#[starknet::interface]
pub trait IERC20<T> {
    fn balanceOf(self: @T, account: ContractAddress) -> u256;
    fn transfer(ref self: T, recipient: ContractAddress, amount: u256) -> bool;
    fn transferFrom(
        ref self: T, sender: ContractAddress, recipient: ContractAddress, amount: u256,
    ) -> bool;
    fn approve(ref self: T, spender: ContractAddress, amount: u256) -> bool;
}

/// The decimals of any token.
#[starknet::interface]
pub trait IERC20Decimals<T> {
    fn decimals(self: @T) -> u8;
}

#[starknet::interface]
pub trait IMemeToken<T> {
    // ERC20
    fn name(self: @T) -> ByteArray;
    fn symbol(self: @T) -> ByteArray;
    fn metadata_uri(self: @T) -> ByteArray;
    fn decimals(self: @T) -> u8;
    fn total_supply(self: @T) -> u256;
    fn totalSupply(self: @T) -> u256;
    fn balance_of(self: @T, account: ContractAddress) -> u256;
    fn balanceOf(self: @T, account: ContractAddress) -> u256;
    fn allowance(self: @T, owner: ContractAddress, spender: ContractAddress) -> u256;
    fn transfer(ref self: T, recipient: ContractAddress, amount: u256) -> bool;
    fn transfer_from(
        ref self: T, sender: ContractAddress, recipient: ContractAddress, amount: u256,
    ) -> bool;
    fn transferFrom(
        ref self: T, sender: ContractAddress, recipient: ContractAddress, amount: u256,
    ) -> bool;
    fn approve(ref self: T, spender: ContractAddress, amount: u256) -> bool;
    // holder rewards, paid in the quote token
    fn quote_token(self: @T) -> ContractAddress;
    fn launchpad(self: @T) -> ContractAddress;
    fn ekubo_core(self: @T) -> ContractAddress;
    fn eligible_supply(self: @T) -> u256;
    fn is_excluded(self: @T, account: ContractAddress) -> bool;
    fn claimable(self: @T, account: ContractAddress) -> u256;
    fn claim(ref self: T) -> u256;
    fn claim_for(ref self: T, account: ContractAddress) -> u256;
    // launchpad only
    fn notify_reward(ref self: T, amount: u256, duration: u64);
    fn exclude(ref self: T, account: ContractAddress);
    fn set_graduated(ref self: T);
    fn graduated(self: @T) -> bool;
}

/// Ekubo's signed integer: magnitude plus sign flag.
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct i129 {
    pub mag: u128,
    pub sign: bool,
}

#[derive(Copy, Drop, Serde, starknet::Store)]
pub struct Market {
    pub quote: ContractAddress,
    pub creator: ContractAddress,
    /// Virtual quote reserve fixed at creation; sets the starting price.
    pub virtual_quote: u256,
    /// Real quote held for this market.
    pub reserve: u256,
    /// Tokens sold by the curve and still outstanding.
    pub sold: u256,
    pub created_at: u64,
    pub fee_bps: u16,
    /// Share of the creator+holders fee slice that goes to holders (0..=10000).
    pub holder_share_bps: u16,
    /// Curve sold out; trading stops until `graduate` moves it to Ekubo.
    pub completed: bool,
    pub graduated: bool,
    /// Lowest Ekubo tick (token as token0) whose price is at or above the start price.
    pub start_tick: i129,
}

/// One share of a token's creator fees.
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct FeeRecipient {
    pub recipient: ContractAddress,
    pub share_bps: u16,
}

/// A creator buy locked at launch, released linearly from `start` over `duration` seconds.
#[derive(Copy, Drop, Serde, starknet::Store)]
pub struct Vesting {
    pub total: u256,
    pub released: u256,
    pub start: u64,
    pub duration: u64,
}

/// Everything fixed when a token is launched. None of it can be changed afterwards.
#[derive(Drop, Serde)]
pub struct TokenParams {
    pub name: ByteArray,
    pub symbol: ByteArray,
    /// Where the image and description live, e.g. ipfs://<cid>. May be empty.
    pub metadata_uri: ByteArray,
    pub quote: ContractAddress,
    /// Fee on every trade: 100, 200 or 300 basis points.
    pub fee_bps: u16,
    /// Share of the creator-and-holders part of the fee that goes to holders.
    pub holder_share_bps: u16,
    /// Who shares the creator fees, adding up to 10000; empty for the creator alone.
    pub fee_recipients: Array<FeeRecipient>,
    /// Quote spent on the creator's own buy in the launch transaction; 0 for none.
    pub dev_buy_quote_in: u256,
    /// 0 to receive that buy at once (up to 5% of supply), or a period over which it
    /// is released (up to 20%).
    pub dev_vesting_seconds: u64,
    pub salt: felt252,
}

#[starknet::interface]
pub trait ILaunchpad<T> {
    fn create_token(ref self: T, params: TokenParams) -> ContractAddress;
    fn buy(
        ref self: T,
        token: ContractAddress,
        quote_in: u256,
        min_tokens_out: u256,
        referrer: ContractAddress,
        deadline: u64,
    ) -> u256;
    fn sell(
        ref self: T,
        token: ContractAddress,
        tokens_in: u256,
        min_quote_out: u256,
        referrer: ContractAddress,
        deadline: u64,
    ) -> u256;
    fn claim_creator_fees(ref self: T, token: ContractAddress) -> u256;
    fn release_vested(ref self: T, token: ContractAddress) -> u256;
    fn vesting(self: @T, token: ContractAddress) -> Vesting;
    fn fee_recipients(self: @T, token: ContractAddress) -> Array<FeeRecipient>;
    fn claim_referrer_fees(ref self: T, quote: ContractAddress) -> u256;
    fn withdraw_protocol_fees(ref self: T, quote: ContractAddress) -> u256;
    /// Moves a sold-out curve into a locked Ekubo position. Anyone can call it.
    fn graduate(ref self: T, token: ContractAddress);
    /// Collects the locked position's fees and shares them out. Anyone can call it
    /// and earns a small cut. Returns the quote distributed.
    fn harvest(ref self: T, token: ContractAddress) -> u256;

    fn market(self: @T, token: ContractAddress) -> Market;
    fn current_buy_fee_bps(self: @T, token: ContractAddress) -> u16;
    fn quote_buy(self: @T, token: ContractAddress, quote_in: u256) -> u256;
    fn quote_sell(self: @T, token: ContractAddress, tokens_in: u256) -> u256;
    fn creator_fees(self: @T, token: ContractAddress) -> u256;
    fn referrer_fees(self: @T, referrer: ContractAddress, quote: ContractAddress) -> u256;
    fn protocol_fees(self: @T, quote: ContractAddress) -> u256;
    /// Total quote the launchpad owes for `quote`: reserves plus unclaimed fees.
    fn liabilities(self: @T, quote: ContractAddress) -> u256;
    fn registry(self: @T) -> ContractAddress;
    fn position_id(self: @T, token: ContractAddress) -> u64;
    fn pending_token_fees(self: @T, token: ContractAddress) -> u256;

    // admin: can gate new launches only. It cannot touch existing markets.
    fn set_registry(ref self: T, registry: ContractAddress);
    fn set_creation_paused(ref self: T, paused: bool);
    fn set_treasury(ref self: T, treasury: ContractAddress);
    fn set_buys_paused(ref self: T, paused: bool);
    fn propose_exclusion(ref self: T, account: ContractAddress);
    fn cancel_exclusion(ref self: T, account: ContractAddress);
    fn apply_exclusion(ref self: T, token: ContractAddress, account: ContractAddress);
    fn exclusion_ready_at(self: @T, account: ContractAddress) -> u64;
    fn transfer_ownership(ref self: T, new_owner: ContractAddress);
    fn accept_ownership(ref self: T);
    fn owner(self: @T) -> ContractAddress;
    fn pending_owner(self: @T) -> ContractAddress;
    fn treasury(self: @T) -> ContractAddress;
    fn creation_paused(self: @T) -> bool;
    fn buys_paused(self: @T) -> bool;
    fn token_class_hash(self: @T) -> ClassHash;
}

/// What launchpad v2 adds to the launchpad interface. v2 keeps `ILaunchpad` so the site, the
/// indexer and aggregators call it the same way; there, `harvest` collects and shares the pool's
/// fees without a bounty, `pending_token_fees` reports the token-side fees still in the pool, and
/// `position_id` is 0 because the liquidity sits in Ekubo Core, not in an NFT.
#[starknet::interface]
pub trait ILaunchpadV2<T> {
    /// Protocol share of every trade of `token`, in bps of volume, fixed at its launch.
    fn protocol_bps(self: @T, token: ContractAddress) -> u16;
    /// The share new launches get.
    fn launch_protocol_bps(self: @T) -> u16;
    /// Proposes the share for future launches; it applies after the notice period.
    fn propose_protocol_bps(ref self: T, bps: u16);
    fn apply_protocol_bps(ref self: T);
    fn pending_protocol_bps(self: @T) -> (u16, u64);
    /// Applies a treasury proposed with `set_treasury` once its notice period is over.
    fn apply_treasury(ref self: T);
    fn pending_treasury(self: @T) -> (ContractAddress, u64);
    /// The graduated pool and the range of the launchpad's position in it.
    fn pool(self: @T, token: ContractAddress) -> (crate::ekubo::PoolKey, crate::ekubo::Bounds);
    /// Tokens of `token` kept in Ekubo Core for good.
    fn burned(self: @T, token: ContractAddress) -> u256;
    /// Converts and shares a graduated pool's fees. Only this contract calls it, after a trade.
    fn convert(ref self: T, token: ContractAddress);
    fn quote_token(self: @T) -> ContractAddress;
}

/// Launchpad v3: coins trade in their Ekubo pool from launch. What it shares with v1 and v2 has the
/// same name and shape, so the order and lock contracts, the fee router and the site call it the
/// same way; what only a curve needs (`sell`, `graduate`, pausing buys) is gone.
#[starknet::interface]
pub trait ILaunchpadV3<T> {
    /// Launches a coin and opens its pool with the whole supply in it.
    fn create_token(ref self: T, params: TokenParams) -> ContractAddress;
    /// Buys from the coin's pool. The only way to buy in its first minute, with a surcharge that
    /// falls to nothing; after it, a way to name a referrer.
    fn buy(
        ref self: T,
        token: ContractAddress,
        quote_in: u256,
        min_tokens_out: u256,
        referrer: ContractAddress,
        deadline: u64,
    ) -> u256;
    fn claim_creator_fees(ref self: T, token: ContractAddress) -> u256;
    fn release_vested(ref self: T, token: ContractAddress) -> u256;
    fn vesting(self: @T, token: ContractAddress) -> Vesting;
    fn fee_recipients(self: @T, token: ContractAddress) -> Array<FeeRecipient>;
    fn claim_referrer_fees(ref self: T, quote: ContractAddress) -> u256;
    fn withdraw_protocol_fees(ref self: T, quote: ContractAddress) -> u256;
    fn harvest(ref self: T, token: ContractAddress) -> u256;

    /// `completed` and `graduated` are always true, and `reserve` and `sold` 0.
    fn market(self: @T, token: ContractAddress) -> Market;
    /// What `buy` takes now, the pool's fee included, rounded up.
    fn current_buy_fee_bps(self: @T, token: ContractAddress) -> u16;
    fn quote_buy(self: @T, token: ContractAddress, quote_in: u256) -> u256;
    fn creator_fees(self: @T, token: ContractAddress) -> u256;
    fn referrer_fees(self: @T, referrer: ContractAddress, quote: ContractAddress) -> u256;
    fn protocol_fees(self: @T, quote: ContractAddress) -> u256;
    /// Unclaimed fees, which is all the STRK the launchpad holds.
    fn liabilities(self: @T, quote: ContractAddress) -> u256;
    fn registry(self: @T) -> ContractAddress;
    fn pending_token_fees(self: @T, token: ContractAddress) -> u256;

    fn set_registry(ref self: T, registry: ContractAddress);
    fn set_creation_paused(ref self: T, paused: bool);
    fn set_treasury(ref self: T, treasury: ContractAddress);
    fn propose_exclusion(ref self: T, account: ContractAddress);
    fn cancel_exclusion(ref self: T, account: ContractAddress);
    fn apply_exclusion(ref self: T, token: ContractAddress, account: ContractAddress);
    fn exclusion_ready_at(self: @T, account: ContractAddress) -> u64;
    fn transfer_ownership(ref self: T, new_owner: ContractAddress);
    fn accept_ownership(ref self: T);
    fn owner(self: @T) -> ContractAddress;
    fn pending_owner(self: @T) -> ContractAddress;
    fn treasury(self: @T) -> ContractAddress;
    fn creation_paused(self: @T) -> bool;
    fn token_class_hash(self: @T) -> ClassHash;

    fn protocol_bps(self: @T, token: ContractAddress) -> u16;
    fn launch_protocol_bps(self: @T) -> u16;
    fn propose_protocol_bps(ref self: T, bps: u16);
    fn apply_protocol_bps(ref self: T);
    fn pending_protocol_bps(self: @T) -> (u16, u64);
    fn apply_treasury(ref self: T);
    fn pending_treasury(self: @T) -> (ContractAddress, u64);
    fn pool(self: @T, token: ContractAddress) -> (crate::ekubo::PoolKey, crate::ekubo::Bounds);
    fn burned(self: @T, token: ContractAddress) -> u256;
    /// Converts and shares a pool's fees. Only this contract calls it, after a trade.
    fn convert(ref self: T, token: ContractAddress);
    fn quote_token(self: @T) -> ContractAddress;
}

#[derive(Copy, Drop, Serde, starknet::Store)]
pub struct QuoteConfig {
    pub enabled: bool,
    /// Virtual quote reserve new markets start with.
    pub virtual_reserve: u256,
    pub start_tick: i129,
    pub updated_at: u64,
}

#[derive(Copy, Drop, Serde)]
pub struct RegistrySettings {
    pub usd: ContractAddress,
    pub start_value_usd: u256,
    pub min_depth_usd: u256,
    pub activation_delay: u64,
}

#[starknet::interface]
pub trait IQuoteRegistry<T> {
    /// Curve parameters for a new market against `quote`; a zero reserve means not enabled.
    fn launch_params(self: @T, quote: ContractAddress) -> (u256, i129);
    fn config(self: @T, quote: ContractAddress) -> QuoteConfig;
    fn pending_ready_at(self: @T, quote: ContractAddress) -> u64;
    fn is_vetoed(self: @T, quote: ContractAddress) -> bool;
    fn is_anchor(self: @T, token: ContractAddress) -> bool;
    /// What the registry measures with and asks for: the USD token, the value a new market
    /// starts at and the pool depth a proposal needs, both in that token's units.
    fn settings(self: @T) -> RegistrySettings;
    /// USD value, in the USD token's units, of what `pool` holds within 2% of its price.
    fn depth_usd(ref self: T, quote: ContractAddress, pool: crate::ekubo::PoolKey) -> u256;

    // open to anyone
    fn propose(ref self: T, quote: ContractAddress, pool: crate::ekubo::PoolKey);
    fn activate(ref self: T, quote: ContractAddress);
    fn refresh(ref self: T, quote: ContractAddress);

    // owner: can only affect new launches
    fn veto(ref self: T, quote: ContractAddress, vetoed: bool);
    fn disable(ref self: T, quote: ContractAddress);
    fn enable(ref self: T, quote: ContractAddress);
    fn set_manual(ref self: T, quote: ContractAddress, virtual_reserve: u256, start_tick: i129);
    fn set_anchor(ref self: T, token: ContractAddress, allowed: bool);
    fn transfer_ownership(ref self: T, new_owner: ContractAddress);
    fn accept_ownership(ref self: T);
    fn owner(self: @T) -> ContractAddress;
    fn pending_owner(self: @T) -> ContractAddress;
}

#[starknet::interface]
pub trait IBuyback<T> {
    /// Names ETP, once; only the binder set at deployment can.
    fn bind(ref self: T, etp: ContractAddress);
    // open to anyone
    fn collect(ref self: T, quote: ContractAddress);
    fn split(ref self: T, quote: ContractAddress);
    fn collect_etp(ref self: T);
    fn swap_to_strk(ref self: T, quote: ContractAddress, key: crate::ekubo::PoolKey) -> u256;
    fn buy(ref self: T) -> u256;

    fn etp(self: @T) -> ContractAddress;
    /// Quote already split and waiting to buy ETP.
    fn kept(self: @T, quote: ContractAddress) -> u256;
    fn strk_spent(self: @T) -> u256;
    fn etp_bought(self: @T) -> u256;
    fn ration_until(self: @T) -> u64;
}

/// The launchpad's treasury in front of the buyback: protocol fees are shared between the
/// protocol's wallet and the buyback, which splits its part as before; fees in tokens marked
/// direct go to the protocol's wallet whole.
#[starknet::interface]
pub trait IFeeRouter<T> {
    // open to anyone
    /// Pulls the launchpad's protocol fees in `quote` here, then routes them.
    fn collect(ref self: T, quote: ContractAddress) -> u256;
    /// Sends what this contract holds of `quote` where it belongs. Returns the amount sent.
    fn route(ref self: T, quote: ContractAddress) -> u256;

    // owner only
    fn set_direct(ref self: T, quote: ContractAddress, direct: bool);
    /// The share of fees, in basis points, that goes to the buyback; the rest goes to the protocol.
    fn set_buyback_bps(ref self: T, bps: u16);

    fn is_direct(self: @T, quote: ContractAddress) -> bool;
    fn buyback_bps(self: @T) -> u16;
    fn owner(self: @T) -> ContractAddress;
    fn protocol(self: @T) -> ContractAddress;
    fn buyback(self: @T) -> ContractAddress;
}

/// A stop loss and take profit on one coin, for one account. Amounts are what the owner receives
/// for selling all of `amount`, net of every fee; 0 leaves that side off.
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct Order {
    pub amount: u256,
    pub stop_out: u256,
    pub floor_out: u256,
    pub take_out: u256,
    pub expiry: u64,
}

#[starknet::interface]
pub trait IOrders<T> {
    /// Replaces the caller's order on `token`. The caller approves this contract for `amount`
    /// in the same transaction; the tokens stay in its wallet until the order executes.
    fn place(ref self: T, token: ContractAddress, order: Order);
    fn cancel(ref self: T, token: ContractAddress);

    // executor only
    /// Sells the order and pays the owner, if what it receives is at or above `take_out`
    /// (`take`), or between `floor_out` and `stop_out`. Returns what the owner received.
    fn execute(ref self: T, owner: ContractAddress, token: ContractAddress, take: bool) -> u256;

    // owner only
    /// Zero stops every execution.
    fn set_executor(ref self: T, executor: ContractAddress);
    fn transfer_ownership(ref self: T, new_owner: ContractAddress);
    fn accept_ownership(ref self: T);

    fn order(self: @T, owner: ContractAddress, token: ContractAddress) -> Order;
    fn executor(self: @T) -> ContractAddress;
    fn fee_bps(self: @T) -> u16;
    fn owner(self: @T) -> ContractAddress;
    fn pending_owner(self: @T) -> ContractAddress;
}

/// A limit buy or sell of one launchpad coin, for one account. A buy spends `amount_in` of the
/// coin's quote token for at least `min_out` coins; a sell spends `amount_in` coins for at least
/// `min_out` of the quote, net of every fee. A zero owner is no order.
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct Limit {
    pub owner: ContractAddress,
    pub token: ContractAddress,
    pub buy: bool,
    pub amount_in: u256,
    pub min_out: u256,
    pub expiry: u64,
    /// Passed to the launchpad on curve trades; never the owner.
    pub referrer: ContractAddress,
    /// The least fee the order pays, in the quote, fixed when it was placed.
    pub min_fee: u256,
}

#[starknet::interface]
pub trait ILimits<T> {
    /// Places an order for the caller and returns its id. Nothing moves until it executes: the
    /// caller approves this contract for `amount_in` of what the order spends.
    fn place(
        ref self: T,
        token: ContractAddress,
        buy: bool,
        amount_in: u256,
        min_out: u256,
        expiry: u64,
        referrer: ContractAddress,
    ) -> u64;
    fn cancel(ref self: T, id: u64);
    /// Anyone. Fills the order, at least `min_out`, or reverts, leaving it open. Returns what the
    /// owner received.
    fn execute(ref self: T, id: u64) -> u256;
    /// Anyone. Executes each order that would go through and skips the rest. Returns how many
    /// executed.
    fn execute_many(ref self: T, ids: Span<u64>) -> u32;

    // owner only
    /// Stops placing and executing orders. Cancelling never stops.
    /// Owner only, at most 2 STRK. Orders already placed keep the least fee they were placed with.
    fn set_min_fee(ref self: T, min_fee: u256);
    fn set_paused(ref self: T, paused: bool);
    fn transfer_ownership(ref self: T, new_owner: ContractAddress);
    fn accept_ownership(ref self: T);

    fn limit(self: @T, id: u64) -> Limit;
    fn last_id(self: @T) -> u64;
    fn fee_bps(self: @T) -> u16;
    /// The least fee an order placed now pays, in the quote.
    fn min_fee(self: @T) -> u256;
    /// The quote of the coins that take orders.
    fn quote(self: @T) -> ContractAddress;
    fn paused(self: @T) -> bool;
    fn owner(self: @T) -> ContractAddress;
    fn pending_owner(self: @T) -> ContractAddress;
}

/// Coins an account locked until `unlock_at`. Zero amount for none.
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct Lock {
    pub amount: u256,
    pub unlock_at: u64,
}

#[starknet::interface]
pub trait ILocks<T> {
    /// Adds `amount` to the caller's lock on `token` and moves its end to `unlock_at`, which can
    /// only stay or move later. The caller approves this contract for `amount` first.
    fn lock(ref self: T, token: ContractAddress, amount: u256, unlock_at: u64);
    /// Returns the caller's coins once its lock has ended. Their rewards stay to be claimed.
    fn withdraw(ref self: T, token: ContractAddress) -> u256;
    /// Pays the caller the holder rewards its locked coins earned.
    fn claim(ref self: T, token: ContractAddress) -> u256;
    /// Pays `owner` the holder rewards its locked coins earned. Open to anyone, as the coin's own
    /// `claim_for` is, so a keeper can pay lockers as it pays holders: it always pays the owner.
    fn claim_for(ref self: T, owner: ContractAddress, token: ContractAddress) -> u256;

    fn lock_of(self: @T, owner: ContractAddress, token: ContractAddress) -> Lock;
    fn claimable(self: @T, owner: ContractAddress, token: ContractAddress) -> u256;
    /// Everything locked on `token`.
    fn locked(self: @T, token: ContractAddress) -> u256;
    /// Where `token`'s locked coins are held; zero until its first lock.
    fn vault(self: @T, token: ContractAddress) -> ContractAddress;
    fn launchpad(self: @T) -> ContractAddress;
}

/// One coin's locked supply. Only the `Locks` contract that deployed it can change it.
#[starknet::interface]
pub trait ILockVault<T> {
    /// Records coins the locks contract has just moved here for `owner`; returns its lock's
    /// amount after them.
    fn deposit(ref self: T, owner: ContractAddress, amount: u256, unlock_at: u64) -> u256;
    fn withdraw(ref self: T, owner: ContractAddress) -> u256;
    fn claim(ref self: T, owner: ContractAddress) -> u256;

    fn lock_of(self: @T, owner: ContractAddress) -> Lock;
    fn claimable(self: @T, owner: ContractAddress) -> u256;
    fn locked(self: @T) -> u256;
    fn token(self: @T) -> ContractAddress;
}

/// An order on any pair with STRK on one side, for one account: it spends exactly `amount_in`
/// of `sell` for `buy` along `route`, all of it or nothing. It has a take side, a stop side, or
/// both, and the first to execute closes it. Every amount out is what the owner receives, net
/// of every fee.
/// - take: at least `take_out`. Anyone may execute it; it is a limit order, or a take profit.
/// - stop: at least `floor_out`, and only once the price has fallen to `stop_out`. Only the
///   executor may execute it; see `IPairs::execute`.
/// A zero `take_out` or `stop_out` leaves that side unset; `floor_out` is zero without a stop. A
/// zero owner is no order.
#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct PairOrder {
    pub owner: ContractAddress,
    pub sell: ContractAddress,
    pub buy: ContractAddress,
    pub amount_in: u256,
    pub take_out: u256,
    pub stop_out: u256,
    pub floor_out: u256,
    pub expiry: u64,
    /// The order's share of what it trades, in basis points of its STRK side, and its least
    /// fee in STRK; both fixed when it was placed.
    pub fee_bps: u16,
    pub min_fee: u256,
    /// The Ekubo pools it trades through, from `sell` to `buy`: one or two, none with an
    /// extension.
    pub route: Span<crate::ekubo::PoolKey>,
}

/// What the owner has set for one token: a fee other than the default, and the Pragma pair that
/// prices it in USD, which stop sides need on both of an order's tokens to be checked against.
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct Listing {
    pub custom_fee: bool,
    pub fee_bps: u16,
    /// A spot pair such as 'ETH/USD'; zero for none.
    pub feed: felt252,
    /// Fewest sources the feed's median must aggregate for its price to count.
    pub min_sources: u32,
    /// The token's own decimals, read when the feed was set.
    pub decimals: u8,
}

#[starknet::interface]
pub trait IPairs<T> {
    /// Places an order for the caller and returns its id. Nothing moves until it executes: the
    /// caller approves this contract for `amount_in` of `sell`.
    fn place(
        ref self: T,
        sell: ContractAddress,
        buy: ContractAddress,
        amount_in: u256,
        take_out: u256,
        stop_out: u256,
        floor_out: u256,
        expiry: u64,
        route: Span<crate::ekubo::PoolKey>,
    ) -> u64;
    fn cancel(ref self: T, id: u64);
    /// Fills the order's take side (`take`) or its stop side, or reverts, leaving it open.
    /// Returns what the owner received.
    /// - take: anyone; at least `take_out`.
    /// - stop: the executor only; at least `floor_out`. When Pragma prices both tokens, freshly
    ///   and from enough sources, what `amount_in` is worth at that price, net of the order's
    ///   fee, must be at or below `stop_out`. When either price is missing, older than half an
    ///   hour, or from fewer sources than its feed asks, the order falls back on its own band: the
    ///   fill itself at most `stop_out`. A price between fifteen and thirty minutes old holds it.
    ///   Without a price, the executor is trusted down to the floor.
    fn execute(ref self: T, id: u64, take: bool) -> u256;
    /// Anyone. Executes the take side of each order that would go through and skips the rest.
    /// Returns how many executed. Stop sides execute only alone, through `execute`: a token in
    /// another order of a batch runs code that could push a stop's pool just before it.
    fn execute_many(ref self: T, ids: Span<u64>) -> u32;

    // owner only
    /// Zero stops every stop side; take sides go on.
    fn set_executor(ref self: T, executor: ContractAddress);
    fn set_treasury(ref self: T, treasury: ContractAddress);
    /// The fee of orders placed from now on, on tokens without one of their own.
    fn set_fee_bps(ref self: T, fee_bps: u16);
    /// `token`'s own fee for orders placed from now on, or none.
    fn set_token_fee(ref self: T, token: ContractAddress, fee_bps: Option<u16>);
    /// The least fee orders placed from now on pay, in STRK.
    fn set_min_fee(ref self: T, min_fee: u256);
    /// The Pragma pair pricing `token` in USD, which must answer now, fresh; zero removes it.
    fn set_feed(ref self: T, token: ContractAddress, feed: felt252, min_sources: u32);
    /// Stops placing and executing orders. Cancelling never stops.
    fn set_paused(ref self: T, paused: bool);
    fn transfer_ownership(ref self: T, new_owner: ContractAddress);
    fn accept_ownership(ref self: T);

    fn order(self: @T, id: u64) -> PairOrder;
    fn last_id(self: @T) -> u64;
    fn listing(self: @T, token: ContractAddress) -> Listing;
    /// The fee an order on `token` placed now pays, in basis points.
    fn fee_for(self: @T, token: ContractAddress) -> u16;
    fn fee_bps(self: @T) -> u16;
    fn min_fee(self: @T) -> u256;
    fn executor(self: @T) -> ContractAddress;
    fn treasury(self: @T) -> ContractAddress;
    fn strk(self: @T) -> ContractAddress;
    fn paused(self: @T) -> bool;
    fn owner(self: @T) -> ContractAddress;
    fn pending_owner(self: @T) -> ContractAddress;
}
