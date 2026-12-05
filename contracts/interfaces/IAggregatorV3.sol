// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

/// @title Minimal Chainlink AggregatorV3Interface (Solidity 0.8.9)
/// @notice Used to read Chainlink Tokenized Equity Feeds and stablecoin USD feeds on Base.
interface IAggregatorV3 {
    function decimals() external view returns (uint8);

    function latestRoundData()
        external
        view
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );
}
