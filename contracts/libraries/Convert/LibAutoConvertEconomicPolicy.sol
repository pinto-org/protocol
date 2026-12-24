// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {PINTO_MAX_FEE_BPS} from "contracts/interfaces/basin/IPintoFeeSettings.sol";

import {AUTO_CONVERT_DEFAULT_MAX_HOURLY_PRICE_STEP_BPS, AUTO_CONVERT_DEFAULT_MIN_WELL_FEE_BPS} from "./AutoConvertConstants.sol";

/// @notice Governance economic policy. Zero namespace storage preserves the historical defaults.
/// @dev Separate from embedded System and existing flow/schedule namespaces and public tuple ABIs.
library LibAutoConvertEconomicPolicy {
    bytes32 internal constant SLOT =
        bytes32(uint256(keccak256("pinto.auto.convert.economic.policy.v1")) - 1);
    struct State {
        uint16 maxStepBps;
        uint16 minimumFeeBps;
        bool flowConfigured;
        uint256 liquidityFraction;
        uint256 supplyFraction;
        uint256 minimumUsd;
        bool waitingConfigured;
        uint16[4][4] waitingObservations;
        uint16 launchRemaining;
        bool openingConfigured;
        uint40 openingTimestamp;
        uint256 openingLiquidityFraction;
        uint256 openingSupplyFraction;
    }
    error InvalidEconomicPolicy();
    event AutoConvertPricePolicyConfigured(uint16 maxStepBps, uint16 minimumFeeBps);
    event AutoConvertFlowAllowanceConfigured(
        uint256 liquidityFraction,
        uint256 supplyFraction,
        uint256 minimumUsd
    );
    event AutoConvertWaitingPolicyConfigured(
        uint16[4][4] waitingObservations,
        uint16 launchRemaining
    );

    function state() internal pure returns (State storage s) {
        bytes32 slot = SLOT;
        assembly {
            s.slot := slot
        }
    }
    function maxStepBps() internal view returns (uint16) {
        return
            state().maxStepBps == 0
                ? uint16(AUTO_CONVERT_DEFAULT_MAX_HOURLY_PRICE_STEP_BPS)
                : state().maxStepBps;
    }
    function minimumFeeBps() internal view returns (uint16) {
        return
            state().minimumFeeBps == 0
                ? uint16(AUTO_CONVERT_DEFAULT_MIN_WELL_FEE_BPS)
                : state().minimumFeeBps;
    }
    function maxFactor() internal view returns (uint256) {
        return 1e18 + uint256(maxStepBps()) * 1e14;
    }
    function configurePrice(uint16 step, uint16 fee) internal {
        if (step == 0 || step > fee || fee > PINTO_MAX_FEE_BPS) revert InvalidEconomicPolicy();
        state().maxStepBps = step;
        state().minimumFeeBps = fee;
        emit AutoConvertPricePolicyConfigured(step, fee);
    }
    function flowAllowance()
        internal
        view
        returns (uint256 liquidity, uint256 supply, uint256 minimum)
    {
        State storage s = state();
        return
            s.flowConfigured
                ? (s.liquidityFraction, s.supplyFraction, s.minimumUsd)
                : (uint256(1e14), uint256(1e13), uint256(100e6));
    }
    function configureFlow(uint256 liquidity, uint256 supply, uint256 minimum) internal {
        // USD is also used in signed flow comparisons; keep its floor representable there.
        if (
            liquidity > 1e18 || supply > 1e18 || minimum == 0 || minimum > uint256(type(int256).max)
        ) revert InvalidEconomicPolicy();
        State storage s = state();
        s.flowConfigured = true;
        s.liquidityFraction = liquidity;
        s.supplyFraction = supply;
        s.minimumUsd = minimum;
        emit AutoConvertFlowAllowanceConfigured(liquidity, supply, minimum);
    }
    function waitingPolicy()
        internal
        view
        returns (uint16[4][4] memory waits, uint16 launchRemaining)
    {
        State storage s = state();
        if (s.waitingConfigured) return (s.waitingObservations, s.launchRemaining);
        waits = [
            [uint16(720), 576, 432, 288],
            [uint16(504), 404, 303, 202],
            [uint16(240), 192, 144, 96],
            [uint16(120), 96, 72, 48]
        ];
        return (waits, 24);
    }
    function waitingForCase(uint256 caseId) internal view returns (uint256) {
        if (caseId >= 144) revert InvalidEconomicPolicy();
        (uint16[4][4] memory waits, ) = waitingPolicy();
        return waits[caseId / 36][(caseId % 36) / 9];
    }
    function launchRemaining() internal view returns (uint16) {
        return state().waitingConfigured ? state().launchRemaining : 24;
    }
    function configureWaiting(uint16[4][4] memory waits, uint16 launch) internal {
        for (uint256 i; i < 4; ++i)
            for (uint256 j; j < 4; ++j) if (waits[i][j] == 0) revert InvalidEconomicPolicy();
        State storage s = state();
        s.waitingConfigured = true;
        s.waitingObservations = waits;
        s.launchRemaining = launch;
        emit AutoConvertWaitingPolicyConfigured(waits, launch);
    }
    /// @dev Called only after successful opening valuation. Legacy openings lack this marker
    /// and close using historical fractions, even if governance has since selected new ones.
    function freezeOpening(uint40 timestamp) internal {
        State storage s = state();
        (uint256 liquidity, uint256 supply, ) = flowAllowance();
        s.openingConfigured = true;
        s.openingTimestamp = timestamp;
        s.openingLiquidityFraction = liquidity;
        s.openingSupplyFraction = supply;
    }
    function openingFractions(uint40 timestamp) internal view returns (uint256, uint256) {
        State storage s = state();
        return
            s.openingConfigured && s.openingTimestamp == timestamp
                ? (s.openingLiquidityFraction, s.openingSupplyFraction)
                : (uint256(1e14), uint256(1e13));
    }
}
