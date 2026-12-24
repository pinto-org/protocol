// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibAutoConvertSchedule} from "contracts/libraries/Convert/LibAutoConvertSchedule.sol";

/// @notice Initializes the full-case duration table when upgrading an existing deployment.
/// @dev Execute through the owner-authorized diamondCut initializer. Existing schedules and
/// previously configured durations are preserved. New Auto Convert cycles initialize through the admin facet.
contract InitAutoConvertDurations {
    function init() external {
        LibAutoConvertSchedule.initializeDurations();
    }
}
