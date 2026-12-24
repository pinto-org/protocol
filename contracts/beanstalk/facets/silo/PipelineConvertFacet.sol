/**
 * SPDX-License-Identifier: MIT
 **/

pragma solidity ^0.8.20;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {C} from "contracts/C.sol";
import {Invariable} from "contracts/beanstalk/Invariable.sol";
import {ReentrancyGuard} from "contracts/beanstalk/ReentrancyGuard.sol";
import {AdvancedPipeCall} from "contracts/interfaces/IPipeline.sol";
import {LibTractor} from "contracts/libraries/LibTractor.sol";
import {LibSilo} from "contracts/libraries/Silo/LibSilo.sol";
import {LibRedundantMath32} from "contracts/libraries/Math/LibRedundantMath32.sol";
import {LibRedundantMath256} from "contracts/libraries/Math/LibRedundantMath256.sol";
import {LibConvert} from "contracts/libraries/Convert/LibConvert.sol";
import {LibWell} from "contracts/libraries/Well/LibWell.sol";
import {LibRedundantMathSigned256} from "contracts/libraries/Math/LibRedundantMathSigned256.sol";
import {LibPipelineConvert} from "contracts/libraries/Convert/LibPipelineConvert.sol";
import {LibWhitelistedTokens} from "contracts/libraries/Silo/LibWhitelistedTokens.sol";
import {LibTokenSilo} from "contracts/libraries/Silo/LibTokenSilo.sol";
import {GerminationSide} from "contracts/beanstalk/storage/System.sol";

/**
 * @title PipelineConvertFacet handles converting Deposited assets within the Silo,
 * using pipeline.
 * @dev `pipelineConvert` uses a series of pipeline calls to convert assets.
 **/
