// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibAutoConvertEconomicPolicy as EconomicPolicy} from "./LibAutoConvertEconomicPolicy.sol";

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AutoConvert} from "contracts/beanstalk/storage/System.sol";
import {LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {LibWell} from "contracts/libraries/Well/LibWell.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {IBeanstalkWellFunction} from "contracts/interfaces/basin/IBeanstalkWellFunction.sol";
import {LibAutoConvertWellSafety as Safety} from "contracts/libraries/Convert/LibAutoConvertWellSafety.sol";
import {LibAutoConvertStable2 as StableMath} from "contracts/libraries/Convert/LibAutoConvertStable2.sol";
import {AUTO_CONVERT_BPS} from "contracts/libraries/Convert/AutoConvertConstants.sol";

/// @dev Linked separately to keep the common safety library deployable. Imports
/// Safety for memory types/errors only: there is no reverse runtime library call.
/// Entrypoints are library-only; none may be installed as Diamond selectors.
library LibAutoConvertStable2Policy {
    uint256 private constant WAD = 1e18;
    uint256 private constant PPM = 1e6;
    uint256 private constant SEARCH_STEPS = 32;
    // Initial LP bracket width in units of the bisection's final resolution.
    uint256 private constant BRACKET_RESOLUTIONS = 64;
    // 64 * (2^26 - 1) resolutions span the whole [0, upper] range.
    uint256 private constant BRACKET_EXPANSIONS = 26;

    struct Limits {
        uint256 minimumX;
        bool applyLpCeiling;
    }

    struct Rates {
        uint256 liveLow;
        uint256 liveHigh;
        StableMath.ReserveContext live;
    }

    /// @dev Common policy/configuration/oracle validation happens in Safety.
    /// The context is consumed in the same view-only selection transaction.
    function load(
        address well,
        Safety.Market memory m,
        uint256[] memory emaReserves
    ) external view returns (Safety.Market memory) {
        m.stable = true;
        (uint256 integerD, StableMath.ReserveContext memory liveContext) = StableMath
            .invariantAndReserveContext(m.beanReserve, m.pairedReserve);
        if (m.curveSupply != integerD) {
            revert Safety.AutoConvertWellUnsafe(well);
        }
        Rates memory r;
        r.live = liveContext;
        (r.liveLow, r.liveHigh) = StableMath.priceBounds(r.live);
        m.stableFairBeanBasis =
            m.beanReserve +
            Math.mulDiv(m.pairedReserve, WAD, r.liveLow, Math.Rounding.Ceil);
        _setPrices(m, r, well);
        // A floor model uses EMA reserves as its live reserves, so its live context already
        // holds the EMA low price bound and low invariant bound. Reuse only those low bounds;
        // the live high bound still supplies conservative current valuation.
        StableMath.ReserveContext memory emaContext = r.live;
        uint256 emaRate = r.liveLow;
        if (!m.floorModel) {
            emaContext = StableMath.reserveContext(emaReserves[0], emaReserves[1]);
            (emaRate, ) = StableMath.priceBounds(emaContext);
        }
        m.emaPriceWad = Math.mulDiv(emaRate, m.stablePairedUsdWad, WAD);
        m.emaCurveSupply = emaContext.lowD;
        if (m.emaPriceWad < WAD) {
            Safety.Market memory historical;
            historical.beanReserve = emaReserves[0];
            historical.pairedReserve = emaReserves[1];
            historical.curveSupply = m.emaCurveSupply;
            historical.totalSupply = m.totalSupply;
            historical.stablePairedUsdWad = m.stablePairedUsdWad;
            uint256 ceiling = Math.min(
                WAD,
                Math.mulDiv(
                    m.emaPriceWad,
                    AUTO_CONVERT_BPS + EconomicPolicy.maxStepBps(),
                    AUTO_CONVERT_BPS
                )
            );
            uint256 minimum = StableMath.minimumBeanReserve(
                emaContext,
                Math.mulDiv(ceiling, WAD, m.stablePairedUsdWad)
            );
            m.liquidityLpCeiling = Math.mulDiv(
                _priceCap(historical, m.totalSupply - 1, minimum),
                m.emaCurveSupply,
                m.curveSupply
            );
        }
        return m;
    }

    /// @dev Allocate the basket level first, then recognize only EMA depth.
    function retarget(
        address well,
        Safety.Market memory m,
        uint256 targetPriceWad
    ) external view returns (Safety.Market memory) {
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        m.minimumBeanReserve = targetPriceWad <= m.stableCurrentPriceWad
            ? m.beanReserve
            : minimumReserve(m, targetPriceWad);
        m.priceLpCeiling = m.minimumBeanReserve >= m.beanReserve
            ? 0
            : _priceCap(m, m.totalSupply - 1, m.minimumBeanReserve);
        m.stableLpCeiling = Math.min(
            Math.min(m.priceLpCeiling, m.liquidityLpCeiling),
            e.maxLpPerExecution[well]
        );
        return m;
    }

    function _setPrices(Safety.Market memory m, Rates memory r, address well) private view {
        (uint256[] memory ratios, uint256 beanIndex, bool valid) = LibWell.getRatiosAndBeanIndex(
            IWell(well).tokens()
        );
        if (!valid || beanIndex != 0 || ratios[1] == 0) revert Safety.AutoConvertWellUnsafe(well);
        // Do not assume USDC=$1. These ratios come from the independent paired-asset oracle.
        m.stablePairedUsdWad = Math.mulDiv(ratios[0], WAD, ratios[1], Math.Rounding.Ceil);
        m.stableCurrentPriceWad = Math.mulDiv(
            r.liveHigh,
            m.stablePairedUsdWad,
            WAD,
            Math.Rounding.Ceil
        );
        m.valuationPriceUsd = Math.ceilDiv(m.stableCurrentPriceWad, 1e12);
    }

    function minimumReserve(
        Safety.Market memory m,
        uint256 targetPriceWad
    ) public pure returns (uint256) {
        return
            StableMath.minimumBeanReserve(
                m.beanReserve,
                m.pairedReserve,
                Math.mulDiv(targetPriceWad, WAD, m.stablePairedUsdWad)
            );
    }

    function emptyPlan(Safety.Market memory m) public pure returns (Safety.Plan memory p) {
        p.currentPriceWad = m.stableCurrentPriceWad;
        p.postPriceWad = p.currentPriceWad;
    }

    function plan(
        address well,
        Safety.Market memory m,
        uint256 lpCap,
        uint256 minimumX
    ) external view returns (Safety.Plan memory p) {
        if (m.beanReserve <= minimumX || m.stableLpCeiling == 0) return emptyPlan(m);
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        Limits memory limits = Limits(minimumX, true);
        uint256 upper = Math.min(lpCap, m.stableLpCeiling);
        // Reuse the exact reserve computed by the accepted upper predicate. If it
        // fails, retain the original invalid-upper search without another solver call.
        uint256 acceptedPost = _postReserve(m, upper);
        bool acceptedUpper = Math.min(m.beanReserve, acceptedPost) >= minimumX;
        uint256 lower = acceptedUpper ? upper : _largestInvalidUpper(m, limits, upper);
        if (lower == 0 || lower < e.minLpPerExecution[well]) return emptyPlan(m);
        p = acceptedUpper ? _quoteAtReserve(m, lower, acceptedPost) : _quote(m, lower);
        if (
            p.beanAmount == 0 ||
            lower > m.stableLpCeiling ||
            m.beanReserve - p.beanAmount < minimumX
        ) {
            return emptyPlan(m);
        }
        if (
            !m.floorModel &&
            IPintoFeeWell(well).getRemovePintoLiquidityFromProtocolOut(lower) != p.beanAmount
        ) {
            revert Safety.AutoConvertWellUnsafe(well);
        }
        // PintoStable2 resolves period-2 oscillations; a longer cycle still reverts.
        // Do not knowingly leave the Well at an integer-oscillation state where
        // its next invariant-dependent operation fails. This is inside the child.
        Call memory f = IWell(well).wellFunction();
        uint256[] memory post = new uint256[](2);
        post[0] = m.beanReserve - p.beanAmount;
        post[1] = m.pairedReserve;
        if (
            IBeanstalkWellFunction(f.target).calcLpTokenSupply(post, f.data) !=
            StableMath.invariant(post[0], post[1])
        ) {
            revert Safety.AutoConvertWellUnsafe(well);
        }
    }

    function _priceCap(
        Safety.Market memory m,
        uint256 upper,
        uint256 minimumX
    ) private pure returns (uint256) {
        return _largestValid(m, Limits(minimumX, false), upper);
    }

    /// @dev The monotone LP predicate both searches use: true from zero up to the answer.
    /// The independent price-cap search checks the post-reserve alone.
    function _valid(
        Safety.Market memory m,
        Limits memory limits,
        uint256 lp
    ) internal pure returns (bool) {
        if (limits.applyLpCeiling && lp > m.stableLpCeiling) return false;
        if (Math.min(m.beanReserve, _postReserve(m, lp)) < limits.minimumX) return false;
        return true;
    }

    /// @notice Largest LP in [0, upper] satisfying `_valid`, to within upper / 2^32.
    /// @dev Same answer and resolution as a 32-step bisection over [0, upper]. A closed-form
    /// estimate is used only to place a bracket whose ends are checked with `_valid` (low end
    /// valid, high end not) before bisecting inside it. If no bracket is confirmed, the full
    /// 32-step bisection runs exactly as before.
    function _largestValid(
        Safety.Market memory m,
        Limits memory limits,
        uint256 upper
    ) internal pure returns (uint256 lower) {
        if (_valid(m, limits, upper)) return upper;
        return _largestInvalidUpper(m, limits, upper);
    }

    function _largestInvalidUpper(
        Safety.Market memory m,
        Limits memory limits,
        uint256 upper
    ) private pure returns (uint256 lower) {
        if (upper == 0) return 0;
        uint256 resolution = Math.max(1, upper >> SEARCH_STEPS);
        (bool found, uint256 lo, uint256 hi) = _bracket(
            m,
            limits,
            upper,
            Math.min(_estimate(m, limits), upper - 1),
            resolution * BRACKET_RESOLUTIONS
        );
        if (found) {
            while (hi - lo > resolution) {
                uint256 mid = lo + (hi - lo) / 2;
                if (_valid(m, limits, mid)) lo = mid;
                else hi = mid;
            }
            return lo;
        }
        for (uint256 i; i < SEARCH_STEPS && lower < upper; ++i) {
            uint256 mid = lower + (upper - lower + 1) / 2;
            if (_valid(m, limits, mid)) lower = mid;
            else upper = mid - 1;
        }
    }

    /// @dev Gallops outward from `estimate` in doubling steps until one end is valid and the
    /// other is not. `upper` is already known to be invalid. Returns (true, 0, 0) when even
    /// zero is invalid, which, like the bisection, yields zero.
    function _bracket(
        Safety.Market memory m,
        Limits memory limits,
        uint256 upper,
        uint256 estimate,
        uint256 step
    ) private pure returns (bool, uint256 lo, uint256 hi) {
        if (_valid(m, limits, estimate)) {
            lo = estimate;
            for (uint256 i; i < BRACKET_EXPANSIONS; ++i) {
                hi = lo + step;
                if (hi >= upper) return (true, lo, upper);
                if (!_valid(m, limits, hi)) return (true, lo, hi);
                (lo, step) = (hi, step * 2);
            }
            return (false, 0, 0);
        }
        hi = estimate;
        for (uint256 i; i < BRACKET_EXPANSIONS; ++i) {
            if (hi <= step) return _valid(m, limits, 0) ? (true, 0, hi) : (true, 0, 0);
            lo = hi - step;
            if (_valid(m, limits, lo)) return (true, lo, hi);
            (hi, step) = (lo, step * 2);
        }
        return (false, 0, 0);
    }

    /// @dev Unverified closed-form estimate of the largest valid LP: the smallest of the
    /// post-reserve ceiling, inverted while ignoring integer rounding.
    function _estimate(
        Safety.Market memory m,
        Limits memory limits
    ) private pure returns (uint256 lp) {
        lp = type(uint256).max;
        if (StableMath.supportsReserves(limits.minimumX, m.pairedReserve)) {
            (, uint256 minimumCurve) = StableMath.invariantBounds(limits.minimumX, m.pairedReserve);
            lp = minimumCurve >= m.curveSupply
                ? 0
                : Math.mulDiv(m.totalSupply, m.curveSupply - minimumCurve, m.curveSupply);
        }
        return lp;
    }

    function _postReserve(Safety.Market memory m, uint256 lp) private pure returns (uint256) {
        return
            StableMath.beanReserve(
                m.pairedReserve,
                Math.mulDiv(m.curveSupply, m.totalSupply - lp, m.totalSupply, Math.Rounding.Ceil)
            );
    }

    function _fairValue(Safety.Market memory m, uint256 lp) private pure returns (uint256) {
        return
            Math.mulDiv(
                Math.mulDiv(m.stableFairBeanBasis, lp, m.totalSupply, Math.Rounding.Ceil),
                m.valuationPriceUsd,
                PPM,
                Math.Rounding.Ceil
            );
    }

    function projectedPrice(Safety.Market memory m, uint256 lp) external pure returns (uint256) {
        return _quote(m, lp).postPriceWad;
    }

    function _quote(
        Safety.Market memory m,
        uint256 lp
    ) private pure returns (Safety.Plan memory p) {
        return _quoteAtReserve(m, lp, _postReserve(m, lp));
    }

    function _quoteAtReserve(
        Safety.Market memory m,
        uint256 lp,
        uint256 post
    ) private pure returns (Safety.Plan memory p) {
        p = emptyPlan(m);
        p.lpAmount = lp;
        p.beanAmount = post < m.beanReserve ? m.beanReserve - post : 0;
        p.valueUsd = _fairValue(m, lp);
        (, uint256 rateHigh) = StableMath.priceBounds(
            m.beanReserve - p.beanAmount,
            m.pairedReserve
        );
        p.postPriceWad = Math.mulDiv(rateHigh, m.stablePairedUsdWad, WAD, Math.Rounding.Ceil);
    }
}
