// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibAutoConvertEconomicPolicy as EconomicPolicy} from "./LibAutoConvertEconomicPolicy.sol";

import {LibAutoConvertWellSafety} from "./LibAutoConvertWellSafety.sol";
import {LibWhitelistedTokens} from "contracts/libraries/Silo/LibWhitelistedTokens.sol";
import {LibAutoConvertPools} from "contracts/libraries/Convert/LibAutoConvertPools.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LibAppStorage, AppStorage} from "contracts/libraries/LibAppStorage.sol";
import {AutoConvert, AutoConvertCursor, AutoConvertCycle, AutoConvertWellObservation} from "contracts/beanstalk/storage/System.sol";
import {LibAutoConvertFlowStorage as Flow} from "./LibAutoConvertFlowStorage.sol";
import {AUTO_CONVERT_MAX_WELLS, AUTO_CONVERT_DEFAULT_MIN_POSITION_VALUE_USD, AUTO_CONVERT_DEFAULT_MAX_HOURLY_PRICE_STEP_BPS, AUTO_CONVERT_AUTOMATIC_WINDOW_UNITS, AUTO_CONVERT_AUTOMATIC_POSITION_UNITS, AUTO_CONVERT_CATCHUP_UNITS_PER_SOPPABLE_WELL} from "./AutoConvertConstants.sol";

