// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {LibRedundantMath256} from "contracts/libraries/Math/LibRedundantMath256.sol";
import {LibConvertCapacity} from "./LibConvertCapacity.sol";
import {LibLambdaConvert} from "./LibLambdaConvert.sol";
import {LibConvertData} from "./LibConvertData.sol";
import {LibWellConvert, LibWhitelistedTokens} from "./LibWellConvert.sol";
import {LibWell} from "contracts/libraries/Well/LibWell.sol";
import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {C} from "contracts/C.sol";
import {LibRedundantMathSigned256} from "contracts/libraries/Math/LibRedundantMathSigned256.sol";
import {LibDeltaB} from "contracts/libraries/Oracle/LibDeltaB.sol";
import {LibSilo} from "contracts/libraries/Silo/LibSilo.sol";
import {LibGerminate} from "contracts/libraries/Silo/LibGerminate.sol";
import {LibGaugeHelpers} from "contracts/libraries/Gauge/LibGaugeHelpers.sol";
import {LibTokenSilo} from "contracts/libraries/Silo/LibTokenSilo.sol";
import {GerminationSide, GaugeId} from "contracts/beanstalk/storage/System.sol";
import {LibBytes} from "contracts/libraries/LibBytes.sol";
import {IBeanstalkWellFunction} from "contracts/interfaces/basin/IBeanstalkWellFunction.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/**
 * @title LibConvert
 */
