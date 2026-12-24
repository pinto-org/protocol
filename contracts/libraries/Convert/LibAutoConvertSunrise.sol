// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibAutoConvertConfiguration as Configuration} from "./LibAutoConvertConfiguration.sol";
import {LibAutoConvertAdmission as Admission} from "./LibAutoConvertAdmission.sol";
import {IAutoConvertEvents as Events} from "contracts/interfaces/IAutoConvertEvents.sol";

import {LibAutoConvertSchedule} from "./LibAutoConvertSchedule.sol";
import {LibAutoConvert} from "./LibAutoConvert.sol";
import {LibAutoConvertPools} from "contracts/libraries/Convert/LibAutoConvertPools.sol";
import {LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AutoConvert} from "contracts/beanstalk/storage/System.sol";
import {IAutoConvert} from "contracts/interfaces/IAutoConvert.sol";
import {LibAutoConvertExecution} from "contracts/libraries/Convert/LibAutoConvertExecution.sol";
import {LibAutoConvertAutomatic} from "contracts/libraries/Convert/LibAutoConvertAutomatic.sol";
import {LibAutoConvertFlowStorage} from "contracts/libraries/Convert/LibAutoConvertFlowStorage.sol";
import {AUTO_CONVERT_AUTOMATIC_SCAN_STEPS, AUTO_CONVERT_MAX_WELLS, AUTO_CONVERT_AUTOMATIC_POSITION_UNITS, AUTO_CONVERT_AUTOMATIC_WINDOW_UNITS} from "contracts/libraries/Convert/AutoConvertConstants.sol";
import {LibAutoConvertPriority as Priority} from "contracts/libraries/Convert/LibAutoConvertPriority.sol";

