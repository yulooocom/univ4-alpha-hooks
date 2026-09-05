// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";

/// @notice The "public" hooks: a DYNAMIC LP fee for liquidity providers plus a protocol take that is
///         a fixed share of that fee. The band machine of QuoteFeeBandHooksRH.sol (left as deployed)
///         is restated here; what changes is where its output goes:
///
///           * the quoted rate is returned as the pool's LP fee override for the swap in flight
///             (pool must be a dynamic-fee pool, `key.fee == 0x800000`) — charged in-pool on the input
///             currency, accrues to LP positions as usual;
///           * the protocol takes `PROTOCOL_SHARE_BIPS` of that rate from the QUOTE leg only
///             (native ETH / WETH / USDG), straight to FEE_RECIPIENT — never the token, never held
///             by the hook, nothing to claim.
///
///         Trader pays LP fee + protocol share (e.g. 0.2% LP + 5% × 0.2% = 0.21% all in).
///         Permission bits 0x20CC. No owner, no upgrade.
abstract contract DynLpShareRH is IHooks {
    using PoolIdLibrary for PoolKey;
    using BalanceDeltaLibrary for BalanceDelta;
    using StateLibrary for IPoolManager;

    IPoolManager public immutable poolManager;
    address public constant FEE_RECIPIENT = 0xeAEAc508Ac6528A6f939d7e9664c79D39D2464fE;
    address public constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address public constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    uint256 internal constant Q96 = 1 << 96;

    // ------------------------------------------------------------- profile (overridable)

    /// @notice Protocol share of the LP fee, bips (500 = 5% of the fee, 1000 = 10%).
    function PROTOCOL_SHARE_BIPS() public pure virtual returns (uint256);
    /// @notice LP fee floor / cap, pips.
    function FLOOR_PIPS() public pure virtual returns (uint24);
    function MAX_FEE_PIPS() public pure virtual returns (uint24);
    /// @notice Component caps, pips.
    function VOL_COMPONENT_CAP() public pure virtual returns (uint256);
    function SIZE_COMPONENT_CAP() public pure virtual returns (uint256);
    function LAUNCH_COMPONENT_CAP() public pure virtual returns (uint256);
    /// @notice Pips per tick for the 60s window and for surviving drift.
    function VOL_FEE_PER_TICK() public pure virtual returns (uint256);
    function DRIFT_FEE_PER_TICK() public pure virtual returns (uint256);
    /// @notice Pips added per completed ladder rung.
    function SIZE_FEE_INCREMENT() public pure virtual returns (uint256);

    // ------------------------------------------------------------- fixed machinery

    uint32 public constant VOL_WINDOW = 60;
    uint256 private constant VOL_EMA_WEIGHT = 3;
    uint256 private constant VOL_MAX_DECAY_WINDOWS = 24;
    uint32 public constant DRIFT_RESET = 900;
    uint256 public constant SIZE_MAX_STEPS = 64;
    int256 public constant LAUNCH_TICK_SPAN = 23_027; // ~10x
    uint32 public constant LAUNCH_EXPIRY = 24 hours;

    struct PoolState {
        uint32 volEmaTicks;
        uint32 windowStartTs;
        int24 windowStartTick;
        int24 driftAnchorTick;
        uint32 driftAnchorTs;
        int24 initTick;
        uint32 firstSwapTs;
        bool initialized;
    }

    mapping(PoolId => PoolState) public poolStates;
    /// @dev LP fee quoted in beforeSwap for the swap in flight (informational).
    mapping(PoolId => uint24) public lastLpFeePips;
    /// @dev Protocol take rate (pips of the quote amount) for the swap in flight; afterSwap reads it back.
    mapping(PoolId => uint24) public lastFeePips;

    event FeeQuoted(PoolId indexed poolId, uint24 feePips, int24 tick);
    event FeeTaken(PoolId indexed poolId, Currency indexed currency, uint256 amount, uint24 feePips, bool inBeforeSwap);

    error NotPoolManager();
    error NotDynamicFeePool(uint24 got);
    error NoWhitelistedQuote();
    error BothSidesQuote();
    error HookNotImplemented();
    error FeeAmountOverflow();

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    constructor(IPoolManager manager) {
        poolManager = manager;
        if (
            uint160(address(this)) & Hooks.ALL_HOOK_MASK
                != uint160(
                    Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
                        | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
                )
        ) revert HookNotImplemented();
    }

    function isQuote(Currency c) public pure returns (bool) {
        address a = Currency.unwrap(c);
        return a == address(0) || a == USDG || a == WETH;
    }

    /// @dev Ladder step per quote: 0.5 ETH for native/WETH, $2,000 for USDG.
    function sizeStepFor(Currency quote) public pure returns (uint256) {
        address a = Currency.unwrap(quote);
        if (a == address(0) || a == WETH) return 5e17;
        return 2_000e6;
    }

    function beforeInitialize(address, PoolKey calldata key, uint160 sqrtPriceX96) external onlyPoolManager returns (bytes4) {
        if (key.fee != LPFeeLibrary.DYNAMIC_FEE_FLAG) revert NotDynamicFeePool(key.fee);
        bool q0 = isQuote(key.currency0);
        bool q1 = isQuote(key.currency1);
        if (!q0 && !q1) revert NoWhitelistedQuote();
        if (q0 && q1) revert BothSidesQuote();
        PoolState storage s = poolStates[key.toId()];
        s.initialized = true;
        s.initTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
        return this.beforeInitialize.selector;
    }

    function _quoteIsSpecified(PoolKey calldata key, IPoolManager.SwapParams calldata params) internal pure returns (bool) {
        bool exactInput = params.amountSpecified < 0;
        bool specifiedIsZero = params.zeroForOne == exactInput;
        return specifiedIsZero == isQuote(key.currency0);
    }

    function beforeSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata params, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        uint24 lpFee = _feePips(key, params, id);
        uint24 lpOverride = lpFee | LPFeeLibrary.OVERRIDE_FEE_FLAG;
        uint24 rate = uint24(uint256(lpFee) * PROTOCOL_SHARE_BIPS() / 10_000);
        lastLpFeePips[id] = lpFee;
        lastFeePips[id] = rate;
        if (rate == 0 || !_quoteIsSpecified(key, params)) {
            return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, lpOverride);
        }
        int256 spec = params.amountSpecified;
        uint256 amount = uint256(spec < 0 ? -spec : spec) * rate / 1_000_000;
        if (amount == 0) return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, lpOverride);
        if (amount > uint256(uint128(type(int128).max))) revert FeeAmountOverflow();
        bool exactInput = spec < 0;
        Currency quote = (params.zeroForOne == exactInput) ? key.currency0 : key.currency1;

        poolManager.take(quote, FEE_RECIPIENT, amount);
        emit FeeTaken(id, quote, amount, rate, true);
        return (this.beforeSwap.selector, toBeforeSwapDelta(int128(uint128(amount)), 0), lpOverride);
    }

    function afterSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata params, BalanceDelta delta, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        PoolId id = key.toId();
        uint24 rate = lastFeePips[id];
        if (rate == 0 || _quoteIsSpecified(key, params)) return (this.afterSwap.selector, 0);
        bool exactInput = params.amountSpecified < 0;
        Currency quote = (params.zeroForOne == exactInput) ? key.currency1 : key.currency0;
        int128 d = Currency.unwrap(quote) == Currency.unwrap(key.currency0) ? delta.amount0() : delta.amount1();
        uint256 amount = uint256(uint128(d < 0 ? -d : d)) * rate / 1_000_000;
        if (amount == 0) return (this.afterSwap.selector, 0);
        if (amount > uint256(uint128(type(int128).max))) revert FeeAmountOverflow();

        poolManager.take(quote, FEE_RECIPIENT, amount);
        emit FeeTaken(id, quote, amount, rate, false);
        return (this.afterSwap.selector, int128(uint128(amount)));
    }

    // ------------------------------------------------------------- the fee machine (LP fee, pips)

    function _feePips(PoolKey calldata key, IPoolManager.SwapParams calldata params, PoolId id) internal returns (uint24) {
        PoolState storage s = poolStates[id];
        (uint160 sqrtPriceX96, int24 tick,,) = poolManager.getSlot0(id);
        bool zeroIsQuote = isQuote(key.currency0);
        uint256 fee = uint256(FLOOR_PIPS()) + _movementPips(s, tick)
            + _sizeComponent(_quoteSize(key, params, sqrtPriceX96), sizeStepFor(zeroIsQuote ? key.currency0 : key.currency1))
            + _launchComponent(s, tick, zeroIsQuote);
        uint256 cap = MAX_FEE_PIPS();
        if (fee > cap) fee = cap;
        emit FeeQuoted(id, uint24(fee), tick);
        return uint24(fee);
    }

    function _movementPips(PoolState storage s, int24 tick) internal returns (uint256) {
        uint256 volPips = _rollVolatilityWindow(s, tick) * VOL_FEE_PER_TICK();
        uint256 driftPips = _rollDriftAnchor(s, tick) * DRIFT_FEE_PER_TICK();
        uint256 m = volPips > driftPips ? volPips : driftPips;
        uint256 cap = VOL_COMPONENT_CAP();
        return m > cap ? cap : m;
    }

    function _rollVolatilityWindow(PoolState storage s, int24 tick) internal returns (uint256) {
        if (s.windowStartTs == 0) {
            s.windowStartTs = uint32(block.timestamp);
            s.windowStartTick = tick;
            return 0;
        }
        uint256 elapsed = block.timestamp - uint256(s.windowStartTs);
        uint256 liveMove = _absTickDelta(tick, s.windowStartTick);
        if (elapsed >= VOL_WINDOW) {
            uint256 ema = (uint256(s.volEmaTicks) * VOL_EMA_WEIGHT + liveMove) / (VOL_EMA_WEIGHT + 1);
            uint256 idle = elapsed / VOL_WINDOW - 1;
            if (idle > VOL_MAX_DECAY_WINDOWS) idle = VOL_MAX_DECAY_WINDOWS;
            for (uint256 i; i < idle; ++i) {
                if (ema == 0) break;
                ema = ema * VOL_EMA_WEIGHT / (VOL_EMA_WEIGHT + 1);
            }
            s.volEmaTicks = ema > type(uint32).max ? type(uint32).max : uint32(ema);
            s.windowStartTs = uint32(block.timestamp);
            s.windowStartTick = tick;
            return ema;
        }
        uint256 emaTicks = uint256(s.volEmaTicks);
        return liveMove > emaTicks ? liveMove : emaTicks;
    }

    function _rollDriftAnchor(PoolState storage s, int24 tick) internal returns (uint256) {
        int256 anchor;
        if (s.driftAnchorTs == 0) {
            anchor = tick;
        } else {
            uint256 gap = block.timestamp - uint256(s.driftAnchorTs);
            anchor = s.driftAnchorTick;
            if (gap != 0) {
                uint256 f = gap >= DRIFT_RESET ? DRIFT_RESET : gap;
                anchor += (int256(tick) - anchor) * int256(f) / int256(uint256(DRIFT_RESET));
            }
        }
        s.driftAnchorTick = int24(anchor);
        s.driftAnchorTs = uint32(block.timestamp);
        int256 d = int256(tick) - anchor;
        return uint256(d < 0 ? -d : d);
    }

    function _sizeComponent(uint256 size, uint256 x0) internal pure returns (uint256) {
        if (size <= x0) return 0;
        uint256 a = size / x0 - 1;
        if (a > SIZE_MAX_STEPS) a = SIZE_MAX_STEPS;
        uint256 b = size - (a + 1) * x0;
        uint256 inc = SIZE_FEE_INCREMENT();
        uint256 total = x0 * inc * a * (a + 1) / 2 + b * inc * (a + 1);
        uint256 rate = total / size;
        uint256 cap = SIZE_COMPONENT_CAP();
        return rate > cap ? cap : rate;
    }

    function _quoteSize(PoolKey calldata key, IPoolManager.SwapParams calldata params, uint160 sqrtPriceX96)
        internal
        pure
        returns (uint256)
    {
        int256 specified = params.amountSpecified;
        if (specified == 0) return 0;
        uint256 amt = uint256(specified < 0 ? -specified : specified);
        if (amt > type(uint128).max) amt = type(uint128).max;
        bool exactInput = specified < 0;
        bool specifiedIsZero = params.zeroForOne == exactInput;
        bool zeroIsQuote = isQuote(key.currency0);
        if (specifiedIsZero == zeroIsQuote) return amt;
        uint256 priceX96 = FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, Q96);
        if (zeroIsQuote) {
            if (priceX96 == 0) return type(uint128).max;
            return FullMath.mulDiv(amt, Q96, priceX96);
        }
        if (priceX96 > (1 << 160)) return type(uint128).max;
        return FullMath.mulDiv(amt, priceX96, Q96);
    }

    function _launchComponent(PoolState storage s, int24 tick, bool zeroIsQuote) internal returns (uint256) {
        uint256 cap = LAUNCH_COMPONENT_CAP();
        if (cap == 0) return 0;
        uint32 t0 = s.firstSwapTs;
        if (t0 == 0) {
            s.firstSwapTs = uint32(block.timestamp);
            return cap;
        }
        uint256 age = block.timestamp - t0;
        if (age >= LAUNCH_EXPIRY) return 0;
        uint256 remaining = LAUNCH_EXPIRY - age;
        int256 gain = zeroIsQuote ? int256(s.initTick) - int256(tick) : int256(tick) - int256(s.initTick);
        if (gain >= LAUNCH_TICK_SPAN) return 0;
        uint256 priceNum = gain <= 0 ? uint256(LAUNCH_TICK_SPAN) : uint256(LAUNCH_TICK_SPAN - gain);
        return cap * remaining * priceNum / (uint256(LAUNCH_EXPIRY) * uint256(LAUNCH_TICK_SPAN));
    }

    function _absTickDelta(int24 a, int24 b) internal pure returns (uint256) {
        int256 diff = int256(a) - int256(b);
        return uint256(diff < 0 ? -diff : diff);
    }

    // ------------------------------------------------------------- unused callbacks

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) { revert HookNotImplemented(); }
    function beforeAddLiquidity(address, PoolKey calldata, IPoolManager.ModifyLiquidityParams calldata, bytes calldata) external pure returns (bytes4) { revert HookNotImplemented(); }
    function afterAddLiquidity(address, PoolKey calldata, IPoolManager.ModifyLiquidityParams calldata, BalanceDelta, BalanceDelta, bytes calldata) external pure returns (bytes4, BalanceDelta) { revert HookNotImplemented(); }
    function beforeRemoveLiquidity(address, PoolKey calldata, IPoolManager.ModifyLiquidityParams calldata, bytes calldata) external pure returns (bytes4) { revert HookNotImplemented(); }
    function afterRemoveLiquidity(address, PoolKey calldata, IPoolManager.ModifyLiquidityParams calldata, BalanceDelta, BalanceDelta, bytes calldata) external pure returns (bytes4, BalanceDelta) { revert HookNotImplemented(); }
    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) { revert HookNotImplemented(); }
    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) { revert HookNotImplemented(); }
}


