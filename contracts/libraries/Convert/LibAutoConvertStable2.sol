// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Arithmetic for the pinned A=1, six-decimal/six-decimal PintoStable2 Well.
/// @dev Admission pins the inspected implementation and decimals. This is not a
/// generic curve adapter; other amplifications and decimal pairs are unsupported.
/// Mirrors PintoStable2's integer invariant/reserve equations, including its
/// cycle exit. Price bounds use the implicit derivative, not the
/// reserve ratio or a finite one-token swap.
library LibAutoConvertStable2 {
    uint256 internal constant SCALE = 1e12;
    uint256 private constant WAD = 1e18;
    uint256 private constant MAX_SCALED_RESERVE = 1e30;
    uint256 private constant MAX_RATIO = 1_000;
    uint256 private constant BRACKET_HALF_WIDTH = 64;
    uint256 private constant SECANT_STEPS = 8;
    /// @dev PintoStable2 accepts a cycle only if its range is at most 2^-32 of its smallest value.
    uint256 private constant MAX_CYCLE_SPREAD_SHIFT = 32;

    /// @dev Ephemeral bounds for one exact reserve pair. Construct with reserveContext;
    /// never persist or reuse after either reserve changes. Treat this as a
    /// constructor-only snapshot: obtain it through the constructors below,
    /// never synthesize unchecked bounds or carry it across a mutation.
    struct ReserveContext {
        uint256 xRaw;
        uint256 yRaw;
        uint256 lowD;
        uint256 highD;
    }

    function reserveContext(
        uint256 xRaw,
        uint256 yRaw
    ) internal pure returns (ReserveContext memory c) {
        (uint256 lowD, uint256 highD) = invariantBounds(xRaw, yRaw);
        c = ReserveContext(xRaw, yRaw, lowD, highD);
    }

    /// @dev Compute the exact executable invariant and its original 32-step bounds
    /// in one walk on convergent paths. A non-convergent 32-step trial is retained
    /// for bounds while the original 255-step executable walk is replayed in full.
    function invariantAndReserveContext(
        uint256 xRaw,
        uint256 yRaw
    ) internal pure returns (uint256 integerD, ReserveContext memory c) {
        validateReserves(xRaw, yRaw);
        uint256 x = xRaw * SCALE;
        uint256 y = yRaw * SCALE;
        (uint256 trial, bool converged) = _iterateInvariant(x, y, 32);
        integerD = trial;
        if (!converged) {
            (integerD, converged) = _iterateInvariant(x, y, 255);
            if (!converged) revert Stable2NoConvergence();
        }
        (uint256 lowD, uint256 highD) = _boundsFromTrial(x, y, trial);
        c = ReserveContext(xRaw, yRaw, lowD, highD);
    }

    error Stable2OutsideDomain();
    error Stable2NoConvergence();

    /// @dev Deliberately bounded automatic-conversion arithmetic domain, not a
    /// restriction on ordinary Well swaps. At least one whole token of each
    /// reserve, at most one trillion whole tokens, ratio at most 1,000 either way.
    function validateReserves(uint256 xRaw, uint256 yRaw) internal pure {
        if (!supportsReserves(xRaw, yRaw)) revert Stable2OutsideDomain();
    }

    function supportsReserves(uint256 xRaw, uint256 yRaw) internal pure returns (bool) {
        return
            xRaw >= 1e6 &&
            yRaw >= 1e6 &&
            xRaw <= MAX_SCALED_RESERVE / SCALE &&
            yRaw <= MAX_SCALED_RESERVE / SCALE &&
            xRaw <= yRaw * MAX_RATIO &&
            yRaw <= xRaw * MAX_RATIO;
    }

    function invariant(uint256 xRaw, uint256 yRaw) internal pure returns (uint256 d) {
        validateReserves(xRaw, yRaw);
        bool converged;
        (d, converged) = _iterateInvariant(xRaw * SCALE, yRaw * SCALE, 255);
        if (!converged) revert Stable2NoConvergence();
    }

    function _iterateInvariant(
        uint256 x,
        uint256 y,
        uint256 steps
    ) private pure returns (uint256 d, bool converged) {
        uint256 sum = x + y;
        d = sum;
        // PintoStable2's cycle exit: Brent detection, then the middle of the cycle's range.
        uint256 anchor = d;
        uint256 power = 1;
        uint256 lam;
        for (uint256 i; i < steps; ++i) {
            uint256 previous = d;
            d = _invariantStep(d, x, y, sum);
            if (d > previous ? d - previous <= 1 : previous - d <= 1) return (d, true);
            if (d == anchor) return _invariantCycleMiddle(d, x, y, sum);
            if (++lam == power) {
                anchor = d;
                power <<= 1;
                lam = 0;
            }
        }
    }

    /// @dev Walks one period of the cycle through `start`; a wide cycle does not converge.
    function _invariantCycleMiddle(
        uint256 start,
        uint256 x,
        uint256 y,
        uint256 sum
    ) private pure returns (uint256 d, bool converged) {
        uint256 low = start;
        uint256 high = start;
        for (
            uint256 v = _invariantStep(start, x, y, sum);
            v != start;
            v = _invariantStep(v, x, y, sum)
        ) {
            if (v < low) low = v;
            if (v > high) high = v;
        }
        if (high - low > (low >> MAX_CYCLE_SPREAD_SHIFT)) return (start, false);
        return ((low + high) / 2, true);
    }

    function _invariantStep(
        uint256 d,
        uint256 x,
        uint256 y,
        uint256 sum
    ) private pure returns (uint256) {
        // Match Stable2's order of integer truncation, Ann=400 and A_PRECISION=100.
        // With validated x,y and d <= 4*(x+y)/3, dp < 595*(x+y).
        // The largest product below is therefore < 6.4e63, below 2^256.
        unchecked {
            uint256 dp = (((d * d) / (2 * x)) * d) / (2 * y);
            return ((4 * sum + 2 * dp) * d) / (3 * d + 3 * dp);
        }
    }

    /// @dev Exact PintoStable2 calcReserve(..., 0, d, abi.encode(6,6)) truncation.
    function beanReserve(uint256 pairedRaw, uint256 d) internal pure returns (uint256 reserve) {
        if (
            pairedRaw < 1e6 ||
            pairedRaw > MAX_SCALED_RESERVE / SCALE ||
            d == 0 ||
            d > 2 * MAX_SCALED_RESERVE
        ) {
            revert Stable2OutsideDomain();
        }
        uint256 y = pairedRaw * SCALE;
        if (d > (MAX_RATIO + 1) * y) revert Stable2OutsideDomain();
        uint256 c = (((d * d) / (2 * y)) * d * 100) / 800;
        uint256 b = y + (d * 100) / 400;
        reserve = d;
        // PintoStable2's cycle exit: Brent detection, then the cycle's largest value.
        uint256 anchor = reserve;
        uint256 power = 1;
        uint256 lam;
        for (uint256 i; i < 255; ++i) {
            uint256 previous = reserve;
            reserve = (reserve * reserve + c) / (2 * reserve + b - d);
            if (reserve > previous ? reserve - previous <= 1 : previous - reserve <= 1) {
                return reserve / SCALE;
            }
            if (reserve == anchor) return _reserveCycleHigh(reserve, b, c, d) / SCALE;
            if (++lam == power) {
                anchor = reserve;
                power <<= 1;
                lam = 0;
            }
        }
        revert Stable2NoConvergence();
    }

    /// @dev Walks one period of the cycle through `start`. Reverts if the cycle is wide.
    function _reserveCycleHigh(
        uint256 start,
        uint256 b,
        uint256 c,
        uint256 d
    ) private pure returns (uint256 high) {
        uint256 low = start;
        high = start;
        for (uint256 v = (start * start + c) / (2 * start + b - d); v != start; ) {
            if (v < low) low = v;
            if (v > high) high = v;
            v = (v * v + c) / (2 * v + b - d);
        }
        if (high - low > (low >> MAX_CYCLE_SPREAD_SHIFT)) revert Stable2NoConvergence();
    }

    /// @notice Bounds on the mathematical marginal paired-token/Pinto price, WAD.
    /// @dev At A=1, F(D)=4(x+y)-3D-D^3/(4xy), with F' <= -3. Directed
    /// interval arithmetic bounds F at the integer implementation's D, hence the
    /// exact root. The marginal price is y*(4x+DP)/(x*(4y+DP)). It is monotone
    /// in DP (in opposite directions on the two sides of parity), so evaluating
    /// both endpoints with outward rounding bounds the true marginal price.
    function priceBounds(
        uint256 xRaw,
        uint256 yRaw
    ) internal pure returns (uint256 lowerWad, uint256 upperWad) {
        uint256 x = xRaw * SCALE;
        uint256 y = yRaw * SCALE;
        (uint256 lowD, uint256 highD) = invariantBounds(xRaw, yRaw);
        return _priceBounds(x, y, lowD, highD);
    }

    function priceBounds(
        ReserveContext memory c
    ) internal pure returns (uint256 lowerWad, uint256 upperWad) {
        return _priceBounds(c.xRaw * SCALE, c.yRaw * SCALE, c.lowD, c.highD);
    }

    function _priceBounds(
        uint256 x,
        uint256 y,
        uint256 lowD,
        uint256 highD
    ) private pure returns (uint256 lowerWad, uint256 upperWad) {
        (uint256 dpLow, ) = _dpBounds(lowD, x, y);
        (, uint256 dpHigh) = _dpBounds(highD, x, y);
        // d(price)/d(dp) has the sign of y - x. Select the extremal
        // endpoints before rounding; at parity both endpoints give the same price.
        lowerWad = _price(x, y, x <= y ? dpLow : dpHigh, false);
        upperWad = _price(x, y, x <= y ? dpHigh : dpLow, true);
    }

    /// @dev Unlike an executable invariant quote, mathematical valuation must not
    /// depend on the source Newton loop accepting its final integer oscillation.
    /// Any positive trial D gives a sound residual interval because |F'| >= 3.
    /// Thirty-two steps refine the trial only; correctness is in the residual
    /// bounds, not an assumption that these steps achieve convergence.
    function invariantBounds(
        uint256 xRaw,
        uint256 yRaw
    ) internal pure returns (uint256 lowD, uint256 highD) {
        validateReserves(xRaw, yRaw);
        uint256 x = xRaw * SCALE;
        uint256 y = yRaw * SCALE;
        (uint256 d, ) = _iterateInvariant(x, y, 32);
        return _boundsFromTrial(x, y, d);
    }

    function _boundsFromTrial(
        uint256 x,
        uint256 y,
        uint256 d
    ) private pure returns (uint256 lowD, uint256 highD) {
        (uint256 dpLow, uint256 dpHigh) = _dpBounds(d, x, y);
        uint256 lhs = 4 * (x + y);
        lowD = d;
        highD = d;
        if (3 * d + dpHigh > lhs) {
            uint256 error = Math.ceilDiv(3 * d + dpHigh - lhs, 3);
            lowD = error < d ? d - error : 0;
        }
        if (lhs > 3 * d + dpLow) highD += Math.ceilDiv(lhs - 3 * d - dpLow, 3);
        highD = Math.min(highD, x + y); // F(x+y) <= 0 by AM >= GM.
    }

    /// @dev Exact upper component of priceBounds, without computing its unused lower
    /// price or the other DP endpoint. The same invariant trial/bounds are retained.
    function _upperPrice(uint256 xRaw, uint256 yRaw) private pure returns (uint256) {
        uint256 x = xRaw * SCALE;
        uint256 y = yRaw * SCALE;
        (uint256 lowD, uint256 highD) = invariantBounds(xRaw, yRaw);
        return _upperPrice(x, y, lowD, highD);
    }

    function _upperPrice(
        uint256 x,
        uint256 y,
        uint256 lowD,
        uint256 highD
    ) private pure returns (uint256) {
        uint256 dp;
        // Same validated-domain bounds as _dpBounds: products and the ceiling
        // additions fit uint256. Preserve both original directed divisions.
        unchecked {
            uint256 twiceX = 2 * x;
            uint256 twiceY = 2 * y;
            if (x <= y) {
                uint256 square = highD * highD;
                dp = ((((square + twiceX - 1) / twiceX) * highD) + twiceY - 1) / twiceY;
            } else {
                dp = (((lowD * lowD) / twiceX) * lowD) / twiceY;
            }
        }
        return _price(x, y, dp, true);
    }

    /// @notice Conservative minimum Pinto reserve for a marginal-price ceiling.
    /// @dev A bisection returns the safe upper reserve endpoint. The paired reserve
    /// stays fixed during a one-token LP exit. A caller must still check that the
    /// actual executable quote leaves at least this much Pinto. Returning
    /// currentX + 1 means even the current price exceeds the ceiling.
    /// A secant estimate narrows the bisection's starting bracket, but only after
    /// both bracket ends are checked with priceBounds: the upper end is safe and the
    /// lower end is not. Otherwise the full-range bisection runs exactly as before.
    function minimumBeanReserve(
        uint256 currentX,
        uint256 y,
        uint256 maximumPriceWad
    ) internal pure returns (uint256 upper) {
        uint256 currentHigh = _upperPrice(currentX, y);
        return _minimumBeanReserve(currentX, y, maximumPriceWad, currentHigh);
    }

    function minimumBeanReserve(
        ReserveContext memory c,
        uint256 maximumPriceWad
    ) internal pure returns (uint256) {
        uint256 currentHigh = _upperPrice(c.xRaw * SCALE, c.yRaw * SCALE, c.lowD, c.highD);
        return _minimumBeanReserve(c.xRaw, c.yRaw, maximumPriceWad, currentHigh);
    }

    function _minimumBeanReserve(
        uint256 currentX,
        uint256 y,
        uint256 maximumPriceWad,
        uint256 currentHigh
    ) private pure returns (uint256 upper) {
        if (currentHigh > maximumPriceWad) return currentX + 1;
        uint256 lower = Math.max(1e6, Math.ceilDiv(y, MAX_RATIO));
        upper = currentX;
        (lower, upper) = _secantBracket(currentX, y, maximumPriceWad, currentHigh, lower, upper);
        for (uint256 i; i < 32 && lower < upper; ++i) {
            uint256 mid = lower + (upper - lower) / 2;
            uint256 priceHigh = _upperPrice(mid, y);
            if (priceHigh <= maximumPriceWad) upper = mid;
            else lower = mid + 1;
        }
    }

    /// @dev Up to SECANT_STEPS secant steps on priceHigh(x) - ceiling, then a verified
    /// bracket of +-BRACKET_HALF_WIDTH raw units around the estimate. Returns the
    /// inputs unchanged whenever the estimate is unusable or a check fails.
    function _secantBracket(
        uint256 currentX,
        uint256 y,
        uint256 maximumPriceWad,
        uint256 currentHigh,
        uint256 lower,
        uint256 upper
    ) private pure returns (uint256, uint256) {
        (bool found, uint256 estimate) = _secantEstimate(
            currentX,
            y,
            maximumPriceWad,
            currentHigh,
            lower
        );
        if (!found) return (lower, upper);
        uint256 hi = Math.min(estimate + BRACKET_HALF_WIDTH, currentX);
        uint256 hiPrice = _upperPrice(hi, y);
        if (hiPrice > maximumPriceWad) return (lower, upper);
        if (estimate <= lower + BRACKET_HALF_WIDTH) return (lower, hi);
        uint256 lo = estimate - BRACKET_HALF_WIDTH;
        uint256 loPrice = _upperPrice(lo, y);
        if (loPrice <= maximumPriceWad) return (lower, upper);
        return (lo + 1, hi);
    }

    function _secantEstimate(
        uint256 currentX,
        uint256 y,
        uint256 maximumPriceWad,
        uint256 currentHigh,
        uint256 lower
    ) private pure returns (bool, uint256) {
        int256 x0 = int256(currentX);
        int256 g0 = int256(currentHigh) - int256(maximumPriceWad);
        int256 x1 = int256(currentX - currentX / 1024);
        if (uint256(x1) < lower) return (false, 0);
        int256 g1 = _gap(uint256(x1), y, maximumPriceWad);
        for (uint256 i; i < SECANT_STEPS && g1 != 0; ++i) {
            if (g1 == g0) return (false, 0);
            int256 next = x1 - (g1 * (x1 - x0)) / (g1 - g0);
            if (next < int256(lower) || next > int256(currentX)) return (false, 0);
            (x0, g0, x1) = (x1, g1, next);
            // Converged well inside the verified bracket; another price evaluation adds nothing.
            if ((x1 > x0 ? x1 - x0 : x0 - x1) <= int256(BRACKET_HALF_WIDTH / 4)) break;
            g1 = _gap(uint256(x1), y, maximumPriceWad);
        }
        return (true, uint256(x1));
    }

    function _gap(uint256 x, uint256 y, uint256 maximumPriceWad) private pure returns (int256) {
        uint256 high = _upperPrice(x, y);
        return int256(high) - int256(maximumPriceWad);
    }

    /// @dev Upper bound in raw Pinto units on the difference between an executable
    /// integer exit and the ideal real-number exit. The exact invariant is inside
    /// [lowD, highD]. Remaining-invariant ceiling adds at most one scaled unit.
    /// For g(D)=x(D,y), g' <= 3/4 + 3/8*sqrt(D/y) < 32 on this domain.
    /// The reserve solver's truncations and final six-decimal floor are covered
    /// by two further raw units (2e12 scaled units). This is not a slippage budget.
    function exitRoundingSlack(
        uint256 x,
        uint256 y,
        uint256 integerD
    ) internal pure returns (uint256) {
        (uint256 lowD, uint256 highD) = invariantBounds(x, y);
        return _exitRoundingSlack(y, integerD, lowD, highD);
    }

    function exitRoundingSlack(
        ReserveContext memory c,
        uint256 integerD
    ) internal pure returns (uint256) {
        return _exitRoundingSlack(c.yRaw, integerD, c.lowD, c.highD);
    }

    function _exitRoundingSlack(
        uint256 y,
        uint256 integerD,
        uint256 lowD,
        uint256 highD
    ) private pure returns (uint256) {
        uint256 deviation = Math.max(
            integerD > lowD ? integerD - lowD : 0,
            highD > integerD ? highD - integerD : 0
        );
        // Invariant is at most x+y, up to the bounded integer deviation. Enforce
        // the derivative proof's range explicitly, including ceiling rounding.
        if (Math.max(integerD, highD) + 1 > 2048 * y * SCALE) revert Stable2OutsideDomain();
        return Math.ceilDiv(32 * (deviation + 1), SCALE) + 2;
    }

    /// @notice A prefix-linear lower bound on proceeds, calibrated at a fixed cap.
    /// @dev The ideal one-token exit O(L) is concave and O(0)=0. Therefore
    /// O(L) >= O(cap)*L/cap for 0 <= L <= cap. Subtract the executable quote's
    /// rounding slack at the cap, then again when checking a smaller quote.
    /// Returning zero is safe for dust. This basis must not be reused above cap.
    function proceedsBasis(
        uint256 endpointOutput,
        uint256 cap,
        uint256 supply,
        uint256 slack
    ) internal pure returns (uint256) {
        if (cap == 0 || cap >= supply) revert Stable2OutsideDomain();
        if (endpointOutput <= slack) return 0;
        return Math.mulDiv(endpointOutput - slack, supply, cap);
    }

    function _dpBounds(
        uint256 d,
        uint256 x,
        uint256 y
    ) private pure returns (uint256 lower, uint256 upper) {
        // The validated reserve domain gives x,y >= 1e18 and every trial D
        // below 4e30. Thus D^2 <= 16e60 and ceil(D^2/(2x))*D < 33e72,
        // both below 2^256. Preserve the two original directed roundings.
        unchecked {
            uint256 twiceX = 2 * x;
            uint256 twiceY = 2 * y;
            uint256 square = d * d;
            lower = ((square / twiceX) * d) / twiceY;
            uint256 firstUpper = (square + twiceX - 1) / twiceX;
            uint256 numerator = firstUpper * d;
            upper = (numerator + twiceY - 1) / twiceY;
        }
    }

    function _price(uint256 x, uint256 y, uint256 dp, bool up) private pure returns (uint256) {
        return
            Math.mulDiv(
                y * WAD,
                4 * x + dp,
                x * (4 * y + dp),
                up ? Math.Rounding.Ceil : Math.Rounding.Floor
            );
    }
}
