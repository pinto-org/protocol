// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {LibConvert} from "./LibConvert.sol";
import {LibConvertCapacity} from "./LibConvertCapacity.sol";
import {LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {LibDeltaB} from "contracts/libraries/Oracle/LibDeltaB.sol";
import {LibWell} from "contracts/libraries/Well/LibWell.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {IBeanstalkWellFunction} from "contracts/interfaces/basin/IBeanstalkWellFunction.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @title LibConvertPenalty
 * @notice The share of a convert that loses its Grown Stalk, and the Convert Capacity that it uses.
 *
 * BDV keeps its Grown Stalk only if it moves deltaB toward peg, within the Convert Capacity that earlier
 * converts left. That must hold for all Wells together, and for each Well of the convert.
 *
 * Everything is measured on the capped reserves of the Pumps, which do not move within a block, in Beans
 * at the LP supply of those reserves. In that unit the deltaB of a Well is
 *
 *     startSupply * (beans per LP at peg - beans per LP)
 *
 * because Well Functions scale with the LP supply. So the capacity used says exactly how many Beans per LP
 * the Well holds after the converts that used it, on any curve. With its other reserve, which a convert
 * between Beans and LP does not change, that gives its reserves and its LP supply.
 *
 * A convert between Beans and LP is charged from there, by the amount converted only. So converts add up:
 * many use the same capacity as one of their total size, in any order. It makes no difference if one of
 * them hid its move by adding LP in balance, trading back, or bringing the output from elsewhere, and no
 * trade changes the capacity that the convert of another account uses. {LibConvertCapacity} keeps what they
 * used, over any number of blocks. What a direct convert loses because its Well just moved is not part of
 * this, see {missingOutput}.
 *
 * That unit is only good within one Well. Once converts changed its LP supply, a Bean in it is not a Bean in
 * the unit of another Well. So a convert between two Wells is charged as if it was the first one, at the
 * reserves that the converts before it left, see {_measureFromHere}, and no less than without those.
 */
library LibConvertPenalty {
    // A convert can be 1% larger than the Convert Capacity left without a charge. This covers the rounding
    // of the Well Functions, which find the reserves at peg with a limited precision. The capacity is then
    // used up, so the allowance is not given twice.
    uint256 private constant ALLOWANCE = 99;

    // The same for a Well that is all but at peg, where 1% of the capacity is less than the rounding: one
    // part in this many of the Well.
    uint256 private constant MAX_ROUNDING = 1e7;

    // The impact of the LP converted counts from 99% for a convert between two Wells. This covers Well fees,
    // and that the value of LP is taken from its first Bean.
    uint256 private constant MIN_IMPACT_PERCENT = 99;

    // A direct convert may receive this much less than at the price of the Pump, out of {ONE}. In a
    // ConstantProduct2 Well, that is a price that moved by 2%. See {missingOutput}.
    uint256 private constant MAX_MISSING = 0.01e18;

    uint256 private constant ONE = 1e18;

    /**
     * @notice A Well before a convert.
     * @param cappedReserves The capped reserves of its Pump.
     * @param cappedDeltaB The deltaB at `cappedReserves`.
     * @param reserves Its current reserves.
     * @param supply The LP supply of the Well Function at `reserves`. More than the supply of the LP token
     * in a Well that charges fees.
     * @param change How far the calls that the caller chose moved its current deltaB, at `supply`.
     */
    struct WellBefore {
        uint256[] cappedReserves;
        int256 cappedDeltaB;
        uint256[] reserves;
        uint256 supply;
        int256 change;
    }

    /**
     * @param overallConvertCapacity The size of `cappedOverallDeltaB`.
     * @param fromAmount The amount of Beans or LP tokens converted.
     * @param toAmount The amount of LP tokens received. Only needed for a convert between two Wells.
     * @param inputLpSupply The supply of the LP token converted, before the convert. 0 for Beans.
     * @param outputLpSupply The same for the LP token received.
     * @param input The Well converted from. Empty for Beans.
     * @param output The Well converted to. Empty for Beans.
     * @param capacity The Convert Capacity before the convert, and how much earlier converts used of it.
     */
    struct StalkPenaltyParams {
        int256 cappedOverallDeltaB;
        uint256 overallConvertCapacity;
        uint256 bdvConverted;
        address inputToken;
        address outputToken;
        uint256 fromAmount;
        uint256 toAmount;
        uint256 inputLpSupply;
        uint256 outputLpSupply;
        WellBefore input;
        WellBefore output;
        LibConvertCapacity.Capacity capacity;
    }

    /**
     * @notice A Well at its capped reserves, moved by the Convert Capacity that earlier converts used.
     * @param reserves Its reserves after the converts that used it.
     * @param supply The LP supply of the Well Function at `reserves`.
     * @param startSupply The same at the capped reserves.
     * @param startBeans The Beans in `reserves` at `startSupply`.
     * @param deltaB What is left of its capped deltaB. Its size is the Convert Capacity left.
     * @param capacitySupply The LP supply at which its Convert Capacity is counted. The same as `startSupply`,
     * except after {_measureFromHere}.
     *
     * Also used for a Well at its current reserves, which has no `deltaB` here.
     */
    struct CappedWell {
        Call wellFunction;
        uint256 beanIndex;
        uint256[] reserves;
        uint256 supply;
        uint256 startSupply;
        uint256 startBeans;
        int256 deltaB;
        uint256 capacitySupply;
    }

    /**
     * @notice What a convert between two Wells does, in Beans at the LP supply that each Well has before it.
     * @param inputChange How far it moves the deltaB of the Well converted from.
     * @param outputChange How far it moves the deltaB of the Well converted to.
     * @param raised How far removing the LP in Beans only raises deltaB.
     * @param loweredByBeans How far adding the Beans that the LP is removed for lowers it.
     * @param lowered The same for the LP received, if that is more. It is if the output did not come from
     * removing LP in Beans only, which has slippage. If it is less, the BDV that is missing already lost its
     * Grown Stalk.
     * @param value The Beans that the LP is worth.
     */
    struct LpToLp {
        int256 inputChange;
        int256 outputChange;
        uint256 raised;
        uint256 loweredByBeans;
        uint256 lowered;
        uint256 value;
    }

    /**
     * @notice A charge for the last `part` of a convert.
     * @param part Out of {ONE}.
     * @param rate The share of that part that loses its Grown Stalk.
     */
    struct Charge {
        uint256 part;
        uint256 rate;
    }

    /**
     * @notice Reads what the penalty depends on. Must be called before the convert.
     * @dev Reverts if a Pump cannot be read. The charge is then unknown, and a Pipeline Convert accepts any
     * loss of Grown Stalk.
     */
    function prepare(
        address inputToken,
        address outputToken
    ) external view returns (StalkPenaltyParams memory p) {
        p.cappedOverallDeltaB = LibDeltaB.overallCappedDeltaB();
        p.overallConvertCapacity = LibConvert.abs(p.cappedOverallDeltaB);
        p.inputToken = inputToken;
        p.outputToken = outputToken;
        address bean = LibAppStorage.diamondStorage().sys.bean;
        if (inputToken != bean) {
            p.inputLpSupply = IERC20(inputToken).totalSupply();
            p.input = _wellBefore(inputToken);
        }
        if (outputToken != bean) {
            p.outputLpSupply = IERC20(outputToken).totalSupply();
            p.output = _wellBefore(outputToken);
        }
        p.capacity.inputToken = inputToken;
        p.capacity.outputToken = outputToken;
        p.capacity.inputDeltaB = p.input.cappedDeltaB;
        p.capacity.outputDeltaB = p.output.cappedDeltaB;
        p.capacity.overallDeltaB = p.cappedOverallDeltaB;
        p.capacity = LibConvertCapacity.load(p.capacity);
    }

    /**
     * @notice Calculates the BDV that loses its Grown Stalk, and adds the Convert Capacity used to storage.
     * @param p See {prepare}. Needs the amounts of the convert, which are known after it.
     * @param ranCalls True if the caller chose how to convert.
     * @param grownStalk / @param bdv Of the Deposits converted. See {LibConvertCapacity.atStake}.
     */
    function applyStalkPenalty(
        StalkPenaltyParams memory p,
        bool ranCalls,
        uint256 grownStalk,
        uint256 bdv
    ) external returns (uint256 stalkPenaltyBdv) {
        if (ranCalls) {
            p.input.change = _changeSince(p.inputToken, p.input);
            p.output.change = _changeSince(p.outputToken, p.output);
        }
        uint256 overallUsed;
        uint256 inputUsed;
        uint256 outputUsed;
        (stalkPenaltyBdv, overallUsed, inputUsed, outputUsed) = _calculateStalkPenalty(p);

        LibConvertCapacity.use(p.capacity, inputUsed, outputUsed, overallUsed, grownStalk, bdv);
    }

    /**
     * @notice The share of a direct convert between Beans and LP that is missing from its output, out of
     * {ONE}, because its Well was moved against it before the convert.
     * @param p See {prepare}. Before the convert.
     * @dev A direct convert keeps at least the BDV that was recorded for its input, so that its slippage
     * costs no BDV. But an owner who first moves the Well, converts, and moves it back takes the difference
     * out of the Silo. A Pipeline Convert loses that BDV already.
     *
     * The Well is compared with its Pump and nothing else. In particular not with what earlier converts did:
     * those can be repeated, and undone with trades, at little cost. An owner could so move the price that is
     * expected here. So a convert right after others that moved the price is charged as after a trade, until
     * the Pump has followed. That includes the later pieces of a convert that is split.
     *
     * Only the price before the convert counts, at the margin. Its own slippage does not.
     */
    function missingOutput(StalkPenaltyParams memory p) external view returns (uint256) {
        bool fromBeans = p.inputToken == LibAppStorage.diamondStorage().sys.bean;
        WellBefore memory before = fromBeans ? p.output : p.input;
        CappedWell memory w = _wellAtStart(fromBeans ? p.outputToken : p.inputToken, before);
        uint256 expected = _lpPerBean(w);
        uint256 current = _lpPerBean(_currentWell(w, before));
        // From LP, the output is Beans per LP.
        if (!fromBeans) (expected, current) = (current, expected);
        if (current >= Math.mulDiv(expected, ONE - MAX_MISSING, ONE)) return 0;
        return ONE - Math.mulDiv(current, ONE, expected);
    }

    /**
     * @notice Calculates the BDV that loses its Grown Stalk, and the Convert Capacity used.
     */
    function calculateStalkPenalty(
        StalkPenaltyParams memory p
    )
        external
        view
        returns (
            uint256 stalkPenaltyBdv,
            uint256 overallUsed,
            uint256 inputUsed,
            uint256 outputUsed
        )
    {
        return _calculateStalkPenalty(p);
    }

    function _calculateStalkPenalty(
        StalkPenaltyParams memory p
    )
        private
        view
        returns (
            uint256 stalkPenaltyBdv,
            uint256 overallUsed,
            uint256 inputUsed,
            uint256 outputUsed
        )
    {
        // The same token on both sides moves nothing.
        if (p.inputToken == p.outputToken) return (0, 0, 0, 0);

        address bean = LibAppStorage.diamondStorage().sys.bean;
        if (p.inputToken == bean) {
            (stalkPenaltyBdv, overallUsed, outputUsed) = _beanLpPenalty(p, true);
        } else if (p.outputToken == bean) {
            (stalkPenaltyBdv, overallUsed, inputUsed) = _beanLpPenalty(p, false);
        } else {
            return _lpToLpPenalty(p);
        }
    }

    ////// BEANS <> LP //////

    /**
     * @notice The charge of a convert between Beans and LP.
     * @param fromBeans True from Beans to LP, which lowers deltaB. False from LP to Beans, which raises it.
     * @dev A convert is free up to the amount that uses the Convert Capacity left, of its Well or of all
     * Wells, whichever is less. There is none left for a convert against either peg.
     *
     * It uses the capacity of its Well for all it converts, as far as that goes toward peg. The overall
     * capacity is what the Wells have together, so it uses no more of that than of its Well. What goes past
     * the peg of the Well is charged in full, and leaves the capacity of the others to them.
     */
    function _beanLpPenalty(
        StalkPenaltyParams memory p,
        bool fromBeans
    ) private view returns (uint256 penalizedBdv, uint256 overallUsed, uint256 wellUsed) {
        address well = fromBeans ? p.outputToken : p.inputToken;
        CappedWell memory w = fromBeans
            ? _cappedWell(well, p.output, p.capacity.outputUsed)
            : _cappedWell(well, p.input, p.capacity.inputUsed);
        uint256 amount = fromBeans
            ? p.fromAmount
            : _curveLp(p.fromAmount, p.input.supply, p.inputLpSupply);
        uint256 impact = fromBeans
            ? _impactOfBeans(w, amount)
            : _impactOfSupply(w, amount < w.supply ? w.supply - amount : 0);

        uint256 left = _capacityFor(w.deltaB, fromBeans);
        wellUsed = _useAsIfNotMoved(p, w, fromBeans, amount, Math.min(impact, left));
        // The deltaB of a retired Well is not part of the overall deltaB.
        if (LibWell.isWell(well)) {
            uint256 overallLeft = _capacityFor(_overallDeltaB(p), fromBeans);
            overallUsed = Math.min(wellUsed, overallLeft);
            left = Math.min(left, overallLeft);
        }

        uint256 free = _freeAmount(w, fromBeans, left);
        if (amount > free) penalizedBdv = Math.mulDiv(p.bdvConverted, amount - free, amount);

        // Trades in the calls that the caller chose can still move the Well the other way. That is against
        // peg, if the convert is not.
        int256 change = fromBeans ? p.output.change : p.input.change;
        if (fromBeans ? change > 0 : change < 0) {
            change = _atStart(w, change, fromBeans ? p.output.supply : p.input.supply);
            penalizedBdv = Math.max(
                penalizedBdv,
                _shareOf(p.bdvConverted, LibConvert.abs(change), impact)
            );
        }
    }

    /**
     * @notice What a convert between Beans and LP uses of its Well, if no convert between two Wells had moved the
     * Well.
     * @param w The Well with those.
     * @param used What it uses with those.
     * @dev Those count for one second only. In a Stable2 Well, the same LP moves deltaB less when it is closer to
     * peg. So converts could use less than one without them does.
     */
    function _useAsIfNotMoved(
        StalkPenaltyParams memory p,
        CappedWell memory w,
        bool fromBeans,
        uint256 amount,
        uint256 used
    ) private view returns (uint256) {
        address well = fromBeans ? p.outputToken : p.inputToken;
        uint256 moved = used == 0 ? 0 : LibConvertCapacity.movedNow(well, fromBeans);
        if (moved == 0) return used;
        amount = Math.min(amount, _freeAmount(w, fromBeans, used));
        w = _wellAtStart(well, fromBeans ? p.output : p.input);
        uint256 usedBefore = fromBeans ? p.capacity.outputUsed : p.capacity.inputUsed;
        (uint256 usedNow, ) = LibConvertCapacity.usedNow(well, fromBeans);
        _moveTo(w, well, usedBefore > moved ? usedBefore - moved : 0, usedNow);
        uint256 impact = fromBeans
            ? _impactOfBeans(w, amount)
            : _impactOfSupply(w, amount < w.supply ? w.supply - amount : 0);
        return Math.max(used, Math.min(impact, _capacityFor(w.deltaB, fromBeans)));
    }

    ////// LP -> LP //////

    /**
     * @notice The charge of a convert between two Wells.
     * @dev The deltaB moved against peg, or toward it over the Convert Capacity, is charged as a share of
     * the value of the LP. That is the change of the two Wells, or of all Wells together if it is more.
     *
     * A change is charged from the point where it reaches peg or uses up the capacity. So every part of the
     * convert has its own charge, as if it was converted on its own: see {_totalCharge}.
     *
     * Converts that hid their effect count as if they had moved the Wells, which can make them look closer to
     * peg than they are. So a convert is also charged at least as much as if there had been none.
     * Otherwise an owner could use up the capacity of a Well whose LP is mostly Beans, to leave it for free.
     */
    function _lpToLpPenalty(
        StalkPenaltyParams memory p
    )
        private
        view
        returns (uint256 penalizedBdv, uint256 overallUsed, uint256 inputUsed, uint256 outputUsed)
    {
        CappedWell memory a = _wellAtStart(p.inputToken, p.input);
        CappedWell memory b = _wellAtStart(p.outputToken, p.output);
        uint256 leastBdv;
        if (p.capacity.inputUsed > 0 || p.capacity.outputUsed > 0) {
            (leastBdv, , , ) = _chargeBetween(p, a, b, p.cappedOverallDeltaB);
            _moveByConverts(a, p.inputToken, p.capacity.inputUsed);
            _moveByConverts(b, p.outputToken, p.capacity.outputUsed);
            _measureFromHere(a);
            _measureFromHere(b);
        }
        (penalizedBdv, overallUsed, inputUsed, outputUsed) = _chargeBetween(
            p,
            a,
            b,
            _overallDeltaB(p)
        );
        penalizedBdv = Math.max(penalizedBdv, leastBdv);
    }

    /**
     * @notice The charge of a convert between two Wells in the given states, and the capacity it uses.
     * @dev Capacity is shared by everyone who converts. A convert uses no more of it than what is left of the
     * moves of its LP after they cancel out, and of a Well only if its LP moves that one toward peg. The rest
     * can be undone for nothing: by trades, or by converting back in balance. Otherwise one Deposit could use
     * up the capacity of everyone.
     */
    function _chargeBetween(
        StalkPenaltyParams memory p,
        CappedWell memory a,
        CappedWell memory b,
        int256 overallDeltaB
    )
        private
        view
        returns (uint256 penalizedBdv, uint256 overallUsed, uint256 inputUsed, uint256 outputUsed)
    {
        LpToLp memory c = _lpToLp(p, a, b);

        // Adding LP to a Well is what lowers deltaB, so above peg the overall capacity is used in the unit of
        // the Well converted to. That unit is less than a Bean once the Well has grown.
        bool grown = overallDeltaB > 0 && b.supply > b.capacitySupply;
        if (grown) {
            overallDeltaB = int256(Math.mulDiv(uint256(overallDeltaB), b.supply, b.capacitySupply));
        }

        Charge[5] memory charges;
        (inputUsed, charges[0]) = _chargeFor(a.deltaB, c.inputChange, c.value);
        (outputUsed, charges[1]) = _chargeFor(b.deltaB, c.outputChange, c.value);
        bool inputCounts = LibWell.isWell(p.inputToken);
        overallUsed = _overallCharges(overallDeltaB, inputCounts, c, charges);
        penalizedBdv = Math.mulDiv(p.bdvConverted, _totalCharge(charges), ONE);

        // The deltaB of a retired Well is not part of the overall deltaB.
        int256 change = _leastChange(inputCounts ? c.raised : 0, c.lowered);
        uint256 most = Math.min((LibConvert.abs(change) * 100) / MIN_IMPACT_PERCENT, c.value);
        overallUsed = Math.min(overallUsed, most);
        if (grown) overallUsed = _capacityOf(b, overallUsed);
        (inputUsed, p.capacity.inputMoved) = a.deltaB < 0
            ? _usedAndMoved(a, inputUsed, change > 0 ? most : 0)
            : (0, 0);
        (outputUsed, p.capacity.outputMoved) = b.deltaB > 0
            ? _usedAndMoved(b, outputUsed, change < 0 ? most : 0)
            : (0, 0);
    }

    /// @return used The part of `toward` that uses the capacity of the Well, up to `most`.
    /// @return moved The rest. See {LibConvertCapacity.use}.
    function _usedAndMoved(
        CappedWell memory w,
        uint256 toward,
        uint256 most
    ) private pure returns (uint256 used, uint256 moved) {
        used = _capacityOf(w, Math.min(toward, most));
        moved = _capacityOf(w, toward) - used;
    }

    /**
     * @notice Adds the charges for the change in the overall deltaB to `charges`.
     * @dev Calls can hide the move of one Well, or of both. So it counts as at least what removing and
     * adding the LP in Beans only does, for both measures of how much that is.
     * @param inputCounts False if the Well converted from is retired. Only the other one then moves the
     * overall deltaB.
     */
    function _overallCharges(
        int256 deltaB,
        bool inputCounts,
        LpToLp memory c,
        Charge[5] memory charges
    ) private pure returns (uint256 used) {
        if (!inputCounts) {
            (used, charges[2]) = _chargeFor(deltaB, c.outputChange, c.value);
            return used;
        }

        int256[3] memory changes = [
            c.inputChange + c.outputChange,
            _leastChange(c.raised, c.lowered),
            _leastChange(c.raised, c.loweredByBeans)
        ];
        for (uint256 i; i < 3; ++i) {
            uint256 toward;
            (toward, charges[2 + i]) = _chargeFor(deltaB, changes[i], c.value);
            used = Math.max(used, toward);
        }
    }

    /// @notice The charge for a change in deltaB, and the part of the change toward peg.
    function _chargeFor(
        int256 deltaB,
        int256 change,
        uint256 value
    ) private pure returns (uint256 toward, Charge memory charge) {
        toward = LibConvert.calculateTowardsPeg(deltaB, deltaB + change);
        uint256 against = LibConvert.calculateAgainstPeg(deltaB, deltaB + change);
        if (against > 0) {
            uint256 size = LibConvert.abs(change);
            charge.part = Math.mulDiv(against, ONE, size);
            charge.rate = _shareOf(ONE, size, value);
        }
    }

    /**
     * @notice The share of the convert that is charged.
     * @param charges Of the input, the output, and all Wells together.
     * @dev Goes from the end of the convert, where most charges apply, to its start. A part that is charged
     * for both Wells cannot lose more than itself. If the convert was charged as a whole instead, the rest of
     * it would pay for that, and the same convert in pieces would keep more.
     */
    function _totalCharge(Charge[5] memory charges) private pure returns (uint256 total) {
        uint256 done;
        while (true) {
            uint256 next = type(uint256).max;
            uint256 wells;
            uint256 overall;
            for (uint256 i; i < charges.length; ++i) {
                if (charges[i].part <= done) continue;
                next = Math.min(next, charges[i].part);
                if (i < 2) wells += charges[i].rate;
                else overall = Math.max(overall, charges[i].rate);
            }
            if (next == type(uint256).max) return total;
            total += Math.mulDiv(next - done, Math.min(Math.max(wells, overall), ONE), ONE);
            done = next;
        }
    }

    /**
     * @notice Measures a convert between two Wells.
     * @dev Compares how far the calls moved a Well with how far the same LP moves it if it is removed or
     * added in Beans only: all the way in that case, and not at all if it is in balance. The same part of
     * that is taken at the capped reserves. So a trade of someone else before the convert does not change
     * the result, though it changes what the LP is worth.
     */
    function _lpToLp(
        StalkPenaltyParams memory p,
        CappedWell memory a,
        CappedWell memory b
    ) private view returns (LpToLp memory c) {
        uint256 lpIn = _curveLp(p.fromAmount, p.input.supply, p.inputLpSupply);
        uint256 lpOut = _curveLp(p.toAmount, p.output.supply, p.outputLpSupply);
        // LP worth more than the LP converted is new principal, and not part of the convert.
        uint256 lpPerBean = _lpPerBean(a);
        if (lpPerBean > 0) {
            lpOut = Math.min(lpOut, Math.mulDiv(lpIn, _lpPerBean(b), lpPerBean));
        }

        (c.raised, c.lowered, c.value) = _impactOfLp(a, b, lpIn, lpOut);
        if (b.supply > 0 && c.value > 0) c.loweredByBeans = _impactOfBeans(b, c.value);
        c.lowered = Math.max(c.lowered, c.loweredByBeans);
        if (p.input.change == 0 && p.output.change == 0) return c;

        (uint256 raised, uint256 lowered, ) = _impactOfLp(
            _currentWell(a, p.input),
            _currentWell(b, p.output),
            lpIn,
            lpOut
        );
        c.inputChange = _partOf(p.input.change, raised, c.raised);
        c.outputChange = -_partOf(-p.output.change, lowered, c.lowered);
    }

    /**
     * @notice The impact of moving LP from one Well to the other, if it is removed and added in Beans only.
     * @return raised How far that raises deltaB in `a`.
     * @return lowered How far it lowers deltaB in `b`.
     * @return value The Beans removed.
     * @dev Converts that used capacity but did not really move the Well can leave it with less LP at the capped
     * reserves than this one has. It then counts as more than one convert of all the LP that is left there.
     */
    function _impactOfLp(
        CappedWell memory a,
        CappedWell memory b,
        uint256 lpIn,
        uint256 lpOut
    ) private view returns (uint256 raised, uint256 lowered, uint256 value) {
        uint256 part = Math.min(lpIn, a.supply);
        uint256 beans = a.reserves[a.beanIndex];
        uint256 beansLeft = _beansAt(a, a.supply - part);
        raised = _distance(a, beansLeft, a.supply - part);
        if (beans > beansLeft) value = beans - beansLeft;
        if (part > 0 && part < lpIn) {
            raised = Math.mulDiv(raised, lpIn, part);
            value = Math.mulDiv(value, lpIn, part);
        }
        if (b.supply > 0) lowered = _impactOfSupply(b, b.supply + lpOut);
    }

    /// @dev `impact * change / fullChange`, at most `impact`. Negative if `change` is.
    function _partOf(
        int256 change,
        uint256 fullChange,
        uint256 impact
    ) private pure returns (int256) {
        if (change > 0 && uint256(change) >= fullChange) return int256(impact);
        if (change == 0 || fullChange == 0) return 0;
        uint256 size = Math.mulDiv(LibConvert.abs(change), impact, fullChange);
        return change > 0 ? int256(size) : -int256(size);
    }

    /// @dev `raised - lowered`, less the 1% that each can be off.
    function _leastChange(uint256 raised, uint256 lowered) private pure returns (int256 change) {
        change = int256((raised * MIN_IMPACT_PERCENT) / 100) - int256(lowered);
        if (change > 0) return change;
        change = int256(raised) - int256((lowered * MIN_IMPACT_PERCENT) / 100);
        return change < 0 ? change : int256(0);
    }

    ////// CONVERT CAPACITY //////

    /// @notice What is left of the overall capped deltaB after earlier converts.
    function _overallDeltaB(StalkPenaltyParams memory p) private pure returns (int256) {
        uint256 used = p.capacity.overallUsed;
        int256 left = p.overallConvertCapacity > used
            ? int256(p.overallConvertCapacity - used)
            : int256(0);
        return p.cappedOverallDeltaB < 0 ? -left : left;
    }

    /// @notice The Convert Capacity for a change in one direction.
    function _capacityFor(int256 deltaB, bool lowers) private pure returns (uint256) {
        return (deltaB > 0) == lowers ? LibConvert.abs(deltaB) : 0;
    }

    function _cappedWell(
        address well,
        WellBefore memory before,
        uint256 used
    ) private view returns (CappedWell memory w) {
        w = _wellAtStart(well, before);
        _moveByConverts(w, well, used);
    }

    /// @notice A Well at its capped reserves, with all of its Convert Capacity.
    function _wellAtStart(
        address well,
        WellBefore memory before
    ) private view returns (CappedWell memory w) {
        w.deltaB = before.cappedDeltaB;
        // A copy, because the converts before this one move them.
        w.reserves = new uint256[](before.cappedReserves.length);
        for (uint256 i; i < w.reserves.length; ++i) w.reserves[i] = before.cappedReserves[i];
        w.wellFunction = IWell(well).wellFunction();
        w.beanIndex = LibWell.getBeanIndexFromWell(well);
        w.startBeans = w.reserves[w.beanIndex];
        w.startSupply = _supplyWith(w, w.startBeans);
        w.supply = w.startSupply;
        w.capacitySupply = w.startSupply;
    }

    /**
     * @notice Moves a Well by the Convert Capacity that earlier converts used.
     * @dev If its Pump has followed the change in LP supply already, the Well is at that price with the LP
     * supply of its capped reserves. It has not followed converts between two Wells in this second, nor what
     * converts use in this second only.
     */
    function _moveByConverts(CappedWell memory w, address well, uint256 used) private view {
        if (used == 0) return;
        _moveTo(w, well, used, LibConvertCapacity.notFollowedNow(well, w.deltaB > 0));
    }

    /// @param moved The part of `used` that the Pump has not followed at all.
    function _moveTo(CappedWell memory w, address well, uint256 used, uint256 moved) private view {
        used = Math.min(used, LibConvert.abs(w.deltaB));
        if (used == 0) return;
        moved = Math.min(used, moved);
        bool lowers = w.deltaB > 0;
        // The LP supply without those.
        uint256 supply;
        if (moved > 0) {
            used -= moved;
            (, supply) = _wellWith(w, lowers ? w.startBeans + used : w.startBeans - used);
            used += moved;
        }
        if (lowers) {
            w.deltaB -= int256(used);
            w.startBeans += used;
        } else {
            w.deltaB += int256(used);
            w.startBeans -= used;
        }
        (w.reserves[w.beanIndex], w.supply) = _wellWith(w, w.startBeans);
        if (w.supply == 0) return;
        if (moved == 0) supply = w.supply;
        supply = Math.mulDiv(
            LibConvertCapacity.lpSupplyAfter(well, lowers, w.startSupply, supply),
            w.supply,
            supply
        );
        if (supply == w.supply) return;
        for (uint256 i; i < w.reserves.length; ++i) {
            w.reserves[i] = Math.mulDiv(w.reserves[i], supply, w.supply);
        }
        w.supply = supply;
    }

    /**
     * @notice Measures a Well in Beans at its LP supply after the earlier converts, as if the Pump had
     * caught up with them. Beans of two Wells can be compared in this unit, and with the value of a convert.
     */
    function _measureFromHere(CappedWell memory w) private pure {
        if (w.supply == w.startSupply) return;
        uint256 deltaB = Math.mulDiv(
            LibConvert.abs(w.deltaB),
            w.supply,
            w.startSupply,
            Math.Rounding.Ceil
        );
        w.deltaB = w.deltaB < 0 ? -int256(deltaB) : int256(deltaB);
        w.startSupply = w.supply;
        w.startBeans = w.reserves[w.beanIndex];
    }

    /// @notice The Convert Capacity of the Well that `beans` use, if they are measured by {_measureFromHere}.
    function _capacityOf(CappedWell memory w, uint256 beans) private pure returns (uint256) {
        if (w.supply == w.capacitySupply || w.supply == 0) return beans;
        return Math.mulDiv(beans, w.capacitySupply, w.supply, Math.Rounding.Ceil);
    }

    ////// CURRENT RESERVES //////

    function _wellBefore(address well) private view returns (WellBefore memory w) {
        (w.cappedDeltaB, w.cappedReserves) = LibDeltaB.cappedReservesDeltaB(well);
        require(w.cappedReserves.length > 0, "Convert: Failed to read capped reserves");
        (w.reserves, w.supply) = _currentReserves(well);
    }

    function _currentReserves(
        address well
    ) private view returns (uint256[] memory reserves, uint256 supply) {
        reserves = IWell(well).getReserves();
        Call memory f = IWell(well).wellFunction();
        supply = IBeanstalkWellFunction(f.target).calcLpTokenSupply(reserves, f.data);
    }

    /**
     * @notice How far the current deltaB of a Well moved since `before`.
     * @dev A Well at the same price has the same Beans per LP, so the difference does not depend on the peg.
     * A Well without any LP has no price. 0 for Beans.
     */
    function _changeSince(address well, WellBefore memory before) private view returns (int256) {
        if (before.supply == 0) return 0;
        (uint256[] memory reserves, uint256 supply) = _currentReserves(well);
        if (supply == 0) return 0;
        uint256 i = LibWell.getBeanIndexFromWell(well);
        return int256(before.reserves[i]) - int256(Math.mulDiv(reserves[i], before.supply, supply));
    }

    function _currentWell(
        CappedWell memory capped,
        WellBefore memory current
    ) private pure returns (CappedWell memory w) {
        w.wellFunction = capped.wellFunction;
        w.beanIndex = capped.beanIndex;
        w.reserves = current.reserves;
        w.supply = w.startSupply = current.supply;
        w.startBeans = w.reserves[w.beanIndex];
    }

    ////// CURVE //////

    /// @notice How far deltaB falls if `amount` Beans are added to the Well.
    function _impactOfBeans(CappedWell memory w, uint256 amount) private view returns (uint256) {
        uint256 beans = w.reserves[w.beanIndex] + amount;
        return _distance(w, beans, _supplyWith(w, beans));
    }

    /// @notice How far deltaB moves if Beans are added or removed until the LP supply is `supply`.
    function _impactOfSupply(CappedWell memory w, uint256 supply) private view returns (uint256) {
        return _distance(w, _beansAt(w, supply), supply);
    }

    function _distance(
        CappedWell memory w,
        uint256 beans,
        uint256 supply
    ) private pure returns (uint256) {
        if (supply > 0) beans = Math.mulDiv(beans, w.startSupply, supply);
        return beans > w.startBeans ? beans - w.startBeans : w.startBeans - beans;
    }

    /// @notice The Beans that can be added to the Well, or the LP that can be removed from it, for free.
    function _freeAmount(
        CappedWell memory w,
        bool fromBeans,
        uint256 capacity
    ) private view returns (uint256 amount) {
        if (capacity == 0) return 0;
        uint256 size;
        if (fromBeans) {
            size = w.reserves[w.beanIndex];
            (uint256 beans, ) = _wellWith(w, w.startBeans + capacity);
            if (beans > size) amount = beans - size;
        } else {
            size = w.supply;
            (, uint256 supply) = _wellWith(w, w.startBeans - capacity);
            if (supply < size) amount = size - supply;
        }
        return (amount * 100) / ALLOWANCE + size / MAX_ROUNDING;
    }

    /**
     * @notice The Beans and the LP supply of the Well if it held `startBeans` at `startSupply`.
     * @dev At that supply its other reserve would be `otherAtStart`. It is the one in `reserves`, which a
     * convert between Beans and LP does not change. So Beans and supply are larger by the same factor.
     */
    function _wellWith(
        CappedWell memory w,
        uint256 startBeans
    ) private view returns (uint256 beans, uint256 supply) {
        if (startBeans == 0) return (0, 0);
        uint256 otherIndex = w.beanIndex == 0 ? 1 : 0;
        uint256 current = w.reserves[w.beanIndex];
        w.reserves[w.beanIndex] = startBeans;
        uint256 otherAtStart = Math.max(
            IBeanstalkWellFunction(w.wellFunction.target).calcReserve(
                w.reserves,
                otherIndex,
                w.startSupply,
                w.wellFunction.data
            ),
            1
        );
        w.reserves[w.beanIndex] = current;
        uint256 other = w.reserves[otherIndex];
        beans = Math.mulDiv(startBeans, other, otherAtStart);
        supply = Math.mulDiv(w.startSupply, other, otherAtStart);
    }

    /// @notice The LP supply if the Well held `beans` and its other reserve.
    function _supplyWith(CappedWell memory w, uint256 beans) private view returns (uint256 supply) {
        uint256 current = w.reserves[w.beanIndex];
        w.reserves[w.beanIndex] = beans;
        supply = IBeanstalkWellFunction(w.wellFunction.target).calcLpTokenSupply(
            w.reserves,
            w.wellFunction.data
        );
        w.reserves[w.beanIndex] = current;
    }

    /// @notice The Beans if the Well had an LP supply of `supply` and its other reserve.
    function _beansAt(CappedWell memory w, uint256 supply) private view returns (uint256) {
        if (supply == 0) return 0;
        return
            IBeanstalkWellFunction(w.wellFunction.target).calcReserve(
                w.reserves,
                w.beanIndex,
                supply,
                w.wellFunction.data
            );
    }

    /// @dev LP burned to remove one Bean, the same measure of value as {LibWellBdv.bdv}. Less if the Well
    /// holds hardly any.
    function _lpPerBean(CappedWell memory w) private view returns (uint256) {
        uint256 beans = w.reserves[w.beanIndex];
        uint256 one = Math.min(1e6, beans / 2);
        if (one == 0) return 0;
        return Math.mulDiv(_supplyWith(w, beans) - _supplyWith(w, beans - one), 1e6, one);
    }

    /// @notice An amount of LP tokens in the LP supply of the Well Function.
    function _curveLp(
        uint256 amount,
        uint256 curveSupply,
        uint256 lpSupply
    ) private pure returns (uint256) {
        return amount == 0 ? 0 : Math.mulDiv(amount, curveSupply, lpSupply);
    }

    /// @notice A change in the current deltaB of the Well, in the unit of its capped deltaB.
    /// @param curveSupply The LP supply that `change` was measured at.
    function _atStart(
        CappedWell memory w,
        int256 change,
        uint256 curveSupply
    ) private pure returns (int256) {
        if (change == 0) return 0;
        uint256 size = Math.mulDiv(LibConvert.abs(change), w.startSupply, curveSupply);
        return change > 0 ? int256(size) : -int256(size);
    }

    /// @notice `amount * part / whole`, at most `amount`.
    function _shareOf(uint256 amount, uint256 part, uint256 whole) private pure returns (uint256) {
        return part >= whole ? (part == 0 ? 0 : amount) : Math.mulDiv(amount, part, whole);
    }
}
