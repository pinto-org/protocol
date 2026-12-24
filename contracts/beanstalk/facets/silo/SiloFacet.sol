/*
 * SPDX-License-Identifier: MIT
 */

pragma solidity ^0.8.20;
pragma abicoder v2;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC1155Receiver} from "contracts/interfaces/IERC1155Receiver.sol";
import {TokenSilo} from "./abstract/TokenSilo.sol";
import {Invariable} from "contracts/beanstalk/Invariable.sol";
import {LibRedundantMath256} from "contracts/libraries/Math/LibRedundantMath256.sol";
import {LibRedundantMath32} from "contracts/libraries/Math/LibRedundantMath32.sol";
import {LibTransfer} from "contracts/libraries/Token/LibTransfer.sol";
import {LibTractor} from "contracts/libraries/LibTractor.sol";
import {LibBytes} from "contracts/libraries/LibBytes.sol";
import {LibSilo} from "contracts/libraries/Silo/LibSilo.sol";
import {DepositListData} from "contracts/beanstalk/storage/Account.sol";

/**
 * @title SiloFacet
 * @notice SiloFacet is the entry point for all Silo functionality.
 *
 * SiloFacet           public functions for modifying an account's Silo.
 * ↖ TokenSilo         accounting & storage for Deposits, Withdrawals, allowances.
 * ↖ ReentrancyGuard   provides reentrancy guard modifier and access to {C}.
 */
