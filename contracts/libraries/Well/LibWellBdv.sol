/*
 SPDX-License-Identifier: MIT
*/

pragma solidity ^0.8.20;

import {LibRedundantMath256} from "contracts/libraries/Math/LibRedundantMath256.sol";
import {IInstantaneousPump} from "contracts/interfaces/basin/pumps/IInstantaneousPump.sol";
import {Call, IWell} from "contracts/interfaces/basin/IWell.sol";
import {IWellFunction} from "contracts/interfaces/basin/IWellFunction.sol";
import {LibWell} from "contracts/libraries/Well/LibWell.sol";
import {C} from "contracts/C.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @title Well Bdv Library
 * @notice contains a function to calulate the BDV of a given Well LP Token
 *
 */
library LibWellBdv {
    using LibRedundantMath256 for uint256;

    uint256 private constant BEAN_UNIT = 1e6;

    /**
     * @dev Calculates the `_bdv` of a given Well LP Token given a relevant
     * `well` and `amount` value by computing the delta LP token supply given a small change in the Bean reserve balance.
     */
    function bdv(address well, uint256 amount) internal view returns (uint256 _bdv) {
        uint256 beanIndex = LibWell.getBeanIndexFromWell(well);

        // For now, assume Beanstalk should always use the first pump and given that the Well has been whitelisted, it should be assumed
        // that the first Pump has been verified when the Well was whitelisted.
        Call[] memory pumps = IWell(well).pumps();
        uint256[] memory reserves = IInstantaneousPump(pumps[0].target).readInstantaneousReserves(
            well,
            pumps[0].data
        );
        // If the Bean reserve is beneath the minimum balance, the oracle should be considered as off.
        require(
            reserves[beanIndex] >= C.WELL_MINIMUM_BEAN_BALANCE,
            "Silo: Well Bean balance below min"
        );
        Call memory wellFunction = IWell(well).wellFunction();
        uint256 lpTokenSupplyBefore = IWellFunction(wellFunction.target).calcLpTokenSupply(
            reserves,
            wellFunction.data
        );
        reserves[beanIndex] = reserves[beanIndex].sub(BEAN_UNIT); // remove one Bean
        uint256 deltaLPTokenSupply = lpTokenSupplyBefore.sub(
            IWellFunction(wellFunction.target).calcLpTokenSupply(reserves, wellFunction.data)
        );
        uint256 actualSupply = IERC20(well).totalSupply();
        uint256 liveCurveSupply = IWellFunction(wellFunction.target).calcLpTokenSupply(
            IWell(well).getReserves(),
            wellFunction.data
        );
        // Some legacy mocks expose reserve math without minting an ERC-20 supply. Preserve the
        // pre-fee behavior there; production fee Wells always have non-zero actual supply.
        // The fee-share ratio must use live reserves: the instantaneous pump reserves can differ
        // from live reserves even in a zero-fee Well and are used only to value one Bean.
        uint256 actualLpForOneBean = actualSupply == 0 || liveCurveSupply == 0
            ? deltaLPTokenSupply
            : Math.mulDiv(actualSupply, deltaLPTokenSupply, liveCurveSupply, Math.Rounding.Ceil);
        _bdv = Math.mulDiv(amount, BEAN_UNIT, actualLpForOneBean);
    }
}
