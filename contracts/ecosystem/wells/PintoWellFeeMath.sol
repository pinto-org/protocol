// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {Math} from "@beanstalk/wells1.2/lib/openzeppelin-contracts/contracts/utils/math/Math.sol";

/**
 * @notice Pure fee calculations kept outside the Well implementation to preserve EIP-170 headroom.
 * @dev Pricing excludes the fee; the Well subsequently removes the fee's value as Pinto
 * and burns it while preserving the reserve invariant per remaining LP share.
 */
library PintoWellFeeMath {
    uint256 internal constant FEE_DENOMINATOR = 10_000;
    uint256 private constant LIQUIDITY_RATIO_SCALE = 1e18;

    error InvalidFee();

    function amountAfterFee(uint256 amount, uint256 feeBps) external pure returns (uint256) {
        return _amountAfterFee(amount, feeBps);
    }

    function amountBeforeFee(
        uint256 netAmount,
        uint256 feeBps
    ) external pure returns (uint256 amount) {
        if (feeBps >= FEE_DENOMINATOR) revert InvalidFee();
        uint256 denominator = FEE_DENOMINATOR - feeBps;
        amount = Math.mulDiv(netAmount, FEE_DENOMINATOR, denominator);
        if (mulmod(netAmount, FEE_DENOMINATOR, denominator) != 0) ++amount;
    }

    /**
     * @notice Converts growth in the Well function's reserve invariant into ERC-20 LP shares.
     * @dev Fee retention makes the reserve-derived curve supply larger than the ERC-20 supply.
     * Minting the raw difference would hand previously accrued fees to the next depositor.
     */
    function lpFromCurveGrowth(
        uint256 tokenSupply,
        uint256 curveSupplyBefore,
        uint256 curveSupplyAfter
    ) external pure returns (uint256) {
        if (tokenSupply == 0) return curveSupplyAfter;
        if (curveSupplyAfter <= curveSupplyBefore) return 0;
        return Math.mulDiv(tokenSupply, curveSupplyAfter - curveSupplyBefore, curveSupplyBefore);
    }

    /** @notice Converts reserve-invariant contraction into the equivalent ERC-20 LP burn. */
    function lpFromCurveContraction(
        uint256 tokenSupply,
        uint256 curveSupplyBefore,
        uint256 curveSupplyAfter
    ) external pure returns (uint256) {
        if (curveSupplyAfter >= curveSupplyBefore) return 0;
        // A requested withdrawal must burn at least its share of the invariant contraction.
        return
            Math.mulDiv(
                tokenSupply,
                curveSupplyBefore - curveSupplyAfter,
                curveSupplyBefore,
                Math.Rounding.Up
            );
    }

    /** @notice Reserve-invariant target after burning a fraction of the ERC-20 LP supply. */
    function curveSupplyAfterLpBurn(
        uint256 curveSupplyBefore,
        uint256 tokenSupply,
        uint256 lpAmountIn
    ) external pure returns (uint256) {
        // Round remaining invariant up so an LP burn never receives excess reserve output.
        return
            Math.mulDiv(curveSupplyBefore, tokenSupply - lpAmountIn, tokenSupply, Math.Rounding.Up);
    }

    /** @notice Invariant owed to LPs after minting shares, excluding any fee rebate. */
    function curveSupplyAfterLpMint(
        uint256 curveSupplyBefore,
        uint256 tokenSupply,
        uint256 lpAmountOut
    ) external pure returns (uint256) {
        return
            Math.mulDiv(
                curveSupplyBefore,
                tokenSupply + lpAmountOut,
                tokenSupply,
                Math.Rounding.Up
            );
    }

    function shiftPricingReserves(
        uint256[] memory storedReserves,
        uint256[] memory balances,
        uint256 outputIndex,
        uint256 feeBps
    ) external pure returns (uint256[] memory pricingReserves) {
        pricingReserves = _copyReserves(balances);
        for (uint256 i; i < balances.length; ++i) {
            if (i != outputIndex && balances[i] > storedReserves[i]) {
                pricingReserves[i] =
                    storedReserves[i] +
                    _amountAfterFee(balances[i] - storedReserves[i], feeBps);
            }
        }
    }

    function liquidityAddPricingReserves(
        uint256[] memory startingReserves,
        uint256[] memory tokenAmountsIn,
        uint256 currentSupply,
        uint256 feeBps
    ) external pure returns (uint256[] memory pricingReserves) {
        return
            _liquidityAddPricingReserves(startingReserves, tokenAmountsIn, currentSupply, feeBps);
    }

    function syncPricingReserves(
        uint256[] memory startingReserves,
        uint256[] memory balances,
        uint256 currentSupply,
        uint256 feeBps
    ) external pure returns (uint256[] memory pricingReserves) {
        uint256[] memory tokenAmountsIn = new uint256[](balances.length);
        for (uint256 i; i < balances.length; ++i) {
            if (balances[i] < startingReserves[i]) return _copyReserves(balances);
            tokenAmountsIn[i] = balances[i] - startingReserves[i];
        }
        return
            _liquidityAddPricingReserves(startingReserves, tokenAmountsIn, currentSupply, feeBps);
    }

    function _amountAfterFee(uint256 amount, uint256 feeBps) private pure returns (uint256) {
        if (feeBps >= FEE_DENOMINATOR) revert InvalidFee();
        return Math.mulDiv(amount, FEE_DENOMINATOR - feeBps, FEE_DENOMINATOR);
    }

    function _liquidityAddPricingReserves(
        uint256[] memory startingReserves,
        uint256[] memory tokenAmountsIn,
        uint256 currentSupply,
        uint256 feeBps
    ) private pure returns (uint256[] memory pricingReserves) {
        pricingReserves = _copyReserves(startingReserves);
        if (currentSupply == 0) {
            for (uint256 i; i < tokenAmountsIn.length; ++i) pricingReserves[i] += tokenAmountsIn[i];
            return pricingReserves;
        }

        uint256 minimumRatio = type(uint256).max;
        bool zeroReserve;
        for (uint256 i; i < tokenAmountsIn.length; ++i) {
            if (startingReserves[i] == 0) {
                zeroReserve = true;
                break;
            }
            minimumRatio = Math.min(
                minimumRatio,
                Math.mulDiv(tokenAmountsIn[i], LIQUIDITY_RATIO_SCALE, startingReserves[i])
            );
        }

        for (uint256 i; i < tokenAmountsIn.length; ++i) {
            uint256 balancedAmount = zeroReserve
                ? 0
                : Math.min(
                    tokenAmountsIn[i],
                    Math.mulDiv(startingReserves[i], minimumRatio, LIQUIDITY_RATIO_SCALE)
                );
            pricingReserves[i] +=
                balancedAmount +
                _amountAfterFee(tokenAmountsIn[i] - balancedAmount, feeBps);
        }
    }

    function _copyReserves(
        uint256[] memory reserves
    ) private pure returns (uint256[] memory copied) {
        copied = new uint256[](reserves.length);
        for (uint256 i; i < reserves.length; ++i) copied[i] = reserves[i];
    }
}
