// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @notice Pure opening-value calculations and historical allowance defaults.
 * @dev Used by the opt-in activation adapter. USD values/prices use six decimals; Pinto/Pod amounts
 * use their native six decimals. Fractions/ratio thresholds use 1e18 = 100%.
 * No oracle, storage, authorization or activation side effect exists here.
 * The adapter must authenticate complete pool coverage, timestamps and configuration.
 */
library LibAutoConvertFlowPolicy {
    uint256 internal constant PINTO_UNIT = 1e6;
    uint256 internal constant FRACTION_SCALE = 1e18;
    uint256 internal constant LIQUIDITY_FRACTION = 1e14; // 0.01%
    uint256 internal constant SUPPLY_FRACTION = 1e13; // 0.001%
    uint256 internal constant MINIMUM_ALLOWANCE_USD = 100e6;

    error InvalidPolicy();

    enum Status {
        MissingData,
        Ready
    }

    struct AllowancePolicy {
        uint256 liquidityFraction;
        uint256 supplyFraction;
        uint256 minimumUsd;
    }

    struct OpeningInputs {
        uint256 pintoSupply;
        uint256 pintoPriceUsd;
        uint256 emaQuoteLiquidityUsd;
        bool supplyValid;
        bool pintoPriceValid;
        // The EMA quote-side total must include the COMPLETE admitted basket, valued at
        // the frozen opening quote prices. The pure library cannot prove this.
        bool emaLiquidityValid;
    }

    struct OpeningValues {
        Status status;
        uint256 liquidityUsd;
        uint256 supplyUsd;
        uint256 minimumUsd;
        uint256 allowanceUsd;
    }

    /// @dev Market-value supply at the frozen OPENING Pinto price; the minimum is fixed USD.
    /// EMA liquidity must already use the frozen opening quote valuations.
    /// Round positive value/allowance DOWN, never inflating tolerated adverse flow.
    /// Missing or unrepresentably tiny references return MissingData, not a minimum-only
    /// allowance. A mathematically unrepresentable uint256 valuation reverts explicitly
    /// with OpenZeppelin's MathOverflowedMulDiv; an adapter must not reinterpret it as zero.
    function openingValues(
        AllowancePolicy memory policy,
        OpeningInputs memory inputs
    ) internal pure returns (OpeningValues memory result) {
        if (
            policy.liquidityFraction > FRACTION_SCALE ||
            policy.supplyFraction > FRACTION_SCALE ||
            policy.minimumUsd == 0
        ) revert InvalidPolicy();
        if (
            !inputs.supplyValid ||
            !inputs.pintoPriceValid ||
            !inputs.emaLiquidityValid ||
            inputs.pintoSupply == 0 ||
            inputs.pintoPriceUsd == 0 ||
            inputs.emaQuoteLiquidityUsd == 0
        ) return result;

        uint256 supplyUsd = Math.mulDiv(inputs.pintoSupply, inputs.pintoPriceUsd, PINTO_UNIT);
        uint256 minimumUsd = policy.minimumUsd;
        if (supplyUsd == 0) return result;
        result.liquidityUsd = inputs.emaQuoteLiquidityUsd;
        result.supplyUsd = supplyUsd;
        result.minimumUsd = minimumUsd;
        result.allowanceUsd = Math.max(
            minimumUsd,
            Math.max(
                Math.mulDiv(result.liquidityUsd, policy.liquidityFraction, FRACTION_SCALE),
                Math.mulDiv(supplyUsd, policy.supplyFraction, FRACTION_SCALE)
            )
        );
        result.status = Status.Ready;
    }
}
