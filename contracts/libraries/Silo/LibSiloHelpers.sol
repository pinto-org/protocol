// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IBeanstalk} from "contracts/interfaces/IBeanstalk.sol";
import {IWell, IERC20} from "contracts/interfaces/basin/IWell.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {ISiloRedemption} from "contracts/interfaces/ISiloRedemption.sol";
import {LibTransfer} from "contracts/libraries/Token/LibTransfer.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice The functions of the SiloHelpers contract that a withdrawal uses.
interface ISiloHelpers {
    function getWithdrawalPlan(
        address account,
        uint8[] memory tokenIndices,
        uint256 targetAmount,
        LibSiloHelpers.FilterParams memory filterParams
    ) external view returns (LibSiloHelpers.WithdrawalPlan memory plan);

    function isValidSlippage(address token, uint256 slippageRatio) external returns (bool);
}

/**
 * @title LibSiloHelpers
 * @author FordPinto, Frijo
 * @notice Library with helper functions for Silo operations
 */
library LibSiloHelpers {
    error CombinedLpExceedsSettleableReserves(address well, uint256 totalLp);

    // Same as in SiloHelpers. The two highest indices name a strategy instead of a token.
    uint8 private constant LOWEST_SEED_STRATEGY = type(uint8).max - 1;

    enum Mode {
        USE, // 0 - use low stalk deposits
        OMIT, // 1 - omit low stalk deposits
        USE_LAST // 2 - use low stalk deposits last
    }

    struct WithdrawalPlan {
        address[] sourceTokens;
        int96[][] stems;
        uint256[][] amounts;
        uint256[] availableBeans;
        uint256 totalAvailableBeans;
    }

    /**
     * @notice Filter parameters for deposits
     * @param maxGrownStalkPerBdv The maximum amount of grown stalk allowed to be used for the withdrawal, per bdv
     * @param minStem The minimum stem value to consider for withdrawal. Stems smaller than this are considered "high stalk" deposits and cannot be used.
     * @param excludeGerminatingDeposits Whether to exclude germinating deposits
     * @param excludeBean Whether to exclude beans
     * @param lowStalkDeposits how low stalk deposits are processed. USE (0), OMIT (1), USE_LAST (2).
     * @param lowGrownStalkPerBdv amount of grown stalk per bdv such that the deposit considered a "low stalk" deposit.
     * @param maxStem The maximum stem value to consider for withdrawal. Stems larger than this are considered "low stalk" deposits.
     * @dev lowStalkDeposits needed a way to handle low stalk deposits last for the convert bonus.
     */
    struct FilterParams {
        uint256 maxGrownStalkPerBdv;
        int96 minStem;
        bool excludeGerminatingDeposits;
        bool excludeBean;
        Mode lowStalkDeposits;
        uint256 lowGrownStalkPerBdv;
        int96 maxStem;
        int256 seedDifference;
    }

    // Struct to hold variables for the combineWithdrawalPlans function
    struct CombineWithdrawalPlansStruct {
        address[] tempSourceTokens;
        int96[][] tempStems;
        uint256[][] tempAmounts;
        uint256[] tempAvailableBeans;
        uint256 totalSourceTokens;
        address token;
        address beanToken;
        int96[] stems;
        uint256[] amounts;
    }

    /**
     * @notice Combines multiple withdrawal plans into a single plan
     * @dev This function aggregates the amounts used from each deposit across all plans
     * @param plans Array of withdrawal plans to combine
     * @return combinedPlan A single withdrawal plan that represents the total usage across all input plans
     */
    function combineWithdrawalPlans(
        WithdrawalPlan[] memory plans,
        IBeanstalk beanstalk
    ) external view returns (WithdrawalPlan memory combinedPlan) {
        if (plans.length == 0) {
            return combinedPlan;
        }

        IBeanstalk.WhitelistStatus[] memory whitelistStatuses = beanstalk.getWhitelistStatuses();

        // Initialize the struct with shared variables
        CombineWithdrawalPlansStruct memory vars;
        vars.beanToken = beanstalk.getBeanToken();

        // Initialize arrays for the combined plan with maximum possible size
        vars.tempSourceTokens = new address[](whitelistStatuses.length);
        vars.tempStems = new int96[][](whitelistStatuses.length);
        vars.tempAmounts = new uint256[][](whitelistStatuses.length);
        vars.tempAvailableBeans = new uint256[](whitelistStatuses.length);
        vars.totalSourceTokens = 0;

        // Initialize total available beans
        combinedPlan.totalAvailableBeans = 0;

        // Process each whitelisted token
        for (uint256 i = 0; i < whitelistStatuses.length; i++) {
            vars.token = whitelistStatuses[i].token;

            // Calculate maximum possible stems for this token
            uint256 maxPossibleStems = 0;
            for (uint256 j = 0; j < plans.length; j++) {
                for (uint256 k = 0; k < plans[j].sourceTokens.length; k++) {
                    if (plans[j].sourceTokens[k] == vars.token) {
                        maxPossibleStems += plans[j].stems[k].length;
                    }
                }
            }

            // Skip tokens with no stems
            if (maxPossibleStems == 0) {
                continue;
            }

            // Create arrays with maximum possible size
            vars.stems = new int96[](maxPossibleStems);
            vars.amounts = new uint256[](maxPossibleStems);
            uint256 seenStemsCount = 0;

            // Initialize availableBeans for this token
            vars.tempAvailableBeans[vars.totalSourceTokens] = 0;

            // Sum up amounts for each stem across all plans and calculate availableBeans
            for (uint256 j = 0; j < plans.length; j++) {
                for (uint256 k = 0; k < plans[j].sourceTokens.length; k++) {
                    if (plans[j].sourceTokens[k] == vars.token) {
                        // Add to availableBeans for this token
                        vars.tempAvailableBeans[vars.totalSourceTokens] += plans[j].availableBeans[
                            k
                        ];

                        // Process stems
                        for (uint256 l = 0; l < plans[j].stems[k].length; l++) {
                            int96 stem = plans[j].stems[k][l];
                            uint256 amount = plans[j].amounts[k][l];

                            // Find if we've seen this stem before
                            bool found = false;
                            for (uint256 m = 0; m < seenStemsCount; m++) {
                                if (vars.stems[m] == stem) {
                                    vars.amounts[m] += amount;
                                    found = true;
                                    break;
                                }
                            }

                            if (!found) {
                                vars.stems[seenStemsCount] = stem;
                                vars.amounts[seenStemsCount] = amount;
                                seenStemsCount++;
                            }
                        }
                    }
                }
            }

            // Skip tokens with no stems after processing
            if (seenStemsCount == 0) {
                continue;
            }

            // Sort stems in descending order
            for (uint256 j = 0; j < seenStemsCount - 1; j++) {
                for (uint256 k = 0; k < seenStemsCount - j - 1; k++) {
                    if (vars.stems[k] < vars.stems[k + 1]) {
                        (vars.stems[k], vars.stems[k + 1]) = (vars.stems[k + 1], vars.stems[k]);
                        (vars.amounts[k], vars.amounts[k + 1]) = (
                            vars.amounts[k + 1],
                            vars.amounts[k]
                        );
                    }
                }
            }

            // Update array lengths
            // Create local variables for assembly block
            int96[] memory stemsArray = vars.stems;
            uint256[] memory amountsArray = vars.amounts;

            assembly {
                mstore(stemsArray, seenStemsCount)
                mstore(amountsArray, seenStemsCount)
            }

            // Update the struct with the modified arrays
            vars.stems = stemsArray;
            vars.amounts = amountsArray;

            // Store token and its data
            vars.tempSourceTokens[vars.totalSourceTokens] = vars.token;
            vars.tempStems[vars.totalSourceTokens] = vars.stems;
            vars.tempAmounts[vars.totalSourceTokens] = vars.amounts;

            // Re-quote aggregate LP withdrawal so non-linear price impact cannot exceed executable output,
            // and reject merged LP amounts that would drain the Well's Pinto reserve at settlement.
            if (vars.token != vars.beanToken) {
                uint256 totalLp = 0;
                for (uint256 m = 0; m < seenStemsCount; m++) {
                    totalLp += vars.amounts[m];
                }
                if (totalLp == 0) {
                    vars.tempAvailableBeans[vars.totalSourceTokens] = 0;
                } else {
                    uint256 quoted = _quoteSettleableCombinedLp(
                        beanstalk,
                        vars.token,
                        vars.beanToken,
                        totalLp
                    );
                    vars.tempAvailableBeans[vars.totalSourceTokens] = Math.min(
                        vars.tempAvailableBeans[vars.totalSourceTokens],
                        quoted
                    );
                }
            }

            // Add to total available beans
            combinedPlan.totalAvailableBeans += vars.tempAvailableBeans[vars.totalSourceTokens];

            vars.totalSourceTokens++;
        }

        // Create the final arrays with the exact size needed
        combinedPlan.sourceTokens = new address[](vars.totalSourceTokens);
        combinedPlan.stems = new int96[][](vars.totalSourceTokens);
        combinedPlan.amounts = new uint256[][](vars.totalSourceTokens);
        combinedPlan.availableBeans = new uint256[](vars.totalSourceTokens);

        // Copy data to the final arrays
        for (uint256 i = 0; i < vars.totalSourceTokens; i++) {
            combinedPlan.sourceTokens[i] = vars.tempSourceTokens[i];
            combinedPlan.stems[i] = vars.tempStems[i];
            combinedPlan.amounts[i] = vars.tempAmounts[i];
            combinedPlan.availableBeans[i] = vars.tempAvailableBeans[i];
        }

        return combinedPlan;
    }

    function _quoteSettleableCombinedLp(
        IBeanstalk beanstalk,
        address well,
        address beanToken,
        uint256 totalLp
    ) private view returns (uint256 quoted) {
        uint256 totalSupply = IERC20(well).totalSupply();
        if (totalSupply == 0 || totalLp >= totalSupply) {
            revert CombinedLpExceedsSettleableReserves(well, totalLp);
        }

        uint256[] memory reserves = IWell(well).getReserves();
        uint256 beanIndex = beanstalk.getBeanIndex(IWell(well).tokens());
        if (beanIndex >= reserves.length || reserves[beanIndex] <= 1) {
            revert CombinedLpExceedsSettleableReserves(well, totalLp);
        }

        try IWell(well).getRemoveLiquidityOneTokenOut(totalLp, IERC20(beanToken)) returns (
            uint256 out
        ) {
            if (out == 0 || out >= reserves[beanIndex]) {
                revert CombinedLpExceedsSettleableReserves(well, totalLp);
            }
            quoted = out;
        } catch {
            revert CombinedLpExceedsSettleableReserves(well, totalLp);
        }

        (bool feeOk, bytes memory feeData) = well.staticcall(
            abi.encodeCall(IPintoFeeWell.getRemovePintoLiquidityFromProtocolOut, (totalLp))
        );
        if (feeOk && feeData.length >= 32) {
            uint256 grossOut = abi.decode(feeData, (uint256));
            if (grossOut >= reserves[beanIndex]) {
                revert CombinedLpExceedsSettleableReserves(well, totalLp);
            }
        }
    }

    /**
     * @notice Withdraws beans from multiple sources in order until the target amount is fulfilled
     * @dev Syncs the Wells and plans first. See {executeWithdrawalPlan} if there is a plan already.
     * @param beanstalk The protocol of the blueprint
     * @param siloHelpers The SiloHelpers of the blueprint, which plan and check prices
     * @param account The account to withdraw from
     * @param tokenIndices Array of indices corresponding to whitelisted tokens to try as sources.
     * Special cases when array length is 1:
     * - If value is LOWEST_PRICE_STRATEGY (uint8.max): Use tokens in ascending price order
     * - If value is LOWEST_SEED_STRATEGY (uint8.max - 1): Use tokens in ascending seed order
     * @param targetAmount The total amount of beans to withdraw
     * @param filterParams Contains minStem, excludeGerminatingDeposits, lowPriorityStemThreshold, excludeBean, and maxGrownStalkPerBdv
     * @param slippageRatio The price slippage ratio for a lp token withdrawal, between the instantaneous price and the current price
     * @param mode The transfer mode for sending tokens back to user
     * @return amountWithdrawn The total amount of beans withdrawn
     */
    function withdrawBeansFromSources(
        IBeanstalk beanstalk,
        ISiloHelpers siloHelpers,
        address account,
        uint8[] memory tokenIndices,
        uint256 targetAmount,
        FilterParams memory filterParams,
        uint256 slippageRatio,
        LibTransfer.To mode
    ) external returns (uint256 amountWithdrawn) {
        // Sync eligible candidate Wells BEFORE planning so stale pre-sync quotes cannot omit a
        // usable Well or revert before syncing.
        _syncCandidateWells(beanstalk, account, tokenIndices);
        WithdrawalPlan memory plan = siloHelpers.getWithdrawalPlan(
            account,
            tokenIndices,
            targetAmount,
            filterParams
        );
        uint256 maxSyncPasses = beanstalk.getWhitelistStatuses().length;
        for (uint256 pass = 0; pass < maxSyncPasses; pass++) {
            if (!_syncUnsyncedWells(beanstalk, plan.sourceTokens)) break;
            plan = siloHelpers.getWithdrawalPlan(account, tokenIndices, targetAmount, filterParams);
        }
        return executeWithdrawalPlan(beanstalk, siloHelpers, account, slippageRatio, mode, plan);
    }

    /**
     * @notice Withdraws the Deposits of a plan as beans
     * @dev Runs in the blueprint that calls it, so that the Diamond sees the blueprint as the caller.
     * The blueprint is the contract that the Tractor Pipe policy covers.
     * This is a delegatecall: SiloHelpers is only called, its storage is never read here.
     * The LP and Beans of a withdrawal pass through the blueprint. It burns all LP that it receives and
     * passes on what the Well paid out, so nothing stays there, and Beans it already held are not touched.
     * @param beanstalk The protocol of the blueprint
     * @param siloHelpers The SiloHelpers of the blueprint, which check prices
     * @param account The account to withdraw from
     * @param slippageRatio The price slippage ratio for a lp token withdrawal, between the instantaneous price and the current price
     * @param mode The transfer mode for sending tokens back to user
     * @param plan The withdrawal plan to use
     * @return amountWithdrawn The total amount of beans withdrawn
     */
    function executeWithdrawalPlan(
        IBeanstalk beanstalk,
        ISiloHelpers siloHelpers,
        address account,
        uint256 slippageRatio,
        LibTransfer.To mode,
        WithdrawalPlan memory plan
    ) public returns (uint256 amountWithdrawn) {
        address beanToken = beanstalk.getBeanToken();
        for (uint256 i = 0; i < plan.sourceTokens.length; i++) {
            // If source is bean token, withdraw directly
            if (plan.sourceTokens[i] == beanToken) {
                beanstalk.withdrawDeposits(beanToken, plan.stems[i], plan.amounts[i], mode);
                amountWithdrawn += plan.availableBeans[i];
            } else {
                // Check for price manipulation in the Well
                require(
                    siloHelpers.isValidSlippage(plan.sourceTokens[i], slippageRatio),
                    "Price manipulation detected"
                );
                amountWithdrawn += _withdrawLpAsBeans(beanstalk, beanToken, account, mode, plan, i);
            }
        }
    }

    /**
     * @notice Withdraws the Deposits of a plan as Pinto to the internal balance of the publisher, and
     * redeems LP without the fee of the Well.
     * @dev Internal for the same reason as in {executeWithdrawalPlan}: the blueprint itself must act.
     * @return received The increase of the publisher's internal balance
     */
    function redeemBeansFromSources(
        IBeanstalk beanstalk,
        ISiloHelpers siloHelpers,
        address account,
        uint256 slippageRatio,
        WithdrawalPlan memory plan
    ) internal returns (uint256 received) {
        // Outside of an order the hash is 1, and the user is the caller: the blueprint.
        require(
            uint256(beanstalk.getCurrentBlueprintHash()) > 1 && beanstalk.tractorUser() == account,
            "Redemption: active publisher required"
        );
        uint256 length = plan.sourceTokens.length;
        require(
            length != 0 &&
                length == plan.stems.length &&
                length == plan.amounts.length &&
                length == plan.availableBeans.length,
            "Redemption: invalid plan"
        );
        address beanToken = beanstalk.getBeanToken();
        uint256 beforeBalance = beanstalk.getInternalBalance(account, beanToken);
        for (uint256 i; i < length; ++i) {
            if (plan.sourceTokens[i] == beanToken) {
                beanstalk.withdrawDeposits(
                    beanToken,
                    plan.stems[i],
                    plan.amounts[i],
                    LibTransfer.To.INTERNAL
                );
            } else {
                require(
                    siloHelpers.isValidSlippage(plan.sourceTokens[i], slippageRatio),
                    "Price manipulation detected"
                );
                ISiloRedemption(address(beanstalk)).redeemDepositsToPinto(
                    plan.sourceTokens[i],
                    plan.stems[i],
                    plan.amounts[i],
                    plan.availableBeans[i],
                    block.timestamp,
                    LibTransfer.To.INTERNAL
                );
            }
        }
        received = beanstalk.getInternalBalance(account, beanToken) - beforeBalance;
        require(received >= plan.totalAvailableBeans, "Redemption: insufficient receipt");
    }

    /// @dev Withdraws the LP Deposits of source `i` and removes their liquidity as Beans.
    function _withdrawLpAsBeans(
        IBeanstalk beanstalk,
        address beanToken,
        address account,
        LibTransfer.To mode,
        WithdrawalPlan memory plan,
        uint256 i
    ) private returns (uint256 beansReceived) {
        address well = plan.sourceTokens[i];

        // First withdraw LP tokens to the user's internal balance
        beanstalk.withdrawDeposits(well, plan.stems[i], plan.amounts[i], LibTransfer.To.INTERNAL);

        // Calculate total amount of LP tokens to transfer
        uint256 totalLPAmount;
        for (uint256 j = 0; j < plan.amounts[i].length; j++) {
            totalLPAmount += plan.amounts[i][j];
        }

        // Transfer LP tokens to the blueprint's external balance
        beanstalk.transferInternalTokenFrom(
            IERC20(well),
            account,
            address(this),
            totalLPAmount, // Use the total sum of all amounts
            LibTransfer.To.EXTERNAL
        );

        // Then remove liquidity to get Beans. The Well burns the LP of its caller without an approval.
        beansReceived = IWell(well).removeLiquidityOneToken(
            totalLPAmount,
            IERC20(beanToken),
            plan.availableBeans[i],
            address(this),
            type(uint256).max
        );

        // Transfer from the blueprint's external balance to the user's internal/external balance depending on mode
        if (mode == LibTransfer.To.INTERNAL) {
            // approve spending of Beans from the blueprint's external balance
            IERC20(beanToken).approve(address(beanstalk), beansReceived);
            beanstalk.sendTokenToInternalBalance(beanToken, account, beansReceived);
        } else {
            IERC20(beanToken).transfer(account, beansReceived);
        }
    }

    function _syncCandidateWells(
        IBeanstalk beanstalk,
        address account,
        uint8[] memory tokenIndices
    ) private {
        if (tokenIndices.length == 0) return;
        address beanToken = beanstalk.getBeanToken();
        IBeanstalk.WhitelistStatus[] memory ws = beanstalk.getWhitelistStatuses();
        if (tokenIndices[0] >= LOWEST_SEED_STRATEGY) {
            for (uint256 i = 0; i < ws.length; i++) {
                if (ws[i].isWhitelisted)
                    _syncWellIfHeldAndUnsynced(beanstalk, beanToken, account, ws[i].token);
            }
        } else {
            for (uint256 i = 0; i < tokenIndices.length; i++) {
                if (tokenIndices[i] < ws.length) {
                    _syncWellIfHeldAndUnsynced(
                        beanstalk,
                        beanToken,
                        account,
                        ws[tokenIndices[i]].token
                    );
                }
            }
        }
    }

    function _syncWellIfHeldAndUnsynced(
        IBeanstalk beanstalk,
        address beanToken,
        address account,
        address well
    ) private {
        if (well == address(0) || well == beanToken) return;
        if (beanstalk.getTokenDepositIdsForAccountPrefix(account, well, 1).length == 0) return;
        _syncWellIfUnsynced(beanstalk, well);
    }

    function _syncUnsyncedWells(
        IBeanstalk beanstalk,
        address[] memory sourceTokens
    ) private returns (bool synced) {
        address beanToken = beanstalk.getBeanToken();
        for (uint256 i = 0; i < sourceTokens.length; i++) {
            address sourceToken = sourceTokens[i];
            if (sourceToken == address(0) || sourceToken == beanToken) continue;
            if (_syncWellIfUnsynced(beanstalk, sourceToken)) {
                synced = true;
            }
        }
    }

    function _syncWellIfUnsynced(IBeanstalk beanstalk, address sourceToken) private returns (bool) {
        IWell well = IWell(sourceToken);
        try well.tokens() returns (IERC20[] memory tokens) {
            try well.getReserves() returns (uint256[] memory reserves) {
                for (uint256 k = 0; k < tokens.length && k < reserves.length; k++) {
                    try tokens[k].balanceOf(sourceToken) returns (uint256 bal) {
                        if (bal != reserves[k]) {
                            try well.sync(address(beanstalk), 0) {
                                return true;
                            } catch {
                                return false;
                            }
                        }
                    } catch {
                        return false;
                    }
                }
            } catch {}
        } catch {}
        return false;
    }

    /**
     * @notice Returns a deposit filter with default values.
     * @param maxGrownStalkPerBdv The maximum grown stalk per BDV to filter deposits
     * @return FilterParams The default deposit filter parameters
     */
    function getDefaultFilterParams(
        uint256 maxGrownStalkPerBdv
    ) public pure returns (FilterParams memory) {
        return
            FilterParams({
                maxGrownStalkPerBdv: maxGrownStalkPerBdv,
                minStem: type(int96).min, // include all stems
                excludeGerminatingDeposits: false, // no germinating deposits are excluded
                excludeBean: false, // beans are included in the set of deposits.
                lowStalkDeposits: Mode.USE, // the contract will use the smallest stalk deposits normally
                lowGrownStalkPerBdv: 0, // no minimum grown stalk per bdv
                maxStem: type(int96).max, // include all stems
                seedDifference: 0 // no seed difference filter by default
            });
    }

    /**
     * @notice Checks if a deposit is already in an existing plan
     * @param token The token of the deposit
     * @param stem The stem of the deposit
     * @param amount The amount of the deposit
     * @param excludingPlan The plan to check against
     */
    function checkDepositInExistingPlan(
        address token,
        int96 stem,
        uint256 amount,
        WithdrawalPlan memory excludingPlan
    ) internal pure returns (uint256) {
        uint256 remainingAmount = amount;
        for (uint256 i; i < excludingPlan.sourceTokens.length; i++) {
            if (excludingPlan.sourceTokens[i] == token) {
                for (uint256 j; j < excludingPlan.stems[i].length; j++) {
                    if (excludingPlan.stems[i][j] == stem) {
                        // If the deposit was fully used in the existing plan, skip it
                        if (excludingPlan.amounts[i][j] >= amount) {
                            remainingAmount = 0;
                            break;
                        } else {
                            // Otherwise, subtract the used amount from the remaining amount
                            remainingAmount = amount - excludingPlan.amounts[i][j];
                            break;
                        }
                    }
                }
                if (remainingAmount == 0) return 0;
            }
        }
        return remainingAmount;
    }
}
