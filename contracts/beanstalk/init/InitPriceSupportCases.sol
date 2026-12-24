// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {LibCases} from "contracts/libraries/LibCases.sol";

/**
 * @notice Installs the price-support Seed gauge cases in an existing Diamond.
 * @dev Execute init() through the owner-authorized diamondCut initializer. Updating
 * facet bytecode alone does not update the case table stored in AppStorage.
 * Preserves the current ratio scalar and configured bounds.
 */
contract InitPriceSupportCases {
    function init() external {
        LibCases.setCasesV2();
    }
}
