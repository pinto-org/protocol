// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibAutoConvertEconomicPolicy as EconomicPolicy} from "./LibAutoConvertEconomicPolicy.sol";

import {IAutoConvertEvents as Events} from "contracts/interfaces/IAutoConvertEvents.sol";

import {LibAppStorage, AppStorage} from "contracts/libraries/LibAppStorage.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {LibAutoConvertFlowStorage as Store} from "./LibAutoConvertFlowStorage.sol";
import {LibAutoConvertFlowCounter as Counter} from "./LibAutoConvertFlowCounter.sol";
import {LibAutoConvertFlowPolicy as Policy} from "./LibAutoConvertFlowPolicy.sol";
import {LibAutoConvertFlowMath as FlowMath} from "./LibAutoConvertFlowMath.sol";
import {LibAutoConvertFlowMembership as Membership} from "./LibAutoConvertFlowMembership.sol";
import {LibAutoConvertFlowWindow as Window} from "./LibAutoConvertFlowWindow.sol";

import {LibAutoConvertFlowPause as Pause} from "./LibAutoConvertFlowPause.sol";

library LibAutoConvertFlowTransition {
    /// @dev Checked arithmetic failure is caught by the adapter and treated as missing
    /// data, never a zero-flow favorable observation or an ordinary Sunrise failure.
    function evaluate(
        Store.Snapshot memory current,
        uint256 requiredSeasons,
        bool cycleComplete,
        bool currentBelowPeg,
        bool currentAtOrAbovePeg
    ) external returns (Counter.Result memory result) {
        Store.State storage s = Store.state();
        bool valid = current.valid &&
            s.opening.valid &&
            current.configVersion == s.opening.configVersion &&
            current.wells.length == s.opening.wells.length;
        int256 flow;
        bool wellInvalidated;
        if (valid) {
            for (uint256 i; i < current.wells.length; ++i) {
                Store.WellReference memory w = current.wells[i];
                Store.WellReference storage old = s.opening.wells[i];
                bool persistedChanged = Membership.state().removed[w.well].opening !=
                    s.opening.timestamp &&
                    Store.observeInvalidity(w.well, w.invalidity, true);
                if (persistedChanged || (w.well == old.well && w.invalidity != old.invalidity)) {
                    wellInvalidated = true;
                }
                if (
                    persistedChanged ||
                    w.well != old.well ||
                    w.configuration != old.configuration ||
                    w.invalidity != old.invalidity ||
                    w.tokenUnit != old.tokenUnit
                ) {
                    valid = false;
                    continue;
                }
                if (!valid) continue;
                (bool valued, int256 amount) = FlowMath.value(
                    w.cumulative - old.cumulative,
                    old.quotePriceUsd,
                    old.tokenUnit * 1e18
                );
                if (!valued) {
                    valid = false;
                    continue;
                }
                emit Events.AutoConvertFlowSample(
                    LibAppStorage.diamondStorage().sys.season.current,
                    w.well,
                    s.opening.timestamp,
                    w.cumulative - old.cumulative,
                    old.quotePriceUsd,
                    old.tokenUnit,
                    amount
                );
                flow += amount;
            }
            // Also check any tracked whitelisted Wells outside `current.wells` (e.g. newly added).
            if (_syncTrackedInvalidities(current.wells)) {
                wellInvalidated = true;
                valid = false;
            }
        } else {
            wellInvalidated = syncTrackedInvalidities();
        }
        Window.Summary memory window = Window.observe(
            current.configVersion,
            s.opening.timestamp,
            uint40(block.timestamp),
            flow,
            valid &&
                (requiredSeasons != 0 || Membership.state().preserveMeasurement) &&
                s.values.status == Policy.Status.Ready &&
                s.opening.timestamp == s.counter.lastClosedAt
        );
        if (wellInvalidated) {
            Pause.pauseOnInvalidation();
        } else {
            Pause.observe(
                window.ready && valid && s.values.status == Policy.Status.Ready,
                window.averageHourlyFlowUsd,
                s.values.allowanceUsd
            );
        }
        Counter.CompletedSeason memory completed = Counter.CompletedSeason({
            season: LibAppStorage.diamondStorage().sys.season.current,
            openedAt: s.opening.timestamp,
            closedAt: uint40(block.timestamp),
            openingLiquidityValue: s.values.liquidityUsd,
            openingSupplyValue: s.values.supplyUsd,
            netTradingFlow: window.averageHourlyFlowUsd,
            requiredSeasons: requiredSeasons,
            openingReferencesValid: s.opening.valid &&
                requiredSeasons != 0 &&
                s.values.status == Policy.Status.Ready,
            flowValid: valid && window.ready,
            // The current selected basket authenticates qualification separately from the
            // original opening basket used to preserve membership-transition measurements.
            waitingInputsValid: currentBelowPeg && requiredSeasons != 0,
            cycleComplete: cycleComplete
        });
        result = Counter.process(
            s.counter,
            openingPolicy(s.values.minimumUsd),
            completed,
            completed.season,
            uint40(block.timestamp)
        );
        // Telemetry only: when a valid price at/above $1 is the sole missing input, report the
        // freeze as AtOrAbovePeg instead of MissingData. The counter state is identical.
        if (
            result.status == Counter.Status.MissingData &&
            currentAtOrAbovePeg &&
            completed.openingReferencesValid &&
            completed.flowValid &&
            completed.openingLiquidityValue != 0 &&
            completed.openingSupplyValue != 0
        ) result.status = Counter.Status.AtOrAbovePeg;
    }

    /// @dev Seeds persisted `lastInvalidity` for every currently whitelisted Well on initial
    /// enablement without treating unseeded entries as legacy upgrade invalidations.
    function seedTrackedInvalidities() internal {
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
                if (version == 1) {
                    Store.observeInvalidity(well, invalidity, false);
                }
            } catch {}
        }
    }

    /// @dev Inspects and updates persisted `lastInvalidity` for every tracked whitelisted Well
    /// and any non-removed opening Well, independent of `opening.valid`. Returns true if any
    /// tracked Well's flow-meter generation changed or lacked both persisted and legacy opening
    /// references on an already-enabled deployment.
    function syncTrackedInvalidities() internal returns (bool invalidated) {
        return _syncTrackedInvalidities(new Store.WellReference[](0));
    }

    function _syncTrackedInvalidities(
        Store.WellReference[] memory alreadyChecked
    ) private returns (bool invalidated) {
        Store.State storage s = Store.state();
        AppStorage storage a = LibAppStorage.diamondStorage();
        uint256 len = a.sys.silo.whitelistStatuses.length;
        for (uint256 i; i < len; ++i) {
            if (!a.sys.silo.whitelistStatuses[i].isWhitelistedWell) continue;
            address well = a.sys.silo.whitelistStatuses[i].token;
            if (
                _containsWell(alreadyChecked, well) ||
                well.code.length == 0 ||
                (s.opening.valid && Membership.state().removed[well].opening == s.opening.timestamp)
            ) continue;
            try IPintoFeeWell(well).tradingFlow() returns (
                uint256 version,
                int256,
                uint256 invalidity
            ) {
                if (version == 1 && Store.observeInvalidity(well, invalidity, true)) {
                    invalidated = true;
                }
            } catch {}
        }
        if (s.opening.valid) {
            for (uint256 i; i < s.opening.wells.length; ++i) {
                Store.WellReference storage old = s.opening.wells[i];
                if (
                    (i < alreadyChecked.length && alreadyChecked[i].well == old.well) ||
                    old.well.code.length == 0 ||
                    Membership.state().removed[old.well].opening == s.opening.timestamp
                ) continue;
                try IPintoFeeWell(old.well).tradingFlow() returns (
                    uint256 version,
                    int256,
                    uint256 invalidity
                ) {
                    if (version == 1) {
                        if (
                            Store.observeInvalidity(old.well, invalidity, true) ||
                            invalidity != old.invalidity
                        ) {
                            invalidated = true;
                        }
                    }
                } catch {}
            }
        }
    }

    function _containsWell(
        Store.WellReference[] memory wells,
        address target
    ) private pure returns (bool) {
        for (uint256 i; i < wells.length; ++i) {
            if (wells[i].well == target) return true;
        }
        return false;
    }

    /// @dev Historical defaults for pure callers. The missing-data fallback uses an empty
    /// sample, so Counter.process returns before applying these fractions to an allowance.
    function policy(uint256 minimum) internal pure returns (Counter.Policy memory) {
        return
            Counter.Policy(
                Policy.LIQUIDITY_FRACTION,
                Policy.SUPPLY_FRACTION,
                minimum,
                uint40(Window.MIN_INTERVAL),
                uint40(Window.MAX_INTERVAL)
            );
    }

    function openingPolicy(uint256 minimum) private view returns (Counter.Policy memory) {
        (uint256 liquidityFraction, uint256 supplyFraction) = EconomicPolicy.openingFractions(
            Store.state().opening.timestamp
        );
        return
            Counter.Policy(
                liquidityFraction,
                supplyFraction,
                minimum,
                uint40(Window.MIN_INTERVAL),
                uint40(Window.MAX_INTERVAL)
            );
    }
}
