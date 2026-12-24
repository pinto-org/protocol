// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {IAutoConvertEvents as Events} from "contracts/interfaces/IAutoConvertEvents.sol";

import {LibAppStorage, AppStorage} from "contracts/libraries/LibAppStorage.sol";
import {AutoConvert} from "contracts/beanstalk/storage/System.sol";
import {LibWhitelistedTokens} from "contracts/libraries/Silo/LibWhitelistedTokens.sol";
import {LibAutoConvertSchedule} from "contracts/libraries/Convert/LibAutoConvertSchedule.sol";
import {AUTO_CONVERT_MAX_WELLS, AUTO_CONVERT_AUTOMATIC_POSITION_UNITS, AUTO_CONVERT_FLOOD_ADMISSION_UNITS, AUTO_CONVERT_CATCHUP_UNITS_PER_SOPPABLE_WELL} from "contracts/libraries/Convert/AutoConvertConstants.sol";

import {LibAutoConvertFlowActivation} from "./LibAutoConvertFlowActivation.sol";
import {ICumulativePump} from "contracts/interfaces/basin/pumps/ICumulativePump.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {LibAutoConvertAdmission as Admission} from "./LibAutoConvertAdmission.sol";
import {LibAutoConvertOracle} from "./LibAutoConvertOracle.sol";
import {LibAutoConvertWellSafety} from "./LibAutoConvertWellSafety.sol";
import {LibAutoConvertConfiguration} from "./LibAutoConvertConfiguration.sol";
import {LibAutoConvertEconomicPolicy as EconomicPolicy} from "./LibAutoConvertEconomicPolicy.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {PINTO_MAX_FEE_BPS} from "contracts/interfaces/basin/IPintoFeeSettings.sol";

