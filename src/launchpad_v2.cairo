// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (C) 2026 Adrián Vargas Rodríguez (@0xAdrianvrj)
/// Launchpad v2. Same curve and launch options as v1, against STRK only, with one fee for every
/// market and a graduated pool that never holds fees in the token waiting to be sold.
///
/// Every trade pays `FEE_BPS`. On the curve the fee is taken in STRK. In the graduated Ekubo pool
/// buys pay it in STRK and sells in the token. Right after a trade, inside the same transaction,
/// once the fees waiting in the position are worth `MIN_CONVERT_STRK`, this contract (the pool's
/// extension) collects them, sells `ALPHA_BPS` of the token side for STRK in the same pool and
/// keeps the rest in Ekubo Core under an owner nobody can act as, which takes it out of
/// circulation. A conversion runs in its own call: if it fails, it is skipped and the trade
/// stands. The protocol takes a fixed share of volume, set per market at
/// launch; the rest goes to holders and the creator.
///
/// The liquidity is held directly in Ekubo Core, not through a Positions NFT, and there is no
/// code path that removes it. The contract has no upgrade path. The admin can only gate new
/// launches and curve buys, and change the treasury and the protocol share of future launches
/// after a notice period. It cannot pause sells or the pool, move reserves or touch an existing
/// market's fees.
#[starknet::contract]
pub mod LaunchpadV2 {
    use core::num::traits::Zero;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::syscalls::{call_contract_syscall, deploy_syscall};
    use starknet::{
        ClassHash, ContractAddress, SyscallResultTrait, get_block_timestamp, get_caller_address,
        get_contract_address,
    };
    use crate::ekubo::{
        Bounds, CallPoints, Delta, ICoreDispatcher, ICoreDispatcherTrait, ICoreLockDispatcher,
        ICoreLockDispatcherTrait, IExtensionV2, PoolKey, PositionKey, SavedBalanceKey,
        SwapParameters, UpdatePositionParameters,
    };
    use crate::ekubo_math::{
        MAX_TICK, TICK_SPACING, TWO_POW_128, liquidity_for_amounts, sqrt_ratio_of, tick_neg,
        tick_to_sqrt_ratio, value_at,
    };
    use crate::interfaces::{
        FeeRecipient, IERC20Dispatcher, IERC20DispatcherTrait, ILaunchpad, ILaunchpadV2,
        IMemeTokenDispatcher, IMemeTokenDispatcherTrait, IQuoteRegistryDispatcher,
        IQuoteRegistryDispatcherTrait, Market, TokenParams, Vesting, i129,
    };
    use crate::math::{BPS, CURVE_SUPPLY, SUPPLY, buy_cost, buy_out, mul_div, mul_div_up, sell_out};

    /// Fee on every trade, on the curve and in the graduated pool.
    pub const FEE_BPS: u16 = 125;
    /// Protocol share of volume for launches until the owner changes it.
    pub const INITIAL_PROTOCOL_BPS: u16 = 40;
    /// The protocol share is paid in STRK, and a sell only yields ALPHA of its fee in STRK, less
    /// the pool fee on that conversion: ALPHA * FEE * (1 - FEE) = 61.7 bps, with a 5% margin.
    pub const MAX_PROTOCOL_BPS: u16 = 58;
    /// Share of the protocol cut paid to the referrer of a curve trade, in percent.
    pub const REFERRER_SHARE_PCT: u256 = 20;
    /// Buy fee right after launch; falls with the square of the time left to the market fee.
    pub const SNIPER_START_FEE_BPS: u256 = 9_000;
    pub const SNIPER_WINDOW: u64 = 60;
    /// Largest creator buy bundled with the launch: 5% of supply.
    pub const MAX_DEV_BUY: u256 = 50_000_000_000000000000000000;
    /// Largest creator buy when it is locked and released over time: 20% of supply.
    pub const MAX_VESTED_DEV_BUY: u256 = 200_000_000_000000000000000000;
    /// Shortest and longest release period a locked creator buy can have.
    pub const MIN_VESTING: u64 = 604_800;
    pub const MAX_VESTING: u64 = 126_144_000;
    pub const MAX_FEE_RECIPIENTS: u32 = 10;
    pub const MAX_METADATA_URI_LEN: u32 = 256;
    /// Notice before an exclusion, a new treasury or a new protocol share applies.
    pub const NOTICE: u64 = 172_800;
    /// Share of the raised STRK kept by the protocol at graduation, in bps.
    pub const GRADUATION_FEE_BPS: u256 = 100;
    /// Share of a sell's token-side fee sold for STRK; the rest is kept in Core for good.
    pub const ALPHA_BPS: u256 = 5_000;
    /// Holders' part of the pool fees is streamed, so buying in just before a sell gains nothing.
    pub const HOLDER_STREAM: u64 = 600;
    /// A trade triggers a collection once the fees waiting in the position are worth this much
    /// STRK, so it is worth its gas. Anyone can collect smaller amounts with `harvest`.
    pub const MIN_CONVERT_STRK: u256 = 5_000000000000000000;
    /// A conversion moves the pool's sqrt price at most this much (about twice that in price).
    pub const CONVERT_SQRT_STEP_BPS: u256 = 100;

    const GRADUATE: felt252 = 'graduate';
    const CONVERT: felt252 = 'convert';

    #[storage]
    struct Storage {
        owner: ContractAddress,
        pending_owner: ContractAddress,
        treasury: ContractAddress,
        next_treasury: ContractAddress,
        next_treasury_at: u64,
        token_class: ClassHash,
        ekubo_core: ContractAddress,
        strk: ContractAddress,
        creation_paused: bool,
        buys_paused: bool,
        locked: bool,
        /// When a proposed reward exclusion becomes applicable; 0 if none.
        exclusion_ready: Map<ContractAddress, u64>,
        /// Decides the curve parameters of new launches.
        registry: ContractAddress,
        launch_protocol_bps: u16,
        next_protocol_bps: u16,
        next_protocol_bps_at: u64,
        /// The protocol share each market was launched with.
        protocol_bps: Map<ContractAddress, u16>,
        /// Who shares the creator's fees; empty means the creator alone.
        fee_recipient_count: Map<ContractAddress, u32>,
        fee_recipients: Map<(ContractAddress, u32), FeeRecipient>,
        /// Creator fees a recipient is due but the quote token refused to deliver.
        unpaid_recipient_fees: Map<(ContractAddress, u32), u256>,
        /// Creator buys locked at launch, released to the creator over time.
        vestings: Map<ContractAddress, Vesting>,
        markets: Map<ContractAddress, Market>,
        /// Tokens kept in Core for good, per token.
        burned: Map<ContractAddress, u256>,
        creator_fees: Map<ContractAddress, u256>,
        referrer_fees: Map<(ContractAddress, ContractAddress), u256>,
        protocol_fees: Map<ContractAddress, u256>,
        /// Reserves plus unclaimed fees, per quote token.
        liabilities: Map<ContractAddress, u256>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        TokenCreated: TokenCreated,
        Trade: Trade,
        CurveCompleted: CurveCompleted,
        Graduated: Graduated,
        GraduationDeferred: GraduationDeferred,
        ExclusionProposed: ExclusionProposed,
        CreatorBuyLocked: CreatorBuyLocked,
        VestedReleased: VestedReleased,
        CreatorFeesPaid: CreatorFeesPaid,
        Harvested: Harvested,
        ConversionSkipped: ConversionSkipped,
        ReferrerFeesClaimed: ReferrerFeesClaimed,
        ProtocolFeesWithdrawn: ProtocolFeesWithdrawn,
        CreationPaused: CreationPaused,
        BuysPaused: BuysPaused,
        TreasuryProposed: TreasuryProposed,
        TreasuryChanged: TreasuryChanged,
        ProtocolBpsProposed: ProtocolBpsProposed,
        ProtocolBpsChanged: ProtocolBpsChanged,
        RegistryChanged: RegistryChanged,
        OwnershipTransferStarted: OwnershipTransferStarted,
        OwnershipTransferred: OwnershipTransferred,
    }

