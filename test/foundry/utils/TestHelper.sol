/**
 * SPDX-License-Identifier: MIT
 */
pragma solidity ^0.8.20;
pragma abicoder v2;

import {C} from "contracts/C.sol";
import "forge-std/Test.sol";

import {AutoConvertAdminFacet} from "contracts/beanstalk/facets/silo/AutoConvertAdminFacet.sol";
import {AutoConvertViewFacet} from "contracts/beanstalk/facets/silo/AutoConvertViewFacet.sol";
import {LibAutoConvertFlowStorage as ChillStore} from "contracts/libraries/Convert/LibAutoConvertFlowStorage.sol";

////// Mocks //////
import {MockToken} from "contracts/mocks/MockToken.sol";
import {IMockFBeanstalk} from "contracts/interfaces/IMockFBeanstalk.sol";
import {MockSeasonFacet} from "contracts/mocks/mockFacets/MockSeasonFacet.sol";
import {MockChainlinkAggregator} from "contracts/mocks/MockChainlinkAggregator.sol";

///// TEST HELPERS //////
import {BeanstalkDeployer} from "test/foundry/utils/BeanstalkDeployer.sol";
import {BasinDeployer} from "test/foundry/utils/BasinDeployer.sol";
import {DepotDeployer} from "test/foundry/utils/DepotDeployer.sol";
import {OracleDeployer} from "test/foundry/utils/OracleDeployer.sol";
import {ShipmentDeployer} from "test/foundry/utils/ShipmentDeployer.sol";
import {IWell, IERC20} from "contracts/interfaces/basin/IWell.sol";

///// COMMON IMPORTED LIBRARIES //////
import {LibTransfer} from "contracts/libraries/Token/LibTransfer.sol";
import {LibConvertData} from "contracts/libraries/Convert/LibConvertData.sol";

///// ECOSYSTEM //////
import {Pipeline} from "contracts/pipeline/Pipeline.sol";

// OTHER INTERFACES //

/**
 * @title TestHelper
 * @notice Test helper contract for Beanstalk tests.
 */
