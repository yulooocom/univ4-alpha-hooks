// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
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
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {StocksHookRH, MemeHookRH} from "../src/DynLpShareHooksRH.sol";

contract DynLpShareHooksRHTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address constant TOKEN = 0x7138b48df7D98D7e3cc221BfE7192D0a178182D8;
    uint160 constant PRICE_1_1 = 79228162514264337593543950336;
    uint24 constant DYNAMIC = 0x800000;
    bytes32 constant SWAP_SIG = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
    uint160 constant BITS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
            | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    StocksHookRH stocks;
    MemeHookRH meme;
    address recipient;
    PoolKey ks; // ETH/TOKEN dynamic, behind stocks
    PoolKey km; // ETH/TOKEN dynamic, behind meme

    function setUp() public {
        deployFreshManagerAndRouters();
        vm.etch(TOKEN, address(new MockERC20("t", "t", 18)).code);
        MockERC20(TOKEN).mint(address(this), 1e30);
        MockERC20(TOKEN).approve(address(swapRouter), type(uint256).max);
        MockERC20(TOKEN).approve(address(modifyLiquidityRouter), type(uint256).max);
        vm.deal(address(this), 100_000 ether);

        address a = address(BITS | (uint160(0xA2A2) << 144));
        deployCodeTo("DynLpShareHooksRH.sol:StocksHookRH", abi.encode(manager), a);
        stocks = StocksHookRH(a);
        address b = address(BITS | (uint160(0xB2B2) << 144));
        deployCodeTo("DynLpShareHooksRH.sol:MemeHookRH", abi.encode(manager), b);
        meme = MemeHookRH(b);
        recipient = stocks.FEE_RECIPIENT();

        ks = PoolKey({currency0: Currency.wrap(address(0)), currency1: Currency.wrap(TOKEN), fee: DYNAMIC, tickSpacing: 60, hooks: IHooks(a)});
        km = PoolKey({currency0: Currency.wrap(address(0)), currency1: Currency.wrap(TOKEN), fee: DYNAMIC, tickSpacing: 200, hooks: IHooks(b)});
        manager.initialize(ks, PRICE_1_1);
        manager.initialize(km, PRICE_1_1);
        for (uint256 i; i < 2; ++i) {
            modifyLiquidityRouter.modifyLiquidity{value: 20_000 ether}(
                i == 0 ? ks : km,
                IPoolManager.ModifyLiquidityParams({tickLower: -120_000, tickUpper: 120_000, liquidityDelta: 1e22, salt: 0}),
                ""
            );
        }
        vm.warp(1_800_000_000);
        vm.roll(100);
    }

    function _swap(PoolKey memory k, bool zeroForOne, int256 amount) internal returns (BalanceDelta) {
        uint256 val = zeroForOne ? (amount < 0 ? uint256(-amount) : uint256(amount) * 2) : 0;
        return swapRouter.swap{value: val}(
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

    /// @dev Swap and return the LP fee the PoolManager actually applied (the `fee` field of its Swap event).
    function _swapFee(PoolKey memory k, bool zeroForOne, int256 amount) internal returns (uint24 fee, BalanceDelta d) {
        vm.recordLogs();
        d = _swap(k, zeroForOne, amount);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == SWAP_SIG && logs[i].emitter == address(manager)) {
                (,,,,, fee) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
                found = true;
            }
        }
        require(found, "no Swap event");
    }

    // ================================================== Stocks: LP 0.1%..0.3%, protocol 5% of it

    function test_stocks_requiresDynamicFeePool() public {
        PoolKey memory bad = ks; bad.fee = 0; bad.tickSpacing = 61;
        vm.expectRevert(); manager.initialize(bad, PRICE_1_1);
        bad.fee = 10_000; bad.tickSpacing = 62;
        vm.expectRevert(); manager.initialize(bad, PRICE_1_1);
        bad.fee = 3_000; bad.tickSpacing = 63;
        vm.expectRevert(); manager.initialize(bad, PRICE_1_1);
    }

    function test_stocks_restsAtOneTenth_noOpeningPremium_protocolFivePercentOfIt() public {
        uint256 before = recipient.balance;
        (uint24 fee,) = _swapFee(ks, true, -1e17); // 0.1 ETH: under one 0.5 ETH ladder rung
        assertEq(fee, 1_000, "pool applied the 0.1% LP fee from the very first swap (no launch premium)");
        assertEq(stocks.lastLpFeePips(ks.toId()), 1_000);
        assertEq(stocks.lastFeePips(ks.toId()), 50, "protocol take = 5% of 0.1% = 0.005%");
        assertEq(recipient.balance - before, 1e17 * 50 / 1_000_000, "0.000005 ETH of the 0.1 ETH input");
    }

    function test_stocks_lpFeeAccruesInPool() public {
        (uint256 g0Before,) = manager.getFeeGrowthGlobals(ks.toId());
        _swap(ks, true, -1 ether);
        (uint256 g0After,) = manager.getFeeGrowthGlobals(ks.toId());
        assertGt(g0After, g0Before, "the LP fee lands in the pool's ETH fee growth for the LPs");
    }

    function test_stocks_capThreeTenths() public {
        _swap(ks, true, -1e17);
        uint24 maxSeen;
        for (uint256 i; i < 40; ++i) {
            vm.warp(block.timestamp + 5);
            (uint24 f,) = _swapFee(ks, true, -200 ether);
            if (f > maxSeen) maxSeen = f;
            assertLe(f, 3_000);
        }
        assertEq(maxSeen, 3_000, "violent flow pins the 0.3% LP cap");
        assertEq(stocks.lastFeePips(ks.toId()), 150, "protocol 5% of 0.3%");
    }

    function test_stocks_sellTakesFromEthOutput() public {
        _swap(ks, true, -1 ether);
        uint256 before = recipient.balance;
        (, BalanceDelta d) = _swapFee(ks, false, -1e18); // TOKEN in, ETH out: quote is the unspecified leg
        uint256 userEth = uint256(uint128(d.amount0()));
        uint256 gain = recipient.balance - before;
        uint24 rate = stocks.lastFeePips(ks.toId());
        assertGt(gain, 0);
        assertEq(gain, (userEth + gain) * rate / 1_000_000, "take = rate x pool ETH output, from the output");
    }

    function test_stocks_onlyEverEth_hookHoldsNothing() public {
        uint256 tok0 = MockERC20(TOKEN).balanceOf(recipient);
        _swap(ks, true, -1 ether); _swap(ks, true, int256(1e18)); _swap(ks, false, -1e18); _swap(ks, false, int256(1e17));
        assertEq(MockERC20(TOKEN).balanceOf(recipient), tok0, "never the token");
        assertEq(address(stocks).balance, 0); assertEq(MockERC20(TOKEN).balanceOf(address(stocks)), 0);
    }

    // ================================================== Meme: LP 1%..5% (open 5%), protocol 10% of it

    function test_meme_requiresDynamicFeePool() public {
        PoolKey memory bad = km; bad.fee = 0; bad.tickSpacing = 201;
        vm.expectRevert(); manager.initialize(bad, PRICE_1_1);
        bad.fee = 10_000; bad.tickSpacing = 202;
        vm.expectRevert(); manager.initialize(bad, PRICE_1_1);
    }

    function test_meme_opensAtFivePercent_protocolTenPercentOfIt() public {
        uint256 before = recipient.balance;
        (uint24 fee,) = _swapFee(km, true, -1e17);
        assertEq(fee, 50_000, "1% floor + 4% launch = 5% LP fee at open");
        assertEq(meme.lastFeePips(km.toId()), 5_000, "protocol take = 10% of 5% = 0.5%");
        assertEq(recipient.balance - before, 1e17 * 5_000 / 1_000_000, "0.0005 ETH of the 0.1 ETH input");
    }

    function test_meme_restsAtOnePercent_afterADay() public {
        _swap(km, true, -1e17);
        vm.warp(block.timestamp + 24 hours + 1);
        uint256 before = recipient.balance;
        (uint24 fee,) = _swapFee(km, true, -1e17);
        assertEq(fee, 10_000, "1% floor");
        assertEq(recipient.balance - before, 1e17 * 1_000 / 1_000_000, "protocol 0.1% of the input");
    }

    function test_meme_sizeLadderAddsThirtyPipsPerEth() public {
        _swap(km, true, -1e17);
        vm.warp(block.timestamp + 24 hours + 1);
        (uint24 fee,) = _swapFee(km, true, -1 ether); // 2 rungs of 0.5 ETH -> +30 pips
        assertEq(fee, 10_030);
        assertEq(meme.lastFeePips(km.toId()), 1_003, "10% of 1.003%");
    }

    function test_meme_capFivePercent() public {
        _swap(km, true, -1e17);
        uint24 maxSeen;
        for (uint256 i; i < 40; ++i) {
            vm.warp(block.timestamp + 5);
            (uint24 f,) = _swapFee(km, true, -200 ether);
            if (f > maxSeen) maxSeen = f;
            assertLe(f, 50_000);
        }
        assertEq(maxSeen, 50_000, "violent flow pins the 5% LP cap");
    }

    function test_meme_launchRunsOffLinearly() public {
        _swap(km, true, -1e17);
        vm.warp(block.timestamp + 12 hours);
        (uint24 fee,) = _swapFee(km, true, -1e17);
        assertApproxEqAbs(fee, 30_000, 5, "midpoint: 1% + 2%");
    }

    function test_meme_lpFeeAccruesInPool() public {
        (uint256 g0Before,) = manager.getFeeGrowthGlobals(km.toId());
        _swap(km, true, -1 ether);
        (uint256 g0After,) = manager.getFeeGrowthGlobals(km.toId());
        assertGt(g0After, g0Before, "the 5% LP fee lands in the pool for the LPs");
    }

    function test_meme_onlyEverEth_hookHoldsNothing() public {
        uint256 tok0 = MockERC20(TOKEN).balanceOf(recipient);
        _swap(km, true, -1 ether); _swap(km, true, int256(1e18)); _swap(km, false, -1e18); _swap(km, false, int256(1e17));
        assertEq(MockERC20(TOKEN).balanceOf(recipient), tok0, "never the token");
        assertEq(address(meme).balance, 0); assertEq(MockERC20(TOKEN).balanceOf(address(meme)), 0);
    }
}
