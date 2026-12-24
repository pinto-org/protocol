// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;
import {LibAutoConvertAdmission as Admission} from "./LibAutoConvertAdmission.sol";

import {LibAutoConvertEconomicPolicy as EconomicPolicy} from "./LibAutoConvertEconomicPolicy.sol";

import {LibAutoConvertBasketTarget as BasketTarget} from "./LibAutoConvertBasketTarget.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {LibUsdOracle} from "contracts/libraries/Oracle/LibUsdOracle.sol";
import {LibAutoConvertPriority} from "./LibAutoConvertPriority.sol";
import {LibAutoConvertPools} from "contracts/libraries/Convert/LibAutoConvertPools.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AutoConvert, AutoConvertWellObservation} from "contracts/beanstalk/storage/System.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {IInstantaneousPump} from "contracts/interfaces/basin/pumps/IInstantaneousPump.sol";
import {IBeanstalkWellFunction} from "contracts/interfaces/basin/IBeanstalkWellFunction.sol";
import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {LibAutoConvertConfiguration} from "./LibAutoConvertConfiguration.sol";
import {LibAutoConvertCurve} from "contracts/libraries/Convert/LibAutoConvertCurve.sol";
import {LibAutoConvertSchedule} from "./LibAutoConvertSchedule.sol";
import {LibAutoConvertStable2Policy} from "contracts/libraries/Convert/LibAutoConvertStable2Policy.sol";
import {LibWell} from "contracts/libraries/Well/LibWell.sol";
import {AUTO_CONVERT_MAX_WELLS, AUTO_CONVERT_BPS, AUTO_CONVERT_OBSERVATION_AGE} from "contracts/libraries/Convert/AutoConvertConstants.sol";

/**
 * @notice Pinned-curve policy with live LP valuation, EMA eligibility/depth,
 * configured inventory limits, and the configured live impact ceiling.
 * @dev EMA depth is derived from pump reserves, never an observed ERC-20 LP supply. The runtime pin
 * admits inspected CP2 and A=1 six/six-decimal Stable2 implementations only.
 */
