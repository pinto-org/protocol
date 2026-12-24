// SPDX-License-Identifier: MIT
pragma solidity >=0.6.0 <0.9.0;
pragma abicoder v2;

import {TestHelper, IMockFBeanstalk, MockToken, C, IWell} from "test/foundry/utils/TestHelper.sol";
import {MockChainlinkAggregator} from "contracts/mocks/MockChainlinkAggregator.sol";
import {MockLiquidityWeight} from "contracts/mocks/MockLiquidityWeight.sol";
import {GaugePriceThreshold} from "contracts/ecosystem/gaugePoints/GaugePriceThreshold.sol";

/**
 * @notice Tests the functionality of the gauge.
 */
contract GaugeTest is TestHelper {
    event UpdatedSeedGaugeSettings(IMockFBeanstalk.EvaluationParameters);
    event BeanToMaxLpGpPerBdvRatioChange(uint256 indexed season, uint256 caseId, int80 absChange);

    // Interfaces.
    MockLiquidityWeight mlw = MockLiquidityWeight(BEANSTALK);
    GaugePriceThreshold gpP;

    function setUp() public {
        initializeBeanstalkTestState(true, false);

        // deploy mockLiquidityWeight contract for testing.
        mlw = new MockLiquidityWeight(0.5e18);

        // deploy GaugePriceThreshold contract for WETH, with a price threshold of 500 USD,
        // and a gaugePoint of 10.
        gpP = new GaugePriceThreshold(BEANSTALK, WETH, 500e6, 10e18);
    }

    ////////////////////// BEAN TO MAX LP RATIO //////////////////////

    /**
     * @notice the bean to max LP ratio should never go below 0%.
     */
    function test_beanToMaxLpMin(uint256 initBeanToMaxLPRatio, uint256 caseId) public {
        initBeanToMaxLPRatio = bound(initBeanToMaxLPRatio, 0, 1e18 - 1);

        // create caseId such that BeanToMaxLP always decreases. See {LibEvaluate}.
        caseId = bound(caseId, 0, 143);
        uint256 foo = caseId % 9;
        if (foo < 3) caseId = caseId + (3 - foo);

        // set the bean to max lp to < 1 point.
        season.setBeanToMaxLpGpPerBdvRatio(uint128(initBeanToMaxLPRatio));

        // iterate through the sunrise with the case.
        vm.expectEmit();
        emit BeanToMaxLpGpPerBdvRatioChange(
            bs.season() + 1,
            caseId,
            -int80(uint80(initBeanToMaxLPRatio))
        );
        season.seedGaugeSunSunrise(0, caseId);

        assertEq(bs.getBeanToMaxLpGpPerBdvRatio(), 0);
    }

    /**
     * @notice the bean to max LP ratio should never exceed 100%.
     */
    function test_beanToMaxLpMax(uint256 initBeanToMaxLPRatio, uint256 caseId) public {
        initBeanToMaxLPRatio = bound(initBeanToMaxLPRatio, 99e18, 100e18 - 1);

        // create caseId such that BeanToMaxLP always increases. See {LibEvaluate}.
        caseId = bound(caseId, 72, 143);
        uint256 foo = caseId % 9;
        if (foo > 2) caseId = caseId - foo;

        // set the bean to max lp to < 1 point.
        season.setBeanToMaxLpGpPerBdvRatio(uint128(initBeanToMaxLPRatio));

        // iterate through the sunrise with the case.
        vm.expectEmit();
        emit BeanToMaxLpGpPerBdvRatioChange(
            bs.season() + 1,
            caseId,
            100e18 - int80(uint80(initBeanToMaxLPRatio))
        );
        season.seedGaugeSunSunrise(0, caseId);

        assertEq(bs.getBeanToMaxLpGpPerBdvRatio(), 100e18);
    }

    ////////////////////// BEAN TO MAX LP SCALAR //////////////////////

    /**
     * @notice verifies that the bean to max LP properly scales up.
     * @dev these tests verify the specific scalar implementation.
     * Changing the scalar implementation will most likely break these tests.
     * See {LibSeedGauge.getBeanToMaxLpGpPerBdvRatioScaled}.
     */
    function test_beanToMaxLP_scaled(
        uint256 initBeanToMaxLPRatio,
        uint256 beanMaxLpRatioChange
    ) public {
        initBeanToMaxLPRatio = bound(initBeanToMaxLPRatio, 0, 100e18);
        bs.setBeanToMaxLpGpPerBdvRatio(uint128(initBeanToMaxLPRatio));
        uint256 scaledRatio = bs.getBeanToMaxLpGpPerBdvRatioScaled();
        uint256 minBeanMaxLpGpPerBdvRatio = bs.getMinBeanMaxLpGpPerBdvRatio();
        uint256 maxBeanMaxLpGpPerBdvRatio = bs.getMaxBeanMaxLpGpPerBdvRatio();

        // scaled ratio should never fall below 50%.
        assertGe(scaledRatio, minBeanMaxLpGpPerBdvRatio);

        // scaled ratio should never exceed 150%.
        assertLe(scaledRatio, maxBeanMaxLpGpPerBdvRatio);

        // With the new max of 150%, the scaling formula has changed
        // The scaledRatio now increases by 1% for every 1% increase in initBeanToMaxLPRatio
        // Starting from 50% at 0 and reaching 150% at 100%
        assertEq(scaledRatio, minBeanMaxLpGpPerBdvRatio + initBeanToMaxLPRatio);
    }

    ////////////////////// L2SR //////////////////////

    /**
     * @notice verifies getters with no liquidity.
     */
    function test_L2SRNoLiquidity(uint256 index) public {
        bean.mint(users[0], 100e6);
        address[] memory whitelistedWellTokens = bs.getWhitelistedWellLpTokens();
        index = bound(index, 0, whitelistedWellTokens.length - 1);
        address well = whitelistedWellTokens[index];
        assertEq(bs.getLiquidityToSupplyRatio(), 0, "invalid liq to supply ratio");
        assertEq(bs.getTwaLiquidityForWell(well), 0, "invalid twa liq for well");
        assertEq(bs.getWeightedTwaLiquidityForWell(well), 0, "invalid weighted twa liq for well");
        assertEq(bs.getTotalUsdLiquidity(), 0, "invalid total liq");
        assertEq(bs.getTotalWeightedUsdLiquidity(), 0, "invalid total weighted liq");
    }

    /**
     * @notice verifies getters with no supply.
     */
    function test_L2SRNoSupply() public view {
        assertEq(bs.getLiquidityToSupplyRatio(), 0, "invalid liq to supply ratio");
        assertEq(bs.getTotalUsdLiquidity(), 0, "invalid total liq");
        assertEq(bs.getTotalWeightedUsdLiquidity(), 0, "invalid total weighted liq");
    }

    /**
     * @notice verifies L2SR functionality.
     */
    function test_L2SR_func(uint256 nonBeanAmount, uint256 beansIssued) public {
        vm.pauseGasMetering();
        address[] memory whitelistedWellTokens = bs.getWhitelistedWellLpTokens();
        beansIssued = bound(beansIssued, 0, type(uint128).max);
        uint256 totalNonBeanValue;
        for (uint i; i < whitelistedWellTokens.length; i++) {
            address well = whitelistedWellTokens[i];
            nonBeanAmount = bound(nonBeanAmount, 1e18, type(uint80).max);
            totalNonBeanValue += addLiquidityAndReturnNonBeanValue(well, nonBeanAmount);

            // hash to output different beans for next loop.
            nonBeanAmount = uint256(keccak256(abi.encode(nonBeanAmount)));
        }
        vm.resumeGasMetering();
        assertEq(bs.getTotalUsdLiquidity(), totalNonBeanValue);
        uint256 l2sr = bs.getLiquidityToSupplyRatio();
        // all beans are in the pool, and thus should have a ~100% L2SR (small imprecision due to rounding).
        assertGe(l2sr, 1e18, "l2sr < 1e18");
        assertApproxEqRel(l2sr, 1e18, 1e8, "invalid l2sr");

        uint256 snapshot = vm.snapshot();

        // verify L2SR decreases with an increase in bean supply.
        bean.mint(users[1], beansIssued);
        uint256 l2srIncreasedBeans = bs.getLiquidityToSupplyRatio();
        assertLe(l2srIncreasedBeans, l2sr, "l2sr did not decrease");

        // verify L2SR increases with an decrease in bean supply.
        vm.prank(users[1]);
        bean.burn(beansIssued);
        assertGe(bs.getLiquidityToSupplyRatio(), l2srIncreasedBeans, "l2sr did not increase");
    }

    /**
     * @notice verifies L2SR functionality, updates weight.
     */
    function test_liquidityWeightUpdate(uint256 rand) public {
        address[] memory whitelistedWellTokens = bs.getWhitelistedWellLpTokens();
        rand = bound(rand, 0, whitelistedWellTokens.length - 1);
        uint256 totalNonBeanValue;
        for (uint i; i < whitelistedWellTokens.length; i++) {
            address well = whitelistedWellTokens[i];
            totalNonBeanValue += addLiquidityAndReturnNonBeanValue(well, 10e18);
        }
        assertEq(bs.getTotalWeightedUsdLiquidity(), totalNonBeanValue);

        // update liquidityWeight.
        bs.mockUpdateLiquidityWeight(
            whitelistedWellTokens[rand],
            address(mlw),
            0x00,
            mlw.getLiquidityWeight.selector,
            new bytes(0)
        );

        // 1 out of 2 whitelisted lp tokens should have updated weight.
        // mockLiquidityWeight has a 50% reduction in weight. total Weighted value should decrease by 25%.
        assertEq(bs.getTotalWeightedUsdLiquidity(), (totalNonBeanValue * 3) / 4);
        assertApproxEqRel(bs.getLiquidityToSupplyRatio(), 0.75e18, 0.01e6);
    }

    ////////////////////// AVERAGE GROWN STALK PER BDV PER SEASON //////////////////////

    /**
     * @notice verifies that the average grown stalk per season does not change if the season is less than the catchup season.
     */
    function test_avgGrownStalkPerBdv_noChange(uint256 season) public {
        season = bound(season, 0, bs.getTargetSeasonsToCatchUp() - 1);
        uint256 initialAvgGrownStalkPerBdvPerSeason = bs.getAverageGrownStalkPerBdvPerSeason();
        depositForUser(users[1], BEAN, 100e6);

        bs.fastForward(uint32(season));

        // the user must mow as unmowed grown stalk cannot be tracked.
        vm.prank(users[1]);
        bs.mow(users[1], BEAN);
        // attempt to update average grown stalk per bdv per season (done during the sunrise function).
        bs.mockUpdateAverageGrownStalkPerBdvPerSeason();

        assertEq(
            uint256(bs.getAverageGrownStalkPerBdvPerSeason()),
            initialAvgGrownStalkPerBdvPerSeason
        );
    }

    /**
     * @notice verifies that the average grown stalk per season changes after the catchup season.
     */
    function test_avgGrownStalkPerBdv_changes(uint256 season) public {
        // season is capped to uint32 max - 1.
        season = bound(season, bs.getTargetSeasonsToCatchUp(), type(uint32).max - 1);
        depositForUser(users[1], BEAN, 100e6);

        bs.fastForward(uint32(season));

        // the user must mow as unmowed grown stalk cannot be tracked.
        vm.prank(users[1]);
        bs.mow(users[1], BEAN);
        // update average grown stalk per bdv per season (done during the gauge portion of sunrise).
        bs.mockUpdateAverageGrownStalkPerBdvPerSeason();

        // verify that the averageGrownStalkPerBdvPerSeason has increased.
        // note: beanstalk initializes the averageGrownStalkPerBdvPerSeason to 3e6,
        // but assumes a 50/50 split between bean/lp deposits. Thus, the actual average is 2e6.
        assertGe(uint256(bs.getAverageGrownStalkPerBdvPerSeason()), 2e6);
    }

    // oracle failure //

    /**
     * @notice verfies seed system skips upon an oracle failure.
     */
    function test_seedGauge_oracleFailure() public {
        uint256 initBeanToMaxLpRatio = bs.getBeanToMaxLpGpPerBdvRatio();
        uint256 initBeanEthGaugePoints = bs.getGaugePoints(BEAN_ETH_WELL);
        uint256 initBeanSeeds = bs.tokenSettings(BEAN).stalkEarnedPerSeason;
        uint256 initBeanEthSeeds = bs.tokenSettings(BEAN_ETH_WELL).stalkEarnedPerSeason;

        // set oracle failure, verify unchanged values.
        MockChainlinkAggregator(ETH_USD_CHAINLINK_PRICE_AGGREGATOR).setOracleFailure();
        MockChainlinkAggregator(WSTETH_ETH_CHAINLINK_PRICE_AGGREGATOR).setOracleFailure();

        assertEq(bs.getBeanToMaxLpGpPerBdvRatio(), initBeanToMaxLpRatio);
        assertEq(bs.getGaugePoints(BEAN_ETH_WELL), initBeanEthGaugePoints);
        assertEq(bs.tokenSettings(BEAN).stalkEarnedPerSeason, initBeanSeeds);
        assertEq(bs.tokenSettings(BEAN_ETH_WELL).stalkEarnedPerSeason, initBeanEthSeeds);
    }

    ////////////////////// BEAN <> 1 LP GAUGE //////////////////////

    /**
     * When beanstalk has 1 LP token whitelisted, the gauge system adjusts
     * the bean and lp seeds based on:
     * 1: the average grown stalk per bdv per season.
     * 2: the beanToMaxLpRatio.
     * @dev Given season < catchup season, the averageGrownStalkPerBdvPerSeason is static. See {test_avgGrownStalkPerBdv_changes}
     */
    function testDistroGaugeBeanToLp(
        uint256 beanToMaxLpRatio,
        uint256 avgGsPerBdvPerSeason
    ) public {
        address wellToken = initBeanToLp();
        // bound beanToMaxLpRatio.
        beanToMaxLpRatio = bound(beanToMaxLpRatio, 0, 100e18);
        // bound averageGrownStalkPerBdvPerSeason to reasonable values.
        // note: the bounds are limited by the ∆ seeds between seasons (cannot exceed int32.max, ~8 seeds).
        avgGsPerBdvPerSeason = bound(avgGsPerBdvPerSeason, 3e12, 10e12);

        // set values.
        bs.mockSetAverageGrownStalkPerBdvPerSeason(uint128(avgGsPerBdvPerSeason));
        bs.setBeanToMaxLpGpPerBdvRatio(uint128(beanToMaxLpRatio));

        // init values:
        IMockFBeanstalk.AssetSettings memory lpSettings = bs.tokenSettings(wellToken);
        // step gauge:
        bs.mockStepGauge();

        // assertions.
        IMockFBeanstalk.AssetSettings memory postBeanSettings = bs.tokenSettings(BEAN);
        IMockFBeanstalk.AssetSettings memory postLpSettings = bs.tokenSettings(wellToken);

        // verify that the gauge points remain unchanged.
        assertEq(
            uint256(postLpSettings.gaugePoints),
            bs.getMaxTotalGaugePoints(),
            "invalid lp gauge points"
        );

        // verify bean seeds never exceed 150% of lp seeds (tolerance of 1))
        assertGe(
            ((uint256(postLpSettings.stalkEarnedPerSeason) * 150) / 100) + 1,
            uint256(postBeanSettings.stalkEarnedPerSeason),
            "bean seeds > lp seeds"
        );

        // verify that the bean seeds are adjusted based on the beanToMaxLpRatio.
        uint256 calcBeanToLpRatio = (uint256(postBeanSettings.stalkEarnedPerSeason) * 100e18) /
            postLpSettings.stalkEarnedPerSeason;
        uint256 targetRatio = bs.getBeanToMaxLpGpPerBdvRatioScaled();

        // precise within 1e-6%.
        assertApproxEqRel(calcBeanToLpRatio, targetRatio, 1e12);

        // verify that the seeds were properly calculated.
        // bean bdv * bean seeds + LP bdv * LP seeds = total stalk Issued this season.
        // total Stalk issued = averageGrownStalkPerBdvPerSeason * total bdv.
        uint256 beanBDV = bs.getTotalDepositedBdv(BEAN);
        uint256 lpBDV = bs.getTotalDepositedBdv(wellToken);
        uint256 totalBdv = beanBDV + lpBDV;
        uint256 beanStalk = beanBDV * postBeanSettings.stalkEarnedPerSeason;
        uint256 lpStalk = lpBDV * postLpSettings.stalkEarnedPerSeason;
        uint256 totalStalk = (beanStalk + lpStalk);
        // precise within 1e-12%.
        // note: with the stalk Precision update, totalBdv * avgGsPerBdvPerSeason needs to be divided by 1e6,
        // as `avgGsPerBdvPerSeason` is seeds, but seeds only has 6 decimal precision, whereas Gs/bdv has 12 decimal precision.
        assertApproxEqRel(
            totalStalk,
            (totalBdv * avgGsPerBdvPerSeason) / 1e6,
            1e12,
            "invalid distribution"
        );

        // rounding should occur such that totalBdv * avgGsPerBdvPerSeason > totalStalk.
        assertLe(totalStalk, totalBdv * avgGsPerBdvPerSeason, "calcTotalStalk > totalStalk");
    }

    ////////////////////// BEAN <> N LP GAUGE //////////////////////

    function testEmptyWellKeepsStoredGaugePointsOutsideActiveBudget() public {
        address[] memory wells = bs.getWhitelistedWellLpTokens();
        address activeWell = wells[0];
        address emptyWell = wells[1];
        depositForUser(users[1], activeWell, 1 ether);
        passGermination();

        uint256 emptyWellPoints = bs.getGaugePoints(emptyWell);
        uint256 gaugePointBudget = bs.getMaxTotalGaugePoints();
        assertGt(emptyWellPoints, 0);
        assertGt(bs.getTotalDepositedBdv(activeWell), 0);
        assertEq(bs.getTotalDepositedBdv(emptyWell), 0);

        bs.stepSeedGauge();

        assertEq(bs.getGaugePoints(activeWell), gaugePointBudget);
        assertEq(bs.getGaugePoints(emptyWell), emptyWellPoints);
        assertEq(bs.getGaugePointsPerBdvForWell(emptyWell), 0);
        assertEq(bs.tokenSettings(emptyWell).stalkEarnedPerSeason, 1);
        assertEq(
            bs.getGrownStalkIssuedPerGp(),
            (bs.getGrownStalkIssuedPerSeason() * 1e18) / gaugePointBudget
        );
    }

    function testDustWellKeepsStoredGaugePoints() public {
        address[] memory wells = bs.getWhitelistedWellLpTokens();
        address activeWell = wells[0];
        address dustWell = wells[1];
        depositForUser(users[1], activeWell, 1 ether);
        // Deposit normally, then withdraw all but a dust balance of LP.
        int96 dustStem = bs.stemTipForToken(dustWell);
        uint256 dustLp = depositForUser(users[2], dustWell, 1 ether);
        vm.prank(users[2]);
        bs.withdrawDeposit(dustWell, dustStem, dustLp - dustLp / 1e9, 0);
        passGermination();

        uint256 dustBdv = bs.getTotalDepositedBdv(dustWell);
        uint256 totalBdv = bs.getTotalDepositedBdv(activeWell) + dustBdv;
        // The dust Well holds BDV, but its percentage share rounds to zero.
        assertGt(dustBdv, 0, "dust Well has BDV");
        assertEq((dustBdv * 100e6) / totalBdv, 0, "dust share rounds to zero");

        uint256 dustWellPoints = bs.getGaugePoints(dustWell);
        assertGt(dustWellPoints, 0);

        bs.stepSeedGauge();

        assertEq(bs.getGaugePoints(activeWell), bs.getMaxTotalGaugePoints());
        assertEq(bs.getGaugePoints(dustWell), dustWellPoints, "dust Well keeps its points");
        assertEq(bs.getGaugePointsPerBdvForWell(dustWell), 0);
    }

    /// @dev A Well below the minimum share must not set the Seeds of the other LP tokens.
    function testWellBelowMinimumShareDoesNotTakeSeeds() public {
        address[] memory wells = bs.getWhitelistedWellLpTokens();
        address user = users[2];
        depositForUser(users[1], wells[0], 1000 ether);
        int96 stem = bs.stemTipForToken(wells[1]);
        uint256 lp = depositForUser(user, wells[1], 1000 ether);
        passGermination();
        bs.stepSeedGauge();
        uint256 seeds = bs.tokenSettings(wells[0]).stalkEarnedPerSeason;

        // Withdraw until slightly more than 1% of the LP BDV is left: the Well still counts.
        vm.prank(user);
        bs.withdrawDeposit(wells[1], stem, lp - (lp * 102) / 10000, 0);
        assertGt(_shareOfLpBdv(wells), 1e6);
        uint256 snapshot = vm.snapshotState();
        bs.stepSeedGauge();
        assertGt(bs.getGaugePointsPerBdvForWell(wells[1]), 0);
        assertGt(bs.tokenSettings(wells[1]).stalkEarnedPerSeason, 1);
        vm.revertToState(snapshot);

        // Slightly less than 1%: like an empty Well.
        uint256 points = bs.getGaugePoints(wells[1]);
        vm.prank(user);
        bs.withdrawDeposit(wells[1], stem, (lp * 4) / 10000, 0);
        assertLt(_shareOfLpBdv(wells), 1e6);
        assertGt(_shareOfLpBdv(wells), 0.97e6);
        assertEq(bs.getGaugePointsWithParams(wells[1]), points);
        bs.stepSeedGauge();
        assertEq(bs.getGaugePointsPerBdvForWell(wells[1]), 0);
        assertEq(bs.getGaugePoints(wells[1]), points, "keeps its points");
        assertEq(bs.tokenSettings(wells[1]).stalkEarnedPerSeason, 1);
        assertEq(bs.getGaugePoints(wells[0]), bs.getMaxTotalGaugePoints());
        assertGe(bs.tokenSettings(wells[0]).stalkEarnedPerSeason, seeds, "other Well keeps Seeds");
    }

    /// @dev Share of `wells[1]` in the LP BDV of two Wells, 1e6 = 1%.
    function _shareOfLpBdv(address[] memory wells) private view returns (uint256) {
        uint256 bdv = bs.getTotalDepositedBdv(wells[1]);
        return (bdv * 100e6) / (bdv + bs.getTotalDepositedBdv(wells[0]));
    }

    /// @dev A dust Well is treated exactly like an empty one: other Wells' new points are
    /// the same whether the third Well holds dust or nothing.
    function testDustWellDoesNotAffectOtherWellsAllocation() public {
        deployExtraWells(true, false);
        addLiquidityToWell(BEAN_USDC_WELL, 10_000e6, 10_000e6);
        _whitelistLikeExistingWell(BEAN_USDC_WELL, USDC_USD_CHAINLINK_PRICE_AGGREGATOR);
        // Oracle-backed USD prices for every Well are needed before the gauge updates.
        season.siloSunrise(0);
        address[] memory wells = bs.getWhitelistedWellLpTokens();
        assertEq(wells.length, 3, "needs three Wells");
        assertEq(wells[2], BEAN_USDC_WELL);
        // Give the three Wells targets that sum to 100%.
        uint64[3] memory targets = [uint64(30e6), 30e6, 40e6];
        for (uint256 i; i < 3; ++i) {
            IMockFBeanstalk.AssetSettings memory settings = bs.tokenSettings(wells[i]);
            vm.prank(deployer);
            bs.updateGaugeForToken(
                wells[i],
                targets[i],
                settings.gaugePointImplementation,
                settings.liquidityWeightImplementation
            );
        }
        depositForUser(users[1], wells[0], 1 ether);
        depositForUser(users[1], wells[1], 3 ether);
        int96 dustStem = bs.stemTipForToken(wells[2]);
        uint256 dustLp = depositForUser(users[2], wells[2], 1000e6);
        uint256 dustLeft = dustLp / 1e9;
        vm.prank(users[2]);
        bs.withdrawDeposit(wells[2], dustStem, dustLp - dustLeft, 0);
        passGermination();
        assertGt(bs.getTotalDepositedBdv(wells[2]), 0, "dust Well has BDV");

        uint256 previewWithDust0 = bs.getGaugePointsWithParams(wells[0]);
        uint256 previewWithDust1 = bs.getGaugePointsWithParams(wells[1]);
        assertEq(
            bs.getGaugePointsWithParams(wells[2]),
            bs.getGaugePoints(wells[2]),
            "dust Well keeps stored points in preview"
        );

        uint256 snapshot = vm.snapshotState();
        bs.stepSeedGauge();
        uint256 withDust0 = bs.getGaugePoints(wells[0]);
        uint256 withDust1 = bs.getGaugePoints(wells[1]);
        vm.revertToState(snapshot);

        vm.prank(users[2]);
        bs.withdrawDeposit(wells[2], dustStem, dustLeft, 0);
        assertEq(bs.getTotalDepositedBdv(wells[2]), 0, "third Well empty");
        assertEq(
            previewWithDust0,
            bs.getGaugePointsWithParams(wells[0]),
            "first Well preview unaffected by dust"
        );
        assertEq(
            previewWithDust1,
            bs.getGaugePointsWithParams(wells[1]),
            "second Well preview unaffected by dust"
        );
        bs.stepSeedGauge();

        assertEq(withDust0, bs.getGaugePoints(wells[0]), "first Well unaffected by dust");
        assertEq(withDust1, bs.getGaugePoints(wells[1]), "second Well unaffected by dust");
    }

    /// @dev With two equally sized active Wells targeting 30% each and a dust Well targeting 40%,
    /// both `getGaugePointsWithParams` and Sunrise normalize the active targets to 50% each so
    /// neither active Well is predicted to decrease.
    function testGaugePreviewNormalizesActiveTargetsWhenDustWellPresent() public {
        deployExtraWells(true, false);
        addLiquidityToWell(BEAN_USDC_WELL, 10_000e6, 10_000e6);
        _whitelistLikeExistingWell(BEAN_USDC_WELL, USDC_USD_CHAINLINK_PRICE_AGGREGATOR);
        season.siloSunrise(0);
        address[] memory wells = bs.getWhitelistedWellLpTokens();
        assertEq(wells.length, 3, "needs three Wells");

        uint64[3] memory targets = [uint64(30e6), 30e6, 40e6];
        for (uint256 i; i < 3; ++i) {
            IMockFBeanstalk.AssetSettings memory settings = bs.tokenSettings(wells[i]);
            vm.prank(deployer);
            bs.updateGaugeForToken(
                wells[i],
                targets[i],
                settings.gaugePointImplementation,
                settings.liquidityWeightImplementation
            );
        }

        // Deposit equal BDV into the two active Wells (50% / 50% active share).
        {
            depositForUser(users[1], wells[0], 1 ether);
            depositForUser(users[1], wells[1], 1 ether);

            int96 dustStem = bs.stemTipForToken(wells[2]);
            uint256 dustLp = depositForUser(users[2], wells[2], 1000e6);
            vm.prank(users[2]);
            bs.withdrawDeposit(wells[2], dustStem, dustLp - dustLp / 1e9, 0);
            passGermination();
        }

        {
            uint256 bdv0 = bs.getTotalDepositedBdv(wells[0]);
            uint256 bdv1 = bs.getTotalDepositedBdv(wells[1]);
            uint256 dustBdv = bs.getTotalDepositedBdv(wells[2]);
            assertGt(dustBdv, 0, "dust Well has BDV");
            assertEq((dustBdv * 100e6) / (bdv0 + bdv1 + dustBdv), 0, "dust share rounds to zero");
            assertApproxEqAbs(
                (bdv0 * 100e6) / (bdv0 + bdv1),
                50e6,
                1,
                "well 0 at 50% active share"
            );
            assertApproxEqAbs(
                (bdv1 * 100e6) / (bdv0 + bdv1),
                50e6,
                1,
                "well 1 at 50% active share"
            );
        }

        uint256 gpBefore0 = bs.getGaugePoints(wells[0]);
        uint256 gpBefore1 = bs.getGaugePoints(wells[1]);
        uint256 gpBeforeDust = bs.getGaugePoints(wells[2]);

        // Preview normalizes active targets (30% / 60% = 50%), leaving both active Wells unchanged.
        assertEq(
            bs.getGaugePointsWithParams(wells[0]),
            gpBefore0,
            "well 0 preview matches 50% normalized target"
        );
        assertEq(
            bs.getGaugePointsWithParams(wells[1]),
            gpBefore1,
            "well 1 preview matches 50% normalized target"
        );
        assertEq(
            bs.getGaugePointsWithParams(wells[2]),
            gpBeforeDust,
            "dust Well preview preserves stored points"
        );

        bs.stepSeedGauge();
        uint256 halfMax = bs.getMaxTotalGaugePoints() / 2;
        assertEq(bs.getGaugePoints(wells[0]), halfMax, "well 0 normalized to 50% of budget");
        assertEq(bs.getGaugePoints(wells[1]), halfMax, "well 1 normalized to 50% of budget");
        assertEq(bs.getGaugePoints(wells[2]), gpBeforeDust, "dust Well unchanged at Sunrise");

        // Once normalized, preview and a subsequent Sunrise both keep each active Well at 50%.
        assertEq(bs.getGaugePointsWithParams(wells[0]), halfMax, "well 0 preview stays at 50%");
        assertEq(bs.getGaugePointsWithParams(wells[1]), halfMax, "well 1 preview stays at 50%");
        bs.stepSeedGauge();
        assertEq(bs.getGaugePoints(wells[0]), halfMax, "well 0 unchanged on next Sunrise");
        assertEq(bs.getGaugePoints(wells[1]), halfMax, "well 1 unchanged on next Sunrise");
        assertEq(bs.getGaugePoints(wells[2]), gpBeforeDust, "dust Well still unchanged");
    }

    /// @dev Sunrise must succeed when the only positive-target Well holds dust (rounded to 0%
    /// BDV share) and the remaining active Well has a 0% target.
    function testSunriseSucceedsWhenDustLeavesOnlyZeroTargetWellActive() public {
        address[] memory wells = bs.getWhitelistedWellLpTokens();
        address zeroTargetWell = wells[0];
        address dustWell = wells[1];

        IMockFBeanstalk.AssetSettings memory zeroSettings = bs.tokenSettings(zeroTargetWell);
        IMockFBeanstalk.AssetSettings memory dustSettings = bs.tokenSettings(dustWell);
        vm.startPrank(deployer);
        bs.updateGaugeForToken(
            zeroTargetWell,
            0,
            zeroSettings.gaugePointImplementation,
            zeroSettings.liquidityWeightImplementation
        );
        bs.updateGaugeForToken(
            dustWell,
            100e6,
            dustSettings.gaugePointImplementation,
            dustSettings.liquidityWeightImplementation
        );
        vm.stopPrank();

        depositForUser(users[1], zeroTargetWell, 1 ether);
        int96 dustStem = bs.stemTipForToken(dustWell);
        uint256 dustLp = depositForUser(users[2], dustWell, 1 ether);
        vm.prank(users[2]);
        bs.withdrawDeposit(dustWell, dustStem, dustLp - dustLp / 1e9, 0);
        passGermination();

        uint256 dustBdv = bs.getTotalDepositedBdv(dustWell);
        uint256 totalBdv = bs.getTotalDepositedBdv(zeroTargetWell) + dustBdv;
        assertGt(dustBdv, 0, "dust Well has BDV");
        assertEq((dustBdv * 100e6) / totalBdv, 0, "dust share rounds to zero");

        uint256 seasonBefore = bs.season();
        uint256 zeroTargetGpBefore = bs.getGaugePoints(zeroTargetWell);
        uint256 dustGpBefore = bs.getGaugePoints(dustWell);
        uint256 zeroTargetSeedsBefore = bs.tokenSettings(zeroTargetWell).stalkEarnedPerSeason;
        uint256 beanSeedsBefore = bs.tokenSettings(BEAN).stalkEarnedPerSeason;

        assertEq(
            bs.getGaugePointsWithParams(zeroTargetWell),
            zeroTargetGpBefore,
            "preview skips without dividing by zero"
        );

        warpToNextSeasonAndUpdateOracles();
        bs.gm(users[1], 0);

        assertEq(bs.season(), seasonBefore + 1, "Sunrise should advance season");
        assertEq(bs.getGaugePoints(zeroTargetWell), zeroTargetGpBefore, "zero-target GP preserved");
        assertEq(bs.getGaugePoints(dustWell), dustGpBefore, "dust Well GP preserved");
        assertEq(
            bs.tokenSettings(zeroTargetWell).stalkEarnedPerSeason,
            zeroTargetSeedsBefore,
            "LP seeds preserved when gauge skipped"
        );
        assertEq(
            bs.tokenSettings(BEAN).stalkEarnedPerSeason,
            beanSeedsBefore,
            "Bean seeds preserved when gauge skipped"
        );
    }

    /// @dev A Well that was empty for a Season keeps its stored gauge points and immediately
    /// earns above-minimum growth when it re-enters inside the target deadband.
    function testEmptyWellReentryInsideDeadbandEarnsAboveMinimumGrowth() public {
        address[] memory wells = bs.getWhitelistedWellLpTokens();
        address activeWell = wells[0];
        address returningWell = wells[1];

        // Configure equal 50/50 targets so equal deposits land squarely inside the 10% deadband.
        for (uint256 i; i < 2; ++i) {
            IMockFBeanstalk.AssetSettings memory settings = bs.tokenSettings(wells[i]);
            vm.prank(deployer);
            bs.updateGaugeForToken(
                wells[i],
                50e6,
                settings.gaugePointImplementation,
                settings.liquidityWeightImplementation
            );
        }

        depositForUser(users[1], activeWell, 1 ether);
        passGermination();
        assertEq(bs.getTotalDepositedBdv(returningWell), 0, "returning Well starts empty");

        // Run a Season while returningWell is empty.
        bs.stepSeedGauge();
        uint256 retainedPoints = bs.getGaugePoints(returningWell);
        assertGt(retainedPoints, 0, "empty Well retains non-zero gauge points");
        assertEq(
            bs.tokenSettings(returningWell).stalkEarnedPerSeason,
            1,
            "empty Well at min growth"
        );

        // Re-enter returningWell with an equal BDV share (50%, inside the deadband).
        uint256 activeBdv = bs.getTotalDepositedBdv(activeWell);
        uint256 returningNonBeanUsd = bs.getTokenUsdPrice(
            address(IWell(returningWell).tokens()[1])
        );
        uint256 nonBeanAmount = (activeBdv * 1 ether) / (2 * returningNonBeanUsd);
        depositForUser(users[2], returningWell, nonBeanAmount);
        passGermination();

        uint256 returningBdv = bs.getTotalDepositedBdv(returningWell);
        uint256 percentShare = (returningBdv * 100e6) / (activeBdv + returningBdv);
        assertGe(percentShare, 45e6, "share inside lower deadband");
        assertLe(percentShare, 55e6, "share inside upper deadband");

        bs.stepSeedGauge();

        assertGt(bs.getGaugePoints(returningWell), 0, "returning Well keeps positive points");
        assertGt(
            bs.getGaugePointsPerBdvForWell(returningWell),
            0,
            "returning Well has positive GP/BDV"
        );
        assertGt(
            bs.tokenSettings(returningWell).stalkEarnedPerSeason,
            1,
            "returning Well earns above-minimum growth inside deadband"
        );
    }

    /// @dev Whitelists `well` with the same Stalk settings as the existing Wells (the shared
    /// helper uses a smaller Stalk issuance that breaks Seed Gauge averages).
    function _whitelistLikeExistingWell(address well, address chainlinkOracle) private {
        IMockFBeanstalk.AssetSettings memory template = bs.tokenSettings(
            bs.getWhitelistedWellLpTokens()[0]
        );
        vm.prank(bs.owner());
        bs.whitelistToken(
            well,
            template.selector,
            uint40(template.stalkIssuedPerBdv),
            template.stalkEarnedPerSeason,
            template.encodeType,
            template.gaugePoints,
            template.optimalPercentDepositedBdv,
            IMockFBeanstalk.Implementation(
                chainlinkOracle,
                bytes4(0x00),
                bytes1(0x01),
                abi.encode(uint256(123456))
            ),
            template.gaugePointImplementation,
            template.liquidityWeightImplementation
        );
    }

    /**
     * When beanstalk has N LP token whitelisted, beanstalk adjusts the seeds between
     * N LP based on the % of gauge points.
     * the gauge points of each LP token is adjusted based on:
     * 1: the optimal % of deposited BDV.
     * 2: the target % of deposited BDV.
     * note: beanToMaxLPRatio and averageGrownStalkPerBdvPerSeason are kept constant for testing purposes.
     * see {testDistroGaugeBeanToLp} to see how the beanToMaxLPRatio and averageGrownStalkPerBdvPerSeason are adjusted.
     */
    function testDistroGaugeLpToLp() public {
        initLpToLpDistro();
        bs.mockStepGauge();

        // get silo settings.
        address[] memory tokens = bs.getWhitelistedTokens();
        IMockFBeanstalk.AssetSettings[] memory postSettings = new IMockFBeanstalk.AssetSettings[](
            tokens.length
        );

        // get data for assertions.
        uint256 totalGaugePoints;
        uint256 totalDepositedBdv;
        uint256 beanSeeds;
        uint256 largestLpSeeds;
        uint256 largestGpPerBdv;
        for (uint i; i < tokens.length; i++) {
            postSettings[i] = bs.tokenSettings(tokens[i]);
            totalDepositedBdv += bs.getTotalDepositedBdv(tokens[i]);

            if (tokens[i] == BEAN) {
                beanSeeds = postSettings[i].stalkEarnedPerSeason;
                continue;
            } else {
                uint256 gpPerBdv = bs.getGaugePointsPerBdvForWell(tokens[i]);
                uint256 stalkEarnedPerSeason = postSettings[i].stalkEarnedPerSeason;
                totalGaugePoints += postSettings[i].gaugePoints;

                if (gpPerBdv > largestGpPerBdv) {
                    largestGpPerBdv = gpPerBdv;
                }

                if (stalkEarnedPerSeason > largestLpSeeds) {
                    largestLpSeeds = stalkEarnedPerSeason;
                }
            }
        }
        uint256 beanGpPerBdv = (largestGpPerBdv * bs.getBeanToMaxLpGpPerBdvRatioScaled()) / 100e18;
        totalGaugePoints += (bs.getTotalDepositedBdv(BEAN) * beanGpPerBdv) / 1e6;

        // assertions.

        // verify bean seeds never exceed the largest lp seeds.
        assertGe(largestLpSeeds, beanSeeds);

        // verify that stalk issued to LP is porportional to gauge point %.
        uint256 avgGrownStalkPerBdvPerSeason = bs.getAverageGrownStalkPerBdvPerSeason();
        uint256 totalStalk = totalDepositedBdv * avgGrownStalkPerBdvPerSeason;

        for (uint i; i < tokens.length; i++) {
            if (tokens[i] == BEAN) continue;
            uint256 percentGaugePoints = (uint256(postSettings[i].gaugePoints) * 1e18) /
                totalGaugePoints;
            uint256 tokenDepositedBdv = bs.getTotalDepositedBdv(tokens[i]);
            uint256 stalkToLp = postSettings[i].stalkEarnedPerSeason * tokenDepositedBdv;
            // precise within 1e-6.
            assertApproxEqRel(stalkToLp, (totalStalk * percentGaugePoints) / (1e18 * 1e6), 1e12);
        }
    }

    function testPriceThresholdGaugePoints(
        uint256 gaugePoints,
        uint256 optimalPercentDepositedBdv,
        uint256 percentOfDepositedBdv,
        uint256 price
    ) public {
        gaugePoints = bound(gaugePoints, 1e18, 1000e18);
        percentOfDepositedBdv = bound(percentOfDepositedBdv, 0, 100e6);
        optimalPercentDepositedBdv = bound(optimalPercentDepositedBdv, 0, 100e6);
        price = bound(price, 0, 1000e6);

        // update weth price:
        mockAddRound(ETH_USD_CHAINLINK_PRICE_AGGREGATOR, int256(price), 900);

        uint256 newGaugePoints = gpP.priceThresholdGaugePoints(
            gaugePoints,
            optimalPercentDepositedBdv,
            percentOfDepositedBdv,
            new bytes(0)
        );

        if (gpP.getPriceThreshold() >= price) {
            uint256 gaugePointPrice = gpP.getGaugePointsPrice();
            gaugePointPrice = gaugePointPrice > gaugePoints ? gaugePoints : gaugePointPrice;
            assertEq(newGaugePoints, gaugePointPrice);
        } else {
            // verify standard gauge point implmnetation:
            assertEq(
                newGaugePoints,
                gpP.defaultGaugePoints(
                    gaugePoints,
                    optimalPercentDepositedBdv,
                    percentOfDepositedBdv,
                    new bytes(0)
                )
            );
        }
    }

    function testDefaultGaugePoints(
        uint256 gaugePoints,
        uint256 optimalPercentDepositedBdv,
        uint256 percentOfDepositedBdv
    ) public view {
        gaugePoints = bound(gaugePoints, 1e18, 1000e18);
        optimalPercentDepositedBdv = bound(optimalPercentDepositedBdv, 0.01e6, 100e6);
        percentOfDepositedBdv = bound(percentOfDepositedBdv, 0.01e6, 100e6);

        uint256 newGaugePoints = gpP.defaultGaugePoints(
            gaugePoints,
            optimalPercentDepositedBdv,
            percentOfDepositedBdv,
            new bytes(0)
        );

        uint256 extFarAbove = gpP.getExtremelyFarAbove(optimalPercentDepositedBdv);
        uint256 relFarAbove = gpP.getRelativelyFarAbove(optimalPercentDepositedBdv);
        uint256 relCloseAbove = gpP.getRelativelyCloseAbove(optimalPercentDepositedBdv);
        uint256 extFarBelow = gpP.getExtremelyFarBelow(optimalPercentDepositedBdv);
        uint256 relFarBelow = gpP.getRelativelyFarBelow(optimalPercentDepositedBdv);
        uint256 relCloseBelow = gpP.getRelativelyCloseBelow(optimalPercentDepositedBdv);
        assertLe(extFarAbove, 100e6, "extFarAbove > 100e6");
        assertGe(
            extFarAbove,
            optimalPercentDepositedBdv,
            "extFarAbove < optimalPercentDepositedBdv"
        );
        assertLe(relFarAbove, 100e6, "relFarAbove > 100e6");
        assertGe(
            relFarAbove,
            optimalPercentDepositedBdv,
            "relFarAbove < optimalPercentDepositedBdv"
        );
        assertLe(relCloseAbove, 100e6, "relCloseAbove > 100e6");
        assertGe(
            relCloseAbove,
            optimalPercentDepositedBdv,
            "relCloseAbove < optimalPercentDepositedBdv"
        );

        assertGe(extFarBelow, 0, "extFarBelow < 0");
        assertLe(
            extFarBelow,
            optimalPercentDepositedBdv,
            "extFarBelow > optimalPercentDepositedBdv"
        );
        assertGe(relFarBelow, 0, "relFarBelow < 0");
        assertLe(
            relFarBelow,
            optimalPercentDepositedBdv,
            "relFarBelow > optimalPercentDepositedBdv"
        );
        assertGe(relCloseBelow, 0, "relCloseBelow < 0");
        assertLe(
            relCloseBelow,
            optimalPercentDepositedBdv,
            "relCloseBelow > optimalPercentDepositedBdv"
        );

        assertGe(newGaugePoints, 0, "newGaugePoints < 0");

        uint256 deltaGaugePoints;
        if (newGaugePoints > gaugePoints) {
            deltaGaugePoints = newGaugePoints - gaugePoints;
        } else {
            deltaGaugePoints = gaugePoints - newGaugePoints;
        }

        uint256 percentDifference;
        if (percentOfDepositedBdv > optimalPercentDepositedBdv) {
            percentDifference = getPercentDifference(
                100e6 - optimalPercentDepositedBdv,
                100e6 - percentOfDepositedBdv
            );
        } else {
            percentDifference = getPercentDifference(
                optimalPercentDepositedBdv,
                percentOfDepositedBdv
            );
        }
        if (deltaGaugePoints == 5e18) {
            assertLe(percentDifference, 100e6);
        } else if (deltaGaugePoints == 3e18 && gaugePoints != 3e18) {
            assertLe(percentDifference, 66.666666e6);
            assertGe(percentDifference, 33.333333e6);
        } else if (deltaGaugePoints == 1e18 && gaugePoints != 1e18) {
            assertLe(percentDifference, 33.333333e6);
        } else if (deltaGaugePoints == 0) {
            // this can occur if the gauge points are at the max, and the optimal is higher than the current.
            // or if the gauge points are at the min, and the optimal is lower than the current.
            if (percentOfDepositedBdv <= optimalPercentDepositedBdv) {
                if (gaugePoints != 1000e18) {
                    assertLe(percentDifference, 10e6);
                } else {
                    assertEq(gaugePoints, 1000e18);
                }
            } else if (percentOfDepositedBdv > optimalPercentDepositedBdv) {
                if (gaugePoints != 0) {
                    assertLe(percentDifference, 10e6);
                } else {
                    assertEq(gaugePoints, 0);
                }
            }
        }
    }

    ////////////////////// GAUGE HELPERS //////////////////////

    function addLiquidityAndReturnNonBeanValue(
        address well,
        uint256 nonBeanAmount
    ) internal returns (uint256 newTotalNonBeanValue) {
        (, address nonBeanToken) = addLiquidityToWellAtCurrentPrice(well, nonBeanAmount);
        uint256 usdTokenPrice = bs.getUsdTokenPrice(nonBeanToken);
        uint256 precision = 10 ** MockToken(nonBeanToken).decimals();
        newTotalNonBeanValue = (nonBeanAmount * precision) / usdTokenPrice;
    }

    /**
     * @notice initializes bean to lp tests.
     * @dev dewhitelists all wells but the first well (At time of testing, the bean Eth well).
     */
    function initBeanToLp() internal returns (address wellToken) {
        address[] memory whitelistedWells = bs.getWhitelistedWellLpTokens();
        for (uint i; i < whitelistedWells.length; i++) {
            if (i == 0) {
                wellToken = whitelistedWells[i];
                continue;
            }
            vm.prank(BEANSTALK);
            bs.dewhitelistToken(whitelistedWells[i]);
        }

        // add liquidity.
        addLiquidityToWellAtCurrentPrice(wellToken, 1000 ether);

        // deposit beans. (1000 bdv)
        depositForUser(users[1], BEAN, 1000e6);

        // deposit 1 ETH of LP (~2000 bdv)
        depositForUser(users[1], wellToken, 1e18);

        // skip germination, as germinating bdv is not included.
        bs.siloSunrise(0);
        bs.siloSunrise(0);
    }

    /**
     * @notice initializes the LP<>LP distribution.
     * @dev the function updates the gaugePointSelector to a gauge point implementation
     * that stays constant for testing purposes.
     */
    function initLpToLpDistro() internal {
        address[] memory whitelistedWells = bs.getWhitelistedWellLpTokens();

        for (uint i; i < whitelistedWells.length; i++) {
            vm.prank(BEANSTALK);
            IMockFBeanstalk.Implementation memory gpImplementation = IMockFBeanstalk.Implementation(
                address(0),
                bs.gaugePointsNoChange.selector,
                bytes1(0),
                new bytes(0)
            );
            IMockFBeanstalk.Implementation memory lwImplementation = IMockFBeanstalk.Implementation(
                address(0),
                bs.maxWeight.selector,
                bytes1(0),
                new bytes(0)
            );
            bs.updateGaugeForToken(
                whitelistedWells[i],
                100e6, // unused.
                gpImplementation,
                lwImplementation
            );

            addLiquidityToWellAtCurrentPrice(whitelistedWells[i], 1000 ether);

            // deposit 1 ETH of LP (~2000 bdv)
            depositForUser(users[1], whitelistedWells[i], 1e18);
        }

        // deposit beans. (1000 bdv)
        depositForUser(users[1], BEAN, 1000e6);

        // skip germination, as germinating bdv is not included.
        bs.siloSunrise(0);
        bs.siloSunrise(0);
    }

    /**
     * @notice if every LP token with deposits has a 0% optimal target, the Seed
     * Gauge is skipped instead of dividing by zero and reverting Sunrise.
     */
    function test_seedGauge_onlyZeroTargetLpFunded() public {
        address[] memory wells = bs.getWhitelistedWellLpTokens();
        assertGe(wells.length, 2, "needs two LP tokens");
        address fundedWell = wells[0];

        IMockFBeanstalk.Implementation memory gpImplementation = IMockFBeanstalk.Implementation(
            address(0),
            bs.gaugePointsNoChange.selector,
            bytes1(0),
            new bytes(0)
        );
        IMockFBeanstalk.Implementation memory lwImplementation = IMockFBeanstalk.Implementation(
            address(0),
            bs.maxWeight.selector,
            bytes1(0),
            new bytes(0)
        );
        // The funded Well has a 0% target; every other Well has the full target but no deposits.
        for (uint i; i < wells.length; i++) {
            vm.prank(BEANSTALK);
            bs.updateGaugeForToken(
                wells[i],
                wells[i] == fundedWell ? 0 : 100e6,
                gpImplementation,
                lwImplementation
            );
        }

        addLiquidityToWellAtCurrentPrice(fundedWell, 1000 ether);
        depositForUser(users[1], fundedWell, 1e18);
        depositForUser(users[1], BEAN, 1000e6);
        // skip germination, as germinating bdv is not included.
        bs.siloSunrise(0);
        bs.siloSunrise(0);
        for (uint i; i < wells.length; i++) {
            assertEq(
                bs.getTotalDepositedBdv(wells[i]) > 0,
                wells[i] == fundedWell,
                "only the 0% target Well should have deposits"
            );
        }

        uint256 gaugePointsBefore = bs.getGaugePoints(fundedWell);
        uint256 lpSeedsBefore = bs.tokenSettings(fundedWell).stalkEarnedPerSeason;
        uint256 beanSeedsBefore = bs.tokenSettings(BEAN).stalkEarnedPerSeason;

        bs.mockStepGauge();

        assertEq(bs.getGaugePoints(fundedWell), gaugePointsBefore, "gauge points changed");
        assertEq(
            bs.tokenSettings(fundedWell).stalkEarnedPerSeason,
            lpSeedsBefore,
            "LP seeds changed"
        );
        assertEq(
            bs.tokenSettings(BEAN).stalkEarnedPerSeason,
            beanSeedsBefore,
            "Bean seeds changed"
        );
    }

    /**
     * @notice validates that the seed gauge settings in storage changes.
     */
    function testSeedGaugeSettings() external {
        // validate current settings
        IMockFBeanstalk.EvaluationParameters memory seedGauge = bs.getEvaluationParameters();

        // change settings
        vm.prank(BEANSTALK);
        bs.updateSeedGaugeSettings(
            IMockFBeanstalk.EvaluationParameters(
                uint256(0),
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0
            )
        );

        IMockFBeanstalk.EvaluationParameters memory ssg = bs.getEvaluationParameters();
        assertEq(ssg.maxBeanMaxLpGpPerBdvRatio, 0);
        assertEq(ssg.minBeanMaxLpGpPerBdvRatio, 0);
        assertEq(ssg.targetSeasonsToCatchUp, 0);
        assertEq(ssg.podRateLowerBound, 0);
        assertEq(ssg.podRateOptimal, 0);
        assertEq(ssg.podRateUpperBound, 0);
        assertEq(ssg.deltaPodDemandLowerBound, 0);
        assertEq(ssg.deltaPodDemandUpperBound, 0);
        assertEq(ssg.lpToSupplyRatioUpperBound, 0);
        assertEq(ssg.lpToSupplyRatioOptimal, 0);
        assertEq(ssg.lpToSupplyRatioLowerBound, 0);
        assertEq(ssg.excessivePriceThreshold, 0);
        assertEq(ssg.soilCoefficientHigh, 0);
        assertEq(ssg.soilCoefficientLow, 0);
        assertEq(ssg.baseReward, 0);
        assertEq(ssg.minAvgGsPerBdv, 0);
        assertEq(ssg.rainingMinBeanMaxLpGpPerBdvRatio, 0);

        // change settings
        vm.prank(BEANSTALK);
        bs.updateSeedGaugeSettings(
            IMockFBeanstalk.EvaluationParameters(
                uint256(1),
                2,
                3,
                4,
                5,
                6,
                7,
                8,
                9,
                10,
                11,
                12,
                13,
                14,
                15,
                16,
                17
            )
        );

        ssg = bs.getEvaluationParameters();
        assertEq(ssg.maxBeanMaxLpGpPerBdvRatio, 1);
        assertEq(ssg.minBeanMaxLpGpPerBdvRatio, 2);
        assertEq(ssg.targetSeasonsToCatchUp, 3);
        assertEq(ssg.podRateLowerBound, 4);
        assertEq(ssg.podRateOptimal, 5);
        assertEq(ssg.podRateUpperBound, 6);
        assertEq(ssg.deltaPodDemandLowerBound, 7);
        assertEq(ssg.deltaPodDemandUpperBound, 8);
        assertEq(ssg.lpToSupplyRatioUpperBound, 9);
        assertEq(ssg.lpToSupplyRatioOptimal, 10);
        assertEq(ssg.lpToSupplyRatioLowerBound, 11);
        assertEq(ssg.excessivePriceThreshold, 12);
        assertEq(ssg.soilCoefficientHigh, 13);
        assertEq(ssg.soilCoefficientLow, 14);
        assertEq(ssg.baseReward, 15);
        assertEq(ssg.minAvgGsPerBdv, 16);
        assertEq(ssg.rainingMinBeanMaxLpGpPerBdvRatio, 17);
    }

    function getPercentDifference(
        uint optimal,
        uint current
    ) internal pure returns (uint256 percentDifference) {
        if (optimal == 0) {
            return type(uint256).max;
        }
        if (optimal < current) {
            percentDifference = ((current - optimal) * 100e6) / optimal;
        } else {
            percentDifference = ((optimal - current) * 100e6) / optimal;
        }
        return percentDifference;
    }

    /////////////////////// GAUGE ///////////////////////
}