/// @notice 币股专用（tokenised stocks）：LP fee 0.1% floor / 0.3% cap, no launch premium (a stock does not
///         "launch"), responds to volatility, drift and order size; protocol takes 5% of the LP fee from
///         the quote leg. Trader pays 0.105%–0.315% all in.
contract StocksHookRH is DynLpShareRH {
    constructor(IPoolManager manager) DynLpShareRH(manager) {}

    function PROTOCOL_SHARE_BIPS() public pure override returns (uint256) { return 500; } // 5% of the LP fee
    function FLOOR_PIPS() public pure override returns (uint24) { return 1_000; } // 0.1%
    function MAX_FEE_PIPS() public pure override returns (uint24) { return 3_000; } // 0.3%
    function VOL_COMPONENT_CAP() public pure override returns (uint256) { return 2_000; } // 0.2%
    function SIZE_COMPONENT_CAP() public pure override returns (uint256) { return 1_000; } // 0.1%
    function LAUNCH_COMPONENT_CAP() public pure override returns (uint256) { return 0; } // stocks: no opening premium
    function VOL_FEE_PER_TICK() public pure override returns (uint256) { return 10; } // 0.2% at 200 ticks/min (~2%/min)
    function DRIFT_FEE_PER_TICK() public pure override returns (uint256) { return 10; } // 0.2% at 200 ticks (~2%) from the 15-min anchor
    function SIZE_FEE_INCREMENT() public pure override returns (uint256) { return 20; } // per 0.5 ETH / $2,000 rung
}

