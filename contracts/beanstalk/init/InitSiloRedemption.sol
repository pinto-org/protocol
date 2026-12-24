// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibSiloRedemption} from "contracts/libraries/Silo/LibSiloRedemption.sol";

/// @notice One-time governance diamondCut initializer for an already fee-upgraded deployment.
/// @dev Never install as a facet. Governance may configure EMA Seasons through SiloRedemptionFacet.
contract InitSiloRedemption {
    function init(address[] calldata wells) external {
        LibSiloRedemption.initialize(wells);
    }
}
