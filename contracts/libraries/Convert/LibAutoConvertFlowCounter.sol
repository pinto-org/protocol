// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @notice Single Chill Factor counter, rearmed at each authenticated peg return.
 * @dev This library has no storage slot, administrative entry point, oracle or Well access.
 * All value fields must use ONE caller-approved common unit and frozen opening valuation.
 * No economic defaults are selected here: percentages, interval policy, initial counters,
 * reference values and the debt/liquidity-derived waiting count are explicit inputs.
 * The adapter must authenticate complete measurements and preserve the existing
 * execution safety checks and history independently.
 */
library LibAutoConvertFlowCounter {
    uint256 internal constant FRACTION_SCALE = 1e18;

    error InvalidPolicy();
    error NotInitialized();
    error InvalidObservationIdentity();
    error EligibilityOverflow();

    struct Policy {
        uint256 liquidityFraction;
        uint256 supplyFraction;
        uint256 minimumAllowance;
        uint40 minimumInterval;
        uint40 maximumInterval;
    }

    struct State {
        uint256 eligibility; // Chill Factor; legacy field name retained for ABI compatibility.
        uint64 lastConsumedSeason;
        uint40 lastClosedAt;
        bool initialized;
        bool activated;
    }

    struct CompletedSeason {
        // The integration supplies the exact observation season expected at this Sunrise.
        uint64 season;
        uint40 openedAt;
        uint40 closedAt;
        // Quote-side liquidity ONLY and TOTAL Pinto supply, already in the common unit.
        uint256 openingLiquidityValue;
        uint256 openingSupplyValue;
        // Positive is aggregate net trading inflow; negative is aggregate net outflow.
        // The production adapter supplies the rolling average USD/hour here, after
        // summing signed flows across Wells AND time before clamping to Up.
        int256 netTradingFlow;
        uint256 requiredSeasons;
        bool openingReferencesValid;
        bool flowValid;
        bool waitingInputsValid;
        // Authenticated aggregate TWAP deltaB > 0 from this Sunrise, independent of price/flow coverage.
        bool cycleComplete;
    }

    enum Status {
        AlreadyActivated,
        MissingData,
        InvalidInterval,
        AcceptableFlow,
        ExcessiveOutflow,
        Activated,
        AtOrAbovePeg, // Unqualified counter frozen: valid inputs, current price at/above $1.
        CycleCompleted
    }

    struct Result {
        State next;
        Status status;
        uint256 allowance;
        uint256 adverseOutflow;
    }

    /// @dev Initialization values and baseline are explicit; zero counters are not defaults.
    /// Reinitialization permissions are enforced by the production adapter.
    function initialState(
        uint256 eligibility,
        uint64 lastConsumedSeason,
        uint40 openingTimestamp
    ) internal pure returns (State memory) {
        return State(eligibility, lastConsumedSeason, openingTimestamp, true, false);
    }

    function validatePolicy(Policy memory policy) internal pure {
        if (
            policy.liquidityFraction > FRACTION_SCALE ||
            policy.supplyFraction > FRACTION_SCALE ||
            policy.minimumInterval == 0 ||
            policy.maximumInterval < policy.minimumInterval
        ) revert InvalidPolicy();
    }

    /// @dev Full-precision multiplication; round allowance DOWN in the common value unit.
    /// Missing-data validation is deliberately separate: numeric zero cannot express validity.
    function allowance(
        Policy memory policy,
        uint256 liquidityValue,
        uint256 supplyValue
    ) internal pure returns (uint256) {
        validatePolicy(policy);
        return
            Math.max(
                policy.minimumAllowance,
                Math.max(
                    Math.mulDiv(liquidityValue, policy.liquidityFraction, FRACTION_SCALE),
                    Math.mulDiv(supplyValue, policy.supplyFraction, FRACTION_SCALE)
                )
            );
    }

    function adverseOutflow(int256 netTradingFlow) internal pure returns (uint256) {
        if (netTradingFlow >= 0) return 0;
        // Also handles type(int256).min without signed negation overflow.
        return uint256(-(netTradingFlow + 1)) + 1;
    }

    /**
     * @dev Consume one authenticated observation, including while active. Missing coverage
     * and invalid intervals freeze Chill Factor. Authenticated positive aggregate TWAP
     * deltaB clears it and activation, independently of price/flow/requirement coverage.
     * Otherwise an active cycle holds its Chill Factor; an inactive cycle adds/subtracts one and activates immediately
     * when the updated value reaches the current requirement. There is no recovery timer.
     * A zero requirement is invalid. Exhausting uint256 fails instead of wrapping.
     */
    function process(
        State memory previous,
        Policy memory policy,
        CompletedSeason memory completed,
        uint64 expectedObservationSeason,
        uint40 nowTimestamp
    ) internal pure returns (Result memory result) {
        if (!previous.initialized) revert NotInitialized();
        result.next = State(
            previous.eligibility,
            previous.lastConsumedSeason,
            previous.lastClosedAt,
            true,
            previous.activated
        );
        validatePolicy(policy);
        if (
            completed.season != expectedObservationSeason ||
            completed.season <= previous.lastConsumedSeason ||
            completed.closedAt != nowTimestamp ||
            completed.closedAt <= previous.lastClosedAt
        ) revert InvalidObservationIdentity();

        result.next.lastConsumedSeason = completed.season;
        result.next.lastClosedAt = completed.closedAt;
        // Completion precedes qualification and cannot reactivate in the same Sunrise.
        if (completed.cycleComplete) {
            result.next.eligibility = 0;
            result.next.activated = false;
            result.status = Status.CycleCompleted;
            return result;
        }
        if (previous.activated) {
            result.status = Status.AlreadyActivated;
            return result;
        }
        if (
            !completed.openingReferencesValid ||
            !completed.flowValid ||
            !completed.waitingInputsValid ||
            completed.openingLiquidityValue == 0 ||
            completed.openingSupplyValue == 0 ||
            completed.requiredSeasons == 0
        ) {
            result.status = Status.MissingData;
            return result;
        }
        if (
            previous.lastClosedAt == 0 ||
            completed.openedAt != previous.lastClosedAt ||
            completed.closedAt <= completed.openedAt ||
            completed.closedAt - completed.openedAt < policy.minimumInterval ||
            completed.closedAt - completed.openedAt > policy.maximumInterval
        ) {
            result.status = Status.InvalidInterval;
            return result;
        }

        result.allowance = allowance(
            policy,
            completed.openingLiquidityValue,
            completed.openingSupplyValue
        );
        result.adverseOutflow = adverseOutflow(completed.netTradingFlow);
        if (result.adverseOutflow <= result.allowance) {
            if (result.next.eligibility == type(uint256).max) revert EligibilityOverflow();
            ++result.next.eligibility;
            result.status = Status.AcceptableFlow;
        } else {
            if (result.next.eligibility > 0) --result.next.eligibility;
            result.status = Status.ExcessiveOutflow;
        }
        if (result.next.eligibility >= completed.requiredSeasons) {
            result.next.activated = true;
            result.status = Status.Activated;
        }
    }
}
