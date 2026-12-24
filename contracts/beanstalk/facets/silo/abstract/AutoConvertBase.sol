// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {IAutoConvertEvents} from "contracts/interfaces/IAutoConvertEvents.sol";

import {LibAutoConvertPools} from "contracts/libraries/Convert/LibAutoConvertPools.sol";
import {AutoConvert} from "contracts/beanstalk/storage/System.sol";

import {LibAutoConvertFlowStorage} from "contracts/libraries/Convert/LibAutoConvertFlowStorage.sol";

abstract contract AutoConvertBase is IAutoConvertEvents {
    // Compatibility declarations also keep library-emitted logs/errors in facet ABIs.
    // Constants are imported by their consumers, not re-exported through this base.
    error AutoConvertInvalidConfig();
    error AutoConvertInvalidWell(address well);
    error AutoConvertNotConfigured();
    error AutoConvertFlowNotEnabled();
    error AutoConvertAlreadyActive();
    error AutoConvertNotActive();
    error AutoConvertPaused();
    error AutoConvertProtocolPaused();
    error AutoConvertObservationInvalid();
    error AutoConvertObservationUsed();
    error AutoConvertInvalidPositions();
    error AutoConvertDepositUnavailable(address account, int96 stem);
    error AutoConvertWellChanged(address well);
    error AutoConvertWellUnsafe(address well);
    error AutoConvertZeroOutput();
    error AutoConvertNoPositionsSelected();

    /// @dev Deployment may start observation collection before index backfill finishes.
    /// Flow must be enabled, but qualification is earned after activation.
    /// Every execution path independently requires complete deposit coverage.
    function _activate(AutoConvert storage e, uint32 season) internal {
        if (!e.configured) revert AutoConvertNotConfigured();
        if (e.active || e.activationSeason != 0) revert AutoConvertAlreadyActive();
        if (!LibAutoConvertFlowStorage.state().enabled) revert AutoConvertFlowNotEnabled();
        LibAutoConvertPools.requireFloodCatchupFits();
        e.active = true;
        e.activationSeason = season;
        emit AutoConvertActivated(e.autoConvertCycleId, e.activationSeason);
    }

    function _end(AutoConvert storage e) internal {
        if (!e.active) revert AutoConvertNotActive();
        e.active = false;
        e.paused = false;
        emit AutoConvertEnded(e.autoConvertCycleId, e.totalBdvConverted);
    }

    function _contains(address[] memory values, address value) internal pure returns (bool) {
        for (uint256 i; i < values.length; ++i) {
            if (values[i] == value) return true;
        }
        return false;
    }
}
