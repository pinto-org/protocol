// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {IAutoConvertEvents as Events} from "contracts/interfaces/IAutoConvertEvents.sol";

import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {SiloRedemption, WhitelistStatus} from "contracts/beanstalk/storage/System.sol";
import {ISiloRedemption} from "contracts/interfaces/ISiloRedemption.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {IWell} from "contracts/interfaces/basin/IWell.sol";
import {IInstantaneousPump} from "contracts/interfaces/basin/pumps/IInstantaneousPump.sol";
import {ICappedReservesPump} from "contracts/interfaces/basin/pumps/ICappedReservesPump.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LibTokenSilo} from "./LibTokenSilo.sol";
import {LibGerminate} from "./LibGerminate.sol";
import {LibAutoConvertCurve} from "contracts/libraries/Convert/LibAutoConvertCurve.sol";
import {LibAutoConvertStable2 as StableMath} from "contracts/libraries/Convert/LibAutoConvertStable2.sol";

library LibSiloRedemption {
    // One packed namespace slot, independent of deposit count and X. Never change
    // the existing policy getter's ABI or repurpose its threshold field.
    bytes32 internal constant EMA_SLOT =
        bytes32(uint256(keccak256("pinto.silo.redemption.ema.v1")) - 1);
    bytes32 internal constant EXEMPT_PRICE_MOVE_SLOT =
        bytes32(uint256(keccak256("pinto.silo.redemption.exempt.move.v1")) - 1);
    uint256 internal constant EMA_PRECISION = 1e18;
    uint256 internal constant MAX_EXEMPT_FACTOR_WAD = type(uint128).max;

    struct EmaState {
        uint128 meanScaled;
        uint32 lastSeason;
        uint16 activeSeasons;
        uint16 configuredSeasons;
    }

    struct ExemptMove {
        uint256 refPriceWad; // Lowest unrecovered pre-redemption reserve price (WAD); 0 = inactive.
        uint256 cumFactorWad; // Compounded product of actual upward exempt-exit moves (WAD, >= 1e18).
        uint64 recordedTimestamp; // Timestamp of latest exempt move; blocks same-block clearing.
    }

    struct ExemptPriceMoveStorage {
        mapping(address well => ExemptMove) moveByWell;
    }

    function emaState() internal pure returns (EmaState storage e) {
        bytes32 slot = EMA_SLOT;
        assembly {
            e.slot := slot
        }
    }

    function _exemptMoveStorage() private pure returns (ExemptPriceMoveStorage storage s) {
        bytes32 slot = EXEMPT_PRICE_MOVE_SLOT;
        assembly {
            s.slot := slot
        }
    }

    /**
     * @notice Record the pre-redemption reserve-only curve price and compounded upward factor
     * for a fee-exempt LP->Pinto redemption that pushes the Well's marginal price upward.
     * @dev Persists across Seasons until live reserves actually revert to or below `refPriceWad`,
     * while capping the charged factor at the compounded product of actual exempt-exit moves so
     * a dust exit followed by ordinary organic buying never confiscates Auto Convert headroom.
     */
    function recordPintoRedemptionMove(
        address well,
        uint256[] memory reservesBefore,
        uint256[] memory reservesAfter
    ) external {
        if (
            reservesBefore.length != 2 ||
            reservesAfter.length != 2 ||
            reservesBefore[0] == 0 ||
            reservesBefore[1] == 0 ||
            reservesAfter[0] == 0 ||
            reservesAfter[1] == 0
        ) return;

        uint256 beforePriceWad = _reservePriceWad(well, reservesBefore[0], reservesBefore[1]);
        if (beforePriceWad == 0) return;
        uint256 afterPriceWad = _reservePriceWad(well, reservesAfter[0], reservesAfter[1]);
        uint256 stepFactorWad;
        if (afterPriceWad != 0) {
            if (afterPriceWad <= beforePriceWad) return;
            (uint256 rawStep, bool stepOk) = _tryMulDivCeil(
                afterPriceWad,
                EMA_PRECISION,
                beforePriceWad
            );
            stepFactorWad = (!stepOk || rawStep > MAX_EXEMPT_FACTOR_WAD)
                ? MAX_EXEMPT_FACTOR_WAD
                : rawStep;
        } else {
            if (reservesAfter[0] >= reservesBefore[0]) return;
            stepFactorWad = MAX_EXEMPT_FACTOR_WAD;
        }

        ExemptMove storage move = _exemptMoveStorage().moveByWell[well];
        uint256 prevRef = move.refPriceWad;
        if (prevRef == 0 || beforePriceWad <= prevRef) {
            // No active displacement, or live reserves had already reverted to/below prior ref.
            move.refPriceWad = beforePriceWad;
            move.cumFactorWad = stepFactorWad;
            move.recordedTimestamp = uint64(block.timestamp);
            return;
        }

        uint256 prevCum = move.cumFactorWad;
        if (prevCum < EMA_PRECISION) prevCum = EMA_PRECISION;
        (uint256 gapFactorWad, bool gapOk) = _tryMulDivCeil(beforePriceWad, EMA_PRECISION, prevRef);
        if (gapOk && gapFactorWad <= prevCum) {
            // Within prior exempt displacement (split exit or partial arbitrage): retain the
            // original lower reference and compound from the active remaining gap.
            move.cumFactorWad = _mulFactorCeil(gapFactorWad, stepFactorWad);
        } else {
            // Organic buying rallied price above `prevRef * prevCum`: keep the full unrecovered
            // exempt factor `prevCum` while rebasing `refPriceWad` to the organic level so future
            // arbitrage only needs to undo exempt moves, not unrelated prior organic rallies.
            uint256 rebasedRef = Math.mulDiv(beforePriceWad, EMA_PRECISION, prevCum);
            move.refPriceWad = rebasedRef == 0 ? 1 : rebasedRef;
            move.cumFactorWad = _mulFactorCeil(prevCum, stepFactorWad);
        }
        move.recordedTimestamp = uint64(block.timestamp);
    }

    /**
     * @notice Returns `min(cumFactorWad, ceil(liveReservePrice / refReservePrice * 1e18))` when
     * an unresolved fee-exempt LP->Pinto displacement is active on `well` and the Well's live
     * reserve-only curve price remains above `refPriceWad`; returns `1e18` once live reserves
     * return to or below `refPriceWad`.
     */
    function exemptPriceFactorWad(
        address well,
        uint256 beanReserve,
        uint256 pairedReserve
    ) internal view returns (uint256) {
        ExemptMove storage move = _exemptMoveStorage().moveByWell[well];
        uint256 refPriceWad = move.refPriceWad;
        if (refPriceWad == 0) return EMA_PRECISION;

        uint256 livePriceWad = _reservePriceWad(well, beanReserve, pairedReserve);
        if (livePriceWad == 0) return MAX_EXEMPT_FACTOR_WAD;
        if (livePriceWad <= refPriceWad) return EMA_PRECISION;

        uint256 cumFactorWad = move.cumFactorWad;
        if (cumFactorWad <= EMA_PRECISION) return EMA_PRECISION;
        (uint256 gapFactorWad, bool gapOk) = _tryMulDivCeil(
            livePriceWad,
            EMA_PRECISION,
            refPriceWad
        );
        return gapOk ? Math.min(cumFactorWad, gapFactorWad) : cumFactorWad;
    }

    function _mulFactorCeil(uint256 a, uint256 b) private pure returns (uint256) {
        if (a >= MAX_EXEMPT_FACTOR_WAD || b >= MAX_EXEMPT_FACTOR_WAD) {
            return MAX_EXEMPT_FACTOR_WAD;
        }
        uint256 product = Math.mulDiv(a, b, EMA_PRECISION, Math.Rounding.Ceil);
        return product > MAX_EXEMPT_FACTOR_WAD ? MAX_EXEMPT_FACTOR_WAD : product;
    }

    /// @notice Persists confirmed full or partial arbitrage recovery on `well` without ever
    /// reverting on reserve/curve/metadata failures (retains the record on failure).
    function reconcileExemptMove(address well) external {
        _reconcileExemptMove(well);
    }

    /// @notice Clears an active exempt-exit record after Auto Convert executes a nonzero leg on
    /// `well`. Because `localLimit` allows `lpAmount > 0` strictly when `factorWad < 1 + maxStepBps`
    /// and Auto Convert executes at most once per Season (`lastUsedObservationSeason`), the
    /// remaining exempt displacement has been paid out of this Season's step budget; clearing
    /// prevents Auto Convert's own legitimate price move from freezing subsequent Seasons.
    function consumeExemptMoveOnAutoConvert(address well) external {
        if (_exemptMoveStorage().moveByWell[well].refPriceWad != 0) {
            delete _exemptMoveStorage().moveByWell[well];
        }
    }

    function _reconcileExemptMove(address well) private {
        ExemptMove storage move = _exemptMoveStorage().moveByWell[well];
        uint256 refPriceWad = move.refPriceWad;
        if (refPriceWad == 0) return;
        // Never clear or ratchet in the same block/timestamp as the exempt move itself.
        if (block.timestamp <= move.recordedTimestamp) return;

        // Require live spot reserves AND manipulation-resistant pump reserves (EMA + capped)
        // to agree on recovery before clearing/ratcheting so a same-tx flash-sell + buyback
        // cannot erase an active exempt-move charge.
        (uint256 effectivePriceWad, bool ok) = _tryReconcileEffectivePriceWad(well);
        if (!ok || effectivePriceWad == 0) return;

        if (effectivePriceWad <= refPriceWad) {
            delete _exemptMoveStorage().moveByWell[well];
            return;
        }

        (uint256 effectiveGapWad, bool gapOk) = _tryMulDivCeil(
            effectivePriceWad,
            EMA_PRECISION,
            refPriceWad
        );
        if (!gapOk) return;
        if (effectiveGapWad <= EMA_PRECISION) {
            delete _exemptMoveStorage().moveByWell[well];
        } else if (effectiveGapWad < move.cumFactorWad) {
            move.cumFactorWad = effectiveGapWad;
        }
    }

    function _tryReconcileEffectivePriceWad(
        address well
    ) private view returns (uint256 effectivePriceWad, bool ok) {
        (uint8 curve, bool kindOk) = LibAutoConvertCurve.tryKind(well);
        if (!kindOk || (curve != LibAutoConvertCurve.CP2 && curve != LibAutoConvertCurve.STABLE2)) {
            return (0, false);
        }

        (uint256 livePriceWad, bool liveOk) = _tryLivePriceWad(curve, well);
        if (!liveOk) return (0, false);

        (uint256 pumpPriceWad, bool pumpOk) = _tryPumpEffectivePriceWad(curve, well);
        if (!pumpOk) return (0, false);

        effectivePriceWad = Math.max(livePriceWad, pumpPriceWad);
        ok = true;
    }

    function _tryPumpEffectivePriceWad(
        uint8 curve,
        address well
    ) private view returns (uint256 pumpPriceWad, bool ok) {
        (address pumpTarget, bytes memory pumpData, bool found) = _tryFirstPump(well);
        if (!found) return (0, false);

        uint256 emaPriceWad;
        (emaPriceWad, ok) = _tryPumpPriceWad(
            curve,
            pumpTarget,
            IInstantaneousPump.readInstantaneousReserves.selector,
            well,
            pumpData
        );
        if (!ok) return (0, false);

        uint256 capPriceWad;
        (capPriceWad, ok) = _tryPumpPriceWad(
            curve,
            pumpTarget,
            ICappedReservesPump.readCappedReserves.selector,
            well,
            pumpData
        );
        if (!ok) return (0, false);

        pumpPriceWad = Math.max(emaPriceWad, capPriceWad);
    }

    function _tryLivePriceWad(
        uint8 curve,
        address well
    ) private view returns (uint256 priceWad, bool ok) {
        (uint256 r0, uint256 r1, bool rOk) = _tryGetReserves(well);
        if (!rOk) return (0, false);
        priceWad = _reservePriceForCurve(curve, r0, r1);
        ok = priceWad != 0;
    }

    function _tryPumpPriceWad(
        uint8 curve,
        address pumpTarget,
        bytes4 selector,
        address well,
        bytes memory pumpData
    ) private view returns (uint256 priceWad, bool ok) {
        (uint256 r0, uint256 r1, bool rOk) = _tryReadPumpReserves(
            pumpTarget,
            selector,
            well,
            pumpData
        );
        if (!rOk) return (0, false);
        priceWad = _reservePriceForCurve(curve, r0, r1);
        ok = priceWad != 0;
    }

    function _tryGetReserves(
        address well
    ) private view returns (uint256 r0, uint256 r1, bool ok) {
        (bool callOk, bytes memory ret) = _boundedStaticCall(
            well,
            abi.encodeWithSelector(IWell.getReserves.selector),
            100_000,
            256
        );
        if (!callOk) return (0, 0, false);
        return _decodeTwoPositiveUint256s(ret);
    }

    function _tryReadPumpReserves(
        address pumpTarget,
        bytes4 selector,
        address well,
        bytes memory pumpData
    ) private view returns (uint256 r0, uint256 r1, bool ok) {
        (bool callOk, bytes memory ret) = _boundedStaticCall(
            pumpTarget,
            abi.encodeWithSelector(selector, well, pumpData),
            1_500_000,
            256
        );
        if (!callOk) return (0, 0, false);
        return _decodeTwoPositiveUint256s(ret);
    }

    function _tryFirstPump(
        address well
    ) private view returns (address pumpTarget, bytes memory pumpData, bool ok) {
        (bool callOk, bytes memory ret) = _boundedStaticCall(
            well,
            abi.encodeWithSelector(IWell.pumps.selector),
            100_000,
            4096
        );
        if (!callOk || ret.length < 192) return (address(0), "", false);

        uint256 arrOffset = _readWord(ret, 0);
        if (arrOffset > ret.length - 96) return (address(0), "", false);
        uint256 arrLen = _readWord(ret, arrOffset);
        uint256 elem0Head = arrOffset + 32;
        if (arrLen == 0 || arrLen > (ret.length - elem0Head) / 32) {
            return (address(0), "", false);
        }

        uint256 elem0RelOffset = _readWord(ret, elem0Head);
        if (elem0RelOffset > ret.length - elem0Head - 64) return (address(0), "", false);
        uint256 elem0Pos = elem0Head + elem0RelOffset;

        uint256 rawTarget = _readWord(ret, elem0Pos);
        if (rawTarget >> 160 != 0) return (address(0), "", false);
        pumpTarget = address(uint160(rawTarget));
        if (pumpTarget == address(0)) return (address(0), "", false);

        uint256 dataRelOffset = _readWord(ret, elem0Pos + 32);
        if (dataRelOffset > ret.length - elem0Pos - 32) return (address(0), "", false);
        uint256 dataPos = elem0Pos + dataRelOffset;

        uint256 dataLen = _readWord(ret, dataPos);
        if (dataLen > ret.length - dataPos - 32) return (address(0), "", false);

        pumpData = new bytes(dataLen);
        uint256 srcOffset = dataPos + 32;
        for (uint256 i; i < dataLen; ++i) {
            pumpData[i] = ret[srcOffset + i];
        }
        ok = true;
    }

    function _decodeTwoPositiveUint256s(
        bytes memory data
    ) private pure returns (uint256 r0, uint256 r1, bool ok) {
        if (data.length < 128) return (0, 0, false);
        uint256 offset = _readWord(data, 0);
        if (offset > data.length - 96) return (0, 0, false);
        if (_readWord(data, offset) != 2) return (0, 0, false);
        r0 = _readWord(data, offset + 32);
        r1 = _readWord(data, offset + 64);
        if (r0 == 0 || r1 == 0 || r0 > type(uint128).max || r1 > type(uint128).max) {
            return (0, 0, false);
        }
        ok = true;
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

    function _reservePriceWad(
        address well,
        uint256 beanReserve,
        uint256 pairedReserve
    ) private view returns (uint256) {
        if (beanReserve == 0 || pairedReserve == 0) return 0;
        return _reservePriceForCurve(LibAutoConvertCurve.kind(well), beanReserve, pairedReserve);
    }

    function _reservePriceForCurve(
        uint8 curve,
        uint256 beanReserve,
        uint256 pairedReserve
    ) private pure returns (uint256) {
        if (beanReserve == 0 || pairedReserve == 0) return 0;
        if (curve == LibAutoConvertCurve.STABLE2) {
            if (StableMath.supportsReserves(beanReserve, pairedReserve)) {
                (, uint256 upperWad) = StableMath.priceBounds(beanReserve, pairedReserve);
                return upperWad;
            }
            // Outside Stable2's narrower Auto Convert domain on the Bean-heavy (low-price) side:
            // for x > y on A=1 Stable2, marginal price strictly exceeds y / x and converges to it.
            // Using floor(y * 1e18 / x) (clamped >= 1) gives a strictly conservative, strictly
            // monotone reference across the domain boundary so crossing into the executable domain
            // is always recorded and recovers cleanly if reserves return outside on the Bean-heavy side.
            if (beanReserve > pairedReserve) {
                (uint256 lowerBound, bool lowerOk) = _tryMulDivFloor(
                    pairedReserve,
                    EMA_PRECISION,
                    beanReserve
                );
                if (!lowerOk) return 0;
                return lowerBound == 0 ? 1 : lowerBound;
            }
            return 0;
        }
        (uint256 cpPrice, bool ok) = _tryMulDivFloor(pairedReserve, EMA_PRECISION, beanReserve);
        if (!ok) return 0;
        return cpPrice == 0 ? 1 : cpPrice;
    }

    function _mul512High(uint256 x, uint256 y) private pure returns (uint256 high) {
        assembly {
            let mm := mulmod(x, y, not(0))
            let low := mul(x, y)
            high := sub(sub(mm, low), lt(mm, low))
        }
    }

    function _tryMulDivFloor(
        uint256 x,
        uint256 y,
        uint256 d
    ) private pure returns (uint256 result, bool ok) {
        if (d <= _mul512High(x, y)) return (0, false);
        return (Math.mulDiv(x, y, d), true);
    }

    function _tryMulDivCeil(
        uint256 x,
        uint256 y,
        uint256 d
    ) private pure returns (uint256 result, bool ok) {
        if (d <= _mul512High(x, y)) return (0, false);
        result = Math.mulDiv(x, y, d);
        if (mulmod(x, y, d) > 0) {
            if (result == type(uint256).max) return (0, false);
            unchecked {
                ++result;
            }
        }
        ok = true;
    }

    /// @dev Governance initializer only; no facet exposes this function.
    function initialize(address[] calldata wells) internal {
        AppStorage storage s = LibAppStorage.diamondStorage();
        SiloRedemption storage policy = s.sys.siloRedemption;
        if (policy.minGrownStalkPerBdv != 0)
            revert ISiloRedemption.SiloRedemptionAlreadyInitialized();
        if (wells.length == 0) revert ISiloRedemption.SiloRedemptionInvalidBatch();
        // Pinto contributes once alongside each enabled LP deposit type.
        uint256 total = LibTokenSilo.stalkEarnedPerSeason(s.sys.bean);
        for (uint256 i; i < wells.length; ++i) {
            address well = wells[i];
            if (policy.wells[well] || !isWhitelistedWell(well)) {
                revert ISiloRedemption.SiloRedemptionInvalidWell(well);
            }
            validateProtocol(well);
            uint256 rate = LibTokenSilo.stalkEarnedPerSeason(well);
            if (rate == 0) revert ISiloRedemption.SiloRedemptionInvalidWell(well);
            total += rate;
            policy.wells[well] = true;
            emit Events.SiloRedemptionWellEnabled(well);
        }
        EmaState storage e = emaState();
        e.meanScaled = uint128((total * EMA_PRECISION) / (wells.length + 1));
        e.activeSeasons = 24;
        e.configuredSeasons = 24;
        e.lastSeason = s.sys.season.current;
        policy.minGrownStalkPerBdv = uint96(
            Math.ceilDiv(uint256(e.meanScaled) * 24, EMA_PRECISION)
        );
        policy.initializedSeason = s.sys.season.current;
        emit ISiloRedemption.SiloRedemptionInitialized(
            policy.minGrownStalkPerBdv,
            policy.initializedSeason
        );
    }

    /// @dev Called once by ordinary Sunrise, before the Seed Gauge changes rates.
    /// A delayed Sunrise still completes one Season; it must not invent observations.
    function stepEma() external {
        AppStorage storage s = LibAppStorage.diamondStorage();
        EmaState storage e = emaState();
        if (e.configuredSeasons == 0 || e.lastSeason == s.sys.season.current) return;
        uint256 total;
        uint256 count;
        WhitelistStatus[] storage statuses = s.sys.silo.whitelistStatuses;
        for (uint256 i; i < statuses.length; ++i) {
            WhitelistStatus storage status = statuses[i];
            if (
                status.isWhitelisted &&
                status.isWhitelistedWell &&
                s.sys.siloRedemption.wells[status.token]
            ) {
                total += LibTokenSilo.stalkEarnedPerSeason(status.token);
                ++count;
            }
            // Reconcile any active exempt-exit record even if redemption was disabled or the Well
            // was de-whitelisted so old records are never stranded across Sunrises.
            if (_exemptMoveStorage().moveByWell[status.token].refPriceWad != 0) {
                _reconcileExemptMove(status.token);
            }
        }
        uint256 x = e.configuredSeasons;
        // With no enabled whitelisted Wells, no mean exists. Hold the EMA rather
        // than inserting a zero observation or preventing ordinary Sunrise.
        if (count != 0) {
            uint256 seasonalMean = ((total + LibTokenSilo.stalkEarnedPerSeason(s.sys.bean)) *
                EMA_PRECISION) / (count + 1);
            // uint40 rates * 1e18 * uint16 X fit comfortably in uint256;
            // the convex mean stays below uint40.max * 1e18 and fits uint128.
            e.meanScaled = uint128(((x - 1) * uint256(e.meanScaled) + seasonalMean) / x);
        }
        e.activeSeasons = uint16(x);
        e.lastSeason = s.sys.season.current;
        uint96 threshold = uint96(Math.ceilDiv(uint256(e.meanScaled) * x, EMA_PRECISION));
        s.sys.siloRedemption.minGrownStalkPerBdv = threshold;
        emit ISiloRedemption.SiloRedemptionEmaUpdated(
            s.sys.season.current,
            e.meanScaled,
            uint16(x),
            threshold
        );
    }

    function isWhitelistedWell(address well) internal view returns (bool) {
        WhitelistStatus[] storage statuses = LibAppStorage
            .diamondStorage()
            .sys
            .silo
            .whitelistStatuses;
        for (uint256 i; i < statuses.length; ++i) {
            if (statuses[i].token == well)
                return statuses[i].isWhitelisted && statuses[i].isWhitelistedWell;
        }
        return false;
    }

    function enabled(address well) internal view returns (bool) {
        return
            LibAppStorage.diamondStorage().sys.siloRedemption.wells[well] &&
            isWhitelistedWell(well);
    }

    function validateProtocol(address well) internal view {
        if (
            IPintoFeeWell(well).pintoProtocol() != address(this) ||
            address(IPintoFeeWell(well).pintoToken()) != LibAppStorage.diamondStorage().sys.bean
        ) revert ISiloRedemption.SiloRedemptionInvalidWell(well);
    }

    /// @dev Eligibility belongs to each exact crate, never the account's aggregate Stalk.
    /// Sorted, unique stems keep quotes honest for duplicates without an O(n^2) lookup.
    function validateBatch(
        address account,
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts
    ) internal view returns (uint256 lpAmount) {
        validateWell(well);
        return validateDeposits(account, well, stems, amounts);
    }

    function validatePintoBatch(
        address account,
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts
    ) internal view returns (uint256 pintoAmount) {
        validateWell(well);
        return validateDeposits(account, LibAppStorage.diamondStorage().sys.bean, stems, amounts);
    }

    function validateWell(address well) private view {
        uint96 threshold = LibAppStorage.diamondStorage().sys.siloRedemption.minGrownStalkPerBdv;
        if (threshold == 0 || !enabled(well))
            revert ISiloRedemption.SiloRedemptionInvalidWell(well);
        validateProtocol(well);
    }

    function validateDeposits(
        address account,
        address token,
        int96[] calldata stems,
        uint256[] calldata amounts
    ) private view returns (uint256 totalAmount) {
        uint96 threshold = LibAppStorage.diamondStorage().sys.siloRedemption.minGrownStalkPerBdv;
        if (stems.length == 0 || stems.length != amounts.length)
            revert ISiloRedemption.SiloRedemptionInvalidBatch();
        LibGerminate.GermStem memory germ = LibGerminate.getGerminatingStem(token);
        for (uint256 i; i < stems.length; ++i) {
            if (amounts[i] == 0 || (i > 0 && stems[i - 1] >= stems[i])) {
                revert ISiloRedemption.SiloRedemptionInvalidBatch();
            }
            (uint256 balance, uint256 bdv) = LibTokenSilo.getDeposit(account, token, stems[i]);
            if (
                amounts[i] > balance ||
                bdv == 0 ||
                stems[i] >= germ.germinatingStem ||
                LibTokenSilo.eligibleGrownStalkForDeposit(account, token, stems[i]) / bdv <
                threshold
            ) revert ISiloRedemption.SiloRedemptionIneligibleDeposit(stems[i]);
            totalAmount += amounts[i];
        }
    }
}
