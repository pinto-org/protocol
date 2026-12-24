// SPDX-License-Identifier: MIT
pragma solidity >=0.6.0 <0.9.0;
pragma abicoder v2;

import {TestHelper, C} from "test/foundry/utils/TestHelper.sol";
import {IWell, IERC20, Call} from "contracts/interfaces/basin/IWell.sol";
import {MockPump} from "contracts/mocks/well/MockPump.sol";
import {MockToken} from "contracts/mocks/MockToken.sol";
import {MockUniswapV3Pool} from "contracts/mocks/uniswap/MockUniswapV3Pool.sol";
import {MockFieldFacet} from "contracts/mocks/mockFacets/MockFieldFacet.sol";
import {MockSiloFacet} from "contracts/mocks/mockFacets/MockSiloFacet.sol";
import {SeasonGettersFacet} from "contracts/beanstalk/facets/sun/SeasonGettersFacet.sol";
import {SiloGettersFacet} from "contracts/beanstalk/facets/silo/SiloGettersFacet.sol";
import {IMockFBeanstalk} from "contracts/interfaces/IMockFBeanstalk.sol";
import {Season} from "contracts/beanstalk/storage/System.sol";
import {Rain} from "contracts/beanstalk/storage/System.sol";
import {LibFlood} from "contracts/libraries/Silo/LibFlood.sol";
import {LibDeltaB} from "contracts/libraries/Oracle/LibDeltaB.sol";
import {IDiamondCut} from "contracts/interfaces/IDiamondCut.sol";
/**
 * @title FloodTest
 * @notice Tests the `flood` functionality.
 */
