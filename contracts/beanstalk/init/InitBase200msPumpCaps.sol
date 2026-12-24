/*
 SPDX-License-Identifier: MIT
*/

pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AppStorage} from "contracts/libraries/LibAppStorage.sol";
import {AutoConvert} from "contracts/beanstalk/storage/System.sol";
import {IAquifer} from "contracts/interfaces/basin/IAquifer.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {IWellUpgradeable} from "contracts/interfaces/basin/IWellUpgradeable.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {ICappedReservesPump} from "contracts/interfaces/basin/pumps/ICappedReservesPump.sol";
import {ICumulativePump} from "contracts/interfaces/basin/pumps/ICumulativePump.sol";
import {IAutoConvertEvents as Events} from "contracts/interfaces/IAutoConvertEvents.sol";
import {LibAutoConvertPools} from "contracts/libraries/Convert/LibAutoConvertPools.sol";
import {LibWellDeployer} from "contracts/libraries/Basin/LibWellDeployer.sol";

interface ILastCumulativePump {
    function readLastCumulativeReserves(
        address well,
        bytes memory data
    ) external view returns (bytes16[] memory);
}

interface IAutoConvertConfigurationHashes {
    function getAutoConvertConfigurationHashes(
        address well
    ) external view returns (bytes32 configuredHash, bytes32 currentHash);
}

/**
 * @title InitBase200msPumpCaps
 * @notice Upgrades whitelisted Wells' MultiFlowPump `pump.data` from `capInterval = 2` (25% per 2s)
 * to `capInterval = 1` with the exact pre-Denim equivalent per-second caps (`floor(sqrt(1.25) - 1)`
 * for rate & LP supply increase, `floor(1 - sqrt(0.75))` for LP supply decrease).
 *
 * Background:
 * Base's Denim upgrade changed canonical block time from 2 seconds to 200ms (5 blocks per second
 * sharing the same integer `block.timestamp`). In Basin's `MultiFlowPump`,
 * `calcCapExponent(deltaTimestamp, capInterval) = (deltaTimestamp - 1) / capInterval + 1`.
 * With `capInterval = 2` and 1-second timestamp increments, `calcCapExponent(1, 2) = 1`, allowing
 * capped reserves to compound +25% every 1 second instead of every 2 seconds (2x faster).
 *
 * Setting `capInterval = 1` and taking the square root of the 2-second cap factors restores the exact
 * pre-Denim compounding curve (`1.25^(t/2)` upside, `0.75^(t/2)` LP supply downside) for every
 * integer `deltaTimestamp`, without replacing `pump.target` or resetting existing Pump storage
 * (EMA reserves, cumulative reserves, and active-season `wellOracleSnapshots` remain continuous).
 *
 * Composes with `InitPintoPumpRepoint` in either execution order because each Well's
 * existing `pumps[0].target` and `alpha` are preserved verbatim.
 *
 * @dev Delegatecalled by the Diamond through `diamondCut`. Reverts unless every supplied Well is
 * whitelisted, currently encodes the legacy `capInterval = 2` / 25% parameters, and (when Auto
 * Convert is configured) has an up-to-date Auto Convert fingerprint before the upgrade.
 */