contract TestHelper is
    Test,
    BeanstalkDeployer,
    BasinDeployer,
    DepotDeployer,
    OracleDeployer,
    ShipmentDeployer
{
    /// @dev Queue, sizing and execution fixtures start in a qualified cycle. Flow integration
    /// tests deliberately do not call this: they earn qualification from real observations.
    /// Call under the administrator prank, after configuring the Auto Convert cycle and basket.
    function _enableAndQualifyChillFixture() internal {
        if (!AutoConvertViewFacet(BEANSTALK).getAutoConvertFlowState().enabled) {
            AutoConvertAdminFacet(BEANSTALK).enableAutoConvertFlow(
                ChillStore.PriceAggregation.QuoteLiquidityWeighted
            );
        }
        // Counter metadata follows the namespace header and eligibility slots.
        bytes32 metadata = bytes32(uint256(keccak256("pinto.auto.convert.initial.flow.v1")) + 1);
        uint256 value = uint256(vm.load(BEANSTALK, metadata));
        vm.store(BEANSTALK, metadata, bytes32(value | (uint256(1) << 104) | (uint256(1) << 112)));
    }

    Pipeline pipeline;

    MockToken bean = MockToken(BEAN);
    MockSeasonFacet season = MockSeasonFacet(BEANSTALK);

    /// @dev Isolate a fixture's Well whitelist explicitly now that Auto Convert has
    /// no separate pool roster. Preserve unrelated Silo and LP status in these mocks.
    function _useAutoConvertWhitelist(address[] memory wells) internal {
        IMockFBeanstalk.WhitelistStatus[] memory statuses = bs.getWhitelistStatuses();
        for (uint256 i; i < statuses.length; ++i) {
            bool included;
            for (uint256 j; j < wells.length; ++j)
                if (statuses[i].token == wells[j]) included = true;
            if (statuses[i].isWhitelistedWell != included) {
                bs.updateWhitelistStatus(
                    statuses[i].token,
                    statuses[i].isWhitelisted,
                    statuses[i].isWhitelistedLp,
                    included,
                    statuses[i].isSoppable
                );
            }
        }
    }

    // ideally, timestamp should be set to 1_000_000.
    // however, beanstalk rounds down to the nearest hour.
    // 1_000_000 / 3600 * 3600 = 997200.
    uint256 constant PERIOD = 3600;
    uint256 constant START_TIMESTAMP = 1_000_000;
    uint256 constant INITIAL_TIMESTAMP = (START_TIMESTAMP / PERIOD) * PERIOD;

    // The largest deposit that can occur on the first season.
    // Given the supply of beans should starts at 0,
    // this should never occur.
    uint256 constant MAX_DEPOSIT_BOUND = 1.7e16; // 2 ** 128 / 2e16

    struct initERC20params {
        address targetAddr;
        string name;
        string symbol;
        uint8 decimals;
    }

    /**
     * @notice initializes the state of the beanstalk contracts for testing.
     */
    function initializeBeanstalkTestState(bool mock, bool verbose) public {
        // general mock interface for beanstalk.
        bs = IMockFBeanstalk(BEANSTALK);

        // initialize misc contracts.
        initMisc();

        // sets block.timestamp to 1_000_000,
        // as starting from an timestamp of 0 can cause issues.
        vm.warp(INITIAL_TIMESTAMP);

        // initalize mock tokens.
        initMockTokens(verbose);

        // initialize Depot:
        initDepot(verbose);

        // initialize Basin, deploy wells.
        initBasin(mock, verbose);

        // initialize chainlink oracles (note by default mocks).
        initChainlink(verbose);

        // initialize Diamond, initalize users:
        setupDiamond(mock, verbose);

        // Initialize Shipment Routes and Plans.
        initShipping(verbose);

        // initialize oracle configuration
        initWhitelistOracles(verbose);

        initUniswapPools(verbose);
    }

    /**
     * @notice deploys a list of mock tokens.
     * @dev each token is deployed with the MockToken.sol contract,
     * which allows for arbitary minting for testing purposes.
     */
    function initMockTokens(bool verbose) internal {
        initERC20params[6] memory tokens = [
            initERC20params(BEAN, "Bean", "BEAN", 6),
            initERC20params(WETH, "Weth", "WETH", 18),
            initERC20params(WSTETH, "wstETH", "WSTETH", 18),
            initERC20params(USDC, "USDC", "USDC", 6),
            initERC20params(USDT, "USDT", "USDT", 6),
            initERC20params(WBTC, "WBTC", "WBTC", 8)
        ];

        for (uint256 i; i < tokens.length; i++) {
            address token = tokens[i].targetAddr;
            string memory name = tokens[i].name;
            string memory symbol = tokens[i].symbol;
            uint256 decimals = tokens[i].decimals;

            string memory mock = "MockToken.sol";
            // unique ERC20s should be appended here.
            if (token == WETH) {
                mock = "MockWETH.sol";
            }
            deployCodeTo(mock, abi.encode(name, symbol), token);
            MockToken(token).setDecimals(decimals);
            if (verbose) console.log(name, "Deployed at:", token);
            vm.label(token, name);
        }
    }

    /**
     * @notice max approves bean for beanstalk.
     */
    function maxApproveBeanstalk(address[] memory users) public {
        for (uint256 i; i < users.length; i++) {
            vm.prank(users[i]);
            bean.approve(BEANSTALK, type(uint256).max);
        }
    }

    /**
     * @notice Mints tokens to a list of users.
     * @dev Max approves beanstalk to spend `token`.
     */
    function mintTokensToUsers(address[] memory users, address token, uint256 amount) internal {
        for (uint256 i; i < users.length; i++) {
            mintTokensToUser(users[i], token, amount);
        }
    }

    /**
     * @notice Mints tokens to a list of users.
     * @dev Max approves beanstalk to spend `token`.
     */
    function mintTokensToUser(address user, address token, uint256 amount) internal {
        MockToken(token).mint(user, amount);
        vm.prank(user);
        MockToken(token).approve(BEANSTALK, type(uint256).max);
    }

    function mintAndDepositBeanETH(address user, uint256 amountInBeans) public {
        // We assume bean:eth is 1000:1 here, where it's 1000e6 and 1e18
        uint256 amountInWETH = (amountInBeans * 1e12) / 1000;
        mintTokensToUser(user, WETH, amountInWETH);
        mintTokensToUser(user, BEAN, amountInBeans);

        // Approve spending Bean to well
        vm.prank(user);
        MockToken(BEAN).approve(BEAN_ETH_WELL, amountInBeans);

        // Approve spending WETH to well
        vm.prank(user);
        MockToken(WETH).approve(BEAN_ETH_WELL, amountInWETH);

        // Deposit LP tokens
        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = amountInBeans;
        tokenAmountsIn[1] = amountInWETH;

        // Approve spending LP tokens to Beanstalk
        vm.prank(user);
        MockToken(BEAN_ETH_WELL).approve(address(bs), type(uint256).max);

        vm.prank(user);
        uint256 lpAmountOut = IWell(BEAN_ETH_WELL).addLiquidity(
            tokenAmountsIn,
            0,
            user,
            type(uint256).max
        );

        vm.prank(user);
        bs.deposit(BEAN_ETH_WELL, lpAmountOut, 0);
        bs.siloSunrise(0);
    }

    function mintAndDepositBeanUSDC(address user, uint256 amountInBeans) public {
        // We assume bean:usdc is 1:1 here, where both are 1e6 decimals
        uint256 amountInUSDC = amountInBeans;
        mintTokensToUser(user, USDC, amountInUSDC);
        mintTokensToUser(user, BEAN, amountInBeans);

        // Approve spending Bean to well
        vm.prank(user);
        MockToken(BEAN).approve(BEAN_USDC_WELL, amountInBeans);

        // Approve spending USDC to well
        vm.prank(user);
        MockToken(USDC).approve(BEAN_USDC_WELL, amountInUSDC);

        // Deposit LP tokens
        uint256[] memory tokenAmountsIn = new uint256[](2);
        tokenAmountsIn[0] = amountInBeans;
        tokenAmountsIn[1] = amountInUSDC;

        // Approve spending LP tokens to Beanstalk
        vm.prank(user);
        MockToken(BEAN_USDC_WELL).approve(address(bs), type(uint256).max);

        vm.prank(user);
        uint256 lpAmountOut = IWell(BEAN_USDC_WELL).addLiquidity(
            tokenAmountsIn,
            0,
            user,
            type(uint256).max
        );

        vm.prank(user);
        bs.deposit(BEAN_USDC_WELL, lpAmountOut, 0);

        // Pass germination period
        bs.siloSunrise(0);
        bs.siloSunrise(0);

        console.log("mintAndDepositBeanUSDC user deposited lpAmountOut: %s", lpAmountOut);
    }

    function addLiquidityToWell(
        address well,
        uint256 beanAmount,
        uint256 nonBeanTokenAmount
    ) internal returns (uint256) {
        return addLiquidityToWell(users[0], well, beanAmount, nonBeanTokenAmount);
    }

    /**
     * @notice assumes a CP2 well with bean as one of the tokens.
     */
    function addLiquidityToWell(
        address user,
        address well,
        uint256 beanAmount,
        uint256 nonBeanTokenAmount
    ) internal returns (uint256 lpOut) {
        (address nonBeanToken, ) = bs.getNonBeanTokenAndIndexFromWell(well);

        if (runningOnFork()) {
            console.log("dealing tokens on fork");
            deal(address(BEAN), well, beanAmount, true);
            deal(address(nonBeanToken), well, nonBeanTokenAmount, true);
        } else {
            // mint and sync.
            MockToken(BEAN).mint(well, beanAmount);
            MockToken(nonBeanToken).mint(well, nonBeanTokenAmount);
        }

        lpOut = IWell(well).sync(user, 0);

        // sync again to update reserves.
        IWell(well).sync(user, 0);
    }

    function runningOnFork() public view returns (bool) {
        bool isForked;

        try vm.activeFork() returns (uint256) {
            isForked = true;
        } catch {
            isForked = false;
        }
        return isForked;
    }

    /**
     * @notice sets the reserves of a well by adding/removing liquidity.
     * @dev if the reserves decrease, manually remove liquidity.
     * if the reserves incerase, add token amounts and sync.
     */
    function setReserves(
        address well,
        uint256 beanAmount,
        uint256 nonBeanTokenAmount
    ) internal prank(users[0]) {
        uint256[] memory reserves = new uint256[](2);
        IERC20[] memory tokens = new IERC20[](2);
        tokens = IWell(well).tokens();
        reserves = IWell(well).getReserves();
        uint256 beanIndex = bs.getBeanIndex(tokens);
        uint256 tknIndex = beanIndex == 1 ? 0 : 1;

        uint256[] memory removedTokens = new uint256[](2);

        // Log current reserves
        console.log("Current reserves: %s", reserves[beanIndex], reserves[tknIndex]);

        // calculate amount of tokens to remove.
        if (reserves[beanIndex] > beanAmount) {
            removedTokens[beanIndex] = reserves[beanIndex] - beanAmount;
            console.log("Removed bean amount: %s", removedTokens[beanIndex]);
        }

        if (reserves[tknIndex] > nonBeanTokenAmount) {
            removedTokens[tknIndex] = reserves[tknIndex] - nonBeanTokenAmount;
            console.log("Removed non-bean token amount: %s", removedTokens[tknIndex]);
        }

        // liquidity is removed first.
        if (removedTokens[0] > 0 || removedTokens[1] > 0) {
            // Log users[0] balance of well token before removing liquidity
            uint256 userBalanceBefore = IERC20(well).balanceOf(users[0]);
            console.log("User balance before removing liquidity: %s", userBalanceBefore);

            IWell(well).removeLiquidityImbalanced(
                type(uint256).max,
                removedTokens,
                users[0],
                type(uint256).max
            );
        }

        // mint amount to add to well, call sync.
        if (reserves[beanIndex] < beanAmount) {
            bean.mint(well, beanAmount - reserves[beanIndex]);
        }
        if (reserves[tknIndex] < nonBeanTokenAmount) {
            MockToken(address(tokens[tknIndex])).mint(
                well,
                nonBeanTokenAmount - reserves[tknIndex]
            );
        }

        IWell(well).sync(users[0], 0);
        IWell(well).sync(users[0], 0);
    }

    /**
     * @notice mints `amount` and deposits it to beanstalk.
     * @dev if 'token' is a well, 'amount' corresponds to the amount of non-bean tokens underlying the output amount.
     */
    function depositForUser(
        address user,
        address token,
        uint256 amount
    ) internal prank(user) returns (uint256 outputAmount) {
        address[] memory tokens = bs.getWhitelistedWellLpTokens();
        bool isWell;
        for (uint256 i; i < tokens.length; i++) {
            if (tokens[i] == token) {
                isWell = true;
                break;
            }
        }
        if (isWell) {
            (amount, ) = addLiquidityToWellAtCurrentPrice(user, token, amount);
        } else {
            MockToken(token).mint(user, amount);
        }
        outputAmount = amount;
        MockToken(token).approve(BEANSTALK, amount);
        bs.deposit(token, amount, 0);
    }

    /**
     * @notice adds an amount of non-bean tokens in the well,
     * and adds the amount of beans such that the well matches the price oracles.
     */
    function addLiquidityToWellAtCurrentPrice(
        address well,
        uint256 amount
    ) internal returns (uint256 lpAmountOut, address tokenInWell) {
        (lpAmountOut, tokenInWell) = addLiquidityToWellAtCurrentPrice(users[0], well, amount);
    }

    /**
     * @notice adds an amount of non-bean tokens in the well,
     * and adds the amount of beans such that the well matches the price oracles.
     */
    function addLiquidityToWellAtCurrentPrice(
        address user,
        address well,
        uint256 amount
    ) internal returns (uint256 lpAmountOut, address tokenInWell) {
        (tokenInWell, ) = bs.getNonBeanTokenAndIndexFromWell(well);
        uint256 beanAmount = (amount * 1e6) / bs.getUsdTokenPrice(tokenInWell);
        lpAmountOut = addLiquidityToWell(user, well, beanAmount, amount);
    }

    function initMisc() internal {
        pipeline = Pipeline(PIPELINE);
    }

    function abs(int256 x) internal pure returns (int256) {
        return x >= 0 ? x : -x;
    }

    function initializeChainlinkOraclesForWhitelistedWells() internal noGasMetering {
        address[] memory lp = bs.getWhitelistedLpTokens();
        address chainlinkOracle;
        for (uint256 i; i < lp.length; i++) {
            // oracles will need to be added here,
            // as obtaining the chainlink oracle to well is not feasible on chain.
            if (lp[i] == BEAN_ETH_WELL) {
                chainlinkOracle = chainlinkOracles[0];
            } else if (lp[i] == BEAN_WSTETH_WELL) {
                chainlinkOracle = chainlinkOracles[1];
            }
            updateChainlinkOracleWithPreviousData(chainlinkOracle);
        }
    }

    function updateAllChainlinkOraclesWithPreviousData() internal {
        address[] memory lp = bs.getWhitelistedLpTokens();
        for (uint256 i; i < lp.length; i++) {
            address chainlinkOracle;
            // oracles will need to be added here,
            // as obtaining the chainlink oracle to well is not feasible on chain.
            if (lp[i] == BEAN_ETH_WELL) {
                chainlinkOracle = chainlinkOracles[0];
            } else if (lp[i] == BEAN_WSTETH_WELL) {
                chainlinkOracle = chainlinkOracles[1];
            }

            if (chainlinkOracle != address(0)) {
                updateChainlinkOracleWithPreviousData(chainlinkOracle);
            } else {
                // otherwise, assume this is a fork of Base mainnet, get non-bean token from well and update it's oracle
                (address tokenInWell, ) = bs.getNonBeanTokenAndIndexFromWell(lp[i]);
                // get chainlink oracle for tokenInWell
                chainlinkOracle = bs.getOracleImplementationForToken(tokenInWell).target;

                updateForkedChainlinkOracle(chainlinkOracle);
            }
        }
    }

    function updateForkedChainlinkOracle(address chainlinkOracle) internal {
        // save latest answer
        (, int256 answer, , , ) = MockChainlinkAggregator(chainlinkOracle).latestRoundData();
        uint8 decimals = MockChainlinkAggregator(chainlinkOracle).decimals();

        // overwrite chainlinkOracle with a MockChainlinkAggregator, add mock rounds
        deployCodeTo("MockChainlinkAggregator.sol", new bytes(0), chainlinkOracle);
        MockChainlinkAggregator(chainlinkOracle).setDecimals(decimals);
        mockAddRound(chainlinkOracle, answer, 4500);
        mockAddRound(chainlinkOracle, answer, 900);
    }

    function setDeltaBForWellsWithEntropy(
        uint256 entropy
    ) internal returns (int256[] memory deltaBPerWell) {
        address[] memory lps = bs.getWhitelistedWellLpTokens();
        deltaBPerWell = new int256[](lps.length);
        for (uint256 i; i < lps.length; i++) {
            // unix time is used to generate an unique deltaB upon every test.
            int256 deltaB = int256(uint256(keccak256(abi.encode(entropy, i, vm.unixTime()))));
            deltaB = bound(deltaB, -1000e6, 1000e6);
            (address tokenInWell, ) = bs.getNonBeanTokenAndIndexFromWell(lps[i]);
            setDeltaBforWell(deltaB, lps[i], tokenInWell);
            deltaBPerWell[i] = deltaB;
        }
    }

    /**
     * @notice update deltaB in wells. excess is minted to the well.
     * commands are called twice to update pumps, due to mocks and everything
     * executing in the same block.
     */
    function setDeltaBforWell(int256 deltaB, address wellAddress, address tokenInWell) internal {
        IWell well = IWell(wellAddress);
        IERC20 tokenOut;
        int256 initialDeltaB = bs.poolCurrentDeltaB(wellAddress);

        // find difference between initial and final deltaB
        int256 deltaBdiff = deltaB - initialDeltaB;

        if (deltaBdiff > 0) {
            uint256 tokenAmountIn = well.getSwapIn(IERC20(tokenInWell), bean, uint256(deltaBdiff));
            MockToken(tokenInWell).mint(wellAddress, tokenAmountIn);
            tokenOut = bean;
        } else {
            bean.mint(wellAddress, uint256(-deltaBdiff));
            tokenOut = IERC20(tokenInWell);
        }
        well.shift(tokenOut, 0, users[1]);
        well.shift(tokenOut, 0, users[1]);
    }

    /// @dev Has the Pump of a Well report its reserves from now on, whatever happens to the Well, as the
    /// MultiFlowPump does within a block. The mock Pump follows the Well in the same block.
    function freezePump(address well) internal {
        address pump = IWell(well).pumps()[0].target;
        bytes memory reserves = abi.encode(IWell(well).getReserves());
        vm.mockCall(
            pump,
            abi.encodeWithSignature("readCappedReserves(address,bytes)", well),
            reserves
        );
        vm.mockCall(
            pump,
            abi.encodeWithSignature("readInstantaneousReserves(address,bytes)", well),
            reserves
        );
    }

    //////////////// CONVERT HELPERS /////////////////

    function convertEncoder(
        LibConvertData.ConvertKind kind,
        address token,
        uint256 amountIn,
        uint256 minAmountOut
    ) internal pure returns (bytes memory) {
        if (kind == LibConvertData.ConvertKind.LAMBDA_LAMBDA) {
            // lamda_lamda encoding
            return abi.encode(kind, amountIn, token);
        } else {
            // default encoding
            return abi.encode(kind, amountIn, minAmountOut, token);
        }
    }

    function createBeanToLPConvert(
        address well,
        uint256 amountIn
    ) internal pure returns (bytes memory) {
        return
            convertEncoder(
                LibConvertData.ConvertKind.BEANS_TO_WELL_LP,
                well, // well
                amountIn, // amountIn
                0 // minOut
            );
    }

    function rand(uint256 lowerBound, uint256 upperBound) internal returns (uint256) {
        return bound(uint256(keccak256(abi.encode(vm.unixTime()))), lowerBound, upperBound);
    }

    /**
     * @notice returns a random number between lowerBound and upperBound,
     * using unix time and salt as the source of randomness.
     */
    function rand(
        uint256 lowerBound,
        uint256 upperBound,
        bytes memory salt
    ) internal returns (uint256) {
        return bound(uint256(keccak256(abi.encode(vm.unixTime(), salt))), lowerBound, upperBound);
    }

    /**
     * @notice Calls sunrise twice to pass the germination process.
     */
    function passGermination() public {
        // call sunrise twice to end the germination process.
        bs.siloSunrise(0);
        bs.siloSunrise(0);
    }

    /// @notice Passes the Seasons after which a Deposit has at least twice the Grown Stalk that any token needs
    /// to not germinate. Only then does a Convert of it count in full for the Convert Capacity.
    function growStalk() public {
        for (uint256 i; i < 4; ++i) bs.siloSunrise(0);
    }

    /**
     * @notice Set up the silo deposit test by depositing beans to the silo from multiple users.
     * @param amount The amount of beans to deposit.
     * @return _amount The actual amount of beans deposited.
     * @return stem The stem tip for the deposited beans.
     */
    function setUpSiloDepositTest(
        uint256 amount,
        address[] memory _farmers
    ) public returns (uint256 _amount, int96 stem) {
        _amount = bound(amount, 1, MAX_DEPOSIT_BOUND);

        depositForUsers(_farmers, BEAN, _amount, LibTransfer.From.EXTERNAL);
        stem = bs.stemTipForToken(BEAN);
    }

    /**
     * @notice Deposit beans to the silo from multiple users.
     * @param users The users to deposit beans from.
     * @param token The token to deposit.
     * @param amount The amount of beans to deposit.
     * @param mode The deposit mode.
     */
    function depositForUsers(
        address[] memory users,
        address token,
        uint256 amount,
        LibTransfer.From mode
    ) public {
        for (uint256 i = 0; i < users.length; i++) {
            vm.prank(users[i]);
            bs.deposit(token, amount, uint8(mode)); // switching from silo.deposit to bs.deposit, but bs does not have a From enum, so casting to uint8.
        }
    }

    /**
     * @notice mints `sowAmount` beans for farmer,
     * issues `sowAmount` of beans to farmer.
     * sows `sowAmount` of beans.
     */
    function sowAmountForFarmer(address farmer, uint256 sowAmount) internal returns (uint256 pods) {
        bs.setSoilE(sowAmount);
        mintTokensToUser(farmer, BEAN, sowAmount);
        vm.prank(farmer);
        pods = bs.sow(sowAmount, 0, uint8(LibTransfer.From.EXTERNAL));
    }

    function sowAmountForFarmerWithReferral(
        address farmer,
        uint256 sowAmount,
        address referrer
    ) internal returns (uint256 pods, uint256 referrerPods, uint256 refereePods) {
        bs.setSoilE(sowAmount);
        mintTokensToUser(farmer, BEAN, sowAmount);
        vm.prank(farmer);
        (pods, referrerPods, refereePods) = bs.sowWithReferral(
            sowAmount,
            0,
            0,
            uint8(LibTransfer.From.EXTERNAL),
            referrer
        );
    }

    /**
     * @notice gets the next time the sunrise can be called,
     * and warps the time to that timestamp.
     */
    function warpToNextSeasonTimestamp() internal noGasMetering {
        uint256 nextTimestamp = bs.getNextSeasonStart();
        vm.warp(nextTimestamp);
    }

    function warpToNextSeasonAndUpdateOracles() internal noGasMetering {
        warpToNextSeasonTimestamp();
        updateAllChainlinkOraclesWithPreviousData();
    }

    /**
     * @notice Updates oracle timeouts for all whitelisted LP tokens
     * @dev This is useful for tests that need to ensure oracles are not stale
     */
    function updateOracleTimeouts(address beanToken, bool verbose) internal {
        console.log("Updating oracle timeouts for all whitelisted LP tokens");

        // Get all whitelisted LP tokens
        address[] memory wells = bs.getWhitelistedWellLpTokens();

        for (uint256 i = 0; i < wells.length; i++) {
            address well = wells[i];
            IERC20[] memory tokens = IWell(well).tokens();

            // tokens[0] is usually bean, tokens[1] is the non-bean token
            // but we'll check to be sure
            address nonBeanToken;
            for (uint256 j = 0; j < tokens.length; j++) {
                if (address(tokens[j]) != beanToken) {
                    nonBeanToken = address(tokens[j]);
                    break;
                }
            }
            if (verbose) {
                console.log("Processing well:", well);
                console.log("Non-bean token:", nonBeanToken);
            }

            // Get the current oracle implementation for the non-bean token
            IMockFBeanstalk.Implementation memory currentImpl = bs.getOracleImplementationForToken(
                nonBeanToken
            );

            if (verbose) {
                console.log("Current oracle implementation:", currentImpl.target);
                console.log("Current oracle timeout:");
                console.logBytes(currentImpl.data);
                console.log("Current oracle selector:", uint32(currentImpl.selector));
                console.log("Current oracle encode type:", uint8(currentImpl.encodeType));
            }

            if (currentImpl.target != address(0)) {
                // Set a 365-day timeout for the oracle implementation
                uint256 oneYearInSeconds = 365 days;

                // Create a new Implementation struct with the same data as the current one
                // but with an updated timeout
                IMockFBeanstalk.Implementation memory newImpl = IMockFBeanstalk.Implementation(
                    currentImpl.target,
                    currentImpl.selector,
                    currentImpl.encodeType,
                    abi.encode(oneYearInSeconds) // Only update the timeout
                );
                if (verbose) {
                    console.log("New oracle implementation:", newImpl.target);
                    console.log("New oracle timeout:");
                    console.logBytes(newImpl.data);
                    console.log("New oracle selector:", uint32(newImpl.selector));
                    console.log("New oracle encode type:", uint8(newImpl.encodeType));
                }

                vm.prank(PINTO);
                bs.updateOracleImplementationForToken(nonBeanToken, newImpl);
                if (verbose) {
                    console.log("Updated oracle timeout for token:", nonBeanToken, "to 365 days");
                }
            } else {
                if (verbose) {
                    console.log("No oracle found for token:", nonBeanToken);
                }
            }
        }
        if (verbose) {
            console.log("Oracle timeouts updated for all whitelisted LP tokens");
        }
    }

    function calculateExpectedSoil(
        int256 twaDeltaB,
        uint256 lpToSupplyRatio,
        uint256 cultivationFactor
    ) internal view returns (uint256 expectedSoil) {
        // If twaDeltaB is 0, return 0 directly
        if (twaDeltaB == 0) return 0;

        // 1. Start with base soil (twaDeltaB)
        uint256 baseSoil = uint256(-twaDeltaB);

        console.log("calculateExpectedSoil: baseSoil =", baseSoil);

        // Convert lpToSupplyRatio from percentage to decimal (0-1)

        console.log("calculateExpectedSoil: lpToSupplyRatio =", lpToSupplyRatio);

        // Get the scalar from extEvaluationParameters
        uint256 scalar = bs.getExtEvaluationParameters().belowPegSoilL2SRScalar;

        // Calculate scaledL2SR = lpToSupplyRatio * scalar
        uint256 scaledL2SR = (lpToSupplyRatio * scalar) / 1e6;

        // Cap scaledL2SR at 99% (0.99e18) if it's greater than or equal to that value
        if (scaledL2SR >= 0.99e18) {
            scaledL2SR = 0.99e18;
        }

        console.log("calculateExpectedSoil: scaledL2SR =", scaledL2SR);

        // Calculate (1 - scaledL2SR) * baseSoil
        uint256 l2srScaled = ((1e18 - scaledL2SR) * baseSoil) / 1e18;

        console.log("calculateExpectedSoil: l2srScaled =", l2srScaled);

        // 3. Scale by hourly distribution (3600 / soilDistributionPeriod)
        uint256 soilDistributionPeriod = bs.getExtEvaluationParameters().soilDistributionPeriod;
        uint256 hourlyScaled = (l2srScaled * 3600) / soilDistributionPeriod;

        console.log("calculateExpectedSoil: hourlyScaled =", hourlyScaled);

        // 4. Scale by cultivationFactor (still applied for below-peg scenarios)
        expectedSoil = (hourlyScaled * cultivationFactor) / 100e6;

        console.log("calculateExpectedSoil: expectedSoil =", expectedSoil);

        // Ensure expectedSoil is not less than minSoilIssuance
        if (expectedSoil < bs.getExtEvaluationParameters().minSoilIssuance) {
            expectedSoil = bs.getExtEvaluationParameters().minSoilIssuance;
        }

        return expectedSoil;
    }

    /**
     * @notice Calculates the expected deltaCultivationFactor value for cultivationFactor updates
     * @param podRateMultiplier The pod rate multiplier (scaled by 1e6)
     * @param price The price of Bean (scaled by 1e18)
     * @param soilSoldOutLastSeason Boolean indicating if soil was sold out last season
     * @return The expected deltaCultivationFactor value in percentage points (scaled by 1e6)
     */
    function calculateDeltaCultivationFactor(
        uint256 podRateMultiplier,
        uint256 price,
        bool soilSoldOutLastSeason
    ) public pure returns (uint256) {
        console.log("calculateDeltaCultivationFactor: podRateMultiplier =", podRateMultiplier);
        console.log("calculateDeltaCultivationFactor: price =", price);
        console.log(
            "calculateDeltaCultivationFactor: soilSoldOutLastSeason =",
            soilSoldOutLastSeason
        );
        if (soilSoldOutLastSeason) {
            // When soil is sold out, cultivationFactor increases: deltaCultivationFactor = podRateMultiplier * price / 1e18
            // Divide by 1e18 to scale to percentage points (e.g., 1.25e6 = 1.25%)
            return (podRateMultiplier * price) / 1e18;
        } else {
            // When soil is NOT sold out, cultivationFactor decreases: deltaCultivationFactor = 1e6 * 1e6 / (podRateMultiplier * price)
            // This gives us the expected deltaCultivationFactor in percentage points (e.g., 0.8e6 = 0.8%)
            return 1e12 / ((podRateMultiplier * price) / 1e18);
        }
    }

    function whitelistLPWell(address well, address chainlinkOracle) internal {
        address beanstalkOwner = bs.owner();

        uint40 stalkIssuedPerBdv = 1e6;
        uint40 stalkEarnedPerSeason = 1e6;
        uint128 gaugePoints = 1e18;
        uint64 optimalPercentDepositedBdv = 1e18;

        bytes4 bdvSelector = IMockFBeanstalk.wellBdv.selector;
        IMockFBeanstalk.Implementation memory oracleImplementation = IMockFBeanstalk.Implementation(
            chainlinkOracle,
            bytes4(0x00),
            bytes1(0x01),
            abi.encode(uint256(123456)) // High enough number that it doesn't timeout for tests
        );

        IMockFBeanstalk.Implementation memory gpImplementation = IMockFBeanstalk.Implementation(
            address(0),
            IMockFBeanstalk.defaultGaugePoints.selector,
            bytes1(0x01),
            new bytes(0)
        );

        IMockFBeanstalk.Implementation memory lwImplementation = IMockFBeanstalk.Implementation(
            address(0),
            IMockFBeanstalk.maxWeight.selector,
            bytes1(0x01),
            new bytes(0)
        );

        vm.prank(beanstalkOwner);
        bs.whitelistToken(
            well,
            bdvSelector,
            stalkIssuedPerBdv,
            stalkEarnedPerSeason,
            bytes1(0x01),
            gaugePoints,
            optimalPercentDepositedBdv,
            oracleImplementation,
            gpImplementation,
            lwImplementation
        );
    }

    /**
    /**
     * @notice Helper function to get the total harvestable pods and plots for a user
     * @param account The address of the user
     * @return totalUserHarvestablePods The total amount of harvestable pods for the user
     * @return userHarvestablePlots The harvestable plot ids for the user
     */
    function _userHarvestablePods(
        address account,
        uint256 fieldId
    )
        internal
        view
        returns (uint256 totalUserHarvestablePods, uint256[] memory userHarvestablePlots)
    {
        // get field info and plot count directly
        uint256 activeField = fieldId;
        uint256[] memory plotIndexes = bs.getPlotIndexesFromAccount(account, activeField);
        uint256 harvestableIndex = bs.harvestableIndex(activeField);

        if (plotIndexes.length == 0) return (0, new uint256[](0));

        // initialize array with full length
        userHarvestablePlots = new uint256[](plotIndexes.length);
        uint256 harvestableCount;

        // single loop to process all plot indexes directly
        for (uint256 i = 0; i < plotIndexes.length; i++) {
            uint256 startIndex = plotIndexes[i];
            uint256 plotPods = bs.plot(account, activeField, startIndex);

            if (startIndex + plotPods <= harvestableIndex) {
                // Fully harvestable
                userHarvestablePlots[harvestableCount] = startIndex;
                totalUserHarvestablePods += plotPods;
                harvestableCount++;
            } else if (startIndex < harvestableIndex) {
                // Partially harvestable
                userHarvestablePlots[harvestableCount] = startIndex;
                totalUserHarvestablePods += harvestableIndex - startIndex;
                harvestableCount++;
            }
        }
        // resize array to actual harvestable plots count
        assembly {
            mstore(userHarvestablePlots, harvestableCount)
        }
        return (totalUserHarvestablePods, userHarvestablePlots);
    }

    /**
     * @notice Sets well reserves to achieve a target price
     * @param well The address of the well to modify
     * @param targetPrice The desired price in 1e18 format (e.g., 0.95e18 for $0.95)
     * @param nonBeanReserves The amount of ETH reserves to maintain in the well
     */
    function setReservesForPrice(
        address well,
        uint256 targetPrice,
        uint256 nonBeanReserves,
        bool isUSDC
    ) public {
        // ETH price is assumed to be $1000 in our tests
        uint256 nonBeanPriceInUsd = 1000e6;
        if (isUSDC) {
            nonBeanPriceInUsd = 1e6;
        }

        // Calculate the Bean reserves needed for the target price
        // price = (ethReserve * nonBeanPriceInUsd) / beanReserve
        // beanReserve = (ethReserve * nonBeanPriceInUsd) / price
        uint256 requiredBeanReserve = (nonBeanReserves * nonBeanPriceInUsd) / targetPrice / 1e12;
        if (isUSDC) {
            requiredBeanReserve = (nonBeanReserves * nonBeanPriceInUsd) / targetPrice;
        }

        console.log("Setting reserves for price %s:", targetPrice);
        console.log("- Required BEAN reserves: %s", requiredBeanReserve);
        console.log("- non-Bean reserves: %s", nonBeanReserves);

        // Call setReserves to adjust the well
        setReserves(well, requiredBeanReserve, nonBeanReserves);
    }

    /**
     * @notice Mock the price by setting the reserves directly
     * @param targetPrice The desired price in 1e6 format (e.g., 0.95e6 for $0.95)
     */
    function mockPrice(uint256 targetPrice) internal {
        // Set reserves to achieve the target price
        // We'll maintain 10 ETH in reserves for consistency

        uint256 nonBeanReserves = 10 ether;
        setReservesForPrice(BEAN_ETH_WELL, targetPrice, nonBeanReserves, false);
        setReservesForPrice(BEAN_WSTETH_WELL, targetPrice, nonBeanReserves, false);
        // First determine if the BEAN_USDC_WELL is whitelisted, if not, don't need to set reserves
        address[] memory whitelistedTokens = bs.getWhitelistedTokens();
        bool isWhitelisted = false;
        for (uint256 i = 0; i < whitelistedTokens.length; i++) {
            if (whitelistedTokens[i] == BEAN_USDC_WELL) {
                isWhitelisted = true;
                break;
            }
        }
        if (isWhitelisted) {
            nonBeanReserves = 10_000e6;
            setReservesForPrice(BEAN_USDC_WELL, targetPrice, nonBeanReserves, true);
        }
    }
}
