// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Conservative common-unit valuation and the historical whole-atom decomposition probe.
/// @dev The activation adapter uses value(); installed Wells use PintoWellFlow's higher-precision
/// measurement instead of decompose(), which is retained for comparison/regression tests.
/// @dev Canonical virtual-trade convention: trade BEFORE proportional mint, and AFTER
/// proportional burn. This is not the same as literal transfers of quote capital.
library LibAutoConvertFlowMath {
    error FlowRange();

    /// @return valid False for a bootstrap/unknown liquidity baseline; never interpret it as zero flow.
    /// @return quoteFlow Signed native quote units. Positive means net buying of Pinto.
    /// @dev Uses actual LP supply AFTER fee settlement. Adds undo the proportional mint
    /// from final reserves; exits remove the proportional burn from initial reserves.
    /// A universal `after - before * lpAfter / lpBefore` formula is NOT safe for adds:
    /// a Pinto-only add/exit round trip produces artificial adverse flow. See route tests.
    /// Round against favorable credit (at most one native quote atom per operation).
    /// This measures each operation, not a whole Season's two endpoint snapshots.
    function decompose(
        uint256 quoteBefore,
        uint256 quoteAfter,
        uint256 lpBefore,
        uint256 lpAfter
    ) internal pure returns (bool valid, int256 quoteFlow) {
        if (lpBefore == 0 || quoteBefore == 0) return (false, 0);
        if (lpAfter == 0) return (quoteAfter == 0, 0);
        if (quoteAfter == 0) return (false, 0);
        uint256 ending = lpAfter > lpBefore
            ? Math.mulDiv(quoteAfter, lpBefore, lpAfter)
            : quoteAfter;
        uint256 neutral = lpAfter > lpBefore
            ? quoteBefore
            : Math.mulDiv(quoteBefore, lpAfter, lpBefore, Math.Rounding.Ceil);
        if (ending > uint256(type(int256).max) || neutral > uint256(type(int256).max))
            revert FlowRange();
        return (true, int256(ending) - int256(neutral));
    }

    /// @notice Value a completed operation/accumulated Well flow at a FROZEN opening price.
    /// @dev Price and output share a caller-selected value scale; tokenUnit=10**quoteDecimals.
    /// Aggregate signed values across ALL included Wells before taking max(0, -net).
    function value(
        int256 nativeFlow,
        uint256 openingPrice,
        uint256 tokenUnit
    ) internal pure returns (bool valid, int256 commonFlow) {
        if (openingPrice == 0 || tokenUnit == 0) return (false, 0);
        bool negative = nativeFlow < 0;
        uint256 magnitude = negative ? uint256(-(nativeFlow + 1)) + 1 : uint256(nativeFlow);
        uint256 valued = Math.mulDiv(
            magnitude,
            openingPrice,
            tokenUnit,
            negative ? Math.Rounding.Ceil : Math.Rounding.Floor
        );
        if (valued > uint256(type(int256).max)) revert FlowRange();
        return (true, negative ? -int256(valued) : int256(valued));
    }
}
