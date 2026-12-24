// SPDX-License-Identifier: MIT
pragma solidity >=0.6.0 <0.9.0;
pragma abicoder v2;

import {TestHelper, LibTransfer, C, IMockFBeanstalk} from "test/foundry/utils/TestHelper.sol";
import {LibBytes} from "contracts/libraries/LibBytes.sol";
import {LibConvertData} from "contracts/libraries/Convert/LibConvertData.sol";
import {MockSiloFacet} from "contracts/mocks/mockFacets/MockSiloFacet.sol";
import {MockToken} from "contracts/mocks/MockToken.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockPump} from "contracts/mocks/well/MockPump.sol";
import {IBeanstalk} from "contracts/interfaces/IBeanstalk.sol";
import {ClaimFacet} from "contracts/beanstalk/facets/silo/ClaimFacet.sol";
import {IERC1155Receiver} from "contracts/interfaces/IERC1155Receiver.sol";
import {console} from "forge-std/console.sol";

contract MockERC1155ReceiverAccept is IERC1155Receiver {
    address public lastOperator;
    address public lastFrom;
    uint256 public lastId;
    uint256 public lastValue;
    uint256[] public lastIds;
    uint256[] public lastValues;
    bytes public lastData;
    uint256 public singleCalls;
    uint256 public batchCalls;

    function onERC1155Received(
        address operator,
        address from,
        uint256 id,
        uint256 value,
        bytes calldata data
    ) external override returns (bytes4) {
        lastOperator = operator;
        lastFrom = from;
        lastId = id;
        lastValue = value;
        lastData = data;
        singleCalls++;
        return IERC1155Receiver.onERC1155Received.selector;
    }

    function onERC1155BatchReceived(
        address operator,
        address from,
        uint256[] calldata ids,
        uint256[] calldata values,
        bytes calldata data
    ) external override returns (bytes4) {
        lastOperator = operator;
        lastFrom = from;
        lastIds = ids;
        lastValues = values;
        lastData = data;
        batchCalls++;
        return IERC1155Receiver.onERC1155BatchReceived.selector;
    }

    function getLastIds() external view returns (uint256[] memory) {
        return lastIds;
    }

    function getLastValues() external view returns (uint256[] memory) {
        return lastValues;
    }
}

contract MockERC1155ReceiverWrongSelector is IERC1155Receiver {
    function onERC1155Received(
        address,
        address,
        uint256,
        uint256,
        bytes calldata
    ) external pure override returns (bytes4) {
        return bytes4(0xdeadbeef);
    }

    function onERC1155BatchReceived(
        address,
        address,
        uint256[] calldata,
        uint256[] calldata,
        bytes calldata
    ) external pure override returns (bytes4) {
        return bytes4(0xdeadbeef);
    }
}

contract MockERC1155ReceiverCustomRevert is IERC1155Receiver {
    error CustomReject(uint256 code);

    function onERC1155Received(
        address,
        address,
        uint256,
        uint256,
        bytes calldata
    ) external pure override returns (bytes4) {
        revert CustomReject(42);
    }

    function onERC1155BatchReceived(
        address,
        address,
        uint256[] calldata,
        uint256[] calldata,
        bytes calldata
    ) external pure override returns (bytes4) {
        revert CustomReject(99);
    }
}

contract MockNonERC1155Receiver {}

contract MockReentrantERC1155Receiver is IERC1155Receiver {
    IMockFBeanstalk immutable target;
    address immutable token;
    int96 immutable stem;

    constructor(address _target, address _token, int96 _stem) {
        target = IMockFBeanstalk(_target);
        token = _token;
        stem = _stem;
    }

    function onERC1155Received(
        address,
        address from,
        uint256,
        uint256 value,
        bytes calldata
    ) external override returns (bytes4) {
        target.transferDeposit(address(this), from, token, stem, value);
        return IERC1155Receiver.onERC1155Received.selector;
    }

    function onERC1155BatchReceived(
        address,
        address,
        uint256[] calldata,
        uint256[] calldata,
        bytes calldata
    ) external pure override returns (bytes4) {
        return IERC1155Receiver.onERC1155BatchReceived.selector;
    }
}
/**
 * @notice Tests the functionality of the Silo.
 */
