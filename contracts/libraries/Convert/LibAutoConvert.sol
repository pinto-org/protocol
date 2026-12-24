// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {LibAutoConvertConfiguration} from "./LibAutoConvertConfiguration.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {C} from "contracts/C.sol";
import {LibWellMinting} from "contracts/libraries/Minting/LibWellMinting.sol";
import {LibMinting} from "contracts/libraries/Minting/LibMinting.sol";
import {LibRedundantMathSigned256} from "contracts/libraries/Math/LibRedundantMathSigned256.sol";
import {LibFlood} from "contracts/libraries/Silo/LibFlood.sol";
import {LibWhitelistedTokens} from "contracts/libraries/Silo/LibWhitelistedTokens.sol";
import {LibAutoConvertOracle} from "contracts/libraries/Convert/LibAutoConvertOracle.sol";
import {LibAutoConvertSchedule} from "contracts/libraries/Convert/LibAutoConvertSchedule.sol";
import {AUTO_CONVERT_MAX_WELLS} from "contracts/libraries/Convert/AutoConvertConstants.sol";

library LibAutoConvert {
    using LibRedundantMathSigned256 for int256;

    error AutoConvertInsufficientOracleGas();

    uint256 private constant CONVERSION_ORACLE_GAS = 500_000;
    uint256 private constant ORACLE_RETURN_RESERVE = 2_000_000;

    /// @dev Linked boundary lets Sunrise defer unavailable schedule observations atomically.
    function refreshMinPositionValue() external {
        LibAutoConvertSchedule.refreshMinPositionValue();
    }

    /// @dev Linked failure boundary for optional market quotes before maintenance.
    function refreshBoundaryFloors() external {
        if (!LibAutoConvertSchedule.refreshBoundaryFloors(address(0)))
            revert LibAutoConvertSchedule.InvalidScheduleInputs();
    }

    /// @dev Public keeper preflight, outside Priority to keep the deployment link graph acyclic.
    function refreshKeeperBoundary(address well) external returns (bool) {
        return
            !LibAutoConvertSchedule.needsPositionFloorQuote(well) ||
            LibAutoConvertSchedule.refreshBoundaryFloors(well);
    }

    function captureSchedule(bool cycleComplete, uint256 caseId, bool caseValid) external {
        LibAutoConvertSchedule.capture(cycleComplete, caseId, caseValid);
    }

    /// @dev Only a newly earned activation needs capture after flow/pause processing.
    function initializeSchedule(uint256 caseId, bool caseValid) external {
        if (!LibAutoConvertSchedule.initialized())
            LibAutoConvertSchedule.capture(false, caseId, caseValid);
    }

    /**
     * @notice Captures each Well oracle and, when active, the configured auto-convert observation.
     * @dev Kept in an external library so the additional validation does not push SeasonFacet over
     * the EIP-170 deployed-bytecode limit.
     */
    function stepOracle()
        external
        returns (int256 deltaB, bool cycleComplete, LibFlood.WellDeltaB[] memory observedDeltaBs)
    {
        LibAutoConvertSchedule.expireResetPause();
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 previousOracleTimestamp = s.sys.season.timestamp;
        uint256 elapsed = block.timestamp >= previousOracleTimestamp
            ? block.timestamp - previousOracleTimestamp
            : 0;
        bool captureAutoConvertObservation = s.sys.autoConvert.active && !s.sys.autoConvert.paused;
        address[] memory tokens = LibWhitelistedTokens.getWhitelistedWellLpTokens();
        captureAutoConvertObservation =
            captureAutoConvertObservation &&
            tokens.length <= AUTO_CONVERT_MAX_WELLS;
        bool captureFloodObservation = s.sys.season.raining;
        observedDeltaBs = new LibFlood.WellDeltaB[](captureFloodObservation ? tokens.length : 0);
        for (uint256 i; i < tokens.length; ++i) {
            if (captureAutoConvertObservation) {
                LibAutoConvertOracle.prepare(tokens[i]);
            }
            bool hadSnapshot = s.sys.wellOracleSnapshots[tokens[i]].length > 0;
            (int256 wellDeltaB, bool wellValid) = LibWellMinting.captureWithValidity(tokens[i]);
            if (captureAutoConvertObservation) {
                // The base oracle intentionally tolerates a failed paired-asset oracle by
                // recording a zero price. Do not turn that tolerated failure into a Sunrise
                // division-by-zero merely because auto-convert observation capture is active.
                wellValid =
                    wellValid &&
                    hadSnapshot &&
                    s.sys.wellOracleSnapshots[tokens[i]].length > 0;
                _captureConversionOracle(tokens[i], elapsed, wellDeltaB, wellValid);
            }
            if (captureFloodObservation) {
                observedDeltaBs[i] = LibFlood.WellDeltaB(
                    tokens[i],
                    wellValid ? wellDeltaB : int256(0)
                );
            }
            deltaB = deltaB.add(wellDeltaB);
        }
        s.sys.season.timestamp = block.timestamp;
        deltaB = LibMinting.checkForMaxDeltaB(C.GLOBAL_ABSOLUTE_MAX, C.GLOBAL_RATIO_MAX, deltaB);
        // This is the same bounded deltaB passed to Weather and Sun.stepSun.
        // Ordinary supply minting ends the cycle even while a new Well initializes.
        // If a later Sunrise stage fails, the entire transaction rolls this back.
        // Weather returns an empty state when supply is zero, so Sun does not mint.
        cycleComplete = deltaB > 0 && IERC20(s.sys.bean).totalSupply() != 0;
    }

    function _captureConversionOracle(
        address well,
        uint256 elapsed,
        int256 deltaB,
        bool valid
    ) private {
        // A long Chainlink lookback can scan many rounds. Bound this optional
        // extra work and keep gas for invalidation and ordinary Sunrise stages.
        // The later conversion-child guard independently requires its full 10m.
        // Never let a low-gas caller turn a truncated read into a committed skip.
        if (gasleft() < CONVERSION_ORACLE_GAS + CONVERSION_ORACLE_GAS / 63 + ORACLE_RETURN_RESERVE)
            revert AutoConvertInsufficientOracleGas();
        bytes memory input = abi.encodeWithSelector(
            LibAutoConvertOracle.capture.selector,
            well,
            elapsed,
            deltaB,
            valid
        );
        address target = address(LibAutoConvertOracle);
        uint256 allowance = CONVERSION_ORACLE_GAS;
        bool success;
        // No returndata copy: a dependency cannot consume the reserve with a
        // large revert payload. Any failed read explicitly clears the old anchor.
        assembly ("memory-safe") {
            success := delegatecall(allowance, target, add(input, 32), mload(input), 0, 0)
        }
        if (!success) LibAutoConvertOracle.invalidate(well);
    }

    function configurationHash(address well) external view returns (bytes32) {
        return LibAutoConvertConfiguration.configurationHash(well);
    }
}
