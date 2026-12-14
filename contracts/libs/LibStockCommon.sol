// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {LibStockStorage} from "./LibStockStorage.sol";
import {IStockFacet} from "../interfaces/IStockFacet.sol";
import {IB20Asset} from "../interfaces/IB20Asset.sol";
import {IStockSwapAdapter} from "../interfaces/IStockSwapAdapter.sol";
import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";

/// @title Shared Oracle, Sequencer, Multiplier & Adapter Helpers for Stock Facets
library LibStockCommon {
    using SafeERC20 for IERC20;

    function readMultiplier(address stock) internal view returns (uint256) {
        try IB20Asset(stock).multiplier() returns (uint256 mult) {
            return mult > 0 ? mult : LibStockStorage.WAD;
        } catch {
            return LibStockStorage.WAD;
        }
    }

    function checkSequencerUptime(LibStockStorage.StockStorage storage ss)
        internal
        view
    {
        address seqFeed = ss.sequencerUptimeFeed;
        if (seqFeed == address(0)) {
            require(
                block.chainid != 8453 && block.chainid != 84532,
                "sequencer feed not set"
            );
            return;
        }

        (, int256 answer, uint256 startedAt, , ) = IAggregatorV3(seqFeed)
            .latestRoundData();
        // answer == 0: sequencer is up; answer == 1: sequencer is down
        require(answer == 0, "sequencer down");
        require(startedAt > 0, "sequencer round incomplete");

        uint256 gracePeriod = ss.sequencerGracePeriod > 0
            ? ss.sequencerGracePeriod
            : LibStockStorage.DEFAULT_SEQUENCER_GRACE_PERIOD;
        require(
            block.timestamp >= startedAt &&
                block.timestamp - startedAt > gracePeriod,
            "sequencer grace period"
        );
    }

    function readPriceWad(address feed) internal view returns (uint256) {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        checkSequencerUptime(ss);

        uint256 maxStaleness = ss.maxOracleStaleness;
        if (maxStaleness == 0) {
            maxStaleness = LibStockStorage.DEFAULT_MAX_ORACLE_STALENESS;
        }

        (, int256 answer, , uint256 updatedAt, ) = IAggregatorV3(feed)
            .latestRoundData();
        require(answer > 0, "invalid oracle price");
        require(updatedAt > 0, "oracle round incomplete");
        require(
            block.timestamp >= updatedAt &&
                block.timestamp - updatedAt <= maxStaleness,
            "stale oracle price"
        );

        uint8 feedDecimals = IAggregatorV3(feed).decimals();
        uint256 rawPrice = uint256(answer);
        if (feedDecimals < 18) {
            return rawPrice * (10**(18 - feedDecimals));
        } else if (feedDecimals > 18) {
            return rawPrice / (10**(feedDecimals - 18));
        }
        return rawPrice;
    }

    function computeOracleMinStableOut(
        address stockIn,
        address stableOut,
        uint256 stockAmountIn,
        uint16 maxSlippageBps
    ) internal view returns (uint256 oracleMinOut) {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        IStockFacet.StockAssetConfig memory stockCfg = ss.approvedStocks[
            stockIn
        ];
        IStockFacet.StableAssetConfig memory stableCfg = ss.approvedStables[
            stableOut
        ];

        require(stockCfg.active, "stock not approved for keeper");
        require(stableCfg.active, "stable not approved for keeper");
        require(stockCfg.priceFeed != address(0), "stock priceFeed not set");

        uint256 stockPriceWad = readPriceWad(stockCfg.priceFeed);
        uint256 stablePriceWad = stableCfg.priceFeed != address(0)
            ? readPriceWad(stableCfg.priceFeed)
            : LibStockStorage.WAD;

        uint256 usdValueWad = (stockAmountIn * stockPriceWad) /
            (10**stockCfg.decimals);
        uint256 expectedStableOut = (usdValueWad * (10**stableCfg.decimals)) /
            stablePriceWad;

        oracleMinOut =
            (expectedStableOut *
                (LibStockStorage.BPS_DENOMINATOR - maxSlippageBps)) /
            LibStockStorage.BPS_DENOMINATOR;
        require(oracleMinOut > 0, "oracleMinOut == 0");
    }

    function computeOracleMinStockOut(
        address stableIn,
        uint256 amountIn,
        address stockOut,
        uint16 maxSlippageBps
    ) internal view returns (uint256 oracleMinOut) {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        IStockFacet.StockAssetConfig memory stockCfg = ss.approvedStocks[
            stockOut
        ];
        IStockFacet.StableAssetConfig memory stableCfg = ss.approvedStables[
            stableIn
        ];

        require(stockCfg.active, "stock not approved for keeper");
        require(stableCfg.active, "stable not approved for keeper");
        require(stockCfg.priceFeed != address(0), "stock priceFeed not set");

        uint256 stockPriceWad = readPriceWad(stockCfg.priceFeed);
        uint256 stablePriceWad = stableCfg.priceFeed != address(0)
            ? readPriceWad(stableCfg.priceFeed)
            : LibStockStorage.WAD;

        uint256 usdValueWad = (amountIn * stablePriceWad) /
            (10**stableCfg.decimals);
        uint256 expectedStockOut = (usdValueWad * (10**stockCfg.decimals)) /
            stockPriceWad;

        oracleMinOut =
            (expectedStockOut *
                (LibStockStorage.BPS_DENOMINATOR - maxSlippageBps)) /
            LibStockStorage.BPS_DENOMINATOR;
        require(oracleMinOut > 0, "oracleMinOut == 0");
    }

    function stableUsdValueWad(address stableAsset, uint256 amount)
        internal
        view
        returns (uint256)
    {
        if (amount == 0) return 0;
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        IStockFacet.StableAssetConfig memory stableCfg = ss.approvedStables[
            stableAsset
        ];
        require(stableCfg.active, "stable not approved");
        uint256 stablePriceWad = stableCfg.priceFeed != address(0)
            ? readPriceWad(stableCfg.priceFeed)
            : LibStockStorage.WAD;
        return (amount * stablePriceWad) / (10**stableCfg.decimals);
    }

    function stockUsdValueWad(address stock, uint256 rawAmount)
        internal
        view
        returns (uint256)
    {
        if (rawAmount == 0) return 0;
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        IStockFacet.StockAssetConfig memory stockCfg = ss.approvedStocks[stock];
        require(stockCfg.priceFeed != address(0), "stock priceFeed not set");
        uint256 stockPriceWad = readPriceWad(stockCfg.priceFeed);
        return (rawAmount * stockPriceWad) / (10**stockCfg.decimals);
    }

    function swapViaAdapter(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        address adapter,
        uint256 minAmountOut,
        uint256 deadline,
        address recipient,
        bytes calldata swapData
    ) internal returns (uint256 amountReceived, uint256 actualSpent) {
        uint256 inBefore = IERC20(tokenIn).balanceOf(address(this));
        uint256 outBefore = IERC20(tokenOut).balanceOf(recipient);

        IERC20(tokenIn).safeApprove(adapter, 0);
        IERC20(tokenIn).safeApprove(adapter, amountIn);

        IStockSwapAdapter(adapter).swapExactInput(
            tokenIn,
            tokenOut,
            amountIn,
            minAmountOut,
            recipient,
            deadline,
            swapData
        );

        IERC20(tokenIn).safeApprove(adapter, 0);

        uint256 inAfter = IERC20(tokenIn).balanceOf(address(this));
        require(inBefore >= inAfter, "unexpected tokenIn increase");
        actualSpent = inBefore - inAfter;

        amountReceived = IERC20(tokenOut).balanceOf(recipient) - outBefore;
        require(amountReceived >= minAmountOut, "slippage exceeded");
    }
}