contract FloodTest is TestHelper {
    // Interfaces.
    SeasonGettersFacet seasonGetters = SeasonGettersFacet(BEANSTALK);
    MockFieldFacet field = MockFieldFacet(BEANSTALK);
    SiloGettersFacet siloGetters = SiloGettersFacet(BEANSTALK);
    MockSiloFacet silo = MockSiloFacet(BEANSTALK);

    // test accounts
    address[] farmers;
    int96 depositStemBean;

    uint256 constant DEPOSIT_AMOUNT = 1000e6;

    event SeasonOfPlentyWell(
        uint256 indexed season,
        address well,
        address token,
        uint256 amount,
        uint256 beans
    );
    event SeasonOfPlentyField(uint256 toField);
    event RainStatus(uint256 indexed season, bool raining);

    function setUp() public {
        initializeBeanstalkTestState(true, false);
        // init user.
        farmers.push(users[1]);
        vm.prank(farmers[0]);
        bean.approve(BEANSTALK, type(uint256).max);

        // Initialize well to balances. (1000 BEAN/ETH)
        addLiquidityToWell(
            BEAN_ETH_WELL,
            1000000e6, // 10,000 Beans
            1000 ether // 10 ether.
        );

        addLiquidityToWell(
            BEAN_WSTETH_WELL,
            10000e6, // 10,000 Beans
            10 ether // 10 ether.
        );

        season.siloSunrise(0);
        season.siloSunrise(0);

        depositStemBean = bs.stemTipForToken(BEAN);

        // users 1 and 2 deposits 1000 beans into the silo.
        address[] memory depositUsers = new address[](2);
        depositUsers[0] = users[1];
        depositUsers[1] = users[2];
        depositBeansForUsers(depositUsers, DEPOSIT_AMOUNT, 10_000e6, true);

        // give user2 some eth
        vm.deal(users[2], 10 ether);
    }

    function testBugReportLostPlenty2() public {
        season.rainSunrise();
        bs.mow(users[1], BEAN);
        season.rainSunrise();
        bs.mow(users[1], BEAN);

        // set reserves so next season plenty is accrued
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setInstantaneousReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);

        season.rainSunrise(); // 1st actual sop
        bs.mow(users[1], BEAN);

        season.rainSunrise();
        season.rainSunrise();

        season.droughtSunrise();
        season.droughtSunrise();

        // withdraw deposit
        vm.prank(users[1]);
        bs.withdrawDeposit(BEAN, depositStemBean, 1_000e6, 0);

        season.rainSunrise();
        bs.mow(users[1], BEAN);

        uint256 userPlenty = bs.balanceOfPlenty(users[1], BEAN_ETH_WELL);
        assertEq(userPlenty, 25595575914848452999);
    }

    function testReducesRainRootsUponWithdrawal() public {
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setInstantaneousReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);

        season.rainSunrise();
        season.rainSunrise();

        bs.mow(users[1], BEAN);

        uint256 rainRoots = bs.balanceOfRainRoots(users[1]);

        assertEq(rainRoots, 10004000000000000000000000000000);

        vm.prank(users[1]);
        bs.withdrawDeposit(BEAN, depositStemBean, 1_000e6, 0);

        rainRoots = bs.balanceOfRainRoots(users[1]);

        assertEq(rainRoots, 0);
    }

    function testStopsRainingAndWithdraw() public {
        int96 stem = bs.stemTipForToken(BEAN);
        address[] memory testUsers = new address[](1);

        testUsers[0] = users[3];
        depositBeansForUsers(testUsers, 50_000e6, 100_000e6, false);

        // set reserves so that a sop will occur
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setInstantaneousReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);

        season.rainSunrise();
        bs.mow(users[3], BEAN);

        uint256 rainRoots = bs.balanceOfRainRoots(users[3]);
        assertEq(rainRoots, 500000000000000000000000000000000);

        season.droughtSunrise();

        // withdraw
        vm.prank(users[3]);
        bs.withdrawDeposit(BEAN, stem, 50_000e6, 0);
        rainRoots = bs.balanceOfRainRoots(users[3]);
        assertEq(rainRoots, 0);

        // start raining again
        season.rainSunrise();
        season.rainSunrise();
        bs.mow(users[3], BEAN);
        rainRoots = bs.balanceOfRainRoots(users[3]);
        assertEq(rainRoots, 0);

        // measure actual roots
        uint256 roots = bs.balanceOfRoots(users[3]);
        assertEq(roots, 0);
    }

    function testRainStatusEvent() public {
        Season memory s = seasonGetters.time();
        assertFalse(s.raining);

        // Increase Bean price over peg
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setReserves(BEAN_WSTETH_WELL, 1000000e6, 1200e18);

        warpToNextSeasonAndUpdateOracles();
        bs.sunrise(); // not raining, caseId 108

        warpToNextSeasonAndUpdateOracles();
        vm.expectEmit();
        emit RainStatus(7, true);
        bs.sunrise(); // raining, caseId 114

        // Decrease Bean price under peg
        setReserves(BEAN_ETH_WELL, 1000000e6, 900e18);
        setReserves(BEAN_WSTETH_WELL, 1000000e6, 900e18);

        warpToNextSeasonAndUpdateOracles();
        vm.expectEmit();
        emit RainStatus(8, false);
        bs.sunrise(); // not raining, 108
    }

    function testTransferRainRootsUponTransfer() public {
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setInstantaneousReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);

        season.rainSunrise(); // start raining
        season.rainSunrise(); // sop

        bs.mow(users[1], BEAN);

        uint256 rainRoots = bs.balanceOfRainRoots(users[1]);

        assertEq(rainRoots, 10004000000000000000000000000000);

        vm.prank(users[1]);
        // user[1] transfers the whole bean deposit to user[3]
        bs.transferDeposit(users[1], users[3], BEAN, depositStemBean, 1_000e6);
        bs.mow(users[1], BEAN);

        // user[1] should have 0 rain roots
        assertEq(bs.balanceOfRainRoots(users[1]), 0);
        // user[3] should have the previous rain roots of user[1]
        assertEq(bs.balanceOfRainRoots(users[3]), 10004000000000000000000000000000);

        uint32 rainStart = seasonGetters.time().rainStart;
        SiloGettersFacet.AccountSeasonOfPlenty memory recipientSop = siloGetters.balanceOfSop(
            users[3]
        );
        assertEq(recipientSop.lastRain, rainStart, "recipient joins the current Rain");
        assertEq(
            recipientSop.lastSop,
            rainStart,
            "recipient starts at the current Flood checkpoint"
        );
        for (uint256 i; i < recipientSop.farmerSops.length; ++i) {
            SiloGettersFacet.FarmerSops memory farmerSop = recipientSop.farmerSops[i];
            assertEq(
                farmerSop.wellsPlenty.plentyPerRoot,
                seasonGetters.plentyPerRoot(rainStart, farmerSop.well)
            );
        }
    }

    /// @dev End to end: a recipient with no Roots earns its share of every Flood
    /// after the transfer, and nothing from Floods before it.
    function testTransferredRainRootsEarnLaterFlood() public {
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        season.rainSunrise(); // start raining
        season.rainSunrise(); // first Flood

        bs.mow(users[1], BEAN);
        uint256 senderPlenty = bs.balanceOfPlenty(users[1], BEAN_ETH_WELL);
        assertGt(senderPlenty, 0);
        assertEq(bs.balanceOfRoots(users[3]), 0, "recipient starts empty");

        vm.prank(users[1]);
        bs.transferDeposit(users[1], users[3], BEAN, depositStemBean, 1_000e6);
        uint256 transferredRainRoots = bs.balanceOfRainRoots(users[3]);
        assertGt(transferredRainRoots, 0);

        uint32 rainStart = seasonGetters.time().rainStart;
        uint256 pprBefore = seasonGetters.plentyPerRoot(rainStart, BEAN_ETH_WELL);
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        season.rainSunrise(); // second Flood
        uint256 pprAfter = seasonGetters.plentyPerRoot(rainStart, BEAN_ETH_WELL);
        assertGt(pprAfter, pprBefore, "second Flood paid out");

        uint256 expected = ((pprAfter - pprBefore) * transferredRainRoots) / C.SOP_PRECISION;
        assertGt(expected, 0);
        bs.mow(users[3], BEAN);
        assertEq(bs.balanceOfPlenty(users[3], BEAN_ETH_WELL), expected, "recipient share");

        bs.mow(users[1], BEAN);
        assertEq(
            bs.balanceOfPlenty(users[1], BEAN_ETH_WELL),
            senderPlenty,
            "sender keeps old Plenty"
        );

        uint256 wethBefore = IERC20(WETH).balanceOf(users[3]);
        vm.prank(users[3]);
        bs.claimPlenty(BEAN_ETH_WELL, 0); // To.EXTERNAL
        assertEq(IERC20(WETH).balanceOf(users[3]) - wethBefore, expected, "recipient claims");
    }

    function testTransfersHalfOfRainRootsUponHalfTransfer() public {
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setInstantaneousReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);

        season.rainSunrise(); // start raining
        season.rainSunrise(); // sop

        bs.mow(users[1], BEAN);

        uint256 rainRoots = bs.balanceOfRainRoots(users[1]);

        assertEq(rainRoots, 10004000000000000000000000000000);

        vm.prank(users[1]);
        bs.transferDeposit(users[1], users[3], BEAN, depositStemBean, 500e6);
        bs.mow(users[1], BEAN);

        // user[1] should be down by 500 rain roots
        assertEq(bs.balanceOfRainRoots(users[1]), 5004000000000000000000000000000);
        // user[3] should have 500 rain roots
        assertEq(bs.balanceOfRainRoots(users[3]), 5000000000000000000000000000000);
    }

    function testFuzzTransferRainRoots(
        uint256 amountToSend,
        uint256 amountOfRainRootsToReduce
    ) public {
        // bound amount between 0 and the original deposit in setUp
        amountToSend = bound(amountToSend, 1, DEPOSIT_AMOUNT);

        // bound rain roots reduce amount between 0 and the original user[1] rain roots
        amountOfRainRootsToReduce = bound(
            amountOfRainRootsToReduce,
            0,
            10004000000000000000000000000000
        );

        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setInstantaneousReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);

        season.rainSunrise(); // start raining
        season.rainSunrise(); // sop

        // mow both deposit users to get rain roots
        bs.mow(users[1], BEAN);
        bs.mow(users[2], BEAN);
        bs.mow(users[3], BEAN);

        // roots before were 10008000000000000000000000000000
        // rain roots before were 10004000000000000000000000000000
        silo.reduceAccountRainRoots(users[1], amountOfRainRootsToReduce);

        // snapshot state before transfer
        uint256 user1RainRootsBefore = bs.balanceOfRainRoots(users[1]);
        uint256 user3RainRootsBefore = bs.balanceOfRainRoots(users[3]);
        uint256 user1RootsBefore = bs.balanceOfRoots(users[1]);
        uint256 user3RootsBefore = bs.balanceOfRoots(users[3]);
        // totals
        uint256 totalRainRootsBefore = bs.totalRainRoots();
        uint256 totalRootsBefore = bs.totalRoots();

        // transfer
        vm.prank(users[1]);
        bs.transferDeposit(users[1], users[3], BEAN, depositStemBean, amountToSend);
        bs.mow(users[1], BEAN);

        // re-fetch the state after transfer
        uint256 user1RootsAfter = bs.balanceOfRoots(users[1]);
        uint256 user3RootsAfter = bs.balanceOfRoots(users[3]);
        uint256 user1RainRootsAfter = bs.balanceOfRainRoots(users[1]);
        uint256 user3RainRootsAfter = bs.balanceOfRainRoots(users[3]);
        uint256 totalRainRootsAfter = bs.totalRainRoots();
        uint256 totalRootsAfter = bs.totalRoots();

        // total rain roots stay the same
        assertEq(totalRainRootsAfter, totalRainRootsBefore);

        // total roots stay the same
        assertEq(totalRootsAfter, totalRootsBefore);

        // the summation of the rain roots of these 3 accounts should be equal to the total rain roots before
        // (that are the same as after) since these are the only accounts that could have rain roots
        assertEq(
            bs.balanceOfRainRoots(users[1]) +
                bs.balanceOfRainRoots(users[2]) +
                bs.balanceOfRainRoots(users[3]),
            totalRainRootsBefore
        );

        // the summation of the rain roots of the transfer accounts
        // should be equal to the summation of their rain roots before the transfer
        assertEq(
            user1RainRootsBefore + user3RainRootsBefore,
            user1RainRootsAfter + user3RainRootsAfter
        );

        if (user1RainRootsBefore < user1RootsAfter) {
            // if the user sends less than half of his original 1000e6 bean deposit,
            // then he does not transfer any rain roots so balances stay the same as before snapshot
            assertEq(bs.balanceOfRainRoots(users[1]), user1RainRootsBefore);
            assertEq(bs.balanceOfRainRoots(users[3]), user3RainRootsBefore);
        } else {
            // if the user sends more than half of his original 1000e6 bean deposit,
            // then he transfers his difference of rain roots to the recipient
            uint256 deltaRoots = user1RainRootsBefore - user1RootsAfter;
            assertEq(bs.balanceOfRainRoots(users[1]), user1RainRootsBefore - deltaRoots);
            assertEq(bs.balanceOfRainRoots(users[3]), user3RainRootsBefore + deltaRoots);
        }
    }

    function testDoesNotBurnRainRootsUponTransferIfExtraRootsAvailable() public {
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setInstantaneousReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);

        season.rainSunrise(); // start raining
        season.rainSunrise(); // sop

        bs.mow(users[1], BEAN);

        uint256 rainRoots = bs.balanceOfRainRoots(users[1]);

        assertEq(rainRoots, 10004000000000000000000000000000);

        // do another deposit
        vm.prank(users[1]);
        bs.deposit(BEAN, 1_000e6, 0);

        // pass germination
        season.siloSunrise(0);
        season.siloSunrise(0);

        // verify roots went up
        assertEq(bs.balanceOfRoots(users[1]), 20008000000000000000000000000000);

        // verify rain roots stayed the same
        assertEq(bs.balanceOfRainRoots(users[1]), 10004000000000000000000000000000);

        vm.prank(users[1]);
        bs.transferDeposit(users[1], users[3], BEAN, depositStemBean, 500e6);
        bs.mow(users[1], BEAN);

        // user should have full rain roots, since they had non-rain roots that could be removed before
        assertEq(bs.balanceOfRainRoots(users[1]), 10004000000000000000000000000000);
    }

    function testGerminationRainRoots() public {
        bean.mint(users[3], 50_000e6);
        vm.prank(users[3]);
        bean.approve(BEANSTALK, type(uint256).max);
        vm.prank(users[3]);
        bs.deposit(BEAN, 50_000e6, 0);

        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setInstantaneousReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);

        season.rainSunrise();

        season.rainSunrise();
        bs.mow(users[3], BEAN);

        uint256 totalRainRoots = bs.totalRainRoots();
        uint256 userRainRoots = bs.balanceOfRainRoots(users[3]);
        // expect user rain roots to be less than total rain roots
        assertLt(userRainRoots, totalRainRoots);

        // also rain roots should be zero
        assertEq(userRainRoots, 0);
    }

    /// @dev a deposit still germinating at the Rain snapshot earns nothing from that
    /// Rain's Flood, even when its owner first mows after the deposit has matured.
    function testGerminatingAtRainStartEarnsNoPlenty() public {
        _depositFor(users[3], 50_000e6);
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setInstantaneousReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);

        season.rainSunrise(); // Rain starts while users[3]'s deposit germinates
        season.rainSunrise(); // Flood; the deposit has now matured globally

        assertEq(bs.balanceOfPlenty(users[3], BEAN_ETH_WELL), 0, "quote");
        bs.mow(users[3], BEAN);
        assertEq(bs.balanceOfPlenty(users[3], BEAN_ETH_WELL), 0, "settled");

        // Eligible holders can claim the whole Flood between them.
        uint256 floodWeth = IERC20(WETH).balanceOf(BEANSTALK);
        _claimWeth(users[1]);
        _claimWeth(users[2]);
        uint256 claimed = IERC20(WETH).balanceOf(users[1]) + IERC20(WETH).balanceOf(users[2]);
        assertLe(claimed, floodWeth, "no over-allocation");
        assertApproxEqRel(claimed, floodWeth, 1e6, "eligible holders get the Flood");
    }

    /// @dev an account inactive across two Rains is excluded from the first, where
    /// its deposit was still germinating, and fully included in the second.
    function testInactiveAccountAcrossTwoRains() public {
        _depositFor(users[3], 50_000e6);
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        season.rainSunrise(); // first Rain starts
        uint32 firstRain = seasonGetters.time().rainStart;
        season.rainSunrise(); // first Flood
        season.droughtSunrise(); // Rain ends

        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        season.rainSunrise(); // second Rain starts
        uint32 secondRain = seasonGetters.time().rainStart;
        assertGt(secondRain, firstRain);
        season.rainSunrise(); // second Flood

        uint256 secondRainPlentyPerRoot = seasonGetters.plentyPerRoot(secondRain, BEAN_ETH_WELL) -
            seasonGetters.plentyPerRoot(firstRain, BEAN_ETH_WELL);
        assertGt(secondRainPlentyPerRoot, 0);
        uint256 expected = (secondRainPlentyPerRoot * bs.balanceOfRoots(users[3])) /
            C.SOP_PRECISION;

        assertEq(bs.balanceOfPlenty(users[3], BEAN_ETH_WELL), expected, "quote");
        bs.mow(users[3], BEAN);
        assertEq(bs.balanceOfPlenty(users[3], BEAN_ETH_WELL), expected, "settled");
    }

    function _depositFor(address account, uint256 amount) private {
        bean.mint(account, amount);
        vm.prank(account);
        bean.approve(BEANSTALK, type(uint256).max);
        vm.prank(account);
        bs.deposit(BEAN, amount, 0);
    }

    function _claimWeth(address account) private {
        bs.mow(account, BEAN);
        vm.prank(account);
        bs.claimPlenty(BEAN_ETH_WELL, 0); // To.EXTERNAL
    }

    function testSecondGerminationRainRoots() public {
        // not raining

        season.rainSunrise(); // start raining

        uint256 totalRainRootsBefore = bs.totalRainRoots();

        bean.mint(users[3], 50_000e6);
        vm.prank(users[3]);
        bean.approve(BEANSTALK, type(uint256).max);
        vm.prank(users[3]);
        bs.deposit(BEAN, 50_000e6, 0);
        // set reserves so we'll sop
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setInstantaneousReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);

        season.rainSunrise(); // sop
        bs.mow(users[3], BEAN);

        uint256 totalRainRootsAfter = bs.totalRainRoots();
        // rain roots before should equal rain roots after, anything deposited after raining doesn't count
        assertEq(
            totalRainRootsBefore,
            totalRainRootsAfter,
            "total rain roots before and after should be equal"
        );

        uint256 userRainRoots = bs.balanceOfRainRoots(users[3]);

        // assert that user rain roots are zero
        assertEq(userRainRoots, 0, "user rain roots should be zero");

        // shouldn't be a way for a user to get more rain roots than total rain roots
        // couldn't find a way to do lessThan without importing something else that supports BigNumber from chai
        assertLt(
            userRainRoots,
            totalRainRootsAfter,
            "user rain roots should be less than total rain roots"
        );
    }

    function testNotRaining() public view {
        Season memory s = seasonGetters.time();
        assertFalse(s.raining);
    }

    function testRaining() public {
        // verify the beanToMaxLpGpPerBdvRatio is not zero before raining
        assertGt(bs.getBeanToMaxLpGpPerBdvRatio(), 0);
        field.incrementTotalPodsE(1000e18, bs.activeField());
        season.rainSunrise();
        bs.mow(users[1], BEAN);

        Rain memory rain = seasonGetters.rain();
        Season memory s = seasonGetters.time();

        assertEq(s.rainStart, s.current);
        assertTrue(s.raining);
        assertEq(rain.pods, bs.totalPods(bs.activeField()));
        assertEq(rain.roots, 20008000e24);

        SiloGettersFacet.AccountSeasonOfPlenty memory sop = siloGetters.balanceOfSop(users[1]);

        assertEq(sop.lastRain, s.rainStart);
        assertEq(sop.roots, 10004000e24);

        // verify the beanToMaxLpGpPerBdvRatio is zero after rain starts
        assertEq(bs.getBeanToMaxLpGpPerBdvRatio(), 0);
    }

    function testStopsRaining() public {
        field.incrementTotalPodsE(1000e18, bs.activeField());
        season.rainSunrise();
        bs.mow(users[1], BEAN);

        season.droughtSunrise();
        bs.mow(users[1], BEAN);

        Season memory s = seasonGetters.time();
        assertEq(s.rainStart, s.current - 1);

        SiloGettersFacet.AccountSeasonOfPlenty memory sop = siloGetters.balanceOfSop(users[1]);
        assertEq(sop.lastRain, 0);
    }

    /// @dev a same-transaction buy that pushes the live price above peg before
    /// Sunrise creates no Flood mint, because the completed oracle shows no surplus.
    function testSpotManipulationBeforeSunriseMintsNoFlood() public {
        // The Well's completed observation sits at peg.
        setReserves(BEAN_ETH_WELL, 1_000_000e6, 1_000 ether);
        season.rainSunrise(); // start Rain

        // Attacker buys Pinto right before Sunrise; the pump records the pre-trade reserves.
        address attacker = users[3];
        uint256 tradeIn = 100 ether;
        MockToken(WETH).mint(attacker, tradeIn);
        vm.startPrank(attacker);
        IERC20(WETH).approve(BEAN_ETH_WELL, tradeIn);
        uint256 pintoBought = IWell(BEAN_ETH_WELL).swapFrom(
            IERC20(WETH),
            IERC20(BEAN),
            tradeIn,
            0,
            attacker,
            type(uint256).max
        );
        vm.stopPrank();
        assertGt(bs.poolCurrentDeltaB(BEAN_ETH_WELL), 0, "live price pushed above peg");

        uint256 supplyBefore = bean.totalSupply();
        uint256 floodWethBefore = IERC20(WETH).balanceOf(BEANSTALK);
        season.rainSunrise(); // Flood

        assertEq(IERC20(WETH).balanceOf(BEANSTALK), floodWethBefore, "no Flood proceeds");
        assertEq(bean.totalSupply(), supplyBefore, "no Flood mint");

        // Unwinding the trade leaves the attacker with a loss and nothing to claim.
        vm.prank(attacker);
        IERC20(BEAN).approve(BEAN_ETH_WELL, pintoBought);
        vm.prank(attacker);
        uint256 wethBack = IWell(BEAN_ETH_WELL).swapFrom(
            IERC20(BEAN),
            IERC20(WETH),
            pintoBought,
            0,
            attacker,
            type(uint256).max
        );
        assertLe(wethBack, tradeIn, "round trip gains nothing");
    }

    /// @dev even when the completed Season TWA deltaB is positive (because the Well
    /// traded above peg earlier in the Season), if pre-block reserves returned to peg before
    /// Sunrise, a same-block spot buy must not manufacture Flood mint capacity.
    function testSpotManipulationWithPositiveObservedDeltaBMintsNoFlood() public {
        // Start Rain with positive TWA observation.
        setReserves(BEAN_ETH_WELL, 1_000_000e6, 1_100 ether);
        season.rainSunrise(); // start Rain

        // Well organically returns to peg before the Flood Sunrise (pre-block reserves at peg).
        setReserves(BEAN_ETH_WELL, 1_000_000e6, 1_000 ether);

        // Immediately before Sunrise, attacker buys Pinto to push spot reserves above peg;
        // the Well's pump records pre-swap (at-peg) capped reserves.
        address attacker = users[3];
        uint256 tradeIn = 100 ether;
        MockToken(WETH).mint(attacker, tradeIn);
        vm.startPrank(attacker);
        IERC20(WETH).approve(BEAN_ETH_WELL, tradeIn);
        IWell(BEAN_ETH_WELL).swapFrom(
            IERC20(WETH),
            IERC20(BEAN),
            tradeIn,
            0,
            attacker,
            type(uint256).max
        );
        vm.stopPrank();

        // Keep the completed Season TWA observation positive (reflecting earlier-Season above-peg
        // trading in MultiFlowPump) while capped reserves stay at the pre-swap at-peg level.
        Call[] memory pumps = IWell(BEAN_ETH_WELL).pumps();
        uint256[] memory highCumulative = new uint256[](2);
        highCumulative[0] = 1_000_000e6;
        highCumulative[1] = 1_100 ether;
        MockPump(pumps[0].target).setCumulativeReserves(BEAN_ETH_WELL, highCumulative);

        assertGt(bs.poolCurrentDeltaB(BEAN_ETH_WELL), 0, "spot pushed above peg");
        assertEq(bs.cappedReservesDeltaB(BEAN_ETH_WELL), 0, "capped reserves stay at peg");

        uint256 supplyBefore = bean.totalSupply();
        uint256 floodWethBefore = IERC20(WETH).balanceOf(BEANSTALK);
        season.rainSunrise(); // Flood with positive observedDeltaB, zero cappedDeltaB

        assertEq(IERC20(WETH).balanceOf(BEANSTALK), floodWethBefore, "no Flood proceeds");
        assertEq(bean.totalSupply(), supplyBefore, "no Flood mint");
    }

    /// @dev when one soppable Well has live Bean reserves below the minimum, higher
    /// Pump capped reserves, and an unavailable paired-asset USD price, production `gm` must
    /// still complete and grant zero Flood mint budget to the unavailable Well while flooding
    /// healthy Wells normally.
    function testGmFloodSucceedsWhenLowReserveWellHasUnavailableCappedOraclePrice() public {
        setReserves(BEAN_ETH_WELL, 1_000_000e6, 1_100 ether);
        setReserves(BEAN_WSTETH_WELL, 1_000_000e6, 1_200 ether);

        // Enter Rain via production gm().
        warpToNextSeasonAndUpdateOracles();
        bs.gm(users[1], 0);
        warpToNextSeasonAndUpdateOracles();
        bs.gm(users[1], 0);

        IMockFBeanstalk.Season memory beforeFlood = bs.time();
        assertTrue(beforeFlood.raining, "should be raining before Flood");

        // Second Well drops below C.WELL_MINIMUM_BEAN_BALANCE live, while its Pump still reports
        // capped reserves above the minimum and its paired-asset USD oracle becomes unavailable.
        setReserves(BEAN_WSTETH_WELL, 5e6, 1 ether);
        setCappedReserves(BEAN_WSTETH_WELL, 1_000_000e6, 1_200 ether);

        warpToNextSeasonAndUpdateOracles();
        IMockFBeanstalk.Implementation memory price = bs.getOracleImplementationForToken(WSTETH);
        vm.mockCall(price.target, abi.encodeWithSelector(price.selector), abi.encode(uint256(0)));

        uint256 ethFloodBefore = IERC20(WETH).balanceOf(BEANSTALK);
        uint256 wstethFloodBefore = IERC20(WSTETH).balanceOf(BEANSTALK);
        uint256 wstethPlentyBefore = bs.plentyPerRoot(beforeFlood.rainStart, BEAN_WSTETH_WELL);

        bs.gm(users[1], 0);
        vm.clearMockedCalls();

        IMockFBeanstalk.Season memory afterFlood = bs.time();
        assertEq(afterFlood.current, beforeFlood.current + 1, "gm should advance Season");
        assertEq(afterFlood.lastSopSeason, afterFlood.current, "healthy Well should Flood");
        assertGt(
            IERC20(WETH).balanceOf(BEANSTALK),
            ethFloodBefore,
            "healthy Well receives Flood proceeds"
        );
        assertEq(
            IERC20(WSTETH).balanceOf(BEANSTALK),
            wstethFloodBefore,
            "unavailable Well receives no Flood mint"
        );
        assertEq(
            bs.plentyPerRoot(afterFlood.rainStart, BEAN_WSTETH_WELL),
            wstethPlentyBefore,
            "unavailable Well plentyPerRoot unchanged"
        );
    }

    /// @dev when the low-live-reserve / higher-capped-reserve Well uses a
    /// Uniswap V3 (`0x02`) oracle whose TWAP returns 0, `LibUsdOracle` must return 0 rather than
    /// panicking on inversion so production `gm` completes and gives the unavailable Well 0 Flood.
    function testGmFloodSucceedsWhenLowReserveWellHasUnavailableUniswapTwapOracle() public {
        vm.prank(BEANSTALK);
        bs.updateOracleImplementationForToken(
            WSTETH,
            IMockFBeanstalk.Implementation(
                WSTETH_ETH_UNIV3_01_POOL,
                bytes4(0),
                bytes1(0x02),
                abi.encode(uint256(0))
            )
        );

        setReserves(BEAN_ETH_WELL, 1_000_000e6, 1_100 ether);
        setReserves(BEAN_WSTETH_WELL, 1_000_000e6, 1_200 ether);

        // Enter Rain via production gm() while the Uniswap oracle is healthy.
        warpToNextSeasonAndUpdateOracles();
        bs.gm(users[1], 0);
        warpToNextSeasonAndUpdateOracles();
        bs.gm(users[1], 0);

        IMockFBeanstalk.Season memory beforeFlood = bs.time();
        assertTrue(beforeFlood.raining, "should be raining before Flood");

        // Second Well drops below C.WELL_MINIMUM_BEAN_BALANCE live, while its Pump reports higher
        // capped reserves and its configured Uniswap 0x02 oracle fails (returning 0 TWAP).
        setReserves(BEAN_WSTETH_WELL, 5e6, 1 ether);
        setCappedReserves(BEAN_WSTETH_WELL, 1_000_000e6, 1_200 ether);

        warpToNextSeasonAndUpdateOracles();
        MockUniswapV3Pool(WSTETH_ETH_UNIV3_01_POOL).setOracleFailure(true);
        assertEq(
            bs.getUsdTokenPrice(WSTETH),
            0,
            "zero Uniswap TWAP should return 0 instead of panic"
        );

        uint256 ethFloodBefore = IERC20(WETH).balanceOf(BEANSTALK);
        uint256 wstethFloodBefore = IERC20(WSTETH).balanceOf(BEANSTALK);
        uint256 wstethPlentyBefore = bs.plentyPerRoot(beforeFlood.rainStart, BEAN_WSTETH_WELL);

        bs.gm(users[1], 0);

        IMockFBeanstalk.Season memory afterFlood = bs.time();
        assertEq(afterFlood.current, beforeFlood.current + 1, "gm should advance Season");
        assertEq(afterFlood.lastSopSeason, afterFlood.current, "healthy Well should Flood");
        assertGt(
            IERC20(WETH).balanceOf(BEANSTALK),
            ethFloodBefore,
            "healthy Well receives Flood proceeds"
        );
        assertEq(
            IERC20(WSTETH).balanceOf(BEANSTALK),
            wstethFloodBefore,
            "unavailable Well receives no Flood mint"
        );
        assertEq(
            bs.plentyPerRoot(afterFlood.rainStart, BEAN_WSTETH_WELL),
            wstethPlentyBefore,
            "unavailable Well plentyPerRoot unchanged"
        );
    }

    function testSopsWhenAtPeg() public {
        season.siloSunrise(25);
        Season memory s = seasonGetters.time();

        assertEq(s.lastSop, 0);
        assertEq(s.lastSopSeason, 0);
    }

    function testSopsBelowPeg() public {
        setDeltaBforWell(-1000e6, BEAN_ETH_WELL, WETH);
        season.siloSunrise(25);

        Season memory s = seasonGetters.time();
        assertEq(s.lastSop, 0);
        assertEq(s.lastSopSeason, 0);
    }

    function testOneSop() public {
        assertGt(bs.getBeanToMaxLpGpPerBdvRatio(), 0);

        address sopWell = BEAN_ETH_WELL;
        setReserves(sopWell, 1000000e6, 1100e18);

        // there's only one well, so sop amount into that well will be the current deltaB
        int256 currentDeltaB = bs.poolCurrentDeltaB(sopWell);

        // getSwapOut for how much Beanstalk will get for swapping this amount of beans
        uint256 amountOut = IWell(sopWell).getSwapOut(
            IERC20(BEAN),
            IERC20(WETH),
            uint256(currentDeltaB)
        );

        // take this amount out, multiply by sop precision then divide by rain roots (current roots)
        uint256 userCalcPlentyPerRoot = (amountOut * C.SOP_PRECISION) / bs.totalRoots(); // 2558534177813719812

        // user plenty will be plenty per root * user roots
        uint256 userCalcPlenty = (userCalcPlentyPerRoot * bs.balanceOfRoots(users[1])) /
            C.SOP_PRECISION; // 25595575914848452999

        season.rainSunrise();

        // verify the beanToMaxLpGpPerBdvRatio is zero after rain starts
        assertEq(bs.getBeanToMaxLpGpPerBdvRatio(), 0);

        bs.mow(users[1], BEAN);

        vm.expectEmit();
        emit SeasonOfPlentyField(0); // zero in this test since no beans in podline

        vm.expectEmit();
        emit SeasonOfPlentyWell(
            seasonGetters.time().current + 1, // flood will happen next season
            sopWell,
            WETH,
            51191151829696906017,
            48808848170
        );

        season.rainSunrise();

        Season memory s = seasonGetters.time();

        assertEq(s.lastSop, s.rainStart);
        assertEq(s.lastSopSeason, s.current);
        // check weth balance of beanstalk
        assertEq(IERC20(WETH).balanceOf(BEANSTALK), 51191151829696906017);
        // after the swap, the composition of the pools are
        uint256[] memory balances = IWell(sopWell).getReserves();
        assertEq(balances[0], 1048808848170);
        assertEq(balances[1], 1048808848170303093983);

        // tracks user plenty before update
        uint256 userPlenty = bs.balanceOfPlenty(users[1], sopWell);
        assertEq(userPlenty, userCalcPlenty);

        // tracks user plenty after update
        bs.mow(users[1], BEAN);

        SiloGettersFacet.AccountSeasonOfPlenty memory userSop = siloGetters.balanceOfSop(users[1]);
        assertEq(userSop.lastRain, 6);
        assertEq(userSop.lastSop, 6);
        assertEq(userSop.roots, 10004000e24);

        assertGt(userSop.farmerSops.length, 0);

        assertEq(userSop.farmerSops[0].well, sopWell);
        assertEq(userSop.farmerSops[0].wellsPlenty.plenty, userCalcPlenty);
        assertEq(userSop.farmerSops[0].wellsPlenty.plentyPerRoot, userCalcPlentyPerRoot);

        // each user should get half of the eth gained
        assertEq(bs.balanceOfPlenty(users[2], sopWell), userCalcPlenty);

        // tracks user2 plenty after update
        bs.mow(users[2], BEAN);
        userSop = siloGetters.balanceOfSop(users[2]);
        assertEq(userSop.lastRain, 6);
        assertEq(userSop.lastSop, 6);
        assertEq(userSop.roots, 10004000e24);
        assertEq(userSop.farmerSops[0].well, sopWell);
        assertEq(userSop.farmerSops[0].wellsPlenty.plenty, userCalcPlenty);
        assertEq(userSop.farmerSops[0].wellsPlenty.plentyPerRoot, userCalcPlentyPerRoot);

        // claims user plenty
        bs.mow(users[2], BEAN);
        vm.prank(users[2]);
        bs.claimPlenty(sopWell, 0);
        assertEq(bs.balanceOfPlenty(users[2], sopWell), 0);
        assertEq(IERC20(WETH).balanceOf(users[2]), userCalcPlenty);
    }

    function testMultipleSop() public {
        address sopWell = BEAN_ETH_WELL;
        setReserves(sopWell, 1000000e6, 1100e18);
        assertGt(bs.getBeanToMaxLpGpPerBdvRatio(), 0);

        season.rainSunrise();

        assertEq(bs.getBeanToMaxLpGpPerBdvRatio(), 0);
        bs.mow(users[2], BEAN);
        season.rainSunrise();
        season.droughtSunrise();

        setReserves(sopWell, 1048808848170, 1100e18);

        vm.expectEmit();
        emit SeasonOfPlentyField(0); // zero in this test since no beans in podline

        vm.expectEmit();
        emit SeasonOfPlentyWell(
            seasonGetters.time().current + 2, // flood will happen in two seasons
            sopWell,
            WETH,
            25900501355272002583,
            25290650473
        );

        season.rainSunrises(2);

        // sops p > 1
        Season memory s = seasonGetters.time();
        uint256[] memory reserves = IWell(sopWell).getReserves();

        assertEq(s.lastSop, s.rainStart);
        assertEq(s.lastSopSeason, s.current);
        assertEq(IERC20(WETH).balanceOf(BEANSTALK), 77091653184968908600);

        assertEq(reserves[0], 1074099498643);
        assertEq(reserves[1], 1074099498644727997417);

        // tracks user plenty before update
        uint256 userPlenty = bs.balanceOfPlenty(users[1], sopWell);
        assertEq(userPlenty, 38544532214605630101);

        // tracks user plenty after update
        bs.mow(users[1], sopWell);
        SiloGettersFacet.AccountSeasonOfPlenty memory userSop = siloGetters.balanceOfSop(users[1]);

        assertEq(userSop.lastRain, 9);
        assertEq(userSop.lastSop, 9);
        assertEq(userSop.roots, 10004000e24);
        assertEq(userSop.farmerSops[0].well, sopWell);
        assertEq(userSop.farmerSops[0].wellsPlenty.plenty, 38544532214605630101);
        assertEq(userSop.farmerSops[0].wellsPlenty.plentyPerRoot, 3852912056637907847);

        // tracks user2 plenty
        uint256 user2Plenty = bs.balanceOfPlenty(users[2], sopWell);
        assertEq(user2Plenty, 38547120970363278477);

        // tracks user2 plenty after update
        bs.mow(users[2], sopWell);
        userSop = siloGetters.balanceOfSop(users[2]);
        assertEq(userSop.lastRain, 9);
        assertEq(userSop.lastSop, 9);
        assertEq(userSop.roots, 10006000e24);
        assertEq(userSop.farmerSops[0].wellsPlenty.plenty, 38547120970363278477);
        assertEq(userSop.farmerSops[0].wellsPlenty.plentyPerRoot, 3852912056637907847);
    }

    function testWithCurrentBalances() public {
        address sopWell = BEAN_ETH_WELL;
        setReserves(sopWell, 1_000_000e6, 1_100e18);

        // set instantaneous reserves differently
        setInstantaneousReserves(sopWell, 900_000e6, 1_100e18);

        season.rainSunrise();
        bs.mow(users[2], sopWell);

        vm.expectEmit();
        emit SeasonOfPlentyField(0); // zero in this test since no beans in podline

        vm.expectEmit();
        emit SeasonOfPlentyWell(
            seasonGetters.time().current + 1, // flood will happen in two seasons
            sopWell,
            WETH,
            51191151829696906017,
            48808848170
        );

        season.rainSunrise();
        // end before each from hardhat test

        // sops p > 1
        Season memory s = seasonGetters.time();
        uint256[] memory reserves = IWell(sopWell).getReserves();

        assertEq(s.lastSop, s.rainStart);
        assertEq(s.lastSopSeason, s.current);
        assertEq(IERC20(WETH).balanceOf(BEANSTALK), 51191151829696906017);

        assertEq(reserves[0], 1048808848170);
        assertEq(reserves[1], 1048808848170303093983);

        // tracks user plenty before update
        uint256 userPlenty = bs.balanceOfPlenty(users[1], sopWell);
        assertEq(userPlenty, 25595575914848452999);

        // tracks user plenty after update
        bs.mow(users[1], BEAN);
        SiloGettersFacet.AccountSeasonOfPlenty memory userSop = siloGetters.balanceOfSop(users[1]);

        assertEq(userSop.lastRain, 6);
        assertEq(userSop.lastSop, 6);
        assertEq(userSop.roots, 10004000e24);
        assertEq(userSop.farmerSops[0].wellsPlenty.plenty, 25595575914848452999);
        assertEq(userSop.farmerSops[0].wellsPlenty.plentyPerRoot, 2558534177813719812);

        // tracks user2 plenty
        uint256 user2Plenty = bs.balanceOfPlenty(users[2], sopWell);
        assertEq(user2Plenty, 25595575914848452999);

        // tracks user2 plenty after update
        bs.mow(users[2], sopWell);
        userSop = siloGetters.balanceOfSop(users[2]);
        assertEq(userSop.lastRain, 6);
        assertEq(userSop.lastSop, 6);
        assertEq(userSop.roots, 10004000e24);
        assertEq(userSop.farmerSops[0].wellsPlenty.plenty, 25595575914848452999);
        assertEq(userSop.farmerSops[0].wellsPlenty.plentyPerRoot, 2558534177813719812);

        // claims user plenty
        bs.mow(users[2], sopWell);
        vm.prank(users[2]);
        bs.claimPlenty(sopWell, 0);
        assertEq(bs.balanceOfPlenty(users[2], sopWell), 0);
        assertEq(IERC20(WETH).balanceOf(users[2]), 25595575914848452999);
    }

    /// @dev complete test for real sunrise sop with reasonably high l2sr
    function testSopUsingRealSunriseReasonablyHighL2SR() public {
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setReserves(BEAN_WSTETH_WELL, 1000000e6, 1200e18);

        // mints beans to first test user
        uint256 beans = 100_000e6;
        // increase bean supply so that flood will mint something, but not too much to prevent
        // lowering l2sr
        bean.mint(users[1], beans * 10);
        season.setSoilE(beans);
        // sows beans
        vm.prank(users[1]);
        bs.sow(beans, 1, 0);

        warpToNextSeasonAndUpdateOracles();
        bs.sunrise(); // not raining, caseId 74

        // assert that the liquidity to supply ratio is at least, reasonably high
        assertGt(bs.getLiquidityToSupplyRatio(), 0.4e18);

        warpToNextSeasonAndUpdateOracles();
        bs.sunrise(); // start raining, caseId 78

        warpToNextSeasonAndUpdateOracles();

        bs.sunrise(); // sop, caseId 78

        IMockFBeanstalk.Season memory s = bs.time();
        // verify a sop a happened
        assertEq(s.lastSop, s.rainStart, "lastSop should be equal to rainStart");
        assertEq(s.lastSopSeason, s.current, "lastSopSeason should be equal to current season");

        // check amount of soil issued
        uint256 initialSoil = bs.initialSoil();
        assertGt(initialSoil, 0, "soil should be issued because we flooded");

        uint256 floodHarvestablePods = bs.floodHarvestablePods();
        assertGt(
            floodHarvestablePods,
            0,
            "flood should have made some harvestable pods specifically from flooding"
        );

        // call mow to update plenty amount for user
        bs.mow(users[1], BEAN);

        // test claimAllPlenty function
        vm.prank(users[1]);
        IMockFBeanstalk.ClaimPlentyData[] memory allPlenty = bs.claimAllPlenty(0);
        for (uint256 i = 0; i < allPlenty.length; i++) {
            require(allPlenty[i].plenty > 0, "No plenty found for token");
            address token = allPlenty[i].token;
            if (token == WSTETH) {
                assertEq(allPlenty[i].plenty, 52277442494667773084);
            }
            if (token == WETH) {
                assertEq(allPlenty[i].plenty, 25595575914848452999);
            }
        }
    }

    /// @dev tests that a flood occurs with excessively high l2sr
    function testSopUsingRealSunriseExecessivelyHighL2SR() public {
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setReserves(BEAN_WSTETH_WELL, 1000000e6, 1200e18);

        // mints beans to first test user
        uint256 beans = 100_000e6;
        // increase bean supply so that flood will mint something, but not too much to prevent
        // lowering l2sr
        bean.mint(users[1], beans * 5);
        season.setSoilE(beans);
        // sows beans
        vm.prank(users[1]);
        bs.sow(beans, 1, 0);

        warpToNextSeasonAndUpdateOracles();
        bs.sunrise(); // not raining, caseId 110

        // assert that the liquidity to supply ratio is excessively high
        assertGt(bs.getLiquidityToSupplyRatio(), 0.8e18);

        warpToNextSeasonAndUpdateOracles();
        bs.sunrise(); // start raining, caseId 114
        warpToNextSeasonAndUpdateOracles();

        bs.sunrise(); // sop, caseId 114

        IMockFBeanstalk.Season memory s = bs.time();
        // verify a sop a happened
        assertEq(s.lastSop, s.rainStart, "lastSop should be equal to rainStart");
        assertEq(s.lastSopSeason, s.current, "lastSopSeason should be equal to current season");
    }

    function testSunriseDefersWellPayoutsWhenPriceIsUnavailable() public {
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setReserves(BEAN_WSTETH_WELL, 1000000e6, 1200e18);

        uint256 beans = 100_000e6;
        bean.mint(users[1], beans * 5);
        season.setSoilE(beans);
        vm.prank(users[1]);
        bs.sow(beans, 1, 0);

        warpToNextSeasonAndUpdateOracles();
        bs.sunrise();
        warpToNextSeasonAndUpdateOracles();
        bs.sunrise();

        IMockFBeanstalk.Season memory beforeSunrise = bs.time();
        assertTrue(beforeSunrise.raining);

        warpToNextSeasonAndUpdateOracles();
        IMockFBeanstalk.Implementation memory price = bs.getOracleImplementationForToken(WSTETH);
        vm.mockCall(price.target, abi.encodeWithSelector(price.selector), abi.encode(uint256(0)));
        bs.sunrise();
        vm.clearMockedCalls();

        IMockFBeanstalk.Season memory deferred = bs.time();
        assertEq(deferred.current, beforeSunrise.current + 1);
        assertTrue(deferred.raining);
        assertEq(deferred.rainStart, beforeSunrise.rainStart);
        assertGt(bs.floodHarvestablePods(), 0);
        assertEq(deferred.lastSop, beforeSunrise.lastSop);
        assertEq(deferred.lastSopSeason, beforeSunrise.lastSopSeason);
        assertEq(bs.plentyPerRoot(deferred.rainStart, BEAN_ETH_WELL), 0);
        assertEq(bs.plentyPerRoot(deferred.rainStart, BEAN_WSTETH_WELL), 0);

        warpToNextSeasonAndUpdateOracles();
        bs.sunrise();
        IMockFBeanstalk.Season memory resumed = bs.time();
        assertEq(resumed.lastSopSeason, resumed.current);
        assertGt(bs.plentyPerRoot(resumed.rainStart, BEAN_ETH_WELL), 0);
        assertGt(bs.plentyPerRoot(resumed.rainStart, BEAN_WSTETH_WELL), 0);

        bs.mow(users[1], BEAN);
        uint256 plenty = bs.balanceOfPlenty(users[1], BEAN_WSTETH_WELL);
        assertGt(plenty, 0);
        uint256 balanceBeforeClaim = IERC20(WSTETH).balanceOf(users[1]);
        vm.prank(users[1]);
        bs.claimPlenty(BEAN_WSTETH_WELL, 0);
        assertEq(IERC20(WSTETH).balanceOf(users[1]), balanceBeforeClaim + plenty);
        assertEq(bs.balanceOfPlenty(users[1], BEAN_WSTETH_WELL), 0);
    }

    function testSunriseDefersWellPayoutsWhenUniswapOracleReturnsZeroTwap() public {
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);
        setReserves(BEAN_WSTETH_WELL, 1000000e6, 1200e18);

        uint256 beans = 100_000e6;
        bean.mint(users[1], beans * 5);
        season.setSoilE(beans);
        vm.prank(users[1]);
        bs.sow(beans, 1, 0);

        warpToNextSeasonAndUpdateOracles();
        bs.sunrise();
        warpToNextSeasonAndUpdateOracles();
        bs.sunrise();

        IMockFBeanstalk.Season memory beforeSunrise = bs.time();
        assertTrue(beforeSunrise.raining);

        // Configure WSTETH with a real encodeType == 0x02 Uniswap V3 oracle whose observe()
        // fails so LibUniswapOracle.getTwap returns 0.
        MockFailingUniswapV3Pool failingPool = new MockFailingUniswapV3Pool(WSTETH, WETH);
        vm.prank(bs.owner());
        bs.updateOracleImplementationForToken(
            WSTETH,
            IMockFBeanstalk.Implementation(
                address(failingPool),
                bytes4(0),
                bytes1(0x02),
                abi.encode(uint256(3600))
            )
        );

        // Strict wrappers still revert with USD Oracle call failed (not division-by-zero panic).
        vm.expectRevert("Well: USD Oracle call failed");
        bs.poolCurrentDeltaB(BEAN_WSTETH_WELL);
        vm.expectRevert("Well: USD Oracle call failed");
        bs.cappedReservesDeltaB(BEAN_WSTETH_WELL);

        warpToNextSeasonAndUpdateOracles();
        bs.sunrise();

        IMockFBeanstalk.Season memory deferred = bs.time();
        assertEq(deferred.current, beforeSunrise.current + 1, "Sunrise should advance");
        assertTrue(deferred.raining, "should remain raining");
        assertEq(deferred.rainStart, beforeSunrise.rainStart, "rainStart unchanged");
        assertGt(bs.floodHarvestablePods(), 0, "Field should advance");
        assertEq(deferred.lastSop, beforeSunrise.lastSop, "lastSop unchanged");
        assertEq(deferred.lastSopSeason, beforeSunrise.lastSopSeason, "lastSopSeason unchanged");
        assertEq(
            bs.plentyPerRoot(deferred.rainStart, BEAN_ETH_WELL),
            0,
            "ETH Well payout deferred"
        );
        assertEq(
            bs.plentyPerRoot(deferred.rainStart, BEAN_WSTETH_WELL),
            0,
            "WSTETH Well payout deferred"
        );
    }

    function testCappedReservesDeltaBWithPriceValidityReportsUnavailableOracleWhenSpotBelowMin()
        public
    {
        DeltaBPriceValidityHarness harness = new DeltaBPriceValidityHarness();
        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = harness.currentDeltaBWithPriceValidity.selector;
        selectors[1] = harness.cappedReservesDeltaBWithPriceValidity.selector;
        IDiamondCut.FacetCut[] memory cuts = new IDiamondCut.FacetCut[](1);
        cuts[0] = IDiamondCut.FacetCut(address(harness), IDiamondCut.FacetCutAction.Add, selectors);
        vm.prank(bs.owner());
        IDiamondCut(BEANSTALK).diamondCut(cuts, address(0), "");

        // Spot Bean balance is below C.WELL_MINIMUM_BEAN_BALANCE (10e6), while capped reserves
        // are above the minimum.
        setReserves(BEAN_WSTETH_WELL, 5e6, 1e18);
        setCappedReserves(BEAN_WSTETH_WELL, 1_000_000e6, 1_200e18);

        IMockFBeanstalk.Implementation memory price = bs.getOracleImplementationForToken(WSTETH);
        vm.mockCall(price.target, abi.encodeWithSelector(price.selector), abi.encode(uint256(0)));

        // Spot check returns (0, true) without hitting the USD oracle.
        (int256 spotDeltaB, bool spotPriceAvailable) = DeltaBPriceValidityHarness(BEANSTALK)
            .currentDeltaBWithPriceValidity(BEAN_WSTETH_WELL);
        assertEq(spotDeltaB, 0);
        assertTrue(spotPriceAvailable);

        // Capped check queries the USD oracle and reports unavailable instead of reverting.
        (
            int256 cappedDeltaB,
            uint256[] memory cappedReserves,
            bool cappedPriceAvailable
        ) = DeltaBPriceValidityHarness(BEANSTALK).cappedReservesDeltaBWithPriceValidity(
                BEAN_WSTETH_WELL
            );
        assertEq(cappedDeltaB, 0);
        assertEq(cappedReserves.length, 2);
        assertFalse(cappedPriceAvailable);

        // Reverting wrapper preserves existing behavior for non-Sunrise callers.
        vm.expectRevert("Well: USD Oracle call failed");
        bs.cappedReservesDeltaB(BEAN_WSTETH_WELL);

        vm.clearMockedCalls();

        (cappedDeltaB, cappedReserves, cappedPriceAvailable) = DeltaBPriceValidityHarness(BEANSTALK)
            .cappedReservesDeltaBWithPriceValidity(BEAN_WSTETH_WELL);
        assertGt(cappedDeltaB, 0);
        assertEq(cappedReserves.length, 2);
        assertTrue(cappedPriceAvailable);
    }

    function testFloodWithNoSoppableWellsDoesNotUnderflowOrAdvanceLastSop() public {
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);

        season.rainSunrise();
        bs.mow(users[1], BEAN);
        season.rainSunrise();

        Season memory beforeRetire = seasonGetters.time();
        assertGt(beforeRetire.lastSop, 0);

        address[] memory wells = bs.getWhitelistedWellLpTokens();
        for (uint256 i; i < wells.length; i++) {
            vm.prank(BEANSTALK);
            bs.dewhitelistToken(wells[i]);
        }

        season.droughtSunrise();
        season.rainSunrise(); // new rain with 0 soppable wells
        season.rainSunrise(); // flood sunrise with 0 soppable wells

        Season memory afterFlood = seasonGetters.time();
        assertGt(afterFlood.rainStart, beforeRetire.rainStart);
        assertEq(afterFlood.lastSop, beforeRetire.lastSop);
        assertEq(afterFlood.lastSopSeason, beforeRetire.lastSopSeason);
    }

    function testCalculateSopPerWell() public pure {
        LibFlood.WellDeltaB[] memory wellDeltaBs = new LibFlood.WellDeltaB[](3);
        wellDeltaBs[0].deltaB = 100;
        wellDeltaBs[1].deltaB = 100;
        wellDeltaBs[2].deltaB = -100;
        wellDeltaBs = calculateSopPerWellHelper(wellDeltaBs);
        assertEq(wellDeltaBs[0].deltaB, 50);
        assertEq(wellDeltaBs[1].deltaB, 50);
        assertEq(wellDeltaBs[2].deltaB, -100);

        wellDeltaBs = new LibFlood.WellDeltaB[](4);
        wellDeltaBs[0].deltaB = 90;
        wellDeltaBs[1].deltaB = 80;
        wellDeltaBs[2].deltaB = 20;
        wellDeltaBs[3].deltaB = -120;
        wellDeltaBs = calculateSopPerWellHelper(wellDeltaBs);
        assertEq(wellDeltaBs[0].deltaB, 40);
        assertEq(wellDeltaBs[1].deltaB, 30);
        assertEq(wellDeltaBs[2].deltaB, 0);
        assertEq(wellDeltaBs[3].deltaB, -120);

        wellDeltaBs = new LibFlood.WellDeltaB[](7);
        wellDeltaBs[0].deltaB = 90;
        wellDeltaBs[1].deltaB = 80;
        wellDeltaBs[2].deltaB = 70;
        wellDeltaBs[3].deltaB = 60;
        wellDeltaBs[4].deltaB = 50;
        wellDeltaBs[5].deltaB = 40;
        wellDeltaBs[6].deltaB = -120;
        wellDeltaBs = calculateSopPerWellHelper(wellDeltaBs);
        assertEq(wellDeltaBs[0].deltaB, 70);
        assertEq(wellDeltaBs[1].deltaB, 60);
        assertEq(wellDeltaBs[2].deltaB, 50);
        assertEq(wellDeltaBs[3].deltaB, 40);
        assertEq(wellDeltaBs[4].deltaB, 30);
        assertEq(wellDeltaBs[5].deltaB, 20);
        assertEq(wellDeltaBs[6].deltaB, -120);

        wellDeltaBs = new LibFlood.WellDeltaB[](4);
        wellDeltaBs[0].deltaB = 90;
        wellDeltaBs[1].deltaB = 80;
        wellDeltaBs[2].deltaB = -70;
        wellDeltaBs[3].deltaB = -200;
        wellDeltaBs = calculateSopPerWellHelper(wellDeltaBs);
        assertEq(wellDeltaBs[0].deltaB, 0);
        assertEq(wellDeltaBs[1].deltaB, 0);
        assertEq(wellDeltaBs[2].deltaB, -70);
        assertEq(wellDeltaBs[3].deltaB, -200);

        wellDeltaBs = new LibFlood.WellDeltaB[](1);
        wellDeltaBs[0].deltaB = 90;
        wellDeltaBs = calculateSopPerWellHelper(wellDeltaBs);
        assertEq(wellDeltaBs[0].deltaB, 90);

        // This can occur if the twaDeltaB is positive, but the instanteous deltaB is negative or 0
        // In this case, no reductions are needed.
        wellDeltaBs = new LibFlood.WellDeltaB[](2);
        wellDeltaBs[0].deltaB = 90;
        wellDeltaBs[1].deltaB = -100;
        wellDeltaBs = calculateSopPerWellHelper(wellDeltaBs);
        assertEq(wellDeltaBs[0].deltaB, 0);

        // test just 2 wells, all positive
        wellDeltaBs = new LibFlood.WellDeltaB[](2);
        wellDeltaBs[0].deltaB = 90;
        wellDeltaBs[1].deltaB = 80;
        wellDeltaBs = calculateSopPerWellHelper(wellDeltaBs);
        assertEq(wellDeltaBs[0].deltaB, 90);
        assertEq(wellDeltaBs[1].deltaB, 80);

        // test just 2 wells, one negative
        wellDeltaBs = new LibFlood.WellDeltaB[](2);
        wellDeltaBs[0].deltaB = 90;
        wellDeltaBs[1].deltaB = -80;
        wellDeltaBs = calculateSopPerWellHelper(wellDeltaBs);
        assertEq(wellDeltaBs[0].deltaB, 10);
        assertEq(wellDeltaBs[1].deltaB, -80);
    }

    function testSopAndDewhitelist() public {
        address sopWell = BEAN_ETH_WELL;
        setReserves(sopWell, 1000000e6, 1100e18);

        // there's only one well, so sop amount into that well will be the current deltaB
        int256 currentDeltaB = bs.poolCurrentDeltaB(sopWell);

        // getSwapOut for how much Beanstalk will get for swapping this amount of beans
        uint256 amountOut = IWell(sopWell).getSwapOut(
            IERC20(BEAN),
            IERC20(WETH),
            uint256(currentDeltaB)
        );

        // take this amount out, multiply by sop precision then divide by rain roots (current roots)
        uint256 userCalcPlentyPerRoot = (amountOut * C.SOP_PRECISION) / bs.totalRoots(); // 2558534177813719812

        // user plenty will be plenty per root * user roots
        uint256 userCalcPlenty = (userCalcPlentyPerRoot * bs.balanceOfRoots(users[1])) /
            C.SOP_PRECISION; // 25595575914848452999

        season.rainSunrise(); // start raining
        bs.mow(users[1], BEAN);

        vm.expectEmit();
        emit SeasonOfPlentyWell(
            seasonGetters.time().current + 1, // flood will happen next season
            sopWell,
            WETH,
            51191151829696906017,
            48808848170
        );

        season.rainSunrise(); // first sop

        // de-whitelist bean eth well
        vm.prank(BEANSTALK);
        bs.dewhitelistToken(BEAN_ETH_WELL);

        Season memory s = seasonGetters.time();

        assertEq(s.lastSop, s.rainStart);
        assertEq(s.lastSopSeason, s.current);
        // check weth balance of beanstalk
        assertEq(IERC20(WETH).balanceOf(BEANSTALK), 51191151829696906017);
        // after the swap, the composition of the pools are
        uint256[] memory balances = IWell(sopWell).getReserves();
        assertEq(balances[0], 1048808848170);
        assertEq(balances[1], 1048808848170303093983);

        // tracks user plenty before update
        uint256 userPlenty = bs.balanceOfPlenty(users[1], sopWell);
        assertEq(userPlenty, userCalcPlenty);

        // tracks user plenty after update
        bs.mow(users[1], BEAN);

        SiloGettersFacet.AccountSeasonOfPlenty memory userSop = siloGetters.balanceOfSop(users[1]);
        assertEq(userSop.lastRain, 6);
        assertEq(userSop.lastSop, 6);
        assertEq(userSop.roots, 10004000e24);

        assertGt(userSop.farmerSops.length, 0);

        assertEq(userSop.farmerSops[0].well, sopWell, "incorrect sop well");
        assertEq(userSop.farmerSops[0].wellsPlenty.plenty, userCalcPlenty, "incorrect plenty");
        assertEq(
            userSop.farmerSops[0].wellsPlenty.plentyPerRoot,
            userCalcPlentyPerRoot,
            "incorrect plenty per root"
        );

        // each user should get half of the eth gained
        assertEq(bs.balanceOfPlenty(users[2], sopWell), userCalcPlenty);

        // tracks user2 plenty after update
        bs.mow(users[2], BEAN);
        userSop = siloGetters.balanceOfSop(users[2]);
        assertEq(userSop.lastRain, 6);
        assertEq(userSop.lastSop, 6);
        assertEq(userSop.roots, 10004000e24);
        assertEq(userSop.farmerSops[0].well, sopWell);
        assertEq(userSop.farmerSops[0].wellsPlenty.plenty, userCalcPlenty);
        assertEq(userSop.farmerSops[0].wellsPlenty.plentyPerRoot, userCalcPlentyPerRoot);

        // claims user plenty
        bs.mow(users[2], BEAN);
        vm.prank(users[2]);
        bs.claimPlenty(sopWell, 0);
        assertEq(
            bs.balanceOfPlenty(users[2], sopWell),
            0,
            "balance of plenty not cleared after claim"
        );
        assertEq(
            IERC20(WETH).balanceOf(users[2]),
            userCalcPlenty,
            "user balance not correct after claim"
        );
    }

    /// @notice claimAllPlenty claims checkpointed Flood rewards from dewhitelisted soppable Wells as well as active Wells.
    function testClaimAllPlentyIncludesDewhitelistedWell() public {
        setReserves(BEAN_ETH_WELL, 1_000_000e6, 1_100e18);
        setReserves(BEAN_WSTETH_WELL, 1_000_000e6, 1_200e18);

        season.rainSunrise(); // start raining
        bs.mow(users[1], BEAN);
        season.rainSunrise(); // sop across both wells

        // Dewhitelist BEAN_ETH_WELL while retaining its historical isSoppable status
        vm.prank(BEANSTALK);
        bs.dewhitelistToken(BEAN_ETH_WELL);

        // Checkpoint plenty for users[1]
        bs.mow(users[1], BEAN);

        uint256 expectedWethPlenty = bs.balanceOfPlenty(users[1], BEAN_ETH_WELL);
        uint256 expectedWstethPlenty = bs.balanceOfPlenty(users[1], BEAN_WSTETH_WELL);
        assertGt(expectedWethPlenty, 0, "expected positive plenty for dewhitelisted well");
        assertGt(expectedWstethPlenty, 0, "expected positive plenty for active well");

        uint256 wethBefore = IERC20(WETH).balanceOf(users[1]);
        uint256 wstethBefore = IERC20(WSTETH).balanceOf(users[1]);

        vm.prank(users[1]);
        IMockFBeanstalk.ClaimPlentyData[] memory allPlenty = bs.claimAllPlenty(0);

        bool foundWeth;
        bool foundWsteth;
        for (uint256 i; i < allPlenty.length; ++i) {
            if (allPlenty[i].token == WETH) {
                assertEq(allPlenty[i].plenty, expectedWethPlenty);
                foundWeth = true;
            } else if (allPlenty[i].token == WSTETH) {
                assertEq(allPlenty[i].plenty, expectedWstethPlenty);
                foundWsteth = true;
            }
        }
        assertTrue(foundWeth, "claimAllPlenty must include dewhitelisted soppable well");
        assertTrue(foundWsteth, "claimAllPlenty must include active soppable well");

        assertEq(IERC20(WETH).balanceOf(users[1]) - wethBefore, expectedWethPlenty);
        assertEq(IERC20(WSTETH).balanceOf(users[1]) - wstethBefore, expectedWstethPlenty);
        assertEq(bs.balanceOfPlenty(users[1], BEAN_ETH_WELL), 0);
        assertEq(bs.balanceOfPlenty(users[1], BEAN_WSTETH_WELL), 0);
    }

    function testDewhitelistAndMoreSops() public {
        address sopWell = BEAN_ETH_WELL;
        setReserves(sopWell, 1000000e6, 1100e18);

        // there's only one well, so sop amount into that well will be the current deltaB
        int256 currentDeltaB = bs.poolCurrentDeltaB(sopWell);

        // getSwapOut for how much Beanstalk will get for swapping this amount of beans
        uint256 amountOut = IWell(sopWell).getSwapOut(
            IERC20(BEAN),
            IERC20(WETH),
            uint256(currentDeltaB)
        );

        // take this amount out, multiply by sop precision then divide by rain roots (current roots)
        uint256 userCalcPlentyPerRoot = (amountOut * C.SOP_PRECISION) / bs.totalRoots(); // 2558534177813719812

        // user plenty will be plenty per root * user roots
        uint256 userCalcPlenty = (userCalcPlentyPerRoot * bs.balanceOfRoots(users[1])) /
            C.SOP_PRECISION; // 25595575914848452999

        season.rainSunrise(); // start raining
        bs.mow(users[1], BEAN);

        vm.expectEmit();
        emit SeasonOfPlentyWell(
            seasonGetters.time().current + 1, // flood will happen next season
            sopWell,
            WETH,
            51191151829696906017,
            48808848170
        );

        season.rainSunrise(); // first sop

        // de-whitelist bean eth well
        vm.prank(BEANSTALK);
        bs.dewhitelistToken(BEAN_ETH_WELL);

        // mow after dewhitelist
        bs.mow(users[1], BEAN);
        season.rainSunrise(); // sop one more after dewhitelist

        // get balance of plenty
        bs.balanceOfPlenty(users[1], sopWell);

        setReserves(sopWell, 1_000_000e6, 900e18);

        // stop sopping
        season.siloSunrise(0);
        season.siloSunrise(0);
        bs.mow(users[1], BEAN);

        setReserves(sopWell, 1_000_000e6, 1_100e18);
        // start sopping again
        season.rainSunrise();
        season.rainSunrise();

        // neither of these should revert
        bs.mow(users[1], BEAN);
        bs.balanceOfPlenty(users[1], sopWell);
    }

    function testRainStartCarriesForwardRetiredWellPlentyPerRoot() public {
        setReserves(BEAN_ETH_WELL, 1_000_000e6, 1_100e18);

        season.rainSunrise();
        season.rainSunrise();
        uint32 priorRainStart = seasonGetters.time().rainStart;
        uint256 priorPlentyPerRoot = seasonGetters.plentyPerRoot(priorRainStart, BEAN_ETH_WELL);
        assertGt(priorPlentyPerRoot, 0);

        season.droughtSunrise();
        vm.prank(BEANSTALK);
        bs.dewhitelistToken(BEAN_ETH_WELL);

        season.rainSunrise();
        uint32 newRainStart = seasonGetters.time().rainStart;
        assertGt(newRainStart, priorRainStart);
        assertEq(seasonGetters.plentyPerRoot(newRainStart, BEAN_ETH_WELL), priorPlentyPerRoot);
    }

    /// @dev End to end: after a retired Well's Flood, a later Rain floods another
    /// Well. An account that processed the old Flood can still mow, and an account that never
    /// mowed keeps its old Plenty.
    function testRetiredWellPlentySurvivesLaterRainFlood() public {
        setReserves(BEAN_ETH_WELL, 1_000_000e6, 1_100e18);
        season.rainSunrise(); // start Rain
        season.rainSunrise(); // Flood into the ETH Well

        // users[1] processes the old Flood; users[2] never mows.
        bs.mow(users[1], BEAN);
        uint256 processedPlenty = bs.balanceOfPlenty(users[1], BEAN_ETH_WELL);
        uint256 unprocessedPlenty = bs.balanceOfPlenty(users[2], BEAN_ETH_WELL);
        assertGt(processedPlenty, 0);
        assertGt(unprocessedPlenty, 0);

        season.droughtSunrise();
        vm.prank(BEANSTALK);
        bs.dewhitelistToken(BEAN_ETH_WELL);

        // A new Rain floods only the wstETH Well.
        setReserves(BEAN_WSTETH_WELL, 10_000e6, 11 ether);
        season.rainSunrise(); // start Rain
        season.rainSunrise(); // Flood into the wstETH Well
        Season memory t = seasonGetters.time();
        assertEq(t.lastSop, t.rainStart, "new Flood processed");
        assertGt(seasonGetters.plentyPerRoot(t.rainStart, BEAN_WSTETH_WELL), 0);

        // Neither call reverts, and retired-Well Plenty is preserved.
        bs.mow(users[1], BEAN);
        bs.mow(users[2], BEAN);
        assertEq(bs.balanceOfPlenty(users[1], BEAN_ETH_WELL), processedPlenty, "processed");
        assertEq(bs.balanceOfPlenty(users[2], BEAN_ETH_WELL), unprocessedPlenty, "unprocessed");
    }

    /**
     * @notice retiring the last currently soppable Well during Rain must not
     * stop Sunrise. Flood has no Well to sell into, so it skips the sale.
     */
    function testRainContinuesAfterLastSoppableWellRemoved() public {
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);

        season.rainSunrise(); // start raining
        bs.mow(users[1], BEAN);
        season.rainSunrise(); // first sop
        assertGt(bs.totalRainRoots(), 0, "no Rain Roots");

        // retire every soppable Well.
        address[] memory wells = bs.getWhitelistedWellLpTokens();
        for (uint256 i; i < wells.length; i++) {
            vm.prank(BEANSTALK);
            bs.dewhitelistToken(wells[i]);
        }

        uint32 seasonBefore = seasonGetters.time().current;
        season.rainSunrise(); // would sop, but there is no Well to sop into
        season.rainSunrise();

        assertEq(seasonGetters.time().current, seasonBefore + 2, "Sunrise did not advance");
        assertTrue(seasonGetters.time().raining, "Rain stopped");

        (IMockFBeanstalk.WellDeltaB[] memory wellDeltaBs, , , ) = bs.getWellsByDeltaB();
        assertEq(wellDeltaBs.length, 0, "a soppable Well is still whitelisted");
    }

    /**
     * @notice starting a new Rain with 0 soppable Wells must not advance
     * `lastSop` / `lastSopSeason`, preserving prior Plenty and keeping `mow` working.
     */
    function testNewRainWithNoSoppableWellsPreservesLastSopAndPriorPlenty() public {
        setReserves(BEAN_ETH_WELL, 1_000_000e6, 1_100e18);

        season.rainSunrise(); // start first rain
        bs.mow(users[1], BEAN);
        season.rainSunrise(); // first sop

        Season memory afterFirstSop = seasonGetters.time();
        assertEq(afterFirstSop.lastSop, afterFirstSop.rainStart);
        assertEq(afterFirstSop.lastSopSeason, afterFirstSop.current);

        uint256 user1PlentyBefore = bs.balanceOfPlenty(users[1], BEAN_ETH_WELL);
        uint256 user2PlentyBefore = bs.balanceOfPlenty(users[2], BEAN_ETH_WELL);
        assertGt(user1PlentyBefore, 0, "user1 expected prior plenty");
        assertGt(user2PlentyBefore, 0, "user2 expected prior plenty");

        // Mow user1 after the first SOP; leave user2 unmowed to exercise both paths.
        bs.mow(users[1], BEAN);

        // Retire every soppable Well.
        address[] memory wells = bs.getWhitelistedWellLpTokens();
        for (uint256 i; i < wells.length; i++) {
            vm.prank(BEANSTALK);
            bs.dewhitelistToken(wells[i]);
        }

        // End the first Rain, add pods, start a NEW Rain, and run Flood Sunrises with 0 Wells.
        season.droughtSunrise();
        bs.incrementTotalPodsE(bs.activeField(), 10_000e6);

        season.rainSunrise(); // new rainStart with 0 soppable Wells
        uint32 newRainStart = seasonGetters.time().rainStart;
        assertGt(newRainStart, afterFirstSop.rainStart, "new rain did not start");

        season.rainSunrise(); // flood sunrise 1 (0 Wells)
        season.rainSunrise(); // flood sunrise 2 (0 Wells)

        Season memory afterEmptyFloods = seasonGetters.time();
        assertEq(afterEmptyFloods.lastSop, afterFirstSop.lastSop, "lastSop should not advance");
        assertEq(
            afterEmptyFloods.lastSopSeason,
            afterFirstSop.lastSopSeason,
            "lastSopSeason should not advance"
        );
        assertGt(bs.floodHarvestablePods(), 0, "podline should still flood");

        // Existing holders can still mow and retain / claim their prior Plenty.
        bs.mow(users[1], BEAN);
        bs.mow(users[2], BEAN);
        assertEq(bs.balanceOfPlenty(users[1], BEAN_ETH_WELL), user1PlentyBefore);
        assertEq(bs.balanceOfPlenty(users[2], BEAN_ETH_WELL), user2PlentyBefore);

        uint256 user2WethBefore = IERC20(WETH).balanceOf(users[2]);
        vm.prank(users[2]);
        bs.claimPlenty(BEAN_ETH_WELL, 0);
        assertEq(bs.balanceOfPlenty(users[2], BEAN_ETH_WELL), 0);
        assertEq(IERC20(WETH).balanceOf(users[2]), user2WethBefore + user2PlentyBefore);
    }

    // test making Beans harvestable
    function testHarvestablePodlineLessThanPointOnePercent(uint256 amount) public {
        setReserves(BEAN_ETH_WELL, 1000000e6, 1100e18);

        amount = bound(amount, 1, 1_000e6);

        // "buy" some pods
        bs.incrementTotalPodsE(bs.activeField(), amount);

        uint256 initialBeanSupply = bean.totalSupply();
        uint256 initialPodLine = bs.podIndex(bs.activeField());
        uint256 initialHarvestable = bs.totalHarvestableForActiveField();

        season.rainSunrise();
        bs.mow(users[1], BEAN);

        vm.expectEmit();

        emit SeasonOfPlentyField(amount);

        season.rainSunrise();

        uint256 newHarvestable = bs.totalHarvestableForActiveField();
        uint256 newBeanSupply = bean.totalSupply();
        uint256 newPodLine = bs.podIndex(bs.activeField());

        assertGt(newBeanSupply, initialBeanSupply); // Beans were minted
        assertEq(newHarvestable, initialPodLine); // Pods cleared to end of podline because podline was <0.1% of supply
        assertGt(initialPodLine, 0); // Start of test had a podline
        assertLe(newHarvestable, newPodLine); // All pods became harvestable, but nore more than the podline
        assertEq(initialHarvestable, 0); // Before flood, no pods were harvestable
    }

    function testHarvestablePodlineMoreThanPointOnePercent(uint256 amount) public {
        setReserves(BEAN_ETH_WELL, 1_000_000e6, 1_100e18);

        amount = bound(amount, 10_000e6, 100_000e6);

        bs.incrementTotalPodsE(bs.activeField(), amount);
        uint256 initialBeanSupply = bean.totalSupply();
        uint256 initialPodLine = bs.podIndex(bs.activeField());
        uint256 initialHarvestable = bs.totalHarvestableForActiveField();

        season.rainSunrise();
        bs.mow(users[1], BEAN);

        vm.expectEmit();
        emit SeasonOfPlentyField(initialBeanSupply / 1000);

        season.rainSunrise();

        uint256 newHarvestable = bs.totalHarvestableForActiveField();
        uint256 newBeanSupply = bean.totalSupply();
        uint256 newPodLine = bs.podIndex(bs.activeField());

        assertGt(newBeanSupply, initialBeanSupply); // Beans were minted
        assertLt(newHarvestable, newPodLine); // Pods didn't clear to end of podline because podline was >0.1% of supply
        assertGt(initialPodLine, 0); // Start of test had a podline
        assertEq(initialHarvestable, 0); // Before flood, no pods were harvestable
        assertApproxEqAbs(initialBeanSupply / 1000, newHarvestable, 1);
    }

    // TODO test with more wells?
    function testGetWellsByDeltaB() public {
        //set up wells to test
        addLiquidityToWell(BEAN_ETH_WELL, 13000e6, 10 ether);
        addLiquidityToWell(BEAN_WSTETH_WELL, 12000e6, 10 ether);

        (IMockFBeanstalk.WellDeltaB[] memory wells, , , ) = bs.getWellsByDeltaB();

        //verify wells are in descending deltaB
        for (uint256 i = 0; i < wells.length - 1; i++) {
            assertGt(wells[i].deltaB, wells[i + 1].deltaB);
        }
    }

    function testQuickSort() public pure {
        LibFlood.WellDeltaB[] memory wells = new LibFlood.WellDeltaB[](5);
        int right = int(wells.length - 1);
        wells[0] = LibFlood.WellDeltaB(address(0), 100);
        wells[1] = LibFlood.WellDeltaB(address(1), 200);
        wells[2] = LibFlood.WellDeltaB(address(2), -300);
        wells[3] = LibFlood.WellDeltaB(address(3), 400);
        wells[4] = LibFlood.WellDeltaB(address(4), 500);
        wells = LibFlood.quickSort(wells, 0, right);
        assertEq(wells[0].deltaB, 500);
        assertEq(wells[1].deltaB, 400);
        assertEq(wells[2].deltaB, 200);
        assertEq(wells[3].deltaB, 100);
        assertEq(wells[4].deltaB, -300);

        // these values are examples from the codehawks report
        wells[0] = LibFlood.WellDeltaB(address(0), 39);
        wells[1] = LibFlood.WellDeltaB(address(1), 6);
        wells[2] = LibFlood.WellDeltaB(address(2), 27);
        wells[3] = LibFlood.WellDeltaB(address(3), -14);
        wells[4] = LibFlood.WellDeltaB(address(4), 15);
        wells = LibFlood.quickSort(wells, 0, right);
        assertEq(wells[0].deltaB, 39);
        assertEq(wells[1].deltaB, 27);
        assertEq(wells[2].deltaB, 15);
        assertEq(wells[3].deltaB, 6);
        assertEq(wells[4].deltaB, -14);

        wells = new LibFlood.WellDeltaB[](2);
        right = int(wells.length - 1);
        wells[0] = LibFlood.WellDeltaB(address(0), 200);
        wells[1] = LibFlood.WellDeltaB(address(1), 100);
        wells = LibFlood.quickSort(wells, 0, right);
        assertEq(wells[0].deltaB, 200);
        assertEq(wells[1].deltaB, 100);

        wells[0] = LibFlood.WellDeltaB(address(0), 100);
        wells[1] = LibFlood.WellDeltaB(address(1), 200);
        wells = LibFlood.quickSort(wells, 0, right);
        assertEq(wells[0].deltaB, 200);
        assertEq(wells[1].deltaB, 100);

        wells = new LibFlood.WellDeltaB[](20);
        right = int(wells.length - 1);
        wells[0] = LibFlood.WellDeltaB(address(0), -1);
        wells[1] = LibFlood.WellDeltaB(address(1), 2);
        wells[2] = LibFlood.WellDeltaB(address(2), -3);
        wells[3] = LibFlood.WellDeltaB(address(3), 4);
        wells[4] = LibFlood.WellDeltaB(address(4), -5);
        wells[5] = LibFlood.WellDeltaB(address(5), 6);
        wells[6] = LibFlood.WellDeltaB(address(6), -7);
        wells[7] = LibFlood.WellDeltaB(address(7), 8);
        wells[8] = LibFlood.WellDeltaB(address(8), -9);
        wells[9] = LibFlood.WellDeltaB(address(9), 10);
        wells[10] = LibFlood.WellDeltaB(address(10), -11);
        wells[11] = LibFlood.WellDeltaB(address(11), 12);
        wells[12] = LibFlood.WellDeltaB(address(12), -13);
        wells[13] = LibFlood.WellDeltaB(address(13), 14);
        wells[14] = LibFlood.WellDeltaB(address(14), -15);
        wells[15] = LibFlood.WellDeltaB(address(15), 16);
        wells[16] = LibFlood.WellDeltaB(address(16), -17);
        wells[17] = LibFlood.WellDeltaB(address(17), 18);
        wells[18] = LibFlood.WellDeltaB(address(18), -19);
        wells[19] = LibFlood.WellDeltaB(address(19), 20);
        wells = LibFlood.quickSort(wells, 0, right);
        assertEq(wells[0].deltaB, 20);
        assertEq(wells[1].deltaB, 18);
        assertEq(wells[2].deltaB, 16);
        assertEq(wells[3].deltaB, 14);
        assertEq(wells[4].deltaB, 12);
        assertEq(wells[5].deltaB, 10);
        assertEq(wells[6].deltaB, 8);
        assertEq(wells[7].deltaB, 6);
        assertEq(wells[8].deltaB, 4);
        assertEq(wells[9].deltaB, 2);
        assertEq(wells[10].deltaB, -1);
        assertEq(wells[11].deltaB, -3);
        assertEq(wells[12].deltaB, -5);
        assertEq(wells[13].deltaB, -7);
        assertEq(wells[14].deltaB, -9);
        assertEq(wells[15].deltaB, -11);
        assertEq(wells[16].deltaB, -13);
        assertEq(wells[17].deltaB, -15);
        assertEq(wells[18].deltaB, -17);
        assertEq(wells[19].deltaB, -19);
    }

    function test_notGerminated() public {
        address customUser = address(1337);

        bean.mint(customUser, 10_000e6);
        vm.prank(customUser);
        bean.approve(BEANSTALK, type(uint256).max);
        vm.prank(customUser);
        bs.deposit(BEAN, 1000e6, 0);

        season.siloSunrise(0);
        season.siloSunrise(0);
        season.siloSunrise(0); // should be germinated by now, not mown though

        address sopWell = BEAN_ETH_WELL;
        setReserves(sopWell, 1000000e6, 1100e18);

        season.rainSunrise();
        season.rainSunrise();

        bs.mow(customUser, BEAN);

        uint256 balanceOfPlenty = bs.balanceOfPlenty(customUser, sopWell);
        // TODO: manually calculate this value to ensure it's correct
        assertEq(17059168165054954010, balanceOfPlenty);
    }

    function test_Germinated() public {
        address customUser = address(1337);

        bean.mint(customUser, 10_000e6);
        vm.prank(customUser);
        bean.approve(BEANSTALK, type(uint256).max);
        vm.prank(customUser);
        bs.deposit(BEAN, 1000e6, 0);

        season.siloSunrise(0);
        season.siloSunrise(0);
        season.siloSunrise(0); // should be germinated by now, not mown though

        address sopWell = BEAN_ETH_WELL;
        setReserves(sopWell, 1000000e6, 1100e18);

        bs.mow(customUser, BEAN);
        season.rainSunrise();
        season.rainSunrise();

        bs.mow(customUser, BEAN);

        uint256 balanceOfPlenty = bs.balanceOfPlenty(customUser, sopWell);
        // TODO: manually calculate this value to ensure it's correct
        // Note user has more plenty here than previous test because of the earlier mow, giving them more stalk
        assertEq(17065991377622017778, balanceOfPlenty);
    }

    /**
     * @notice Regression test: repeated small Floods that each individually
     * fall below one `rain.roots / SOP_PRECISION` step must accumulate in `SopRemainderStorage`
     * and become claimable once the carried sum crosses a step, while preserving exact solvency.
     */
    function test_sopRemainderCarryAcrossSmallFloods() public {
        address sopWell = BEAN_ETH_WELL;

        // Grow totalRoots to ~1.6e39 so one SOP step (`rain.roots / SOP_PRECISION`) is ~1.6e9 wei,
        // meaning each ~1e9 wei Flood stays sub-step while any two Floods (~2e9 wei) cross a step.
        address[] memory bigDepositors = new address[](2);
        bigDepositors[0] = users[1];
        bigDepositors[1] = users[2];
        depositBeansForUsers(bigDepositors, 8e16, 8e16, true);

        // Start raining so `rain.roots` is snapshotted.
        season.rainSunrise();
        uint256 rainRoots = bs.totalRainRoots();
        uint256 oneStep = rainRoots / C.SOP_PRECISION;
        assertGt(oneStep, 1e9, "expected step > 1e9 wei");
        assertLt(oneStep, 3e9, "expected step < 3e9 wei");

        // Trigger 3 consecutive small Floods where each individual swap output is ~1e9 wei (< oneStep).
        // Without remainder carry, every Flood would compute `increment == 0` and yield 0 Plenty.
        uint256 totalFlooded;
        for (uint256 i = 0; i < 3; i++) {
            // Reset well reserves to a tiny positive deltaB (~1 raw Bean -> ~1e9 wei WETH output).
            setReserves(sopWell, 1_000_000e6, 1_000e18 + 3e9);
            setInstantaneousReserves(sopWell, 1_000_000e6, 1_000e18 + 3e9);

            uint256 wellBalBefore = IERC20(WETH).balanceOf(BEANSTALK);
            season.rainSunrise();
            uint256 floodOut = IERC20(WETH).balanceOf(BEANSTALK) - wellBalBefore;
            totalFlooded += floodOut;
            assertGt(floodOut, 0, "expected non-zero small Flood output");
            assertLt(floodOut, oneStep, "each individual Flood must be below one SOP step");

            if (i == 0) {
                // First small Flood alone is below one step, so accrued Plenty is still 0.
                assertEq(bs.balanceOfPlenty(users[1], sopWell), 0, "first sub-step Flood yields 0");
                assertEq(bs.balanceOfPlenty(users[2], sopWell), 0, "first sub-step Flood yields 0");
            }
        }

        // After 3 sub-step Floods, carried remainder crossed at least one step -> non-zero Plenty!
        bs.mow(users[1], BEAN);
        bs.mow(users[2], BEAN);
        uint256 plenty1 = bs.balanceOfPlenty(users[1], sopWell);
        uint256 plenty2 = bs.balanceOfPlenty(users[2], sopWell);
        assertGt(plenty1, 0, "user1 should accrue Plenty from carried remainder");
        assertGt(plenty2, 0, "user2 should accrue Plenty from carried remainder");
        assertLe(plenty1 + plenty2, totalFlooded, "total claims must not exceed flooded WETH");

        // Both farmers claim Plenty cleanly and receive the exact expected WETH.
        uint256 u1Before = IERC20(WETH).balanceOf(users[1]);
        vm.prank(users[1]);
        bs.claimPlenty(sopWell, 0);
        assertEq(IERC20(WETH).balanceOf(users[1]) - u1Before, plenty1, "user1 claim mismatch");

        uint256 u2Before = IERC20(WETH).balanceOf(users[2]);
        vm.prank(users[2]);
        bs.claimPlenty(sopWell, 0);
        assertEq(IERC20(WETH).balanceOf(users[2]) - u2Before, plenty2, "user2 claim mismatch");
    }

    function _triggerSubStepFlood(address sopWell) private returns (uint256 floodOut) {
        setReserves(sopWell, 1_000_000e6, 1_000e18 + 3e9);
        setInstantaneousReserves(sopWell, 1_000_000e6, 1_000e18 + 3e9);
        uint256 balBefore = IERC20(WETH).balanceOf(BEANSTALK);
        season.rainSunrise();
        floodOut = IERC20(WETH).balanceOf(BEANSTALK) - balBefore;
    }

    /**
     * @notice Regression test: a leftover sub-step remainder from Rain 1 must NOT
     * bleed into Rain 2, because each Rain has its own `rainStart` Root snapshot.
     */
    function test_sopRemainderDoesNotBleedAcrossSeparateRains() public {
        address sopWell = BEAN_ETH_WELL;

        // Grow totalRoots to ~1.6e39 so one SOP step (`rain.roots / SOP_PRECISION`) is ~1.6e9 wei,
        // meaning each ~1e9 wei Flood stays sub-step while any two Floods (~2e9 wei) cross a step.
        address[] memory bigDepositors = new address[](2);
        bigDepositors[0] = users[1];
        bigDepositors[1] = users[2];
        depositBeansForUsers(bigDepositors, 8e16, 8e16, true);

        // Rain 1: snapshot rainStart1 and trigger one sub-step Flood (~1.5e9 wei < oneStep).
        season.rainSunrise();
        uint32 rainStart1 = seasonGetters.time().rainStart;
        uint256 oneStep1 = bs.totalRainRoots() / C.SOP_PRECISION;
        assertGt(oneStep1, 1e9, "expected step > 1e9 wei");
        assertLt(oneStep1, 3e9, "expected step < 3e9 wei");

        uint256 flood1 = _triggerSubStepFlood(sopWell);
        assertGt(flood1, 0, "expected non-zero Rain 1 Flood");
        assertLt(flood1, oneStep1, "Rain 1 Flood must stay below one step");
        assertEq(bs.balanceOfPlenty(users[1], sopWell), 0, "Rain 1 sub-step yields 0");
        assertEq(bs.balanceOfPlenty(users[2], sopWell), 0, "Rain 1 sub-step yields 0");

        // End Rain 1 with a drought season.
        season.droughtSunrise();
        assertFalse(seasonGetters.time().raining, "Rain 1 must end");

        // Rain 2: new rainStart2 snapshot and a single sub-step Flood whose sum with Rain 1's
        // leftover would have crossed oneStep2 if remainder bled across Rains.
        season.rainSunrise();
        assertGt(seasonGetters.time().rainStart, rainStart1, "Rain 2 must have distinct rainStart");
        uint256 oneStep2 = bs.totalRainRoots() / C.SOP_PRECISION;

        uint256 flood2 = _triggerSubStepFlood(sopWell);
        assertGt(flood2, 0, "expected non-zero Rain 2 Flood");
        assertLt(flood2, oneStep2, "Rain 2 first Flood alone must stay below one step");
        assertGe(
            flood1 + flood2,
            oneStep2,
            "Rain 1 + Rain 2 would have crossed one step if remainder bled across Rains"
        );

        // Rain 1's remainder must NOT carry into Rain 2: Plenty must still be 0.
        assertEq(
            bs.balanceOfPlenty(users[1], sopWell),
            0,
            "Rain 1 remainder must not bleed into Rain 2 (user1)"
        );
        assertEq(
            bs.balanceOfPlenty(users[2], sopWell),
            0,
            "Rain 1 remainder must not bleed into Rain 2 (user2)"
        );

        // A second sub-step Flood within Rain 2 DOES carry Rain 2's remainder and accrues Plenty.
        uint256 flood3 = _triggerSubStepFlood(sopWell);
        assertLt(flood3, oneStep2, "Rain 2 second Flood alone must stay below one step");

        bs.mow(users[1], BEAN);
        bs.mow(users[2], BEAN);
        uint256 plenty1 = bs.balanceOfPlenty(users[1], sopWell);
        uint256 plenty2 = bs.balanceOfPlenty(users[2], sopWell);
        assertGt(plenty1, 0, "Rain 2 carry should accrue Plenty for user1");
        assertGt(plenty2, 0, "Rain 2 carry should accrue Plenty for user2");
        assertLe(
            plenty1 + plenty2,
            flood2 + flood3,
            "Rain 2 claims must stay bounded strictly by Rain 2 Floods"
        );
    }

    /**
     * @notice Regression test: successive nonzero Floods with fractional
     * remainders in the same Rain must preserve the exact scaled numerator remainder.
     * With `rainRoots ~= 1.48e30` (~1.48 wei per SOP step), three 2-wei Floods (6 wei total)
     * must advance `plentyPerRoot` by 4 full steps rather than losing the fractional remainder
     * on every step and stalling at 3.
     */
    function test_sopRemainderPreservesFractionalRemainderAfterNonzeroIncrements() public {
        address sopWell = BEAN_ETH_WELL;

        // Reduce total active roots to ~1.48e30 (~1.48 wei per SOP step) held solely by users[1]
        // so that each 2-wei Flood produces increment = 1 with a ~0.52-wei fractional remainder.
        vm.prank(users[2]);
        bs.withdrawDeposit(BEAN, depositStemBean, DEPOSIT_AMOUNT, 0);
        vm.prank(users[1]);
        bs.withdrawDeposit(BEAN, depositStemBean, DEPOSIT_AMOUNT - 148e6, 0);

        // Price 1 ETH = 1e12 USD so 1 wei WETH == 1 raw Bean (1e-6 USD), enabling exact 2-wei Floods.
        mockAddRound(ETH_USD_CHAINLINK_PRICE_AGGREGATOR, 1e18, 0);

        season.rainSunrise();
        uint256 rainRoots = bs.totalRainRoots();
        // Verify 1 < rainRoots / SOP_PRECISION < 1.5 so 3 * 2 wei = 6 wei funds 4 full steps,
        // while whole-token ceil-charging would charge 2 wei per step and only fund 3 steps.
        assertGt(rainRoots, C.SOP_PRECISION, "step must exceed 1 wei");
        assertLt(rainRoots, (C.SOP_PRECISION * 3) / 2, "step must be below 1.5 wei");

        uint256 totalFlooded;
        for (uint256 i = 0; i < 3; i++) {
            // (1e12 Beans, 1e12 + 6 wei WETH) -> deltaB == 3 raw Beans -> 2 wei WETH output.
            setReserves(sopWell, 1e12, 1e12 + 6);
            setInstantaneousReserves(sopWell, 1e12, 1e12 + 6);

            uint256 balBefore = IERC20(WETH).balanceOf(BEANSTALK);
            season.rainSunrise();
            uint256 floodOut = IERC20(WETH).balanceOf(BEANSTALK) - balBefore;
            assertEq(floodOut, 2, "each Flood should yield exactly 2 wei");
            totalFlooded += floodOut;
        }
        assertEq(totalFlooded, 6, "total flooded across 3 Floods should be 6 wei");

        bs.mow(users[1], BEAN);
        SiloGettersFacet.AccountSeasonOfPlenty memory userSop = siloGetters.balanceOfSop(users[1]);
        uint256 expectedSteps = (totalFlooded * C.SOP_PRECISION) / rainRoots;
        assertEq(expectedSteps, 4, "6 wei at ~1.48 wei/step must fund 4 full steps");
        assertEq(
            userSop.farmerSops[0].wellsPlenty.plentyPerRoot,
            expectedSteps,
            "fractional remainders across nonzero increments must accumulate to 4 steps"
        );

        uint256 plenty1 = bs.balanceOfPlenty(users[1], sopWell);
        assertEq(plenty1, (expectedSteps * rainRoots) / C.SOP_PRECISION, "plenty mismatch");
        assertEq(plenty1, 5, "4 steps at ~1.48 wei/step should yield 5 wei (not 4 from 3 steps)");
        assertLe(plenty1, totalFlooded, "claims must stay <= actual receipts");

        uint256 u1Before = IERC20(WETH).balanceOf(users[1]);
        vm.prank(users[1]);
        bs.claimPlenty(sopWell, 0);
        assertEq(IERC20(WETH).balanceOf(users[1]) - u1Before, plenty1, "claim transfer mismatch");
    }

    /**
     * @notice Regression test: when `rain.roots` changes mid-Rain (e.g. a holder
     * withdraws Stalk between Floods), carrying the exact scaled numerator remainder must keep
     * cumulative claims across all holders strictly bounded by cumulative actual token receipts.
     */
    function test_sopRemainderSolventWhenRainRootsChangeMidRain() public {
        address sopWell = BEAN_ETH_WELL;

        // Grow totalRoots to ~1.6e39 so one SOP step is ~1.6e9 wei, and trigger a sub-step Flood
        // that leaves a large scaled remainder before rainRoots drops sharply.
        int96 bigDepositStem = bs.stemTipForToken(BEAN);
        {
            address[] memory bigDepositors = new address[](2);
            bigDepositors[0] = users[1];
            bigDepositors[1] = users[2];
            depositBeansForUsers(bigDepositors, 8e16, 8e16, true);
        }

        season.rainSunrise();
        uint256 rainRoots1 = bs.totalRainRoots();

        // Flood 1: sub-step (~1.5e9 wei < ~1.6e9 wei) -> 0 steps, entire scaled amount carried.
        uint256 totalFlooded;
        {
            uint256 flood1 = _triggerSubStepFlood(sopWell);
            assertGt(flood1, 0, "Flood 1 must be nonzero");
            assertLt(flood1, rainRoots1 / C.SOP_PRECISION, "Flood 1 must be sub-step");
            totalFlooded += flood1;
        }

        // Mid-Rain withdrawal: users[1] exits their large deposit, halving s.sys.rain.roots.
        vm.prank(users[1]);
        bs.withdrawDeposit(BEAN, bigDepositStem, 8e16, 0);
        uint256 rainRoots2 = bs.totalRainRoots();
        assertLt(rainRoots2, (rainRoots1 * 51) / 100, "rainRoots should drop by ~50%");

        // Flood 2: with halved rainRoots, carried remainder + flood2 funds multiple steps.
        {
            uint256 flood2 = _triggerSubStepFlood(sopWell);
            assertGt(flood2, 0, "Flood 2 must be nonzero");
            totalFlooded += flood2;
        }

        // Second mid-Rain withdrawal: users[2] exits 75% of their large deposit (mowing Flood 2 first).
        vm.prank(users[2]);
        bs.withdrawDeposit(BEAN, bigDepositStem, 6e16, 0);
        uint256 rainRoots3 = bs.totalRainRoots();
        assertLt(rainRoots3, (rainRoots2 * 26) / 100, "rainRoots should drop by ~75%");

        // Flood 3: with quartered rainRoots, carried remainder + flood3 funds even more steps.
        {
            uint256 flood3 = _triggerSubStepFlood(sopWell);
            assertGt(flood3, 0, "Flood 3 must be nonzero");
            totalFlooded += flood3;
        }

        bs.mow(users[1], BEAN);
        bs.mow(users[2], BEAN);
        uint256 totalPlenty = bs.balanceOfPlenty(users[1], sopWell) +
            bs.balanceOfPlenty(users[2], sopWell);

        assertGt(
            bs.balanceOfPlenty(users[2], sopWell),
            0,
            "remaining holder should accrue Plenty across changing rainRoots"
        );
        assertLe(
            totalPlenty,
            totalFlooded,
            "cumulative claims must remain <= cumulative receipts when rainRoots changes mid-Rain"
        );
        // Carry ensures almost all flooded tokens are distributed (remainder < 1 step of rainRoots3).
        assertGt(
            totalPlenty,
            totalFlooded - (rainRoots3 / C.SOP_PRECISION) - 2,
            "exact scaled carry should leave less than one final step undistributed"
        );

        // Both users claim cleanly without insolvency.
        uint256 totalClaimed;
        {
            uint256 u1Before = IERC20(WETH).balanceOf(users[1]);
            vm.prank(users[1]);
            bs.claimPlenty(sopWell, 0);
            totalClaimed += IERC20(WETH).balanceOf(users[1]) - u1Before;

            uint256 u2Before = IERC20(WETH).balanceOf(users[2]);
            vm.prank(users[2]);
            bs.claimPlenty(sopWell, 0);
            totalClaimed += IERC20(WETH).balanceOf(users[2]) - u2Before;
        }

        assertEq(totalClaimed, totalPlenty, "claimed amounts must match balanceOfPlenty");
        assertLe(totalClaimed, totalFlooded, "actual token payouts must not exceed receipts");
    }

    /**
     * @notice Arithmetic boundary regression test for verifies `_accumulateSopStep`
     * computes exact quotient and remainder without intermediate `uint256` overflow when:
     *  1. `amount * C.SOP_PRECISION` exceeds `type(uint256).max` while the quotient fits,
     *  2. `oldCarry + (amount * C.SOP_PRECISION % rainRoots)` exceeds `type(uint256).max`, and
     *  3. `oldCarry >= rainRoots` after a mid-Rain `rainRoots` contraction combined with large `amount`.
     */
    function test_accumulateSopStepNoIntermediateOverflow() public pure {
        uint256 P = C.SOP_PRECISION;

        // 1. `amount * P > type(uint256).max`, with carry wrap across `rainRoots`.
        {
            uint256 rainRoots = 7 * P;
            uint256 q0 = (type(uint256).max / P) / 7 + 100;
            uint256 amount = 7 * q0 + 3;
            assertGt(amount, type(uint256).max / P, "amount * P must exceed uint256.max");
            uint256 oldCarry = 5 * P + 11;

            (uint256 increment, uint256 newCarry) = LibFlood._accumulateSopStep(
                amount,
                oldCarry,
                rainRoots
            );
            assertEq(increment, q0 + 1, "case 1 quotient mismatch");
            assertEq(newCarry, P + 11, "case 1 carry mismatch");
        }

        // 2. `oldCarry + r > type(uint256).max` when `rainRoots == type(uint256).max`.
        {
            uint256 rainRoots = type(uint256).max;
            uint256 oldCarry = type(uint256).max - 1;
            uint256 amount = 1;

            (uint256 increment, uint256 newCarry) = LibFlood._accumulateSopStep(
                amount,
                oldCarry,
                rainRoots
            );
            assertEq(increment, 1, "case 2 quotient mismatch");
            assertEq(newCarry, P - 1, "case 2 carry mismatch");
        }

        // 3. `oldCarry >= rainRoots` (shrunk `rainRoots`) + overflowing `amount * P`.
        {
            uint256 rainRoots = 10 * P;
            uint256 q0 = (type(uint256).max / P) / 10 + 100;
            uint256 amount = 10 * q0 + 9;
            assertGt(amount, type(uint256).max / P, "amount * P must exceed uint256.max");
            uint256 oldCarry = 5 * rainRoots + P + 123;

            (uint256 increment, uint256 newCarry) = LibFlood._accumulateSopStep(
                amount,
                oldCarry,
                rainRoots
            );
            assertEq(increment, q0 + 6, "case 3 quotient mismatch");
            assertEq(newCarry, 123, "case 3 carry mismatch");
        }
    }

    //////////// Helpers ////////////

    /**
     * @dev Helper function to calculate totalPositiveDeltaB, totalNegativeDeltaB, positiveDeltaBCount
     * @param wellDeltaBs The deltaBs of all whitelisted wells in which to flood
     */
    function calculateSopPerWellHelper(
        LibFlood.WellDeltaB[] memory wellDeltaBs
    ) private pure returns (LibFlood.WellDeltaB[] memory) {
        uint256 totalPositiveDeltaB;
        uint256 totalNegativeDeltaB;
        uint256 positiveDeltaBCount;

        for (uint i = 0; i < wellDeltaBs.length; i++) {
            if (wellDeltaBs[i].deltaB > 0) {
                totalPositiveDeltaB += uint256(wellDeltaBs[i].deltaB);
                positiveDeltaBCount++;
            } else {
                totalNegativeDeltaB += uint256(-wellDeltaBs[i].deltaB);
            }
        }

        return
            LibFlood.calculateSopPerWell(
                wellDeltaBs,
                totalPositiveDeltaB,
                totalNegativeDeltaB,
                positiveDeltaBCount
            );
    }

    function depositBeansForUsers(
        address[] memory users,
        uint256 beansDeposit,
        uint256 beansMint,
        bool mow
    ) public {
        for (uint i = 0; i < users.length; i++) {
            bean.mint(users[i], beansMint);
            vm.prank(users[i]);
            bean.approve(BEANSTALK, type(uint256).max);
            vm.prank(users[i]);
            bs.deposit(BEAN, beansDeposit, 0);
        }

        // pass germination process
        season.siloSunrise(0);
        season.siloSunrise(0);

        if (mow) {
            for (uint i = 0; i < users.length; i++) {
                // mow, so that lastUpdated has been called at least once
                vm.prank(users[i]);
                bs.mow(users[i], BEAN);
            }
        }
    }

    function setInstantaneousReserves(address well, uint256 reserve0, uint256 reserve1) public {
        Call[] memory pumps = IWell(well).pumps();
        for (uint256 i = 0; i < pumps.length; i++) {
            address pump = pumps[i].target;
            // pass to the pump the reserves that we actually have in the well
            uint256[] memory reserves = new uint256[](2);
            reserves[0] = reserve0;
            reserves[1] = reserve1;

            MockPump(pump).setInstantaneousReserves(well, reserves);
        }
    }

    function setCappedReserves(address well, uint256 reserve0, uint256 reserve1) public {
        Call[] memory pumps = IWell(well).pumps();
        for (uint256 i = 0; i < pumps.length; i++) {
            address pump = pumps[i].target;
            uint256[] memory reserves = new uint256[](2);
            reserves[0] = reserve0;
            reserves[1] = reserve1;

            MockPump(pump).setCappedReserves(well, reserves);
        }
    }
}

contract DeltaBPriceValidityHarness {
    function currentDeltaBWithPriceValidity(
        address well
    ) external view returns (int256 deltaB, bool priceAvailable) {
        return LibDeltaB.currentDeltaBWithPriceValidity(well);
    }

    function cappedReservesDeltaBWithPriceValidity(
        address well
    ) external view returns (int256 deltaB, uint256[] memory reserves, bool priceAvailable) {
        return LibDeltaB.cappedReservesDeltaBWithPriceValidity(well);
    }
}

contract MockFailingUniswapV3Pool {
    address public immutable token0;
    address public immutable token1;

    constructor(address _token0, address _token1) {
        token0 = _token0;
        token1 = _token1;
    }

    function observe(uint32[] calldata) external pure returns (int56[] memory, uint160[] memory) {
        revert("OLD");
    }
}
