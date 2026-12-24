// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {PintoFeeWell} from "contracts/ecosystem/wells/PintoFeeWell.sol";
import {PintoWellUpgrade} from "contracts/ecosystem/wells/PintoWellUpgrade.sol";
import {IPintoFeeSettings} from "contracts/interfaces/basin/IPintoFeeSettings.sol";

/**
 * @title PintoFeeWellUpgradeable
 * @notice Size-conscious UUPS shell for the Pinto fee Well.
 * @dev Slots 254-403 are deliberately left untouched. In Basin Well 1.2 they contain the
 * UUPS/Context/Ownable gaps and the owner at slot 354. Reading that owner slot explicitly
 * preserves upgrade compatibility while avoiding several kilobytes of generic proxy code.
 */
contract PintoFeeWellUpgradeable is PintoFeeWell {
    constructor(IPintoFeeSettings settings) PintoFeeWell(settings) {}

    // Preserve the full Basin Well 1.2 legacy region at slots 254-403.
    // Includes the live owner at slot 354. Never clear or reuse this block.
    // Owner access remains through OWNER_SLOT below and PintoWellUpgrade.
    bytes32[150] private _legacyWellStorage;

    uint256 private constant OWNER_SLOT = 354;
    address private immutable SELF = address(this);

    error UpgradeUnauthorized();
    modifier onlyOwner() {
        if (msg.sender != owner()) revert UpgradeUnauthorized();
        _;
    }

    modifier notDelegatedOrIsMinimalProxy() {
        // A directly called bored minimal clone has an empty ERC-1967 slot. The outer Well
        // proxy does not, and must not advertise itself as a valid next implementation.
        if (address(this) != SELF && pintoWellImplementation() != address(0))
            revert UpgradeUnauthorized();
        _;
    }

    function init(string memory name_, string memory symbol_) external override reinitializer(2) {
        _initializeUpgradeableWell(name_, symbol_);
    }

    function init(
        string memory name_,
        string memory symbol_,
        address protocol_
    ) external override reinitializer(2) {
        _initializeUpgradeableWell(name_, symbol_);
        _initializePintoProtocol(protocol_);
    }

    function _initializeUpgradeableWell(
        string memory name_,
        string memory symbol_
    ) internal onlyInitializing {
        _initializeWell(name_, symbol_);
        _setOwner(msg.sender);
    }

    /**
     * @notice Initializes the auto-convert Pinto-only removal exemption on an existing Well proxy.
     * @dev Supply this call to `upgradeToAndCall`; a separate transaction would leave an
     * intermediate state in which auto-convert protocol removals revert.
     */
    function initializePintoProtocol(address protocol_) external reinitializer(3) onlyOwner {
        _initializePintoProtocol(protocol_);
    }

    function initNoWellToken() external initializer {}

    function owner() public view returns (address owner_) {
        uint256 slot = OWNER_SLOT;
        assembly {
            owner_ := sload(slot)
        }
    }

    function transferOwnership(address newOwner) external {
        PintoWellUpgrade.transferOwnership(newOwner);
    }

    function _setOwner(address newOwner) private {
        uint256 slot = OWNER_SLOT;
        assembly {
            sstore(slot, newOwner)
        }
    }

    function upgradeTo(address newImplementation) external {
        PintoWellUpgrade.upgrade(newImplementation, new bytes(0), SELF);
    }

    function upgradeToAndCall(address newImplementation, bytes calldata data) external payable {
        PintoWellUpgrade.upgrade(newImplementation, data, SELF);
    }

    function proxiableUUID() external view notDelegatedOrIsMinimalProxy returns (bytes32) {
        return PINTO_WELL_IMPLEMENTATION_SLOT;
    }
}
