// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SpybUsdtDynamicFeeHook} from "../src/SpybUsdtDynamicFeeHook.sol";
import {SpybUsdtHookFactory} from "../src/SpybUsdtHookFactory.sol";

/// @notice Replays the full mainnet deployment against forked BSC state: real PoolManager, real
///         USDT, real SPYB (a beacon-proxy tokenised security), real CREATE2 salt mining.
///         Nothing here needs a private key.
contract SpybUsdtDynamicFeeHookForkTest is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    IPoolManager constant MANAGER = IPoolManager(0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF);
    address constant USDT_ADDR = 0x55d398326f99059fF775485246999027B3197955;
    address constant SPYB_ADDR = 0x7138b48df7D98D7e3cc221BfE7192D0a178182D8;
    address constant RECIPIENT = 0xeAEAc508Ac6528A6f939d7e9664c79D39D2464fE;

    SpybUsdtHookFactory factory;
    SpybUsdtDynamicFeeHook hook;
    PoolSwapTest swapRouter;
    PoolModifyLiquidityTest liqRouter;
    PoolKey key;
    PoolId id;

    function setUp() public {
        string memory rpc = vm.envOr("BSC_RPC_URL", string("https://bsc-dataseed.binance.org"));
        vm.createSelectFork(rpc);

        // 1. Deploy the factory.
        factory = new SpybUsdtHookFactory();

        // 2. Mine a salt whose CREATE2 address carries the 0x20C4 permission bits.
        bytes32 salt;
        address predicted;
        for (uint256 i; i < 200_000; ++i) {
            address a = factory.computeAddress(bytes32(i));
            if (uint160(a) & 0x3fff == 0x20c4) {
                salt = bytes32(i);
                predicted = a;
                break;
            }
        }
        require(predicted != address(0), "no salt found");

        // 3. Deploy the hook through the factory.
        address deployed = factory.deploy(salt);
        assertEq(deployed, predicted, "factory address prediction wrong");
        hook = SpybUsdtDynamicFeeHook(deployed);
        console2.log("forked deploy: factory / hook / salt", address(factory), deployed, uint256(salt));

        // 4. Initialise the canonical pool against the real PoolManager.
        key = PoolKey({
            currency0: Currency.wrap(USDT_ADDR),
            currency1: Currency.wrap(SPYB_ADDR),
            fee: 0x800000,
            tickSpacing: 1,
            hooks: IHooks(deployed)
        });
        id = key.toId();
        MANAGER.initialize(key, 2849638940245386427184971776);

        // 5. Fund and seed liquidity through the real periphery test routers.
        swapRouter = new PoolSwapTest(MANAGER);
        liqRouter = new PoolModifyLiquidityTest(MANAGER);
        deal(USDT_ADDR, address(this), 2_000_000e18);
        deal(SPYB_ADDR, address(this), 5_000e18);
        IERC20(USDT_ADDR).approve(address(swapRouter), type(uint256).max);
        IERC20(SPYB_ADDR).approve(address(swapRouter), type(uint256).max);
        IERC20(USDT_ADDR).approve(address(liqRouter), type(uint256).max);
        IERC20(SPYB_ADDR).approve(address(liqRouter), type(uint256).max);

        liqRouter.modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -70000,
                tickUpper: -63000,
                liquidityDelta: 8e22,
                salt: 0
            }),
            ""
        );
    }

    function _swap(bool zeroForOne, int256 amount) internal returns (BalanceDelta) {
        return swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amount,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// @notice The critical one: the hook takes real tokens out of the real PoolManager and returns
    ///         a matching positive delta. If the two do not net to zero the swap reverts on settle.
    function test_fork_afterSwapAccountingNetsToZero() public {
        uint256 pmUsdtBefore = IERC20(USDT_ADDR).balanceOf(address(MANAGER));
        uint256 pmSpybBefore = IERC20(SPYB_ADDR).balanceOf(address(MANAGER));

        _swap(true, -50_000e18); // exact-input USDT -> SPYB
        _swap(false, -20e18); // exact-input SPYB -> USDT
        _swap(true, 10e18); // exact-output SPYB
        _swap(false, 5_000e18); // exact-output USDT

        uint256 hookUsdt = IERC20(USDT_ADDR).balanceOf(address(hook));
        uint256 hookSpyb = IERC20(SPYB_ADDR).balanceOf(address(hook));
        assertTrue(hookUsdt > 0 || hookSpyb > 0, "hook accrued nothing on real tokens");

        console2.log("hook accrued usdt / spyb:", hookUsdt, hookSpyb);
        // Signed: the PoolManager balance moves either way depending on net swap direction.
        console2.logInt(int256(IERC20(USDT_ADDR).balanceOf(address(MANAGER))) - int256(pmUsdtBefore));
        console2.logInt(int256(IERC20(SPYB_ADDR).balanceOf(address(MANAGER))) - int256(pmSpybBefore));

        // Every token the hook holds must have come out of the PoolManager and been charged to the
        // swapper. If the returned delta had not matched the take(), settle would have reverted and
        // none of the four swaps above would have completed.
        assertEq(IERC20(USDT_ADDR).allowance(address(hook), address(MANAGER)), 0, "hook grants no allowance");
    }

    /// @notice SPYB is an upgradeable beacon proxy with a compliance module; confirm plain
    ///         transfers out of the hook to the fixed recipient actually clear on real state.
    function test_fork_claimFeesReachesRecipientThroughRealTokens() public {
        _swap(true, -50_000e18);
        _swap(false, -20e18);

        uint256 hookUsdt = IERC20(USDT_ADDR).balanceOf(address(hook));
        uint256 hookSpyb = IERC20(SPYB_ADDR).balanceOf(address(hook));
        uint256 rcptUsdt = IERC20(USDT_ADDR).balanceOf(RECIPIENT);
        uint256 rcptSpyb = IERC20(SPYB_ADDR).balanceOf(RECIPIENT);

        hook.claimFees(Currency.wrap(USDT_ADDR));
        hook.claimFees(Currency.wrap(SPYB_ADDR));

        assertEq(IERC20(USDT_ADDR).balanceOf(RECIPIENT) - rcptUsdt, hookUsdt, "usdt did not arrive");
        assertEq(IERC20(SPYB_ADDR).balanceOf(RECIPIENT) - rcptSpyb, hookSpyb, "spyb did not arrive");
        assertEq(IERC20(USDT_ADDR).balanceOf(address(hook)), 0, "usdt not swept");
        assertEq(IERC20(SPYB_ADDR).balanceOf(address(hook)), 0, "spyb not swept");
    }

    function test_fork_feeStaysInBandOverASwapBurst() public {
        uint24 minSeen = type(uint24).max;
        uint24 maxSeen;
        for (uint256 i; i < 25; ++i) {
            _swap(i % 2 == 0, -(int256(1_000e18) * int256(i + 1)));
            (,,,, uint24 f,) = hook.poolStates(id);
            if (f < minSeen) minSeen = f;
            if (f > maxSeen) maxSeen = f;
            vm.warp(block.timestamp + 3);
        }
        assertGe(minSeen, hook.BASE_FEE_PIPS(), "dipped below floor");
        assertLe(maxSeen, hook.MAX_FEE_PIPS(), "exceeded cap");
        console2.log("fork fee band min / max (pips):", minSeen, maxSeen);
    }

    /// @notice A second pool on the same pair must be impossible, not merely unusable.
    function test_fork_cannotInitialiseParallelPool() public {
        PoolKey memory parallel = key;
        parallel.tickSpacing = 10;
        vm.expectRevert();
        MANAGER.initialize(parallel, 2849638940245386427184971776);
    }
}
