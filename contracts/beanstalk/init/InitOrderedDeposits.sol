// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {IOrderedDeposits} from "contracts/interfaces/IOrderedDeposits.sol";

/// @notice diamondCut initializer: install ALL accounting hooks and enable tracking atomically.
/// @dev No imported balances. Backfill is separate, authorized and bounded.
contract InitOrderedDeposits {
    function init(address[] calldata tokens, address backfillOperator) external {
        require(tokens.length > 0 && tokens.length <= 32, "Invalid token count");
        require(backfillOperator != address(0), "Missing backfill operator");
        for (uint256 i; i < tokens.length; ++i) {
            // Under delegatecall this is a Diamond self-call, authorized by the facet.
            // Any invalid/duplicate/already-enabled token reverts the entire cut.
            IOrderedDeposits(address(this)).enableOrderedDeposits(tokens[i]);
            IOrderedDeposits(address(this)).setOrderedDepositBackfillOperator(
                tokens[i],
                backfillOperator
            );
        }
    }
}