/// @notice Auto Convert membership and order come only from the live Well whitelist.
library LibAutoConvertPools {
    event AutoConvertWhitelistChanged(address indexed well, uint32 configVersion);

    error AutoConvertFloodCatchupBudgetExceeded(uint256 wells, uint256 soppableHistory);

    function get() internal view returns (address[] memory) {
        return LibWhitelistedTokens.getWhitelistedWellLpTokens();
    }

    function contains(address well) internal view returns (bool) {
        AppStorage storage a = LibAppStorage.diamondStorage();
        // Deposit hooks call this frequently, including for Pinto. Do not allocate
        // and copy the whole Well basket for a single-token membership check.
        for (uint256 i; i < a.sys.silo.whitelistStatuses.length; ++i) {
            if (a.sys.silo.whitelistStatuses[i].token == well)
                return a.sys.silo.whitelistStatuses[i].isWhitelistedWell;
        }
        return false;
    }

    /// @dev Low-level status changes must not publish a partially configured admission.
    function whitelistChanged(address well) external {
        AppStorage storage a = LibAppStorage.diamondStorage();
        if (!a.sys.autoConvert.configured) return;
        Admission.State storage admission = Admission.state();
        if (admission.mutationWell == well) return;
        if (contains(well)) revert Admission.AutoConvertAdmissionRequired();
        LibAutoConvertFlowActivation.membershipChanging(well);
        _refreshMembership(well);
    }

    function beginAdmission(address well, uint256 minLp, uint256 maxLp) internal {
        Admission.State storage admission = Admission.state();
        if (
            admission.mutationWell != address(0) ||
            well == address(0) ||
            minLp == 0 ||
            minLp > maxLp ||
            maxLp > type(uint128).max
        ) revert Admission.AutoConvertAdmissionInvalid();
        LibAutoConvertFlowActivation.membershipChanging(address(0));
        admission.mutationWell = well;
        admission.minLp = minLp;
        admission.maxLp = maxLp;
        admission.adding = true;
    }

    /// @dev Called after the normal whitelist has installed its oracle and asset settings.
    function finishAdmission(address well) external {
        AppStorage storage a = LibAppStorage.diamondStorage();
        AutoConvert storage e = a.sys.autoConvert;
        Admission.State storage admission = Admission.state();
        if (admission.mutationWell != well || !admission.adding || !e.configured || !contains(well))
            revert Admission.AutoConvertAdmissionRequired();
        if (
            !LibWhitelistedTokens.getWhitelistedStatus(well).isSoppable ||
            address(IPintoFeeWell(well).pintoToken()) != a.sys.bean ||
            IPintoFeeWell(well).pintoProtocol() != address(this) ||
            IPintoFeeWell(well).swapFeeBps() > PINTO_MAX_FEE_BPS ||
            IPintoFeeWell(well).swapFeeBps() < EconomicPolicy.minimumFeeBps()
        ) revert Admission.AutoConvertAdmissionInvalid();
        LibAutoConvertWellSafety.validateCurve(well);
        Admission.ema(well);
        Call memory pump = IWell(well).pumps()[0];
        if (ICumulativePump(pump.target).readCumulativeReserves(well, pump.data).length == 0)
            revert Admission.AutoConvertAdmissionInvalid();
        (uint256 meterVersion, , ) = IPintoFeeWell(well).tradingFlow();
        if (meterVersion != 1) revert Admission.AutoConvertAdmissionInvalid();
        e.minLpPerExecution[well] = admission.minLp;
        e.maxLpPerExecution[well] = admission.maxLp;
        e.wellConfigurationHash[well] = LibAutoConvertConfiguration.configurationHash(well);
        e.configuredWellVersion[well] = e.configVersion;
        admission.wells[well] = Admission.Entry(
            e.autoConvertCycleId,
            uint40(block.timestamp),
            true
        );
        // First post-admission Sunrise opens the ordinary oracle baseline. Never pretend
        // that a newly seeded mid-Season snapshot covers the global Season interval.
        delete a.sys.wellOracleSnapshots[well];
        delete e.wellObservations[well];
        LibAutoConvertOracle.clearHistory(well);
        LibAutoConvertSchedule.clearPositionFloor(well);
        delete admission.mutationWell;
        delete admission.minLp;
        delete admission.maxLp;
        delete admission.adding;
        _refreshMembership(well);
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

    function beginRemoval(address well) internal {
        if (!LibAppStorage.diamondStorage().sys.autoConvert.configured || !contains(well)) return;
        Admission.State storage admission = Admission.state();
        if (admission.mutationWell != address(0)) revert Admission.AutoConvertAdmissionInvalid();
        LibAutoConvertFlowActivation.membershipChanging(well);
        admission.mutationWell = well;
    }

    function finishRemoval(address well) external {
        if (!LibAppStorage.diamondStorage().sys.autoConvert.configured) return;
        Admission.State storage admission = Admission.state();
        if (admission.mutationWell == address(0)) return;
        if (admission.mutationWell != well || admission.adding)
            revert Admission.AutoConvertAdmissionInvalid();
        delete admission.mutationWell;
        _refreshMembership(well);
    }

    function _refreshMembership(address changed) private {
        AppStorage storage a = LibAppStorage.diamondStorage();
        AutoConvert storage e = a.sys.autoConvert;
        requireFloodCatchupFits();
        address[] memory wells = get();
        if (wells.length > AUTO_CONVERT_MAX_WELLS) revert Admission.AutoConvertAdmissionInvalid();
        uint32 previous = e.configVersion++;
        emit Events.AutoConvertConfigurationVersion(e.autoConvertCycleId, e.configVersion);
        for (uint256 i; i < wells.length; ++i) {
            address well = wells[i];
            if (e.configuredWellVersion[well] == previous)
                e.configuredWellVersion[well] = e.configVersion;
            if (e.wellObservations[well].configVersion == previous)
                e.wellObservations[well].configVersion = e.configVersion;
            LibAutoConvertOracle.rebaseHistory(well, previous, e.configVersion);
            // Surviving Wells keep their in-flight traversal and floor. Their latest
            // basket quote is published when their own next maintenance pass starts.
        }
        if (!contains(changed)) {
            delete e.configuredWellVersion[changed];
            delete e.wellObservations[changed];
            delete Admission.state().wells[changed];
            LibAutoConvertOracle.clearHistory(changed);
            LibAutoConvertSchedule.clearPositionFloor(changed);
        }
        LibAutoConvertSchedule.refreshMembershipFloors(contains(changed));
        LibAutoConvertFlowActivation.membershipChanged(previous);
        emit AutoConvertWhitelistChanged(changed, e.configVersion);
    }

    /// @dev Automatic selection must fit every positive leg's first position in one window.
    /// Worst case: each leg's head has a distinct owner who owes Flood/rain catch-up, which
    /// costs units for every Soppable Well, current or former. Without this, that basket
    /// defers every hour until someone mows a head owner. Sunrise may fund a smaller window.
    function requireFloodCatchupFits() internal view {
        uint256 wells = get().length;
        uint256 history = LibWhitelistedTokens.getSoppableWellLpTokens().length;
        if (
            wells *
                (AUTO_CONVERT_AUTOMATIC_POSITION_UNITS +
                    history *
                    AUTO_CONVERT_CATCHUP_UNITS_PER_SOPPABLE_WELL) >
            AUTO_CONVERT_FLOOD_ADMISSION_UNITS
        ) revert AutoConvertFloodCatchupBudgetExceeded(wells, history);
    }

    /// @dev Per-Well versions attest configured limits/fingerprints, not pool membership.
    function invalidate() internal {
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        uint32 previous = e.configVersion++;
        emit Events.AutoConvertConfigurationVersion(e.autoConvertCycleId, e.configVersion);
        address[] memory wells = get();
        for (uint256 i; i < wells.length; ++i) {
            if (e.configuredWellVersion[wells[i]] == previous)
                e.configuredWellVersion[wells[i]] = e.configVersion;
            delete e.wellObservations[wells[i]];
        }
    }
}
