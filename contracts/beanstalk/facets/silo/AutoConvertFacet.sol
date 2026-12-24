// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {Invariable} from "contracts/beanstalk/Invariable.sol";
import {ReentrancyGuard} from "contracts/beanstalk/ReentrancyGuard.sol";
import {IAutoConvert} from "contracts/interfaces/IAutoConvert.sol";
import {LibAutoConvert} from "contracts/libraries/Convert/LibAutoConvert.sol";
import {LibAutoConvertPriority} from "contracts/libraries/Convert/LibAutoConvertPriority.sol";
import {LibAutoConvertAutomatic} from "contracts/libraries/Convert/LibAutoConvertAutomatic.sol";
import {LibAutoConvertSunrise} from "contracts/libraries/Convert/LibAutoConvertSunrise.sol";
import {LibSiloRedemption} from "contracts/libraries/Silo/LibSiloRedemption.sol";

/**
 * @title AutoConvertFacet
 * @notice Authenticated ordinary Sunrise child execution. Core execution is linked as a library so
 * this facet and the library each remain independently deployable under EIP-170.
 */
contract AutoConvertFacet is Invariable, ReentrancyGuard {
    /// @notice Permissionless unpaid bounded priority maintenance; never converts or rewards.
    function advanceAutoConvertPriority(
        address well,
        uint256 maxSteps
    ) external nonReentrant returns (IAutoConvert.PositionRequest memory candidate, bool ready) {
        LibAutoConvertPriority.validateAdvance(well, maxSteps);
        LibSiloRedemption.reconcileExemptMove(well);
        if (!LibAutoConvert.refreshKeeperBoundary(well)) return (candidate, false);
        return LibAutoConvertPriority.advance(well, maxSteps);
    }

    /// @dev Authenticated self-call only. The enclosing Sunrise holds the reentrancy
    /// lock; re-entering the public nonReentrant method would incorrectly revert.
    function sunriseAutoConvert(address executor) external returns (uint256 bdv) {
        return _sunriseAutoConvert(executor, LibAutoConvertSunrise.consumeAuthorization());
    }

    function _sunriseAutoConvert(
        address executor,
        uint256 windowUnits
    ) private fundsSafu noSupplyChange returns (uint256 bdv) {
        address[] memory tokens = getTokensOfInterest();
        uint256[] memory beforeBalances = getTokenBalances(tokens);
        IAutoConvert.WellResult[] memory results;
        // Only reached after consuming the parent's one-use Sunrise authorization.
        (results, bdv) = LibAutoConvertAutomatic.execute(executor, windowUnits, true);
        uint256[] memory afterBalances = getTokenBalances(tokens);
        for (uint256 i; i < tokens.length; ++i) {
            uint256 expected = beforeBalances[i];
            for (uint256 j; j < results.length; ++j) {
                if (tokens[i] == results[j].well) expected -= results[j].lpAmount;
                if (tokens[i] == s.sys.bean) expected += results[j].beanAmount;
            }
            require(afterBalances[i] == expected, "INV: Unauthorized group convert flow");
        }
    }
}
