// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {Weather} from "./abstract/Weather.sol";
import {LibIncentive} from "contracts/libraries/LibIncentive.sol";
import {LibTransfer} from "contracts/libraries/Token/LibTransfer.sol";
import {LibWell} from "contracts/libraries/Well/LibWell.sol";
import {LibSeedGauge} from "contracts/libraries/Gauge/LibSeedGauge.sol";
import {LibWhitelistedTokens} from "contracts/libraries/Silo/LibWhitelistedTokens.sol";
import {LibFlood} from "contracts/libraries/Silo/LibFlood.sol";
import {LibSiloRedemption} from "contracts/libraries/Silo/LibSiloRedemption.sol";
import {LibGerminate} from "contracts/libraries/Silo/LibGerminate.sol";
import {LibEvaluate} from "contracts/libraries/LibEvaluate.sol";
import {Invariable} from "contracts/beanstalk/Invariable.sol";
import {LibTractor} from "contracts/libraries/LibTractor.sol";
import {LibRedundantMath256} from "contracts/libraries/Math/LibRedundantMath256.sol";
import {IBean} from "contracts/interfaces/IBean.sol";
import {LibGaugeHelpers} from "contracts/libraries/Gauge/LibGaugeHelpers.sol";
import {LibAutoConvertSunrise} from "contracts/libraries/Convert/LibAutoConvertSunrise.sol";
import {LibAutoConvert} from "contracts/libraries/Convert/LibAutoConvert.sol";
import {LibAutoConvertFlowActivation} from "contracts/libraries/Convert/LibAutoConvertFlowActivation.sol";

/**
 * @title SeasonFacet
 * @notice Holds the Sunrise function and handles all logic for Season changes.
 * @author Brendan, Frijo
 */
