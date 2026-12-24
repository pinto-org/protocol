// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {IAutoConvertEvents as Events} from "contracts/interfaces/IAutoConvertEvents.sol";

import {LibAutoConvertEconomicPolicy as EconomicPolicy} from "contracts/libraries/Convert/LibAutoConvertEconomicPolicy.sol";

import {PINTO_MAX_FEE_BPS} from "contracts/interfaces/basin/IPintoFeeSettings.sol";

import {Invariable} from "contracts/beanstalk/Invariable.sol";
import {ReentrancyGuard} from "contracts/beanstalk/ReentrancyGuard.sol";
import {AutoConvertBase} from "contracts/beanstalk/facets/silo/abstract/AutoConvertBase.sol";
import {AutoConvert} from "contracts/beanstalk/storage/System.sol";
import {IAutoConvert} from "contracts/interfaces/IAutoConvert.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {LibDiamond} from "contracts/libraries/LibDiamond.sol";
import {LibAutoConvert} from "contracts/libraries/Convert/LibAutoConvert.sol";
import {LibAutoConvertPools} from "contracts/libraries/Convert/LibAutoConvertPools.sol";
import {LibAutoConvertSchedule} from "contracts/libraries/Convert/LibAutoConvertSchedule.sol";
import {LibAutoConvertWellSafety} from "contracts/libraries/Convert/LibAutoConvertWellSafety.sol";
import {LibAutoConvertPriority} from "contracts/libraries/Convert/LibAutoConvertPriority.sol";
import {LibAutoConvertFlowActivation} from "contracts/libraries/Convert/LibAutoConvertFlowActivation.sol";
import {LibAutoConvertFlowPause} from "contracts/libraries/Convert/LibAutoConvertFlowPause.sol";
import {LibAutoConvertFlowStorage} from "contracts/libraries/Convert/LibAutoConvertFlowStorage.sol";
import {LibWhitelistedTokens} from "contracts/libraries/Silo/LibWhitelistedTokens.sol";
import {AUTO_CONVERT_MAX_WELLS} from "contracts/libraries/Convert/AutoConvertConstants.sol";

/**
 * @title AutoConvertAdminFacet
 * @notice Governance lifecycle for lean-v1 group converts.
 */
