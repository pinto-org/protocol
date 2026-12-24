// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibTractorStorage} from "./LibTractorStorage.sol";

/**
 * @notice Limits Tractor identity during outbound calls.
 * @dev An approved, statically signed Pipe step may use publisher authority only
 * through the reviewed caller and selector pairs associated with that root.
 */
library LibTractorPipe {
    bytes32 private constant STORAGE_SLOT = keccak256("pinto.tractor.pipe.policy");
    bytes32 private constant SCOPE_SLOT = keccak256("pinto.tractor.pipe.scope");
    bytes32 private constant SIGNED_CALL_SLOT = keccak256("pinto.tractor.pipe.signed-call");
    bytes32 private constant PUBLISHER_SLOT = keccak256("pinto.tractor.pipe.publisher");
    bytes32 private constant OPERATOR_SLOT = keccak256("pinto.tractor.pipe.operator");
    bytes32 private constant ORDER_HASH_SLOT = keccak256("pinto.tractor.pipe.order");
    bytes32 private constant DENIED = bytes32(uint256(1));

    struct Callback {
        address caller;
        bytes32 codeHash;
        bytes4[] selectors;
    }

    struct Policy {
        address target;
        bytes4 selector;
        bytes32 codeHash;
        Callback[] callbacks;
    }

    struct Root {
        bytes32 codeHash;
        bytes32 scope;
    }

    struct Frame {
        address payable publisher;
        address operator;
        bytes32 orderHash;
        bytes32 scope;
    }

    struct PipeStorage {
        uint256 revision;
        mapping(address => mapping(bytes4 => Root)) roots;
        mapping(bytes32 => mapping(address => mapping(bytes4 => bytes32))) callbacks;
    }

    event TractorPipePolicySet(address indexed target, bytes4 indexed selector, bytes32 codeHash);

    error InvalidTractorPipePolicy();

    function _storage() private pure returns (PipeStorage storage ps) {
        bytes32 slot = STORAGE_SLOT;
        assembly ("memory-safe") {
            ps.slot := slot
        }
    }

    function setPolicy(Policy calldata policy) internal {
        if (policy.target == address(0) || policy.target == address(this)) {
            revert InvalidTractorPipePolicy();
        }

        PipeStorage storage ps = _storage();
        if (policy.codeHash == bytes32(0)) {
            if (policy.callbacks.length != 0) revert InvalidTractorPipePolicy();
            delete ps.roots[policy.target][policy.selector];
        } else {
            if (
                policy.target.code.length == 0 ||
                policy.target.codehash != policy.codeHash ||
                policy.callbacks.length == 0
            ) revert InvalidTractorPipePolicy();

            // Replacing a policy also revokes permissions omitted from the replacement.
            bytes32 scope = bytes32(++ps.revision + 1);
            ps.roots[policy.target][policy.selector] = Root(policy.codeHash, scope);
            for (uint256 i; i < policy.callbacks.length; ++i) {
                Callback calldata callback = policy.callbacks[i];
                if (
                    callback.caller == address(this) ||
                    callback.caller.code.length == 0 ||
                    callback.caller.codehash != callback.codeHash ||
                    callback.selectors.length == 0
                ) revert InvalidTractorPipePolicy();

                for (uint256 j; j < callback.selectors.length; ++j) {
                    ps.callbacks[scope][callback.caller][callback.selectors[j]] = callback.codeHash;
                }
            }
        }
        emit TractorPipePolicySet(policy.target, policy.selector, policy.codeHash);
    }

    function setSignedCall(bytes32 digest) internal {
        bytes32 slot = SIGNED_CALL_SLOT;
        assembly ("memory-safe") {
            tstore(slot, digest)
        }
    }

    function _signedCall() private view returns (bytes32 digest) {
        bytes32 slot = SIGNED_CALL_SLOT;
        assembly ("memory-safe") {
            digest := tload(slot)
        }
    }

    function _scope() private view returns (bytes32 scope) {
        bytes32 slot = SCOPE_SLOT;
        assembly ("memory-safe") {
            scope := tload(slot)
        }
    }

    function _setScope(bytes32 scope) private {
        bytes32 slot = SCOPE_SLOT;
        assembly ("memory-safe") {
            tstore(slot, scope)
        }
    }

    function inTractor() internal view returns (bool) {
        return
            uint160(address(LibTractorStorage.tractorStorage().activePublisher)) > 1 ||
            _scope() != bytes32(0);
    }

    function suspendScope() internal {
        LibTractorStorage.TractorStorage storage ts = LibTractorStorage.tractorStorage();
        ts.activePublisher = payable(address(1));
        ts.operator = address(1);
        ts.currentBlueprintHash = bytes32(uint256(1));
        _setScope(DENIED);
    }

    function deny() internal returns (Frame memory previous) {
        LibTractorStorage.TractorStorage storage ts = LibTractorStorage.tractorStorage();
        previous.scope = _scope();
        previous.publisher = ts.activePublisher;
        previous.operator = ts.operator;
        previous.orderHash = ts.currentBlueprintHash;

        // Old identity resolvers also see an ordinary caller after suspension.
        suspendScope();
    }

    function restore(Frame memory previous) internal {
        LibTractorStorage.TractorStorage storage ts = LibTractorStorage.tractorStorage();
        ts.activePublisher = previous.publisher;
        ts.operator = previous.operator;
        ts.currentBlueprintHash = previous.orderHash;
        if (previous.scope == bytes32(0)) {
            bytes32 publisherSlot = PUBLISHER_SLOT;
            bytes32 operatorSlot = OPERATOR_SLOT;
            bytes32 orderHashSlot = ORDER_HASH_SLOT;
            assembly ("memory-safe") {
                tstore(publisherSlot, 0)
                tstore(operatorSlot, 0)
                tstore(orderHashSlot, 0)
            }
        }
        _setScope(previous.scope);
    }

    function enter(address target, bytes calldata data) internal returns (Frame memory previous) {
        previous = deny();
        if (
            previous.scope != bytes32(0) || data.length < 4 || _signedCall() != keccak256(msg.data)
        ) {
            return previous;
        }

        Root storage root = _storage().roots[target][bytes4(data)];
        if (root.scope != bytes32(0) && root.codeHash == target.codehash) {
            // Zero is also inactive for the old publisher resolver. Distinguish
            // an approved frame from the normal address(1) hot path.
            LibTractorStorage.TractorStorage storage ts = LibTractorStorage.tractorStorage();
            ts.activePublisher = payable(address(0));
            ts.operator = address(0);
            ts.currentBlueprintHash = bytes32(0);

            address publisher = previous.publisher;
            address operator = previous.operator;
            bytes32 orderHash = previous.orderHash;
            bytes32 publisherSlot = PUBLISHER_SLOT;
            bytes32 operatorSlot = OPERATOR_SLOT;
            bytes32 orderHashSlot = ORDER_HASH_SLOT;
            assembly ("memory-safe") {
                tstore(publisherSlot, publisher)
                tstore(operatorSlot, operator)
                tstore(orderHashSlot, orderHash)
            }
            _setScope(root.scope);
        }
    }

    function _allowsPublisher() private view returns (bool) {
        bytes32 scope = _scope();
        if (uint256(scope) <= uint256(DENIED)) return false;
        bytes32 codeHash = _storage().callbacks[scope][msg.sender][msg.sig];
        return codeHash != bytes32(0) && codeHash == msg.sender.codehash;
    }

    function publisher() internal view returns (address payable account) {
        if (_allowsPublisher()) {
            bytes32 slot = PUBLISHER_SLOT;
            assembly ("memory-safe") {
                account := tload(slot)
            }
        }
    }

    function operator() internal view returns (address account) {
        if (_allowsPublisher()) {
            bytes32 slot = OPERATOR_SLOT;
            assembly ("memory-safe") {
                account := tload(slot)
            }
        }
    }

    function orderHash() internal view returns (bytes32 hash) {
        if (_allowsPublisher()) {
            bytes32 slot = ORDER_HASH_SLOT;
            assembly ("memory-safe") {
                hash := tload(slot)
            }
        }
    }
}
