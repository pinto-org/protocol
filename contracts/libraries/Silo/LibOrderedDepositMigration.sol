// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibDiamond} from "contracts/libraries/LibDiamond.sol";

/// @notice Backfill authority and reviewed readiness, separate from live index coverage.
/// @dev Namespaced storage leaves existing System and ordered-list storage untouched.
library LibOrderedDepositMigration {
    bytes32 internal constant POSITION = keccak256("pinto.ordered.deposit.migration.v1");

    struct Migration {
        address operator;
        bool configured;
        bool verified;
        bytes32 verificationDigest;
    }

    struct Storage {
        mapping(address => Migration) tokens;
    }

    error OrderedDepositsBackfillUnauthorized();
    error OrderedDepositsBackfillClosed(address token);

    function state() internal pure returns (Storage storage store) {
        bytes32 position = POSITION;
        assembly ("memory-safe") {
            store.slot := position
        }
    }

    function authorizeBackfill(address token) internal view {
        Migration storage migration = state().tokens[token];
        if (migration.verified) revert OrderedDepositsBackfillClosed(token);
        // An unconfigured index is owner-only, never permissionless. The release
        // initializer explicitly appoints the wallet before the cut can commit.
        if (
            msg.sender != LibDiamond.contractOwner() &&
            msg.sender != address(this) &&
            (!migration.configured || msg.sender != migration.operator)
        ) revert OrderedDepositsBackfillUnauthorized();
    }

    function ready(address token) internal view returns (bool) {
        Migration storage migration = state().tokens[token];
        return !migration.configured || migration.verified;
    }
}
