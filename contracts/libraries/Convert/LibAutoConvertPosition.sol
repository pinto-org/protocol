// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {IAutoConvertEvents as Events} from "contracts/interfaces/IAutoConvertEvents.sol";

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAutoConvert} from "contracts/interfaces/IAutoConvert.sol";
import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {LibConvert} from "contracts/libraries/Convert/LibConvert.sol";
import {LibAutoConvertPriority} from "contracts/libraries/Convert/LibAutoConvertPriority.sol";
import {LibSilo} from "contracts/libraries/Silo/LibSilo.sol";
import {LibTokenSilo} from "contracts/libraries/Silo/LibTokenSilo.sol";

/**
 * @notice Linked position-accounting library kept separate from market execution so both
 * deployed libraries remain below EIP-170.
 */
library LibAutoConvertPosition {
    error AutoConvertInvalidPositions();
    error AutoConvertDepositUnavailable(address account, int96 stem);
    error AutoConvertZeroOutput();

    struct Settlement {
        address account;
        int96 stem;
        uint256 lpAmount;
        uint256 bdv;
        uint256 grownStalk;
        uint256 deltaRainRoots;
        uint256 roundingSurplus;
    }

    function withdrawPositions(
        address well,
        IAutoConvert.PositionRequest[] calldata positions,
        uint256 start,
        uint256 count
    ) external returns (Settlement[] memory settlements, uint256 totalLp, uint256 totalBdv) {
        settlements = new Settlement[](count);
        uint256 remaining;
        for (uint256 i; i < count; ++i) {
            remaining += positions[start + i].amount;
        }
        for (uint256 i; i < count; ++i) {
            settlements[i] = _withdrawNext(well, positions[start + i], remaining);
            remaining -= settlements[i].lpAmount;
            totalLp += settlements[i].lpAmount;
            totalBdv += settlements[i].bdv;
        }
    }

    function _withdrawNext(
        address well,
        IAutoConvert.PositionRequest calldata request,
        uint256 remaining
    ) private returns (Settlement memory settlement) {
        (IAutoConvert.PositionRequest memory candidate, bool ready) = LibAutoConvertPriority
            .advanceForExecution(well);
        if (!ready && candidate.account == address(0)) {
            revert LibAutoConvertPriority.AutoConvertPriorityScanRequired(well);
        }
        uint256 expectedAmount = Math.min(candidate.amount, remaining);
        // A priority mismatch rolls back
        // the complete transaction, including this withdrawal and the account debit.
        settlement = _withdrawPosition(well, request);
        if (
            candidate.account != request.account ||
            candidate.stem != request.stem ||
            expectedAmount == 0 ||
            request.amount != expectedAmount
        ) {
            revert LibAutoConvertPriority.AutoConvertPriorityViolation(
                well,
                candidate.account,
                candidate.stem,
                expectedAmount
            );
        }
    }

    function settlePositions(
        uint32 autoConvertCycleId,
        address well,
        uint256 totalLp,
        uint256 totalBean,
        Settlement[] calldata settlements
    ) external {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 count = settlements.length;
        // Every crate receives at least 1 wei: a dust crate whose pro-rata share rounds to zero
        // is still the priority head once the floor is released, and must be consumed rather
        // than revert every batch behind it. Later crates keep 1 wei each in reserve.
        if (totalBean < count) revert AutoConvertZeroOutput();
        uint256 distributed;
        for (uint256 i; i < count; ++i) {
            Settlement calldata settlement = settlements[i];
            uint256 beanAmount = i == count - 1
                ? totalBean - distributed
                : Math.min(
                    Math.max(1, Math.mulDiv(totalBean, settlement.lpAmount, totalLp)),
                    totalBean - distributed - (count - 1 - i)
                );
            distributed += beanAmount;

            // Pinto BDV equals its amount. Historical Grown is retained in full,
            // independently of BDV gains/losses and the output's maturity stem.
            // Auto Convert is exempt from the voluntary against-peg penalty,
            // including executions that cross or start above the live $1 peg.
            LibConvert._depositMatureTokensForConvert(
                s.sys.bean,
                beanAmount,
                beanAmount,
                settlement.grownStalk,
                settlement.deltaRainRoots,
                settlement.roundingSurplus,
                settlement.account
            );

            emit Events.AutoConvertPosition(
                autoConvertCycleId,
                settlement.account,
                well,
                settlement.stem,
                settlement.lpAmount,
                beanAmount,
                settlement.bdv
            );
        }
    }

    function _withdrawPosition(
        address well,
        IAutoConvert.PositionRequest calldata request
    ) private returns (Settlement memory settlement) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        if (request.well != well || request.amount == 0 || request.account == address(0)) {
            revert AutoConvertInvalidPositions();
        }

        (uint256 currentAmount, uint256 currentBdv) = LibTokenSilo.getDeposit(
            request.account,
            well,
            request.stem
        );
        if (request.amount > currentAmount || currentBdv == 0) {
            revert AutoConvertDepositUnavailable(request.account, request.stem);
        }

        uint256 expectedBdv = request.amount == currentAmount
            ? currentBdv
            : Math.mulDiv(request.amount, currentBdv, currentAmount, Math.Rounding.Ceil);
        // Per-account and per-position converted totals are no longer stored: three fresh
        // slots per position. AutoConvertPosition carries the same amounts per conversion.
        LibSilo._mow(request.account, well);
        LibSilo._mow(request.account, s.sys.bean);

        int96[] memory stems = new int96[](1);
        stems[0] = request.stem;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = request.amount;
        (
            settlement.grownStalk,
            settlement.bdv,
            settlement.deltaRainRoots,
            settlement.roundingSurplus
        ) = LibConvert._withdrawTokens(well, stems, amounts, request.amount, request.account);
        if (settlement.bdv != expectedBdv) {
            revert AutoConvertDepositUnavailable(request.account, request.stem);
        }

        settlement.account = request.account;
        settlement.stem = request.stem;
        settlement.lpAmount = request.amount;
    }
}
