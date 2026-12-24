// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/// @notice Exact historical Grown not represented by a deposit's integer stem.
/// @dev Negative adjustments let a mature stem represent low Grown without minting
/// synthetic Stalk. Zero-initialized legacy deposits retain their native behavior.
library LibDepositGrownStalk {
    bytes32 private constant STORAGE_SLOT = keccak256("pinto.silo.depositGrownStalk.v1");

    struct Storage {
        mapping(address => mapping(uint256 => int256)) adjustment;
        // Unearned rounding surplus absorbed from partial splits of adjusted crates.
        // Excluded from redemption-eligibility checks while keeping exact Grown Stalk conserved.
        mapping(address => mapping(uint256 => uint256)) roundingSurplus;
    }

    event DepositGrownStalkAdjustment(
        address indexed account,
        uint256 indexed depositId,
        int256 adjustment
    );

    function state() private pure returns (Storage storage s) {
        bytes32 slot = STORAGE_SLOT;
        assembly {
            s.slot := slot
        }
    }

    function grown(address account, uint256 id, uint256 nominal) internal view returns (uint256) {
        return SafeCast.toUint256(SafeCast.toInt256(nominal) + state().adjustment[account][id]);
    }

    /// @notice Grown Stalk eligible toward fee-free redemption thresholds (excluding split surplus).
    function eligibleGrown(
        address account,
        uint256 id,
        uint256 nominal
    ) internal view returns (uint256) {
        uint256 exact = grown(account, id, nominal);
        uint256 surplus = state().roundingSurplus[account][id];
        return exact > surplus ? exact - surplus : 0;
    }

    function add(address account, uint256 id, uint256 nominal, uint256 actual) internal {
        add(account, id, nominal, actual, 0);
    }

    function add(
        address account,
        uint256 id,
        uint256 nominal,
        uint256 actual,
        uint256 surplus
    ) internal {
        Storage storage st = state();
        int256 delta = SafeCast.toInt256(actual) - SafeCast.toInt256(nominal);
        if (delta != 0) {
            int256 updated = st.adjustment[account][id] + delta;
            st.adjustment[account][id] = updated;
            emit DepositGrownStalkAdjustment(account, id, updated);
        }
        if (surplus != 0) {
            st.roundingSurplus[account][id] += Math.min(surplus, actual);
        }
    }

    /// @dev Split exact Grown by the native BDV removed, retaining any rounding remainder
    /// in the untouched deposit so total Stalk is conserved (required by `noNetFlow`).
    /// Simultaneously tracks the floored eligible Grown on BOTH halves via `roundingSurplus`
    /// so splitting an ineligible adjusted deposit can never raise eligible Grown per BDV
    /// on either the removed fragment or the remaining crate.
    function remove(
        address account,
        uint256 id,
        uint256 growthPerBdv,
        uint256 bdv,
        uint256 removedBdv
    ) internal returns (uint256 removedGrown, uint256 removedSurplus) {
        uint256 nominalRemoved = growthPerBdv * removedBdv;
        Storage storage st = state();
        int256 adjustment = st.adjustment[account][id];
        uint256 surplus = st.roundingSurplus[account][id];
        if (adjustment == 0 && surplus == 0) return (nominalRemoved, 0);

        uint256 totalGrown = SafeCast.toUint256(SafeCast.toInt256(growthPerBdv * bdv) + adjustment);
        removedGrown = Math.mulDiv(totalGrown, removedBdv, bdv);
        if (adjustment != 0) {
            int256 updated = adjustment -
                (SafeCast.toInt256(removedGrown) - SafeCast.toInt256(nominalRemoved));
            st.adjustment[account][id] = updated;
            emit DepositGrownStalkAdjustment(account, id, updated);
        }

        if (removedBdv == bdv) {
            removedSurplus = surplus;
            if (surplus != 0) delete st.roundingSurplus[account][id];
        } else {
            uint256 remainingSurplus;
            (removedSurplus, remainingSurplus) = _splitSurplus(
                totalGrown,
                removedGrown,
                surplus,
                bdv,
                removedBdv
            );
            if (remainingSurplus != surplus) {
                st.roundingSurplus[account][id] = remainingSurplus;
            }
        }
    }

    function _splitSurplus(
        uint256 totalGrown,
        uint256 removedGrown,
        uint256 surplus,
        uint256 bdv,
        uint256 removedBdv
    ) private pure returns (uint256 removedSurplus, uint256 remainingSurplus) {
        uint256 totalEligible = totalGrown > surplus ? totalGrown - surplus : 0;
        uint256 removedEligible = Math.mulDiv(totalEligible, removedBdv, bdv);
        uint256 remainingEligible = Math.mulDiv(totalEligible, bdv - removedBdv, bdv);
        removedSurplus = removedGrown - removedEligible;
        remainingSurplus = (totalGrown - removedGrown) - remainingEligible;
    }
}
