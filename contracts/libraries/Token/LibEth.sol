/*
 SPDX-License-Identifier: MIT
*/

pragma solidity ^0.8.20;

import "../LibAppStorage.sol";
import "../LibTractor.sol";

/**
 * @title LibEth
 * @notice Tracks whose Ether this contract holds while other contracts run.
 * @dev Pipeline calls any contract, and the protocol is not locked during it. That contract can call back,
 * and must not be able to use or receive Ether that the caller of Pipeline left here for a later step, or
 * for the refund. Only what it sends itself.
 *
 * One transient slot holds the Ether here that does not belong to the running call:
 *  - {OUTSIDE} while Pipeline runs: all of it, until a call brings its own.
 *  - The balance before that call during a call made from there.
 *  - 0 otherwise. A transaction starts with an empty slot.
 **/

library LibEth {
    bytes32 private constant RESERVED_SLOT = keccak256("pinto.eth.reserved");
    uint256 private constant OUTSIDE = type(uint256).max;

    /**
     * @notice Must start every function that uses Ether, and every function that runs several of them.
     * @return previous To {restore} at the end.
     */
    function enter() internal returns (uint256 previous) {
        previous = _reserved();
        if (previous == OUTSIDE) restore(address(this).balance - msg.value);
    }

    /**
     * @notice Must come before every call to Pipeline that does not lock the protocol.
     * @return previous To {restore} right after it.
     */
    function leave() internal returns (uint256 previous) {
        previous = _reserved();
        restore(OUTSIDE);
    }

    function restore(uint256 previous) internal {
        bytes32 slot = RESERVED_SLOT;
        assembly ("memory-safe") {
            tstore(slot, previous)
        }
    }

    /**
     * @notice Verifies that the running call can use `value` Ether.
     */
    function requireAvailable(uint256 value) internal view {
        require(value <= _available(), "Eth: insufficient balance");
    }

    function refundEth() internal {
        if (_available() > 0) refundEth(LibTractor._user());
    }

    function refundEth(address payable recipient) internal {
        uint256 value = _available();
        if (value > 0) {
            (bool success, ) = recipient.call{value: value}(new bytes(0));
            require(success, "Eth transfer Failed.");
        }
    }

    function _available() private view returns (uint256) {
        uint256 balance = address(this).balance;
        uint256 reserved = _reserved();
        return balance > reserved ? balance - reserved : 0;
    }

    function _reserved() private view returns (uint256 reserved) {
        bytes32 slot = RESERVED_SLOT;
        assembly ("memory-safe") {
            reserved := tload(slot)
        }
    }
}
