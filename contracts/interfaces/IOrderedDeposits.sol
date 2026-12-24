// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

interface IOrderedDeposits {
    struct Backfill {
        address account;
        int96 stem;
    }

    struct Entry {
        bytes32 id;
        bytes32 previous;
        bytes32 next;
        address account;
        int96 stem;
        uint256 amount;
        uint256 bdv;
    }

    struct Status {
        bool enabled;
        bool complete;
        bytes32 head;
        bytes32 tail;
        uint256 count;
        uint256 indexedAmount;
        uint256 depositedAmount;
    }

    struct MigrationStatus {
        address operator;
        bool configured;
        bool verified;
        bytes32 verificationDigest;
    }

    event OrderedDepositBackfillOperatorSet(address indexed token, address indexed operator);
    event OrderedDepositMigrationVerified(
        address indexed token,
        bytes32 indexed verificationDigest
    );

    function enableOrderedDeposits(address token) external payable;
    function indexExistingDeposits(address token, Backfill[] calldata deposits) external payable;
    function setOrderedDepositBackfillOperator(address token, address operator) external payable;
    function finalizeOrderedDepositMigration(
        address[] calldata tokens,
        bytes32 verificationDigest
    ) external payable;
    function getOrderedDepositMigration(
        address token
    ) external view returns (MigrationStatus memory);
    function getOrderedDepositId(
        address account,
        address token,
        int96 stem
    ) external pure returns (bytes32);
    function getOrderedDepositStatus(address token) external view returns (Status memory);
    function getOrderedDeposit(address token, bytes32 id) external view returns (Entry memory);
    /// @notice Returns up to limit entries strictly after `afterId`; zero starts at the head.
    /// @return entries The ordered live deposits in this page.
    /// @return nextAfter Last returned ID when more entries remain, otherwise zero.
    function getOrderedDeposits(
        address token,
        bytes32 afterId,
        uint256 limit
    ) external view returns (Entry[] memory entries, bytes32 nextAfter);
}
