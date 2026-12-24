/**
 * SPDX-License-Identifier: MIT
 **/

pragma solidity ^0.8.20;

import "contracts/interfaces/IPipeline.sol";
import "contracts/libraries/LibFunction.sol";
import "contracts/libraries/Token/LibEth.sol";
import {LibTractor} from "contracts/libraries/LibTractor.sol";
import {LibTractorPipe} from "contracts/libraries/LibTractorPipe.sol";
import {C} from "contracts/C.sol";
import {Invariable} from "contracts/beanstalk/Invariable.sol";
import {ReentrancyGuard} from "contracts/beanstalk/ReentrancyGuard.sol";

/**
 * @title Depot Facet
 * @notice DepotFacet wraps Pipeline's Pipe functions to facilitate the loading of non-Ether assets in Pipeline
 * in the same transaction that loads Ether, Pipes calls to other protocols and unloads Pipeline.
 **/

contract DepotFacet is Invariable, ReentrancyGuard {
    /**
     * @notice Pipe a PipeCall through Pipeline.
     * @dev Verifies that Beanstalk is not entered. See {advancedPipe}.
     * @param p PipeCall to pipe through Pipeline
     * @return result PipeCall return value
     **/
    function pipe(
        PipeCall calldata p
    ) external payable notEntered fundsSafu noSupplyIncrease returns (bytes memory result) {
        bool tractor = LibTractorPipe.inTractor();
        LibTractorPipe.Frame memory previous;
        if (tractor) previous = LibTractorPipe.enter(p.target, p.data);
        uint256 reserved = LibEth.leave();
        result = C.pipeline().pipe(p);
        LibEth.restore(reserved);
        if (tractor) LibTractorPipe.restore(previous);
    }

    /**
     * @notice Pipe multiple PipeCalls through Pipeline.
     * Does not support sending Ether in the call
     * @dev Verifies that Beanstalk is not entered. See {advancedPipe}.
     * @param pipes list of PipeCalls to pipe through Pipeline
     * @return results list of return values from each PipeCall
     **/
    function multiPipe(
        PipeCall[] calldata pipes
    ) external payable notEntered fundsSafu noSupplyIncrease returns (bytes[] memory results) {
        bool tractor = LibTractorPipe.inTractor();
        LibTractorPipe.Frame memory previous;
        if (tractor) previous = LibTractorPipe.deny();
        uint256 reserved = LibEth.leave();
        results = C.pipeline().multiPipe(pipes);
        LibEth.restore(reserved);
        if (tractor) LibTractorPipe.restore(previous);
    }

    /**
     * @notice Pipe multiple AdvancedPipeCalls through Pipeline.
     * @dev Pipeline can call back into Beanstalk, so this does not lock entrance. It does verify that
     * Beanstalk is not entered. Otherwise a contract called by a locked function, such as the
     * recipient of an ERC-1155 token, could receive the sender's unused Ether through `refundEth`.
     * A contract that Pipeline calls can only use the Ether that it sends. See {LibEth}.
     * @param pipes list of AdvancedPipeCalls to pipe through Pipeline
     * @return results list of return values from each AdvancedPipeCall
     **/
    function advancedPipe(
        AdvancedPipeCall[] calldata pipes,
        uint256 value
    ) external payable notEntered fundsSafu noSupplyIncrease returns (bytes[] memory results) {
        bool tractor = LibTractorPipe.inTractor();
        address payable recipient = LibTractor._user();
        LibTractorPipe.Frame memory previous;
        if (tractor) {
            if (value == 0 && pipes.length == 1 && _hasStaticClipboard(pipes[0].clipboard)) {
                previous = LibTractorPipe.enter(pipes[0].target, pipes[0].callData);
            } else {
                previous = LibTractorPipe.deny();
            }
        }
        uint256 outer = LibEth.enter();
        LibEth.requireAvailable(value);
        uint256 reserved = LibEth.leave();
        results = C.pipeline().advancedPipe{value: value}(pipes);
        LibEth.restore(reserved);
        if (tractor) LibTractorPipe.suspendScope();
        LibEth.refundEth(recipient);
        LibEth.restore(outer);
        if (tractor) LibTractorPipe.restore(previous);
    }

    /**
     * @notice Pipe a PipeCall through Pipeline with an Ether value.
     * @dev Verifies that Beanstalk is not entered. See {advancedPipe}.
     * @param p PipeCall to pipe through Pipeline
     * @param value Ether value to send in Pipecall
     * @return result PipeCall return value
     **/
    function etherPipe(
        PipeCall calldata p,
        uint256 value
    ) external payable notEntered fundsSafu noSupplyIncrease returns (bytes memory result) {
        bool tractor = LibTractorPipe.inTractor();
        address payable recipient = LibTractor._user();
        LibTractorPipe.Frame memory previous;
        if (tractor) previous = LibTractorPipe.deny();
        uint256 outer = LibEth.enter();
        LibEth.requireAvailable(value);
        uint256 reserved = LibEth.leave();
        result = C.pipeline().pipe{value: value}(p);
        LibEth.restore(reserved);
        LibEth.refundEth(recipient);
        LibEth.restore(outer);
        if (tractor) LibTractorPipe.restore(previous);
    }

    function _hasStaticClipboard(bytes calldata clipboard) private pure returns (bool) {
        return clipboard.length == 2 && bytes2(clipboard) == bytes2(0);
    }

    /**
     * @notice Return the return value of a PipeCall without executing it.
     * @param p PipeCall to execute with a staticcall
     * @return result PipeCall return value
     **/
    function readPipe(PipeCall calldata p) external view returns (bytes memory result) {
        bool success;
        // Use a static call to ensure no state modification
        (success, result) = p.target.staticcall(p.data);
        LibFunction.checkReturn(success, result);
    }
}
