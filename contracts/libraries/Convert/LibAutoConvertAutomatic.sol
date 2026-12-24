// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {IAutoConvert} from "contracts/interfaces/IAutoConvert.sol";
import {LibAutoConvertPriority as Priority} from "contracts/libraries/Convert/LibAutoConvertPriority.sol";
import {LibAutoConvertWellSafety as Safety} from "contracts/libraries/Convert/LibAutoConvertWellSafety.sol";
import {LibAutoConvertExecution as Execution} from "contracts/libraries/Convert/LibAutoConvertExecution.sol";
import {AUTO_CONVERT_MAX_AUTOMATIC_POSITIONS, AUTO_CONVERT_AUTOMATIC_POSITION_UNITS} from "contracts/libraries/Convert/AutoConvertConstants.sol";

/// @notice Automatic input construction; market/accounting checks remain in the shared executor.
library LibAutoConvertAutomatic {
    error AutoConvertAutomaticSelectionUnavailable();
    /// @dev Nothing to convert this Sunrise: no Well needs a conversion, or no eligible
    /// crate is selectable yet. The enclosing Sunrise reports this as a skip, not a failure.
    error AutoConvertNoPositionsSelected();

    /// @param windowUnits Gas units funded by the enclosing Sunrise. Internal test harnesses
    /// may supply the full window to exercise selection independently.
    /// @param sunriseValidated True only after the facet consumes Sunrise authorization.
    /// The parent has checked readiness and complete indexes under the reentrancy lock.
    /// This linked-library selector must never be installed on the Diamond.
    function execute(
        address executor,
        uint256 windowUnits,
        bool sunriseValidated
    ) external returns (IAutoConvert.WellResult[] memory results, uint256 bdv) {
        // Test harness execution performs its own readiness preflight. Production Sunrise
        // already checked readiness; planning and selection below are view-only.
        if (!sunriseValidated) Execution.requireReady();
        Execution.AutomaticSelection memory selection;
        selection.sunriseValidated = sunriseValidated;
        (Safety.Plan[] memory plans, uint256 targetPriceWad, Safety.Basket memory basket) = Safety
            .planAutomaticBasket();
        IAutoConvert.PositionRequest[] memory positions;
        bool complete;
        (positions, selection.caps, complete) = _select(basket, plans, windowUnits);
        if (!complete) {
            plans = Safety.resizeAutomaticBasket(basket, plans, selection.caps);
            positions = _trim(positions, basket.wells, plans);
            selection.inventoryLimited = true;
        }
        if (positions.length == 0) revert AutoConvertNoPositionsSelected();
        // Planning and trimming are view-only. Every retained request is a prefix
        // of the original selection, so no new work or inventory is admitted.
        return
            Execution.executeWithPlan(
                positions,
                executor,
                plans,
                targetPriceWad,
                basket.marketTargetWad,
                selection
            );
    }

    function _trim(
        IAutoConvert.PositionRequest[] memory positions,
        address[] memory wells,
        Safety.Plan[] memory plans
    ) private pure returns (IAutoConvert.PositionRequest[] memory) {
        uint256 read;
        uint256 write;
        for (uint256 i; i < wells.length; ++i) {
            uint256 remaining = plans[i].lpAmount;
            while (read < positions.length && positions[read].well == wells[i]) {
                IAutoConvert.PositionRequest memory p = positions[read++];
                if (remaining == 0) continue;
                if (p.amount > remaining) p.amount = remaining;
                remaining -= p.amount;
                positions[write++] = p;
            }
            if (remaining != 0) revert AutoConvertAutomaticSelectionUnavailable();
        }
        if (read != positions.length) revert AutoConvertAutomaticSelectionUnavailable();
        assembly ("memory-safe") {
            mstore(positions, write)
        }
        return positions;
    }

    /// @dev Shared across all Wells. Owners are charged only after accepting a position.
    struct AutomaticWindow {
        uint256 count;
        uint256 units;
        uint256 unitLimit;
        uint256 catchupUnits;
        address[] charged;
        uint256 chargedCount;
    }

    function _charged(AutomaticWindow memory window, address account) private pure returns (bool) {
        for (uint256 i; i < window.chargedCount; ++i) {
            if (window.charged[i] == account) return true;
        }
        return false;
    }

    struct SelectionState {
        Priority.AutomaticScan[] scans;
        uint256[] prices;
        bool[] finished;
    }

    function _select(
        Safety.Basket memory basket,
        Safety.Plan[] memory plans,
        uint256 windowUnits
    )
        private
        view
        returns (
            IAutoConvert.PositionRequest[] memory positions,
            uint256[] memory caps,
            bool complete
        )
    {
        positions = new IAutoConvert.PositionRequest[](AUTO_CONVERT_MAX_AUTOMATIC_POSITIONS);
        caps = new uint256[](plans.length);
        AutomaticWindow memory window;
        window.catchupUnits = Priority.catchupExtraUnits();
        window.charged = new address[](AUTO_CONVERT_MAX_AUTOMATIC_POSITIONS);
        window.unitLimit = windowUnits;
        SelectionState memory state = SelectionState(
            new Priority.AutomaticScan[](plans.length),
            new uint256[](plans.length),
            new bool[](plans.length)
        );
        uint256 unfinished;
        for (uint256 i; i < plans.length; ++i) {
            state.prices[i] = plans[i].currentPriceWad;
            state.finished[i] = plans[i].lpAmount == 0;
            if (!state.finished[i]) ++unfinished;
        }
        // At most twelve successful selections plus one final query per Well.
        while (window.count < positions.length) {
            uint256 cheapest = plans.length;
            for (uint256 i; i < plans.length; ++i) {
                if (
                    !state.finished[i] &&
                    (cheapest == plans.length || state.prices[i] < state.prices[cheapest])
                ) {
                    cheapest = i;
                }
            }
            if (cheapest == plans.length) break;
            IAutoConvert.PositionRequest memory p;
            bool catchup;
            (p, state.scans[cheapest], catchup) = Priority.selectNextForAutomatic(
                basket.wells[cheapest],
                plans[cheapest].lpAmount - caps[cheapest],
                state.scans[cheapest]
            );
            catchup = catchup && !_charged(window, p.account);
            uint256 units = AUTO_CONVERT_AUTOMATIC_POSITION_UNITS +
                (catchup ? window.catchupUnits : 0);
            if (p.amount == 0 || window.units + units > window.unitLimit) {
                // Exhausted, or the next deposit does not fit the shared budget. Stop
                // this Well at its canonical prefix; other Wells may still afford theirs.
                state.finished[cheapest] = true;
                --unfinished;
                continue;
            }
            window.units += units;
            if (catchup) window.charged[window.chargedCount++] = p.account;
            positions[window.count++] = p;
            caps[cheapest] += p.amount;
            state.finished[cheapest] = caps[cheapest] == plans[cheapest].lpAmount;
            if (state.finished[cheapest]) --unfinished;
            // Only a future comparison can consume this price. Finished legs, the
            // last unfinished leg and a full window have no later comparison.
            if (unfinished > 1 && !state.finished[cheapest] && window.count < positions.length) {
                state.prices[cheapest] = Safety.projectedPrice(
                    basket.markets[cheapest],
                    caps[cheapest]
                );
            }
        }
        complete = true;
        // Execution consumes one aggregate leg per Well in whitelist order.
        // Stable regrouping preserves each Well's exact selected deposit prefix.
        IAutoConvert.PositionRequest[] memory grouped = new IAutoConvert.PositionRequest[](
            window.count
        );
        uint256 write;
        for (uint256 i; i < plans.length; ++i) {
            if (caps[i] < plans[i].lpAmount) complete = false;
            for (uint256 j; j < window.count; ++j) {
                if (positions[j].well == basket.wells[i]) grouped[write++] = positions[j];
            }
        }
        positions = grouped;
    }
}