contract SiloTest is TestHelper {
    // Interfaces.
    MockSiloFacet silo = MockSiloFacet(BEANSTALK);

    // test accounts
    address[] farmers;

    function setUp() public {
        initializeBeanstalkTestState(true, false);

        // initalize farmers from farmers (farmer0 == diamond deployer)
        farmers.push(users[1]);
        farmers.push(users[2]);

        // max approve.
        maxApproveBeanstalk(farmers);

        // Initialize well to balances. (1000 BEAN/ETH)
        addLiquidityToWell(
            BEAN_ETH_WELL,
            10000e6, // 10,000 Beans
            10 ether // 10 ether.
        );

        addLiquidityToWell(
            BEAN_WSTETH_WELL,
            10000e6, // 10,000 Beans
            10 ether // 10 ether.
        );
    }

    /**
     * @notice verfies that a farmer's deposit list is updated correctly.
     * @dev partial transfers, withdraws, and converts are tested here. See {SiloTest.test_siloDepositList} for full deposits.
     */
    function test_siloDepositList(uint256 amount, uint256 portion) public {
        uint256[] memory depositIds = bs.getTokenDepositIdsForAccount(farmers[0], BEAN);
        IMockFBeanstalk.TokenDepositId memory deposit = bs.getTokenDepositsForAccount(
            farmers[0],
            BEAN
        );
        verifyDepositIdLengths(depositIds, deposit, BEAN, 0);

        amount = bound(amount, 100, 1e22);
        portion = bound(portion, 1, amount - 1);
        mintTokensToUser(farmers[0], BEAN, amount);

        //////////// DEPOSIT ////////////
        vm.prank(farmers[0]);
        bs.deposit(BEAN, portion, 0);

        // verify depositList.
        depositIds = bs.getTokenDepositIdsForAccount(farmers[0], BEAN);
        deposit = bs.getTokenDepositsForAccount(farmers[0], BEAN);
        IMockFBeanstalk.TokenDepositId[] memory allDeposits = bs.getDepositsForAccount(farmers[0]);

        verifyDepositIdLengths(depositIds, deposit, BEAN, 1);
        assertEq(bs.getIndexForDepositId(farmers[0], BEAN, depositIds[0]), 0);
        (address token, int96 stem) = LibBytes.unpackAddressAndStem(depositIds[0]);
        assertEq(token, deposit.token);
        assertEq(stem, bs.stemTipForToken(token));
        assertEq(deposit.tokenDeposits[0].amount, portion);
        for (uint i; i < allDeposits.length; i++) {
            assertEq(allDeposits[i].token, bs.getWhitelistedTokens()[i]);
            if (allDeposits[i].token != BEAN) {
                assertEq(allDeposits[i].depositIds.length, 0);
                assertEq(allDeposits[i].tokenDeposits.length, 0);
            }
        }

        vm.prank(farmers[0]);
        bs.deposit(BEAN, amount - portion, 0);

        // verify depositList index does not increase.
        depositIds = bs.getTokenDepositIdsForAccount(farmers[0], BEAN);
        deposit = bs.getTokenDepositsForAccount(farmers[0], BEAN);
        verifyDepositIdLengths(depositIds, deposit, BEAN, 1);
        (token, stem) = LibBytes.unpackAddressAndStem(depositIds[0]);
        assertEq(token, deposit.token);
        assertEq(stem, bs.stemTipForToken(token));
        assertEq(deposit.tokenDeposits[0].amount, amount);

        uint256 snapshot = vm.snapshot();

        //////////// TRANSFER ////////////
        vm.prank(farmers[0]);
        bs.transferDeposit(farmers[0], farmers[1], BEAN, stem, portion);

        // verify depositList for sender.
        depositIds = bs.getTokenDepositIdsForAccount(farmers[0], BEAN);
        deposit = bs.getTokenDepositsForAccount(farmers[0], BEAN);
        verifyDepositIdLengths(depositIds, deposit, BEAN, 1);
        assertEq(bs.getIndexForDepositId(farmers[0], BEAN, depositIds[0]), 0);
        assertEq(deposit.tokenDeposits[0].amount, amount - portion);

        // verify depositList for recipient.
        depositIds = bs.getTokenDepositIdsForAccount(farmers[1], BEAN);
        deposit = bs.getTokenDepositsForAccount(farmers[1], BEAN);
        verifyDepositIdLengths(depositIds, deposit, BEAN, 1);
        assertEq(bs.getIndexForDepositId(farmers[1], BEAN, depositIds[0]), 0);
        assertEq(deposit.tokenDeposits[0].amount, portion);

        vm.revertTo(snapshot);

        // withdraw `portion` of deposit.
        vm.prank(farmers[0]);
        bs.withdrawDeposit(BEAN, stem, portion, 0);

        // verify depositList.
        depositIds = bs.getTokenDepositIdsForAccount(farmers[0], BEAN);
        deposit = bs.getTokenDepositsForAccount(farmers[0], BEAN);
        verifyDepositIdLengths(depositIds, deposit, BEAN, 1);
        assertEq(deposit.tokenDeposits[0].amount, amount - portion);

        //////////// CONVERT ////////////

        vm.revertTo(snapshot);
        // increase deltaB. 1e22 / 1e6 = 1e16 ethers.
        addLiquidityToWell(BEAN_ETH_WELL, 0, 1e16 ether);

        bytes memory convertData = createBeanToLPConvert(BEAN_ETH_WELL, portion);

        int96[] memory stems = new int96[](1);
        stems[0] = stem;

        uint256[] memory amounts = new uint256[](1);
        amounts[0] = portion;

        // skip germination as germinating deposits cannot be converted.
        bs.siloSunrise(0);
        bs.siloSunrise(0);

        vm.prank(farmers[0]);
        bs.convert(convertData, stems, amounts);

        // verify depositList.
        depositIds = bs.getTokenDepositIdsForAccount(farmers[0], BEAN);
        deposit = bs.getTokenDepositsForAccount(farmers[0], BEAN);
        verifyDepositIdLengths(depositIds, deposit, BEAN, 1);
        assertEq(deposit.tokenDeposits[0].amount, amount - portion);

        depositIds = bs.getTokenDepositIdsForAccount(farmers[0], BEAN_ETH_WELL);
        deposit = bs.getTokenDepositsForAccount(farmers[0], BEAN_ETH_WELL);
        verifyDepositIdLengths(depositIds, deposit, BEAN_ETH_WELL, 1);
        assertGe(deposit.tokenDeposits[0].amount, 0);
    }

    /**
     * @notice performs a series of interactions with deposits and verifies that the depositlist is updated correctly.
     * 1. depositing properly increments the depositId index, if the deposit occured in different seasons.
     * 2. transfering a deposit properly decrements the senders' depositId,
     * and increments the recipients' depositId.
     * 3. withdrawing a deposit properly decrements the depositId list.
     * 4. converting a deposit properly decrements the depositId list.
     */
    function test_siloMultipleDepositLists() public {
        //////////// DEPOSIT ////////////
        uint256 depositAmount = rand(1, 10e6);
        uint256 deposits = rand(1, 50);
        for (uint256 i; i < deposits; i++) {
            mintTokensToUser(farmers[0], BEAN, depositAmount);
            vm.prank(farmers[0]);
            bs.deposit(BEAN, depositAmount, 0);
            bs.siloSunrise(0);
        }

        // verify depositList.
        uint256[] memory depositIds = bs.getTokenDepositIdsForAccount(farmers[0], BEAN);
        IMockFBeanstalk.TokenDepositId memory deposit = bs.getTokenDepositsForAccount(
            farmers[0],
            BEAN
        );
        verifyDepositIdLengths(depositIds, deposit, BEAN, deposits);
        for (uint256 i; i < deposits; i++) {
            assertEq(deposit.tokenDeposits[i].amount, depositAmount);
        }

        //////////// TRANSFER ////////////

        // transfers a random amount of deposits to farmer[1].
        uint256 transfers = rand(1, ((deposits - 1) / 2) + 1);
        vm.startPrank(farmers[0]);
        uint256 _stalkEarnedPerSeason = stalkEarnedPerSeason(BEAN);
        int96[] memory stems = new int96[](transfers);
        uint256[] memory amounts = new uint256[](transfers);
        for (uint256 i; i < transfers; i++) {
            stems[i] = int96(uint96(i * _stalkEarnedPerSeason));
            amounts[i] = depositAmount;
        }
        bs.transferDeposits(farmers[0], farmers[1], BEAN, stems, amounts);
        vm.stopPrank();

        depositIds = bs.getTokenDepositIdsForAccount(farmers[0], BEAN);
        deposit = bs.getTokenDepositsForAccount(farmers[0], BEAN);
        verifyDepositIdLengths(depositIds, deposit, BEAN, deposits - transfers);

        depositIds = bs.getTokenDepositIdsForAccount(farmers[1], BEAN);
        deposit = bs.getTokenDepositsForAccount(farmers[1], BEAN);
        verifyDepositIdLengths(depositIds, deposit, BEAN, transfers);

        //////////// CONVERT ////////////

        // increase deltaB.
        addLiquidityToWell(BEAN_ETH_WELL, 0, 100 ether);
        // skip germination as germinating deposits cannot be converted.
        bs.siloSunrise(0);
        bs.siloSunrise(0);

        // converts deposits for farmer[1].
        vm.startPrank(farmers[1]);
        bs.convert(createBeanToLPConvert(BEAN_ETH_WELL, depositAmount * transfers), stems, amounts);
        vm.stopPrank();

        depositIds = bs.getTokenDepositIdsForAccount(farmers[1], BEAN);
        deposit = bs.getTokenDepositsForAccount(farmers[1], BEAN);
        verifyDepositIdLengths(depositIds, deposit, BEAN, 0);

        depositIds = bs.getTokenDepositIdsForAccount(farmers[1], BEAN_ETH_WELL);
        deposit = bs.getTokenDepositsForAccount(farmers[1], BEAN_ETH_WELL);
        verifyDepositIdLengths(depositIds, deposit, BEAN_ETH_WELL, 1);

        //////////// WITHDRAW ////////////

        // withdraws deposits from farmer[0]
        stems = new int96[](deposits - transfers);
        amounts = new uint256[](deposits - transfers);
        for (uint256 i; i < deposits - transfers; i++) {
            stems[i] = int96(uint96((i + transfers) * _stalkEarnedPerSeason));
            amounts[i] = depositAmount;
        }
        vm.startPrank(farmers[0]);
        bs.withdrawDeposits(BEAN, stems, amounts, 0);
        depositIds = bs.getTokenDepositIdsForAccount(farmers[0], BEAN);
        deposit = bs.getTokenDepositsForAccount(farmers[0], BEAN);
        verifyDepositIdLengths(depositIds, deposit, BEAN, 0);
    }

    function test_setSortedDepositIds(uint256 swapPosition) public {
        // Create multiple deposits in different seasons
        uint256 depositAmount = 1e6;
        uint256 numDeposits = 5;
        mintTokensToUser(farmers[1], BEAN, depositAmount * numDeposits);
        vm.prank(farmers[1]);
        (uint256 amount, uint256 _bdv, int96 ogStem) = bs.deposit(BEAN, depositAmount, 0);
        bs.siloSunrise(0);
        mintTokensToUser(farmers[0], BEAN, depositAmount * numDeposits);
        for (uint256 i = 1; i < numDeposits; i++) {
            vm.prank(farmers[0]);
            bs.deposit(BEAN, depositAmount, 0);
            bs.siloSunrise(0);
        }

        // transfer deposit to farmers[0]
        vm.prank(farmers[1]);
        bs.transferDeposit(farmers[1], farmers[0], BEAN, ogStem, depositAmount);

        // Get current deposit IDs
        uint256[] memory originalDepositIds = bs.getTokenDepositIdsForAccount(farmers[0], BEAN);
        assertEq(originalDepositIds.length, numDeposits, "Should have correct number of deposits");

        // Create a new sorted array in ascending order
        uint256[] memory sortedDepositIds = new uint256[](numDeposits);
        for (uint256 i; i < numDeposits; i++) {
            if (i == 0) {
                // last deposit should be first
                sortedDepositIds[0] = originalDepositIds[numDeposits - 1];
            } else {
                sortedDepositIds[i] = originalDepositIds[i - 1];
            }
        }

        // Update the sorted deposit IDs
        vm.prank(farmers[0]);
        bs.updateSortedDepositIds(farmers[0], BEAN, sortedDepositIds);

        // Verify the new order matches what we set
        uint256[] memory newDepositIds = bs.getTokenDepositIdsForAccount(farmers[0], BEAN);
        assertEq(newDepositIds.length, sortedDepositIds.length, "Length should match");

        for (uint256 i; i < newDepositIds.length; i++) {
            assertEq(newDepositIds[i], sortedDepositIds[i], "IDs should match in order");
        }

        // Test that submitting unsorted deposit IDs reverts
        // Create an unsorted array by swapping two elements
        uint256[] memory unsortedDepositIds = new uint256[](numDeposits);
        for (uint256 i; i < numDeposits; i++) {
            unsortedDepositIds[i] = newDepositIds[i];
        }

        // Use bounded swap position to select which adjacent elements to swap
        uint256 swapIndex = bound(swapPosition, 0, numDeposits - 2);

        // Swap adjacent elements to break the ascending order
        (unsortedDepositIds[swapIndex], unsortedDepositIds[swapIndex + 1]) = (
            unsortedDepositIds[swapIndex + 1],
            unsortedDepositIds[swapIndex]
        );

        // verify the idIndex is updated correctly
        for (uint256 i; i < numDeposits; i++) {
            assertEq(bs.getIndexForDepositId(farmers[0], BEAN, newDepositIds[i]), i);
        }

        uint256 snapshot = vm.snapshot();
        {
            IMockFBeanstalk.TokenDepositId memory deposit = bs.getTokenDepositsForAccount(
                farmers[0],
                BEAN
            );
            // verify a user can withdraw all deposits

            vm.prank(farmers[0]);
            int96[] memory stems = new int96[](numDeposits);
            uint256[] memory amounts = new uint256[](numDeposits);
            for (uint256 i; i < numDeposits; i++) {
                (address token, int96 stem) = LibBytes.unpackAddressAndStem(deposit.depositIds[i]);
                stems[i] = stem;
                amounts[i] = deposit.tokenDeposits[i].amount;
            }
            bs.withdrawDeposits(BEAN, stems, amounts, 0);
        }

        vm.revertTo(snapshot);

        // Verify that updating with unsorted IDs reverts
        vm.prank(farmers[0]);
        vm.expectRevert("Deposit IDs not sorted");
        bs.updateSortedDepositIds(farmers[0], BEAN, unsortedDepositIds);

        // Test that submitting a list with an ID not in the current list reverts
        uint256[] memory invalidDepositIds = new uint256[](numDeposits);
        for (uint256 i; i < numDeposits; i++) {
            invalidDepositIds[i] = newDepositIds[i];
        }
        // Use bounded swap position to select which ID to make invalid
        uint256 invalidIndex = bound(swapPosition, 0, numDeposits - 1);

        // Modify one ID to be invalid by changing its stem value
        (address token, int96 stem) = LibBytes.unpackAddressAndStem(
            invalidDepositIds[invalidIndex]
        );
        invalidDepositIds[invalidIndex] = LibBytes.packAddressAndStem(token, stem - 1);

        // Verify that updating with an invalid ID reverts
        vm.prank(farmers[0]);
        vm.expectRevert("ID not found in current list");
        bs.updateSortedDepositIds(farmers[0], BEAN, invalidDepositIds);

        // Note: We don't need to test for "Duplicate ID" explicitly because the sorting check
        // `require(stem > lastStem, "Deposit IDs not sorted")` prevents duplicates by requiring
        // strictly increasing stems. Any attempt to include duplicate IDs will fail the sorting
        // check first.
    }

    /// @dev Others can send an account many small Deposits, so the cost of the sort must not grow
    /// with the square of their number.
    function test_sortedDepositIdsCostIsLinear() public {
        uint256 gasFor150 = _gasToSort(farmers[0], 150);
        uint256 gasFor300 = _gasToSort(farmers[1], 300);
        assertLt(gasFor300, (gasFor150 * 23) / 10, "sort cost is not linear");
    }

    function _gasToSort(address account, uint256 count) private returns (uint256 gasUsed) {
        mintTokensToUser(account, BEAN, count * 1e6);
        for (uint256 i; i < count; i++) {
            vm.prank(account);
            bs.deposit(BEAN, 1e6, 0);
            bs.siloSunrise(0);
        }
        uint256[] memory ids = bs.getTokenDepositIdsForAccount(account, BEAN);
        uint256 gasBefore = gasleft();
        bs.updateSortedDepositIds(account, BEAN, ids);
        gasUsed = gasBefore - gasleft();
    }

    function test_rejectZeroAmountDepositTransfers() public {
        address owner = farmers[0];
        address recipient = farmers[1];
        mintTokensToUser(owner, BEAN, 1000e6);

        vm.startPrank(owner);
        (, , int96 stem) = bs.deposit(BEAN, 1000e6, 0);
        int96 emptyStem = stem - 1;
        uint256 depositId = LibBytes.packAddressAndStem(BEAN, emptyStem);

        vm.expectRevert("Silo: amount is 0");
        bs.transferDeposit(owner, recipient, BEAN, emptyStem, 0);

        vm.expectRevert("Silo: amount is 0");
        bs.safeTransferFrom(owner, recipient, depositId, 0, "");

        uint256[] memory depositIds = new uint256[](1);
        depositIds[0] = depositId;
        uint256[] memory amounts = new uint256[](1);
        vm.expectRevert("Silo: amount is 0");
        bs.safeBatchTransferFrom(owner, recipient, depositIds, amounts, "");
        vm.stopPrank();
    }

    /// @dev an unapproved caller cannot move an exited account's residual Roots
    /// (its unplanted Earned Pinto) with a zero-amount transfer.
    function test_zeroAmountTransferCannotTakeExitedAccountRoots() public {
        address victim = farmers[0];
        address attacker = farmers[1];
        mintTokensToUser(victim, BEAN, 1000e6);
        mintTokensToUser(attacker, BEAN, 1000e6);

        vm.prank(victim);
        (, , int96 stem) = bs.deposit(BEAN, 1000e6, 0);
        vm.prank(attacker);
        bs.deposit(BEAN, 1000e6, 0);
        bs.siloSunrise(0);
        bs.siloSunrise(0);
        // Silo yield accrues as Earned Pinto.
        bs.siloSunrise(100e6);
        assertGt(bs.balanceOfEarnedBeans(victim), 0, "victim earned Pinto");

        // The victim withdraws all principal without planting.
        vm.prank(victim);
        bs.withdrawDeposit(BEAN, stem, 1000e6, 0);
        uint256 victimRoots = bs.balanceOfRoots(victim);
        uint256 victimEarned = bs.balanceOfEarnedBeans(victim);
        assertGt(victimRoots, 0, "residual Roots");
        assertGt(victimEarned, 0, "unplanted Earned Pinto");

        vm.prank(attacker);
        vm.expectRevert("Silo: amount is 0");
        bs.transferDeposit(victim, attacker, BEAN, stem, 0);

        assertEq(bs.balanceOfRoots(victim), victimRoots, "victim keeps Roots");
        assertEq(bs.balanceOfEarnedBeans(victim), victimEarned, "victim keeps Earned Pinto");
    }

    function test_approveAll() public {
        mintTokensToUser(farmers[0], BEAN, 1000e6);

        //////////// DEPOSIT ////////////
        vm.prank(farmers[0]);
        bs.deposit(BEAN, 1000e6, 0);

        //verify farmer 1 cannot transfer
        vm.prank(farmers[1]);
        vm.expectRevert("Silo: insufficient allowance");
        uint256 depositId = LibBytes.packAddressAndStem(BEAN, 0);
        bs.safeTransferFrom(farmers[0], farmers[1], depositId, 1000e6, "");

        vm.prank(farmers[0]);
        bs.setApprovalForAll(farmers[1], true);
        assertEq(bs.isApprovedForAll(farmers[0], farmers[1]), true);

        vm.prank(farmers[1]);
        bs.safeTransferFrom(farmers[0], farmers[1], depositId, 1000e6, "");
    }

    /**
     * @notice Regression test: partial transfer rounding up Roots + full withdrawals
     * can leave `totalRoots > 0` with `totalStalk == 0`. Both `endTotalGermination` (via Sunrise)
     * and `mintActiveStalk` (via `mow`) must bootstrap cleanly without dividing by zero.
     */
    function test_emptySiloResidualRootDoesNotRevertGerminationOrMow() public {
        // 1. Farmer 0 deposits BEAN and waits 2 seasons for germination to finish.
        uint256 initialDeposit = 10e6;
        mintTokensToUser(farmers[0], BEAN, initialDeposit);
        vm.prank(farmers[0]);
        (, , int96 stem0) = bs.deposit(BEAN, initialDeposit, 0);
        season.siloSunrise(0);
        season.siloSunrise(0);

        // 2. Mint Earned Beans and plant so `totalRoots` is no longer an exact multiple of `totalStalk`.
        season.siloSunrise(3e6);
        vm.prank(farmers[0]);
        bs.plant();
        assertGt(bs.totalRoots() % bs.totalStalk(), 0, "expected non-integer roots/stalk ratio");

        // 3. Partial transfer rounds recipient's Roots up; recipient then withdraws all,
        // burning floor(roots * stalk / totalStalk) and leaving 1 residual Root.
        vm.prank(farmers[0]);
        bs.transferDeposit(farmers[0], farmers[1], BEAN, stem0, 1);

        vm.prank(farmers[1]);
        bs.withdrawDeposit(BEAN, stem0, 1, 0);

        // 4. Farmer 0 withdraws all remaining deposits (original + planted Earned Beans).
        IMockFBeanstalk.TokenDepositId memory f0Deposits = bs.getTokenDepositsForAccount(
            farmers[0],
            BEAN
        );
        int96[] memory stems = new int96[](f0Deposits.depositIds.length);
        uint256[] memory amounts = new uint256[](f0Deposits.depositIds.length);
        for (uint256 i; i < f0Deposits.depositIds.length; i++) {
            (, stems[i]) = LibBytes.unpackAddressAndStem(f0Deposits.depositIds[i]);
            amounts[i] = f0Deposits.tokenDeposits[i].amount;
        }
        vm.prank(farmers[0]);
        bs.withdrawDeposits(BEAN, stems, amounts, 0);

        // Verify emptying the Silo clears totalRoots and invalidates stale account Roots via rootsEpoch.
        assertEq(bs.totalStalk(), 0, "totalStalk should be 0");
        assertEq(bs.totalRoots(), 0, "totalRoots should be cleared when totalStalk hits 0");
        assertEq(
            bs.balanceOfRoots(farmers[1]),
            0,
            "stale residual account Root must be invalidated after empty-Silo reset"
        );

        // 5. Make a fresh deposit while in the emptied Silo state.
        uint256 freshDeposit = 5e6;
        mintTokensToUser(farmers[0], BEAN, freshDeposit);
        vm.prank(farmers[0]);
        bs.deposit(BEAN, freshDeposit, 0);

        // Snapshot before advancing seasons to test both `endTotalGermination` and `mintActiveStalk`.
        uint256 snap = vm.snapshot();

        // Path A: 2 Sunrises trigger `LibGerminate.endTotalGermination` with `totalStalk == 0 && totalRoots == 0`.
        season.siloSunrise(0);
        assertEq(bs.totalStalk(), 0, "still germinating after 1 season");
        season.siloSunrise(0);
        assertGt(bs.totalStalk(), 0, "endTotalGermination should succeed and activate stalk");
        assertEq(
            bs.totalRoots(),
            freshDeposit * C.STALK_PER_BEAN * C.getRootsBase(),
            "endTotalGermination should bootstrap full-precision roots"
        );

        // Path B: After 1 Sunrise (still germinating, so `totalStalk == 0 && totalRoots == 0`),
        // `mow` mints grown stalk via `LibSilo.mintActiveStalk`.
        vm.revertTo(snap);
        season.siloSunrise(0);
        assertEq(bs.totalStalk(), 0, "totalStalk still 0 before mow");
        assertEq(bs.totalRoots(), 0, "totalRoots still 0 before mow");
        bs.mow(farmers[0], BEAN);
        assertGt(bs.totalStalk(), 0, "mintActiveStalk via mow should succeed");
        assertGt(bs.balanceOfStalk(farmers[0]), 0, "farmer should receive grown stalk");
    }

    /**
     * @notice Regression test: clearing `s.sys.silo.roots` when `s.sys.silo.stalk`
     * reaches 0 prevents a leftover orphan-Root account from capturing an above-peg Silo mint
     * (`siloReceive`) or collapsing Root precision (`R * G / E`) for subsequent depositors.
     */
    function test_emptySiloResidualRootCannotStealMintOrCollapsePrecision() public {
        // 1. Empty the Silo while leaving a residual orphan Root on farmers[1].
        uint256 initialDeposit = 10e6;
        mintTokensToUser(farmers[0], BEAN, initialDeposit);
        vm.prank(farmers[0]);
        (, , int96 stem0) = bs.deposit(BEAN, initialDeposit, 0);
        season.siloSunrise(0);
        season.siloSunrise(0);

        season.siloSunrise(3e6);
        vm.prank(farmers[0]);
        bs.plant();

        vm.prank(farmers[0]);
        bs.transferDeposit(farmers[0], farmers[1], BEAN, stem0, 1);
        vm.prank(farmers[1]);
        bs.withdrawDeposit(BEAN, stem0, 1, 0);

        IMockFBeanstalk.TokenDepositId memory f0Deposits = bs.getTokenDepositsForAccount(
            farmers[0],
            BEAN
        );
        int96[] memory stems = new int96[](f0Deposits.depositIds.length);
        uint256[] memory amounts = new uint256[](f0Deposits.depositIds.length);
        for (uint256 i; i < f0Deposits.depositIds.length; i++) {
            (, stems[i]) = LibBytes.unpackAddressAndStem(f0Deposits.depositIds[i]);
            amounts[i] = f0Deposits.tokenDeposits[i].amount;
        }
        vm.prank(farmers[0]);
        bs.withdrawDeposits(BEAN, stems, amounts, 0);

        assertEq(
            bs.balanceOfRoots(farmers[1]),
            0,
            "stale residual account Root must be invalidated immediately on empty-Silo reset"
        );
        assertEq(bs.totalStalk(), 0, "totalStalk should be 0");
        assertEq(bs.totalRoots(), 0, "totalRoots must be cleared to 0");

        // 2. Run an above-peg Sunrise (`siloReceive` mints Earned Beans and Stalk without Roots).
        uint256 mintAmount = 5e6;
        season.siloSunrise(mintAmount);
        assertEq(bs.totalStalk(), mintAmount * C.STALK_PER_BEAN, "siloReceive minted stalk");
        assertEq(bs.totalRoots(), 0, "totalRoots must remain 0 after siloReceive");
        assertEq(
            bs.balanceOfEarnedBeans(farmers[1]),
            0,
            "orphan-Root account must not claim Earned Beans before new deposits"
        );

        // 3. Fresh depositor deposits and germinates; Roots must bootstrap at full G * ROOTS_BASE precision.
        address freshDepositor = makeAddr("freshDepositor");
        uint256 freshDeposit = 5e6;
        mintTokensToUser(freshDepositor, BEAN, freshDeposit);
        vm.prank(freshDepositor);
        bs.deposit(BEAN, freshDeposit, 0);
        season.siloSunrise(0);
        season.siloSunrise(0);

        uint256 expectedRoots = freshDeposit * C.STALK_PER_BEAN * C.getRootsBase();
        assertEq(bs.totalRoots(), expectedRoots, "totalRoots must bootstrap at G * ROOTS_BASE");
        assertEq(
            bs.balanceOfRoots(freshDepositor),
            expectedRoots,
            "new depositor must receive full G * ROOTS_BASE Roots"
        );
        assertEq(
            bs.balanceOfEarnedBeans(farmers[1]),
            0,
            "orphan-Root account must still have 0 Earned Beans"
        );

        // 4. Verify orphan-Root account can safely mow, plant, deposit, and withdraw without underflow.
        mintTokensToUser(farmers[1], BEAN, 2e6);
        vm.startPrank(farmers[1]);
        bs.mow(farmers[1], BEAN);
        (uint256 planted, ) = bs.plant();
        assertEq(planted, 0, "orphan-Root account plants 0 Earned Beans");
        (, , int96 f1Stem) = bs.deposit(BEAN, 2e6, 0);
        vm.stopPrank();
        season.siloSunrise(0);
        season.siloSunrise(0);
        vm.prank(farmers[1]);
        bs.withdrawDeposit(BEAN, f1Stem, 2e6, 0);
    }

    /**
     * @notice Regression test, fresh empty-Silo reset with versioned `rootsEpoch`:
     * When the Silo empties leaving stale residual Roots on an account, advancing `rootsEpoch`
     * invalidates those stale Roots for BOTH future Earned Bean mints AND future Rain/Flood
     * snapshots after Silo restart, while preserving any historical unclaimed Plenty earned
     * before the reset.
     */
    function test_emptySiloResetInvalidatesStaleRootsAndPreservesHistoricalPlenty() public {
        address sopWell = BEAN_ETH_WELL;

        // 1. Farmer 0 and Farmer 1 deposit and germinate.
        mintTokensToUser(farmers[0], BEAN, 10e6);
        vm.prank(farmers[0]);
        (, , int96 stem0) = bs.deposit(BEAN, 10e6, 0);
        mintTokensToUser(farmers[1], BEAN, 10e6);
        vm.prank(farmers[1]);
        (, , int96 stem1) = bs.deposit(BEAN, 10e6, 0);
        season.siloSunrise(0);
        season.siloSunrise(0);
        bs.mow(farmers[0], BEAN);
        bs.mow(farmers[1], BEAN);

        // 2. Run Rain 1 + Flood 1 so Farmer 1 earns legitimate historical Plenty (leave unclaimed!).
        setReserves(sopWell, 10_000e6, 12 ether);
        _setInstantaneousReserves(sopWell, 10_000e6, 12 ether);
        season.rainSunrise(); // starts Rain 1
        season.rainSunrise(); // triggers Flood 1
        season.droughtSunrise(); // ends Rain 1

        uint256 historicalPlenty = bs.balanceOfPlenty(farmers[1], sopWell);
        assertGt(historicalPlenty, 0, "farmers[1] should have historical Plenty from Rain 1");

        // 3. Mint Earned Beans + plant so totalRoots is not an exact multiple of totalStalk,
        // then withdraw Farmer 1's deposit and create a 1-unit residual orphan Root on Farmer 1.
        vm.prank(farmers[1]);
        bs.withdrawDeposit(BEAN, stem1, 10e6, 0);
        // Historical Plenty was materialized during withdraw's mow and remains unclaimed.
        assertEq(
            bs.balanceOfPlenty(farmers[1], sopWell),
            historicalPlenty,
            "historical Plenty must survive Farmer 1's exit"
        );

        season.siloSunrise(3e6);
        vm.prank(farmers[0]);
        bs.plant();
        assertGt(bs.totalRoots() % bs.totalStalk(), 0, "expected non-integer roots/stalk ratio");

        vm.prank(farmers[0]);
        bs.transferDeposit(farmers[0], farmers[1], BEAN, stem0, 1);
        vm.prank(farmers[1]);
        bs.withdrawDeposit(BEAN, stem0, 1, 0);

        // Farmer 0 withdraws everything -> Silo empties and advances `rootsEpoch`.
        _withdrawAllBeanDeposits(farmers[0]);
        assertEq(bs.totalStalk(), 0, "totalStalk should be 0");
        assertEq(bs.totalRoots(), 0, "totalRoots should be 0");
        assertEq(bs.balanceOfRoots(farmers[1]), 0, "stale account roots must be invalidated");
        assertEq(
            bs.balanceOfPlenty(farmers[1], sopWell),
            historicalPlenty,
            "historical Plenty must be preserved across empty-Silo reset"
        );

        // 4. Restart the Silo with a fresh depositor, receive a new Earned Bean shipment, and run
        // Rain 2 + Flood 2.
        address freshDepositor = makeAddr("freshRestartDepositor");
        mintTokensToUser(freshDepositor, BEAN, 5e6);
        vm.prank(freshDepositor);
        bs.deposit(BEAN, 5e6, 0);
        season.siloSunrise(0);
        season.siloSunrise(0);
        bs.mow(freshDepositor, BEAN);

        // Above-peg shipment after restart: stale Farmer 1 must earn 0 Earned Beans.
        season.siloSunrise(5e6);
        assertEq(bs.balanceOfRoots(farmers[1]), 0, "stale account roots remain 0 after restart");
        assertEq(
            bs.balanceOfEarnedBeans(farmers[1]),
            0,
            "stale account must earn 0 Earned Beans after restart"
        );
        assertGt(
            bs.balanceOfEarnedBeans(freshDepositor),
            0,
            "fresh depositor should earn the post-restart shipment"
        );

        // Rain 2 + Flood 2 after restart: stale Farmer 1 must get 0 new Rain entitlement, while
        // keeping exact historical Plenty from Rain 1.
        setReserves(sopWell, 10_000e6, 12 ether);
        _setInstantaneousReserves(sopWell, 10_000e6, 12 ether);
        season.rainSunrise(); // starts Rain 2
        season.rainSunrise(); // triggers Flood 2

        assertGt(
            bs.balanceOfPlenty(freshDepositor, sopWell),
            0,
            "fresh depositor should accrue Rain 2 Plenty"
        );
        assertEq(
            bs.balanceOfPlenty(farmers[1], sopWell),
            historicalPlenty,
            "stale account must get 0 new Rain 2 Plenty while keeping historical Rain 1 Plenty"
        );

        // Mowing and planting as Farmer 1 during Rain 2 must NOT add new Rain roots or Earned Beans,
        // and claiming Plenty pays out exact historicalPlenty.
        vm.startPrank(farmers[1]);
        bs.mow(farmers[1], BEAN);
        assertEq(bs.balanceOfRainRoots(farmers[1]), 0, "stale account must get 0 Rain 2 roots");
        (uint256 planted, ) = bs.plant();
        assertEq(planted, 0, "stale account must plant 0 Earned Beans");
        assertEq(
            bs.balanceOfPlenty(farmers[1], sopWell),
            historicalPlenty,
            "mow during Rain 2 must preserve historical Plenty and add 0 new Plenty"
        );
        uint256 wethBefore = IERC20(WETH).balanceOf(farmers[1]);
        bs.claimPlenty(sopWell, 0);
        vm.stopPrank();

        assertEq(
            IERC20(WETH).balanceOf(farmers[1]) - wethBefore,
            historicalPlenty,
            "claimPlenty must pay exact historical Plenty"
        );
    }

    /**
     * @notice Regression test, legacy upgrade state:
     * Starting from a pre-upgrade empty-Silo storage state (`s.sys.silo.stalk == 0`,
     * `s.sys.silo.roots > 0`, `s.accts[stale].roots > 0`, `rootsEpoch == 0`) with unclaimed
     * historical Plenty on `stale`, BOTH:
     *  - Path A: an immediate Silo shipment (`siloReceive`) arriving before any new deposit or
     *    germination reconciles global and account Roots first so `stale` earns 0 Earned Beans
     *    and 0 future Rain Plenty, and
     *  - Path B: a fresh deposit + germination arriving first reconciles legacy orphan Roots,
     *    bootstraps full-precision Roots, and gives `stale` 0 Earned Beans and 0 future Rain
     *    Plenty,
     * while preserving `stale`'s historical Plenty in both paths.
     */
    function test_legacyUpgradeEmptySiloOrphanRootsReconciledBeforeShipmentAndBootstrap() public {
        // 1. Give Farmer 1 historical Plenty from Rain 1 and locate the exact storage slots for
        // `s.sys.silo.roots` and `s.accts[farmers[1]].roots` via `vm.record()` while active.
        uint256 historicalPlenty;
        bytes32 epochSlot = bytes32(uint256(keccak256("pinto.silo.rootsEpoch.storage.v1")) - 1);
        {
            mintTokensToUser(farmers[1], BEAN, 10e6);
            vm.prank(farmers[1]);
            (, , int96 stem1) = bs.deposit(BEAN, 10e6, 0);
            season.siloSunrise(0);
            season.siloSunrise(0);
            bs.mow(farmers[1], BEAN);

            setReserves(BEAN_ETH_WELL, 10_000e6, 12 ether);
            _setInstantaneousReserves(BEAN_ETH_WELL, 10_000e6, 12 ether);
            season.rainSunrise();
            season.rainSunrise();
            season.droughtSunrise();

            historicalPlenty = bs.balanceOfPlenty(farmers[1], BEAN_ETH_WELL);
            assertGt(historicalPlenty, 0, "expected historical Plenty");

            // Record exact storage slots of `s.sys.silo.roots` and `s.accts[farmers[1]].roots`.
            uint256 activeTotalRoots = bs.totalRoots();
            uint256 activeAccountRoots = bs.balanceOfRoots(farmers[1]);
            assertGt(activeTotalRoots, 0);
            assertEq(activeAccountRoots, activeTotalRoots);

            bytes32 globalRootsSlot = _findSlotWithValue(
                BEANSTALK,
                activeTotalRoots,
                true,
                address(0)
            );
            bytes32 accountRootsSlot = _findSlotWithValue(
                BEANSTALK,
                activeAccountRoots,
                false,
                farmers[1]
            );
            assertTrue(
                globalRootsSlot != accountRootsSlot,
                "global and account root slots must differ"
            );

            // 2. Empty the Silo cleanly, then construct the exact legacy pre-upgrade state:
            // `currentEpoch == 0`, `s.sys.silo.stalk == 0`, `s.sys.silo.roots == legacyOrphan`,
            // `s.accts[farmers[1]].roots == legacyOrphan`, with `historicalPlenty` unclaimed.
            vm.prank(farmers[1]);
            bs.withdrawDeposit(BEAN, stem1, 10e6, 0);
            assertEq(bs.totalStalk(), 0, "Silo must have 0 stalk");

            uint256 legacyOrphanRoots = 1e24;
            vm.store(BEANSTALK, epochSlot, bytes32(0));
            vm.store(BEANSTALK, globalRootsSlot, bytes32(legacyOrphanRoots));
            vm.store(BEANSTALK, accountRootsSlot, bytes32(legacyOrphanRoots));

            // Verify legacy raw storage is in place while getters already treat empty Silo as 0 roots.
            assertEq(uint256(vm.load(BEANSTALK, epochSlot)), 0, "legacy currentEpoch must be 0");
            assertEq(uint256(vm.load(BEANSTALK, globalRootsSlot)), legacyOrphanRoots);
            assertEq(uint256(vm.load(BEANSTALK, accountRootsSlot)), legacyOrphanRoots);
        }

        assertEq(bs.totalStalk(), 0, "legacy totalStalk must be 0");
        assertEq(bs.totalRoots(), 0, "totalRoots view must return 0 when totalStalk == 0");
        assertEq(bs.balanceOfRoots(farmers[1]), 0, "balanceOfRoots view must return 0 when empty");
        assertEq(bs.balanceOfPlenty(farmers[1], BEAN_ETH_WELL), historicalPlenty);

        uint256 legacySnap = vm.snapshot();

        // --- Path A: Standard Silo shipment arrives FIRST (no maturing germination cohort). ---
        {
            season.siloSunrise(5e6);
            assertEq(
                uint256(vm.load(BEANSTALK, epochSlot)),
                1,
                "siloReceive must advance rootsEpoch"
            );
            assertEq(bs.totalRoots(), 0, "global orphan roots must be cleared before shipment");
            assertEq(bs.balanceOfRoots(farmers[1]), 0, "stale account roots must be invalidated");
            assertEq(
                bs.balanceOfEarnedBeans(farmers[1]),
                0,
                "legacy orphan account must NOT capture shipment Earned Beans"
            );
            vm.prank(farmers[1]);
            (uint256 plantedA, ) = bs.plant();
            assertEq(plantedA, 0, "legacy orphan account must plant 0 Earned Beans");

            // Restart Silo with fresh depositor and run Rain 2 + Flood 2.
            address freshA = makeAddr("freshLegacyA");
            mintTokensToUser(freshA, BEAN, 5e6);
            vm.prank(freshA);
            bs.deposit(BEAN, 5e6, 0);
            season.siloSunrise(0);
            season.siloSunrise(0);
            assertEq(
                bs.totalRoots(),
                5e6 * C.STALK_PER_BEAN * C.getRootsBase(),
                "Path A must bootstrap full-precision roots"
            );
            bs.mow(freshA, BEAN);
            assertEq(
                bs.balanceOfEarnedBeans(farmers[1]),
                0,
                "stale account still has 0 Earned Beans"
            );

            setReserves(BEAN_ETH_WELL, 10_000e6, 12 ether);
            _setInstantaneousReserves(BEAN_ETH_WELL, 10_000e6, 12 ether);
            season.rainSunrise();
            season.rainSunrise();
            assertEq(
                bs.balanceOfPlenty(farmers[1], BEAN_ETH_WELL),
                historicalPlenty,
                "Path A: stale account must get 0 Rain 2 Plenty while keeping historical Plenty"
            );
            uint256 wethBeforeA = IERC20(WETH).balanceOf(farmers[1]);
            vm.prank(farmers[1]);
            bs.claimPlenty(BEAN_ETH_WELL, 0);
            assertEq(IERC20(WETH).balanceOf(farmers[1]) - wethBeforeA, historicalPlenty);
        }

        // --- Path B: Fresh deposit + germination arrives FIRST (before any shipment). ---
        vm.revertTo(legacySnap);
        {
            address freshB = makeAddr("freshLegacyB");
            mintTokensToUser(freshB, BEAN, 5e6);
            vm.prank(freshB);
            bs.deposit(BEAN, 5e6, 0);
            season.siloSunrise(0);
            season.siloSunrise(0);

            assertEq(
                uint256(vm.load(BEANSTALK, epochSlot)),
                1,
                "germination must advance rootsEpoch"
            );
            assertEq(
                bs.totalRoots(),
                5e6 * C.STALK_PER_BEAN * C.getRootsBase(),
                "Path B must clear legacy orphan roots and bootstrap full-precision roots"
            );
            bs.mow(freshB, BEAN);
            assertEq(bs.balanceOfRoots(farmers[1]), 0, "Path B: stale account roots must be 0");

            season.siloSunrise(5e6);
            assertEq(
                bs.balanceOfEarnedBeans(farmers[1]),
                0,
                "Path B: stale account must get 0 Earned Beans"
            );

            setReserves(BEAN_ETH_WELL, 10_000e6, 12 ether);
            _setInstantaneousReserves(BEAN_ETH_WELL, 10_000e6, 12 ether);
            season.rainSunrise();
            season.rainSunrise();
            assertEq(
                bs.balanceOfPlenty(farmers[1], BEAN_ETH_WELL),
                historicalPlenty,
                "Path B: stale account must get 0 Rain 2 Plenty while keeping historical Plenty"
            );
            uint256 wethBeforeB = IERC20(WETH).balanceOf(farmers[1]);
            vm.prank(farmers[1]);
            bs.claimPlenty(BEAN_ETH_WELL, 0);
            assertEq(IERC20(WETH).balanceOf(farmers[1]) - wethBeforeB, historicalPlenty);
        }
    }

    /**
     * @notice Regression test, empty-Silo reset during an active Rain:
     * When the Silo empties during an active Rain while `farmers[1]` retains a stale orphan Root
     * and stale `sop.rainRoots` from before the reset, `resetEmptySiloRootsIfNeeded` clears global
     * `s.sys.rain.roots = 0` and advances `rootsEpoch`. If `farmers[1]` then re-deposits,
     * germinates, and withdraws during the SAME Rain, `syncAccountRoots` must settle any
     * historical Plenty and clear stale `sop.rainRoots` so `burnActiveStalk` does not subtract the
     * stale snapshot from cleared `s.sys.rain.roots` and revert on underflow.
     */
    function test_emptySiloResetAndRestartWithdrawDuringSameRain() public {
        address sopWell = BEAN_ETH_WELL;

        // 1. Farmer 0 deposits BEAN, completes germination, and plants an Earned Bean shipment so
        // totalRoots is not an exact multiple of totalStalk; then Farmer 1 deposits and germinates.
        mintTokensToUser(farmers[0], BEAN, 10e6);
        vm.prank(farmers[0]);
        (, , int96 stem0) = bs.deposit(BEAN, 10e6, 0);
        season.siloSunrise(0);
        season.siloSunrise(0);
        bs.mow(farmers[0], BEAN);

        season.siloSunrise(3e6);
        vm.prank(farmers[0]);
        bs.plant();

        mintTokensToUser(farmers[1], BEAN, 10e6);
        vm.prank(farmers[1]);
        (, , int96 stem1) = bs.deposit(BEAN, 10e6, 0);
        season.siloSunrise(0);
        season.siloSunrise(0);
        bs.mow(farmers[0], BEAN);
        bs.mow(farmers[1], BEAN);
        assertGt(bs.totalRoots() % bs.totalStalk(), 0, "expected non-integer roots/stalk ratio");

        // 2. Start Rain 1 and run Flood 1 so Farmer 1 earns legitimate historical Plenty.
        // Keep Rain 1 active throughout the entire test (never call droughtSunrise).
        setReserves(sopWell, 10_000e6, 12 ether);
        _setInstantaneousReserves(sopWell, 10_000e6, 12 ether);
        season.rainSunrise(); // starts Rain 1
        uint32 rainStart1 = bs.time().rainStart;
        season.rainSunrise(); // triggers Flood 1 during Rain 1
        assertTrue(bs.time().raining, "must still be raining");
        assertEq(bs.time().rainStart, rainStart1, "must still be Rain 1");

        uint256 historicalPlenty = bs.balanceOfPlenty(farmers[1], sopWell);
        assertGt(historicalPlenty, 0, "farmers[1] should have historical Plenty from Flood 1");

        // 3. During the SAME Rain 1, Farmer 0 transfers 1 wei of `stem0` to Farmer 1 while
        // Farmer 1 still holds `stem1`, and Farmer 1 then withdraws both `stem1` and the 1 wei of
        // `stem0`. Because `transferStalk` rounds Roots up while `burnActiveStalk` rounds down,
        // Farmer 1 exits with 0 Stalk, 1 stale orphan Root, and 1 stale `sop.rainRoots` (while
        // leaving Flood 1 Plenty unclaimed).
        vm.prank(farmers[0]);
        bs.transferDeposit(farmers[0], farmers[1], BEAN, stem0, 1);
        vm.prank(farmers[1]);
        bs.withdrawDeposit(BEAN, stem1, 10e6, 0);
        vm.prank(farmers[1]);
        bs.withdrawDeposit(BEAN, stem0, 1, 0);
        assertEq(bs.balanceOfStalk(farmers[1]), 0, "farmers[1] should have 0 stalk");
        assertGt(bs.balanceOfRoots(farmers[1]), 0, "farmers[1] should retain orphan root");
        assertGt(bs.balanceOfRainRoots(farmers[1]), 0, "farmers[1] should retain orphan rainRoots");

        // 4. Farmer 0 withdraws everything during the SAME Rain 1 -> empty-Silo reset clears
        // `s.sys.silo.roots` and `s.sys.rain.roots` to 0 and increments `rootsEpoch`.
        _withdrawAllBeanDeposits(farmers[0]);
        assertTrue(bs.time().raining, "must still be raining after reset");
        assertEq(bs.time().rainStart, rainStart1, "rainStart must remain Rain 1");
        assertEq(bs.totalStalk(), 0, "totalStalk should be 0");
        assertEq(bs.totalRoots(), 0, "totalRoots should be 0");
        assertEq(bs.totalRainRoots(), 0, "totalRainRoots should be 0");
        assertEq(bs.balanceOfRoots(farmers[1]), 0, "stale roots view must be 0");
        assertEq(bs.balanceOfRainRoots(farmers[1]), 0, "stale rainRoots view must be 0");
        assertEq(
            bs.balanceOfPlenty(farmers[1], sopWell),
            historicalPlenty,
            "historical Plenty must survive empty-Silo reset during Rain"
        );

        // 5. Restart the Silo DURING THE SAME RAIN with Farmer 1 depositing, germinating, and
        // withdrawing their entire fresh deposit. Must NOT underflow `s.sys.rain.roots`.
        mintTokensToUser(farmers[1], BEAN, 5e6);
        vm.prank(farmers[1]);
        (, , int96 freshStem) = bs.deposit(BEAN, 5e6, 0);
        season.rainSunrise(); // still Rain 1 (germination season 1)
        season.rainSunrise(); // still Rain 1 (germination completes)
        assertTrue(bs.time().raining, "must still be raining on restart");
        assertEq(bs.time().rainStart, rainStart1, "must still be the same Rain");
        assertEq(bs.totalRainRoots(), 0, "global rain.roots remains 0 during same Rain");

        vm.prank(farmers[1]);
        bs.mow(farmers[1], BEAN);
        assertGt(bs.balanceOfStalk(farmers[1]), 0, "fresh deposit should yield active stalk");
        assertEq(bs.balanceOfRainRoots(farmers[1]), 0, "re-synced account must have 0 rainRoots");

        // Withdrawal during the SAME Rain must succeed without underflowing `s.sys.rain.roots`.
        vm.prank(farmers[1]);
        bs.withdrawDeposit(BEAN, freshStem, 5e6, 0);
        assertEq(bs.totalStalk(), 0, "totalStalk should return to 0");
        assertEq(bs.totalRoots(), 0, "totalRoots should return to 0");
        assertEq(bs.totalRainRoots(), 0, "totalRainRoots should remain 0");

        // Historical Plenty from Flood 1 remains intact and claimable in full.
        assertEq(
            bs.balanceOfPlenty(farmers[1], sopWell),
            historicalPlenty,
            "historical Plenty must remain intact after same-Rain restart and withdraw"
        );
        uint256 wethBefore = IERC20(WETH).balanceOf(farmers[1]);
        vm.prank(farmers[1]);
        bs.claimPlenty(sopWell, 0);
        assertEq(
            IERC20(WETH).balanceOf(farmers[1]) - wethBefore,
            historicalPlenty,
            "claimPlenty must pay exact historical Plenty"
        );
    }

    /**
     * @notice Regression test, Convert temporarily emptying Silo during Rain:
     * When the sole active Stalk holder Converts all of their deposits during an active Rain while
     * residual rounding Roots remain from another exited account, `burnActiveStalk` advances
     * `rootsEpoch` and the subsequent `mintActiveStalk` clears `lastRain`. `mintRainRoots` must
     * restore `lastRain = rainStart` alongside `sop.rainRoots` and `s.sys.rain.roots` without
     * double-counting earlier Floods in the same Rain, so subsequent Floods credit full Plenty.
     */
    function test_convertTemporarilyEmptyingSiloDuringRainPreservesPlentyForSubsequentFlood()
        public
    {
        address sopWell = BEAN_ETH_WELL;
        bytes32 epochSlot = bytes32(uint256(keccak256("pinto.silo.rootsEpoch.storage.v1")) - 1);

        // 1. Establish a non-integer roots/stalk ratio with two active depositors.
        int96 stem0;
        int96 stem1;
        {
            mintTokensToUser(farmers[0], BEAN, 10e6);
            vm.prank(farmers[0]);
            (, , stem0) = bs.deposit(BEAN, 10e6, 0);
            season.siloSunrise(0);
            season.siloSunrise(0);
            bs.mow(farmers[0], BEAN);

            season.siloSunrise(3e6);
            vm.prank(farmers[0]);
            bs.plant();

            mintTokensToUser(farmers[1], BEAN, 10e6);
            vm.prank(farmers[1]);
            (, , stem1) = bs.deposit(BEAN, 10e6, 0);
            season.siloSunrise(0);
            season.siloSunrise(0);
            bs.mow(farmers[0], BEAN);
            bs.mow(farmers[1], BEAN);
            assertGt(
                bs.totalRoots() % bs.totalStalk(),
                0,
                "expected non-integer roots/stalk ratio"
            );
        }

        // 2. Start Rain 1 and run Flood 1. Keep Rain 1 active throughout.
        setReserves(sopWell, 10_000e6, 12 ether);
        _setInstantaneousReserves(sopWell, 10_000e6, 12 ether);
        season.rainSunrise(); // starts Rain 1
        uint32 rainStart1 = bs.time().rainStart;
        season.rainSunrise(); // triggers Flood 1 during Rain 1
        assertTrue(bs.time().raining, "must still be raining");
        assertEq(bs.time().rainStart, rainStart1, "must still be Rain 1");

        uint256 flood1Plenty = bs.balanceOfPlenty(farmers[0], sopWell);
        assertGt(flood1Plenty, 0, "farmers[0] must accrue Flood 1 Plenty");

        // 3. Farmer 1 exits with a 1-wei residual orphan Root, leaving Farmer 0 as the sole active
        // Stalk holder while global `s.sys.silo.roots > farmers[0].roots`.
        {
            vm.prank(farmers[0]);
            bs.transferDeposit(farmers[0], farmers[1], BEAN, stem0, 1);
            vm.prank(farmers[1]);
            bs.withdrawDeposit(BEAN, stem1, 10e6, 0);
            vm.prank(farmers[1]);
            bs.withdrawDeposit(BEAN, stem0, 1, 0);
            assertEq(bs.balanceOfStalk(farmers[1]), 0, "farmers[1] should have 0 stalk");
            assertGt(
                bs.totalRoots(),
                bs.balanceOfRoots(farmers[0]),
                "residual orphan root must remain in totalRoots"
            );
        }

        // 4. Farmer 0 converts ALL of their BEAN deposits into BEAN_ETH_WELL LP during the same
        // Rain 1, temporarily emptying active Stalk while residual Roots trigger an epoch reset.
        {
            uint256 epochBefore = uint256(vm.load(BEANSTALK, epochSlot));
            uint256 rainRootsBefore = bs.balanceOfRainRoots(farmers[0]);
            assertGt(rainRootsBefore, 0, "farmers[0] must have Rain Roots before Convert");

            // Push well above peg so BEANS_TO_WELL_LP is valid.
            setReserves(sopWell, 10_000e6, 12 ether);
            _setInstantaneousReserves(sopWell, 10_000e6, 12 ether);

            _convertAllBeansToWellLp(farmers[0], sopWell);

            // Epoch must have advanced during the Convert, and Rain Roots + lastRain must be restored.
            assertEq(
                uint256(vm.load(BEANSTALK, epochSlot)),
                epochBefore + 1,
                "Convert emptying Silo with residual Roots must advance rootsEpoch"
            );
            assertEq(
                bs.balanceOfRainRoots(farmers[0]),
                rainRootsBefore,
                "converter Rain Roots must be restored"
            );
            assertEq(
                bs.totalRainRoots(),
                rainRootsBefore,
                "system Rain Roots must match converter Rain Roots"
            );
            assertEq(
                bs.balanceOfSop(farmers[0]).lastRain,
                rainStart1,
                "converter lastRain checkpoint must be restored to active rainStart"
            );
            assertEq(
                bs.balanceOfPlenty(farmers[0], sopWell),
                flood1Plenty,
                "Convert must not double-count Flood 1 Plenty"
            );
        }

        // 5. Trigger Flood 2 in the SAME Rain 1 and verify Farmer 0 receives full Flood 2 Plenty.
        {
            setReserves(sopWell, 10_000e6, 12 ether);
            _setInstantaneousReserves(sopWell, 10_000e6, 12 ether);
            uint256 siloWethBeforeFlood2 = IERC20(WETH).balanceOf(BEANSTALK);
            season.rainSunrise(); // triggers Flood 2 during Rain 1
            assertTrue(bs.time().raining, "must still be raining after Flood 2");
            assertEq(bs.time().rainStart, rainStart1, "Flood 2 must belong to the same Rain 1");

            uint256 flood2WethAdded = IERC20(WETH).balanceOf(BEANSTALK) - siloWethBeforeFlood2;
            assertGt(flood2WethAdded, 0, "Flood 2 must add WETH Plenty to Beanstalk");

            uint256 totalPlentyAfterFlood2 = bs.balanceOfPlenty(farmers[0], sopWell);
            assertGt(
                totalPlentyAfterFlood2,
                flood1Plenty,
                "converter must accrue Flood 2 Plenty in the same Rain"
            );
            assertApproxEqAbs(
                totalPlentyAfterFlood2 - flood1Plenty,
                flood2WethAdded,
                1,
                "sole converter must receive full Flood 2 Plenty"
            );

            // Mow to materialize Flood 2 Plenty, then claim Plenty and verify exact WETH transfer.
            uint256 wethBeforeClaim = IERC20(WETH).balanceOf(farmers[0]);
            vm.startPrank(farmers[0]);
            bs.mow(farmers[0], sopWell);
            bs.claimPlenty(sopWell, 0);
            vm.stopPrank();
            assertEq(
                IERC20(WETH).balanceOf(farmers[0]) - wethBeforeClaim,
                totalPlentyAfterFlood2,
                "claimPlenty must pay full Flood 1 + Flood 2 Plenty"
            );
        }
    }

    struct SameRainResetFixture {
        int96 stem0;
        int96 stem1;
        int96 stem2;
        uint32 rainStart1;
        uint256 farmer0Flood1Plenty;
        uint256 farmer1Flood1Plenty;
        uint256 farmer2Flood1Plenty;
        uint256 staleRainRoots1;
        uint256 staleRainRoots2;
        uint256 pprAtReset;
    }

    /**
     * @notice Regression test, stale pre-reset accounts across same-Rain Flood 2:
     * When Flood 1 happens during Rain, then the Silo empties (bumping `rootsEpoch` and snapshotting
     * `resetPlentyPerRoot` for the retired epoch) while leaving stale pre-reset orphan accounts
     * (both already-mowed and unmowed after Flood 1), and a converter restores Rain Roots so Flood 2
     * occurs in the SAME Rain, stale accounts' `balanceOfPlenty` view AND settled/claimed Plenty
     * must include ONLY Flood 1 (0 from Flood 2), while the converter receives 100% of Flood 2.
     */
    function test_staleOrphanAccountReceivesZeroFromPostResetSameRainFlood() public {
        address sopWell = BEAN_ETH_WELL;
        address farmer2 = makeAddr("farmer2");
        SameRainResetFixture memory f;

        // 1. Establish a non-integer roots/stalk ratio with 3 active depositors.
        // Keep farmers[0]'s remaining deposit very small so post-Convert `s.sys.rain.roots` is small
        // and Flood 2 advances `s.sys.sop.sops[rainStart][well]` by >> C.SOP_PRECISION per root.
        {
            mintTokensToUser(farmers[0], BEAN, 10e6);
            vm.prank(farmers[0]);
            (, , f.stem0) = bs.deposit(BEAN, 10e6, 0);
            season.siloSunrise(0);
            season.siloSunrise(0);
            bs.mow(farmers[0], BEAN);

            season.siloSunrise(3e6);
            vm.prank(farmers[0]);
            bs.plant();

            mintTokensToUser(farmers[1], BEAN, 10e6);
            vm.prank(farmers[1]);
            (, , f.stem1) = bs.deposit(BEAN, 10e6, 0);

            mintTokensToUser(farmer2, BEAN, 10e6);
            vm.prank(farmer2);
            (, , f.stem2) = bs.deposit(BEAN, 10e6, 0);

            season.siloSunrise(0);
            season.siloSunrise(0);
            bs.mow(farmers[0], BEAN);
            bs.mow(farmers[1], BEAN);
            bs.mow(farmer2, BEAN);
            assertGt(
                bs.totalRoots() % bs.totalStalk(),
                0,
                "expected non-integer roots/stalk ratio"
            );
        }

        // 2. Start Rain 1. Before Flood 1, have farmer2 exit with a stale orphan Rain Root so
        // farmer2 has `lastRain == rainStart1` and `lastSop < rainStart1` (unmowed after Flood 1).
        setReserves(sopWell, 10_000e6, 12 ether);
        _setInstantaneousReserves(sopWell, 10_000e6, 12 ether);
        season.rainSunrise(); // starts Rain 1
        f.rainStart1 = bs.time().rainStart;

        {
            vm.prank(farmers[0]);
            bs.transferDeposit(farmers[0], farmer2, BEAN, f.stem0, 1);
            vm.prank(farmer2);
            bs.withdrawDeposit(BEAN, f.stem2, 10e6, 0);
            vm.prank(farmer2);
            bs.withdrawDeposit(BEAN, f.stem0, 1, 0);
            assertEq(bs.balanceOfStalk(farmer2), 0, "farmer2 should have 0 stalk");
            f.staleRainRoots2 = bs.balanceOfRainRoots(farmer2);
            assertGt(f.staleRainRoots2, 0, "farmer2 should retain orphan rainRoots");
        }

        // 3. Trigger Flood 1 during Rain 1.
        season.rainSunrise(); // triggers Flood 1 during Rain 1
        assertTrue(bs.time().raining, "must still be raining");
        assertEq(bs.time().rainStart, f.rainStart1, "must still be Rain 1");

        f.farmer0Flood1Plenty = bs.balanceOfPlenty(farmers[0], sopWell);
        f.farmer1Flood1Plenty = bs.balanceOfPlenty(farmers[1], sopWell);
        f.farmer2Flood1Plenty = bs.balanceOfPlenty(farmer2, sopWell);
        assertGt(f.farmer1Flood1Plenty, 0, "farmers[1] must accrue Flood 1 Plenty");

        // 4. After Flood 1 (same Rain 1), farmers[1] exits with a stale orphan Rain Root, so
        // farmers[1] has `lastRain == rainStart1` and `lastSop == rainStart1` (mowed after Flood 1).
        {
            vm.prank(farmers[0]);
            bs.transferDeposit(farmers[0], farmers[1], BEAN, f.stem0, 1);
            vm.prank(farmers[1]);
            bs.withdrawDeposit(BEAN, f.stem1, 10e6, 0);
            vm.prank(farmers[1]);
            bs.withdrawDeposit(BEAN, f.stem0, 1, 0);
            assertEq(bs.balanceOfStalk(farmers[1]), 0, "farmers[1] should have 0 stalk");
            f.staleRainRoots1 = bs.balanceOfRainRoots(farmers[1]);
            assertGt(f.staleRainRoots1, 0, "farmers[1] should retain orphan rainRoots");
            assertEq(
                bs.balanceOfPlenty(farmers[1], sopWell),
                f.farmer1Flood1Plenty,
                "farmers[1] Flood 1 Plenty must remain intact after exit"
            );
        }

        // 5. Shrink farmers[0] down to 1 wei of stem0 (leaving a minimal active Stalk/Rain Roots
        // position so Flood 2 advances live `plentyPerRoot` by >> C.SOP_PRECISION per root), then
        // convert that 1 wei of BEAN to LP during the SAME Rain 1 -> temporarily empties Silo with
        // residual Roots -> advances `rootsEpoch` and snapshots `resetPlentyPerRoot[oldEpoch][sopWell]`,
        // then restores Rain Roots for farmers[0].
        {
            IMockFBeanstalk.TokenDepositId memory f0Deps = bs.getTokenDepositsForAccount(
                farmers[0],
                BEAN
            );
            for (uint256 i; i < f0Deps.depositIds.length; i++) {
                (, int96 st) = LibBytes.unpackAddressAndStem(f0Deps.depositIds[i]);
                uint256 amt = f0Deps.tokenDeposits[i].amount;
                uint256 withdrawAmt = st == f.stem0 ? amt - 1 : amt;
                if (withdrawAmt > 0) {
                    vm.prank(farmers[0]);
                    bs.withdrawDeposit(BEAN, st, withdrawAmt, 0);
                }
            }
        }
        f.pprAtReset = bs.plentyPerRoot(f.rainStart1, sopWell);
        setReserves(sopWell, 10_000e6, 12 ether);
        _setInstantaneousReserves(sopWell, 10_000e6, 12 ether);
        _convertAllBeansToWellLp(farmers[0], sopWell);

        assertEq(bs.balanceOfRainRoots(farmers[1]), 0, "stale farmers[1] rainRoots view must be 0");
        assertEq(
            bs.balanceOfSop(farmers[1]).roots,
            0,
            "stale farmers[1] balanceOfSop.roots must be 0"
        );
        assertEq(bs.balanceOfRainRoots(farmer2), 0, "stale farmer2 rainRoots view must be 0");
        assertEq(bs.balanceOfSop(farmer2).roots, 0, "stale farmer2 balanceOfSop.roots must be 0");

        // 6. Trigger a large Flood 2 in the SAME Rain 1 so live `plentyPerRoot` advances by
        // `>> C.SOP_PRECISION` per root.
        uint256 flood2WethAdded;
        {
            setReserves(sopWell, 1_000_000_000e6, 1_200_000 ether);
            _setInstantaneousReserves(sopWell, 1_000_000_000e6, 1_200_000 ether);
            uint256 siloWethBeforeFlood2 = IERC20(WETH).balanceOf(BEANSTALK);
            season.rainSunrise(); // triggers Flood 2 during Rain 1
            assertTrue(bs.time().raining, "must still be raining after Flood 2");
            assertEq(bs.time().rainStart, f.rainStart1, "Flood 2 must belong to the same Rain 1");

            flood2WethAdded = IERC20(WETH).balanceOf(BEANSTALK) - siloWethBeforeFlood2;
            assertGt(flood2WethAdded, 0, "Flood 2 must add WETH Plenty");

            // Prove Flood 2's live PPR jump is large enough that stale orphan rainRoots WOULD
            // receive nonzero Plenty from Flood 2 if live `s.sys.sop.sops[rainStart1][sopWell]`
            // were used.
            uint256 livePPR = bs.plentyPerRoot(f.rainStart1, sopWell);
            assertGt(livePPR, f.pprAtReset, "Flood 2 must advance live plentyPerRoot");
            assertGt(
                ((livePPR - f.pprAtReset) * f.staleRainRoots1) / 1e25,
                0,
                "Flood 2 PPR delta must be large enough to expose stale-account overcredit"
            );
            assertGt(
                ((livePPR - f.pprAtReset) * f.staleRainRoots2) / 1e25,
                0,
                "Flood 2 PPR delta must be large enough to expose unmowed stale-account overcredit"
            );
        }

        // 7. Assert stale accounts' views AND settled/claimed Plenty include ONLY Flood 1 (0 from Flood 2).
        assertEq(
            bs.balanceOfPlenty(farmers[1], sopWell),
            f.farmer1Flood1Plenty,
            "stale farmers[1] balanceOfPlenty must exclude Flood 2"
        );
        assertEq(
            bs.balanceOfPlenty(farmer2, sopWell),
            f.farmer2Flood1Plenty,
            "stale farmer2 balanceOfPlenty must exclude Flood 2"
        );

        // Settle via mow and verify stored balanceOfSop + claimed WETH match Flood 1 only.
        {
            uint256 weth1Before = IERC20(WETH).balanceOf(farmers[1]);
            vm.startPrank(farmers[1]);
            bs.mow(farmers[1], BEAN);
            assertEq(
                bs.balanceOfPlenty(farmers[1], sopWell),
                f.farmer1Flood1Plenty,
                "settled farmers[1] Plenty must exclude Flood 2"
            );
            bs.claimPlenty(sopWell, 0);
            vm.stopPrank();
            assertEq(
                IERC20(WETH).balanceOf(farmers[1]) - weth1Before,
                f.farmer1Flood1Plenty,
                "claimed farmers[1] WETH must equal Flood 1 only"
            );
        }
        {
            uint256 weth2Before = IERC20(WETH).balanceOf(farmer2);
            vm.startPrank(farmer2);
            bs.mow(farmer2, BEAN);
            assertEq(
                bs.balanceOfPlenty(farmer2, sopWell),
                f.farmer2Flood1Plenty,
                "settled farmer2 Plenty must exclude Flood 2"
            );
            if (f.farmer2Flood1Plenty > 0) {
                bs.claimPlenty(sopWell, 0);
            }
            vm.stopPrank();
            assertEq(
                IERC20(WETH).balanceOf(farmer2) - weth2Before,
                f.farmer2Flood1Plenty,
                "claimed farmer2 WETH must equal Flood 1 only"
            );
        }

        // 8. Converter (farmers[0]) receives 100% of Flood 2 (plus their Flood 1 Plenty).
        {
            uint256 converterTotalPlenty = bs.balanceOfPlenty(farmers[0], sopWell);
            assertApproxEqAbs(
                converterTotalPlenty - f.farmer0Flood1Plenty,
                flood2WethAdded,
                1,
                "converter must receive 100% of Flood 2 Plenty"
            );
            uint256 weth0Before = IERC20(WETH).balanceOf(farmers[0]);
            vm.startPrank(farmers[0]);
            bs.mow(farmers[0], sopWell);
            bs.claimPlenty(sopWell, 0);
            vm.stopPrank();
            assertEq(
                IERC20(WETH).balanceOf(farmers[0]) - weth0Before,
                converterTotalPlenty,
                "converter claimPlenty must pay full Flood 1 + Flood 2 Plenty"
            );
        }
    }

    function _convertAllBeansToWellLp(address account, address well) private {
        IMockFBeanstalk.TokenDepositId memory deposits = bs.getTokenDepositsForAccount(
            account,
            BEAN
        );
        int96[] memory stems = new int96[](deposits.depositIds.length);
        uint256[] memory amounts = new uint256[](deposits.depositIds.length);
        uint256 totalBeans;
        for (uint256 i; i < deposits.depositIds.length; i++) {
            (, stems[i]) = LibBytes.unpackAddressAndStem(deposits.depositIds[i]);
            amounts[i] = deposits.tokenDeposits[i].amount;
            totalBeans += amounts[i];
        }
        bytes memory convertData = abi.encode(
            LibConvertData.ConvertKind.BEANS_TO_WELL_LP,
            totalBeans,
            0,
            well
        );
        vm.prank(account);
        bs.convert(convertData, stems, amounts);
    }

    function _withdrawAllBeanDeposits(address account) private {
        IMockFBeanstalk.TokenDepositId memory deposits = bs.getTokenDepositsForAccount(
            account,
            BEAN
        );
        int96[] memory stems = new int96[](deposits.depositIds.length);
        uint256[] memory amounts = new uint256[](deposits.depositIds.length);
        for (uint256 i; i < deposits.depositIds.length; i++) {
            (, stems[i]) = LibBytes.unpackAddressAndStem(deposits.depositIds[i]);
            amounts[i] = deposits.tokenDeposits[i].amount;
        }
        vm.prank(account);
        bs.withdrawDeposits(BEAN, stems, amounts, 0);
    }

    function _setInstantaneousReserves(address well, uint256 reserve0, uint256 reserve1) private {
        Call[] memory pumps = IWell(well).pumps();
        for (uint256 i = 0; i < pumps.length; i++) {
            uint256[] memory reserves = new uint256[](2);
            reserves[0] = reserve0;
            reserves[1] = reserve1;
            MockPump(pumps[i].target).setInstantaneousReserves(well, reserves);
        }
    }

    function _findSlotWithValue(
        address target,
        uint256 expectedVal,
        bool isTotal,
        address account
    ) private returns (bytes32) {
        vm.record();
        if (isTotal) {
            bs.totalRoots();
        } else {
            bs.balanceOfRoots(account);
        }
        (bytes32[] memory reads, ) = vm.accesses(target);
        for (uint256 i = reads.length; i > 0; i--) {
            if (uint256(vm.load(target, reads[i - 1])) == expectedVal) {
                return reads[i - 1];
            }
        }
        revert("slot not found");
    }

    function test_IBeanstalkTransferDepositsSelectorMatchesDiamond() public {
        // IBeanstalk.transferDeposits must encode int96[] stems (not obsolete uint32[] seasons).
        mintTokensToUser(farmers[0], BEAN, 1000e6);
        vm.prank(farmers[0]);
        bs.deposit(BEAN, 1000e6, 0);

        int96[] memory stems = new int96[](1);
        stems[0] = bs.stemTipForToken(BEAN);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 400e6;

        vm.prank(farmers[0]);
        uint256[] memory bdvs = IBeanstalk(BEANSTALK).transferDeposits(
            farmers[0],
            farmers[1],
            BEAN,
            stems,
            amounts
        );
        assertEq(bdvs.length, 1);
        assertEq(bdvs[0], 400e6);
        (uint256 amount1, ) = bs.getDeposit(farmers[1], BEAN, stems[0]);
        assertEq(amount1, 400e6);
    }

    //////////// REGRESSION TESTS ////////////

    /// @notice safeTransferFrom enforces ERC-1155 contract acceptance checks and propagates revert reasons.
    function test_safeTransferFrom_acceptanceChecks() public {
        mintTokensToUser(farmers[0], BEAN, 1000e6);
        vm.prank(farmers[0]);
        (, , int96 stem) = bs.deposit(BEAN, 1000e6, 0);
        uint256 depositId = LibBytes.packAddressAndStem(BEAN, stem);

        MockNonERC1155Receiver nonReceiver = new MockNonERC1155Receiver();
        MockERC1155ReceiverWrongSelector wrongSelector = new MockERC1155ReceiverWrongSelector();
        MockERC1155ReceiverCustomRevert customRevert = new MockERC1155ReceiverCustomRevert();
        MockERC1155ReceiverAccept acceptingReceiver = new MockERC1155ReceiverAccept();
        MockReentrantERC1155Receiver reentrantReceiver = new MockReentrantERC1155Receiver(
            BEANSTALK,
            BEAN,
            stem
        );

        // Diamond explicitly rejects ERC-1155 deposits in TokenFacet.onERC1155Received
        vm.prank(farmers[0]);
        vm.expectRevert("Silo: ERC1155 deposits are not accepted yet.");
        bs.safeTransferFrom(farmers[0], BEANSTALK, depositId, 100e6, hex"1234");

        // Contract without ERC1155Receiver reverts with standard message
        vm.prank(farmers[0]);
        vm.expectRevert("ERC1155: transfer to non-ERC1155Receiver implementer");
        bs.safeTransferFrom(farmers[0], address(nonReceiver), depositId, 100e6, "");

        // Contract returning wrong selector reverts
        vm.prank(farmers[0]);
        vm.expectRevert("ERC1155: ERC1155Receiver rejected tokens");
        bs.safeTransferFrom(farmers[0], address(wrongSelector), depositId, 100e6, "");

        // Custom revert reason is propagated verbatim
        vm.prank(farmers[0]);
        vm.expectRevert(
            abi.encodeWithSelector(MockERC1155ReceiverCustomRevert.CustomReject.selector, 42)
        );
        bs.safeTransferFrom(farmers[0], address(customRevert), depositId, 100e6, "");

        // Reentrancy guard prevents reentering SiloFacet from receiver hook
        vm.prank(farmers[0]);
        vm.expectRevert();
        bs.safeTransferFrom(farmers[0], address(reentrantReceiver), depositId, 100e6, "");

        // Approved operator transferring to accepting receiver forwards operator, sender, id, value, data
        vm.prank(farmers[0]);
        bs.setApprovalForAll(farmers[1], true);

        bytes memory payload = abi.encode("pinto", uint256(777));
        vm.prank(farmers[1]);
        bs.safeTransferFrom(farmers[0], address(acceptingReceiver), depositId, 400e6, payload);

        assertEq(acceptingReceiver.singleCalls(), 1);
        assertEq(acceptingReceiver.batchCalls(), 0);
        assertEq(acceptingReceiver.lastOperator(), farmers[1]);
        assertEq(acceptingReceiver.lastFrom(), farmers[0]);
        assertEq(acceptingReceiver.lastId(), depositId);
        assertEq(acceptingReceiver.lastValue(), 400e6);
        assertEq(acceptingReceiver.lastData(), payload);

        (uint256 recvAmount, ) = bs.getDeposit(address(acceptingReceiver), BEAN, stem);
        assertEq(recvAmount, 400e6);
        (uint256 senderAmount, ) = bs.getDeposit(farmers[0], BEAN, stem);
        assertEq(senderAmount, 600e6);
    }

    /// @notice safeBatchTransferFrom invokes onERC1155BatchReceived once and enforces acceptance.
    function test_safeBatchTransferFrom_acceptanceChecks() public {
        mintTokensToUser(farmers[0], BEAN, 1000e6);
        vm.prank(farmers[0]);
        (, , int96 stem1) = bs.deposit(BEAN, 400e6, 0);
        bs.siloSunrise(0);
        vm.prank(farmers[0]);
        (, , int96 stem2) = bs.deposit(BEAN, 600e6, 0);

        uint256[] memory depositIds = new uint256[](2);
        depositIds[0] = LibBytes.packAddressAndStem(BEAN, stem1);
        depositIds[1] = LibBytes.packAddressAndStem(BEAN, stem2);

        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 200e6;
        amounts[1] = 300e6;

        // Rejecting contract recipients
        {
            MockNonERC1155Receiver nonReceiver = new MockNonERC1155Receiver();
            MockERC1155ReceiverWrongSelector wrongSelector = new MockERC1155ReceiverWrongSelector();
            MockERC1155ReceiverCustomRevert customRevert = new MockERC1155ReceiverCustomRevert();

            // Diamond rejects batch transfer
            vm.prank(farmers[0]);
            vm.expectRevert("Silo: ERC1155 deposits are not accepted yet.");
            bs.safeBatchTransferFrom(farmers[0], BEANSTALK, depositIds, amounts, hex"abcd");

            // Non-receiver reverts
            vm.prank(farmers[0]);
            vm.expectRevert("ERC1155: transfer to non-ERC1155Receiver implementer");
            bs.safeBatchTransferFrom(farmers[0], address(nonReceiver), depositIds, amounts, "");

            // Wrong selector reverts
            vm.prank(farmers[0]);
            vm.expectRevert("ERC1155: ERC1155Receiver rejected tokens");
            bs.safeBatchTransferFrom(farmers[0], address(wrongSelector), depositIds, amounts, "");

            // Custom revert propagated
            vm.prank(farmers[0]);
            vm.expectRevert(
                abi.encodeWithSelector(MockERC1155ReceiverCustomRevert.CustomReject.selector, 99)
            );
            bs.safeBatchTransferFrom(farmers[0], address(customRevert), depositIds, amounts, "");
        }

        // Accepting receiver gets exactly one batch callback with full arrays & data
        bytes memory payload = hex"cafebabe";
        {
            MockERC1155ReceiverAccept acceptingReceiver = new MockERC1155ReceiverAccept();
            vm.prank(farmers[0]);
            bs.safeBatchTransferFrom(
                farmers[0],
                address(acceptingReceiver),
                depositIds,
                amounts,
                payload
            );

            assertEq(acceptingReceiver.batchCalls(), 1);
            assertEq(acceptingReceiver.singleCalls(), 0);
            assertEq(acceptingReceiver.lastOperator(), farmers[0]);
            assertEq(acceptingReceiver.lastFrom(), farmers[0]);
            assertEq(acceptingReceiver.lastData(), payload);
            uint256[] memory gotIds = acceptingReceiver.getLastIds();
            uint256[] memory gotVals = acceptingReceiver.getLastValues();
            assertEq(gotIds.length, 2);
            assertEq(gotIds[0], depositIds[0]);
            assertEq(gotIds[1], depositIds[1]);
            assertEq(gotVals[0], amounts[0]);
            assertEq(gotVals[1], amounts[1]);

            (uint256 r1, ) = bs.getDeposit(address(acceptingReceiver), BEAN, stem1);
            (uint256 r2, ) = bs.getDeposit(address(acceptingReceiver), BEAN, stem2);
            assertEq(r1, 200e6);
            assertEq(r2, 300e6);
        }

        // EOA batch transfer succeeds without callback
        vm.prank(farmers[0]);
        bs.safeBatchTransferFrom(farmers[0], farmers[1], depositIds, amounts, payload);
        (uint256 eoa1, ) = bs.getDeposit(farmers[1], BEAN, stem1);
        (uint256 eoa2, ) = bs.getDeposit(farmers[1], BEAN, stem2);
        assertEq(eoa1, 200e6);
        assertEq(eoa2, 300e6);
    }

    /// @notice Empty safeBatchTransferFrom reverts before invoking receiver hook, even for unauthorized callers.
    function test_safeBatchTransferFrom_emptyBatchRevertsBeforeReceiverHook() public {
        MockERC1155ReceiverAccept receiver = new MockERC1155ReceiverAccept();
        uint256[] memory emptyIds = new uint256[](0);
        uint256[] memory emptyAmounts = new uint256[](0);

        // Unauthorized third party cannot reach onERC1155BatchReceived with an empty batch
        vm.prank(farmers[1]);
        vm.expectRevert("Silo: amounts array is empty");
        bs.safeBatchTransferFrom(farmers[0], address(receiver), emptyIds, emptyAmounts, hex"dead");
        assertEq(receiver.batchCalls(), 0, "receiver hook must not be called for empty batch");

        // Owner empty batch also reverts before receiver hook
        vm.prank(farmers[0]);
        vm.expectRevert("Silo: amounts array is empty");
        bs.safeBatchTransferFrom(farmers[0], address(receiver), emptyIds, emptyAmounts, "");
        assertEq(
            receiver.batchCalls(),
            0,
            "receiver hook must not be called for owner empty batch"
        );
    }

    /// @notice Partial withdrawals and transfers of zero-BDV crates succeed instead of underflowing.
    function test_zeroBdvCrate_partialWithdrawAndTransfer() public {
        // Give farmers[0] LP tokens for BEAN_ETH_WELL
        uint256 lpOut = addLiquidityToWell(farmers[0], BEAN_ETH_WELL, 1000e6, 1 ether);
        vm.prank(farmers[0]);
        IERC20(BEAN_ETH_WELL).approve(BEANSTALK, type(uint256).max);

        // Compute a dust raw LP amount that resolves to bdv == 1 with > 1_000 raw token units
        uint256 lpBdv = bs.bdv(BEAN_ETH_WELL, lpOut);
        uint256 lpDeposit = (lpOut / lpBdv) + 1;
        assertGt(lpDeposit, 1_000, "expected > 1_000 raw LP per 1 BDV");

        vm.prank(farmers[0]);
        (, uint256 initialBdv, int96 stem) = bs.deposit(BEAN_ETH_WELL, lpDeposit, 0);
        assertEq(initialBdv, 1, "expected 1 raw BDV for dust LP deposit");

        // Advance past germination so deposit is active (non-germinating)
        bs.siloSunrise(0);
        bs.siloSunrise(0);
        bs.siloSunrise(0);

        // Withdraw all but 1_000 raw LP: upward BDV rounding consumes all 1 BDV, leaving 1_000 tokens with 0 BDV
        vm.prank(farmers[0]);
        bs.withdrawDeposit(BEAN_ETH_WELL, stem, lpDeposit - 1_000, 0);

        (uint256 remAmount, uint256 remBdv) = bs.getDeposit(farmers[0], BEAN_ETH_WELL, stem);
        assertEq(remAmount, 1_000);
        assertEq(remBdv, 0);

        // Partial single withdrawal of zero-BDV crate succeeds
        vm.prank(farmers[0]);
        bs.withdrawDeposit(BEAN_ETH_WELL, stem, 200, 0);
        (remAmount, remBdv) = bs.getDeposit(farmers[0], BEAN_ETH_WELL, stem);
        assertEq(remAmount, 800);
        assertEq(remBdv, 0);

        // Partial batch withdrawal of zero-BDV crate succeeds
        int96[] memory stems = new int96[](1);
        stems[0] = stem;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 200;
        vm.prank(farmers[0]);
        bs.withdrawDeposits(BEAN_ETH_WELL, stems, amounts, 0);
        (remAmount, remBdv) = bs.getDeposit(farmers[0], BEAN_ETH_WELL, stem);
        assertEq(remAmount, 600);
        assertEq(remBdv, 0);

        // Partial single transfer of zero-BDV crate (sender has 0 Stalk) succeeds
        vm.prank(farmers[0]);
        uint256 transferredBdv = bs.transferDeposit(
            farmers[0],
            farmers[1],
            BEAN_ETH_WELL,
            stem,
            200
        );
        assertEq(transferredBdv, 0);
        (remAmount, remBdv) = bs.getDeposit(farmers[0], BEAN_ETH_WELL, stem);
        assertEq(remAmount, 400);
        assertEq(remBdv, 0);
        (uint256 recvAmount, uint256 recvBdv) = bs.getDeposit(farmers[1], BEAN_ETH_WELL, stem);
        assertEq(recvAmount, 200);
        assertEq(recvBdv, 0);

        // Give farmers[0] another active deposit with Stalk, then verify BOTH single and batch
        // transfers of the zero-BDV crate succeed while keeping Roots balances unchanged.
        mintTokensToUser(farmers[0], BEAN, 100e6);
        vm.prank(farmers[0]);
        bs.deposit(BEAN, 100e6, 0);
        bs.siloSunrise(0);
        bs.siloSunrise(0);

        uint256 senderRootsBefore = bs.balanceOfRoots(farmers[0]);
        uint256 recvRootsBefore = bs.balanceOfRoots(farmers[1]);
        assertGt(senderRootsBefore, 0, "sender should have unrelated active Stalk/Roots");

        // Single transfer of mature zero-BDV crate with unrelated Stalk present
        vm.prank(farmers[0]);
        uint256 singleBdvWithStalk = bs.transferDeposit(
            farmers[0],
            farmers[1],
            BEAN_ETH_WELL,
            stem,
            100
        );
        assertEq(singleBdvWithStalk, 0);
        (remAmount, remBdv) = bs.getDeposit(farmers[0], BEAN_ETH_WELL, stem);
        assertEq(remAmount, 300);
        assertEq(remBdv, 0);
        (recvAmount, recvBdv) = bs.getDeposit(farmers[1], BEAN_ETH_WELL, stem);
        assertEq(recvAmount, 300);
        assertEq(recvBdv, 0);
        assertEq(bs.balanceOfRoots(farmers[0]), senderRootsBefore, "sender roots unchanged");
        assertEq(bs.balanceOfRoots(farmers[1]), recvRootsBefore, "recipient roots unchanged");

        amounts[0] = 100;
        vm.prank(farmers[0]);
        uint256[] memory bdvs = bs.transferDeposits(
            farmers[0],
            farmers[1],
            BEAN_ETH_WELL,
            stems,
            amounts
        );
        assertEq(bdvs[0], 0);
        (remAmount, remBdv) = bs.getDeposit(farmers[0], BEAN_ETH_WELL, stem);
        assertEq(remAmount, 200);
        assertEq(remBdv, 0);
        (recvAmount, recvBdv) = bs.getDeposit(farmers[1], BEAN_ETH_WELL, stem);
        assertEq(recvAmount, 400);
        assertEq(recvBdv, 0);
        assertEq(bs.balanceOfRoots(farmers[0]), senderRootsBefore, "sender roots still unchanged");
        assertEq(bs.balanceOfRoots(farmers[1]), recvRootsBefore, "recipient roots still unchanged");
    }

    /// @notice Unapproved third party cannot execute 0-amount transfers to spoof TransferSingle or onERC1155Received.
    function test_transferDeposit_rejectsZeroAmountSpoofing() public {
        address victim = farmers[0];
        address attacker = farmers[1];

        mintTokensToUser(victim, BEAN, 1000e6);
        vm.prank(victim);
        (, , int96 stem) = bs.deposit(BEAN, 1000e6, 0);
        bs.siloSunrise(0);
        bs.siloSunrise(0);

        uint256 depositId = LibBytes.packAddressAndStem(BEAN, stem);
        uint256[] memory depositIds = new uint256[](1);
        depositIds[0] = depositId;
        uint256[] memory zeroAmounts = new uint256[](1);
        zeroAmounts[0] = 0;

        MockERC1155ReceiverAccept receiver = new MockERC1155ReceiverAccept();

        // Confirm attacker has zero allowance from victim.
        assertEq(bs.depositAllowance(victim, attacker, BEAN), 0);

        vm.startPrank(attacker);
        vm.expectRevert("Silo: amount is 0");
        bs.transferDeposit(victim, attacker, BEAN, stem, 0);

        vm.expectRevert("Silo: amount is 0");
        bs.safeTransferFrom(victim, attacker, depositId, 0, "");

        vm.expectRevert("Silo: amount is 0");
        bs.safeTransferFrom(victim, address(receiver), depositId, 0, "spoof");

        vm.expectRevert("Silo: amount is 0");
        bs.safeBatchTransferFrom(victim, address(receiver), depositIds, zeroAmounts, "spoof");
        vm.stopPrank();

        assertEq(receiver.singleCalls(), 0, "onERC1155Received must not be spoofed");
        assertEq(receiver.batchCalls(), 0, "onERC1155BatchReceived must not be spoofed");
    }

    /// @notice mowAll and mowAllMultipleAccounts mow dewhitelisted deposits with positive BDV while skipping retired tokens with zero BDV.
    function test_mowAll_dewhitelistedDeposits() public {
        uint256 lp0 = addLiquidityToWell(farmers[0], BEAN_WSTETH_WELL, 1000e6, 1 ether);
        uint256 lp1 = addLiquidityToWell(farmers[1], BEAN_WSTETH_WELL, 1000e6, 1 ether);
        address noDepositUser = users[3];

        vm.startPrank(farmers[0]);
        IERC20(BEAN_WSTETH_WELL).approve(BEANSTALK, type(uint256).max);
        bs.deposit(BEAN_WSTETH_WELL, lp0, 0);
        vm.stopPrank();
        vm.startPrank(farmers[1]);
        IERC20(BEAN_WSTETH_WELL).approve(BEANSTALK, type(uint256).max);
        bs.deposit(BEAN_WSTETH_WELL, lp1, 0);
        vm.stopPrank();

        // Advance seasons so deposits germinate and accumulate unmown Grown Stalk
        bs.siloSunrise(0);
        bs.siloSunrise(0);
        bs.siloSunrise(0);

        // Dewhitelist BEAN_WSTETH_WELL while deposits remain
        vm.prank(BEANSTALK);
        bs.dewhitelistToken(BEAN_WSTETH_WELL);

        // Advance additional seasons (dewhitelisted token still grows at 1 per season)
        bs.siloSunrise(0);
        bs.siloSunrise(0);

        uint256 grown0Before = bs.balanceOfGrownStalk(farmers[0], BEAN_WSTETH_WELL);
        uint256 grown1Before = bs.balanceOfGrownStalk(farmers[1], BEAN_WSTETH_WELL);
        assertGt(grown0Before, 0, "farmer0 should have unmown grown stalk on dewhitelisted token");
        assertGt(grown1Before, 0, "farmer1 should have unmown grown stalk on dewhitelisted token");

        uint256 stalk0Before = bs.balanceOfStalk(farmers[0]);
        bs.mowAll(farmers[0]);
        assertEq(
            bs.balanceOfGrownStalk(farmers[0], BEAN_WSTETH_WELL),
            0,
            "mowAll must mow dewhitelisted token with positive BDV"
        );
        assertEq(
            bs.balanceOfStalk(farmers[0]),
            stalk0Before + grown0Before,
            "farmer0 stalk should increase by grown stalk"
        );

        // Account with 0 BDV in dewhitelisted token: mowAll should NOT touch its mowStatus.lastStem for the retired token
        address[] memory checkTokens = new address[](2);
        checkTokens[0] = BEAN;
        checkTokens[1] = BEAN_WSTETH_WELL;

        bs.mowAll(noDepositUser);
        IMockFBeanstalk.MowStatus[] memory statusesAfter = bs.getMowStatus(
            noDepositUser,
            checkTokens
        );
        assertEq(
            statusesAfter[0].lastStem,
            bs.stemTipForToken(BEAN),
            "whitelisted token should be mowed"
        );
        assertEq(statusesAfter[1].lastStem, 0, "dewhitelisted token with 0 BDV should be skipped");

        // mowAllMultipleAccounts also mows dewhitelisted deposits with positive BDV
        uint256 stalk1Before = bs.balanceOfStalk(farmers[1]);
        address[] memory accounts = new address[](2);
        accounts[0] = farmers[1];
        accounts[1] = noDepositUser;
        ClaimFacet(BEANSTALK).mowAllMultipleAccounts(accounts);

        assertEq(
            bs.balanceOfGrownStalk(farmers[1], BEAN_WSTETH_WELL),
            0,
            "mowAllMultipleAccounts must mow dewhitelisted token with positive BDV"
        );
        assertEq(bs.balanceOfStalk(farmers[1]), stalk1Before + grown1Before);

        // Edge case: all tokens dewhitelisted and account has 0 BDV -> lastUpdate still advances
        address[] memory remainingWhitelisted = bs.getWhitelistedTokens();
        for (uint256 i; i < remainingWhitelisted.length; ++i) {
            vm.prank(BEANSTALK);
            bs.dewhitelistToken(remainingWhitelisted[i]);
        }
        bs.siloSunrise(0);
        uint32 currentSeason = bs.season();
        assertLt(bs.lastUpdate(noDepositUser), currentSeason);

        bs.mowAll(noDepositUser);
        assertEq(
            bs.lastUpdate(noDepositUser),
            currentSeason,
            "mowAll fallback should still update lastUpdate when all tokens are dewhitelisted"
        );
    }

    /// @notice Native transferDeposit and transferDeposits reject zero recipient; ERC-1155 preserves its revert string.
    function test_transferDeposit_rejectsZeroRecipient() public {
        mintTokensToUser(farmers[0], BEAN, 1000e6);
        vm.prank(farmers[0]);
        (, , int96 stem) = bs.deposit(BEAN, 1000e6, 0);

        int96[] memory stems = new int96[](1);
        stems[0] = stem;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 100e6;
        uint256 depositId = LibBytes.packAddressAndStem(BEAN, stem);
        uint256[] memory depositIds = new uint256[](1);
        depositIds[0] = depositId;

        vm.prank(farmers[0]);
        vm.expectRevert("Silo: transfer to the zero address");
        bs.transferDeposit(farmers[0], address(0), BEAN, stem, 100e6);

        vm.prank(farmers[0]);
        vm.expectRevert("Silo: transfer to the zero address");
        bs.transferDeposits(farmers[0], address(0), BEAN, stems, amounts);

        // ERC-1155 entrypoints preserve their existing revert string
        vm.prank(farmers[0]);
        vm.expectRevert("ERC1155: transfer to the zero address");
        bs.safeTransferFrom(farmers[0], address(0), depositId, 100e6, "");

        vm.prank(farmers[0]);
        vm.expectRevert("ERC1155: transfer to the zero address");
        bs.safeBatchTransferFrom(farmers[0], address(0), depositIds, amounts, "");
    }

    // silo list helpers //
    function verifyDepositIdLengths(
        uint256[] memory depositIds,
        IMockFBeanstalk.TokenDepositId memory deposit,
        address token,
        uint256 length
    ) internal pure {
        assertEq(depositIds.length, length);
        assertEq(depositIds.length, deposit.depositIds.length);
        assertEq(depositIds.length, deposit.tokenDeposits.length);
        assertEq(deposit.token, token);
    }

    function stalkEarnedPerSeason(address token) internal view returns (uint40) {
        return (bs.tokenSettings(token)).stalkEarnedPerSeason;
    }
}
