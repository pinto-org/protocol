// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {ReentrancyGuard} from "contracts/beanstalk/ReentrancyGuard.sol";
import {LibDiamond} from "contracts/libraries/LibDiamond.sol";
import {LibOrderedDeposits} from "contracts/libraries/Silo/LibOrderedDeposits.sol";
import {IOrderedDeposits} from "contracts/interfaces/IOrderedDeposits.sol";
import {LibOrderedDepositMigration} from "contracts/libraries/Silo/LibOrderedDepositMigration.sol";
import {LibOrderedDepositCoverage} from "contracts/libraries/Silo/LibOrderedDepositCoverage.sol";

/**
 *  @notice Stable-pointer Silo index. Index membership does NOT confer Auto Convert eligibility.
 */
contract OrderedDepositsFacet is IOrderedDeposits, ReentrancyGuard {
    event OrderedDepositsEnabled(address indexed token);
    error OrderedDepositsInvalidToken();
    error OrderedDepositsAlreadyEnabled();
    error OrderedDepositsPintoNotIndexed();
    error OrderedDepositsMigrationNotReady(address token);
    error OrderedDepositsInvalidVerification();

    /// @notice Start live tracking. Authorized backfill covers pre-upgrade crates.
    /// @dev One-way enablement avoids silently dropping nodes on later reactivation.
    /// Pinto is never indexed: Auto Convert selects only LP deposits, and indexing every
    /// converted Pinto output would cost about 116k gas per position in Sunrise's capped child.
    function enableOrderedDeposits(address token) external payable nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        if (token == s.sys.bean) revert OrderedDepositsPintoNotIndexed();
        if (s.sys.silo.assetSettings[token].selector == bytes4(0))
            revert OrderedDepositsInvalidToken();
        if (s.sys.orderedDeposits[token].enabled) revert OrderedDepositsAlreadyEnabled();
        s.sys.orderedDeposits[token].enabled = true;
        s.sys.orderedDeposits[token].bitmapEnabled = true;
        emit OrderedDepositsEnabled(token);
    }

    function indexExistingDeposits(
        address token,
        Backfill[] calldata deposits
    ) external payable nonReentrant {
        LibOrderedDeposits.backfill(token, deposits);
    }

    /// @notice Appoint/rotate the backfill wallet; zero revokes its access.
    /// @dev Configuring migration gates Auto Convert until owner-reviewed finalization.
    function setOrderedDepositBackfillOperator(
        address token,
        address operator
    ) external payable nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        if (!s.sys.orderedDeposits[token].enabled || !s.sys.orderedDeposits[token].bitmapEnabled)
            revert OrderedDepositsMigrationNotReady(token);
        LibOrderedDepositMigration.Migration storage migration = LibOrderedDepositMigration
            .state()
            .tokens[token];
        if (migration.verified)
            revert LibOrderedDepositMigration.OrderedDepositsBackfillClosed(token);
        migration.configured = true;
        migration.operator = operator;
        emit OrderedDepositBackfillOperatorSet(token, operator);
    }

    /// @notice Attest to independent verification, recheck live coverage, and close backfill.
    /// @dev The digest identifies an offchain report; it is an owner attestation, not a proof.
    /// All tokens finalize atomically. Normal accounting hooks remain active afterward.
    function finalizeOrderedDepositMigration(
        address[] calldata tokens,
        bytes32 verificationDigest
    ) external payable nonReentrant {
        LibDiamond.enforceIsContractOwner();
        if (tokens.length == 0 || tokens.length > 32 || verificationDigest == bytes32(0))
            revert OrderedDepositsInvalidVerification();
        for (uint256 i; i < tokens.length; ++i) {
            address token = tokens[i];
            LibOrderedDepositMigration.Migration storage migration = LibOrderedDepositMigration
                .state()
                .tokens[token];
            if (
                !migration.configured ||
                migration.verified ||
                !LibOrderedDepositCoverage.complete(token)
            ) revert OrderedDepositsMigrationNotReady(token);
            migration.verified = true;
            migration.operator = address(0);
            migration.verificationDigest = verificationDigest;
            emit OrderedDepositMigrationVerified(token, verificationDigest);
        }
    }

    function getOrderedDepositMigration(
        address token
    ) external view returns (MigrationStatus memory) {
        LibOrderedDepositMigration.Migration storage migration = LibOrderedDepositMigration
            .state()
            .tokens[token];
        return
            MigrationStatus(
                migration.operator,
                migration.configured,
                migration.verified,
                migration.verificationDigest
            );
    }

    function getOrderedDepositId(
        address account,
        address token,
        int96 stem
    ) external pure returns (bytes32) {
        return LibOrderedDeposits.idFor(account, token, stem);
    }

    function getOrderedDepositStatus(address token) external view returns (Status memory) {
        return LibOrderedDeposits.status(token);
    }

    function getOrderedDeposit(address token, bytes32 id) external view returns (Entry memory) {
        return LibOrderedDeposits.entry(token, id);
    }

    function getOrderedDeposits(
        address token,
        bytes32 afterId,
        uint256 limit
    ) external view returns (Entry[] memory entries, bytes32 nextAfter) {
        return LibOrderedDeposits.page(token, afterId, limit);
    }
}
