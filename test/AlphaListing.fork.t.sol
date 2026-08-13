// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {AlphaHookBase} from "../src/AlphaHookBase.sol";
import {AlphaHookFactory} from "../src/AlphaHookFactory.sol";

/// @notice Full listing flow against forked BSC: deploy, open a pool at a realistic alpha price,
///         seed it through the real PositionManager + Permit2, and confirm the opening fee.
contract AlphaListingForkTest is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    IPoolManager constant MANAGER = IPoolManager(0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF);
    address constant POSM = 0x7A4a5c919aE2541AeD11041A1AEeE68f1287f95b;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address constant USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
    address constant USD1 = 0x8d0D000Ee44948FC98c9B98A4FA4921476f08B0d;
    address constant RECIPIENT = 0xeAEAc508Ac6528A6f939d7e9664c79D39D2464fE;
    // Sorts below USDT, so the alpha token lands on currency0 and the pool sits at a NEGATIVE tick
    // — the case where truncate-toward-zero tick snapping would break.
    address constant ALPHA = 0x1111111111111111111111111111111111111111;

    AlphaHookBase hook;
    PoolSwapTest swapRouter;
    PoolKey key;

    function setUp() public {
        vm.createSelectFork(vm.envOr("BSC_RPC_URL", string("https://bsc-dataseed.binance.org")));

        AlphaHookFactory factory = new AlphaHookFactory();
        (bytes32 salt, address predicted) = factory.findSalt(true, 0, 60_000);
        hook = AlphaHookBase(factory.deploy3Pct(salt));
        assertEq(address(hook), predicted, "address prediction wrong");
        swapRouter = new PoolSwapTest(MANAGER);

        MockERC20 template = new MockERC20("alpha", "ALPHA", 18);
        vm.etch(ALPHA, address(template).code);
        MockERC20(ALPHA).mint(address(this), 10_000_000e18);
        deal(USDT, address(this), 1_000_000e18);
        IERC20(ALPHA).approve(address(swapRouter), type(uint256).max);
        IERC20(USDT).approve(address(swapRouter), type(uint256).max);

        key = PoolKey({
            currency0: Currency.wrap(ALPHA),
            currency1: Currency.wrap(USDT),
            fee: 0x800000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
    }

    /// @dev Rounds a tick onto a tickSpacing boundary toward negative infinity. Solidity truncates
    ///      toward zero, which rounds the wrong way for the negative ticks a sub-dollar price sits
    ///      at, producing an unaligned bound that reverts on mint.
    function _snap(int256 t, int24 spacing) internal pure returns (int24) {
        int256 s = int256(spacing);
        int256 q = t / s;
        if (t < 0 && q * s != t) q -= 1;
        return int24(q * s);
    }

    /// @dev 0.1 USDT per ALPHA. ALPHA is currency0, so ratio = USDT per ALPHA = 0.1 -> tick ~-23026.
    function _sqrtPriceForTenthOfADollar() internal pure returns (uint160) {
        return TickMath.getSqrtPriceAtTick(-23026);
    }

    function test_fork_fullListingAtTypicalAlphaPrice() public {
        MANAGER.initialize(key, _sqrtPriceForTenthOfADollar());
        (uint160 sqrtP, int24 tick,,) = MANAGER.getSlot0(key.toId());
        console2.log("opened at tick");
        console2.logInt(int256(tick));
        assertTrue(tick < 0, "expected a negative tick for a sub-dollar alpha price");

        // Snap the range the same way the mint script does, and prove it is a valid multiple.
        int24 lower = _snap(int256(tick) - 6000, 60);
        int24 upper = _snap(int256(tick) + 6000, 60);
        assertEq(int256(lower) % 60, 0, "lower not aligned");
        assertEq(int256(upper) % 60, 0, "upper not aligned");
        console2.log("range");
        console2.logInt(int256(lower));
        console2.logInt(int256(upper));

        // Equal value on both legs: 10 USDT and its ALPHA equivalent at the live price.
        uint256 usdtLeg = 10e18;
        uint256 alphaLeg = FullMath.mulDiv(FullMath.mulDiv(usdtLeg, 1 << 96, sqrtP), 1 << 96, sqrtP);
        console2.log("usdt leg / alpha leg", usdtLeg, alphaLeg);
        assertApproxEqRel(alphaLeg, 100e18, 0.01e18, "10 USDT should buy ~100 ALPHA at 0.1");

        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), alphaLeg, usdtLeg
        );
        assertGt(liquidity, 0, "zero liquidity");

        // Mint through the real PositionManager + Permit2.
        IERC20(ALPHA).approve(PERMIT2, type(uint256).max);
        IERC20(USDT).approve(PERMIT2, type(uint256).max);
        IAllowanceTransfer(PERMIT2).approve(ALPHA, POSM, type(uint160).max, type(uint48).max);
        IAllowanceTransfer(PERMIT2).approve(USDT, POSM, type(uint160).max, type(uint48).max);

        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(
            key, lower, upper, uint256(liquidity), uint128(alphaLeg), uint128(usdtLeg), address(this), bytes("")
        );
        params[1] = abi.encode(key.currency0, key.currency1);
        IPositionManager(POSM).modifyLiquidities(abi.encode(actions, params), block.timestamp + 1800);
        console2.log("minted liquidity", liquidity);

        // First trade of the listing must pay the full 3% cap.
        swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: false, // USDT in
                amountSpecified: -1e18,
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );

        (,,,, uint24 fee,) = hook.poolStates(key.toId());
        console2.log("opening fee (pips)", fee);
        assertEq(fee, hook.MAX_FEE_PIPS(), "opening trade did not pay the 3% cap");

        uint256 accrued = IERC20(ALPHA).balanceOf(address(hook)) + IERC20(USDT).balanceOf(address(hook));
        assertGt(accrued, 0, "no protocol fee accrued");
        console2.log("protocol fee accrued (wei, either leg)", accrued);
    }

    /// @notice One-sided positions are a distinct code path — the leg on the far side of the price
    ///         contributes nothing, so one deposit amount is zero. Both walls must still mint.
    /// @dev Mirrors the intended workflow: open at 0.15, then place an explicit band such as
    ///      0.15 .. 0.3 (all token, a sell wall) or 0.1 .. 0.15 (all quote, a buy wall).
    function test_fork_oneSidedPositionsMint() public {
        MANAGER.initialize(key, TickMath.getSqrtPriceAtTick(-18960)); // ~0.15
        (uint160 sqrtP, int24 tick,,) = MANAGER.getSlot0(key.toId());

        IERC20(ALPHA).approve(PERMIT2, type(uint256).max);
        IERC20(USDT).approve(PERMIT2, type(uint256).max);
        IAllowanceTransfer(PERMIT2).approve(ALPHA, POSM, type(uint160).max, type(uint48).max);
        IAllowanceTransfer(PERMIT2).approve(USDT, POSM, type(uint160).max, type(uint48).max);

        uint256 usdtLeg = 10e18;
        uint256 alphaLeg = FullMath.mulDiv(FullMath.mulDiv(usdtLeg, 1 << 96, sqrtP), 1 << 96, sqrtP);

        // Sell wall: entirely above the current price -> pure currency0 (ALPHA).
        (uint256 a0, uint256 a1) =
            _mintBand(_snap(int256(tick) + 60, 60), _snap(-12060, 60), alphaLeg, usdtLeg, sqrtP);
        console2.log("sell wall spent alpha / usdt", a0, a1);
        assertGt(a0, 0, "sell wall took no token");
        assertEq(a1, 0, "sell wall should not consume quote");

        // Buy wall: entirely below the current price -> pure currency1 (USDT).
        (a0, a1) =
            _mintBand(_snap(-23040, 60), _snap(int256(tick) - 60, 60), alphaLeg, usdtLeg, sqrtP);
        console2.log("buy wall spent alpha / usdt", a0, a1);
        assertEq(a0, 0, "buy wall should not consume token");
        assertGt(a1, 0, "buy wall took no quote");
    }

    function _mintBand(int24 lower, int24 upper, uint256 amt0, uint256 amt1, uint160 sqrtP)
        internal
        returns (uint256 spent0, uint256 spent1)
    {
        uint128 liq = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), amt0, amt1
        );
        assertGt(liq, 0, "zero liquidity for one-sided band");

        uint256 before0 = IERC20(ALPHA).balanceOf(address(this));
        uint256 before1 = IERC20(USDT).balanceOf(address(this));

        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(
            key, lower, upper, uint256(liq), uint128(amt0), uint128(amt1), address(this), bytes("")
        );
        params[1] = abi.encode(key.currency0, key.currency1);
        IPositionManager(POSM).modifyLiquidities(abi.encode(actions, params), block.timestamp + 1800);

        spent0 = before0 - IERC20(ALPHA).balanceOf(address(this));
        spent1 = before1 - IERC20(USDT).balanceOf(address(this));
    }

    /// @notice The intended listing shape: open at 1:1 and cover the whole 0.1 .. 1 band the price
    ///         is expected to discover downward, so the position never stops earning on the way.
    function test_fork_oneToOneListingCoversTheExpectedPriceBand() public {
        MANAGER.initialize(key, TickMath.getSqrtPriceAtTick(0));
        (uint160 sqrtP, int24 tick,,) = MANAGER.getSlot0(key.toId());
        assertEq(tick, 0, "1:1 should open at tick 0");

        int24 lower = _snap(int256(tick) - 23040, 60);
        int24 upper = _snap(int256(tick) + 23040, 60);
        assertEq(int256(lower) % 60, 0, "lower not aligned");
        assertEq(int256(upper) % 60, 0, "upper not aligned");

        // Lower bound must sit at or below a price of 0.1, which is tick -23026.
        assertLe(int256(lower), -23026, "range does not reach a price of 0.1");

        uint256 usdtLeg = 10e18;
        uint256 alphaLeg = FullMath.mulDiv(FullMath.mulDiv(usdtLeg, 1 << 96, sqrtP), 1 << 96, sqrtP);
        assertApproxEqRel(alphaLeg, 10e18, 0.001e18, "1:1 should deposit equal token counts");

        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), alphaLeg, usdtLeg
        );
        assertGt(liquidity, 0, "zero liquidity");

        IERC20(ALPHA).approve(PERMIT2, type(uint256).max);
        IERC20(USDT).approve(PERMIT2, type(uint256).max);
        IAllowanceTransfer(PERMIT2).approve(ALPHA, POSM, type(uint160).max, type(uint48).max);
        IAllowanceTransfer(PERMIT2).approve(USDT, POSM, type(uint160).max, type(uint48).max);

        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(
            key, lower, upper, uint256(liquidity), uint128(alphaLeg), uint128(usdtLeg), address(this), bytes("")
        );
        params[1] = abi.encode(key.currency0, key.currency1);
        IPositionManager(POSM).modifyLiquidities(abi.encode(actions, params), block.timestamp + 1800);

        // Walk the price down toward 0.1 and confirm the position is still in range and earning.
        for (uint256 i; i < 6; ++i) {
            swapRouter.swap(
                key,
                IPoolManager.SwapParams({
                    zeroForOne: true, // ALPHA in, price falls
                    amountSpecified: -2e18,
                    sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
                }),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ""
            );
        }
        (, int24 afterTick,,) = MANAGER.getSlot0(key.toId());
        console2.log("tick after selling into the pool");
        console2.logInt(int256(afterTick));
        assertGt(int256(afterTick), int256(lower), "price fell out of the bottom of the range");

        uint256 accrued = IERC20(ALPHA).balanceOf(address(hook)) + IERC20(USDT).balanceOf(address(hook));
        assertGt(accrued, 0, "still-in-range position earned nothing");
        console2.log("protocol fee accrued while price discovered downward", accrued);
    }

    // ------------------------------------------------ review gap: fork coverage

    function _keyFor(address quote) internal view returns (PoolKey memory) {
        (address c0, address c1) = ALPHA < quote ? (ALPHA, quote) : (quote, ALPHA);
        return PoolKey({
            currency0: Currency.wrap(c0),
            currency1: Currency.wrap(c1),
            fee: 0x800000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
    }

    function _seed(PoolKey memory k) internal {
        MANAGER.initialize(k, TickMath.getSqrtPriceAtTick(0));
        IERC20(Currency.unwrap(k.currency0)).approve(PERMIT2, type(uint256).max);
        IERC20(Currency.unwrap(k.currency1)).approve(PERMIT2, type(uint256).max);
        IAllowanceTransfer(PERMIT2).approve(Currency.unwrap(k.currency0), POSM, type(uint160).max, type(uint48).max);
        IAllowanceTransfer(PERMIT2).approve(Currency.unwrap(k.currency1), POSM, type(uint160).max, type(uint48).max);
        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(k, int24(-60000), int24(60000), uint256(5_000e18), uint128(50_000e18), uint128(50_000e18), address(this), bytes(""));
        params[1] = abi.encode(k.currency0, k.currency1);
        IPositionManager(POSM).modifyLiquidities(abi.encode(actions, params), block.timestamp + 1800);
    }

    function _sw(PoolKey memory k, bool zeroForOne, int256 amt) internal {
        swapRouter.swap(
            k,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amt,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _feeOf(PoolKey memory k) internal view returns (uint24 f) {
        (,,,, f,) = hook.poolStates(k.toId());
    }

    /// @notice Gap: decay was only covered locally. Confirm it against the real PoolManager.
    function test_fork_feeDecaysOverRealTimeAndSwaps() public {
        PoolKey memory k = _keyFor(USDT);
        _seed(k);

        _sw(k, true, -1e18);
        uint24 opening = _feeOf(k);
        assertEq(opening, hook.MAX_FEE_PIPS(), "did not open at the cap");

        uint24[11] memory trace;
        for (uint256 m; m < 11; ++m) {
            vm.warp(block.timestamp + hook.VOL_WINDOW() + 1);
            _sw(k, m % 2 == 0, -1e15);
            trace[m] = _feeOf(k);
        }
        console2.log("fork decay: open / +5min / +10min", opening, trace[4], trace[9]);
        assertLt(trace[4], opening / 2, "no decay by 5 minutes");
        assertLt(trace[9], opening / 10, "no decay by 10 minutes");
        assertGe(trace[10], hook.BASE_FEE_PIPS(), "fell below the floor");
    }

    /// @notice Gap: exact-in and exact-out on the alpha hook, both directions, against real state.
    function test_fork_exactInAndExactOutBothDirections() public {
        PoolKey memory k = _keyFor(USDT);
        _seed(k);

        _sw(k, true, -5e18);   // exact input, zeroForOne
        _sw(k, false, -5e18);  // exact input, oneForZero
        _sw(k, true, 2e18);    // exact output, zeroForOne
        _sw(k, false, 2e18);   // exact output, oneForZero

        uint256 accrued =
            IERC20(ALPHA).balanceOf(address(hook)) + IERC20(USDT).balanceOf(address(hook));
        assertGt(accrued, 0, "no fee accrued across the four combinations");
        console2.log("four-combination accrual", accrued);
    }

    /// @notice Gap: exact-output inflates the input leg by the protocol take. Quantify it, since
    ///         a router's amountInMaximum is what actually rejects the trade at the 3% opening.
    function test_fork_exactOutputInputInflationAtOpening() public {
        PoolKey memory k = _keyFor(USDT);
        _seed(k);

        uint256 before = IERC20(Currency.unwrap(k.currency0)).balanceOf(address(this));
        _sw(k, true, 1e18); // exact output of 1 currency1
        uint256 spent = before - IERC20(Currency.unwrap(k.currency0)).balanceOf(address(this));

        console2.log("exact-output: input spent for 1 unit out", spent);
        // At the 3% cap plus the 20% protocol take the input is ~3.6% above parity.
        assertGt(spent, 1.03e18, "input not inflated as expected");
        assertLt(spent, 1.06e18, "input inflated more than the stated 3.6%");
    }

    /// @notice Gap: all three whitelisted quotes, and claimFeesBatch, against real tokens.
    function test_fork_threeQuotesAndBatchClaim() public {
        deal(USDC, address(this), 1_000_000e18);
        deal(USD1, address(this), 1_000_000e18);
        IERC20(USDC).approve(address(swapRouter), type(uint256).max);
        IERC20(USD1).approve(address(swapRouter), type(uint256).max);

        PoolKey memory ku = _keyFor(USDT);
        PoolKey memory kc = _keyFor(USDC);
        PoolKey memory k1 = _keyFor(USD1);
        _seed(ku);
        _seed(kc);
        _seed(k1);

        _sw(ku, true, -5e18);
        _sw(kc, true, -5e18);
        _sw(k1, true, -5e18);

        Currency[] memory list = new Currency[](4);
        list[0] = Currency.wrap(USDT);
        list[1] = Currency.wrap(USDC);
        list[2] = Currency.wrap(USD1);
        list[3] = Currency.wrap(ALPHA);

        uint256[] memory bal = hook.accruedBalances(list);
        uint256 total;
        for (uint256 i; i < bal.length; ++i) total += bal[i];
        assertGt(total, 0, "nothing accrued across three quotes");
        console2.log("accrued usdt/usdc/usd1/alpha", bal[0], bal[1], bal[2]);

        uint256[] memory rBefore = new uint256[](4);
        for (uint256 i; i < 4; ++i) rBefore[i] = IERC20(Currency.unwrap(list[i])).balanceOf(RECIPIENT);

        hook.claimFeesBatch(list);

        uint256[] memory left = hook.accruedBalances(list);
        for (uint256 i; i < 4; ++i) {
            assertEq(left[i], 0, "currency not swept");
            assertEq(
                IERC20(Currency.unwrap(list[i])).balanceOf(RECIPIENT) - rBefore[i], bal[i], "recipient short"
            );
        }
    }
}
