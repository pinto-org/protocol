// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AdvancedFarmCall} from "../libraries/LibFarm.sol";
import {LibTransfer} from "../libraries/Token/LibTransfer.sol";
import {ShipmentRoute} from "../beanstalk/storage/System.sol";

interface IBeanstalk {
    function grownStalkForDeposit(
        address account,
        address token,
        int96 stem
    ) external view returns (uint256);

    function eligibleGrownStalkForDeposit(
        address account,
        address token,
        int96 stem
    ) external view returns (uint256);

    enum GerminationSide {
        ODD,
        EVEN,
        NOT_GERMINATING
    }

    enum CounterUpdateType {
        INCREASE,
        DECREASE
    }

    struct AssetSettings {
        bytes4 selector;
        uint40 stalkEarnedPerSeason;
        uint48 stalkIssuedPerBdv;
        uint32 milestoneSeason;
        int96 milestoneStem;
        bytes1 encodeType;
        int40 deltaStalkEarnedPerSeason;
        uint128 gaugePoints;
        uint64 optimalPercentDepositedBdv;
        Implementation gaugePointImplementation;
        Implementation liquidityWeightImplementation;
    }

    struct Deposit {
        uint128 amount;
        uint128 bdv;
    }

    struct Plot {
        uint256 index;
        uint256 pods;
    }

    struct Implementation {
        address target;
        bytes4 selector;
        bytes1 encodeType;
        bytes data;
    }

    struct MowStatus {
        int96 lastStem;
        uint128 bdv;
    }

    struct Season {
        uint32 current;
        uint32 lastSop;
        uint32 lastSopSeason;
        uint32 rainStart;
        bool raining;
        uint64 sunriseBlock;
        bool abovePeg;
        uint256 start;
        uint256 period;
        uint256 timestamp;
        uint256 standardMintedBeans;
        bytes32[8] _buffer;
    }

    struct WhitelistStatus {
        address token;
        bool isWhitelisted;
        bool isWhitelistedLp;
        bool isWhitelistedWell;
        bool isSoppable;
    }

    function advancedFarm(
        AdvancedFarmCall[] calldata data
    ) external payable returns (bytes[] memory results);

    function balanceOfSeeds(address account) external view returns (uint256);

    function balanceOfStalk(address account) external view returns (uint256);

    function calculateStemForTokenFromGrownStalk(
        address token,
        uint256 grownStalk,
        uint256 bdvOfDeposit
    ) external view returns (int96 stem, GerminationSide germ);

    function calculateDeltaBFromReserves(
        address well,
        uint256[] memory reserves,
        uint256 lookback
    ) external view returns (int256);

    function deposit(
        address token,
        uint256 _amount,
        LibTransfer.From mode
    ) external payable returns (uint256 amount, uint256 _bdv, int96 stem);

    function getAddressAndStem(uint256 depositId) external pure returns (address token, int96 stem);

    function getBeanIndex(IERC20[] calldata tokens) external view returns (uint256);

    function getBeanToken() external view returns (address);

    function getCounter(address account, bytes32 counterId) external view returns (uint256);

    function getCurrentBlueprintHash() external view returns (bytes32);

    function getDeposit(
        address account,
        address token,
        int96 stem
    ) external view returns (uint256, uint256);

    function getMowStatus(
        address account,
        address[] calldata tokens
    ) external view returns (MowStatus[] memory mowStatuses);

    function getInternalBalance(address account, address token) external view returns (uint256);

    function getNonBeanTokenAndIndexFromWell(address well) external view returns (address, uint256);

    function getTokenDepositIdsForAccountPrefix(
        address account,
        address token,
        uint256 limit
    ) external view returns (uint256[] memory ids);

    function getEligibleRedemptionLpCrates(
        address account,
        address well,
        uint256 maxGrown,
        uint256 maxToScan,
        uint256 maxResults
    )
        external
        view
        returns (
            int96[] memory stems,
            uint256[] memory amounts,
            int96[] memory largestStems,
            uint256[] memory largestAmounts
        );

    function getTokenDepositIdsForAccount(
        address account,
        address token
    ) external view returns (uint256[] memory depositIds);

    function getWhitelistedTokens() external view returns (address[] memory);

    function getHighestNonGerminatingStem(address token) external view returns (int96 stem);

    function getConvertStalkPerBdvBonusAndRemainingCapacity()
        external
        view
        returns (uint256, uint256);

    function getMaxAmountIn(
        address tokenIn,
        address tokenOut
    ) external view returns (uint256 amountIn);

    function convertWithStalkSlippage(
        bytes calldata convertData,
        int96[] memory stems,
        uint256[] memory amounts,
        int256 grownStalkSlippage
    )
        external
        payable
        returns (
            int96 toStem,
            uint256 fromAmount,
            uint256 toAmount,
            uint256 fromBdv,
            uint256 toBdv
        );