/// @notice MEME 专用：LP fee 1% floor / 5% at open (24h run-off × price) / 5% cap — the Dyn1to5 band as an
///         LP fee; protocol takes 10% of the LP fee from the quote leg. Trader pays 1.1%–5.5% all in.
contract MemeHookRH is DynLpShareRH {
    constructor(IPoolManager manager) DynLpShareRH(manager) {}

    function PROTOCOL_SHARE_BIPS() public pure override returns (uint256) { return 1_000; } // 10% of the LP fee
    function FLOOR_PIPS() public pure override returns (uint24) { return 10_000; } // 1%
    function MAX_FEE_PIPS() public pure override returns (uint24) { return 50_000; } // 5%
    function VOL_COMPONENT_CAP() public pure override returns (uint256) { return 40_000; } // 4%
    function SIZE_COMPONENT_CAP() public pure override returns (uint256) { return 3_000; } // 0.3%
    function LAUNCH_COMPONENT_CAP() public pure override returns (uint256) { return 40_000; } // 4% -> opens at 5%
    function VOL_FEE_PER_TICK() public pure override returns (uint256) { return 20; } // 4% at 2000 ticks/min (~1.22x)
    function DRIFT_FEE_PER_TICK() public pure override returns (uint256) { return 12; } // 4% at 3333 ticks (~1.40x)
    function SIZE_FEE_INCREMENT() public pure override returns (uint256) { return 60; }
}
