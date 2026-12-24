/**
 * SPDX-License-Identifier: MIT
 **/

pragma solidity ^0.8.20;

import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {LibRedundantMath256} from "contracts/libraries/Math/LibRedundantMath256.sol";
import {LibConvert} from "contracts/libraries/Convert/LibConvert.sol";
import {LibConvertCapacity} from "contracts/libraries/Convert/LibConvertCapacity.sol";
import {LibConvertPenalty} from "contracts/libraries/Convert/LibConvertPenalty.sol";
import {LibWellMinting} from "contracts/libraries/Minting/LibWellMinting.sol";
import {LibDeltaB} from "contracts/libraries/Oracle/LibDeltaB.sol";
import {LibGaugeHelpers} from "contracts/libraries/Gauge/LibGaugeHelpers.sol";
import {GaugeId} from "contracts/beanstalk/storage/System.sol";
import {LibTokenSilo} from "contracts/libraries/Silo/LibTokenSilo.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {C} from "contracts/C.sol";

/**
 * @title ConvertGettersFacet contains view functions related to converting Deposited assets.
 **/
contract ConvertGettersFacet {
    using LibRedundantMath256 for uint256;

    /**
     * @notice Returns the maximum amount that can be converted of `tokenIn` to `tokenOut`.
     */
    function getMaxAmountIn(
        address tokenIn,
        address tokenOut
    ) external view returns (uint256 amountIn) {
        return LibConvert.getMaxAmountIn(tokenIn, tokenOut);
    }

    /**
     * @notice Returns the amount of `tokenOut` recieved from converting `amountIn` of `tokenIn`.
     */
    function getAmountOut(
        address tokenIn,
        address tokenOut,
        uint256 amountIn
    ) external view returns (uint256 amountOut) {
        return LibConvert.getAmountOut(tokenIn, tokenOut, amountIn);
    }

    function overallCappedDeltaB() external view returns (int256 deltaB) {
        return LibDeltaB.overallCappedDeltaB();
    }

    /**
     * @notice returns the overall current deltaB for all whitelisted well tokens.
     */
    function overallCurrentDeltaB() external view returns (int256 deltaB) {
        return LibDeltaB.overallCurrentDeltaB();
    }

    /*
     * @notice returns the scaled deltaB, based on LP supply before and after convert
     */
    function scaledDeltaB(
        uint256 beforeLpTokenSupply,
        uint256 afterLpTokenSupply,
        int256 deltaB
    ) external pure returns (int256) {
        return LibDeltaB.scaledDeltaB(beforeLpTokenSupply, afterLpTokenSupply, deltaB);
    }

    /**
     * @notice Returns the multi-block MEV resistant deltaB for a given token using capped reserves from the well.
     * @param well The well for which to return the capped reserves deltaB
     * @return deltaB The capped reserves deltaB for the well
     */
    function cappedReservesDeltaB(address well) external view returns (int256 deltaB) {
        (deltaB, ) = LibDeltaB.cappedReservesDeltaB(well);
    }

    /**
     * @notice calculates the deltaB for a given well using the reserves.
     * @dev reverts if the bean reserve is less than the minimum,
     * or if the usd oracle fails.
     * This differs from the twaDeltaB, as this function should not be used within the sunrise function.
     * @return deltaB The deltaB using the reserves.
     */
    function calculateDeltaBFromReserves(
        address well,
        uint256[] memory reserves,
        uint256 lookback
    ) external view returns (int256) {
        return LibDeltaB.calculateDeltaBFromReserves(well, reserves, lookback);
    }

    /**
     * @notice Returns the overall Convert Capacity that is left. What converts use returns with time, not
     * with the next block. See {LibConvertCapacity}.
     */
    function getOverallConvertCapacity() external view returns (uint256) {
        LibConvertCapacity.Capacity memory c;
        c.overallDeltaB = LibDeltaB.overallCappedDeltaB();
        return _left(c.overallDeltaB, LibConvertCapacity.load(c).overallUsed);
    }

    /**
     * @notice returns the Convert Capacity left for a given well. See {getOverallConvertCapacity}.
     */
    function getWellConvertCapacity(address well) external view returns (uint256) {
        (int256 deltaB, ) = LibDeltaB.cappedReservesDeltaB(well);
        return _left(deltaB, LibConvertCapacity.usedOfWell(well, deltaB));
    }

    function _left(int256 deltaB, uint256 used) private pure returns (uint256) {
        uint256 capacity = LibConvert.abs(deltaB);
        return capacity > used ? capacity - used : 0;
    }

    /**
     * @notice Calculates the bdv penalized by a convert, and the Convert Capacity that it uses.
     * @param dbs How far the convert moves the deltaB of its Wells. Between Beans and LP only a move in the
     * other direction than that of the convert counts: the rest follows from `fromAmount`. The overall
     * deltaB after the convert is not used.
     * @dev Must be called before the convert. See {LibConvertPenalty}.
     */
    function calculateStalkPenalty(
        LibConvert.DeltaBStorage memory dbs,
        uint256 bdvConverted,
        uint256 overallConvertCapacity,
        address inputToken,
        address outputToken,
        uint256 fromAmount
    )
        external
        view
        returns (
            uint256 stalkPenaltyBdv,
            uint256 overallConvertCapacityUsed,
            uint256 inputTokenAmountUsed,
            uint256 outputTokenAmountUsed
        )
    {
        LibConvertPenalty.StalkPenaltyParams memory p = LibConvertPenalty.prepare(
            inputToken,
            outputToken
        );
        p.cappedOverallDeltaB = dbs.cappedOverallDeltaB;
        p.capacity.overallDeltaB = dbs.cappedOverallDeltaB;
        p.capacity = LibConvertCapacity.load(p.capacity);
        p.overallConvertCapacity = overallConvertCapacity;
        p.bdvConverted = bdvConverted;
        p.fromAmount = fromAmount;
        if (p.inputLpSupply > 0 && p.outputLpSupply > 0) {
            // The LP received, which is worth `bdvConverted`.
            uint256 bdv = LibTokenSilo.beanDenominatedValue(outputToken, p.outputLpSupply);
            p.toAmount = Math.mulDiv(p.outputLpSupply, bdvConverted, bdv);
        }
        p.input.change = dbs.afterInputTokenSpotDeltaB - dbs.beforeInputTokenSpotDeltaB;
        p.output.change = dbs.afterOutputTokenSpotDeltaB - dbs.beforeOutputTokenSpotDeltaB;
        return LibConvertPenalty.calculateStalkPenalty(p);
    }

    /**
     * @notice Returns the amount of grown stalk remaining after application of down penalty.
     * @dev Germinating deposits are not penalized.
     * @dev Does not factor in other sources of stalk change during convert.
     * @return newGrownStalk Amount of grown stalk to assign the output deposit.
     * @return grownStalkLost Amount of grown stalk lost due to down penalty.
     */
    function downPenalizedGrownStalk(
        address well,
        uint256 bdvToConvert,
        uint256 grownStalkToConvert,
        uint256 amountConverted
    ) external view returns (uint256 newGrownStalk, uint256 grownStalkLost) {
        return
            LibConvert.downPenalizedGrownStalk(
                well,
                bdvToConvert,
                grownStalkToConvert,
                amountConverted
            );
    }

    /**
     * @notice Returns the maximum amount that can be converted of `tokenIn` to `tokenOut` such that the price after the convert is equal to the rate.
     */
    function getMaxAmountInAtRate(
        address tokenIn,
        address tokenOut,
        uint256 rate
    ) external view returns (uint256 amountIn) {
        return LibConvert.getMaxAmountInAtRate(tokenIn, tokenOut, rate);
    }

    /**
     * @notice Returns the bonus stalk per bdv and the maximum convert capacity.
     */
    function getConvertStalkPerBdvBonusAndMaximumCapacity()
        external
        view
        returns (uint256, uint256)
    {
        AppStorage storage s = LibAppStorage.diamondStorage();
        LibGaugeHelpers.ConvertBonusGaugeValue memory gv = abi.decode(
            s.sys.gaugeData.gauges[GaugeId.CONVERT_UP_BONUS].value,
            (LibGaugeHelpers.ConvertBonusGaugeValue)
        );

        return (gv.bonusStalkPerBdv, gv.maxConvertCapacity);
    }

    /**
     * @notice Returns the bonus stalk per bdv and the remaining convert capacity.
     */
    function getConvertStalkPerBdvBonusAndRemainingCapacity()
        external
        view
        returns (uint256, uint256)
    {
        AppStorage storage s = LibAppStorage.diamondStorage();
        LibGaugeHelpers.ConvertBonusGaugeValue memory gv = abi.decode(
            s.sys.gaugeData.gauges[GaugeId.CONVERT_UP_BONUS].value,
            (LibGaugeHelpers.ConvertBonusGaugeValue)
        );

        LibGaugeHelpers.ConvertBonusGaugeData memory gd = abi.decode(
            s.sys.gaugeData.gauges[GaugeId.CONVERT_UP_BONUS].data,
            (LibGaugeHelpers.ConvertBonusGaugeData)
        );

        uint256 convertCapacity = LibConvert.getConvertCapacity(gv.maxConvertCapacity);

        if (gd.bdvConvertedThisSeason >= convertCapacity) {
            return (gv.bonusStalkPerBdv, 0);
        }

        return (gv.bonusStalkPerBdv, convertCapacity - gd.bdvConvertedThisSeason);
    }

    /**
     * @notice Returns the base bonus stalk per bdv for the current season.
     */
    function getCalculatedBonusStalkPerBdv() external view returns (uint256) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        LibGaugeHelpers.ConvertBonusGaugeValue memory gv = abi.decode(
            s.sys.gaugeData.gauges[GaugeId.CONVERT_UP_BONUS].value,
            (LibGaugeHelpers.ConvertBonusGaugeValue)
        );
        return gv.bonusStalkPerBdv;
    }

    /**
     * @notice Returns the amount of grown stalk gained from the convert up bonus.
     * @param bdvToConvert The resulting bdv of the convert.
     * @param grownStalk The initial grown stalk of the deposit.
     * @return bdvCapacityUsed The amount of bdv that got the bonus.
     * @return grownStalkGained The amount of grown stalk gained from the bonus.
     */
    function stalkBonus(
        uint256 bdvToConvert,
        uint256 grownStalk
    ) external view returns (uint256 bdvCapacityUsed, uint256 grownStalkGained) {
        return LibConvert.stalkBonus(bdvToConvert, grownStalk);
    }
}
