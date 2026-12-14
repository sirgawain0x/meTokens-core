// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IStockSwapAdapter} from "../interfaces/IStockSwapAdapter.sol";

/// @notice Minimal Aerodrome / Dromos Slipstream SwapRouter interface on Base
///         (e.g. Dromos SwapRouter 0x9Ee35Bf1bd69a03c6F0393582030fCe8Bb93D418,
///         factory 0x9CB220581b91b0C83223012FE69688b92aD07a76).
interface ISlipstreamSwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        int24 tickSpacing;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params)
        external
        payable
        returns (uint256 amountOut);
}

/// @title Aerodrome Slipstream Stock Swap Adapter (Base)
/// @notice Stateless adapter that swaps between stablecoins and B20 tokenized stocks
///         via an Aerodrome / Dromos Slipstream SwapRouter.
///         - Single-hop (`swapData.length == 32`, `abi.encode(int24(tickSpacing))`):
///           executes `exactInputSingle` and refunds any unspent `tokenIn` back to `msg.sender`.
///         - Multi-hop (`swapData` = packed Slipstream path `token0|tickSpacing|token1|...`):
///           validates endpoints (`token0 == tokenIn`, `tokenLast == tokenOut`) and executes
///           hop-by-hop via `exactInputSingle`, reverting if any intermediate token would
///           remain unspent so funds can never be stranded inside the router or adapter.
contract AerodromeSlipstreamStockSwapAdapter is IStockSwapAdapter {
    using SafeERC20 for IERC20;

    ISlipstreamSwapRouter public immutable swapRouter;

    constructor(address _swapRouter) {
        require(_swapRouter != address(0), "!swapRouter");
        swapRouter = ISlipstreamSwapRouter(_swapRouter);
    }

    /// @inheritdoc IStockSwapAdapter
    function swapExactInput(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline,
        bytes calldata swapData
    ) external override returns (uint256 amountOut) {
        require(block.timestamp <= deadline, "deadline expired");
        require(amountIn > 0, "amountIn == 0");

        uint256 inBefore = IERC20(tokenIn).balanceOf(address(this));
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        uint256 pulled = IERC20(tokenIn).balanceOf(address(this)) - inBefore;
        require(pulled > 0, "pulled == 0");

        if (swapData.length == 32) {
            int24 tickSpacing = abi.decode(swapData, (int24));
            require(tickSpacing > 0, "invalid tickSpacing");
            amountOut = _singleHop(
                tokenIn,
                tokenOut,
                tickSpacing,
                pulled,
                minAmountOut,
                recipient,
                deadline
            );
        } else {
            amountOut = _multiHop(
                tokenIn,
                tokenOut,
                pulled,
                minAmountOut,
                recipient,
                deadline,
                swapData
            );
        }

        // Refund any unspent `tokenIn` back to msg.sender (e.g., partial fill on hop 0)
        uint256 inAfter = IERC20(tokenIn).balanceOf(address(this));
        if (inAfter > inBefore) {
            IERC20(tokenIn).safeTransfer(msg.sender, inAfter - inBefore);
        }

        require(amountOut >= minAmountOut, "insufficient output");
    }

    function _singleHop(
        address tokenIn,
        address tokenOut,
        int24 tickSpacing,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline
    ) private returns (uint256 amountOut) {
        IERC20(tokenIn).safeApprove(address(swapRouter), 0);
        IERC20(tokenIn).safeApprove(address(swapRouter), amountIn);

        amountOut = swapRouter.exactInputSingle(
            ISlipstreamSwapRouter.ExactInputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                tickSpacing: tickSpacing,
                recipient: recipient,
                deadline: deadline,
                amountIn: amountIn,
                amountOutMinimum: minAmountOut,
                sqrtPriceLimitX96: 0
            })
        );

        IERC20(tokenIn).safeApprove(address(swapRouter), 0);
    }

    function _multiHop(
        address expectedTokenIn,
        address expectedTokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address finalRecipient,
        uint256 deadline,
        bytes calldata path
    ) private returns (uint256 currentAmount) {
        // Slipstream path: 20 (token0) + N * (3 tickSpacing + 20 token)
        require(
            path.length >= 43 && (path.length - 20) % 23 == 0,
            "invalid slipstream path"
        );
        uint256 numHops = (path.length - 20) / 23;
        require(numHops <= 4, "too many hops");

        address firstToken = _toAddress(path, 0);
        address lastToken = _toAddress(path, path.length - 20);
        require(firstToken == expectedTokenIn, "path tokenIn mismatch");
        require(lastToken == expectedTokenOut, "path tokenOut mismatch");

        currentAmount = amountIn;
        for (uint256 hop = 0; hop < numHops; hop++) {
            bool isLast = (hop == numHops - 1);
            currentAmount = _executeHop(
                path,
                hop,
                currentAmount,
                isLast ? minAmountOut : 1,
                isLast ? finalRecipient : address(this),
                deadline,
                isLast
            );
        }
    }

    function _executeHop(
        bytes calldata path,
        uint256 hop,
        uint256 amountIn,
        uint256 minOut,
        address recipient,
        uint256 deadline,
        bool isLast
    ) private returns (uint256 nextAmount) {
        address hopIn = _toAddress(path, hop * 23);
        int24 tickSpacing = _toInt24(path, hop * 23 + 20);
        require(tickSpacing > 0, "invalid tickSpacing");
        address hopOut = _toAddress(path, hop * 23 + 23);

        uint256 hopInBefore = hop > 0
            ? IERC20(hopIn).balanceOf(address(this))
            : 0;
        uint256 hopOutBefore = isLast
            ? 0
            : IERC20(hopOut).balanceOf(address(this));

        nextAmount = _singleHop(
            hopIn,
            hopOut,
            tickSpacing,
            amountIn,
            minOut,
            recipient,
            deadline
        );

        // For intermediate hops (hop > 0), ALL intermediate tokens must be consumed;
        // otherwise revert so no intermediate token can ever be stranded.
        if (hop > 0) {
            require(
                hopInBefore - IERC20(hopIn).balanceOf(address(this)) ==
                    amountIn,
                "partial intermediate hop"
            );
        }

        if (!isLast) {
            nextAmount = IERC20(hopOut).balanceOf(address(this)) - hopOutBefore;
            require(nextAmount > 0, "zero intermediate output");
        }
    }

    function _toAddress(bytes calldata data, uint256 start)
        private
        pure
        returns (address addr)
    {
        bytes20 b;
        assembly {
            b := calldataload(add(data.offset, start))
        }
        addr = address(b);
    }

    function _toInt24(bytes calldata data, uint256 start)
        private
        pure
        returns (int24 val)
    {
        bytes3 b;
        assembly {
            b := calldataload(add(data.offset, start))
        }
        val = int24(uint24(b));
    }
}
