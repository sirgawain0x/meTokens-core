// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IStockSwapAdapter} from "../interfaces/IStockSwapAdapter.sol";

/// @title Mock Stock Swap Adapter
/// @notice Deterministic exchange-rate swap adapter for unit/integration testing,
///         with optional partial-fill simulation (`fillBps < 10_000`) that refunds
///         unspent `tokenIn` back to `msg.sender`.
contract MockStockSwapAdapter is IStockSwapAdapter {
    using SafeERC20 for IERC20;

    mapping(address => mapping(address => uint256)) public rates;
    uint256 public fillBps = 10_000; // 100% fill by default

    function setRate(
        address tokenIn,
        address tokenOut,
        uint256 rateWad
    ) external {
        rates[tokenIn][tokenOut] = rateWad;
    }

    function setFillBps(uint256 newFillBps) external {
        require(newFillBps > 0 && newFillBps <= 10_000, "invalid fillBps");
        fillBps = newFillBps;
    }

    function swapExactInput(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline,
        bytes calldata /* swapData */
    ) external override returns (uint256 amountOut) {
        require(block.timestamp <= deadline, "deadline expired");
        uint256 rate = rates[tokenIn][tokenOut];
        require(rate > 0, "rate not set");

        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);

        uint256 spent = (amountIn * fillBps) / 10_000;
        uint256 unspent = amountIn - spent;
        if (unspent > 0) {
            IERC20(tokenIn).safeTransfer(msg.sender, unspent);
        }

        amountOut = (spent * rate) / 1e18;
        require(amountOut >= minAmountOut, "slippage exceeded");

        IERC20(tokenOut).safeTransfer(recipient, amountOut);
    }
}
