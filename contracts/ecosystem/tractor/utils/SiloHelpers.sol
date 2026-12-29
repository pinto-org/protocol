// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {IBeanstalk} from "contracts/interfaces/IBeanstalk.sol";
import {LibSiloHelpers, ISiloHelpers} from "contracts/libraries/Silo/LibSiloHelpers.sol";
import {Call, IWell, IERC20} from "contracts/interfaces/basin/IWell.sol";
import {IBeanstalkWellFunction} from "contracts/interfaces/basin/IBeanstalkWellFunction.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TractorHelpers} from "./TractorHelpers.sol";
import {IPriceManipulation} from "contracts/interfaces/IPriceManipulation.sol";

/**
 * @title SiloHelpers
 * @author FordPinto, Frijo
 * @notice Helper contract for Silo operations related to sorting deposits and managing their order
 */
contract SiloHelpers is ISiloHelpers {
    // Special token index values for withdrawal strategies
    uint8 public constant LOWEST_PRICE_STRATEGY = type(uint8).max;
    uint8 public constant LOWEST_SEED_STRATEGY = type(uint8).max - 1;

    IBeanstalk immutable beanstalk;
    TractorHelpers immutable tractorHelpers;
    IPriceManipulation immutable priceManipulation;
    address immutable beanToken;

    struct WithdrawLocalVars {
        address[] whitelistedTokens;
        uint256 remainingBeansNeeded;
        uint256 amountWithdrawn;
        int96[] stems;
        uint256[] amounts;
        uint256 availableAmount;
        uint256 lpNeeded;
        uint256 beansOut;
        // For valid source tracking
        address[] validSourceTokens;
        int96[][] validStems;
        uint256[][] validAmounts;
        uint256[] validAvailableBeans;
        uint256 validSourceCount;
        uint256 totalAvailableBeans;
        int96 minStem;
    }

    struct GetDepositStemsAndAmountsVars {
        uint256[] depositIds;
        int96 highestNonGerminatingStem;
        uint256 remainingBeansNeeded;
        uint256 currentIndex;
        uint256 availableAmount;
        int96 stem;
        int96 growthStem;
        uint256 depositAmount;
        uint256 remainingAmount;
        uint256 amountFromDeposit;
        int96[] lowStalkStems;
        uint256[] lowStalkAmounts;
        uint256 lowStalkCount;
    }

    /// @notice The Deposits a publisher restricts their plans to, by token. Empty means all.
    mapping(address => mapping(address => int96[])) public publisherStems;

    constructor(address _beanstalk, address _tractorHelpers, address _priceManipulation) {
        beanstalk = IBeanstalk(_beanstalk);
        tractorHelpers = TractorHelpers(_tractorHelpers);
        priceManipulation = IPriceManipulation(_priceManipulation);
        beanToken = beanstalk.getBeanToken();
    }

    /**
     * @notice Sorts all deposits for every token the user has and updates the sorted lists in Beanstalk
     * @param account The address of the account that owns the deposits
     * @return updatedTokens Array of tokens that had their sorted deposit lists updated
     */
    function sortDeposits(address account) external returns (address[] memory updatedTokens) {
        // Get all tokens the user has deposited
        address[] memory depositedTokens = getUserDepositedTokens(account);
        updatedTokens = new address[](depositedTokens.length);

        // Process each token
        for (uint256 i = 0; i < depositedTokens.length; i++) {
            address token = depositedTokens[i];

            // Get deposit IDs for this token
            uint256[] memory depositIds = beanstalk.getTokenDepositIdsForAccount(account, token);
            if (depositIds.length == 0) continue;

            // Sort deposits by stem in ascending order (required for updateSortedDepositIds)
            int96[] memory stems = _sortedStems(depositIds);
            for (uint256 j = 0; j < depositIds.length; j++) {
                depositIds[j] =
                    (depositIds[j] & ~uint256(type(uint96).max)) |
                    uint256(uint96(stems[j]));
            }

            // Update the sorted list in Beanstalk
            beanstalk.updateSortedDepositIds(account, token, depositIds);
            updatedTokens[i] = token;
        }

        return updatedTokens;
    }

    /**
     * @notice Gets the list of tokens that a user has deposited in the silo
     * @param account The address of the user
     * @return depositedTokens Array of token addresses that the user has deposited
     */
    function getUserDepositedTokens(
        address account
    ) public view returns (address[] memory depositedTokens) {
        address[] memory allWhitelistedTokens = getWhitelistStatusAddresses();

        // First, get the mow status for all tokens to check which ones have deposits
        IBeanstalk.MowStatus[] memory mowStatuses = beanstalk.getMowStatus(
            account,
            allWhitelistedTokens
        );

        // Fill the array with tokens that have deposits (bdv > 0)
        depositedTokens = new address[](mowStatuses.length);
        uint256 index = 0;
        for (uint256 i = 0; i < mowStatuses.length; i++) {
            if (mowStatuses[i].bdv > 0) {
                depositedTokens[index] = allWhitelistedTokens[i];
                index++;
            }
        }
        assembly {
            mstore(depositedTokens, index)
        }
    }

    /**
     * @notice Returns a plan for withdrawing beans from multiple sources
     * @param account The account to withdraw from
     * @param tokenIndices Array of indices corresponding to whitelisted tokens to try as sources.
     * Special cases when array length is 1:
     * - If value is LOWEST_PRICE_STRATEGY (uint8.max): Use tokens in ascending price order
     * - If value is LOWEST_SEED_STRATEGY (uint8.max - 1): Use tokens in ascending seed order
     * @param targetAmount The total amount of beans to withdraw
     * @param filterParams Contains minStem, excludeGerminatingDeposits, lowPriorityStemThreshold, excludeBean, and maxGrownStalkPerBdv
     * @param excludingPlan Optional plan containing deposits that have been partially used. The function will account for remaining amounts in these deposits.
     * @return plan The withdrawal plan containing source tokens, stems, amounts, and available beans
     */
    function getWithdrawalPlanExcludingPlan(
        address account,
        uint8[] memory tokenIndices,
        uint256 targetAmount,
        LibSiloHelpers.FilterParams memory filterParams,
        LibSiloHelpers.WithdrawalPlan memory excludingPlan
    ) public view returns (LibSiloHelpers.WithdrawalPlan memory plan) {
        require(tokenIndices.length > 0, "Must provide at least one source token");
        require(targetAmount > 0, "Must withdraw non-zero amount");

        WithdrawLocalVars memory vars;
        vars.whitelistedTokens = getWhitelistStatusAddresses();
        vars.remainingBeansNeeded = targetAmount;

        // Handle strategy cases when firsrt element is a strategy
        if (tokenIndices[0] == LOWEST_SEED_STRATEGY) {
            // Use ascending seeds strategy, which applies the seed difference itself
            (tokenIndices, ) = tractorHelpers.getTokensAscendingSeedsWithDifference(
                filterParams.excludeBean,
                filterParams.seedDifference
            );
        } else {
            if (tokenIndices[0] == LOWEST_PRICE_STRATEGY) {
                // Use ascending price strategy. The price ordering does not check seeds,
                // so the seed difference filter below still applies to it.
                (tokenIndices, ) = tractorHelpers.getTokensAscendingPrice(filterParams.excludeBean);
            }
            if (filterParams.seedDifference != 0) {
                tokenIndices = filterBySeedDifference(
                    tokenIndices,
                    vars.whitelistedTokens,
                    filterParams.seedDifference
                );
            }
        }

        vars.validSourceTokens = new address[](tokenIndices.length);
        vars.validStems = new int96[][](tokenIndices.length);
        vars.validAmounts = new uint256[][](tokenIndices.length);
        vars.validAvailableBeans = new uint256[](tokenIndices.length);
        vars.validSourceCount = 0;
        vars.totalAvailableBeans = 0;

        // Try each source token in order until we fulfill the target amount
        for (uint256 i = 0; i < tokenIndices.length && vars.remainingBeansNeeded > 0; i++) {
            require(tokenIndices[i] < vars.whitelistedTokens.length, "Invalid token index");

            address sourceToken = vars.whitelistedTokens[tokenIndices[i]];
            if (filterParams.excludeBean && sourceToken == beanToken) continue;

            int96 stemTip = beanstalk.stemTipForToken(sourceToken);
            // Calculate minimum stem tip from grown stalk for this token.
            // note: in previous version, `maxGrownStalkPerBdv` assumed that 1 BDV = 1e6.
            // This is not correct and should be noted if UIs uses previous blueprint functions.
            filterParams.minStem = _subStemClamped(stemTip, filterParams.maxGrownStalkPerBdv);
            filterParams.maxStem = _subStemClamped(stemTip, filterParams.lowGrownStalkPerBdv);

            // If source is bean token, calculate direct withdrawal
            if (sourceToken == beanToken) {
                (
                    vars.stems,
                    vars.amounts,
                    vars.availableAmount
                ) = getDepositStemsAndAmountsToWithdraw(
                    account,
                    sourceToken,
                    vars.remainingBeansNeeded,
                    filterParams,
                    excludingPlan
                );

                // Skip if no beans available from this source
                if (vars.availableAmount == 0) continue;

                // Update remainingBeansNeeded based on the amount available
                vars.remainingBeansNeeded = vars.remainingBeansNeeded - vars.availableAmount;

                // Add to valid sources
                vars.validSourceTokens[vars.validSourceCount] = sourceToken;
                vars.validStems[vars.validSourceCount] = vars.stems;
                vars.validAmounts[vars.validSourceCount] = vars.amounts;
                vars.validAvailableBeans[vars.validSourceCount] = vars.availableAmount;
                vars.totalAvailableBeans += vars.availableAmount;
                vars.validSourceCount++;
            } else {
                // Skip empty LP sources immediately with zero Well calls.
                if (
                    beanstalk.getTokenDepositIdsForAccountPrefix(account, sourceToken, 1).length ==
                    0
                ) {
                    continue;
                }

                // Fast path: invert target Beans first so getDepositStemsAndAmountsToWithdraw
                // stops early once enough LP crates are gathered. Only fall back to capping at the
                // Well's maximum settleable LP amount if the inverse reverts (e.g., target > Well Bean reserves).
                uint256 lpTarget;
                bool usedMaxSettleable;
                try
                    tractorHelpers.getLPTokensToWithdrawForBeans(
                        vars.remainingBeansNeeded,
                        sourceToken
                    )
                returns (uint256 lpNeeded) {
                    if (lpNeeded == 0) continue;
                    lpTarget = lpNeeded;
                } catch {
                    lpTarget = _maxSettleableLp(sourceToken);
                    if (lpTarget == 0) continue;
                    usedMaxSettleable = true;
                }

                (
                    vars.stems,
                    vars.amounts,
                    vars.availableAmount
                ) = getDepositStemsAndAmountsToWithdraw(
                    account,
                    sourceToken,
                    lpTarget,
                    filterParams,
                    excludingPlan
                );

                // Skip if no eligible LP available from this source
                if (vars.availableAmount == 0) continue;

                (bool quoteOk, uint256 quoted) = _quoteSettleableLpExit(
                    sourceToken,
                    vars.availableAmount
                );
                if (!quoteOk && !usedMaxSettleable) {
                    uint256 maxLp = _maxSettleableLp(sourceToken);
                    if (maxLp > 0 && maxLp < vars.availableAmount) {
                        _trimStemsAndAmounts(vars.stems, vars.amounts, maxLp);
                        vars.availableAmount = maxLp;
                        (quoteOk, quoted) = _quoteSettleableLpExit(
                            sourceToken,
                            vars.availableAmount
                        );
                    }
                }
                if (!quoteOk) continue;

                uint256 beansAvailable = quoted > vars.remainingBeansNeeded
                    ? vars.remainingBeansNeeded
                    : quoted;

                vars.remainingBeansNeeded = vars.remainingBeansNeeded - beansAvailable;

                // Add to valid sources
                vars.validSourceTokens[vars.validSourceCount] = sourceToken;
                vars.validStems[vars.validSourceCount] = vars.stems;
                vars.validAmounts[vars.validSourceCount] = vars.amounts;
                vars.validAvailableBeans[vars.validSourceCount] = beansAvailable;
                vars.totalAvailableBeans += beansAvailable;
                vars.validSourceCount++;
            }
        }

        require(vars.totalAvailableBeans != 0, "No beans available");

        // Now create the final plan with correctly sized arrays
        plan.sourceTokens = new address[](vars.validSourceCount);
        plan.stems = new int96[][](vars.validSourceCount);
        plan.amounts = new uint256[][](vars.validSourceCount);
        plan.availableBeans = new uint256[](vars.validSourceCount);
        plan.totalAvailableBeans = vars.totalAvailableBeans;

        // Copy valid sources to the final plan
        for (uint256 i = 0; i < vars.validSourceCount; i++) {
            plan.sourceTokens[i] = vars.validSourceTokens[i];
            plan.stems[i] = vars.validStems[i];
            plan.amounts[i] = vars.validAmounts[i];
            plan.availableBeans[i] = vars.validAvailableBeans[i];
        }

        return plan;
    }

    /**
     * @notice Keeps only the token indices whose seeds satisfy `seedDifference` relative to Bean.
     * @dev Reverts if no token passes, so a signed seed condition is never silently ignored.
     */
    function filterBySeedDifference(
        uint8[] memory tokenIndices,
        address[] memory whitelistedTokens,
        int256 seedDifference
    ) internal view returns (uint8[] memory filteredTokenIndices) {
        uint256 beanSeeds = beanstalk.getSeedsForToken(beanToken);
        filteredTokenIndices = new uint8[](tokenIndices.length);
        uint256 index = 0;
        for (uint256 i = 0; i < tokenIndices.length; i++) {
            require(tokenIndices[i] < whitelistedTokens.length, "Invalid token index");
            uint256 tokenSeeds = beanstalk.getSeedsForToken(whitelistedTokens[tokenIndices[i]]);
            if (tractorHelpers.checkForSeedDifference(tokenSeeds, beanSeeds, seedDifference)) {
                filteredTokenIndices[index] = tokenIndices[i];
                index++;
            }
        }
        // if index is 0, then all tokens failed the seed difference check.
        require(index > 0, "Convert Up Blueprint: Invalid Seed difference.");
        assembly {
            mstore(filteredTokenIndices, index)
        }
    }

    /**
     * @notice Returns a plan for withdrawing beans from multiple sources
     * @param account The account to withdraw from
     * @param tokenIndices Array of indices corresponding to whitelisted tokens to try as sources.
     * Special cases when array length is 1:
     * - If value is LOWEST_PRICE_STRATEGY (uint8.max): Use tokens in ascending price order
     * - If value is LOWEST_SEED_STRATEGY (uint8.max - 1): Use tokens in ascending seed order
     * @param targetAmount The total amount of beans to withdraw
     * @param filterParams Contains minStem, excludeGerminatingDeposits, lowPriorityStemThreshold, excludeBean, and maxGrownStalkPerBdv
     * @return plan The withdrawal plan containing source tokens, stems, amounts, and available beans
     */
    function getWithdrawalPlan(
        address account,
        uint8[] memory tokenIndices,
        uint256 targetAmount,
        LibSiloHelpers.FilterParams memory filterParams
    ) public view override returns (LibSiloHelpers.WithdrawalPlan memory plan) {
        LibSiloHelpers.WithdrawalPlan memory emptyPlan;
        return
            getWithdrawalPlanExcludingPlan(
                account,
                tokenIndices,
                targetAmount,
                filterParams,
                emptyPlan
            );
    }

    /**
     * @notice Returns arrays of stems and amounts for all deposits, sorted by stem in descending order
     * @dev Convenience function that uses default filter parameters (no exclusions, all deposits high priority)
     * @param account The address of the account that owns the deposits
     * @param token The token to get deposits for
     * @param amount The amount of tokens to withdraw
     * @param minStem The minimum stem value to consider for withdrawal
     * @return stems Array of stems in descending order
     * @return amounts Array of corresponding amounts for each stem
     * @return availableAmount The total amount available to withdraw (may be less than requested amount)
     */
    function getDepositStemsAndAmountsToWithdraw(
        address account,
        address token,
        uint256 amount,
        int96 minStem
    )
        public
        view
        returns (int96[] memory stems, uint256[] memory amounts, uint256 availableAmount)
    {
        LibSiloHelpers.FilterParams memory filterParams = LibSiloHelpers.getDefaultFilterParams(
            uint256(int256(type(int96).max))
        );
        filterParams.minStem = minStem;
        LibSiloHelpers.WithdrawalPlan memory emptyPlan;
        return getDepositStemsAndAmountsToWithdraw(account, token, amount, filterParams, emptyPlan);
    }

    /**
     * @notice Returns arrays of stems and amounts for all deposits, with priority-based ordering
     * @dev Processes high priority deposits first (stem <= lowPriorityStemThreshold), then low priority deposits
     * @param account The address of the account that owns the deposits
     * @param token The token to get deposits for
     * @param amount The amount of tokens to withdraw
     * @param filterParams Contains minStem, excludeGerminatingDeposits, lowPriorityStemThreshold, excludeBean, and maxGrownStalkPerBdv
     * @param excludingPlan Optional plan containing deposits that have been partially used. The function will account for remaining amounts in these deposits.
     * @return stems Array of stems in priority order (high priority first, then low priority, both in descending order)
     * @return amounts Array of corresponding amounts for each stem
     * @return availableAmount The total amount available to withdraw (may be less than requested amount)
     */
    function getDepositStemsAndAmountsToWithdraw(
        address account,
        address token,
        uint256 amount,
        LibSiloHelpers.FilterParams memory filterParams,
        LibSiloHelpers.WithdrawalPlan memory excludingPlan
    )
        public
        view
        returns (int96[] memory stems, uint256[] memory amounts, uint256 availableAmount)
    {
        GetDepositStemsAndAmountsVars memory vars;
        vars.depositIds = _plannedDepositIds(account, token);
        if (vars.depositIds.length == 0) return (new int96[](0), new uint256[](0), 0);

        // Get the highest non-germinating stem for the token if needed
        if (filterParams.excludeGerminatingDeposits) {
            vars.highestNonGerminatingStem = beanstalk.getHighestNonGerminatingStem(token);
        }

        // Initialize arrays with max possible size
        stems = new int96[](vars.depositIds.length);
        amounts = new uint256[](vars.depositIds.length);

        // if we are using the smallest stalk deposits, initialize an additional
        // temporary array to store the stems and amounts
        if (filterParams.lowStalkDeposits == LibSiloHelpers.Mode.USE_LAST) {
            vars.lowStalkStems = new int96[](vars.depositIds.length);
            vars.lowStalkAmounts = new uint256[](vars.depositIds.length);
        }

        // Track state
        vars.remainingBeansNeeded = amount;
        vars.currentIndex = 0;
        vars.availableAmount = 0;

        // Unpack stems and verify whether depositIds are already sorted ascending.
        // If unsorted (e.g., after swap-and-pop removal), build a max-heap in O(N)
        // and lazily pop highest stems first in O(log N) per deposit visited.
        uint256 numDeposits = vars.depositIds.length;
        (int96[] memory depositStems, bool isAscending) = _unpackStems(vars.depositIds);

        // Process deposits in strict descending stem order (highest stem to lowest)
        for (uint256 remaining = numDeposits; remaining > 0; remaining--) {
            if (isAscending) {
                vars.stem = depositStems[remaining - 1];
            } else {
                vars.stem = depositStems[0];
                if (remaining > 1) {
                    depositStems[0] = depositStems[remaining - 1];
                    _siftDown(depositStems, 0, remaining - 1);
                }
            }

            // Skip the deposit if it is germinating and excludeGerminatingDeposits is true. Check this
            // first, as it needs no external call.
            if (
                filterParams.excludeGerminatingDeposits &&
                vars.stem > vars.highestNonGerminatingStem
            ) {
                continue;
            }
            // Skip the deposit if its exact growth exceeds the requested limit.
            vars.growthStem = _growthStem(account, token, vars.stem);
            if (vars.growthStem < filterParams.minStem) continue;

            vars.depositAmount = _depositAmount(account, token, vars.stem);

            // if the deposit is a low stalk deposit, check if we want to use the low stalk deposits last.
            if (
                filterParams.lowStalkDeposits != LibSiloHelpers.Mode.USE &&
                vars.growthStem > filterParams.maxStem
            ) {
                // add the deposit to the low stalk deposits array if we want to use the low stalk deposits last.
                if (filterParams.lowStalkDeposits == LibSiloHelpers.Mode.USE_LAST) {
                    vars.lowStalkStems[vars.lowStalkCount] = vars.stem;
                    vars.lowStalkAmounts[vars.lowStalkCount] = vars.depositAmount;
                    vars.lowStalkCount++;
                }
                // skip if we don't want to use low stalk deposits.
                continue;
            }

            // Check if this deposit is in the existing plan and calculate remaining amount
            vars.remainingAmount = LibSiloHelpers.checkDepositInExistingPlan(
                token,
                vars.stem,
                vars.depositAmount,
                excludingPlan
            );

            // Skip if no remaining amount available
            if (vars.remainingAmount == 0) continue;

            // Calculate amount to take from this deposit
            vars.amountFromDeposit = vars.remainingAmount;
            if (vars.remainingAmount > vars.remainingBeansNeeded) {
                vars.amountFromDeposit = vars.remainingBeansNeeded;
            }

            stems[vars.currentIndex] = vars.stem;
            amounts[vars.currentIndex] = vars.amountFromDeposit;
            vars.availableAmount += vars.amountFromDeposit;
            vars.remainingBeansNeeded -= vars.amountFromDeposit;
            vars.currentIndex++;

            if (vars.remainingBeansNeeded == 0) break;
        }

        // if the user wants to use the low stalk deposits last, and there are remaining beans needed,
        // and there are low stalk deposits, process them.
        if (
            filterParams.lowStalkDeposits == LibSiloHelpers.Mode.USE_LAST &&
            vars.remainingBeansNeeded > 0 &&
            vars.lowStalkCount > 0
        ) {
            // (stems and amounts are ordered backwards from the previous for loop, and thus does
            // not need to loop backwards).
            for (uint256 i = 0; i < vars.lowStalkCount && vars.remainingBeansNeeded > 0; i++) {
                vars.stem = vars.lowStalkStems[i];
                vars.depositAmount = vars.lowStalkAmounts[i];

                // Check against existing plan
                vars.remainingAmount = LibSiloHelpers.checkDepositInExistingPlan(
                    token,
                    vars.stem,
                    vars.depositAmount,
                    excludingPlan
                );

                if (vars.remainingAmount == 0) continue;

                vars.amountFromDeposit = vars.remainingAmount;
                if (vars.remainingAmount > vars.remainingBeansNeeded) {
                    vars.amountFromDeposit = vars.remainingBeansNeeded;
                }

                stems[vars.currentIndex] = vars.stem;
                amounts[vars.currentIndex] = vars.amountFromDeposit;
                vars.availableAmount += vars.amountFromDeposit;
                vars.remainingBeansNeeded -= vars.amountFromDeposit;
                vars.currentIndex++;

                if (vars.remainingBeansNeeded == 0) break;
            }
        }

        // Set the length of the arrays
        uint256 currentIndex = vars.currentIndex;
        assembly {
            mstore(stems, currentIndex)
            mstore(amounts, currentIndex)
        }

        return (stems, amounts, vars.availableAmount);
    }

    /**
     * @notice Returns the index of a token in the whitelisted tokens array
     * @dev Returns 0 for the bean token, otherwise returns the index in the whitelisted tokens array
     * @param token The token to get the index for
     * @return index The index of the token (0 for bean token, otherwise index in whitelisted tokens array)
     */
    function getTokenIndex(address token) public view returns (uint8 index) {
        // This relies on the assumption that the Bean token is whitelisted first
        if (token == beanToken) {
            return 0;
        }
        address[] memory whitelistedTokens = getWhitelistStatusAddresses();
        for (uint256 i = 0; i < whitelistedTokens.length; i++) {
            if (whitelistedTokens[i] == token) {
                return uint8(i);
            }
        }
        revert("Token not found");
    }

    /**
     * @notice Returns the total amount of Beans available from a given token
     * @param account The address of the account that owns the deposits
     * @param token The token to calculate available beans from (either Bean or LP token)
     * @return beanAmountAvailable The amount of Beans available if token is Bean, or the amount of
     * Beans that would be received from removing all LP if token is an LP token
     */
    function getBeanAmountAvailable(
        address account,
        address token
    ) external view returns (uint256 beanAmountAvailable) {
        // Get total amount deposited
        (, uint256[] memory amounts) = getSortedDeposits(account, token);
        uint256 totalAmount;
        for (uint256 i = 0; i < amounts.length; i++) {
            totalAmount += amounts[i];
        }

        // If token is Bean, return total amount
        if (token == beanToken) {
            return totalAmount;
        }

        // If token is LP and we have deposits, calculate Bean amount from LP
        if (totalAmount > 0) {
            return IWell(token).getRemoveLiquidityOneTokenOut(totalAmount, IERC20(beanToken));
        }

        return 0;
    }

    /**
     * @notice Restricts the caller's withdrawal plans in `token` to the Deposits at `stems`.
     * @dev A plan reads Deposits one by one. A publisher with very many Deposits can name the ones
     * to use instead.
     * Plans then find nothing once those are spent. Pass an empty array to use all Deposits again.
     * @param stems The stems to use. Each stem must appear once.
     */
    function setPublisherStems(address token, int96[] calldata stems) external {
        publisherStems[msg.sender][token] = stems;
    }

    function _plannedDepositIds(
        address account,
        address token
    ) private view returns (uint256[] memory ids) {
        int96[] memory stems = publisherStems[account][token];
        if (stems.length == 0) return beanstalk.getTokenDepositIdsForAccount(account, token);
        ids = new uint256[](stems.length);
        for (uint256 i; i < stems.length; i++) ids[i] = uint256(uint96(stems[i]));
    }

    /// @dev Maturity stems can differ from historical Grown after Group Convert.
    function _growthStem(address account, address token, int96 stem) private view returns (int96) {
        (, uint256 bdv) = beanstalk.getDeposit(account, token, stem);
        if (bdv == 0) return stem;
        return
            beanstalk.stemTipForToken(token) -
            SafeCast.toInt96(
                SafeCast.toInt256(beanstalk.grownStalkForDeposit(account, token, stem) / bdv)
            );
    }

    function _depositAmount(
        address account,
        address token,
        int96 stem
    ) private view returns (uint256 amount) {
        (amount, ) = beanstalk.getDeposit(account, token, stem);
    }

    function _subStemClamped(int96 stemTip, uint256 delta) private pure returns (int96) {
        uint256 clampedDelta = delta > uint256(type(uint96).max)
            ? uint256(type(uint96).max)
            : delta;
        int256 result = int256(stemTip) - int256(clampedDelta);
        return result < type(int96).min ? type(int96).min : int96(result);
    }

    /// @dev The stems of `depositIds`, in ascending order or as a max-heap.
    function _unpackStems(
        uint256[] memory depositIds
    ) private pure returns (int96[] memory stems, bool isAscending) {
        uint256 length = depositIds.length;
        stems = new int96[](length);
        isAscending = true;
        for (uint256 i; i < length; i++) {
            stems[i] = int96(uint96(depositIds[i]));
            if (i > 0 && stems[i - 1] > stems[i]) isAscending = false;
        }
        if (isAscending) return (stems, true);
        for (uint256 i = length / 2; i > 0; i--) _siftDown(stems, i - 1, length);
    }

    /// @dev The stems of `depositIds` in ascending order. Uses a heap, so that the cost stays low for
    /// accounts with many Deposits.
    function _sortedStems(uint256[] memory depositIds) private pure returns (int96[] memory stems) {
        bool isAscending;
        (stems, isAscending) = _unpackStems(depositIds);
        if (isAscending) return stems;
        for (uint256 end = stems.length; end > 1; end--) {
            (stems[0], stems[end - 1]) = (stems[end - 1], stems[0]);
            _siftDown(stems, 0, end - 1);
        }
    }

    function _siftDown(int96[] memory heap, uint256 start, uint256 size) private pure {
        uint256 root = start;
        while (true) {
            uint256 left = (root << 1) + 1;
            if (left >= size) break;
            uint256 largest = root;
            if (heap[left] > heap[largest]) {
                largest = left;
            }
            uint256 right = left + 1;
            if (right < size && heap[right] > heap[largest]) {
                largest = right;
            }
            if (largest == root) break;
            (heap[root], heap[largest]) = (heap[largest], heap[root]);
            root = largest;
        }
    }

    function _maxSettleableLp(address well) private view returns (uint256) {
        uint256 totalSupply = IERC20(well).totalSupply();
        if (totalSupply <= 1) return 0;

        uint256[] memory reserves = IWell(well).getReserves();
        uint256 beanIndex = beanstalk.getBeanIndex(IWell(well).tokens());
        if (beanIndex >= reserves.length || reserves[beanIndex] <= 1) return 0;

        Call memory wf = IWell(well).wellFunction();
        try IBeanstalkWellFunction(wf.target).calcLpTokenSupply(reserves, wf.data) returns (
            uint256 curveBefore
        ) {
            if (curveBefore == 0) return 0;
            uint256[] memory floorReserves = new uint256[](reserves.length);
            for (uint256 i = 0; i < reserves.length; i++) {
                floorReserves[i] = reserves[i];
            }
            // Leave a small raw Pinto cushion so curve rounding and fee burn cannot zero reserves[0].
            floorReserves[beanIndex] = reserves[beanIndex] > 4 ? 4 : 1;
            try
                IBeanstalkWellFunction(wf.target).calcLpTokenSupply(floorReserves, wf.data)
            returns (uint256 curveAfter) {
                if (curveAfter >= curveBefore) return 0;
                uint256 maxLp = Math.mulDiv(totalSupply, curveBefore - curveAfter, curveBefore);
                return maxLp >= totalSupply ? totalSupply - 1 : maxLp;
            } catch {
                return 0;
            }
        } catch {
            return 0;
        }
    }

    function _quoteSettleableLpExit(
        address well,
        uint256 lpAmount
    ) private view returns (bool ok, uint256 quoted) {
        uint256 totalSupply = IERC20(well).totalSupply();
        if (totalSupply == 0 || lpAmount == 0 || lpAmount >= totalSupply) {
            return (false, 0);
        }

        uint256[] memory reserves = IWell(well).getReserves();
        uint256 beanIndex = beanstalk.getBeanIndex(IWell(well).tokens());
        if (beanIndex >= reserves.length || reserves[beanIndex] <= 1) {
            return (false, 0);
        }

        try IWell(well).getRemoveLiquidityOneTokenOut(lpAmount, IERC20(beanToken)) returns (
            uint256 out
        ) {
            if (out == 0 || out >= reserves[beanIndex]) return (false, 0);
            quoted = out;
        } catch {
            return (false, 0);
        }

        // On PintoFeeWell, settlement also burns the withheld fee in Pinto via _burnFeeToCurve,
        // reducing reserves[0] by the gross pre-fee removal amount. Ensure reserves[0] stays > 0.
        (bool feeOk, bytes memory feeData) = well.staticcall(
            abi.encodeCall(IPintoFeeWell.getRemovePintoLiquidityFromProtocolOut, (lpAmount))
        );
        if (feeOk && feeData.length >= 32) {
            uint256 grossOut = abi.decode(feeData, (uint256));
            if (grossOut >= reserves[beanIndex]) return (false, 0);
        }

        return (true, quoted);
    }

    function _trimStemsAndAmounts(
        int96[] memory stems,
        uint256[] memory amounts,
        uint256 targetLp
    ) private pure {
        uint256 remaining = targetLp;
        uint256 count = 0;
        while (count < amounts.length && remaining > 0) {
            if (amounts[count] > remaining) {
                amounts[count] = remaining;
                remaining = 0;
            } else {
                remaining -= amounts[count];
            }
            count++;
        }
        assembly {
            mstore(stems, count)
            mstore(amounts, count)
        }
    }

    /**
     * @notice Returns arrays of stems and amounts for all deposits, sorted by stem in descending order
     * @param account The address of the account that owns the deposits
     * @param token The token to get deposits for
     * @return stems Array of stems in descending order
     * @return amounts Array of corresponding amounts for each stem
     */
    function getSortedDeposits(
        address account,
        address token
    ) public view returns (int96[] memory stems, uint256[] memory amounts) {
        uint256[] memory depositIds = beanstalk.getTokenDepositIdsForAccount(account, token);
        if (depositIds.length == 0) revert("No deposits");

        int96[] memory ascending = _sortedStems(depositIds);
        stems = new int96[](depositIds.length);
        amounts = new uint256[](depositIds.length);
        for (uint256 i = 0; i < depositIds.length; i++) {
            stems[i] = ascending[depositIds.length - 1 - i];
            amounts[i] = _depositAmount(account, token, stems[i]);
        }
    }

    /**
     * @notice Helper function to get the address and stem from a deposit ID
     * @dev This is a copy of LibBytes.unpackAddressAndStem for gas purposes
     * @param depositId The ID of the deposit to get the address and stem for
     * @return token The address of the token
     * @return stem The stem value of the deposit
     */
    function getAddressAndStem(uint256 depositId) public pure returns (address token, int96 stem) {
        return (address(uint160(depositId >> 96)), int96(int256(depositId)));
    }

    /**
     * @notice Returns the addresses of all whitelisted tokens, even those that have been Dewhitelisted
     * @return addresses The addresses of all whitelisted tokens
     */
    function getWhitelistStatusAddresses() public view returns (address[] memory) {
        IBeanstalk.WhitelistStatus[] memory whitelistStatuses = beanstalk.getWhitelistStatuses();
        address[] memory addresses = new address[](whitelistStatuses.length);
        for (uint256 i = 0; i < whitelistStatuses.length; i++) {
            addresses[i] = whitelistStatuses[i].token;
        }
        return addresses;
    }

    /**
     * @notice Wrapper function to call PriceManipulation.isValidSlippage.
     * @dev See {PriceManipulation.isValidSlippage} for more details.
     */
    function isValidSlippage(
        address token,
        uint256 slippageRatio
    ) external override returns (bool) {
        return priceManipulation.isValidSlippage(IWell(token), slippageRatio);
    }
}
