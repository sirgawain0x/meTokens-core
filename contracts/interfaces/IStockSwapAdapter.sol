// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

/// @title Stock Swap Adapter Interface
/// @notice DEX-agnostic interface allowing StockFacet to swap between hub stablecoins
///         and Base B20 tokenized stocks via Uniswap V3, Aerodrome, or aggregators.
interface IStockSwapAdapter {
    /// @notice Execute an exact-input swap from `tokenIn` to `tokenOut`.
    /// @dev Caller (the Diamond) approves this adapter for `amountIn` before calling.
    ///      Adapter MUST pull `amountIn` of `tokenIn`, swap, and send `tokenOut` to `recipient`.
    /// @param tokenIn     Input ERC-20 token address.
    /// @param tokenOut    Output ERC-20 token address.
    /// @param amountIn    Exact amount of `tokenIn` to swap.
    /// @param minAmountOut Minimum acceptable output amount (slippage guard).
    /// @param recipient   Address receiving `tokenOut` (typically the Diamond or beneficiary).
    /// @param deadline    Unix timestamp after which the swap must revert.
    /// @param swapData    Router-specific encoded path / pool fee / calldata.
    /// @return amountOut  Actual amount of `tokenOut` transferred to `recipient`.
    function swapExactInput(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline,
        bytes calldata swapData
    ) external returns (uint256 amountOut);
}
