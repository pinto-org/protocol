/**
 * SPDX-License-Identifier: MIT
 **/

pragma solidity ^0.8.20;

import {IChainlinkAggregator} from "contracts/interfaces/IChainlinkAggregator.sol";

/**
 * @title Chainlink Oracle Library
 * @notice Contains functionalty to fetch prices from Chainlink price feeds.
 * @dev currently supports:
 * - ETH/USD price feed
 **/
library LibChainlinkOracle {
    uint256 constant PRECISION = 1e6; // use 6 decimal precision.

    // timeout for Oracles with a 1 hour heartbeat.
    uint256 constant FOUR_HOUR_TIMEOUT = 14400;
    // timeout for Oracles with a 1 day heartbeat.
    uint256 constant FOUR_DAY_TIMEOUT = 345600;
    // Upper bound on round reads in a TWAP walk (shared across current and prior phases).
    uint256 internal constant MAX_TWAP_ROUNDS = 256;

    struct TwapVariables {
        uint256 cumulativePrice;
        uint256 endTimestamp;
        uint256 lastTimestamp;
        uint80 roundId;
        uint16 phaseId;
        uint256 steps;
    }

    /**
     * @dev Returns the TOKEN1/TOKEN2, or TOKEN2/TOKEN1 price with the option of using a TWA lookback.
     * Use `lookback = 0` for the instantaneous price. `lookback > 0` for a TWAP.
     * Use `tokenDecimals = 0` for TOKEN1/TOKEN2 price. `tokenDecimals > 0` for TOKEN2/TOKEN1 price.
     * Return value has 6 decimal precision if using TOKEN1/TOKEN2, and `tokenDecimals` if using TOKEN2/TOKEN1.
     * Returns 0 if `priceAggregatorAddress` is broken or frozen.
     **/
    function getTokenPrice(
        address priceAggregatorAddress,
        uint256 maxTimeout,
        uint256 tokenDecimals,
        uint256 lookback,
        bool isMillion
    ) internal view returns (uint256 price) {
        return getTwap(priceAggregatorAddress, maxTimeout, tokenDecimals, lookback, isMillion);
    }

    function getTokenPrice(
        address priceAggregatorAddress,
        uint256 maxTimeout,
        uint256 tokenDecimals,
        uint256 lookback
    ) internal view returns (uint256 price) {
        return getTwap(priceAggregatorAddress, maxTimeout, tokenDecimals, lookback, false);
    }

    /**
     * @dev Returns the price of a given `priceAggregator`
     * Use `tokenDecimals = 0` for TOKEN1/TOKEN2 price. `tokenDecimals > 0` for TOKEN2/TOKEN1 price
     * where TOKEN1 is the numerator asset and TOKEN2 is the asset the oracle is denominated in.
     * Return value has 6 decimal precision if using TOKEN1/TOKEN2, and `tokenDecimals` if using TOKEN2/TOKEN1.
     * Returns 0 if Chainlink's price feed is broken or frozen.
     **/
    function getPrice(
        address priceAggregatorAddress,
        uint256 maxTimeout,
        uint256 tokenDecimals,
        bool isMillion
    ) internal view returns (uint256 price) {
        return getTwap(priceAggregatorAddress, maxTimeout, tokenDecimals, 0, isMillion);
    }

    /**
     * @dev Returns the TWAP price from the Chainlink Oracle over the past `lookback` seconds
     * (or instantaneous price when `lookback == 0`).
     * Use `tokenDecimals = 0` for TOKEN1/TOKEN2 price. `tokenDecimals > 0` for TOKEN2/TOKEN1 price.
     * Return value has 6 decimal precision if using TOKEN1/TOKEN2, and `tokenDecimals` if using TOKEN2/TOKEN1.
     * Returns 0 if Chainlink's price feed is broken or frozen.
     **/
    function getTwap(
        address priceAggregatorAddress,
        uint256 maxTimeout,
        uint256 tokenDecimals,
        uint256 lookback,
        bool isMillion
    ) internal view returns (uint256 price) {
        (uint8 decimals, bool decOk) = _decimals(priceAggregatorAddress);
        if (!decOk) return 0;

        (uint80 roundId, int256 answer, uint256 timestamp) = _roundData(priceAggregatorAddress, 0);
        if (roundId == 0) return 0;
        if (checkForInvalidTimestampOrAnswer(timestamp, answer, block.timestamp, maxTimeout)) {
            return 0;
        }

        if (tokenDecimals > 0 && isMillion) {
            // if `isMillion` flag is enabled, return `MillionTOKEN2/TOKEN1` price
            tokenDecimals += 6;
        }
        uint256 invScale = tokenDecimals > 0 ? 10 ** (tokenDecimals + decimals) : 0;

        // Instantaneous read (`lookback == 0`) or last round was more than `lookback` ago.
        if (timestamp <= block.timestamp - lookback) {
            return
                invScale > 0
                    ? invScale / uint256(answer)
                    : (uint256(answer) * PRECISION) / (10 ** decimals);
        }

        TwapVariables memory t;
        t.endTimestamp = block.timestamp - lookback;
        t.lastTimestamp = block.timestamp;
        t.roundId = roundId;
        t.phaseId = uint16(roundId >> 64);
        // Loop through previous rounds and compute cumulative sum until
        // a round at least `lookback` seconds ago is reached.
        // Proxy round IDs are `(phaseId << 64) | aggregatorRoundId`; when walking past
        // round 1 of a proxy phase, continue into `phaseId - 1` through the proxy itself
        // within the same bounded step budget.
        while (true) {
            t.cumulativePrice +=
                (invScale > 0 ? invScale / uint256(answer) : uint256(answer)) *
                (t.lastTimestamp - (timestamp > t.endTimestamp ? timestamp : t.endTimestamp));
            if (timestamp <= t.endTimestamp) break;
            t.lastTimestamp = timestamp;
            (answer, timestamp) = _stepToPreviousRound(priceAggregatorAddress, t, maxTimeout);
            if (timestamp == 0) return 0;
        }
        return
            invScale > 0
                ? t.cumulativePrice / lookback
                : (t.cumulativePrice * PRECISION) / (10 ** decimals) / lookback;
    }

    function _stepToPreviousRound(
        address priceAggregatorAddress,
        TwapVariables memory t,
        uint256 maxTimeout
    ) private view returns (int256 answer, uint256 timestamp) {
        if (uint64(t.roundId) > 1) {
            unchecked {
                if (++t.steps > MAX_TWAP_ROUNDS) return (0, 0);
                t.roundId -= 1;
            }
            (, answer, timestamp) = _roundData(priceAggregatorAddress, t.roundId);
            if (checkForInvalidTimestampOrAnswer(timestamp, answer, t.lastTimestamp, maxTimeout)) {
                return (0, 0);
            }
            return (answer, timestamp);
        }

        // Reached aggregator round 1; walk to the prior phase through the proxy itself
        // (never calling `phaseAggregators(phaseId - 1)` directly, which reverts "No access"
        // on Chainlink's AccessControlled aggregators).
        if (t.phaseId <= 1) return (0, 0);
        uint80 phasePrefix;
        unchecked {
            t.phaseId -= 1;
            phasePrefix = uint80(t.phaseId) << 64;
        }

        // Unified exponential + binary search for the highest populated round in the prior phase.
        // Capping exponential probe at `1 << 32` bounds search probes to <= 64 per phase boundary.
        uint64 lo = 0;
        uint64 hi = 0;
        while (hi == 0 || lo + 1 < hi) {
            uint64 probe;
            unchecked {
                if (++t.steps > MAX_TWAP_ROUNDS) return (0, 0);
                probe = hi == 0 ? (lo == 0 ? 1 : lo << 1) : lo + ((hi - lo) >> 1);
            }
            (, int256 pAns, uint256 pTs) = _roundData(priceAggregatorAddress, phasePrefix | probe);
            if (pTs == 0) {
                if (lo == 0) return (0, 0);
                hi = probe;
            } else {
                // If the prior aggregator published at or after this phase's first round,
                // aggregator histories overlapped and the confirmation handoff is ambiguous.
                if (pTs >= t.lastTimestamp) return (0, 0);
                lo = probe;
                answer = pAns;
                timestamp = pTs;
                if (hi == 0 && probe >= (uint64(1) << 32)) return (0, 0);
            }
        }

        if (checkForInvalidTimestampOrAnswer(timestamp, answer, t.lastTimestamp, maxTimeout)) {
            return (0, 0);
        }

        t.roundId = phasePrefix | lo;
    }

    function _decimals(address agg) private view returns (uint8 dec, bool ok) {
        bytes4 sel = IChainlinkAggregator.decimals.selector;
        assembly {
            mstore(0x00, sel)
            let success := staticcall(gas(), agg, 0x00, 0x04, 0x00, 0x20)
            if and(success, iszero(lt(returndatasize(), 0x20))) {
                let word := mload(0x00)
                if iszero(gt(word, 0xff)) {
                    dec := word
                    ok := 1
                }
            }
        }
    }

    /// @dev Calls `latestRoundData()` when `queryRoundId == 0`, or `getRoundData(queryRoundId)` otherwise.
    /// Returns `(0, 0, 0)` on revert, short return data, mismatched queried roundId, or malformed `uint80`.
    function _roundData(
        address agg,
        uint80 queryRoundId
    ) private view returns (uint80 roundId, int256 answer, uint256 updatedAt) {
        bytes4 sel = queryRoundId == 0
            ? IChainlinkAggregator.latestRoundData.selector
            : IChainlinkAggregator.getRoundData.selector;
        uint256 callSize = queryRoundId == 0 ? 0x04 : 0x24;
        assembly {
            let ptr := mload(0x40)
            mstore(ptr, sel)
            if queryRoundId {
                mstore(add(ptr, 0x04), queryRoundId)
            }
            let success := staticcall(gas(), agg, ptr, callSize, ptr, 0xa0)
            if and(success, iszero(lt(returndatasize(), 0xa0))) {
                let r := mload(ptr)
                if and(iszero(shr(80, r)), or(iszero(queryRoundId), eq(r, queryRoundId))) {
                    roundId := r
                    answer := mload(add(ptr, 0x20))
                    updatedAt := mload(add(ptr, 0x60))
                }
            }
        }
    }

    function checkForInvalidTimestampOrAnswer(
        uint256 timestamp,
        int256 answer,
        uint256 currentTimestamp,
        uint256 maxTimeout
    ) private pure returns (bool) {
        // Check for an invalid timeStamp that is 0, or in the future
        if (timestamp == 0 || timestamp > currentTimestamp) return true;
        // Check if Chainlink's price feed has timed out
        if (currentTimestamp - timestamp > maxTimeout) return true;
        // Check for non-positive price
        if (answer <= 0) return true;

        return false;
    }
}
