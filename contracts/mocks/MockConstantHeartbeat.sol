// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

/// @notice LOCAL FORK SCENARIO ONLY: explicitly synthetic constant-price rounds.
/// Not a production oracle. No claim that future Chainlink rounds are known.
contract MockConstantHeartbeat {
    int256 private immutable ANSWER;
    uint8 public immutable decimals;

    constructor(int256 answer, uint8 decimals_) {
        ANSWER = answer;
        decimals = decimals_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return _round(uint80(block.timestamp / 15 minutes));
    }

    function getRoundData(
        uint80 id
    ) external view returns (uint80, int256, uint256, uint256, uint80) {
        require(id > 0 && uint256(id) * 15 minutes <= block.timestamp, "unknown round");
        return _round(id);
    }

    function _round(uint80 id) private view returns (uint80, int256, uint256, uint256, uint80) {
        return (id, ANSWER, uint256(id) * 15 minutes, uint256(id) * 15 minutes, id);
    }
}
