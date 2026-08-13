// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MinimalBaseHook} from "./MinimalBaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

/// @notice SPYB/USDT dynamic-fee hook.
///
/// @dev Fee policy (all figures in pips, 1e6 = 100%):
///
///        fee = BASE_FEE_PIPS + volatilityComponent + volumeComponent
///
///      - BASE_FEE_PIPS (250 = 0.025%) is the floor. It is deliberately well above the
///        0.005% a fee-competitive pool would use: on BSC the fee-elastic retail flow is
///        routed by PancakeSwap/Binance Wallet, which never touch Uniswap v4. The flow that
///        does reach a v4 pool is aggregator + MEV/arbitrage flow, which is price-inelastic
///        inside the dislocation it is capturing, so undercutting on fee buys no volume.
///      - volatilityComponent (0..1250) tracks realised price movement per fixed time
///        window. It is an EMA over completed windows, floored by the movement of the
///        window in progress. A single dust swap cannot reset it (the EMA decays 1/4 per
///        window), which is what made the previous per-swap tick delta trivially gameable.
///      - volumeComponent (0..500) tracks an EMA of the *filled* USDT size of each swap,
///        read from the settled BalanceDelta in afterSwap. Denominating in currency0 makes
///        it independent of which side the trader quotes, and using the delta rather than
///        `amountSpecified` makes it immune to inflation via a tight sqrtPriceLimitX96.
///
///      250 + 1250 + 500 == MAX_FEE_PIPS, so the components exactly saturate the cap.
///
///      The protocol takes PROTOCOL_SHARE_BIPS of the LP fee *in addition to* it, charged to
///      the swapper via the afterSwap delta. LPs keep 100% of the LP fee; the trader's total
///      cost is therefore up to 0.2% * 1.2 = 0.24%.
///
///      The deployment address must have BEFORE_SWAP and AFTER_SWAP permission bits.
///      The fee recipient is a compile-time constant and claim() is permissionless but
///      can only send funds to that fixed address.
contract SpybUsdtDynamicFeeHook is MinimalBaseHook {
    using CurrencyLibrary for Currency;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using BalanceDeltaLibrary for BalanceDelta;

    address public constant FEE_RECIPIENT = 0xeAEAc508Ac6528A6f939d7e9664c79D39D2464fE;
    Currency public constant SPYB = Currency.wrap(0x7138b48df7D98D7e3cc221BfE7192D0a178182D8);
    Currency public constant USDT = Currency.wrap(0x55d398326f99059fF775485246999027B3197955);

    uint24 public constant BASE_FEE_PIPS = 250; // 0.025% floor
    uint24 public constant MAX_FEE_PIPS = 2_000; // 0.2% cap
    uint24 public constant DYNAMIC_FEE = 0x800000;
    int24 public constant REQUIRED_TICK_SPACING = 1;
    uint256 public constant PROTOCOL_SHARE_BIPS = 2_000; // 20%, charged on top of the LP fee

    /// @dev Length of a volatility measurement window, in seconds.
    uint32 public constant VOL_WINDOW = 60;
    /// @dev Pips of fee per tick of realised movement per window. One tick == 1bp of price.
    ///      At the observed ~15 ticks/minute baseline this contributes ~60 pips (0.006%).
    uint256 public constant VOL_FEE_PER_TICK = 4;
    /// @dev Cap on the volatility component. Reached at ~313 ticks/minute (a ~3.1% move).
    uint256 public constant VOL_COMPONENT_CAP = 1_250;
    /// @dev Smoothing for the completed-window volatility EMA: new = (old*3 + sample)/4.
    uint256 private constant VOL_EMA_WEIGHT = 3;

    /// @dev USDT (18 decimals) of EMA'd swap size per pip of fee. 10e18 => $1000 EMA gives 100 pips.
    uint256 public constant VOLUME_USDT_PER_PIP = 10e18;
    /// @dev Cap on the volume component.
    uint256 public constant VOLUME_COMPONENT_CAP = 500;
    /// @dev Smoothing for the swap-size EMA: new = (old*7 + sample)/8.
    uint256 private constant VOLUME_EMA_WEIGHT = 7;

    /// @dev Packs into a single storage slot (128+32+32+24+24+8 = 248 bits).
    struct PoolState {
        uint128 volumeEmaUsdt;
        uint32 volEmaTicks;
        uint32 windowStartTs;
        int24 windowStartTick;
        uint24 lastFeePips;
        bool initialized;
    }

    mapping(PoolId => PoolState) public poolStates;

    event DynamicFeeSelected(
        PoolId indexed poolId, uint24 feePips, uint256 volTicks, uint256 volumeEmaUsdt, int24 tick
    );
    event ProtocolFeeAccrued(PoolId indexed poolId, Currency indexed currency, uint256 amount);
    event ProtocolFeeClaimed(Currency indexed currency, address indexed recipient, uint256 amount);

    error UnsupportedPool();
    error InvalidFeeConfiguration();
    error FeeAmountOverflow();

    constructor(IPoolManager manager) MinimalBaseHook(manager) {
        if (uint160(Currency.unwrap(USDT)) > uint160(Currency.unwrap(SPYB))) revert InvalidFeeConfiguration();
        // The three components must saturate exactly at the cap, never above it.
        if (uint256(BASE_FEE_PIPS) + VOL_COMPONENT_CAP + VOLUME_COMPONENT_CAP != MAX_FEE_PIPS) {
            revert InvalidFeeConfiguration();
        }
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory p) {
        p.beforeInitialize = true;
        p.beforeSwap = true;
        p.afterSwap = true;
        p.afterSwapReturnDelta = true;
    }

    /// @dev Without this permission anyone could initialise a second pool on the same pair with a
    ///      different tickSpacing and pass it off as the canonical one. Gating initialisation
    ///      means exactly one pool key can ever exist behind this hook.
    function _beforeInitialize(address, PoolKey calldata key, uint160) internal view override returns (bytes4) {
        _checkPool(key);
        return this.beforeInitialize.selector;
    }

    function _beforeSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        _checkPool(key);
        PoolId id = key.toId();
        PoolState storage state = poolStates[id];
        (, int24 tick,,) = poolManager.getSlot0(id);

        uint256 volTicks = _rollVolatilityWindow(state, tick);

        uint256 volComponent = volTicks * VOL_FEE_PER_TICK;
        if (volComponent > VOL_COMPONENT_CAP) volComponent = VOL_COMPONENT_CAP;

        uint256 volumeComponent = uint256(state.volumeEmaUsdt) / VOLUME_USDT_PER_PIP;
        if (volumeComponent > VOLUME_COMPONENT_CAP) volumeComponent = VOLUME_COMPONENT_CAP;

        // Bounded by construction: BASE + VOL_CAP + VOLUME_CAP == MAX_FEE_PIPS.
        uint24 feePips = uint24(uint256(BASE_FEE_PIPS) + volComponent + volumeComponent);

        state.lastFeePips = feePips;
        emit DynamicFeeSelected(id, feePips, volTicks, state.volumeEmaUsdt, tick);

        return (this.beforeSwap.selector, BeforeSwapDelta.wrap(0), feePips | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    /// @notice Advances the volatility window if it has expired and returns the tick movement
    ///         the fee should price in.
    /// @dev Returns `max(emaOfCompletedWindows, movementOfWindowInProgress)`. The EMA gives the
    ///      signal memory across windows so it cannot be cleared by a dust swap; the in-progress
    ///      term makes a live spike bite immediately instead of one window later.
    function _rollVolatilityWindow(PoolState storage state, int24 tick) internal returns (uint256 volTicks) {
        if (!state.initialized) {
            state.initialized = true;
            state.windowStartTs = uint32(block.timestamp);
            state.windowStartTick = tick;
            return 0;
        }

        uint256 liveMove = _absTickDelta(tick, state.windowStartTick);

        if (block.timestamp >= uint256(state.windowStartTs) + VOL_WINDOW) {
            // The window that just ended moved `liveMove` ticks; fold it into the EMA and reopen.
            uint256 ema = (uint256(state.volEmaTicks) * VOL_EMA_WEIGHT + liveMove) / (VOL_EMA_WEIGHT + 1);
            state.volEmaTicks = ema > type(uint32).max ? type(uint32).max : uint32(ema);
            state.windowStartTs = uint32(block.timestamp);
            state.windowStartTick = tick;
            return ema;
        }

        uint256 emaTicks = uint256(state.volEmaTicks);
        return liveMove > emaTicks ? liveMove : emaTicks;
    }

    function _afterSwap(
        address,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata
    ) internal override returns (bytes4, int128) {
        _checkPool(key);
        PoolId id = key.toId();

        // currency0 is USDT, so |amount0| is the settled USDT size of the swap regardless of
        // which side the trader specified, and regardless of any sqrtPriceLimitX96 partial fill.
        int128 usdtDelta = delta.amount0();
        uint256 usdtAmount = uint256(uint128(usdtDelta < 0 ? -usdtDelta : usdtDelta));
        PoolState storage state = poolStates[id];
        uint256 newEma =
            (uint256(state.volumeEmaUsdt) * VOLUME_EMA_WEIGHT + usdtAmount) / (VOLUME_EMA_WEIGHT + 1);
        state.volumeEmaUsdt = newEma > type(uint128).max ? type(uint128).max : uint128(newEma);

        (Currency unspecified, uint256 protocolFeeAmount) = _calculateProtocolFee(key, params, delta);
        if (protocolFeeAmount == 0) return (this.afterSwap.selector, 0);
        if (protocolFeeAmount > uint256(uint128(type(int128).max))) revert FeeAmountOverflow();

        poolManager.take(unspecified, address(this), protocolFeeAmount);
        emit ProtocolFeeAccrued(id, unspecified, protocolFeeAmount);
        return (this.afterSwap.selector, int128(uint128(protocolFeeAmount)));
    }

    function _calculateProtocolFee(PoolKey calldata key, IPoolManager.SwapParams calldata params, BalanceDelta delta)
        internal
        view
        returns (Currency unspecified, uint256 feeAmount)
    {
        uint24 lpFeePips = poolStates[key.toId()].lastFeePips;
        bool exactInput = params.amountSpecified < 0;
        unspecified = params.zeroForOne == exactInput ? key.currency1 : key.currency0;
        int128 unspecifiedDelta =
            Currency.unwrap(unspecified) == Currency.unwrap(key.currency0) ? delta.amount0() : delta.amount1();
        uint256 absUnspecified = uint256(uint128(unspecifiedDelta < 0 ? -unspecifiedDelta : unspecifiedDelta));
        if (lpFeePips == 0 || absUnspecified == 0) return (unspecified, 0);
        uint256 lpFeeAmount = FullMath.mulDivRoundingUp(absUnspecified, lpFeePips, 1_000_000 - lpFeePips);
        feeAmount = FullMath.mulDiv(lpFeeAmount, PROTOCOL_SHARE_BIPS, 10_000);
    }

    /// @notice Sends the full accrued balance of a pool currency to the fixed recipient.
    /// @dev Permissionless by design: a caller can pay gas, but cannot redirect funds.
    function claimFees(Currency currency) external {
        if (Currency.unwrap(currency) != Currency.unwrap(SPYB) && Currency.unwrap(currency) != Currency.unwrap(USDT)) {
            revert UnsupportedPool();
        }
        uint256 amount = currency.balanceOfSelf();
        currency.transfer(FEE_RECIPIENT, amount);
        emit ProtocolFeeClaimed(currency, FEE_RECIPIENT, amount);
    }

    function _absTickDelta(int24 a, int24 b) internal pure returns (uint256) {
        int256 diff = int256(a) - int256(b);
        return uint256(diff < 0 ? -diff : diff);
    }

    /// @dev Pinning tickSpacing keeps this hook bound to the single canonical pool key; without
    ///      it anyone could stand up a parallel "official-looking" pool on the same pair.
    function _checkPool(PoolKey calldata key) internal view {
        if (
            key.fee != DYNAMIC_FEE || key.hooks != this || key.tickSpacing != REQUIRED_TICK_SPACING
                || !(key.currency0 == USDT && key.currency1 == SPYB)
        ) {
            revert UnsupportedPool();
        }
    }
}
