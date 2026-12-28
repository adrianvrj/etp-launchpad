# ETP launchpad

The launchpad contracts of [ETP](https://etpay.fun) on Starknet. New coins launch on [version 3](#version-3), straight into their own Ekubo pool. Coins launched on [version 2](#version-2) stay there: a bonding curve that moves into an Ekubo pool once it sells out.

`scarb --release build` with the versions in `.tool-versions` gives the class hashes below for `LaunchpadV3` and `LaunchpadV2`.

## Version 3

| | |
| --- | --- |
| Launchpad and pool extension (mainnet) | `0x07f3559e7f791eaf1e1f8a2aee30aeb4329819ade3107503db17155580eb0524` |
| Class hash | `0x070debbb43c963cd6494eefc5d6344574280a2e763312501dc403ab8a507a24b` |
| Ekubo Core | `0x00000005dd3d2f4429af886cd1a3b08289dbcea99a294197e9eb43b0e0325b4b` |
| Quote token | STRK, for every coin |

The contract cannot be upgraded. Its owner can stop new launches, and change the treasury and the protocol's share of future launches after 48 hours of notice. It cannot pause trading, move liquidity, or change the fees of a coin that exists.

### Pool

| Field | Value |
| --- | --- |
| `token0`, `token1` | The coin and STRK, ordered by address |
| `fee` | 1.25%, as a 0.128 fixed-point fraction |
| `tick_spacing` | 200 |
| `extension` | The launchpad |

These are the same for every coin: `create_token` rejects any other quote token or fee. `pool(token)` returns the pool key and the range of the launchpad's position.

`create_token` opens the pool and puts the whole supply, 1,000,000,000 coins, in one position from the start price upward. No STRK goes in: buyers bring all of it. The position is held directly in Ekubo Core, with the launchpad as owner and salt 0. The contract has no code that removes it, and nobody else can add liquidity to the pool.

### Extension

Three call points are set: `before_initialize_pool`, `before_update_position` and `after_swap`. Core calls none of them for the launchpad's own actions, and the first two always revert.

`after_swap` does this, in order:

1. In a coin's first 60 seconds it reverts buys, with `first minute: use buy`. The check is `block_timestamp - created_at >= 60`, so buys through the pool work from `created_at + 60` on. `market(token).created_at` has the timestamp. Sells are never refused for this.
2. It reverts a swap that leaves the price past the start price, with `below the start price`. See below.
3. It reads the fees waiting in the launchpad's position and values the coin side at the pool's price. Below 5 STRK (`MIN_CONVERT_STRK`) it returns.
4. Otherwise it calls its own `convert` as a separate call. That call takes a second lock on Core, collects the position's fees and sells half of the coin side (`ALPHA_BPS`) for STRK in the same pool, with a price limit 1% away in sqrt ratio (`CONVERT_SQRT_STEP_BPS`) and never past the start price. What it does not sell it saves in Core under the zero address, which nobody can withdraw. The STRK is shared between the protocol, the coin's creator and its holders.
5. If that call fails, the launchpad emits `ConversionSkipped` and returns. The swap is not reverted.

#### Sells larger than the pool can pay

The start price is the end of the position's range, and there is no liquidity past it. A sell bigger than the STRK in the pool can pay for would run through that empty space, so it reverts. This is intended. A holder's sale does not get there, because the coins outside the pool never exceed what the pool can buy back above the start price; a quote for a larger amount does.

#### Routing

- The amounts of the user's swap are fixed before `after_swap` runs, and the hook does not change them.
- After a swap that triggers a conversion, the pool's price can be up to 1% lower in sqrt ratio (about 2% in price) than the swap left it. A route that crosses the same pool twice, or a cached pool state, has to allow for it.
- Whether the next swap triggers a conversion can be read beforehand: `get_position_with_fees` on Core for the position `pool(token)` describes, owner the launchpad, salt 0.
- Fees are also collected, whatever they are worth, by every `buy` on the launchpad and by `harvest(token)`, which anyone can call. Both can move the price the same way.

### Buying through the launchpad

```
buy(token, quote_in, min_tokens_out, referrer, deadline) -> tokens_out
quote_buy(token, quote_in) -> tokens_out
current_buy_fee_bps(token) -> bps
```

`buy` swaps in the same pool. In the first 60 seconds it is the only way to buy, and it charges a surcharge on top of the pool's fee: together they start at 90% and fall to 1.25% along a quadratic. After that it costs the same as the pool and serves to name a referrer. The creator's own buy, in the launch transaction, pays no surcharge and is capped at 5% of the supply, or 20% if it is locked and released over time.

The code is in `src/launchpad_v3.cairo`: `ExtensionImpl`, `convert`, `collect`, `lock_convert` and `convert_limit`.

## Version 2

A coin trades against STRK on a bonding curve and, once the curve sells out, moves into an Ekubo pool whose extension is this contract.

| | |
| --- | --- |
| Launchpad and pool extension (mainnet) | `0x033879355a0f74b7d85080b8c0c762f5c31cea399ead678edbd18d22a3a382c6` |
| Class hash | `0x00155c3400f335150ae97adffdfda036803028a79b1992cb44539c3f3aa0977b` |
| Ekubo Core | `0x00000005dd3d2f4429af886cd1a3b08289dbcea99a294197e9eb43b0e0325b4b` |
| Quote token | STRK, for every coin |

The contract cannot be upgraded. Its owner can stop new launches and buys on the curve, and change the treasury and the protocol's share of future launches after 48 hours of notice. It cannot pause sells or the pool, move reserves, or change the fees of a coin that exists.

### Curve

Constant product over virtual reserves, in `src/math.cairo`. Every coin has a supply of 1,000,000,000; the curve sells 739,000,000 and the rest goes into the pool at graduation.

```
buy(token, quote_in, min_tokens_out, referrer, deadline) -> tokens_out
sell(token, tokens_in, min_quote_out, referrer, deadline) -> quote_out
quote_buy(token, quote_in) -> tokens_out
quote_sell(token, tokens_in) -> quote_out
market(token) -> Market
```

- Every trade pays 1.25% (`FEE_BPS`), in STRK.
- For the first 60 seconds after a launch, buys pay more: the fee starts at 90% and falls to 1.25% along a quadratic. `quote_buy` and `current_buy_fee_bps` include it.
- The buy that sells out the curve also graduates the coin, in the same transaction. If graduation fails on Ekubo's side the buy stands, and anyone can call `graduate` later.
- After graduation `buy` and `sell` revert; the coin trades in the pool.

### Pool

| Field | Value |
| --- | --- |
| `token0`, `token1` | The coin and STRK, ordered by address |
| `fee` | 1.25%, as a 0.128 fixed-point fraction |
| `tick_spacing` | 200 |
| `extension` | The launchpad |

`pool(token)` returns the pool key and the range of the launchpad's position.

At graduation the launchpad puts the STRK it raised, less 1%, and the remaining 261,000,000 coins into one position from the coin's start price upward. The position is held directly in Ekubo Core, with the launchpad as owner and salt 0. The contract has no code that removes it. Anyone can swap in the pool or add liquidity of their own.

### Extension

Two call points are set: `before_initialize_pool` and `after_swap`.

`before_initialize_pool` always reverts. Core does not call it when the extension itself opens the pool, so only graduation can open a pool with this extension.

`after_swap` runs after each swap by anyone but the launchpad:

1. It reads the fees waiting in the launchpad's position and values the coin side at the pool's price.
2. Below 5 STRK (`MIN_CONVERT_STRK`) it returns.
3. Otherwise it calls its own `convert` as a separate call. That call takes a second lock on Core, collects the position's fees and sells half of the coin side (`ALPHA_BPS`) for STRK in the same pool, with a price limit 1% away in sqrt ratio (`CONVERT_SQRT_STEP_BPS`) and never past the end of the position's range. What it does not sell it saves in Core under the zero address, which nobody can withdraw. The STRK is shared between the protocol, the coin's creator and its holders.
4. If that call fails, the launchpad emits `ConversionSkipped` and returns. The swap is not reverted.

What this means for whoever routes through the pool:

- The amounts of the user's swap are fixed before `after_swap` runs, and the hook does not change them.
- After a swap that triggers a conversion, the pool's price can be up to 1% lower in sqrt ratio (about 2% in price) than the swap left it. A route that crosses the same pool twice, or a cached pool state, has to allow for it.
- A swap without a conversion measured about 12M L2 gas through Ekubo's router, and one with a conversion about 21M.
- Whether the next swap triggers a conversion can be read beforehand: `get_position_with_fees` on Core for the position `pool(token)` describes, owner the launchpad, salt 0.

The code is in `src/launchpad_v2.cairo`: `ExtensionImpl`, `convert`, `collect`, `lock_convert` and `convert_limit`.

## Coins

Each coin is an instance of `MemeToken` (`src/token.cairo`), an ERC-20 that pays its holders STRK from the fees. A transfer updates the rewards of both sides, so it costs more gas than a plain ERC-20 transfer. Both versions deploy coins from class `0x023324846f895ab90d919ae2e5f0e67bba67fd086a8353e41411a1046267e962`, declared earlier for version 1 of the launchpad; building `src/token.cairo` with today's toolchain gives a different class hash.

## Files

| File | |
| --- | --- |
| `src/launchpad_v3.cairo` | Version 3: launch into a pool, extension, fees |
| `src/launchpad_v2.cairo` | Version 2: curve, graduation, extension, fees |
| `src/token.cairo` | The coin |
| `src/math.cairo` | Curve math |
| `src/ekubo.cairo`, `src/ekubo_math.cairo` | Ekubo's interfaces and tick math |
| `src/interfaces.cairo` | Interfaces of ETP's contracts; the launchpads' are `ILaunchpadV3`, and `ILaunchpad` and `ILaunchpadV2` for version 2 |

## License

AGPL-3.0-only, with the additional terms in [NOTICE](NOTICE). See [LICENSE](LICENSE).
