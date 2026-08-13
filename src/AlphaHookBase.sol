// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MinimalBaseHook} from "./MinimalBaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

/// @notice Dynamic-fee hook for any token quoted in a USD stablecoin on BSC. Abstract: a concrete
///         subclass pins the fee band (floor, ceiling, volatility cap).
///
/// @dev One deployment serves every pair. Listing a new token needs only a pool initialisation —
///      no new hook, no new factory, no salt mining. Per-pool state is keyed by PoolId, so pools
///      never interfere with each other.
///
///      fee = BASE_FEE_PIPS + volatilityComponent + volumeComponent
///            250 (0.025%)   0 .. 29000 (2.9%)     0 .. 750 (0.075%)
///                                              = 30000 (3%) max
///
///      **Launch capture.** A fresh pool has no history, and the honest prior for an unknown pair
///      is "volatile", not "calm". `beforeInitialize` therefore seeds the volatility EMA at its
///      cap, so the very first swap — typically the largest of a listing — is charged the maximum
///      rather than the floor. The EMA decays 1/4 per 60s window, which unwinds the launch premium
///      over roughly 10-15 minutes; if the token really is moving, real price action keeps feeding
///      the EMA and the fee stays elevated on its own merits.
///
///      The protocol takes PROTOCOL_SHARE_BIPS of the LP fee *in addition to* it, charged to the
///      swapper via the afterSwap delta. LPs keep 100% of the LP fee, so a trader pays at most
///      3% * 1.2 = 3.6% during the launch window and ~0.04% in steady state.
///
///      Deployment address must carry BEFORE_INITIALIZE | BEFORE_SWAP | AFTER_SWAP |
///      AFTER_SWAP_RETURNS_DELTA (0x20C4).
abstract contract AlphaHookBase is MinimalBaseHook {
    using CurrencyLibrary for Currency;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using BalanceDeltaLibrary for BalanceDelta;

    address public constant FEE_RECIPIENT = 0xeAEAc508Ac6528A6f939d7e9664c79D39D2464fE;

    // Accepted quote currencies. All three are 18 decimals on BSC and pegged to USD, which is what
    // makes the volume component's USD calibration meaningful. Adding an 8- or 6-decimal quote, or
    // a non-USD one such as WBNB, would silently break that calibration.
    Currency public constant USDT = Currency.wrap(0x55d398326f99059fF775485246999027B3197955);
    Currency public constant USDC = Currency.wrap(0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d);
    Currency public constant USD1 = Currency.wrap(0x8d0D000Ee44948FC98c9B98A4FA4921476f08B0d);

    uint24 public constant DYNAMIC_FEE = 0x800000;

    /// @notice Fee floor, in pips. Every pool behind this hook charges at least this.
    function BASE_FEE_PIPS() public pure virtual returns (uint24);
    /// @notice Fee ceiling, in pips. BASE + VOL_COMPONENT_CAP + VOLUME_COMPONENT_CAP must equal it.
    function MAX_FEE_PIPS() public pure virtual returns (uint24);
    /// @notice Cap on the volatility component, in pips.
    function VOL_COMPONENT_CAP() public pure virtual returns (uint256);
    uint256 public constant PROTOCOL_SHARE_BIPS = 2_000; // 20%, charged on top of the LP fee

    uint32 public constant VOL_WINDOW = 60;
    uint256 public constant VOL_FEE_PER_TICK = 4;
    uint256 private constant VOL_EMA_WEIGHT = 3; // new = (old*3 + sample)/4

    /// @dev Seeds a new pool's volatility EMA: exactly enough to saturate the volatility component.
    function LAUNCH_VOL_TICKS() public pure returns (uint32) {
        return uint32(VOL_COMPONENT_CAP() / VOL_FEE_PER_TICK);
    }

    /// @dev Quote-currency units of EMA'd swap size per pip. 18 decimals => $7500 saturates.
    uint256 public constant VOLUME_QUOTE_PER_PIP = 10e18;
    uint256 public constant VOLUME_COMPONENT_CAP = 1_000;
    uint256 private constant VOLUME_EMA_WEIGHT = 7; // new = (old*7 + sample)/8

    /// @dev Seeds a new pool's size EMA so that the volume component is saturated too. Without it
    ///      the opening fee would be BASE + VOL_CAP only, leaving VOLUME_COMPONENT_CAP unclaimed on
    ///      the single most valuable trade of a listing. Decays 1/8 per swap toward real sizes.
    uint128 public constant LAUNCH_VOLUME_QUOTE = uint128(VOLUME_COMPONENT_CAP * VOLUME_QUOTE_PER_PIP);


    /// @dev Packs into one slot (128+32+32+24+24+8 = 248 bits).
    struct PoolState {
        uint128 volumeEmaQuote;
        uint32 volEmaTicks;
        uint32 windowStartTs;
        int24 windowStartTick;
        uint24 lastFeePips;
        bool initialized;
    }

    mapping(PoolId => PoolState) public poolStates;

    event PoolRegistered(PoolId indexed poolId, Currency indexed quote, Currency indexed base, int24 tick);
    event DynamicFeeSelected(PoolId indexed poolId, uint24 feePips, uint256 volTicks, uint256 volumeEma, int24 tick);
    event ProtocolFeeAccrued(PoolId indexed poolId, Currency indexed currency, uint256 amount);
    event ProtocolFeeClaimed(Currency indexed currency, address indexed recipient, uint256 amount);

    error NotDynamicFeePool();
    error NoStableQuote();
    error BothSidesStable();
    error InvalidFeeConfiguration();
    error FeeAmountOverflow();

    constructor(IPoolManager manager) MinimalBaseHook(manager) {
        if (uint256(BASE_FEE_PIPS()) + VOL_COMPONENT_CAP() + VOLUME_COMPONENT_CAP != MAX_FEE_PIPS()) {
            revert InvalidFeeConfiguration();
        }
        if (MAX_FEE_PIPS() > LPFeeLibrary.MAX_LP_FEE) revert InvalidFeeConfiguration();
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory p) {
        p.beforeInitialize = true;
        p.beforeSwap = true;
        p.afterSwap = true;
        p.afterSwapReturnDelta = true;
    }

    function isStableQuote(Currency c) public pure returns (bool) {
        address a = Currency.unwrap(c);
        return a == Currency.unwrap(USDT) || a == Currency.unwrap(USDC) || a == Currency.unwrap(USD1);
    }

    // ------------------------------------------------------------------ hooks

    function _beforeInitialize(address, PoolKey calldata key, uint160 sqrtPriceX96)
        internal
        override
        returns (bytes4)
    {
        if (key.fee != DYNAMIC_FEE) revert NotDynamicFeePool();
        bool zeroIsStable = isStableQuote(key.currency0);
        bool oneIsStable = isStableQuote(key.currency1);
        if (!zeroIsStable && !oneIsStable) revert NoStableQuote();
        // A stable/stable pair would make the "quote side" ambiguous and the volatility premium
        // nonsensical; there is no reason to route such a pair through this hook.
        if (zeroIsStable && oneIsStable) revert BothSidesStable();

        PoolId id = key.toId();
        int24 tick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);

        PoolState storage state = poolStates[id];
        state.initialized = true;
        // Open at MAX_FEE_PIPS and let it decay — see the launch-capture note on the contract.
        // Both components are seeded, so the first trade pays the full cap rather than the cap
        // minus an unclaimed volume component.
        // windowStartTs is deliberately left at 0: the clock starts on the first swap.
        state.volEmaTicks = LAUNCH_VOL_TICKS();
        state.volumeEmaQuote = LAUNCH_VOLUME_QUOTE;

        emit PoolRegistered(
            id,
            zeroIsStable ? key.currency0 : key.currency1,
            zeroIsStable ? key.currency1 : key.currency0,
            tick
        );
        return this.beforeInitialize.selector;
    }

    function _beforeSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        PoolState storage state = poolStates[id];
        (, int24 tick,,) = poolManager.getSlot0(id);

        uint256 volTicks = _rollVolatilityWindow(state, tick);

        uint256 volComponent = volTicks * VOL_FEE_PER_TICK;
        if (volComponent > VOL_COMPONENT_CAP()) volComponent = VOL_COMPONENT_CAP();

        uint256 volumeComponent = uint256(state.volumeEmaQuote) / VOLUME_QUOTE_PER_PIP;
        if (volumeComponent > VOLUME_COMPONENT_CAP) volumeComponent = VOLUME_COMPONENT_CAP;

        // Bounded by construction: BASE + VOL_CAP + VOLUME_CAP == MAX_FEE_PIPS.
        uint24 feePips = uint24(uint256(BASE_FEE_PIPS()) + volComponent + volumeComponent);

        state.lastFeePips = feePips;
        emit DynamicFeeSelected(id, feePips, volTicks, state.volumeEmaQuote, tick);

        return (this.beforeSwap.selector, BeforeSwapDelta.wrap(0), feePips | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    /// @dev Returns `max(emaOfCompletedWindows, movementOfWindowInProgress)`. The EMA gives the
    ///      signal memory across windows so it cannot be cleared by a dust swap; the in-progress
    ///      term makes a live spike bite immediately instead of one window later.
    function _rollVolatilityWindow(PoolState storage state, int24 tick) internal returns (uint256) {
        // The launch window opens on the first trade, not when the pool was registered. Pools are
        // routinely initialised and seeded with liquidity minutes before trading is announced, and
        // decaying the premium over that dead time would give the opening flow away at a discount.
        if (state.windowStartTs == 0) {
            state.windowStartTs = uint32(block.timestamp);
            state.windowStartTick = tick;
            return uint256(state.volEmaTicks);
        }

        uint256 liveMove = _absTickDelta(tick, state.windowStartTick);

        if (block.timestamp >= uint256(state.windowStartTs) + VOL_WINDOW) {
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
        PoolId id = key.toId();

        // Always measure size on the stablecoin leg, so the EMA is USD-denominated regardless of
        // which side the trader quoted, and immune to sqrtPriceLimitX96 notional inflation.
        int128 quoteDelta = isStableQuote(key.currency0) ? delta.amount0() : delta.amount1();
        uint256 quoteAmount = uint256(uint128(quoteDelta < 0 ? -quoteDelta : quoteDelta));

        PoolState storage state = poolStates[id];
        uint256 newEma =
            (uint256(state.volumeEmaQuote) * VOLUME_EMA_WEIGHT + quoteAmount) / (VOLUME_EMA_WEIGHT + 1);
        state.volumeEmaQuote = newEma > type(uint128).max ? type(uint128).max : uint128(newEma);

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

    // ----------------------------------------------------------------- claims

    /// @notice Sweeps the full balance of one currency to the fixed recipient.
    /// @dev Permissionless by design: a caller can pay gas, but cannot redirect funds. Any currency
    ///      is accepted so that fees from every pool — and any token sent here by mistake — can be
    ///      recovered without a redeploy.
    function claimFees(Currency currency) public {
        uint256 amount = currency.balanceOfSelf();
        if (amount == 0) return;
        currency.transfer(FEE_RECIPIENT, amount);
        emit ProtocolFeeClaimed(currency, FEE_RECIPIENT, amount);
    }

    /// @notice Sweeps many currencies in a single transaction.
    function claimFeesBatch(Currency[] calldata currencies) external {
        for (uint256 i; i < currencies.length; ++i) {
            claimFees(currencies[i]);
        }
    }

    /// @notice Balances currently held for the recipient, for building a claim batch off-chain.
    function accruedBalances(Currency[] calldata currencies) external view returns (uint256[] memory amounts) {
        amounts = new uint256[](currencies.length);
        for (uint256 i; i < currencies.length; ++i) {
            amounts[i] = currencies[i].balanceOfSelf();
        }
    }

    function _absTickDelta(int24 a, int24 b) internal pure returns (uint256) {
        int256 diff = int256(a) - int256(b);
        return uint256(diff < 0 ? -diff : diff);
    }
}
