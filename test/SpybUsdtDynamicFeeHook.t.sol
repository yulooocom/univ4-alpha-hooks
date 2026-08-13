// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SpybUsdtDynamicFeeHook} from "../src/SpybUsdtDynamicFeeHook.sol";

contract SpybUsdtDynamicFeeHookTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address constant USDT_ADDR = 0x55d398326f99059fF775485246999027B3197955;
    address constant SPYB_ADDR = 0x7138b48df7D98D7e3cc221BfE7192D0a178182D8;
    address constant RECIPIENT = 0xeAEAc508Ac6528A6f939d7e9664c79D39D2464fE;

    // Live SPYB/USDT price: tick -66497, ~772 USDT per SPYB.
    uint160 constant START_SQRT_PRICE = 2849638940245386427184971776;

    SpybUsdtDynamicFeeHook hook;
    PoolKey poolKey;
    PoolId poolId;
    Currency usdt;
    Currency spyb;

    function setUp() public {
        deployFreshManagerAndRouters();

        // Put real ERC20 code at the two hard-coded addresses the hook requires.
        MockERC20 template = new MockERC20("t", "t", 18);
        vm.etch(USDT_ADDR, address(template).code);
        vm.etch(SPYB_ADDR, address(template).code);
        usdt = Currency.wrap(USDT_ADDR);
        spyb = Currency.wrap(SPYB_ADDR);

        MockERC20(USDT_ADDR).mint(address(this), 50_000_000e18);
        MockERC20(SPYB_ADDR).mint(address(this), 200_000e18);
        MockERC20(USDT_ADDR).approve(address(swapRouter), type(uint256).max);
        MockERC20(SPYB_ADDR).approve(address(swapRouter), type(uint256).max);
        MockERC20(USDT_ADDR).approve(address(modifyLiquidityRouter), type(uint256).max);
        MockERC20(SPYB_ADDR).approve(address(modifyLiquidityRouter), type(uint256).max);

        // Mine-free deployment: put the hook at an address whose low 14 bits are exactly 0x20C4.
        address hookAddr = address(
            uint160(
                Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                    | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
            ) | (uint160(0xBEEF) << 144)
        );
        deployCodeTo("SpybUsdtDynamicFeeHook.sol:SpybUsdtDynamicFeeHook", abi.encode(manager), hookAddr);
        hook = SpybUsdtDynamicFeeHook(hookAddr);

        (poolKey, poolId) = initPool(usdt, spyb, IHooks(hookAddr), 0x800000, int24(1), START_SQRT_PRICE);

        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -70000,
                tickUpper: -63000,
                liquidityDelta: 8e22,
                salt: 0
            }),
            ""
        );
        vm.warp(1_786_500_000);
    }

    // ---------------------------------------------------------------- helpers

    function _swap(bool zeroForOne, int256 amountSpecified) internal returns (BalanceDelta) {
        return _swapLimited(
            zeroForOne, amountSpecified, zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT
        );
    }

    function _swapLimited(bool zeroForOne, int256 amountSpecified, uint160 limit)
        internal
        returns (BalanceDelta)
    {
        return swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: limit
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _lastFee() internal view returns (uint24) {
        (,,,, uint24 fee,) = hook.poolStates(poolId);
        return fee;
    }

    function _volumeEma() internal view returns (uint128 ema) {
        (ema,,,,,) = hook.poolStates(poolId);
    }

    function _currentTick() internal view returns (int24 t) {
        (, t,,) = manager.getSlot0(poolId);
    }

    /// @dev Moves price hard, then lets `windows` volatility windows elapse with one dust swap each.
    function _createVolatility() internal {
        _swap(true, -300_000e18);
        vm.warp(block.timestamp + hook.VOL_WINDOW() + 1);
        _swap(true, -1e18); // roll the big move into the EMA
    }

    // ------------------------------------------------------------------ tests

    function test_feeAlwaysWithinConfiguredBounds() public {
        int256[6] memory sizes = [int256(-1e15), -1e18, -1000e18, -50_000e18, -500_000e18, -1_000_000e18];
        for (uint256 i; i < sizes.length; ++i) {
            _swap(i % 2 == 0, sizes[i]);
            uint24 f = _lastFee();
            assertGe(f, hook.BASE_FEE_PIPS(), "fee below floor");
            assertLe(f, hook.MAX_FEE_PIPS(), "fee above cap");
            vm.warp(block.timestamp + 7);
        }
    }

    function test_firstSwapChargesFloor() public {
        _swap(true, -100e18);
        assertEq(_lastFee(), hook.BASE_FEE_PIPS(), "first swap should sit at the floor");
    }

    /// @notice The old formula compared the tick against the previous *swap*, so one dust trade
    ///         reset it to zero and the next large trade paid the minimum. The EMA must survive.
    function test_dustSwapCannotResetVolatilityFee() public {
        _createVolatility();
        uint24 afterVol = _lastFee();
        assertGt(afterVol, hook.BASE_FEE_PIPS() + 100, "volatility should have lifted the fee");

        // Attacker sprays dust trades trying to clear the signal, then trades big.
        for (uint256 i; i < 5; ++i) {
            _swap(true, -1e12);
        }
        uint24 afterDust = _lastFee();

        assertGt(afterDust, hook.BASE_FEE_PIPS() + 100, "dust swaps wiped the volatility fee");
        console2.log("fee after volatility / after dust spray:", afterVol, afterDust);
    }

    /// @notice `amountSpecified` used to feed the EMA directly, so a huge notional paired with a
    ///         tight price limit inflated the fee for everyone at gas-only cost.
    function test_priceLimitCannotInflateVolumeEma() public {
        _swap(true, -100e18); // seed
        uint128 before = _volumeEma();

        uint160 current = START_SQRT_PRICE;
        (current,,,) = manager.getSlot0(poolId);
        uint160 barelyBelow = current - (current / 10_000); // ~1bp away, fills almost nothing

        _swapLimited(true, -1_000_000_000e18, barelyBelow);

        uint128 afterEma = _volumeEma();
        assertLt(afterEma, before + 100_000e18, "price-limited swap inflated the volume EMA");
        console2.log("volume EMA before / after 1e9 USDT notional:", before, afterEma);
    }

    /// @notice The EMA used to be fed raw token units, so quoting the SPYB side (~772x smaller
    ///         numbers) zeroed the volume component. Both directions must now agree.
    function test_quoteDirectionDoesNotChangeVolumeComponent() public {
        // ~7720 USDT quoted on the USDT side.
        _swap(true, -7720e18);
        uint128 usdtSideEma = _volumeEma();

        // Fresh pool state via a second pool would be cleaner, but decaying back to ~0 works too.
        for (uint256 i; i < 60; ++i) {
            vm.warp(block.timestamp + 1);
            _swap(i % 2 == 0, -1e12);
        }

        // Same notional quoted on the SPYB side: 10 SPYB ~= 7720 USDT.
        _swap(false, -10e18);
        uint128 spybSideEma = _volumeEma();

        // Both should register the trade at USDT scale (within an order of magnitude of each other),
        // rather than the SPYB-quoted one collapsing to zero.
        assertGt(spybSideEma, usdtSideEma / 4, "SPYB-quoted swap under-counted vs USDT-quoted");
        console2.log("volume EMA usdt-quoted / spyb-quoted:", usdtSideEma, spybSideEma);
    }

    function test_volatilityEmaDecaysAcrossWindows() public {
        _createVolatility();
        uint24 peak = _lastFee();

        for (uint256 i; i < 12; ++i) {
            vm.warp(block.timestamp + hook.VOL_WINDOW() + 1);
            _swap(i % 2 == 0, -1e15);
        }
        uint24 decayed = _lastFee();

        assertLt(decayed, peak, "volatility fee never decays");
        assertGe(decayed, hook.BASE_FEE_PIPS(), "decayed below floor");
        console2.log("fee peak / after 12 calm windows:", peak, decayed);
    }

    function test_protocolFeeAccruesAndClaimsToFixedRecipient() public {
        _swap(true, -10_000e18);
        _swap(false, -5e18);

        uint256 hookUsdt = MockERC20(USDT_ADDR).balanceOf(address(hook));
        uint256 hookSpyb = MockERC20(SPYB_ADDR).balanceOf(address(hook));
        assertTrue(hookUsdt > 0 || hookSpyb > 0, "no protocol fee accrued");

        hook.claimFees(usdt);
        hook.claimFees(spyb);

        assertEq(MockERC20(USDT_ADDR).balanceOf(address(hook)), 0, "usdt not swept");
        assertEq(MockERC20(SPYB_ADDR).balanceOf(address(hook)), 0, "spyb not swept");
        assertEq(MockERC20(USDT_ADDR).balanceOf(RECIPIENT), hookUsdt, "usdt did not reach recipient");
        assertEq(MockERC20(SPYB_ADDR).balanceOf(RECIPIENT), hookSpyb, "spyb did not reach recipient");
    }

    /// @notice Protocol take must be ~20% of the LP fee, charged on top of it.
    function test_protocolTakeIsTwentyPercentOnTopOfLpFee() public {
        BalanceDelta delta = _swap(true, -100_000e18);
        uint24 fee = _lastFee();

        uint256 outSpyb = uint256(uint128(delta.amount1()));
        uint256 lpFeeEquivalent = (outSpyb * fee) / (1_000_000 - fee);
        uint256 expected = (lpFeeEquivalent * hook.PROTOCOL_SHARE_BIPS()) / 10_000;
        uint256 actual = MockERC20(SPYB_ADDR).balanceOf(address(hook));

        assertApproxEqRel(actual, expected, 0.01e18, "protocol take is not 20% of the LP fee");
        console2.log("lp fee pips / protocol take:", fee, actual);
    }

    /// @notice beforeInitialize is permissioned, so a parallel pool on the same pair cannot even
    ///         be created behind this hook — not merely bricked at swap time.
    function test_rejectsParallelPoolAtInitialize() public {
        PoolKey memory wrongSpacing = poolKey;
        wrongSpacing.tickSpacing = 60;
        vm.expectRevert();
        manager.initialize(wrongSpacing, START_SQRT_PRICE);

        PoolKey memory wrongFee = poolKey;
        wrongFee.fee = 3000;
        vm.expectRevert();
        manager.initialize(wrongFee, START_SQRT_PRICE);
    }

    function test_claimFeesRejectsUnrelatedCurrency() public {
        vm.expectRevert(SpybUsdtDynamicFeeHook.UnsupportedPool.selector);
        hook.claimFees(Currency.wrap(address(0xdead)));
    }
}
