// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibAppStorage, AppStorage} from "contracts/libraries/LibAppStorage.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {LibAutoConvertFlowCounter as Counter} from "./LibAutoConvertFlowCounter.sol";
import {LibAutoConvertFlowPolicy as Policy} from "./LibAutoConvertFlowPolicy.sol";

/// @dev New namespace: never extend embedded System.AutoConvert (mappings follow it).
library LibAutoConvertFlowStorage {
    bytes32 internal constant SLOT =
        bytes32(uint256(keccak256("pinto.auto.convert.initial.flow.v1")) - 1);
    // Independent append-only namespace for per-Well flow-meter invalidity tracking.
    // Kept separate from `State` to preserve `State`'s storage layout and public tuple ABI.
    bytes32 internal constant METER_SLOT =
        bytes32(uint256(keccak256("pinto.auto.convert.flow.meters.v1")) - 1);

    struct MeterState {
        // 0 = untracked; `invalidity + 1` = tracked at `invalidity`.
        mapping(address => uint256) lastInvalidityPlusOne;
    }

    // Retained for opening supply valuation, not a qualification price threshold.
    enum PriceAggregation {
        Unselected,
        QuoteLiquidityWeighted,
        Highest
    }

    struct WellReference {
        address well;
        bytes32 configuration;
        int256 cumulative;
        uint256 invalidity;
        uint256 quotePriceUsd;
        uint256 tokenUnit;
        uint256 completedQuoteReserve;
    }

    struct Snapshot {
        bool valid;
        uint32 season;
        uint32 configVersion;
        uint40 timestamp;
        uint256 pintoPriceUsd;
        WellReference[] wells;
    }

    struct State {
        bool enabled;
        PriceAggregation priceAggregation;
        Counter.State counter;
        Snapshot opening;
        Policy.OpeningValues values;
        uint256 pintoSupply;
        uint256 unharvestablePods;
        // Appended: latest completed liquidity × Pod Rate requirement; zero if unavailable.
        uint256 requiredChillFactor;
        // Appended hourly outflow-pause decision. Invalid measurements retain the pause.
        bool outflowPaused;
        bool outflowMeasurementValid;
        uint40 outflowObservedAt;
        uint256 outflowAverageUsd; // Adverse rolling-average USD/hour; zero if invalid.
        uint256 outflowAllowanceUsd; // Effective USD/hour allowance; threshold uses the configured multiplier.
        // Armed only by the first atomic release, consumed at the first valid
        // baseline or cancelled by authenticated cycle completion. Never rearmed by configuration.
        bool launchCreditPending;
    }

    function state() internal pure returns (State storage s) {
        bytes32 slot = SLOT;
        assembly {
            s.slot := slot
        }
    }

    function meterState() internal pure returns (MeterState storage m) {
        bytes32 slot = METER_SLOT;
        assembly {
            m.slot := slot
        }
    }

    /// @dev Returns `invalidity + 1` from a surviving legacy `opening` snapshot if `opening.valid`
    /// contains `well`, or `0` when no surviving opening reference exists.
    function legacyOpeningInvalidityPlusOne(address well) internal view returns (uint256) {
        Snapshot storage opening = state().opening;
        if (!opening.valid) return 0;
        uint256 len = opening.wells.length;
        for (uint256 i; i < len; ++i) {
            if (opening.wells[i].well == well) {
                return opening.wells[i].invalidity + 1;
            }
        }
        return 0;
    }

    /// @dev Records `well`'s latest observed `invalidity` generation.
    /// When `well` is not yet in `MeterState`, falls back to any surviving legacy `opening`
    /// reference; if `failClosedIfUnseeded` is true and no legacy reference survives either
    /// (e.g. an already-enabled pre-upgrade deployment with `opening.valid == false`), seeds
    /// the live generation and returns `true` so callers fail closed until a clean 24h window.
    function observeInvalidity(
        address well,
        uint256 invalidity,
        bool failClosedIfUnseeded
    ) internal returns (bool changed) {
        MeterState storage m = meterState();
        uint256 encoded = invalidity + 1;
        uint256 prev = m.lastInvalidityPlusOne[well];
        if (prev == encoded) return false;
        if (prev == 0) {
            prev = legacyOpeningInvalidityPlusOne(well);
            if (prev == 0) {
                changed = failClosedIfUnseeded;
            } else if (prev != encoded) {
                changed = true;
            }
        } else {
            changed = true;
        }
        m.lastInvalidityPlusOne[well] = encoded;
    }

    function observeInvalidity(address well, uint256 invalidity) internal returns (bool changed) {
        return observeInvalidity(well, invalidity, false);
    }

    function clearTrackedInvalidity(address well) internal {
        delete meterState().lastInvalidityPlusOne[well];
    }

    /// @dev Read-only check comparing live `tradingFlow().invalidity` of every currently
    /// whitelisted tracked Well against its persisted generation, falling back to any surviving
    /// legacy `opening` entry when upgrading an already-enabled deployment with an empty meter
    /// namespace. If `enabled` and neither a persisted generation nor a surviving legacy opening
    /// reference exists for a metered whitelisted Well, treats coverage as unverified and fails
    /// closed until a clean 24-hour rolling window completes.
    function hasTrackedWellInvalidation() internal view returns (bool) {
        State storage s = state();
        if (!s.enabled) return false;
        MeterState storage m = meterState();
        AppStorage storage a = LibAppStorage.diamondStorage();
        uint256 len = a.sys.silo.whitelistStatuses.length;
        for (uint256 i; i < len; ++i) {
            if (!a.sys.silo.whitelistStatuses[i].isWhitelistedWell) continue;
            address well = a.sys.silo.whitelistStatuses[i].token;
            if (well.code.length == 0) continue;
            try IPintoFeeWell(well).tradingFlow() returns (
                uint256 version,
                int256,
                uint256 invalidity
            ) {
                if (version != 1) continue;
                uint256 prev = m.lastInvalidityPlusOne[well];
                if (prev == 0) {
                    prev = legacyOpeningInvalidityPlusOne(well);
                    if (prev == 0) {
                        return true;
                    }
                }
                if (invalidity + 1 != prev) {
                    return true;
                }
            } catch {}
        }
        return false;
    }

    /// @dev Intentionally does not require `outflowMeasurementValid`: ordinary invalid intervals
    /// (such as a delayed/short Sunrise or transient oracle failure) retain the prior `outflowPaused`
    /// flag while the rolling window rebuilds, and routine membership or policy updates preserve
    /// the rolling window without invalidating coverage. By contrast, a tracked Well's flow-meter
    /// invalidation (`PintoWellFlow.invalidity` increment from drain/bootstrap) fails
    /// closed by setting `outflowPaused = true` until a clean 24-hour rolling window completes.
    function ready() internal view returns (bool) {
        State storage s = state();
        return
            s.enabled && s.counter.activated && !s.outflowPaused && !hasTrackedWellInvalidation();
    }

    function pausedByOutflow() internal view returns (bool) {
        State storage s = state();
        return s.enabled && (s.outflowPaused || hasTrackedWellInvalidation());
    }

    function setOpening(Snapshot memory value) internal {
        Snapshot storage target = state().opening;
        target.valid = value.valid;
        target.season = value.season;
        target.configVersion = value.configVersion;
        target.timestamp = value.timestamp;
        target.pintoPriceUsd = value.pintoPriceUsd;
        while (target.wells.length > value.wells.length) target.wells.pop();
        for (uint256 i; i < value.wells.length; ++i) {
            if (i == target.wells.length) target.wells.push();
            target.wells[i] = value.wells[i];
        }
    }
}
