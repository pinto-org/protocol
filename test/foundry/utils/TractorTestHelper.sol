// SPDX-License-Identifier: MIT
pragma solidity >=0.6.0 <0.9.0;
pragma abicoder v2;

import {TestHelper, LibTransfer, C, IMockFBeanstalk} from "test/foundry/utils/TestHelper.sol";
import {SowBlueprint} from "contracts/ecosystem/tractor/blueprints/SowBlueprint.sol";
import {SowBlueprintBase} from "contracts/ecosystem/tractor/blueprints/SowBlueprintBase.sol";
import {TractorHelpers} from "contracts/ecosystem/tractor/utils/TractorHelpers.sol";
import {LibSiloHelpers} from "contracts/libraries/Silo/LibSiloHelpers.sol";
import {SiloHelpers} from "contracts/ecosystem/tractor/utils/SiloHelpers.sol";
import {LibTractorHelpers} from "contracts/libraries/Silo/LibTractorHelpers.sol";
import {MowPlantHarvestBlueprint} from "contracts/ecosystem/MowPlantHarvestBlueprint.sol";
import {BlueprintBase} from "contracts/ecosystem/BlueprintBase.sol";
import {LibTractor} from "contracts/libraries/LibTractor.sol";
import {LibTractorPipe} from "contracts/libraries/LibTractorPipe.sol";
import {InitAutoConvertAndTractorPipe} from "contracts/beanstalk/init/InitAutoConvertAndTractorPipe.sol";
import {IDiamondCut} from "contracts/interfaces/IDiamondCut.sol";
import {IBeanstalk} from "contracts/interfaces/IBeanstalk.sol";
import "forge-std/console.sol";

/// @dev Stands in for a blueprint that only withdraws. The library acts for the contract that calls it.
contract WithdrawalBlueprint {
    IBeanstalk private immutable beanstalk;
    SiloHelpers private immutable siloHelpers;

    constructor(address _beanstalk, SiloHelpers _siloHelpers) {
        beanstalk = IBeanstalk(_beanstalk);
        siloHelpers = _siloHelpers;
    }

    /// @param plan The plan to execute. If it is empty, the library syncs and plans.
    function withdrawBeansFromSources(
        address account,
        uint8[] memory tokenIndices,
        uint256 targetAmount,
        LibSiloHelpers.FilterParams memory filterParams,
        uint256 slippageRatio,
        LibTransfer.To mode,
        LibSiloHelpers.WithdrawalPlan memory plan
    ) external returns (uint256) {
        if (plan.sourceTokens.length != 0) {
            return
                LibSiloHelpers.executeWithdrawalPlan(
                    beanstalk,
                    siloHelpers,
                    account,
                    slippageRatio,
                    mode,
                    plan
                );
        }
        return
            _planAndWithdraw(
                account,
                tokenIndices,
                targetAmount,
                filterParams,
                slippageRatio,
                mode
            );
    }

    function _planAndWithdraw(
        address account,
        uint8[] memory tokenIndices,
        uint256 targetAmount,
        LibSiloHelpers.FilterParams memory filterParams,
        uint256 slippageRatio,
        LibTransfer.To mode
    ) private returns (uint256) {
        return
            LibSiloHelpers.withdrawBeansFromSources(
                beanstalk,
                siloHelpers,
                account,
                tokenIndices,
                targetAmount,
                filterParams,
                slippageRatio,
                mode
            );
    }
}

