// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AlphaHookBase} from "./AlphaHookBase.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

/// @notice Alpha hook with a 3% ceiling — the aggressive listing profile.
///
/// @dev All logic lives in AlphaHookBase; this contract only pins the fee band.
///
///        floor   0.30%   (3000 pips)
///        vol     0 .. 2.60%  (26000 pips, saturating at 6500 ticks/min ≈ a 1.9x move)
///        volume  0 .. 0.10%  (1000 pips, saturating at a $10,000 size EMA)
///        ceiling 3.00%   (30000 pips)
///
///      A fresh pool opens at the ceiling and decays toward the floor over roughly 10-15 minutes.
///      Once decayed, every pool behind this hook still charges at least 0.30% to LPs, i.e. 0.36%
///      to the trader once the 20% protocol share is added on top.
contract AlphaHook3Pct is AlphaHookBase {
    constructor(IPoolManager manager) AlphaHookBase(manager) {}

    function BASE_FEE_PIPS() public pure override returns (uint24) {
        return 3_000; // 0.30%
    }

    function MAX_FEE_PIPS() public pure override returns (uint24) {
        return 30_000; // 3.00%
    }

    function VOL_COMPONENT_CAP() public pure override returns (uint256) {
        return 26_000; // 2.60%
    }
}