contract SeasonFacet is Invariable, Weather {
    using LibRedundantMath256 for uint256;

    /**
     * @notice Emitted when the Season changes.
     * @param season The new Season number
     */
    event Sunrise(uint256 indexed season);

    //////////////////// SUNRISE ////////////////////

    /**
     * @notice Advances Beanstalk to the next Season, sending reward Beans to the caller's circulating balance.
     * @return reward The number of beans minted to the caller.
     * @dev No out flow because any externally sent reward beans are freshly minted.
     */
    function sunrise() external payable fundsSafu nonReentrant returns (uint256 reward) {
        uint256 entryGas = gasleft();
        address account = LibTractor._directUser();
        uint256 requiredSeasons;
        (reward, requiredSeasons) = _gm(account, LibTransfer.To.EXTERNAL);
        LibAutoConvertSunrise.run(account, entryGas - gasleft());
        LibAutoConvertFlowActivation.open(requiredSeasons);
    }

    /**
     * @notice Advances Beanstalk to the next Season, sending reward Beans to a specified address & balance.
     * @param account Indicates to which address reward Beans should be sent
     * @param mode Indicates whether the reward beans are sent to internal or circulating balance
     * @return reward The number of Beans minted to the caller.
     * @dev No out flow because any externally sent reward beans are freshly minted.
     */
    function gm(
        address account,
        LibTransfer.To mode
    ) public payable fundsSafu nonReentrant returns (uint256 reward) {
        uint256 entryGas = gasleft();
        uint256 requiredSeasons;
        (reward, requiredSeasons) = _gm(account, mode);
        // The optional Sunrise recipient must not veto conversion (e.g. a zero
        // address or Diamond self-transfer). Its funded reward goes to the caller.
        LibAutoConvertSunrise.run(LibTractor._directUser(), entryGas - gasleft());
        LibAutoConvertFlowActivation.open(requiredSeasons);
    }

    // Keep the original no-outflow invariant over ALL ordinary Sunrise stages.
    // Conversion runs afterwards under exact LP/Pinto delta and custody checks.
    function _gm(
        address account,
        LibTransfer.To mode
    ) private noOutFlow returns (uint256 reward, uint256 requiredSeasons) {
        require(!s.sys.paused, "Season: Paused.");
        require(seasonTime() > s.sys.season.current, "Season: Still current Season.");
        checkSeasonTime();
        uint32 season = stepSeason();
        LibSiloRedemption.stepEma();
        (
            int256 deltaB,
            bool cycleComplete,
            LibFlood.WellDeltaB[] memory observedDeltaBs
        ) = LibAutoConvert.stepOracle();
        (LibEvaluate.BeanstalkState memory bs, bool hasSupply) = evaluateWeather(deltaB);
        bool caseValid = hasSupply && !bs.oracleFailure;
        LibAutoConvertSunrise.captureSchedule(cycleComplete, false, bs.caseId, caseValid);
        requiredSeasons = LibAutoConvertFlowActivation.close(cycleComplete, bs.caseId, caseValid);
        if (!cycleComplete)
            LibAutoConvertSunrise.captureSchedule(false, true, bs.caseId, caseValid);
        // Removed tokens can still have deposits from the last two Seasons.
        // Complete their accounting so matured deposits remain withdrawable.
        LibGerminate.endTotalGermination(season, LibWhitelistedTokens.getSiloTokens());
        applyWeather(bs, hasSupply, observedDeltaBs);
        stepGauges(bs);
        stepSun(bs);

        reward = incentivize(account, mode);
    }

    /**
     * @notice checks that 1) Beanstalk is unpaused and
     * 2) at least 1 period has passed since the last Season change.
     * @dev in the case where more than 1 period has passed,
     * s.sys.season.start is updated to reflect the time skipped,
     * such that multiple sunrises cannot be called in one transaction.
     */
    function checkSeasonTime() internal {
        require(!s.sys.paused, "Season: Paused.");
        uint32 _seasonTime = seasonTime();
        uint32 currentSeason = s.sys.season.current;
        require(_seasonTime > currentSeason, "Season: Still current Season.");
        if (_seasonTime > currentSeason + 1) {
            s.sys.season.start += s.sys.season.period.mul(_seasonTime - currentSeason - 1);
        }
    }

    /**
     * @notice Returns the expected Season number given the current block timestamp.
     * {sunrise} can be called when `seasonTime() > s.sys.season.current`.
     */
    function seasonTime() public view virtual returns (uint32) {
        if (block.timestamp < s.sys.season.start) return 0;
        if (s.sys.season.period == 0) return type(uint32).max;
        return uint32((block.timestamp - s.sys.season.start) / s.sys.season.period);
    }

    //////////////////// SEASON INTERNAL ////////////////////

    /**
     * @dev Moves the Season forward by 1.
     */
    function stepSeason() private returns (uint32 season) {
        s.sys.season.current += 1;
        season = s.sys.season.current;
        s.sys.season.sunriseBlock = uint64(block.number); // Note: will overflow after 2^64 blocks.
        emit Sunrise(season);
    }

    /**
     * @notice Steps all gauges in the system.
     * @param bs The BeanstalkState memory struct containing data of beanstalk's current state.
     */
    function stepGauges(LibEvaluate.BeanstalkState memory bs) internal {
        bytes memory systemData = abi.encode(bs);
        LibSeedGauge.stepSeedGauge();
        LibGaugeHelpers.engage(systemData);
    }

    /**
     * @param account The address to which the reward beans are sent, may or may not
     * be the same as the caller of `sunrise()`
     * @param mode Send reward beans to Internal or Circulating balance
     * @dev Mints Beans to `account` as a reward for calling {sunrise()}.
     */
    function incentivize(address account, LibTransfer.To mode) private returns (uint256) {
        uint256 secondsLate = block.timestamp.sub(
            s.sys.season.start.add(s.sys.season.period.mul(s.sys.season.current))
        );

        // reset USD Token prices and TWA reserves in storage for all whitelisted Well LP Tokens.
        address[] memory whitelistedWells = LibWhitelistedTokens.getWhitelistedWellLpTokens();
        for (uint256 i; i < whitelistedWells.length; i++) {
            LibWell.resetUsdTokenPriceForWell(whitelistedWells[i]);
            LibWell.resetTwaReservesForWell(whitelistedWells[i]);
        }

        uint256 incentiveAmount = LibIncentive.determineReward(secondsLate);

        LibTransfer.mintToken(IBean(s.sys.bean), incentiveAmount, account, mode);

        emit LibIncentive.Incentivization(account, incentiveAmount);
        return incentiveAmount;
    }
}
