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
import {AlphaHookBase} from "../src/AlphaHookBase.sol";

abstract contract AlphaHookTestBase is Test, Deployers {
    function _artifact() internal pure virtual returns (string memory);
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address constant USDT_ADDR = 0x55d398326f99059fF775485246999027B3197955;
    address constant USDC_ADDR = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
    address constant USD1_ADDR = 0x8d0D000Ee44948FC98c9B98A4FA4921476f08B0d;
    address constant RECIPIENT = 0xeAEAc508Ac6528A6f939d7e9664c79D39D2464fE;

    // Sorts above USDT -> becomes currency1. SPYB's real address.
    address constant ALPHA_HI = 0x7138b48df7D98D7e3cc221BfE7192D0a178182D8;
    // Sorts below USDT -> becomes currency0, exercising the stable-is-currency1 path.
    address constant ALPHA_LO = 0x1111111111111111111111111111111111111111;

    uint160 constant PRICE_1_1 = 79228162514264337593543950336;

    AlphaHookBase hook;

    function setUp() public {
        deployFreshManagerAndRouters();

        MockERC20 template = new MockERC20("t", "t", 18);
        address[5] memory toks = [USDT_ADDR, USDC_ADDR, USD1_ADDR, ALPHA_HI, ALPHA_LO];
        for (uint256 i; i < toks.length; ++i) {
            vm.etch(toks[i], address(template).code);
            MockERC20(toks[i]).mint(address(this), 500_000_000e18);
            MockERC20(toks[i]).approve(address(swapRouter), type(uint256).max);
            MockERC20(toks[i]).approve(address(modifyLiquidityRouter), type(uint256).max);
        }

        address hookAddr = address(
            uint160(
                Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                    | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
            ) | (uint160(0xCAFE) << 144)
        );
        deployCodeTo(_artifact(), abi.encode(manager), hookAddr);
        hook = AlphaHookBase(hookAddr);
        vm.warp(1_786_600_000);
    }

    function _key(address a, address b) internal view returns (PoolKey memory k) {
        (address c0, address c1) = a < b ? (a, b) : (b, a);
        k = PoolKey({
            currency0: Currency.wrap(c0),
            currency1: Currency.wrap(c1),
            fee: 0x800000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
    }

    function _openPool(address a, address b) internal returns (PoolKey memory k) {
        k = _key(a, b);
        manager.initialize(k, PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            k,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -60000,
                tickUpper: 60000,
                liquidityDelta: 5_000_000e18,
                salt: 0
            }),
            ""
        );
    }

    /// @dev Opens a pool at a skewed price so the two legs differ by ~1000x in magnitude.
    function _openPoolAt(address a, address b, int24 tick) internal returns (PoolKey memory k) {
        k = _key(a, b);
        manager.initialize(k, TickMath.getSqrtPriceAtTick(tick));
        modifyLiquidityRouter.modifyLiquidity(
            k,
            IPoolManager.ModifyLiquidityParams({
                tickLower: tick - 6000,
                tickUpper: tick + 6000,
                liquidityDelta: 12e24,
                salt: 0
            }),
            ""
        );
    }

    function _swap(PoolKey memory k, bool zeroForOne, int256 amount) internal returns (BalanceDelta) {
        return swapRouter.swap(
            k,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amount,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _fee(PoolKey memory k) internal view returns (uint24 f) {
        (,,,, f,) = hook.poolStates(k.toId());
    }

    // ------------------------------------------------------------ launch capture

    /// @notice The headline question: does a brand-new listing get charged the cap on its very
    ///         first trade, rather than the floor?
    function test_launch_firstSwapIsChargedTheCapNotTheFloor() public {
        PoolKey memory k = _openPool(USDT_ADDR, ALPHA_HI);
        _swap(k, true, -10_000e18);

        // Both components are seeded at initialisation, so the opening trade pays the full cap.
        uint24 f = _fee(k);
        assertEq(f, hook.MAX_FEE_PIPS(), "first swap of a listing must pay the full cap");
        console2.log("first-swap fee (pips) / floor for comparison:", f, hook.BASE_FEE_PIPS());
    }

    /// @notice The launch premium must unwind on its own over ~10-15 minutes.
    function test_launch_premiumDecaysOverTenToFifteenMinutes() public {
        PoolKey memory k = _openPool(USDT_ADDR, ALPHA_HI);

        uint24[16] memory trace;
        for (uint256 m; m < 16; ++m) {
            _swap(k, m % 2 == 0, -1e15); // dust, so only decay is observed
            trace[m] = _fee(k);
            vm.warp(block.timestamp + hook.VOL_WINDOW() + 1);
        }

        console2.log("minute 0 / 5 / 10 / 15 fee (pips):", trace[0], trace[5], trace[10]);
        console2.log("minute 15:", trace[15]);

        // Measure the premium ABOVE the floor: the fee can never drop below BASE_FEE_PIPS, so
        // comparing absolute fees would be meaningless once the floor is a large share of the cap.
        uint24 floorPips = hook.BASE_FEE_PIPS();
        uint256 openPremium = uint256(trace[0]) - floorPips;
        uint256 tenMinPremium = uint256(trace[10]) - floorPips;
        console2.log("premium at open / at 10 min:", openPremium, tenMinPremium);

        assertEq(trace[0], hook.MAX_FEE_PIPS(), "should open at the full cap");
        assertLt(tenMinPremium, openPremium / 10, "10 minutes in, premium should be mostly gone");
        assertGe(trace[15], floorPips, "must never fall below the floor");
        assertLe(trace[15], floorPips + openPremium / 20, "15 minutes in, should be near the floor");
    }

    /// @notice Quantifies what the launch seeding is actually worth against the old cold-start
    ///         behaviour, where a fresh pool opened at the floor.
    function test_launch_capturedFeeVersusColdStart() public {
        PoolKey memory k = _openPool(USDT_ADDR, ALPHA_HI);

        uint256 captured;
        uint256 volume;
        // 10 minutes of listing flow: 20 trades a minute, decaying in size.
        for (uint256 m; m < 10; ++m) {
            for (uint256 i; i < 20; ++i) {
                uint256 size = (50_000e18 / (m + 1));
                _swap(k, i % 3 != 0, -int256(size));
                volume += size;
                captured += (size * _fee(k)) / 1_000_000;
                vm.warp(block.timestamp + 3);
            }
        }

        uint256 coldStart = (volume * hook.BASE_FEE_PIPS()) / 1_000_000;
        console2.log("10-min volume (USDT):", volume / 1e18);
        console2.log("lp fee captured / if it had opened at the floor:", captured / 1e18, coldStart / 1e18);
        console2.log("multiple over the floor (x100):", (captured * 100) / coldStart);
        console2.log("protocol take (20% on top):", (captured / 5) / 1e18);

        // With a 0.30% floor the floor itself already captures a lot, so the seeding multiple is
        // far smaller than it was at a 0.025% floor - but it must still be a clear multiple.
        assertGt(captured, coldStart * 3, "launch seeding should still multiply the take");
    }

    // -------------------------------------------------------------- multi-pool

    function test_multiplePoolsAreIndependentAndNeedNoRedeploy() public {
        PoolKey memory a = _openPool(USDT_ADDR, ALPHA_HI);
        PoolKey memory b = _openPool(USDC_ADDR, ALPHA_HI);
        PoolKey memory c = _openPool(USD1_ADDR, ALPHA_LO);

        assertTrue(PoolId.unwrap(a.toId()) != PoolId.unwrap(b.toId()), "pools collide");

        // Let pool `a` cool down while `b` stays fresh: their fees must diverge.
        for (uint256 i; i < 14; ++i) {
            _swap(a, i % 2 == 0, -1e15);
            vm.warp(block.timestamp + hook.VOL_WINDOW() + 1);
        }
        _swap(b, true, -1_000e18);
        _swap(c, true, -1_000e18);

        console2.log("aged pool / fresh pool fee:", _fee(a), _fee(b));
        assertLt(_fee(a), _fee(b), "aged pool should be cheaper than a fresh listing");
        assertEq(_fee(b), hook.MAX_FEE_PIPS(), "fresh pool should still open at the full cap");
        assertEq(_fee(c), hook.MAX_FEE_PIPS(), "stable-as-currency1 pool should behave identically");
    }

    /// @notice The volume EMA must read the stablecoin leg even when it is currency1.
    /// @dev Deliberately uses a skewed price (~1000 alpha per stable) and asserts the EMA in
    ///      absolute terms. At a 1:1 price both legs are the same magnitude, so reading the wrong
    ///      one would still look correct — this must fail loudly if the leg selection breaks.
    function test_volumeEmaUsesStableLegRegardlessOfOrdering() public {
        // hi pool: currency0 = USDT (stable), currency1 = ALPHA. ratio ~ e^6.9 alpha per stable.
        PoolKey memory hi = _openPoolAt(USDT_ADDR, ALPHA_HI, 69000);
        // lo pool: currency0 = ALPHA_LO, currency1 = USD1 (stable). Mirrored, so alpha stays cheap.
        PoolKey memory lo = _openPoolAt(USD1_ADDR, ALPHA_LO, -69000);
        assertEq(Currency.unwrap(hi.currency0), USDT_ADDR, "hi ordering assumption broken");
        assertEq(Currency.unwrap(lo.currency0), ALPHA_LO, "lo ordering assumption broken");

        // 40 exact-input stable-in swaps of 500 each. Exact input means the stable leg is exactly
        // the amount specified, so the assertion below is immune to price drift; 40 swaps is enough
        // to decay the launch seed (7/8 per swap) to under 0.5% of its value.
        for (uint256 i; i < 40; ++i) {
            _swap(hi, true, -500e18); // stable is currency0 -> zeroForOne puts stable in
            _swap(lo, false, -500e18); // stable is currency1 -> oneForZero puts stable in
        }

        (uint128 emaHi,,,,,) = hook.poolStates(hi.toId());
        (uint128 emaLo,,,,,) = hook.poolStates(lo.toId());
        console2.log("stable-as-c0 ema / stable-as-c1 ema:", emaHi, emaLo);

        // Must land near the 500 stable size, not the ~496,000 alpha size.
        assertApproxEqRel(uint256(emaHi), 500e18, 0.1e18, "stable-as-currency0: wrong leg measured");
        assertApproxEqRel(uint256(emaLo), 500e18, 0.1e18, "stable-as-currency1: wrong leg measured");
    }

    // ------------------------------------------------------------- admission

    function test_rejectsPairWithoutStableQuote() public {
        PoolKey memory k = _key(ALPHA_HI, ALPHA_LO);
        vm.expectRevert();
        manager.initialize(k, PRICE_1_1);
    }

    function test_rejectsStableToStablePair() public {
        PoolKey memory k = _key(USDT_ADDR, USDC_ADDR);
        vm.expectRevert();
        manager.initialize(k, PRICE_1_1);
    }

    function test_rejectsStaticFeePool() public {
        PoolKey memory k = _key(USDT_ADDR, ALPHA_HI);
        k.fee = 3000;
        vm.expectRevert();
        manager.initialize(k, PRICE_1_1);
    }

    // ----------------------------------------------------------------- claims

    /// @notice One transaction sweeps every pool's accrued fees.
    function test_claimFeesBatchSweepsEverythingInOneTx() public {
        PoolKey memory a = _openPool(USDT_ADDR, ALPHA_HI);
        PoolKey memory b = _openPool(USDC_ADDR, ALPHA_HI);
        PoolKey memory c = _openPool(USD1_ADDR, ALPHA_LO);
        _swap(a, true, -20_000e18);
        _swap(a, false, -5_000e18);
        _swap(b, true, -20_000e18);
        _swap(c, false, -20_000e18);

        Currency[] memory list = new Currency[](5);
        list[0] = Currency.wrap(USDT_ADDR);
        list[1] = Currency.wrap(USDC_ADDR);
        list[2] = Currency.wrap(USD1_ADDR);
        list[3] = Currency.wrap(ALPHA_HI);
        list[4] = Currency.wrap(ALPHA_LO);

        uint256[] memory before = hook.accruedBalances(list);
        uint256 total;
        for (uint256 i; i < before.length; ++i) total += before[i];
        assertGt(total, 0, "nothing accrued");

        hook.claimFeesBatch(list);

        uint256[] memory left = hook.accruedBalances(list);
        for (uint256 i; i < left.length; ++i) {
            assertEq(left[i], 0, "currency not swept");
            assertGe(MockERC20(Currency.unwrap(list[i])).balanceOf(RECIPIENT), before[i], "recipient short");
        }
        console2.log("swept currencies:", list.length);
    }

    function test_claimFeesCannotBeRedirected() public {
        PoolKey memory a = _openPool(USDT_ADDR, ALPHA_HI);
        _swap(a, true, -20_000e18);

        uint256 accrued = MockERC20(ALPHA_HI).balanceOf(address(hook));
        assertGt(accrued, 0, "nothing accrued");

        vm.prank(address(0xBAD));
        hook.claimFees(Currency.wrap(ALPHA_HI));

        assertEq(MockERC20(ALPHA_HI).balanceOf(address(0xBAD)), 0, "attacker received funds");
        assertEq(MockERC20(ALPHA_HI).balanceOf(RECIPIENT), accrued, "recipient did not receive funds");
    }

    // -------------------------------------------- manipulation vectors still closed

    function test_dustSwapStillCannotResetVolatility() public {
        PoolKey memory k = _openPool(USDT_ADDR, ALPHA_HI);
        for (uint256 i; i < 14; ++i) {
            _swap(k, i % 2 == 0, -1e15);
            vm.warp(block.timestamp + hook.VOL_WINDOW() + 1);
        }
        _swap(k, true, -400_000e18); // big move
        uint24 afterMove = _fee(k);

        for (uint256 i; i < 6; ++i) {
            _swap(k, true, -1e12);
        }
        assertGe(_fee(k), afterMove, "dust spray reduced the fee");
    }

    function test_feeAlwaysWithinBounds() public {
        PoolKey memory k = _openPool(USDT_ADDR, ALPHA_HI);
        int256[6] memory sizes = [int256(-1e15), -1e18, -1000e18, -50_000e18, -500_000e18, -2_000_000e18];
        for (uint256 i; i < sizes.length; ++i) {
            _swap(k, i % 2 == 0, sizes[i]);
            assertGe(_fee(k), hook.BASE_FEE_PIPS(), "below floor");
            assertLe(_fee(k), hook.MAX_FEE_PIPS(), "above cap");
            vm.warp(block.timestamp + 11);
        }
    }
}

contract AlphaHook3PctTest is AlphaHookTestBase {
    function _artifact() internal pure override returns (string memory) {
        return "AlphaHook3Pct.sol:AlphaHook3Pct";
    }
}

contract AlphaHook2PctTest is AlphaHookTestBase {
    function _artifact() internal pure override returns (string memory) {
        return "AlphaHook2Pct.sol:AlphaHook2Pct";
    }
}
