// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibAutoConvertEconomicPolicy as EconomicPolicy} from "./LibAutoConvertEconomicPolicy.sol";

import {IAutoConvertEvents as Events} from "contracts/interfaces/IAutoConvertEvents.sol";

import {LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {AutoConvert} from "contracts/beanstalk/storage/System.sol";
import {LibAutoConvertFlowStorage as Store} from "./LibAutoConvertFlowStorage.sol";
import {LibAutoConvertConfiguration as Configuration} from "./LibAutoConvertConfiguration.sol";
import {LibAutoConvertPools} from "./LibAutoConvertPools.sol";
import {LibAutoConvertFlowCounter as Counter} from "./LibAutoConvertFlowCounter.sol";
import {LibAutoConvertFlowPolicy as Policy} from "./LibAutoConvertFlowPolicy.sol";
import {LibAutoConvertFlowOracle as Oracle} from "./LibAutoConvertFlowOracle.sol";
import {LibAutoConvertFlowTransition as Transition} from "./LibAutoConvertFlowTransition.sol";
import {LibAutoConvertFlowWindow as Window} from "./LibAutoConvertFlowWindow.sol";

import {LibAutoConvertFlowMembership as Membership} from "./LibAutoConvertFlowMembership.sol";

import {LibAutoConvertFlowPause as Pause} from "./LibAutoConvertFlowPause.sol";

/// @notice Recurring Chill Factor gate. No public measurement/skip/reset selector is installed.
library LibAutoConvertFlowActivation {
    /// @dev Called by whitelist mutation before erasing the removed Well's configuration.
    function membershipChanging(address removedWell) external {
        try Oracle.attestMembership(removedWell) {} catch {
            bool invalidated;
            if (Store.state().enabled) {
                invalidated = Transition.syncTrackedInvalidities();
                if (removedWell != address(0) && removedWell.code.length != 0) {
                    try IPintoFeeWell(removedWell).tradingFlow() returns (
                        uint256 version,
                        int256,
                        uint256 invalidity
                    ) {
                        if (
                            version == 1 && Store.observeInvalidity(removedWell, invalidity, true)
                        ) {
                            invalidated = true;
                        }
                    } catch {}
                }
            }
            Store.state().opening.valid = false;
            Membership.state().pendingRemoved = removedWell;
            if (invalidated) {
                Window.resetAndEmit();
                Pause.pauseOnInvalidation();
            }
        }
    }

    /// @dev Called only after the explicit whitelist operation advances its version.
    function membershipChanged(uint32 previousVersion) external {
        Membership.changed(previousVersion);
    }

    error FlowAlreadyEnabled();
    error InvalidFlowConfiguration();
    event AutoConvertFlowEnabled(Store.PriceAggregation aggregation);
    event AutoConvertLaunchCreditApplied(
        uint32 indexed season,
        uint256 requiredChillFactor,
        uint256 initialChillFactor
    );

    /// @dev Governance facet enforces ownership. One-way enablement is required before administrative
    /// activation; qualification is earned afterward from completed observations.
    function enable(Store.PriceAggregation aggregation) external {
        Store.State storage s = Store.state();
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        if (s.enabled) revert FlowAlreadyEnabled();
        if (
            !e.configured ||
            e.active ||
            e.activationSeason != 0 ||
            aggregation == Store.PriceAggregation.Unselected
        ) revert InvalidFlowConfiguration();
        Oracle.requireBasket();
        s.enabled = true;
        s.priceAggregation = aggregation;
        Transition.seedTrackedInvalidities();
        emit AutoConvertFlowEnabled(aggregation);
    }

    /// @dev Called immediately after oracle capture, BEFORE Rain/Flood and other
    /// automatic mutations. The observed interval ends here, once per real Sunrise.
    function close(
        bool cycleComplete,
        uint256 caseId,
        bool caseValid
    ) external returns (uint256 requiredSeasons) {
        Store.State storage s = Store.state();
        if (!s.enabled) return 0;
        // Completion also cancels an unused launch credit, even before the first
        // valid baseline or while paused. A later cycle must qualify from zero.
        if (cycleComplete) s.launchCreditPending = false;
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        Store.Snapshot memory current;
        Store.Snapshot memory closing;
        if (e.active && !e.paused) {
            // Memoize Well fingerprints for this Sunrise; cleared at the end of open().
            // A failed fill caches nothing, and every later check recomputes as before.
            try Configuration.cacheConfigurationHashes(LibAutoConvertPools.get()) {} catch {}
            try Oracle.capture(s.priceAggregation) returns (Store.Snapshot memory captured) {
                current = captured;
            } catch {
                /* Incomplete basket/oracle/version: freeze, never minimum-only credit. */
            }
            closing = current;
            if (Membership.state().preserveMeasurement && s.opening.valid) {
                delete closing;
                try Oracle.closeOpening(s.opening) returns (Store.Snapshot memory captured) {
                    closing = captured;
                } catch {
                    /* Invalid original member: never manufacture a zero-flow interval. */
                }
            }
            // A missing case requirement must not hide an authenticated return to peg.
            if (caseValid && (current.valid || closing.valid)) {
                try Oracle.waitingForCase(caseId) returns (uint256 wait) {
                    requiredSeasons = wait;
                } catch {
                    /* No qualifying credit without a valid case. */
                }
            }
        }
        s.requiredChillFactor = requiredSeasons;
        Events.FlowStateData memory telemetry;
        if (s.counter.initialized) {
            Counter.Result memory result;
            try
                Transition.evaluate(
                    closing,
                    requiredSeasons,
                    cycleComplete,
                    current.valid && current.pintoPriceUsd != 0 && current.pintoPriceUsd < 1e6,
                    current.valid && current.pintoPriceUsd >= 1e6
                )
            returns (Counter.Result memory evaluated) {
                result = evaluated;
            } catch {
                // evaluate() writes the window atomically; an arithmetic/measurement
                // failure rolls that write back. Discard old coverage before rebasing.
                Window.resetAndEmit();
                if (Transition.syncTrackedInvalidities()) {
                    Pause.pauseOnInvalidation();
                } else {
                    Pause.observe(false, 0, 0);
                }
                Counter.CompletedSeason memory missing;
                missing.season = LibAppStorage.diamondStorage().sys.season.current;
                missing.closedAt = uint40(block.timestamp);
                // Flow failure cannot erase this Sunrise's authenticated aggregate completion.
                missing.cycleComplete = cycleComplete;
                // The empty sample returns before allowance/qualification. Its fallback
                // fractions are immaterial; authenticated completion still clears the cycle.
                result = Counter.process(
                    s.counter,
                    Transition.policy(0),
                    missing,
                    missing.season,
                    missing.closedAt
                );
            }
            s.counter = result.next;
            telemetry.observationProcessed = true;
            telemetry.status = uint8(result.status);
            telemetry.observationAllowanceUsd = result.allowance;
            telemetry.adverseUsd = result.adverseOutflow;
        } else if (Transition.syncTrackedInvalidities()) {
            Window.resetAndEmit();
            Pause.pauseOnInvalidation();
        }
        // This candidate contains validated valuation inputs. EMA reserves,
        // supply/debt and committed meters are filled by open(), after automatic Sunrise work.
        delete Membership.state().preserveMeasurement;
        Store.setOpening(current);
        _emitFlowState(s, 0, telemetry);
        delete s.values;
    }

    /// @dev The wait is carried in memory from close(), so initialization uses the same
    /// completed liquidity and Pod Rate bands even after Sunrise changes supply or clears its caches.
    function open(uint256 requiredSeasons) external {
        _open(requiredSeasons);
        Configuration.clearConfigurationHashes();
    }

    function _open(uint256 requiredSeasons) private {
        Store.State storage s = Store.state();
        if (!s.enabled || !s.opening.valid) return;
        try Oracle.open(s.opening) returns (
            Store.Snapshot memory opened,
            Policy.OpeningValues memory values,
            uint256 supply,
            uint256 debt
        ) {
            // Oracle.open preserves the candidate shape and all valuation metadata;
            // its only snapshot updates are validity and committed flow meters.
            s.opening.valid = opened.valid;
            for (uint256 i; i < opened.wells.length; ++i) {
                s.opening.wells[i].cumulative = opened.wells[i].cumulative;
                s.opening.wells[i].invalidity = opened.wells[i].invalidity;
            }
            s.values = values;
            EconomicPolicy.freezeOpening(opened.timestamp);
            s.pintoSupply = supply;
            s.unharvestablePods = debt;
            if (!s.counter.initialized && opened.valid && requiredSeasons != 0) {
                // Valid valuation inputs remain required; dollar price is not a qualification gate.
                uint256 credit;
                if (s.launchCreditPending) {
                    s.launchCreditPending = false;
                    credit = requiredSeasons > EconomicPolicy.launchRemaining()
                        ? requiredSeasons - EconomicPolicy.launchRemaining()
                        : 0;
                    emit AutoConvertLaunchCreditApplied(opened.season, requiredSeasons, credit);
                }
                s.counter = Counter.initialState(credit, opened.season, opened.timestamp);
            }
        } catch {
            s.opening.valid = false;
        }
        Events.FlowStateData memory telemetry;
        telemetry.openingValid = s.opening.valid;
        telemetry.pintoPriceUsd = s.opening.pintoPriceUsd;
        telemetry.openingAllowanceUsd = s.values.allowanceUsd;
        _emitFlowState(s, 1, telemetry);
    }
    function _emitFlowState(
        Store.State storage s,
        uint8 phase,
        Events.FlowStateData memory telemetry
    ) private {
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        telemetry.requiredChillFactor = s.requiredChillFactor;
        telemetry.chillFactor = s.counter.eligibility;
        telemetry.qualified = s.counter.activated;
        telemetry.measurementValid = s.outflowMeasurementValid;
        telemetry.outflowPaused = s.outflowPaused;
        telemetry.liquidityUsd = s.values.liquidityUsd;
        telemetry.supplyUsd = s.values.supplyUsd;
        emit Events.AutoConvertFlowState(
            e.autoConvertCycleId,
            LibAppStorage.diamondStorage().sys.season.current,
            e.configVersion,
            phase,
            telemetry
        );
    }
}
