// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibAppStorage, AppStorage} from "contracts/libraries/LibAppStorage.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {LibAutoConvertConfiguration as Configuration} from "./LibAutoConvertConfiguration.sol";
import {LibAutoConvertFlowStorage as Store} from "./LibAutoConvertFlowStorage.sol";
import {LibAutoConvertFlowWindow as Window} from "./LibAutoConvertFlowWindow.sol";
import {LibAutoConvertFlowPause as Pause} from "./LibAutoConvertFlowPause.sol";

/// @dev Attest only the explicit membership operation, never unrelated configuration changes.
library LibAutoConvertFlowMembership {
    bytes32 private constant SLOT = keccak256("pinto.auto.convert.flow.membership.v1");
    struct Removed {
        uint40 opening;
        int256 cumulative;
        uint256 invalidity;
    }
    struct State {
        mapping(address => Removed) removed;
        bool pending;
        bool valid;
        uint32 version;
        bool preserveMeasurement;
        // Appended: Well being removed by the in-flight whitelist mutation.
        address pendingRemoved;
    }
    function state() internal pure returns (State storage s) {
        bytes32 slot = SLOT;
        assembly {
            s.slot := slot
        }
    }

    function changing(address removedWell) internal {
        Store.State storage flow = Store.state();
        if (!flow.enabled) return;
        State storage s = state();
        s.pending = true;
        s.pendingRemoved = removedWell;
        s.version = LibAppStorage.diamondStorage().sys.autoConvert.configVersion;
        s.valid = flow.opening.valid && flow.opening.configVersion == s.version;

        // Always compare persisted meter generations across currently whitelisted Wells,
        // even when `flow.opening.valid` is false (failed prior opening valuation).
        bool invalidated;
        AppStorage storage a = LibAppStorage.diamondStorage();
        uint256 len = a.sys.silo.whitelistStatuses.length;
        for (uint256 i; i < len; ++i) {
            if (!a.sys.silo.whitelistStatuses[i].isWhitelistedWell) continue;
            address well = a.sys.silo.whitelistStatuses[i].token;
            if (
                well.code.length == 0 ||
                (flow.opening.valid && s.removed[well].opening == flow.opening.timestamp)
            ) continue;
            try IPintoFeeWell(well).tradingFlow() returns (
                uint256 version,
                int256,
                uint256 invalidity
            ) {
                if (version == 1 && Store.observeInvalidity(well, invalidity, true)) {
                    invalidated = true;
                }
            } catch {}
        }
        // On low-level removal (`whitelistChanged`), `removedWell` is already dewhitelisted
        // before `changing()` runs. Check its live meter before `changed()` clears tracking.
        if (
            removedWell != address(0) &&
            removedWell.code.length != 0 &&
            !(flow.opening.valid && s.removed[removedWell].opening == flow.opening.timestamp)
        ) {
            try IPintoFeeWell(removedWell).tradingFlow() returns (
                uint256 version,
                int256,
                uint256 invalidity
            ) {
                if (version == 1 && Store.observeInvalidity(removedWell, invalidity, true)) {
                    invalidated = true;
                }
            } catch {}
        }
        if (invalidated) {
            Window.resetAndEmit();
            Pause.pauseOnInvalidation();
            s.valid = false;
        }

        for (uint256 i; s.valid && i < flow.opening.wells.length; ++i) {
            Store.WellReference storage w = flow.opening.wells[i];
            // A Well removed earlier in this same interval is already frozen.
            if (s.removed[w.well].opening == flow.opening.timestamp) continue;
            if (Configuration.configurationHash(w.well) != w.configuration) {
                s.valid = false;
                break;
            }
            (uint256 version, int256 cumulative, uint256 invalidity) = IPintoFeeWell(w.well)
                .tradingFlow();
            bool persistedChanged = version == 1 &&
                Store.observeInvalidity(w.well, invalidity, true);
            if (version != 1 || invalidity != w.invalidity || persistedChanged) {
                if (version == 1 && (invalidity != w.invalidity || persistedChanged)) {
                    Window.resetAndEmit();
                    Pause.pauseOnInvalidation();
                }
                s.valid = false;
                break;
            }
            if (w.well == removedWell)
                s.removed[w.well] = Removed(flow.opening.timestamp, cumulative, invalidity);
        }
    }

    function changed(uint32 previous) internal {
        Store.State storage flow = Store.state();
        if (!flow.enabled) return;
        State storage s = state();
        if (s.pendingRemoved != address(0)) {
            Store.clearTrackedInvalidity(s.pendingRemoved);
            delete s.pendingRemoved;
        }
        // Seed persisted meter tracking for any newly admitted whitelisted Well.
        AppStorage storage a = LibAppStorage.diamondStorage();
        Store.MeterState storage meters = Store.meterState();
        uint256 len = a.sys.silo.whitelistStatuses.length;
        for (uint256 i; i < len; ++i) {
            if (!a.sys.silo.whitelistStatuses[i].isWhitelistedWell) continue;
            address well = a.sys.silo.whitelistStatuses[i].token;
            if (meters.lastInvalidityPlusOne[well] != 0 || well.code.length == 0) continue;
            try IPintoFeeWell(well).tradingFlow() returns (
                uint256 meterVersion,
                int256,
                uint256 invalidity
            ) {
                if (meterVersion == 1) Store.observeInvalidity(well, invalidity);
            } catch {}
        }
        uint32 version = a.sys.autoConvert.configVersion;
        bool valid = s.pending &&
            s.valid &&
            s.version == previous &&
            flow.opening.configVersion == previous &&
            uint256(version) == uint256(previous) + 1;
        // The pre-mutation attestation must still describe every survivor afterwards.
        for (uint256 i; valid && i < flow.opening.wells.length; ++i) {
            Store.WellReference storage w = flow.opening.wells[i];
            if (
                s.removed[w.well].opening != flow.opening.timestamp &&
                Configuration.configurationHash(w.well) != w.configuration
            ) valid = false;
        }
        if (valid) {
            Window.rebaseMembership(previous, version);
            flow.opening.configVersion = version;
            s.preserveMeasurement = true;
        } else {
            s.preserveMeasurement = false;
            flow.opening.valid = false;
            Window.resetAndEmit();
        }
        delete s.pending;
        delete s.valid;
    }
}
