// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IPintoFeeSettings, PINTO_MAX_FEE_BPS} from "contracts/interfaces/basin/IPintoFeeSettings.sol";

/// @notice Governance-controlled default fee with optional per-Well overrides.
/// @dev Updates are immediate. Per-Well revisions invalidate affected Auto Convert
/// configurations without invalidating Wells whose settings have not changed.
contract PintoFeeSettings is IPintoFeeSettings, Ownable2Step {
    uint256 public constant MAX_FEE_BPS = PINTO_MAX_FEE_BPS;
    uint256 public feeBps = 25;
    uint256 public version = 1;
    uint256 private _defaultVersion = 1;

    struct WellFee {
        uint16 feeBps;
        bool configured;
    }

    mapping(address => WellFee) public wellFees;
    mapping(address => uint256) private _wellVersions;

    error InvalidFee();
    error InvalidWell();

    event PintoFeeSettingsInitialized(uint256 feeBps, uint256 version);
    event FeeChanged(uint256 previousFeeBps, uint256 feeBps, uint256 version);
    event WellFeeSet(address indexed well, uint256 previousFeeBps, uint256 feeBps, uint256 version);
    event WellFeeCleared(
        address indexed well,
        uint256 previousFeeBps,
        uint256 feeBps,
        uint256 version
    );

    constructor(address governance) Ownable(governance) {
        emit PintoFeeSettingsInitialized(feeBps, version);
    }

    /// @notice Change the default. Explicit overrides, including zero, remain fixed.
    function setFee(uint256 newFeeBps) external onlyOwner {
        if (newFeeBps > MAX_FEE_BPS) revert InvalidFee();
        if (newFeeBps == feeBps) return;
        uint256 previous = feeBps;
        feeBps = newFeeBps;
        _defaultVersion = ++version;
        emit FeeChanged(previous, newFeeBps, version);
    }

    function feeBpsForWell(address well) public view returns (uint256) {
        WellFee memory override_ = wellFees[well];
        return override_.configured ? override_.feeBps : feeBps;
    }

    function versionForWell(address well) external view returns (uint256) {
        uint256 wellVersion = _wellVersions[well];
        if (wellFees[well].configured) return wellVersion;
        // Preserve the clear revision even when falling back to an older default.
        // Recreating a previous rate must never revive stale observations.
        return wellVersion > _defaultVersion ? wellVersion : _defaultVersion;
    }

    /// @notice Pin this Well to a rate; zero is an explicit fee-free override.
    function setWellFee(address well, uint256 newFeeBps) external onlyOwner {
        if (well == address(0)) revert InvalidWell();
        if (newFeeBps > MAX_FEE_BPS) revert InvalidFee();
        WellFee memory previous = wellFees[well];
        if (previous.configured && previous.feeBps == newFeeBps) return;
        uint256 previousFee = previous.configured ? previous.feeBps : feeBps;
        wellFees[well] = WellFee(uint16(newFeeBps), true);
        _wellVersions[well] = ++version;
        emit WellFeeSet(well, previousFee, newFeeBps, version);
    }

    /// @notice Remove an override so this Well follows the current and future default.
    function clearWellFee(address well) external onlyOwner {
        if (well == address(0)) revert InvalidWell();
        WellFee memory previous = wellFees[well];
        if (!previous.configured) return;
        delete wellFees[well];
        _wellVersions[well] = ++version;
        emit WellFeeCleared(well, previous.feeBps, feeBps, version);
    }
}
