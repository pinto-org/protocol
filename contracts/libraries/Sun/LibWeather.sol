// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {C} from "contracts/C.sol";
import {Decimal} from "contracts/libraries/Decimal.sol";
import {GaugeId} from "contracts/beanstalk/storage/System.sol";
import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {LibRedundantMath128} from "contracts/libraries/Math/LibRedundantMath128.sol";
import {LibEvaluate} from "contracts/libraries/LibEvaluate.sol";
import {LibCases} from "contracts/libraries/LibCases.sol";
import {LibGaugeHelpers} from "contracts/libraries/Gauge/LibGaugeHelpers.sol";

/**
 * @title LibWeather
 * @notice Library for managing Weather state in Beanstalk, including Temperature and Grown Stalk to LP ratios.
 * @dev Weather controls the Temperature and Grown Stalk to LP on the Farm.
 */
library LibWeather {
    using LibRedundantMath128 for uint128;
    using Decimal for Decimal.D256;

    uint128 internal constant MAX_BEAN_LP_GP_PER_BDV_RATIO = 100e18;

    /**
     * @notice Emitted when the Temperature (fka "Weather") changes.
     * @param season The current Season
     * @param caseId The Weather case, which determines how much the Temperature is adjusted.
     * @param absChange The absolute change in Temperature.
     * @dev formula: T_n = T_n-1 +/- bT
     */
    event TemperatureChange(
        uint256 indexed season,
        uint256 caseId,
        int32 absChange,
        uint256 fieldId
    );

    /**
     * @notice Emitted when the grownStalkToLP changes.
     * @param season The current Season
     * @param caseId The Weather case, which determines how the BeanToMaxLPGpPerBDVRatio is adjusted.
     * @param absChange The absolute change in the BeanToMaxLPGpPerBDVRatio.
     * @dev formula: L_n = L_n-1 +/- bL
     */
    event BeanToMaxLpGpPerBdvRatioChange(uint256 indexed season, uint256 caseId, int80 absChange);

    /**
     * @notice updates the temperature and BeanToMaxLpGpPerBdvRatio, based on the caseId.
     * @dev currently, an oracle failure does not affect the temperature, as
     * the temperature is not affected by liquidity levels. The function will
     * need to be updated if the temperature is affected by liquidity levels.
     * This is implemented such that liveliness in change in temperature is retained.
     */
    function updateTemperatureAndBeanToMaxLpGpPerBdvRatio(
        LibEvaluate.BeanstalkState memory bs
    ) external {
        uint256 caseId = bs.caseId;
        LibCases.CaseData memory cd = LibCases.decodeCaseData(caseId);

        // if the podrate is > 100% and deltaB is negative, set bt based on soil demand:
        if (bs.podRate.value > 1e18) {
            if (bs.twaDeltaB < 0) {
                if (caseId % 3 == 0) {
                    // decreasing
                    cd.bT = 0.5e6;
                } else if (caseId % 3 == 1) {
                    // steady
                    cd.bT = 0;
                } else if (caseId % 3 == 2) {
                    // increasing
                    cd.bT = -1e6;
                }
            }
            // append 1000 to the caseId to indicate that the podrate is > 100%
            caseId = caseId + 1000;
        }

        updateTemperature(cd.bT, caseId);

        // if one of the oracles needed to calculate usd liquidity fails,
        // the beanToMaxLpGpPerBdvRatio should not be updated.
        if (bs.oracleFailure) return;
        updateBeanToMaxLPRatio(cd.bL, caseId);
    }

    /**
     * @notice Changes the current Temperature `s.weather.temp` based on the Case Id.
     * @dev bT are set during edge cases such that the event emitted is valid.
     * @param bT The temperature change amount
     * @param caseId The case ID from weather evaluation
     * @dev Temperature is stored as uint64 in storage
     */
    function updateTemperature(int32 bT, uint256 caseId) internal {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 t = s.sys.weather.temp;
        // update the previous season temperature in the cultivation factor gauge.
        LibGaugeHelpers.updatePrevSeasonTemp(t);
        // Apply the 1% (1e6) Temperature floor on every update, including zero-change seasons,
        // so any legacy sub-floor Temperature clamps up to 1e6 and emits the actual delta.
        int256 nextTemp = int256(t) + int256(bT);
        if (nextTemp < 1e6) {
            nextTemp = 1e6;
        }
        bT = int32(nextTemp - int256(t));
        s.sys.weather.temp = uint64(uint256(nextTemp));

        emit TemperatureChange(s.sys.season.current, caseId, bT, s.sys.activeField);
    }

    /**
     * @notice Changes the grownStalkPerBDVPerSeason based on the CaseId.
     * @dev bL are set during edge cases such that the event emitted is valid.
     */
    function updateBeanToMaxLPRatio(int80 bL, uint256 caseId) internal {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint128 beanToMaxLpGpPerBdvRatio = s.sys.seedGauge.beanToMaxLpGpPerBdvRatio;
        if (bL < 0) {
            if (beanToMaxLpGpPerBdvRatio <= uint128(int128(-bL))) {
                bL = -SafeCast.toInt80(int256(uint256(beanToMaxLpGpPerBdvRatio)));
                s.sys.seedGauge.beanToMaxLpGpPerBdvRatio = 0;
            } else {
                s.sys.seedGauge.beanToMaxLpGpPerBdvRatio = beanToMaxLpGpPerBdvRatio.sub(
                    uint128(int128(-bL))
                );
            }
        } else {
            if (beanToMaxLpGpPerBdvRatio.add(uint128(int128(bL))) >= MAX_BEAN_LP_GP_PER_BDV_RATIO) {
                // if (change > 0 && 100e18 - beanToMaxLpGpPerBdvRatio <= bL),
                // then bL cannot overflow.
                bL = int80(
                    SafeCast.toInt80(
                        int256(uint256(MAX_BEAN_LP_GP_PER_BDV_RATIO.sub(beanToMaxLpGpPerBdvRatio)))
                    )
                );
                s.sys.seedGauge.beanToMaxLpGpPerBdvRatio = MAX_BEAN_LP_GP_PER_BDV_RATIO;
            } else {
                s.sys.seedGauge.beanToMaxLpGpPerBdvRatio = beanToMaxLpGpPerBdvRatio.add(
                    uint128(int128(bL))
                );
            }
        }

        emit BeanToMaxLpGpPerBdvRatioChange(s.sys.season.current, caseId, bL);
    }

    function scaleSoilAbovePeg(
        uint256 soilAmount,
        Decimal.D256 memory podRate
    ) external view returns (uint256) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 podRateScalar = LibGaugeHelpers.linearInterpolation(
            podRate.value,
            false, // when podRate increases, the scalar decreases
            s.sys.evaluationParameters.podRateLowerBound,
            s.sys.evaluationParameters.podRateUpperBound,
            s.sys.evaluationParameters.soilCoefficientHigh,
            s.sys.evaluationParameters.soilCoefficientLow
        );
        return Math.mulDiv(soilAmount, podRateScalar, C.PRECISION);
    }

    function scaleSoilBelowPeg(
        uint256 soilAmount,
        Decimal.D256 memory lpToSupplyRatio
    ) external view returns (uint256) {
        if (soilAmount == 0) return 0;
        AppStorage storage s = LibAppStorage.diamondStorage();

        Decimal.D256 memory scalar = Decimal.ratio(
            s.sys.extEvaluationParameters.belowPegSoilL2SRScalar,
            1e6
        );

        Decimal.D256 memory scaledL2SR = lpToSupplyRatio.mul(scalar);
        if (scaledL2SR.greaterThanOrEqualTo(Decimal.ratio(99, 100))) {
            scaledL2SR = Decimal.ratio(99, 100);
        }

        uint256 scaledAmount = Decimal
            .one()
            .sub(scaledL2SR)
            .mul(Decimal.from(soilAmount))
            .asUint256();

        scaledAmount = Math.mulDiv(
            scaledAmount,
            3600,
            s.sys.extEvaluationParameters.soilDistributionPeriod
        );

        uint256 cultivationFactor = abi.decode(
            LibGaugeHelpers.getGaugeValue(GaugeId.CULTIVATION_FACTOR),
            (uint256)
        );

        return
            Math.max(
                Math.mulDiv(scaledAmount, cultivationFactor, 100e6),
                s.sys.extEvaluationParameters.minSoilIssuance
            );
    }
}