contract PipelineConvertFacet is Invariable, ReentrancyGuard {
    using LibRedundantMathSigned256 for int256;
    using SafeCast for uint256;
    using LibRedundantMath256 for uint256;
    using SafeCast for uint256;
    using LibRedundantMath32 for uint32;

    event Convert(
        address indexed account,
        address fromToken,
        address toToken,
        uint256 fromAmount,
        uint256 toAmount,
        uint256 fromBdv,
        uint256 toBdv
    );

    struct PipelineSettlement {
        int96 carriedStem;
        uint256 carriedAmount;
        uint256 carriedBdv;
        int96 freshStem;
        uint256 freshAmount;
        uint256 freshBdv;
        uint256 fromAmount;
        uint256 fromBdv;
    }

    /**
     * @notice See {_pipelineConvert()}.
     * @dev When output splits between a carried deposit and a fresh germinating surplus,
     * the returned `toAmount` and `toBdv` are scoped to the deposit at `toStem`.
     */
    function pipelineConvert(
        address inputToken,
        int96[] calldata stems,
        uint256[] calldata amounts,
        address outputToken,
        AdvancedPipeCall[] memory advancedPipeCalls
    )
        external
        payable
        fundsSafu
        nonReentrant
        returns (int96 toStem, uint256 fromAmount, uint256 toAmount, uint256 fromBdv, uint256 toBdv)
    {
        // set grown stalk slippage to max (i.e, the user is willing to take any stalk penalty).
        PipelineSettlement memory settlement = _pipelineConvert(
            inputToken,
            stems,
            amounts,
            outputToken,
            int256(LibConvert.MAX_GROWN_STALK_SLIPPAGE),
            advancedPipeCalls
        );
        return _legacyReturn(settlement);
    }

    /**
     * @notice See {_pipelineConvert()}.
     * a variant of the pipelineConvert function that allows a
     * user to specify a grown stalk slippage tolerance.
     * @dev When output splits between a carried deposit and a fresh germinating surplus,
     * the returned `toAmount` and `toBdv` are scoped to the deposit at `toStem`.
     */
    function pipelineConvertWithStalkSlippage(
        address inputToken,
        int96[] calldata stems,
        uint256[] calldata amounts,
        address outputToken,
        int256 grownStalkSlippage,
        AdvancedPipeCall[] memory advancedPipeCalls
    )
        external
        payable
        fundsSafu
        nonReentrant
        returns (int96 toStem, uint256 fromAmount, uint256 toAmount, uint256 fromBdv, uint256 toBdv)
    {
        PipelineSettlement memory settlement = _pipelineConvert(
            inputToken,
            stems,
            amounts,
            outputToken,
            grownStalkSlippage,
            advancedPipeCalls
        );
        return _legacyReturn(settlement);
    }

    /**
     * @notice Pipeline convert returning both the carried and fresh germinating settlement legs.
     * @dev See {_pipelineConvert()}.
     */
    function pipelineConvertWithSettlement(
        address inputToken,
        int96[] calldata stems,
        uint256[] calldata amounts,
        address outputToken,
        int256 grownStalkSlippage,
        AdvancedPipeCall[] memory advancedPipeCalls
    ) external payable fundsSafu nonReentrant returns (PipelineSettlement memory settlement) {
        return
            _pipelineConvert(
                inputToken,
                stems,
                amounts,
                outputToken,
                grownStalkSlippage,
                advancedPipeCalls
            );
    }

    /**
     * @notice Pipeline convert allows any type of convert using a series of
     * pipeline calls. Between Beans and LP, all BDV converted against peg loses its Grown Stalk. If
     * none is left, the output germinates like a new deposit.
     *
     * @param inputToken The token to convert from.
     * @param stems The stems of the deposits to convert from.
     * @param amounts The amounts of the deposits to convert from.
     * @param outputToken The token to convert to.
     * @param grownStalkSlippage The slippage percentage. Controls the maximum amount of grown stalk that can be lost. 100% = 1e18.
     * @param advancedPipeCalls The pipe calls to execute.
     * @return settlement The full settlement breakdown across the carried and fresh output legs.
     */
    function _pipelineConvert(
        address inputToken,
        int96[] calldata stems,
        uint256[] calldata amounts,
        address outputToken,
        int256 grownStalkSlippage,
        AdvancedPipeCall[] memory advancedPipeCalls
    ) internal returns (PipelineSettlement memory settlement) {
        // Require that input and output tokens be wells.
        // note: the input token does not need to be a currently whitelisted well,
        // but must be previously whitelisted.
        // but the output token must be a currently whitelisted well.
        // Retired (dewhitelisted) input Wells have the same stalk penalty and per-Well capacity, but are not
        // part of the overall deltaB. See {LibConvertPenalty}.
        require(
            LibWhitelistedTokens.wellIsOrWasSoppable(inputToken) || inputToken == s.sys.bean,
            "Convert: Input token must be Bean or a well"
        );
        require(
            LibWell.isWell(outputToken) || outputToken == s.sys.bean,
            "Convert: Output token must be Bean or a well"
        );

        // mow input and output tokens:
        LibSilo._mow(LibTractor._user(), inputToken);
        LibSilo._mow(LibTractor._user(), outputToken);

        // Calculate the maximum amount of tokens to withdraw.
        for (uint256 i = 0; i < stems.length; i++) {
            settlement.fromAmount = settlement.fromAmount.add(amounts[i]);
        }

        // create convert params early to minimize live stack slots.
        LibConvert.ConvertParams memory cp = LibConvert.ConvertParams({
            fromToken: inputToken,
            toToken: outputToken,
            fromAmount: settlement.fromAmount,
            toAmount: 0,
            account: LibTractor._user(),
            decreaseBDV: true,
            shouldNotGerminate: false,
            roundingSurplus: 0,
            freshAmount: 0,
            freshBdv: 0
        });

        // withdraw tokens from deposits and calculate the total grown stalk and bdv.
        uint256 deltaRainRoots;
        uint256 initialGrownStalk;
        (initialGrownStalk, settlement.fromBdv, deltaRainRoots, cp.roundingSurplus) = LibConvert
            ._withdrawTokens(cp.fromToken, stems, amounts, settlement.fromAmount, cp.account);
        uint256 grownStalk = initialGrownStalk;

        uint256 totalToBdv;
        (cp.toAmount, grownStalk, totalToBdv) = LibPipelineConvert.executePipelineConvert(
            cp.fromToken,
            cp.toToken,
            cp.fromAmount,
            settlement.fromBdv,
            grownStalk,
            advancedPipeCalls
        );

        _depositPipelineOutput(
            cp,
            settlement,
            cp.toAmount,
            totalToBdv,
            initialGrownStalk,
            grownStalk,
            grownStalkSlippage,
            deltaRainRoots
        );

        emit Convert(
            cp.account,
            cp.fromToken,
            cp.toToken,
            settlement.fromAmount,
            settlement.carriedAmount + settlement.freshAmount,
            settlement.fromBdv,
            settlement.carriedBdv + settlement.freshBdv
        );
    }

    function _legacyReturn(
        PipelineSettlement memory settlement
    )
        private
        pure
        returns (int96 toStem, uint256 fromAmount, uint256 toAmount, uint256 fromBdv, uint256 toBdv)
    {
        fromAmount = settlement.fromAmount;
        fromBdv = settlement.fromBdv;
        if (settlement.carriedAmount > 0) {
            toStem = settlement.carriedStem;
            toAmount = settlement.carriedAmount;
            toBdv = settlement.carriedBdv;
            if (settlement.freshAmount > 0 && settlement.carriedStem == settlement.freshStem) {
                toAmount += settlement.freshAmount;
                toBdv += settlement.freshBdv;
            }
        } else {
            toStem = settlement.freshStem;
            toAmount = settlement.freshAmount;
            toBdv = settlement.freshBdv;
        }
    }

    /// @dev Pipeline output has no proof of provenance. Only the portion backed by
    /// removed BDV can carry historical Grown Stalk. The surplus is a native deposit.
    function _depositPipelineOutput(
        LibConvert.ConvertParams memory cp,
        PipelineSettlement memory settlement,
        uint256 totalToAmount,
        uint256 totalToBdv,
        uint256 initialGrownStalk,
        uint256 grownStalk,
        int256 grownStalkSlippage,
        uint256 deltaRainRoots
    ) private {
        (uint256 carriedAmount, uint256 carriedBdv) = LibPipelineConvert.carriedOutput(
            totalToAmount,
            totalToBdv,
            settlement.fromBdv
        );

        if (carriedAmount > 0) {
            cp.toAmount = carriedAmount;
            // Rain entitlement follows only the input BDV that carries forward. Fresh
            // surplus earns none, and lost input BDV gives up its share.
            deltaRainRoots = LibConvert.scaleRainRoots(
                deltaRainRoots,
                settlement.fromBdv,
                carriedBdv
            );
            (, settlement.carriedStem) = LibConvert.applyStalkModifiersAndDeposit(
                cp,
                carriedBdv,
                initialGrownStalk,
                grownStalk,
                grownStalkSlippage,
                deltaRainRoots
            );
            settlement.carriedAmount = carriedAmount;
            settlement.carriedBdv = carriedBdv;
        } else {
            LibConvert.checkGrownStalkSlippage(0, initialGrownStalk, grownStalkSlippage);
        }

        if (carriedAmount < totalToAmount) {
            uint256 freshAmount = totalToAmount - carriedAmount;
            uint256 freshBdv = totalToBdv - carriedBdv;
            settlement.freshStem = LibConvert.depositFreshOutput(
                cp.account,
                cp.toToken,
                freshAmount,
                freshBdv
            );
            settlement.freshAmount = freshAmount;
            settlement.freshBdv = freshBdv;
        }
    }
}
