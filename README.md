# Uniswap v4 dynamic-fee hooks

Ownerless, non-upgradeable hooks that price swaps from realised volatility and settled trade size,
and route a fixed protocol share to an immutable recipient.

- **BNB Smart Chain** — three hooks that charge the protocol share on top of the LP fee via
  `afterSwap` (below).
- **Robinhood Chain** — two "public" hooks, `StocksHookRH` and `MemeHookRH`, whose fee machine sets
  the pool's *dynamic LP fee* and takes a fixed share of that fee from the quote leg only
  (see [Robinhood Chain hooks](#robinhood-chain-hooks-stockshookrh-and-memehookrh)).

## BNB Smart Chain

| Contract | Address | LP fee band |
|---|---|---|
| `AlphaHook3Pct` | [`0x10d46C0e…0125E0c4`](https://sourcify.dev/server/v2/contract/56/0x10d46C0eA45c5257A1e29C8DcED7eDe70125E0c4) | 0.30% – 3.00% |
| `AlphaHook2Pct` | [`0x9c854853…59a5A0c4`](https://sourcify.dev/server/v2/contract/56/0x9c854853e00BFe5867A86A37FB1030F259a5A0c4) | 0.30% – 2.00% |
| `SpybUsdtDynamicFeeHook` | [`0xF93340bA…855f60C4`](https://sourcify.dev/server/v2/contract/56/0xF93340bA2589639c6C891d5141E6D5ae855f60C4) | 0.025% – 0.20% |

All three are verified on Sourcify with `exact_match` on both creation and runtime bytecode.

### How the fee is computed

```
fee = BASE_FEE_PIPS() + volatilityComponent + volumeComponent
```

The constructor reverts unless the three caps sum exactly to `MAX_FEE_PIPS()`, so the fee is
saturated by construction and a mis-specified subclass cannot be deployed.

**Volatility** is an EMA of realised tick movement over fixed 60-second windows, floored by the
movement of the window in progress. Measuring against a *time* reference rather than the previous
swap matters: on a pair trading every ~2.5 seconds, consecutive swaps differ by a fraction of a
tick, so an integer per-swap delta rounds to zero essentially always — and can additionally be
cleared with a single dust trade. The EMA decays 1/4 per window, so dust cannot reset it.

**Volume** is an EMA of the *settled* `BalanceDelta` on the stablecoin leg. Reading the settled
delta rather than `amountSpecified` closes an inflation vector: a swap can name an enormous
notional and pair it with a tight `sqrtPriceLimitX96`, filling almost nothing while inflating a
naive EMA at gas-only cost. Always measuring the stable side also makes the term independent of
which side the trader quotes and of currency ordering.

Both vectors have regression tests.

### Launch capture (alpha hooks)

A fresh pool has no history, and the honest prior for an unknown pair is "volatile", not "calm".
`beforeInitialize` seeds both EMAs at their caps, so the first trade of a listing pays the ceiling
rather than the floor, decaying back over roughly 10–15 minutes:

```
minute        0      5     10     15
AlphaHook3Pct 3.000% 0.968% 0.472% 0.348%
AlphaHook2Pct 2.000% 0.731% 0.416% 0.335%
```

The clock starts on the **first swap**, not at initialisation, because a pool is routinely seeded
with liquidity some minutes before trading opens. If the token really is moving, live price action
keeps feeding the EMA and the fee stays elevated on its own merits.

### Safety properties

- **Not upgradable.** No proxy, no `delegatecall`, no `selfdestruct`, no owner or admin role.
- **No setters.** The complete set of state-mutating functions is `beforeInitialize`, `beforeSwap`,
  `afterSwap` (all `onlyPoolManager`), `claimFees`, and `claimFeesBatch` on the alpha hooks — five
  in total, four for the SPYB hook.
- **Immutable fee recipient.** `FEE_RECIPIENT` is an `address constant`, compiled into the runtime
  bytecode as a PUSH20 immediate. It occupies no storage slot, so there is no location that could
  be written even in principle. `claimFees` takes no destination argument and is callable by
  anyone: a third party can pay the gas to sweep, but funds only ever reach that constant.
- **Bounded delta.** `afterSwap` returns a positive `hookDeltaUnspecified` charging the swapper
  `PROTOCOL_SHARE_BIPS` (20%) of the LP fee on top of it. Since `lpFee <= MAX_FEE_PIPS()`, total
  swapper cost never exceeds `MAX_FEE_PIPS() * 1.2`. The `take()` and the returned delta net to
  zero on the hook's own account. The hook holds no allowances and can only draw from the settled
  swap delta.
- **No `hookData`.** Every callback ignores its `bytes calldata` argument; routers can always pass
  empty bytes.

### Pool admission

`AlphaHookBase.beforeInitialize` requires a dynamic fee (`0x800000`) and exactly one side to be
USDT, USDC or USD1 — all 18 decimals on BSC, which is what makes the volume term's USD calibration
meaningful. Stable/stable pairs are rejected. Pool creation is otherwise permissionless.

`SpybUsdtDynamicFeeHook` is bound to a single pool key (SPYB/USDT, `tickSpacing = 1`) and rejects
anything else, so exactly one pool can exist behind it.

## Robinhood Chain hooks: `StocksHookRH` and `MemeHookRH`

Robinhood Chain (chain id 4663, an Arbitrum Orbit L2). Uniswap v4 `PoolManager` there is
`0x8366a39CC670B4001A1121B8F6A443A643e40951`. Both hooks live in
[`src/DynLpShareHooksRH.sol`](src/DynLpShareHooksRH.sol): one abstract `DynLpShareRH` holds the
whole implementation, and each concrete contract only pins a fee profile through `pure` overrides.

| Contract | Address | Dynamic LP fee | Protocol share | Trader pays, all in |
|---|---|---|---|---|
| `StocksHookRH` | [`0x6987B8be…244e20CC`](https://sourcify.dev/server/v2/contract/4663/0x6987B8beD30be53A04A29F9c3Df6617A244e20CC) | 0.10% floor – 0.30% cap, no launch premium | 5% of the LP fee | 0.105% – 0.315% |
| `MemeHookRH` | [`0x7D63Ad1b…3b9fE0cc`](https://sourcify.dev/server/v2/contract/4663/0x7D63Ad1b99E7308044D2e1A6984Ad5653b9fE0cc) | 1.00% floor, opens at 5.00%, 5.00% cap | 10% of the LP fee | 1.10% – 5.50% |

Both are verified on Sourcify with `exact_match` on the runtime bytecode
([Blockscout: StocksHookRH](https://robinhoodchain.blockscout.com/address/0x6987B8beD30be53A04A29F9c3Df6617A244e20CC?tab=contract),
[Blockscout: MemeHookRH](https://robinhoodchain.blockscout.com/address/0x7D63Ad1b99E7308044D2e1A6984Ad5653b9fE0cc?tab=contract)).

### What is different from the BSC hooks

The BSC hooks charge the protocol share *on top of* a fee the pool never sees. Here the fee machine
returns its rate as the pool's **LP fee override** for the swap in flight
(`beforeSwap` returns `lpFee | OVERRIDE_FEE_FLAG`), so the LP fee is charged by the `PoolManager`
in the usual way and accrues to LP positions; the hook takes only `PROTOCOL_SHARE_BIPS` of that rate,
and only from the **quote leg** — native ETH, WETH (`0x0Bd7…AD73`) or USDG (`0x5fc5…d168`) —
never from the token:

- If the quote is the *specified* amount of the swap, the share is taken in `beforeSwap` and
  returned as a `BeforeSwapDelta` (`BEFORE_SWAP_RETURNS_DELTA`).
- Otherwise it is taken in `afterSwap` from the settled quote delta and returned as
  `hookDeltaUnspecified` (`AFTER_SWAP_RETURNS_DELTA`).

Either way the take is a single `poolManager.take(quote, FEE_RECIPIENT, amount)` straight to the
constant recipient. The hook never holds a balance, so there is nothing to claim and no claim
function. Every take is emitted as `FeeTaken(poolId, currency, amount, protocolPips, inBeforeSwap)`,
and every quoted LP fee as `FeeQuoted(poolId, lpFeePips, tick)`.

Note for indexers: the fee is applied through the per-swap override, so the pool's *stored* `lpFee`
in `slot0` stays `0`. The fee actually charged is the `fee` field of the `PoolManager`'s `Swap`
event (and `FeeQuoted`).

### The fee machine

```
lpFee = FLOOR_PIPS + movement + size + launch,   capped at MAX_FEE_PIPS
```

- **movement** = `max(volatility, drift)`, capped at `VOL_COMPONENT_CAP`. *Volatility* is an EMA of
  realised tick movement over fixed 60-second windows (weight 3/4, decaying over up to 24 idle
  windows), floored by the live movement of the window in progress. *Drift* is the distance from an
  anchor that converges to the current tick over 15 minutes, so a slow one-way move that never
  registers inside a single window is still priced. Both are priced per tick
  (`VOL_FEE_PER_TICK`, `DRIFT_FEE_PER_TICK`).
- **size** is a ladder on the quote-side notional of *this* swap: the first rung (0.5 ETH for
  native/WETH, $2,000 for USDG) is free, each further rung adds `SIZE_FEE_INCREMENT` pips to the
  marginal rate, up to 64 rungs and `SIZE_COMPONENT_CAP`. The notional is derived from
  `amountSpecified` and the pre-swap price, so the term is independent of which side the trader
  quotes. It is a pure per-swap term, not a moving average, so it cannot be primed by earlier swaps.
- **launch** (`MemeHookRH` only; `StocksHookRH` pins the cap to 0 because a stock does not
  "launch"): the full `LAUNCH_COMPONENT_CAP` on the first swap, running off linearly over 24 hours
  and additionally with the token's gain over its initialisation price (gone at ~10×). Hence
  `MemeHookRH` opens at 5% and rests at 1% a day later.

### Bounds

- `lpFee <= MAX_FEE_PIPS()` by the explicit cap, so a pool can never be charged more than 0.30%
  (`StocksHookRH`) or 5.00% (`MemeHookRH`).
- The protocol take is `lpFee * PROTOCOL_SHARE_BIPS / 10_000` of the quote amount, at most 0.015%
  (`StocksHookRH`) or 0.50% (`MemeHookRH`) of the quote leg. It is computable before the trade from
  the fee rate; `beforeSwap`/`afterSwap` revert on `int128` overflow rather than truncating.

### Safety properties

- **Not upgradable.** No proxy, no `delegatecall`, no `selfdestruct`, no owner or admin role.
- **Three state-mutating functions**, all `onlyPoolManager`: `beforeInitialize`, `beforeSwap`,
  `afterSwap`. No setters, no claim functions, no allowances.
- **Immutable fee recipient.** `FEE_RECIPIENT` is an `address constant` in the runtime bytecode;
  it occupies no storage slot.
- **No `hookData`.** Every callback ignores its `bytes calldata` argument.
- **Permission bits `0x20CC`** — `BEFORE_INITIALIZE | BEFORE_SWAP | BEFORE_SWAP_RETURNS_DELTA |
  AFTER_SWAP | AFTER_SWAP_RETURNS_DELTA`. The constructor rejects any address that does not carry
  exactly these bits, and every other callback reverts.

### Pool admission

`beforeInitialize` requires a dynamic fee (`0x800000`) and exactly one side to be a whitelisted
quote (native ETH, WETH or USDG); quote/quote pairs are rejected. Any `tickSpacing`; pool creation
is otherwise permissionless. Neither hook checks what the other side is — the names describe the
fee profile each was tuned for, not an on-chain restriction.

### Reproducing the deployment

Compiled with solc `0.8.26`, optimizer on (200 runs), EVM `cancun` — pinned in `foundry.toml`.
Both were deployed through the canonical CREATE2 deployer `0x4e59b44847b379578588920cA78FbF26c0B4956C`
with the `PoolManager` address as the sole constructor argument:

| Contract | Salt | Creation tx |
|---|---|---|
| `StocksHookRH` | `0x…5f8d` | `0x53c451ec692c93e6890799cbe2b63fba87b161f6afdc98b88b5442c624b31cc6` |
| `MemeHookRH` | `0x…3011` | `0x7842b9befaa05019b63dbcdbcb46655c5858a4a14b40b216f9ebc369ff1e4aff` |

`forge build` of this repository reproduces the creation code in those transactions byte for byte.

## Layout

```
src/AlphaHookBase.sol         BSC: shared implementation; fee band is virtual
src/AlphaHook3Pct.sol         BSC: pins 0.30% – 3.00%
src/AlphaHook2Pct.sol         BSC: pins 0.30% – 2.00%
src/AlphaHookFactory.sol      BSC: CREATE2 factory for both, no owner, fixed bytecode
src/MinimalBaseHook.sol       BSC: IHooks plumbing; permission bits asserted in the constructor
src/SpybUsdt*.sol             BSC: single-pair variant and its factory
src/DynLpShareHooksRH.sol     Robinhood Chain: DynLpShareRH + StocksHookRH + MemeHookRH
```

BSC hook addresses must carry `0x20C4` in their low 14 bits — `BEFORE_INITIALIZE | BEFORE_SWAP |
AFTER_SWAP | AFTER_SWAP_RETURNS_DELTA`; the Robinhood Chain hooks carry `0x20CC` (the same plus
`BEFORE_SWAP_RETURNS_DELTA`). The constructors reject any other address, and the factories reject
any salt that does not produce one.

## Build and test

```sh
git clone --recursive https://github.com/yulooocom/univ4-alpha-hooks
cd univ4-alpha-hooks
forge test --no-match-path 'test/*fork*'

BSC_RPC_URL=<rpc> forge test --match-path 'test/*fork*'
```

Local tests: 36 for the BSC hooks plus 14 for the Robinhood Chain hooks
(`test/DynLpShareHooksRH.t.sol` — pool admission, floor/cap/launch run-off, the size ladder, LP fee
accrual in the pool, and the protocol share being taken from the quote leg only, in both swap
directions). 11 more run against forked BSC: they replay deployment and the full listing flow
against the real PoolManager, PositionManager and Permit2, and check that the `afterSwap` delta
accounting nets to zero across all four exact-in/exact-out × direction combinations.
