/*
 SPDX-License-Identifier: MIT
*/
pragma solidity ^0.8.20;

import {IChainlinkAggregator} from "contracts/interfaces/IChainlinkAggregator.sol";

/**
 * @notice Minimal Chainlink proxy mock with phases. Proxy round IDs are
 * `(phaseId << 64) | aggregatorRoundId`, and each phase routes to its own aggregator.
 */
contract MockChainlinkProxy is IChainlinkAggregator {
    uint16 public phaseId;
    mapping(uint16 => address) public phaseAggregators;

    /// @notice Points the proxy at a new aggregator, starting a new phase.
    function setAggregator(address aggregator) external {
        phaseId++;
        phaseAggregators[phaseId] = aggregator;
    }

    function decimals() external view override returns (uint8) {
        return IChainlinkAggregator(phaseAggregators[phaseId]).decimals();
    }

    function description() external pure override returns (string memory) {
        return "Mock Chainlink Proxy";
    }

    function version() external pure override returns (uint256) {
        return 1;
    }

    function latestRoundData()
        external
        view
        override
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        )
    {
        (roundId, answer, startedAt, updatedAt, answeredInRound) = IChainlinkAggregator(
            phaseAggregators[phaseId]
        ).latestRoundData();
        roundId = (uint80(phaseId) << 64) | roundId;
    }

    function getRoundData(
        uint80 _roundId
    )
        external
        view
        override
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        )
    {
        address aggregator = phaseAggregators[uint16(_roundId >> 64)];
        require(aggregator != address(0), "No data present");
        (, answer, startedAt, updatedAt, answeredInRound) = IChainlinkAggregator(aggregator)
            .getRoundData(uint64(_roundId));
        roundId = _roundId;
    }
}
