// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {AlphaHook3Pct} from "./AlphaHook3Pct.sol";
import {AlphaHook2Pct} from "./AlphaHook2Pct.sol";

/// @notice Dedicated CREATE2 factory for both alpha hooks.
/// @dev No owner, no upgrade path, no arbitrary bytecode input, no fund custody. It can only ever
///      deploy the two hook contracts whose creation code is compiled into this factory, against
///      the hard-coded BSC PoolManager. Anyone may deploy either at a different salt.
///
///      Both hooks are carried by one factory so a listing setup needs a single deployment, and so
///      the two can never drift onto factories built from different source revisions.
contract AlphaHookFactory {
    address public constant BSC_POOL_MANAGER = 0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF;

    /// @dev BEFORE_INITIALIZE | BEFORE_SWAP | AFTER_SWAP | AFTER_SWAP_RETURNS_DELTA.
    uint160 public constant REQUIRED_HOOK_BITS = 0x20c4;
    uint160 public constant HOOK_BITS_MASK = 0x3fff;

    error AlreadyDeployed(address expected);
    error DeploymentFailed();
    error InvalidHookAddress(address hook);
    error SaltNotFound();

    event HookDeployed(address indexed hook, bytes32 indexed salt, bool indexed isThreePct, address caller);

    // ------------------------------------------------------------- creation code

    function creationCode3Pct() public pure returns (bytes memory) {
        return abi.encodePacked(type(AlphaHook3Pct).creationCode, abi.encode(IPoolManager(BSC_POOL_MANAGER)));
    }

    function creationCode2Pct() public pure returns (bytes memory) {
        return abi.encodePacked(type(AlphaHook2Pct).creationCode, abi.encode(IPoolManager(BSC_POOL_MANAGER)));
    }

    function initCodeHash3Pct() public pure returns (bytes32) {
        return keccak256(creationCode3Pct());
    }

    function initCodeHash2Pct() public pure returns (bytes32) {
        return keccak256(creationCode2Pct());
    }

    // ----------------------------------------------------------------- addresses

    function _addressOf(bytes32 salt, bytes32 initCodeHash) internal view returns (address) {
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, initCodeHash))))
        );
    }

    function computeAddress3Pct(bytes32 salt) public view returns (address) {
        return _addressOf(salt, initCodeHash3Pct());
    }

    function computeAddress2Pct(bytes32 salt) public view returns (address) {
        return _addressOf(salt, initCodeHash2Pct());
    }

    function isValidHookAddress(address hook) public pure returns (bool) {
        return uint160(hook) & HOOK_BITS_MASK == REQUIRED_HOOK_BITS;
    }

    /// @notice Finds the first salt in [start, start+span) whose address carries the hook bits.
    /// @dev The init code hash is taken once up front — calling computeAddress in the loop would
    ///      rebuild the creation code on every iteration and exhaust memory well before a hit
    ///      (1 in 16384 salts qualifies). Keep `span` modest and prefer mining off-chain.
    function findSalt(bool threePct, uint256 start, uint256 span)
        external
        view
        returns (bytes32 salt, address hook)
    {
        bytes32 ich = threePct ? initCodeHash3Pct() : initCodeHash2Pct();
        for (uint256 i = start; i < start + span; ++i) {
            address a = _addressOf(bytes32(i), ich);
            if (isValidHookAddress(a)) return (bytes32(i), a);
        }
        revert SaltNotFound();
    }

    // ------------------------------------------------------------------- deploy

    function deploy3Pct(bytes32 salt) external returns (address hook) {
        address expected = computeAddress3Pct(salt);
        if (expected.code.length != 0) revert AlreadyDeployed(expected);
        if (!isValidHookAddress(expected)) revert InvalidHookAddress(expected);

        hook = address(new AlphaHook3Pct{salt: salt}(IPoolManager(BSC_POOL_MANAGER)));
        if (hook != expected || hook.code.length == 0) revert DeploymentFailed();
        emit HookDeployed(hook, salt, true, msg.sender);
    }

    function deploy2Pct(bytes32 salt) external returns (address hook) {
        address expected = computeAddress2Pct(salt);
        if (expected.code.length != 0) revert AlreadyDeployed(expected);
        if (!isValidHookAddress(expected)) revert InvalidHookAddress(expected);

        hook = address(new AlphaHook2Pct{salt: salt}(IPoolManager(BSC_POOL_MANAGER)));
        if (hook != expected || hook.code.length == 0) revert DeploymentFailed();
        emit HookDeployed(hook, salt, false, msg.sender);
    }
}
