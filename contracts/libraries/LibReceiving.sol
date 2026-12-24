// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {C} from "contracts/C.sol";
import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {ShipmentRecipient} from "contracts/beanstalk/storage/System.sol";
import {LibTransfer} from "contracts/libraries/Token/LibTransfer.sol";
import {LibSilo} from "contracts/libraries/Silo/LibSilo.sol";
import {IBean} from "contracts/interfaces/IBean.sol";
import {ISiloPayback} from "contracts/interfaces/ISiloPayback.sol";
import {IBarnPayback} from "contracts/interfaces/IBarnPayback.sol";

/**
 * @title LibReceiving
 * @notice Holds the logic responsible for receiving Bean shipments after mints. These
 *  functions must be delegatecalled from inside of the Beanstalk Diamond. If new receiving components
 *  are needed, this library and its calling Facet will need to be updated.
 * @dev An alternative design could remove the need for the generalized receive() entry function
 *  and instead require the shipping route to define the selector of its own corresponding receive
 *  function. However, both designs will require a Facet cut if a new receive function is needed,
 *  so this design was chosen for additional clarity.
 * @dev Functions are internal, but only pulled into LibShipping. Reduces the size of facet.
 */
library LibReceiving {
    using SafeCast for uint256;

    /**
     * @dev Gas for the receive function of a repayment contract. The same in every Sunrise, so the
     * gas limit of a Sunrise cannot make it fail, and a receive function that uses up all of its
     * gas cannot stop the Sunrise. The receivers use about 45,000 to 62,000, and 710,000 if a
     * single shipment would pay off all Fertilizer.
     * Only the receive function has this limit. The ShipmentPlanner first asks the same contracts
     * what they still need, without one.
     */
    uint256 internal constant RECEIVE_GAS = 1_000_000;

    /**
     * @notice Emitted during Sunrise when Bean mints are shipped through active routes.
     * @param recipient The receiver.
     * @param receivedAmount The amount of Bean successfully received and processed.
     * @param data The data the Bean were received with. Optional.
     */
    event Receipt(ShipmentRecipient indexed recipient, uint256 receivedAmount, bytes data);

    /**
     * @notice Emitted during Sunrise when a repayment contract could not receive its shipment.
     * The Bean are burned. The repayment contract still owes them, so later shipments pay them.
     * @param recipient The receiver.
     * @param burnedAmount The amount of Bean burned.
     * @param data The data of the shipment route.
     */
    event ShipmentBurned(ShipmentRecipient indexed recipient, uint256 burnedAmount, bytes data);

    /// @dev The Sunrise has too little gas left to give a receiver RECEIVE_GAS.
    error InsufficientReceiveGas();

    /**
     * @notice General entry point to receive Bean at a given component of the system.
     * @param recipient The Beanstalk component that will receive the Bean.
     * @param shipmentAmount The amount of Bean to receive.
     * @param data Additional data to pass to the receiving function.
     */
    function receiveShipment(
        ShipmentRecipient recipient,
        uint256 shipmentAmount,
        bytes memory data
    ) internal {
        if (recipient == ShipmentRecipient.SILO) {
            siloReceive(shipmentAmount, data);
        } else if (recipient == ShipmentRecipient.FIELD) {
            fieldReceive(shipmentAmount, data);
        } else if (recipient == ShipmentRecipient.INTERNAL_BALANCE) {
            internalBalanceReceive(shipmentAmount, data);
        } else if (recipient == ShipmentRecipient.EXTERNAL_BALANCE) {
            externalBalanceReceive(shipmentAmount, data);
        } else if (recipient == ShipmentRecipient.BARN_PAYBACK) {
            externalBalanceReceiveWithCall(
                shipmentAmount,
                data,
                IBarnPayback.barnPaybackReceive.selector,
                recipient
            );
        } else if (recipient == ShipmentRecipient.SILO_PAYBACK) {
            externalBalanceReceiveWithCall(
                shipmentAmount,
                data,
                ISiloPayback.siloPaybackReceive.selector,
                recipient
            );
        }
        // New receiveShipment enum values should have a corresponding function call here.
    }

    /**
     * @notice Receive Bean at the Silo, distributing Stalk & Earned Bean.
     * @dev Data param not used.
     * @param shipmentAmount Amount of Bean to receive.
     */
    function siloReceive(uint256 shipmentAmount, bytes memory) private {
        AppStorage storage s = LibAppStorage.diamondStorage();

        // Reconcile any legacy empty-Silo residual Roots before adding Earned Stalk so stale
        // pre-reset Roots cannot capture the incoming shipment.
        LibSilo.resetEmptySiloRootsIfNeeded();

        // `s.earnedBeans` is an accounting mechanism that tracks the total number
        // of Earned Bean that are claimable by Stalkholders. When claimed via `plant()`,
        // it is decremented. See {Silo.sol:_plant} for more details.
        s.sys.silo.earnedBeans += shipmentAmount.toUint128();

        // Mint Stalk (as Earned Stalk).
        // Stalk is created here because only Bean that are allocated to the Silo receive Stalk.
        s.sys.silo.stalk += (shipmentAmount * C.STALK_PER_BEAN);

        // SafeCast unnecessary here because of prior safe cast.
        s.sys.silo.balances[s.sys.bean].deposited += uint128(shipmentAmount);
        s.sys.silo.balances[s.sys.bean].depositedBdv += uint128(shipmentAmount);

        // Confirm successful receipt.
        emit Receipt(ShipmentRecipient.SILO, shipmentAmount, abi.encode(""));
    }

    /**
     * @notice Receive Bean at the Field. The next `shipmentAmount` Pods become harvestable.
     * @dev Amount should never exceed the number of Pods that are not yet Harvestable.
     * @dev In the case of a payback field, even though it cointains additional data,
     * the fieldId is always the first parameter to be decoded.
     * @param shipmentAmount Amount of Bean to receive.
     * @param data Encoded uint256 containing the index of the Field to receive the Bean.
     */
    function fieldReceive(uint256 shipmentAmount, bytes memory data) private {
        AppStorage storage s = LibAppStorage.diamondStorage();

        uint256 fieldId = abi.decode(data, (uint256));
        require(fieldId < s.sys.fieldCount, "Field does not exist");
        s.sys.fields[fieldId].harvestable += shipmentAmount;

        // Confirm successful receipt.
        emit Receipt(ShipmentRecipient.FIELD, shipmentAmount, data);
    }

    /**
     * @notice Receive Bean at the Internal Balance of a destination address.
     * @param shipmentAmount Amount of Bean to receive.
     * @param data ABI encoded address of the destination.
     */
    function internalBalanceReceive(uint256 shipmentAmount, bytes memory data) private {
        AppStorage storage s = LibAppStorage.diamondStorage();

        address destination = abi.decode(data, (address));
        LibTransfer.sendToken(
            IERC20(s.sys.bean),
            shipmentAmount,
            destination,
            LibTransfer.To.INTERNAL
        );

        // Confirm successful receipt.
        emit Receipt(ShipmentRecipient.INTERNAL_BALANCE, shipmentAmount, data);
    }

    /**
     * @notice Receive Bean at the External Balance of a destination address.
     * @param shipmentAmount Amount of Bean to receive.
     * @param data ABI encoded address of the destination.
     */
    function externalBalanceReceive(uint256 shipmentAmount, bytes memory data) private {
        AppStorage storage s = LibAppStorage.diamondStorage();

        address destination = abi.decode(data, (address));
        LibTransfer.sendToken(
            IERC20(s.sys.bean),
            shipmentAmount,
            destination,
            LibTransfer.To.EXTERNAL
        );

        // Confirm successful receipt.
        emit Receipt(ShipmentRecipient.EXTERNAL_BALANCE, shipmentAmount, data);
    }

    /**
     * @notice Receive Bean at a repayment contract, which first updates its own accounting.
     * @dev Does not revert if the receiver fails, so that a receiver cannot stop the Sunrise. The
     * Bean are then burned: they are already minted, and nothing else accounts for them. A failed
     * call changes nothing at the receiver, so the receiver reports the same remaining debt to the
     * ShipmentPlanner next Season. The other shipments of this Sunrise do not change.
     * @param shipmentAmount Amount of Bean to receive.
     * @param shipmentData ABI encoded address of the target contract.
     * @param selector The selector of the function to call on the target contract.
     * @param recipient The recipient of the shipment for event emission.
     */
    function externalBalanceReceiveWithCall(
        uint256 shipmentAmount,
        bytes memory shipmentData,
        bytes4 selector,
        ShipmentRecipient recipient
    ) private {
        address bean = LibAppStorage.diamondStorage().sys.bean;
        // target is always the first parameter in the data
        address target = abi.decode(shipmentData, (address));

        // update the state of the target contract to account for the newly received beans
        if (callReceiver(target, abi.encodeWithSelector(selector, shipmentAmount))) {
            // transfer the shipment amount to the target contract
            LibTransfer.sendToken(IERC20(bean), shipmentAmount, target, LibTransfer.To.EXTERNAL);
            // Confirm successful receipt.
            emit Receipt(recipient, shipmentAmount, shipmentData);
        } else {
            IBean(bean).burn(shipmentAmount);
            emit ShipmentBurned(recipient, shipmentAmount, shipmentData);
        }
    }

    /**
     * @notice Calls a receiver with exactly RECEIVE_GAS, and ignores the data it returns.
     * @dev Reverts if less gas is left: the EVM would pass on 63/64 of the rest without an error,
     * and the caller of Sunrise would decide whether the receiver fails.
     * @return success False if the receiver reverts, runs out of gas or has no code.
     */
    function callReceiver(address target, bytes memory input) private returns (bool success) {
        // A call to an address without code succeeds, but does not account for the Bean.
        if (target.code.length == 0) return false;
        // 10,000 is more than what runs between this check and the call.
        if (gasleft() < RECEIVE_GAS + RECEIVE_GAS / 63 + 10_000) revert InsufficientReceiveGas();
        // Does not copy the returned data: its size is up to the receiver, its cost is ours.
        assembly ("memory-safe") {
            success := call(RECEIVE_GAS, target, 0, add(input, 32), mload(input), 0, 0)
        }
    }
}
