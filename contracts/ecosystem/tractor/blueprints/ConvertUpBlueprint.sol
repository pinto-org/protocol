// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LibTransfer} from "contracts/libraries/Token/LibTransfer.sol";
import {BlueprintBase} from "contracts/ecosystem/BlueprintBase.sol";
import {BeanstalkPrice} from "../../price/BeanstalkPrice.sol";
import {LibSiloHelpers} from "contracts/libraries/Silo/LibSiloHelpers.sol";
import {LibConvertData} from "contracts/libraries/Convert/LibConvertData.sol";
import {ReservesType} from "../../price/WellPrice.sol";
import {IWell, IERC20} from "contracts/interfaces/basin/IWell.sol";
import {SiloHelpers} from "../utils/SiloHelpers.sol";
import {TractorHelpers} from "../utils/TractorHelpers.sol";

/**
 * @title ConvertUpBlueprint
 * @author FordPinto, Frijo
 * @notice Contract for converting up with Tractor, with a number of conditions
 * @dev This contract always converts up to Bean token (stored as immutable from BlueprintBase)
 */
contract ConvertUpBlueprint is BlueprintBase {
    /**
     * @notice Event emitted when a convert up order is complete, or no longer executable due to remaining bdv being less than min convert per season
     * @param blueprintHash The hash of the blueprint
     * @param publisher The address of the publisher
     * @param totalAmountConverted The total amount of beans that was converted across all executions
     * @param beansUnfulfilled The amount of beans that were not converted
     */
    event ConvertUpOrderComplete(
        bytes32 indexed blueprintHash,
        address indexed publisher,
        uint256 totalAmountConverted,
        uint256 beansUnfulfilled
    );

    /**
     * @notice Struct to hold local variables for the convert up operation to avoid stack too deep errors
     * @param orderHash Hash of the current blueprint order
     * @param account Address of the user's account (current Tractor user), not operator
     * @param tipAddress Address to send tip to
     * @param beansLeftToConvert Amount of beans left to convert from the total
     * @param beansToConvertThisExecution Amount of beans to convert in this execution
     * @param amountBeansConverted Amount of beans actually converted
     * @param withdrawalPlan Plan for withdrawing tokens for conversion
     */
    struct ConvertUpLocalVars {
        bytes32 orderHash;
        address account;
        address tipAddress;
        uint256 beansLeftToConvert;
        uint256 beansToConvertThisExecution;
        uint256 amountBeansConverted;
        uint256 bonusStalkPerBdv;
        LibSiloHelpers.WithdrawalPlan withdrawalPlan;
    }

    struct ConvertUpPlanVars {
        address[] whitelistedTokens;
        bool[] seen;
        uint256 remainingBeansNeeded;
        address[] validSourceTokens;
        int96[][] validStems;
        uint256[][] validAmounts;
        uint256[] validAvailableBeans;
        uint256 validSourceCount;
        uint256 totalAvailableBeans;
    }

    /**
     * @notice Main struct for convert up blueprint
     * @param convertUpParams Parameters related to converting up
     * @param opParams Parameters related to operators
     */
    struct ConvertUpBlueprintStruct {
        ConvertUpParams convertUpParams;
        BlueprintBase.OperatorParams opParams;
    }

    /**
     * @notice Struct to hold convert up parameters
     * @param sourceTokenIndices Indices of source tokens to use for conversion
     * @param totalBeanAmountToConvert Total beans to convert
     * @param minBeansConvertPerExecution Minimum beans to convert per execution
     * @param maxBeansConvertPerExecution Maximum beans to convert per execution
     * @param capAmountToBonusCapacity a flag that indicates whether an execution should convert up to the bonus capacity, or up to `maxBeansConvertPerExecution`.
     * @param minTimeBetweenConverts Minimum time (in seconds) between convert executions
     * @param minConvertBonusCapacity Minimum capacity required for convert bonus
     * @param maxGrownStalkPerBdv Maximum grown stalk per bdv to withdraw from deposits
     * @param grownStalkPerBdvBonusBid The minimum bid for grown stalk per bdv bonus to execute a convert.
     * @param maxPriceToConvertUp Maximum price at which to convert up (for MEV resistance)
     * @param minPriceToConvertUp Minimum price at which to convert up (for range targeting)
     * @param seedDifference The difference between the bean seeds and the well seeds needed to convert up. A value of `0` denotes N/A (do not check difference)
     * @param maxGrownStalkPerBdvPenalty Maximum grown stalk per BDV penalty to accept
     * @param slippageRatio Slippage tolerance ratio for the conversion
     * @param lowStalkDeposits How low stalk deposits are processed. See LibSiloHelpers.Mode for more details.
     */
    struct ConvertUpParams {
        // Source tokens to withdraw from
        uint8[] sourceTokenIndices;
        // Conversion amounts
        uint256 totalBeanAmountToConvert;
        uint256 minBeansConvertPerExecution;
        uint256 maxBeansConvertPerExecution;
        bool capAmountToBonusCapacity;
        // Time constraints
        uint256 minTimeBetweenConverts;
        // Bonus/capacity parameters
        uint256 minConvertBonusCapacity;
        uint256 maxGrownStalkPerBdv;
        uint256 grownStalkPerBdvBonusBid;
        // Price / seed constraints
        uint256 maxPriceToConvertUp;
        uint256 minPriceToConvertUp;
        int256 seedDifference;
        // Penalty tolerance
        int256 maxGrownStalkPerBdvPenalty;
        // Execution parameters
        uint256 slippageRatio;
        LibSiloHelpers.Mode lowStalkDeposits; // USE (0): use low stalk deposit. OMIT (1): omit low stalk deposits. USE_LAST (2): use low stalk deposits last.
    }

    BeanstalkPrice public immutable beanstalkPrice;
    SiloHelpers public immutable siloHelpers;

    // Default slippage ratio for conversions (1%)
    uint256 internal constant DEFAULT_SLIPPAGE_RATIO = 0.01e18;

    /**
     * @notice Struct to hold order info
     * @param lastExecutedTimestamp Last timestamp when a blueprint was executed
     * @param beansLeftToConvert Amount of Beans left to convert from the total
     */
    struct OrderInfo {
        uint256 lastExecutedTimestamp;
        uint256 beansLeftToConvert;
    }

    // Combined state mapping for order info
    mapping(bytes32 => OrderInfo) public orderInfo;

    constructor(
        address _beanstalk,
        address _owner,
        address _tractorHelpers,
        address _siloHelpers,
        address _beanstalkPrice
    ) BlueprintBase(_beanstalk, _owner, _tractorHelpers) {
        siloHelpers = SiloHelpers(_siloHelpers);
        beanstalkPrice = BeanstalkPrice(_beanstalkPrice);
    }

    /**
     * @notice Converts tokens up to `Amount` using specified parameters
     * @param params The ConvertUpBlueprintStruct containing all parameters for the convert up operation
     */
    function convertUpBlueprint(
        ConvertUpBlueprintStruct calldata params
    ) external payable whenFunctionNotPaused nonReentrant {
        // Initialize local variables
        ConvertUpLocalVars memory vars;

        // Get user account
        vars.account = beanstalk.tractorUser();

        // Get order hash and validate convert parameters
        vars.orderHash = beanstalk.getCurrentBlueprintHash();
        _requireActiveOrder(vars.orderHash);

        uint256 remainingCapacity;
        (vars.bonusStalkPerBdv, remainingCapacity) = validateParams(
            params.convertUpParams,
            vars.orderHash
        );

        // Check if the executing operator (msg.sender) is whitelisted
        _validateOperatorParams(params.opParams);

        // If tip address is not set, set it to the operator
        address tipAddress = _resolveTipAddress(params.opParams.tipAddress);

        // Get current BDV left to convert
        vars.beansLeftToConvert = getBeansLeftToConvert(vars.orderHash);

        // If beansLeftToConvert is max, revert, as the order has already been completed
        if (vars.beansLeftToConvert == type(uint256).max) {
            revert("Order has already been completed");
        } else if (vars.beansLeftToConvert == 0) {
            // If beansLeftToConvert is 0, initialize it with the total amount
            vars.beansLeftToConvert = params.convertUpParams.totalBeanAmountToConvert;
        }

        // if the capAmountToBonusCapacity flag is set,
        // then the max beans convert per execution is the remaining capacity
        // unless the remaining capacity is less than the max beans convert per execution
        uint256 maxBeansConvertPerExecution = params.convertUpParams.maxBeansConvertPerExecution;
        if (params.convertUpParams.capAmountToBonusCapacity) {
            if (remainingCapacity < maxBeansConvertPerExecution) {
                maxBeansConvertPerExecution = remainingCapacity;
            }
        }

        // Determine current convert amount based on constraints
        vars.beansToConvertThisExecution = determineConvertAmount(
            vars.beansLeftToConvert,
            params.convertUpParams.minBeansConvertPerExecution,
            maxBeansConvertPerExecution
        );

        // Apply slippage ratio if needed
        uint256 slippageRatio = params.convertUpParams.slippageRatio;
        if (slippageRatio == 0) {
            slippageRatio = DEFAULT_SLIPPAGE_RATIO;
        }

        // Update the last executed timestamp before the withdrawals, which call other contracts.
        // The amount left to convert depends on the output, so it is updated after the convert.
        updateLastExecutedTimestamp(vars.orderHash, block.timestamp);

        // First withdraw Beans from which to tip Operator (using a newer deposit burns less stalk)
        LibSiloHelpers.WithdrawalPlan memory emptyPlan;
        LibSiloHelpers.FilterParams memory filterParams = LibSiloHelpers.getDefaultFilterParams(
            params.convertUpParams.maxGrownStalkPerBdv
        );
        if (params.opParams.operatorTipAmount > 0) {
            _withdrawTip(
                vars.account,
                params.convertUpParams.sourceTokenIndices,
                uint256(params.opParams.operatorTipAmount),
                filterParams,
                slippageRatio
            );
        }

        // for conversions, beans and germinating deposits are excluded
        filterParams.excludeBean = true;
        filterParams.excludeGerminatingDeposits = true;
        // a bonus for a deposit is capped at their current stalk grown.
        // the contract will attempt to withdraw deposits that have this amount,
        // then the remaining deposits.
        filterParams.lowGrownStalkPerBdv = vars.bonusStalkPerBdv;
        filterParams.lowStalkDeposits = params.convertUpParams.lowStalkDeposits;
        filterParams.seedDifference = params.convertUpParams.seedDifference;

        // Sync any unsynced candidate LP Wells before peg-capped planning so execution
        // quotes peg capacity against the same synced reserves that isValidSlippage uses
        _syncCandidateWells(
            vars.account,
            params.convertUpParams.sourceTokenIndices,
            filterParams.seedDifference
        );

        // Get withdrawal plan for the tokens to convert, capped at each Well's executable
        // Convert input limit toward peg.
        vars.withdrawalPlan = _planConvertUpWithdrawal(
            vars.account,
            params.convertUpParams.sourceTokenIndices,
            vars.beansToConvertThisExecution,
            filterParams,
            emptyPlan
        );
        require(
            vars.withdrawalPlan.totalAvailableBeans >=
                params.convertUpParams.minBeansConvertPerExecution,
            "Convert Up Blueprint: Fill below signed minimum."
        );

        // Execute the conversion using Beanstalk's convert function
        vars.amountBeansConverted = executeConvertUp(
            vars,
            beanToken,
            slippageRatio,
            params.convertUpParams.maxGrownStalkPerBdvPenalty
        );

        require(vars.amountBeansConverted > 0, "No amount converted");
        require(
            vars.amountBeansConverted >= params.convertUpParams.minBeansConvertPerExecution,
            "Convert Up Blueprint: Fill below signed minimum."
        );

        // Update the state
        // If all BDV has been converted, set to max to indicate completion
        // Plans may partially fill. Account for actual Pinto output, capped at the remaining
        // order amount so rounding or excess output cannot underflow the counter.
        uint256 accountedAmount = vars.amountBeansConverted > vars.beansLeftToConvert
            ? vars.beansLeftToConvert
            : vars.amountBeansConverted;
        uint256 beansRemaining = vars.beansLeftToConvert - accountedAmount;
        if (beansRemaining == 0) beansRemaining = type(uint256).max;

        // Update the BDV left to convert
        updateBeansLeftToConvert(vars.orderHash, beansRemaining);

        // Tip the operator
        _tip(vars.account, tipAddress, params.opParams.operatorTipAmount);

        // Emit completion event
        if (beansRemaining == type(uint256).max) {
            emit ConvertUpOrderComplete(
                vars.orderHash,
                vars.account,
                params.convertUpParams.totalBeanAmountToConvert,
                0
            );
        } else if (beansRemaining < params.convertUpParams.minBeansConvertPerExecution) {
            // If the min convert per season is greater than the amount unfulfilled, this order will
            // never be able to execute again, so emit event as such
            emit ConvertUpOrderComplete(
                vars.orderHash,
                vars.account,
                params.convertUpParams.totalBeanAmountToConvert - beansRemaining,
                beansRemaining
            );
        }
    }

    /**
     * @notice Validates the convert up parameters, and returns the beanstalk state
     * @param params The ConvertUpBlueprintStruct containing all parameters for the convert up operation
     * @return bonusStalkPerBdv The bonus stalk per bdv
     * @return beansLeftToConvert The total amount requested to be converted (considers stored value)
     * @return beansToConvertThisExecution the total amount to convert, adjusted based on constraints
     * @return withdrawalPlan The withdrawal plan to check if enough beans are available
     */
    function validateParamsAndReturnBeanstalkState(
        ConvertUpBlueprintStruct calldata params,
        bytes32 orderHash,
        address blueprintPublisher
    )
        public
        view
        returns (
            uint256 bonusStalkPerBdv,
            uint256 beansLeftToConvert,
            uint256 beansToConvertThisExecution,
            LibSiloHelpers.WithdrawalPlan memory withdrawalPlan
        )
    {
        uint256 remainingCapacity;
        (bonusStalkPerBdv, remainingCapacity) = validateParams(params.convertUpParams, orderHash);
        beansLeftToConvert = getBeansLeftToConvert(orderHash);
        if (beansLeftToConvert == type(uint256).max) {
            revert("Order has already been completed");
        } else if (beansLeftToConvert == 0) {
            // If the beansLeftToConvert is 0, then it has not been initialized yet,
            // thus, the amount left to convert is the total amount to convert
            beansLeftToConvert = params.convertUpParams.totalBeanAmountToConvert;
        }

        // if the capAmountToBonusCapacity flag is set,
        // then the max beans convert per execution is the remaining capacity
        // unless the remaining capacity is less than the max beans convert per execution
        uint256 maxBeansConvertPerExecution = params.convertUpParams.maxBeansConvertPerExecution;
        if (params.convertUpParams.capAmountToBonusCapacity) {
            if (remainingCapacity < maxBeansConvertPerExecution) {
                maxBeansConvertPerExecution = remainingCapacity;
            }
        }

        beansToConvertThisExecution = determineConvertAmount(
            beansLeftToConvert,
            params.convertUpParams.minBeansConvertPerExecution,
            maxBeansConvertPerExecution
        );

        LibSiloHelpers.FilterParams memory filterParams = LibSiloHelpers.getDefaultFilterParams(
            params.convertUpParams.maxGrownStalkPerBdv
        );

        // Verify that the publisher has enough beans for tip (if positive) and peg-capped convert.
        LibSiloHelpers.WithdrawalPlan memory tipPlan = _previewTipPlan(
            blueprintPublisher,
            params,
            filterParams
        );

        // for conversions, beans and germinating deposits are excluded
        filterParams.excludeBean = true;
        filterParams.excludeGerminatingDeposits = true;
        // a bonus for a deposit is capped at their current stalk grown.
        // the contract will attempt to withdraw deposits that have this amount,
        // then the remaining deposits.
        filterParams.lowGrownStalkPerBdv = bonusStalkPerBdv;
        filterParams.lowStalkDeposits = params.convertUpParams.lowStalkDeposits;
        filterParams.seedDifference = params.convertUpParams.seedDifference;

        // verify that the user has enough executable convertible capacity to meet the signed
        // minimum after accounting for the tip withdrawal and each Well's lpToPeg cap.
        withdrawalPlan = _planConvertUpWithdrawal(
            blueprintPublisher,
            params.convertUpParams.sourceTokenIndices,
            beansToConvertThisExecution,
            filterParams,
            tipPlan
        );
        require(
            withdrawalPlan.totalAvailableBeans >=
                params.convertUpParams.minBeansConvertPerExecution,
            "Convert Up Blueprint: Fill below signed minimum."
        );
    }

    /// @dev Withdraws the tip from the publisher's Deposits to their internal balance.
    function _withdrawTip(
        address account,
        uint8[] calldata sourceTokenIndices,
        uint256 tipAmount,
        LibSiloHelpers.FilterParams memory filterParams,
        uint256 slippageRatio
    ) private {
        uint256 amountWithdrawn = LibSiloHelpers.withdrawBeansFromSources(
            beanstalk,
            siloHelpers,
            account,
            sourceTokenIndices,
            tipAmount,
            filterParams,
            slippageRatio,
            LibTransfer.To.INTERNAL
        );
        require(amountWithdrawn >= tipAmount, "Convert Up Blueprint: Insufficient tip beans");
    }

    function _previewTipPlan(
        address blueprintPublisher,
        ConvertUpBlueprintStruct calldata params,
        LibSiloHelpers.FilterParams memory filterParams
    ) internal view returns (LibSiloHelpers.WithdrawalPlan memory tipPlan) {
        if (params.opParams.operatorTipAmount <= 0) return tipPlan;
        uint256 tipAmount = uint256(params.opParams.operatorTipAmount);
        LibSiloHelpers.WithdrawalPlan memory emptyPlan;
        tipPlan = siloHelpers.getWithdrawalPlanExcludingPlan(
            blueprintPublisher,
            params.convertUpParams.sourceTokenIndices,
            tipAmount,
            filterParams,
            emptyPlan
        );
        // Re-size any unsynced LP leg in tipPlan against post-sync balances so view preview
        // accounts for the same post-sync tip LP consumed by execution.
        uint256 adjustedTotal;
        for (uint256 i = 0; i < tipPlan.sourceTokens.length; i++) {
            address tok = tipPlan.sourceTokens[i];
            if (tok == beanToken) {
                adjustedTotal += tipPlan.availableBeans[i];
                continue;
            }
            adjustedTotal += _resizeUnsyncedTipLeg(
                blueprintPublisher,
                tok,
                tipPlan,
                i,
                filterParams,
                emptyPlan
            );
        }
        tipPlan.totalAvailableBeans = adjustedTotal;
        require(
            tipPlan.totalAvailableBeans >= tipAmount,
            "Convert Up Blueprint: Insufficient tip beans"
        );
    }

    function _resizeUnsyncedTipLeg(
        address account,
        address tok,
        LibSiloHelpers.WithdrawalPlan memory tipPlan,
        uint256 idx,
        LibSiloHelpers.FilterParams memory filterParams,
        LibSiloHelpers.WithdrawalPlan memory emptyPlan
    ) private view returns (uint256) {
        if (!tractorHelpers.isWellUnsynced(tok)) return tipPlan.availableBeans[idx];
        uint256 needed = tipPlan.availableBeans[idx];
        (uint256 lpTarget, bool lpOk) = tractorHelpers.getPostSyncLpForBeans(tok, needed);
        int96 stemTip = beanstalk.stemTipForToken(tok);
        filterParams.minStem = _subStemClamped(stemTip, filterParams.maxGrownStalkPerBdv);
        filterParams.maxStem = _subStemClamped(stemTip, filterParams.lowGrownStalkPerBdv);
        uint256 availLp;
        (tipPlan.stems[idx], tipPlan.amounts[idx], availLp) = siloHelpers
            .getDepositStemsAndAmountsToWithdraw(
                account,
                tok,
                lpOk && lpTarget > 0 ? lpTarget : type(uint256).max,
                filterParams,
                emptyPlan
            );
        (uint256 quoted, bool qOk) = tractorHelpers.getPostSyncRemoveLiquidityBeanOut(tok, availLp);
        uint256 legBeans = (qOk && quoted > 0) ? (quoted > needed ? needed : quoted) : 0;
        tipPlan.availableBeans[idx] = legBeans;
        return legBeans;
    }

    /**
     * @notice Validates multiple convert up parameters and returns an array of valid order hashes
     * @param paramsArray Array of ConvertUpBlueprintStruct containing all parameters for the convert up operations
     * @param orderHashes Array of order hashes to validate
     * @param blueprintPublishers Array of blueprint publishers to validate
     * @return validOrderHashes Array of valid order hashes that passed validation
     */
    function validateParamsAndReturnBeanstalkStateArray(
        ConvertUpBlueprintStruct[] calldata paramsArray,
        bytes32[] calldata orderHashes,
        address[] calldata blueprintPublishers
    ) external view returns (bytes32[] memory validOrderHashes) {
        uint256 length = paramsArray.length;
        validOrderHashes = new bytes32[](length);
        uint256 validCount = 0;

        for (uint256 i = 0; i < length; i++) {
            try
                this.validateParamsAndReturnBeanstalkState(
                    paramsArray[i],
                    orderHashes[i],
                    blueprintPublishers[i]
                )
            returns (
                uint256, // bonusStalkPerBdv
                uint256, // beansLeftToConvert
                uint256, // beansToConvertThisExecution
                LibSiloHelpers.WithdrawalPlan memory // withdrawalPlan
            ) {
                validOrderHashes[validCount] = orderHashes[i];
                validCount++;
            } catch {
                // Skip invalid parameters
                continue;
            }
        }
    }

    /**
     * @notice Gets the BDV left to convert for an order
     * @param orderHash The hash of the order
     * @return The BDV left to convert
     */
    function getBeansLeftToConvert(bytes32 orderHash) public view returns (uint256) {
        return orderInfo[orderHash].beansLeftToConvert;
    }

    /**
     * @notice Gets the last timestamp a blueprint was executed
     * @param orderHash The hash of the blueprint
     * @return The last timestamp the blueprint was executed, or 0 if never executed
     */
    function getLastExecutedTimestamp(bytes32 orderHash) public view returns (uint256) {
        return orderInfo[orderHash].lastExecutedTimestamp;
    }

    /**
     * @notice Updates the BDV left to convert
     * @param orderHash The hash of the order
     * @param amount The new BDV left to convert
     */
    function updateBeansLeftToConvert(bytes32 orderHash, uint256 amount) internal {
        orderInfo[orderHash].beansLeftToConvert = amount;
    }

    /**
     * @notice Updates the last executed timestamp for a given order hash
     * @param orderHash The hash of the order
     * @param timestamp The current timestamp
     */
    function updateLastExecutedTimestamp(bytes32 orderHash, uint256 timestamp) internal {
        orderInfo[orderHash].lastExecutedTimestamp = timestamp;
    }

    /**
     * @notice Executes the convert up operation using Beanstalk's convert function
     * @param vars Local variables containing the necessary data for execution
     * @param beanToken The address of the Bean token (inherited from BlueprintBase)
     * @param slippageRatio Slippage tolerance ratio for the conversion
     * @param maxGrownStalkPerBdvPenalty Maximum grown stalk per BDV penalty to accept
     * @return totalAmountConverted The total amount converted across all token types
     */
    function executeConvertUp(
        ConvertUpLocalVars memory vars,
        address beanToken,
        uint256 slippageRatio,
        int256 maxGrownStalkPerBdvPenalty
    ) internal returns (uint256 totalAmountConverted) {
        totalAmountConverted = 0;

        // Process each token type in the withdrawal plan
        for (uint256 i = 0; i < vars.withdrawalPlan.sourceTokens.length; i++) {
            address token = vars.withdrawalPlan.sourceTokens[i];
            if (token == address(0) || token == beanToken) continue; // Skip empty tokens or Bean tokens

            // Get stems and amounts from the withdrawal plan for this token
            if (vars.withdrawalPlan.stems[i].length == 0) continue;

            // Use the stems and amounts for this token directly from the withdrawal plan
            int96[] memory stems = vars.withdrawalPlan.stems[i];
            uint256[] memory amounts = vars.withdrawalPlan.amounts[i];

            uint256 tokenAmountToConvert = 0;

            // Calculate total amount to convert for this token
            for (uint256 j = 0; j < amounts.length; j++) {
                tokenAmountToConvert += amounts[j];
            }

            if (tokenAmountToConvert == 0) continue;

            // Validate slippage to detect price manipulation
            require(
                siloHelpers.isValidSlippage(token, slippageRatio),
                "Price manipulation detected"
            );

            // Cap conversion input at the Well's remaining capacity to peg so quoting
            // expectedOutput does not revert valid partial fills
            uint256 maxLp;
            try beanstalk.getMaxAmountIn(token, beanToken) returns (uint256 wellMaxLp) {
                maxLp = wellMaxLp;
            } catch {
                continue;
            }
            if (maxLp == 0) continue;

            if (tokenAmountToConvert > maxLp) {
                tokenAmountToConvert = maxLp;
                uint256 remaining = maxLp;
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

            // Calculate minimum output amount based on slippage
            uint256 expectedOutput = IWell(token).getRemoveLiquidityOneTokenOut(
                tokenAmountToConvert,
                IERC20(beanToken)
            );
            if (expectedOutput == 0) continue;

            // Create convert data for WELL_LP_TO_BEANS conversion
            // Format: ConvertKind, amountIn, expectedOutput, token address
            bytes memory convertData = abi.encode(
                LibConvertData.ConvertKind.WELL_LP_TO_BEANS,
                tokenAmountToConvert,
                expectedOutput,
                token
            );

            // Call Beanstalk's convert function to convert LP tokens to Beans
            (, , uint256 amountConverted, , ) = beanstalk.convertWithStalkSlippage(
                convertData,
                stems,
                amounts,
                maxGrownStalkPerBdvPenalty
            );

            // Add to total amount converted
            totalAmountConverted += amountConverted;
        }

        return totalAmountConverted;
    }

    /**
     * @notice Resolves strategy sentinels and applies any signed seedDifference filter.
     */
    function _resolveConvertSourceIndices(
        uint8[] memory tokenIndices,
        address[] memory whitelistedTokens,
        int256 seedDifference
    ) internal view returns (uint8[] memory) {
        if (tokenIndices[0] == siloHelpers.LOWEST_PRICE_STRATEGY()) {
            (tokenIndices, ) = tractorHelpers.getTokensAscendingPrice(true);
            if (seedDifference == 0) return tokenIndices;
        } else if (tokenIndices[0] == siloHelpers.LOWEST_SEED_STRATEGY()) {
            (tokenIndices, ) = tractorHelpers.getTokensAscendingSeedsWithDifference(
                true,
                seedDifference
            );
            return tokenIndices;
        } else if (seedDifference == 0) {
            return tokenIndices;
        }

        uint256 beanSeeds = beanstalk.getSeedsForToken(beanToken);
        uint8[] memory filteredTokenIndices = new uint8[](tokenIndices.length);
        uint256 index = 0;
        for (uint256 i = 0; i < tokenIndices.length; i++) {
            require(tokenIndices[i] < whitelistedTokens.length, "Invalid token index");
            uint256 tokenSeeds = beanstalk.getSeedsForToken(whitelistedTokens[tokenIndices[i]]);
            if (tractorHelpers.checkForSeedDifference(tokenSeeds, beanSeeds, seedDifference)) {
                filteredTokenIndices[index] = tokenIndices[i];
                index++;
            }
        }
        require(index > 0, "Convert Up Blueprint: Invalid Seed difference.");
        assembly {
            mstore(filteredTokenIndices, index)
        }
        return filteredTokenIndices;
    }

    /**
     * @notice Plans LP withdrawals for Convert Up while enforcing each Well's executable
     * Convert input limit (`getMaxAmountIn(well, beanToken)`) during source selection.
     * @dev Wells capped by `lpToPeg` contribute only their executable capacity so preview never
     * endorses unexecutable fills and shortfalls roll over to subsequent authorized Wells.
     */
    function _planConvertUpWithdrawal(
        address account,
        uint8[] memory tokenIndices,
        uint256 targetAmount,
        LibSiloHelpers.FilterParams memory filterParams,
        LibSiloHelpers.WithdrawalPlan memory excludingPlan
    ) internal view returns (LibSiloHelpers.WithdrawalPlan memory plan) {
        require(tokenIndices.length > 0, "Must provide at least one source token");
        require(targetAmount > 0, "Must withdraw non-zero amount");

        ConvertUpPlanVars memory vars;
        vars.whitelistedTokens = siloHelpers.getWhitelistStatusAddresses();
        tokenIndices = _resolveConvertSourceIndices(
            tokenIndices,
            vars.whitelistedTokens,
            filterParams.seedDifference
        );
        vars.seen = new bool[](vars.whitelistedTokens.length);
        vars.remainingBeansNeeded = targetAmount;
        vars.validSourceTokens = new address[](tokenIndices.length);
        vars.validStems = new int96[][](tokenIndices.length);
        vars.validAmounts = new uint256[][](tokenIndices.length);
        vars.validAvailableBeans = new uint256[](tokenIndices.length);

        for (uint256 i = 0; i < tokenIndices.length && vars.remainingBeansNeeded > 0; i++) {
            uint8 tokenIndex = tokenIndices[i];
            require(tokenIndex < vars.whitelistedTokens.length, "Invalid token index");
            if (vars.seen[tokenIndex]) continue;
            vars.seen[tokenIndex] = true;

            address sourceToken = vars.whitelistedTokens[tokenIndex];
            if (sourceToken == beanToken) continue;

            (
                int96[] memory stems,
                uint256[] memory amounts,
                uint256 beansAvailable
            ) = _planSingleWellConversion(
                    account,
                    sourceToken,
                    vars.remainingBeansNeeded,
                    filterParams,
                    excludingPlan
                );
            if (beansAvailable == 0) continue;

            vars.remainingBeansNeeded = beansAvailable >= vars.remainingBeansNeeded
                ? 0
                : vars.remainingBeansNeeded - beansAvailable;

            vars.validSourceTokens[vars.validSourceCount] = sourceToken;
            vars.validStems[vars.validSourceCount] = stems;
            vars.validAmounts[vars.validSourceCount] = amounts;
            vars.validAvailableBeans[vars.validSourceCount] = beansAvailable;
            vars.totalAvailableBeans += beansAvailable;
            vars.validSourceCount++;
        }

        plan.sourceTokens = new address[](vars.validSourceCount);
        plan.stems = new int96[][](vars.validSourceCount);
        plan.amounts = new uint256[][](vars.validSourceCount);
        plan.availableBeans = new uint256[](vars.validSourceCount);
        plan.totalAvailableBeans = vars.totalAvailableBeans;

        for (uint256 i = 0; i < vars.validSourceCount; i++) {
            plan.sourceTokens[i] = vars.validSourceTokens[i];
            plan.stems[i] = vars.validStems[i];
            plan.amounts[i] = vars.validAmounts[i];
            plan.availableBeans[i] = vars.validAvailableBeans[i];
        }
    }

    function _excludedLpForWell(
        LibSiloHelpers.WithdrawalPlan memory excludingPlan,
        address well
    ) internal pure returns (uint256 totalLp) {
        for (uint256 i = 0; i < excludingPlan.sourceTokens.length; i++) {
            if (excludingPlan.sourceTokens[i] == well) {
                uint256[] memory amounts = excludingPlan.amounts[i];
                for (uint256 j = 0; j < amounts.length; j++) {
                    totalLp += amounts[j];
                }
            }
        }
    }

    function _subStemClamped(int96 stemTip, uint256 offset) private pure returns (int96) {
        uint256 clampedDelta = offset > uint256(type(uint96).max)
            ? uint256(type(uint96).max)
            : offset;
        int256 diff = int256(stemTip) - int256(clampedDelta);
        if (diff < type(int96).min) return type(int96).min;
        if (diff > type(int96).max) return type(int96).max;
        return int96(diff);
    }

    /**
     * @notice Plans an executable LP withdrawal from a single Well capped at its `lpToPeg` limit.
     * @dev Checks eligible LP inventory before querying peg capacity or USD oracles so an
     * ineligible or unpriced earlier Well skips cleanly to later authorized Wells. When
     * `excludingPlan` contains a pre-convert tip LP withdrawal from `sourceToken` (preview path),
     * quotes directly from the exact post-tip Well state.
     */
    function _planSingleWellConversion(
        address account,
        address sourceToken,
        uint256 remainingBeansNeeded,
        LibSiloHelpers.FilterParams memory filterParams,
        LibSiloHelpers.WithdrawalPlan memory excludingPlan
    )
        internal
        view
        returns (int96[] memory stems, uint256[] memory amounts, uint256 beansAvailable)
    {
        if (beanstalk.getTokenDepositIdsForAccountPrefix(account, sourceToken, 1).length == 0) {
            return (stems, amounts, 0);
        }

        {
            int96 stemTip = beanstalk.stemTipForToken(sourceToken);
            filterParams.minStem = _subStemClamped(stemTip, filterParams.maxGrownStalkPerBdv);
            filterParams.maxStem = _subStemClamped(stemTip, filterParams.lowGrownStalkPerBdv);
        }

        // Probe for at least 1 wei of eligible LP before querying peg capacity / USD oracles so
        // an earlier Well with no eligible crates skips cleanly even if its oracle is unavailable.
        uint256 availableAmount;
        (stems, amounts, availableAmount) = siloHelpers.getDepositStemsAndAmountsToWithdraw(
            account,
            sourceToken,
            1,
            filterParams,
            excludingPlan
        );
        if (availableAmount == 0) return (new int96[](0), new uint256[](0), 0);

        uint256 tipLp = _excludedLpForWell(excludingPlan, sourceToken);
        if (tractorHelpers.isWellUnsynced(sourceToken)) {
            return
                _planSingleUnsyncedWellConversion(
                    account,
                    sourceToken,
                    remainingBeansNeeded,
                    tipLp,
                    filterParams,
                    excludingPlan
                );
        }
        (
            uint256 lpTarget,
            uint256 postTipMaxLpToPeg,
            uint256 postTipMaxBeansToPeg,
            TractorHelpers.PostTipWellState memory postTip
        ) = tractorHelpers.calcConvertUpWellLpTarget(
                sourceToken,
                beanToken,
                remainingBeansNeeded,
                tipLp
            );
        if (lpTarget == 0) return (new int96[](0), new uint256[](0), 0);

        if (lpTarget > 1) {
            (stems, amounts, availableAmount) = siloHelpers.getDepositStemsAndAmountsToWithdraw(
                account,
                sourceToken,
                lpTarget,
                filterParams,
                excludingPlan
            );
            if (availableAmount == 0) return (new int96[](0), new uint256[](0), 0);
        }

        if (availableAmount == postTipMaxLpToPeg) {
            beansAvailable = postTipMaxBeansToPeg;
        } else if (tipLp == 0) {
            try
                IWell(sourceToken).getRemoveLiquidityOneTokenOut(availableAmount, IERC20(beanToken))
            returns (uint256 quoted) {
                beansAvailable = quoted;
            } catch {
                return (new int96[](0), new uint256[](0), 0);
            }
        } else {
            beansAvailable = tractorHelpers.quoteFromPostTipState(postTip, availableAmount);
        }

        if (beansAvailable == 0) return (new int96[](0), new uint256[](0), 0);
    }

    function _planSingleUnsyncedWellConversion(
        address account,
        address sourceToken,
        uint256 remainingBeansNeeded,
        uint256 tipLp,
        LibSiloHelpers.FilterParams memory filterParams,
        LibSiloHelpers.WithdrawalPlan memory excludingPlan
    )
        private
        view
        returns (int96[] memory stems, uint256[] memory amounts, uint256 beansAvailable)
    {
        (uint256 lpTarget, uint256 tipBeansOut) = _computePegCappedLpTarget(
            sourceToken,
            remainingBeansNeeded,
            tipLp
        );
        if (lpTarget == 0) return (stems, amounts, 0);

        uint256 availableAmount;
        (stems, amounts, availableAmount) = siloHelpers.getDepositStemsAndAmountsToWithdraw(
            account,
            sourceToken,
            lpTarget,
            filterParams,
            excludingPlan
        );
        if (availableAmount == 0) return (new int96[](0), new uint256[](0), 0);

        (uint256 combinedQuoted, bool ok) = tractorHelpers.getPostSyncRemoveLiquidityBeanOut(
            sourceToken,
            tipLp + availableAmount
        );
        if (!ok || combinedQuoted <= tipBeansOut) return (new int96[](0), new uint256[](0), 0);
        uint256 quoted = combinedQuoted - tipBeansOut;
        beansAvailable = quoted > remainingBeansNeeded ? remainingBeansNeeded : quoted;
    }

    /**
     * @notice Validates the parameters for the convert up operation
     * @param cup The ConvertUpParams containing all parameters for the convert up operation
     * @param orderHash The hash of the order
     * @return bonusStalkPerBdv The bonus stalk per bdv
     */
    function validateParams(
        ConvertUpParams memory cup,
        bytes32 orderHash
    ) internal view returns (uint256 bonusStalkPerBdv, uint256 remainingCapacity) {
        // Source tokens validation
        require(cup.sourceTokenIndices.length > 0, "Must provide at least one source token");

        // Amount validations
        require(cup.totalBeanAmountToConvert > 0, "Total convert BDV must be > 0");
        require(
            cup.minBeansConvertPerExecution <= cup.maxBeansConvertPerExecution,
            "Min convert BDV per execution > max"
        );
        require(cup.minBeansConvertPerExecution > 0, "Min convert BDV per execution must be > 0");

        // Price validations
        require(
            cup.minPriceToConvertUp <= cup.maxPriceToConvertUp,
            "Min price to convert up > max price"
        );
        uint256 currentPrice = beanstalkPrice.price(ReservesType.INSTANTANEOUS_RESERVES).price;
        require(
            currentPrice >= cup.minPriceToConvertUp,
            "Current price below minimum price for convert up"
        );
        require(
            currentPrice <= cup.maxPriceToConvertUp,
            "Current price above maximum price for convert up"
        );

        // Time constraint validation
        require(cup.minTimeBetweenConverts > 0, "Min time between converts must be > 0");

        // Time between conversions check
        uint256 lastExecution = getLastExecutedTimestamp(orderHash);
        if (lastExecution > 0) {
            require(
                block.timestamp >= lastExecution + cup.minTimeBetweenConverts,
                "Too soon after last execution"
            );
        }

        // Get current bonus amount and remaining capacity
        (bonusStalkPerBdv, remainingCapacity) = beanstalk
            .getConvertStalkPerBdvBonusAndRemainingCapacity();

        // Check convert bonus conditions
        if (cup.grownStalkPerBdvBonusBid > 0 || cup.minConvertBonusCapacity > 0) {
            // Check if bonus amount meets threshold
            if (cup.grownStalkPerBdvBonusBid > 0) {
                require(
                    bonusStalkPerBdv >= cup.grownStalkPerBdvBonusBid,
                    "Convert bonus amount below threshold"
                );
            }

            // Check if remaining capacity meets minimum
            if (cup.minConvertBonusCapacity > 0) {
                require(
                    remainingCapacity >= cup.minConvertBonusCapacity,
                    "Convert bonus capacity below minimum"
                );
            }
        }
    }

    /**
     * @notice Determines the amount to convert based on constraints
     * @param beansLeftToConvert Total BDV left to convert
     * @param minBeansConvertPerExecution Minimum BDV per execution
     * @param maxBeansConvertPerExecution Maximum BDV per execution
     * @return The amount to convert in this execution
     */
    function determineConvertAmount(
        uint256 beansLeftToConvert,
        uint256 minBeansConvertPerExecution,
        uint256 maxBeansConvertPerExecution
    ) internal pure returns (uint256) {
        // If beansLeftToConvert is less than minBeansConvertPerExecution, we can't convert
        require(
            beansLeftToConvert >= minBeansConvertPerExecution,
            "Not enough BDV left to Convert"
        );

        // If maxBeansConvertPerExecution (e.g. capped to bonus capacity) is below min, we can't convert
        require(
            maxBeansConvertPerExecution >= minBeansConvertPerExecution,
            "Max convert BDV per execution < min"
        );

        // If beansLeftToConvert is less than maxBeansConvertPerExecution, use beansLeftToConvert
        if (beansLeftToConvert < maxBeansConvertPerExecution) {
            return beansLeftToConvert;
        }

        // Otherwise, use maxBeansConvertPerExecution
        return maxBeansConvertPerExecution;
    }

    function _computePegCappedLpTarget(
        address sourceToken,
        uint256 remainingBeansNeeded,
        uint256 tipLp
    ) private view returns (uint256 lpTarget, uint256 tipBeansOut) {
        (uint256 maxLp, bool maxOk) = tractorHelpers.getPostSyncMaxLpToPeg(sourceToken);
        if (!maxOk || maxLp <= tipLp) return (0, 0);
        uint256 remainingMaxLp = maxLp - tipLp;

        if (tipLp > 0) {
            bool tipOk;
            (tipBeansOut, tipOk) = tractorHelpers.getPostSyncRemoveLiquidityBeanOut(
                sourceToken,
                tipLp
            );
            if (!tipOk) return (0, 0);
        }

        (uint256 totalLpNeeded, bool invOk) = tractorHelpers.getPostSyncLpForBeans(
            sourceToken,
            tipBeansOut + remainingBeansNeeded
        );
        if (invOk) {
            uint256 lpNeeded = totalLpNeeded > tipLp ? totalLpNeeded - tipLp : 0;
            if (lpNeeded == 0) return (0, 0);
            lpTarget = lpNeeded < remainingMaxLp ? lpNeeded : remainingMaxLp;
        } else {
            lpTarget = remainingMaxLp;
        }
    }

    function _syncCandidateWells(
        address account,
        uint8[] memory tokenIndices,
        int256 seedDifference
    ) internal {
        if (tokenIndices.length == 0) return;
        address[] memory whitelistedTokens = siloHelpers.getWhitelistStatusAddresses();
        uint8[] memory resolved = _resolveConvertSourceIndices(
            tokenIndices,
            whitelistedTokens,
            seedDifference
        );
        for (uint256 i = 0; i < resolved.length; i++) {
            if (resolved[i] >= whitelistedTokens.length) continue;
            address well = whitelistedTokens[resolved[i]];
            if (well == address(0) || well == beanToken) continue;
            if (beanstalk.getTokenDepositIdsForAccountPrefix(account, well, 1).length == 0)
                continue;

            if (tractorHelpers.isWellUnsynced(well)) {
                try IWell(well).sync(address(beanstalk), 0) {} catch {}
            }
        }
    }

    function version() public pure returns (string memory) {
        return "1.1";
    }
}