contract InitBase200msPumpCaps {
    struct CapReservesParameters {
        bytes16[][] maxRateChanges;
        bytes16 maxLpSupplyIncrease;
        bytes16 maxLpSupplyDecrease;
    }

    uint256 internal constant OLD_CAP_INTERVAL = 2;
    /// @dev 0.25 in IEEE-754 binary128 (quadruple precision).
    bytes16 internal constant OLD_CAP_25_PCT = 0x3ffd0000000000000000000000000000;

    uint256 public constant NEW_CAP_INTERVAL = 1;
    /// @dev floor(sqrt(1.25) - 1) ≈ 0.1180339887498948482045868343656381 in IEEE-754 binary128.
    /// Rounded down so `(1 + r)^2 <= 1.25` (never looser than the pre-Denim 2-second cap).
    bytes16 public constant NEW_MAX_RATE_CHANGE = 0x3ffbe3779b97f4a7c15f39cc0605cedc;
    /// @dev floor(sqrt(1.25) - 1) ≈ 0.1180339887498948482045868343656381 in IEEE-754 binary128.
    bytes16 public constant NEW_MAX_LP_SUPPLY_INCREASE = 0x3ffbe3779b97f4a7c15f39cc0605cedc;
    /// @dev floor(1 - sqrt(0.75)) ≈ 0.1339745962155613532362768292470638 in IEEE-754 binary128.
    /// Rounded down so `(1 - d)^2 >= 0.75` (never looser than the pre-Denim 2-second cap).
    bytes16 public constant NEW_MAX_LP_SUPPLY_DECREASE = 0x3ffc126145e9ecd563136a2f4a3e1d1f;

    bytes32 internal constant SALT_DOMAIN = bytes32("base-200ms-pump-caps");

    AppStorage internal s;

    event WellPumpCapsUpdated(
        address indexed well,
        address implementation,
        address pump,
        uint256 capInterval
    );

    /**
     * @notice Upgrades each specified whitelisted Well's `pump.data` to 1-second equivalent caps.
     * @param wells The whitelisted Well proxy addresses to upgrade.
     */
    function init(address[] calldata wells) external {
        uint256 len = wells.length;
        require(len > 0, "InitBase200msPumpCaps: empty wells");

        bool autoConvertConfigured = s.sys.autoConvert.configured;
        address[] memory upgradedImplementations = new address[](len);
        address[] memory pumpTargets = new address[](len);

        // Pre-validate all Wells before mutating any state.
        for (uint256 i; i < len; ++i) {
            address well = wells[i];
            // LibAutoConvertPools.contains checks the Silo whitelisted-Well list.
            require(
                LibAutoConvertPools.contains(well),
                "InitBase200msPumpCaps: not whitelisted well"
            );
            for (uint256 j; j < i; ++j) {
                require(wells[j] != well, "InitBase200msPumpCaps: duplicate well");
            }
            if (autoConvertConfigured) {
                (bytes32 configuredHash, bytes32 currentHash) = IAutoConvertConfigurationHashes(
                    address(this)
                ).getAutoConvertConfigurationHashes(well);
                require(
                    configuredHash == currentHash,
                    "InitBase200msPumpCaps: Auto Convert fingerprint already stale"
                );
            }
        }

        for (uint256 i; i < len; ++i) {
            (upgradedImplementations[i], pumpTargets[i]) = _upgradeWellPumpData(wells[i]);
        }

        if (autoConvertConfigured) {
            // Bump configVersion once and clear stale observations computed under the old caps.
            LibAutoConvertPools.invalidate();
            AutoConvert storage e = s.sys.autoConvert;
            for (uint256 i; i < len; ++i) {
                address well = wells[i];
                (, bytes32 currentHash) = IAutoConvertConfigurationHashes(address(this))
                    .getAutoConvertConfigurationHashes(well);
                e.wellConfigurationHash[well] = currentHash;
                emit Events.AutoConvertWellPolicy(
                    e.autoConvertCycleId,
                    e.configVersion,
                    well,
                    e.minLpPerExecution[well],
                    e.maxLpPerExecution[well],
                    currentHash
                );
            }
        }

        for (uint256 i; i < len; ++i) {
            emit WellPumpCapsUpdated(
                wells[i],
                upgradedImplementations[i],
                pumpTargets[i],
                NEW_CAP_INTERVAL
            );
        }
    }

    /**
     * @notice Encodes the 200ms-safe MultiFlowPump `pump.data` for a 2-token Well preserving `alpha`.
     */
    function encodeUpdatedPumpData(bytes16 alpha) public pure returns (bytes memory) {
        bytes16[][] memory maxRateChanges = new bytes16[][](2);
        maxRateChanges[0] = new bytes16[](2);
        maxRateChanges[1] = new bytes16[](2);
        maxRateChanges[0][1] = NEW_MAX_RATE_CHANGE;
        maxRateChanges[1][0] = NEW_MAX_RATE_CHANGE;

        CapReservesParameters memory crp = CapReservesParameters({
            maxRateChanges: maxRateChanges,
            maxLpSupplyIncrease: NEW_MAX_LP_SUPPLY_INCREASE,
            maxLpSupplyDecrease: NEW_MAX_LP_SUPPLY_DECREASE
        });
        return abi.encode(alpha, NEW_CAP_INTERVAL, crp);
    }

    struct UpgradeSnapshot {
        address aquifer;
        address base;
        IERC20[] tokens;
        Call wellFunction;
        address pumpTarget;
        bytes newPumpData;
        bytes32 feesBefore;
        bytes32 expectedCumulativeHash;
    }

    function _upgradeWellPumpData(
        address well
    ) internal returns (address implementation, address pumpTarget) {
        UpgradeSnapshot memory snap;
        snap.wellFunction = IWell(well).wellFunction();
        Call[] memory pumps = IWell(well).pumps();
        require(
            pumps.length == 1 && pumps[0].target != address(0),
            "InitBase200msPumpCaps: unexpected pumps"
        );
        pumpTarget = pumps[0].target;
        snap.pumpTarget = pumpTarget;

        bytes memory oldPumpData = pumps[0].data;
        snap.newPumpData = encodeUpdatedPumpData(_decodeAndValidateLegacyAlpha(oldPumpData));
        pumps[0].data = snap.newPumpData;

        snap.tokens = IWell(well).tokens();
        require(snap.tokens.length == 2, "InitBase200msPumpCaps: expected 2-token well");
        snap.aquifer = IWell(well).aquifer();
        snap.base = IAquifer(snap.aquifer).wellImplementation(
            IPintoFeeWell(well).pintoWellImplementation()
        );
        require(snap.base != address(0), "InitBase200msPumpCaps: missing base implementation");
        snap.feesBefore = _feeConfiguration(well);

        // Checkpoint any pending interval under the legacy pump.data before upgrading, and verify
        // the Pump actually persisted the update (Well._updatePumps swallows Pump reverts).
        snap.expectedCumulativeHash = _checkpointLegacyPump(well, pumpTarget, oldPumpData);

        implementation = _boreAndUpgrade(
            well,
            snap.aquifer,
            snap.base,
            snap.tokens,
            snap.wellFunction,
            pumps
        );

        _verifyUpgradedWell(well, snap);
    }

    function _checkpointLegacyPump(
        address well,
        address pumpTarget,
        bytes memory oldPumpData
    ) internal returns (bytes32 expectedCumulativeHash) {
        expectedCumulativeHash = keccak256(
            ICumulativePump(pumpTarget).readCumulativeReserves(well, oldPumpData)
        );
        IWell(well).sync(address(this), 0);
        bytes32 persistedCumulativeHash = keccak256(
            abi.encode(
                ILastCumulativePump(pumpTarget).readLastCumulativeReserves(well, oldPumpData)
            )
        );
        require(
            persistedCumulativeHash == expectedCumulativeHash,
            "InitBase200msPumpCaps: pump checkpoint failed"
        );
    }

    function _decodeAndValidateLegacyAlpha(
        bytes memory data
    ) internal pure returns (bytes16 alpha) {
        uint256 oldCapInterval;
        CapReservesParameters memory oldCrp;
        (alpha, oldCapInterval, oldCrp) = abi.decode(
            data,
            (bytes16, uint256, CapReservesParameters)
        );
        require(
            oldCapInterval == OLD_CAP_INTERVAL &&
                oldCrp.maxLpSupplyIncrease == OLD_CAP_25_PCT &&
                oldCrp.maxLpSupplyDecrease == OLD_CAP_25_PCT &&
                oldCrp.maxRateChanges.length == 2 &&
                oldCrp.maxRateChanges[0].length == 2 &&
                oldCrp.maxRateChanges[1].length == 2 &&
                oldCrp.maxRateChanges[0][0] == bytes16(0) &&
                oldCrp.maxRateChanges[1][1] == bytes16(0) &&
                oldCrp.maxRateChanges[0][1] == OLD_CAP_25_PCT &&
                oldCrp.maxRateChanges[1][0] == OLD_CAP_25_PCT,
            "InitBase200msPumpCaps: unexpected pump data"
        );
    }

    function _boreAndUpgrade(
        address well,
        address aquifer,
        address base,
        IERC20[] memory tokens,
        Call memory wellFunction,
        Call[] memory pumps
    ) internal returns (address implementation) {
        (bytes memory immutableData, bytes memory initData) = LibWellDeployer
            .encodeUpgradeableWellDeploymentData(aquifer, tokens, wellFunction, pumps);
        implementation = IAquifer(aquifer).boreWell(
            base,
            immutableData,
            initData,
            keccak256(abi.encode(SALT_DOMAIN, well))
        );
        IWellUpgradeable(well).upgradeTo(implementation);
    }

    function _verifyUpgradedWell(address well, UpgradeSnapshot memory snap) internal view {
        Call[] memory newPumps = IWell(well).pumps();
        require(
            newPumps.length == 1 &&
                newPumps[0].target == snap.pumpTarget &&
                keccak256(newPumps[0].data) == keccak256(snap.newPumpData),
            "InitBase200msPumpCaps: pump mismatch"
        );
        require(
            keccak256(abi.encode(IWell(well).wellFunction())) ==
                keccak256(abi.encode(snap.wellFunction)) &&
                keccak256(abi.encode(IWell(well).tokens())) == keccak256(abi.encode(snap.tokens)) &&
                IWell(well).aquifer() == snap.aquifer &&
                IAquifer(snap.aquifer).wellImplementation(
                    IPintoFeeWell(well).pintoWellImplementation()
                ) ==
                snap.base &&
                _feeConfiguration(well) == snap.feesBefore,
            "InitBase200msPumpCaps: well mismatch"
        );

        // Confirm the existing Pump decodes the updated `pump.data` cleanly against live storage
        // and preserves the checkpointed cumulative reserves. Because `_checkpointLegacyPump`
        // just ran `sync()`, `deltaTimestamp == 0` here: these reads verify ABI decoding and
        // stored-state continuity across the cut, while multi-second cap math is verified off-chain.
        uint256[] memory capped = ICappedReservesPump(snap.pumpTarget).readCappedReserves(
            well,
            snap.newPumpData
        );
        require(
            capped.length == 2 && capped[0] > 0 && capped[1] > 0,
            "InitBase200msPumpCaps: pump read failed"
        );
        require(
            keccak256(
                ICumulativePump(snap.pumpTarget).readCumulativeReserves(well, snap.newPumpData)
            ) == snap.expectedCumulativeHash,
            "InitBase200msPumpCaps: cumulative continuity mismatch"
        );
    }

    function _feeConfiguration(address well) internal view returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    IPintoFeeWell(well).pintoProtocol(),
                    IPintoFeeWell(well).feeSettings(),
                    IPintoFeeWell(well).swapFeeBps()
                )
            );
    }
}