/// @notice Isolates conversion failure without letting a caller choose its gas allowance.
library LibAutoConvertSunrise {
    // Base's 16,777,216 limit covers the ENTIRE transaction. The conversion window is sized
    // from the gas this Sunrise has already USED, never from the gas the caller supplied, so
    // a caller cannot shrink it by sending less: an underfunded call still reverts. Budget
    // keeps 777,216 of the cap for intrinsic and calldata gas, dispatch and modifiers.
    uint256 internal constant SUNRISE_GAS_BUDGET = 16_000_000;
    // Full selection capacity is funded only when EIP-150-adjusted room fits this band.
    // Otherwise a recalibrated linear budget funds the adaptive selection window.
    uint256 internal constant FULL_WINDOW_CHILD_GAS = 11_000_000;
    uint256 internal constant CHILD_BASE_GAS = 4_500_000;
    uint256 internal constant EXPENSIVE_WELL_GAS = 650_000;
    uint256 internal constant CHILD_GAS_PER_UNIT = 18_500;
    uint256 internal constant RETURN_RESERVE = 500_000;
    bytes32 private constant AUTH = keccak256("pinto.group.convert.sunrise.authorization");
    bytes4 private constant EXECUTE = IAutoConvert.sunriseAutoConvert.selector;

    error AutoConvertInsufficientSunriseGas();
    /// @dev Attempt reason when the ordinary Sunrise left no room for even one position.
    error AutoConvertSunriseWindowUnavailable();
    error AutoConvertSunriseOnly();

    /// @dev Schedule writes roll back on dependency failure, but caller underfunding
    /// propagates to the parent and must not commit a season with capture skipped.
    function captureSchedule(
        bool cycleComplete,
        bool initializeOnly,
        uint256 caseId,
        bool caseValid
    ) external {
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        if (LibAutoConvertFlowStorage.state().enabled && e.active && !e.paused) {
            // Begin the existing Sunrise-local memo before schedule/floor planning.
            // The external boundary rolls back a partial fill without hiding schedule work.
            try Configuration.cacheConfigurationHashes(LibAutoConvertPools.get()) {} catch {}
        }
        // A separate call keeps optional policy valuation failure from rolling back
        // completion or a normal capture. Due floors remain closed until a retry succeeds.
        if (!initializeOnly && LibAutoConvertSchedule.minPositionValueDue()) {
            try LibAutoConvert.refreshMinPositionValue() {} catch (bytes memory reason) {
                _scheduleDeferred(reason, 2);
            }
        }
        if (initializeOnly) {
            try LibAutoConvert.initializeSchedule(caseId, caseValid) {} catch (
                bytes memory reason
            ) {
                _scheduleDeferred(reason, 1);
            }
        } else {
            try LibAutoConvert.captureSchedule(cycleComplete, caseId, caseValid) {} catch (
                bytes memory reason
            ) {
                _scheduleDeferred(reason, 0);
            }
        }
    }

    function _scheduleDeferred(bytes memory reason, uint8 stage) private {
        if (bytes4(reason) == LibAutoConvertSchedule.AutoConvertInsufficientScheduleGas.selector) {
            revert LibAutoConvertSchedule.AutoConvertInsufficientScheduleGas();
        }
        emit Events.AutoConvertScheduleDeferred(
            LibAppStorage.diamondStorage().sys.autoConvert.autoConvertCycleId,
            LibAppStorage.diamondStorage().sys.season.current,
            stage
        );
    }

    /// @return windowUnits The automatic window the parent sized for this Sunrise.
    function consumeAuthorization() internal returns (uint256 windowUnits) {
        bytes32 slot = AUTH;
        assembly {
            windowUnits := tload(slot)
            tstore(slot, 0)
        }
        if (msg.sender != address(this) || windowUnits == 0) revert AutoConvertSunriseOnly();
    }

    /// @notice Largest window whose child allowance fits after `used` gas, and that allowance.
    /// Zero units when not even one position fits.
    function window(uint256 used) internal pure returns (uint256 units, uint256 allowance) {
        return window(used, 0);
    }

    function window(
        uint256 used,
        uint256 expensiveWells
    ) internal pure returns (uint256 units, uint256 allowance) {
        require(expensiveWells <= AUTO_CONVERT_MAX_WELLS, "AutoConvert: too many Wells");
        uint256 surcharge = expensiveWells * EXPENSIVE_WELL_GAS;
        uint256 base = CHILD_BASE_GAS + surcharge;
        uint256 full = FULL_WINDOW_CHILD_GAS + surcharge;
        uint256 overhead = used + RETURN_RESERVE;
        if (overhead >= SUNRISE_GAS_BUDGET) return (0, 0);
        // The child receives `allowance`; the parent must hold allowance + allowance / 63 (EIP-150).
        uint256 room = Math.mulDiv(SUNRISE_GAS_BUDGET - overhead, 63, 64);
        if (room >= full) {
            return (AUTO_CONVERT_AUTOMATIC_WINDOW_UNITS, full);
        }
        if (room < base) return (0, 0);
        units = Math.min(AUTO_CONVERT_AUTOMATIC_WINDOW_UNITS, (room - base) / CHILD_GAS_PER_UNIT);
        if (units < AUTO_CONVERT_AUTOMATIC_POSITION_UNITS) return (0, 0);
        allowance = base + units * CHILD_GAS_PER_UNIT;
    }

    /// @param usedBeforeRun Gas already spent in the Sunrise body before this library call.
    /// The local clock excludes EIP-150 gas retained in the caller; using the caller's raw
    /// entry gas here would make the selected window depend on its supplied gas limit.
    function run(address executor, uint256 usedBeforeRun) external {
        uint256 entryGas = gasleft() + usedBeforeRun;
        address[] memory poolAddresses = LibAutoConvertPools.get();
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        Events.Reason skip = _skipReason(e, poolAddresses.length);
        if (skip != Events.Reason.None) {
            if (e.configured) {
                _decision(Events.Outcome.Skipped, skip, address(0), 0, 0, bytes4(0), 0);
            }
            return;
        }
        // Validate readiness before bounded parent maintenance and child sizing.
        for (uint256 i; i < poolAddresses.length; ++i) {
            if (e.configuredWellVersion[poolAddresses[i]] != e.configVersion) {
                _decision(
                    Events.Outcome.PrecheckFailed,
                    Events.Reason.WellUnconfigured,
                    poolAddresses[i],
                    0,
                    0,
                    bytes4(0),
                    0
                );
                return;
            }
            if (!Priority.complete(poolAddresses[i])) {
                _decision(
                    Events.Outcome.PrecheckFailed,
                    Events.Reason.IncompleteIndex,
                    poolAddresses[i],
                    0,
                    0,
                    Priority.AutoConvertIncompleteIndex.selector,
                    0
                );
                return;
            }
            // Oracle capture already received its full bounded allowance. A
            // failed observation cannot execute, so do not demand another 10m
            // of unused gas just to have the child reject it. This also keeps
            // multiple exhausted oracle reads from holding Sunrise hostage.
            if (
                !e.wellObservations[poolAddresses[i]].valid &&
                !Admission.bootstrapActive(poolAddresses[i])
            ) {
                _decision(
                    Events.Outcome.PrecheckFailed,
                    Events.Reason.InvalidOracle,
                    poolAddresses[i],
                    0,
                    0,
                    LibAutoConvertExecution.AutoConvertObservationInvalid.selector,
                    0
                );
                return;
            }
        }
        // Negative TWA deltaB remains necessary. Completed-window prices do not
        // veto EMA eligibility: the child validates authoritative pump EMA prices.
        if (!_anyNegativeTwa(e, poolAddresses)) {
            _decision(
                Events.Outcome.Skipped,
                Events.Reason.NoWellBelowPeg,
                address(0),
                0,
                0,
                bytes4(0),
                0
            );
            return;
        }
        // Quote only new traversals; in-flight scans retain their certified minimums.
        try LibAutoConvert.refreshBoundaryFloors() {} catch (bytes memory reason) {
            _scheduleDeferred(reason, 3);
            return;
        }
        for (uint256 i; i < poolAddresses.length; ++i) {
            Priority.advance(poolAddresses[i], AUTO_CONVERT_AUTOMATIC_SCAN_STEPS);
        }

        _convert(executor, entryGas, poolAddresses);
    }

    function _convert(address executor, uint256 entryGas, address[] memory pools) private {
        // Size from gas USED so far (independent of the caller's limit). Then require the
        // caller to fund that window: an underfunded call reverts the WHOLE Sunrise rather
        // than consuming a season while skipping or shrinking conversion.
        uint256 expensiveWells = Configuration.expensiveWellCount(pools);
        (uint256 units, uint256 allowance) = window(entryGas - gasleft(), expensiveWells);
        if (units == 0) {
            _decision(
                Events.Outcome.PrecheckFailed,
                Events.Reason.WindowUnavailable,
                address(0),
                units,
                allowance,
                AutoConvertSunriseWindowUnavailable.selector,
                0
            );
            return;
        }
        if (gasleft() < allowance + allowance / 63 + RETURN_RESERVE) {
            revert AutoConvertInsufficientSunriseGas();
        }
        bytes memory input = abi.encodeWithSelector(EXECUTE, executor);
        bytes32 slot = AUTH;
        uint256 beforeGas = gasleft();
        bool success;
        bytes4 reason;
        // Copy only the selector: a reverting external dependency cannot force an
        // unbounded returndata allocation in the surviving Sunrise frame.
        assembly ("memory-safe") {
            tstore(slot, units)
            success := call(allowance, address(), 0, add(input, 32), mload(input), 0, 0)
            tstore(slot, 0)
            if and(iszero(success), gt(returndatasize(), 3)) {
                returndatacopy(0, 0, 4)
                reason := mload(0)
            }
        }
        uint256 gasUsed = beforeGas - gasleft();
        Events.Outcome outcome = success ? Events.Outcome.Executed : Events.Outcome.ChildFailed;
        Events.Reason why = Events.Reason.None;
        // An empty selection rolled back nothing: report a skip, keeping the selector.
        if (!success && reason == LibAutoConvertAutomatic.AutoConvertNoPositionsSelected.selector) {
            outcome = Events.Outcome.Skipped;
            why = Events.Reason.NoPositionsSelected;
        }
        _decision(outcome, why, address(0), units, allowance, reason, gasUsed);
    }

    function _anyNegativeTwa(
        AutoConvert storage e,
        address[] memory poolAddresses
    ) private view returns (bool) {
        for (uint256 i; i < poolAddresses.length; ++i) {
            if (
                Admission.bootstrapActive(poolAddresses[i]) ||
                e.wellObservations[poolAddresses[i]].twaDeltaB < 0
            ) return true;
        }
        return false;
    }

    function _decision(
        Events.Outcome outcome,
        Events.Reason reason,
        address well,
        uint256 units,
        uint256 allowance,
        bytes4 failureSelector,
        uint256 gasUsed
    ) private {
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        emit Events.AutoConvertDecision(
            e.autoConvertCycleId,
            LibAppStorage.diamondStorage().sys.season.current,
            e.configVersion,
            outcome,
            reason,
            well,
            units,
            allowance,
            failureSelector,
            gasUsed
        );
    }

    function _skipReason(
        AutoConvert storage e,
        uint256 wells
    ) private view returns (Events.Reason) {
        if (!e.active) return Events.Reason.Inactive;
        if (!e.configured) return Events.Reason.PolicyMissing;
        if (e.paused) return Events.Reason.GovernancePause;
        if (LibAutoConvertSchedule.resetPaused()) return Events.Reason.ResetPause;
        if (LibAutoConvertFlowStorage.pausedByOutflow()) return Events.Reason.OutflowPause;
        LibAutoConvertFlowStorage.State storage flow = LibAutoConvertFlowStorage.state();
        if (!flow.enabled || !flow.counter.activated) return Events.Reason.Qualification;
        if (wells == 0 || wells > AUTO_CONVERT_MAX_WELLS) return Events.Reason.InvalidBasket;
        if (e.lastUsedObservationSeason == LibAppStorage.diamondStorage().sys.season.current) {
            return Events.Reason.ObservationUsed;
        }
        if (LibAutoConvertSchedule.factor() == LibAutoConvertSchedule.WAD) {
            return Events.Reason.NoSchedule;
        }
        return Events.Reason.None;
    }
}
