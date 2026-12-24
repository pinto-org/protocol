// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {LibAutoConvertPools} from "contracts/libraries/Convert/LibAutoConvertPools.sol";
import {C} from "contracts/C.sol";
import {ReentrancyGuard} from "contracts/beanstalk/ReentrancyGuard.sol";
import {AutoConvertBase} from "contracts/beanstalk/facets/silo/abstract/AutoConvertBase.sol";
import {AutoConvert, AutoConvertWellObservation, AutoConvertCycle} from "contracts/beanstalk/storage/System.sol";
import {IAutoConvert} from "contracts/interfaces/IAutoConvert.sol";
import {LibAutoConvert} from "contracts/libraries/Convert/LibAutoConvert.sol";
import {LibAutoConvertSchedule} from "contracts/libraries/Convert/LibAutoConvertSchedule.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LibAutoConvertWellSafety} from "contracts/libraries/Convert/LibAutoConvertWellSafety.sol";
import {AUTO_CONVERT_MAX_WELLS, AUTO_CONVERT_MAX_POSITIONS, AUTO_CONVERT_MAX_POSITIONS_PER_WELL, AUTO_CONVERT_OBSERVATION_INTERVAL_TOLERANCE, AUTO_CONVERT_OBSERVATION_AGE} from "contracts/libraries/Convert/AutoConvertConstants.sol";
import {LibAutoConvertPriority} from "contracts/libraries/Convert/LibAutoConvertPriority.sol";
import {LibAutoConvertFlowPause} from "contracts/libraries/Convert/LibAutoConvertFlowPause.sol";
import {LibAutoConvertFlowStorage} from "contracts/libraries/Convert/LibAutoConvertFlowStorage.sol";
import {LibAutoConvertFlowWindow} from "contracts/libraries/Convert/LibAutoConvertFlowWindow.sol";

/**
 * @title AutoConvertViewFacet
 * @notice Read API for lean-v1 group converts, split from administration for EIP-170 headroom.
 */
