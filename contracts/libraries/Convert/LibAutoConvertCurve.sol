// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {IInstantaneousPump} from "contracts/interfaces/basin/pumps/IInstantaneousPump.sol";
import {LibWell} from "contracts/libraries/Well/LibWell.sol";
import {LibAutoConvertEconomicPolicy as EconomicPolicy} from "contracts/libraries/Convert/LibAutoConvertEconomicPolicy.sol";
import {LibAutoConvertStable2 as StableMath} from "contracts/libraries/Convert/LibAutoConvertStable2.sol";
import {LibSiloRedemption} from "contracts/libraries/Silo/LibSiloRedemption.sol";

/// @dev Deliberately pinned implementations, not a generic permissionless curve adapter.
library LibAutoConvertCurve {
    uint8 internal constant CP2 = 1;
    uint8 internal constant STABLE2 = 2;
    bytes32 internal constant CP2_RUNTIME_HASH =
        0x8a97fd37e8808e15a534944b49303c65b13dee726a61435ae171104f49cdb373;
    bytes32 internal constant PRODUCTION_CP2_RUNTIME_HASH =
        0xb25e8301a3aa8e3cbe2fb6c89124c06117c541f8f66fce16f8efb543983d0671;
    // Base Stable2 v1.1.0, A=100/100, production LUT immutable. Independently
    // reproduced with solc 0.8.26 / optimizer 600 / Paris, including metadata.
    // Not admitted: its integer loops can revert on a period-2 oscillation.
    // InitPintoFeeWells replaces it with PintoStable2 during the fee upgrade.
    bytes32 internal constant LEGACY_STABLE2_RUNTIME_HASH =
        0xd9cb34cd9c2db57f92aca0cedb6ccac9336ba89b9d687c8c5b9d7fceec98731a;
    // Production Stable2 lookup table, A=100 with precision 100 (A=1).
    address internal constant STABLE2_LOOKUP_TABLE = 0xBA510A1Eb7262853CdF910dB2f6E4d1EE9457196;
    uint256 internal constant STABLE2_A = 100;

    /// @dev Linked-library boundary for the planner, keeping curve admission checks out of
    /// its EIP-170-constrained runtime. No Diamond selector is installed.
    function classify(address well) external view returns (uint8) {
        return kind(well);
    }

    function kind(address well) internal view returns (uint8) {
        Call memory f = IWell(well).wellFunction();
        bytes32 hash = f.target.codehash;
        if (
            (hash == CP2_RUNTIME_HASH || hash == PRODUCTION_CP2_RUNTIME_HASH) && f.data.length == 0
        ) {
            return CP2;
        }
        if (
            isPintoStable2(f.target) &&
            keccak256(f.data) == keccak256(abi.encode(uint256(6), uint256(6)))
        ) {
            IERC20[] memory tokens = IWell(well).tokens();
            if (
                tokens.length == 2 &&
                IERC20Metadata(address(tokens[0])).decimals() == 6 &&
                IERC20Metadata(address(tokens[1])).decimals() == 6
            ) return STABLE2;
        }
        return 0;
    }

    /// @dev Non-reverting variant of `kind(well)` for Sunrise/maintenance recovery checks that must
    /// never revert ordinary Sunrise if a Well's curve or token metadata reverts or returns
    /// malformed/corrupt ABI bytes.
    function tryKind(address well) internal view returns (uint8 curve, bool ok) {
        (address target, bool emptyData, bool isStable66Data, bool wfOk) = _tryWellFunction(well);
        if (!wfOk) return (0, false);

        bytes32 hash = target.codehash;
        if ((hash == CP2_RUNTIME_HASH || hash == PRODUCTION_CP2_RUNTIME_HASH) && emptyData) {
            return (CP2, true);
        }
        if (isStable66Data && isPintoStable2(target)) {
            (address t0, address t1, bool tokensOk) = _tryTwoTokens(well);
            if (!tokensOk) return (0, false);
            (uint256 d0, bool d0Ok) = _tryDecimals(t0);
            if (!d0Ok) return (0, false);
            (uint256 d1, bool d1Ok) = _tryDecimals(t1);
            if (!d1Ok) return (0, false);
            if (d0 == 6 && d1 == 6) return (STABLE2, true);
            return (0, true);
        }
        return (0, true);
    }

    function _tryWellFunction(
        address well
    ) private view returns (address target, bool emptyData, bool isStable66Data, bool ok) {
        (bool callOk, bytes memory ret) = _boundedStaticCall(
            well,
            abi.encodeWithSelector(IWell.wellFunction.selector),
            100_000,
            512
        );
        if (!callOk || ret.length < 128) return (address(0), false, false, false);

        uint256 structOffset = _readWord(ret, 0);
        if (structOffset > ret.length - 64) return (address(0), false, false, false);

        uint256 rawTarget = _readWord(ret, structOffset);
        if (rawTarget >> 160 != 0) return (address(0), false, false, false);
        target = address(uint160(rawTarget));

        uint256 dataRelOffset = _readWord(ret, structOffset + 32);
        if (dataRelOffset > ret.length - structOffset - 32) {
            return (address(0), false, false, false);
        }
        uint256 dataPos = structOffset + dataRelOffset;
        uint256 dataLen = _readWord(ret, dataPos);
        if (dataLen > ret.length - dataPos - 32) return (address(0), false, false, false);

        emptyData = dataLen == 0;
        isStable66Data =
            dataLen == 64 &&
            _readWord(ret, dataPos + 32) == 6 &&
            _readWord(ret, dataPos + 64) == 6;
        ok = true;
    }

    function _tryTwoTokens(
        address well
    ) private view returns (address t0, address t1, bool ok) {
        (bool callOk, bytes memory ret) = _boundedStaticCall(
            well,
            abi.encodeWithSelector(IWell.tokens.selector),
            100_000,
            256
        );
        if (!callOk || ret.length < 128) return (address(0), address(0), false);

        uint256 arrOffset = _readWord(ret, 0);
        if (arrOffset > ret.length - 96) return (address(0), address(0), false);

        uint256 len = _readWord(ret, arrOffset);
        if (len != 2) return (address(0), address(0), false);

        uint256 raw0 = _readWord(ret, arrOffset + 32);
        uint256 raw1 = _readWord(ret, arrOffset + 64);
        if ((raw0 >> 160) != 0 || (raw1 >> 160) != 0) return (address(0), address(0), false);
        return (address(uint160(raw0)), address(uint160(raw1)), true);
    }

    function _tryDecimals(address token) private view returns (uint256 d, bool ok) {
        bytes4 sel = IERC20Metadata.decimals.selector;
        assembly {
            mstore(0x00, sel)
            let success := staticcall(50000, token, 0x00, 0x04, 0x00, 0x20)
            if and(success, eq(returndatasize(), 0x20)) {
                let raw := mload(0x00)
                if iszero(gt(raw, 0xff)) {
                    d := raw
                    ok := 1
                }
            }
        }
    }

    function _boundedStaticCall(
        address target,
        bytes memory callData,
        uint256 gasLimit,
        uint256 maxRetBytes
    ) private view returns (bool ok, bytes memory ret) {
        assembly {
            let success := staticcall(
                gasLimit,
                target,
                add(callData, 0x20),
                mload(callData),
                0,
                0
            )
            let size := returndatasize()
            if and(success, iszero(gt(size, maxRetBytes))) {
                ok := 1
                ret := mload(0x40)
                mstore(ret, size)
                let dst := add(ret, 0x20)
                returndatacopy(dst, 0, size)
                mstore(0x40, add(dst, and(add(size, 0x1f), not(0x1f))))
            }
        }
    }

    function _readWord(bytes memory data, uint256 byteOffset) private pure returns (uint256 w) {
        assembly {
            w := mload(add(add(data, 0x20), byteOffset))
        }
    }

    /// @dev PintoStable2 on the production lookup table. A bounded static call with raw word
    /// comparison so a CP2, unrelated function, or malformed return data simply returns false
    /// without ever reverting caller-side ABI decoding.
    function isPintoStable2(address target) internal view returns (bool matches) {
        bytes4 sel = bytes4(keccak256("pintoStable2()"));
        uint256 expectedTable = uint256(uint160(STABLE2_LOOKUP_TABLE));
        uint256 expectedA = STABLE2_A;
        assembly {
            mstore(0x00, sel)
            let ok := staticcall(20000, target, 0x00, 0x04, 0x00, 0x40)
            if and(ok, eq(returndatasize(), 0x40)) {
                matches := and(eq(mload(0x00), expectedTable), eq(mload(0x20), expectedA))
            }
        }
    }

    /// @dev External library boundary lets Sunrise invalidate only the Auto Convert
    /// observation if curve/domain/oracle pricing fails. No Diamond selector is installed.
    function observationPrice(
        address well,
        uint256 x,
        uint256 y,
        uint256 lookback
    ) external view returns (uint256) {
        if (x <= 1 || y <= 1) return 0;
        uint8 curve = kind(well);
        if (curve == 0) return 0;
        (uint256[] memory ratios, uint256 beanIndex, bool valid) = LibWell.getRatiosAndBeanIndex(
            IWell(well).tokens(),
            lookback
        );
        if (!valid || beanIndex != 0 || ratios[1] == 0) return 0;
        if (curve == STABLE2) {
            (, uint256 rate) = StableMath.priceBounds(x, y);
            uint256 pairedUsdWad = Math.mulDiv(ratios[0], 1e18, ratios[1], Math.Rounding.Ceil);
            return Math.mulDiv(rate, pairedUsdWad, 1e30, Math.Rounding.Ceil);
        }
        uint256 pegBeanReserve = Math.mulDiv(y, ratios[0], ratios[1], Math.Rounding.Ceil);
        return Math.mulDiv(pegBeanReserve, 1e6, x, Math.Rounding.Ceil);
    }

    /// @dev Multi Flow's "instantaneous" interface returns geometric EMA reserves,
    /// not spot balances. Use the same configured first pump as the price oracle.
    /// Returns empty array when invalid so the caller can revert with its typed error.
    function readEmaReserves(address well) external view returns (uint256[] memory reserves) {
        Call[] memory pumps = IWell(well).pumps();
        if (pumps.length == 0) return new uint256[](0);
        reserves = IInstantaneousPump(pumps[0].target).readInstantaneousReserves(
            well,
            pumps[0].data
        );
        if (
            reserves.length != 2 ||
            reserves[0] <= 1 ||
            reserves[1] <= 1 ||
            reserves[0] > type(uint128).max ||
            reserves[1] > type(uint128).max
        ) return new uint256[](0);
    }

    /// @dev Computes a Well's local price ceiling, undoing any live upward reserve-price
    /// displacement from fee-exempt LP->Pinto redemptions (capped at the compounded actual
    /// exempt-exit factor). Persists across Seasons while displacement remains
    /// unresolved and automatically clears once live reserves return to or below `refPriceWad`.
    function localLimit(
        address well,
        uint256 price,
        uint256 beanReserve,
        uint256 pairedReserve,
        bool floorPlanning
    ) external view returns (uint256 limit) {
        limit = Math.mulDiv(price, 10_000 + EconomicPolicy.maxStepBps(), 10_000);
        if (!floorPlanning) {
            uint256 factorWad = LibSiloRedemption.exemptPriceFactorWad(
                well,
                beanReserve,
                pairedReserve
            );
            if (factorWad > 1e18) {
                limit = Math.mulDiv(limit, 1e18, factorWad);
            }
        }
    }
}
