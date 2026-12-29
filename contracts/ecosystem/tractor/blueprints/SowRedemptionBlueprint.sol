// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {SowBlueprint, LibSiloHelpers} from "./SowBlueprint.sol";
import {SiloRedemptionHelpers} from "../utils/SiloRedemptionHelpers.sol";

/// @notice A NEW immutable blueprint address explicitly selecting fee-exempt LP
/// funding. Existing Sow selectors/tuples are reused, never old helper signatures.
contract SowRedemptionBlueprint is SowBlueprint {
    SiloRedemptionHelpers public immutable redemptionHelpers;

    constructor(
        address protocol,
        address owner,
        address tractor,
        address silo,
        address redemption
    ) SowBlueprint(protocol, owner, tractor, silo) {
        redemptionHelpers = SiloRedemptionHelpers(redemption);
        require(
            address(redemptionHelpers.beanstalk()) == protocol &&
                address(redemptionHelpers.siloHelpers()) == silo &&
                address(redemptionHelpers.tractorHelpers()) == tractor,
            "Redemption: helper mismatch"
        );
    }

    function _planForSow(
        SowBlueprintStruct memory params,
        address publisher,
        uint256 amount
    ) internal view override returns (LibSiloHelpers.WithdrawalPlan memory) {
        return
            redemptionHelpers.getWithdrawalPlan(
                publisher,
                params.sowParams.sourceTokenIndices,
                amount,
                params.sowParams.maxGrownStalkPerBdv
            );
    }

    function _withdrawForSow(
        SowLocalVars memory vars,
        uint256 slippageRatio
    ) internal override returns (uint256) {
        return
            LibSiloHelpers.redeemBeansFromSources(
                beanstalk,
                siloHelpers,
                vars.account,
                slippageRatio,
                vars.withdrawalPlan
            );
    }

    function version() external pure override returns (string memory) {
        return "2.0.0-redemption";
    }
}
