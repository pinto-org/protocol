// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {C} from "contracts/C.sol";
import {LibTractorPipe} from "contracts/libraries/LibTractorPipe.sol";
import {LibConvertPenalty} from "./LibConvertPenalty.sol";
import {AdvancedPipeCall} from "contracts/interfaces/IPipeline.sol";
import {LibWell} from "../Well/LibWell.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LibWhitelistedTokens} from "contracts/libraries/Silo/LibWhitelistedTokens.sol";
import {IPipeline, PipeCall} from "contracts/interfaces/IPipeline.sol";
import {LibConvertData} from "contracts/libraries/Convert/LibConvertData.sol";
import {LibTokenSilo} from "contracts/libraries/Silo/LibTokenSilo.sol";
import {LibAppStorage} from "contracts/libraries/LibAppStorage.sol";

/**
 * @title LibPipelineConvert
 */
library LibPipelineConvert {
    using LibConvertData for bytes;

    /**
     * @param penalty What the stalk penalty depends on. Empty if none applies. See {getConvertState}.
     * @param missing The share of the converted Deposits that counts as withdrawn, out of 1e18. See
     * {LibConvertPenalty.missingOutput}.
     * @param keptBdv The recorded BDV of the converted Deposits, without the missing share.
     */
    struct ConvertState {
        uint256 grownStalk;
        uint256 initialGrownStalk;
        LibConvertPenalty.StalkPenaltyParams penalty;
        uint256 missing;
        uint256 keptBdv;
    }

    /// @notice `amount` without the part of a convert that counts as withdrawn. See {ConvertState}.
    function withoutMissing(uint256 amount, uint256 missing) internal pure returns (uint256) {
        return missing == 0 ? amount : Math.mulDiv(amount, 1e18 - missing, 1e18);
    }

    /// @notice The output principal that may carry the withdrawn deposit's Grown Stalk.
    function carriedOutput(
        uint256 toAmount,
        uint256 toBdv,
        uint256 fromBdv
    ) internal pure returns (uint256 carriedAmount, uint256 carriedBdv) {
        if (toBdv <= fromBdv) return (toAmount, toBdv);

        // The carried BDV is limited by both the input and the rounded token share.
        carriedAmount = Math.mulDiv(toAmount, fromBdv, toBdv);
        if (carriedAmount == 0) return (0, 0);
        carriedBdv = Math.mulDiv(toBdv, carriedAmount, toAmount);
        if (carriedBdv == 0) carriedAmount = 0;
    }

    /**
     * @notice Runs the caller's calls and applies the stalk penalty to the Grown Stalk converted.
     */
    function executePipelineConvert(
        address inputToken,
        address outputToken,
        uint256 fromAmount,
        uint256 fromBdv,
        uint256 initialGrownStalk,
        AdvancedPipeCall[] memory advancedPipeCalls
    ) external returns (uint256 toAmount, uint256 newGrownStalk, uint256 newBdv) {
        LibConvertPenalty.StalkPenaltyParams memory p = LibConvertPenalty.prepare(
            inputToken,
            outputToken
        );

        toAmount = exchangeThroughPipeline(inputToken, outputToken, fromAmount, advancedPipeCalls);

        newBdv = LibTokenSilo.beanDenominatedValue(outputToken, toAmount);
        // Fee/BDV rounding can leave nonzero LP output with zero accounting value.
        // Reject atomically before the later proportional grown-Stalk division.
        require(newBdv > 0, "Convert: BDV or amount is 0.");

        p.fromAmount = fromAmount;
        p.toAmount = toAmount;
        p.bdvConverted = newBdv;
        uint256 stalkPenaltyBdv = LibConvertPenalty.applyStalkPenalty(
            p,
            true,
            initialGrownStalk,
            fromBdv
        );

        // scale initial grown stalk proportionally to the bdv lost (if any)
        if (newBdv < fromBdv) {
            initialGrownStalk = (initialGrownStalk * newBdv) / fromBdv;
        }

        // Update grownStalk amount with penalty applied
        newGrownStalk = (initialGrownStalk * (newBdv - stalkPenaltyBdv)) / newBdv;
    }

    function exchangeThroughPipeline(
        address inputToken,
        address outputToken,
        uint256 fromAmount,
        AdvancedPipeCall[] memory advancedPipeCalls
    ) private returns (uint256 toAmount) {
        bool tractor = LibTractorPipe.inTractor();
        LibTractorPipe.Frame memory previous;
        if (tractor) previous = LibTractorPipe.deny();
        IERC20(inputToken).transfer(C.PIPELINE, fromAmount);
        IPipeline(C.PIPELINE).advancedPipe(advancedPipeCalls);

        // user MUST leave final assets in pipeline, allowing us to verify that the farm has been called successfully.
        // this also let's us know how many assets to attempt to pull out of the final type
        toAmount = transferTokensFromPipeline(outputToken);
        if (tractor) LibTractorPipe.restore(previous);
    }

    /**
     * @notice Determines input token amount left in pipeline and returns to Beanstalk
     * @param tokenOut The token to pull out of pipeline
     */
    function transferTokensFromPipeline(address tokenOut) internal returns (uint256 amountOut) {
        amountOut = IERC20(tokenOut).balanceOf(C.PIPELINE);
        require(amountOut > 0, "Convert: No output tokens left in pipeline");

        PipeCall memory p;
        p.target = address(tokenOut);
        p.data = abi.encodeWithSelector(IERC20.transfer.selector, address(this), amountOut);
        C.pipeline().pipe(p);
    }

    /**
     * @notice Reads what the stalk penalty of a convert between Beans and LP depends on. No other convert
     * that the protocol runs itself moves deltaB.
     * @dev The Well can be a retired (dewhitelisted) one if its LP is converted to Beans.
     */
    function getConvertState(
        bytes calldata convertData
    ) public view returns (ConvertState memory state) {
        address bean = LibAppStorage.diamondStorage().sys.bean;
        LibConvertData.ConvertKind kind = convertData.convertKind();
        if (kind == LibConvertData.ConvertKind.BEANS_TO_WELL_LP) {
            (, , address toToken) = convertData.convertWithAddress();
            require(LibWell.isWell(toToken), "Convert: Invalid Well");
            state.penalty = LibConvertPenalty.prepare(bean, toToken);
            state.missing = LibConvertPenalty.missingOutput(state.penalty);
        } else if (kind == LibConvertData.ConvertKind.WELL_LP_TO_BEANS) {
            (, , address fromToken) = convertData.convertWithAddress();
            require(LibWhitelistedTokens.wellIsOrWasSoppable(fromToken), "Convert: Invalid Well");
            state.penalty = LibConvertPenalty.prepare(fromToken, bean);
            state.missing = LibConvertPenalty.missingOutput(state.penalty);
        }
    }

    /**
     * @notice Applies the stalk penalty to a convert that the protocol ran itself.
     * @dev used in {ConvertBase._convert}
     */
    function applyStalkPenalty(
        ConvertState memory state,
        uint256 toBdv,
        uint256 fromAmount
    ) public returns (uint256 grownStalk) {
        LibConvertPenalty.StalkPenaltyParams memory p = state.penalty;
        if (p.inputToken == address(0)) return state.grownStalk;
        // Dust that is worth nothing, or whose output is worth more than it all the same.
        require(toBdv > 0, "Convert: BDV or amount is 0.");

        p.fromAmount = fromAmount;
        p.bdvConverted = toBdv;
        // apply penalty to grown stalk as a % of bdv converted. See {executePipelineConvert}
        uint256 penalizedBdv = LibConvertPenalty.applyStalkPenalty(
            p,
            false,
            state.grownStalk,
            toBdv
        );
        return (state.grownStalk * (toBdv - penalizedBdv)) / toBdv;
    }
}
