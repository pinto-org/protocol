// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;
import {Invariable} from "contracts/beanstalk/Invariable.sol";
import {ReentrancyGuard} from "contracts/beanstalk/ReentrancyGuard.sol";
import {LibDiamond} from "contracts/libraries/LibDiamond.sol";
import {LibAutoConvertEconomicPolicy as Policy} from "contracts/libraries/Convert/LibAutoConvertEconomicPolicy.sol";
import {LibAutoConvertPools} from "contracts/libraries/Convert/LibAutoConvertPools.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";

/// @notice Global governance policies persist across Auto Convert cycles; existing peg-cycle floor certificates
/// remain frozen. Live sizing clamps immediately, and future openings freeze new flow coefficients.
contract AutoConvertPolicyFacet is Invariable, ReentrancyGuard {
    function configureAutoConvertPricePolicy(
        uint16 stepBps,
        uint16 minimumFeeBps
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        Policy.configurePrice(stepBps, minimumFeeBps);
        address[] memory wells = LibAutoConvertPools.get();
        for (uint256 i; i < wells.length; ++i) {
            if (
                s.sys.autoConvert.configuredWellVersion[wells[i]] !=
                s.sys.autoConvert.configVersion ||
                !s.sys.autoConvert.configured
            ) continue;
            if (IPintoFeeWell(wells[i]).swapFeeBps() < minimumFeeBps)
                revert Policy.InvalidEconomicPolicy();
        }
    }
    function configureAutoConvertFlowAllowance(
        uint256 liquidityFraction,
        uint256 supplyFraction,
        uint256 minimumUsd
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        Policy.configureFlow(liquidityFraction, supplyFraction, minimumUsd);
    }
    function configureAutoConvertWaitingPolicy(
        uint16[4][4] calldata waits,
        uint16 launchRemaining
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        Policy.configureWaiting(waits, launchRemaining);
    }
    function getAutoConvertPricePolicy()
        external
        view
        returns (uint16 maxStepBps, uint16 minimumFeeBps)
    {
        return (Policy.maxStepBps(), Policy.minimumFeeBps());
    }
    function getAutoConvertFlowAllowancePolicy()
        external
        view
        returns (uint256 liquidityFraction, uint256 supplyFraction, uint256 minimumUsd)
    {
        return Policy.flowAllowance();
    }
    function getAutoConvertWaitingPolicy()
        external
        view
        returns (uint16[4][4] memory waitingObservations, uint16 launchRemaining)
    {
        return Policy.waitingPolicy();
    }
}
