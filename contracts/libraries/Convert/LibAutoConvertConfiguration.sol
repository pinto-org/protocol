// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {LibAutoConvertCurve as Curve} from "./LibAutoConvertCurve.sol";
import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {Implementation} from "contracts/beanstalk/storage/System.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {IPintoFeeSettings} from "contracts/interfaces/basin/IPintoFeeSettings.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {IAquifer} from "contracts/interfaces/basin/IAquifer.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Shared fingerprinting without a deployment-link cycle between scheduling and planning.
library LibAutoConvertConfiguration {
    /// @dev Transient Sunrise memo: base holds the entry count, base + 1 + i the i-th Well.
    bytes32 private constant CACHE =
        bytes32(uint256(keccak256("pinto.autoConvert.configurationHashCache")) - 1);

    struct Definition {
        IERC20[] tokens;
        Call wellFunction;
        Call[] pumps;
        bytes wellData;
        address aquifer;
    }

    bytes32 private constant CURVE_HINT = keccak256("pinto.autoConvert.configurationCurveHint");
    // Zero is missing; only an explicit pinned-CP2 hint earns the cheap allowance.
    uint256 internal constant CHEAP_CP2 = 1;
    uint256 internal constant EXPENSIVE = 2;

    function expensiveWellCount(address[] memory wells) external view returns (uint256 count) {
        for (uint256 i; i < wells.length; ++i) {
            bytes32 slot = keccak256(abi.encode(CURVE_HINT, wells[i]));
            uint256 hint;
            assembly ("memory-safe") {
                hint := tload(slot)
            }
            if (hint != CHEAP_CP2) ++count;
        }
    }

    /**
     * @notice Fingerprints the immutable/public Well definition and every implementation layer.
     */
    function configurationHash(address well) external view returns (bytes32 hash) {
        bytes32 slot = _cacheSlot(well);
        assembly ("memory-safe") {
            hash := tload(slot)
        }
        if (hash == bytes32(0)) (hash, ) = _configurationHash(well);
    }

    /// @notice Memoize fingerprints for the rest of this Sunrise.
    /// @dev Every input is fixed while Sunrise runs: Well definitions, fee settings and
    /// oracle configuration change only through owner calls, code only through upgrades,
    /// and the diamond is non-reentrant. Sunrise clears the memo before returning, so a
    /// later call in the same transaction (for example a governance batch that upgrades a
    /// Well) recomputes. A failed read reverts the whole fill, leaving nothing cached.
    function cacheConfigurationHashes(address[] memory wells) external {
        bytes32 base = CACHE;
        uint256 count;
        assembly ("memory-safe") {
            count := tload(base)
        }
        for (uint256 i; i < wells.length; ++i) {
            address well = wells[i];
            bytes32 slot = _cacheSlot(well);
            bytes32 hash;
            assembly ("memory-safe") {
                hash := tload(slot)
            }
            // close() may retry the early Sunrise fill. Do not re-read or append
            // Wells already memoized by this Sunrise (including duplicate inputs).
            if (hash != bytes32(0)) continue;
            uint256 hint;
            (hash, hint) = _configurationHash(well);
            bytes32 hintSlot = keccak256(abi.encode(CURVE_HINT, well));
            assembly ("memory-safe") {
                tstore(slot, hash)
                tstore(hintSlot, hint)
                tstore(add(base, add(count, 1)), well)
            }
            ++count;
        }
        assembly ("memory-safe") {
            tstore(base, count)
        }
    }

    /// @notice Drop every memoized fingerprint. Cannot revert.
    function clearConfigurationHashes() external {
        bytes32 base = CACHE;
        uint256 count;
        assembly ("memory-safe") {
            count := tload(base)
        }
        for (uint256 i; i < count; ++i) {
            address well;
            assembly ("memory-safe") {
                let entry := add(base, add(i, 1))
                well := tload(entry)
                tstore(entry, 0)
            }
            bytes32 slot = _cacheSlot(well);
            bytes32 hintSlot = keccak256(abi.encode(CURVE_HINT, well));
            assembly ("memory-safe") {
                tstore(slot, 0)
                tstore(hintSlot, 0)
            }
        }
        assembly ("memory-safe") {
            tstore(base, 0)
        }
    }

    function _cacheSlot(address well) private pure returns (bytes32) {
        return keccak256(abi.encode(CACHE, well));
    }

    function _configurationHash(address well) private view returns (bytes32 hash, uint256 hint) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        Definition memory d;
        (d.tokens, d.wellFunction, d.pumps, d.wellData, d.aquifer) = IWell(well).well();

        bytes32[] memory pumpCodeHashes = new bytes32[](d.pumps.length);
        for (uint256 i; i < d.pumps.length; ++i) {
            pumpCodeHashes[i] = d.pumps[i].target.codehash;
        }
        bytes32[] memory tokenCodeHashes = new bytes32[](d.tokens.length);
        bytes32[] memory oracleConfigurationHashes = new bytes32[](d.tokens.length);
        for (uint256 i; i < d.tokens.length; ++i) {
            tokenCodeHashes[i] = address(d.tokens[i]).codehash;
            Implementation memory oracle = s.sys.oracleImplementation[address(d.tokens[i])];
            // The observation's USD price depends on protocol oracle configuration in addition to
            // the Well itself. Include both its calldata configuration and target bytecode so a
            // governance/oracle deployment change requires an explicit auto-convert reconfiguration.
            oracleConfigurationHashes[i] = keccak256(abi.encode(oracle, oracle.target.codehash));
        }

        bytes32 feeConfigurationHash = _feeConfigurationHash(well);
        bytes32 implementationCodeHash = _implementationCodeHash(well, d.aquifer);
        bytes32 definitionHash = keccak256(
            abi.encode(
                keccak256(abi.encode(d.tokens, d.wellFunction, d.pumps, d.wellData, d.aquifer)),
                feeConfigurationHash
            )
        );
        bytes32 curveCodeHash = d.wellFunction.target.codehash;
        bytes32 componentCodeHash = keccak256(
            abi.encode(
                well.codehash,
                tokenCodeHashes,
                oracleConfigurationHashes,
                curveCodeHash,
                pumpCodeHashes,
                d.aquifer.codehash,
                implementationCodeHash
            )
        );
        hash = keccak256(abi.encode(block.chainid, well, definitionHash, componentCodeHash));
        hint = d.wellFunction.data.length == 0 &&
            (curveCodeHash == Curve.CP2_RUNTIME_HASH ||
                curveCodeHash == Curve.PRODUCTION_CP2_RUNTIME_HASH)
            ? CHEAP_CP2
            : EXPENSIVE;
    }

    function _feeConfigurationHash(address well) private view returns (bytes32) {
        // Keep dependency failure precedence: protocol, token, swap fee, then settings.
        address protocol = IPintoFeeWell(well).pintoProtocol();
        IERC20 token = IPintoFeeWell(well).pintoToken();
        uint256 swapFee = IPintoFeeWell(well).swapFeeBps();
        IPintoFeeSettings settings = IPintoFeeWell(well).feeSettings();
        return
            keccak256(
                abi.encode(
                    protocol,
                    token,
                    swapFee,
                    address(settings),
                    address(settings).codehash,
                    settings.versionForWell(well)
                )
            );
    }

    function _implementationCodeHash(address well, address aquifer) private view returns (bytes32) {
        address aquiferImplementation = IAquifer(aquifer).wellImplementation(well);
        address proxyImplementation = IPintoFeeWell(well).pintoWellImplementation();
        address feeWellImplementation = proxyImplementation == address(0)
            ? aquiferImplementation
            : IAquifer(aquifer).wellImplementation(proxyImplementation);
        return
            keccak256(
                abi.encode(
                    aquiferImplementation,
                    aquiferImplementation.codehash,
                    proxyImplementation,
                    proxyImplementation.codehash,
                    feeWellImplementation,
                    feeWellImplementation.codehash
                )
            );
    }
}
