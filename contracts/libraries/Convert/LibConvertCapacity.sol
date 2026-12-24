// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {IBeanstalkWellFunction} from "contracts/interfaces/basin/IBeanstalkWellFunction.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {ICappedReservesPump} from "contracts/interfaces/basin/pumps/ICappedReservesPump.sol";
import {LibTokenSilo} from "contracts/libraries/Silo/LibTokenSilo.sol";
import {LibWhitelistedTokens} from "contracts/libraries/Silo/LibWhitelistedTokens.sol";
import {LibWell} from "contracts/libraries/Well/LibWell.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {PRBMathSD59x18} from "@prb/math/contracts/PRBMathSD59x18.sol";
import {PRBMathUD60x18} from "@prb/math/contracts/PRBMathUD60x18.sol";

/**
 * @title LibConvertCapacity
 * @notice How much of the Convert Capacity earlier converts used, and when it returns.
 *
 * The capacity of a Well is the deltaB of the capped reserves of its Pump. A convert does not change those
 * right away, and never does if it is hidden or undone by a trade. So for each Well, the Diamond stores where
 * converts have left it: a point on its curve, between its capped reserves and peg. The capacity left is the
 * distance from there to peg.
 *
 * If the price then moves away from peg, the capped reserves can be further from that point than the converts
 * moved it. So the Diamond also stores how much they used in total, and never counts more than that as
 * used.
 *
 * That point moves back, away from peg, until the capped reserves are closer to peg than it is:
 *  - at {SPEED}, and
 *  - only by as much as the Pump did not move toward peg itself in that time. While the Pump follows the
 *    converts, what they used is still missing from the Well's deltaB, so nothing returns.
 * The total falls by as many Beans as the point moves back, and goes on falling at that speed once the capped
 * reserves are there. What they followed does not lower it: the price can go back to where it was.
 *
 * So converts in many pieces, over any number of blocks, use what one convert of their total size uses. It
 * makes no difference if a piece is hidden, or if the price is moved to peg and back in between.
 *
 * There is a point for each direction. Converts of the other direction do not move it back.
 *
 * A convert between two Wells moves both, and uses only what does not cancel out: the rest can be undone for
 * nothing, so others must not pay for it. But the Pumps do not report it right away. So what its LP moved
 * also counts as used, for all converts in the same second. That way, two converts in one transaction are
 * charged like two with time in between.
 *
 * The same holds for a convert of a Deposit with little at stake, see {atStake}: all of it counts until the
 * end of its second, and only the part at stake counts after that.
 */