contract SiloFacet is Invariable, TokenSilo {
    using LibRedundantMath256 for uint256;
    using LibRedundantMath32 for uint32;

    //////////////////////// DEPOSIT ////////////////////////

    /**
     * @notice Deposits an ERC20 into the Silo.
     * @dev farmer is issued stalk and seeds based on token (i.e non-whitelisted tokens do not get any)
     * @param token address of ERC20
     * @param amount tokens to be transferred
     * @param mode source of funds (INTERNAL, EXTERNAL, EXTERNAL_INTERNAL, INTERNAL_TOLERANT)
     * @dev Depositing should:
     *
     *  1. Transfer `amount` of `token` from `account` to Beanstalk.
     *  2. Calculate the current Bean Denominated Value (BDV) for `amount` of `token`.
     *  3. Create or update a Deposit entry for `account` in the current Season.
     *  4. Mint Stalk to `account`.
     *  5. Emit an `AddDeposit` event.
     *
     */
    function deposit(
        address token,
        uint256 _amount,
        LibTransfer.From mode
    )
        external
        payable
        fundsSafu
        noSupplyChange
        noOutFlow
        nonReentrant
        mowSender(token)
        returns (uint256 amount, uint256 _bdv, int96 stem)
    {
        amount = LibTransfer.receiveToken(IERC20(token), _amount, LibTractor._user(), mode);
        (_bdv, , stem) = _deposit(LibTractor._user(), token, amount);
    }

    //////////////////////// WITHDRAW ////////////////////////

    /**
     * @notice Withdraws an ERC20 Deposit from the Silo.
     * @param token Address of the whitelisted ERC20 token to Withdraw.
     * @param stem The stem to Withdraw from.
     * @param amount Amount of `token` to Withdraw.
     *
     * @dev When Withdrawing a Deposit, the user must burn all of the Stalk
     * associated with it, including:
     *
     * - base Stalk, received based on the BDV of the Deposit.
     * - Grown Stalk, grown from BDV and stalkEarnedPerSeason while the deposit was held in the Silo.
     *
     * Note that the Grown Stalk associated with a Deposit is a function of the
     * delta between the current Season and the Season in which a Deposit was made.
     *
     * Typically, a Farmer wants to withdraw more recent Deposits first, since
     * these require less Stalk to be burned. This functionality is the default
     * provided by the Beanstalk SDK, but is NOT provided at the contract level.
     *
     */
    function withdrawDeposit(
        address token,
        int96 stem,
        uint256 amount,
        LibTransfer.To mode
    ) external payable fundsSafu noSupplyChange oneOutFlow(token) mowSender(token) nonReentrant {
        _withdrawDeposit(LibTractor._user(), token, stem, amount);
        LibTransfer.sendToken(IERC20(token), amount, LibTractor._user(), mode);
    }

    /**
     * @notice Claims ERC20s from multiple Withdrawals.
     * @param token Address of the whitelisted ERC20 token to Withdraw.
     * @param stems stems to Withdraw from.
     * @param amounts Amounts of `token` to Withdraw from corresponding `stems`.
     *
     * deposits.
     * @dev Clients should factor in gas costs when withdrawing from multiple
     *
     * For example, if a user wants to withdraw X Beans, it may be preferable to
     * withdraw from 1 older Deposit, rather than from multiple recent Deposits,
     * if the difference in stems is minimal to save on gas.
     */

    function withdrawDeposits(
        address token,
        int96[] calldata stems,
        uint256[] calldata amounts,
        LibTransfer.To mode
    ) external payable fundsSafu noSupplyChange oneOutFlow(token) mowSender(token) nonReentrant {
        uint256 amount = _withdrawDeposits(LibTractor._user(), token, stems, amounts);
        LibTransfer.sendToken(IERC20(token), amount, LibTractor._user(), mode);
    }

    //////////////////////// TRANSFER ////////////////////////

    /**
     * @notice Transfer a single Deposit.
     * @param sender Current owner of Deposit.
     * @param recipient Destination account of Deposit.
     * @param token Address of the whitelisted ERC20 token to Transfer.
     * @param stem stem of Deposit from which to Transfer.
     * @param amount Amount of `token` to Transfer.
     * @return _bdv The BDV included in this transfer, now owned by `recipient`.
     *
     * @dev An allowance is required if sender != user
     *
     * The {mowSender} modifier is not used here because _both_ the `sender` and
     * `recipient` need their Silo updated, since both accounts experience a
     * change in deposited BDV. See {Silo-_mow}.
     */
    function transferDeposit(
        address sender,
        address recipient,
        address token,
        int96 stem,
        uint256 amount
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant returns (uint256 _bdv) {
        return _transferDeposit(sender, recipient, token, stem, amount);
    }

    /**
     * @notice Transfers multiple Deposits.
     * @param sender Source of Deposit.
     * @param recipient Destination of Deposit.
     * @param token Address of the whitelisted ERC20 token to Transfer.
     * @param stem stem of Deposit to Transfer.
     * @param amounts Amounts of `token` to Transfer from corresponding `stem`.
     * @return bdvs Array of BDV transferred from each Season, now owned by `recipient`.
     *
     * @dev An allowance is required if sender != user. There must be enough allowance
     * to transfer all of the requested Deposits, otherwise the transaction should revert.
     *
     * The {mowSender} modifier is not used here because _both_ the `sender` and
     * `recipient` need their Silo updated, since both accounts experience a
     * change in Seeds. See {Silo-_mow}.
     */
    function transferDeposits(
        address sender,
        address recipient,
        address token,
        int96[] calldata stem,
        uint256[] calldata amounts
    )
        external
        payable
        fundsSafu
        noNetFlow
        noSupplyChange
        nonReentrant
        returns (uint256[] memory bdvs)
    {
        require(recipient != address(0), "Silo: transfer to the zero address");
        require(amounts.length > 0, "Silo: amounts array is empty");
        uint256 totalAmount;
        for (uint256 i = 0; i < amounts.length; ++i) {
            require(amounts[i] > 0, "Silo: amount in array is 0");

            totalAmount = totalAmount.add(amounts[i]);
        }

        // decrement the sender's allowance
        LibSilo._spendDepositAllowance(sender, LibTractor._user(), token, totalAmount);

        LibSilo._mow(sender, token);
        // Need to update the recipient's Silo as well.
        LibSilo._mow(recipient, token);
        bdvs = _transferDeposits(sender, recipient, token, stem, amounts);
    }

    /**
     * @notice Transfer a single Deposit, conforming to the ERC1155 standard.
     * @param sender Source of Deposit.
     * @param recipient Destination of Deposit.
     * @param depositId ID of Deposit to Transfer.
     * @param amount Amount of `token` to Transfer.
     *
     * @dev the depositID is the token address and stem of a deposit,
     * concatinated into a single uint256.
     *
     */
    function safeTransferFrom(
        address sender,
        address recipient,
        uint256 depositId,
        uint256 amount,
        bytes calldata data
    ) external fundsSafu noNetFlow noSupplyChange nonReentrant {
        require(recipient != address(0), "ERC1155: transfer to the zero address");
        // allowance requirements are checked in transferDeposit
        (address token, int96 cumulativeGrownStalkPerBDV) = LibBytes.unpackAddressAndStem(
            depositId
        );
        _transferDeposit(sender, recipient, token, cumulativeGrownStalkPerBDV, amount);
        _doSafeTransferAcceptanceCheck(
            LibTractor._user(),
            sender,
            recipient,
            depositId,
            amount,
            data
        );
    }

    /**
     * @notice Transfer a multiple Deposits, conforming to the ERC1155 standard.
     * @param sender Source of Deposit.
     * @param recipient Destination of Deposit.
     * @param depositIds list of ID of deposits to Transfer.
     * @param amounts list of amounts of `token` to Transfer.
     *
     * @dev {transferDeposits} can be used to transfer multiple deposits, but only
     * if they are all of the same token. Since the ERC1155 standard requires the abilty
     * to transfer any set of depositIDs, the {transferDeposits} function cannot be used here.
     */
    function safeBatchTransferFrom(
        address sender,
        address recipient,
        uint256[] calldata depositIds,
        uint256[] calldata amounts,
        bytes calldata data
    ) external fundsSafu noNetFlow noSupplyChange nonReentrant {
        require(
            depositIds.length == amounts.length,
            "Silo: depositIDs and amounts arrays must be the same length"
        );
        require(depositIds.length > 0, "Silo: amounts array is empty");
        require(recipient != address(0), "ERC1155: transfer to the zero address");
        // allowance requirements are checked in transferDeposit
        address token;
        int96 stem;
        for (uint i; i < depositIds.length; ++i) {
            (token, stem) = LibBytes.unpackAddressAndStem(depositIds[i]);
            _transferDeposit(sender, recipient, token, stem, amounts[i]);
        }
        _doSafeBatchTransferAcceptanceCheck(
            LibTractor._user(),
            sender,
            recipient,
            depositIds,
            amounts,
            data
        );
    }

    function _doSafeTransferAcceptanceCheck(
        address operator,
        address from,
        address to,
        uint256 id,
        uint256 amount,
        bytes calldata data
    ) private {
        if (to.code.length > 0) {
            try IERC1155Receiver(to).onERC1155Received(operator, from, id, amount, data) returns (
                bytes4 response
            ) {
                if (response != IERC1155Receiver.onERC1155Received.selector) {
                    revert("ERC1155: ERC1155Receiver rejected tokens");
                }
            } catch (bytes memory reason) {
                if (reason.length == 0) {
                    revert("ERC1155: transfer to non-ERC1155Receiver implementer");
                } else {
                    assembly ("memory-safe") {
                        revert(add(32, reason), mload(reason))
                    }
                }
            }
        }
    }

    function _doSafeBatchTransferAcceptanceCheck(
        address operator,
        address from,
        address to,
        uint256[] calldata ids,
        uint256[] calldata amounts,
        bytes calldata data
    ) private {
        if (to.code.length > 0) {
            try
                IERC1155Receiver(to).onERC1155BatchReceived(operator, from, ids, amounts, data)
            returns (bytes4 response) {
                if (response != IERC1155Receiver.onERC1155BatchReceived.selector) {
                    revert("ERC1155: ERC1155Receiver rejected tokens");
                }
            } catch (bytes memory reason) {
                if (reason.length == 0) {
                    revert("ERC1155: transfer to non-ERC1155Receiver implementer");
                } else {
                    assembly ("memory-safe") {
                        revert(add(32, reason), mload(reason))
                    }
                }
            }
        }
    }

    /**
     * @notice Updates the sorted list of deposit IDs for a given account and token
     * @param account The address of the account to update deposit IDs for
     * @param token The token address to update deposit IDs for
     * @param sortedDepositIds The sorted list of deposit IDs to store
     * @dev This function verifies that:
     * 1. All deposit IDs exist in the current list
     * 2. All deposit IDs belong to the specified token
     * 3. The list is properly sorted (ascending order by stem)
     */
    function updateSortedDepositIds(
        address account,
        address token,
        uint256[] calldata sortedDepositIds
    ) external payable fundsSafu noSupplyChange nonReentrant {
        // Verify list is not empty
        require(sortedDepositIds.length > 0, "Empty deposit ID list");

        // Get existing deposit IDs
        DepositListData storage list = s.accts[account].depositIdList[token];
        uint256 length = list.depositIds.length;
        require(sortedDepositIds.length == length, "Length mismatch");

        // Verify all IDs exist in the current deposits list
        int96 lastStem = type(int96).min;
        for (uint256 i = 0; i < sortedDepositIds.length; i++) {
            // Verify deposit ID format
            (, int96 stem) = LibBytes.unpackAddressAndStem(sortedDepositIds[i]);
            // Verifying the token is not necessary, since the full id will be verified below

            // Verify ascending order (this also prevents duplicates since we use > instead of >=)
            require(stem > lastStem, "Deposit IDs not sorted");
            lastStem = stem;

            // Verify ID exists in current list. Use its stored position: searching the list for each ID
            // would let others make the sort too expensive by sending the account many small Deposits.
            uint256 index = list.idIndex[sortedDepositIds[i]];
            require(
                index < length && list.depositIds[index] == sortedDepositIds[i],
                "ID not found in current list"
            );
        }

        // Update the sorted list in storage
        LibSilo._setSortedDepositIds(account, token, sortedDepositIds);
    }
}
