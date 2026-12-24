// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {LibAutoConvertFlowStorage as Store} from "./LibAutoConvertFlowStorage.sol";
import {LibAutoConvertFlowCounter as Counter} from "./LibAutoConvertFlowCounter.sol";

/// @notice Hourly execution pause based on the rolling day's signed net trading flow.
/// @dev No expiry timer: a valid non-breach resumes immediately. Missing measurements
/// cannot clear an existing pause, and wall-clock passage alone cannot prove recovery.
library LibAutoConvertFlowPause {
    uint256 internal constant BPS = 10_000;
    uint32 internal constant DEFAULT_MULTIPLIER_BPS = 30_000;
    // Separate namespace preserves both the flow State layout and its public tuple ABI.
    bytes32 internal constant CONFIG_SLOT =
        bytes32(uint256(keccak256("pinto.auto.convert.outflow.pause.config.v1")) - 1);

    struct Config {
        uint32 multiplierBps; // Zero storage means the historical 3x default.
    }

    error InvalidOutflowMultiplier();
    event AutoConvertOutflowMultiplierConfigured(
        uint32 previousMultiplierBps,
        uint32 multiplierBps
    );

    function config() private pure returns (Config storage s) {
        bytes32 slot = CONFIG_SLOT;
        assembly {
            s.slot := slot
        }
    }

    function multiplierBps() internal view returns (uint32) {
        uint32 value = config().multiplierBps;
        return value == 0 ? DEFAULT_MULTIPLIER_BPS : value;
    }

    /// @dev Governance authorization is enforced by the calling admin facet. This
    /// global setting persists across peg cycles and Auto Convert cycles. Only observe changes pause state.
    function configureMultiplier(uint32 value) internal {
        if (value == 0) revert InvalidOutflowMultiplier();
        uint32 previous = multiplierBps();
        config().multiplierBps = value;
        emit AutoConvertOutflowMultiplierConfigured(previous, value);
    }

    event AutoConvertOutflowPauseChanged(
        uint32 indexed season,
        bool paused,
        uint256 averageOutflowUsd,
        uint256 allowanceUsd
    );

    function exceedsThreshold(
        uint256 adverseUsd,
        uint256 allowanceUsd
    ) internal view returns (bool) {
        uint256 multiplier = multiplierBps();
        // If the exact threshold exceeds uint256.max, no representable outflow
        // can breach it. The guard also keeps mulDiv's result representable.
        if (multiplier > BPS && allowanceUsd > Math.mulDiv(type(uint256).max, BPS, multiplier))
            return false;
        // Floor is exact for a strict comparison with integer USD micro-units:
        // adverse > floor(threshold) iff adverse > the exact fractional threshold.
        return adverseUsd > Math.mulDiv(allowanceUsd, multiplier, BPS);
    }

    /// @dev Fail closed when a tracked Well's flow meter is invalidated (e.g., drained to zero
    /// LP and reseeded). Missing measurements cannot clear this pause; a full clean 24h rolling
    /// window with non-breaching outflow is required to resume.
    function pauseOnInvalidation() internal {
        Store.State storage s = Store.state();
        s.outflowMeasurementValid = false;
        s.outflowObservedAt = uint40(block.timestamp);
        s.outflowAverageUsd = 0;
        s.outflowAllowanceUsd = 0;
        if (!s.outflowPaused) {
            emit AutoConvertOutflowPauseChanged(
                LibAppStorage.diamondStorage().sys.season.current,
                true,
                0,
                0
            );
            s.outflowPaused = true;
        }
    }

    function observe(bool valid, int256 averageHourlyFlowUsd, uint256 allowanceUsd) internal {
        Store.State storage s = Store.state();
        valid = valid && allowanceUsd != 0;
        s.outflowMeasurementValid = valid;
        s.outflowObservedAt = uint40(block.timestamp);
        s.outflowAverageUsd = valid ? Counter.adverseOutflow(averageHourlyFlowUsd) : 0;
        s.outflowAllowanceUsd = valid ? allowanceUsd : 0;
        if (!valid) return;
        bool paused = exceedsThreshold(s.outflowAverageUsd, allowanceUsd);
        if (paused != s.outflowPaused) {
            emit AutoConvertOutflowPauseChanged(
                LibAppStorage.diamondStorage().sys.season.current,
                paused,
                s.outflowAverageUsd,
                allowanceUsd
            );
        }
        s.outflowPaused = paused;
    }
}
