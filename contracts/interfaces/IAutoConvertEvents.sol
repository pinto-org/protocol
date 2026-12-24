// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

/// @notice Canonical Auto Convert logs; no storage or callable Diamond selectors.
interface IAutoConvertEvents {
    enum Outcome {
        Skipped,
        PrecheckFailed,
        ChildFailed,
        Executed
    }
    enum Reason {
        None,
        Inactive,
        PolicyMissing,
        GovernancePause,
        ResetPause,
        OutflowPause,
        Qualification,
        InvalidBasket,
        ObservationUsed,
        NoSchedule,
        WellUnconfigured,
        IncompleteIndex,
        InvalidOracle,
        WindowUnavailable,
        NoWellBelowPeg,
        // Appended: the child ran and selected nothing (no Well needed a conversion, or no
        // eligible crate was selectable yet). Reported with Outcome.Skipped; nothing changed.
        NoPositionsSelected
    }
    event AutoConvertDecision(
        uint32 indexed autoConvertCycleId,
        uint32 indexed season,
        uint32 configVersion,
        Outcome outcome,
        Reason reason,
        address well,
        uint256 windowUnits,
        uint256 gasAllowance,
        bytes4 failureSelector,
        uint256 gasUsed
    );
    /// stage: 0 = recurring capture, 1 = newly qualified initialization, 2 = dollar-policy update,
    /// 3 = pre-selection floor refresh. Never copy unbounded revert data.
    event AutoConvertScheduleDeferred(
        uint32 indexed autoConvertCycleId,
        uint32 indexed season,
        uint8 stage
    );
    event AutoConvertParameters(uint32 indexed autoConvertCycleId, uint32 indexed configVersion);
    event AutoConvertWellPolicy(
        uint32 indexed autoConvertCycleId,
        uint32 indexed configVersion,
        address indexed well,
        uint256 minLp,
        uint256 maxLp,
        bytes32 configurationHash
    );
    event AutoConvertFeePolicyBound(
        address indexed well,
        address indexed settings,
        uint256 feeBps,
        uint256 feeVersion
    );
    event AutoConvertConfigurationVersion(uint32 indexed autoConvertCycleId, uint32 configVersion);

    /// Static tuples keep the complete telemetry together without extra companion logs.
    /// mode: production executions use 2 = Sunrise child; 0/1 are test harness modes.
    struct ExecutionDetails {
        uint32 configVersion;
        uint8 mode;
        uint256 marketTargetWad;
        uint256 targetPriceWad; // Initial planning reference; trimmed Wells can finish at different prices.
        uint256 referenceLossUsd; // Deprecated, always zero; retained event decoding layout.
        bool inventoryLimited; // True when automatic selection required trimming.
    }

    /// flags: bit 0 target already met; bit 1 entire eligible source exhausted.
    struct WellPlanDetails {
        uint256 currentPriceWad;
        uint256 postPriceWad;
        uint256 valueUsd;
        uint256 lossUsd; // Deprecated, always zero.
        uint8 flags;
    }

    /// reason: 0 valid; 1 base data; 2 mature window; 3 reserves; 4 price; 5 bounded capture failed.
    struct OracleDetails {
        uint8 reason;
        uint256 lookback;
        uint256 reserve0;
        uint256 reserve1;
    }

    struct FlowStateData {
        uint256 requiredChillFactor;
        uint256 chillFactor;
        bool qualified;
        bool measurementValid;
        bool outflowPaused;
        uint256 liquidityUsd;
        uint256 supplyUsd;
        // Close only: false means no initialized counter observation was processed.
        bool observationProcessed;
        uint8 status;
        uint256 observationAllowanceUsd;
        uint256 adverseUsd;
        // Open only: validity is independent of the closed interval's measurementValid.
        bool openingValid;
        uint256 pintoPriceUsd;
        uint256 openingAllowanceUsd;
    }
    event AutoConvertConfigured(
        uint32 indexed autoConvertCycleId,
        uint32 indexed configVersion,
        address[] wells
    );
    event AutoConvertActivated(uint32 indexed autoConvertCycleId, uint32 indexed activationSeason);
    event AutoConvertPauseChanged(uint32 indexed autoConvertCycleId, bool paused);
    event AutoConvertEnded(uint32 indexed autoConvertCycleId, uint256 totalBdvConverted);
    event AutoConvertBatch(
        uint32 indexed autoConvertCycleId,
        uint32 indexed observationSeason,
        uint256 wellCount,
        uint256 bdvConverted,
        address executor,
        uint256 reward, // Deprecated, always zero; retained event decoding layout.
        ExecutionDetails details
    );
    event AutoConvertWell(
        uint32 indexed autoConvertCycleId,
        uint32 indexed observationSeason,
        address indexed well,
        uint256 lpAmount,
        uint256 beanAmount,
        uint256 bdvConverted,
        WellPlanDetails plan
    );
    event AutoConvertPosition(
        uint32 indexed autoConvertCycleId,
        address indexed account,
        address indexed well,
        int96 stem,
        uint256 lpAmount,
        uint256 beanAmount,
        uint256 bdv
    );
    event AutoConvertWellOracle(
        uint32 indexed season,
        uint32 indexed configVersion,
        address indexed well,
        bool valid,
        int256 twaDeltaB,
        uint256 beanUsdPrice,
        OracleDetails details
    );
    /// phase: 0 = closed interval, 1 = next opening. measurementValid always describes the closed interval.
    event AutoConvertFlowState(
        uint32 indexed autoConvertCycleId,
        uint32 indexed season,
        uint32 configVersion,
        uint8 phase,
        FlowStateData state
    );
    /// Frozen opening valuation, not a fresh spot quote. Published once per measured Well/season.
    event AutoConvertFlowSample(
        uint32 indexed season,
        address indexed well,
        uint40 openedAt,
        int256 nativeFlow,
        uint256 quotePriceUsd,
        uint256 tokenUnit,
        int256 flowUsd
    );
    event AutoConvertPriorityProgress(
        uint32 indexed autoConvertCycleId,
        address indexed well,
        bool newestFirst,
        bytes32 nextNode,
        address candidate,
        int96 stem,
        uint256 amount,
        bool ready
    );
    event SiloRedemptionWellEnabled(address indexed well);
}
