// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AppStorage} from "contracts/libraries/LibAppStorage.sol";
import {Call, IWell} from "contracts/interfaces/basin/IWell.sol";
import {IAquifer} from "contracts/interfaces/basin/IAquifer.sol";
import {IWellUpgradeable} from "contracts/interfaces/basin/IWellUpgradeable.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {IWellFunction} from "contracts/interfaces/basin/IWellFunction.sol";
import {LibWellDeployer} from "contracts/libraries/Basin/LibWellDeployer.sol";
import {LibAutoConvertCurve} from "contracts/libraries/Convert/LibAutoConvertCurve.sol";
import {PINTO_MAX_FEE_BPS} from "contracts/interfaces/basin/IPintoFeeSettings.sol";
import {PintoStable2} from "contracts/ecosystem/wells/functions/PintoStable2.sol";

interface IPintoFeeWellInitializer {
    function initializePintoProtocol(address protocol) external;
}

/**
 * @notice Atomically upgrades existing Pinto Well proxies to the fee implementation.
 * @dev Run before configuring Auto Convert. The new implementation address is the
 * deployable base contract; each Well receives its own bored immutable-argument clone.
 * A Well on Stable2 1.1.0 is moved to PintoStable2 in the same upgrade. PintoStable2
 * returns identical values wherever 1.1.0 converges and resolves its period-2 oscillations.
 */
contract InitPintoFeeWells {
    AppStorage internal s;

    error InvalidFeeWellUpgrade(address well);

    event PintoFeeWellUpgraded(
        address indexed well,
        address indexed boredImplementation,
        address feeBase
    );
    event WellFunctionReplaced(address indexed well, address previousFunction, address newFunction);

    function init(address feeBase, address[] calldata wells) external {
        if (feeBase.code.length == 0 || wells.length == 0) revert InvalidFeeWellUpgrade(address(0));

        address pintoStable2;
        for (uint256 i; i < wells.length; ++i) {
            address well = wells[i];
            (
                IERC20[] memory tokens,
                Call memory wellFunction,
                Call[] memory pumps,
                ,
                address aquifer
            ) = IWell(well).well();
            if (
                tokens.length != 2 || address(tokens[0]) != s.sys.bean || aquifer.code.length == 0
            ) {
                revert InvalidFeeWellUpgrade(well);
            }

            if (wellFunction.target.codehash == LibAutoConvertCurve.LEGACY_STABLE2_RUNTIME_HASH) {
                // One deployment serves every Stable2 Well; it is pure math over the shared LUT.
                if (pintoStable2 == address(0)) {
                    pintoStable2 = address(
                        new PintoStable2(LibAutoConvertCurve.STABLE2_LOOKUP_TABLE)
                    );
                }
                _requireSameInvariant(well, wellFunction, pintoStable2);
                emit WellFunctionReplaced(well, wellFunction.target, pintoStable2);
                wellFunction.target = pintoStable2;
            }

            (bytes memory immutableData, bytes memory initData) = LibWellDeployer
                .encodeUpgradeableWellDeploymentData(aquifer, tokens, wellFunction, pumps);
            address boredImplementation = IAquifer(aquifer).boreWell(
                feeBase,
                immutableData,
                initData,
                bytes32(0)
            );

            _upgrade(well, boredImplementation);

            if (
                IPintoFeeWell(well).pintoProtocol() != address(this) ||
                address(IPintoFeeWell(well).pintoToken()) != s.sys.bean ||
                IPintoFeeWell(well).swapFeeBps() > PINTO_MAX_FEE_BPS
            ) revert InvalidFeeWellUpgrade(well);

            // The oracle snapshot is kept: the Well address, pumps and reserves are unchanged and a
            // replaced Well function must share the invariant, so the pump's cumulative history
            // stays valid and the next Sunrise reads a full-Season TWA instead of ΔB = 0. Two syncs
            // preserve the established Well-upgrade behavior of updating the pump from the new
            // implementation with identical reserves.
            IWell(well).sync(address(this), 0);
            IWell(well).sync(address(this), 0);
            emit PintoFeeWellUpgraded(well, boredImplementation, feeBase);
        }
    }

    function _upgrade(address well, address boredImplementation) private {
        // A legacy Well has no protocol getter. An existing fee Well already has
        // its protocol slot initialized; preserve it when installing shared settings.
        address previousProtocol;
        try IPintoFeeWell(well).pintoProtocol() returns (address protocol) {
            previousProtocol = protocol;
        } catch {}
        if (previousProtocol != address(0) && previousProtocol != address(this)) {
            revert InvalidFeeWellUpgrade(well);
        }
        IWellUpgradeable(payable(well)).upgradeToAndCall(
            boredImplementation,
            previousProtocol == address(0)
                ? abi.encodeCall(IPintoFeeWellInitializer.initializePintoProtocol, (address(this)))
                : new bytes(0)
        );
    }

    /// @dev The replacement must price the live Well exactly as the old function does. If
    /// 1.1.0 cannot evaluate the live reserves at all, the Well is already stuck; allow it.
    function _requireSameInvariant(
        address well,
        Call memory oldFunction,
        address newFunction
    ) private view {
        uint256[] memory reserves = IWell(well).getReserves();
        try
            IWellFunction(oldFunction.target).calcLpTokenSupply(reserves, oldFunction.data)
        returns (uint256 expected) {
            if (
                IWellFunction(newFunction).calcLpTokenSupply(reserves, oldFunction.data) != expected
            ) {
                revert InvalidFeeWellUpgrade(well);
            }
        } catch {}
    }
}
