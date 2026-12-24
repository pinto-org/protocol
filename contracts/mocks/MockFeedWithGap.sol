// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

// What the cbBTC / USD feed on Base needs between rounds in practice. Its stated heartbeat is 1,200 seconds.
uint256 constant HEARTBEAT = 1_230;

/**
 * @notice LOCAL FORK SCENARIO ONLY: synthetic rounds at one price, to put behind a Chainlink proxy on a fork.
 * Not a production oracle.
 * @dev Rounds come at the usual pace until `last`, not at all until `next`, and then again.
 */
contract FeedWithGap {
    struct Gap {
        int256 answer;
        uint256 last;
        uint256 next; // zero: never
    }

    uint8 public constant decimals = 8;
    uint256 constant LAST_ID = 1_000_000;

    function _gap() private pure returns (Gap storage g) {
        bytes32 slot = keccak256("test.feed.with.gap");
        assembly {
            g.slot := slot
        }
    }

    function set(Gap memory gap) external {
        Gap storage g = _gap();
        (g.answer, g.last, g.next) = (gap.answer, gap.last, gap.next);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        Gap memory g = _gap();
        uint256 id = LAST_ID;
        if (block.timestamp < g.last) {
            id -= (g.last - block.timestamp + HEARTBEAT - 1) / HEARTBEAT;
        } else if (g.next != 0 && block.timestamp >= g.next) {
            id += 1 + (block.timestamp - g.next) / HEARTBEAT;
        }
        return getRoundData(uint80(id));
    }

    function getRoundData(
        uint80 id
    ) public view returns (uint80, int256, uint256, uint256, uint80) {
        Gap memory g = _gap();
        uint256 time = id <= LAST_ID
            ? g.last - (LAST_ID - id) * HEARTBEAT
            : g.next + (id - LAST_ID - 1) * HEARTBEAT;
        require(time <= block.timestamp, "No data present");
        return (id, g.answer, time, time, id);
    }
}
