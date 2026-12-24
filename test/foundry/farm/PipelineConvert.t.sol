// SPDX-License-Identifier: MIT
pragma solidity >=0.6.0 <0.9.0;
pragma abicoder v2;

import {TestHelper, LibTransfer} from "test/foundry/utils/TestHelper.sol";
import {IMockFBeanstalk} from "contracts/interfaces/IMockFBeanstalk.sol";
import {MockPump} from "contracts/mocks/well/MockPump.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {MockToken} from "contracts/mocks/MockToken.sol";
import {GaugeId} from "contracts/beanstalk/storage/System.sol";
import {IBeanstalkWellFunction} from "contracts/interfaces/basin/IBeanstalkWellFunction.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LibConvert} from "contracts/libraries/Convert/LibConvert.sol";
import {LibBytes} from "contracts/libraries/LibBytes.sol";
import {LibClipboard} from "contracts/libraries/LibClipboard.sol";
import {LibRedundantMath256} from "contracts/libraries/Math/LibRedundantMath256.sol";
import {LibDeltaB} from "contracts/libraries/Oracle/LibDeltaB.sol";
import {SiloFacet} from "contracts/beanstalk/facets/silo/SiloFacet.sol";
import {PipelineConvertFacet} from "contracts/beanstalk/facets/silo/PipelineConvertFacet.sol";
import {AdvancedPipeCall} from "contracts/interfaces/IPipeline.sol";
import "forge-std/Test.sol";

contract MiscHelperContract {
    function returnLesser(uint256 a, uint256 b) public pure returns (uint256) {
        if (a < b) {
            return a;
        } else {
            return b;
        }
    }
}

/**
 * @title PipelineConvertTest
 * @notice Test pipeline convert.
 */
