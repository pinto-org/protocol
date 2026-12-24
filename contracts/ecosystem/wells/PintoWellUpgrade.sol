// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {IERC20} from "@beanstalk/wells1.2/lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IAquifer} from "contracts/interfaces/basin/IAquifer.sol";

interface IPintoWellUpgradeTarget {
    function aquifer() external view returns (address);
    function tokens() external view returns (IERC20[] memory);
    function proxiableUUID() external view returns (bytes32);
}

/** @notice UUPS validation and slot writes separated from the Well to preserve EIP-170 headroom. */
library PintoWellUpgrade {
    bytes32 private constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    uint256 private constant OWNER_SLOT = 354;

    error UpgradeUnauthorized();
    error UpgradeInvalidImplementation();
    error UpgradeCallFailed();

    event Upgraded(address indexed implementation);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    function transferOwnership(address newOwner) external {
        address previousOwner = _owner();
        if (msg.sender != previousOwner || newOwner == address(0)) revert UpgradeUnauthorized();
        _setOwner(newOwner);
        emit OwnershipTransferred(previousOwner, newOwner);
    }

    function upgrade(address newImplementation, bytes calldata data, address self) external {
        if (msg.sender != _owner() || address(this) == self) revert UpgradeUnauthorized();

        IAquifer registry = IAquifer(IPintoWellUpgradeTarget(address(this)).aquifer());
        if (registry.wellImplementation(_implementation()) != self) revert UpgradeUnauthorized();
        if (registry.wellImplementation(newImplementation) == address(0))
            revert UpgradeInvalidImplementation();

        IERC20[] memory currentTokens = IPintoWellUpgradeTarget(address(this)).tokens();
        IERC20[] memory nextTokens = IPintoWellUpgradeTarget(newImplementation).tokens();
        if (currentTokens.length != nextTokens.length) revert UpgradeInvalidImplementation();
        for (uint256 i; i < currentTokens.length; ++i) {
            if (currentTokens[i] != nextTokens[i]) revert UpgradeInvalidImplementation();
        }
        try IPintoWellUpgradeTarget(newImplementation).proxiableUUID() returns (bytes32 slot) {
            if (slot != IMPLEMENTATION_SLOT) revert UpgradeInvalidImplementation();
        } catch {
            revert UpgradeInvalidImplementation();
        }

        bytes32 implementationSlot = IMPLEMENTATION_SLOT;
        assembly {
            sstore(implementationSlot, newImplementation)
        }
        emit Upgraded(newImplementation);

        if (data.length > 0) {
            (bool success, bytes memory returnData) = newImplementation.delegatecall(data);
            if (!success) {
                if (returnData.length == 0) revert UpgradeCallFailed();
                assembly {
                    revert(add(returnData, 32), mload(returnData))
                }
            }
        }
    }

    function _owner() private view returns (address owner_) {
        uint256 slot = OWNER_SLOT;
        assembly {
            owner_ := sload(slot)
        }
    }

    function _setOwner(address newOwner) private {
        uint256 slot = OWNER_SLOT;
        assembly {
            sstore(slot, newOwner)
        }
    }

    function _implementation() private view returns (address implementation_) {
        bytes32 slot = IMPLEMENTATION_SLOT;
        assembly {
            implementation_ := sload(slot)
        }
    }
}
