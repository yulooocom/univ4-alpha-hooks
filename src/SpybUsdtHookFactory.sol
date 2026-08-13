// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SpybUsdtDynamicFeeHook} from "./SpybUsdtDynamicFeeHook.sol";

/// @notice Dedicated CREATE2 factory for the SPYB/USDT dynamic-fee Hook.
/// @dev The factory has no owner, upgrade path, arbitrary bytecode input, or fund custody.
///      Anyone may deploy the exact same Hook code with a different salt.
contract SpybUsdtHookFactory {
    address public constant BSC_POOL_MANAGER = 0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF;

    error AlreadyDeployed(address expected);
    error DeploymentFailed();
    error InvalidHook(address hook);

    event HookDeployed(address indexed hook, bytes32 indexed salt, address indexed caller);

    function creationCode() public pure returns (bytes memory) {
        return abi.encodePacked(type(SpybUsdtDynamicFeeHook).creationCode, abi.encode(IPoolManager(BSC_POOL_MANAGER)));
    }

    function initCodeHash() external pure returns (bytes32) {
        return keccak256(creationCode());
    }

    function computeAddress(bytes32 salt) public view returns (address predicted) {
        bytes32 hash = keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, keccak256(creationCode())));
        predicted = address(uint160(uint256(hash)));
    }

    function deploy(bytes32 salt) external returns (address hook) {
        address expected = computeAddress(salt);
        if (expected.code.length != 0) revert AlreadyDeployed(expected);

        hook = address(new SpybUsdtDynamicFeeHook{salt: salt}(IPoolManager(BSC_POOL_MANAGER)));
        if (hook != expected || hook.code.length == 0) revert DeploymentFailed();
        emit HookDeployed(hook, salt, msg.sender);
    }

    /// @dev BEFORE_INITIALIZE | BEFORE_SWAP | AFTER_SWAP | AFTER_SWAP_RETURNS_DELTA.
    function isValidHookAddress(address hook) external pure returns (bool) {
        return uint160(hook) & 0x3fff == 0x20c4;
    }
}
