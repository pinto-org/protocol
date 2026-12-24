// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibDiamond} from "contracts/libraries/LibDiamond.sol";
import {LibTractorPipe} from "contracts/libraries/LibTractorPipe.sol";

/// @notice Configure reviewed Tractor Pipe policies in the cut that installs protected facets.
contract InitAutoConvertAndTractorPipe {
    function init(
        address release,
        bytes calldata releaseData,
        LibTractorPipe.Policy[] calldata policies
    ) external {
        LibDiamond.enforceIsContractOwner();
        LibDiamond.initializeDiamondCut(release, releaseData);
        for (uint256 i; i < policies.length; ++i) {
            LibTractorPipe.setPolicy(policies[i]);
        }
    }
}