library LibAutoConvertWellSafety {
    uint256 private constant PPM = 1_000_000;
    uint256 private constant PRICE_SEARCH_STEPS = 32;

    error AutoConvertInvalidWell(address well);
    error AutoConvertWellChanged(address well);
    error AutoConvertWellUnsafe(address well);
    error AutoConvertObservationInvalid();
    error AutoConvertNonCanonicalAmount(address well, uint256 supplied, uint256 canonical);

    struct Plan {
        uint256 lpAmount;
        uint256 beanAmount;
        uint256 referenceBeanAmount; // Deprecated return-data compatibility, always zero.
        uint256 valueUsd;
        uint256 lossUsd; // Deprecated, always zero.
        uint256 currentPriceWad;
        uint256 postPriceWad;
        bool targetAlreadyMet;
        bool sourceExhausted;
    }

    struct Market {
        uint256 beanReserve;
        uint256 pairedReserve;
        uint256 curveSupply;
        uint256 totalSupply;
        uint256 minimumBeanReserve;
        uint256 liquidityLpCeiling;
        uint256 priceLpCeiling;
        uint256 emaCurveSupply;
        uint256 basketWeightUsd;
        uint256 emaWeightUsd;
        uint256 emaPriceWad;
        uint256 valuationPriceUsd;
        uint256 pegBeanReserve;
        uint256 emaPegBeanReserve;
        // Memory-only curve context, never persistent storage or a caller certificate.
        bool directionBelowPeg;
        bool stable;
        // Floor sizing on EMA reserves; never executed, so skip live-quote cross-checks.
        bool floorModel;
        uint256 stableFairBeanBasis;
        uint256 stableLpCeiling;
        uint256 stablePairedUsdWad;
        uint256 stableCurrentPriceWad;
    }

    /// @dev In-memory planning context, valid only while no state-changing operation
    /// intervenes. The automatic selector is view-only and reuses this context once.
    /// Never expose a Diamond entry point accepting caller-supplied market contexts.
    struct Basket {
        address[] wells;
        Market[] markets;
        Plan[] ceilings;
        uint256 marketTargetWad;
    }

    function validateCurve(address well) external view {
        _validateCurve(well);
    }

    function _validateCurve(address well) private view returns (uint8 curve) {
        curve = LibAutoConvertCurve.classify(well);
        if (curve == 0) revert AutoConvertInvalidWell(well);
    }

    function plan(address well) external view returns (Plan memory) {
        return _plan(well);
    }

    /// @notice All configured Wells are inspected together; callers cannot select the basket.
    function planBasket() external view returns (Plan[] memory plans, uint256 targetPriceWad) {
        (plans, targetPriceWad) = _planBasket();
    }

    function planAutomaticBasket()
        external
        view
        returns (Plan[] memory plans, uint256 targetPriceWad, Basket memory basket)
    {
        basket = _loadBasket(true, false);
        (plans, targetPriceWad) = _coordinate(basket);
    }

    /// @dev Linked-library-only reuse of a context created above in the same call.
    /// This does not attest eligibility; the executor separately checks the selected prefix.
    function resizeAutomaticBasket(
        Basket memory basket,
        Plan[] memory plans,
        uint256[] memory lpCaps
    ) external view returns (Plan[] memory) {
        if (
            lpCaps.length != plans.length ||
            plans.length != basket.markets.length ||
            plans.length != basket.wells.length
        ) {
            revert AutoConvertObservationInvalid();
        }
        // Reuse the exact initial plans; never rerun the water-filling allocation.
        uint256[] memory order = new uint256[](plans.length);
        for (uint256 i; i < order.length; ++i) {
            uint256 j = i;
            while (j > 0 && plans[order[j - 1]].currentPriceWad > plans[i].currentPriceWad) {
                order[j] = order[j - 1];
                --j;
            }
            order[j] = i;
        }
        uint256 completion = 1e18;
        uint256 cursor;
        while (cursor < order.length) {
            uint256 end = cursor + 1;
            uint256 startPrice = plans[order[cursor]].currentPriceWad;
            while (end < order.length && plans[order[end]].currentPriceWad == startPrice) ++end;
            // Equal-price Wells share the incoming cap; only strictly cheaper
            // Wells constrain them. Their minimum constrains the next group.
            uint256 nextCompletion = completion;
            for (; cursor < end; ++cursor) {
                uint256 i = order[cursor];
                uint256 achieved;
                (plans[i], achieved) = _atCompletion(basket, i, plans[i], lpCaps[i], completion);
                nextCompletion = Math.min(nextCompletion, achieved);
            }
            completion = nextCompletion;
        }
        return plans;
    }

    function _atCompletion(
        Basket memory basket,
        uint256 i,
        Plan memory original,
        uint256 lpCap,
        uint256 completion
    ) private view returns (Plan memory p, uint256 achieved) {
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        p = original;
        if (lpCap < original.lpAmount) {
            p = _planMarket(e, basket.wells[i], basket.markets[i], lpCap);
        }
        // A zero planned increase contributes no ratio, but still respects the
        // selected LP cap (including an increase rounded to zero price units).
        if (original.postPriceWad <= original.currentPriceWad) return (p, 1e18);
        uint256 increase = original.postPriceWad - original.currentPriceWad;
        uint256 level = original.currentPriceWad + Math.mulDiv(increase, completion, 1e18);
        p = _atLevel(e, basket.wells[i], basket.markets[i], p, level);
        p.targetAlreadyMet = original.targetAlreadyMet;
        // Propagate the actually attainable increase, including pool rounding.
        achieved = Math.mulDiv(p.postPriceWad - original.currentPriceWad, 1e18, increase);
    }

    /// @notice Cycle-start LP targets before deposit filtering. Never let a historical
    /// floor or incomplete index feed back into the new size threshold.
    /// Linked-library only; no Diamond selector is installed.
    /// @return amounts Each Well's coordinated cycle LP target.
    /// @param minValueUsd Minimum crate value (USD, 6 decimals) to express in each Well's LP.
    /// @return dustAmounts Each Well's LP amount worth `minValueUsd` at fair value.
    function positionFloorAmounts(
        uint256 minValueUsd
    ) external view returns (uint256[] memory amounts, uint256[] memory dustAmounts) {
        Basket memory basket = _loadBasket(false, true);
        (Plan[] memory plans, ) = _coordinate(basket);
        amounts = new uint256[](plans.length);
        dustAmounts = new uint256[](plans.length);
        for (uint256 i; i < plans.length; ++i) {
            amounts[i] = plans[i].lpAmount;
            dustAmounts[i] = _governanceFloor(basket.markets[i], minValueUsd);
        }
    }

    /// @notice Revalue only the governance floor; do not coordinate or replan cycle targets.
    /// The same validated CP2/Stable2 market and fair-value basis as full floor capture.
    function governancePositionFloorAmounts(
        uint256 minValueUsd
    ) external view returns (uint256[] memory dust) {
        address[] memory wells = LibAutoConvertPools.get();
        if (wells.length == 0 || wells.length > AUTO_CONVERT_MAX_WELLS)
            revert AutoConvertObservationInvalid();
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        dust = new uint256[](wells.length);
        for (uint256 i; i < wells.length; ++i) {
            uint8 curve = _validateConfiguration(e, wells[i]);
            dust[i] = _governanceFloor(_loadMarket(e, wells[i], curve, true), minValueUsd);
        }
    }

    function _governanceFloor(Market memory m, uint256 minValueUsd) private pure returns (uint256) {
        return
            Math.mulDiv(
                m.totalSupply,
                minValueUsd,
                Math.max(1, _fairValue(m, m.totalSupply)),
                Math.Rounding.Ceil
            );
    }

    function validateAndQuote(address well, uint256 lpAmount) external view returns (uint256) {
        Plan memory p = _plan(well);
        if (lpAmount == 0 || lpAmount != p.lpAmount) {
            revert AutoConvertNonCanonicalAmount(well, lpAmount, p.lpAmount);
        }
        return p.beanAmount;
    }

    function _plan(address well) private view returns (Plan memory p) {
        address[] memory poolAddresses = LibAutoConvertPools.get();
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        // Preserve the explicit invalid/unconfigured-Well error even with an empty basket.
        if (e.configuredWellVersion[well] != e.configVersion || poolAddresses.length == 0) {
            revert AutoConvertWellChanged(well);
        }
        (Plan[] memory plans, ) = _planBasket();
        for (uint256 i; i < poolAddresses.length; ++i) {
            if (poolAddresses[i] == well) return plans[i];
        }
        revert AutoConvertWellChanged(well);
    }

    function _planBasket() private view returns (Plan[] memory plans, uint256 targetPriceWad) {
        Basket memory basket = _loadBasket(true, false);
        (plans, targetPriceWad) = _coordinate(basket);
    }

    function _loadBasket(
        bool inspectInventory,
        bool floorPlanning
    ) private view returns (Basket memory basket) {
        basket.wells = LibAutoConvertPools.get();
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        uint256 count = basket.wells.length;
        if (count == 0 || count > AUTO_CONVERT_MAX_WELLS) revert AutoConvertObservationInvalid();
        basket.ceilings = new Plan[](count);
        basket.markets = new Market[](count);
        BasketTarget.Leg[] memory legs = new BasketTarget.Leg[](count);
        uint256 emaPrice;
        {
            uint256 emaWeight;
            // Freeze both reserve sources before allocating. Each price is weighted
            // by paired-token dollar liquidity from that same reserve source.
            for (uint256 i; i < count; ++i) {
                uint8 curve = _validateConfiguration(e, basket.wells[i]);
                Market memory m = _loadMarket(e, basket.wells[i], curve, floorPlanning);
                uint256 price = _emptyPlan(m).currentPriceWad;
                uint256 localLimit = LibAutoConvertCurve.localLimit(
                    basket.wells[i],
                    price,
                    m.beanReserve,
                    m.pairedReserve,
                    m.floorModel
                );
                basket.markets[i] = m;
                legs[i] = BasketTarget.Leg(price, m.basketWeightUsd, Math.max(price, localLimit));
                emaWeight += m.emaWeightUsd;
            }
            for (uint256 i; i < count; ++i) {
                emaPrice += Math.mulDiv(
                    basket.markets[i].emaPriceWad,
                    basket.markets[i].emaWeightUsd,
                    emaWeight
                );
            }
        }
        // At most five Wells: keep binding flags in one local word.
        uint256 limited;
        uint256[] memory lastTargets = new uint256[](count);
        // At most N new binding limits, then a final allocation. A Well that
        // merely reaches its allocated price may receive more in the next round.
        for (uint256 round; round <= count; ++round) {
            uint256 level = BasketTarget.target(legs, emaPrice, LibAutoConvertSchedule.factor());
            basket.marketTargetWad = level;
            bool released;
            for (uint256 i; i < count; ++i) {
                if (limited & (1 << i) != 0) continue;
                uint256 effectiveTarget = Math.min(level, legs[i].ceiling);
                // Reserves, policy and inventory are fixed during this view call.
                // An identical local target therefore retains the complete Market+Plan.
                Market memory m = basket.markets[i];
                Plan memory p = basket.ceilings[i];
                if (round == 0 || lastTargets[i] != effectiveTarget) {
                    lastTargets[i] = effectiveTarget;
                    m = _retarget(basket.wells[i], m, effectiveTarget);
                    basket.markets[i] = m;
                    p = inspectInventory
                        ? _inventoryCeiling(e, basket.wells[i], m)
                        : _planMarket(e, basket.wells[i], m, type(uint256).max);
                    basket.ceilings[i] = p;
                }
                // Compare LP ceilings, not rounded post-prices: a rounding atom
                // at the target must not prevent later redistribution.
                if (p.sourceExhausted || p.lpAmount < m.priceLpCeiling) {
                    limited |= 1 << i;
                    legs[i].ceiling = p.postPriceWad;
                    released = true;
                }
            }
            if (!released) break;
        }
    }

    function _retarget(
        address well,
        Market memory m,
        uint256 level
    ) private view returns (Market memory) {
        if (m.stable) return LibAutoConvertStable2Policy.retarget(well, m, level);
        m.minimumBeanReserve = level <= _emptyPlan(m).currentPriceWad
            ? m.beanReserve
            : Math.mulDiv(m.pegBeanReserve, 1e18, level, Math.Rounding.Ceil);
        m.priceLpCeiling = m.minimumBeanReserve >= m.beanReserve
            ? 0
            : maxLpAtReserve(m, m.minimumBeanReserve);

        return m;
    }

    /// @dev Only a complete onchain inventory proof establishes source exhaustion.
    /// Conversion limits are handled separately and never imply an empty source.
    /// This is recomputed in each view/execution; no persistent exhaustion flag can go stale.
    function _inventoryCeiling(
        AutoConvert storage e,
        address well,
        Market memory m
    ) private view returns (Plan memory p) {
        p = _planMarket(e, well, m, type(uint256).max);
        if (!m.directionBelowPeg || m.emaPriceWad >= 1e18) return p;
        (uint256 available, bool fullyScanned) = LibAutoConvertPriority.inventory(
            well,
            p.lpAmount == 0 ? type(uint256).max : p.lpAmount
        );
        if (!fullyScanned) return p;
        if (available == 0) {
            p = _emptyPlan(m);
            p.sourceExhausted = true;
        } else if (available <= p.lpAmount) {
            p = _planMarket(e, well, m, available);
            // Minimum fills and search rounding are not exhaustion.
            p.sourceExhausted = p.lpAmount == available;
        }
        if (available != 0 && p.lpAmount == 0 && available < m.totalSupply) {
            // Prove actual integer source dust using the admitted production curve.
            // A failed quote is unknown, never permission to omit the Well.
            try IPintoFeeWell(well).getRemovePintoLiquidityFromProtocolOut(available) returns (
                uint256 output
            ) {
                if (output == 0) {
                    p = _emptyPlan(m);
                    p.sourceExhausted = true;
                }
            } catch {}
        }
    }

    function _coordinate(
        Basket memory basket
    ) private view returns (Plan[] memory plans, uint256 targetPriceWad) {
        uint256 count = basket.wells.length;
        if (count == 0 || basket.markets.length != count || basket.ceilings.length != count)
            revert AutoConvertObservationInvalid();
        plans = new Plan[](count);
        targetPriceWad = basket.marketTargetWad;
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        for (uint256 i; i < count; ++i)
            plans[i] = _atLevel(
                e,
                basket.wells[i],
                basket.markets[i],
                basket.ceilings[i],
                targetPriceWad
            );
    }

    /// @dev Price after aggregate selected LP, using the same pool rounding as execution.
    /// No governance minimum is applied to intermediate prefixes.
    function projectedPrice(Market memory m, uint256 lp) external pure returns (uint256) {
        if (m.stable) return LibAutoConvertStable2Policy.projectedPrice(m, lp);
        return _quote(m, lp).postPriceWad;
    }

    function _atLevel(
        AutoConvert storage e,
        address well,
        Market memory m,
        Plan memory ceiling,
        uint256 level
    ) private view returns (Plan memory p) {
        if (ceiling.currentPriceWad >= level) {
            p = _emptyPlan(m);
            p.targetAlreadyMet = true;
            return p;
        }
        if (ceiling.postPriceWad <= level) return ceiling;
        uint256 minimumReserve = m.stable
            ? LibAutoConvertStable2Policy.minimumReserve(m, level)
            : Math.mulDiv(m.pegBeanReserve, 1e18, level, Math.Rounding.Ceil);
        return
            _planMarket(
                e,
                well,
                m,
                ceiling.lpAmount,
                Math.max(m.minimumBeanReserve, minimumReserve)
            );
    }

    function _emptyPlan(Market memory m) private pure returns (Plan memory p) {
        if (m.stable) return LibAutoConvertStable2Policy.emptyPlan(m);
        p.currentPriceWad = Math.mulDiv(m.pegBeanReserve, 1e18, m.beanReserve, Math.Rounding.Ceil);
        p.postPriceWad = p.currentPriceWad;
    }

    function _planMarket(
        AutoConvert storage e,
        address well,
        Market memory m,
        uint256 lpCap
    ) private view returns (Plan memory p) {
        return _planMarket(e, well, m, lpCap, m.minimumBeanReserve);
    }

    function _planMarket(
        AutoConvert storage e,
        address well,
        Market memory m,
        uint256 lpCap,
        uint256 minimumBeanReserve
    ) private view returns (Plan memory p) {
        // Directional eligibility controls participation, not basket data validity.
        // Ineligible Wells retain their basket weight but supply no LP.
        if (!m.directionBelowPeg || m.emaPriceWad >= 1e18) return _emptyPlan(m);
        if (m.stable) return LibAutoConvertStable2Policy.plan(well, m, lpCap, minimumBeanReserve);
        if (m.beanReserve <= minimumBeanReserve) return _emptyPlan(m);

        uint256 upper = Math.min(e.maxLpPerExecution[well], m.totalSupply - 1);
        upper = Math.min(upper, lpCap);
        upper = Math.min(upper, m.liquidityLpCeiling);
        // The load-time ceiling is valid only for its exact reserve minimum.
        // _atLevel may request a stricter minimum and must invert that separately.
        upper = Math.min(
            upper,
            minimumBeanReserve == m.minimumBeanReserve
                ? m.priceLpCeiling
                : maxLpAtReserve(m, minimumBeanReserve)
        );
        uint256 lower = searchLp(m, upper, minimumBeanReserve, PRICE_SEARCH_STEPS);
        if (lower < e.minLpPerExecution[well]) return _emptyPlan(m);
        p = _quote(m, lower);
        if (p.beanAmount == 0 || m.beanReserve - p.beanAmount < minimumBeanReserve) {
            return _emptyPlan(m);
        }
        // Assert the exact production Well quote matches the mathematical execution model.
        if (
            !m.floorModel &&
            IPintoFeeWell(well).getRemovePintoLiquidityFromProtocolOut(lower) != p.beanAmount
        ) {
            revert AutoConvertWellUnsafe(well);
        }
    }

    /// @dev Return a conservative feasible lower bound. The production call uses
    /// 32 steps, leaving at most ceil(initialUpper / 2**32) LP base units unused
    /// relative to the exact maximum. No safety limit is rounded outward. Integer
    /// minimum checks remain outside this prefix-monotone search.
    /// Internal visibility allows a full-precision test oracle with 128 steps.
    function searchLp(
        Market memory m,
        uint256 upper,
        uint256 minimumBeanReserve,
        uint256 steps
    ) internal pure returns (uint256 lower) {
        // Accept exact feasible ceilings, including inventory-boundary certificates.
        if (_withinLimits(m, upper, minimumBeanReserve)) return upper;
        for (uint256 i; i < steps && lower < upper; ++i) {
            uint256 mid = lower + (upper - lower + 1) / 2;
            if (_withinLimits(m, mid, minimumBeanReserve)) lower = mid;
            else upper = mid - 1;
        }
    }

    /// @dev Exact inverse of CP2's two upward roundings. If c = ceil(K*(S-L)/S),
    /// ceil(c*c/Q) >= R iff c*c > (R-1)*Q. Thus c must be at least
    /// floor(sqrt((R-1)*Q))+1, and S-L must exceed floor((c-1)*S/K).
    /// This is a price ceiling; independent EMA, inventory and configured limits also apply.
    /// Internal visibility permits direct differential testing, not a Diamond ABI.
    function maxLpAtReserve(
        Market memory m,
        uint256 minimumBeanReserve
    ) internal pure returns (uint256) {
        if (minimumBeanReserve == 0) return m.totalSupply - 1;
        uint256 minimumCurve = Math.sqrt((minimumBeanReserve - 1) * m.pairedReserve * 1e12) + 1;
        if (minimumCurve > m.curveSupply) return 0;
        return m.totalSupply - Math.mulDiv(minimumCurve - 1, m.totalSupply, m.curveSupply) - 1;
    }

    function _withinLimits(
        Market memory m,
        uint256 lpAmount,
        uint256 minimumBeanReserve
    ) private pure returns (bool) {
        return Math.min(m.beanReserve, _postBeanReserve(m, lpAmount)) >= minimumBeanReserve;
    }

    function _postBeanReserve(Market memory m, uint256 lpAmount) private pure returns (uint256) {
        // The fee Well rounds both the remaining invariant and reserve UP, protecting LPs.
        uint256 remainingCurve = Math.mulDiv(
            m.curveSupply,
            m.totalSupply - lpAmount,
            m.totalSupply,
            Math.Rounding.Ceil
        );
        return
            Math.mulDiv(remainingCurve, remainingCurve, m.pairedReserve * 1e12, Math.Rounding.Ceil);
    }

    function _quote(Market memory m, uint256 lpAmount) private pure returns (Plan memory p) {
        p.lpAmount = lpAmount;
        uint256 postReserve = _postBeanReserve(m, lpAmount);
        p.beanAmount = postReserve < m.beanReserve ? m.beanReserve - postReserve : 0;
        p.valueUsd = _fairValue(m, lpAmount);
        p.currentPriceWad = Math.mulDiv(m.pegBeanReserve, 1e18, m.beanReserve, Math.Rounding.Ceil);
        p.postPriceWad = Math.mulDiv(
            m.pegBeanReserve,
            1e18,
            m.beanReserve - p.beanAmount,
            Math.Rounding.Ceil
        );
    }

    /// @dev Live pre-conversion LP input value in USD.
    function _fairValue(Market memory m, uint256 lp) private pure returns (uint256) {
        return
            Math.mulDiv(
                Math.mulDiv(
                    m.stable ? m.stableFairBeanBasis : 2 * m.beanReserve,
                    lp,
                    m.totalSupply,
                    Math.Rounding.Ceil
                ),
                m.valuationPriceUsd,
                PPM,
                Math.Rounding.Ceil
            );
    }

    /// @dev `curve` comes only from the immediately preceding configuration validation.
    /// Reuse is private and confined to this view-only call over the configured Well.
    function _loadMarket(
        AutoConvert storage e,
        address well,
        uint8 curve,
        bool floorPlanning
    ) private view returns (Market memory m) {
        AutoConvertWellObservation storage o = e.wellObservations[well];
        if (
            !floorPlanning &&
            !Admission.bootstrapActive(well) &&
            (!o.valid ||
                o.configVersion != e.configVersion ||
                o.season <= e.activationSeason ||
                o.timestamp > block.timestamp ||
                block.timestamp >= uint256(o.timestamp) + AUTO_CONVERT_OBSERVATION_AGE ||
                o.beanUsdPrice == 0 ||
                o.reserve0 <= 1 ||
                o.reserve1 <= 1)
        ) revert AutoConvertObservationInvalid();
        IERC20[] memory tokens = IWell(well).tokens();
        uint256[] memory reserves = IWell(well).getReserves(); // guarded against read-only reentrancy
        if (
            tokens.length != 2 ||
            address(tokens[0]) != LibAppStorage.diamondStorage().sys.bean ||
            reserves.length != 2 ||
            reserves[0] <= 1 ||
            reserves[1] <= 1 ||
            reserves[0] > type(uint128).max ||
            reserves[1] > type(uint128).max
        ) revert AutoConvertInvalidWell(well);
        m.beanReserve = reserves[0];
        m.pairedReserve = reserves[1];
        m.totalSupply = IERC20(well).totalSupply();
        if (m.totalSupply <= 1 || m.totalSupply > type(uint128).max) {
            revert AutoConvertWellUnsafe(well);
        }
        Call memory f = IWell(well).wellFunction();
        m.curveSupply = IBeanstalkWellFunction(f.target).calcLpTokenSupply(reserves, f.data);
        uint256[] memory emaReserves = _readEmaReserves(well);
        if (floorPlanning) {
            // Floors persist for a whole pass, and anyone can trigger planning. Size them
            // from EMA price and EMA depth so a same-transaction swap or liquidity change
            // cannot move them. LP amounts stay in current LP units via supply per invariant.
            m.emaCurveSupply = IBeanstalkWellFunction(f.target).calcLpTokenSupply(
                emaReserves,
                f.data
            );
            m.totalSupply = Math.mulDiv(m.totalSupply, m.emaCurveSupply, m.curveSupply);
            if (m.totalSupply <= 1 || m.totalSupply > type(uint128).max) {
                revert AutoConvertWellUnsafe(well);
            }
            reserves = emaReserves;
            m.beanReserve = reserves[0];
            m.pairedReserve = reserves[1];
            m.curveSupply = m.emaCurveSupply;
            m.floorModel = true;
        }
        {
            uint256 decimals = IERC20Metadata(address(tokens[1])).decimals();
            uint256 quoteUsd = LibUsdOracle.getTokenPrice(address(tokens[1]));
            if (decimals > 18 || quoteUsd == 0) revert AutoConvertObservationInvalid();
            m.basketWeightUsd = Math.mulDiv(reserves[1], quoteUsd, 10 ** decimals);
            m.emaWeightUsd = Math.mulDiv(emaReserves[1], quoteUsd, 10 ** decimals);
            if (m.basketWeightUsd == 0 || m.emaWeightUsd == 0) {
                revert AutoConvertObservationInvalid();
            }
        }
        m.directionBelowPeg = floorPlanning || Admission.bootstrapActive(well) || o.twaDeltaB < 0;
        if (curve == LibAutoConvertCurve.STABLE2) {
            return LibAutoConvertStable2Policy.load(well, m, emaReserves);
        }
        _setPrices(tokens, m, well, emaReserves);
        if (!floorPlanning) {
            m.emaCurveSupply = IBeanstalkWellFunction(f.target).calcLpTokenSupply(
                emaReserves,
                f.data
            );
        }
        if (m.emaPriceWad < 1e18) {
            // Size the independent allowance entirely on EMA reserves, then translate
            // its invariant reduction into actual current LP shares. Immediate
            // proportional adds/removals cannot increase the depth basis.
            Market memory historical;
            historical.beanReserve = emaReserves[0];
            historical.pairedReserve = emaReserves[1];
            historical.curveSupply = m.emaCurveSupply;
            historical.totalSupply = m.totalSupply;
            uint256 emaPeg = m.emaPegBeanReserve;
            uint256 ceiling = Math.min(
                1e18,
                Math.mulDiv(
                    m.emaPriceWad,
                    AUTO_CONVERT_BPS + EconomicPolicy.maxStepBps(),
                    AUTO_CONVERT_BPS
                )
            );
            uint256 minimum = Math.mulDiv(emaPeg, 1e18, ceiling, Math.Rounding.Ceil);
            m.liquidityLpCeiling = Math.mulDiv(
                maxLpAtReserve(historical, minimum),
                m.emaCurveSupply,
                m.curveSupply
            );
        }
    }

    /// @dev Multi Flow's "instantaneous" interface returns geometric EMA reserves,
    /// not spot balances. Use the same configured first pump as the price oracle.
    /// Missing/invalid EMA data fails closed; never substitute live or TWA reserves.
    function _readEmaReserves(address well) private view returns (uint256[] memory reserves) {
        reserves = LibAutoConvertCurve.readEmaReserves(well);
        if (reserves.length != 2) revert AutoConvertObservationInvalid();
    }

    function _setPrices(
        IERC20[] memory tokens,
        Market memory m,
        address well,
        uint256[] memory emaReserves
    ) private view {
        uint256 currentRate = Math.mulDiv(m.pairedReserve, 1e18, m.beanReserve);
        if (currentRate == 0) revert AutoConvertWellUnsafe(well);
        (uint256[] memory ratios, , bool valid) = LibWell.getRatiosAndBeanIndex(tokens);
        if (!valid) revert AutoConvertWellUnsafe(well);
        m.emaPriceWad = Math.mulDiv(
            Math.mulDiv(emaReserves[1], ratios[0], ratios[1]),
            1e18,
            emaReserves[0]
        );
        m.pegBeanReserve = Math.mulDiv(m.pairedReserve, ratios[0], ratios[1], Math.Rounding.Ceil);
        m.emaPegBeanReserve = Math.mulDiv(emaReserves[1], ratios[0], ratios[1], Math.Rounding.Ceil);
        m.valuationPriceUsd = Math.mulDiv(m.pegBeanReserve, PPM, m.beanReserve, Math.Rounding.Ceil);
    }

    function _validateConfiguration(
        AutoConvert storage e,
        address well
    ) private view returns (uint8 curve) {
        if (
            e.configuredWellVersion[well] != e.configVersion ||
            !_isCurrentlySoppable(well) ||
            LibAutoConvertConfiguration.configurationHash(well) != e.wellConfigurationHash[well]
        ) revert AutoConvertWellChanged(well);
        curve = _validateCurve(well);
        if (IPintoFeeWell(well).swapFeeBps() < EconomicPolicy.minimumFeeBps())
            revert AutoConvertWellUnsafe(well);
    }

    function _isCurrentlySoppable(address well) private view returns (bool) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        for (uint256 i; i < s.sys.silo.whitelistStatuses.length; ++i) {
            if (s.sys.silo.whitelistStatuses[i].token == well) {
                return
                    s.sys.silo.whitelistStatuses[i].isWhitelistedWell &&
                    s.sys.silo.whitelistStatuses[i].isSoppable;
            }
        }
        return false;
    }
}
