// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {IAutoConvertEvents} from "contracts/interfaces/IAutoConvertEvents.sol";

interface IAutoConvert is IAutoConvertEvents {
    /// @dev Sunrise-authenticated self-call only, not a keeper entry point.
    function sunriseAutoConvert(address executor) external returns (uint256 bdv);

    struct ConfigInput {
        address[] wells; // Keys for per-Well limits; must cover the live whitelist, never stored as membership.
        uint256[] minLpPerWell;
        uint256[] maxLpPerWell;
    }

    struct PositionRequest {
        address account;
        address well;
        int96 stem;
        uint256 amount;
    }

    struct State {
        bool configured;
        bool active; // Administratively enabled, including while Chill Factor requalifies.
        bool paused;
        // Increments per configureAutoConvert; not per conversion and not a peg cycle.
        uint32 autoConvertCycleId;
        uint32 configVersion;
        uint32 activationSeason;
        uint32 lastUsedObservationSeason;
        uint256 totalBdvConverted;
        address[] wells;
    }

    struct Limits {
        uint8 maxWells;
        uint8 maxPositions;
        uint8 maxPositionsPerWell;
        uint16 maxPriceImpactBps; // Rounded-up effective execution cap; zero before schedule initialization.
        uint40 observationIntervalTolerance;
        uint40 maxObservationAge;
        uint256 hourlyPriceFactor; // WAD; authenticated cycle factor, 1e18 before initialization.
    }

    struct WellObservation {
        bool valid;
        uint32 season;
        uint32 configVersion;
        uint40 timestamp;
        uint128 reserve0;
        uint128 reserve1;
        int256 twaDeltaB;
        uint256 beanUsdPrice;
    }

    function configureAutoConvertDurations(
        uint16[144] calldata durationSeasonsByCase
    ) external payable;
    function getAutoConvertDurations()
        external
        view
        returns (uint16[144] memory durations, bool configured);

    function configureAutoConvertMinPositionValue(uint256 valueUsd) external payable;
    function getAutoConvertMinPositionValue()
        external
        view
        returns (uint256 valueUsd, bool configured);

    struct Schedule {
        uint32 referenceSeason;
        uint256 referencePriceUsd;
        uint256 durationSeasons;
        uint256 hourlyPriceFactor;
    }

    function getAutoConvertSchedule() external view returns (Schedule memory);

    struct ScheduleResetPolicy {
        bool configured;
        uint16 bufferBps;
        bool cycleResetEnabled;
        uint16 cycleBufferBps;
    }

    function getAutoConvertResetPauseDuration()
        external
        view
        returns (uint32 durationSunrises, bool configured);
    /// @notice Global outflow-pause multiplier in basis points; mutable after activation.
    function configureAutoConvertOutflowMultiplier(uint32 multiplierBps) external payable;
    function getAutoConvertOutflowMultiplierBps() external view returns (uint32);

    /// @notice Counts completed Sunrises after the reset Sunrise; updates active pauses from that reset; zero clears them. Does not revive expired pauses.
    function configureAutoConvertResetPauseDuration(uint32 durationSunrises) external payable;

    function getAutoConvertResetPause()
        external
        view
        returns (bool paused, uint40 pauseUntilSeason);

    function getAutoConvertResetPolicy() external view returns (ScheduleResetPolicy memory);
    /// @notice Applies immediately to the active schedule.
    function configureAutoConvertResetPolicy(uint16 bufferBps) external payable;
    function configureAutoConvertResetSettings(
        uint16 bufferBps,
        uint32 durationSunrises
    ) external payable;
    function configureAutoConvertWell(address well, uint256 minLp, uint256 maxLp) external payable;

    struct WellResult {
        address well;
        uint256 lpAmount;
        uint256 beanAmount;
        uint256 bdvConverted;
    }

    struct WellPlan {
        address well;
        uint256 lpAmount;
        uint256 beanAmount;
        uint256 valueUsd;
        uint256 lossUsd;
        uint256 currentPriceWad;
        uint256 postPriceWad;
        bool targetAlreadyMet;
        // All eligible inventory is consumed, absent, or proved integer source dust.
        bool sourceExhausted;
    }

    /// @notice Validates every configured Well. Supply positions only for positive LP amounts,
    /// in configured-Well order. Zero legs are derived onchain from the target or
    /// proved source exhaustion, never chosen by callers.
    function getAutoConvertBasketPlan()
        external
        view
        returns (uint256 targetPriceWad, WellPlan[] memory wells);

    /// @notice Global price safety policy; 0 < maxStepBps <= minimumFeeBps <= 9999.
    function configureAutoConvertPricePolicy(
        uint16 maxStepBps,
        uint16 minimumFeeBps
    ) external payable;
    function getAutoConvertPricePolicy()
        external
        view
        returns (uint16 maxStepBps, uint16 minimumFeeBps);
    /// @notice Fractions use 1e18 = 100%; updates apply to the next interval opening.
    function configureAutoConvertFlowAllowance(
        uint256 liquidityFraction,
        uint256 supplyFraction,
        uint256 minimumUsd
    ) external payable;
    function getAutoConvertFlowAllowancePolicy()
        external
        view
        returns (uint256 liquidityFraction, uint256 supplyFraction, uint256 minimumUsd);
    /// @notice Rows liquidity, columns Pod Rate, lowest to highest. Launch credit remains one-use.
    function configureAutoConvertWaitingPolicy(
        uint16[4][4] calldata waits,
        uint16 launchRemaining
    ) external payable;
    function getAutoConvertWaitingPolicy()
        external
        view
        returns (uint16[4][4] memory waitingObservations, uint16 launchRemaining);

    function configureAutoConvert(ConfigInput calldata config) external payable;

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
        );

    /// @notice ready=false requires maintenance. ready=true/zero account means exhausted.
    /// Capacity is live. No caller-supplied cursor can bypass priority.
    function getAutoConvertNextCandidate(
        address well
    ) external view returns (PositionRequest memory candidate, bool ready, bytes32 nextNode);

    /// @notice Unpaid bounded maintenance, maxSteps 1..64; no conversion or ordering override.
    function advanceAutoConvertPriority(
        address well,
        uint256 maxSteps
    ) external returns (PositionRequest memory candidate, bool ready);

    /// @notice Canonical exact LP input; zero means no useful fill within the policy.
    /// referenceBeanAmount and lossUsd are deprecated and always zero.
    /// Invalid curves/oracles revert. This quote does not waive execution cadence.
    function getAutoConvertPlan(
        address well
    )
        external
        view
        returns (
            uint256 lpAmount,
            uint256 beanAmount,
            uint256 referenceBeanAmount,
            uint256 valueUsd,
            uint256 lossUsd
        );

    function activateAutoConvert() external payable;

    function setAutoConvertPaused(bool paused) external payable;

    function endAutoConvert() external payable;

    function getAutoConvertState() external view returns (State memory state);

    function getAutoConvertLimits() external view returns (Limits memory limits);

    function getAutoConvertWellObservation(
        address well
    ) external view returns (WellObservation memory observation);

    function getAutoConvertConfigurationHashes(
        address well
    ) external view returns (bytes32 configuredHash, bytes32 currentHash);

    function getAutoConvertWellMaxLp(address well) external view returns (uint256);

    function getAutoConvertWellMinLp(address well) external view returns (uint256);

    function getAutoConvertQuote(address well, uint256 lpAmount) external view returns (uint256);
}
