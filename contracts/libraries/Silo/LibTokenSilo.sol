/**
 * SPDX-License-Identifier: MIT
 */
pragma solidity ^0.8.20;

import {LibDepositGrownStalk} from "./LibDepositGrownStalk.sol";

import {LibRedundantMath256} from "contracts/libraries/Math/LibRedundantMath256.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {LibAppStorage} from "../LibAppStorage.sol";
import {AppStorage} from "contracts/beanstalk/storage/AppStorage.sol";
import {GerminationSide} from "contracts/beanstalk/storage/System.sol";
import {DepositListData} from "contracts/beanstalk/storage/Account.sol";
import {LibRedundantMath32} from "contracts/libraries/Math/LibRedundantMath32.sol";
import {LibRedundantMath128} from "contracts/libraries/Math/LibRedundantMath128.sol";
import {LibRedundantMathSigned128} from "contracts/libraries/Math/LibRedundantMathSigned128.sol";
import {LibRedundantMathSigned96} from "contracts/libraries/Math/LibRedundantMathSigned96.sol";
import {LibBytes} from "contracts/libraries/LibBytes.sol";
import {LibGerminate} from "contracts/libraries/Silo/LibGerminate.sol";
import {LibTractor} from "contracts/libraries/LibTractor.sol";
import {LibOrderedDeposits} from "contracts/libraries/Silo/LibOrderedDeposits.sol";
import {LibAutoConvertPriority} from "contracts/libraries/Convert/LibAutoConvertPriority.sol";

/**
 * @title LibTokenSilo
 * @notice Contains functions for depositing, withdrawing and claiming
 * whitelisted Silo tokens.
 *
 * For functionality related to Stalk, and Roots, see {LibSilo}.
 */
