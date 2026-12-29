// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IBeanstalk} from "contracts/interfaces/IBeanstalk.sol";
import {LibTransfer} from "contracts/libraries/Token/LibTransfer.sol";
import {TractorHelpers} from "contracts/ecosystem/tractor/utils/TractorHelpers.sol";
import {PerFunctionPausable} from "contracts/ecosystem/tractor/utils/PerFunctionPausable.sol";

/**
 * @title BlueprintBase
 * @notice Abstract base contract for Tractor blueprints providing shared state and validation functions
 */
abstract contract BlueprintBase is PerFunctionPausable {
    enum RewardType {
        ERC20,
        ERC1155
    }

    event OperatorReward(
        RewardType rewardType,
        address indexed publisher,
        address indexed operator,
        address token,
        int256 amount
    );

    // Transient storage, so that no storage slot moves
    bytes32 private constant ENTERED_SLOT = keccak256("pinto.blueprint.entered");

    /**
     * @notice Struct to hold operator parameters
     * @param whitelistedOperators Array of whitelisted operator addresses
     * @param tipAddress Address to send tip to
     * @param operatorTipAmount Amount of tip to pay to operator
     */
    struct OperatorParams {
        address[] whitelistedOperators;
        address tipAddress;
        int256 operatorTipAmount;
    }

    /**
     * Mapping to track the last executed season for each order hash
     * If a Blueprint needs to track more state about orders, an additional
     * mapping(orderHash => state) can be added to the contract inheriting from BlueprintBase.
     */
    mapping(bytes32 orderHash => uint32 lastExecutedSeason) public orderLastExecutedSeason;

    // Contracts
    IBeanstalk public immutable beanstalk;
    address public immutable beanToken;
    TractorHelpers public immutable tractorHelpers;

    constructor(
        address _beanstalk,
        address _owner,
        address _tractorHelpers
    ) PerFunctionPausable(_owner) {
        beanstalk = IBeanstalk(_beanstalk);
        beanToken = beanstalk.getBeanToken();
        tractorHelpers = TractorHelpers(_tractorHelpers);
    }

    /**
     * @notice Prevents a call into a blueprint function while an order is running
     * @dev The slot is cleared at the end, so that one transaction can run several orders one
     * after another.
     */
    modifier nonReentrant() {
        bytes32 slot = ENTERED_SLOT;
        bool entered;
        assembly ("memory-safe") {
            entered := tload(slot)
        }
        require(!entered, "Blueprint: reentrant call");
        assembly ("memory-safe") {
            tstore(slot, true)
        }
        _;
        assembly ("memory-safe") {
            tstore(slot, false)
        }
    }

    /**
     * @notice Updates the last executed season for a given tractor order hash
     * @param orderHash The hash of the order
     * @param season The season number
     */
    function _updateLastExecutedSeason(bytes32 orderHash, uint32 season) internal {
        orderLastExecutedSeason[orderHash] = season;
    }

    /**
     * @notice Requires that the call belongs to a running Tractor order
     * @dev Outside of an order the hash is 1.
     * @param orderHash The hash that the protocol returned
     */
    function _requireActiveOrder(bytes32 orderHash) internal pure {
        require(uint256(orderHash) > 1, "No active blueprint, function must run from Tractor");
    }

    /**
     * @notice Validates shared blueprint execution conditions
     * @param orderHash The hash of the blueprint
     * @param currentSeason The current season
     */
    function _validateBlueprint(bytes32 orderHash, uint32 currentSeason) internal view {
        _requireActiveOrder(orderHash);
        require(
            orderLastExecutedSeason[orderHash] < currentSeason,
            "Blueprint already executed this season"
        );
        // add any additional shared validation for blueprints here
    }

    /**
     * @notice Validates operator parameters
     * @param opParams The operator parameters to validate
     */
    function _validateOperatorParams(OperatorParams calldata opParams) internal view {
        require(
            tractorHelpers.isOperatorWhitelisted(opParams.whitelistedOperators),
            "Operator not whitelisted"
        );
        // add any additional shared validation for operators here
    }

    /**
     * @notice Validates source token indices
     * @param sourceTokenIndices Array of source token indices
     */
    function _validateSourceTokens(uint8[] calldata sourceTokenIndices) internal pure {
        require(sourceTokenIndices.length > 0, "Must provide at least one source token");
    }

    /**
     * @notice Pays the tip in Pinto, from and to internal balances.
     * @dev If `tipAmount` is negative, the publisher is tipped instead.
     * The blueprint pays the tip itself, as it is the contract that the Tractor Pipe policy covers.
     * @param publisher The publisher of the order
     * @param tipAddress The address to tip
     * @param tipAmount The amount of the tip
     */
    function _tip(address publisher, address tipAddress, int256 tipAmount) internal {
        if (tipAmount > 0) {
            // Transfer tip to operator
            beanstalk.transferToken(
                IERC20(beanToken),
                tipAddress,
                uint256(tipAmount),
                LibTransfer.From.INTERNAL,
                LibTransfer.To.INTERNAL
            );
        } else if (tipAmount < 0) {
            // Transfer tip from operator to user
            beanstalk.transferInternalTokenFrom(
                IERC20(beanToken),
                tipAddress,
                publisher,
                uint256(-tipAmount),
                LibTransfer.To.INTERNAL
            );
        }

        emit OperatorReward(RewardType.ERC20, publisher, tipAddress, beanToken, tipAmount);
    }

    /**
     * @notice Resolves tip address, defaulting to operator if not provided
     * @param providedTipAddress The provided tip address
     * @return The resolved tip address
     */
    function _resolveTipAddress(address providedTipAddress) internal view returns (address) {
        return providedTipAddress == address(0) ? beanstalk.operator() : providedTipAddress;
    }
}
