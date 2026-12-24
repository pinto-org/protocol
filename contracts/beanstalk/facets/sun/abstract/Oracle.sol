// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {C} from "contracts/C.sol";
import {ReentrancyGuard} from "contracts/beanstalk/ReentrancyGuard.sol";
import {LibFlood} from "contracts/libraries/Silo/LibFlood.sol";
import {LibAutoConvert} from "contracts/libraries/Convert/LibAutoConvert.sol";

/**
 * @title Oracle
 * @notice Tracks the Delta B in available pools.
 */
abstract contract Oracle is ReentrancyGuard {
    //////////////////// ORACLE INTERNAL ////////////////////

    function stepOracle()
        internal
        returns (int256 deltaB, LibFlood.WellDeltaB[] memory observedDeltaBs)
    {
        (deltaB, , observedDeltaBs) = LibAutoConvert.stepOracle();
    }
}