library LibTokenSilo {
    using LibRedundantMath256 for uint256;
    using LibRedundantMath128 for uint128;
    using LibRedundantMath32 for uint32;
    using LibRedundantMathSigned128 for int128;
    using SafeCast for int128;
    using SafeCast for uint256;
    using LibRedundantMathSigned96 for int96;

    //////////////////////// ENUM ////////////////////////
    /**
     * @dev when a user deposits or withdraws a deposit, the
     * {TrasferSingle} event is emitted. However, in the case
     * of a transfer, this emission is ommited. This enum is
     * used to determine if the event should be emitted.
     */
    enum Transfer {
        emitTransferSingle,
        noEmitTransferSingle
    }

    //////////////////////// EVENTS ////////////////////////

    /**
     * @notice Emitted when `account` adds a single Deposit to the Silo.
     *
     * There is no "AddDeposits" event because there is currently no operation in which Beanstalk
     * creates multiple Deposits in different stems:
     *
     *  - `deposit()` always places the user's deposit in the current season.
     *  - `convert()` collapses multiple deposits into a single Season to prevent loss of Stalk.
     *
     * @param account The account that added a Deposit.
     * @param token Address of the whitelisted ERC20 token that was deposited.
     * @param stem The stem index that this `amount` was added to.
     * @param amount Amount of `token` added to `stem`.
     * @param bdv The BDV associated with `amount` of `token` at the time of Deposit.
     */
    event AddDeposit(
        address indexed account,
        address indexed token,
        int96 stem,
        uint256 amount,
        uint256 bdv
    );

    // added as the ERC1155 deposit upgrade
    event TransferSingle(
        address indexed operator,
        address indexed sender,
        address indexed recipient,
        uint256 depositId,
        uint256 amount
    );

    /**
     * @notice Emitted when multiple deposits are withdrawn or transferred.
     *
     * @dev This event is emitted in `convert()`
     *
     * @param operator the address that performed the operation.
     * @param from the address the Deposit is being transferred from.
     * @param to the address the Deposit is being transferred to.
     * @param ids the depositIDs of the Deposit.
     * @param values the amounts of the Deposit.
     */
    event TransferBatch(
        address indexed operator,
        address indexed from,
        address indexed to,
        uint256[] ids,
        uint256[] values
    );

    //////////////////////// ACCOUNTING: TOTALS GERMINATING ////////////////////////

    /**
     * @notice Increment the total amount and bdv of `token` germinating in the Silo.
     * @dev when an asset is `deposited` in the silo, it is not immediately eliable for
     * bean mints. It must `germinate` (stay deposited the silo) for a certain
     * amount of seasons (the remainer of the current season + 1). This function
     * increments the total amount and bdv germinating in the silo. The {sunrise}
     * function ends the germination process for even or odd germinating deposits.
     *
     * This protects beanstalk from flashloan attacks, and makes `totalDeposited` and
     * `totalDepositedBdv` significantly more MEV resistant.
     */
    function incrementTotalGerminating(
        address token,
        uint256 amount,
        uint256 bdv,
        GerminationSide side
    ) internal {
        AppStorage storage s = LibAppStorage.diamondStorage();

        // verify side is valid
        if (side != GerminationSide.ODD && side != GerminationSide.EVEN) {
            revert("invalid germinationSide"); // should not ever get here
        }

        // increment germinating amount and bdv.
        s.sys.silo.germinating[side][token].amount += amount.toUint128();
        s.sys.silo.germinating[side][token].bdv += bdv.toUint128();

        // emit event.
        emit LibGerminate.TotalGerminatingBalanceChanged(
            LibGerminate.getSeasonGerminationSide() == side
                ? s.sys.season.current
                : s.sys.season.current - 1,
            token,
            int256(amount),
            int256(bdv)
        );
    }

    /**
     * @notice Decrement the total amount and bdv of `token` germinating in the Silo.
     * @dev `decrementTotalGerminating` should be used when removing deposits
     * that are < 2 seasons old.
     */
    function decrementTotalGerminating(
        address token,
        uint256 amount,
        uint256 bdv,
        GerminationSide side
    ) internal {
        AppStorage storage s = LibAppStorage.diamondStorage();

        // verify side is valid
        if (side != GerminationSide.ODD && side != GerminationSide.EVEN) {
            revert("invalid germinationSide"); // should not ever get here
        }

        // decrement germinating amount and bdv.
        s.sys.silo.germinating[side][token].amount -= amount.toUint128();
        s.sys.silo.germinating[side][token].bdv -= bdv.toUint128();

        emit LibGerminate.TotalGerminatingBalanceChanged(
            LibGerminate.getSeasonGerminationSide() == side
                ? s.sys.season.current
                : s.sys.season.current - 1,
            token,
            -int256(amount),
            -int256(bdv)
        );
    }

    //////////////////////// ACCOUNTING: TOTALS ////////////////////////

    /**
     * @dev Increment the total amount and bdv of `token` deposited in the Silo.
     * @dev `IncrementTotalDeposited` should be used when adding deposits that are
     * >= 2 seasons old (ex. when a user converts).
     */
    function incrementTotalDeposited(address token, uint256 amount, uint256 bdv) internal {
        AppStorage storage s = LibAppStorage.diamondStorage();
        s.sys.silo.balances[token].deposited = s.sys.silo.balances[token].deposited.add(
            amount.toUint128()
        );
        s.sys.silo.balances[token].depositedBdv = s.sys.silo.balances[token].depositedBdv.add(
            bdv.toUint128()
        );
    }

    /**
     * @notice Decrement the total amount and bdv of `token` deposited in the Silo.
     * @dev `decrementTotalDeposited` should be used when removing deposits that are
     * >= 2 seasons old.
     */
    function decrementTotalDeposited(address token, uint256 amount, uint256 bdv) internal {
        AppStorage storage s = LibAppStorage.diamondStorage();
        s.sys.silo.balances[token].deposited = s.sys.silo.balances[token].deposited.sub(
            amount.toUint128()
        );
        s.sys.silo.balances[token].depositedBdv = s.sys.silo.balances[token].depositedBdv.sub(
            bdv.toUint128()
        );
    }

    //////////////////////// ADD DEPOSIT ////////////////////////

    /**
     *
     * @dev Calculate the current BDV for `amount` of `token`, then perform
     * Deposit accounting.
     */
    function deposit(
        address account,
        address token,
        int96 stem,
        uint256 amount
    ) external returns (uint256 bdv, uint256 stalk, GerminationSide side) {
        bdv = beanDenominatedValue(token, amount);
        (stalk, side) = depositWithBDV(account, token, stem, amount, bdv);
    }

    /**
     * @dev Once the BDV received for Depositing `amount` of `token` is known,
     * add a Deposit for `account` and update the total amount Deposited.
     *
     * `s.sys.assetSettings[token].stalkIssuedPerBdv` stores the number of Stalk per BDV for `token`.
     */
    function depositWithBDV(
        address account,
        address token,
        int96 stem,
        uint256 amount,
        uint256 bdv
    ) internal returns (uint256 stalk, GerminationSide side) {
        require(bdv > 0, "Silo: No Beans under Token.");
        AppStorage storage s = LibAppStorage.diamondStorage();

        // determine whether the deposit is odd or even germinating
        side = LibGerminate.getSeasonGerminationSide();

        // all new deposits will increment total germination.
        incrementTotalGerminating(token, amount, bdv, side);

        addDepositToAccount(account, token, stem, amount, bdv, Transfer.emitTransferSingle);

        stalk = bdv.mul(s.sys.silo.assetSettings[token].stalkIssuedPerBdv);
    }

    /**
     * @dev Add `amount` of `token` to a user's Deposit in `stemTipForToken`. Requires a
     * precalculated `bdv`.
     *
     * If a Deposit doesn't yet exist, one is created. Otherwise, the existing
     * Deposit is updated.
     *
     * `amount` & `bdv` are downcasted uint256 -> uint128 to optimize storage cost,
     * since both values can be packed into one slot.
     *
     * Unlike {removeDepositFromAccount}, this function DOES EMIT an
     * {AddDeposit} event. See {removeDepositFromAccount} for more details.
     */
    function addDepositToAccount(
        address account,
        address token,
        int96 stem,
        uint256 amount,
        uint256 bdv,
        Transfer transferType
    ) public {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 depositId = LibBytes.packAddressAndStem(token, stem);

        // add a depositId to an account's depositList, if there is not an existing deposit.
        if (s.accts[account].deposits[depositId].amount == 0 && amount > 0) {
            s.accts[account].depositIdList[token].depositIds.push(depositId);
            s.accts[account].depositIdList[token].idIndex[depositId] =
                s.accts[account].depositIdList[token].depositIds.length -
                1;
        }
        // add amount and bdv to the deposits.
        s.accts[account].deposits[depositId].amount = s
            .accts[account]
            .deposits[depositId]
            .amount
            .add(amount.toUint128());
        s.accts[account].deposits[depositId].bdv = s.accts[account].deposits[depositId].bdv.add(
            bdv.toUint128()
        );
        if (amount > 0 && s.sys.orderedDeposits[token].enabled) {
            LibOrderedDeposits.onAdd(account, token, stem, amount);
        }
        if (s.sys.autoConvert.active) LibAutoConvertPriority.onChange(account, token, stem);

        // Will not overflow b/c crateBDV <= type(uint128).max
        s.accts[account].mowStatuses[token].bdv = s.accts[account].mowStatuses[token].bdv.add(
            bdv.toUint128()
        );

        /**
         *  {addDepositToAccount} is used for both depositing and transferring deposits.
         *  In the case of a deposit, only the {TransferSingle} Event needs to be emitted.
         *  In the case of a transfer, a different {TransferSingle}/{TransferBatch}
         *  Event is emitted in {TokenSilo._transferDeposit(s)},
         *  and thus, this event is ommited.
         */
        if (transferType == Transfer.emitTransferSingle) {
            emit TransferSingle(
                LibTractor._user(), // operator
                address(0), // from
                account, // to
                depositId, // depositID
                amount // token amount
            );
        }
        emit AddDeposit(account, token, stem, amount, bdv);
    }

    /// @notice Add a deposit with exact Grown independently of its maturity stem.
    function addDepositWithGrownStalk(
        address account,
        address token,
        int96 stem,
        uint256 amount,
        uint256 bdv,
        uint256 grownStalk,
        Transfer transferType
    ) public {
        addDepositWithGrownStalk(account, token, stem, amount, bdv, grownStalk, 0, transferType);
    }

    /// @notice Add a deposit with exact Grown and carried split-rounding surplus.
    function addDepositWithGrownStalk(
        address account,
        address token,
        int96 stem,
        uint256 amount,
        uint256 bdv,
        uint256 grownStalk,
        uint256 roundingSurplus,
        Transfer transferType
    ) public {
        addDepositToAccount(account, token, stem, amount, bdv, transferType);
        LibDepositGrownStalk.add(
            account,
            LibBytes.packAddressAndStem(token, stem),
            calculateStalkFromStemAndBdv(token, stem, bdv),
            grownStalk,
            roundingSurplus
        );
    }

    //////////////////////// REMOVE DEPOSIT ////////////////////////

    /**
     * @dev Remove `amount` of `token` from a user's Deposit in `stem`.
     *
     * A "Crate" refers to the existing Deposit in storage at:
     *  `s.accts[account].deposits[token][stem]`
     *
     * Partially removing a Deposit should scale its BDV proportionally. For ex.
     * removing 80% of the tokens from a Deposit should reduce its BDV by 80%.
     *
     * During an update, `amount` & `bdv` are cast uint256 -> uint128 to
     * optimize storage cost, since both values can be packed into one slot.
     *
     * This function DOES **NOT** EMIT a {RemoveDeposit} event. This
     * asymmetry occurs because {removeDepositFromAccount} is called in a loop
     * in places where multiple deposits are removed simultaneously, including
     * {TokenSilo-removeDepositsFromAccount} and {TokenSilo-_transferDeposits}.
     */
    function removeDepositWithGrownStalk(
        address account,
        address token,
        int96 stem,
        uint256 amount
    ) public returns (uint256 bdv, uint256 grownStalk, uint256 roundingSurplus) {
        (, uint256 originalBdv) = getDeposit(account, token, stem);
        bdv = removeDepositFromAccount(account, token, stem, amount);
        (grownStalk, roundingSurplus) = LibDepositGrownStalk.remove(
            account,
            LibBytes.packAddressAndStem(token, stem),
            uint256(int256(stemTipForToken(token)) - int256(stem)),
            originalBdv,
            bdv
        );
    }

    // Raw inventory primitive. Stalk-bearing operations use removeDepositWithGrownStalk.
    function removeDepositFromAccount(
        address account,
        address token,
        int96 stem,
        uint256 amount
    ) public returns (uint256 crateBDV) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 depositId = LibBytes.packAddressAndStem(token, stem);

        uint256 crateAmount = s.accts[account].deposits[depositId].amount;
        crateBDV = s.accts[account].deposits[depositId].bdv;
        require(amount <= crateAmount, "Silo: Crate balance too low.");
        if (amount > 0) {
            if (s.sys.orderedDeposits[token].enabled) {
                LibOrderedDeposits.onRemove(account, token, stem, amount, crateAmount);
            }
        }

        // Partial remove
        if (amount < crateAmount) {
            // round up removal of BDV. (x - 1)/y + 1
            // https://stackoverflow.com/questions/17944
            uint256 removedBDV = crateBDV == 0
                ? 0
                : amount.mul(crateBDV).sub(1).div(crateAmount).add(1);
            uint256 updatedBDV = crateBDV.sub(removedBDV);
            uint256 updatedAmount = crateAmount.sub(amount);

            // SafeCast unnecessary b/c updatedAmount <= crateAmount and updatedBDV <= crateBDV,
            // which are both <= type(uint128).max
            s.accts[account].deposits[depositId].amount = uint128(updatedAmount);
            s.accts[account].deposits[depositId].bdv = uint128(updatedBDV);
            if (s.sys.autoConvert.active) LibAutoConvertPriority.onChange(account, token, stem);

            s.accts[account].mowStatuses[token].bdv = s.accts[account].mowStatuses[token].bdv.sub(
                uint128(removedBDV)
            );

            return removedBDV;
        }
        // Full remove
        if (crateAmount > 0) {
            delete s.accts[account].deposits[depositId];
            removeDepositIDfromAccountList(account, token, depositId);
        }

        // Will not overflow b/c crateBDV <= type(uint128).max
        s.accts[account].mowStatuses[token].bdv = s.accts[account].mowStatuses[token].bdv.sub(
            uint128(crateBDV)
        );
    }

    //////////////////////// GETTERS ////////////////////////

    /**
     * @dev Calculate the BDV ("Bean Denominated Value") for `amount` of `token`.
     *
     * Makes a call to a BDV function defined in the AssetSettings for this
     * `token`. See {AppStorage.sol:Storage-AssetSettings} for more information.
     */
    function beanDenominatedValue(
        address token,
        uint256 amount
    ) internal view returns (uint256 bdv) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        require(
            s.sys.silo.assetSettings[token].selector != bytes4(0),
            "Silo: Token not whitelisted"
        );

        (bool success, bytes memory data) = address(this).staticcall(
            encodeBdvFunction(
                token,
                s.sys.silo.assetSettings[token].encodeType,
                s.sys.silo.assetSettings[token].selector,
                amount
            )
        );

        if (!success) {
            if (data.length == 0) revert();
            assembly {
                revert(add(32, data), mload(data))
            }
        }

        assembly {
            bdv := mload(add(data, 0x20))
        }
    }

    function encodeBdvFunction(
        address token,
        bytes1 encodeType,
        bytes4 selector,
        uint256 amount
    ) internal pure returns (bytes memory callData) {
        if (encodeType == 0x00) {
            callData = abi.encodeWithSelector(selector, amount);
        } else if (encodeType == 0x01) {
            callData = abi.encodeWithSelector(selector, token, amount);
        } else {
            revert("Silo: Invalid encodeType");
        }
    }

    /**
     * @dev Locate the `amount` and `bdv` for a user's Deposit in storage.
     *
     * Silo Deposits are stored within each {Account} as a mapping of:
     *  `uint256 DepositID => { uint128 amount, uint128 bdv }`
     *  The DepositID is the concatination of the token address and the stem.
     */
    function getDeposit(
        address account,
        address token,
        int96 stem
    ) internal view returns (uint256 amount, uint256 bdv) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 depositId = LibBytes.packAddressAndStem(token, stem);
        amount = s.accts[account].deposits[depositId].amount;
        bdv = s.accts[account].deposits[depositId].bdv;
    }

    /**
     * @dev Get the number of Stalk per BDV per Season for a whitelisted token.
     * 6 decimal precision: 1e10 units = 1 stalk per season
     */
    function stalkEarnedPerSeason(address token) internal view returns (uint256) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        return uint256(s.sys.silo.assetSettings[token].stalkEarnedPerSeason);
    }

    /**
     * @dev Get the number of Stalk per BDV for a whitelisted token. Formerly just stalk.
     */
    function stalkIssuedPerBdv(address token) internal view returns (uint256) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        return uint256(s.sys.silo.assetSettings[token].stalkIssuedPerBdv);
    }

    /**
     * @dev returns the cumulative stalk per BDV (stemTip) for a whitelisted token.
     */
    function stemTipForToken(address token) internal view returns (int96 _stemTip) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        // Will not over/underflow because all casted variables are types smaller that int96.
        _stemTip =
            s.sys.silo.assetSettings[token].milestoneStem +
            toInt96(s.sys.silo.assetSettings[token].stalkEarnedPerSeason).mul(
                toInt96(s.sys.season.current).sub(
                    toInt96(s.sys.silo.assetSettings[token].milestoneSeason)
                )
            );
    }

    /**
     * @dev returns the amount of grown stalk a deposit has earned.
     */
    function grownStalkForDeposit(
        address account,
        address token,
        int96 stem
    ) internal view returns (uint256 grownStalk) {
        // stemTipForToken(token) > depositGrownStalkPerBdv for all valid Deposits
        int96 _stemTip = stemTipForToken(token);
        require(stem <= _stemTip, "Silo: Invalid Deposit");
        // The check in the above line guarantees that subtraction result is positive
        // and thus the cast to `uint256` is safe.
        uint256 deltaStemTip = uint256(int256(_stemTip.sub(stem)));
        (, uint256 bdv) = getDeposit(account, token, stem);
        grownStalk = LibDepositGrownStalk.grown(
            account,
            LibBytes.packAddressAndStem(token, stem),
            deltaStemTip.mul(bdv)
        );
    }

    /**
     * @dev returns the Grown Stalk of a deposit eligible toward fee-free redemption thresholds
     * (excluding any unearned split-rounding surplus).
     */
    function eligibleGrownStalkForDeposit(
        address account,
        address token,
        int96 stem
    ) internal view returns (uint256 grownStalk) {
        int96 _stemTip = stemTipForToken(token);
        require(stem <= _stemTip, "Silo: Invalid Deposit");
        uint256 deltaStemTip = uint256(int256(_stemTip.sub(stem)));
        (, uint256 bdv) = getDeposit(account, token, stem);
        grownStalk = LibDepositGrownStalk.eligibleGrown(
            account,
            LibBytes.packAddressAndStem(token, stem),
            deltaStemTip.mul(bdv)
        );
    }

    /**
     * @dev returns the amount of grown stalk a deposit would have, based on the stem of the deposit.
     */
    function calculateStalkFromStemAndBdv(
        address token,
        int96 grownStalkIndexOfDeposit,
        uint256 bdv
    ) internal view returns (uint256 grownStalk) {
        // current latest grown stalk index
        int96 _stemTipForToken = stemTipForToken(address(token));
        // note: _stemTipForToken should always be >= grownStalkIndexOfDeposit
        return uint256(int256(_stemTipForToken.sub(grownStalkIndexOfDeposit))).mul(bdv);
    }

    /**
     * @notice returns the grown stalk and germination state of a deposit,
     * based on the amount of grown stalk it has earned.
     */
    function calculateStemForTokenFromGrownStalk(
        address token,
        uint256 grownStalk,
        uint256 bdv
    ) internal view returns (int96 stem, GerminationSide side) {
        LibGerminate.GermStem memory germStem = LibGerminate.getGerminatingStem(token);
        stem = germStem.stemTip.sub(SafeCast.toInt96(SafeCast.toInt256(grownStalk.div(bdv))));
        side = LibGerminate._getGerminationState(stem, germStem);
    }

    /**
     * @notice returns the grown stalk needed to make a deposit non-germinating, given the bdv and token.
     */
    function calculateGrownStalkAtNonGerminatingStem(
        address token,
        uint256 bdv
    ) internal view returns (uint256 newGrownStalk) {
        int96 nonGerminatingStem = LibGerminate.getHighestNonGerminatingStem(token);
        return calculateStalkFromStemAndBdv(token, nonGerminatingStem, bdv);
    }

    function toInt96(uint256 value) internal pure returns (int96) {
        return SafeCast.toInt96(SafeCast.toInt256(value));
    }

    /**
     * @notice removes an depositID from an account's depositID list.
     */
    function removeDepositIDfromAccountList(
        address account,
        address token,
        uint256 depositId
    ) internal {
        AppStorage storage s = LibAppStorage.diamondStorage();
        DepositListData storage list = s.accts[account].depositIdList[token];
        uint256 i = findDepositIdForAccount(account, token, depositId);
        list.depositIds[i] = list.depositIds[list.depositIds.length - 1];
        list.idIndex[list.depositIds[i]] = i;
        list.idIndex[depositId] = type(uint256).max;
        list.depositIds.pop();
    }

    /**
     * @notice given an depositId, find the index of the depositId in the account's deposit list.
     */
    function findDepositIdForAccount(
        address account,
        address token,
        uint256 depositId
    ) internal view returns (uint256 i) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        i = s.accts[account].depositIdList[token].idIndex[depositId];
    }
}