    function maxTemperature() external view returns (uint256);

    function operator() external view returns (address);

    function plant() external payable returns (uint256 beans, int96 stem);

    function totalDeltaB() external view returns (int256);

    function harvest(
        uint256 fieldId,
        uint256[] calldata plots,
        LibTransfer.To mode
    ) external payable returns (uint256 beansHarvested);

    function sowWithMin(
        uint256 beans,
        uint256 minTemperature,
        uint256 minSoil,
        LibTransfer.From mode
    ) external payable returns (uint256 pods);

    function getPlotsFromAccount(
        address account,
        uint256 fieldId
    ) external view returns (Plot[] memory plots);

    function getPlotIndexesFromAccount(
        address account,
        uint256 fieldId
    ) external view returns (uint256[] memory plotIndexes);

    function getPlotIndexesLengthFromAccount(
        address account,
        uint256 fieldId
    ) external view returns (uint256);

    function plot(address account, uint256 fieldId, uint256 index) external view returns (uint256);

    function mowAll(address account) external payable;

    function activeField() external view returns (uint256);

    function harvestableIndex(uint256 fieldId) external view returns (uint256);

    function stemTipForToken(address token) external view returns (int96 _stemTip);

    function sunriseBlock() external view returns (uint64);

    function temperature() external view returns (uint256);

    function time() external view returns (Season memory);

    function tokenSettings(address token) external view returns (AssetSettings memory);

    function totalSoil() external view returns (uint256);

    function totalUnharvestable(uint256 fieldId) external view returns (uint256);

    function totalUnharvestableForActiveField() external view returns (uint256);

    function tractorUser() external view returns (address payable);

    function getTractorData(uint256 key) external view returns (bytes memory);

    function transferDeposits(
        address sender,
        address recipient,
        address token,
        int96[] calldata stems,
        uint256[] calldata amounts
    ) external payable returns (uint256[] memory bdvs);

    function sendTokenToInternalBalance(
        address token,
        address recipient,
        uint256 amount
    ) external payable;

    function transferInternalTokenFrom(
        IERC20 token,
        address from,
        address to,
        uint256 amount,
        LibTransfer.To toMode
    ) external payable;

    function transferToken(
        IERC20 token,
        address recipient,
        uint256 amount,
        LibTransfer.From fromMode,
        LibTransfer.To toMode
    ) external payable;

    function transferPlot(
        address sender,
        address recipient,
        uint256 fieldId,
        uint256 index,
        uint256 start,
        uint256 end
    ) external payable;

    function transferPlots(
        address sender,
        address recipient,
        uint256 fieldId,
        uint256[] calldata ids,
        uint256[] calldata starts,
        uint256[] calldata ends
    ) external payable;

    function update(address account) external payable;

    function updateSortedDepositIds(
        address account,
        address token,
        uint256[] calldata sortedDepositIds
    ) external payable;

    function withdrawDeposit(
        address token,
        int96 stem,
        uint256 amount,
        LibTransfer.To mode
    ) external payable;

    function withdrawDeposits(
        address token,
        int96[] calldata stems,
        uint256[] calldata amounts,
        LibTransfer.To mode
    ) external payable;

    function updatePublisherCounter(
        bytes32 counterId,
        CounterUpdateType updateType,
        uint256 amount
    ) external payable returns (uint256);

    // Price and well-related functions
    function getWhitelistedWellLpTokens() external view returns (address[] memory);
    function getUsdTokenPrice(address token) external view returns (uint256);
    function getTokenUsdPrice(address token) external view returns (uint256);
    function getMillionUsdPrice(address token, uint256 lookback) external view returns (uint256);
    function bdv(address token, uint256 amount) external view returns (uint256);
    function poolCurrentDeltaB(address pool) external view returns (int256 deltaB);

    function getWhitelistStatuses()
        external
        view
        returns (WhitelistStatus[] memory _whitelistStatuses);

    function balanceOfGrownStalkMultiple(
        address account,
        address[] memory tokens
    ) external view returns (uint256[] memory grownStalks);

    function balanceOfEarnedBeans(address account) external view returns (uint256 beans);

    function getSiloTokens() external view returns (address[] memory);

    function getSeedsForToken(address) external view returns (uint256 seeds);

    function sowWithReferral(
        uint256 beans,
        uint256 minTemperature,
        uint256 minSoil,
        LibTransfer.From mode,
        address referral
    ) external payable returns (uint256 pods, uint256 referrerPods, uint256 refereePods);

    function setShipmentRoutes(ShipmentRoute[] calldata shipmentRoutes) external;

    function addField() external;

    function fieldCount() external view returns (uint256);

    function isHarvesting(uint256 fieldId) external view returns (bool);
}
