// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {TestHelper, IMockFBeanstalk} from "test/foundry/utils/TestHelper.sol";
import {MockFieldFacet} from "contracts/mocks/mockFacets/MockFieldFacet.sol";
import {C} from "contracts/C.sol";
import {LibTransfer} from "contracts/libraries/Token/LibTransfer.sol";

contract ListingTest is TestHelper {
    // test accounts
    address[] farmers;

    MockFieldFacet field = MockFieldFacet(BEANSTALK);
    uint256 fieldId;

    // Events
    event PodListingCreated(
        address indexed lister,
        uint256 fieldId,
        uint256 index,
        uint256 start,
        uint256 podAmount,
        uint24 pricePerPod,
        uint256 maxHarvestableIndex,
        uint256 minFillAmount,
        uint8 mode
    );

    event PodListingCancelled(address indexed lister, uint256 fieldId, uint256 index);

    event PodListingFilled(
        address indexed filler,
        address indexed lister,
        uint256 fieldId,
        uint256 index,
        uint256 start,
        uint256 podAmount,
        uint256 costInBeans
    );

    event PodOrderCreated(
        address indexed orderer,
        bytes32 id,
        uint256 beanAmount,
        uint256 fieldId,
        uint24 pricePerPod,
        uint256 maxPlaceInLine,
        uint256 minFillAmount
    );

    event PodOrderCancelled(address indexed orderer, bytes32 id);

    event PodOrderFilled(
        address indexed filler,
        address indexed orderer,
        bytes32 id,
        uint256 fieldId,
        uint256 index,
        uint256 start,
        uint256 podAmount,
        uint256 costInBeans
    );

    function setUp() public {
        initializeBeanstalkTestState(true, false);

        season.siloSunrise(0);

        // initalize farmers from farmers (farmer0 == diamond deployer)
        farmers.push(users[1]);
        farmers.push(users[2]);

        // max approve.
        maxApproveBeanstalk(farmers);

        mintTokensToUsers(farmers, BEAN, MAX_DEPOSIT_BOUND);

        field.incrementTotalSoilE(1000e18);

        // mine 300 blocks
        vm.roll(300);

        //set temp
        bs.setYieldE(0);

        console.log("bs.activeField(): ", bs.activeField());

        // sow 1000
        vm.startPrank(users[1]);
        uint256 pods = bs.sow(1000e6, 0, 0);
        console.log("Pods: ", pods);
        vm.stopPrank();

        vm.startPrank(users[2]);
        bs.sow(1000e6, 0, 0);
        vm.stopPrank();

        fieldId = bs.activeField();
    }

    function testCreatePodListing_InvalidMinFillAmount() public {
        IMockFBeanstalk.PodListing memory podListing = IMockFBeanstalk.PodListing({
            lister: users[1],
            fieldId: fieldId,
            index: 0,
            start: 0,
            podAmount: 50000000,
            pricePerPod: 1000000,
            maxHarvestableIndex: type(uint256).max,
            minFillAmount: 60000000,
            mode: 0
        });

        vm.expectRevert("Marketplace: minFillAmount must be <= podAmount.");
        vm.prank(users[1]);
        bs.createPodListing(podListing);
    }

    function testCreatePodListing_ValidMinFillAmount() public {
        IMockFBeanstalk.PodListing memory podListing = IMockFBeanstalk.PodListing({
            lister: users[1],
            fieldId: fieldId,
            index: 0,
            start: 0,
            podAmount: 50000000,
            pricePerPod: 1000000,
            maxHarvestableIndex: type(uint256).max,
            minFillAmount: 30000000,
            mode: 0
        });
        vm.prank(users[1]);
        bs.createPodListing(podListing);
    }

    function testMultiFlow_MultipleListings() public {
        // Sow 2 additional plots to have 3 total plots
        vm.startPrank(users[1]);
        bs.sow(100e6, 0, 0);
        bs.sow(100e6, 0, 0);

        // Get all plot indices
        uint256[] memory plotIndexes = field.getPlotIndexesFromAccount(users[1], fieldId);
        require(plotIndexes.length >= 3, "Not enough plots");

        // Create 3 listings on different plot indices
        IMockFBeanstalk.PodListing[] memory listings = new IMockFBeanstalk.PodListing[](3);
        for (uint256 i = 0; i < listings.length; i++) {
            listings[i] = IMockFBeanstalk.PodListing({
                lister: users[1],
                fieldId: fieldId,
                index: plotIndexes[i],
                start: 0,
                podAmount: 50000000,
                pricePerPod: 1000000,
                maxHarvestableIndex: type(uint256).max,
                minFillAmount: 10000000,
                mode: 0
            });
        }

        // Expect PodListingCreated events
        for (uint256 i = 0; i < listings.length; i++) {
            vm.expectEmit(true, true, true, true);
            emit PodListingCreated(
                listings[i].lister,
                listings[i].fieldId,
                listings[i].index,
                listings[i].start,
                listings[i].podAmount,
                listings[i].pricePerPod,
                listings[i].maxHarvestableIndex,
                listings[i].minFillAmount,
                uint8(listings[i].mode)
            );
        }

        bs.batchCreatePodListing(listings);
        vm.stopPrank();

        // Verify all created
        for (uint256 i = 0; i < listings.length; i++) {
            assertNotEq(bs.getPodListing(fieldId, plotIndexes[i]), bytes32(0));
        }

        // Cancel all 3 using different indices
        IMockFBeanstalk.CancelPodListingParams[]
            memory params = new IMockFBeanstalk.CancelPodListingParams[](3);
        for (uint256 i = 0; i < params.length; i++) {
            params[i] = IMockFBeanstalk.CancelPodListingParams({
                fieldId: fieldId,
                index: plotIndexes[i]
            });
        }

        // Expect PodListingCancelled events
        for (uint256 i = 0; i < params.length; i++) {
            vm.expectEmit(true, true, true, true);
            emit PodListingCancelled(users[1], fieldId, plotIndexes[i]);
        }

        vm.startPrank(users[1]);
        bs.batchCancelPodListing(params);
        vm.stopPrank();

        // Verify all cancelled
        for (uint256 i = 0; i < params.length; i++) {
            assertEq(bs.getPodListing(fieldId, plotIndexes[i]), bytes32(0));
        }
    }

    function testBatchCreatePodOrder_RequiresFullFunding() public {
        IMockFBeanstalk.CreatePodOrderParams[]
            memory params = new IMockFBeanstalk.CreatePodOrderParams[](2);
        for (uint256 i = 0; i < params.length; i++) {
            params[i] = IMockFBeanstalk.CreatePodOrderParams({
                order: IMockFBeanstalk.PodOrder({
                    orderer: users[2],
                    fieldId: fieldId,
                    pricePerPod: uint24(1000000 - (i * 50000)),
                    maxPlaceInLine: type(uint256).max,
                    minFillAmount: 50e6
                }),
                beanAmount: 60e6
            });
        }

        vm.startPrank(users[2]);
        bs.transferToken(
            BEAN,
            users[2],
            100e6,
            uint8(LibTransfer.From.EXTERNAL),
            uint8(LibTransfer.To.INTERNAL)
        );
        vm.expectRevert("Marketplace: Insufficient batch order funding.");
        bs.batchCreatePodOrder(params, uint8(LibTransfer.From.INTERNAL_TOLERANT));
        assertEq(bs.getInternalBalance(users[2], BEAN), 100e6);

        bs.transferToken(
            BEAN,
            users[2],
            20e6,
            uint8(LibTransfer.From.EXTERNAL),
            uint8(LibTransfer.To.INTERNAL)
        );
        bytes32[] memory ids = bs.batchCreatePodOrder(
            params,
            uint8(LibTransfer.From.INTERNAL_TOLERANT)
        );
        vm.stopPrank();

        assertEq(ids.length, 2);
        assertEq(bs.getPodOrder(ids[0]), 60e6);
        assertEq(bs.getPodOrder(ids[1]), 60e6);
        assertEq(bs.getInternalBalance(users[2], BEAN), 0);
    }

    function testMultiFlow_MultipleOrders() public {
        // Create 3 orders
        IMockFBeanstalk.CreatePodOrderParams[]
            memory params = new IMockFBeanstalk.CreatePodOrderParams[](3);
        for (uint256 i = 0; i < params.length; i++) {
            params[i] = IMockFBeanstalk.CreatePodOrderParams({
                order: IMockFBeanstalk.PodOrder({
                    orderer: users[2],
                    fieldId: fieldId,
                    pricePerPod: uint24(1000000 - (i * 50000)),
                    maxPlaceInLine: type(uint256).max,
                    minFillAmount: 50e6
                }),
                beanAmount: 500e6
            });
        }

        // Expect PodOrderCreated events
        for (uint256 i = 0; i < params.length; i++) {
            bytes32 id = keccak256(
                abi.encodePacked(
                    params[i].order.orderer,
                    params[i].order.fieldId,
                    params[i].order.pricePerPod,
                    params[i].order.maxPlaceInLine,
                    params[i].order.minFillAmount
                )
            );
            vm.expectEmit(true, true, true, true);
            emit PodOrderCreated(
                params[i].order.orderer,
                id,
                params[i].beanAmount,
                params[i].order.fieldId,
                params[i].order.pricePerPod,
                params[i].order.maxPlaceInLine,
                params[i].order.minFillAmount
            );
        }

        vm.startPrank(users[2]);
        bytes32[] memory ids = bs.batchCreatePodOrder(params, 0);

        // Verify all created
        assertEq(ids.length, 3);
        for (uint256 i = 0; i < ids.length; i++) {
            assertGt(bs.getPodOrder(ids[i]), 0);
        }

        // Cancel all 3
        IMockFBeanstalk.PodOrder[] memory orders = new IMockFBeanstalk.PodOrder[](3);
        for (uint256 i = 0; i < orders.length; i++) {
            orders[i] = params[i].order;
        }

        // Expect PodOrderCancelled events
        for (uint256 i = 0; i < orders.length; i++) {
            vm.expectEmit(true, true, true, true);
            emit PodOrderCancelled(params[i].order.orderer, ids[i]);
        }

        bs.batchCancelPodOrder(orders, 0);
        vm.stopPrank();

        // Verify all cancelled
        for (uint256 i = 0; i < ids.length; i++) {
            assertEq(bs.getPodOrder(ids[i]), 0);
        }
    }

    function testMultiFlow_CreateAndFillMultipleListings() public {
        // Sow 2 additional plots to have 3 total plots
        vm.startPrank(users[1]);
        bs.sow(100e6, 0, 0);
        bs.sow(100e6, 0, 0);

        // Get all plot indices
        uint256[] memory plotIndexes = field.getPlotIndexesFromAccount(users[1], fieldId);
        require(plotIndexes.length >= 3, "Not enough plots");

        uint256[] memory plotSizes = new uint256[](3);
        plotSizes[0] = 1000000000;
        plotSizes[1] = 100000000;
        plotSizes[2] = 100000000;

        // Create 3 listings on different plot indices
        IMockFBeanstalk.PodListing[] memory listings = new IMockFBeanstalk.PodListing[](3);
        for (uint256 i = 0; i < listings.length; i++) {
            listings[i] = IMockFBeanstalk.PodListing({
                lister: users[1],
                fieldId: fieldId,
                index: plotIndexes[i],
                start: 0,
                podAmount: plotSizes[i],
                pricePerPod: 1000000,
                maxHarvestableIndex: type(uint256).max,
                minFillAmount: 10e6,
                mode: 0
            });
        }

        // Expect PodListingCreated events
        for (uint256 i = 0; i < listings.length; i++) {
            vm.expectEmit(true, true, true, true);
            emit PodListingCreated(
                listings[i].lister,
                listings[i].fieldId,
                listings[i].index,
                listings[i].start,
                listings[i].podAmount,
                listings[i].pricePerPod,
                listings[i].maxHarvestableIndex,
                listings[i].minFillAmount,
                uint8(listings[i].mode)
            );
        }

        bs.batchCreatePodListing(listings);
        vm.stopPrank();

        // Verify all created
        for (uint256 i = 0; i < listings.length; i++) {
            assertNotEq(bs.getPodListing(fieldId, plotIndexes[i]), bytes32(0));
        }

        // Fill all 3 listings using batchFillPodListing
        IMockFBeanstalk.FillPodListingParams[]
            memory fillParams = new IMockFBeanstalk.FillPodListingParams[](3);
        for (uint256 i = 0; i < fillParams.length; i++) {
            fillParams[i] = IMockFBeanstalk.FillPodListingParams({
                listing: listings[i],
                beanAmount: plotSizes[i]
            });
        }

        // Expect PodListingFilled events
        for (uint256 i = 0; i < fillParams.length; i++) {
            vm.expectEmit(true, true, true, true);
            emit PodListingFilled(
                users[2],
                listings[i].lister,
                listings[i].fieldId,
                listings[i].index,
                listings[i].start,
                plotSizes[i],
                plotSizes[i]
            );
        }

        vm.startPrank(users[2]);
        bs.batchFillPodListing(fillParams, 0);
        vm.stopPrank();

        // Verify all filled (listings cleared after full fill)
        for (uint256 i = 0; i < fillParams.length; i++) {
            assertEq(bs.getPodListing(fieldId, plotIndexes[i]), bytes32(0));
        }
    }

    function testMultiFlow_CreateAndFillMultipleOrders() public {
        // Sow 2 additional plots to have 3 total plots
        vm.startPrank(users[1]);
        bs.sow(150e6, 0, 0);
        bs.sow(150e6, 0, 0);
        vm.stopPrank();

        // Get all plot indices
        uint256[] memory plotIndexes = field.getPlotIndexesFromAccount(users[1], fieldId);
        require(plotIndexes.length >= 3, "Not enough plots");

        // Create 3 orders using batchCreatePodOrder
        IMockFBeanstalk.CreatePodOrderParams[]
            memory orderParams = new IMockFBeanstalk.CreatePodOrderParams[](3);
        for (uint256 i = 0; i < orderParams.length; i++) {
            orderParams[i] = IMockFBeanstalk.CreatePodOrderParams({
                order: IMockFBeanstalk.PodOrder({
                    orderer: users[2],
                    fieldId: fieldId,
                    pricePerPod: uint24(1000000 - (i * 1000)),
                    maxPlaceInLine: type(uint256).max,
                    minFillAmount: 50e6
                }),
                beanAmount: 100e6
            });
        }

        // Expect PodOrderCreated events
        for (uint256 i = 0; i < orderParams.length; i++) {
            bytes32 id = keccak256(
                abi.encodePacked(
                    orderParams[i].order.orderer,
                    orderParams[i].order.fieldId,
                    orderParams[i].order.pricePerPod,
                    orderParams[i].order.maxPlaceInLine,
                    orderParams[i].order.minFillAmount
                )
            );
            vm.expectEmit(true, true, true, true);
            emit PodOrderCreated(
                orderParams[i].order.orderer,
                id,
                orderParams[i].beanAmount,
                orderParams[i].order.fieldId,
                orderParams[i].order.pricePerPod,
                orderParams[i].order.maxPlaceInLine,
                orderParams[i].order.minFillAmount
            );
        }

        vm.startPrank(users[2]);
        bytes32[] memory orderIds = bs.batchCreatePodOrder(orderParams, 0);
        vm.stopPrank();

        // Verify all created
        assertEq(orderIds.length, 3);
        for (uint256 i = 0; i < orderIds.length; i++) {
            assertGt(bs.getPodOrder(orderIds[i]), 0);
        }

        // Fill all 3 orders using batchFillPodOrder
        uint256[] memory podAmounts = new uint256[](3);
        podAmounts[0] = 100000000;
        podAmounts[1] = 100100101;
        podAmounts[2] = 100200401;

        IMockFBeanstalk.FillPodOrderParams[]
            memory fillParams = new IMockFBeanstalk.FillPodOrderParams[](3);
        for (uint256 i = 0; i < fillParams.length; i++) {
            fillParams[i] = IMockFBeanstalk.FillPodOrderParams({
                order: orderParams[i].order,
                index: plotIndexes[i],
                start: 0,
                amount: podAmounts[i]
            });
        }

        // Expect PodOrderFilled events
        for (uint256 i = 0; i < fillParams.length; i++) {
            uint256 costInBeans = (podAmounts[i] * orderParams[i].order.pricePerPod) / 1000000;
            vm.expectEmit(true, true, true, true);
            emit PodOrderFilled(
                users[1],
                orderParams[i].order.orderer,
                orderIds[i],
                orderParams[i].order.fieldId,
                plotIndexes[i],
                0,
                podAmounts[i],
                costInBeans
            );
        }

        vm.startPrank(users[1]);
        bs.batchFillPodOrder(fillParams, 0);
        vm.stopPrank();

        // Verify all filled (orders cleared)
        for (uint256 i = 0; i < orderIds.length; i++) {
            assertEq(bs.getPodOrder(orderIds[i]), 0);
        }
    }

    /////////// Regression Tests ///////////

    /**
     * @notice Partial fills that would leave remaining pods < minFillAmount must revert
     * in both single and batch fills, while full fills succeed.
     */
    function test_fillPodListing_rejectsPartialFillLeavingBelowMinFill() public {
        IMockFBeanstalk.PodListing memory podListing = IMockFBeanstalk.PodListing({
            lister: users[1],
            fieldId: fieldId,
            index: 0,
            start: 0,
            podAmount: 1000e6,
            pricePerPod: 500000, // 0.5 Bean/Pod
            maxHarvestableIndex: type(uint256).max,
            minFillAmount: 600e6,
            mode: 0
        });

        vm.prank(users[1]);
        bs.createPodListing(podListing);

        // Partial fill of 600e6 Pods (300e6 Beans) would leave 400e6 < 600e6 -> must revert.
        vm.prank(users[2]);
        vm.expectRevert("Marketplace: Remaining pods must be >= minimum amount.");
        bs.fillPodListing(podListing, 300e6, 0);

        // Same via batchFillPodListing -> must revert.
        IMockFBeanstalk.FillPodListingParams[]
            memory fillParams = new IMockFBeanstalk.FillPodListingParams[](1);
        fillParams[0] = IMockFBeanstalk.FillPodListingParams({
            listing: podListing,
            beanAmount: 300e6
        });
        vm.prank(users[2]);
        vm.expectRevert("Marketplace: Remaining pods must be >= minimum amount.");
        bs.batchFillPodListing(fillParams, 0);

        // Full fill of 1000e6 Pods (500e6 Beans) succeeds.
        vm.prank(users[2]);
        bs.fillPodListing(podListing, 500e6, 0);
        assertEq(bs.getPodListing(fieldId, 0), bytes32(0), "listing deleted after full fill");
        assertEq(bs.plot(users[2], fieldId, 0), 1000e6, "buyer received full plot");
    }

    /**
     * @notice Partial fills leaving >= minFillAmount succeed and create a valid residual
     * listing that can be fully filled.
     */
    function test_fillPodListing_partialFillLeavingAtLeastMinFillSucceeds() public {
        IMockFBeanstalk.PodListing memory podListing = IMockFBeanstalk.PodListing({
            lister: users[1],
            fieldId: fieldId,
            index: 0,
            start: 0,
            podAmount: 1000e6,
            pricePerPod: 500000,
            maxHarvestableIndex: type(uint256).max,
            minFillAmount: 400e6,
            mode: 0
        });

        vm.prank(users[1]);
        bs.createPodListing(podListing);

        // Fill 500e6 Pods (250e6 Beans), leaving 500e6 >= 400e6 -> succeeds.
        vm.prank(users[2]);
        bs.fillPodListing(podListing, 250e6, 0);

        IMockFBeanstalk.PodListing memory residualListing = IMockFBeanstalk.PodListing({
            lister: users[1],
            fieldId: fieldId,
            index: 500e6,
            start: 0,
            podAmount: 500e6,
            pricePerPod: 500000,
            maxHarvestableIndex: type(uint256).max,
            minFillAmount: 400e6,
            mode: 0
        });
        assertNotEq(bs.getPodListing(fieldId, 500e6), bytes32(0), "residual listing created");

        // Trying to fill 400e6 of residual (leaving 100e6 < 400e6) reverts.
        vm.prank(users[2]);
        vm.expectRevert("Marketplace: Remaining pods must be >= minimum amount.");
        bs.fillPodListing(residualListing, 200e6, 0);

        // Full fill of residual 500e6 Pods (250e6 Beans) succeeds.
        vm.prank(users[2]);
        bs.fillPodListing(residualListing, 250e6, 0);
        assertEq(bs.getPodListing(fieldId, 500e6), bytes32(0), "residual listing cleared");
        assertEq(bs.plot(users[2], fieldId, 500e6), 500e6, "buyer received residual plot");
    }

    /**
     * @notice Any pre-existing residual listing with podAmount < minFillAmount can still
     * be filled 100%, while partial fills below minFillAmount continue to revert.
     */
    function test_fillPodListing_legacyResidualBelowMinFillAllowsFullFill() public {
        // First create a normal listing on index 0 and record which storage slot stores its hash.
        IMockFBeanstalk.PodListing memory normalListing = IMockFBeanstalk.PodListing({
            lister: users[1],
            fieldId: fieldId,
            index: 0,
            start: 0,
            podAmount: 1000e6,
            pricePerPod: 500000,
            maxHarvestableIndex: type(uint256).max,
            minFillAmount: 600e6,
            mode: 0
        });
        vm.record();
        vm.prank(users[1]);
        bs.createPodListing(normalListing);
        (, bytes32[] memory writes) = vm.accesses(BEANSTALK);

        bytes32 normalHash = bs.getPodListing(fieldId, 0);
        bytes32 listingSlot;
        bool found;
        for (uint256 i = 0; i < writes.length; i++) {
            if (vm.load(BEANSTALK, writes[i]) == normalHash) {
                listingSlot = writes[i];
                found = true;
                break;
            }
        }
        assertTrue(found, "listing storage slot found");

        // Inject a legacy residual listing hash with podAmount (400e6) < minFillAmount (600e6).
        IMockFBeanstalk.PodListing memory legacyListing = IMockFBeanstalk.PodListing({
            lister: users[1],
            fieldId: fieldId,
            index: 0,
            start: 0,
            podAmount: 400e6,
            pricePerPod: 500000,
            maxHarvestableIndex: type(uint256).max,
            minFillAmount: 600e6,
            mode: 0
        });
        bytes32 legacyHash = keccak256(
            abi.encodePacked(
                legacyListing.lister,
                legacyListing.fieldId,
                legacyListing.index,
                legacyListing.start,
                legacyListing.podAmount,
                legacyListing.pricePerPod,
                legacyListing.maxHarvestableIndex,
                legacyListing.minFillAmount,
                legacyListing.mode
            )
        );
        vm.store(BEANSTALK, listingSlot, legacyHash);
        assertEq(bs.getPodListing(fieldId, 0), legacyHash, "legacy listing stored");

        // Partial fill of 200e6 Pods (100e6 Beans) still reverts.
        vm.prank(users[2]);
        vm.expectRevert("Marketplace: Fill must be >= minimum amount.");
        bs.fillPodListing(legacyListing, 100e6, 0);

        // Full fill of all 400e6 Pods (200e6 Beans) succeeds.
        vm.prank(users[2]);
        bs.fillPodListing(legacyListing, 200e6, 0);
        assertEq(bs.getPodListing(fieldId, 0), bytes32(0), "legacy listing cleared");
        assertEq(bs.plot(users[2], fieldId, 0), 400e6, "buyer received legacy residual pods");
    }

    /**
     * @notice Creating a pod order whose beanAmount cannot cover even one minFillAmount reverts.
     */
    function test_createPodOrder_revertsBelowMinFillCost() public {
        IMockFBeanstalk.PodOrder memory order = IMockFBeanstalk.PodOrder({
            orderer: users[2],
            fieldId: fieldId,
            pricePerPod: 1000000, // 1 Bean/Pod
            maxPlaceInLine: type(uint256).max,
            minFillAmount: 40e6
        });

        vm.prank(users[2]);
        vm.expectRevert("Marketplace: Order amount must be >= minimum fill cost.");
        bs.createPodOrder(order, 39e6, 0);

        IMockFBeanstalk.CreatePodOrderParams[]
            memory params = new IMockFBeanstalk.CreatePodOrderParams[](1);
        params[0] = IMockFBeanstalk.CreatePodOrderParams({order: order, beanAmount: 39e6});
        vm.prank(users[2]);
        vm.expectRevert("Marketplace: Order amount must be >= minimum fill cost.");
        bs.batchCreatePodOrder(params, 0);
    }

    /**
     * @notice Partial PodOrder fill that leaves remainingBeans < minFillCost emits
     * PodOrderFilled before auto-cancelling and refunding stranded dust to orderer's INTERNAL balance.
     */
    function test_fillPodOrder_autoCancelsAndRefundsDustToInternal() public {
        IMockFBeanstalk.PodOrder memory order = IMockFBeanstalk.PodOrder({
            orderer: users[2],
            fieldId: fieldId,
            pricePerPod: 1000000, // 1 Bean/Pod
            maxPlaceInLine: type(uint256).max,
            minFillAmount: 40e6
        });

        vm.prank(users[2]);
        bytes32 orderId = bs.createPodOrder(order, 100e6, 0);
        assertEq(bs.getPodOrder(orderId), 100e6, "order created with 100e6 beans");

        uint256 ordererInternalBefore = bs.getInternalBalance(users[2], BEAN);
        uint256 fillerBeansBefore = bean.balanceOf(users[1]);

        // Expect PodOrderFilled FIRST, then PodOrderCancelled for the stranded 30e6 remainder.
        vm.expectEmit(true, true, true, true);
        emit PodOrderFilled(users[1], users[2], orderId, fieldId, 0, 0, 70e6, 70e6);
        vm.expectEmit(true, true, true, true);
        emit PodOrderCancelled(users[2], orderId);

        vm.prank(users[1]);
        bs.fillPodOrder(order, 0, 0, 70e6, 0);

        assertEq(bs.getPodOrder(orderId), 0, "order closed after dust refund");
        assertEq(
            bs.getInternalBalance(users[2], BEAN) - ordererInternalBefore,
            30e6,
            "stranded 30e6 beans refunded to orderer INTERNAL balance"
        );
        assertEq(bean.balanceOf(users[1]) - fillerBeansBefore, 70e6, "filler paid 70e6 beans");
        assertEq(bs.plot(users[2], fieldId, 0), 70e6, "orderer received 70e6 pods");
    }

    /**
     * @notice batchFillPodOrder shares the same auto-cancel and dust refund behavior.
     */
    function test_batchFillPodOrder_autoCancelsAndRefundsDustToInternal() public {
        IMockFBeanstalk.PodOrder memory order = IMockFBeanstalk.PodOrder({
            orderer: users[2],
            fieldId: fieldId,
            pricePerPod: 1000000,
            maxPlaceInLine: type(uint256).max,
            minFillAmount: 40e6
        });

        vm.prank(users[2]);
        bytes32 orderId = bs.createPodOrder(order, 100e6, 0);

        uint256 ordererInternalBefore = bs.getInternalBalance(users[2], BEAN);

        IMockFBeanstalk.FillPodOrderParams[]
            memory fillParams = new IMockFBeanstalk.FillPodOrderParams[](1);
        fillParams[0] = IMockFBeanstalk.FillPodOrderParams({
            order: order,
            index: 0,
            start: 0,
            amount: 70e6
        });

        vm.expectEmit(true, true, true, true);
        emit PodOrderFilled(users[1], users[2], orderId, fieldId, 0, 0, 70e6, 70e6);
        vm.expectEmit(true, true, true, true);
        emit PodOrderCancelled(users[2], orderId);

        vm.prank(users[1]);
        bs.batchFillPodOrder(fillParams, 0);

        assertEq(bs.getPodOrder(orderId), 0, "order closed after batch dust refund");
        assertEq(
            bs.getInternalBalance(users[2], BEAN) - ordererInternalBefore,
            30e6,
            "stranded 30e6 beans refunded to orderer INTERNAL balance"
        );
    }

    /**
     * @notice Partial PodOrder fill that still leaves >= minFillCost keeps the order open
     * without refunding until it is subsequently filled.
     */
    function test_fillPodOrder_keepsOpenWhenRemainingMeetsMinFillCost() public {
        IMockFBeanstalk.PodOrder memory order = IMockFBeanstalk.PodOrder({
            orderer: users[2],
            fieldId: fieldId,
            pricePerPod: 1000000,
            maxPlaceInLine: type(uint256).max,
            minFillAmount: 40e6
        });

        vm.prank(users[2]);
        bytes32 orderId = bs.createPodOrder(order, 100e6, 0);

        uint256 ordererInternalBefore = bs.getInternalBalance(users[2], BEAN);

        // Fill 60e6 -> leaves 40e6 == minFillCost -> order stays open.
        vm.prank(users[1]);
        bs.fillPodOrder(order, 0, 0, 60e6, 0);

        assertEq(bs.getPodOrder(orderId), 40e6, "order remains open with 40e6 beans");
        assertEq(
            bs.getInternalBalance(users[2], BEAN),
            ordererInternalBefore,
            "no refund while order remains fillable"
        );

        // Fill remaining 40e6 -> order closes cleanly with remainingBeans == 0.
        vm.prank(users[1]);
        bs.fillPodOrder(order, 60e6, 0, 40e6, 0);

        assertEq(bs.getPodOrder(orderId), 0, "order deleted after full fill");
        assertEq(
            bs.getInternalBalance(users[2], BEAN),
            ordererInternalBefore,
            "no dust refund on exact full fill"
        );
    }

    /**
     * @notice At fractional pricePerPod = 400_000, a listing of 100_000_004 raw Pods
     * with minFillAmount = 60_000_000 accepts the rounded-up exact full-fill payment (40_000_002)
     * without overshooting, while 40_000_001 still rejects sub-min residual and 40_000_003 rejects overshoot.
     */
    function test_fillPodListing_fractionalPriceRoundedUpFullFillSucceeds() public {
        IMockFBeanstalk.PodListing memory podListing = IMockFBeanstalk.PodListing({
            lister: users[1],
            fieldId: fieldId,
            index: 0,
            start: 0,
            podAmount: 100_000_004,
            pricePerPod: 400_000, // 0.4 Bean/Pod -> ceil(100_000_004 * 0.4) = 40_000_002
            maxHarvestableIndex: type(uint256).max,
            minFillAmount: 60_000_000,
            mode: 0
        });

        vm.prank(users[1]);
        bs.createPodListing(podListing);

        // 40_000_001 raw Beans buys 100_000_002 Pods, leaving 2 Pods < minFillAmount -> reverts.
        vm.prank(users[2]);
        vm.expectRevert("Marketplace: Remaining pods must be >= minimum amount.");
        bs.fillPodListing(podListing, 40_000_001, 0);

        // 40_000_003 raw Beans overshoots -> reverts.
        vm.prank(users[2]);
        vm.expectRevert("Marketplace: Not enough pods in Listing.");
        bs.fillPodListing(podListing, 40_000_003, 0);

        // 40_000_002 raw Beans is exactFullFillPayment -> transfers exact listed 100_000_004 Pods.
        uint256 listerBeansBefore = bean.balanceOf(users[1]);
        vm.prank(users[2]);
        bs.fillPodListing(podListing, 40_000_002, 0);

        assertEq(bs.getPodListing(fieldId, 0), bytes32(0), "listing cleared on exact full fill");
        assertEq(bs.plot(users[2], fieldId, 0), 100_000_004, "buyer received exact listed pods");
        assertEq(
            bean.balanceOf(users[1]) - listerBeansBefore,
            40_000_002,
            "lister received rounded-up full-fill payment"
        );
    }

    /**
     * @notice A legacy residual listing with fractional price (e.g., 3 raw Pods at 0.4 Bean/Pod)
     * can still be fully filled using ceil(3 * 400_000 / 1_000_000) = 2 raw Beans without overshooting.
     */
    function test_fillPodListing_legacyResidualFractionalPriceFullFillSucceeds() public {
        IMockFBeanstalk.PodListing memory normalListing = IMockFBeanstalk.PodListing({
            lister: users[1],
            fieldId: fieldId,
            index: 0,
            start: 0,
            podAmount: 100_000_000,
            pricePerPod: 400_000,
            maxHarvestableIndex: type(uint256).max,
            minFillAmount: 60_000_000,
            mode: 0
        });
        vm.record();
        vm.prank(users[1]);
        bs.createPodListing(normalListing);
        (, bytes32[] memory writes) = vm.accesses(BEANSTALK);

        bytes32 normalHash = bs.getPodListing(fieldId, 0);
        bytes32 listingSlot;
        bool found;
        for (uint256 i = 0; i < writes.length; i++) {
            if (vm.load(BEANSTALK, writes[i]) == normalHash) {
                listingSlot = writes[i];
                found = true;
                break;
            }
        }
        assertTrue(found, "listing storage slot found");

        // Inject legacy residual of 4 raw Pods at pricePerPod = 400_000 (ceil cost = 2 raw Beans).
        // 1 raw Bean buys 2 Pods leaving 2 == 1_000_000 / 400_000 (does not round up), while 2 raw Beans
        // previously overshot (5 > 4) and reverted.
        IMockFBeanstalk.PodListing memory legacyListing = IMockFBeanstalk.PodListing({
            lister: users[1],
            fieldId: fieldId,
            index: 0,
            start: 0,
            podAmount: 4,
            pricePerPod: 400_000,
            maxHarvestableIndex: type(uint256).max,
            minFillAmount: 60_000_000,
            mode: 0
        });
        bytes32 legacyHash = keccak256(
            abi.encodePacked(
                legacyListing.lister,
                legacyListing.fieldId,
                legacyListing.index,
                legacyListing.start,
                legacyListing.podAmount,
                legacyListing.pricePerPod,
                legacyListing.maxHarvestableIndex,
                legacyListing.minFillAmount,
                legacyListing.mode
            )
        );
        vm.store(BEANSTALK, listingSlot, legacyHash);

        // 1 raw Bean gives 2 Pods < minFillAmount and leaves 2 Pods -> reverts.
        vm.prank(users[2]);
        vm.expectRevert("Marketplace: Fill must be >= minimum amount.");
        bs.fillPodListing(legacyListing, 1, 0);

        // 3 raw Beans overshoots -> reverts.
        vm.prank(users[2]);
        vm.expectRevert("Marketplace: Not enough pods in Listing.");
        bs.fillPodListing(legacyListing, 3, 0);

        // 2 raw Beans == exactFullFillPayment -> transfers exact 4 legacy residual Pods.
        vm.prank(users[2]);
        bs.fillPodListing(legacyListing, 2, 0);
        assertEq(bs.getPodListing(fieldId, 0), bytes32(0), "legacy fractional listing cleared");
        assertEq(bs.plot(users[2], fieldId, 0), 4, "buyer received exact 4 legacy residual pods");
    }

    /**
     * @notice Filling with a fractional price where costInBeans rounds to 0 must revert
     * against both absent/closed orders and live orders, and creation/residual checks enforce
     * a minimum payable cost of 1 raw Bean.
     */
    function test_fillPodOrder_fractionalPriceRequiresLiveOrderAndPositiveCost() public {
        IMockFBeanstalk.PodOrder memory order = IMockFBeanstalk.PodOrder({
            orderer: users[2],
            fieldId: fieldId,
            pricePerPod: 400_000, // 0.4 Bean/Pod -> 2 Pods costs floor(0.8) = 0 Beans
            maxPlaceInLine: type(uint256).max,
            minFillAmount: 1
        });

        // 1) Absent order: filling 2 Pods (costInBeans == 0) must revert as non-existent.
        vm.prank(users[1]);
        vm.expectRevert("Marketplace: Order does not exist.");
        bs.fillPodOrder(order, 0, 0, 2, 0);

        // 2) Create a live order with 2 raw Beans (meets 1 raw Bean minimum payable cost).
        vm.prank(users[2]);
        bytes32 orderId = bs.createPodOrder(order, 2, 0);
        assertEq(bs.getPodOrder(orderId), 2);

        // 3) Live order: filling 2 Pods (costInBeans == 0) must revert.
        vm.prank(users[1]);
        vm.expectRevert("Marketplace: Fill cost must be > 0.");
        bs.fillPodOrder(order, 0, 0, 2, 0);

        // 4) Live order: filling 3 Pods costs floor(3 * 400_000 / 1_000_000) = 1 raw Bean -> leaves 1 Bean >= 1.
        vm.prank(users[1]);
        bs.fillPodOrder(order, 0, 0, 3, 0);
        assertEq(bs.getPodOrder(orderId), 1, "order remains open with 1 raw Bean remaining");

        // 5) Fill remaining 1 raw Bean with 3 Pods -> order closes.
        vm.prank(users[1]);
        bs.fillPodOrder(order, 3, 0, 3, 0);
        assertEq(bs.getPodOrder(orderId), 0, "order closed after final fill");

        // 6) Closed order: filling 2 Pods (costInBeans == 0) must revert as non-existent.
        vm.prank(users[1]);
        vm.expectRevert("Marketplace: Order does not exist.");
        bs.fillPodOrder(order, 6, 0, 2, 0);
    }
}
