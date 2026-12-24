// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {LibAutoConvertAdmission as Admission} from "./LibAutoConvertAdmission.sol";
import {IAutoConvertEvents as Events} from "contracts/interfaces/IAutoConvertEvents.sol";

import {LibAutoConvertSchedule} from "./LibAutoConvertSchedule.sol";
import {LibAutoConvertPools} from "contracts/libraries/Convert/LibAutoConvertPools.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AutoConvert} from "contracts/beanstalk/storage/System.sol";
import {IAutoConvert} from "contracts/interfaces/IAutoConvert.sol";
import {IWell} from "contracts/interfaces/basin/IWell.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {LibAutoConvertPosition} from "contracts/libraries/Convert/LibAutoConvertPosition.sol";
import {LibAutoConvertPriority} from "contracts/libraries/Convert/LibAutoConvertPriority.sol";
import {LibAutoConvertFlowStorage} from "contracts/libraries/Convert/LibAutoConvertFlowStorage.sol";
import {LibAutoConvertWellSafety} from "contracts/libraries/Convert/LibAutoConvertWellSafety.sol";
import {LibSiloRedemption} from "contracts/libraries/Silo/LibSiloRedemption.sol";
import {AUTO_CONVERT_MAX_WELLS, AUTO_CONVERT_MAX_POSITIONS, AUTO_CONVERT_MAX_AUTOMATIC_POSITIONS, AUTO_CONVERT_MAX_POSITIONS_PER_WELL} from "contracts/libraries/Convert/AutoConvertConstants.sol";

/**
 * @notice Linked execution library used to keep the Diamond facet below EIP-170's size limit.
 * @dev Every configured Well must be validated, in configured order. Each needed Well gets one aggregate
 * liquidity removal, while observation cadence is shared by the
 * atomic batch. External library calls use DELEGATECALL, so all operations remain in the Diamond.
 */
