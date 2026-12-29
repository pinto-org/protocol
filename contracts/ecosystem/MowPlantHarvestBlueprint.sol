// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {LibTransfer} from "contracts/libraries/Token/LibTransfer.sol";
import {IBeanstalk} from "contracts/interfaces/IBeanstalk.sol";
import {LibSiloHelpers} from "contracts/libraries/Silo/LibSiloHelpers.sol";
import {SiloHelpers} from "contracts/ecosystem/tractor/utils/SiloHelpers.sol";
import {IWell, IERC20} from "contracts/interfaces/basin/IWell.sol";
import {BlueprintBase} from "./BlueprintBase.sol";

/**
 * @title MowPlantHarvestBlueprint
 * @author DefaultJuice
 * @notice Contract for mowing, planting and harvesting with Tractor, with a number of conditions
 */
contract MowPlantHarvestBlueprint is BlueprintBase {
    /**
     * @dev Minutes after sunrise to check if the totalDeltaB is about to be positive for the following season
     */
    uint256 public constant MINUTES_AFTER_SUNRISE = 55 minutes;

    /**
     * @dev Maximum number of Plots the blueprint reads on-chain for one field. Up to this many,
     * harvestable Plots are found on-chain, so that one execution harvests all of them. The
     * limit bounds the gas of an execution.
     */
    uint256 public constant MAX_PLOTS_TO_SCAN = 500;

    /**
     * @dev Maximum number of harvestable Plots automatically selected on-chain across all
     * configured fields in a single execution. This keeps an execution within
     * the gas limit of a transaction. Exceeding this cap falls back to the
     * operator's Plot list (with executions capped at once per order per Season).
     */
    uint256 public constant MAX_PLOTS_TO_HARVEST = 50;

    /**
     * @dev Key for operator-provided harvest data in transient storage
     * The key format is: HARVEST_DATA_KEY + fieldId
     * Only read for a field where the account holds more than MAX_PLOTS_TO_SCAN Plots or
     * auto-harvestable Plots exceed MAX_PLOTS_TO_HARVEST. Executions are limited to once per
     * order per Season via BlueprintBase._validateBlueprint.
     * Hash: 0x57c0c06c01076b3dedd361eef555163669978891b716ce6c5ef1355fc8ab5a36
     */
    uint256 public constant HARVEST_DATA_KEY =
        uint256(keccak256("MowPlantHarvestBlueprint.harvestData"));

    /**
     * @notice Main struct for mow, plant and harvest blueprint
     * @param mowPlantHarvestParams Parameters related to mow, plant and harvest
     * @param opParams Parameters related to operators
     */
    struct MowPlantHarvestBlueprintStruct {
        MowPlantHarvestParams mowPlantHarvestParams;
        OperatorParamsExtended opParams;
    }

    /**
     * @notice Struct to hold field-specific harvest configuration
     * @param fieldId The field ID to harvest from
     * @param minHarvestAmount The minimum harvestable pods threshold for this field
     */
    struct FieldHarvestConfig {
        uint256 fieldId;
        uint256 minHarvestAmount;
    }

    /**
     * @notice Struct to hold field-specific harvest results
     * @param fieldId The field ID to harvest from
     * @param minHarvestAmount The minimum harvest amount threshold for this field
     * @param harvestablePlots The harvestable plot indexes for the user
     */
    struct UserFieldHarvestResults {
        uint256 fieldId;
        uint256 minHarvestAmount;
        uint256[] harvestablePlots;
    }

    /**
     * @notice Struct to hold mow, plant and harvest parameters
     * @param minMowAmount The minimum total claimable stalk threshold to mow
     * @param minTwaDeltaB The minimum twaDeltaB to mow if the protocol
     * is close to starting the next season above the value target
     * @param minPlantAmount The earned beans threshold to plant. A zero minimum accepts any positive balance.
     * @param fieldHarvestConfigs Array of field-specific harvest configurations
     * note: fieldHarvestConfigs should be sorted by fieldId to save gas
     * -----------------------------------------------------------
     * @param sourceTokenIndices Indices of source tokens to withdraw from
     * @param maxGrownStalkPerBdv Maximum grown stalk per BDV allowed
     * @param slippageRatio The price slippage ratio for lp token withdrawal.
     * Only applicable for lp token withdrawals.
     */
    struct MowPlantHarvestParams {
        // Mow
        uint256 minMowAmount;
        uint256 minTwaDeltaB;
        // Plant
        uint256 minPlantAmount;
        // Harvest, per field id
        FieldHarvestConfig[] fieldHarvestConfigs;
        // Withdrawal plan parameters for tipping
        uint8[] sourceTokenIndices;
        uint256 maxGrownStalkPerBdv;
        uint256 slippageRatio;
    }

    /**
     * @notice Struct to hold operator parameters including tips for mowing, planting and harvesting
     * -------------- Base OperatorParams --------------
     * @param whitelistedOperators Array of whitelisted operator addresses
     * @param tipAddress Address to send tip to
     * @param operatorTipAmount (unused)
     * -------------- Extended options --------------
     * @param mowTipAmount Amount of tip to pay to operator for mowing
     * @param plantTipAmount Amount of tip to pay to operator for planting
     * @param harvestTipAmount Amount of tip to pay to operator for harvesting
     */
    struct OperatorParamsExtended {
        OperatorParams baseOpParams;
        int256 mowTipAmount;
        int256 plantTipAmount;
        int256 harvestTipAmount;
    }

    /**
     * @notice Local variables for the mow, plant and harvest function
     * @dev Used to avoid stack too deep errors
     */
    struct MowPlantHarvestLocalVars {
        address account;
        bytes32 orderHash;
        uint32 currentSeason;
        int256 totalBeanTip;
        uint256 totalHarvestedBeans;
        uint256 totalPlantedBeans;
        int96 plantedStem;
        bool shouldMow;
        bool shouldPlant;
        UserFieldHarvestResults[] userFieldHarvestResults;
    }

    // Silo helpers for withdrawal functionality
    SiloHelpers public immutable siloHelpers;

    constructor(
        address _beanstalk,
        address _owner,
        address _tractorHelpers,
        address _siloHelpers
    ) BlueprintBase(_beanstalk, _owner, _tractorHelpers) {
        siloHelpers = SiloHelpers(_siloHelpers);
    }

    /**
     * @notice Main entry point for the mow, plant and harvest blueprint
     * @param params User-controlled parameters for automating mowing, planting and harvesting
     */
    function mowPlantHarvestBlueprint(
        MowPlantHarvestBlueprintStruct calldata params
    ) external payable whenFunctionNotPaused nonReentrant {
        // Initialize local variables
        MowPlantHarvestLocalVars memory vars;

        // Validate
        vars.account = beanstalk.tractorUser();
        vars.orderHash = beanstalk.getCurrentBlueprintHash();
        IBeanstalk.Season memory time = beanstalk.time();
        vars.currentSeason = time.current;
        _validateBlueprint(vars.orderHash, vars.currentSeason);

        // get the user state from the protocol and validate against params
        (vars.shouldMow, vars.shouldPlant, vars.userFieldHarvestResults) = _getAndValidateUserState(
            vars.account,
            time.timestamp,
            params
        );

        // validate order params and revert early if invalid
        _validateSourceTokens(params.mowPlantHarvestParams.sourceTokenIndices);
        _validateOperatorParams(params.opParams.baseOpParams);
        _updateLastExecutedSeason(vars.orderHash, vars.currentSeason);

        // resolve tip address (defaults to operator if not set)
        address tipAddress = _resolveTipAddress(params.opParams.baseOpParams.tipAddress);

        // Mow, Plant and Harvest
        // Check if user should harvest or plant
        // In the case a harvest or plant is executed, mow by default
        if (vars.shouldPlant || vars.userFieldHarvestResults.length > 0) vars.shouldMow = true;

        // Execute operations in order: mow first (if needed), then plant, then harvest
        if (vars.shouldMow) {
            beanstalk.mowAll(vars.account);
            vars.totalBeanTip += params.opParams.mowTipAmount;
        }

        // Plant if the conditions are met
        if (vars.shouldPlant) {
            (vars.totalPlantedBeans, vars.plantedStem) = beanstalk.plant();
            require(
                vars.totalPlantedBeans > 0 &&
                    vars.totalPlantedBeans >= params.mowPlantHarvestParams.minPlantAmount,
                "MowPlantHarvestBlueprint: Planted amount below minimum threshold"
            );
            vars.totalBeanTip += params.opParams.plantTipAmount;
        }

        // Harvest in all configured fields if the conditions are met
        if (vars.userFieldHarvestResults.length > 0) {
            for (uint256 i = 0; i < vars.userFieldHarvestResults.length; i++) {
                // Harvest the pods to the user's internal balance
                uint256 harvestedBeans = beanstalk.harvest(
                    vars.userFieldHarvestResults[i].fieldId,
                    vars.userFieldHarvestResults[i].harvestablePlots,
                    LibTransfer.To.INTERNAL
                );

                // Validate post-harvest: revert if harvested amount is zero or below minimum threshold
                require(
                    harvestedBeans > 0 &&
                        harvestedBeans >= vars.userFieldHarvestResults[i].minHarvestAmount,
                    "MowPlantHarvestBlueprint: Harvested amount below minimum threshold"
                );

                // Accumulate harvested beans
                vars.totalHarvestedBeans += harvestedBeans;
            }
            // tip for harvesting includes all specified fields
            vars.totalBeanTip += params.opParams.harvestTipAmount;
        }

        // Handle tip payment
        handleBeansAndTip(
            vars.account,
            tipAddress,
            params.mowPlantHarvestParams.sourceTokenIndices,
            vars.totalBeanTip,
            vars.totalHarvestedBeans,
            vars.totalPlantedBeans,
            vars.plantedStem,
            params.mowPlantHarvestParams.maxGrownStalkPerBdv,
            params.mowPlantHarvestParams.slippageRatio
        );
    }

    /**
     * @notice Helper function to get the user state and validate against parameters
     * @param account The address of the user
     * @param params The parameters for the mow, plant and harvest operation
     * @return shouldMow True if the user should mow
     * @return shouldPlant True if the user should plant
     * @return userFieldHarvestResults An array of structs containing the harvestable pods
     * and plots for the user for each field id where operator provided data
     */
    function _getAndValidateUserState(
        address account,
        uint256 previousSeasonTimestamp,
        MowPlantHarvestBlueprintStruct calldata params
    )
        internal
        view
        returns (
            bool shouldMow,
            bool shouldPlant,
            UserFieldHarvestResults[] memory userFieldHarvestResults
        )
    {
        // get user state
        (
            uint256 totalClaimableStalk,
            uint256 totalPlantableBeans,
            UserFieldHarvestResults[] memory userFieldHarvestResults
        ) = _getUserState(account, params.mowPlantHarvestParams.fieldHarvestConfigs);

        // validate params - only revert if none of the conditions are met
        shouldMow = _checkMowConditions(
            params.mowPlantHarvestParams.minTwaDeltaB,
            params.mowPlantHarvestParams.minMowAmount,
            totalClaimableStalk,
            previousSeasonTimestamp
        );
        shouldPlant =
            totalPlantableBeans > 0 &&
            totalPlantableBeans >= params.mowPlantHarvestParams.minPlantAmount;

        require(
            shouldMow || shouldPlant || userFieldHarvestResults.length > 0,
            "MowPlantHarvestBlueprint: None of the order conditions are met"
        );

        return (shouldMow, shouldPlant, userFieldHarvestResults);
    }

    /**
     * @notice Check mow conditions to trigger a mow
     * @dev A mow happens when:
     * - `MINUTES_AFTER_SUNRISE` has passed since the last sunrise call
     * - The protocol is about to start the next season above the value target.
     * - The user has enough claimable stalk such as he gets more yield.
     * @return bool True if the user should mow, false otherwise
     */
    function _checkMowConditions(
        uint256 minTwaDeltaB,
        uint256 minMowAmount,
        uint256 totalClaimableStalk,
        uint256 previousSeasonTimestamp
    ) internal view returns (bool) {
        if (block.timestamp - previousSeasonTimestamp < MINUTES_AFTER_SUNRISE) return false;

        // if the totalDeltaB and totalClaimableStalk are both greater than the min amount, return true
        // This also guards against double dipping the blueprint after planting or harvesting since stalk will be 0
        int256 deltaB = beanstalk.totalDeltaB();
        return totalClaimableStalk > minMowAmount && deltaB > 0 && uint256(deltaB) > minTwaDeltaB;
    }

    /**
     * @notice helper function to get the user state to compare against parameters
     * @dev For a field where the account holds at most MAX_PLOTS_TO_SCAN Plots and cumulative
     * harvestable Plots across fields stay within MAX_PLOTS_TO_HARVEST, harvestable Plots are
     * read on-chain and all of them are harvested; the field is skipped while they are below
     * minHarvestAmount. Above either cap, the operator-provided Plot list is used (with
     * executions limited to once per order per Season by BlueprintBase), and minHarvestAmount
     * is checked after harvesting.
     * Increasing the total claimable stalk when planting or harvesting does not really matter
     * since we mow by default if we plant or harvest.
     */
    function _getUserState(
        address account,
        FieldHarvestConfig[] memory fieldHarvestConfigs
    )
        internal
        view
        returns (
            uint256 totalClaimableStalk,
            uint256 totalPlantableBeans,
            UserFieldHarvestResults[] memory userFieldHarvestResults
        )
    {
        address[] memory whitelistedTokens = beanstalk.getWhitelistedTokens();

        // check how much claimable stalk the user by all whitelisted tokens combined
        uint256[] memory grownStalks = beanstalk.balanceOfGrownStalkMultiple(
            account,
            whitelistedTokens
        );
        for (uint256 i = 0; i < grownStalks.length; i++) {
            totalClaimableStalk += grownStalks[i];
        }

        // check if user has plantable beans
        totalPlantableBeans = beanstalk.balanceOfEarnedBeans(account);

        // Deduplicate signed field entries before planning so the same field is never harvested twice,
        // taking the highest signed minHarvestAmount when a fieldId is repeated.
        fieldHarvestConfigs = _deduplicateFieldHarvestConfigs(fieldHarvestConfigs);

        // for every field id, find the Plots to harvest
        userFieldHarvestResults = new UserFieldHarvestResults[](fieldHarvestConfigs.length);
        uint256 index;
        uint256 remainingHarvestSlots = MAX_PLOTS_TO_HARVEST;
        for (uint256 i = 0; i < fieldHarvestConfigs.length; i++) {
            uint256 fieldId = fieldHarvestConfigs[i].fieldId;
            uint256[] memory harvestablePlots;
            bool useOperatorList = beanstalk.getPlotIndexesLengthFromAccount(account, fieldId) >
                MAX_PLOTS_TO_SCAN ||
                remainingHarvestSlots == 0;
            if (!useOperatorList) {
                // Harvest every Plot that is at least partially harvestable, up to the remaining cap
                uint256 harvestablePods;
                bool exceededHarvestCap;
                (harvestablePlots, harvestablePods, exceededHarvestCap) = _getHarvestablePlots(
                    account,
                    fieldId,
                    remainingHarvestSlots
                );
                if (exceededHarvestCap) {
                    useOperatorList = true;
                } else {
                    // Skip the field until its harvestable Pods reach the signed minimum
                    if (harvestablePods < fieldHarvestConfigs[i].minHarvestAmount) continue;
                    remainingHarvestSlots -= harvestablePlots.length;
                }
            }
            if (useOperatorList) {
                // Too many Plots to read or harvest on-chain: use the operator's list
                bytes memory operatorData = beanstalk.getTractorData(HARVEST_DATA_KEY + fieldId);
                if (operatorData.length == 0) continue;
                harvestablePlots = abi.decode(operatorData, (uint256[]));
            }
            if (harvestablePlots.length == 0) continue;

            userFieldHarvestResults[index] = UserFieldHarvestResults({
                fieldId: fieldId,
                minHarvestAmount: fieldHarvestConfigs[i].minHarvestAmount,
                harvestablePlots: harvestablePlots
            });
            index++;
        }

        assembly {
            mstore(userFieldHarvestResults, index)
        }

        return (totalClaimableStalk, totalPlantableBeans, userFieldHarvestResults);
    }

    /**
     * @notice Deduplicates signed field harvest configurations by `fieldId`, retaining the
     * maximum `minHarvestAmount` for any repeated `fieldId`.
     */
    function _deduplicateFieldHarvestConfigs(
        FieldHarvestConfig[] memory configs
    ) internal pure returns (FieldHarvestConfig[] memory normalized) {
        normalized = new FieldHarvestConfig[](configs.length);
        uint256 uniqueCount;
        for (uint256 i = 0; i < configs.length; i++) {
            uint256 fieldId = configs[i].fieldId;
            uint256 minHarvestAmount = configs[i].minHarvestAmount;
            bool found;
            for (uint256 j = 0; j < uniqueCount; j++) {
                if (normalized[j].fieldId == fieldId) {
                    if (minHarvestAmount > normalized[j].minHarvestAmount) {
                        normalized[j].minHarvestAmount = minHarvestAmount;
                    }
                    found = true;
                    break;
                }
            }
            if (!found) {
                normalized[uniqueCount] = FieldHarvestConfig({
                    fieldId: fieldId,
                    minHarvestAmount: minHarvestAmount
                });
                uniqueCount++;
            }
        }
        assembly {
            mstore(normalized, uniqueCount)
        }
    }

    /**
     * @notice Returns every Plot of `account` in `fieldId` that is at least partially
     * harvestable, and the total Pods harvestable from them, unless more than
     * `maxPlotsToHarvest` harvestable Plots are found.
     * @dev Harvesting moves through the Pod line in order, so a Plot is harvestable exactly
     * when its index is below the field's harvestable index. Exits early and sets
     * `exceededHarvestCap` if more than `maxPlotsToHarvest` harvestable Plots exist so dust
     * Plots cannot push harvesting over the transaction gas limit.
     */
    function _getHarvestablePlots(
        address account,
        uint256 fieldId,
        uint256 maxPlotsToHarvest
    )
        internal
        view
        returns (
            uint256[] memory harvestablePlots,
            uint256 harvestablePods,
            bool exceededHarvestCap
        )
    {
        harvestablePlots = beanstalk.getPlotIndexesFromAccount(account, fieldId);
        uint256 harvestableIndex = beanstalk.harvestableIndex(fieldId);
        uint256 count;
        for (uint256 i = 0; i < harvestablePlots.length; i++) {
            uint256 plotIndex = harvestablePlots[i];
            if (plotIndex >= harvestableIndex) continue;
            if (count == maxPlotsToHarvest) {
                return (new uint256[](0), 0, true);
            }
            uint256 pods = beanstalk.plot(account, fieldId, plotIndex);
            uint256 harvestableFromPlot = harvestableIndex - plotIndex;
            harvestablePods += harvestableFromPlot < pods ? harvestableFromPlot : pods;
            // compact in place; count <= i so no unread entry is overwritten
            harvestablePlots[count] = plotIndex;
            count++;
        }
        assembly {
            mstore(harvestablePlots, count)
        }
    }

    /**
     * @notice Handles tip payment
     * @param account The account to withdraw for
     * @param tipAddress The address to send the tip to
     * @param sourceTokenIndices The indices of the source tokens to withdraw from
     * @param totalBeanTip The total tip for mowing, planting and harvesting
     * @param totalHarvestedBeans Total beans harvested in this transaction (in internal balance)
     * @param totalPlantedBeans Total beans planted in this transaction (deposited by plant())
     * @param plantedStem The stem of the planted deposit (for withdrawal if needed)
     * @param maxGrownStalkPerBdv The maximum amount of grown stalk allowed to be used for the withdrawal, per bdv
     * @param slippageRatio The price slippage ratio for a lp token withdrawal
     */
    function handleBeansAndTip(
        address account,
        address tipAddress,
        uint8[] memory sourceTokenIndices,
        int256 totalBeanTip,
        uint256 totalHarvestedBeans,
        uint256 totalPlantedBeans,
        int96 plantedStem,
        uint256 maxGrownStalkPerBdv,
        uint256 slippageRatio
    ) internal {
        // When tip is zero or negative (operator pays publisher), no withdrawal is needed.
        // Transfer any operator-paid tip first so it arrives in `account`'s INTERNAL balance
        // before depositing harvested beans + negative tip together.
        if (totalBeanTip <= 0) {
            _tip(account, tipAddress, totalBeanTip);

            uint256 toDeposit = totalHarvestedBeans +
                (totalBeanTip < 0 ? uint256(-totalBeanTip) : 0);
            if (toDeposit > 0) {
                beanstalk.deposit(beanToken, toDeposit, LibTransfer.From.INTERNAL);
            }
            return;
        }

        uint256 tipAmount = uint256(totalBeanTip);

        // Check if tip source is Bean - enables direct use of harvested/planted beans
        bool tipWithBean = _resolvedSourceIsBean(sourceTokenIndices);

        if (tipWithBean) {
            // Bean tip flow: use harvested/planted beans directly without extra withdrawals
            if (totalHarvestedBeans < tipAmount) {
                uint256 neededFromPlanted = tipAmount - totalHarvestedBeans;
                uint256 withdrawFromPlanted = 0;

                if (
                    totalPlantedBeans > 0 &&
                    _isPlantedCrateEligible(account, plantedStem, maxGrownStalkPerBdv)
                ) {
                    withdrawFromPlanted = neededFromPlanted < totalPlantedBeans
                        ? neededFromPlanted
                        : totalPlantedBeans;
                }

                if (withdrawFromPlanted > 0) {
                    beanstalk.withdrawDeposit(
                        beanToken,
                        plantedStem,
                        withdrawFromPlanted,
                        LibTransfer.To.INTERNAL
                    );
                }

                // If planted wasn't enough, withdraw from other sources
                uint256 remainingNeeded = neededFromPlanted - withdrawFromPlanted;
                if (remainingNeeded > 0) {
                    _withdrawBeansOnly(
                        account,
                        sourceTokenIndices,
                        remainingNeeded,
                        maxGrownStalkPerBdv,
                        slippageRatio
                    );
                }
            } else if (totalHarvestedBeans > tipAmount) {
                beanstalk.deposit(
                    beanToken,
                    totalHarvestedBeans - tipAmount,
                    LibTransfer.From.INTERNAL
                );
            }

            _tip(account, tipAddress, totalBeanTip);
        } else {
            // Non-Bean source: deposit harvested beans back, then withdraw tip from user's deposits
            if (totalHarvestedBeans > 0) {
                beanstalk.deposit(beanToken, totalHarvestedBeans, LibTransfer.From.INTERNAL);
            }

            _withdrawBeansOnly(
                account,
                sourceTokenIndices,
                tipAmount,
                maxGrownStalkPerBdv,
                slippageRatio
            );

            _tip(account, tipAddress, totalBeanTip);
        }
    }

    function _isPlantedCrateEligible(
        address account,
        int96 plantedStem,
        uint256 maxGrownStalkPerBdv
    ) internal view returns (bool) {
        // Use the merged crate's actual Grown Stalk per BDV (matches SiloHelpers._growthStem),
        // since Auto Convert can place an adjusted deposit at the same mature stem.
        (, uint256 plantedBdv) = beanstalk.getDeposit(account, beanToken, plantedStem);
        if (plantedBdv > 0) {
            uint256 actualGrownStalkPerBdv = beanstalk.grownStalkForDeposit(
                account,
                beanToken,
                plantedStem
            ) / plantedBdv;
            return actualGrownStalkPerBdv <= maxGrownStalkPerBdv;
        }
        int256 plantedGrowth = int256(beanstalk.stemTipForToken(beanToken)) - int256(plantedStem);
        return plantedGrowth <= 0 || uint256(plantedGrowth) <= maxGrownStalkPerBdv;
    }

    /**
     * @notice Helper function that withdraws beans from sources without tipping
     * @dev Used when we need to supplement harvested/planted beans with additional withdrawals
     * @param account The account to withdraw for
     * @param sourceTokenIndices The indices of the source tokens to withdraw from
     * @param amount The amount of beans to withdraw
     * @param maxGrownStalkPerBdv The maximum amount of grown stalk allowed to be used for the withdrawal, per bdv
     * @param slippageRatio The price slippage ratio for a lp token withdrawal
     */
    function _withdrawBeansOnly(
        address account,
        uint8[] memory sourceTokenIndices,
        uint256 amount,
        uint256 maxGrownStalkPerBdv,
        uint256 slippageRatio
    ) internal {
        // Create filter params for the withdrawal plan
        LibSiloHelpers.FilterParams memory filterParams = LibSiloHelpers.getDefaultFilterParams(
            maxGrownStalkPerBdv
        );

        // Resolve and sync eligible candidate Wells BEFORE planning so stale pre-sync quotes
        // cannot omit a usable Well or prematurely reject tip funding.
        _syncCandidateWells(account, sourceTokenIndices, beanToken, address(beanstalk));

        // Get withdrawal plan for the needed amount
        LibSiloHelpers.WithdrawalPlan memory withdrawalPlan = siloHelpers.getWithdrawalPlan(
            account,
            sourceTokenIndices,
            amount,
            filterParams
        );

        // Sync any unsynced LP Wells and re-plan until every Well in the final plan is synced
        uint256 maxSyncPasses = beanstalk.getWhitelistStatuses().length;
        for (uint256 i = 0; i < maxSyncPasses; i++) {
            if (!_syncUnsyncedWells(withdrawalPlan.sourceTokens, beanToken, address(beanstalk))) {
                break;
            }
            withdrawalPlan = siloHelpers.getWithdrawalPlan(
                account,
                sourceTokenIndices,
                amount,
                filterParams
            );
        }

        require(
            withdrawalPlan.totalAvailableBeans >= amount,
            "MowPlantHarvestBlueprint: Insufficient tip beans"
        );

        // Execute the withdrawal plan
        uint256 amountWithdrawn = LibSiloHelpers.executeWithdrawalPlan(
            beanstalk,
            siloHelpers,
            account,
            slippageRatio,
            LibTransfer.To.INTERNAL,
            withdrawalPlan
        );

        require(amountWithdrawn >= amount, "MowPlantHarvestBlueprint: Insufficient tip beans");
    }

    /**
     * @notice Resolves and syncs any unsynced LP Wells eligible to fund `account` before planning
     */
    function _syncCandidateWells(
        address account,
        uint8[] memory sourceTokenIndices,
        address _beanToken,
        address protocol
    ) internal {
        if (sourceTokenIndices.length == 0) return;

        IBeanstalk.WhitelistStatus[] memory ws = beanstalk.getWhitelistStatuses();
        uint8 firstIdx = sourceTokenIndices[0];
        if (
            firstIdx == siloHelpers.LOWEST_PRICE_STRATEGY() ||
            firstIdx == siloHelpers.LOWEST_SEED_STRATEGY()
        ) {
            for (uint256 i = 0; i < ws.length; i++) {
                if (!ws[i].isWhitelisted) continue;
                address well = ws[i].token;
                if (well == address(0) || well == _beanToken) continue;
                if (beanstalk.getTokenDepositIdsForAccountPrefix(account, well, 1).length == 0)
                    continue;
                _syncWellIfUnsynced(well, protocol);
            }
        } else {
            for (uint256 i = 0; i < sourceTokenIndices.length; i++) {
                if (sourceTokenIndices[i] >= ws.length) continue;
                address well = ws[sourceTokenIndices[i]].token;
                if (well == address(0) || well == _beanToken) continue;
                if (beanstalk.getTokenDepositIdsForAccountPrefix(account, well, 1).length == 0)
                    continue;
                _syncWellIfUnsynced(well, protocol);
            }
        }
    }

    /**
     * @notice Syncs any non-Bean Wells whose on-chain token balances differ from stored reserves
     */
    function _syncUnsyncedWells(
        address[] memory sourceTokens,
        address _beanToken,
        address protocol
    ) internal returns (bool anySynced) {
        for (uint256 i = 0; i < sourceTokens.length; i++) {
            address well = sourceTokens[i];
            if (well == address(0) || well == _beanToken) continue;
            if (_syncWellIfUnsynced(well, protocol)) {
                anySynced = true;
            }
        }
    }

    function _syncWellIfUnsynced(address well, address protocol) internal returns (bool) {
        try IWell(well).tokens() returns (IERC20[] memory tokens) {
            try IWell(well).getReserves() returns (uint256[] memory reserves) {
                for (uint256 j = 0; j < tokens.length && j < reserves.length; j++) {
                    try tokens[j].balanceOf(well) returns (uint256 bal) {
                        if (bal != reserves[j]) {
                            try IWell(well).sync(protocol, 0) {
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
     * @notice Checks if the resolved first source token is Bean
     * @dev Handles both direct token indices and strategy-based indices (LOWEST_PRICE_STRATEGY, LOWEST_SEED_STRATEGY)
     * @param sourceTokenIndices The indices of the source tokens to withdraw from
     * @return True if the first resolved source token is Bean
     */
    function _resolvedSourceIsBean(uint8[] memory sourceTokenIndices) internal view returns (bool) {
        uint8 resolvedIdx = sourceTokenIndices[0];

        if (resolvedIdx == siloHelpers.LOWEST_PRICE_STRATEGY()) {
            // For price strategy, check if Bean is the lowest priced token
            (uint8[] memory priceIndices, ) = tractorHelpers.getTokensAscendingPrice();
            if (priceIndices.length == 0) return false;
            resolvedIdx = priceIndices[0];
        } else if (resolvedIdx == siloHelpers.LOWEST_SEED_STRATEGY()) {
            // For seed strategy, check if Bean is the lowest seeded active whitelisted token
            (uint8[] memory seedIndices, ) = tractorHelpers.getTokensAscendingSeeds();
            if (seedIndices.length == 0) return false;
            resolvedIdx = seedIndices[0];
        }

        // Direct or resolved index - check if it points to Bean
        address[] memory tokens = siloHelpers.getWhitelistStatusAddresses();
        if (resolvedIdx >= tokens.length) return false;
        return tokens[resolvedIdx] == beanToken;
    }
}