contract TractorTestHelper is TestHelper {
    // Add this at the top of the contract
    TractorHelpers internal tractorHelpers;
    SowBlueprint internal sowBlueprint;
    SiloHelpers internal siloHelpers;
    MowPlantHarvestBlueprint internal mowPlantHarvestBlueprint;
    WithdrawalBlueprint internal withdrawalBlueprint;

    uint256 public constant DEFAULT_FIELD_ID = 0;
    uint256 public constant PAYBACK_FIELD_ID = 1;

    enum SourceMode {
        PURE_PINTO,
        LOWEST_PRICE,
        LOWEST_SEED
    }

    function setTractorHelpers(address _tractorHelpers) internal {
        tractorHelpers = TractorHelpers(_tractorHelpers);
    }

    function setSowBlueprintv0(address _sowBlueprintv0) internal {
        sowBlueprint = SowBlueprint(_sowBlueprintv0);
    }

    function setSiloHelpers(address _siloHelpers) internal {
        siloHelpers = SiloHelpers(_siloHelpers);
    }

    function setMowPlantHarvestBlueprint(address _mowPlantHarvestBlueprint) internal {
        mowPlantHarvestBlueprint = MowPlantHarvestBlueprint(_mowPlantHarvestBlueprint);

        bytes4[] memory calls = new bytes4[](4);
        calls[0] = IBeanstalk.plant.selector;
        calls[1] = IBeanstalk.harvest.selector;
        calls[2] = IBeanstalk.deposit.selector;
        calls[3] = IMockFBeanstalk.withdrawDeposit.selector;
        approveTestTractorPipe(
            _mowPlantHarvestBlueprint,
            MowPlantHarvestBlueprint.mowPlantHarvestBlueprint.selector,
            calls,
            mowPlantHarvestBlueprint
        );
    }

    /// @dev Deploys the WithdrawalBlueprint and approves it.
    function approveWithdrawalTractorPipe() internal {
        withdrawalBlueprint = new WithdrawalBlueprint(address(bs), siloHelpers);
        address target = address(withdrawalBlueprint);
        bytes4[] memory calls = new bytes4[](2);
        calls[0] = IBeanstalk.withdrawDeposits.selector;
        calls[1] = IBeanstalk.transferInternalTokenFrom.selector;
        LibTractorPipe.Callback[] memory callbacks = new LibTractorPipe.Callback[](1);
        callbacks[0] = LibTractorPipe.Callback(target, target.codehash, calls);

        LibTractorPipe.Policy[] memory policies = new LibTractorPipe.Policy[](1);
        policies[0] = LibTractorPipe.Policy(
            target,
            WithdrawalBlueprint.withdrawBeansFromSources.selector,
            target.codehash,
            callbacks
        );
        installTractorPipePolicies(policies);
    }

    function approveSowTractorPipe() internal {
        bytes4[] memory calls = new bytes4[](2);
        calls[0] = IBeanstalk.sowWithMin.selector;
        calls[1] = IBeanstalk.sowWithReferral.selector;
        approveTestTractorPipe(
            address(sowBlueprint),
            SowBlueprint.sowBlueprint.selector,
            calls,
            sowBlueprint
        );
    }

    /// @dev Like the policies of a release: SiloHelpers and SiloRedemptionHelpers are in none.
    function approveTestTractorPipe(
        address target,
        bytes4 entry,
        bytes4[] memory calls,
        BlueprintBase blueprint
    ) internal {
        LibTractorPipe.Callback[] memory callbacks = new LibTractorPipe.Callback[](2);

        // The blueprint pays the tip and withdraws itself.
        bytes4[] memory root = new bytes4[](6 + calls.length);
        root[0] = IBeanstalk.tractorUser.selector;
        root[1] = IBeanstalk.operator.selector;
        root[2] = IBeanstalk.getCurrentBlueprintHash.selector;
        root[3] = IBeanstalk.transferToken.selector;
        root[4] = IBeanstalk.transferInternalTokenFrom.selector;
        root[5] = IBeanstalk.withdrawDeposits.selector;
        for (uint256 i; i < calls.length; ++i) root[6 + i] = calls[i];
        callbacks[0] = LibTractorPipe.Callback(target, target.codehash, root);

        address helper = address(blueprint.tractorHelpers());
        bytes4[] memory tractor = new bytes4[](1);
        tractor[0] = IBeanstalk.operator.selector;
        callbacks[1] = LibTractorPipe.Callback(helper, helper.codehash, tractor);

        LibTractorPipe.Policy[] memory policies = new LibTractorPipe.Policy[](1);
        policies[0] = LibTractorPipe.Policy(target, entry, target.codehash, callbacks);
        installTractorPipePolicies(policies);
    }

    function installTractorPipePolicies(LibTractorPipe.Policy[] memory policies) internal {
        address initializer = address(new InitAutoConvertAndTractorPipe());
        address owner = bs.owner();
        vm.prank(owner);
        IDiamondCut(address(bs)).diamondCut(
            new IDiamondCut.FacetCut[](0),
            initializer,
            abi.encodeCall(InitAutoConvertAndTractorPipe.init, (address(0), "", policies))
        );
    }

    function createRequisitionWithPipeCall(
        address account,
        bytes memory pipeCallData,
        address beanstalkAddress
    ) internal returns (IMockFBeanstalk.Requisition memory) {
        // Create the blueprint
        IMockFBeanstalk.Blueprint memory blueprint = IMockFBeanstalk.Blueprint({
            publisher: account,
            data: pipeCallData,
            operatorPasteInstrs: new bytes32[](0),
            maxNonce: type(uint256).max,
            startTime: block.timestamp,
            endTime: type(uint256).max
        });

        // Get the blueprint hash
        bytes32 blueprintHash = IMockFBeanstalk(beanstalkAddress).getBlueprintHash(blueprint);

        // Get the stored private key and sign
        uint256 privateKey = getPrivateKey(account);
        bytes memory signature = signBlueprint(blueprintHash, privateKey);

        // Create and return the requisition
        return
            IMockFBeanstalk.Requisition({
                blueprint: blueprint,
                blueprintHash: blueprintHash,
                signature: signature
            });
    }

    function publishAccountRequisition(
        address account,
        IMockFBeanstalk.Requisition memory req
    ) internal {
        vm.prank(account);
        bs.publishRequisition(req);
    }

    /**
     * @notice Create a requisition for ERC1271 contract publishers (no ECDSA signing)
     * @dev For ERC1271, the signature is validated by the contract itself via isValidSignature()
     */
    function createRequisitionWithPipeCallERC1271(
        address contractPublisher,
        bytes memory pipeCallData,
        address beanstalkAddress
    ) internal view returns (IMockFBeanstalk.Requisition memory) {
        // Create the blueprint
        IMockFBeanstalk.Blueprint memory blueprint = IMockFBeanstalk.Blueprint({
            publisher: contractPublisher,
            data: pipeCallData,
            operatorPasteInstrs: new bytes32[](0),
            maxNonce: type(uint256).max,
            startTime: block.timestamp,
            endTime: type(uint256).max
        });

        // Get the blueprint hash
        bytes32 blueprintHash = IMockFBeanstalk(beanstalkAddress).getBlueprintHash(blueprint);

        // For ERC1271, we provide a dummy signature
        // The actual validation happens in the contract's isValidSignature() method
        bytes memory dummySignature = new bytes(65);

        // Create and return the requisition
        return
            IMockFBeanstalk.Requisition({
                blueprint: blueprint,
                blueprintHash: blueprintHash,
                signature: dummySignature
            });
    }

    function executeRequisition(
        address user,
        IMockFBeanstalk.Requisition memory req,
        address beanstalkAddress
    ) internal {
        vm.prank(user);
        IMockFBeanstalk(beanstalkAddress).tractor(
            IMockFBeanstalk.Requisition(req.blueprint, req.blueprintHash, req.signature),
            ""
        );
    }

    /**
     * @notice Execute a requisition with dynamic contract data
     * @param user The operator executing the requisition
     * @param req The requisition to execute
     * @param beanstalkAddress The Beanstalk address
     * @param dynamicData Array of ContractData for transient storage
     */
    function executeRequisitionWithDynamicData(
        address user,
        IMockFBeanstalk.Requisition memory req,
        address beanstalkAddress,
        IMockFBeanstalk.ContractData[] memory dynamicData
    ) internal {
        vm.prank(user);
        IMockFBeanstalk(beanstalkAddress).tractorDynamicData(
            IMockFBeanstalk.Requisition(req.blueprint, req.blueprintHash, req.signature),
            "",
            dynamicData
        );
    }

    /**
     * @notice Create ContractData for harvest operations
     * @param account The account to query harvestable plots for
     * @param fieldIds Array of field IDs to create harvest data for
     * @return dynamicData Array of ContractData containing harvest information
     */
    function createHarvestDynamicData(
        address account,
        uint256[] memory fieldIds
    ) internal view returns (IMockFBeanstalk.ContractData[] memory dynamicData) {
        dynamicData = new IMockFBeanstalk.ContractData[](fieldIds.length);

        for (uint256 i = 0; i < fieldIds.length; i++) {
            uint256 fieldId = fieldIds[i];

            // Get harvestable plot indexes
            uint256[] memory harvestablePlotIndexes = _getHarvestablePlotIndexes(account, fieldId);

            // Create ContractData with key = HARVEST_DATA_KEY + fieldId
            uint256 key = mowPlantHarvestBlueprint.HARVEST_DATA_KEY() + fieldId;
            dynamicData[i] = IMockFBeanstalk.ContractData({
                key: key,
                value: abi.encode(harvestablePlotIndexes)
            });
        }
    }

    /**
     * @notice Calculate harvestable plots for a given account and field
     * @dev Simulates what operator would calculate off-chain
     * @return harvestablePlotIndexes Array of harvestable plot indexes
     */
    function _getHarvestablePlotIndexes(
        address account,
        uint256 fieldId
    ) internal view returns (uint256[] memory) {
        // Get plot indexes for the account
        uint256[] memory plotIndexes = bs.getPlotIndexesFromAccount(account, fieldId);
        uint256 harvestableIndex = bs.harvestableIndex(fieldId);

        if (plotIndexes.length == 0) {
            return new uint256[](0);
        }

        // Temporary array to collect harvestable plots
        uint256[] memory tempPlots = new uint256[](plotIndexes.length);
        uint256 harvestableCount = 0;

        for (uint256 i = 0; i < plotIndexes.length; i++) {
            uint256 plotIndex = plotIndexes[i];
            uint256 plotPods = bs.plot(account, fieldId, plotIndex);

            if (plotIndex + plotPods <= harvestableIndex) {
                // Fully harvestable
                tempPlots[harvestableCount] = plotIndex;
                harvestableCount++;
            } else if (plotIndex < harvestableIndex) {
                // Partially harvestable
                tempPlots[harvestableCount] = plotIndex;
                harvestableCount++;
            }
        }

        // Resize to actual count
        uint256[] memory harvestablePlots = new uint256[](harvestableCount);
        for (uint256 i = 0; i < harvestableCount; i++) {
            harvestablePlots[i] = tempPlots[i];
        }

        return harvestablePlots;
    }

    // Helper function to sign blueprints
    function signBlueprint(bytes32 hash, uint256 pk) internal returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, hash);
        return abi.encodePacked(r, s, v);
    }

    /**
     * @notice Helper function to setup a blueprint for withdrawing beans
     */
    function setupWithdrawBeansBlueprint(
        address account,
        uint256 withdrawAmount,
        uint8[] memory sourceTokenIndices,
        uint256 maxGrownStalkPerBdv,
        LibTransfer.To mode
    ) internal returns (IMockFBeanstalk.Requisition memory) {
        LibSiloHelpers.FilterParams memory filterParams = LibSiloHelpers.getDefaultFilterParams(
            maxGrownStalkPerBdv
        );
        LibSiloHelpers.WithdrawalPlan memory emptyPlan;
        // Create the withdrawBeansFromSources pipe call
        IMockFBeanstalk.AdvancedPipeCall[] memory pipes = new IMockFBeanstalk.AdvancedPipeCall[](1);
        pipes[0] = IMockFBeanstalk.AdvancedPipeCall({
            target: address(withdrawalBlueprint),
            callData: abi.encodeWithSelector(
                WithdrawalBlueprint.withdrawBeansFromSources.selector,
                account,
                sourceTokenIndices,
                withdrawAmount,
                filterParams,
                0.01e18, // 1%
                uint8(mode),
                emptyPlan
            ),
            clipboard: hex"0000"
        });

        // Wrap the pipe calls in a farm call
        IMockFBeanstalk.AdvancedFarmCall[] memory calls = new IMockFBeanstalk.AdvancedFarmCall[](1);
        calls[0] = IMockFBeanstalk.AdvancedFarmCall({
            callData: abi.encodeWithSelector(IMockFBeanstalk.advancedPipe.selector, pipes, 0),
            clipboard: ""
        });

        // Encode the advancedFarm call
        bytes memory data = abi.encodeWithSelector(IMockFBeanstalk.advancedFarm.selector, calls);

        // Create the blueprint
        IMockFBeanstalk.Blueprint memory blueprint = IMockFBeanstalk.Blueprint({
            publisher: account,
            data: data,
            operatorPasteInstrs: new bytes32[](0),
            maxNonce: type(uint256).max,
            startTime: block.timestamp,
            endTime: type(uint256).max
        });

        // Get the blueprint hash
        bytes32 blueprintHash = bs.getBlueprintHash(blueprint);

        // Get the stored private key and sign
        uint256 privateKey = getPrivateKey(account);
        bytes memory signature = signBlueprint(blueprintHash, privateKey);

        // Create and return the requisition
        return
            IMockFBeanstalk.Requisition({
                blueprint: blueprint,
                blueprintHash: blueprintHash,
                signature: signature
            });
    }

    //////////////////////////// SowBlueprintv0 ////////////////////////////

    // Helper function that takes SowAmounts struct
    function setupSowBlueprintv0Blueprint(
        address account,
        SourceMode sourceMode,
        SowBlueprintBase.SowAmounts memory sowAmounts,
        uint256 minTemp,
        int256 operatorTipAmount,
        address tipAddress,
        uint256 maxPodlineLength,
        uint256 maxGrownStalkLimitPerBdv,
        uint256 runBlocksAfterSunrise
    )
        public
        returns (
            IMockFBeanstalk.Requisition memory,
            SowBlueprintBase.SowBlueprintStruct memory params
        )
    {
        // Create the SowBlueprintStruct using the helper function
        params = createSowBlueprintStruct(
            uint8(sourceMode),
            sowAmounts,
            minTemp,
            operatorTipAmount,
            tipAddress,
            maxPodlineLength,
            maxGrownStalkLimitPerBdv,
            runBlocksAfterSunrise,
            address(tractorHelpers),
            address(bs)
        );

        // Create the pipe call data
        bytes memory pipeCallData = createSowBlueprintv0CallData(params);

        // Create the requisition using the pipe call data
        IMockFBeanstalk.Requisition memory req = createRequisitionWithPipeCall(
            account,
            pipeCallData,
            address(bs)
        );

        // Publish the requisition
        publishAccountRequisition(account, req);

        return (req, params);
    }

    // Helper function to create SowBlueprintStruct
    function createSowBlueprintStruct(
        uint8 sourceMode,
        SowBlueprintBase.SowAmounts memory sowAmounts,
        uint256 minTemp,
        int256 operatorTipAmount,
        address tipAddress,
        uint256 maxPodlineLength,
        uint256 maxGrownStalkLimitPerBdv,
        uint256 runBlocksAfterSunrise,
        address tractorHelpersAddress,
        address bsAddress
    ) internal view returns (SowBlueprintBase.SowBlueprintStruct memory) {
        // Create default whitelisted operators array with msg.sender
        address[] memory whitelistedOps = new address[](3);
        whitelistedOps[0] = msg.sender;
        whitelistedOps[1] = tipAddress;
        whitelistedOps[2] = address(this);

        // Create array with single index for the token based on source mode
        uint8[] memory sourceTokenIndices = new uint8[](1);
        if (sourceMode == uint8(SourceMode.PURE_PINTO)) {
            sourceTokenIndices[0] = TractorHelpers(tractorHelpersAddress).getTokenIndex(
                IMockFBeanstalk(bsAddress).getBeanToken()
            );
        } else if (sourceMode == uint8(SourceMode.LOWEST_PRICE)) {
            sourceTokenIndices[0] = type(uint8).max;
        } else {
            // LOWEST_SEED
            sourceTokenIndices[0] = type(uint8).max - 1;
        }

        // Create SowParams struct
        SowBlueprintBase.SowParams memory sowParams = SowBlueprintBase.SowParams({
            sourceTokenIndices: sourceTokenIndices,
            sowAmounts: sowAmounts,
            minTemp: minTemp,
            maxPodlineLength: maxPodlineLength,
            maxGrownStalkPerBdv: maxGrownStalkLimitPerBdv,
            runBlocksAfterSunrise: runBlocksAfterSunrise,
            slippageRatio: 0.01e18 // 1%
        });

        // Create OperatorParams struct
        BlueprintBase.OperatorParams memory opParams = BlueprintBase.OperatorParams({
            whitelistedOperators: whitelistedOps,
            tipAddress: tipAddress,
            operatorTipAmount: operatorTipAmount
        });

        return SowBlueprintBase.SowBlueprintStruct({sowParams: sowParams, opParams: opParams});
    }

    // Helper to create the calldata for sowBlueprint
    function createSowBlueprintv0CallData(
        SowBlueprintBase.SowBlueprintStruct memory params
    ) internal view returns (bytes memory) {
        // Create the sowBlueprint pipe call
        IMockFBeanstalk.AdvancedPipeCall[] memory pipes = new IMockFBeanstalk.AdvancedPipeCall[](1);

        pipes[0] = IMockFBeanstalk.AdvancedPipeCall({
            target: address(sowBlueprint),
            callData: abi.encodeWithSelector(SowBlueprint.sowBlueprint.selector, params),
            clipboard: hex"0000"
        });

        // Wrap the pipe calls in a farm call
        IMockFBeanstalk.AdvancedFarmCall[] memory calls = new IMockFBeanstalk.AdvancedFarmCall[](1);
        calls[0] = IMockFBeanstalk.AdvancedFarmCall({
            callData: abi.encodeWithSelector(IMockFBeanstalk.advancedPipe.selector, pipes, 0),
            clipboard: ""
        });

        // Return the encoded farm call
        return abi.encodeWithSelector(IMockFBeanstalk.advancedFarm.selector, calls);
    }

    //////////////////////////// MowPlantHarvestBlueprint ////////////////////////////

    function setupMowPlantHarvestBlueprint(
        address account,
        SourceMode sourceMode,
        uint256 minMowAmount,
        uint256 minTwaDeltaB,
        uint256 minPlantAmount,
        uint256 minHarvestAmount,
        address tipAddress,
        int256 mowTipAmount,
        int256 plantTipAmount,
        int256 harvestTipAmount,
        uint256 maxGrownStalkPerBdv
    )
        internal
        returns (
            IMockFBeanstalk.Requisition memory,
            MowPlantHarvestBlueprint.MowPlantHarvestBlueprintStruct memory params
        )
    {
        // build struct params
        params = createMowPlantHarvestBlueprintStruct(
            uint8(sourceMode),
            minMowAmount,
            minTwaDeltaB,
            minPlantAmount,
            minHarvestAmount,
            tipAddress,
            mowTipAmount,
            plantTipAmount,
            harvestTipAmount,
            maxGrownStalkPerBdv
        );

        // create pipe call data
        bytes memory pipeCallData = createMowPlantHarvestBlueprintCallData(params);

        // create requisition
        IMockFBeanstalk.Requisition memory req = createRequisitionWithPipeCall(
            account,
            pipeCallData,
            address(bs)
        );

        // publish requisition
        publishAccountRequisition(account, req);

        return (req, params);
    }

    // Creates and returns the struct params for the mowPlantHarvestBlueprint
    function createMowPlantHarvestBlueprintStruct(
        uint8 sourceMode,
        uint256 minMowAmount,
        uint256 minTwaDeltaB,
        uint256 minPlantAmount,
        uint256 minHarvestAmount,
        address tipAddress,
        int256 mowTipAmount,
        int256 plantTipAmount,
        int256 harvestTipAmount,
        uint256 maxGrownStalkPerBdv
    ) internal view returns (MowPlantHarvestBlueprint.MowPlantHarvestBlueprintStruct memory) {
        // Create default whitelisted operators array with msg.sender
        address[] memory whitelistedOps = new address[](3);
        whitelistedOps[0] = msg.sender;
        whitelistedOps[1] = tipAddress;
        whitelistedOps[2] = address(this);

        // Create array with single index for the token based on source mode
        uint8[] memory sourceTokenIndices = new uint8[](1);
        if (sourceMode == uint8(SourceMode.PURE_PINTO)) {
            sourceTokenIndices[0] = tractorHelpers.getTokenIndex(
                IMockFBeanstalk(address(bs)).getBeanToken()
            );
        } else if (sourceMode == uint8(SourceMode.LOWEST_PRICE)) {
            sourceTokenIndices[0] = type(uint8).max;
        } else {
            // LOWEST_SEED
            sourceTokenIndices[0] = type(uint8).max - 1;
        }

        // create per-field-id harvest configs
        MowPlantHarvestBlueprint.FieldHarvestConfig[]
            memory fieldHarvestConfigs = createFieldHarvestConfigs(minHarvestAmount);

        // Create MowPlantHarvestParams struct
        MowPlantHarvestBlueprint.MowPlantHarvestParams
            memory mowPlantHarvestParams = MowPlantHarvestBlueprint.MowPlantHarvestParams({
                minMowAmount: minMowAmount,
                minTwaDeltaB: minTwaDeltaB,
                minPlantAmount: minPlantAmount,
                fieldHarvestConfigs: fieldHarvestConfigs,
                sourceTokenIndices: sourceTokenIndices,
                maxGrownStalkPerBdv: maxGrownStalkPerBdv,
                slippageRatio: 0.01e18 // 1%
            });

        // create OperatorParamsExtended struct
        MowPlantHarvestBlueprint.OperatorParamsExtended
            memory opParamsExtended = createOperatorParamsExtended(
                whitelistedOps,
                tipAddress,
                mowTipAmount,
                plantTipAmount,
                harvestTipAmount
            );

        return
            MowPlantHarvestBlueprint.MowPlantHarvestBlueprintStruct({
                mowPlantHarvestParams: mowPlantHarvestParams,
                opParams: opParamsExtended
            });
    }

    function createFieldHarvestConfigs(
        uint256 minHarvestAmount
    )
        internal
        view
        returns (MowPlantHarvestBlueprint.FieldHarvestConfig[] memory fieldHarvestConfigs)
    {
        fieldHarvestConfigs = new MowPlantHarvestBlueprint.FieldHarvestConfig[](2);
        // default field id
        fieldHarvestConfigs[0] = MowPlantHarvestBlueprint.FieldHarvestConfig({
            fieldId: DEFAULT_FIELD_ID,
            minHarvestAmount: minHarvestAmount
        });
        // expected payback field id
        fieldHarvestConfigs[1] = MowPlantHarvestBlueprint.FieldHarvestConfig({
            fieldId: PAYBACK_FIELD_ID,
            minHarvestAmount: minHarvestAmount
        });
        return fieldHarvestConfigs;
    }

    function createMowPlantHarvestBlueprintCallData(
        MowPlantHarvestBlueprint.MowPlantHarvestBlueprintStruct memory params
    ) internal view returns (bytes memory) {
        // create the mowPlantHarvestBlueprint pipe call
        IMockFBeanstalk.AdvancedPipeCall[] memory pipes = new IMockFBeanstalk.AdvancedPipeCall[](1);

        pipes[0] = IMockFBeanstalk.AdvancedPipeCall({
            target: address(mowPlantHarvestBlueprint),
            callData: abi.encodeWithSelector(
                MowPlantHarvestBlueprint.mowPlantHarvestBlueprint.selector,
                params
            ),
            clipboard: hex"0000"
        });

        // wrap the pipe calls in a farm call
        IMockFBeanstalk.AdvancedFarmCall[] memory calls = new IMockFBeanstalk.AdvancedFarmCall[](1);
        calls[0] = IMockFBeanstalk.AdvancedFarmCall({
            callData: abi.encodeWithSelector(IMockFBeanstalk.advancedPipe.selector, pipes, 0),
            clipboard: ""
        });

        // return the encoded farm call
        return abi.encodeWithSelector(IMockFBeanstalk.advancedFarm.selector, calls);
    }

    function createOperatorParamsExtended(
        address[] memory whitelistedOps,
        address tipAddress,
        int256 mowTipAmount,
        int256 plantTipAmount,
        int256 harvestTipAmount
    ) internal view returns (MowPlantHarvestBlueprint.OperatorParamsExtended memory) {
        // create OperatorParams struct
        BlueprintBase.OperatorParams memory opParams = BlueprintBase.OperatorParams({
            whitelistedOperators: whitelistedOps,
            tipAddress: tipAddress,
            operatorTipAmount: 0 // plain operator tip amount is not used in this blueprint
        });

        // create OperatorParamsExtended struct
        MowPlantHarvestBlueprint.OperatorParamsExtended
            memory opParamsExtended = MowPlantHarvestBlueprint.OperatorParamsExtended({
                baseOpParams: opParams,
                mowTipAmount: mowTipAmount,
                plantTipAmount: plantTipAmount,
                harvestTipAmount: harvestTipAmount
            });

        return opParamsExtended;
    }
}