contract AutoConvertAdminFacet is AutoConvertBase, Invariable, ReentrancyGuard {
    /// @notice Governance may update all case durations at any time; existing cycles keep their rate.
    function configureAutoConvertDurations(
        uint16[144] calldata durationSeasonsByCase
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        LibAutoConvertSchedule.configureDurations(durationSeasonsByCase);
    }

    /// @notice Minimum crate value (USD, 6 decimals) for Auto Convert; smaller crates never convert.
    /// @dev Changed policy applies atomically at the next ordinary Sunrise, including during
    /// an existing cycle. Failed valuation closes selection until retry. Defaults to $10.
    function configureAutoConvertMinPositionValue(
        uint256 valueUsd
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        LibAutoConvertSchedule.configureMinPositionValue(valueUsd);
    }

    /// @notice Set the outflow-pause allowance multiplier in basis points (30,000 = 3x).
    /// @dev Mutable before/after activation. Does not re-evaluate cached observations:
    /// the new threshold takes effect at the next valid normal flow observation.
    function configureAutoConvertOutflowMultiplier(
        uint32 multiplierBps
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        LibAutoConvertFlowPause.configureMultiplier(multiplierBps);
    }

    function enableAutoConvertFlow(
        LibAutoConvertFlowStorage.PriceAggregation aggregation
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        LibAutoConvertFlowActivation.enable(aggregation);
    }

    /// @notice One adverse-price reset buffer, mutable after activation.
    /// @dev Applies immediately to the active schedule without changing its reference or rate.
    function configureAutoConvertResetPolicy(
        uint16 bufferBps
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        _requireConfiguredAutoConvertCycle();
        LibAutoConvertSchedule.configureResetPolicy(bufferBps);
    }

    /// @notice Subsequent Sunrises paused after adverse resets; zero also clears an active reset pause.
    /// @dev Updates a live ending Season from the last reset Sunrise; expired or cleared pauses stay inactive.
    function configureAutoConvertResetPauseDuration(
        uint32 durationSunrises
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        _requireConfiguredAutoConvertCycle();
        LibAutoConvertSchedule.configureResetPauseDuration(durationSunrises);
    }

    function configureAutoConvert(
        IAutoConvert.ConfigInput calldata config
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        AutoConvert storage e = s.sys.autoConvert;
        if (e.active) revert AutoConvertAlreadyActive();
        _validateConfig(config);
        LibAutoConvertPools.requireFloodCatchupFits();

        LibAutoConvertSchedule.initializeDurations();
        e.configured = true;
        e.active = false;
        e.paused = false;
        e.autoConvertCycleId += 1;
        e.configVersion += 1;
        e.activationSeason = 0;
        e.lastUsedObservationSeason = 0;
        e.totalBdvConverted = 0;

        address[] memory soppableWells = LibWhitelistedTokens.getCurrentlySoppableWellLpTokens();
        for (uint256 i; i < config.wells.length; ++i) {
            address well = config.wells[i];
            if (!_contains(soppableWells, well)) revert AutoConvertInvalidWell(well);
            if (
                address(IPintoFeeWell(well).pintoToken()) != s.sys.bean ||
                IPintoFeeWell(well).pintoProtocol() != address(this) ||
                IPintoFeeWell(well).swapFeeBps() > PINTO_MAX_FEE_BPS ||
                IPintoFeeWell(well).swapFeeBps() < EconomicPolicy.minimumFeeBps()
            ) revert AutoConvertInvalidWell(well);
            for (uint256 j; j < i; ++j) {
                if (config.wells[j] == well) revert AutoConvertInvalidWell(well);
            }
            LibAutoConvertWellSafety.validateCurve(well);
            e.configuredWellVersion[well] = e.configVersion;
            e.wellConfigurationHash[well] = LibAutoConvert.configurationHash(well);
            LibAutoConvertSchedule.clearPositionFloor(well);
            e.minLpPerExecution[well] = config.minLpPerWell[i];
            e.maxLpPerExecution[well] = config.maxLpPerWell[i];
            delete e.wellObservations[well];
            _emitWellPolicy(e, well);
        }

        emit AutoConvertConfigured(
            e.autoConvertCycleId,
            e.configVersion,
            LibAutoConvertPools.get()
        );
        emit Events.AutoConvertParameters(e.autoConvertCycleId, e.configVersion);
    }

    /// @notice Retired split admission API. Use whitelistTokenWithAutoConvertPolicy instead.
    function configureAutoConvertWell(address, uint256, uint256) external payable {
        LibDiamond.enforceIsOwnerOrContract();
        revert AutoConvertInvalidConfig();
    }

    function _emitWellPolicy(AutoConvert storage e, address well) private {
        emit Events.AutoConvertWellPolicy(
            e.autoConvertCycleId,
            e.configVersion,
            well,
            e.minLpPerExecution[well],
            e.maxLpPerExecution[well],
            e.wellConfigurationHash[well]
        );
        emit Events.AutoConvertFeePolicyBound(
            well,
            address(IPintoFeeWell(well).feeSettings()),
            IPintoFeeWell(well).swapFeeBps(),
            IPintoFeeWell(well).feeSettings().versionForWell(well)
        );
    }

    function activateAutoConvert()
        external
        payable
        fundsSafu
        noNetFlow
        noSupplyChange
        nonReentrant
    {
        LibDiamond.enforceIsOwnerOrContract();
        AutoConvert storage e = s.sys.autoConvert;
        if (!e.configured) revert AutoConvertNotConfigured();
        if (e.active || e.activationSeason != 0) revert AutoConvertAlreadyActive();
        LibAutoConvertPriority.requireComplete();

        _activate(e, s.sys.season.current);
    }

    /// @notice Configure reset settings before or after activation under one invariant boundary.
    /// @dev Same validation/events as the individual setters. Batching avoids repeated global
    /// balance scans so the full release fits through the governance Safe in one transaction.
    function configureAutoConvertResetSettings(
        uint16 bufferBps,
        uint32 durationSunrises
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        _requireConfiguredAutoConvertCycle();
        LibAutoConvertSchedule.configureResetPolicy(bufferBps);
        LibAutoConvertSchedule.configureResetPauseDuration(durationSunrises);
    }

    function _requireConfiguredAutoConvertCycle() private view {
        if (!s.sys.autoConvert.configured) revert AutoConvertNotConfigured();
    }

    function setAutoConvertPaused(
        bool paused
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        AutoConvert storage e = s.sys.autoConvert;
        if (!e.active) revert AutoConvertNotActive();
        if (e.paused == paused) return;

        e.paused = paused;
        if (!paused) {
            LibAutoConvertPools.invalidate();
        }
        emit AutoConvertPauseChanged(e.autoConvertCycleId, paused);
    }

    function endAutoConvert() external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        _end(s.sys.autoConvert);
    }

    function _validateConfig(IAutoConvert.ConfigInput calldata config) internal view {
        if (
            config.wells.length == 0 ||
            config.wells.length > AUTO_CONVERT_MAX_WELLS ||
            config.wells.length != LibAutoConvertPools.get().length ||
            config.minLpPerWell.length != config.wells.length ||
            config.maxLpPerWell.length != config.wells.length
        ) revert AutoConvertInvalidConfig();
        for (uint256 i; i < config.maxLpPerWell.length; ++i) {
            if (
                config.minLpPerWell[i] == 0 ||
                config.minLpPerWell[i] > config.maxLpPerWell[i] ||
                config.maxLpPerWell[i] > type(uint128).max
            ) {
                revert AutoConvertInvalidConfig();
            }
        }
    }
}
