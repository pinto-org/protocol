// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Spend an EMA-derived basket increment from live prices, cheapest Wells first.
/// @dev Memory only. Live quote-liquidity weights remain fixed, including capped Wells.
library LibAutoConvertBasketTarget {
    uint256 private constant WAD = 1e18;

    struct Leg {
        uint256 price;
        uint256 weight;
        // Independently feasible ceiling, including the local step and inventory proof.
        uint256 ceiling;
    }

    /// @return level Waterline; each Well stops at min(level, its own ceiling).
    /// A capped Well never prevents other Wells from using the remaining budget.
    function target(
        Leg[] memory legs,
        uint256 emaPrice,
        uint256 factor
    ) external pure returns (uint256 level) {
        uint256 totalWeight;
        level = type(uint256).max;
        for (uint256 i; i < legs.length; ++i) {
            totalWeight += legs[i].weight;
            level = Math.min(level, legs[i].price);
        }
        require(totalWeight != 0, "AutoConvert: zero basket weight");
        if (factor <= WAD || emaPrice >= WAD) return level;
        uint256 budget = Math.min(Math.mulDiv(emaPrice, factor - WAD, WAD), WAD - emaPrice);
        // Each segment ends at a starting price or a ceiling: at most 2N events.
        for (uint256 step; step < 2 * legs.length; ++step) {
            uint256 next = type(uint256).max;
            uint256 activeWeight;
            for (uint256 i; i < legs.length; ++i) {
                Leg memory leg = legs[i];
                uint256 cap = leg.ceiling;
                if (cap <= level || cap <= leg.price) continue;
                if (leg.price > level) {
                    next = Math.min(next, leg.price);
                } else {
                    activeWeight += leg.weight;
                    next = Math.min(next, cap);
                }
            }
            if (activeWeight == 0 && next == type(uint256).max) return level;
            // Passing a gap between capped and dearer Wells spends nothing.
            uint256 cost = Math.mulDiv(next - level, activeWeight, totalWeight, Math.Rounding.Ceil);
            if (budget < cost) return level + Math.mulDiv(budget, totalWeight, activeWeight);
            budget -= cost;
            level = next;
        }
    }
}