contract PipelineConvertTest is TestHelper {
    using LibRedundantMath256 for uint256;

    // Interfaces.
    PipelineConvertFacet pipelineConvert = PipelineConvertFacet(BEANSTALK);
    address beanEthWell = BEAN_ETH_WELL;
    address beanwstethWell = BEAN_WSTETH_WELL;
    MiscHelperContract miscHelper = new MiscHelperContract();

    // test accounts
    address[] farmers;

    uint256 constant MAX_UINT256 = type(uint256).max;
    uint256 constant BDV_TO_STALK = 1e10;
    address constant EXTRACT_VALUE_ADDRESS = 0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045;

    struct PipelineTestData {
        address inputWell;
        address outputWell;
        uint256 wellAmountOut;
        uint256 grownStalkForDeposit;
        uint256 bdvOfAmountOut;
        address inputWellEthToken;
        address outputWellEthToken;
        uint256 beforeInputWellCapacity;
        uint256 beforeOutputWellCapacity;
        uint256 beforeOverallCapacity;
        uint256 newBdv;
        int96 stem;
        uint256 amountOfDepositedLP;
        uint256 expectedOverallCapacityUsed;
    }

    struct BeanToBeanTestData {
        uint256 lpAmountBefore;
        int256 calculatedDeltaBAfter;
        uint256 lpAmountOut;
        uint256 lpAmountAfter;
        uint256 bdvOfDepositedLp;
        uint256 calculatedStalkPenalty;
        int96 calculatedStem;
        uint256 grownStalkForDeposit;
    }

    // Event defs

    event Convert(
        address indexed account,
        address fromToken,
        address toToken,
        uint256 fromAmount,
        uint256 toAmount,
        uint256 fromBdv,
        uint256 toBdv
    );

    event RemoveDeposits(
        address indexed account,
        address indexed token,
        int96[] stems,
        uint256[] amounts,
        uint256 amount,
        uint256[] bdvs
    );

    event AddDeposit(
        address indexed account,
        address indexed token,
        int96 stem,
        uint256 amount,
        uint256 bdv
    );

    function setUp() public virtual {
        initializeBeanstalkTestState(true, false);

        // initalize farmers.
        farmers.push(users[1]);
        farmers.push(users[2]);

        // add initial liquidity to bean eth well:
        // prank beanstalk deployer (can be anyone)
        vm.prank(users[0]);
        addLiquidityToWell(
            beanEthWell,
            10_000e6, // 10,000 bean,
            10 ether // 10 WETH
        );

        addLiquidityToWell(
            beanwstethWell,
            10_000e6, // 10,000 bean,
            10 ether // 10 WETH of wstETH
        );

        // mint 1000 beans to farmers (user 0 is the beanstalk deployer).
        mintTokensToUsers(farmers, BEAN, MAX_DEPOSIT_BOUND);

        deployExtraWells(true, true);

        addLiquidityToWell(
            BEAN_USDC_WELL,
            10_000e6, // 10,000 Beans
            10_000e6 // 10,000 USDC
        );

        addLiquidityToWell(
            BEAN_USDT_WELL,
            10_000e6, // 10,000 Beans
            10_000e6 // 10,000 USDT
        );
    }

    //////////// CONVERTS ////////////

    function testBasicConvertBeanToLP(uint256 amount) public {
        vm.pauseGasMetering();
        int96 stem;

        amount = bound(amount, 10e6, 5000e6);

        // manipulate well so we won't have a penalty applied
        setDeltaBforWell(int256(amount), beanEthWell, WETH);

        depositBeanAndPassGermination(amount, users[1]);

        // do the convert

        // Create arrays for stem and amount
        int96[] memory stems = new int96[](1);
        stems[0] = stem;

        AdvancedPipeCall[] memory beanToLPPipeCalls = createBeanToLPPipeCalls(
            amount,
            new AdvancedPipeCall[](0)
        );

        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;

        // get well amount out if we deposit amount of beans
        uint256 wellAmountOut = getWellAmountOutForAddingBeans(amount);

        uint256 grownStalkForDeposit = bs.grownStalkForDeposit(users[1], BEAN, stem);

        uint256 bdvOfAmountOut = bs.bdv(beanEthWell, wellAmountOut);
        if (bdvOfAmountOut < amount) {
            grownStalkForDeposit = (grownStalkForDeposit * bdvOfAmountOut) / amount;
        }

        vm.expectEmit(true, false, false, true);
        emit RemoveDeposits(users[1], BEAN, stems, amounts, amount, amounts);

        expectOutputDeposits(
            beanEthWell,
            amount,
            wellAmountOut,
            bdvOfAmountOut,
            grownStalkForDeposit,
            true
        );

        // verify convert
        vm.expectEmit(true, false, false, true);
        emit Convert(users[1], BEAN, beanEthWell, amount, wellAmountOut, amount, bdvOfAmountOut);

        vm.resumeGasMetering();
        vm.prank(users[1]); // do this as user 1
        pipelineConvert.pipelineConvert(
            BEAN, // input token
            stems, // stems
            amounts, // amount
            beanEthWell, // token out
            beanToLPPipeCalls // pipeData
        );
    }

    function testBasicConvertLPToBean(uint256 amount) public {
        vm.pauseGasMetering();

        // well is initalized with 10000 beans. cap add liquidity
        // to reasonable amounts.
        amount = bound(amount, 1e6, 10000e6);

        (int96 stem, uint256 lpAmountOut) = depositLPAndPassGermination(amount, beanEthWell);

        // Create arrays for stem and amount. Tried just passing in [stem] and it's like nope.
        int96[] memory stems = new int96[](1);
        stems[0] = stem;

        AdvancedPipeCall[] memory beanToLPPipeCalls = createLPToBeanPipeCalls(lpAmountOut);

        uint256[] memory amounts = new uint256[](1);
        amounts[0] = lpAmountOut;

        // todo: add events verification

        vm.resumeGasMetering();
        vm.prank(users[1]); // do this as user 1
        pipelineConvert.pipelineConvert(
            beanEthWell, // input token
            stems, // stems
            amounts, // amount
            BEAN, // token out
            beanToLPPipeCalls // pipeData
        );
    }

    function testPipelineWellRedemptionDoesNotConsumeConvertUpBonus() public {
        (int96 stem, uint256 lpAmount) = depositLPAndPassGermination(100e6, beanEthWell);
        setDeltaBforWell(-1_000e6, beanEthWell, WETH);
        vm.warp(block.timestamp + 15 minutes);
        bs.mockUpdateStalkPerBdvBonus(1e10);
        bs.mockUpdateBonusBdvCapacity(1_000e6);
        (uint256 bonus, uint256 capacityBefore) = bs
            .getConvertStalkPerBdvBonusAndRemainingCapacity();
        assertGt(bonus, 0);
        assertGt(capacityBefore, 0);
        assertGt(bs.grownStalkForDeposit(users[1], beanEthWell, stem), 0);

        int96[] memory stems = new int96[](1);
        uint256[] memory amounts = new uint256[](1);
        stems[0] = stem;
        amounts[0] = lpAmount;
        AdvancedPipeCall[] memory calls = createLPToBeanPipeCalls(lpAmount);
        uint256 pintoIndex = address(IWell(beanEthWell).tokens()[0]) == BEAN ? 0 : 1;
        uint256 pintoReserveBefore = IWell(beanEthWell).getReserves()[pintoIndex];

        vm.prank(users[1]);
        (, , uint256 pintoOut, , ) = pipelineConvert.pipelineConvert(
            beanEthWell,
            stems,
            amounts,
            BEAN,
            calls
        );
        assertGt(pintoOut, 0);
        assertLt(IWell(beanEthWell).getReserves()[pintoIndex], pintoReserveBefore);
        (, uint256 capacityAfter) = bs.getConvertStalkPerBdvBonusAndRemainingCapacity();
        assertEq(capacityAfter, capacityBefore);
    }

    function testConvertLPToLP(uint256 amount, uint256 inputIndex, uint256 outputIndex) public {
        vm.pauseGasMetering();

        // well is initalized with 10000 beans. cap add liquidity
        // to reasonable amounts.
        amount = bound(amount, 10e6, 5000e6);

        inputIndex = bound(inputIndex, 0, 1); // update to 0-3 when more wells supported/whitelisted
        outputIndex = bound(outputIndex, 0, 1); // update to 0-3 when more wells supported/whitelisted

        if (inputIndex == outputIndex) {
            return; // skip converting between same wells for now, but could setup later
        }

        address[] memory convertWells = new address[](4);
        convertWells[0] = BEAN_ETH_WELL;
        convertWells[1] = BEAN_WSTETH_WELL;
        convertWells[2] = BEAN_USDC_WELL;
        convertWells[3] = BEAN_USDT_WELL;

        address[] memory convertTokens = new address[](4);
        convertTokens[0] = WETH;
        convertTokens[1] = WSTETH;
        convertTokens[2] = USDC;
        convertTokens[3] = USDT;

        PipelineTestData memory pd;
        pd.inputWell = convertWells[inputIndex];
        pd.outputWell = convertWells[outputIndex];

        pd.inputWellEthToken = convertTokens[inputIndex];
        pd.outputWellEthToken = convertTokens[outputIndex];

        // update pumps
        updateMockPumpUsingWellReserves(pd.inputWell);
        updateMockPumpUsingWellReserves(pd.outputWell);

        (pd.stem, pd.amountOfDepositedLP) = depositLPAndPassGermination(amount, pd.inputWell);

        // store convert capacities for later comparison
        pd.beforeInputWellCapacity = bs.getWellConvertCapacity(pd.inputWell);
        pd.beforeOutputWellCapacity = bs.getWellConvertCapacity(pd.outputWell);
        pd.beforeOverallCapacity = bs.getOverallConvertCapacity();

        uint256 bdvOfDepositedLp = bs.bdv(pd.inputWell, pd.amountOfDepositedLP);
        uint256[] memory bdvAmountsDeposited = new uint256[](1);
        bdvAmountsDeposited[0] = bdvOfDepositedLp;

        // modify deltaB's so that the user already owns LP token, and then perfectly even deltaB's are setup
        setDeltaBforWell(-int256(amount), pd.inputWell, pd.inputWellEthToken);
        // return;

        setDeltaBforWell(int256(amount), pd.outputWell, pd.outputWellEthToken);

        int96[] memory stems = new int96[](1);
        stems[0] = pd.stem;

        AdvancedPipeCall[] memory lpToLPPipeCalls = createLPToLPPipeCalls(
            pd.amountOfDepositedLP,
            pd.inputWell,
            pd.outputWell
        );

        uint256[] memory amounts = new uint256[](1);
        amounts[0] = pd.amountOfDepositedLP;

        pd.wellAmountOut = getWellAmountOutFromLPtoLP(
            pd.amountOfDepositedLP,
            pd.inputWell,
            pd.outputWell
        );

        pd.grownStalkForDeposit = bs.grownStalkForDeposit(users[1], pd.inputWell, pd.stem);
        pd.bdvOfAmountOut = bs.bdv(pd.outputWell, pd.wellAmountOut);

        IMockFBeanstalk.DeltaBStorage memory dbs;

        // Only the change counts, so `before` stays 0.
        (dbs.afterInputTokenSpotDeltaB, dbs.afterOutputTokenSpotDeltaB) = _changeInDeltaB(
            pd.inputWell,
            pd.outputWell,
            pd.amountOfDepositedLP
        );
        dbs.cappedOverallDeltaB = bs.overallCurrentDeltaB();
        dbs.shadowOverallDeltaB = dbs.afterInputTokenSpotDeltaB + dbs.afterOutputTokenSpotDeltaB; // update and for scaled deltaB

        pd.newBdv = bs.bdv(pd.outputWell, pd.wellAmountOut);

        uint256 stalkPenalty;
        (stalkPenalty, pd.expectedOverallCapacityUsed, , ) = bs.calculateStalkPenalty(
            dbs,
            pd.newBdv,
            LibConvert.abs(bs.overallCappedDeltaB()), // overall convert capacity
            pd.inputWell,
            pd.outputWell,
            pd.amountOfDepositedLP
        );

        // A fee-bearing round trip may reduce BDV. Pipeline scales grown Stalk
        // for that loss before the separate price/capacity penalty; model both.
        if (pd.newBdv < bdvOfDepositedLp) {
            pd.grownStalkForDeposit = (pd.grownStalkForDeposit * pd.newBdv) / bdvOfDepositedLp;
        }
        vm.expectEmit(true, false, false, true);
        emit RemoveDeposits(
            users[1],
            pd.inputWell,
            stems,
            amounts,
            pd.amountOfDepositedLP,
            bdvAmountsDeposited
        );

        // The getter finds the LP received from its BDV, so the stem can be off by the rounding of that.
        pd.stem = expectOutputDeposits(
            pd.outputWell,
            bdvOfDepositedLp,
            pd.wellAmountOut,
            pd.bdvOfAmountOut,
            (pd.grownStalkForDeposit * (pd.newBdv - stalkPenalty)) / pd.newBdv,
            false
        );

        // verify convert
        vm.expectEmit(true, false, false, true);
        emit Convert(
            users[1],
            pd.inputWell,
            pd.outputWell,
            pd.amountOfDepositedLP,
            pd.wellAmountOut,
            bdvAmountsDeposited[0],
            pd.bdvOfAmountOut
        );

        vm.resumeGasMetering();
        vm.prank(users[1]);

        (int96 toStem, , , , ) = pipelineConvert.pipelineConvert(
            pd.inputWell, // input token
            stems, // stems
            amounts, // amount
            pd.outputWell, // token out
            lpToLPPipeCalls // pipeData
        );
        assertApproxEqAbs(toStem, pd.stem, 1, "stem");
        assertEq(bs.balanceOfDepositedBdv(users[1], pd.outputWell), pd.bdvOfAmountOut);

        // This getter is REMAINING capacity, not capacity used. Burning fees
        // changes the post-convert capped reserve path; subtract modeled usage
        // from that actual limit rather than assuming the two Wells cancel.
        uint256 afterLimit = LibConvert.abs(bs.overallCappedDeltaB());
        uint256 expectedRemaining = afterLimit > pd.expectedOverallCapacityUsed
            ? afterLimit - pd.expectedOverallCapacityUsed
            : 0;
        assertApproxEqAbs(bs.getOverallConvertCapacity(), expectedRemaining, 1);
        if (!usePintoFeeWell()) assertLe(expectedRemaining, 1);
        assertEq(pd.beforeOverallCapacity, 0);
        // Per-well capacities were used
        assertGt(bs.getWellConvertCapacity(pd.inputWell), pd.beforeInputWellCapacity);
        assertGt(bs.getWellConvertCapacity(pd.outputWell), pd.beforeOutputWellCapacity);
    }

    /// @dev How far the calls of {createLPToLPPipeCalls} move the deltaB of each Well.
    function _changeInDeltaB(
        address inputWell,
        address outputWell,
        uint256 lp
    ) private returns (int256 inputChange, int256 outputChange) {
        (uint256 inputBeans, uint256 inputSupply) = _beansAndCurveSupply(inputWell);
        (uint256 outputBeans, uint256 outputSupply) = _beansAndCurveSupply(outputWell);
        uint256 snapshot = vm.snapshot();
        uint256[] memory amounts = new uint256[](2);
        vm.startPrank(BEANSTALK);
        amounts[0] = IWell(inputWell).removeLiquidityOneToken(
            lp,
            IERC20(BEAN),
            0,
            BEANSTALK,
            type(uint256).max
        );
        IERC20(BEAN).approve(outputWell, amounts[0]);
        IWell(outputWell).addLiquidity(amounts, 0, BEANSTALK, type(uint256).max);
        vm.stopPrank();
        (uint256 beans, uint256 supply) = _beansAndCurveSupply(inputWell);
        inputChange = int256(inputBeans) - int256((beans * inputSupply) / supply);
        (beans, supply) = _beansAndCurveSupply(outputWell);
        outputChange = int256(outputBeans) - int256((beans * outputSupply) / supply);
        vm.revertTo(snapshot);
    }

    function _beansAndCurveSupply(address well) private view returns (uint256, uint256) {
        uint256[] memory reserves = IWell(well).getReserves();
        Call memory f = IWell(well).wellFunction();
        return (
            reserves[bs.getBeanIndex(IWell(well).tokens())],
            IBeanstalkWellFunction(f.target).calcLpTokenSupply(reserves, f.data)
        );
    }

    function expectOutputDeposits(
        address outputToken,
        uint256 inputBdv,
        uint256 outputAmount,
        uint256 outputBdv,
        uint256 grownStalk,
        bool exact
    ) private returns (int96 outputStem) {
        uint256 carriedAmount = outputAmount;
        uint256 carriedBdv = outputBdv;
        if (outputBdv > inputBdv) {
            carriedAmount = (outputAmount * inputBdv) / outputBdv;
            carriedBdv = (outputBdv * carriedAmount) / outputAmount;
            if (carriedBdv == 0) carriedAmount = 0;
        }
        if (carriedAmount > 0) {
            (outputStem, ) = bs.calculateStemForTokenFromGrownStalk(
                outputToken,
                grownStalk,
                carriedBdv
            );
            vm.expectEmit(true, false, false, exact);
            emit AddDeposit(users[1], outputToken, outputStem, carriedAmount, carriedBdv);
        }
        if (carriedAmount < outputAmount) {
            int96 currentStem = bs.stemTipForToken(outputToken);
            vm.expectEmit(true, false, false, true);
            emit AddDeposit(
                users[1],
                outputToken,
                currentStem,
                outputAmount - carriedAmount,
                outputBdv - carriedBdv
            );
        }
    }

    function testConvertDewhitelistedLPToLP(
        uint256 amount,
        uint256 inputIndex,
        uint256 outputIndex,
        uint256 dewhitelistTarget
    ) public {
        vm.pauseGasMetering();

        // well is initalized with 10000 beans. cap add liquidity
        // to reasonable amounts.
        amount = bound(amount, 10e6, 5000e6);

        inputIndex = bound(inputIndex, 0, 1); // update to 0-3 when more wells supported/whitelisted
        outputIndex = bound(outputIndex, 0, 1); // update to 0-3 when more wells supported/whitelisted
        dewhitelistTarget = bound(dewhitelistTarget, 0, 1); // 0 = dewhitelist input, 1 = dewhitelist output

        if (inputIndex == outputIndex) {
            return; // skip converting between same wells for now, but could setup later
        }

        address[] memory convertWells = new address[](4);
        convertWells[0] = BEAN_ETH_WELL;
        convertWells[1] = BEAN_WSTETH_WELL;
        convertWells[2] = BEAN_USDC_WELL;
        convertWells[3] = BEAN_USDT_WELL;

        address[] memory convertTokens = new address[](4);
        convertTokens[0] = WETH;
        convertTokens[1] = WSTETH;
        convertTokens[2] = USDC;
        convertTokens[3] = USDT;

        PipelineTestData memory pd;
        pd.inputWell = convertWells[inputIndex];
        pd.outputWell = convertWells[outputIndex];

        pd.inputWellEthToken = convertTokens[inputIndex];
        pd.outputWellEthToken = convertTokens[outputIndex];

        // update pumps
        updateMockPumpUsingWellReserves(pd.inputWell);
        updateMockPumpUsingWellReserves(pd.outputWell);

        (pd.stem, pd.amountOfDepositedLP) = depositLPAndPassGermination(amount, pd.inputWell);

        // modify deltaB's so that the user already owns LP token, and then perfectly even deltaB's are setup
        setDeltaBforWell(-int256(amount), pd.inputWell, pd.inputWellEthToken);
        setDeltaBforWell(int256(amount), pd.outputWell, pd.outputWellEthToken);

        // Dewhitelist the target well (input or output based on dewhitelistTarget)
        address wellToDewhitelist = dewhitelistTarget == 0 ? pd.inputWell : pd.outputWell;

        vm.prank(BEANSTALK);
        bs.dewhitelistToken(wellToDewhitelist);

        int96[] memory stems = new int96[](1);
        stems[0] = pd.stem;

        AdvancedPipeCall[] memory lpToLPPipeCalls = createLPToLPPipeCalls(
            pd.amountOfDepositedLP,
            pd.inputWell,
            pd.outputWell
        );

        uint256[] memory amounts = new uint256[](1);
        amounts[0] = pd.amountOfDepositedLP;

        vm.resumeGasMetering();

        if (dewhitelistTarget != 0) {
            // Output well is dewhitelisted - should revert when trying to convert from it
            vm.expectRevert("Convert: Output token must be Bean or a well");
        }
        // else

        vm.prank(users[1]);
        pipelineConvert.pipelineConvert(
            pd.inputWell, // input token
            stems, // stems
            amounts, // amount
            pd.outputWell, // token out
            lpToLPPipeCalls // pipeData
        );
    }

    /**
     * @notice Pipeline Convert out of a retired (dewhitelisted) Well must still
     * measure its scaled post-convert spot deltaB so against-peg exits are penalized just
     * like exits from a currently whitelisted Well.
     */
    function testRetiredWellExitAgainstPegIsPenalized() public {
        uint256 snapshot = vm.snapshot();
        (uint256 whitelistedBefore, uint256 whitelistedAfter, ) = exitWellAbovePeg(false);
        assertGt(whitelistedBefore, 0, "control: no grown stalk to lose");
        assertLt(
            whitelistedAfter,
            (whitelistedBefore * 3) / 4,
            "control: whitelisted exit against peg was not penalised"
        );

        vm.revertTo(snapshot);
        (uint256 retiredBefore, uint256 retiredAfter, uint256 beansRemoved) = exitWellAbovePeg(
            true
        );
        assertGt(beansRemoved, 0, "no Beans removed from the retired Well");
        assertGt(retiredBefore, 0, "no grown stalk to lose");
        assertLt(
            retiredAfter,
            (retiredBefore * 3) / 4,
            "retired exit against peg must be penalised"
        );
        assertApproxEqRel(
            retiredAfter,
            whitelistedAfter,
            0.0001e18,
            "retired exit against peg should match whitelisted penalty"
        );
    }

    /**
     * @notice Regression: leaving `afterInputTokenSpotDeltaB == 0` for a retired Well
     * caused `calculateTowardsPeg(before, 0)` to pretend a single small exit moved the entire Well
     * to peg, exhausting its per-Well convert capacity and penalizing a second honest toward-peg
     * exit in the same block. With post-convert spot deltaB properly scaled, both honest exits
     * keep their Grown Stalk.
     */
    function testRetiredWellTwoHonestExitsSameBlockNoPhantomExhaustion() public {
        (int96 stem, uint256 lpAmount) = depositLPAndPassGermination(1000e6, beanEthWell);
        // Move the Well well below peg so two partial exits both stay below peg.
        setDeltaBforWell(-4000e6, beanEthWell, WETH);
        updateMockPumpUsingWellReserves(beanEthWell);
        assertLt(bs.poolCurrentDeltaB(beanEthWell), 0, "Well is not below peg");

        // Retire the Well.
        vm.prank(BEANSTALK);
        bs.dewhitelistToken(beanEthWell);

        uint256 lpChunk = lpAmount / 4;
        uint256 totalGrownStalk = bs.grownStalkForDeposit(users[1], beanEthWell, stem);
        (, uint256 totalBdv) = bs.getDeposit(users[1], beanEthWell, stem);
        uint256 chunkGrownStalk = (totalGrownStalk * lpChunk) / lpAmount;
        uint256 chunkFromBdv = (totalBdv * lpChunk) / lpAmount;

        // First honest toward-peg exit in this block.
        (int96 outStem1, ) = lpToBeanDoConvert(lpChunk, stem, users[1]);
        (, uint256 toBdv1) = bs.getDeposit(users[1], BEAN, outStem1);
        uint256 expected1 = toBdv1 < chunkFromBdv
            ? (chunkGrownStalk * toBdv1) / chunkFromBdv
            : chunkGrownStalk;
        uint256 after1 = bs.grownStalkForDeposit(users[1], BEAN, outStem1);
        assertApproxEqRel(after1, expected1, 0.001e18, "first honest retired exit penalised");

        // Well must still be below peg, and per-Well capacity must NOT be fully exhausted.
        assertLt(
            bs.calculateDeltaBFromReserves(beanEthWell, IWell(beanEthWell).getReserves(), 0),
            0,
            "Well should still be below peg"
        );
        assertGt(
            bs.getWellConvertCapacity(beanEthWell),
            0,
            "first partial exit should not exhaust retired Well capacity"
        );

        // Second honest toward-peg exit in the SAME block.
        uint256 gsBefore2 = bs.grownStalkForDeposit(users[1], BEAN, outStem1);
        (int96 outStem2, ) = lpToBeanDoConvert(lpChunk, stem, users[1]);
        (, uint256 toBdv2) = bs.getDeposit(users[1], BEAN, outStem2);
        // If both landed on the same stem, subtract the first deposit's grown stalk.
        uint256 after2 = outStem2 == outStem1
            ? bs.grownStalkForDeposit(users[1], BEAN, outStem2) - gsBefore2
            : bs.grownStalkForDeposit(users[1], BEAN, outStem2);
        uint256 bdv2 = outStem2 == outStem1 ? toBdv2 - toBdv1 : toBdv2;
        uint256 expected2 = bdv2 < chunkFromBdv
            ? (chunkGrownStalk * bdv2) / chunkFromBdv
            : chunkGrownStalk;
        assertApproxEqRel(
            after2,
            expected2,
            0.001e18,
            "second honest retired exit in same block must not be penalised"
        );
    }

    /**
     * @notice Regression: draining a retired Well's live Bean reserve below
     * `WELL_MINIMUM_BEAN_BALANCE` (10 Pinto) while LP supply remains nonzero must NOT be treated
     * as synthetic `deltaB == 0` peg. The penalty follows from the LP converted and the capped reserves, so
     * it is the same whether or not a spot deltaB can be read. This Well is above peg: all Grown Stalk is
     * lost. Direct Silo withdrawal still succeeds.
     */
    function testRetiredWellDrainBelowMinimumBeanReserveLosesGrownStalkAndWithdrawSucceeds()
        public
    {
        // Deposit LP for users[1] so users[1] holds a large fraction of the Well's LP supply while
        // existing Well LP keeps totalSupply > 0 after users[1]'s convert.
        (int96 stem, uint256 lpAmount) = depositLPAndPassGermination(4000e6, beanEthWell);
        uint256 totalLp = IERC20(beanEthWell).totalSupply();
        assertGt(totalLp, lpAmount, "other LP holders must keep totalSupply > 0");

        // Snapshot capped reserves well above the 10 Pinto floor so the capped-reserve simulation
        // succeeds independently of the live post-convert reserve floor.
        setDeltaBforWell(500e6, beanEthWell, WETH);
        updateMockPumpUsingWellReserves(beanEthWell);

        // Swap WETH for Beans on the Well so live Bean reserve drops to ~12 Pinto (above the 10
        // Pinto floor, strongly above peg -> positive deltaB), while LP supply stays unchanged and
        // removing users[1]'s LP as Beans drains live Bean reserve below 10 Pinto with LP > 0.
        {
            uint256 liveBeansBefore = 12e6;
            uint256 swapBeansOut = IWell(beanEthWell).getReserves()[0] - liveBeansBefore;
            uint256 wethNeeded = IWell(beanEthWell).getSwapIn(
                IERC20(WETH),
                IERC20(BEAN),
                swapBeansOut
            );
            MockToken(WETH).mint(address(this), wethNeeded);
            IERC20(WETH).approve(beanEthWell, wethNeeded);
            IWell(beanEthWell).swapTo(
                IERC20(WETH),
                IERC20(BEAN),
                wethNeeded,
                swapBeansOut,
                address(this),
                type(uint256).max
            );
            uint256 liveReserveAfterSwap = IWell(beanEthWell).getReserves()[0];
            assertGt(
                liveReserveAfterSwap,
                10e6,
                "live Bean reserve must remain above WELL_MINIMUM_BEAN_BALANCE before convert"
            );
            assertLe(liveReserveAfterSwap, liveBeansBefore);
            uint256 beansRemoved = IWell(beanEthWell).getRemoveLiquidityOneTokenOut(
                lpAmount,
                IERC20(BEAN)
            );
            assertGt(beansRemoved, 0, "expected nonzero Bean removal");
            assertLt(
                liveReserveAfterSwap - beansRemoved,
                10e6,
                "post-convert Bean reserve must fall below WELL_MINIMUM_BEAN_BALANCE (10 Pinto)"
            );
        }
        assertGt(bs.poolCurrentDeltaB(beanEthWell), 0, "pre-convert spot deltaB must be positive");

        // Retire the Well.
        vm.prank(BEANSTALK);
        bs.dewhitelistToken(beanEthWell);

        // 1) Post-convert Bean reserve < 10 Pinto with nonzero LP supply.
        int96[] memory stems = new int96[](1);
        stems[0] = stem;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = lpAmount;
        AdvancedPipeCall[] memory pipeCalls = createLPToBeanPipeCalls(lpAmount);
        assertGt(bs.grownStalkForDeposit(users[1], beanEthWell, stem), 0);

        uint256 snap = vm.snapshot();
        _assertConvertLosesAllGrownStalk(stems, amounts, pipeCalls);
        vm.revertTo(snap);

        // 2) Pre-convert Bean reserve < 10 Pinto.
        snap = vm.snapshot();
        uint256 extraWeth = IWell(beanEthWell).getSwapIn(IERC20(WETH), IERC20(BEAN), 5e6);
        MockToken(WETH).mint(address(this), extraWeth);
        IERC20(WETH).approve(beanEthWell, extraWeth);
        IWell(beanEthWell).swapTo(
            IERC20(WETH),
            IERC20(BEAN),
            extraWeth,
            5e6,
            address(this),
            type(uint256).max
        );
        assertLt(
            IWell(beanEthWell).getReserves()[0],
            10e6,
            "pre-convert Bean reserve must be below 10 Pinto"
        );
        _assertConvertLosesAllGrownStalk(stems, amounts, pipeCalls);
        vm.revertTo(snap);

        // 3) Direct Silo withdrawal of the retired Well LP still succeeds cleanly.
        uint256 lpBalBefore = IERC20(beanEthWell).balanceOf(users[1]);
        vm.prank(users[1]);
        bs.withdrawDeposit(beanEthWell, stem, lpAmount, 0);
        assertEq(
            IERC20(beanEthWell).balanceOf(users[1]) - lpBalBefore,
            lpAmount,
            "direct Silo withdrawal from retired Well must still succeed"
        );
    }

    function _assertConvertLosesAllGrownStalk(
        int96[] memory stems,
        uint256[] memory amounts,
        AdvancedPipeCall[] memory pipeCalls
    ) private {
        vm.prank(users[1]);
        (int96 toStem, , , , ) = pipelineConvert.pipelineConvert(
            beanEthWell,
            stems,
            amounts,
            BEAN,
            pipeCalls
        );
        assertEq(bs.grownStalkForDeposit(users[1], BEAN, toStem), 0, "kept Grown Stalk");
    }

    /**
     * @dev Deposits Bean:ETH LP, moves the Well above peg, optionally retires it, then
     * converts the whole deposit to Bean by removing liquidity as Bean. `grownStalkBefore`
     * is the Grown Stalk the output would keep with no penalty (after BDV scaling).
     */
    function exitWellAbovePeg(
        bool retire
    ) private returns (uint256 grownStalkBefore, uint256 grownStalkAfter, uint256 beansRemoved) {
        (int96 stem, uint256 lpAmount) = depositLPAndPassGermination(1000e6, beanEthWell);
        setDeltaBforWell(500e6, beanEthWell, WETH);
        updateMockPumpUsingWellReserves(beanEthWell);
        // The Well is above peg, so removing Beans from it moves it further from peg.
        assertGt(bs.poolCurrentDeltaB(beanEthWell), 0, "Well is not above peg");

        if (retire) {
            vm.prank(BEANSTALK);
            bs.dewhitelistToken(beanEthWell);
        }

        grownStalkBefore = bs.grownStalkForDeposit(users[1], beanEthWell, stem);
        (, uint256 fromBdv) = bs.getDeposit(users[1], beanEthWell, stem);
        uint256 beanReserveBefore = IWell(beanEthWell).getReserves()[0];

        (int96 outputStem, ) = lpToBeanDoConvert(lpAmount, stem, users[1]);
        // Grown Stalk is scaled down when the output is worth less BDV than the input.
        (, uint256 toBdv) = bs.getDeposit(users[1], BEAN, outputStem);
        if (toBdv < fromBdv) grownStalkBefore = (grownStalkBefore * toBdv) / fromBdv;

        beansRemoved = beanReserveBefore - IWell(beanEthWell).getReserves()[0];
        grownStalkAfter = bs.grownStalkForDeposit(users[1], BEAN, outputStem);
    }

    function testBeanToLPUsingRemainingConvertCapacity(uint256 amount, uint256 tradeAmount) public {
        vm.pauseGasMetering();

        amount = bound(amount, 10e6, 5000e6);

        tradeAmount = bound(tradeAmount, 10e6, 5000e6);

        // apply a known deltaB to the well
        setDeltaBforWell(5000e6, beanEthWell, WETH);

        int96 stem = depositBeanAndPassGermination(amount, users[1]);
        int96 secondUserStem = depositBeanAndPassGermination(tradeAmount, users[2]);
        growStalk();

        uint256 beforeCapacity = bs.getWellConvertCapacity(beanEthWell);

        // user[2] does convert
        beanToLPDoConvert(tradeAmount, secondUserStem, users[2]);

        // log convert capacity for well remaining after
        uint256 afterCapacity = bs.getWellConvertCapacity(beanEthWell);

        assertLt(afterCapacity, beforeCapacity);

        // do the convert

        // Create arrays for stem and amount
        int96[] memory stems = new int96[](1);
        stems[0] = stem;

        AdvancedPipeCall[] memory beanToLPPipeCalls = createBeanToLPPipeCallsUsingConvertCapacity(
            amount
        );

        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;

        // get well amount out if we deposit amount of beans
        getWellAmountOutForAddingBeans(amount);

        vm.resumeGasMetering();
        vm.prank(users[1]); // do this as user 1
        pipelineConvert.pipelineConvert(
            BEAN, // input token
            stems, // stems
            amounts, // amount
            beanEthWell, // token out
            beanToLPPipeCalls // pipeData
        );
    }

    function testUpdatingOverallDeltaB(uint256 amount, uint256 wellIndex, uint256 both) public {
        amount = bound(amount, 1e6, 5000e6);
        wellIndex = bound(wellIndex, 0, 1);
        both = bound(both, 0, 1);

        address[] memory convertWells = new address[](2);
        convertWells[0] = BEAN_ETH_WELL;
        convertWells[1] = BEAN_WSTETH_WELL;

        int256 calculatedNewDeltaB;

        if (both == 0) {
            (calculatedNewDeltaB, ) = calculateDeltaBForWellAfterAddingBean(
                amount,
                convertWells[wellIndex]
            );
            depositLPAndPassGermination(amount, convertWells[wellIndex]);
        } else {
            (int256 firstWellDeltaB, ) = calculateDeltaBForWellAfterAddingBean(
                amount,
                convertWells[0]
            );
            (int256 secondWellDeltaB, ) = calculateDeltaBForWellAfterAddingBean(
                amount,
                convertWells[1]
            );
            calculatedNewDeltaB = firstWellDeltaB + secondWellDeltaB;

            depositLPAndPassGermination(amount, convertWells[0]);
            depositLPAndPassGermination(amount, convertWells[1]);
        }
        mineBlockAndUpdatePumps();

        int256 afterOverallDeltaB = bs.overallCurrentDeltaB();
        assertLt(afterOverallDeltaB, 0);

        assertEq(afterOverallDeltaB, calculatedNewDeltaB);
    }

    function testDeltaBChangeBeanToLP(uint256 amount) public {
        amount = bound(amount, 1e6, 5000e6);
        int256 beforeDeltaB = bs.poolCurrentDeltaB(beanEthWell);
        (int256 calculatedNewDeltaB, ) = calculateDeltaBForWellAfterAddingBean(amount, beanEthWell);

        doBasicBeanToLP(amount, users[1]);

        int256 afterDeltaB = bs.poolCurrentDeltaB(beanEthWell);
        assertTrue(afterDeltaB < beforeDeltaB);
        assertEq(afterDeltaB, calculatedNewDeltaB);
    }

    function testTotalStalkAmountDidNotIncrease(uint256 amount) public {
        amount = bound(amount, 1e6, 5000e6);

        (uint256 beforeTotalStalk, , , ) = setupStalkTests(amount);

        uint256 afterTotalStalk = bs.totalStalk();
        assertLt(afterTotalStalk, beforeTotalStalk);
    }

    function testUserStalkAmountDidNotIncrease(uint256 amount) public {
        amount = bound(amount, 1e6, 5000e6);

        (, uint256 beforeUserStalk, , ) = setupStalkTests(amount);

        uint256 afterUserStalk = bs.balanceOfStalk(users[1]);
        assertLt(afterUserStalk, beforeUserStalk);
    }

    function testUserBDVDidNotIncrease(uint256 amount) public {
        amount = bound(amount, 1e6, 5000e6);

        (, , uint256 beforeUserDeposit, ) = setupStalkTests(amount);

        uint256 afterUserDeposit = bs.balanceOfDepositedBdv(users[1], BEAN);
        assertLt(afterUserDeposit, beforeUserDeposit);
    }

    function testConvertAgainstPegAndLoseStalk(uint256 amount) public {
        amount = bound(amount, 10e6, 5000e6);

        (, , , uint256 grownStalkBefore) = setupStalkTests(amount);

        uint256 grownStalkAfter = bs.balanceOfGrownStalk(users[1], beanEthWell);

        assertEq(grownStalkAfter, 0); // all grown stalk was lost
        assertGt(grownStalkBefore, 0);
    }

    function testConvertWithPegAndKeepStalk(uint256 amount) public {
        amount = bound(amount, 10e6, 100e6);

        setDeltaBforWell(int256(amount), beanEthWell, WETH);

        int96 stem = depositBeanAndPassGermination(amount, users[1]);

        // get bdv of amount
        (, uint256 oldBdv) = bs.getDeposit(users[1], BEAN, stem);

        uint256 grownStalkBefore = bs.balanceOfGrownStalk(users[1], BEAN);

        (uint256 downConvertPenaltyRatio, ) = abi.decode(
            bs.getGaugeValue(GaugeId.CONVERT_DOWN_PENALTY),
            (uint256, uint256)
        );
        assertEq(downConvertPenaltyRatio, 0, "no penalty when P > Q");

        beanToLPDoConvert(amount, stem, users[1]);

        uint256 balanceOfStalk = bs.balanceOfStalk(users[1]);
        uint256 balanceOfGerminatingStalk = bs.balanceOfGerminatingStalk(users[1]);

        // get balance of deposited bdv for this user
        uint256 newBdv = bs.balanceOfDepositedBdv(users[1], beanEthWell); // convert to stalk amount

        // calculate grown stalk haircut as a result of fewer BDV deposited
        uint256 calculatedNewStalk = (newBdv * BDV_TO_STALK) +
            ((grownStalkBefore * newBdv) / oldBdv);

        assertEq(
            balanceOfStalk + balanceOfGerminatingStalk,
            calculatedNewStalk,
            "stalk beyond the convert down penalty was lost"
        );
    }

    function testConvertWithPegAndOnlyDownConvertStalkLoss(uint256 amount) public {
        amount = bound(amount, 10e6, 100e6);

        setDeltaBforWell(int256(amount), beanEthWell, WETH);

        int96 stem = depositBeanAndPassGermination(amount, users[1]);

        // get bdv of amount
        (, uint256 oldBdv) = bs.getDeposit(users[1], BEAN, stem);

        uint256 grownStalkBefore = bs.balanceOfGrownStalk(users[1], BEAN);

        (uint256 downConvertPenaltyRatio, ) = abi.decode(
            bs.getGaugeValue(GaugeId.CONVERT_DOWN_PENALTY),
            (uint256, uint256)
        );

        beanToLPDoConvert(amount, stem, users[1]);

        uint256 balanceOfStalk = bs.balanceOfStalk(users[1]);
        uint256 balanceOfGerminatingStalk = bs.balanceOfGerminatingStalk(users[1]);

        // get balance of deposited bdv for this user
        uint256 newBdv = bs.balanceOfDepositedBdv(users[1], beanEthWell); // convert to stalk amount

        // calculate grown stalk haircut as a result of fewer BDV deposited
        uint256 calculatedNewStalk = (newBdv * BDV_TO_STALK) +
            ((grownStalkBefore * newBdv * (1e18 - downConvertPenaltyRatio)) / oldBdv / 1e18);

        assertEq(
            balanceOfStalk + balanceOfGerminatingStalk,
            calculatedNewStalk,
            "stalk beyond the convert down penalty was lost"
        );
    }

    function testPipelineConvertWithStalkSlippage(uint256 amount) public {
        amount = bound(amount, 10e6, 100e6);

        setDeltaBforWell(int256(amount), beanEthWell, WETH);

        int96 stem = depositBeanAndPassGermination(amount, users[1]);

        // verify revert when grown stalk slippage is 0
        uint256 snapshot = vm.snapshot();
        vm.expectRevert("Convert: Stalk slippage");
        beanToLPDoConvertWithStalkSlippage(amount, stem, users[1], 0);
        vm.revertTo(snapshot);

        // verify no revert when grown stalk slippage is 100%
        beanToLPDoConvertWithStalkSlippage(amount, stem, users[1], 1e18);

        vm.revertTo(snapshot);

        // verify no revert when grown stalk slippage is 1%
        beanToLPDoConvertWithStalkSlippage(amount, stem, users[1], 0.01e18);

        vm.revertTo(snapshot);

        // verify revert when grown stalk slippage is <0.01%
        vm.expectRevert("Convert: Stalk slippage");
        beanToLPDoConvertWithStalkSlippage(amount, stem, users[1], 0.0001e18);
    }

    function testFlashloanManipulationLoseGrownStalkBecauseZeroConvertCapacity(
        uint256 amount,
        uint256 ethAmount
    ) public {
        amount = bound(amount, 10e6, 5000e6);

        // the main idea is that we start at deltaB of zero, so converts should not be possible
        // we add eth to the well to push it over peg, then we convert our beans back down to lp
        // then we pull our initial eth back out and we converted when we shouldn't have been able to (if we do in one tx)

        // setup initial bean deposit
        int96 stem = depositBeanAndPassGermination(amount, users[1]);

        // mint user eth
        ethAmount = bound(ethAmount, 10e18, 500e18);
        MockToken(WETH).mint(users[1], ethAmount);

        vm.prank(users[1]);
        MockToken(WETH).approve(beanEthWell, ethAmount);

        // add liquidity to well
        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = 0;
        tokenAmountsIn[1] = ethAmount;

        vm.prank(users[1]);
        IWell(beanEthWell).addLiquidity(tokenAmountsIn, 0, users[1], type(uint256).max);

        uint256 grownStalkBefore = bs.balanceOfGrownStalk(users[1], BEAN);

        // convert beans to lp
        beanToLPDoConvert(amount, stem, users[1]);

        // it should be that we lost our grown stalk from this convert

        uint256 grownStalkAfter = bs.balanceOfGrownStalk(users[1], beanEthWell);

        assertTrue(grownStalkAfter == 0); // all grown stalk was lost
        assertTrue(grownStalkBefore > 0);
    }

    /**
     * @notice the main idea is that we start some positive deltaB, so a limited amount of converts are possible (1.2 eth worth)
     * User One does a convert down, and that uses up convert power for this block
     * someone adds more eth to the well, which means we're back too far over peg
     * then User Two tries to do a convert down, but at that point the convert power has been used up, so they lose their grown stalk
     * double convert uses up convert power so we should be left at no grown stalk after second convert
     * (but still have grown stalk after first convert)
     */
    function testFlashloanManipulationLoseGrownStalkBecauseDoubleConvert(uint256 amount) public {
        amount = bound(amount, 1000e6, 5000e6); // todo: update for range

        // setup initial bean deposit
        int96 stem = depositBeanAndPassGermination(amount, users[1]);

        // then setup a convert from user 2
        int96 stem2 = depositBeanAndPassGermination(amount, users[2]);
        growStalk();

        // if you deposited amount of beans into well, how many eth would you get?
        uint256 ethAmount = IWell(beanEthWell).getSwapOut(IERC20(BEAN), IERC20(WETH), amount);

        // Need a better way to calculate how much eth out there should be to make sure it can swap and be over peg
        ethAmount = ethAmount.mul(15000).div(10000);

        addEthToWell(users[1], ethAmount);

        // go to next block
        vm.roll(block.number + 1);

        uint256 grownStalkBefore = bs.balanceOfGrownStalk(users[2], BEAN);

        // The Pump does not follow trades in the same block.
        freezePump(beanEthWell);

        uint256 convertCapacityStage1 = bs.getOverallConvertCapacity();

        // convert beans to lp
        beanToLPDoConvert(amount, stem, users[1]);

        uint256 convertCapacityStage2 = bs.getOverallConvertCapacity();
        assertLe(convertCapacityStage2, convertCapacityStage1);

        // simulate flash-loan manipulation: add ETH to push well further above peg
        addEthToWell(users[1], ethAmount);

        beanToLPDoConvert(amount, stem2, users[2]);

        uint256 convertCapacityStage3 = bs.getOverallConvertCapacity();
        assertLe(convertCapacityStage3, convertCapacityStage2);

        assertEq(convertCapacityStage3, 0);

        uint256 grownStalkAfter = bs.balanceOfGrownStalk(users[2], beanEthWell);

        assertEq(grownStalkAfter, 0); // all grown stalk was lost because no convert power left
        assertGe(grownStalkBefore, 0);
    }

    /**
     * @notice Verifies that SPOT oracle manipulation does not allow preserving more grownStalk.
     * @dev This test simulates a flash loan attack where an attacker manipulates SPOT deltaB
     *      without affecting TWAP, then converts. The penalty calculation should ensure that
     *      manipulation does NOT result in more preserved grownStalk than a normal convert.
     *
     *      Attack scenario:
     *      1. Start with Bean BELOW peg (excess Bean, negative deltaB)
     *      2. Attacker swaps ETH → Bean to push SPOT above peg
     *      3. TWAP remains negative (below peg) because pump isn't updated
     *      4. Attacker converts Bean → LP hoping penalty calculation uses manipulated SPOT
     *      5. Penalty uses TWAP baseline, manipulation fails
     */
    function testManipulationDoesNotPreserveMoreGrownStalk(uint256 amount) public {
        amount = bound(amount, 500e6, 2000e6);

        // Create BELOW PEG state by adding excess Beans to the well
        // This makes deltaB negative (Bean excess = below peg)
        uint256 excessBeans = 5000e6;
        mintTokensToUser(users[0], BEAN, excessBeans);
        vm.startPrank(users[0]);
        MockToken(BEAN).approve(beanEthWell, excessBeans);
        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = excessBeans;
        tokenAmountsIn[1] = 0;
        IWell(beanEthWell).addLiquidity(tokenAmountsIn, 0, users[0], type(uint256).max);
        vm.stopPrank();

        // Update pump to reflect below peg state in TWAP
        updateMockPumpUsingWellReserves(beanEthWell);
        vm.roll(block.number + 1);

        int256 initialDeltaB = bs.overallCurrentDeltaB();
        require(initialDeltaB < 0, "Should be below peg");

        // Setup deposit with grown stalk
        int96 stem = depositBeanAndPassGermination(amount, users[1]);
        season.siloSunrise(10);
        uint256 grownBefore = bs.grownStalkForDeposit(users[1], BEAN, stem);
        require(grownBefore > 0, "Should have grown stalk");

        uint256 manipulationAmount = 20 ether;

        uint256 snapshotId = vm.snapshot();

        // --- Scenario A: Normal Convert (no manipulation) ---
        (int96 stemA, ) = beanToLPDoConvert(amount, stem, users[1]);
        uint256 grownNormal = bs.grownStalkForDeposit(users[1], beanEthWell, stemA);

        vm.revertTo(snapshotId);

        // --- Scenario B: Manipulated Convert (swap to push SPOT above peg first) ---
        // Attacker adds ETH to push SPOT above peg, but TWAP stays at old below-peg value
        MockToken(WETH).mint(users[1], manipulationAmount);
        vm.startPrank(users[1]);
        MockToken(WETH).approve(beanEthWell, manipulationAmount);
        uint256[] memory ethAmounts = new uint256[](2);
        ethAmounts[0] = 0;
        ethAmounts[1] = manipulationAmount;
        IWell(beanEthWell).addLiquidity(ethAmounts, 0, users[1], type(uint256).max);
        vm.stopPrank();

        (int96 stemB, ) = beanToLPDoConvert(amount, stem, users[1]);
        uint256 grownManipulated = bs.grownStalkForDeposit(users[1], beanEthWell, stemB);

        assertLe(
            grownManipulated,
            grownNormal,
            "Manipulation preserved more grownStalk than normal convert"
        );
    }

    function testConvertingOutputTokenNotWell() public {
        int96[] memory stems = new int96[](1);
        stems[0] = 0;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1000e6;

        vm.expectRevert("Convert: Output token must be Bean or a well");
        // convert non-whitelisted asset to lp
        vm.prank(users[1]);
        pipelineConvert.pipelineConvert(
            BEAN, // input token
            stems, // stem
            amounts, // amount
            USDC, // token out
            new AdvancedPipeCall[](0) // pipeData
        );
    }

    function testConvertingInputTokenNotWell() public {
        int96[] memory stems = new int96[](1);
        stems[0] = 0;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1000e6;

        vm.expectRevert("LibWhitelistedTokens: Token not found");
        // convert non-whitelisted asset to lp
        vm.prank(users[1]);
        pipelineConvert.pipelineConvert(
            USDC, // input token
            stems, // stem
            amounts, // amount
            BEAN, // token out
            new AdvancedPipeCall[](0) // pipeData
        );
    }

    function testBeanToBeanConverted(uint256 amount) public {
        amount = bound(amount, 1000e6, 1000e6);

        int96 stem = depositBeanAndPassGermination(amount, users[1]);
        int96[] memory stems = new int96[](1);
        stems[0] = stem;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;

        uint256 stalkBefore = bs.balanceOfStalk(users[1]);
        uint256 grownStalk = bs.grownStalkForDeposit(users[1], BEAN, stem);

        // make a pipeline call where the only thing it does is return how many beans are in pipeline
        bytes memory callEncoded = abi.encodeWithSelector(bean.balanceOf.selector, PIPELINE);
        AdvancedPipeCall[] memory extraPipeCalls = new AdvancedPipeCall[](1);
        extraPipeCalls[0] = AdvancedPipeCall(
            BEAN, // target
            callEncoded, // calldata
            abi.encode(0) // clipboard
        );

        vm.prank(users[1]);
        pipelineConvert.pipelineConvert(
            BEAN, // input token
            stems, // stem
            amounts, // amount
            BEAN, // token out
            extraPipeCalls
        );

        uint256 stalkAfter = bs.balanceOfStalk(users[1]);
        assertEq(stalkAfter, stalkBefore + grownStalk);
    }

    // half of the bdv is extracted during the convert, stalk/bdv of deposits should be correct on output
    function testBeanToBeanConvertLessBdv(uint256 amount) public {
        amount = bound(amount, 1000e6, 1000e6);

        int96 stem = depositBeanAndPassGermination(amount, users[1]);
        int96[] memory stems = new int96[](1);
        stems[0] = stem;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;

        uint256 stalkBefore = bs.balanceOfStalk(users[1]);
        uint256 grownStalk = bs.grownStalkForDeposit(users[1], BEAN, stem);
        uint256 bdvBefore = bs.balanceOfDepositedBdv(users[1], BEAN);

        // make a pipeline call where the only thing it does is return how many beans are in pipeline
        AdvancedPipeCall[] memory extraPipeCalls = new AdvancedPipeCall[](1);

        // send half our beans from pipeline to Vitalik address (for some reason zero address gave an evm error)
        bytes memory sendBeans = abi.encodeWithSelector(
            bean.transfer.selector,
            EXTRACT_VALUE_ADDRESS,
            amount.div(2)
        );
        extraPipeCalls[0] = AdvancedPipeCall(
            BEAN, // target
            sendBeans, // calldata
            abi.encode(0) // clipboard
        );

        vm.prank(users[1]);
        pipelineConvert.pipelineConvert(
            BEAN, // input token
            stems, // stem
            amounts, // amount
            BEAN, // token out
            extraPipeCalls
        );

        uint256 stalkAfter = bs.balanceOfStalk(users[1]);
        assertEq(stalkAfter, stalkBefore.div(2) + grownStalk.div(2));

        uint256 bdvAfter = bs.balanceOfDepositedBdv(users[1], BEAN);
        assertEq(bdvAfter, bdvBefore.div(2));
    }

    // The existing surplus output settles with current-season germination.
    function testBeanToBeanConvertMoreBdv(uint256 amount) public {
        amount = bound(amount, 1000e6, 1000e6);

        // mint extra beans to pipeline so we can snatch them on convert back into beanstalk
        bean.mint(PIPELINE, amount.div(2));

        int96 stem = depositBeanAndPassGermination(amount, users[1]);
        int96[] memory stems = new int96[](1);
        stems[0] = stem;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;

        uint256 stalkBefore = bs.balanceOfStalk(users[1]);
        uint256 grownStalk = bs.grownStalkForDeposit(users[1], BEAN, stem);
        uint256 bdvBefore = bs.balanceOfDepositedBdv(users[1], BEAN);

        // make a pipeline call where the only thing it does is return how many beans are in pipeline
        AdvancedPipeCall[] memory extraPipeCalls = new AdvancedPipeCall[](1);

        bytes memory callEncoded = abi.encodeWithSelector(bean.balanceOf.selector, PIPELINE);
        extraPipeCalls[0] = AdvancedPipeCall(
            BEAN, // target
            callEncoded, // calldata
            abi.encode(0) // clipboard
        );

        {
            vm.prank(users[1]);
            (
                int96 toStem,
                uint256 fromAmount,
                uint256 toAmount,
                uint256 fromBdv,
                uint256 toBdv
            ) = pipelineConvert.pipelineConvert(
                    BEAN, // input token
                    stems, // stem
                    amounts, // amount
                    BEAN, // token out
                    extraPipeCalls
                );

            assertEq(toStem, stem, "carried stem");
            assertEq(fromAmount, amount, "fromAmount");
            assertEq(toAmount, amount, "toAmount scoped to carried stem");
            assertEq(fromBdv, amount, "fromBdv");
            assertEq(toBdv, amount, "toBdv scoped to carried stem");
        }

        uint256 stalkAfter = bs.balanceOfStalk(users[1]);
        assertEq(stalkAfter, stalkBefore + grownStalk);
        assertEq(bs.balanceOfGerminatingStalk(users[1]), amount.div(2) * BDV_TO_STALK);

        uint256 bdvAfter = bs.balanceOfDepositedBdv(users[1], BEAN);
        assertEq(bdvAfter, bdvBefore + bdvBefore.div(2));
    }

    /// @dev on a split Pipeline Convert, existing selectors return
    /// (toStem, toAmount, toBdv) scoped to the deposit at toStem so an AdvancedFarm clipboard
    /// piping the return tuple into withdrawDeposit succeeds without touching unrelated deposits.
    function testSplitPipelineConvertFarmClipboardWithdrawDeposit() public {
        uint256 inputAmount = 1000e6;
        uint256 surplusAmount = 500e6;
        // Deposit 2x inputAmount at the same stem, then convert only half so a pre-existing
        // deposit remains at the carried stem to verify we do not over-withdraw it.
        int96 stem = depositBeanAndPassGermination(inputAmount * 2, users[1]);
        for (uint256 i; i < 10; ++i) season.siloSunrise(0);
        bs.mow(users[1], BEAN);

        bean.mint(PIPELINE, surplusAmount);

        IMockFBeanstalk.AdvancedFarmCall[]
            memory farmCalls = new IMockFBeanstalk.AdvancedFarmCall[](2);
        {
            int96[] memory stems = new int96[](1);
            stems[0] = stem;
            uint256[] memory amounts = new uint256[](1);
            amounts[0] = inputAmount;
            AdvancedPipeCall[] memory pipeCalls = new AdvancedPipeCall[](1);
            pipeCalls[0] = AdvancedPipeCall(
                BEAN,
                abi.encodeWithSelector(bean.balanceOf.selector, PIPELINE),
                abi.encode(0)
            );
            farmCalls[0] = IMockFBeanstalk.AdvancedFarmCall(
                abi.encodeWithSelector(
                    pipelineConvert.pipelineConvert.selector,
                    BEAN,
                    stems,
                    amounts,
                    BEAN,
                    pipeCalls
                ),
                abi.encode(0)
            );

            // Pipe toStem (word 0 -> byte offset 32) and toAmount (word 2 -> byte offset 96)
            // into withdrawDeposit(address token, int96 stem, uint256 amount, LibTransfer.To mode).
            bytes32[] memory pasteParams = new bytes32[](2);
            pasteParams[0] = LibBytes.encode(uint80(0), uint80(32), uint80(68));
            pasteParams[1] = LibBytes.encode(uint80(0), uint80(96), uint80(100));
            farmCalls[1] = IMockFBeanstalk.AdvancedFarmCall(
                abi.encodeWithSelector(
                    SiloFacet.withdrawDeposit.selector,
                    BEAN,
                    int96(0),
                    uint256(0),
                    LibTransfer.To.EXTERNAL
                ),
                LibClipboard.encode(0, pasteParams)
            );
        }

        uint256 walletBefore = bean.balanceOf(users[1]);
        vm.prank(users[1]);
        bytes[] memory results = bs.advancedFarm(farmCalls);

        {
            (
                int96 toStem,
                uint256 fromAmount,
                uint256 toAmount,
                uint256 fromBdv,
                uint256 toBdv
            ) = abi.decode(results[0], (int96, uint256, uint256, uint256, uint256));
            assertEq(toStem, stem, "carried stem");
            assertEq(fromAmount, inputAmount);
            assertEq(toAmount, inputAmount, "toAmount scoped to carried deposit");
            assertEq(fromBdv, inputAmount);
            assertEq(toBdv, inputAmount, "toBdv scoped to carried deposit");
        }

        // The clipboard withdrew exactly the carried output, leaving the pre-existing deposit
        // at `stem` untouched and the fresh surplus germinating at the current stem tip.
        assertEq(bean.balanceOf(users[1]) - walletBefore, inputAmount, "withdrawn carried leg");
        {
            (uint256 remainingCarried, ) = bs.getDeposit(users[1], BEAN, stem);
            assertEq(remainingCarried, inputAmount, "pre-existing deposit preserved");
            int96 freshStem = bs.stemTipForToken(BEAN);
            assertGt(freshStem, stem, "fresh leg at distinct stem");
            (uint256 freshDepositAmount, uint256 freshDepositBdv) = bs.getDeposit(
                users[1],
                BEAN,
                freshStem
            );
            assertEq(freshDepositAmount, surplusAmount, "fresh leg amount");
            assertEq(freshDepositBdv, surplusAmount, "fresh leg bdv");
        }
    }

    /// @dev piping (toStem, toAmount) from pipelineConvertWithStalkSlippage
    /// on a split convert into transferDeposit in the same advancedFarm call transfers the carried
    /// deposit cleanly without reverting on per-stem balance.
    function testSplitPipelineConvertFarmClipboardTransferDeposit() public {
        uint256 inputAmount = 1000e6;
        uint256 surplusAmount = 500e6;
        int96 stem = depositBeanAndPassGermination(inputAmount, users[1]);
        for (uint256 i; i < 10; ++i) season.siloSunrise(0);
        bs.mow(users[1], BEAN);

        bean.mint(PIPELINE, surplusAmount);

        IMockFBeanstalk.AdvancedFarmCall[]
            memory farmCalls = new IMockFBeanstalk.AdvancedFarmCall[](2);
        {
            int96[] memory stems = new int96[](1);
            stems[0] = stem;
            uint256[] memory amounts = new uint256[](1);
            amounts[0] = inputAmount;
            AdvancedPipeCall[] memory pipeCalls = new AdvancedPipeCall[](1);
            pipeCalls[0] = AdvancedPipeCall(
                BEAN,
                abi.encodeWithSelector(bean.balanceOf.selector, PIPELINE),
                abi.encode(0)
            );
            farmCalls[0] = IMockFBeanstalk.AdvancedFarmCall(
                abi.encodeWithSelector(
                    pipelineConvert.pipelineConvertWithStalkSlippage.selector,
                    BEAN,
                    stems,
                    amounts,
                    BEAN,
                    int256(0),
                    pipeCalls
                ),
                abi.encode(0)
            );

            // Pipe toStem (word 0 -> byte offset 32) and toAmount (word 2 -> byte offset 96)
            // into transferDeposit(sender, recipient, token, stem, amount):
            // 4-byte selector + 3 words (sender, recipient, token) => stem at 132, amount at 164.
            bytes32[] memory pasteParams = new bytes32[](2);
            pasteParams[0] = LibBytes.encode(uint80(0), uint80(32), uint80(132));
            pasteParams[1] = LibBytes.encode(uint80(0), uint80(96), uint80(164));
            farmCalls[1] = IMockFBeanstalk.AdvancedFarmCall(
                abi.encodeWithSelector(
                    SiloFacet.transferDeposit.selector,
                    users[1],
                    users[2],
                    BEAN,
                    int96(0),
                    uint256(0)
                ),
                LibClipboard.encode(0, pasteParams)
            );
        }

        vm.prank(users[1]);
        bs.advancedFarm(farmCalls);

        (uint256 senderCarried, ) = bs.getDeposit(users[1], BEAN, stem);
        assertEq(senderCarried, 0, "carried leg fully transferred");
        (uint256 recipientCarried, uint256 recipientBdv) = bs.getDeposit(users[2], BEAN, stem);
        assertEq(recipientCarried, inputAmount, "recipient received carried leg");
        assertEq(recipientBdv, inputAmount, "recipient carried bdv");

        int96 freshStem = bs.stemTipForToken(BEAN);
        (uint256 freshDepositAmount, uint256 freshDepositBdv) = bs.getDeposit(
            users[1],
            BEAN,
            freshStem
        );
        assertEq(freshDepositAmount, surplusAmount, "fresh leg remains with sender");
        assertEq(freshDepositBdv, surplusAmount, "fresh leg bdv");
    }

    /// @dev pipelineConvertWithSettlement exposes both legs explicitly,
    /// while pipelineConvertWithStalkSlippage keeps its legacy tuple scoped to toStem.
    function testSplitPipelineConvertWithSettlementAndSlippageSelector() public {
        uint256 inputAmount = 1000e6;
        uint256 surplusAmount = 400e6;
        int96 stem = depositBeanAndPassGermination(inputAmount, users[1]);
        for (uint256 i; i < 10; ++i) season.siloSunrise(0);
        bs.mow(users[1], BEAN);

        bean.mint(PIPELINE, surplusAmount);
        int96[] memory stems = new int96[](1);
        stems[0] = stem;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = inputAmount;
        AdvancedPipeCall[] memory pipeCalls = new AdvancedPipeCall[](1);
        pipeCalls[0] = AdvancedPipeCall(
            BEAN,
            abi.encodeWithSelector(bean.balanceOf.selector, PIPELINE),
            abi.encode(0)
        );

        {
            vm.prank(users[1]);
            PipelineConvertFacet.PipelineSettlement memory settlement = pipelineConvert
                .pipelineConvertWithSettlement(
                    BEAN,
                    stems,
                    amounts,
                    BEAN,
                    int256(LibConvert.MAX_GROWN_STALK_SLIPPAGE),
                    pipeCalls
                );

            int96 expectedFreshStem = bs.stemTipForToken(BEAN);
            assertEq(settlement.carriedStem, stem);
            assertEq(settlement.carriedAmount, inputAmount);
            assertEq(settlement.carriedBdv, inputAmount);
            assertEq(settlement.freshStem, expectedFreshStem);
            assertEq(settlement.freshAmount, surplusAmount);
            assertEq(settlement.freshBdv, surplusAmount);
            assertEq(settlement.fromAmount, inputAmount);
            assertEq(settlement.fromBdv, inputAmount);

            (uint256 carriedAmt, uint256 carriedBdv) = bs.getDeposit(
                users[1],
                BEAN,
                settlement.carriedStem
            );
            assertEq(carriedAmt, inputAmount);
            assertEq(carriedBdv, inputAmount);
            (uint256 freshAmt, uint256 freshBdv) = bs.getDeposit(
                users[1],
                BEAN,
                settlement.freshStem
            );
            assertEq(freshAmt, surplusAmount);
            assertEq(freshBdv, surplusAmount);
        }

        // Verify pipelineConvertWithStalkSlippage also scopes its return tuple to the carried stem.
        {
            bean.mint(PIPELINE, surplusAmount);
            vm.prank(users[1]);
            (
                int96 slippageToStem,
                uint256 slippageFromAmount,
                uint256 slippageToAmount,
                uint256 slippageFromBdv,
                uint256 slippageToBdv
            ) = pipelineConvert.pipelineConvertWithStalkSlippage(
                    BEAN,
                    stems,
                    amounts,
                    BEAN,
                    0,
                    pipeCalls
                );
            assertEq(slippageToStem, stem);
            assertEq(slippageFromAmount, inputAmount);
            assertEq(slippageToAmount, inputAmount);
            assertEq(slippageFromBdv, inputAmount);
            assertEq(slippageToBdv, inputAmount);
        }
    }

    /// @dev End to end: fresh Pinto added through a Pipeline Convert germinates and
    /// earns no share of the next Silo yield. The converting depositor earns the same as an
    /// identical depositor who did not convert.
    function testFreshPipelineOutputCannotCaptureNextSunriseYield() public {
        uint256 amount = 1000e6;
        int96 stem = depositBeanAndPassGermination(amount, users[1]);
        depositBeanAndPassGermination(amount, users[2]);
        // Let the deposits accrue enough Grown Stalk to keep a doubled output mature.
        for (uint256 i; i < 50; ++i) season.siloSunrise(0);
        bs.mow(users[1], BEAN);
        bs.mow(users[2], BEAN);

        // Fresh capital waiting in Pipeline is swept into the output.
        uint256 fresh = amount;
        bean.mint(PIPELINE, fresh);
        int96[] memory stems = new int96[](1);
        stems[0] = stem;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;
        AdvancedPipeCall[] memory pipeCalls = new AdvancedPipeCall[](1);
        pipeCalls[0] = AdvancedPipeCall(
            BEAN,
            abi.encodeWithSelector(bean.balanceOf.selector, PIPELINE),
            abi.encode(0)
        );
        vm.prank(users[1]);
        pipelineConvert.pipelineConvert(BEAN, stems, amounts, BEAN, pipeCalls);

        assertEq(bs.balanceOfDepositedBdv(users[1], BEAN), amount + fresh, "total BDV");
        assertGt(bs.balanceOfGerminatingStalk(users[1]), 0, "fresh output germinates");

        season.siloSunrise(1000e6);
        uint256 converterEarned = bs.balanceOfEarnedBeans(users[1]);
        uint256 controlEarned = bs.balanceOfEarnedBeans(users[2]);
        assertGt(controlEarned, 0);
        // Within 0.1%: burn and re-mint of Roots rounds slightly.
        assertApproxEqRel(converterEarned, controlEarned, 1e15, "no extra yield");
    }

    /// @dev routing most of a deposit out of Pipeline during Rain must not keep
    /// the full Rain entitlement on the small remaining output.
    function testPipelineConvertDuringRainScalesRainRootsToRetainedBdv() public {
        uint256 amount = 1_000_000e6;
        bean.mint(users[1], amount);
        int96 stem = depositBeanAndPassGermination(amount, users[1]);
        depositBeanAndPassGermination(amount, users[2]);

        season.rainSunrise();
        assertTrue(bs.time().raining, "Rain active");
        bs.mow(users[1], BEAN);
        uint256 rainRootsBefore = bs.balanceOfRainRoots(users[1]);
        uint256 systemRainRootsBefore = bs.totalRainRoots();
        assertGt(rainRootsBefore, 0, "attacker holds Rain Roots");

        int96[] memory stems = new int96[](1);
        stems[0] = stem;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;

        // Send 99% of the input back to the depositor's wallet and leave 1% as output.
        uint256 kept = amount / 100;
        AdvancedPipeCall[] memory pipeCalls = new AdvancedPipeCall[](1);
        pipeCalls[0] = AdvancedPipeCall(
            BEAN,
            abi.encodeWithSelector(bean.transfer.selector, users[1], amount - kept),
            abi.encode(0)
        );

        uint256 walletBefore = bean.balanceOf(users[1]);
        vm.prank(users[1]);
        pipelineConvert.pipelineConvert(BEAN, stems, amounts, BEAN, pipeCalls);
        assertEq(bean.balanceOf(users[1]) - walletBefore, amount - kept, "capital exited");

        uint256 expectedRainRoots = (rainRootsBefore * kept) / amount;
        assertEq(bs.balanceOfRainRoots(users[1]), expectedRainRoots, "Rain Roots follow BDV");
        assertEq(
            bs.totalRainRoots(),
            systemRainRootsBefore - (rainRootsBefore - expectedRainRoots),
            "excess Rain Roots burned"
        );
    }

    /// @dev during Rain, fresh surplus output germinates and
    /// earns no Rain entitlement, while the carried input keeps its full Rain Roots.
    function testPipelineConvertDuringRainFreshSurplusAddsNoRainRoots() public {
        uint256 amount = 1000e6;
        int96 stem = depositBeanAndPassGermination(amount, users[1]);
        depositBeanAndPassGermination(amount, users[2]);
        season.rainSunrise();
        bs.mow(users[1], BEAN);
        uint256 rainRootsBefore = bs.balanceOfRainRoots(users[1]);
        uint256 systemRainRootsBefore = bs.totalRainRoots();
        assertGt(rainRootsBefore, 0);

        bean.mint(PIPELINE, amount);
        int96[] memory stems = new int96[](1);
        stems[0] = stem;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;
        AdvancedPipeCall[] memory pipeCalls = new AdvancedPipeCall[](1);
        pipeCalls[0] = AdvancedPipeCall(
            BEAN,
            abi.encodeWithSelector(bean.balanceOf.selector, PIPELINE),
            abi.encode(0)
        );
        vm.prank(users[1]);
        pipelineConvert.pipelineConvert(BEAN, stems, amounts, BEAN, pipeCalls);

        assertGt(bs.balanceOfGerminatingStalk(users[1]), 0, "surplus germinates");
        assertEq(bs.balanceOfRainRoots(users[1]), rainRootsBefore, "carried input keeps Rain");
        assertEq(bs.totalRainRoots(), systemRainRootsBefore, "no new Rain Roots");
    }

    function testBeanToBeanConvertNoneLeftInPipeline(uint256 amount) public {
        amount = bound(amount, 1000e6, 1000e6);

        int96 stem = depositBeanAndPassGermination(amount, users[1]);
        int96[] memory stems = new int96[](1);
        stems[0] = stem;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;

        AdvancedPipeCall[] memory extraPipeCalls = new AdvancedPipeCall[](1);

        // send all our beans away
        bytes memory sendBeans = abi.encodeWithSelector(
            bean.transfer.selector,
            0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045,
            amount
        );
        extraPipeCalls[0] = AdvancedPipeCall(
            BEAN, // target
            sendBeans, // calldata
            abi.encode(0) // clipboard
        );

        vm.expectRevert("Convert: No output tokens left in pipeline");
        vm.prank(users[1]);
        pipelineConvert.pipelineConvert(
            BEAN, // input token
            stems, // stem
            amounts, // amount
            BEAN, // token out
            extraPipeCalls
        );
    }

    /**
     * @notice test bean to bean convert, but deltaB is affected against them and there is convert power left in the block
     *
     * */
    function testBeanToBeanConvertAffectDeltaB(uint256 amount) public {
        amount = bound(amount, 1000e6, 1000e6);

        int96 stem = depositBeanAndPassGermination(amount, users[1]);
        int96[] memory stems = new int96[](1);
        stems[0] = stem;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;

        // mint a weth to pipeline for later use
        uint256 ethAmount = 1 ether;
        MockToken(WETH).mint(PIPELINE, ethAmount);

        addEthToWell(users[1], 1 ether);

        updateMockPumpUsingWellReserves(beanEthWell);

        // move foward 10 seasons so we have grown stalk
        season.siloSunrise(10);

        BeanToBeanTestData memory td;
        td.grownStalkForDeposit = bs.grownStalkForDeposit(users[1], BEAN, stem);

        // calculate what the stalk penalty would be
        IMockFBeanstalk.DeltaBStorage memory dbs;

        // dbs before/after input/output token deltaB should all be zero/unchanged (because bean<>bean convert)
        // however overall deltaB will be be affected by adding eth to the well, so total affect
        // on deltaB needs to be calculated

        // store total amount of bean:eth well LP token before convert
        td.lpAmountBefore = IERC20(beanEthWell).totalSupply();
        (td.calculatedDeltaBAfter, td.lpAmountOut) = calculateDeltaBForWellAfterAddingNonBean(
            ethAmount,
            beanEthWell
        );
        td.lpAmountAfter = td.lpAmountBefore.add(td.lpAmountOut);
        dbs.cappedOverallDeltaB = bs.overallCurrentDeltaB();
        // calculate scaled overall deltaB, based on just the well affected
        dbs.shadowOverallDeltaB = LibDeltaB.scaledDeltaB(
            td.lpAmountBefore,
            td.lpAmountAfter,
            td.calculatedDeltaBAfter
        );
        td.bdvOfDepositedLp = bs.bdv(beanEthWell, td.lpAmountBefore);

        (td.calculatedStalkPenalty, , , ) = bs.calculateStalkPenalty(
            dbs,
            td.bdvOfDepositedLp,
            LibConvert.abs(bs.overallCappedDeltaB()), // overall convert capacity
            BEAN,
            BEAN,
            amount
        );

        // using stalk penalty, calculate what the new stem should be
        (td.calculatedStem, ) = bs.calculateStemForTokenFromGrownStalk(
            BEAN,
            (td.grownStalkForDeposit * (amount - td.calculatedStalkPenalty)) / amount,
            amount
        );

        // make a pipeline call where the only thing it does is return how many beans are in pipeline
        AdvancedPipeCall[] memory extraPipeCalls = new AdvancedPipeCall[](2);

        bytes memory approveWell = abi.encodeWithSelector(
            IERC20.approve.selector,
            beanEthWell,
            ethAmount
        );
        extraPipeCalls[0] = AdvancedPipeCall(
            WETH, // target
            approveWell, // calldata
            abi.encode(0) // clipboard
        );

        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = 0;
        tokenAmountsIn[1] = ethAmount;

        // add a weth to the well to affect deltaB
        bytes memory addWeth = abi.encodeWithSelector(
            IWell(beanEthWell).addLiquidity.selector,
            tokenAmountsIn,
            0,
            PIPELINE,
            type(uint256).max
        );
        extraPipeCalls[1] = AdvancedPipeCall(
            beanEthWell, // target
            addWeth, // calldata
            abi.encode(0) // clipboard
        );

        vm.prank(users[1]);
        (int96 outputStem, , , , ) = pipelineConvert.pipelineConvert(
            BEAN, // input token
            stems, // stem
            amounts, // amount
            BEAN, // token out
            extraPipeCalls
        );

        assertEq(td.calculatedStem, outputStem);
    }

    function testAmountAgainstPeg() public pure {
        uint256 amountAgainstPeg;

        (amountAgainstPeg) = LibConvert.calculateAgainstPeg(-500, -400);
        assertEq(amountAgainstPeg, 0);

        (amountAgainstPeg) = LibConvert.calculateAgainstPeg(-100, 0);
        assertEq(amountAgainstPeg, 0);

        (amountAgainstPeg) = LibConvert.calculateAgainstPeg(100, 0);
        assertEq(amountAgainstPeg, 0);

        (amountAgainstPeg) = LibConvert.calculateAgainstPeg(1, 101);
        assertEq(amountAgainstPeg, 100);

        (amountAgainstPeg) = LibConvert.calculateAgainstPeg(0, 100);
        assertEq(amountAgainstPeg, 100);

        (amountAgainstPeg) = LibConvert.calculateAgainstPeg(0, -100);
        assertEq(amountAgainstPeg, 100);
    }

    function testCalculateConvertedTowardsPeg() public pure {
        int256 beforeDeltaB = -100;
        int256 afterDeltaB = 0;
        uint256 amountInDirectionOfPeg = LibConvert.calculateTowardsPeg(beforeDeltaB, afterDeltaB);
        assertEq(amountInDirectionOfPeg, 100);

        beforeDeltaB = 100;
        afterDeltaB = 0;
        amountInDirectionOfPeg = LibConvert.calculateTowardsPeg(beforeDeltaB, afterDeltaB);
        assertEq(amountInDirectionOfPeg, 100);

        beforeDeltaB = -50;
        afterDeltaB = 50;
        amountInDirectionOfPeg = LibConvert.calculateTowardsPeg(beforeDeltaB, afterDeltaB);
        assertEq(amountInDirectionOfPeg, 50);

        beforeDeltaB = 50;
        afterDeltaB = -50;
        amountInDirectionOfPeg = LibConvert.calculateTowardsPeg(beforeDeltaB, afterDeltaB);
        assertEq(amountInDirectionOfPeg, 50);

        beforeDeltaB = 0;
        afterDeltaB = 100;
        amountInDirectionOfPeg = LibConvert.calculateTowardsPeg(beforeDeltaB, afterDeltaB);
        assertEq(amountInDirectionOfPeg, 0);

        beforeDeltaB = 0;
        afterDeltaB = -100;
        amountInDirectionOfPeg = LibConvert.calculateTowardsPeg(beforeDeltaB, afterDeltaB);
        assertEq(amountInDirectionOfPeg, 0);
    }

    function testCalculateStalkPenaltyUpwardsToZero(uint256 amount) public {
        setDeltaBforWell(-1000e6, beanEthWell, WETH);
        amount = bound(amount, 1, bs.getMaxAmountIn(beanEthWell, BEAN));
        (uint256 penalty, , uint256 used, ) = _stalkPenalty(beanEthWell, BEAN, amount, 1000e6);
        assertEq(penalty, 0);
        assertLe(used, bs.getWellConvertCapacity(beanEthWell));
    }

    function testCalculateStalkPenaltyUpwardsNonZero() public {
        setDeltaBforWell(-1000e6, beanEthWell, WETH);
        uint256 toPeg = bs.getMaxAmountIn(beanEthWell, BEAN);

        // Half of the way to the peg of the Well, but that uses all of the overall capacity.
        uint256 overallCapacity = bs.getWellConvertCapacity(beanEthWell) / 4;
        (uint256 penalty, uint256 overallUsed, uint256 used, ) = _stalkPenalty(
            beanEthWell,
            BEAN,
            toPeg / 2,
            overallCapacity
        );
        assertApproxEqRel(penalty, 50e6, 0.02e18);
        assertEq(overallUsed, overallCapacity);
        assertApproxEqRel(used, overallCapacity * 2, 0.02e18);
    }

    function testCalculateStalkPenaltyDownwardsToZero(uint256 amount) public {
        setDeltaBforWell(1000e6, beanEthWell, WETH);
        amount = bound(amount, 1, bs.getMaxAmountIn(BEAN, beanEthWell));
        (uint256 penalty, , , uint256 used) = _stalkPenalty(BEAN, beanEthWell, amount, 1000e6);
        assertEq(penalty, 0);
        assertLe(used, bs.getWellConvertCapacity(beanEthWell));
    }

    function testCalcStalkPenaltyUpToPeg() public {
        setDeltaBforWell(-1000e6, beanEthWell, WETH);
        _assertChargedPastPeg(beanEthWell, BEAN);
    }

    function testCalcStalkPenaltyDownToPeg() public {
        setDeltaBforWell(1000e6, beanEthWell, WETH);
        _assertChargedPastPeg(BEAN, beanEthWell);
    }

    /// @dev Free up to peg. A quarter of a convert that goes a third further than that is past it.
    function _assertChargedPastPeg(address inputToken, address outputToken) private view {
        uint256 toPeg = bs.getMaxAmountIn(inputToken, outputToken);
        (uint256 penalty, , , ) = _stalkPenalty(inputToken, outputToken, toPeg, 1000e6);
        assertEq(penalty, 0);
        (penalty, , , ) = _stalkPenalty(inputToken, outputToken, (toPeg * 4) / 3, 1000e6);
        assertApproxEqRel(penalty, 25e6, 0.04e18);
    }

    /// @dev The penalty on 100 BDV, if the convert does not trade in its calls.
    function _stalkPenalty(
        address inputToken,
        address outputToken,
        uint256 amount,
        uint256 overallCapacity
    ) private view returns (uint256, uint256, uint256, uint256) {
        IMockFBeanstalk.DeltaBStorage memory dbs;
        dbs.cappedOverallDeltaB = bs.overallCappedDeltaB();
        return
            bs.calculateStalkPenalty(dbs, 100e6, overallCapacity, inputToken, outputToken, amount);
    }

    function testCalcStalkPenaltyNoOverallCap() public {
        // Set up well off peg
        setDeltaBforWell(-1000e6, beanEthWell, WETH);
        updateMockPumpUsingWellReserves(beanEthWell);

        IMockFBeanstalk.DeltaBStorage memory dbs;
        address inputToken = beanEthWell;
        address outputToken = BEAN;
        uint256 bdvConverted = 100e6;
        uint256 overallConvertCapacity = 0;

        dbs.beforeInputTokenSpotDeltaB = 0;
        dbs.afterInputTokenSpotDeltaB = -100e6;
        dbs.beforeOutputTokenSpotDeltaB = 0;
        dbs.afterOutputTokenSpotDeltaB = 0;
        dbs.cappedOverallDeltaB = 0;
        dbs.shadowOverallDeltaB = -100e6;

        uint256 fromAmount = 1e18; // 1 LP token

        (uint256 stalkPenaltyBdv, , , ) = bs.calculateStalkPenalty(
            dbs,
            bdvConverted,
            overallConvertCapacity,
            inputToken,
            outputToken,
            fromAmount
        );

        assertGt(stalkPenaltyBdv, 0, "Penalty should be non-zero when converting against peg");
    }

    function testCalcStalkPenaltyNoInputTokenCap() public {
        // Set up well off peg
        setDeltaBforWell(-1000e6, beanEthWell, WETH);
        updateMockPumpUsingWellReserves(beanEthWell);

        IMockFBeanstalk.DeltaBStorage memory dbs;
        address inputToken = beanEthWell;
        address outputToken = BEAN;
        uint256 bdvConverted = 100e6;
        uint256 overallConvertCapacity = 100e6;

        dbs.beforeInputTokenSpotDeltaB = 0;
        dbs.afterInputTokenSpotDeltaB = -100e6;
        dbs.beforeOutputTokenSpotDeltaB = 0;
        dbs.afterOutputTokenSpotDeltaB = 0;
        dbs.cappedOverallDeltaB = 0;
        dbs.shadowOverallDeltaB = -100e6;

        uint256 fromAmount = 1e18; // 1 LP token

        (uint256 stalkPenaltyBdv, , , ) = bs.calculateStalkPenalty(
            dbs,
            bdvConverted,
            overallConvertCapacity,
            inputToken,
            outputToken,
            fromAmount
        );

        assertGt(stalkPenaltyBdv, 0, "Penalty should be non-zero when converting against peg");
    }

    function testCalcStalkPenaltyNoOutputTokenCap() public view {
        (
            IMockFBeanstalk.DeltaBStorage memory dbs,
            address inputToken,
            address outputToken,
            uint256 bdvConverted,
            uint256 overallConvertCapacity
        ) = setupTowardsPegDeltaBStorageNegative();

        inputToken = BEAN;
        outputToken = beanEthWell;
        dbs.cappedOverallDeltaB = -100;

        (uint256 stalkPenaltyBdv, , , ) = bs.calculateStalkPenalty(
            dbs,
            bdvConverted,
            overallConvertCapacity,
            inputToken,
            outputToken,
            bdvConverted
        );
        assertEq(stalkPenaltyBdv, 100);
    }

    function testCalcStalkPenaltyCapBdvAllNonZero() public {
        (
            IMockFBeanstalk.DeltaBStorage memory dbs,
            address inputToken,
            address outputToken,
            uint256 bdvConverted,
            uint256 overallConvertCapacity
        ) = setupTowardsPegDeltaBStorageNegative();

        // Ensure `higherAmountAgainstPeg` is greater than `convertCapacityPenalty`
        dbs.beforeInputTokenSpotDeltaB = -200;
        dbs.afterInputTokenSpotDeltaB = -50;
        dbs.beforeOutputTokenSpotDeltaB = -100;
        dbs.afterOutputTokenSpotDeltaB = -500;
        dbs.cappedOverallDeltaB = -300;
        dbs.shadowOverallDeltaB = -250;

        overallConvertCapacity = 100; // Set low to force penalty

        inputToken = BEAN;
        outputToken = beanEthWell;

        // spd.higherAmountAgainstPeg = 400
        // spd.convertCapacityPenalty = 50
        // spd.convertCapacityPenalty should be > 0 now
        bdvConverted = 75; // Less than max(spd.higherAmountAgainstPeg, spd.convertCapacityPenalty)

        (uint256 stalkPenaltyBdv, , , ) = bs.calculateStalkPenalty(
            dbs,
            bdvConverted,
            overallConvertCapacity,
            inputToken,
            outputToken,
            bdvConverted
        );

        // final calculation
        // max(spd.higherAmountAgainstPeg, spd.convertCapacityPenalty) = 400
        // min(400, bdvConverted) = 75

        // Ensure penalty is capped at `bdvConverted`
        assertEq(stalkPenaltyBdv, bdvConverted);
    }

    function testConvertFromFarmCall() public {
        uint256 amount = 10e6;
        int96 stem = depositBeanAndPassGermination(amount, users[1]);

        int96[] memory stems = new int96[](1);
        stems[0] = stem;

        AdvancedPipeCall[] memory beanToLPPipeCalls = createBeanToLPPipeCalls(
            amount,
            new AdvancedPipeCall[](0)
        );

        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;

        bytes memory pipelineConvertEncoded = abi.encodeWithSelector(
            pipelineConvert.pipelineConvert.selector,
            BEAN, // input token
            stems, // stems
            amounts, // amount
            beanEthWell, // token out
            beanToLPPipeCalls // pipeData
        );

        IMockFBeanstalk.AdvancedFarmCall memory advancedFarmCall = IMockFBeanstalk.AdvancedFarmCall(
            pipelineConvertEncoded,
            abi.encode(0)
        );

        // make array with advancedFarmCall as only item
        IMockFBeanstalk.AdvancedFarmCall[]
            memory advancedFarmCalls = new IMockFBeanstalk.AdvancedFarmCall[](1);
        advancedFarmCalls[0] = advancedFarmCall;

        vm.resumeGasMetering();
        vm.prank(users[1]);
        bs.advancedFarm(advancedFarmCalls);
    }

    ////// CONVERT TEST HELPERS //////

    function setupStalkTests(
        uint256 amount
    )
        private
        returns (
            uint256 beforeTotalStalk,
            uint256 beforeUserStalk,
            uint256 beforeUserDeposit,
            uint256 grownStalkBefore
        )
    {
        int96 stem = depositBeanAndPassGermination(amount, users[1]);
        beforeTotalStalk = bs.totalStalk();
        beforeUserStalk = bs.balanceOfStalk(users[1]);
        beforeUserDeposit = bs.balanceOfDepositedBdv(users[1], BEAN);
        grownStalkBefore = bs.balanceOfGrownStalk(users[1], BEAN);
        beanToLPDoConvert(amount, stem, users[1]);
    }

    function setupTowardsPegDeltaBStorageNegative()
        public
        view
        returns (
            IMockFBeanstalk.DeltaBStorage memory dbs,
            address inputToken,
            address outputToken,
            uint256 bdvConverted,
            uint256 overallConvertCapacity
        )
    {
        dbs.beforeInputTokenSpotDeltaB = -100;
        dbs.afterInputTokenSpotDeltaB = 0;
        dbs.beforeOutputTokenSpotDeltaB = -100;
        dbs.afterOutputTokenSpotDeltaB = 0;
        dbs.cappedOverallDeltaB = 0;
        dbs.shadowOverallDeltaB = 0;

        inputToken = beanEthWell;
        outputToken = BEAN;

        bdvConverted = 100;
        overallConvertCapacity = 100;
    }

    function mineBlockAndUpdatePumps() public {
        // mine a block so convert power is updated
        vm.roll(block.number + 1);
        updateMockPumpUsingWellReserves(beanEthWell);
        updateMockPumpUsingWellReserves(beanwstethWell);
    }

    function updateMockPumpUsingWellReserves(address well) public {
        Call[] memory pumps = IWell(well).pumps();
        for (uint i = 0; i < pumps.length; i++) {
            address pump = pumps[i].target;
            // pass to the pump the reserves that we actually have in the well
            uint[] memory reserves = IWell(well).getReserves();
            MockPump(pump).update(well, reserves, new bytes(0));
        }
    }

    function doBasicBeanToLP(uint256 amount, address user) public {
        int96 stem = depositBeanAndPassGermination(amount, user);
        beanToLPDoConvert(amount, stem, user);
    }

    function depositBeanAndPassGermination(
        uint256 amount,
        address user
    ) public returns (int96 stem) {
        vm.pauseGasMetering();
        // amount = bound(amount, 1e6, 5000e6);
        bean.mint(user, amount);

        // setup array of addresses with user
        address[] memory users = new address[](1);
        users[0] = user;

        (amount, stem) = setUpSiloDepositTest(amount, users);

        passGermination();
    }

    /**
     * @notice Deposits into Bean:ETH well and passes germination.
     * @param amount The amount of beans added to well, single-sided.
     */
    function depositLPAndPassGermination(
        uint256 amount,
        address well
    ) public returns (int96 stem, uint256 lpAmountOut) {
        // mint beans to user 1
        bean.mint(users[1], amount);
        // user 1 deposits bean into bean:eth well, first approve
        vm.prank(users[1]);
        bean.approve(well, type(uint256).max);

        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = amount;
        tokenAmountsIn[1] = 0;

        vm.prank(users[1]);
        lpAmountOut = IWell(well).addLiquidity(tokenAmountsIn, 0, users[1], type(uint256).max);

        // approve spending well token to beanstalk
        vm.prank(users[1]);
        MockToken(well).approve(BEANSTALK, type(uint256).max);

        vm.prank(users[1]);
        (, , int96 theStem) = bs.deposit(well, lpAmountOut, 0);

        stem = theStem;

        passGermination();
    }

    function beanToLPDoConvert(
        uint256 amount,
        int96 stem,
        address user
    ) public returns (int96 outputStem, uint256 outputAmount) {
        // do the convert

        // Create arrays for stem and amount. Tried just passing in [stem] and it's like nope.
        int96[] memory stems = new int96[](1);
        stems[0] = stem;

        AdvancedPipeCall[] memory beanToLPPipeCalls = createBeanToLPPipeCalls(
            amount,
            new AdvancedPipeCall[](0)
        );

        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;

        vm.resumeGasMetering();
        vm.prank(user);
        (outputStem, outputAmount, , , ) = pipelineConvert.pipelineConvert(
            BEAN, // input token
            stems, // stems
            amounts, // amount
            beanEthWell, // token out
            beanToLPPipeCalls // pipeData
        );
    }

    function beanToLPDoConvertWithStalkSlippage(
        uint256 amount,
        int96 stem,
        address user,
        int256 grownStalkSlippage
    ) public returns (int96 outputStem, uint256 outputAmount) {
        // do the convert

        // Create arrays for stem and amount. Tried just passing in [stem] and it's like nope.
        int96[] memory stems = new int96[](1);
        stems[0] = stem;

        AdvancedPipeCall[] memory beanToLPPipeCalls = createBeanToLPPipeCalls(
            amount,
            new AdvancedPipeCall[](0)
        );

        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;

        vm.resumeGasMetering();
        vm.prank(user);
        (outputStem, outputAmount, , , ) = pipelineConvert.pipelineConvertWithStalkSlippage(
            BEAN, // input token
            stems, // stems
            amounts, // amount
            beanEthWell, // token out
            grownStalkSlippage, // stalk slippage
            beanToLPPipeCalls // pipeData
        );
    }

    function lpToBeanDoConvert(
        uint256 lpAmountOut,
        int96 stem,
        address user
    ) public returns (int96 outputStem, uint256 outputAmount) {
        // Create arrays for stem and amount. Tried just passing in [stem] and it's like nope.
        int96[] memory stems = new int96[](1);
        stems[0] = stem;

        AdvancedPipeCall[] memory beanToLPPipeCalls = createLPToBeanPipeCalls(lpAmountOut);

        uint256[] memory amounts = new uint256[](1);
        amounts[0] = lpAmountOut;

        vm.resumeGasMetering();
        vm.prank(user);
        (outputStem, outputAmount, , , ) = pipelineConvert.pipelineConvert(
            beanEthWell, // input token
            stems, // stems
            amounts, // amount
            BEAN, // token out
            beanToLPPipeCalls // pipeData
        );
    }

    function getWellAmountOutForAddingBeans(uint256 amount) public view returns (uint256) {
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = amount;
        amounts[1] = 0;

        uint256 wellAmountOut = IWell(beanEthWell).getAddLiquidityOut(amounts);
        return wellAmountOut;
    }

    /**
     * Calculates LP out if Bean removed from one well and added to another.
     * @param amount Amount of LP token input
     * @param fromWell Well to pull liquidity from
     * @param toWell Well to add liquidity to
     */
    function getWellAmountOutFromLPtoLP(
        uint256 amount,
        address fromWell,
        address toWell
    ) public view returns (uint256) {
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = amount;
        amounts[1] = 0;

        uint256 wellRemovedBeans = IWell(fromWell).getRemoveLiquidityOneTokenOut(
            amount,
            IERC20(BEAN)
        );

        uint256[] memory addAmounts = new uint256[](2);
        addAmounts[0] = wellRemovedBeans;
        addAmounts[1] = 0;

        uint256 lpAmountOut = IWell(toWell).getAddLiquidityOut(addAmounts);
        return lpAmountOut;
    }

    function addEthToWell(address user, uint256 amount) public returns (uint256 lpAmountOut) {
        MockToken(WETH).mint(user, amount);

        vm.prank(user);
        MockToken(WETH).approve(beanEthWell, amount);

        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = 0;
        tokenAmountsIn[1] = amount;

        vm.prank(user);
        lpAmountOut = IWell(beanEthWell).addLiquidity(tokenAmountsIn, 0, user, type(uint256).max);

        // approve spending well token to beanstalk
        vm.prank(user);
        MockToken(beanEthWell).approve(BEANSTALK, type(uint256).max);
    }

    function removeEthFromWell(address user, uint256 amount) public returns (uint256 lpAmountOut) {
        MockToken(WETH).mint(user, amount);

        vm.prank(user);
        MockToken(WETH).approve(beanEthWell, amount);

        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = 0;
        tokenAmountsIn[1] = amount;

        vm.prank(user);
        lpAmountOut = IWell(beanEthWell).removeLiquidityOneToken(
            amount,
            IERC20(WETH),
            0,
            user,
            type(uint256).max
        );

        // approve spending well token to beanstalk
        vm.prank(user);
        MockToken(beanEthWell).approve(BEANSTALK, type(uint256).max);
    }

    /**
     * @notice Creates a pipeline calls for converting a bean to LP.
     * @param amountOfBean The amount of bean to pipelineConvert.
     * @param extraPipeCalls Any additional pipe calls to add to the pipeline.
     */
    function createBeanToLPPipeCalls(
        uint256 amountOfBean,
        AdvancedPipeCall[] memory extraPipeCalls
    ) internal view returns (AdvancedPipeCall[] memory output) {
        // first setup the pipeline calls

        // setup approve max call
        bytes memory approveEncoded = abi.encodeWithSelector(
            IERC20.approve.selector,
            beanEthWell,
            MAX_UINT256
        );

        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = amountOfBean;
        tokenAmountsIn[1] = 0;

        // encode Add liqudity.
        bytes memory addLiquidityEncoded = abi.encodeWithSelector(
            IWell.addLiquidity.selector,
            tokenAmountsIn, // tokenAmountsIn
            0, // min out
            PIPELINE, // recipient
            type(uint256).max // deadline
        );

        // Fabricate advancePipes:
        AdvancedPipeCall[] memory advancedPipeCalls = new AdvancedPipeCall[](100);

        uint256 callCounter = 0;

        // Action 0: approve the Bean-Eth well to spend pipeline's bean.
        advancedPipeCalls[callCounter++] = AdvancedPipeCall(
            BEAN, // target
            approveEncoded, // calldata
            abi.encode(0) // clipboard
        );

        // Action 2: Add One sided Liquidity into the well.
        advancedPipeCalls[callCounter++] = AdvancedPipeCall(
            beanEthWell, // target
            addLiquidityEncoded, // calldata
            abi.encode(0) // clipboard
        );

        // append any extra pipe calls
        for (uint j; j < extraPipeCalls.length; j++) {
            advancedPipeCalls[callCounter++] = extraPipeCalls[j];
        }

        assembly {
            mstore(advancedPipeCalls, callCounter)
        }

        return advancedPipeCalls;
    }

    function createBeanToLPPipeCallsUsingConvertCapacity(
        uint256 amount
    ) internal view returns (AdvancedPipeCall[] memory output) {
        // first setup the pipeline calls

        // setup approve max call
        bytes memory approveEncoded = abi.encodeWithSelector(
            IERC20.approve.selector,
            beanEthWell,
            MAX_UINT256
        );

        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = 0; // to be overwritten
        tokenAmountsIn[1] = 0;

        // encode Add liqudity.
        bytes memory addLiquidityEncoded = abi.encodeWithSelector(
            IWell.addLiquidity.selector,
            tokenAmountsIn, // tokenAmountsIn
            0, // min out
            PIPELINE, // recipient
            type(uint256).max // deadline
        );

        // encode get convert capacity for bean:eth well
        bytes memory getConvertCapacityEncoded = abi.encodeWithSelector(
            bs.getWellConvertCapacity.selector,
            beanEthWell
        );

        // encode returnLesser on the miscHelper
        bytes memory returnLesserEncoded = abi.encodeWithSelector(
            miscHelper.returnLesser.selector,
            0, // a, to be overwritten by clipboard
            amount // b
        );

        // Fabricate advancePipes:
        AdvancedPipeCall[] memory advancedPipeCalls = new AdvancedPipeCall[](100);

        uint256 callCounter = 0;

        // Action 0: approve the Bean-Eth well to spend pipeline's bean.
        advancedPipeCalls[callCounter++] = AdvancedPipeCall(
            BEAN, // target
            approveEncoded, // calldata
            abi.encode(0) // clipboard
        );

        // Action 1: get convert capacity for bean:eth well
        advancedPipeCalls[callCounter++] = AdvancedPipeCall(
            address(bs), // target
            getConvertCapacityEncoded, // calldata
            abi.encode(0) // clipboard
        );

        bytes memory clipboardReturnLesser = abi.encodePacked(
            bytes2(0x0100), // clipboard type 1
            uint80(1), // from result of call at index 1
            uint80(32), // take the first param
            uint80(36) // paste into the 1st 32 bytes of the clipboard (plus 4 bytes)
        );

        // Action 2: returnLesser of amount or convert capacity
        advancedPipeCalls[callCounter++] = AdvancedPipeCall(
            address(miscHelper), // target
            returnLesserEncoded, // calldata
            clipboardReturnLesser // clipboard
        );

        // returnDataItemIndex, copyIndex, pasteIndex
        bytes memory clipboardAddLiquidity = abi.encodePacked(
            bytes2(0x0100), // clipboard type 1
            uint80(2), // from result of call at index 2
            uint80(32), // take the first param
            uint80(196) // paste into the 6th 32 bytes of the clipboard
        );

        // Action 2: Add One sided Liquidity into the well.
        advancedPipeCalls[callCounter++] = AdvancedPipeCall(
            beanEthWell, // target
            addLiquidityEncoded, // calldata
            clipboardAddLiquidity // clipboard
        );

        assembly {
            mstore(advancedPipeCalls, callCounter)
        }

        return advancedPipeCalls;
    }

    function createLPToBeanPipeCalls(
        uint256 amountOfLP
    ) private view returns (AdvancedPipeCall[] memory output) {
        // setup approve max call
        bytes memory approveEncoded = abi.encodeWithSelector(
            IERC20.approve.selector,
            beanEthWell,
            MAX_UINT256
        );

        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = amountOfLP;
        tokenAmountsIn[1] = 0;

        // encode remove liqudity.
        bytes memory removeLiquidityEncoded = abi.encodeWithSelector(
            IWell.removeLiquidityOneToken.selector,
            amountOfLP, // tokenAmountsIn
            BEAN, // tokenOut
            0, // min out
            PIPELINE, // recipient
            type(uint256).max // deadline
        );

        // Fabricate advancePipes:
        AdvancedPipeCall[] memory advancedPipeCalls = new AdvancedPipeCall[](2);

        // Action 0: approve the Bean-Eth well to spend pipeline's bean.
        advancedPipeCalls[0] = AdvancedPipeCall(
            BEAN, // target
            approveEncoded, // calldata
            abi.encode(0) // clipboard
        );

        // Action 2: Remove One sided Liquidity into the well.
        advancedPipeCalls[1] = AdvancedPipeCall(
            beanEthWell, // target
            removeLiquidityEncoded, // calldata
            abi.encode(0) // clipboard
        );

        return advancedPipeCalls;
    }

    function createLPToLPPipeCalls(
        uint256 amountOfLP,
        address inputWell,
        address outputWell
    ) private pure returns (AdvancedPipeCall[] memory output) {
        // setup approve max call
        bytes memory approveEncoded = abi.encodeWithSelector(
            IERC20.approve.selector,
            outputWell,
            MAX_UINT256
        );

        // encode remove liqudity.
        bytes memory removeLiquidityEncoded = abi.encodeWithSelector(
            IWell.removeLiquidityOneToken.selector,
            amountOfLP, // lpAmountIn
            BEAN, // tokenOut
            0, // min out
            PIPELINE, // recipient
            type(uint256).max // deadline
        );

        uint256[] memory emptyAmountsIn = new uint256[](2);

        // encode add liquidity
        bytes memory addLiquidityEncoded = abi.encodeWithSelector(
            IWell.addLiquidity.selector,
            emptyAmountsIn, // to be pasted in
            0, // min out
            PIPELINE, // recipient
            type(uint256).max // deadline
        );

        // Fabricate advancePipes:
        AdvancedPipeCall[] memory advancedPipeCalls = new AdvancedPipeCall[](3);

        // Action 0: approve the Bean-Eth well to spend pipeline's bean.
        advancedPipeCalls[0] = AdvancedPipeCall(
            BEAN, // target
            approveEncoded, // calldata
            abi.encode(0) // clipboard
        );

        // Action 1: remove beans from well.
        advancedPipeCalls[1] = AdvancedPipeCall(
            inputWell, // target
            removeLiquidityEncoded, // calldata
            abi.encode(0) // clipboard
        );

        // returnDataItemIndex, copyIndex, pasteIndex
        bytes memory clipboard = abi.encodePacked(
            bytes2(0x0100), // clipboard type 1
            uint80(1), // from result of call at index 1
            uint80(32), // take the first param
            uint80(196) // paste into the 6th 32 bytes of the clipboard
        );

        // Action 2: add beans to wsteth:bean well.
        advancedPipeCalls[2] = AdvancedPipeCall(
            outputWell, // target
            addLiquidityEncoded, // calldata
            clipboard
        );

        return advancedPipeCalls;
    }

    function calculateDeltaBForWellAfterAddingBean(
        uint256 beansIn,
        address well
    ) public view virtual returns (int256 deltaB, uint256 lpOut) {
        // get reserves before swap
        uint256[] memory reserves = IWell(well).getReserves();

        // get index of bean token
        uint256 beanIndex = bs.getBeanIndex(IWell(well).tokens());

        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = beansIn;
        lpOut = IWell(well).getAddLiquidityOut(tokenAmountsIn);

        // add to bean index (no beans out on this one)
        reserves[beanIndex] = reserves[beanIndex].add(beansIn);
        // get new deltaB
        deltaB = bs.calculateDeltaBFromReserves(well, reserves, 0);
    }

    function calculateDeltaBForWellAfterAddingNonBean(
        uint256 amountIn,
        address well
    ) public view virtual returns (int256 deltaB, uint256 lpOut) {
        // get reserves before simulated swap
        uint256[] memory reserves = IWell(well).getReserves();

        (, uint256 nonBeanIndex) = bs.getNonBeanTokenAndIndexFromWell(well);
        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = 0;
        tokenAmountsIn[1] = amountIn;
        lpOut = IWell(well).getAddLiquidityOut(tokenAmountsIn);

        // add eth to reserves to be able to calculate new deltaB
        reserves[nonBeanIndex] = reserves[nonBeanIndex].add(amountIn);

        // get new deltaB
        deltaB = bs.calculateDeltaBFromReserves(well, reserves, 0);
    }

    // verifies there's no way to withdraw from a deposit without losing grown stalk
    function testWithdrawWithoutLosing() public {
        // users[1] is the attacker
        int96 stem;
        // Keep a positive-BDV dust remainder under either fee policy. The fee
        // integration fixture separately tests a two-unit, zero-BDV remainder.
        uint beanAmountToConvert = usePintoFeeWell() ? 100 : 2;
        uint beanAmountToWithdraw = 1000e6 - beanAmountToConvert;

        // manipulate well so we won't have a penalty applied
        setDeltaBforWell(int256(beanAmountToConvert), beanEthWell, WETH);
        stem = depositBeanAndPassGermination(beanAmountToConvert + beanAmountToWithdraw, users[1]);

        uint256 grownStalkBefore = bs.grownStalkForDeposit(users[1], BEAN, stem);

        // Create arrays for stem and amount
        int96[] memory stems = new int96[](1);
        stems[0] = stem;

        AdvancedPipeCall[] memory beanToLPPipeCalls = createBeanToLPPipeCallsExtractBeans(
            beanAmountToWithdraw,
            beanAmountToConvert
        );

        uint256[] memory amounts = new uint256[](1);
        amounts[0] = beanAmountToConvert + beanAmountToWithdraw;

        vm.prank(users[1]); // do this as user 1
        pipelineConvert.pipelineConvert(
            BEAN, // input token
            stems, // stems
            amounts, // amount
            beanEthWell, // token out
            beanToLPPipeCalls // pipeData
        );

        uint256 grownStalkAfter = bs.grownStalkForDeposit(users[1], BEAN, stem);
        assertLt(
            grownStalkAfter,
            grownStalkBefore,
            "grown stalk should be lower after extraction convert"
        );
    }

    function createBeanToLPPipeCallsExtractBeans(
        uint256 amountOfBeanTransferredOut,
        uint256 amountOfBeanConverted
    ) internal view returns (AdvancedPipeCall[] memory output) {
        // setup transfer to myself
        bytes memory transferEncoded = abi.encodeWithSelector(
            IERC20.transfer.selector,
            users[1],
            amountOfBeanTransferredOut
        );

        // setup approve max call
        bytes memory approveEncoded = abi.encodeWithSelector(
            IERC20.approve.selector,
            beanEthWell,
            MAX_UINT256
        );

        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = amountOfBeanConverted;
        tokenAmountsIn[1] = 0;

        // encode Add liqudity.
        bytes memory addLiquidityEncoded = abi.encodeWithSelector(
            IWell.addLiquidity.selector,
            tokenAmountsIn, // tokenAmountsIn
            0, // min out
            PIPELINE, // recipient
            type(uint256).max // deadline
        );

        // Fabricate advancePipes:
        AdvancedPipeCall[] memory advancedPipeCalls = new AdvancedPipeCall[](100);

        uint256 callCounter = 0;

        // Action 0: approve the Bean-Eth well to spend pipeline's bean.
        advancedPipeCalls[callCounter++] = AdvancedPipeCall(
            BEAN, // target
            transferEncoded, // calldata
            abi.encode(0) // clipboard
        );

        // Action 0: approve the Bean-Eth well to spend pipeline's bean.
        advancedPipeCalls[callCounter++] = AdvancedPipeCall(
            BEAN, // target
            approveEncoded, // calldata
            abi.encode(0) // clipboard
        );

        // Action 2: Add One sided Liquidity into the well.
        advancedPipeCalls[callCounter++] = AdvancedPipeCall(
            beanEthWell, // target
            addLiquidityEncoded, // calldata
            abi.encode(0) // clipboard
        );

        assembly {
            mstore(advancedPipeCalls, callCounter)
        }

        return advancedPipeCalls;
    }
}
