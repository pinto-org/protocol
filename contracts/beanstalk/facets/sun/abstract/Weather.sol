// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {Sun} from "./Sun.sol";
import {LibEvaluate} from "contracts/libraries/LibEvaluate.sol";
import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {LibFlood} from "contracts/libraries/Silo/LibFlood.sol";
import {BeanstalkERC20} from "contracts/tokens/ERC20/BeanstalkERC20.sol";
import {LibWeather} from "contracts/libraries/Sun/LibWeather.sol";
/**
 * @title Weather
 * @notice Weather controls the Temperature and Grown Stalk to LP on the Farm.
 */
abstract contract Weather is Sun {
    //////////////////// WEATHER INTERNAL ////////////////////

    /// @dev Evaluate once before scheduling; preserve Rain/temperature application order.
    function evaluateWeather(
        int256 deltaB
    ) internal returns (LibEvaluate.BeanstalkState memory bs, bool hasSupply) {
        uint256 beanSupply = BeanstalkERC20(s.sys.bean).totalSupply();
        // prevents infinite L2SR and podrate
        if (beanSupply == 0) {
            // Returns an uninitialized Beanstalk State.
            bs.caseId = 9;
            return (bs, false); // Reasonably low
        }

        // Capture the completed state before any automatic supply or pool mutations.
        bs = LibEvaluate.evaluateBeanstalk(deltaB, beanSupply);
        hasSupply = true;
    }

    function applyWeather(
        LibEvaluate.BeanstalkState memory bs,
        bool hasSupply,
        LibFlood.WellDeltaB[] memory observedDeltaBs
    ) internal {
        if (!hasSupply) {
            s.sys.weather.temp = 1e6;
            return;
        }
        LibWeather.updateTemperatureAndBeanToMaxLpGpPerBdvRatio(bs);
        LibFlood.handleRain(bs.caseId, observedDeltaBs);
    }
}