library LibAutoConvertExecution {
    error AutoConvertNotActive();
    error AutoConvertInitialFlowNotReady();
    error AutoConvertOutflowPaused(uint40 observationTimestamp);
    error AutoConvertPaused();
    error AutoConvertProtocolPaused();
    error AutoConvertObservationInvalid();
    error AutoConvertObservationUsed();
    error AutoConvertInvalidPositions();
    error AutoConvertInvalidPlanLength(uint256 expected, uint256 actual);
    error AutoConvertAssetDeltaMismatch(address well);
    error AutoConvertUnprovenInventoryLimit();

    struct WellExecution {
        address well;
        uint256 lpAmount;
        uint256 bdv;
        uint256 beanAmount;
        LibAutoConvertPosition.Settlement[] settlements;
    }

    struct Batch {
        WellExecution[] executions;
        LibAutoConvertWellSafety.Plan[] plans;
        uint32 observationSeason;
        uint256 cursor;
        uint256 totalBdv;
        bool inventoryLimited;
        uint256 targetPriceWad;
        uint256 marketTargetWad;
        uint8 mode;
    }

    struct PoolState {
        uint256 beanReserve;
        uint256 pairedReserve;
        uint256 supply;
    }

    struct SelectionBounds {
        // Only the trusted automatic selector may certify its first-pass prefix
        // capacities. The public route has no caps and never needs a certificate.
        uint256[] automaticCaps;
        bool inventoryLimited;
    }

    struct AutomaticSelection {
        uint256[] caps;
        bool sunriseValidated;
        bool inventoryLimited;
    }

    /// @dev Public route: amounts are always the protocol's full canonical basket. Smaller
    /// inventory-limited baskets are sized only by the trusted automatic selector.
    function execute(
        IAutoConvert.PositionRequest[] calldata positions,
        address executor
    ) external returns (IAutoConvert.WellResult[] memory results, uint256 totalBdvConverted) {
        requireReady();
        address[] memory wells = LibAutoConvertPools.get();
        for (uint256 i; i < wells.length; ++i) {
            if (Admission.bootstrapActive(wells[i])) revert AutoConvertObservationInvalid();
        }
        _prepareExecution(positions.length, AUTO_CONVERT_MAX_POSITIONS, false);
        (
            LibAutoConvertWellSafety.Plan[] memory plans,
            uint256 targetPriceWad
        ) = LibAutoConvertWellSafety.planBasket();
        return
            _execute(
                executor,
                _buildBatch(
                    LibAppStorage.diamondStorage().sys.autoConvert,
                    positions,
                    plans,
                    targetPriceWad,
                    targetPriceWad,
                    SelectionBounds(new uint256[](0), false)
                )
            );
    }

    /// @dev Trusted linked-library route ONLY; never install this selector on the Diamond.
    /// Automatic selection obtains these plans from WellSafety in the same call and performs
    /// only view operations before reaching here. No public entry point accepts a supplied plan.
    /// Readiness was checked by Automatic calling requireReady or the authenticated Sunrise parent.
    function executeWithPlan(
        IAutoConvert.PositionRequest[] calldata positions,
        address executor,
        LibAutoConvertWellSafety.Plan[] memory plans,
        uint256 targetPriceWad,
        uint256 marketTargetWad,
        AutomaticSelection memory selection
    ) external returns (IAutoConvert.WellResult[] memory results, uint256 totalBdvConverted) {
        _prepareExecution(
            positions.length,
            AUTO_CONVERT_MAX_AUTOMATIC_POSITIONS,
            selection.sunriseValidated
        );
        return
            _execute(
                executor,
                _buildBatch(
                    LibAppStorage.diamondStorage().sys.autoConvert,
                    positions,
                    plans,
                    targetPriceWad,
                    marketTargetWad,
                    SelectionBounds(selection.caps, selection.inventoryLimited)
                )
            );
    }

    function _execute(
        address executor,
        Batch memory batch
    ) private returns (IAutoConvert.WellResult[] memory results, uint256 totalBdvConverted) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        AutoConvert storage e = s.sys.autoConvert;
        uint256 wellCount = batch.executions.length;
        uint32 observationSeason = batch.observationSeason;
        totalBdvConverted = batch.totalBdv;
        // Commit cadence state before external Well calls. Any later failure reverts all.
        e.totalBdvConverted += totalBdvConverted;
        e.lastUsedObservationSeason = observationSeason;

        results = new IAutoConvert.WellResult[](wellCount);
        {
            PoolState[] memory pools = new PoolState[](wellCount);
            for (uint256 i; i < wellCount; ++i) {
                uint256[] memory reserves = IWell(batch.executions[i].well).getReserves();
                pools[i] = PoolState(
                    reserves[0],
                    reserves[1],
                    IERC20(batch.executions[i].well).totalSupply()
                );
            }
            for (uint256 i; i < wellCount; ++i) {
                WellExecution memory execution = batch.executions[i];
                if (execution.lpAmount != 0) {
                    _removeLiquidity(execution, s.sys.bean);
                    LibAutoConvertPosition.settlePositions(
                        e.autoConvertCycleId,
                        execution.well,
                        execution.lpAmount,
                        execution.beanAmount,
                        execution.settlements
                    );
                    LibAutoConvertSchedule.markPositionFloorPassExecuted(execution.well);
                }

                results[i] = IAutoConvert.WellResult({
                    well: execution.well,
                    lpAmount: execution.lpAmount,
                    beanAmount: execution.beanAmount,
                    bdvConverted: execution.bdv
                });
                _emitWell(e.autoConvertCycleId, observationSeason, execution, batch.plans[i]);
            }

            // Check every configured Well again, including zero legs, AFTER all later
            // callbacks. Compare stored reserves, not reserve/balance equality: pre-existing
            // unsynchronized donations must not create a cheap conversion veto.
            for (uint256 i; i < wellCount; ++i) {
                WellExecution memory x = batch.executions[i];
                uint256[] memory reserves = IWell(x.well).getReserves();
                if (
                    reserves[0] + x.beanAmount != pools[i].beanReserve ||
                    reserves[1] != pools[i].pairedReserve ||
                    IERC20(x.well).totalSupply() + x.lpAmount != pools[i].supply
                ) {
                    revert AutoConvertAssetDeltaMismatch(x.well);
                }
                if (x.lpAmount != 0) {
                    LibSiloRedemption.consumeExemptMoveOnAutoConvert(x.well);
                } else {
                    LibSiloRedemption.reconcileExemptMove(x.well);
                }
            }
        }

        _emitBatch(e, batch, executor);
    }

    function _emitBatch(AutoConvert storage e, Batch memory batch, address executor) private {
        Events.ExecutionDetails memory details;
        details.configVersion = e.configVersion;
        details.mode = batch.mode;
        details.marketTargetWad = batch.marketTargetWad;
        details.targetPriceWad = batch.targetPriceWad;
        details.inventoryLimited = batch.inventoryLimited;
        emit Events.AutoConvertBatch(
            e.autoConvertCycleId,
            batch.observationSeason,
            batch.executions.length,
            batch.totalBdv,
            executor,
            0,
            details
        );
    }

    function _removeLiquidity(WellExecution memory execution, address bean) private {
        uint256 beansBefore = IERC20(bean).balanceOf(address(this));
        uint256 lpBefore = IERC20(execution.well).balanceOf(address(this));
        uint256 supplyBefore = IERC20(execution.well).totalSupply();
        uint256[] memory reservesBefore = IWell(execution.well).getReserves();
        uint256 returned = IPintoFeeWell(execution.well).removePintoLiquidityFromProtocol(
            execution.lpAmount,
            execution.beanAmount,
            block.timestamp
        );
        uint256[] memory reservesAfter = IWell(execution.well).getReserves();
        if (
            returned != execution.beanAmount ||
            IERC20(bean).balanceOf(address(this)) != beansBefore + execution.beanAmount ||
            IERC20(execution.well).balanceOf(address(this)) + execution.lpAmount != lpBefore ||
            IERC20(execution.well).totalSupply() + execution.lpAmount != supplyBefore ||
            reservesAfter[0] + execution.beanAmount != reservesBefore[0] ||
            reservesAfter[1] != reservesBefore[1]
        ) revert AutoConvertAssetDeltaMismatch(execution.well);
    }

    function _buildBatch(
        AutoConvert storage e,
        IAutoConvert.PositionRequest[] calldata positions,
        LibAutoConvertWellSafety.Plan[] memory plans,
        uint256 targetPriceWad,
        uint256 marketTargetWad,
        SelectionBounds memory bounds
    ) private returns (Batch memory batch) {
        address[] memory poolAddresses = LibAutoConvertPools.get();
        // Both callers derive plans internally; fail explicitly if a future caller
        // supplies an incomplete or oversized vector, before indexing or Silo debits.
        if (plans.length != poolAddresses.length) {
            revert AutoConvertInvalidPlanLength(poolAddresses.length, plans.length);
        }
        if (bounds.automaticCaps.length != 0 && bounds.automaticCaps.length != plans.length) {
            revert AutoConvertInvalidPositions();
        }
        batch.executions = new WellExecution[](poolAddresses.length);
        batch.plans = plans;
        batch.inventoryLimited = bounds.inventoryLimited;
        batch.targetPriceWad = targetPriceWad;
        batch.marketTargetWad = marketTargetWad;
        batch.mode = bounds.automaticCaps.length == 0 ? 0 : (msg.sender == address(this) ? 2 : 1);
        for (uint256 i; i < poolAddresses.length; ++i) {
            // Trusted automatic plans may only trim the first selected prefix.
            // A resized basket no longer claims a lower common target or source exhaustion.
            if (bounds.automaticCaps.length != 0 && plans[i].lpAmount > bounds.automaticCaps[i]) {
                revert AutoConvertUnprovenInventoryLimit();
            }
            uint32 season = Admission.bootstrapActive(poolAddresses[i])
                ? LibAppStorage.diamondStorage().sys.season.current
                : e.wellObservations[poolAddresses[i]].season;
            // The planner already checked validity, version and freshness for every
            // leg. Consumption is an execution-only check, including for zero legs.
            if (season <= e.lastUsedObservationSeason) revert AutoConvertObservationUsed();
            if (i == 0) {
                batch.observationSeason = season;
            } else if (season != batch.observationSeason) {
                revert AutoConvertObservationInvalid();
            }
            (batch.executions[i], batch.cursor) = _buildWellExecution(
                positions,
                batch.cursor,
                poolAddresses[i],
                plans[i]
            );
            batch.totalBdv += batch.executions[i].bdv;
        }
        // Local dispersion is not a separate basket veto. The shared planner
        // enforces each leg's live price ceiling and EMA allowance.
        if (batch.cursor != positions.length) revert AutoConvertInvalidPositions();
    }

    function _emitWell(
        uint32 autoConvertCycleId,
        uint32 season,
        WellExecution memory x,
        LibAutoConvertWellSafety.Plan memory p
    ) private {
        Events.WellPlanDetails memory plan = Events.WellPlanDetails(
            p.currentPriceWad,
            p.postPriceWad,
            p.valueUsd,
            p.lossUsd,
            (p.targetAlreadyMet ? 1 : 0) | (p.sourceExhausted ? 2 : 0)
        );
        emit Events.AutoConvertWell(
            autoConvertCycleId,
            season,
            x.well,
            x.lpAmount,
            x.beanAmount,
            x.bdv,
            plan
        );
    }

    function _buildWellExecution(
        IAutoConvert.PositionRequest[] calldata positions,
        uint256 start,
        address well,
        LibAutoConvertWellSafety.Plan memory p
    ) private returns (WellExecution memory execution, uint256 next) {
        next = start;
        while (next < positions.length && positions[next].well == well) ++next;
        uint256 positionCount = next - start;
        execution.well = well;
        if (positionCount != 0) _validateDirection(well);
        // Plans are canonical and internally derived. A zero leg can reflect a
        // binding conversion limit as well as a met target or proved exhaustion.
        if (p.lpAmount == 0) {
            if (positionCount != 0) revert AutoConvertInvalidPositions();
            return (execution, next);
        }
        if (positionCount == 0 || positionCount > AUTO_CONVERT_MAX_POSITIONS_PER_WELL) {
            revert AutoConvertInvalidPositions();
        }
        // A crate may be consumed only once per batch. Splitting one crate into several requests
        // adds no capability and creates avoidable per-request BDV/output rounding cases.
        for (uint256 i = start; i < next; ++i) {
            for (uint256 j = start; j < i; ++j) {
                if (
                    positions[i].account == positions[j].account &&
                    positions[i].stem == positions[j].stem
                ) {
                    revert AutoConvertInvalidPositions();
                }
            }
        }

        uint256 supplied;
        for (uint256 i = start; i < next; ++i) {
            supplied += positions[i].amount;
        }
        if (supplied != p.lpAmount) {
            revert LibAutoConvertWellSafety.AutoConvertNonCanonicalAmount(
                well,
                supplied,
                p.lpAmount
            );
        }
        execution.beanAmount = p.beanAmount;
        (execution.settlements, execution.lpAmount, execution.bdv) = LibAutoConvertPosition
            .withdrawPositions(well, positions, start, positionCount);
    }

    /// @dev Public entry-point preflight, before planning or selection. Sunrise's
    /// authenticated parent checks these conditions before granting its one-use call.
    function requireReady() internal view {
        AppStorage storage s = LibAppStorage.diamondStorage();
        AutoConvert storage e = s.sys.autoConvert;
        if (s.sys.paused) revert AutoConvertProtocolPaused();
        if (!e.active) revert AutoConvertNotActive();
        if (e.paused) revert AutoConvertPaused();
        LibAutoConvertSchedule.requireResetUnpaused();
        if (LibAutoConvertFlowStorage.pausedByOutflow()) {
            revert AutoConvertOutflowPaused(LibAutoConvertFlowStorage.state().outflowObservedAt);
        }
        if (!LibAutoConvertFlowStorage.ready()) revert AutoConvertInitialFlowNotReady();
    }

    function _prepareExecution(
        uint256 positionCount,
        uint256 positionLimit,
        bool sunriseValidated
    ) private view {
        address[] memory poolAddresses = LibAutoConvertPools.get();
        if (
            poolAddresses.length == 0 ||
            poolAddresses.length > AUTO_CONVERT_MAX_WELLS ||
            positionCount == 0 ||
            positionCount > positionLimit
        ) revert AutoConvertInvalidPositions();
        // Sunrise checked every index before its bounded cursor maintenance. Nothing
        // between that check and here changes deposits. Public routes check here;
        // individual withdrawals still check coverage after earlier Silo mutations.
        if (!sunriseValidated) LibAutoConvertPriority.requireComplete();
    }

    /// @dev Zero legs still pass all data/custody checks; only actual inputs need Up eligibility.
    function _validateDirection(address well) private view {
        if (!Admission.directionBelowPeg(well)) revert AutoConvertObservationInvalid();
    }
}
