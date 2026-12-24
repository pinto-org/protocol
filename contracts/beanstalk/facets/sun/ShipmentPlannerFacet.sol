// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ISiloPayback} from "contracts/interfaces/ISiloPayback.sol";
import {IBarnPayback} from "contracts/interfaces/IBarnPayback.sol";
import {LibAppStorage, AppStorage} from "contracts/libraries/LibAppStorage.sol";

/**
 * @notice Constraints of how many Beans to send to a given route at the current time.
 * @param points Weight of this shipment route relative to all routes. Expects precision of 1e18.
 * @param cap Maximum Beans that can be received by this stream at this time.
 */
struct ShipmentPlan {
    uint256 points;
    uint256 cap;
}

/**
 * @title ShipmentPlannerFacet
 * @notice Contains getters for retrieving ShipmentPlans for various Beanstalk components.
 * @dev Called via staticcall. New plan getters must be view/pure functions.
 */
contract ShipmentPlannerFacet {
    uint256 internal constant PRECISION = 1e18;

    uint256 constant FIELD_POINTS = 48_500_000_000_000_000; // 48.5%
    uint256 constant SILO_POINTS = 48_500_000_000_000_000; // 48.5%
    uint256 constant BUDGET_POINTS = 3_000_000_000_000_000; // 3%
    // Individual payback points
    uint256 constant PAYBACK_FIELD_POINTS = 1_000_000_000_000_000; // 1%
    uint256 constant PAYBACK_SILO_POINTS = 1_000_000_000_000_000; // 1%
    uint256 constant PAYBACK_BARN_POINTS = 1_000_000_000_000_000; // 1%
    // Payback points with inactive routes
    uint256 constant PAYBACK_SILO_POINTS_NO_BARN = 1_500_000_000_000_000; // 1.5%
    uint256 constant PAYBACK_FIELD_POINTS_NO_BARN = 1_500_000_000_000_000; // 1.5%
    uint256 constant PAYBACK_FIELD_POINTS_ONLY_FIELD = 3_000_000_000_000_000; // 3%

    uint256 constant SUPPLY_BUDGET_FLIP = 1_000_000_000e6;

    /**
     * @notice Get the current points and cap for Field shipments.
     * @dev The Field cap is the amount of outstanding Pods unharvestable pods.
     * @param data Encoded uint256 containing the index of the Field to receive the Beans.
     */
    function getFieldPlan(
        bytes memory data
    ) external view returns (ShipmentPlan memory shipmentPlan) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 fieldId = abi.decode(data, (uint256));
        require(fieldId < s.sys.fieldCount, "Field does not exist");
        uint256 unharvestable = totalUnharvestable(fieldId);
        if (unharvestable == 0) return shipmentPlan;
        return ShipmentPlan({points: FIELD_POINTS, cap: unharvestable});
    }

    /**
     * @notice Get the current points and cap for Silo shipments.
     * @dev The Silo has no cap.
     * @dev data param is unused data to configure plan details.
     */
    function getSiloPlan(bytes memory) external pure returns (ShipmentPlan memory shipmentPlan) {
        return ShipmentPlan({points: SILO_POINTS, cap: type(uint256).max});
    }

    /**
     * @notice Get the current points and cap for budget shipments.
     * @dev data param is unused data to configure plan details.
     * @dev Reverts if the Bean supply is greater than the flipping point.
     * @dev Has a hard cap of 3% of the current season standard minted Beans.
     */
    function getBudgetPlan(bytes memory) external view returns (ShipmentPlan memory shipmentPlan) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 budgetRatio = budgetMintRatio();
        require(
            budgetRatio > 0,
            "ShipmentPlanner: Supply above flipping point, no budget allocation"
        );
        uint256 points = (BUDGET_POINTS * budgetRatio) / PRECISION;
        uint256 cap = (s.sys.season.standardMintedBeans * 3) / 100;
        return ShipmentPlan({points: points, cap: cap});
    }

    /**
     * @notice Get the current points and cap for the Field portion of payback shipments.
     * @dev data encodes (fieldId, siloPayback, barnPayback), with the receiver first.
     */
    function getPaybackFieldPlan(
        bytes memory data
    ) external view returns (ShipmentPlan memory shipmentPlan) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 paybackRatio = calcAndEnforceActivePayback();
        // since payback is active, fetch the remaining payback amounts
        (uint256 fieldId, address siloPayback, address barnPayback) = abi.decode(
            data,
            (uint256, address, address)
        );
        require(fieldId < s.sys.fieldCount, "Field does not exist");
        (uint256 siloRemaining, uint256 barnRemaining) = paybacksRemaining(
            siloPayback,
            barnPayback
        );

        // Add strict % limits.
        // Order of payback based on size of debt is:
        // 1. Barn: fert will be paid off first
        // 2. Silo: silo will be paid off second
        // 3. Field: field will be paid off last
        uint256 points;
        uint256 maxCap;
        // silo is second thing to be paid off so if remaining is 0 then all points go to field
        if (siloRemaining == 0) {
            points = PAYBACK_FIELD_POINTS_ONLY_FIELD;
            maxCap = (s.sys.season.standardMintedBeans * 3) / 100; // 3%
        } else if (barnRemaining == 0) {
            // if barn remaining is 0 then 1.5% of all mints goes to silo and 1.5% goes to the field
            points = PAYBACK_FIELD_POINTS_NO_BARN;
            maxCap = (s.sys.season.standardMintedBeans * 15) / 1000; // 1.5%
        } else {
            // else, all are active and 1% of all mints goes to field, 1% goes to silo, 1% goes to fert
            points = PAYBACK_FIELD_POINTS;
            maxCap = s.sys.season.standardMintedBeans / 100; // 1%
        }
        // the absolute cap of all mints is the remaining field debt
        uint256 cap = min(totalUnharvestable(fieldId), maxCap);

        // Scale points by distance to threshold.
        points = (points * paybackRatio) / PRECISION;

        return ShipmentPlan({points: points, cap: cap});
    }

    /**
     * @notice Get the current points and cap for the Silo portion of payback shipments.
     * @dev data param contains the silo and barn payback contract addresses to get the remaining paybacks.
     * @dev The silo is the second payback to be paid off.
     */
    function getPaybackSiloPlan(
        bytes memory data
    ) external view returns (ShipmentPlan memory shipmentPlan) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        // calculate the payback ratio and enforce that payback is active
        uint256 paybackRatio = calcAndEnforceActivePayback();
        // since payback is active, fetch the remaining paybacks
        (address siloPayback, address barnPayback) = abi.decode(data, (address, address));
        (uint256 siloRemaining, uint256 barnRemaining) = paybacksRemaining(
            siloPayback,
            barnPayback
        );

        // if silo is paid off, no need to send pinto to it.
        if (siloRemaining == 0) return ShipmentPlan({points: 0, cap: siloRemaining});

        uint256 points;
        uint256 maxCap;
        // if silo is not paid off and fert is paid off then we need to increase the
        // the points that should go to the silo to 1,5% (finalAllocation = 1,5% to silo, 1,5% to field)
        if (barnRemaining == 0) {
            // half of the paid off fert points go to silo
            points = PAYBACK_SILO_POINTS_NO_BARN; // 1.5%
            maxCap = (s.sys.season.standardMintedBeans * 15) / 1000; // 1.5%
        } else {
            // if silo is not paid off and fert is not paid off then just assign the regular 1% points
            points = PAYBACK_SILO_POINTS;
            maxCap = s.sys.season.standardMintedBeans / 100; // 1%
        }
        // the absolute cap of all mints is the remaining silo debt
        uint256 cap = min(siloRemaining, maxCap);

        // Scale the points by the payback ratio
        points = (points * paybackRatio) / PRECISION;
        return ShipmentPlan({points: points, cap: cap});
    }

    /**
     * @notice Get the current points and cap for the Barn portion of payback shipments.
     * @dev data encodes (barnPayback, siloPayback), with the receiver first.
     * @dev The barn is the first payback to be paid off.
     */
    function getPaybackBarnPlan(
        bytes memory data
    ) external view returns (ShipmentPlan memory shipmentPlan) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        // calculate the payback ratio and enforce that payback is active
        uint256 paybackRatio = calcAndEnforceActivePayback();
        // since payback is active, fetch the remaining barn debt
        // The receiving contract consumes the first address as its target.
        address barnPayback = abi.decode(data, (address));
        uint256 barnRemaining = IBarnPayback(barnPayback).barnRemaining();

        uint256 points;
        uint256 cap;
        if (barnRemaining == 0) {
            // if fert is paid off, no need to send pintos to it.
            return ShipmentPlan({points: 0, cap: 0}); // 0% to barn
        } else {
            points = PAYBACK_BARN_POINTS; // 1% to barn, 2% to the rest
            // the absolute cap of all mints is the remaining barn debt
            cap = min(barnRemaining, s.sys.season.standardMintedBeans / 100);
        }

        // Scale the points by the payback ratio
        points = (points * paybackRatio) / PRECISION;
        return ShipmentPlan({points: points, cap: cap});
    }

    /**
     * @notice Returns a ratio to scale the seasonal mints between budget and payback.
     */
    function budgetMintRatio() private view returns (uint256) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 beanSupply = IERC20(s.sys.bean).totalSupply();
        uint256 seasonalMints = s.sys.season.standardMintedBeans;

        // Supply already includes this season's standard mints (Sun.stepSun).
        // A season ending at or below the threshold belongs entirely to budget.
        if (beanSupply <= SUPPLY_BUDGET_FLIP) return PRECISION;
        // Subtract only after the comparison. This also handles zero mints
        // without division and avoids overflow from adding mints to the threshold.
        uint256 aboveThreshold = beanSupply - SUPPLY_BUDGET_FLIP;
        if (aboveThreshold >= seasonalMints) return 0;
        return ((seasonalMints - aboveThreshold) * PRECISION) / seasonalMints;
    }

    /**
     * @notice Returns the remaining pinto to be paid off for the silo and barn payback contracts.
     * @return siloRemaining The remaining pinto to be paid off for the silo payback contract.
     * @return barnRemaining The remaining pinto to be paid off for the barn payback contract.
     */
    function paybacksRemaining(
        address siloPaybackContract,
        address barnPaybackContract
    ) private view returns (uint256 siloRemaining, uint256 barnRemaining) {
        siloRemaining = ISiloPayback(siloPaybackContract).siloRemaining();
        barnRemaining = IBarnPayback(barnPaybackContract).barnRemaining();
    }

    /**
     * @notice Calculates the payback ratio and enforces that payback is active, above the specified supply threshold.
     * @return paybackRatio The ratio to allocate new mints to beanstalk payback.
     */
    function calcAndEnforceActivePayback() private view returns (uint256 paybackRatio) {
        paybackRatio = PRECISION - budgetMintRatio();
        require(
            paybackRatio > 0,
            "ShipmentPlanner: Supply above flipping point, no payback allocation"
        );
    }

    /**
     * @notice Returns the number of Pods that are not yet Harvestable. Also known as the Pod Line.
     * @param fieldId The index of the Field to query.
     */
    function totalUnharvestable(uint256 fieldId) private view returns (uint256) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        return s.sys.fields[fieldId].pods - s.sys.fields[fieldId].harvestable;
    }

    function min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }
}
