// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {C} from "contracts/C.sol";
import {LibWell} from "../Well/LibWell.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LibWhitelistedTokens} from "contracts/libraries/Silo/LibWhitelistedTokens.sol";
import {LibRedundantMath256} from "contracts/libraries/Math/LibRedundantMath256.sol";
import {LibRedundantMathSigned256} from "contracts/libraries/Math/LibRedundantMathSigned256.sol";
import {Call, IWell} from "contracts/interfaces/basin/IWell.sol";
import {ICappedReservesPump} from "contracts/interfaces/basin/pumps/ICappedReservesPump.sol";
import {IInstantaneousPump} from "contracts/interfaces/basin/pumps/IInstantaneousPump.sol";
import {IBeanstalkWellFunction} from "contracts/interfaces/basin/IBeanstalkWellFunction.sol";
import {LibAppStorage, AppStorage} from "contracts/libraries/LibAppStorage.sol";

/**
 * @title LibDeltaB
 */

library LibDeltaB {
    using LibRedundantMath256 for uint256;
    using LibRedundantMathSigned256 for int256;

    uint256 internal constant ZERO_LOOKBACK = 0;

    /**
     * @dev Calculates the current deltaB for a given Well address.
     * @param well The address of the Well.
     * @return The current deltaB uses the current reserves in the well.
     */
    function currentDeltaB(address well) internal view returns (int256) {
        (int256 deltaB, bool priceAvailable) = currentDeltaBWithPriceValidity(well);
        require(priceAvailable, "Well: USD Oracle call failed");
        return deltaB;
    }

    /// @dev An unavailable paired price invalidates the valuation. Other existing zero outcomes
    /// (such as reserves below the minimum) still have their ordinary meaning.
    function currentDeltaBWithPriceValidity(
        address well
    ) internal view returns (int256 deltaB, bool priceAvailable) {
        try IWell(well).getReserves() returns (uint256[] memory reserves) {
            uint256 beanIndex = LibWell.getBeanIndex(IWell(well).tokens());
            if (reserves[beanIndex] < C.WELL_MINIMUM_BEAN_BALANCE) {
                return (0, true);
            }
            return _calculateDeltaBFromReserves(well, reserves, ZERO_LOOKBACK);
        } catch {
            return (0, true);
        }
    }

    /**
     * @notice returns the overall current deltaB for all whitelisted well tokens.
     */
    function overallCurrentDeltaB() internal view returns (int256 deltaB) {
        address[] memory tokens = LibWhitelistedTokens.getWhitelistedWellLpTokens();
        for (uint256 i = 0; i < tokens.length; i++) {
            int256 wellDeltaB = currentDeltaB(tokens[i]);
            deltaB = deltaB.add(wellDeltaB);
        }
    }

    /**
     * @notice returns the instant reserves for a given well.
     * @dev empty array is returned if the well call reverts.
     * @return instReserves The reserves for the given well.
     */
    function instantReserves(address well) internal view returns (uint256[] memory) {
        // get first pump from well
        Call[] memory pumps = IWell(well).pumps();
        address pump = pumps[0].target;

        try IInstantaneousPump(pump).readInstantaneousReserves(well, pumps[0].data) returns (
            uint256[] memory instReserves
        ) {
            return instReserves;
        } catch {
            return new uint256[](0);
        }
    }

    /**
     * @notice returns the capped reserves for a given well.
     * @dev empty array is returned if the well call reverts.
     * @return cappedReserves The capped reserves for the given well.
     */
    function cappedReserves(address well) internal view returns (uint256[] memory) {
        // get first pump from well
        Call[] memory pumps = IWell(well).pumps();
        address pump = pumps[0].target;

        try ICappedReservesPump(pump).readCappedReserves(well, pumps[0].data) returns (
            uint256[] memory reserves
        ) {
            return reserves;
        } catch {
            return new uint256[](0);
        }
    }

    /**
     * @notice returns the cappedReserves deltaB and reserves for a well.
     * @param well The well to get the deltaB and reserves for.
     * @return deltaB The deltaB for the well.
     * @return reserves The capped reserves for the well.
     */
    function cappedReservesDeltaB(
        address well
    ) internal view returns (int256 deltaB, uint256[] memory reserves) {
        bool priceAvailable;
        (deltaB, reserves, priceAvailable) = cappedReservesDeltaBWithPriceValidity(well);
        require(priceAvailable, "Well: USD Oracle call failed");
    }

    /// @dev An unavailable paired price invalidates the valuation. Other existing zero outcomes
    /// (such as reserves below the minimum or unavailable capped reserves) still have their ordinary meaning.
    function cappedReservesDeltaBWithPriceValidity(
        address well
    ) internal view returns (int256 deltaB, uint256[] memory reserves, bool priceAvailable) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        if (well == s.sys.bean) {
            return (0, new uint256[](0), true);
        }

        reserves = cappedReserves(well);
        if (reserves.length == 0) {
            return (0, reserves, true);
        }
        // if less than minimum bean balance, return 0, otherwise
        // _calculateDeltaBFromReserves will revert
        if (reserves[LibWell.getBeanIndexFromWell(well)] < C.WELL_MINIMUM_BEAN_BALANCE) {
            return (0, reserves, true);
        }
        // calculate deltaB.
        (deltaB, priceAvailable) = _calculateDeltaBFromReserves(well, reserves, ZERO_LOOKBACK);
    }

    // Calculates overall deltaB, used by convert for stalk penalty purposes
    function overallCappedDeltaB() internal view returns (int256 deltaB) {
        address[] memory tokens = LibWhitelistedTokens.getWhitelistedWellLpTokens();
        for (uint256 i = 0; i < tokens.length; i++) {
            (int256 wellDeltaB, ) = cappedReservesDeltaB(tokens[i]);
            deltaB = deltaB.add(wellDeltaB);
        }
    }

    /*
     * @notice returns the scaled deltaB, based on LP supply before and after convert
     */
    function scaledDeltaB(
        uint256 beforeLpTokenSupply,
        uint256 afterLpTokenSupply,
        int256 deltaB
    ) internal pure returns (int256) {
        return deltaB.mul(int256(beforeLpTokenSupply)).div(int256(afterLpTokenSupply));
    }

    /**
     * @notice calculates the deltaB for a given well using the reserves.
     * @dev reverts if the bean reserve is less than the minimum,
     * or if the usd oracle fails.
     * This differs from the twaDeltaB, as this function should not be used within the sunrise function.
     */
    function calculateDeltaBFromReserves(
        address well,
        uint256[] memory reserves,
        uint256 lookback
    ) internal view returns (int256) {
        (int256 deltaB, bool priceAvailable) = _calculateDeltaBFromReserves(
            well,
            reserves,
            lookback
        );
        require(priceAvailable, "Well: USD Oracle call failed");
        return deltaB;
    }

    function _calculateDeltaBFromReserves(
        address well,
        uint256[] memory reserves,
        uint256 lookback
    ) private view returns (int256 deltaB, bool priceAvailable) {
        IERC20[] memory tokens = IWell(well).tokens();
        Call memory wellFunction = IWell(well).wellFunction();

        (uint256[] memory ratios, uint256 beanIndex, bool success) = LibWell.getRatiosAndBeanIndex(
            tokens,
            lookback
        );

        // Converts cannot be performed, if the Bean reserve is less than the minimum
        if (reserves[beanIndex] < C.WELL_MINIMUM_BEAN_BALANCE) {
            revert("Well: Bean reserve is less than the minimum");
        }

        // If the USD Oracle call fails, a deltaB cannot be determined.
        if (!success) {
            return (0, false);
        }

        try
            IBeanstalkWellFunction(wellFunction.target).calcReserveAtRatioSwap(
                reserves,
                beanIndex,
                ratios,
                wellFunction.data
            )
        returns (uint256 reserve) {
            return (int256(reserve).sub(int256(reserves[beanIndex])), true);
        } catch {
            return (0, true);
        }
    }
}
