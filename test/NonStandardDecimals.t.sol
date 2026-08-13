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
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {AlphaHookBase} from "../src/AlphaHookBase.sol";

/// @notice The hook does not enforce 18-decimal alpha tokens; the script does. This proves the
///         absence of that on-chain check does not distort the fee, because the volume EMA is
///         always measured on the stablecoin leg and the volatility EMA is measured in ticks.
contract NonStandardDecimalsTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    address constant USDT_ADDR = 0x55d398326f99059fF775485246999027B3197955;
    AlphaHookBase hook;
    MockERC20 tok6;
    MockERC20 tok18;

    function setUp() public {
        deployFreshManagerAndRouters();
        MockERC20 tpl = new MockERC20("t", "t", 18);
        vm.etch(USDT_ADDR, address(tpl).code);
        MockERC20(USDT_ADDR).mint(address(this), 500_000_000e18);
        MockERC20(USDT_ADDR).approve(address(swapRouter), type(uint256).max);
        MockERC20(USDT_ADDR).approve(address(modifyLiquidityRouter), type(uint256).max);

        tok6 = new MockERC20("six", "SIX", 6);
        tok18 = new MockERC20("eighteen", "ETN", 18);
        for (uint256 i; i < 2; ++i) {
            MockERC20 t = i == 0 ? tok6 : tok18;
            t.mint(address(this), 500_000_000e18);
            t.approve(address(swapRouter), type(uint256).max);
            t.approve(address(modifyLiquidityRouter), type(uint256).max);
        }

        address hookAddr = address(
            uint160(
                Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                    | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
            ) | (uint160(0xD00D) << 144)
        );
        deployCodeTo("AlphaHook3Pct.sol:AlphaHook3Pct", abi.encode(manager), hookAddr);
        hook = AlphaHookBase(hookAddr);
        vm.warp(1_786_700_000);
    }

    function _open(address tok) internal returns (PoolKey memory k) {
        (address c0, address c1) = tok < USDT_ADDR ? (tok, USDT_ADDR) : (USDT_ADDR, tok);
        k = PoolKey({
            currency0: Currency.wrap(c0),
            currency1: Currency.wrap(c1),
            fee: 0x800000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        manager.initialize(k, TickMath.getSqrtPriceAtTick(0));
        modifyLiquidityRouter.modifyLiquidity(
            k,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -60000, tickUpper: 60000, liquidityDelta: 5_000_000e18, salt: 0
            }),
            ""
        );
    }

    function _stableIn(PoolKey memory k, int256 amt) internal {
        bool stableIsC0 = Currency.unwrap(k.currency0) == USDT_ADDR;
        swapRouter.swap(
            k,
            IPoolManager.SwapParams({
                zeroForOne: stableIsC0,
                amountSpecified: amt,
                sqrtPriceLimitX96: stableIsC0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// @notice A 6-decimal alpha token must produce exactly the same fee state as an 18-decimal one.
    function test_alphaTokenDecimalsDoNotAffectTheFee() public {
        PoolKey memory k6 = _open(address(tok6));
        PoolKey memory k18 = _open(address(tok18));

        // 40 identical stable-in swaps of 500 USDT each, decaying the launch seed out.
        for (uint256 i; i < 40; ++i) {
            _stableIn(k6, -500e18);
            _stableIn(k18, -500e18);
        }

        (uint128 ema6,,,, uint24 fee6,) = hook.poolStates(k6.toId());
        (uint128 ema18,,,, uint24 fee18,) = hook.poolStates(k18.toId());

        console2.log("6dp  volumeEma / fee:", ema6, fee6);
        console2.log("18dp volumeEma / fee:", ema18, fee18);

        assertEq(ema6, ema18, "volume EMA differs by alpha-token decimals");
        assertEq(fee6, fee18, "fee differs by alpha-token decimals");
        // Both measured in 18dp USD, near the 500 stable size - not scaled by 1e12.
        assertApproxEqRel(uint256(ema6), 500e18, 0.1e18, "EMA not denominated in the stable leg");
    }

    /// @notice Documents the actual gap: the hook accepts a non-18-decimal token, the script does not.
    function test_hookAcceptsNonStandardDecimalsByDesign() public {
        PoolKey memory k = _open(address(tok6));
        (,,,,, bool initialized) = hook.poolStates(k.toId());
        assertTrue(initialized, "hook rejected a 6-decimal token");
        assertEq(tok6.decimals(), 6, "fixture wrong");
    }
}
