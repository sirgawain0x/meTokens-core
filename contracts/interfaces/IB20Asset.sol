// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title Base B20 Tokenized Asset Interface (ERC-8056 Scaled UI Amount)
/// @notice Minimal Solidity 0.8.9 compatible interface for Coinbase Tokenized Stocks on Base.
interface IB20Asset is IERC20 {
    /// @notice Precision of the multiplier (1e18 = 1.0x).
    function WAD_PRECISION() external view returns (uint256);

    /// @notice Returns the effective multiplier at block.timestamp, scaled to 1e18 (WAD).
    /// @dev Alias of ERC-8056 `uiMultiplier()`.
    function multiplier() external view returns (uint256);

    /// @notice ERC-8056 core getter for the current UI multiplier.
    function uiMultiplier() external view returns (uint256);

    /// @notice Returns the share-equivalent balance: rawBalance * multiplier / 1e18.
    function scaledBalanceOf(address account) external view returns (uint256);

    /// @notice ERC-8056 alias for `scaledBalanceOf`.
    function balanceOfUI(address account) external view returns (uint256);

    /// @notice Token decimals (typically 8 for Coinbase B20 tokenized stocks).
    function decimals() external view returns (uint8);
}