library LibConvertCapacity {
    using SafeCast for uint256;
    using SafeCast for int256;

    /**
     * @notice A point on the curve of a Well. Prices are in the Bean amount that one of the other token is
     * worth, as the natural logarithm with 18 decimals. Adding Beans increases them.
     * @param beans The Beans that the Well holds there, at an LP supply of `supply`.
     * @param total The Beans that converts used in total, at the same LP supply.
     * @param timestamp The time of the last convert.
     * @param supply The LP supply of the capped reserves at the last convert.
     * @param lpAfter The LP supply after the last convert. A Pump follows it faster than it follows the price.
     * @param price The price at the point.
     * @param pumpPrice The price of the capped reserves at the last convert.
     * @param overallMore How many more Beans the converts used of the overall capacity than of the Well's.
     * The point is at the larger of both.
     */
    struct Point {
        uint96 beans;
        uint96 total;
        uint32 timestamp;
        uint112 supply;
        uint112 lpAfter;
        int72 price;
        int72 pumpPrice;
        int96 overallMore;
    }

    /**
     * @notice The capacity of a convert. A token is ignored if its deltaB is 0, as that of Beans is.
     * @param inputDeltaB The capped deltaB of the Well converted from.
     * @param outputDeltaB The same for the Well converted to.
     * @param overallDeltaB The same for all Wells.
     * @param inputUsed The part of the size of `inputDeltaB` that earlier converts used.
     * @param inputMoved How far the LP of a convert between two Wells moved the Well converted from toward peg,
     * on top of what it uses. Set by the convert, see {use}.
     * @param outputMoved The same for the Well converted to.
     */
    struct Capacity {
        address inputToken;
        address outputToken;
        int256 inputDeltaB;
        int256 outputDeltaB;
        int256 overallDeltaB;
        uint256 inputUsed;
        uint256 outputUsed;
        uint256 overallUsed;
        uint256 inputMoved;
        uint256 outputMoved;
    }

    /// @notice Beans that converts added to or moved in a Well, at the time of the last one.
    struct BeansMoved {
        uint192 amount;
        uint64 timestamp;
    }

    /**
     * @notice What converts used in one second that does not count after it, see {use}. As {Used}.
     */
    struct UsedNow {
        uint96 ofWell;
        uint96 ofOverall;
        uint64 timestamp;
    }

    /**
     * @param points By Well, and by whether the converts lowered its deltaB.
     * @param beansAdded By Well. For the penalty on converts from Beans to LP, see {beansNotInEma}.
     * @param moved By Well and direction, as `points`. What converts between two Wells moved in one second.
     * @param usedNow By Well and direction, as `points`. What converts used in one second on top of the point.
     * @param beansAddedNow By Well. Beans that converts added in one second on top of `beansAdded`.
     */
    struct CapacityStorage {
        mapping(address => mapping(bool => Point)) points;
        mapping(address => BeansMoved) beansAdded;
        mapping(address => mapping(bool => BeansMoved)) moved;
        mapping(address => mapping(bool => UsedNow)) usedNow;
        mapping(address => BeansMoved) beansAddedNow;
    }

    /// @notice A Well at its capped reserves.
    struct PumpState {
        Call wellFunction;
        uint256[] reserves;
        uint256 beanIndex;
        uint256 supply;
        int256 price;
    }

    // Not in AppStorage, such that its layout does not change.
    bytes32 private constant CAPACITY_POSITION = keccak256("pinto.storage.convert.capacity");

    // 0.04156% of the price per second, continuously: 5% in two minutes. The Pumps follow a price much
    // faster, so moving it to peg and back would otherwise return the capacity within a few blocks.
    uint256 internal constant SPEED = 0.0004156e18;

    // A point has moved back by a factor of 400 in price by then.
    uint256 internal constant MAX_AGE = 4 hours;

    // The half-life of the EMA reserves in the Pumps of Pinto's Wells, in seconds.
    uint256 internal constant EMA_HALF_LIFE = 125;

    uint256 private constant ONE = 1e18;

    // A Stable2 Well Function can fail to find a price, at reserves far off balance.
    int256 private constant UNKNOWN = type(int72).min;

    /**
     * @notice Sets how much capacity is used.
     * @param c The tokens and deltaBs. The amounts used are replaced.
     */
    function load(Capacity memory c) external view returns (Capacity memory) {
        c.overallUsed = 0;
        bool lowers = c.overallDeltaB > 0;
        address[] memory wells = LibWhitelistedTokens.getWhitelistedWellLpTokens();
        for (uint256 i; i < wells.length; ++i) {
            (Used memory used, ) = _used(wells[i], lowers);
            (, uint256 ofOverallNow) = usedNow(wells[i], lowers);
            c.overallUsed += used.ofOverall + ofOverallNow;
        }
        c.inputUsed = usedOfWell(c.inputToken, c.inputDeltaB);
        c.outputUsed = usedOfWell(c.outputToken, c.outputDeltaB);
        return c;
    }

    /**
     * @notice Uses capacity. Never more than there is left.
     * @param c See {load}.
     * @param grownStalk / @param bdv Of the convert. See {atStake}.
     *
     * @dev A convert must not use more than what its own LP moves. Otherwise trades in its calls could use
     * the capacity up for everyone. Doing that by converting back and forth costs all Grown Stalk each time,
     * because converting back is against peg. After that, the Deposit germinates and cannot convert again, or
     * a direct convert gave it what it has for free, which counts only in its own second.
     *
     * All of a convert counts until the end of its second: the Pumps do not move within one, so nothing else
     * shows the converts after it where it left the Wells. After that, only the part at stake counts.
     */
    function use(
        Capacity memory c,
        uint256 input,
        uint256 output,
        uint256 overall,
        uint256 grownStalk,
        uint256 bdv
    ) external {
        input = _atMost(input, c.inputToken, c.inputDeltaB, c.inputUsed);
        output = _atMost(output, c.outputToken, c.outputDeltaB, c.outputUsed);
        overall = Math.min(overall, _sub(_abs(c.overallDeltaB), c.overallUsed));
        _storeMoved(c.inputToken, c.inputDeltaB > 0, c.inputMoved);
        _storeMoved(c.outputToken, c.outputDeltaB > 0, c.outputMoved);
        if (input == 0 && output == 0 && overall == 0) return;

        // What a convert between two Wells uses of the overall capacity is stored for the one that moved in
        // that direction. The deltaB of a retired Well is not part of the overall deltaB.
        bool isInput = LibWell.isWell(c.inputToken);
        if (isInput && LibWell.isWell(c.outputToken)) {
            isInput = c.overallDeltaB < 0;
        } else {
            // BDV over the capacity of its Well loses all Grown Stalk, and does not use any for others.
            overall = Math.min(overall, isInput ? input : output);
            if (!isInput && !LibWell.isWell(c.outputToken)) overall = 0;
        }

        uint256 part = atStake(grownStalk, bdv);
        if (part < ONE) {
            (uint256 inputNow, uint256 outputNow, uint256 overallNow) = (input, output, overall);
            input = (input * part) / ONE;
            output = (output * part) / ONE;
            overall = (overall * part) / ONE;
            overallNow -= overall;
            _useOfToken(
                c.inputToken,
                c.inputDeltaB,
                inputNow - input,
                c.overallDeltaB,
                isInput ? overallNow : 0,
                true
            );
            _useOfToken(
                c.outputToken,
                c.outputDeltaB,
                outputNow - output,
                c.overallDeltaB,
                isInput ? 0 : overallNow,
                true
            );
        }
        _useOfToken(
            c.inputToken,
            c.inputDeltaB,
            input,
            c.overallDeltaB,
            isInput ? overall : 0,
            false
        );
        _useOfToken(
            c.outputToken,
            c.outputDeltaB,
            output,
            c.overallDeltaB,
            isInput ? 0 : overall,
            false
        );
    }

    /**
     * @notice The part of a convert that counts for those after it, out of 1e18.
     * @dev A direct convert leaves a Deposit at least as much Grown Stalk as it needs to not germinate, also if
     * it loses all of it. So a Deposit that only has that much gets it from the protocol each time, has nothing
     * to lose, and could convert back and forth for free. A convert counts in full if it has at least twice as
     * much, which takes a Season. The rest counts in its own second only, see {use}.
     */
    function atStake(uint256 grownStalk, uint256 bdv) public view returns (uint256) {
        address[] memory tokens = LibWhitelistedTokens.getWhitelistedTokens();
        uint256 free;
        for (uint256 i; i < tokens.length; ++i) {
            free = Math.max(
                free,
                LibTokenSilo.calculateGrownStalkAtNonGerminatingStem(tokens[i], bdv)
            );
        }
        if (grownStalk >= 2 * free) return ONE;
        return grownStalk > free ? Math.mulDiv(grownStalk - free, ONE, free) : 0;
    }

    ////// THE WELL AFTER EARLIER CONVERTS //////

    /**
     * @notice The LP supply of a Well after the earlier converts that used its Convert Capacity.
     * @param lpSupply The LP supply of its capped reserves.
     * @param moved The LP supply if those converts had moved it from there.
     * @dev The Pump can have followed a part of the change in LP supply already, before it follows the price.
     */
    function lpSupplyAfter(
        address well,
        bool lowered,
        uint256 lpSupply,
        uint256 moved
    ) external view returns (uint256) {
        (uint256 growth, uint256 base) = _notFollowed(
            _capacityStorage().points[well][lowered].lpAfter,
            lpSupply,
            moved,
            lpSupply
        );
        return Math.mulDiv(lpSupply, growth, base);
    }

    /**
     * @notice The part of the change in LP supply by the earlier converts that the Pump has not followed yet.
     * @param lpAfter The LP supply after those converts.
     * @param lpSupply The LP supply of the capped reserves.
     * @param growth / @param base The change, as a fraction, if the Pump had not followed any of it.
     */
    function _notFollowed(
        uint256 lpAfter,
        uint256 lpSupply,
        uint256 growth,
        uint256 base
    ) private pure returns (uint256, uint256) {
        bool grew = growth > base;
        if (grew ? lpAfter <= lpSupply : lpAfter >= lpSupply) return (1, 1);
        // Not more than the change itself. The LP supply also changes by the liquidity of others.
        uint256 most = Math.mulDiv(lpSupply, growth, base);
        if (grew ? lpAfter >= most : lpAfter <= most) return (growth, base);
        return (lpAfter, lpSupply);
    }

    ////// CONVERT DOWN PENALTY //////

    /**
     * @notice Records that a convert from Beans to LP adds `amount` Beans to a Well.
     * @param grownStalk / @param bdv Of the convert. All Beans count in this second, and the part at stake
     * after it. See {atStake}.
     */
    function addBeans(address well, uint256 amount, uint256 grownStalk, uint256 bdv) external {
        CapacityStorage storage s = _capacityStorage();
        uint256 counted = Math.mulDiv(amount, atStake(grownStalk, bdv), ONE);
        s.beansAdded[well] = BeansMoved(
            (_beansFading(well) + counted).toUint192(),
            uint64(block.timestamp)
        );
        if (counted == amount) return;
        s.beansAddedNow[well] = BeansMoved(
            (_beansAddedNow(well) + amount - counted).toUint192(),
            uint64(block.timestamp)
        );
    }

    /**
     * @notice The Beans of earlier converts that the EMA reserves of a Well do not include yet.
     * @dev They fade as fast as the EMA follows the Well. So a convert in many pieces pays what one convert of
     * their total size pays, over any number of blocks, also if a piece is hidden or undone.
     */
    function beansNotInEma(address well) public view returns (uint256) {
        return _beansFading(well) + _beansAddedNow(well);
    }

    function _beansFading(address well) private view returns (uint256) {
        BeansMoved memory added = _capacityStorage().beansAdded[well];
        uint256 elapsed = block.timestamp - added.timestamp;
        // One part in a billion is left by then.
        if (elapsed > 30 * EMA_HALF_LIFE) return 0;
        return
            Math.mulDiv(added.amount, 1e18, PRBMathUD60x18.exp2((elapsed * 1e18) / EMA_HALF_LIFE));
    }

    /// @notice Beans that converts added in this second and that do not count after it.
    function _beansAddedNow(address well) private view returns (uint256) {
        BeansMoved memory added = _capacityStorage().beansAddedNow[well];
        return added.timestamp == block.timestamp ? added.amount : 0;
    }

    ////// STORAGE //////

    /// @dev The point does not have what converts between two Wells moved, which `used` includes.
    function _atMost(
        uint256 amount,
        address well,
        int256 deltaB,
        uint256 used
    ) private view returns (uint256) {
        if (amount == 0) return 0;
        used = _sub(used, movedNow(well, deltaB > 0));
        return Math.min(amount, _sub(_abs(deltaB), used));
    }

    /// @param inThisSecond True to count it in this second only, see {use}.
    function _useOfToken(
        address token,
        int256 deltaB,
        uint256 ofWell,
        int256 overallDeltaB,
        uint256 ofOverall,
        bool inThisSecond
    ) private {
        bool lowers = deltaB > 0;
        bool overallLowers = overallDeltaB > 0;
        if (lowers == overallLowers) {
            _record(token, lowers, ofWell, ofOverall, inThisSecond);
        } else {
            _record(token, lowers, ofWell, 0, inThisSecond);
            _record(token, overallLowers, 0, ofOverall, inThisSecond);
        }
    }

    function _record(
        address well,
        bool lowers,
        uint256 ofWell,
        uint256 ofOverall,
        bool inThisSecond
    ) private {
        if (!inThisSecond) return _move(well, lowers, ofWell, ofOverall);
        if (ofWell == 0 && ofOverall == 0) return;
        (uint256 wellNow, uint256 overallNow) = usedNow(well, lowers);
        _capacityStorage().usedNow[well][lowers] = UsedNow(
            (wellNow + ofWell).toUint96(),
            (overallNow + ofOverall).toUint96(),
            uint64(block.timestamp)
        );
    }

    /**
     * @notice What earlier converts used of a Well, now. In Beans at the LP supply of the capped reserves.
     * @param distance From the capped reserves to the point.
     * @param total See {Point}. Without `returned`.
     * @param price The price at the point.
     * @param returned How far in price the total still has to return. Only if the distance is 0.
     */
    struct Used {
        uint256 ofWell;
        uint256 ofOverall;
        uint256 distance;
        uint256 total;
        int256 price;
        uint256 returned;
    }

    /**
     * @notice Uses capacity of a Well. Moves its point toward peg, unless it is further already.
     */
    function _move(address well, bool lowers, uint256 ofWell, uint256 ofOverall) private {
        if (ofWell == 0 && ofOverall == 0) return;
        (Used memory used, PumpState memory pump) = _used(well, lowers);
        if (pump.supply == 0) pump = _pumpState(well);
        require(pump.supply > 0, "Convert: Failed to read capped reserves");
        Point storage point = _capacityStorage().points[well][lowers];

        uint256 beans = pump.reserves[pump.beanIndex];
        if (used.returned > 0 && used.total > 0) used.total = _totalLeft(used, pump, lowers);
        uint256 before = Math.max(used.ofWell, used.ofOverall);
        used.ofWell += ofWell;
        used.ofOverall += ofOverall;
        if (!lowers) {
            // Leaves at least 1, such that there is a price.
            used.ofWell = Math.min(used.ofWell, beans - 1);
            used.ofOverall = Math.min(used.ofOverall, beans - 1);
        }
        uint256 amount = Math.max(used.ofWell, used.ofOverall);

        point.supply = _toUint112(pump.supply);
        point.pumpPrice = pump.price.toInt72();
        // Moves `pump` to where the converts leave it.
        point.lpAfter = _toUint112(_lpAfter(pump, point.lpAfter, before, amount, lowers));
        if (amount > used.distance) (used.distance, used.price) = (amount, _price(pump));
        point.price = used.price.toInt72();
        point.beans = (lowers ? beans + used.distance : beans - used.distance).toUint96();
        point.total = (used.total + amount - before).toUint96();
        point.overallMore = (int256(used.ofOverall) - int256(used.ofWell)).toInt96();
        point.timestamp = block.timestamp.toUint32();
    }

    /**
     * @notice The LP supply after converts that move a Well from `before` to `amount` Beans from its capped
     * reserves. Moves `pump` there.
     * @param lpAfter The LP supply after the converts that moved it to `before`.
     * @dev Converts between Beans and LP change one reserve only. So the LP supply changes by as much as the
     * other reserve changes at a constant LP supply, in the opposite direction.
     */
    function _lpAfter(
        PumpState memory pump,
        uint256 lpAfter,
        uint256 before,
        uint256 amount,
        bool adding
    ) private view returns (uint256) {
        uint256 beans = pump.reserves[pump.beanIndex];
        uint256 other = pump.reserves[pump.beanIndex == 0 ? 1 : 0];
        if (before == 0) {
            lpAfter = pump.supply;
        } else {
            uint256 otherBefore = _moveTo(pump, beans, before, adding);
            (uint256 growth, uint256 base) = _notFollowed(lpAfter, pump.supply, other, otherBefore);
            lpAfter = Math.mulDiv(pump.supply, growth, base);
            other = otherBefore;
        }
        return Math.mulDiv(lpAfter, other, _moveTo(pump, beans, amount, adding));
    }

    /// @notice The used part of the capacity of a Well with a capped deltaB of `deltaB`.
    function usedOfWell(address well, int256 deltaB) public view returns (uint256) {
        if (deltaB == 0) return 0;
        bool lowers = deltaB > 0;
        (Used memory used, ) = _used(well, lowers);
        (uint256 ofWellNow, ) = usedNow(well, lowers);
        return used.ofWell + ofWellNow + movedNow(well, lowers);
    }

    /**
     * @notice What converts between two Wells moved the Well by in this second, on top of what they use. {load}
     * includes it in what is used of the Well.
     */
    function movedNow(address well, bool lowers) public view returns (uint256) {
        BeansMoved memory moved = _capacityStorage().moved[well][lowers];
        return moved.timestamp == block.timestamp ? moved.amount : 0;
    }

    /**
     * @notice What converts used of a Well in this second that does not count after it, see {use}. {load}
     * includes it.
     */
    function usedNow(
        address well,
        bool lowers
    ) public view returns (uint256 ofWell, uint256 ofOverall) {
        UsedNow memory used = _capacityStorage().usedNow[well][lowers];
        if (used.timestamp == block.timestamp) return (used.ofWell, used.ofOverall);
    }

    /**
     * @notice What converts used of a Well in this second that its Pump has not followed at all, and that its
     * point does not have: what converts between two Wells moved, and {usedNow}.
     */
    function notFollowedNow(address well, bool lowers) external view returns (uint256) {
        (uint256 ofWell, ) = usedNow(well, lowers);
        return movedNow(well, lowers) + ofWell;
    }

    function _storeMoved(address well, bool lowers, uint256 amount) private {
        if (amount == 0) return;
        _capacityStorage().moved[well][lowers] = BeansMoved(
            (movedNow(well, lowers) + amount).toUint192(),
            uint64(block.timestamp)
        );
    }

    /**
     * @notice The capacity that earlier converts used and that did not return.
     * @return used All 0 if nothing is used.
     * @return pump The Well at its capped reserves. Its supply is 0 if it was not needed, or has no price.
     */
    function _used(
        address well,
        bool lowers
    ) private view returns (Used memory used, PumpState memory pump) {
        Point memory point = _capacityStorage().points[well][lowers];
        uint256 elapsed = block.timestamp - point.timestamp;
        // A point that was never stored has a supply of 0, and is older than MAX_AGE on any chain but a new one.
        if (point.supply == 0 || elapsed > MAX_AGE) return (used, pump);
        pump = _pumpState(well);
        if (pump.supply == 0) return (used, pump);

        used.total = Math.mulDiv(point.total, pump.supply, point.supply);
        _return(used, point, pump, lowers, elapsed * SPEED);

        uint256 most = Math.min(used.distance, used.total);
        int256 more = (int256(point.overallMore) * int256(pump.supply)) /
            int256(uint256(point.supply));
        used.ofWell = more > 0 ? _sub(most, uint256(more)) : most;
        used.ofOverall = more < 0 ? _sub(most, uint256(-more)) : most;
    }

    /**
     * @notice Sets the distance and price of `used` to what they are now, and lowers its total.
     * @param returned How far in price a point moves back in the time since the last convert.
     * @dev The point moves back in price. The Beans are the same share of the distance as the price is. That is
     * never less than the Beans on the curve, except for a few percent in a ConstantProduct2 Well: between
     * the capped reserves and peg, a Bean changes the price most at the capped reserves.
     */
    function _return(
        Used memory used,
        Point memory point,
        PumpState memory pump,
        bool lowers,
        uint256 returned
    ) private pure {
        uint256 beans = pump.reserves[pump.beanIndex];
        uint256 pointBeans = Math.mulDiv(point.beans, pump.supply, point.supply);
        uint256 distance = lowers ? _sub(pointBeans, beans) : _sub(beans, pointBeans);
        (used.distance, used.price) = (distance, point.price);

        // Without a price, the point stays for {MAX_AGE}, or until the capped reserves get there.
        if (point.price == UNKNOWN || point.pumpPrice == UNKNOWN || pump.price == UNKNOWN) return;
        uint256 back = _sub(returned, _increase(point.pumpPrice, pump.price, lowers));
        if (back == 0) return;
        uint256 priceDistance = _increase(pump.price, point.price, lowers);
        if (back >= priceDistance) {
            (used.distance, used.price) = (0, pump.price);
            used.total = _sub(used.total, distance);
            used.returned = back - priceDistance;
            return;
        }
        used.price += lowers ? -int256(back) : int256(back);
        used.distance = Math.mulDiv(distance, priceDistance - back, priceDistance);
        used.total = _sub(used.total, distance - used.distance);
    }

    /**
     * @notice The total that is left if the capped reserves are at the point, or past it.
     * @dev The Beans that `used.returned` is worth there. Moves the Well by no more than a factor of 2, as its
     * functions can fail far off balance.
     */
    function _totalLeft(
        Used memory used,
        PumpState memory pump,
        bool adding
    ) private view returns (uint256) {
        if (pump.price == UNKNOWN) return used.total;
        uint256 otherIndex = pump.beanIndex == 0 ? 1 : 0;
        (uint256 beans, uint256 other) = (pump.reserves[pump.beanIndex], pump.reserves[otherIndex]);
        uint256 amount = Math.min(used.total, adding ? beans : beans / 2);
        if (amount == 0) return 0;
        _moveTo(pump, beans, amount, adding);
        int256 price = _price(pump);
        (pump.reserves[pump.beanIndex], pump.reserves[otherIndex]) = (beans, other);
        if (price == UNKNOWN) return used.total;
        uint256 distance = _increase(pump.price, price, adding);
        if (distance == 0) return used.total;
        return _sub(used.total, Math.mulDiv(amount, used.returned, distance));
    }

    /// @notice How far the price goes from `start` to `end` in one direction. 0 if it goes the other way.
    function _increase(int256 start, int256 end, bool lowers) private pure returns (uint256) {
        int256 change = lowers ? end - start : start - end;
        return change > 0 ? uint256(change) : 0;
    }

    /**
     * @dev Returns a supply of 0 if the Well has no price. Only the Wells of the convert need one, see {_move}:
     * a failure of another Well's Pump must not stop it.
     */
    function _pumpState(address well) private view returns (PumpState memory pump) {
        Call memory p = IWell(well).pumps()[0];
        try ICappedReservesPump(p.target).readCappedReserves(well, p.data) returns (
            uint256[] memory reserves
        ) {
            pump.reserves = reserves;
        } catch {
            return pump;
        }
        if (pump.reserves.length != 2 || pump.reserves[0] == 0 || pump.reserves[1] == 0)
            return pump;

        pump.wellFunction = IWell(well).wellFunction();
        pump.beanIndex = LibWell.getBeanIndexFromWell(well);
        try
            IBeanstalkWellFunction(pump.wellFunction.target).calcLpTokenSupply(
                pump.reserves,
                pump.wellFunction.data
            )
        returns (uint256 supply) {
            pump.price = _price(pump);
            pump.supply = supply;
        } catch {}
    }

    /**
     * @notice Moves the Well to `amount` Beans more or less than `beans`, at the same LP supply. Returns its
     * other reserve there.
     */
    function _moveTo(
        PumpState memory pump,
        uint256 beans,
        uint256 amount,
        bool adding
    ) private view returns (uint256 other) {
        uint256 otherIndex = pump.beanIndex == 0 ? 1 : 0;
        pump.reserves[pump.beanIndex] = adding ? beans + amount : beans - amount;
        other = Math.max(
            IBeanstalkWellFunction(pump.wellFunction.target).calcReserve(
                pump.reserves,
                otherIndex,
                pump.supply,
                pump.wellFunction.data
            ),
            1
        );
        pump.reserves[otherIndex] = other;
    }

    function _price(PumpState memory pump) private view returns (int256) {
        try
            IBeanstalkWellFunction(pump.wellFunction.target).calcRate(
                pump.reserves,
                pump.beanIndex,
                pump.beanIndex == 0 ? 1 : 0,
                pump.wellFunction.data
            )
        returns (uint256 rate) {
            return rate == 0 ? UNKNOWN : PRBMathSD59x18.ln(int256(rate));
        } catch {
            return UNKNOWN;
        }
    }

    /// @dev An LP supply above this does not happen, with 5 quadrillion LP. It must not stop a convert either.
    function _toUint112(uint256 a) private pure returns (uint112) {
        return uint112(Math.min(a, type(uint112).max));
    }

    function _abs(int256 a) private pure returns (uint256) {
        return uint256(a < 0 ? -a : a);
    }

    function _sub(uint256 a, uint256 b) private pure returns (uint256) {
        return a > b ? a - b : 0;
    }

    function _capacityStorage() private pure returns (CapacityStorage storage s) {
        bytes32 position = CAPACITY_POSITION;
        assembly {
            s.slot := position
        }
    }
}
