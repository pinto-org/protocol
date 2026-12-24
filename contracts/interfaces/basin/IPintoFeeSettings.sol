// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// Exact-output gross-up divides by (10_000 - fee); 100% is undefined.
uint256 constant PINTO_MAX_FEE_BPS = 9_999;

/// @notice Shared default and per-Well rates; pricing and settlement remain in each Well.
interface IPintoFeeSettings {
    /// @notice Default rate used by Wells without an explicit override.
    function feeBps() external view returns (uint256);
    /// @notice Global revision of any default or override configuration change.
    function version() external view returns (uint256);
    function feeBpsForWell(address well) external view returns (uint256);
    /// @notice Revision affecting this Well, including cleared overrides.
    function versionForWell(address well) external view returns (uint256);
}