library LibConvert {
    using LibRedundantMath256 for uint256;
    using LibConvertData for bytes;
    using LibWell for address;
    using LibRedundantMathSigned256 for int256;

    uint256 internal constant ZERO_STALK_SLIPPAGE = 0;
    uint256 internal constant MAX_GROWN_STALK_SLIPPAGE = 1e18;

    // convert bonus gauge
    uint256 internal constant CAPACITY_RATE = 0.50e18; // hits 100% total capacity 50% into the season

    event ConvertDownPenalty(address account, uint256 grownStalkLost, uint256 grownStalkKept);
    event ConvertUpBonus(
        address account,
        uint256 grownStalkGained,
        uint256 newGrownStalk,
        uint256 bdvCapacityUsed,
        uint256 bdvConverted
    );

    struct AssetsRemovedConvert {
        LibSilo.Removed active;
        uint256[] bdvsRemoved;
        uint256[] stalksRemoved;
        uint256[] depositIds;
        uint256 roundingSurplus;
    }

    /// @notice The deltaB of the Wells before and after a convert, at the LP supply before it. See
    /// {ConvertGettersFacet.calculateStalkPenalty}.
    /// @param shadowOverallDeltaB Not used.
    struct DeltaBStorage {
        int256 beforeInputTokenSpotDeltaB;
        int256 afterInputTokenSpotDeltaB;
        int256 beforeOutputTokenSpotDeltaB;
        int256 afterOutputTokenSpotDeltaB;
        int256 cappedOverallDeltaB;
        int256 shadowOverallDeltaB;
    }

    /**
     * @param freshAmount Output that is deposited as new, germinating principal.
     * @param freshBdv The BDV of `freshAmount`.
     */
    struct ConvertParams {
        address toToken;
        address fromToken;
        uint256 fromAmount;
        uint256 toAmount;
        address account;
        bool decreaseBDV;
        bool shouldNotGerminate;
        uint256 roundingSurplus;
        uint256 freshAmount;
        uint256 freshBdv;
    }

    /**
     * @notice Takes in bytes object that has convert input data encoded into it for a particular convert for
     * a specified pool and returns the in and out convert amounts and token addresses and bdv
     * @param convertData Contains convert input parameters for a specified convert
     * note account and decreaseBDV variables are initialized at the start
     * as address(0) and false respectively and remain that way if a convert is not anti-lambda-lambda
     * If it is anti-lambda, account is the address of the account to update the deposit
     * and decreaseBDV is true
     */
    function convert(bytes calldata convertData) external returns (ConvertParams memory cp) {
        LibConvertData.ConvertKind kind = convertData.convertKind();

        if (kind == LibConvertData.ConvertKind.BEANS_TO_WELL_LP) {
            (cp.toToken, cp.fromToken, cp.toAmount, cp.fromAmount) = LibWellConvert
                .convertBeansToLP(convertData);
            cp.shouldNotGerminate = true;
        } else if (kind == LibConvertData.ConvertKind.WELL_LP_TO_BEANS) {
            (cp.toToken, cp.fromToken, cp.toAmount, cp.fromAmount) = LibWellConvert
                .convertLPToBeans(convertData);
            cp.shouldNotGerminate = true;
        } else if (kind == LibConvertData.ConvertKind.LAMBDA_LAMBDA) {
            (cp.toToken, cp.fromToken, cp.toAmount, cp.fromAmount) = LibLambdaConvert.convert(
                convertData
            );
        } else if (kind == LibConvertData.ConvertKind.ANTI_LAMBDA_LAMBDA) {
            (
                cp.toToken,
                cp.fromToken,
                cp.toAmount,
                cp.fromAmount,
                cp.account,
                cp.decreaseBDV
            ) = LibLambdaConvert.antiConvert(convertData);
        } else {
            revert("Convert: Invalid payload");
        }
    }

    function getMaxAmountIn(address fromToken, address toToken) internal view returns (uint256) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        // Lambda -> Lambda &
        // Anti-Lambda -> Lambda
        if (fromToken == toToken) return type(uint256).max;

        // Bean -> Well LP Token
        if (fromToken == s.sys.bean && toToken.isWell()) return LibWellConvert.beansToPeg(toToken);

        // Well LP Token -> Bean
        if (LibWhitelistedTokens.wellIsOrWasSoppable(fromToken) && toToken == s.sys.bean)
            return LibWellConvert.lpToPeg(fromToken);

        revert("Convert: Tokens not supported");
    }

    /**
     * @notice Returns the maximum amount that can be converted of `fromToken` to `toToken` such that the price after the convert is equal to the rate.
     * @dev At time of writing, this is only supported for Bean -> Well LP Token (as it is the only case where applicable).
     * This function may return a value such that the price after the convert is slightly lower than the rate, due to rounding errors.
     * Developers should be cautious and provide an appropriate buffer to account for this.
     */
    function getMaxAmountInAtRate(
        address fromToken,
        address toToken,
        uint256 rate
    ) internal view returns (uint256) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        // Bean -> Well LP Token
        if (fromToken == s.sys.bean && toToken.isWell()) {
            (uint256 beans, ) = LibWellConvert._beansToPegAtRate(toToken, rate);
            return beans;
        }

        revert("Convert: Tokens not supported");
    }

    function getAmountOut(
        address fromToken,
        address toToken,
        uint256 fromAmount
    ) internal view returns (uint256) {
        AppStorage storage s = LibAppStorage.diamondStorage();

        // Lambda -> Lambda &
        // Anti-Lambda -> Lambda
        if (fromToken == toToken) return fromAmount;

        // Bean -> Well LP Token
        if (fromToken == s.sys.bean && toToken.isWell()) {
            return LibWellConvert.getLPAmountOut(toToken, fromAmount);
        }

        // Well LP Token -> Bean
        if (LibWhitelistedTokens.wellIsOrWasSoppable(fromToken) && toToken == s.sys.bean) {
            return LibWellConvert.getBeanAmountOut(fromToken, fromAmount);
        }

        revert("Convert: Tokens not supported");
    }

    ////// Stalk Penalty Calculations //////

    /**
     * @notice Takes before/after deltaB's and calculates how much was converted against peg.
     */
    function calculateAgainstPeg(
        int256 beforeDeltaB,
        int256 afterDeltaB
    ) internal pure returns (uint256 amountAgainstPeg) {
        // Check if the signs of beforeDeltaB and afterDeltaB are different,
        // indicating that deltaB has crossed zero
        if ((beforeDeltaB > 0 && afterDeltaB < 0) || (beforeDeltaB < 0 && afterDeltaB > 0)) {
            amountAgainstPeg = abs(afterDeltaB);
        } else {
            if (
                (afterDeltaB <= 0 && beforeDeltaB <= 0) || (afterDeltaB >= 0 && beforeDeltaB >= 0)
            ) {
                if (abs(beforeDeltaB) < abs(afterDeltaB)) {
                    amountAgainstPeg = abs(afterDeltaB).sub(abs(beforeDeltaB));
                }
            }
        }
    }

    /**
     * @notice Takes before/after deltaB's and calculates how much was converted towards, but not past, peg.
     */
    function calculateTowardsPeg(
        int256 beforeTokenDeltaB,
        int256 afterTokenDeltaB
    ) internal pure returns (uint256) {
        // Calculate absolute values of beforeTokenDeltaB and afterTokenDeltaB using the abs() function
        uint256 beforeDeltaAbs = abs(beforeTokenDeltaB);
        uint256 afterDeltaAbs = abs(afterTokenDeltaB);

        // Check if afterTokenDeltaB and beforeTokenDeltaB have the same sign
        if (
            (beforeTokenDeltaB >= 0 && afterTokenDeltaB >= 0) ||
            (beforeTokenDeltaB < 0 && afterTokenDeltaB < 0)
        ) {
            // If they have the same sign, compare the absolute values
            if (afterDeltaAbs < beforeDeltaAbs) {
                // Return the difference between beforeDeltaAbs and afterDeltaAbs
                return beforeDeltaAbs.sub(afterDeltaAbs);
            } else {
                // If afterTokenDeltaB is further from or equal to zero, return zero
                return 0;
            }
        } else {
            // This means it crossed peg, return how far it went towards peg, which is the abs of input token deltaB
            return beforeDeltaAbs;
        }
    }

    /**
     * @notice checks for potential germination. if the deposit is germinating,
     * issue additional grown stalk such that the deposit is no longer germinating.
     */
    function calculateGrownStalkWithNonGerminatingMin(
        address token,
        uint256 grownStalk,
        uint256 bdv
    ) internal view returns (uint256 newGrownStalk) {
        (, GerminationSide side) = LibTokenSilo.calculateStemForTokenFromGrownStalk(
            token,
            grownStalk,
            bdv
        );
        // if the side is not `NOT_GERMINATING`, calculate the grown stalk needed to
        // make the deposit non-germinating.
        if (side != GerminationSide.NOT_GERMINATING) {
            newGrownStalk = LibTokenSilo.calculateGrownStalkAtNonGerminatingStem(token, bdv);
        } else {
            newGrownStalk = grownStalk;
        }
    }

    /// @notice Apply Stalk modifiers to a Pipeline conversion and deposit the output.
    /// @dev Pipeline output does not establish eligibility for the Convert Up bonus.
    function applyStalkModifiersAndDeposit(
        ConvertParams memory cp,
        uint256 toBdv,
        uint256 initialGrownStalk,
        uint256 grownStalk,
        int256 grownStalkSlippage,
        uint256 deltaRainRoots
    ) external returns (uint256 newGrownStalk, int96 newStem) {
        return
            _applyStalkModifiersAndDeposit(
                cp,
                toBdv,
                initialGrownStalk,
                grownStalk,
                grownStalkSlippage,
                deltaRainRoots,
                false,
                false
            );
    }

    /// @notice Apply Stalk modifiers after the protocol executes a direct conversion, optionally
    /// preserving maturity for same-token updates that mint no new base Stalk.
    function applyDirectConvertStalkModifiersAndDeposit(
        ConvertParams memory cp,
        uint256 toBdv,
        uint256 initialGrownStalk,
        uint256 grownStalk,
        int256 grownStalkSlippage,
        uint256 deltaRainRoots,
        bool preserveMaturity
    ) external returns (uint256 newGrownStalk, int96 newStem) {
        return
            _applyStalkModifiersAndDeposit(
                cp,
                toBdv,
                initialGrownStalk,
                grownStalk,
                grownStalkSlippage,
                deltaRainRoots,
                true,
                preserveMaturity
            );
    }

    function _applyStalkModifiersAndDeposit(
        ConvertParams memory cp,
        uint256 toBdv,
        uint256 initialGrownStalk,
        uint256 grownStalk,
        int256 grownStalkSlippage,
        uint256 deltaRainRoots,
        bool allowConvertUpBonus,
        bool preserveMaturity
    ) private returns (uint256 newGrownStalk, int96 newStem) {
        // apply convert penalty/bonus on grown stalk
        newGrownStalk = applyStalkModifiers(cp, toBdv, grownStalk, allowConvertUpBonus);

        // check for stalk slippage (exact input Grown vs exact output Grown)
        checkGrownStalkSlippage(newGrownStalk, initialGrownStalk, grownStalkSlippage);

        newStem = _depositConvertedTokens(
            cp,
            toBdv,
            newGrownStalk,
            deltaRainRoots,
            preserveMaturity
        );
    }

    function _depositConvertedTokens(
        ConvertParams memory cp,
        uint256 toBdv,
        uint256 newGrownStalk,
        uint256 deltaRainRoots,
        bool preserveMaturity
    ) private returns (int96) {
        return
            preserveMaturity
                ? _depositMatureTokensForConvert(
                    cp.toToken,
                    cp.toAmount,
                    toBdv,
                    newGrownStalk,
                    deltaRainRoots,
                    cp.roundingSurplus,
                    cp.account
                )
                : _depositTokensForConvert(
                    cp.toToken,
                    cp.toAmount,
                    toBdv,
                    newGrownStalk,
                    deltaRainRoots,
                    cp.roundingSurplus,
                    cp.account
                );
    }

    /**
     * @notice Deposits convert output that no removed BDV backs, at the stem tip. It germinates like
     * any new deposit and carries no Grown Stalk.
     */
    function depositFreshOutput(
        address account,
        address token,
        uint256 amount,
        uint256 bdv
    ) internal returns (int96 stem) {
        stem = LibTokenSilo.stemTipForToken(token);
        (uint256 stalk, GerminationSide side) = LibTokenSilo.depositWithBDV(
            account,
            token,
            stem,
            amount,
            bdv
        );
        LibSilo.mintGerminatingStalk(account, SafeCast.toUint128(stalk), side);
    }

    /**
     * @notice removes the deposits from user and returns the
     * exact grown stalk, bdv, rain roots, and split-rounding surplus removed.
     *
     * @dev if a user inputs a stem of a deposit that is `germinating`,
     * the function will omit that deposit. This is due to the fact that
     * germinating deposits can be manipulated and skip the germination process.
     */
    function _withdrawTokens(
        address token,
        int96[] memory stems,
        uint256[] memory amounts,
        uint256 maxTokens,
        address user
    ) internal returns (uint256, uint256, uint256, uint256) {
        require(stems.length == amounts.length, "Convert: stems, amounts are diff lengths.");

        AssetsRemovedConvert memory a;

        // a bracket is included here to avoid the "stack too deep" error.
        {
            uint256 i = 0;
            a.bdvsRemoved = new uint256[](stems.length);
            a.stalksRemoved = new uint256[](stems.length);
            a.depositIds = new uint256[](stems.length);

            // get germinating stem and stemTip for the token
            LibGerminate.GermStem memory germStem = LibGerminate.getGerminatingStem(token);

            while ((i < stems.length) && (a.active.tokens < maxTokens)) {
                // skip any stems that are germinating, due to the ability to
                // circumvent the germination process.
                if (germStem.germinatingStem <= stems[i]) {
                    i++;
                    continue;
                }

                if (a.active.tokens.add(amounts[i]) >= maxTokens) {
                    amounts[i] = maxTokens.sub(a.active.tokens);
                }

                uint256 crateSurplus;
                (a.bdvsRemoved[i], a.stalksRemoved[i], crateSurplus) = LibTokenSilo
                    .removeDepositWithGrownStalk(user, token, stems[i], amounts[i]);
                a.roundingSurplus = a.roundingSurplus.add(crateSurplus);

                a.active.stalk = a.active.stalk.add(a.stalksRemoved[i]);

                a.active.tokens = a.active.tokens.add(amounts[i]);
                a.active.bdv = a.active.bdv.add(a.bdvsRemoved[i]);

                a.depositIds[i] = uint256(LibBytes.packAddressAndStem(token, stems[i]));
                i++;
            }
            for (i; i < stems.length; ++i) {
                amounts[i] = 0;
            }

            emit LibSilo.RemoveDeposits(
                user,
                token,
                stems,
                amounts,
                a.active.tokens,
                a.bdvsRemoved
            );

            emit LibTokenSilo.TransferBatch(user, user, address(0), a.depositIds, amounts);
        }

        require(a.active.tokens == maxTokens, "Convert: Not enough tokens removed.");
        LibTokenSilo.decrementTotalDeposited(token, a.active.tokens, a.active.bdv);

        // all deposits converted are not germinating.
        // Burn exact active stalk (including any split-rounding surplus) and return both exact
        // Grown Stalk and roundingSurplus separately so Convert slippage checks compare exact
        // Grown Stalk while output deposit settlement carries roundingSurplus forward.
        uint256 deltaRainRoots = _burnConvertedStalk(user, token, a.active.stalk, a.active.bdv);

        return (a.active.stalk, a.active.bdv, deltaRainRoots, a.roundingSurplus);
    }

    function _burnConvertedStalk(
        address user,
        address token,
        uint256 grownStalk,
        uint256 bdv
    ) private returns (uint256 deltaRainRoots) {
        (, deltaRainRoots) = LibSilo.burnActiveStalk(
            user,
            grownStalk.add(bdv.mul(LibTokenSilo.stalkIssuedPerBdv(token)))
        );
    }

    function _depositTokensForConvert(
        address token,
        uint256 amount,
        uint256 bdv,
        uint256 grownStalk,
        uint256 deltaRainRoots,
        address user
    ) internal returns (int96 stem) {
        return _depositTokensForConvert(token, amount, bdv, grownStalk, deltaRainRoots, 0, user);
    }

    function _depositTokensForConvert(
        address token,
        uint256 amount,
        uint256 bdv,
        uint256 grownStalk,
        uint256 deltaRainRoots,
        uint256 roundingSurplus,
        address user
    ) internal returns (int96 stem) {
        require(bdv > 0 && amount > 0, "Convert: BDV or amount is 0.");

        GerminationSide side;

        // calculate the stem and germination state for the new deposit.
        (stem, side) = LibTokenSilo.calculateStemForTokenFromGrownStalk(token, grownStalk, bdv);

        // increment totals based on germination state,
        // as well as issue stalk to the user.
        // if the deposit is germinating, only the initial stalk of the deposit is germinating.
        // the rest is active stalk.
        if (side == GerminationSide.NOT_GERMINATING) {
            LibTokenSilo.incrementTotalDeposited(token, amount, bdv);
            _mintStalkAndRestoreRainRoots(
                user,
                bdv.mul(LibTokenSilo.stalkIssuedPerBdv(token)).add(grownStalk),
                deltaRainRoots
            );
        } else {
            LibTokenSilo.incrementTotalGerminating(token, amount, bdv, side);
            // safeCast not needed as stalk is <= max(uint128)
            LibSilo.mintGerminatingStalk(
                user,
                uint128(bdv.mul(LibTokenSilo.stalkIssuedPerBdv(token))),
                side
            );
            LibSilo.mintActiveStalk(user, grownStalk);
        }
        LibTokenSilo.addDepositWithGrownStalk(
            user,
            token,
            stem,
            amount,
            bdv,
            grownStalk,
            roundingSurplus,
            LibTokenSilo.Transfer.emitTransferSingle
        );
    }

    /// @notice Group Convert preserves maturity and exact historical Grown.
    /// @dev A maturity stem may imply more growth than actually carried. Record
    /// that difference instead of minting Grown to make the deposit mature.
    function _depositMatureTokensForConvert(
        address token,
        uint256 amount,
        uint256 bdv,
        uint256 grownStalk,
        uint256 deltaRainRoots,
        address user
    ) internal returns (int96 stem) {
        return
            _depositMatureTokensForConvert(token, amount, bdv, grownStalk, deltaRainRoots, 0, user);
    }

    function _depositMatureTokensForConvert(
        address token,
        uint256 amount,
        uint256 bdv,
        uint256 grownStalk,
        uint256 deltaRainRoots,
        uint256 roundingSurplus,
        address user
    ) internal returns (int96 stem) {
        require(bdv > 0 && amount > 0, "Convert: BDV or amount is 0.");
        (stem, ) = LibTokenSilo.calculateStemForTokenFromGrownStalk(token, grownStalk, bdv);
        int96 matureStem = LibGerminate.getHighestNonGerminatingStem(token);
        if (stem > matureStem) stem = matureStem;
        LibTokenSilo.incrementTotalDeposited(token, amount, bdv);
        _mintStalkAndRestoreRainRoots(
            user,
            bdv.mul(LibTokenSilo.stalkIssuedPerBdv(token)).add(grownStalk),
            deltaRainRoots
        );
        LibTokenSilo.addDepositWithGrownStalk(
            user,
            token,
            stem,
            amount,
            bdv,
            grownStalk,
            roundingSurplus,
            LibTokenSilo.Transfer.emitTransferSingle
        );
    }

    /**
     * @notice Scales Rain Roots removed by a Convert to the share of input BDV the output retains.
     * @dev Rain entitlement follows principal, not Grown Stalk: a Stalk penalty on Grown does not
     * reduce it, while output that keeps only part of the input BDV keeps only that part.
     * Output BDV above the input does not add entitlement. Used by Pipeline Convert, where
     * arbitrary calls can return input value to the caller.
     */
    function scaleRainRoots(
        uint256 removedRainRoots,
        uint256 fromBdv,
        uint256 toBdv
    ) internal pure returns (uint256) {
        if (removedRainRoots == 0 || toBdv >= fromBdv) return removedRainRoots;
        return (removedRainRoots * toBdv) / fromBdv;
    }

    function _mintStalkAndRestoreRainRoots(
        address user,
        uint256 stalk,
        uint256 removedRainRoots
    ) private {
        LibSilo.mintActiveStalk(user, stalk);
        if (removedRainRoots == 0) return;
        // An account's Rain Roots never exceed its Roots. Any excess stays burned.
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 roots = s.accts[user].roots;
        uint256 rainRoots = s.accts[user].sop.rainRoots;
        uint256 capacity = roots > rainRoots ? roots - rainRoots : 0;
        uint256 restored = removedRainRoots < capacity ? removedRainRoots : capacity;
        if (restored > 0) LibSilo.mintRainRoots(user, restored);
    }

    ////// Stalk Modifiers //////

    /**
     * @notice Applies the penalty/bonus on grown stalk for a convert.
     * @param cp The tokens, account and amounts of the convert. See {ConvertParams}.
     * @param toBdv The bdv of the deposit to convert.
     * @param grownStalk The grown stalk of the deposit to convert.
     * @param allowConvertUpBonus Whether the protocol executed the conversion directly.
     * @return newGrownStalk The new grown stalk to assign the deposit, after applying the penalty/bonus.
     */
    function applyStalkModifiers(
        ConvertParams memory cp,
        uint256 toBdv,
        uint256 grownStalk,
        bool allowConvertUpBonus
    ) internal returns (uint256 newGrownStalk) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        // penalty down for BEAN -> WELL
        if (cp.fromToken == s.sys.bean && cp.toToken.isWell()) {
            uint256 grownStalkLost;
            (newGrownStalk, grownStalkLost) = downPenalizedGrownStalk(
                cp.toToken,
                toBdv,
                grownStalk,
                cp.fromAmount
            );
            // Counts all Beans converted. A Pipeline convert can hide what it adds to the Well, or bring the
            // LP from elsewhere. It is charged for what it converts, and so are many small ones.
            LibConvertCapacity.addBeans(cp.toToken, cp.fromAmount, grownStalk, toBdv);
            if (grownStalkLost > 0) {
                emit ConvertDownPenalty(cp.account, grownStalkLost, newGrownStalk);
            }
            return newGrownStalk;
        } else if (allowConvertUpBonus && cp.fromToken.isWell() && cp.toToken == s.sys.bean) {
            // Bonus Up for a protocol-executed Well redemption.
            (uint256 bdvCapacityUsed, uint256 grownStalkGained) = stalkBonus(toBdv, grownStalk);

            if (bdvCapacityUsed > 0) {
                // update how much bdv was converted this season.
                updateBdvConverted(bdvCapacityUsed);
                if (grownStalkGained > 0) {
                    // update the grown stalk by the amount of grown stalk gained
                    newGrownStalk += grownStalk + grownStalkGained;
                    emit ConvertUpBonus(
                        cp.account,
                        grownStalkGained,
                        newGrownStalk,
                        bdvCapacityUsed,
                        toBdv
                    );
                    return newGrownStalk;
                }
            }
        }
        // Conversions without an applicable modifier carry the resulting Grown Stalk forward.
        return grownStalk;
    }

    /**
     * @notice Computes new grown stalk after downward convert penalty.
     * No penalty if P > Q or grown stalk below germination threshold.
     * @dev Inbound must not be germinating, will return germinating amount of grown stalk.
     * this function only supports grown stalk penalties for BEAN -> WELL converts.
     * @return newGrownStalk Amount of grown stalk to assign the deposit.
     * @return grownStalkLost Amount of grown stalk lost to penalty.
     */
    function downPenalizedGrownStalk(
        address well,
        uint256 bdv,
        uint256 grownStalk,
        uint256 fromAmount
    ) internal view returns (uint256 newGrownStalk, uint256 grownStalkLost) {
        AppStorage storage s = LibAppStorage.diamondStorage();

        require(bdv > 0 && fromAmount > 0, "Convert: bdv or fromAmount is 0");

        // No penalty if output deposit germinating.
        uint256 minGrownStalk = LibTokenSilo.calculateGrownStalkAtNonGerminatingStem(well, bdv);
        if (grownStalk < minGrownStalk) {
            return (grownStalk, 0);
        }

        // Get convertDownPenaltyRate from gauge data.
        LibGaugeHelpers.ConvertDownPenaltyData memory gd = abi.decode(
            s.sys.gaugeData.gauges[GaugeId.CONVERT_DOWN_PENALTY].data,
            (LibGaugeHelpers.ConvertDownPenaltyData)
        );

        (bool greaterThanRate, uint256 penalizedAmount) = pGreaterThanRate(
            well,
            gd.convertDownPenaltyRate,
            fromAmount
        );

        // If the price of the well is greater than the penalty rate after the convert, there is no penalty.
        if (greaterThanRate) {
            return (grownStalk, 0);
        }

        // price is lower than the penalty rate.

        // Get penalty ratio from gauge.
        (uint256 penaltyRatio, ) = abi.decode(
            s.sys.gaugeData.gauges[GaugeId.CONVERT_DOWN_PENALTY].value,
            (uint256, uint256)
        );

        // enforce penalty ratio is not greater than 100%.
        require(penaltyRatio <= C.PRECISION, "Convert: penaltyRatio is greater than 100%");

        if (penaltyRatio > 0) {
            // calculate the penalized bdv.
            // note: if greaterThanRate is false, penalizedAmount could be non-zero.
            require(
                penalizedAmount <= fromAmount,
                "Convert: penalizedAmount is greater than fromAmount"
            );
            uint256 penalizedBdv = (bdv * penalizedAmount) / fromAmount;

            // calculate the grown stalk that may be lost due to the penalty.
            uint256 penalizedGrownStalk = (grownStalk * penalizedBdv) / bdv;

            // apply the penalty to the grown stalk via the penalty ratio,
            // and calculate the new grown stalk of the deposit.
            newGrownStalk = max(
                grownStalk - (penalizedGrownStalk * penaltyRatio) / C.PRECISION,
                minGrownStalk
            );

            // calculate the amount of grown stalk lost due to the penalty.
            grownStalkLost = grownStalk - newGrownStalk;
        } else {
            // no penalty was applied.
            newGrownStalk = grownStalk;
            grownStalkLost = 0;
        }
    }

    /**
     *
     * @notice verifies that the exchange rate of the well is above a rate,
     * after an bean -> lp convert has occurred with `amount`.
     * @return greaterThanRate true if the price after the convert is greater than the rate, false otherwise
     * @return beansOverRate the amount of beans that exceed the rate. 0 if `greaterThanRate` is true.
     */
    function pGreaterThanRate(
        address well,
        uint256 rate,
        uint256 amount
    ) internal view returns (bool greaterThanRate, uint256 beansOverRate) {
        // No penalty if P > rate.
        (uint256[] memory ratios, uint256 beanIndex, bool success) = LibWell
            .getRatiosAndBeanIndexAtRate(IWell(well).tokens(), 0, rate);
        require(success, "Convert: USD Oracle failed");

        uint256[] memory instantReserves = LibDeltaB.instantReserves(well);

        Call memory wellFunction = IWell(well).wellFunction();

        // used to check if the price prior to the convert is higher/lower than the target price.
        uint256 beansAtRate = IBeanstalkWellFunction(wellFunction.target)
            .calcReserveAtRatioLiquidity(instantReserves, beanIndex, ratios, wellFunction.data);

        // Account for earlier down-converts that the EMA does not include yet.
        uint256 beforeBeans = instantReserves[beanIndex] + LibConvertCapacity.beansNotInEma(well);
        uint256 afterBeans = beforeBeans + amount;

        // if the reserves `before` the convert is >= the beans reserves at `rate`,
        // it means the price `before` the convert is <= `rate`.
        // independent of the amount converted, the entire convert is at or below `rate`.
        if (beforeBeans >= beansAtRate) {
            return (false, amount);
        } else if (afterBeans < beansAtRate) {
            // if the reserves `after` the convert is lower than the beans reserves at `rate`,
            // it means the price `after` the convert is higher than `rate`.
            return (true, 0);
        } else {
            // if the reserves `after` the convert is >= the beans reserves at `rate`,
            // the amount of beans over the rate is the difference between afterBeans and beansAtRate.
            return (false, afterBeans - beansAtRate);
        }
    }

    /**
     * @notice Calculates the stalk bonus for a convert. Credits the user with bonus grown stalk.
     * @dev This function is used to calculate the bonus grown stalk for a convert.
     * @param toBdv The bdv of the deposit to convert.
     * @param grownStalk Initial grown stalk of the deposit.
     * @return bdvCapacityUsed The amount of bdv that got the bonus.
     * @return grownStalkGained The amount of grown stalk gained from the bonus.
     */
    function stalkBonus(
        uint256 toBdv,
        uint256 grownStalk
    ) internal view returns (uint256 bdvCapacityUsed, uint256 grownStalkGained) {
        AppStorage storage s = LibAppStorage.diamondStorage();

        // get gauge value: how much bonus stalk to issue per BDV
        LibGaugeHelpers.ConvertBonusGaugeValue memory gv = abi.decode(
            s.sys.gaugeData.gauges[GaugeId.CONVERT_UP_BONUS].value,
            (LibGaugeHelpers.ConvertBonusGaugeValue)
        );

        LibGaugeHelpers.ConvertBonusGaugeData memory gd = abi.decode(
            s.sys.gaugeData.gauges[GaugeId.CONVERT_UP_BONUS].data,
            (LibGaugeHelpers.ConvertBonusGaugeData)
        );

        // if the bonus stalk per bdv is 0, there is no capacity used / grown stalk gained.
        if (gv.bonusStalkPerBdv == 0) {
            return (0, 0);
        }

        uint256 convertCapacity = getConvertCapacity(gv.maxConvertCapacity);
        // if the max convert capacity has been reached, return 0
        if (gd.bdvConvertedThisSeason >= convertCapacity) {
            return (0, 0);
        }

        // limit the bdv that can get the bonus
        uint256 bdvWithBonus = min(toBdv, convertCapacity - gd.bdvConvertedThisSeason);

        // Calculate the bonus stalk based on the eligible bdv.
        grownStalkGained = gv.bonusStalkPerBdv * bdvWithBonus;

        // if the stalk of the deposit is less than the bonus stalk,
        // limit the bonus to the stalk grown.
        if (grownStalk < grownStalkGained) {
            grownStalkGained = grownStalk;
            // if this occurs, the we recalculate the effective bdv that was used.
            // example: if the bonus stalk is 10, with a bonus capacity of 5 bdv (i.e 2 grown stalk per bdv),
            // and a user converted a deposit that has 5 stalk (with 5 bdv),
            // the user converted 5 bdv, but will only get 5 stalk (due to the deposit not having enough grown stalk).
            // this is equivalent to converting a deposit with >=5 stalk and 2.5 bdv.
            // thus, to prevent the ability for other users to limit others from converting,
            // we recalculate the effective bdv that was used to deduct from the bonus capacity.
            // Round up so totalGrownStalkAwarded <= bdvCapacityUsed * bonusStalkPerBdv.
            bdvWithBonus = Math.ceilDiv(grownStalkGained, gv.bonusStalkPerBdv);
        }
        return (bdvWithBonus, grownStalkGained);
    }

    /**
     * @notice Gets the time weighted convert capacity for the current season
     * @dev the amount of bdv that can be converted with a bonus ramps up linearly over the course of the season,
     * allowing converts to be more efficient and incur less slippage.
     * capacity ramps up linearly to 100% of the max capacity at 50% of the season.
     */
    function getConvertCapacity(uint256 maxConvertCapacity) internal view returns (uint256) {
        AppStorage storage s = LibAppStorage.diamondStorage();

        uint256 convertRampPeriod = (s.sys.season.period * CAPACITY_RATE) / C.PRECISION;
        uint256 timeElapsed = block.timestamp - s.sys.season.timestamp;
        // if the current season is past the ramp period, return the max convert capacity
        if (timeElapsed > convertRampPeriod) {
            return maxConvertCapacity;
        } else {
            return (maxConvertCapacity * timeElapsed) / convertRampPeriod;
        }
    }

    /**
     * @notice Updates the convert bonus bdv capacity in the convert bonus gauge data.
     * @dev Separated here to allow `stalkBonus` to be called as a getter without touching state.
     * @param bdvConvertedBonus The amount of bdv that was converted with a bonus.
     */
    function updateBdvConverted(uint256 bdvConvertedBonus) internal {
        AppStorage storage s = LibAppStorage.diamondStorage();

        // Get current gauge data using the new struct
        LibGaugeHelpers.ConvertBonusGaugeData memory gd = abi.decode(
            s.sys.gaugeData.gauges[GaugeId.CONVERT_UP_BONUS].data,
            (LibGaugeHelpers.ConvertBonusGaugeData)
        );

        // Update this season's converted amount
        gd.bdvConvertedThisSeason += bdvConvertedBonus;
        // Encode and store updated gauge data
        LibGaugeHelpers.updateGaugeData(GaugeId.CONVERT_UP_BONUS, abi.encode(gd));
    }

    /**
     * @notice Checks for stalk slippage.
     * @param newGrownStalk The grown stalk of the deposit after applying the various penalty/bonus.
     * @param originalGrownStalk The original grown stalk of the deposit(s) that were converted.
     * @param grownStalkSlippage The slippage percentage. 100% = 1e18.
     * @dev a negative grownStalkSlippage implies the user requires more grown stalk than they started with. (i.e a bonus)
     */
    function checkGrownStalkSlippage(
        uint256 newGrownStalk,
        uint256 originalGrownStalk,
        int256 grownStalkSlippage
    ) internal pure {
        uint256 minimumStalk;

        if (grownStalkSlippage > 0) {
            // if the slippage is greater than 100%, any grown stalk is acceptable.
            if (uint256(grownStalkSlippage) >= MAX_GROWN_STALK_SLIPPAGE) {
                return;
            }
            minimumStalk =
                (originalGrownStalk * (MAX_GROWN_STALK_SLIPPAGE - uint256(grownStalkSlippage))) /
                MAX_GROWN_STALK_SLIPPAGE;
        } else {
            // negative slippage implies the user requires more grown stalk than they started with.
            minimumStalk =
                (originalGrownStalk * (MAX_GROWN_STALK_SLIPPAGE + uint256(-grownStalkSlippage))) /
                MAX_GROWN_STALK_SLIPPAGE;
        }

        require(newGrownStalk >= minimumStalk, "Convert: Stalk slippage");
    }

    ////// Math Functions //////

    function abs(int256 a) internal pure returns (uint256) {
        return a >= 0 ? uint256(a) : uint256(-a);
    }

    /**
     * @dev Returns the largest of two numbers.
     */
    function max(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a : b;
    }

    /**
     * @dev Returns the smallest of two numbers.
     */
    function min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }
}