contract AutoConvertViewFacet is AutoConvertBase, ReentrancyGuard {
    /// @notice Effective outflow multiplier in basis points; defaults to 30,000 (3x).
    function getAutoConvertOutflowMultiplierBps() external view returns (uint32) {
        return LibAutoConvertFlowPause.multiplierBps();
    }

    function getAutoConvertFlowWindow()
        external
        view
        returns (LibAutoConvertFlowWindow.Summary memory)
    {
        return LibAutoConvertFlowWindow.summary();
    }

    function getAutoConvertFlowState()
        external
        view
        returns (LibAutoConvertFlowStorage.State memory)
    {
        return LibAutoConvertFlowStorage.state();
    }

    /// @notice Live ordering, indexed count and coverage for the specified input LP.
    function getAutoConvertPriority(
        address well
    )
        external
        view
        returns (
            bool newestFirst,
            uint40 pintoRate,
            uint40 lpRate,
            uint256 minPositionLp,
            uint256 indexedCount,
            bool complete
        )
    {
        (newestFirst, pintoRate, lpRate) = LibAutoConvertPriority.direction(well);
        AutoConvert storage e = s.sys.autoConvert;
        AutoConvertCycle storage c = s.sys.autoConvertCycles[e.autoConvertCycleId];
        indexedCount = s.sys.orderedDeposits[well].count;
        complete =
            e.configured &&
            e.configuredWellVersion[well] == e.configVersion &&
            c.deprecatedMinPositionBdv == 0 &&
            c.deprecatedMinPositionLp[well] <= 1 &&
            LibAutoConvertPriority.complete(well);
        return (
            newestFirst,
            pintoRate,
            lpRate,
            LibAutoConvertSchedule.positionFloor(well),
            indexedCount,
            complete
        );
    }

    function getAutoConvertNextCandidate(
        address well
    )
        external
        view
        returns (IAutoConvert.PositionRequest memory candidate, bool ready, bytes32 nextNode)
    {
        return LibAutoConvertPriority.preview(well);
    }

    function getAutoConvertState() external view returns (IAutoConvert.State memory state) {
        address[] memory poolAddresses = LibAutoConvertPools.get();
        AutoConvert storage e = s.sys.autoConvert;
        state.configured = e.configured;
        state.active = e.active;
        state.paused = e.paused;
        state.autoConvertCycleId = e.autoConvertCycleId;
        state.configVersion = e.configVersion;
        state.activationSeason = e.activationSeason;
        state.lastUsedObservationSeason = e.lastUsedObservationSeason;
        state.totalBdvConverted = e.totalBdvConverted;
        state.wells = poolAddresses;
    }

    function getAutoConvertLimits() external view returns (IAutoConvert.Limits memory limits) {
        limits.maxWells = uint8(AUTO_CONVERT_MAX_WELLS);
        limits.maxPositions = uint8(AUTO_CONVERT_MAX_POSITIONS);
        limits.maxPositionsPerWell = uint8(AUTO_CONVERT_MAX_POSITIONS_PER_WELL);
        limits.maxPriceImpactBps = uint16(
            Math.ceilDiv((LibAutoConvertSchedule.factor() - 1e18) * 10_000, 1e18)
        );
        limits.observationIntervalTolerance = uint40(AUTO_CONVERT_OBSERVATION_INTERVAL_TOLERANCE);
        limits.maxObservationAge = uint40(AUTO_CONVERT_OBSERVATION_AGE);
        limits.hourlyPriceFactor = LibAutoConvertSchedule.factor();
    }

    function getAutoConvertDurations()
        external
        view
        returns (uint16[144] memory durations, bool configured)
    {
        LibAutoConvertSchedule.State storage policy = LibAutoConvertSchedule.state();
        return (policy.durationSeasonsByCase, policy.durationsConfigured);
    }

    /// @return valueUsd Minimum crate value (USD, 6 decimals) used at the next floor capture.
    /// @return configured False while the $10 default applies.
    function getAutoConvertMinPositionValue()
        external
        view
        returns (uint256 valueUsd, bool configured)
    {
        return LibAutoConvertSchedule.minPositionValue();
    }

    function getAutoConvertSchedule() external view returns (IAutoConvert.Schedule memory result) {
        LibAutoConvertSchedule.State storage schedule = LibAutoConvertSchedule.state();
        if (
            schedule.autoConvertCycleId != s.sys.autoConvert.autoConvertCycleId ||
            !s.sys.autoConvert.active
        ) {
            return result;
        }
        result = IAutoConvert.Schedule(
            schedule.referenceSeason,
            schedule.referencePriceUsd,
            schedule.durationSeasons,
            schedule.hourlyPriceFactor
        );
    }

    function getAutoConvertResetPauseDuration()
        external
        view
        returns (uint32 durationSunrises, bool configured)
    {
        return LibAutoConvertSchedule.resetPauseDuration();
    }

    function getAutoConvertResetPause()
        external
        view
        returns (bool paused, uint40 pauseUntilSeason)
    {
        pauseUntilSeason = LibAutoConvertSchedule.resetPauseUntilSeason();
        paused = s.sys.autoConvert.active && LibAutoConvertSchedule.resetPaused();
    }

    function getAutoConvertResetPolicy()
        external
        view
        returns (IAutoConvert.ScheduleResetPolicy memory result)
    {
        LibAutoConvertSchedule.State storage schedule = LibAutoConvertSchedule.state();
        if (
            !schedule.policyConfigured ||
            schedule.policyAutoConvertCycleId != s.sys.autoConvert.autoConvertCycleId
        ) {
            return result;
        }
        result.configured = true;
        result.bufferBps = schedule.policyBufferBps[0];
        result.cycleResetEnabled =
            s.sys.autoConvert.active &&
            LibAutoConvertSchedule.initialized() &&
            schedule.resetEnabled;
        result.cycleBufferBps = result.cycleResetEnabled ? schedule.resetBufferBps : 0;
    }

    function getAutoConvertWellObservation(
        address well
    ) external view returns (IAutoConvert.WellObservation memory observation) {
        AutoConvertWellObservation storage stored = s.sys.autoConvert.wellObservations[well];
        observation = IAutoConvert.WellObservation({
            valid: stored.valid,
            season: stored.season,
            configVersion: stored.configVersion,
            timestamp: stored.timestamp,
            reserve0: stored.reserve0,
            reserve1: stored.reserve1,
            twaDeltaB: stored.twaDeltaB,
            beanUsdPrice: stored.beanUsdPrice
        });
    }

    function getAutoConvertConfigurationHashes(
        address well
    ) external view returns (bytes32 configuredHash, bytes32 currentHash) {
        configuredHash = s.sys.autoConvert.wellConfigurationHash[well];
        currentHash = LibAutoConvert.configurationHash(well);
    }

    function getAutoConvertWellMaxLp(address well) external view returns (uint256) {
        return s.sys.autoConvert.maxLpPerExecution[well];
    }

    function getAutoConvertWellMinLp(address well) external view returns (uint256) {
        return s.sys.autoConvert.minLpPerExecution[well];
    }

    modifier coherentRead() {
        require(s.sys.reentrantStatus != C.ENTERED, "ReentrancyGuard: reentrant read");
        _;
    }

    function getAutoConvertPlan(
        address well
    )
        external
        view
        coherentRead
        returns (
            uint256 lpAmount,
            uint256 beanAmount,
            uint256 referenceBeanAmount,
            uint256 valueUsd,
            uint256 lossUsd
        )
    {
        LibAutoConvertWellSafety.Plan memory p = LibAutoConvertWellSafety.plan(well);
        return (p.lpAmount, p.beanAmount, p.referenceBeanAmount, p.valueUsd, p.lossUsd);
    }

    function getAutoConvertBasketPlan()
        external
        view
        coherentRead
        returns (uint256 targetPriceWad, IAutoConvert.WellPlan[] memory wells)
    {
        (LibAutoConvertWellSafety.Plan[] memory plans, uint256 target) = LibAutoConvertWellSafety
            .planBasket();
        targetPriceWad = target;
        wells = _wellPlans(plans);
    }

    function _wellPlans(
        LibAutoConvertWellSafety.Plan[] memory plans
    ) private view returns (IAutoConvert.WellPlan[] memory wells) {
        address[] memory poolAddresses = LibAutoConvertPools.get();
        wells = new IAutoConvert.WellPlan[](plans.length);
        for (uint256 i; i < plans.length; ++i) {
            LibAutoConvertWellSafety.Plan memory p = plans[i];
            wells[i] = IAutoConvert.WellPlan({
                well: poolAddresses[i],
                lpAmount: p.lpAmount,
                beanAmount: p.beanAmount,
                valueUsd: p.valueUsd,
                lossUsd: p.lossUsd,
                currentPriceWad: p.currentPriceWad,
                postPriceWad: p.postPriceWad,
                targetAlreadyMet: p.targetAlreadyMet,
                sourceExhausted: p.sourceExhausted
            });
        }
    }

    function getAutoConvertQuote(
        address well,
        uint256 lpAmount
    ) external view coherentRead returns (uint256) {
        return LibAutoConvertWellSafety.validateAndQuote(well, lpAmount);
    }
}
