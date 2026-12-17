// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (C) 2026 Adrián Vargas Rodríguez (@0xAdrianvrj)
/// Launched token: fixed-supply ERC20 whose holders earn the pair's quote token.
///
/// Rewards use a global reward-per-token accumulator that is settled on every
/// balance change, so distribution costs O(1) no matter how many holders exist.
/// The token has no owner, no mint and no upgrade path.
#[starknet::contract]
pub mod MemeToken {
    use core::num::traits::Zero;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::storage_access::StorePacking;
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address};
    use crate::interfaces::{IERC20Dispatcher, IERC20DispatcherTrait, IMemeToken};
    use crate::math::{SUPPLY, mul_div};

    /// Accumulator precision. 1e36 keeps 6 and 8 decimal quote tokens exact
    /// against a 1e27 supply.
    const ACC_SCALE: u256 = 1_000000000000000000_000000000000000000;
    const RATE_SCALE: u256 = 1_000000000000000000;
    /// Below this eligible supply rewards are buffered instead of distributed,
    /// which bounds the accumulator and covers the zero-holder case. 1000 tokens.
    const MIN_ELIGIBLE: u256 = 1000_000000000000000000;
    const BALANCE_BITS: u256 = 0x1000000000000000000000000; // 2^96

    /// Balance and unclaimed rewards share one storage slot.
    #[derive(Copy, Drop)]
    struct Account {
        balance: u256, // < 2^96, supply is 1e27
        accrued: u128,
    }

    impl AccountPacking of StorePacking<Account, felt252> {
        fn pack(value: Account) -> felt252 {
            assert(value.balance < BALANCE_BITS, 'balance overflow');
            (value.balance + value.accrued.into() * BALANCE_BITS).try_into().unwrap()
        }
        fn unpack(value: felt252) -> Account {
            let v: u256 = value.into();
            Account { balance: v % BALANCE_BITS, accrued: (v / BALANCE_BITS).try_into().unwrap() }
        }
    }

    #[storage]
    struct Storage {
        name: ByteArray,
        symbol: ByteArray,
        metadata_uri: ByteArray,
        accounts: Map<ContractAddress, Account>,
        allowances: Map<(ContractAddress, ContractAddress), u256>,
        quote: ContractAddress,
        launchpad: ContractAddress,
        ekubo_core: ContractAddress,
        graduated: bool,
        // rewards
        excluded: Map<ContractAddress, bool>,
        eligible: u256,
        acc: u256,
        paid: Map<ContractAddress, u256>,
        buffered: u256,
        stream_rate: u256, // quote units per second, scaled by RATE_SCALE
        stream_end: u64,
        stream_updated: u64,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        Transfer: Transfer,
        Approval: Approval,
        RewardNotified: RewardNotified,
        RewardClaimed: RewardClaimed,
        Excluded: Excluded,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Transfer {
        #[key]
        pub from: ContractAddress,
        #[key]
        pub to: ContractAddress,
        pub value: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Approval {
        #[key]
        pub owner: ContractAddress,
        #[key]
        pub spender: ContractAddress,
        pub value: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct RewardNotified {
        pub amount: u256,
        pub duration: u64,
    }

    #[derive(Drop, starknet::Event)]
    pub struct RewardClaimed {
        #[key]
        pub account: ContractAddress,
        pub amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Excluded {
        #[key]
        pub account: ContractAddress,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        name: ByteArray,
        symbol: ByteArray,
        metadata_uri: ByteArray,
        quote: ContractAddress,
        launchpad: ContractAddress,
        ekubo_core: ContractAddress,
    ) {
        self.name.write(name);
        self.symbol.write(symbol);
        self.metadata_uri.write(metadata_uri);
        self.quote.write(quote);
        self.launchpad.write(launchpad);
        self.ekubo_core.write(ekubo_core);
        self.excluded.write(launchpad, true);
        self.excluded.write(ekubo_core, true);
        self.accounts.write(launchpad, Account { balance: SUPPLY, accrued: 0 });
        self.emit(Transfer { from: Zero::zero(), to: launchpad, value: SUPPLY });
    }

    #[generate_trait]
    impl Internal of InternalTrait {
        fn assert_launchpad(self: @ContractState) {
            assert(get_caller_address() == self.launchpad.read(), 'only launchpad');
        }

        /// Quote streamed since the last update, without writing.
        fn streamed(self: @ContractState) -> (u256, u64) {
            let now = get_block_timestamp();
            let end = self.stream_end.read();
            let until = if now < end {
                now
            } else {
                end
            };
            let updated = self.stream_updated.read();
            if until <= updated {
                return (0, updated);
            }
            (self.stream_rate.read() * (until - updated).into() / RATE_SCALE, until)
        }

        /// Accumulator value as if `extra` had just been distributed.
        fn acc_after(self: @ContractState, extra: u256) -> (u256, u256) {
            let total = self.buffered.read() + extra;
            let eligible = self.eligible.read();
            if total.is_zero() || eligible < MIN_ELIGIBLE {
                (self.acc.read(), total)
            } else {
                (self.acc.read() + mul_div(total, ACC_SCALE, eligible), 0)
            }
        }

        fn distribute(ref self: ContractState, amount: u256) {
            let (acc, buffered) = self.acc_after(amount);
            self.acc.write(acc);
            self.buffered.write(buffered);
        }

        fn advance(ref self: ContractState) {
            let (amount, until) = self.streamed();
            self.stream_updated.write(until);
            self.distribute(amount);
        }

        fn earned(
            self: @ContractState, account: ContractAddress, balance: u256, acc: u256,
        ) -> u256 {
            mul_div(balance, acc - self.paid.read(account), ACC_SCALE)
        }

        /// Credits `account` up to the current accumulator. Call after `advance`.
        fn settle(ref self: ContractState, account: ContractAddress) -> Account {
            let mut data = self.accounts.read(account);
            if !self.excluded.read(account) {
                let acc = self.acc.read();
                let earned = self.earned(account, data.balance, acc);
                if earned.is_non_zero() {
                    data.accrued += earned.try_into().expect('accrued overflow');
                }
                self.paid.write(account, acc);
            }
            data
        }

        fn move(ref self: ContractState, from: ContractAddress, to: ContractAddress, amount: u256) {
            assert(to.is_non_zero(), 'transfer to zero');
            assert(self.graduated.read() || to != self.ekubo_core.read(), 'not graduated');
            self.advance();
            let mut src = self.settle(from);
            assert(src.balance >= amount, 'insufficient balance');
            src.balance -= amount;
            self.accounts.write(from, src);
            let mut dst = self.settle(to);
            dst.balance += amount;
            self.accounts.write(to, dst);

            let from_excluded = self.excluded.read(from);
            let to_excluded = self.excluded.read(to);
            if from_excluded && !to_excluded {
                self.eligible.write(self.eligible.read() + amount);
            } else if !from_excluded && to_excluded {
                self.eligible.write(self.eligible.read() - amount);
            }
            self.emit(Transfer { from, to, value: amount });
        }

        fn spend_allowance(ref self: ContractState, owner: ContractAddress, amount: u256) {
            let spender = get_caller_address();
            let current = self.allowances.read((owner, spender));
            if current != core::num::traits::Bounded::MAX {
                assert(current >= amount, 'insufficient allowance');
                self.allowances.write((owner, spender), current - amount);
            }
        }

        fn pay_out(ref self: ContractState, account: ContractAddress) -> u256 {
            self.advance();
            let mut data = self.settle(account);
            let amount: u256 = data.accrued.into();
            if amount.is_non_zero() {
                data.accrued = 0;
                self.accounts.write(account, data);
                assert(
                    IERC20Dispatcher { contract_address: self.quote.read() }
                        .transfer(account, amount),
                    'transfer failed',
                );
                self.emit(RewardClaimed { account, amount });
            } else {
                self.accounts.write(account, data);
            }
            amount
        }
    }

    #[abi(embed_v0)]
    impl MemeTokenImpl of IMemeToken<ContractState> {
        fn name(self: @ContractState) -> ByteArray {
            self.name.read()
        }
        fn symbol(self: @ContractState) -> ByteArray {
            self.symbol.read()
        }
        fn metadata_uri(self: @ContractState) -> ByteArray {
            self.metadata_uri.read()
        }
        fn decimals(self: @ContractState) -> u8 {
            18
        }
        fn total_supply(self: @ContractState) -> u256 {
            SUPPLY
        }
        fn totalSupply(self: @ContractState) -> u256 {
            SUPPLY
        }
        fn balance_of(self: @ContractState, account: ContractAddress) -> u256 {
            self.accounts.read(account).balance
        }
        fn balanceOf(self: @ContractState, account: ContractAddress) -> u256 {
            self.accounts.read(account).balance
        }
        fn allowance(
            self: @ContractState, owner: ContractAddress, spender: ContractAddress,
        ) -> u256 {
            self.allowances.read((owner, spender))
        }
        fn transfer(ref self: ContractState, recipient: ContractAddress, amount: u256) -> bool {
            self.move(get_caller_address(), recipient, amount);
            true
        }
        fn transfer_from(
            ref self: ContractState,
            sender: ContractAddress,
            recipient: ContractAddress,
            amount: u256,
        ) -> bool {
            self.spend_allowance(sender, amount);
            self.move(sender, recipient, amount);
            true
        }
        fn transferFrom(
            ref self: ContractState,
            sender: ContractAddress,
            recipient: ContractAddress,
            amount: u256,
        ) -> bool {
            self.transfer_from(sender, recipient, amount)
        }
        fn approve(ref self: ContractState, spender: ContractAddress, amount: u256) -> bool {
            let owner = get_caller_address();
            self.allowances.write((owner, spender), amount);
            self.emit(Approval { owner, spender, value: amount });
            true
        }

        fn quote_token(self: @ContractState) -> ContractAddress {
            self.quote.read()
        }
        fn launchpad(self: @ContractState) -> ContractAddress {
            self.launchpad.read()
        }
        fn ekubo_core(self: @ContractState) -> ContractAddress {
            self.ekubo_core.read()
        }
        fn eligible_supply(self: @ContractState) -> u256 {
            self.eligible.read()
        }
        fn is_excluded(self: @ContractState, account: ContractAddress) -> bool {
            self.excluded.read(account)
        }
        fn claimable(self: @ContractState, account: ContractAddress) -> u256 {
            let data = self.accounts.read(account);
            if self.excluded.read(account) {
                return data.accrued.into();
            }
            let (streamed, _) = self.streamed();
            let (acc, _) = self.acc_after(streamed);
            data.accrued.into() + self.earned(account, data.balance, acc)
        }
        fn claim(ref self: ContractState) -> u256 {
            self.pay_out(get_caller_address())
        }
        fn claim_for(ref self: ContractState, account: ContractAddress) -> u256 {
            self.pay_out(account)
        }

        /// The launchpad transfers `amount` of quote to this contract, then calls this.
        /// `duration` 0 distributes at once; otherwise the amount is streamed over it.
        fn notify_reward(ref self: ContractState, amount: u256, duration: u64) {
            self.assert_launchpad();
            self.advance();
            // What is still streaming and the new amount are merged into one stream whose
            // length is their amount-weighted average. A dust notification therefore cannot
            // stretch or squeeze the schedule of a large one.
            let now = get_block_timestamp();
            let end = self.stream_end.read();
            let left_time: u256 = if now < end {
                (end - now).into()
            } else {
                0
            };
            let left = self.stream_rate.read() * left_time;
            let added = amount * RATE_SCALE;
            let total = left + added;
            let span = if total.is_zero() {
                0
            } else {
                (left * left_time + added * duration.into()) / total
            };
            if span.is_zero() {
                self.stream_rate.write(0);
                self.stream_end.write(now);
                self.distribute(total / RATE_SCALE);
            } else {
                self.stream_rate.write(total / span);
                self.stream_end.write(now + span.try_into().unwrap());
            }
            self.stream_updated.write(now);
            self.emit(RewardNotified { amount, duration });
        }

        /// One-way: stops an infrastructure address from accruing rewards.
        fn exclude(ref self: ContractState, account: ContractAddress) {
            self.assert_launchpad();
            if self.excluded.read(account) {
                return;
            }
            self.advance();
            let data = self.settle(account);
            self.accounts.write(account, data);
            self.excluded.write(account, true);
            self.eligible.write(self.eligible.read() - data.balance);
            self.emit(Excluded { account });
        }

        fn set_graduated(ref self: ContractState) {
            self.assert_launchpad();
            self.graduated.write(true);
        }
        fn graduated(self: @ContractState) -> bool {
            self.graduated.read()
        }
    }
}
