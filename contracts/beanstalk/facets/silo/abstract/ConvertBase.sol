/**
 * SPDX-License-Identifier: MIT
 **/

pragma solidity ^0.8.20;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {BDVFacet} from "contracts/beanstalk/facets/silo/BDVFacet.sol";
import {Invariable} from "contracts/beanstalk/Invariable.sol";
import {ReentrancyGuard} from "contracts/beanstalk/ReentrancyGuard.sol";
import {LibTractor} from "contracts/libraries/LibTractor.sol";
import {LibSilo} from "contracts/libraries/Silo/LibSilo.sol";
import {LibTokenSilo} from "contracts/libraries/Silo/LibTokenSilo.sol";
import {LibConvert} from "contracts/libraries/Convert/LibConvert.sol";
import {LibPipelineConvert} from "contracts/libraries/Convert/LibPipelineConvert.sol";

/**
 * @title ConvertBase
 * @notice Abstract contract containing internal convert logic shared between
 * ConvertFacet and ConvertBatchFacet.
 */
abstract contract ConvertBase is Invariable, ReentrancyGuard {
    // A Bean <> LP convert that gains more BDV than this, in 1/1000, has its gain deposited as new
    // principal. Smaller gains come from ordinary differences between the Well's current and EMA
    // reserves, and cost more in Well fees to create than they are worth.
    uint256 private constant MAX_CARRIED_GAIN = 5;

    event Convert(
        address indexed account,
        address fromToken,
        address toToken,
        uint256 fromAmount,
        uint256 toAmount,
        uint256 fromBdv,
        uint256 toBdv
    );

    /**
     * @notice Internal Convert functionality.
     * 18 decimal precision for stalk slippage. 100% = 1e18.
     * @dev When the output is split into a carried deposit and a fresh germinating one, the returned
     * `toAmount` and `toBdv` are those of the deposit at `toStem`, as in {PipelineConvertFacet}.
     */
    function _convert(
        bytes calldata convertData,
        int96[] memory stems,
        uint256[] memory amounts,
        int256 grownStalkSlippage
    )
        internal
        returns (int96 toStem, uint256 fromAmount, uint256 toAmount, uint256 fromBdv, uint256 toBdv)
    {
        // if the convert is a well <> bean convert, cache the state to validate convert.
        LibPipelineConvert.ConvertState memory convertState = LibPipelineConvert.getConvertState(
            convertData
        );

        LibConvert.ConvertParams memory cp = LibConvert.convert(convertData);

        // if the account is 0, set it to `LibTractor._user()`
        // cp.account is only set upon a anti-lambda-lambda convert.
        if (cp.account == address(0)) {
            cp.account = LibTractor._user();
        }

        if (cp.decreaseBDV) {
            require(
                stems.length == 1 && amounts.length == 1,
                "Convert: DecreaseBDV only supports updating one deposit."
            );
        }

        require(cp.fromAmount > 0, "Convert: From amount is 0.");

        LibSilo._mow(cp.account, cp.fromToken);

        // If the fromToken and toToken are different, mow the toToken as well.
        if (cp.fromToken != cp.toToken) LibSilo._mow(cp.account, cp.toToken);

        // Withdraw the tokens from the deposit.
        uint256 deltaRainRoots;
        (convertState.initialGrownStalk, fromBdv, deltaRainRoots, cp.roundingSurplus) = LibConvert
            ._withdrawTokens(cp.fromToken, stems, amounts, cp.fromAmount, cp.account);

        // If the Well was moved against the convert before it, the part of the output that is missing
        // counts as withdrawn, with its Grown Stalk and Rain Roots.
        convertState.keptBdv = LibPipelineConvert.withoutMissing(fromBdv, convertState.missing);
        deltaRainRoots = LibPipelineConvert.withoutMissing(deltaRainRoots, convertState.missing);
        convertState.grownStalk = LibPipelineConvert.withoutMissing(
            convertState.initialGrownStalk,
            convertState.missing
        );
        // A bonus or the least Grown Stalk of a mature Deposit can hide this from the check at the end.
        if (convertState.missing > 0) {
            LibConvert.checkGrownStalkSlippage(
                1e18 - convertState.missing,
                1e18,
                grownStalkSlippage
            );
        }

        // Calculate the bdv of the new deposit.
        toBdv = LibTokenSilo.beanDenominatedValue(cp.toToken, cp.toAmount);

        // If `decreaseBDV` flag is not enabled, set toBDV to the max of the two bdvs.
        toBdv = (toBdv > convertState.keptBdv || cp.decreaseBDV) ? toBdv : convertState.keptBdv;

        // Anyone can run an anti-lambda-lambda Convert on any Deposit, so it may never raise
        // BDV. A higher BDV spreads the same Grown Stalk over more BDV, which moves the stem
        // toward the stem tip and can put a mature Deposit back into germination. The owner can
        // still raise the BDV of their own Deposit with a lambda-lambda Convert.
        require(!cp.decreaseBDV || toBdv <= fromBdv, "Convert: BDV increased.");
        // No further Rain scaling here: output BDV falls below the kept BDV only for an in-place
        // anti-lambda repricing, which any caller may run and which exits no capital.
        // Restored Rain Roots stay capped at the account's Roots.

        if (cp.shouldNotGerminate) {
            toBdv = _splitFreshOutput(cp, convertState, toBdv);
        }

        // check for potential penalty
        convertState.grownStalk = LibPipelineConvert.applyStalkPenalty(
            convertState,
            toBdv,
            cp.fromAmount
        );

        // if the Farmer is converting between beans and well LP, check for
        // potential germination. if the deposit is germinating, issue additional
        // grown stalk such that the deposit is no longer germinating.
        if (cp.shouldNotGerminate == true) {
            convertState.grownStalk = LibConvert.calculateGrownStalkWithNonGerminatingMin(
                cp.toToken,
                convertState.grownStalk,
                toBdv
            );
        }

        // Same-token updates that mint no new base Stalk (e.g. L2L / permissionless AL2L)
        // must preserve maturity rather than forcing mature deposits back into germination.
        bool preserveMaturity = cp.fromToken == cp.toToken && toBdv <= fromBdv;

        (convertState.grownStalk, toStem) = LibConvert.applyDirectConvertStalkModifiersAndDeposit(
            cp,
            toBdv,
            convertState.initialGrownStalk,
            convertState.grownStalk,
            grownStalkSlippage,
            deltaRainRoots,
            preserveMaturity
        );

        if (cp.freshBdv > 0) {
            LibConvert.depositFreshOutput(cp.account, cp.toToken, cp.freshAmount, cp.freshBdv);
        }

        fromAmount = cp.fromAmount;
        toAmount = cp.toAmount;

        emit Convert(
            cp.account,
            cp.fromToken,
            cp.toToken,
            cp.fromAmount,
            cp.toAmount + cp.freshAmount,
            fromBdv,
            toBdv + cp.freshBdv
        );
    }

    /**
     * @notice Separates output that the converted Deposits did not pay for.
     * @dev The Well converts at its current reserves, but BDV is measured at EMA reserves, which a
     * trade in the same transaction cannot move. A trade around the convert can therefore move new
     * capital into its output. Only output worth the converted tokens keeps their Grown Stalk and
     * maturity. The rest germinates like any new deposit.
     * @return carriedBdv The BDV of the output that keeps its maturity. `cp.toAmount` is set to its amount.
     */
    function _splitFreshOutput(
        LibConvert.ConvertParams memory cp,
        LibPipelineConvert.ConvertState memory state,
        uint256 toBdv
    ) private view returns (uint256 carriedBdv) {
        uint256 fromBdv = state.keptBdv;
        if (toBdv * 1000 <= fromBdv * (1000 + MAX_CARRIED_GAIN)) return toBdv;

        // LP may have gained BDV since it was deposited. That gain belongs to the Deposit.
        // If the Well cannot be valued, use the recorded BDV.
        uint256 limit = fromBdv;
        if (cp.fromToken != s.sys.bean) {
            (bool success, bytes memory data) = address(this).staticcall(
                abi.encodeCall(BDVFacet.wellBdv, (cp.fromToken, cp.fromAmount))
            );
            if (success) {
                limit = Math.max(
                    limit,
                    LibPipelineConvert.withoutMissing(abi.decode(data, (uint256)), state.missing)
                );
            }
            if (toBdv * 1000 <= limit * (1000 + MAX_CARRIED_GAIN)) return toBdv;
        }

        uint256 toAmount = cp.toAmount;
        (cp.toAmount, carriedBdv) = LibPipelineConvert.carriedOutput(toAmount, toBdv, limit);
        cp.freshAmount = toAmount - cp.toAmount;
        cp.freshBdv = toBdv - carriedBdv;
    }
}
