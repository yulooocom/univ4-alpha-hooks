// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AlphaHookBase} from "./AlphaHookBase.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

/// @notice Alpha hook with a 2% ceiling — the moderate listing profile.
///
/// @dev All logic lives in AlphaHookBase; this contract only pins the fee band.
///
///        floor   0.30%   (3000 pips)
///        vol     0 .. 1.60%  (16000 pips, saturating at 4000 ticks/min ≈ a 1.5x move)
///        volume  0 .. 0.10%  (1000 pips, saturating at a $10,000 size EMA)
///        ceiling 2.00%   (20000 pips)
///
///      Same floor as AlphaHook3Pct, lower ceiling: the opening trade pays 2% instead of 3%, and
///      the premium unwinds to the floor sooner because there is less of it to shed.
contract AlphaHook2Pct is AlphaHookBase {
    constructor(IPoolManager manager) AlphaHookBase(manager) {}

    function BASE_FEE_PIPS() public pure override returns (uint24) {
        return 3_000; // 0.30%
    }

    function MAX_FEE_PIPS() public pure override returns (uint24) {
        return 20_000; // 2.00%
    }

    function VOL_COMPONENT_CAP() public pure override returns (uint256) {
        return 16_000; // 1.60%
    }
}
