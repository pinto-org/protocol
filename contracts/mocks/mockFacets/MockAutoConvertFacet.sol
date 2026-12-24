// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {LibAutoConvertPools} from "contracts/libraries/Convert/LibAutoConvertPools.sol";
import {AutoConvertFacet} from "contracts/beanstalk/facets/silo/AutoConvertFacet.sol";
import {AutoConvert, AutoConvertWellObservation} from "contracts/beanstalk/storage/System.sol";
import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {IWell} from "contracts/interfaces/basin/IWell.sol";
import {LibWell} from "contracts/libraries/Well/LibWell.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LibAutoConvert} from "contracts/libraries/Convert/LibAutoConvert.sol";
import {LibAutoConvertSchedule} from "contracts/libraries/Convert/LibAutoConvertSchedule.sol";

import {LibEvaluate} from "contracts/libraries/LibEvaluate.sol";
import {Decimal} from "contracts/libraries/Decimal.sol";

import {LibAutoConvertPriority} from "contracts/libraries/Convert/LibAutoConvertPriority.sol";
import {IAutoConvert} from "contracts/interfaces/IAutoConvert.sol";
import {LibAutoConvertExecution} from "contracts/libraries/Convert/LibAutoConvertExecution.sol";
import {LibAutoConvertAutomatic} from "contracts/libraries/Convert/LibAutoConvertAutomatic.sol";
import {AUTO_CONVERT_AUTOMATIC_WINDOW_UNITS} from "contracts/libraries/Convert/AutoConvertConstants.sol";
contract MockAutoConvertFacet is AutoConvertFacet {
    function mockReleaseAutoConvertFloor(
        address well,
        uint256 maxSteps
    ) external returns (IAutoConvert.PositionRequest memory, bool) {
        return LibAutoConvertPriority.advance(well, maxSteps);
    }
    // Test-only access to execution internals; never installed in production.
    function mockExecuteAutoConvertAutomatic()
        external
        payable
        fundsSafu
        noSupplyChange
        nonReentrant
        returns (IAutoConvert.WellResult[] memory results, uint256 totalBdvConverted)
    {
        return
            LibAutoConvertAutomatic.execute(msg.sender, AUTO_CONVERT_AUTOMATIC_WINDOW_UNITS, false);
    }
    function mockExecuteAutoConvert(
        IAutoConvert.PositionRequest[] calldata positions
    )
        external
        payable
        fundsSafu
        noSupplyChange
        nonReentrant
        returns (IAutoConvert.WellResult[] memory results, uint256 totalBdvConverted)
    {
        return LibAutoConvertExecution.execute(positions, msg.sender);
    }

    function mockSetAutoConvertLegacyRewards(
        uint256 reserve,
        uint256 fixedAmount,
        uint16 bps,
        bool configured
    ) external {
        s.sys.autoConvert.rewardReserve = reserve;
        s.sys.autoConvert.fixedReward = fixedAmount;
        s.sys.autoConvert.maxRewardBps = bps;
        s.sys.autoConvert.policyConfigured = configured;
    }
    /// @dev Mechanics fixtures use crates far below a production-sized hourly plan.
    function mockSetAutoConvertCyclePositionFloor(uint256 floorLp) external {
        LibAutoConvertSchedule.state().autoConvertCycleId = LibAppStorage
            .diamondStorage()
            .sys
            .autoConvert
            .autoConvertCycleId;
        if (LibAutoConvertSchedule.state().referenceSeason == 0) {
            LibAutoConvertSchedule.state().referenceSeason = 1;
        }
        address[] memory wells = LibAutoConvertPools.get();
        // Fixtures set an exact floor; a dust floor from a real capture would override it.
        for (uint256 i; i < wells.length; ++i) {
            LibAutoConvertSchedule.setDustPositionFloor(wells[i], 0);
            LibAutoConvertSchedule.setCyclePositionFloor(wells[i], floorLp);
        }
    }

    function mockSetAutoConvertDustFloor(address well, uint256 floorLp) external {
        LibAutoConvertSchedule.setDustPositionFloor(well, floorLp);
    }

    function mockSetAutoConvertMinExecutionValueUsd(uint256 valueUsd) external {
        LibAppStorage.diamondStorage().sys.autoConvert.minExecutionValueUsd = valueUsd;
    }

    function mockSetAutoConvertObservations(
        int256 wellTwaDeltaB,
        uint256 beanUsdPrice,
        bool valid
    ) external {
        address[] memory poolAddresses = LibAutoConvertPools.get();
        AppStorage storage s = LibAppStorage.diamondStorage();
        AutoConvert storage e = s.sys.autoConvert;
        for (uint256 i; i < poolAddresses.length; ++i) {
            _setObservation(s, e, poolAddresses[i], wellTwaDeltaB, beanUsdPrice, valid);
        }
        _captureMockSchedule();
    }

    function mockSetAutoConvertObservation(
        address well,
        int256 wellTwaDeltaB,
        uint256 beanUsdPrice,
        bool valid
    ) external {
        AppStorage storage s = LibAppStorage.diamondStorage();
        AutoConvert storage e = s.sys.autoConvert;
        _setObservation(s, e, well, wellTwaDeltaB, beanUsdPrice, valid);
        _captureMockSchedule();
    }

    function mockSetAutoConvertObservationsWithReferenceBeanDiscount(
        int256 wellTwaDeltaB,
        uint256 beanUsdPrice,
        bool valid,
        uint256 beanReserveDiscountBps
    ) external {
        address[] memory poolAddresses = LibAutoConvertPools.get();
        AppStorage storage s = LibAppStorage.diamondStorage();
        AutoConvert storage e = s.sys.autoConvert;
        for (uint256 i; i < poolAddresses.length; ++i) {
            address well = poolAddresses[i];
            _setObservation(s, e, well, wellTwaDeltaB, beanUsdPrice, valid);
            IERC20[] memory tokens = IWell(well).tokens();
            AutoConvertWellObservation storage observation = e.wellObservations[well];
            if (address(tokens[0]) == s.sys.bean) {
                observation.reserve0 = uint128(
                    (uint256(observation.reserve0) * (10_000 - beanReserveDiscountBps)) / 10_000
                );
            } else {
                observation.reserve1 = uint128(
                    (uint256(observation.reserve1) * (10_000 - beanReserveDiscountBps)) / 10_000
                );
            }
        }
        _captureMockSchedule();
    }

    // Mechanics tests supply observations directly. Production passes the single Weather evaluation.
    function _captureMockSchedule() private {
        uint256 supply = IERC20(s.sys.bean).totalSupply();
        (Decimal.D256 memory ratio, , bool failed) = LibEvaluate.calcLPToSupplyRatio(supply);
        try
            LibAutoConvert.captureSchedule(
                false,
                LibEvaluate.evalLpToSupplyRatio(ratio),
                !failed && supply != 0
            )
        {} catch {}
    }

    function _setObservation(
        AppStorage storage s,
        AutoConvert storage e,
        address well,
        int256 wellTwaDeltaB,
        uint256 beanUsdPrice,
        bool valid
    ) private {
        uint256[] memory reserves = IWell(well).getReserves();
        bool validReserves = reserves.length == 2 &&
            reserves[0] > 1 &&
            reserves[1] > 1 &&
            reserves[0] <= type(uint128).max &&
            reserves[1] <= type(uint128).max;
        AutoConvertWellObservation storage observation = e.wellObservations[well];
        observation.valid = valid && validReserves && beanUsdPrice > 0;
        observation.season = s.sys.season.current;
        observation.configVersion = e.configVersion;
        observation.timestamp = uint40(block.timestamp);
        if (validReserves) {
            observation.reserve0 = uint128(reserves[0]);
            observation.reserve1 = uint128(reserves[1]);
            observation.usdLiquidity = LibWell.getWellTwaUsdLiquidityFromReserves(well, reserves);
        }
        observation.twaDeltaB = wellTwaDeltaB;
        observation.beanUsdPrice = beanUsdPrice;
    }
}