/// @notice Fixed cycle rate for a configurable full-Weather-case time to peg. Automatic Up only.
/// @dev Separate namespace: AutoConvert is embedded ahead of other System members.
library LibAutoConvertSchedule {
    bytes32 internal constant SLOT =
        bytes32(uint256(keccak256("pinto.auto.convert.schedule.v1")) - 1);
    uint256 internal constant WAD = 1e18;
    uint256 internal constant PEG = 1e6;
    uint32 internal constant DEFAULT_RESET_PAUSE_DURATION = 24;
    uint256 internal constant DEFAULT_MAX_FACTOR =
        WAD + (AUTO_CONVERT_DEFAULT_MAX_HOURLY_PRICE_STEP_BPS * WAD) / 10_000;
    // Representational ceiling of the existing duration table, not an economic policy cap.
    uint256 internal constant MAX_SEASONS = type(uint16).max;

    struct FloorPass {
        uint32 autoConvertCycleId;
        bool started;
        bool pending;
        bool releasePending;
        bool released;
        bool completed;
        uint256 activeFloor;
        uint256 cycle;
        uint256 dust;
        bool executed;
    }

    struct State {
        uint32 autoConvertCycleId;
        uint32 referenceSeason;
        uint256 referencePriceUsd;
        uint256 durationSeasons;
        uint256 hourlyPriceFactor;
        // Appended namespace storage; never insert into the embedded System.AutoConvert.
        uint32 policyAutoConvertCycleId;
        bool policyConfigured;
        uint16[4] policyBufferBps;
        bool resetEnabled;
        uint16 resetBufferBps;
        uint32 resetPauseAutoConvertCycleId;
        uint40 resetPauseUntilSeason;
        uint32 pauseDurationAutoConvertCycleId;
        bool pauseDurationConfigured;
        uint32 pauseDurationSunrises;
        // Cycle position floor for autoConvertCycleId; releases to any positive LP amount.
        uint256 deprecatedCyclePositionFloorBdv; // Reserved; never read as LP.
        // Per Well: the referenceSeason whose cycle floor was released for that Well.
        mapping(address => uint32) floorReleasedAtReference;
        mapping(address => uint256) cyclePositionFloorLp;
        // Duration policy persists across Auto Convert cycles. Updates affect future starts/resets.
        bool durationsConfigured;
        uint16[144] durationSeasonsByCase;
        // Per Well: LP worth the effective minimum position value.
        // Crates below it never convert, even after the cycle floor releases.
        mapping(address => uint256) dustPositionFloorLp;
        // Latest configured policy (USD, 6 decimals); zero selects the default.
        uint256 minPositionValueUsd;
        // Membership changes invalidate every floor until one coherent basket is replanned.
        bool positionFloorsPending;
        // Floors can be refreshed before the first qualified cycle without reviving an old rate.
        uint32 floorsAutoConvertCycleId;
        // Appended: retain the prior policy for captures before the next Sunrise.
        uint256 effectiveMinPositionValueUsd;
        uint32 minPositionValuePendingSeason;
        // Appended per-Well traversal policy. Reference resets cannot change an in-flight floor.
        mapping(address => FloorPass) floorPasses;
    }

    error InvalidScheduleInputs();
    event AutoConvertDurationsConfigured(uint16[144] durationSeasonsByCase);
    event AutoConvertMinPositionValueConfigured(uint256 valueUsd);
    event AutoConvertMinPositionValueApplied(uint256 valueUsd, uint32 indexed season);
    error InvalidResetPolicy();
    error AutoConvertResetPaused(uint40 pauseUntilSeason);
    event AutoConvertResetPauseStarted(
        uint32 indexed autoConvertCycleId,
        uint32 indexed season,
        uint40 triggeredAt,
        uint40 previousPauseUntilSeason,
        uint40 pauseUntilSeason
    );
    event AutoConvertResetPauseDurationConfigured(
        uint32 indexed autoConvertCycleId,
        uint32 durationSunrises
    );
    event AutoConvertResetPauseExpired(uint32 indexed autoConvertCycleId, uint40 pauseUntilSeason);
    event AutoConvertResetPauseUpdated(
        uint32 indexed autoConvertCycleId,
        uint40 previousPauseUntilSeason,
        uint40 pauseUntilSeason
    );
    event AutoConvertResetPolicyConfigured(uint32 indexed autoConvertCycleId, uint16 bufferBps);
    event AutoConvertResetPauseClearedByCompletion(
        uint32 indexed autoConvertCycleId,
        uint40 pauseUntilSeason
    );
    event AutoConvertScheduleReset(
        uint32 indexed autoConvertCycleId,
        uint32 indexed season,
        uint256 previousReferencePriceUsd,
        uint256 referencePriceUsd,
        uint256 durationSeasons,
        uint256 hourlyPriceFactor,
        uint16 bufferBps
    );
    event AutoConvertPositionFloorSet(
        uint32 indexed autoConvertCycleId,
        address indexed well,
        uint32 indexed season,
        uint256 previousFloorLp,
        uint256 floorLp,
        bool rewound
    );
    event AutoConvertPositionFloorReleased(
        uint32 indexed autoConvertCycleId,
        address indexed well,
        uint32 indexed season,
        uint256 previousFloorLp,
        uint256 floorLp
    );
    event AutoConvertScheduleStarted(
        uint32 indexed autoConvertCycleId,
        uint32 indexed season,
        uint256 referencePriceUsd,
        uint256 durationSeasons,
        uint256 hourlyPriceFactor
    );

    function state() internal pure returns (State storage s) {
        bytes32 slot = SLOT;
        assembly {
            s.slot := slot
        }
    }

    /// @dev Admin validates a configured Auto Convert cycle. Updates affect the active schedule immediately.
    /// No implicit production calibration:
    /// zero is an explicitly selected zero buffer, distinct from unconfigured storage.
    function configureResetPolicy(uint16 bufferBps) internal {
        State storage s = state();
        if (bufferBps >= 10_000) revert InvalidResetPolicy();
        s.policyAutoConvertCycleId = LibAppStorage
            .diamondStorage()
            .sys
            .autoConvert
            .autoConvertCycleId;
        s.policyConfigured = true;
        // Preserve the legacy array's storage footprint; all entries now hold one policy.
        s.policyBufferBps = [bufferBps, bufferBps, bufferBps, bufferBps];
        if (initialized()) {
            s.resetEnabled = true;
            s.resetBufferBps = bufferBps;
        }
        emit AutoConvertResetPolicyConfigured(s.policyAutoConvertCycleId, bufferBps);
    }

    function initialized() internal view returns (bool) {
        State storage s = state();
        return
            s.autoConvertCycleId ==
            LibAppStorage.diamondStorage().sys.autoConvert.autoConvertCycleId &&
            s.hourlyPriceFactor != 0;
    }

    /// @dev The default counts 24 subsequent Sunrises; explicit zero disables the pause.
    function resetPauseDuration() internal view returns (uint32 durationSunrises, bool configured) {
        State storage s = state();
        configured =
            s.pauseDurationConfigured &&
            s.pauseDurationAutoConvertCycleId ==
            LibAppStorage.diamondStorage().sys.autoConvert.autoConvertCycleId;
        durationSunrises = configured ? s.pauseDurationSunrises : DEFAULT_RESET_PAUSE_DURATION;
    }

    function configureResetPauseDuration(uint32 durationSunrises) internal {
        State storage s = state();
        uint40 previousUntil = resetPauseUntilSeason();
        if (_currentSeason() < previousUntil) {
            (uint32 previousDuration, ) = resetPauseDuration();
            // Every live end Season is anchored to the last reset Sunrise. Updating the policy
            // and ending Season together preserves this identity across repeated updates.
            uint256 resetSeason = uint256(previousUntil) - previousDuration;
            uint256 nextUntil = resetSeason + durationSunrises;
            s.resetPauseUntilSeason = durationSunrises == 0 || nextUntil <= _currentSeason()
                ? 0
                : uint40(nextUntil);
            emit AutoConvertResetPauseUpdated(
                LibAppStorage.diamondStorage().sys.autoConvert.autoConvertCycleId,
                previousUntil,
                s.resetPauseUntilSeason
            );
        }
        s.pauseDurationAutoConvertCycleId = LibAppStorage
            .diamondStorage()
            .sys
            .autoConvert
            .autoConvertCycleId;
        s.pauseDurationConfigured = true;
        s.pauseDurationSunrises = durationSunrises;
        emit AutoConvertResetPauseDurationConfigured(
            s.pauseDurationAutoConvertCycleId,
            durationSunrises
        );
    }

    function _startResetPause(uint32 autoConvertCycleId, uint32 season) private {
        (uint32 durationSunrises, ) = resetPauseDuration();
        if (durationSunrises == 0) return;
        State storage s = state();
        uint40 previousUntil = resetPauseUntilSeason();
        s.resetPauseAutoConvertCycleId = autoConvertCycleId;
        s.resetPauseUntilSeason = uint40(uint256(season) + durationSunrises);
        emit AutoConvertResetPauseStarted(
            autoConvertCycleId,
            season,
            uint40(block.timestamp),
            previousUntil,
            s.resetPauseUntilSeason
        );
    }

    function resetPauseUntilSeason() internal view returns (uint40) {
        State storage s = state();
        return
            s.resetPauseAutoConvertCycleId ==
                LibAppStorage.diamondStorage().sys.autoConvert.autoConvertCycleId
                ? s.resetPauseUntilSeason
                : 0;
    }

    function _currentSeason() private view returns (uint32) {
        return LibAppStorage.diamondStorage().sys.season.current;
    }

    function resetPaused() internal view returns (bool) {
        return _currentSeason() < resetPauseUntilSeason();
    }

    function requireResetUnpaused() internal view {
        uint40 until = resetPauseUntilSeason();
        if (_currentSeason() < until) revert AutoConvertResetPaused(until);
    }

    /// @dev Expiry is effective at the ending Season even before this housekeeping runs.
    /// Emit once at the first successful Sunrise at/after the ending Season, independently of
    /// schedule/oracle validity and of any other execution pause.
    function expireResetPause() internal {
        State storage s = state();
        uint40 until = s.resetPauseUntilSeason;
        if (until == 0 || _currentSeason() < until) return;
        delete s.resetPauseUntilSeason;
        emit AutoConvertResetPauseExpired(s.resetPauseAutoConvertCycleId, until);
    }

    /// @dev Relative to the last stored reference, never a recovery/trailing high.
    /// Floor the price threshold so integer rounding cannot permit a sub-buffer drop.
    function reachesReset(
        uint256 price,
        uint256 referencePrice,
        uint16 bufferBps
    ) internal pure returns (bool) {
        return
            price != 0 &&
            price < referencePrice &&
            price <= Math.mulDiv(referencePrice, 10_000 - bufferBps, 10_000);
    }

    /// @dev First installation only; never overwrite governance configuration on a new Auto Convert cycle.
    function initializeDurations() internal {
        if (state().durationsConfigured) return;
        uint16[144] memory durations;
        uint16[4] memory defaults = [uint16(1440), 720, 360, 120];
        for (uint256 i; i < 144; ++i) durations[i] = defaults[i / 36];
        configureDurations(durations);
    }

    /// @dev Caller enforces governance authority. Does not mutate an in-flight schedule.
    function configureDurations(uint16[144] memory durations) internal {
        for (uint256 i; i < 144; ++i) {
            if (durations[i] == 0) revert InvalidScheduleInputs();
        }
        state().durationSeasonsByCase = durations;
        state().durationsConfigured = true;
        emit AutoConvertDurationsConfigured(durations);
    }

    /// @dev Queue the latest policy for the next Sunrise without resetting the cycle.
    /// Replacing a pending update never postpones an already-due policy.
    function configureMinPositionValue(uint256 valueUsd) internal {
        if (valueUsd == 0 || valueUsd > type(uint128).max) revert InvalidScheduleInputs();
        State storage s = state();
        (uint256 previous, ) = minPositionValue();
        if (valueUsd == previous) {
            s.minPositionValueUsd = valueUsd;
            emit AutoConvertMinPositionValueConfigured(valueUsd);
            return;
        }
        if (s.minPositionValuePendingSeason == 0) {
            (s.effectiveMinPositionValueUsd, ) = minPositionValue();
            s.minPositionValuePendingSeason = LibAppStorage.diamondStorage().sys.season.current + 1;
        }
        s.minPositionValueUsd = valueUsd;
        emit AutoConvertMinPositionValueConfigured(valueUsd);
    }

    function minPositionValue() internal view returns (uint256 valueUsd, bool configured) {
        valueUsd = state().minPositionValueUsd;
        configured = valueUsd != 0;
        if (!configured) valueUsd = AUTO_CONVERT_DEFAULT_MIN_POSITION_VALUE_USD;
    }

    function minPositionValueDue() internal view returns (bool) {
        uint32 due = state().minPositionValuePendingSeason;
        return due != 0 && LibAppStorage.diamondStorage().sys.season.current >= due;
    }

    /// @notice Sunrise-only linked boundary. Publish all governance floors atomically,
    /// independently of activation, pauses, qualification and normal cycle capture.
    function refreshMinPositionValue() internal {
        if (!minPositionValueDue()) return;
        State storage s = state();
        address[] memory wells = LibAutoConvertPools.get();
        if (wells.length != 0) {
            (bool planned, , uint256[] memory dust) = _boundedPositionFloorAmounts(
                wells.length,
                true
            );
            if (!planned) revert InvalidScheduleInputs();
            for (uint256 i; i < wells.length; ++i) {
                FloorPass storage pass = s.floorPasses[wells[i]];
                // A governance dust-only update preserves any newer queued cycle target.
                _stagePositionFloor(
                    wells[i],
                    pass.pending &&
                        pass.autoConvertCycleId ==
                        LibAppStorage.diamondStorage().sys.autoConvert.autoConvertCycleId
                        ? pass.cycle
                        : s.cyclePositionFloorLp[wells[i]],
                    dust[i],
                    false
                );
            }
        }
        s.floorsAutoConvertCycleId = LibAppStorage
            .diamondStorage()
            .sys
            .autoConvert
            .autoConvertCycleId;
        s.effectiveMinPositionValueUsd = s.minPositionValueUsd;
        delete s.minPositionValuePendingSeason;
        emit AutoConvertMinPositionValueApplied(
            s.minPositionValueUsd,
            LibAppStorage.diamondStorage().sys.season.current
        );
    }

    function durationForCase(uint256 caseId) internal view returns (uint256) {
        if (caseId >= 144 || !state().durationsConfigured) revert InvalidScheduleInputs();
        return state().durationSeasonsByCase[caseId];
    }

    /// @dev Largest conservative WAD multiplier whose compounded value does not exceed
    /// peg/reference. Upward-rounded powers keep the root below the mathematical root.
    function factorFor(uint256 priceUsd, uint256 seasons) internal pure returns (uint256) {
        if (priceUsd == 0 || priceUsd >= PEG || seasons == 0 || seasons > MAX_SEASONS) {
            revert InvalidScheduleInputs();
        }
        uint256 target = Math.mulDiv(PEG, WAD, priceUsd);
        uint256 low = WAD;
        uint256 high = target; // A one-Season duration can require the entire peg/reference ratio.
        while (low < high) {
            uint256 mid = low + (high - low + 1) / 2;
            if (_power(mid, seasons, target) <= target) low = mid;
            else high = mid - 1;
        }
        return low;
    }

    /// @dev Shortest duration, at least the configured case duration, whose hourly rate fits the
    /// sandwich-safe step. Longer only when the configured duration would need a faster rate.
    /// Saturates at MAX_SEASONS when no representable duration fits the step. In that case
    /// the captured factor is clamped and the nominal duration need not reach peg.
    /// Upward-rounded powers can only shorten it by rounding; capture also clamps the factor.
    function safeDuration(uint256 priceUsd, uint256 seasons) internal view returns (uint256) {
        if (priceUsd == 0 || priceUsd >= PEG || seasons == 0 || seasons > MAX_SEASONS) {
            revert InvalidScheduleInputs();
        }
        uint256 target = Math.mulDiv(PEG, WAD, priceUsd);
        if (
            seasons == MAX_SEASONS || _power(EconomicPolicy.maxFactor(), seasons, target) >= target
        ) {
            return seasons;
        }
        uint256 low = seasons + 1;
        uint256 high = MAX_SEASONS;
        while (low < high) {
            uint256 mid = (low + high) / 2;
            if (_power(EconomicPolicy.maxFactor(), mid, target) >= target) high = mid;
            else low = mid + 1;
        }
        return low;
    }

    function _power(uint256 x, uint256 n, uint256 limit) private pure returns (uint256 result) {
        result = WAD;
        while (n != 0) {
            if (n & 1 != 0) {
                result = Math.mulDiv(result, x, WAD, Math.Rounding.Ceil);
                if (result > limit) return limit + 1;
            }
            n >>= 1;
            if (n != 0) x = Math.min(limit + 1, Math.mulDiv(x, x, WAD, Math.Rounding.Ceil));
        }
    }

    /// @dev No legacy-rate fallback: without an authenticated cycle, sizing allows no rise.
    /// The clamp also bounds a cycle stored before the safe-step limit existed.
    function factor() internal view returns (uint256) {
        State storage s = state();
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        return
            e.active && s.autoConvertCycleId == e.autoConvertCycleId && s.hourlyPriceFactor != 0
                ? Math.min(s.hourlyPriceFactor, EconomicPolicy.maxFactor())
                : WAD;
    }

    /// @notice Called after completed oracle capture, before the market pause decision.
    /// Initial qualification may initialize a schedule in a second, initialization-only call.
    /// Completion is the oracle's current-Sunrise
    /// positive aggregate TWAP signal; missing scheduling inputs cannot suppress it.
    function capture(bool cycleComplete, uint256 caseId, bool caseValid) internal {
        AppStorage storage a = LibAppStorage.diamondStorage();
        AutoConvert storage e = a.sys.autoConvert;
        if (cycleComplete) {
            State storage completed = state();
            delete completed.hourlyPriceFactor;
            delete completed.resetEnabled;
            // End the outstanding reset pause, without changing future reset duration.
            // Natural expiry is handled earlier by stepOracle, with its own event.
            uint40 until = completed.resetPauseUntilSeason;
            if (until != 0) {
                delete completed.resetPauseUntilSeason;
                emit AutoConvertResetPauseClearedByCompletion(
                    completed.resetPauseAutoConvertCycleId,
                    until
                );
            }
            return;
        }
        // Governance emergency pause stops observation/reset work. Market execution
        // pauses and flow-history warmup do not: neither is consulted here.
        if (!e.active || e.paused) return;
        Flow.State storage flow = Flow.state();
        if (!flow.enabled || !flow.counter.activated) {
            // No prior rate may carry into a new qualification cycle.
            delete state().hourlyPriceFactor;
            delete state().resetEnabled;
            return;
        }
        State storage s = state();
        bool resetting = initialized();
        if (resetting && s.positionFloorsPending) {
            // Membership is not a price reset. Require the entire current basket's fresh
            // observations, but preserve the cycle rate/reference and reset-pause deadline.
            _referencePrice(e, a.sys.season.current);
            _setPositionFloors();
            return;
        }
        // Preserve legacy peg cycles until a new Auto Convert cycle explicitly selects a policy.
        if (resetting && !s.resetEnabled) return;
        uint256 referencePrice = _referencePrice(e, a.sys.season.current);
        // A dollar-price touch is neither completion nor a valid new Up reference.
        if (referencePrice >= PEG) return;
        if (resetting && !reachesReset(referencePrice, s.referencePriceUsd, s.resetBufferBps)) {
            return;
        }
        // Supplied directly from this Sunrise's single completed Weather evaluation.
        if (!caseValid) revert InvalidScheduleInputs();
        uint256 duration = safeDuration(referencePrice, durationForCase(caseId));
        uint256 previousReference = s.referencePriceUsd;
        s.autoConvertCycleId = e.autoConvertCycleId;
        s.referenceSeason = a.sys.season.current;
        s.referencePriceUsd = referencePrice;
        s.durationSeasons = duration;
        s.hourlyPriceFactor = Math.min(
            factorFor(referencePrice, duration),
            EconomicPolicy.maxFactor()
        );
        s.resetEnabled = s.policyConfigured && s.policyAutoConvertCycleId == e.autoConvertCycleId;
        s.resetBufferBps = s.resetEnabled ? s.policyBufferBps[0] : 0;
        _setPositionFloors();
        if (resetting) {
            _startResetPause(e.autoConvertCycleId, s.referenceSeason);
            emit AutoConvertScheduleReset(
                e.autoConvertCycleId,
                s.referenceSeason,
                previousReference,
                referencePrice,
                duration,
                s.hourlyPriceFactor,
                s.resetBufferBps
            );
        } else {
            emit AutoConvertScheduleStarted(
                e.autoConvertCycleId,
                s.referenceSeason,
                referencePrice,
                duration,
                s.hourlyPriceFactor
            );
        }
    }

    /// @notice Membership is an immediate floor refresh, never a schedule reset.
    /// @param required Admission requires coherent floors. Removal must stay possible while
    /// a surviving Well cannot be planned (for example, its quote oracle is down): every
    /// floor then stays ineligible until the next Sunrise replans the basket.
    function refreshMembershipFloors(bool required) internal {
        address[] memory wells = LibAutoConvertPools.get();
        if (wells.length == 0) {
            state().positionFloorsPending = false;
            return;
        }
        state().floorsAutoConvertCycleId = LibAppStorage
            .diamondStorage()
            .sys
            .autoConvert
            .autoConvertCycleId;
        (
            bool planned,
            uint256[] memory amounts,
            uint256[] memory dust
        ) = _boundedPositionFloorAmounts(wells.length, false);
        if (planned) _publishPositionFloors(wells, amounts, dust);
        else if (required) revert InvalidScheduleInputs();
        else state().positionFloorsPending = true;
    }

    /// @dev Only a new maintenance traversal needs current market minimums. Execution
    /// keeps the policy under which its batch was selected, even after reaching the end.
    /// A completed pass with live queued candidates is not refreshed or rewound until
    /// execution consumes it, a governance/membership update is pending, or its queue empties.
    /// The first pass uses admission/capture floors. Pass markers from an old Auto Convert cycle are ignored
    /// and cleared by beginPositionFloorPass; they cannot demand or carry a new quote.
    function needsPositionFloorQuote(address well) internal view returns (bool) {
        FloorPass storage pass = state().floorPasses[well];
        return
            pass.autoConvertCycleId ==
            LibAppStorage.diamondStorage().sys.autoConvert.autoConvertCycleId &&
            pass.started &&
            pass.completed &&
            (pass.executed || pass.pending || !_hasQueuedCandidates(well));
    }

    function _hasQueuedCandidates(address well) private view returns (bool) {
        AppStorage storage a = LibAppStorage.diamondStorage();
        bool reverse = a.sys.silo.assetSettings[a.sys.bean].stalkEarnedPerSeason >=
            a.sys.silo.assetSettings[well].stalkEarnedPerSeason;
        AutoConvertCursor storage c = a
            .sys
            .autoConvertCycles[a.sys.autoConvert.autoConvertCycleId]
            .cursors[well][reverse ? 1 : 0];
        return c.initialized && c.queuedCount != 0;
    }

    /// @dev Basket sizing is coupled, but only Wells at a boundary receive the result.
    /// Never queue speculative market quotes for an in-flight traversal.
    function refreshBoundaryFloors(address onlyWell) internal returns (bool) {
        State storage s = state();
        if (s.positionFloorsPending || minPositionValueDue()) return false;
        address[] memory wells = LibAutoConvertPools.get();
        bool needed;
        for (uint256 i; i < wells.length; ++i) {
            if (
                (onlyWell == address(0) || onlyWell == wells[i]) &&
                needsPositionFloorQuote(wells[i])
            ) needed = true;
        }
        if (!needed) return true;
        (
            bool planned,
            uint256[] memory amounts,
            uint256[] memory dust
        ) = _boundedPositionFloorAmounts(wells.length, false);
        if (!planned) return false;
        uint256 slots = _slotsPerWell(wells.length);
        for (uint256 i; i < wells.length; ++i) {
            if (
                (onlyWell == address(0) || onlyWell == wells[i]) &&
                needsPositionFloorQuote(wells[i])
            ) {
                _stagePositionFloor(wells[i], Math.ceilDiv(amounts[i], slots), dust[i], true);
            }
        }
        return true;
    }

    function _slotsPerWell(uint256 wellCount) private view returns (uint256) {
        uint256 catchup = LibWhitelistedTokens.getSoppableWellLpTokens().length *
            AUTO_CONVERT_CATCHUP_UNITS_PER_SOPPABLE_WELL;
        uint256 cost = AUTO_CONVERT_AUTOMATIC_POSITION_UNITS + catchup;
        return Math.max(1, (AUTO_CONVERT_AUTOMATIC_WINDOW_UNITS / cost) / wellCount);
    }

    /// @notice Minimum native LP amount for a deposit from this Well.
    function positionFloor(address well) internal view returns (uint256) {
        AppStorage storage a = LibAppStorage.diamondStorage();
        AutoConvert storage e = a.sys.autoConvert;
        uint32 autoConvertCycleId = e.autoConvertCycleId;
        // Legacy BDV policies and custom LP minima require explicit reconfiguration.
        if (
            !e.configured ||
            e.configuredWellVersion[well] != e.configVersion ||
            a.sys.autoConvertCycles[autoConvertCycleId].deprecatedMinPositionBdv != 0 ||
            a.sys.autoConvertCycles[autoConvertCycleId].deprecatedMinPositionLp[well] > 1
        ) return 0;
        State storage s = state();
        if (s.positionFloorsPending || minPositionValueDue()) return 0;
        if (
            s.autoConvertCycleId != autoConvertCycleId &&
            s.floorsAutoConvertCycleId != autoConvertCycleId
        ) return 0;
        FloorPass storage pass = s.floorPasses[well];
        if (pass.autoConvertCycleId == autoConvertCycleId && pass.started) return pass.activeFloor;
        uint256 dust = Math.max(1, s.dustPositionFloorLp[well]);
        if (s.referenceSeason != 0 && s.floorReleasedAtReference[well] == s.referenceSeason)
            return dust;
        return Math.max(dust, s.cyclePositionFloorLp[well]);
    }

    /// @dev Capture current curve/economic LP targets for the next selection. Each Well
    /// gets an equal conservative slot allocation, priced for distinct owners needing
    /// full Flood catch-up. Selection still enforces the actual shared gas window.
    /// Targets ignore inventory, avoiding circular dependence on the previous floor.
    function _setPositionFloors() private {
        address[] memory wells = LibAutoConvertPools.get();
        (
            bool planned,
            uint256[] memory amounts,
            uint256[] memory dust
        ) = _boundedPositionFloorAmounts(wells.length, false);
        if (!planned) revert InvalidScheduleInputs();
        _publishPositionFloors(wells, amounts, dust);
    }

    function _publishPositionFloors(
        address[] memory wells,
        uint256[] memory amounts,
        uint256[] memory dust
    ) private {
        uint256 slotsPerWell = wells.length == 0 ? 1 : _slotsPerWell(wells.length);
        // No external calls follow: publish all floors in this same atomic capture.
        // Planning failures leave the pending flag and prior storage unchanged.
        state().positionFloorsPending = false;
        for (uint256 i; i < wells.length; ++i) {
            _stagePositionFloor(wells[i], Math.ceilDiv(amounts[i], slotsPerWell), dust[i], true);
        }
    }

    error AutoConvertInsufficientScheduleGas();

    /// @dev Floor planning reads optional live-market dependencies outside the conversion
    /// child. Bound their gas and returndata while retaining enough gas for ordinary Sunrise.
    /// The parent propagates insufficient funding rather than committing a skipped schedule.
    /// Planning failures return `planned = false`; the caller decides whether to revert.
    function _boundedPositionFloorAmounts(
        uint256 wellCount,
        bool governanceOnly
    ) private returns (bool planned, uint256[] memory amounts, uint256[] memory dust) {
        uint256 allowance = 3_500_000;
        if (gasleft() < allowance + allowance / 63 + 2_000_000) {
            revert AutoConvertInsufficientScheduleGas();
        }
        address planner = address(LibAutoConvertWellSafety);
        (uint256 minValueUsd, ) = minPositionValue();
        if (!governanceOnly && state().minPositionValuePendingSeason != 0) {
            minValueUsd = state().effectiveMinPositionValueUsd;
        }
        bytes memory input = abi.encodeWithSelector(
            governanceOnly
                ? LibAutoConvertWellSafety.governancePositionFloorAmounts.selector
                : LibAutoConvertWellSafety.positionFloorAmounts.selector,
            minValueUsd
        );
        bytes memory result = new bytes(
            governanceOnly ? 64 + 32 * wellCount : 128 + 64 * wellCount
        );
        bool success;
        assembly ("memory-safe") {
            success := delegatecall(
                allowance,
                planner,
                add(input, 32),
                mload(input),
                add(result, 32),
                mload(result)
            )
            success := and(success, eq(returndatasize(), mload(result)))
        }
        if (!success) return (false, amounts, dust);
        if (governanceOnly) dust = abi.decode(result, (uint256[]));
        else (amounts, dust) = abi.decode(result, (uint256[], uint256[]));
        planned = (governanceOnly || amounts.length == wellCount) && dust.length == wellCount;
    }

    /// @dev A returning Well must not revive a target from a prior membership,
    /// peg cycle, or Auto Convert cycle. Eligibility queries use the freshly captured floors.
    function clearPositionFloor(address well) internal {
        delete state().cyclePositionFloorLp[well];
        delete state().floorReleasedAtReference[well];
        delete state().dustPositionFloorLp[well];
        delete state().floorPasses[well];
    }

    /// @dev Only maintenance starts the next pass. Execution must keep the policy under
    /// which its entire batch was selected, even when its own scans reach the list end.
    function beginPositionFloorPass(address well, bool maintenance) internal {
        State storage s = state();
        FloorPass storage pass = s.floorPasses[well];
        uint32 autoConvertCycleId = LibAppStorage
            .diamondStorage()
            .sys
            .autoConvert
            .autoConvertCycleId;
        if (pass.autoConvertCycleId != autoConvertCycleId) {
            delete s.floorPasses[well];
            pass.autoConvertCycleId = autoConvertCycleId;
        }
        if (maintenance && pass.completed && pass.pending) {
            uint256 previous = pass.activeFloor;
            pass.started = false;
            s.dustPositionFloorLp[well] = pass.dust;
            if (pass.releasePending) delete s.floorReleasedAtReference[well];
            else if (pass.released && s.referenceSeason != 0)
                s.floorReleasedAtReference[well] = s.referenceSeason;
            pass.pending = false;
            pass.releasePending = false;
            uint256 published = _storeCycleFloor(well, pass.cycle, previous);
            // Refreshing an equivalent effective floor keeps the completed traversal and its live queue.
            if (published == previous && _hasQueuedCandidates(well)) {
                pass.started = true;
                pass.released = s.floorReleasedAtReference[well] == s.referenceSeason;
                pass.executed = false;
            }
        }
        if (!pass.started) {
            pass.activeFloor = positionFloor(well);
            pass.released =
                s.referenceSeason != 0 &&
                s.floorReleasedAtReference[well] == s.referenceSeason;
            pass.started = true;
            pass.completed = false;
            pass.executed = false;
            // Start a real traversal, including prefixes certified under an earlier policy.
            _rewind(LibAppStorage.diamondStorage(), autoConvertCycleId, well);
        }
    }

    /// @dev Physical traversal completion is distinct from exhausting eligible inventory.
    /// Keep candidates executable under this pass until execution consumes them or the queue empties.
    function finishPositionFloorPass(address well, bool completed) internal {
        state().floorPasses[well].completed = completed;
    }

    /// @dev Mark a completed pass as consumed once conversion executes on `well`, allowing
    /// the next boundary maintenance or Sunrise to refresh market minimums.
    function markPositionFloorPassExecuted(address well) internal {
        FloorPass storage pass = state().floorPasses[well];
        uint32 autoConvertCycleId = LibAppStorage
            .diamondStorage()
            .sys
            .autoConvert
            .autoConvertCycleId;
        if (pass.autoConvertCycleId == autoConvertCycleId && pass.started && pass.completed) {
            pass.executed = true;
        }
    }

    function _stagePositionFloor(
        address well,
        uint256 cycle,
        uint256 dust,
        bool resetRelease
    ) private {
        State storage s = state();
        FloorPass storage pass = s.floorPasses[well];
        uint32 autoConvertCycleId = LibAppStorage
            .diamondStorage()
            .sys
            .autoConvert
            .autoConvertCycleId;
        if (pass.autoConvertCycleId != autoConvertCycleId) {
            delete s.floorPasses[well];
            pass.autoConvertCycleId = autoConvertCycleId;
        }
        if (pass.started) {
            pass.pending = true;
            pass.cycle = cycle;
            pass.dust = dust;
            pass.releasePending = pass.releasePending || resetRelease;
            return;
        }
        uint256 previous = positionFloor(well);
        s.dustPositionFloorLp[well] = dust;
        if (resetRelease) delete s.floorReleasedAtReference[well];
        _storeCycleFloor(well, cycle, previous);
        // Even a higher floor invalidates candidates from the previous completed pass.
        if (positionFloor(well) != previous)
            _rewind(LibAppStorage.diamondStorage(), autoConvertCycleId, well);
    }

    function setDustPositionFloor(address well, uint256 floorLp) internal {
        FloorPass storage pass = state().floorPasses[well];
        _stagePositionFloor(
            well,
            pass.pending ? pass.cycle : state().cyclePositionFloorLp[well],
            floorLp,
            false
        );
    }

    function setCyclePositionFloor(address well, uint256 floorLp) internal {
        FloorPass storage pass = state().floorPasses[well];
        _stagePositionFloor(
            well,
            floorLp,
            pass.pending ? pass.dust : state().dustPositionFloorLp[well],
            false
        );
    }

    /// @dev A lower floor invalidates the previously certified skipped prefix.
    function _storeCycleFloor(
        address well,
        uint256 floorLp,
        uint256 previous
    ) private returns (uint256 current) {
        AppStorage storage a = LibAppStorage.diamondStorage();
        uint32 autoConvertCycleId = a.sys.autoConvert.autoConvertCycleId;
        state().cyclePositionFloorLp[well] = floorLp;
        current = positionFloor(well);
        bool rewound = current < previous || (previous == 0 && current != 0);
        if (rewound) _rewind(a, autoConvertCycleId, well);
        emit AutoConvertPositionFloorSet(
            autoConvertCycleId,
            well,
            a.sys.season.current,
            previous,
            current,
            rewound
        );
    }

    /// @notice Once `well` has no eligible crate at the cycle floor, admit the rest of its
    /// non-dust inventory until the next floor refresh. Larger crates are converted
    /// first; the remaining small ones still move the price, only by less.
    /// @return released True when the floor dropped; query again at the governance floor.
    function releasePositionFloor(address well) internal returns (bool released) {
        AppStorage storage a = LibAppStorage.diamondStorage();
        uint32 autoConvertCycleId = a.sys.autoConvert.autoConvertCycleId;
        State storage s = state();
        uint256 previous = positionFloor(well);
        uint256 dust = Math.max(1, s.dustPositionFloorLp[well]);
        if (
            s.autoConvertCycleId != autoConvertCycleId || s.referenceSeason == 0 || previous <= dust
        ) return false;
        s.floorReleasedAtReference[well] = s.referenceSeason;
        FloorPass storage pass = s.floorPasses[well];
        if (pass.autoConvertCycleId == autoConvertCycleId && pass.started) {
            pass.activeFloor = dust;
            pass.released = true;
            pass.completed = false;
            pass.executed = false;
        }
        _rewind(a, autoConvertCycleId, well);
        emit AutoConvertPositionFloorReleased(
            autoConvertCycleId,
            well,
            a.sys.season.current,
            previous,
            dust
        );
        return true;
    }

    function _rewind(AppStorage storage a, uint32 autoConvertCycleId, address well) private {
        AutoConvertCycle storage cycle = a.sys.autoConvertCycles[autoConvertCycleId];
        cycle.cursors[well][0].initialized = false;
        cycle.cursors[well][1].initialized = false;
    }

    function _referencePrice(AutoConvert storage e, uint32 season) private view returns (uint256) {
        address[] memory poolAddresses = LibAutoConvertPools.get();
        if (poolAddresses.length == 0 || poolAddresses.length > AUTO_CONVERT_MAX_WELLS) {
            revert InvalidScheduleInputs();
        }
        uint256 weighted;
        uint256 liquidity;
        for (uint256 i; i < poolAddresses.length; ++i) {
            if (e.configuredWellVersion[poolAddresses[i]] != e.configVersion) {
                revert InvalidScheduleInputs();
            }
            AutoConvertWellObservation storage o = e.wellObservations[poolAddresses[i]];
            if (
                !o.valid ||
                o.season != season ||
                o.configVersion != e.configVersion ||
                o.timestamp != block.timestamp ||
                o.beanUsdPrice == 0 ||
                o.reserve0 <= 1 ||
                o.reserve1 <= 1
            ) revert InvalidScheduleInputs();
            // Captured with the same window as beanUsdPrice; `usdTokenPrice[well]` may
            // cover only a short window after a late Sunrise.
            uint256 weight = o.usdLiquidity;
            if (weight == 0) revert InvalidScheduleInputs();
            weighted += weight * o.beanUsdPrice;
            liquidity += weight;
        }
        uint256 price = weighted / liquidity;
        if (price == 0) revert InvalidScheduleInputs();
        return price;
    }
}
