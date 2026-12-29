// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {IBeanstalk} from "contracts/interfaces/IBeanstalk.sol";
import {ISiloRedemption} from "contracts/interfaces/ISiloRedemption.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {IWell, Call, IERC20} from "contracts/interfaces/basin/IWell.sol";
import {IBeanstalkWellFunction} from "contracts/interfaces/basin/IBeanstalkWellFunction.sol";
import {LibSiloHelpers} from "contracts/libraries/Silo/LibSiloHelpers.sol";
import {LibAutoConvertCurve as Curve} from "contracts/libraries/Convert/LibAutoConvertCurve.sol";
import {LibAutoConvertStable2 as StableMath} from "contracts/libraries/Convert/LibAutoConvertStable2.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SiloHelpers} from "./SiloHelpers.sol";
import {TractorHelpers} from "./TractorHelpers.sol";

/// @notice Explicit new-order funding route: deposited Pinto or qualified LP only.
/// @dev No fee-paying fallback, custody, fee credit or arbitrary output recipient.
contract SiloRedemptionHelpers {
    IBeanstalk public immutable beanstalk;
    SiloHelpers public immutable siloHelpers;
    TractorHelpers public immutable tractorHelpers;
    address public immutable pinto;
    uint256 public constant MAX_CRATES_PER_SOURCE = 32;
    uint256 public constant MAX_CRATES_TO_SCAN = 512;
    // Raw 6-decimal Pinto, not BDV: at most $0.000256 at peg, returned to owner.
    uint256 public constant MAX_ROUNDING_SURPLUS = 256;

    struct Selection {
        int96[] candidates;
        uint96 threshold;
        int96 mature;
        uint256 count;
    }

    struct EligibleLp {
        int96[] youngestStems;
        uint256[] youngestAmounts;
        uint256 youngestAvailable;
        int96[] largestStems;
        uint256[] largestAmounts;
        uint256 largestAvailable;
    }

    mapping(address account => mapping(address well => int96[] stems)) private publisherLpStems;

    event PublisherLpStemsUpdated(address indexed publisher, address indexed well, int96[] stems);

    constructor(address protocol, address silo, address tractor) {
        beanstalk = IBeanstalk(protocol);
        siloHelpers = SiloHelpers(silo);
        tractorHelpers = TractorHelpers(tractor);
        pinto = beanstalk.getBeanToken();
    }

    /// @notice Use a publisher-selected set of LP stems in this Well. Pass an empty array
    /// to restore the default bounded scan. Eligibility is checked on every use.
    function setPublisherLpStems(address well, int96[] calldata stems) external {
        require(stems.length <= MAX_CRATES_PER_SOURCE, "Redemption: too many LP stems");
        for (uint256 i = 1; i < stems.length; ++i) {
            require(stems[i - 1] < stems[i], "Redemption: unsorted LP stems");
        }
        publisherLpStems[msg.sender][well] = stems;
        emit PublisherLpStemsUpdated(msg.sender, well, stems);
    }

    function getPublisherLpStems(
        address publisher,
        address well
    ) external view returns (int96[] memory) {
        return publisherLpStems[publisher][well];
    }

    function getWithdrawalPlan(
        address account,
        uint8[] memory indices,
        uint256 target,
        uint256 maxGrown
    ) external view returns (LibSiloHelpers.WithdrawalPlan memory plan) {
        require(target != 0 && indices.length != 0, "Redemption: empty request");
        if (indices[0] == type(uint8).max)
            (indices, ) = tractorHelpers.getTokensAscendingPrice(false);
        else if (indices[0] == type(uint8).max - 1)
            (indices, ) = tractorHelpers.getTokensAscendingSeeds();
        address[] memory tokens = siloHelpers.getWhitelistStatusAddresses();
        bool[] memory seen = new bool[](tokens.length);
        plan.sourceTokens = new address[](indices.length);
        plan.stems = new int96[][](indices.length);
        plan.amounts = new uint256[][](indices.length);
        plan.availableBeans = new uint256[](indices.length);
        uint256 count;
        for (uint256 i; i < indices.length && plan.totalAvailableBeans < target; ++i) {
            require(
                indices[i] < tokens.length && !seen[indices[i]],
                "Redemption: duplicate/invalid source"
            );
            seen[indices[i]] = true;
            address token = tokens[indices[i]];
            uint256 remaining = target - plan.totalAvailableBeans;
            (int96[] memory stems, uint256[] memory amounts, uint256 output) = token == pinto
                ? _pintoPlan(account, remaining, maxGrown)
                : _lpPlan(account, token, remaining, maxGrown);
            if (output == 0) continue;
            plan.sourceTokens[count] = token;
            plan.stems[count] = stems;
            plan.amounts[count] = amounts;
            plan.availableBeans[count] = output;
            plan.totalAvailableBeans += output;
            ++count;
        }
        require(count != 0, "Redemption: no eligible inventory");
        address[] memory sources = plan.sourceTokens;
        int96[][] memory selectedStems = plan.stems;
        uint256[][] memory selectedAmounts = plan.amounts;
        uint256[] memory outputs = plan.availableBeans;
        assembly {
            mstore(sources, count)
            mstore(selectedStems, count)
            mstore(selectedAmounts, count)
            mstore(outputs, count)
        }
    }

    function _pintoPlan(
        address account,
        uint256 target,
        uint256 maxGrown
    ) private view returns (int96[] memory stems, uint256[] memory amounts, uint256 output) {
        LibSiloHelpers.FilterParams memory filter = LibSiloHelpers.getDefaultFilterParams(maxGrown);
        int256 minimum = int256(beanstalk.stemTipForToken(pinto)) -
            int256(Math.min(maxGrown, uint256(type(uint96).max)));
        filter.minStem = minimum < type(int96).min ? type(int96).min : int96(minimum);
        LibSiloHelpers.WithdrawalPlan memory empty;
        return
            siloHelpers.getDepositStemsAndAmountsToWithdraw(account, pinto, target, filter, empty);
    }

    function _lpPlan(
        address account,
        address well,
        uint256 target,
        uint256 maxGrown
    ) private view returns (int96[] memory stems, uint256[] memory amounts, uint256 output) {
        ISiloRedemption redemption = ISiloRedemption(address(beanstalk));
        if (!redemption.isSiloRedemptionWell(well)) return (new int96[](0), new uint256[](0), 0);
        EligibleLp memory eligible = _eligibleLp(account, well, target, maxGrown);
        uint256 maxAvailable = Math.max(eligible.youngestAvailable, eligible.largestAvailable);
        if (maxAvailable == 0) return (new int96[](0), new uint256[](0), 0);

        // Prefer youngest-first (or pinned-first) crates whenever they suffice for `target`;
        // fall back to the largest eligible crates if `youngest` was crowded out by tiny newer
        // deposits or if pinned stems did not fill the target alone.
        uint256 needed = _lpForPinto(well, target, maxAvailable);
        if (needed == 0) return (new int96[](0), new uint256[](0), 0);
        bool useYoungest = needed <= eligible.youngestAvailable;
        // The cushioned inverse (`target + cushion`) can exceed `eligible.youngestAvailable`
        // even when the priority buffer's exact forward quote already covers `target`.
        if (!useYoungest && eligible.youngestAvailable != 0) {
            try
                IPintoFeeWell(well).getRemovePintoLiquidityFromProtocolOut(
                    eligible.youngestAvailable
                )
            returns (uint256 proceeds) {
                if (proceeds >= target) {
                    useYoungest = true;
                    needed = eligible.youngestAvailable;
                }
            } catch {}
        }
        if (useYoungest) {
            stems = eligible.youngestStems;
            amounts = eligible.youngestAmounts;
        } else {
            stems = eligible.largestStems;
            amounts = eligible.largestAmounts;
        }
        _trimAndSort(stems, amounts, needed);
        // Eligibility is rechecked by the Diamond, including each crate's BDV and amount.
        output = redemption.getRedeemDepositsToPintoOut(account, well, stems, amounts);
        uint256[] memory reserves = IWell(well).getReserves();
        if (output == 0 || output >= reserves[0]) return (new int96[](0), new uint256[](0), 0);
        require(
            output <= target || output - target <= MAX_ROUNDING_SURPLUS,
            "Redemption: excessive rounding"
        );
        // Only fund the requested Sow/tip budget; every surplus unit is paid to the
        // publisher's internal balance by the facet, never consumed by the helper.
        output = Math.min(output, target);
    }

    function _eligibleLp(
        address account,
        address well,
        uint256 target,
        uint256 maxGrown
    ) private view returns (EligibleLp memory eligible) {
        int96[] memory pinned = publisherLpStems[account][well];
        int96[] memory pinnedStems;
        uint256[] memory pinnedAmounts;
        uint256 pinnedAvailable;
        if (pinned.length != 0) {
            (pinnedStems, pinnedAmounts, pinnedAvailable) = _eligiblePinnedLp(
                account,
                well,
                maxGrown,
                pinned
            );
            if (pinnedAvailable != 0 && _lpCoversTarget(well, pinnedAvailable, target)) {
                eligible.youngestStems = pinnedStems;
                eligible.youngestAmounts = pinnedAmounts;
                eligible.youngestAvailable = pinnedAvailable;
                return eligible;
            }
        }

        (
            int96[] memory defYoungStems,
            uint256[] memory defYoungAmounts,
            int96[] memory defLargeStems,
            uint256[] memory defLargeAmounts
        ) = beanstalk.getEligibleRedemptionLpCrates(
                account,
                well,
                maxGrown,
                MAX_CRATES_TO_SCAN,
                MAX_CRATES_PER_SOURCE
            );

        if (pinnedAvailable == 0) {
            eligible.youngestStems = defYoungStems;
            eligible.youngestAmounts = defYoungAmounts;
            eligible.largestStems = defLargeStems;
            eligible.largestAmounts = defLargeAmounts;
            for (uint256 i; i < defYoungAmounts.length; ++i) {
                eligible.youngestAvailable += defYoungAmounts[i];
            }
            for (uint256 i; i < defLargeAmounts.length; ++i) {
                eligible.largestAvailable += defLargeAmounts[i];
            }
            return eligible;
        }

        // Partial pinned stems: preserve pinned-first ordering whenever the pinned-first merge
        // already covers `target`; otherwise fall back to the largest `MAX_CRATES_PER_SOURCE`
        // crates across the deduplicated union of eligible pinned and scanned candidates.
        (
            eligible.youngestStems,
            eligible.youngestAmounts,
            eligible.youngestAvailable
        ) = _mergeCrates(
            pinnedStems,
            pinnedAmounts,
            defYoungStems,
            defYoungAmounts,
            MAX_CRATES_PER_SOURCE
        );
        (eligible.largestStems, eligible.largestAmounts, eligible.largestAvailable) = _mergeCrates(
            pinnedStems,
            pinnedAmounts,
            defLargeStems,
            defLargeAmounts,
            MAX_CRATES_PER_SOURCE
        );
        if (!_lpCoversTarget(well, eligible.largestAvailable, target)) {
            (
                int96[] memory unionStems,
                uint256[] memory unionAmounts,
                uint256 unionAvailable
            ) = _mergeLargestCrates(
                    pinnedStems,
                    pinnedAmounts,
                    defLargeStems,
                    defLargeAmounts,
                    MAX_CRATES_PER_SOURCE
                );
            if (unionAvailable > eligible.largestAvailable) {
                eligible.largestStems = unionStems;
                eligible.largestAmounts = unionAmounts;
                eligible.largestAvailable = unionAvailable;
            }
        }
    }

    /// @dev Returns true if `lpAmount` already suffices for `target` (or exceeds the Well's safe
    /// whole-position quote domain, meaning `target` is strictly smaller than `lpAmount`).
    function _lpCoversTarget(
        address well,
        uint256 lpAmount,
        uint256 target
    ) private view returns (bool) {
        try IPintoFeeWell(well).getRemovePintoLiquidityFromProtocolOut(lpAmount) returns (
            uint256 proceeds
        ) {
            return proceeds >= target;
        } catch {
            return true;
        }
    }

    /// @dev Combine `primary` crates (kept first) with deduplicated `secondary` crates, capped at
    /// `maxCount`.
    function _mergeCrates(
        int96[] memory primaryStems,
        uint256[] memory primaryAmounts,
        int96[] memory secondaryStems,
        uint256[] memory secondaryAmounts,
        uint256 maxCount
    ) private pure returns (int96[] memory stems, uint256[] memory amounts, uint256 available) {
        uint256 cap = Math.min(primaryStems.length + secondaryStems.length, maxCount);
        stems = new int96[](cap);
        amounts = new uint256[](cap);
        uint256 count;
        for (uint256 i; i < primaryStems.length && count < cap; ++i) {
            stems[count] = primaryStems[i];
            amounts[count] = primaryAmounts[i];
            available += primaryAmounts[i];
            ++count;
        }
        for (uint256 i; i < secondaryStems.length && count < cap; ++i) {
            int96 s = secondaryStems[i];
            bool dup;
            for (uint256 j; j < primaryStems.length; ++j) {
                if (primaryStems[j] == s) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            stems[count] = s;
            amounts[count] = secondaryAmounts[i];
            available += secondaryAmounts[i];
            ++count;
        }
        assembly {
            mstore(stems, count)
            mstore(amounts, count)
        }
    }

    /// @dev Select the largest `maxCount` crates (descending amount, ties broken by newer stem)
    /// across the deduplicated union of `primary` and `secondary`.
    function _mergeLargestCrates(
        int96[] memory primaryStems,
        uint256[] memory primaryAmounts,
        int96[] memory secondaryStems,
        uint256[] memory secondaryAmounts,
        uint256 maxCount
    ) private pure returns (int96[] memory stems, uint256[] memory amounts, uint256 available) {
        uint256 cap = Math.min(primaryStems.length + secondaryStems.length, maxCount);
        stems = new int96[](cap);
        amounts = new uint256[](cap);
        if (cap == 0) return (stems, amounts, 0);
        uint256 count;
        for (uint256 i; i < primaryStems.length; ++i) {
            count = _insertLargest(stems, amounts, count, primaryStems[i], primaryAmounts[i]);
        }
        for (uint256 i; i < secondaryStems.length; ++i) {
            int96 s = secondaryStems[i];
            bool dup;
            for (uint256 j; j < primaryStems.length; ++j) {
                if (primaryStems[j] == s) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            count = _insertLargest(stems, amounts, count, s, secondaryAmounts[i]);
        }
        for (uint256 i; i < count; ++i) {
            available += amounts[i];
        }
        assembly {
            mstore(stems, count)
            mstore(amounts, count)
        }
    }

    /// @dev Keep only the largest crates in descending amount order (ties broken by newer stem).
    function _insertLargest(
        int96[] memory stems,
        uint256[] memory amounts,
        uint256 count,
        int96 stem,
        uint256 amount
    ) private pure returns (uint256) {
        uint256 i = count;
        if (count == stems.length) {
            if (
                amount < amounts[count - 1] ||
                (amount == amounts[count - 1] && stem <= stems[count - 1])
            ) {
                return count;
            }
            --i;
        } else {
            ++count;
        }
        while (
            i != 0 && (amount > amounts[i - 1] || (amount == amounts[i - 1] && stem > stems[i - 1]))
        ) {
            stems[i] = stems[i - 1];
            amounts[i] = amounts[i - 1];
            --i;
        }
        stems[i] = stem;
        amounts[i] = amount;
        return count;
    }

    function _eligiblePinnedLp(
        address account,
        address well,
        uint256 maxGrown,
        int96[] memory candidates
    ) private view returns (int96[] memory stems, uint256[] memory amounts, uint256 available) {
        Selection memory selection;
        selection.candidates = candidates;
        (selection.threshold, ) = ISiloRedemption(address(beanstalk)).getSiloRedemptionPolicy();
        require(selection.threshold != 0, "Redemption: uninitialized policy");
        selection.mature = beanstalk.getHighestNonGerminatingStem(well);
        stems = new int96[](Math.min(candidates.length, MAX_CRATES_PER_SOURCE));
        amounts = new uint256[](stems.length);
        for (uint256 i; i < candidates.length; ++i) {
            int96 stem = candidates[i];
            if (stem > selection.mature) continue;
            (uint256 amount, uint256 bdv) = beanstalk.getDeposit(account, well, stem);
            if (amount == 0 || bdv == 0) continue;
            if (
                beanstalk.eligibleGrownStalkForDeposit(account, well, stem) / bdv <
                selection.threshold ||
                beanstalk.grownStalkForDeposit(account, well, stem) / bdv > maxGrown
            ) continue;
            selection.count = _insertNewest(stems, amounts, selection.count, stem, amount);
        }
        uint256 count = selection.count;
        for (uint256 i; i < count; ++i) available += amounts[i];
        assembly {
            mstore(stems, count)
            mstore(amounts, count)
        }
    }

    /// @dev Keep only the newest eligible crates in descending stem order.
    function _insertNewest(
        int96[] memory stems,
        uint256[] memory amounts,
        uint256 count,
        int96 stem,
        uint256 amount
    ) private pure returns (uint256) {
        uint256 i = count;
        if (count == stems.length) {
            if (stem <= stems[count - 1]) return count;
            --i;
        } else {
            ++count;
        }
        while (i != 0 && stem > stems[i - 1]) {
            stems[i] = stems[i - 1];
            amounts[i] = amounts[i - 1];
            --i;
        }
        stems[i] = stem;
        amounts[i] = amount;
        return count;
    }

    /// @dev Invert the fee-free curve at a conservative reserve endpoint, then use
    /// the exact Diamond quote. Stable2's hypothetical endpoint need not satisfy
    /// the source Newton convergence criterion: directed bounds suffice here.
    function _lpForPinto(
        address well,
        uint256 target,
        uint256 available
    ) private view returns (uint256) {
        uint8 curve = Curve.kind(well);
        require(curve != 0, "Redemption: unsupported planner curve");
        uint256[] memory reserves = IWell(well).getReserves();
        if (reserves[0] <= 1) return 0;
        // A large requested Sow must not force an out-of-domain hypothetical
        // endpoint when the owner's smaller inventory has an executable quote.
        try IPintoFeeWell(well).getRemovePintoLiquidityFromProtocolOut(available) returns (
            uint256 proceeds
        ) {
            if (proceeds <= target && proceeds < reserves[0]) return available;
        } catch {
            // The whole position may be unsafe while a smaller redemption is
            // valid. Continue with the bounded target inverse, not an approval:
            // the exact selected amount is quoted again by the Diamond below.
        }
        Call memory f = IWell(well).wellFunction();
        uint256 beforeD = IBeanstalkWellFunction(f.target).calcLpTokenSupply(reserves, f.data);
        // Cover integer inversion and Stable2 reserve-solver
        // rounding. The verified output-surplus ceiling still applies.
        uint256 cushion = curve == Curve.STABLE2 ? 4 : 1;
        // Retain at least `cushion` wei of Pinto in reserve so reserve-solver floor
        // rounding never drains reserves[0] to 0 and reverts commitReserves.
        if (reserves[0] <= cushion * 2) return 0;
        uint256 safeTarget = Math.min(target, reserves[0] - cushion * 2);
        reserves[0] -= safeTarget + cushion;
        uint256 afterD;
        if (curve == Curve.STABLE2 && StableMath.supportsReserves(reserves[0], reserves[1]))
            (afterD, ) = StableMath.invariantBounds(reserves[0], reserves[1]);
        else afterD = IBeanstalkWellFunction(f.target).calcLpTokenSupply(reserves, f.data);
        require(afterD < beforeD, "Redemption: invalid inverse");
        return
            Math.min(
                available,
                Math.mulDiv(
                    IERC20(well).totalSupply(),
                    beforeD - afterD,
                    beforeD,
                    Math.Rounding.Ceil
                )
            );
    }

    /// @dev Trim priority-ordered LP crates to `needed`, then sort the selected subset into strict
    /// ascending stem order required by `ISiloRedemption`. The caller cannot substitute this plan
    /// in a signed Sow blueprint; that blueprint constructs it itself at execution.
    function _trimAndSort(
        int96[] memory stems,
        uint256[] memory amounts,
        uint256 needed
    ) private pure {
        uint256 count;
        while (count < amounts.length && needed != 0) {
            amounts[count] = Math.min(amounts[count], needed);
            needed -= amounts[count++];
        }
        require(needed == 0 && count != 0, "Redemption: insufficient LP");
        assembly {
            mstore(stems, count)
            mstore(amounts, count)
        }
        for (uint256 i = 1; i < count; ++i) {
            int96 keyStem = stems[i];
            uint256 keyAmount = amounts[i];
            uint256 j = i;
            while (j != 0 && stems[j - 1] > keyStem) {
                stems[j] = stems[j - 1];
                amounts[j] = amounts[j - 1];
                --j;
            }
            stems[j] = keyStem;
            amounts[j] = keyAmount;
        }
    }
}