    #[derive(Drop, starknet::Event)]
    pub struct ReferrerFeesClaimed {
        #[key]
        pub referrer: ContractAddress,
        pub quote: ContractAddress,
        pub amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct ProtocolFeesWithdrawn {
        #[key]
        pub quote: ContractAddress,
        pub treasury: ContractAddress,
        pub amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct CreationPaused {
        pub paused: bool,
    }

    #[derive(Drop, starknet::Event)]
    pub struct BuysPaused {
        pub paused: bool,
    }

    #[derive(Drop, starknet::Event)]
    pub struct TreasuryProposed {
        pub treasury: ContractAddress,
        /// 0 when the proposal was withdrawn.
        pub ready_at: u64,
    }

    #[derive(Drop, starknet::Event)]
    pub struct TreasuryChanged {
        pub treasury: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct ProtocolBpsProposed {
        pub bps: u16,
        pub ready_at: u64,
    }

    #[derive(Drop, starknet::Event)]
    pub struct ProtocolBpsChanged {
        pub bps: u16,
    }

    #[derive(Drop, starknet::Event)]
    pub struct RegistryChanged {
        pub registry: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct OwnershipTransferStarted {
        #[key]
        pub previous_owner: ContractAddress,
        #[key]
        pub new_owner: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct OwnershipTransferred {
        #[key]
        pub previous_owner: ContractAddress,
        #[key]
        pub new_owner: ContractAddress,
    }

    /// Same fields as v1's, so one decoder reads both. `position_id` is always 0.
    #[derive(Drop, starknet::Event)]
    pub struct Graduated {
        #[key]
        pub token: ContractAddress,
        pub position_id: u64,
        pub liquidity: u128,
        pub sqrt_ratio: u256,
        pub quote_deposited: u256,
        pub tokens_deposited: u256,
        pub fee_protocol: u256,
    }

    /// The automatic graduation failed; the market waits for a `graduate` call.
    #[derive(Drop, starknet::Event)]
    pub struct GraduationDeferred {
        #[key]
        pub token: ContractAddress,
    }

    /// v1's fields first, so its decoder still reads them; `bounty` is always 0.
    #[derive(Drop, starknet::Event)]
    pub struct Harvested {
        #[key]
        pub token: ContractAddress,
        pub caller: ContractAddress,
        pub quote_total: u256,
        pub tokens_sold: u256,
        pub fee_protocol: u256,
        pub fee_creator: u256,
        pub fee_holders: u256,
        pub bounty: u256,
        pub tokens_burned: u256,
    }

    /// A collection after a trade failed and was left for the next one.
    #[derive(Drop, starknet::Event)]
    pub struct ConversionSkipped {
        #[key]
        pub token: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct TokenCreated {
        #[key]
        pub token: ContractAddress,
        #[key]
        pub creator: ContractAddress,
        pub quote: ContractAddress,
        pub name: ByteArray,
        pub symbol: ByteArray,
        /// Where the token's image and description live, e.g. ipfs://<cid>.
        pub metadata_uri: ByteArray,
        pub virtual_quote: u256,
        pub fee_bps: u16,
        pub holder_share_bps: u16,
        /// Empty when the creator keeps all of the creator fees.
        pub fee_recipients: Span<FeeRecipient>,
        pub protocol_bps: u16,
    }

    #[derive(Drop, starknet::Event)]
    pub struct CreatorBuyLocked {
        #[key]
        pub token: ContractAddress,
        pub amount: u256,
        pub start: u64,
        pub duration: u64,
    }

    #[derive(Drop, starknet::Event)]
    pub struct VestedReleased {
        #[key]
        pub token: ContractAddress,
        pub amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct CreatorFeesPaid {
        #[key]
        pub token: ContractAddress,
        pub amount: u256,
    }

    /// Carries everything an indexer needs, so it never has to call back.
    #[derive(Drop, starknet::Event)]
    pub struct Trade {
        #[key]
        pub token: ContractAddress,
        #[key]
        pub trader: ContractAddress,
        pub is_buy: bool,
        /// Quote paid by the buyer, or released by the curve before fees on a sell.
        pub quote_amount: u256,
        pub token_amount: u256,
        pub fee_protocol: u256,
        pub fee_creator: u256,
        pub fee_holders: u256,
        pub fee_referrer: u256,
        pub referrer: ContractAddress,
        pub sold: u256,
        pub reserve: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct CurveCompleted {
        #[key]
        pub token: ContractAddress,
        pub reserve: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct ExclusionProposed {
        #[key]
        pub account: ContractAddress,
        /// 0 when the proposal was cancelled.
        pub ready_at: u64,
    }

    #[derive(Copy, Drop)]
    struct FeeSplit {
        protocol: u256,
        creator: u256,
        holders: u256,
        referrer: u256,
    }

    /// What one collection in Core produced.
    #[derive(Copy, Drop, Serde)]
    struct Collected {
        /// STRK fees paid by buys.
        quote_fees: u128,
        /// STRK the sold token-side fees fetched.
        converted: u128,
        sold: u128,
        burned: u128,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        treasury: ContractAddress,
        token_class: ClassHash,
        ekubo_core: ContractAddress,
        registry: ContractAddress,
        strk: ContractAddress,
    ) {
        assert(owner.is_non_zero() && treasury.is_non_zero(), 'zero address');
        assert(strk.is_non_zero() && registry.is_non_zero(), 'zero address');
        self.owner.write(owner);
        self.treasury.write(treasury);
        self.token_class.write(token_class);
        self.ekubo_core.write(ekubo_core);
        self.registry.write(registry);
        self.strk.write(strk);
        self.launch_protocol_bps.write(INITIAL_PROTOCOL_BPS);
        // Graduation pools name this contract as their extension. Core asks it before anyone else
        // opens one, and tells it about every swap; it never calls it about its own actions.
        ICoreDispatcher { contract_address: ekubo_core }
            .set_call_points(
                CallPoints {
                    before_initialize_pool: true,
                    after_initialize_pool: false,
                    before_swap: false,
                    after_swap: true,
                    before_update_position: false,
                    after_update_position: false,
                    before_collect_fees: false,
                    after_collect_fees: false,
                },
            );
    }

    #[generate_trait]
    impl Internal of InternalTrait {
        fn enter(ref self: ContractState) {
            assert(!self.locked.read(), 'reentrant call');
            self.locked.write(true);
        }

        fn exit(ref self: ContractState) {
            self.locked.write(false);
        }

        fn assert_owner(self: @ContractState) {
            assert(get_caller_address() == self.owner.read(), 'only owner');
        }

        fn core(self: @ContractState) -> ICoreLockDispatcher {
            ICoreLockDispatcher { contract_address: self.ekubo_core.read() }
        }

        fn live_market(self: @ContractState, token: ContractAddress) -> Market {
            let market = self.markets.read(token);
            assert(market.quote.is_non_zero(), 'unknown token');
            assert(!market.completed, 'curve completed');
            market
        }

        /// The market fee plus a sniper surcharge that falls with the square of the time left in
        /// the window: most of it is gone within the first blocks.
        fn buy_fee_bps(self: @ContractState, market: @Market) -> u256 {
            let base: u256 = (*market.fee_bps).into();
            let elapsed = get_block_timestamp() - *market.created_at;
            if elapsed >= SNIPER_WINDOW {
                base
            } else {
                let left: u256 = (SNIPER_WINDOW - elapsed).into();
                let window: u256 = SNIPER_WINDOW.into();
                base + (SNIPER_START_FEE_BPS - base) * left * left / (window * window)
            }
        }

        /// Pulls `amount` and rejects tokens that deliver less than they were asked to.
        fn pull(
            ref self: ContractState, quote: ContractAddress, from: ContractAddress, amount: u256,
        ) {
            let token = IERC20Dispatcher { contract_address: quote };
            let this = get_contract_address();
            let before = token.balanceOf(this);
            token.transferFrom(from, this, amount);
            assert(token.balanceOf(this) - before == amount, 'quote transfer mismatch');
        }

        /// Splits `fee` taken on a curve trade of `gross` quote. Anything above the market fee is
        /// sniper surcharge and goes to the protocol.
        fn split(
            self: @ContractState,
            token: ContractAddress,
            market: @Market,
            gross: u256,
            fee: u256,
            trader: ContractAddress,
            referrer: ContractAddress,
        ) -> FeeSplit {
            let market_fee = core::cmp::min(fee, mul_div(gross, (*market.fee_bps).into(), BPS));
            let protocol_bps: u256 = self.protocol_bps.read(token).into();
            let protocol_base = core::cmp::min(market_fee, mul_div(gross, protocol_bps, BPS));
            let community = market_fee - protocol_base;
            let holders = community * (*market.holder_share_bps).into() / BPS;
            let surcharge = fee - market_fee;
            // Referral is open to anyone: a trader can name a second wallet of its own and get
            // this back, a rebate for whoever bothers, accepted for growth.
            let referrer_cut = if referrer.is_non_zero() && referrer != trader {
                protocol_base * REFERRER_SHARE_PCT / 100
            } else {
                0
            };
            FeeSplit {
                protocol: protocol_base - referrer_cut + surcharge,
                creator: community - holders,
                holders,
                referrer: referrer_cut,
            }
        }

        /// Books the fee split. Holder rewards leave the launchpad right away.
        fn book(
            ref self: ContractState,
            token: ContractAddress,
            quote: ContractAddress,
            referrer: ContractAddress,
            s: FeeSplit,
        ) {
            self.protocol_fees.write(quote, self.protocol_fees.read(quote) + s.protocol);
            self.creator_fees.write(token, self.creator_fees.read(token) + s.creator);
            if s.referrer.is_non_zero() {
                self
                    .referrer_fees
                    .write(
                        (referrer, quote), self.referrer_fees.read((referrer, quote)) + s.referrer,
                    );
            }
            if s.holders.is_non_zero() {
                self.send(quote, token, s.holders);
                IMemeTokenDispatcher { contract_address: token }.notify_reward(s.holders, 0);
            }
        }

        fn buy_internal(
            ref self: ContractState,
            token: ContractAddress,
            buyer: ContractAddress,
            quote_in: u256,
            min_tokens_out: u256,
            referrer: ContractAddress,
            // Some(lock) for the creator's buy at launch; lock is how long it vests, 0 for none
            creator_buy: Option<u64>,
        ) -> u256 {
            assert(!self.buys_paused.read(), 'buys paused');
            let mut market = self.live_market(token);
            let fee_bps = if creator_buy.is_some() {
                market.fee_bps.into()
            } else {
                self.buy_fee_bps(@market)
            };
            let vq = market.virtual_quote + market.reserve;
            let remaining = CURVE_SUPPLY - market.sold;

            let mut gross = quote_in;
            let mut fee = mul_div_up(gross, fee_bps, BPS);
            let mut net = gross - fee;
            let mut out = buy_out(vq, market.sold, net);
            if out >= remaining {
                // last buy: take only what the remaining tokens cost and leave the rest with the
                // buyer
                out = remaining;
                net = buy_cost(vq, market.sold, remaining);
                gross = core::cmp::min(quote_in, mul_div_up(net, BPS, BPS - fee_bps));
                assert(gross >= net, 'insufficient quote');
                fee = gross - net;
                market.completed = true;
            }
            assert(out.is_non_zero(), 'zero tokens out');
            assert(out >= min_tokens_out, 'slippage');
            let lock = match creator_buy {
                Option::Some(lock) => {
                    let cap = if lock == 0 {
                        MAX_DEV_BUY
                    } else {
                        MAX_VESTED_DEV_BUY
                    };
                    assert(out <= cap, 'dev buy too large');
                    lock
                },
                Option::None => 0,
            };

            self.pull(market.quote, buyer, gross);
            market.reserve += net;
            market.sold += out;
            self.markets.write(token, market);
            let split = self.split(token, @market, gross, fee, buyer, referrer);
            self
                .liabilities
                .write(market.quote, self.liabilities.read(market.quote) + gross - split.holders);
            // holders are paid before the buyer receives tokens, so a buyer never shares in its own
            // fee
            self.book(token, market.quote, referrer, split);
            if lock == 0 {
                IMemeTokenDispatcher { contract_address: token }.transfer(buyer, out);
            } else {
                // a locked creator buy stays here and is released over the vesting period
                let start = get_block_timestamp();
                self
                    .vestings
                    .write(token, Vesting { total: out, released: 0, start, duration: lock });
                self.emit(CreatorBuyLocked { token, amount: out, start, duration: lock });
            }

            self
                .emit(
                    Trade {
                        token,
                        trader: buyer,
                        is_buy: true,
                        quote_amount: gross,
                        token_amount: out,
                        fee_protocol: split.protocol,
                        fee_creator: split.creator,
                        fee_holders: split.holders,
                        fee_referrer: split.referrer,
                        referrer,
                        sold: market.sold,
                        reserve: market.reserve,
                    },
                );
            if market.completed {
                self.emit(CurveCompleted { token, reserve: market.reserve });
                // Graduate in the same transaction. It runs as a call to ourselves so that
                // a failure on the Ekubo side rolls back only the graduation: the buy
                // stands and anyone can call `graduate` later.
                let mut calldata = array![];
                token.serialize(ref calldata);
                let result = call_contract_syscall(
                    get_contract_address(), selector!("graduate"), calldata.span(),
                );
                if result.is_err() {
                    self.emit(GraduationDeferred { token });
                }
            }
            out
        }

        /// Pool and position for a market. Ekubo orders the pair by address, so the
        /// range "start price and up" flips when the token sorts after the quote.
        fn pool_of(
            self: @ContractState, token: ContractAddress, market: @Market,
        ) -> (PoolKey, Bounds, bool) {
            let quote = *market.quote;
            let token_felt: felt252 = token.into();
            let quote_felt: felt252 = quote.into();
            let token_is_0 = Into::<felt252, u256>::into(token_felt) < quote_felt.into();
            let fee: u128 = mul_div((*market.fee_bps).into(), TWO_POW_128, BPS).try_into().unwrap();
            let max = i129 { mag: MAX_TICK / TICK_SPACING * TICK_SPACING, sign: false };
            let start = *market.start_tick;
            if token_is_0 {
                (
                    PoolKey {
                        token0: token,
                        token1: quote,
                        fee,
                        tick_spacing: TICK_SPACING,
                        extension: get_contract_address(),
                    },
                    Bounds { lower: start, upper: max },
                    true,
                )
            } else {
                (
                    PoolKey {
                        token0: quote,
                        token1: token,
                        fee,
                        tick_spacing: TICK_SPACING,
                        extension: get_contract_address(),
                    },
                    Bounds { lower: tick_neg(max), upper: tick_neg(start) },
                    false,
                )
            }
        }

        /// Transfers and insists the token reports success.
        fn send(self: @ContractState, token: ContractAddress, to: ContractAddress, amount: u256) {
            assert(
                IERC20Dispatcher { contract_address: token }.transfer(to, amount),
                'transfer failed',
            );
        }

        fn pay(ref self: ContractState, quote: ContractAddress, to: ContractAddress, amount: u256) {
            if amount.is_non_zero() {
                self.liabilities.write(quote, self.liabilities.read(quote) - amount);
                self.send(quote, to, amount);
            }
        }

        /// `pay` that reports a refusal instead of reverting, so one payee that cannot receive
        /// does not hold up the others.
        fn try_pay(
            ref self: ContractState, quote: ContractAddress, to: ContractAddress, amount: u256,
        ) -> bool {
            let mut calldata = array![];
            to.serialize(ref calldata);
            amount.serialize(ref calldata);
            let paid = match call_contract_syscall(quote, selector!("transfer"), calldata.span()) {
                Result::Ok(ret) => ret.len() == 1 && *ret.at(0) == 1,
                Result::Err(_) => false,
            };
            if paid {
                self.liabilities.write(quote, self.liabilities.read(quote) - amount);
            }
            paid
        }

        /// Collects a graduated pool's fees in Core, converts part of the token side and shares
        /// out the STRK. The caller holds the reentrancy lock.
        fn collect(ref self: ContractState, token: ContractAddress) -> u256 {
            let market = self.markets.read(token);
            assert(market.graduated, 'not graduated');
            let mut data = array![CONVERT];
            token.serialize(ref data);
            let mut result = self.core().lock(data.span());
            let c: Collected = Serde::deserialize(ref result).unwrap();

            let quote_fees: u256 = c.quote_fees.into();
            let converted: u256 = c.converted.into();
            // The protocol takes its bps of volume. A buy's fee is all STRK, so that is
            // protocol / fee of it; a sell's fee is ALPHA STRK, so the protocol needs
            // protocol / (fee * ALPHA) of what it fetched.
            let protocol_bps: u256 = self.protocol_bps.read(token).into();
            let fee_bps: u256 = market.fee_bps.into();
            let from_sells = core::cmp::min(
                converted, mul_div(converted, protocol_bps * BPS, fee_bps * ALPHA_BPS),
            );
            let protocol = mul_div(quote_fees, protocol_bps, fee_bps) + from_sells;
            let total = quote_fees + converted;
            let community = total - protocol;
            let holders = community * market.holder_share_bps.into() / BPS;
            let creator = community - holders;
            let quote = market.quote;
            self.protocol_fees.write(quote, self.protocol_fees.read(quote) + protocol);
            self.creator_fees.write(token, self.creator_fees.read(token) + creator);
            self.liabilities.write(quote, self.liabilities.read(quote) + protocol + creator);
            if holders.is_non_zero() {
                self.send(quote, token, holders);
                IMemeTokenDispatcher { contract_address: token }
                    .notify_reward(holders, HOLDER_STREAM);
            }
            if c.burned != 0 {
                self.burned.write(token, self.burned.read(token) + c.burned.into());
            }
            self
                .emit(
                    Harvested {
                        token,
                        caller: get_caller_address(),
                        quote_total: total,
                        tokens_sold: c.sold.into(),
                        fee_protocol: protocol,
                        fee_creator: creator,
                        fee_holders: holders,
                        bounty: 0,
                        tokens_burned: c.burned.into(),
                    },
                );
            total
        }

        /// Inside `lock`: opens the market's position at the curve's final price.
        fn lock_graduate(ref self: ContractState, token: ContractAddress) -> Span<felt252> {
            let market = self.markets.read(token);
            let core = self.core();
            let (key, bounds, token_is_0) = self.pool_of(token, @market);
            let lp_tokens = SUPPLY - CURVE_SUPPLY;
            let fee = market.reserve * GRADUATION_FEE_BPS / BPS;
            let quote_in = market.reserve - fee;
            let vq_end = market.virtual_quote + market.reserve;
            let target = if token_is_0 {
                sqrt_ratio_of(vq_end, lp_tokens)
            } else {
                sqrt_ratio_of(lp_tokens, vq_end)
            };
            // The pool is empty, so its price moves to the target for free.
            let price = ICoreDispatcher { contract_address: core.contract_address }
                .get_pool_price(key)
                .sqrt_ratio;
            let none = i129 { mag: 0, sign: false };
            let mut walked = Delta { amount0: none, amount1: none };
            if price != target {
                walked = core
                    .swap(
                        key,
                        SwapParameters {
                            amount: i129 { mag: quote_in.try_into().unwrap(), sign: false },
                            is_token1: token_is_0,
                            sqrt_ratio_limit: target,
                            skip_ahead: 0,
                        },
                    );
            }
            let (amount0, amount1) = if token_is_0 {
                (lp_tokens, quote_in)
            } else {
                (quote_in, lp_tokens)
            };
            let liquidity = liquidity_for_amounts(
                target,
                tick_to_sqrt_ratio(bounds.lower),
                tick_to_sqrt_ratio(bounds.upper),
                amount0,
                amount1,
            );
            assert(liquidity != 0, 'no liquidity');
            let added = core
                .update_position(
                    key,
                    UpdatePositionParameters {
                        salt: 0, bounds, liquidity_delta: i129 { mag: liquidity, sign: false },
                    },
                );
            let owed0 = owed(walked.amount0, added.amount0);
            let owed1 = owed(walked.amount1, added.amount1);
            let (tokens_paid, quote_paid) = if token_is_0 {
                (owed0, owed1)
            } else {
                (owed1, owed0)
            };
            assert(tokens_paid <= lp_tokens && quote_paid <= quote_in, 'graduation overpaid');
            self.settle(token, tokens_paid);
            self.settle(market.quote, quote_paid);
            let mut out = array![];
            liquidity.serialize(ref out);
            target.serialize(ref out);
            quote_paid.serialize(ref out);
            tokens_paid.serialize(ref out);
            out.span()
        }

        /// Pays Core exactly `amount`: it takes the whole allowance and checks it arrived.
        fn settle(ref self: ContractState, token: ContractAddress, amount: u256) {
            if amount.is_non_zero() {
                let core = self.ekubo_core.read();
                IERC20Dispatcher { contract_address: token }.approve(core, amount);
                ICoreLockDispatcher { contract_address: core }.pay(token);
            }
        }

        /// Inside `lock`: collects the position's fees, sells ALPHA of the token side in the
        /// same pool, keeps the rest in Core under the zero owner and withdraws the STRK.
        fn lock_convert(ref self: ContractState, token: ContractAddress) -> Span<felt252> {
            let market = self.markets.read(token);
            let core = self.core();
            let (key, bounds, token_is_0) = self.pool_of(token, @market);
            let fees = core.collect_fees(key, 0, bounds);
            let (token_fees, quote_fees) = if token_is_0 {
                (fees.amount0.mag, fees.amount1.mag)
            } else {
                (fees.amount1.mag, fees.amount0.mag)
            };
            let to_sell: u128 = (token_fees.into() * ALPHA_BPS / BPS).try_into().unwrap();
            let mut sold: u128 = 0;
            let mut converted: u128 = 0;
            if to_sell != 0 {
                match self.convert_limit(key, bounds, token_is_0) {
                    Option::Some(limit) => {
                        let swapped = core
                            .swap(
                                key,
                                SwapParameters {
                                    amount: i129 { mag: to_sell, sign: false },
                                    is_token1: !token_is_0,
                                    sqrt_ratio_limit: limit,
                                    skip_ahead: 0,
                                },
                            );
                        let (token_leg, quote_leg) = if token_is_0 {
                            (swapped.amount0, swapped.amount1)
                        } else {
                            (swapped.amount1, swapped.amount0)
                        };
                        sold = token_leg.mag;
                        converted = quote_leg.mag;
                    },
                    Option::None => {},
                }
            }
            // what was not sold, at the limit or with nothing to sell into, is kept for good
            let burned = token_fees - sold;
            if burned != 0 {
                core.save(SavedBalanceKey { owner: Zero::zero(), token, salt: 0 }, burned);
            }
            let quote_out = quote_fees + converted;
            if quote_out != 0 {
                core.withdraw(market.quote, get_contract_address(), quote_out);
            }
            let mut out = array![];
            Collected { quote_fees, converted, sold, burned }.serialize(ref out);
            out.span()
        }

        /// The furthest a conversion may push the price, or None when the position has no
        /// liquidity left in the direction of a sale.
        fn convert_limit(
            self: @ContractState, key: PoolKey, bounds: Bounds, token_is_0: bool,
        ) -> Option<u256> {
            let core = ICoreDispatcher { contract_address: self.ekubo_core.read() };
            if core.get_pool_liquidity(key) == 0 {
                return Option::None;
            }
            let price = core.get_pool_price(key).sqrt_ratio;
            // selling the token moves the price toward the token's own end of the range
            if token_is_0 {
                let floor = tick_to_sqrt_ratio(bounds.lower);
                if price <= floor {
                    return Option::None;
                }
                Option::Some(core::cmp::max(price * (BPS - CONVERT_SQRT_STEP_BPS) / BPS, floor))
            } else {
                let ceiling = tick_to_sqrt_ratio(bounds.upper);
                if price >= ceiling {
                    return Option::None;
                }
                Option::Some(core::cmp::min(price * (BPS + CONVERT_SQRT_STEP_BPS) / BPS, ceiling))
            }
        }

        /// The fees waiting in a graduated market's position: token side, then STRK side.
        fn waiting_fees(self: @ContractState, token: ContractAddress) -> (u128, u128) {
            let market = self.markets.read(token);
            if !market.graduated {
                return (0, 0);
            }
            let (key, bounds, token_is_0) = self.pool_of(token, @market);
            let fees = self
                .core()
                .get_position_with_fees(
                    key, PositionKey { salt: 0, owner: get_contract_address(), bounds },
                );
            if token_is_0 {
                (fees.fees0, fees.fees1)
            } else {
                (fees.fees1, fees.fees0)
            }
        }
    }

    /// What the locker owes for one token after two deltas, which must not leave it owed.
    fn owed(a: i129, b: i129) -> u256 {
        let a_signed: felt252 = if a.sign {
            -a.mag.into()
        } else {
            a.mag.into()
        };
        let b_signed: felt252 = if b.sign {
            -b.mag.into()
        } else {
            b.mag.into()
        };
        let total = a_signed + b_signed;
        let as_u256: u256 = total.into();
        assert(as_u256 < TWO_POW_128, 'unexpected credit');
        as_u256
    }

    #[external(v0)]
    fn locked(ref self: ContractState, id: u32, data: Span<felt252>) -> Span<felt252> {
        assert(get_caller_address() == self.ekubo_core.read(), 'only core');
        let action = *data.at(0);
        let token: ContractAddress = (*data.at(1)).try_into().unwrap();
        if action == GRADUATE {
            self.lock_graduate(token)
        } else {
            assert(action == CONVERT, 'unknown action');
            self.lock_convert(token)
        }
    }

    #[abi(embed_v0)]
    impl LaunchpadImpl of ILaunchpad<ContractState> {
        fn create_token(ref self: ContractState, params: TokenParams) -> ContractAddress {
            self.enter();
            assert(!self.creation_paused.read(), 'creation paused');
            let TokenParams {
                name,
                symbol,
                metadata_uri,
                quote,
                fee_bps,
                holder_share_bps,
                fee_recipients,
                dev_buy_quote_in,
                dev_vesting_seconds,
                salt,
            } = params;
            assert(quote == self.strk.read(), 'only STRK');
            let (virtual_quote, start_tick) = IQuoteRegistryDispatcher {
                contract_address: self.registry.read(),
            }
                .launch_params(quote);
            assert(virtual_quote.is_non_zero(), 'quote not enabled');
            assert(fee_bps == FEE_BPS, 'invalid fee');
            assert(holder_share_bps.into() <= BPS, 'invalid holder share');
            assert(name.len() > 0 && name.len() <= 32, 'invalid name');
            assert(symbol.len() > 0 && symbol.len() <= 12, 'invalid symbol');
            assert(metadata_uri.len() <= MAX_METADATA_URI_LEN, 'metadata uri too long');
            if dev_vesting_seconds != 0 {
                assert(dev_buy_quote_in.is_non_zero(), 'nothing to vest');
                assert(
                    dev_vesting_seconds >= MIN_VESTING && dev_vesting_seconds <= MAX_VESTING,
                    'invalid vesting',
                );
            }

            let creator = get_caller_address();
            let mut calldata = array![];
            name.serialize(ref calldata);
            symbol.serialize(ref calldata);
            metadata_uri.serialize(ref calldata);
            quote.serialize(ref calldata);
            get_contract_address().serialize(ref calldata);
            self.ekubo_core.read().serialize(ref calldata);
            // the creator is part of the salt, so nobody can take a pending launch's address
            let salt = core::poseidon::poseidon_hash_span(array![creator.into(), salt].span());
            let (token, _) = deploy_syscall(self.token_class.read(), salt, calldata.span(), false)
                .unwrap_syscall();

            // creator fees go to the creator unless a split is given; a split has to add up
            assert(fee_recipients.len() <= MAX_FEE_RECIPIENTS, 'too many fee recipients');
            let mut total_share: u32 = 0;
            let mut index: u32 = 0;
            for entry in fee_recipients.span() {
                assert(
                    (*entry.recipient).is_non_zero() && *entry.share_bps != 0,
                    'invalid fee recipient',
                );
                total_share += (*entry.share_bps).into();
                self.fee_recipients.write((token, index), *entry);
                index += 1;
            }
            assert(index == 0 || total_share == 10_000, 'fee shares must total 100%');
            self.fee_recipient_count.write(token, index);

            let protocol_bps = self.launch_protocol_bps.read();
            self.protocol_bps.write(token, protocol_bps);
            self
                .markets
                .write(
                    token,
                    Market {
                        quote,
                        creator,
                        virtual_quote,
                        reserve: 0,
                        sold: 0,
                        created_at: get_block_timestamp(),
                        fee_bps,
                        holder_share_bps,
                        completed: false,
                        graduated: false,
                        start_tick,
                    },
                );
            self
                .emit(
                    TokenCreated {
                        token,
                        creator,
                        quote,
                        name,
                        symbol,
                        metadata_uri,
                        virtual_quote,
                        fee_bps,
                        holder_share_bps,
                        fee_recipients: fee_recipients.span(),
                        protocol_bps,
                    },
                );
            if dev_buy_quote_in.is_non_zero() {
                self
                    .buy_internal(
                        token,
                        creator,
                        dev_buy_quote_in,
                        0,
                        Zero::zero(),
                        Option::Some(dev_vesting_seconds),
                    );
            }
            self.exit();
            token
        }

        fn buy(
            ref self: ContractState,
            token: ContractAddress,
            quote_in: u256,
            min_tokens_out: u256,
            referrer: ContractAddress,
            deadline: u64,
        ) -> u256 {
            self.enter();
            assert(get_block_timestamp() <= deadline, 'expired');
            let out = self
                .buy_internal(
                    token, get_caller_address(), quote_in, min_tokens_out, referrer, Option::None,
                );
            self.exit();
            out
        }

        fn sell(
            ref self: ContractState,
            token: ContractAddress,
            tokens_in: u256,
            min_quote_out: u256,
            referrer: ContractAddress,
            deadline: u64,
        ) -> u256 {
            self.enter();
            assert(get_block_timestamp() <= deadline, 'expired');
            // A sold-out curve whose graduation failed can still be sold back into, so the
            // reserve is never stranded behind Ekubo. That reopens the curve.
            let mut market = self.markets.read(token);
            assert(market.quote.is_non_zero(), 'unknown token');
            assert(!market.graduated, 'graduated');
            assert(tokens_in.is_non_zero() && tokens_in <= market.sold, 'invalid amount');
            let seller = get_caller_address();

            let gross = sell_out(market.virtual_quote + market.reserve, market.sold, tokens_in);
            assert(gross <= market.reserve, 'reserve underflow');
            let fee = mul_div_up(gross, market.fee_bps.into(), BPS);
            let net = gross - fee;
            assert(net >= min_quote_out, 'slippage');

            IMemeTokenDispatcher { contract_address: token }
                .transfer_from(seller, get_contract_address(), tokens_in);
            market.reserve -= gross;
            market.sold -= tokens_in;
            market.completed = false;
            self.markets.write(token, market);
            let split = self.split(token, @market, gross, fee, seller, referrer);
            self
                .liabilities
                .write(market.quote, self.liabilities.read(market.quote) - split.holders);
            self.book(token, market.quote, referrer, split);
            self.pay(market.quote, seller, net);

            self
                .emit(
                    Trade {
                        token,
                        trader: seller,
                        is_buy: false,
                        quote_amount: gross,
                        token_amount: tokens_in,
                        fee_protocol: split.protocol,
                        fee_creator: split.creator,
                        fee_holders: split.holders,
                        fee_referrer: split.referrer,
                        referrer,
                        sold: market.sold,
                        reserve: market.reserve,
                    },
                );
            self.exit();
            net
        }

        /// Pays out the creator fees accrued so far. Anyone can call it; the money only
        /// ever goes to the creator, or to the recipients fixed at launch. Returns what
        /// was paid.
        fn claim_creator_fees(ref self: ContractState, token: ContractAddress) -> u256 {
            self.enter();
            let market = self.markets.read(token);
            assert(market.quote.is_non_zero(), 'unknown token');
            let amount = self.creator_fees.read(token);
            self.creator_fees.write(token, 0);
            let count = self.fee_recipient_count.read(token);
            let mut paid = 0;
            if count == 0 {
                self.pay(market.quote, market.creator, amount);
                paid = amount;
            } else {
                let mut left = amount;
                let mut index: u32 = 0;
                while index != count {
                    let entry = self.fee_recipients.read((token, index));
                    // the last recipient takes what rounding left over
                    let share = if index + 1 == count {
                        left
                    } else {
                        amount * entry.share_bps.into() / BPS
                    };
                    left -= share;
                    // a share the token will not deliver stays owed and is tried again next time
                    let due = self.unpaid_recipient_fees.read((token, index)) + share;
                    if due.is_non_zero() {
                        let delivered = self.try_pay(market.quote, entry.recipient, due);
                        self
                            .unpaid_recipient_fees
                            .write((token, index), if delivered {
                                0
                            } else {
                                due
                            });
                        if delivered {
                            paid += due;
                        }
                    }
                    index += 1;
                }
            }
            if paid.is_non_zero() {
                self.emit(CreatorFeesPaid { token, amount: paid });
            }
            self.exit();
            paid
        }

        /// Sends the creator whatever part of a locked launch buy has vested. Anyone can call it.
        fn release_vested(ref self: ContractState, token: ContractAddress) -> u256 {
            self.enter();
            let mut vesting = self.vestings.read(token);
            let elapsed = core::cmp::min(get_block_timestamp() - vesting.start, vesting.duration);
            let vested = if vesting.duration == 0 {
                0
            } else {
                vesting.total * elapsed.into() / vesting.duration.into()
            };
            let amount = vested - vesting.released;
            if amount.is_non_zero() {
                vesting.released = vested;
                self.vestings.write(token, vesting);
                IMemeTokenDispatcher { contract_address: token }
                    .transfer(self.markets.read(token).creator, amount);
                self.emit(VestedReleased { token, amount });
            }
            self.exit();
            amount
        }

        fn vesting(self: @ContractState, token: ContractAddress) -> Vesting {
            self.vestings.read(token)
        }

        fn fee_recipients(self: @ContractState, token: ContractAddress) -> Array<FeeRecipient> {
            let mut list = array![];
            let count = self.fee_recipient_count.read(token);
            let mut index: u32 = 0;
            while index != count {
                list.append(self.fee_recipients.read((token, index)));
                index += 1;
            }
            list
        }

        fn claim_referrer_fees(ref self: ContractState, quote: ContractAddress) -> u256 {
            self.enter();
            let referrer = get_caller_address();
            let amount = self.referrer_fees.read((referrer, quote));
            self.referrer_fees.write((referrer, quote), 0);
            self.pay(quote, referrer, amount);
            if amount.is_non_zero() {
                self.emit(ReferrerFeesClaimed { referrer, quote, amount });
            }
            self.exit();
            amount
        }

        /// Anyone can push accrued protocol fees to the treasury.
        fn withdraw_protocol_fees(ref self: ContractState, quote: ContractAddress) -> u256 {
            self.enter();
            let amount = self.protocol_fees.read(quote);
            self.protocol_fees.write(quote, 0);
            let treasury = self.treasury.read();
            self.pay(quote, treasury, amount);
            if amount.is_non_zero() {
                self.emit(ProtocolFeesWithdrawn { quote, treasury, amount });
            }
            self.exit();
            amount
        }

        /// Opens the graduated pool at the curve's final price and deposits the raise and the
        /// remaining tokens into a position held directly in Ekubo Core, for good.
        fn graduate(ref self: ContractState, token: ContractAddress) {
            // the completing buy calls this on itself and already holds the lock
            let from_self = get_caller_address() == get_contract_address();
            if !from_self {
                self.enter();
            }
            let mut market = self.markets.read(token);
            assert(market.completed, 'curve not completed');
            assert(!market.graduated, 'already graduated');
            let meme = IMemeTokenDispatcher { contract_address: token };
            let (key, bounds, token_is_0) = self.pool_of(token, @market);
            meme.set_graduated();

            // Nobody else can open this pool (`before_initialize_pool`), so it is empty until the
            // deposit and its price moves for free. Open it at the end of the position nearest
            // the target, the start price, and walk it from there inside the lock.
            let near = if token_is_0 {
                bounds.lower
            } else {
                bounds.upper
            };
            ICoreDispatcher { contract_address: self.ekubo_core.read() }.initialize_pool(key, near);
            let mut data = array![GRADUATE];
            token.serialize(ref data);
            let mut result = self.core().lock(data.span());
            let liquidity: u128 = Serde::deserialize(ref result).unwrap();
            let target: u256 = Serde::deserialize(ref result).unwrap();
            let quote_paid: u256 = Serde::deserialize(ref result).unwrap();
            let tokens_paid: u256 = Serde::deserialize(ref result).unwrap();

            let fee = market.reserve * GRADUATION_FEE_BPS / BPS;
            let quote_in = market.reserve - fee;
            // Rounding leaves a sliver of either side out of the position. Tokens stay here for
            // good; quote goes to holders.
            let quote_left = quote_in - quote_paid;
            if quote_left.is_non_zero() {
                self.send(market.quote, token, quote_left);
                meme.notify_reward(quote_left, HOLDER_STREAM);
            }
            self
                .liabilities
                .write(market.quote, self.liabilities.read(market.quote) - market.reserve + fee);
            self.protocol_fees.write(market.quote, self.protocol_fees.read(market.quote) + fee);
            market.reserve = 0;
            market.graduated = true;
            self.markets.write(token, market);
            self
                .emit(
                    Graduated {
                        token,
                        position_id: 0,
                        liquidity,
                        sqrt_ratio: target,
                        quote_deposited: quote_paid,
                        tokens_deposited: tokens_paid,
                        fee_protocol: fee,
                    },
                );
            if !from_self {
                self.exit();
            }
        }

        /// Collects and shares a graduated pool's fees now, without waiting for a sell. Anyone
        /// can call it; there is no bounty and it never holds fees back. Returns the STRK shared.
        fn harvest(ref self: ContractState, token: ContractAddress) -> u256 {
            self.enter();
            let total = self.collect(token);
            self.exit();
            total
        }

        fn market(self: @ContractState, token: ContractAddress) -> Market {
            self.markets.read(token)
        }

        fn current_buy_fee_bps(self: @ContractState, token: ContractAddress) -> u16 {
            self.buy_fee_bps(@self.markets.read(token)).try_into().unwrap()
        }

        fn quote_buy(self: @ContractState, token: ContractAddress, quote_in: u256) -> u256 {
            let market = self.live_market(token);
            let net = quote_in - mul_div_up(quote_in, self.buy_fee_bps(@market), BPS);
            core::cmp::min(
                buy_out(market.virtual_quote + market.reserve, market.sold, net),
                CURVE_SUPPLY - market.sold,
            )
        }

        fn quote_sell(self: @ContractState, token: ContractAddress, tokens_in: u256) -> u256 {
            // like `sell`, this still answers for a sold-out curve that has not graduated
            let market = self.markets.read(token);
            assert(market.quote.is_non_zero(), 'unknown token');
            assert(!market.graduated, 'graduated');
            let gross = sell_out(market.virtual_quote + market.reserve, market.sold, tokens_in);
            gross - mul_div_up(gross, market.fee_bps.into(), BPS)
        }

        fn creator_fees(self: @ContractState, token: ContractAddress) -> u256 {
            self.creator_fees.read(token)
        }

        fn referrer_fees(
            self: @ContractState, referrer: ContractAddress, quote: ContractAddress,
        ) -> u256 {
            self.referrer_fees.read((referrer, quote))
        }

        fn protocol_fees(self: @ContractState, quote: ContractAddress) -> u256 {
            self.protocol_fees.read(quote)
        }

        fn liabilities(self: @ContractState, quote: ContractAddress) -> u256 {
            self.liabilities.read(quote)
        }

        fn registry(self: @ContractState) -> ContractAddress {
            self.registry.read()
        }

        fn position_id(self: @ContractState, token: ContractAddress) -> u64 {
            0
        }

        fn pending_token_fees(self: @ContractState, token: ContractAddress) -> u256 {
            let (token_fees, _) = self.waiting_fees(token);
            token_fees.into()
        }

        /// Points new launches at another registry. Existing markets keep the
        /// parameters they were created with.
        fn set_registry(ref self: ContractState, registry: ContractAddress) {
            self.assert_owner();
            assert(registry.is_non_zero(), 'zero registry');
            self.registry.write(registry);
            self.emit(RegistryChanged { registry });
        }

        fn set_creation_paused(ref self: ContractState, paused: bool) {
            self.assert_owner();
            self.creation_paused.write(paused);
            self.emit(CreationPaused { paused });
        }

        /// Proposes a new treasury; `apply_treasury` makes it current after the notice period.
        /// A zero address withdraws the proposal.
        fn set_treasury(ref self: ContractState, treasury: ContractAddress) {
            self.assert_owner();
            let ready_at = if treasury.is_zero() {
                0
            } else {
                get_block_timestamp() + NOTICE
            };
            self.next_treasury.write(treasury);
            self.next_treasury_at.write(ready_at);
            self.emit(TreasuryProposed { treasury, ready_at });
        }

        /// Emergency brake for a launch. Stops curve buys only; selling on the curve, the
        /// graduated pool, claims and graduation stay open, so nobody can be trapped.
        fn set_buys_paused(ref self: ContractState, paused: bool) {
            self.assert_owner();
            self.buys_paused.write(paused);
            self.emit(BuysPaused { paused });
        }

        /// Starts the notice period for excluding `account` from holder rewards. Meant
        /// for infrastructure that holds tokens but can never claim, such as other
        /// pools or lending markets, whose share would otherwise be lost to holders.
        fn propose_exclusion(ref self: ContractState, account: ContractAddress) {
            self.assert_owner();
            let ready_at = get_block_timestamp() + NOTICE;
            self.exclusion_ready.write(account, ready_at);
            self.emit(ExclusionProposed { account, ready_at });
        }

        fn cancel_exclusion(ref self: ContractState, account: ContractAddress) {
            self.assert_owner();
            self.exclusion_ready.write(account, 0);
            self.emit(ExclusionProposed { account, ready_at: 0 });
        }

        /// Applies a matured exclusion to one token. Anyone can call it. Rewards the
        /// account already earned stay claimable.
        fn apply_exclusion(
            ref self: ContractState, token: ContractAddress, account: ContractAddress,
        ) {
            let ready_at = self.exclusion_ready.read(account);
            assert(ready_at != 0 && get_block_timestamp() >= ready_at, 'exclusion not ready');
            assert(self.markets.read(token).quote.is_non_zero(), 'unknown token');
            IMemeTokenDispatcher { contract_address: token }.exclude(account);
        }

        fn exclusion_ready_at(self: @ContractState, account: ContractAddress) -> u64 {
            self.exclusion_ready.read(account)
        }

        fn transfer_ownership(ref self: ContractState, new_owner: ContractAddress) {
            self.assert_owner();
            self.pending_owner.write(new_owner);
            self.emit(OwnershipTransferStarted { previous_owner: get_caller_address(), new_owner });
        }

        /// The new owner has to accept, so ownership cannot go to a wrong address.
        fn accept_ownership(ref self: ContractState) {
            let caller = get_caller_address();
            assert(
                caller.is_non_zero() && caller == self.pending_owner.read(), 'not pending owner',
            );
            let previous_owner = self.owner.read();
            self.owner.write(caller);
            self.pending_owner.write(Zero::zero());
            self.emit(OwnershipTransferred { previous_owner, new_owner: caller });
        }

        fn owner(self: @ContractState) -> ContractAddress {
            self.owner.read()
        }

        fn pending_owner(self: @ContractState) -> ContractAddress {
            self.pending_owner.read()
        }

        fn treasury(self: @ContractState) -> ContractAddress {
            self.treasury.read()
        }

        fn creation_paused(self: @ContractState) -> bool {
            self.creation_paused.read()
        }

        fn buys_paused(self: @ContractState) -> bool {
            self.buys_paused.read()
        }

        fn token_class_hash(self: @ContractState) -> ClassHash {
            self.token_class.read()
        }
    }

    #[abi(embed_v0)]
    impl LaunchpadV2Impl of ILaunchpadV2<ContractState> {
        fn protocol_bps(self: @ContractState, token: ContractAddress) -> u16 {
            self.protocol_bps.read(token)
        }

        fn launch_protocol_bps(self: @ContractState) -> u16 {
            self.launch_protocol_bps.read()
        }

        /// Existing markets keep the share they were launched with.
        fn propose_protocol_bps(ref self: ContractState, bps: u16) {
            self.assert_owner();
            assert(bps <= MAX_PROTOCOL_BPS, 'protocol share too high');
            let ready_at = get_block_timestamp() + NOTICE;
            self.next_protocol_bps.write(bps);
            self.next_protocol_bps_at.write(ready_at);
            self.emit(ProtocolBpsProposed { bps, ready_at });
        }

        fn apply_protocol_bps(ref self: ContractState) {
            let ready_at = self.next_protocol_bps_at.read();
            assert(ready_at != 0 && get_block_timestamp() >= ready_at, 'not ready');
            let bps = self.next_protocol_bps.read();
            self.launch_protocol_bps.write(bps);
            self.next_protocol_bps_at.write(0);
            self.emit(ProtocolBpsChanged { bps });
        }

        fn pending_protocol_bps(self: @ContractState) -> (u16, u64) {
            (self.next_protocol_bps.read(), self.next_protocol_bps_at.read())
        }

        fn apply_treasury(ref self: ContractState) {
            let ready_at = self.next_treasury_at.read();
            assert(ready_at != 0 && get_block_timestamp() >= ready_at, 'not ready');
            let treasury = self.next_treasury.read();
            self.treasury.write(treasury);
            self.next_treasury.write(Zero::zero());
            self.next_treasury_at.write(0);
            self.emit(TreasuryChanged { treasury });
        }

        fn pending_treasury(self: @ContractState) -> (ContractAddress, u64) {
            (self.next_treasury.read(), self.next_treasury_at.read())
        }

        fn pool(self: @ContractState, token: ContractAddress) -> (PoolKey, Bounds) {
            let market = self.markets.read(token);
            assert(market.quote.is_non_zero(), 'unknown token');
            let (key, bounds, _) = self.pool_of(token, @market);
            (key, bounds)
        }

        fn burned(self: @ContractState, token: ContractAddress) -> u256 {
            self.burned.read(token)
        }

        fn convert(ref self: ContractState, token: ContractAddress) {
            assert(get_caller_address() == get_contract_address(), 'only self');
            self.enter();
            self.collect(token);
            self.exit();
        }

        fn quote_token(self: @ContractState) -> ContractAddress {
            self.strk.read()
        }
    }

    #[abi(embed_v0)]
    impl ExtensionImpl of IExtensionV2<ContractState> {
        /// Core calls this when anyone but this contract opens a pool that names it as the
        /// extension, and never for `graduate`. Refusing means a graduation pool cannot exist,
        /// let alone hold someone's liquidity, before its market graduates.
        fn before_initialize_pool(
            ref self: ContractState, caller: ContractAddress, pool_key: PoolKey, initial_tick: i129,
        ) {
            panic!("only graduation opens pools")
        }

        /// After a trade, collects and shares the position's fees once they are worth it, which
        /// converts the token side. Never reverts the swap: the conversion runs as its own call
        /// and a failure only skips it.
        fn after_swap(
            ref self: ContractState,
            caller: ContractAddress,
            pool_key: PoolKey,
            params: SwapParameters,
            delta: Delta,
        ) {
            let core = self.ekubo_core.read();
            assert(get_caller_address() == core, 'only core');
            let strk = self.strk.read();
            let token_is_0 = pool_key.token1 == strk;
            let token = if token_is_0 {
                pool_key.token0
            } else {
                pool_key.token1
            };
            let (token_fees, quote_fees) = self.waiting_fees(token);
            let price = ICoreDispatcher { contract_address: core }
                .get_pool_price(pool_key)
                .sqrt_ratio;
            let waiting = value_at(price, token_fees.into(), token_is_0) + quote_fees.into();
            if waiting < MIN_CONVERT_STRK {
                return;
            }
            let mut calldata = array![];
            token.serialize(ref calldata);
            let this = get_contract_address();
            if call_contract_syscall(this, selector!("convert"), calldata.span()).is_err() {
                self.emit(ConversionSkipped { token });
            }
        }
    }
}
