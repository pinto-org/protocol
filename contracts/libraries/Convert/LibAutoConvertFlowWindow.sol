// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Rolling average of authenticated signed USD trading flow across recurring activation cycles.
/// @dev Retain the shortest suffix of WHOLE measured intervals covering >=24 hours.
/// At 45-75 minutes/interval, a ready window is [24h,25h15m), with at most 32 entries.
/// Never interpolate a partial interval: its trades' intra-interval timing is unknown.
library LibAutoConvertFlowWindow {
    bytes32 private constant SLOT =
        bytes32(uint256(keccak256("pinto.auto.convert.flow.window.v1")) - 1);
    uint256 internal constant DURATION = 24 hours;
    uint256 internal constant MIN_INTERVAL = 45 minutes;
    uint256 internal constant MAX_INTERVAL = 75 minutes;
    uint256 private constant CAPACITY = 33; // 32 retained intervals plus the incoming one.

    struct Sample {
        int256 flowUsd;
        uint40 openedAt;
        uint40 closedAt;
    }

    struct State {
        Sample[33] samples;
        int256 netFlowUsd;
        uint8 head;
        uint8 count;
        uint32 configVersion;
    }

    struct Summary {
        bool ready;
        uint8 samples;
        uint40 openedAt;
        uint40 closedAt;
        int256 netFlowUsd;
        int256 averageHourlyFlowUsd;
    }

    event AutoConvertFlowWindowUpdated(
        uint40 openedAt,
        uint40 closedAt,
        int256 netFlowUsd,
        int256 averageHourlyFlowUsd,
        bool ready
    );

    function state() private pure returns (State storage s) {
        bytes32 slot = SLOT;
        assembly {
            s.slot := slot
        }
    }

    function reset() internal {
        State storage s = state();
        // Stale entries are unreachable; no need to clear the whole fixed array.
        s.netFlowUsd = 0;
        s.head = 0;
        s.count = 0;
        s.configVersion = 0;
    }

    /// @dev Exception recovery must make loss of previously published coverage visible.
    function resetAndEmit() internal {
        reset();
        emit AutoConvertFlowWindowUpdated(0, 0, 0, 0, false);
    }

    /// @dev Only the authenticated membership adapter may carry measured history forward.
    function rebaseMembership(uint32 previous, uint32 version) internal {
        State storage s = state();
        if (s.count == 0) return;
        if (s.configVersion != previous) {
            resetAndEmit();
            return;
        }
        s.configVersion = version;
    }

    function observe(
        uint32 version,
        uint40 openedAt,
        uint40 closedAt,
        int256 flowUsd,
        bool valid
    ) internal returns (Summary memory result) {
        if (
            !valid ||
            closedAt <= openedAt ||
            closedAt - openedAt < MIN_INTERVAL ||
            closedAt - openedAt > MAX_INTERVAL
        ) {
            reset();
        } else {
            State storage s = state();
            if (
                s.count != 0 &&
                (s.configVersion != version ||
                    s.samples[(uint256(s.head) + s.count - 1) % CAPACITY].closedAt != openedAt)
            ) reset();
            s.configVersion = version;
            s.samples[(uint256(s.head) + s.count) % CAPACITY] = Sample(flowUsd, openedAt, closedAt);
            ++s.count;
            s.netFlowUsd += flowUsd;
            while (s.count > 1) {
                uint8 next = uint8((uint256(s.head) + 1) % CAPACITY);
                if (closedAt - s.samples[next].openedAt < DURATION) break;
                s.netFlowUsd -= s.samples[s.head].flowUsd;
                s.head = next;
                --s.count;
            }
            result = summary();
        }
        emit AutoConvertFlowWindowUpdated(
            result.openedAt,
            result.closedAt,
            result.netFlowUsd,
            result.averageHourlyFlowUsd,
            result.ready
        );
    }

    /// @dev Last recorded measurement, not permission to execute without a fresh Sunrise.
    function summary() internal view returns (Summary memory result) {
        State storage s = state();
        if (s.count == 0) return result;
        result.samples = s.count;
        result.openedAt = s.samples[s.head].openedAt;
        result.closedAt = s.samples[(uint256(s.head) + s.count - 1) % CAPACITY].closedAt;
        result.netFlowUsd = s.netFlowUsd;
        uint256 elapsed = result.closedAt - result.openedAt;
        result.ready = elapsed >= DURATION;
        if (!result.ready) return result;
        bool negative = s.netFlowUsd < 0;
        uint256 magnitude = negative ? uint256(-(s.netFlowUsd + 1)) + 1 : uint256(s.netFlowUsd);
        // Round adverse flow up, favorable flow down. Division by >=24 ensures int256 fit.
        uint256 average = Math.mulDiv(
            magnitude,
            1 hours,
            elapsed,
            negative ? Math.Rounding.Ceil : Math.Rounding.Floor
        );
        result.averageHourlyFlowUsd = negative ? -int256(average) : int256(average);
    }
}
