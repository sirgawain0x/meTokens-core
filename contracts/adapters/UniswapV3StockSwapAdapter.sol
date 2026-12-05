// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IStockSwapAdapter} from "../interfaces/IStockSwapAdapter.sol";

/// @notice Minimal Uniswap V3 SwapRouter02 interface used on Base (0x2626664c2603336E57B271c5C0b26F421741e481).
interface IV3SwapRouter02 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params)
        external
        payable
        returns (uint256 amountOut);
}

/// @title Uniswap V3 Stock Swap Adapter (Base SwapRouter02)
/// @notice Stateless adapter that swaps between stablecoins and B20 tokenized stocks
///         via Uniswap V3 SwapRouter02.
///         - Single-hop (`swapData.length == 32`): executes `exactInputSingle` and refunds
///           any unspent `tokenIn` back to `msg.sender`.
///         - Multi-hop (`swapData` = standard V3 packed path `token0|fee|token1|fee|token2...`):
///           validates endpoints (`token0 == tokenIn`, `tokenLast == tokenOut`) and executes
///           hop-by-hop via `exactInputSingle`, reverting if any intermediate token would
///           remain unspent so funds can never be stranded inside `V3SwapRouter`.
contract UniswapV3StockSwapAdapter is IStockSwapAdapter {
    using SafeERC20 for IERC20;

    IV3SwapRouter02 public immutable swapRouter;

    constructor(address _swapRouter) {
        require(_swapRouter != address(0), "!swapRouter");
        swapRouter = IV3SwapRouter02(_swapRouter);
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
            uint24 poolFee = abi.decode(swapData, (uint24));
            amountOut = _singleHop(
                tokenIn,
                tokenOut,
                poolFee,
                pulled,
                minAmountOut,
                recipient
            );
        } else {
            amountOut = _multiHop(
                tokenIn,
                tokenOut,
                pulled,
                minAmountOut,
                recipient,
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
        uint24 poolFee,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient
    ) private returns (uint256 amountOut) {
        IERC20(tokenIn).safeApprove(address(swapRouter), 0);
        IERC20(tokenIn).safeApprove(address(swapRouter), amountIn);

        amountOut = swapRouter.exactInputSingle(
            IV3SwapRouter02.ExactInputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                fee: poolFee,
                recipient: recipient,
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
        bytes calldata path
    ) private returns (uint256 currentAmount) {
        // V3 path: 20 (token0) + N * (3 fee + 20 token), N >= 2 for multi-hop (or >= 1)
        require(path.length >= 43 && (path.length - 20) % 23 == 0, "invalid v3 path");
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
        bool isLast
    ) private returns (uint256 nextAmount) {
        uint256 offset = hop * 23;
        address hopIn = _toAddress(path, offset);
        uint24 fee = _toUint24(path, offset + 20);
        address hopOut = _toAddress(path, offset + 23);

        uint256 hopInBefore = IERC20(hopIn).balanceOf(address(this));
        uint256 hopOutBefore = isLast
            ? 0
            : IERC20(hopOut).balanceOf(address(this));

        uint256 hopOutAmount = _singleHop(
            hopIn,
            hopOut,
            fee,
            amountIn,
            minOut,
            recipient
        );

        // For intermediate hops (hop > 0), ALL intermediate tokens must be consumed;
        // otherwise revert so no intermediate token can ever be stranded.
        if (hop > 0) {
            uint256 hopInAfter = IERC20(hopIn).balanceOf(address(this));
            require(
                hopInBefore - hopInAfter == amountIn,
                "partial intermediate hop"
            );
        }

        if (!isLast) {
            nextAmount = IERC20(hopOut).balanceOf(address(this)) - hopOutBefore;
            require(nextAmount > 0, "zero intermediate output");
        } else {
            nextAmount = hopOutAmount;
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

    function _toUint24(bytes calldata data, uint256 start)
        private
        pure
        returns (uint24 val)
    {
        bytes3 b;
        assembly {
            b := calldataload(add(data.offset, start))
        }
        val = uint24(b);
    }
}
