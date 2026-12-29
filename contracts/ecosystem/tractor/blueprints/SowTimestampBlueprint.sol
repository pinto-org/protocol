// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {SowBlueprintBase, LibSiloHelpers} from "./SowBlueprintBase.sol";

/**
 * @title SowTimestampBlueprint
 * @notice Block-time-independent Tractor Sow blueprint that gates execution on elapsed seconds
 * after Sunrise (`block.timestamp - beanstalk.time().timestamp >= runSecondsAfterSunrise`) instead
 * of block count (`runBlocksAfterSunrise`).
 * @dev Supports both standard and referral Sow executions in a single immutable blueprint contract
 * while reusing all audited withdrawal, Well-sync, tipping, and order-accounting logic from
 * {SowBlueprintBase}. Exposes distinct `sowBlueprintTimestamp` / `sowBlueprintTimestampReferral`
 * selectors so legacy block-based clients cannot silently submit block counts as seconds.
 */
contract SowTimestampBlueprint is SowBlueprintBase {
    /**
     * @notice Timestamp-based sow parameters.
     * @param sourceTokenIndices Indices of source tokens to withdraw from.
     * @param sowAmounts Amounts for sowing.
     * @param minTemp Minimum temperature required for sowing.
     * @param maxPodlineLength Maximum podline length allowed.
     * @param maxGrownStalkPerBdv Maximum grown stalk per BDV allowed.
     * @param runSecondsAfterSunrise Minimum elapsed seconds after Sunrise before executing
     *        (e.g., 600 to execute after the 10-minute Morning Auction).
     * @param slippageRatio The price slippage ratio for an LP token withdrawal.
     */
    struct SowTimestampParams {
        uint8[] sourceTokenIndices;
        SowAmounts sowAmounts;
        uint256 minTemp;
        uint256 maxPodlineLength;
        uint256 maxGrownStalkPerBdv;
        uint256 runSecondsAfterSunrise;
        uint256 slippageRatio;
    }

    /**
     * @notice Main struct for timestamp-based sow blueprint execution.
     */
    struct SowTimestampBlueprintStruct {
        SowTimestampParams sowParams;
        OperatorParams opParams;
    }

    /**
     * @notice Struct for timestamp-based sow blueprint execution with a referral address.
     */
    struct SowTimestampReferralBlueprintStruct {
        SowTimestampBlueprintStruct params;
        address referral;
    }

    constructor(
        address _beanstalk,
        address _owner,
        address _tractorHelpers,
        address _siloHelpers
    ) SowBlueprintBase(_beanstalk, _owner, _tractorHelpers, _siloHelpers) {}

    /**
     * @notice Sows beans using specified source tokens in order of preference.
     */
    function sowBlueprintTimestamp(
        SowTimestampBlueprintStruct calldata params
    ) external payable whenFunctionNotPaused nonReentrant {
        _validateOperatorParams(params.opParams);
        _sowBlueprintInternal(_toBaseStruct(params), address(0));
    }

    /**
     * @notice Sows beans using specified source tokens in order of preference with referral.
     */
    function sowBlueprintTimestampReferral(
        SowTimestampReferralBlueprintStruct calldata params
    ) external payable whenFunctionNotPaused nonReentrant {
        _validateOperatorParams(params.params.opParams);
        _sowBlueprintInternal(_toBaseStruct(params.params), params.referral);
    }

    /**
     * @notice Validates parameters and returns beanstalk state.
     */
    function validateTimestampParamsAndReturnBeanstalkState(
        SowTimestampBlueprintStruct calldata params,
        bytes32 orderHash,
        address blueprintPublisher
    )
        public
        view
        returns (
            uint256 availableSoil,
            address beanToken,
            uint32 currentSeason,
            uint256 pintoLeftToSow,
            uint256 totalAmountToSow,
            uint256 totalBeansNeeded,
            LibSiloHelpers.WithdrawalPlan memory plan
        )
    {
        return
            _validateParamsAndReturnBeanstalkState(
                _toBaseStruct(params),
                orderHash,
                blueprintPublisher
            );
    }

    /**
     * @notice Validates multiple sow parameters and returns an array of valid order hashes.
     */
    function validateTimestampParamsAndReturnBeanstalkStateArray(
        SowTimestampBlueprintStruct[] calldata paramsArray,
        bytes32[] calldata orderHashes,
        address[] calldata blueprintPublishers
    ) external view returns (bytes32[] memory validOrderHashes) {
        uint256 length = paramsArray.length;
        validOrderHashes = new bytes32[](length);
        uint256 validCount = 0;

        for (uint256 i = 0; i < length; i++) {
            try
                this.validateTimestampParamsAndReturnBeanstalkState(
                    paramsArray[i],
                    orderHashes[i],
                    blueprintPublishers[i]
                )
            returns (
                uint256, // availableSoil
                address, // beanToken
                uint32, // currentSeason
                uint256, // pintoLeftToSow
                uint256, // totalAmountToSow
                uint256, // totalBeansNeeded
                LibSiloHelpers.WithdrawalPlan memory // plan
            ) {
                validOrderHashes[validCount] = orderHashes[i];
                validCount++;
            } catch {
                continue;
            }
        }

        assembly {
            mstore(validOrderHashes, validCount)
        }
    }

    /**
     * @notice Validates referral sow parameters and returns beanstalk state.
     */
    function validateTimestampReferralParamsAndReturnBeanstalkState(
        SowTimestampReferralBlueprintStruct calldata params,
        bytes32 orderHash,
        address blueprintPublisher
    )
        public
        view
        returns (
            uint256 availableSoil,
            address beanToken,
            uint32 currentSeason,
            uint256 pintoLeftToSow,
            uint256 totalAmountToSow,
            uint256 totalBeansNeeded,
            LibSiloHelpers.WithdrawalPlan memory plan
        )
    {
        return
            _validateParamsAndReturnBeanstalkState(
                _toBaseStruct(params.params),
                orderHash,
                blueprintPublisher
            );
    }

    /**
     * @notice Validates multiple referral sow parameters and returns an array of valid order hashes.
     */
    function validateTimestampReferralParamsAndReturnBeanstalkStateArray(
        SowTimestampReferralBlueprintStruct[] calldata paramsArray,
        bytes32[] calldata orderHashes,
        address[] calldata blueprintPublishers
    ) external view returns (bytes32[] memory validOrderHashes) {
        uint256 length = paramsArray.length;
        validOrderHashes = new bytes32[](length);
        uint256 validCount = 0;

        for (uint256 i = 0; i < length; i++) {
            try
                this.validateTimestampReferralParamsAndReturnBeanstalkState(
                    paramsArray[i],
                    orderHashes[i],
                    blueprintPublishers[i]
                )
            returns (
                uint256, // availableSoil
                address, // beanToken
                uint32, // currentSeason
                uint256, // pintoLeftToSow
                uint256, // totalAmountToSow
                uint256, // totalBeansNeeded
                LibSiloHelpers.WithdrawalPlan memory // plan
            ) {
                validOrderHashes[validCount] = orderHashes[i];
                validCount++;
            } catch {
                continue;
            }
        }

        assembly {
            mstore(validOrderHashes, validCount)
        }
    }

    /**
     * @notice Enforces elapsed seconds since Sunrise rather than block count.
     * @dev Matches {LibDibbler.morningTemperature}'s `block.timestamp - s.sys.season.timestamp` check.
     */
    function _validateSunriseDelay(uint256 runSecondsAfterSunrise) internal view override {
        uint256 sunriseTimestamp = beanstalk.time().timestamp;
        require(
            block.timestamp >= sunriseTimestamp &&
                block.timestamp - sunriseTimestamp >= runSecondsAfterSunrise,
            "Not enough seconds since sunrise"
        );
    }

    function _toBaseStruct(
        SowTimestampBlueprintStruct calldata params
    ) internal pure returns (SowBlueprintStruct memory) {
        return
            SowBlueprintStruct({
                sowParams: SowParams({
                    sourceTokenIndices: params.sowParams.sourceTokenIndices,
                    sowAmounts: params.sowParams.sowAmounts,
                    minTemp: params.sowParams.minTemp,
                    maxPodlineLength: params.sowParams.maxPodlineLength,
                    maxGrownStalkPerBdv: params.sowParams.maxGrownStalkPerBdv,
                    runBlocksAfterSunrise: params.sowParams.runSecondsAfterSunrise,
                    slippageRatio: params.sowParams.slippageRatio
                }),
                opParams: params.opParams
            });
    }

    function version() external pure virtual returns (string memory) {
        return "2.0.0-timestamp";
    }
}
