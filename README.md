# Uniswap v4 dynamic-fee hooks

Three ownerless, non-upgradeable hooks for BNB Smart Chain. Each prices swaps from realised
volatility and settled trade size, and routes a fixed protocol share to an immutable recipient.

| Contract | Address | LP fee band |
|---|---|---|
| `AlphaHook3Pct` | [`0x10d46C0e…0125E0c4`](https://sourcify.dev/server/v2/contract/56/0x10d46C0eA45c5257A1e29C8DcED7eDe70125E0c4) | 0.30% – 3.00% |
| `AlphaHook2Pct` | [`0x9c854853…59a5A0c4`](https://sourcify.dev/server/v2/contract/56/0x9c854853e00BFe5867A86A37FB1030F259a5A0c4) | 0.30% – 2.00% |
| `SpybUsdtDynamicFeeHook` | [`0xF93340bA…855f60C4`](https://sourcify.dev/server/v2/contract/56/0xF93340bA2589639c6C891d5141E6D5ae855f60C4) | 0.025% – 0.20% |

All three are verified on Sourcify with `exact_match` on both creation and runtime bytecode.

## How the fee is computed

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

## Launch capture (alpha hooks)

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

## Safety properties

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

## Pool admission

`AlphaHookBase.beforeInitialize` requires a dynamic fee (`0x800000`) and exactly one side to be
USDT, USDC or USD1 — all 18 decimals on BSC, which is what makes the volume term's USD calibration
meaningful. Stable/stable pairs are rejected. Pool creation is otherwise permissionless.

`SpybUsdtDynamicFeeHook` is bound to a single pool key (SPYB/USDT, `tickSpacing = 1`) and rejects
anything else, so exactly one pool can exist behind it.

## Layout

```
src/AlphaHookBase.sol       shared implementation; fee band is virtual
src/AlphaHook3Pct.sol       pins 0.30% – 3.00%
src/AlphaHook2Pct.sol       pins 0.30% – 2.00%
src/AlphaHookFactory.sol    CREATE2 factory for both, no owner, fixed bytecode
src/MinimalBaseHook.sol     IHooks plumbing; permission bits asserted in the constructor
src/SpybUsdt*.sol           single-pair variant and its factory
```

Hook addresses must carry `0x20C4` in their low 14 bits — `BEFORE_INITIALIZE | BEFORE_SWAP |
AFTER_SWAP | AFTER_SWAP_RETURNS_DELTA`. The constructor rejects any other address, and the
factories reject any salt that does not produce one.

## Build and test

```sh
git clone --recursive https://github.com/yulooocom/univ4-alpha-hooks
cd univ4-alpha-hooks
forge test --no-match-path 'test/*fork*'

BSC_RPC_URL=<rpc> forge test --match-path 'test/*fork*'
```

36 local tests and 11 against forked BSC. The fork suite replays deployment and the full listing
flow against the real PoolManager, PositionManager and Permit2, and checks that the `afterSwap`
delta accounting nets to zero across all four exact-in/exact-out × direction combinations.
