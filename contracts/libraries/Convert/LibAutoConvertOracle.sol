// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibAutoConvertAdmission as Admission} from "./LibAutoConvertAdmission.sol";

import {IAutoConvertEvents as Events} from "contracts/interfaces/IAutoConvertEvents.sol";

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LibAppStorage, AppStorage} from "contracts/libraries/LibAppStorage.sol";
import {AutoConvertWellObservation} from "contracts/beanstalk/storage/System.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {ICumulativePump} from "contracts/interfaces/basin/pumps/ICumulativePump.sol";
import {LibWell} from "contracts/libraries/Well/LibWell.sol";
import {LibWellMinting} from "contracts/libraries/Minting/LibWellMinting.sol";
import {LibAutoConvertCurve} from "./LibAutoConvertCurve.sol";
import {AUTO_CONVERT_OBSERVATION_INTERVAL_TOLERANCE} from "./AutoConvertConstants.sol";

/// @notice Conversion references need a mature window even when adjacent Sunrises
/// are seconds apart. Retain two pump baselines without changing the minting oracle.
library LibAutoConvertOracle {
    bytes32 private constant SLOT = keccak256("pinto.auto.convert.oracle.baselines.v1");

    struct Baseline {
        uint40 timestamp;
        bytes cumulative;
    }
    struct History {
        uint32 configVersion;
        Baseline older;
        Baseline latest;
    }
    struct State {
        mapping(address => History) wells;
    }

    function state() private pure returns (State storage s) {
        bytes32 slot = SLOT;
        assembly {
            s.slot := slot
        }
    }

    function clearHistory(address well) internal {
        delete state().wells[well];
    }

    function rebaseHistory(address well, uint32 previous, uint32 current) internal {
        History storage h = state().wells[well];
        if (h.configVersion == previous) h.configVersion = current;
    }

    /// @dev Called BEFORE the ordinary oracle overwrites its latest snapshot.
    /// No Diamond selector is installed for this linked-library entry point.
    function prepare(address well) external {
        AppStorage storage s = LibAppStorage.diamondStorage();
        History storage h = state().wells[well];
        if (h.configVersion != s.sys.autoConvert.configVersion) {
            delete h.older;
            delete h.latest;
            h.configVersion = s.sys.autoConvert.configVersion;
        }
        if (h.latest.timestamp == s.sys.season.timestamp) return;
        h.older = h.latest;
        h.latest.timestamp = uint40(s.sys.season.timestamp);
        h.latest.cumulative = s.sys.wellOracleSnapshots[well];
    }

    /// @dev A failed current pump/USD observation cannot be rescued by old data.
    function capture(address well, uint256 elapsed, int256 deltaB, bool valid) external {
        AppStorage storage s = LibAppStorage.diamondStorage();
        AutoConvertWellObservation memory o;
        uint256 lookback = elapsed;
        uint8 reason = 1;
        valid =
            valid &&
            s.sys.season.timestamp > 0 &&
            elapsed > 0 &&
            s.sys.season.period > 0 &&
            LibWell.getUsdTokenPriceForWell(well) != 0;
        if (valid) {
            reason = 3;
            uint256[] memory reserves = new uint256[](2);
            // Liquidity weight for the schedule, priced over the same window as the reserves.
            uint256 usdLiquidity;
            if (elapsed + AUTO_CONVERT_OBSERVATION_INTERVAL_TOLERANCE >= s.sys.season.period) {
                reserves[0] = s.sys.twaReserves[well].reserve0;
                reserves[1] = s.sys.twaReserves[well].reserve1;
                usdLiquidity = LibWell.getWellTwaUsdLiquidityFromReserves(well, reserves);
            } else {
                (reserves, lookback, valid) = _longWindow(s, well);
                reason = valid ? 3 : 2;
                if (valid) {
                    // Matching external TWAP and reserves for the SAME longer window.
                    (uint256[] memory ratios, uint256 beanIndex, bool priced) = LibWell
                        .getRatiosAndBeanIndex(IWell(well).tokens(), lookback);
                    valid = priced && beanIndex == 0;
                    if (!valid) reason = 4;
                    if (valid) {
                        deltaB = LibWellMinting.calculateDeltaBAtBeanIndex(
                            well,
                            reserves,
                            ratios,
                            beanIndex
                        );
                        // `usdTokenPrice[well]` was set from the short window this Sunrise.
                        // Weight with the paired-token price of the longer window instead,
                        // derived the same way as {LibWell.setUsdTokenPriceForWell}.
                        uint256 tokenUsd = (ratios[1] * 1e6) / ratios[0];
                        if (
                            tokenUsd > 1 && reserves.length == 2 && reserves[1] <= type(uint128).max
                        ) usdLiquidity = Math.mulDiv(reserves[1], 1e18, tokenUsd);
                    }
                }
            }
            if (
                valid &&
                reserves.length == 2 &&
                reserves[0] > 1 &&
                reserves[1] > 1 &&
                reserves[0] <= type(uint128).max &&
                reserves[1] <= type(uint128).max
            ) {
                o.reserve0 = uint128(reserves[0]);
                o.reserve1 = uint128(reserves[1]);
                o.twaDeltaB = deltaB;
                o.usdLiquidity = usdLiquidity;
                reason = 4;
                try
                    LibAutoConvertCurve.observationPrice(well, reserves[0], reserves[1], lookback)
                returns (uint256 price) {
                    o.beanUsdPrice = price;
                } catch {
                    /* Pricing failure invalidates conversion only. */
                }
                o.valid = o.beanUsdPrice > 0 && usdLiquidity > 0;
            }
        }
        _record(s, well, o, o.valid ? 0 : reason, lookback);
    }

    /// @dev Also clears a prior valid observation if the optional capture reverts.
    function invalidate(address well) external {
        AutoConvertWellObservation memory empty;
        _record(LibAppStorage.diamondStorage(), well, empty, 5, 0);
    }

    function _record(
        AppStorage storage s,
        address well,
        AutoConvertWellObservation memory o,
        uint8 reason,
        uint256 lookback
    ) private {
        o.season = s.sys.season.current;
        o.configVersion = s.sys.autoConvert.configVersion;
        o.timestamp = uint40(block.timestamp);
        s.sys.autoConvert.wellObservations[well] = o;
        if (o.valid) Admission.recordCompleted(well);
        emit Events.AutoConvertWellOracle(
            o.season,
            o.configVersion,
            well,
            o.valid,
            o.twaDeltaB,
            o.beanUsdPrice,
            Events.OracleDetails(reason, lookback, o.reserve0, o.reserve1)
        );
    }

    function _longWindow(
        AppStorage storage s,
        address well
    ) private view returns (uint256[] memory reserves, uint256 lookback, bool valid) {
        History storage h = state().wells[well];
        Baseline storage b = h.older;
        if (
            h.configVersion != s.sys.autoConvert.configVersion ||
            b.timestamp == 0 ||
            b.timestamp >= block.timestamp ||
            b.cumulative.length == 0
        ) return (reserves, 0, false);
        lookback = block.timestamp - b.timestamp;
        if (lookback + AUTO_CONVERT_OBSERVATION_INTERVAL_TOLERANCE < s.sys.season.period)
            return (reserves, lookback, false);
        Call memory pump = IWell(well).pumps()[0];
        try
            ICumulativePump(pump.target).readTwaReserves(well, b.cumulative, b.timestamp, pump.data)
        returns (uint256[] memory observed, bytes memory) {
            return (observed, lookback, observed.length == 2);
        } catch {
            return (reserves, lookback, false);
        }
    }
}
