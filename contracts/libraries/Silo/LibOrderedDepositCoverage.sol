// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {GerminationSide, OrderedDepositList} from "contracts/beanstalk/storage/System.sol";

/// @notice One definition of the live Silo inventory that must be covered by the index.
library LibOrderedDepositCoverage {
    function total(address token) internal view returns (uint256 amount) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        amount =
            uint256(s.sys.silo.balances[token].deposited) +
            s.sys.silo.germinating[GerminationSide.ODD][token].amount +
            s.sys.silo.germinating[GerminationSide.EVEN][token].amount;
        // Earned Pinto is credited to totals but has no deposit crate until planted.
        if (token == s.sys.bean) amount -= s.sys.silo.earnedBeans;
    }

    function complete(address token) internal view returns (bool) {
        OrderedDepositList storage list = LibAppStorage.diamondStorage().sys.orderedDeposits[token];
        return list.enabled && list.bitmapEnabled && list.indexedAmount == total(token);
    }
}
