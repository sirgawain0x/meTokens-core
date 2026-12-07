// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IStockFacet} from "../contracts/interfaces/IStockFacet.sol";
import {IStockIndexFacet} from "../contracts/interfaces/IStockIndexFacet.sol";
import {IAggregatorV3} from "../contracts/interfaces/IAggregatorV3.sol";

interface VmRebalance {
    function envAddress(string calldata name) external view returns (address);

    function envUint(string calldata name) external view returns (uint256);

    function envBool(string calldata name) external view returns (bool);

    function envOr(string calldata name, uint256 defaultValue)
        external
        view
        returns (uint256);

    function envOr(string calldata name, bool defaultValue)
        external
        view
        returns (bool);

    function envOr(string calldata name, address defaultValue)
        external
        view
        returns (address);

    function prank(address) external;

    function snapshotState() external returns (uint256);

    function revertToState(uint256 snapshotId) external returns (bool);

    function startBroadcast() external;

    function stopBroadcast() external;
}

/// @title Operator / Keeper Rebalance Script for Phase 3 (`HYBRID_INDEX`) on Base
/// @notice Reads `getHybridIndexSnapshot(METOKEN)` and live Chainlink feeds (both stock and
///         stablecoin feeds when configured), caps input to `StockIndexFacet`'s keeper bounds,
///         simulates the actual swap route via Foundry state snapshots, and automatically
///         scales down the trade size via binary search if a favorable fill would cross a
///         post-trade target or cash-reserve bound before broadcasting.
///
/// Dry-run:
///   METOKEN=0x... STOCK=0x... ADAPTER=0x... IS_BUY=true AMOUNT_IN=1000000000 POOL_FEE=3000 \
///   forge script script/RebalanceHybridIndexBase.s.sol:RebalanceHybridIndexBase \
///     --fork-url https://mainnet.base.org --hardfork base:Denim -vv
///
/// Broadcast (as authorized keeper, or pass AS_KEEPER=false for uncapped owner execution):
///   METOKEN=0x... STOCK=0x... ADAPTER=0x... IS_BUY=true AMOUNT_IN=1000000000 POOL_FEE=3000 \
///   forge script script/RebalanceHybridIndexBase.s.sol:RebalanceHybridIndexBase \
///     --rpc-url https://mainnet.base.org --broadcast --interactive -vv
contract RebalanceHybridIndexBase {
    address public constant DIAMOND =
        0xba5502db2aC2cBff189965e991C07109B14eB3f5;
    uint256 internal constant BPS_DENOMINATOR = 10_000;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant MAX_BACKOFF_ITERS = 10;

    bytes32 internal constant ERR_POST_BUY_WEIGHT =
        keccak256(
            abi.encodeWithSignature(
                "Error(string)",
                "post-buy target weight exceeded"
            )
        );
    bytes32 internal constant ERR_POST_BUY_RESERVE =
        keccak256(
            abi.encodeWithSignature(
                "Error(string)",
                "post-buy cash reserve breached"
            )
        );
    bytes32 internal constant ERR_POST_SELL_WEIGHT =
        keccak256(
            abi.encodeWithSignature(
                "Error(string)",
                "post-sell target weight breached"
            )
        );

    VmRebalance internal constant vmOp =
        VmRebalance(address(uint160(uint256(keccak256("hevm cheat code")))));

    struct RunInput {
        address meToken;
        address stock;
        address adapter;
        bool isBuy;
        bool asKeeper;
        uint256 amountIn;
        uint24 poolFee;
    }

    struct QuoteResult {
        uint256 effectiveAmountIn;
        uint256 minOut;
        uint256 simulatedAmountOut;
    }

    struct OracleContext {
        uint16 maxSlippageBps;
        uint8 stockDecimals;
        uint8 stableDecimals;
        uint256 stockPriceWad;
        uint256 stablePriceWad;
    }

    function run() external returns (uint256 amountOut) {
        RunInput memory inp = RunInput({
            meToken: vmOp.envAddress("METOKEN"),
            stock: vmOp.envAddress("STOCK"),
            adapter: vmOp.envAddress("ADAPTER"),
            isBuy: vmOp.envBool("IS_BUY"),
            asKeeper: vmOp.envOr("AS_KEEPER", true),
            amountIn: vmOp.envUint("AMOUNT_IN"),
            poolFee: uint24(vmOp.envOr("POOL_FEE", uint256(3000)))
        });

        address caller = vmOp.envOr("CALLER", msg.sender);
        bytes memory swapData = abi.encode(inp.poolFee);
        uint256 deadline = block.timestamp + 300;

        QuoteResult memory q = resolveExecutableQuote(
            DIAMOND,
            caller,
            inp,
            swapData,
            deadline
        );

        vmOp.startBroadcast();
        if (inp.isBuy) {
            amountOut = IStockIndexFacet(DIAMOND).rebalanceBuyFromStable(
                IStockIndexFacet.RebalanceBuyParams({
                    meToken: inp.meToken,
                    stockOut: inp.stock,
                    maxAssetAmountIn: q.effectiveAmountIn,
                    adapter: inp.adapter,
                    minStockOut: q.minOut,
                    deadline: deadline,
                    swapData: swapData
                })
            );
        } else {
            amountOut = IStockIndexFacet(DIAMOND).rebalanceSellToStable(
                IStockIndexFacet.RebalanceSellParams({
                    meToken: inp.meToken,
                    stockIn: inp.stock,
                    maxStockAmountIn: q.effectiveAmountIn,
                    adapter: inp.adapter,
                    minAssetOut: q.minOut,
                    deadline: deadline,
                    swapData: swapData
                })
            );
        }
        vmOp.stopBroadcast();
    }

    struct ProbeContext {
        address diamond;
        address caller;
        RunInput inp;
        bytes swapData;
        uint256 deadline;
    }

    /// @notice Computes the oracle-capped input size, simulates the actual swap route against
    ///         `diamond`, and binary-searches downward if a favorable fill trips a post-trade
    ///         weight or cash-reserve bound. Returns the best successful size found within
    ///         `MAX_BACKOFF_ITERS` (10) probes, and bubbles up non-bound route reverts
    ///         immediately. Restores EVM state after every probe.
    function resolveExecutableQuote(
        address diamond,
        address caller,
        RunInput memory inp,
        bytes memory swapData,
        uint256 deadline
    ) public returns (QuoteResult memory best) {
        ProbeContext memory pctx = ProbeContext({
            diamond: diamond,
            caller: caller,
            inp: inp,
            swapData: swapData,
            deadline: deadline
        });
        (uint256 initialCap, OracleContext memory octx) = _computeInitialCap(
            diamond,
            inp
        );
        uint256 initialMinOut = _computeMinOut(inp.isBuy, initialCap, octx);

        (bool ok, uint256 simOut, bytes memory ret) = _probeRoute(
            pctx,
            initialCap,
            initialMinOut
        );
        if (ok) {
            return QuoteResult(initialCap, initialMinOut, simOut);
        }

        if (!_isPostTradeBoundRevert(ret)) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }

        best = _binarySearchRoute(pctx, octx, initialCap);
    }

    function _binarySearchRoute(
        ProbeContext memory pctx,
        OracleContext memory octx,
        uint256 initialCap
    ) private returns (QuoteResult memory best) {
        uint256 lo = 0;
        uint256 hi = initialCap;
        for (uint256 i = 0; i < MAX_BACKOFF_ITERS && hi > lo + 1; i++) {
            uint256 mid = (lo + hi) / 2;
            if (mid == 0) break;
            uint256 midMinOut = _computeMinOut(pctx.inp.isBuy, mid, octx);
            if (midMinOut == 0) {
                lo = mid;
                continue;
            }
            (bool midOk, uint256 midOut, bytes memory midRet) = _probeRoute(
                pctx,
                mid,
                midMinOut
            );
            if (midOk) {
                best = QuoteResult(mid, midMinOut, midOut);
                lo = mid;
            } else if (_isPostTradeBoundRevert(midRet)) {
                hi = mid;
            } else {
                assembly {
                    revert(add(midRet, 32), mload(midRet))
                }
            }
        }

        require(
            best.effectiveAmountIn > 0,
            "no executable size within post-trade bounds"
        );
    }

    function _probeRoute(
        ProbeContext memory pctx,
        uint256 amountIn,
        uint256 minOut
    )
        private
        returns (
            bool ok,
            uint256 amountOut,
            bytes memory ret
        )
    {
        bytes memory callData = pctx.inp.isBuy
            ? abi.encodeWithSelector(
                IStockIndexFacet.rebalanceBuyFromStable.selector,
                IStockIndexFacet.RebalanceBuyParams({
                    meToken: pctx.inp.meToken,
                    stockOut: pctx.inp.stock,
                    maxAssetAmountIn: amountIn,
                    adapter: pctx.inp.adapter,
                    minStockOut: minOut,
                    deadline: pctx.deadline,
                    swapData: pctx.swapData
                })
            )
            : abi.encodeWithSelector(
                IStockIndexFacet.rebalanceSellToStable.selector,
                IStockIndexFacet.RebalanceSellParams({
                    meToken: pctx.inp.meToken,
                    stockIn: pctx.inp.stock,
                    maxStockAmountIn: amountIn,
                    adapter: pctx.inp.adapter,
                    minAssetOut: minOut,
                    deadline: pctx.deadline,
                    swapData: pctx.swapData
                })
            );

        uint256 snapId = vmOp.snapshotState();
        vmOp.prank(pctx.caller);
        (ok, ret) = pctx.diamond.call(callData);
        require(vmOp.revertToState(snapId), "snapshot revert failed");

        if (ok && ret.length >= 32) {
            amountOut = abi.decode(ret, (uint256));
        }
    }

    function _isPostTradeBoundRevert(bytes memory ret)
        private
        pure
        returns (bool)
    {
        bytes32 h = keccak256(ret);
        return
            h == ERR_POST_BUY_WEIGHT ||
            h == ERR_POST_BUY_RESERVE ||
            h == ERR_POST_SELL_WEIGHT;
    }

    function _readFeedWad(address feed) private view returns (uint256) {
        (, int256 answer, , , ) = IAggregatorV3(feed).latestRoundData();
        require(answer > 0, "invalid oracle price");
        uint8 feedDec = IAggregatorV3(feed).decimals();
        return
            feedDec < 18
                ? uint256(answer) * (10**(18 - feedDec))
                : uint256(answer) / (10**(feedDec - 18));
    }

    function _findStockSnapshot(
        IStockIndexFacet.HybridIndexSnapshotView memory snap,
        address stock
    )
        private
        pure
        returns (
            bool found,
            uint16 targetWeightBps,
            uint256 stockUsdWad
        )
    {
        for (uint256 i = 0; i < snap.stocks.length; i++) {
            if (snap.stocks[i] == stock) {
                return (
                    true,
                    snap.targetWeightsBps[i],
                    snap.stockUsdValuesWad[i]
                );
            }
        }
    }

    function _computeInitialCap(address diamond, RunInput memory inp)
        private
        view
        returns (uint256 effectiveAmountIn, OracleContext memory octx)
    {
        IStockFacet.MeTokenStockConfigView memory cfg = IStockFacet(diamond)
            .getMeTokenStockConfig(inp.meToken);
        IStockFacet.StockAssetConfig memory stockCfg = IStockFacet(diamond)
            .getStockAssetConfig(inp.stock);
        IStockIndexFacet.HybridIndexSnapshotView memory snap = IStockIndexFacet(
            diamond
        ).getHybridIndexSnapshot(inp.meToken);
        IStockFacet.StableAssetConfig memory stableCfg = IStockFacet(diamond)
            .getStableAssetConfig(snap.hubAsset);

        octx = OracleContext({
            maxSlippageBps: cfg.maxSlippageBps,
            stockDecimals: stockCfg.decimals,
            stableDecimals: stableCfg.decimals,
            stockPriceWad: _readFeedWad(stockCfg.priceFeed),
            stablePriceWad: stableCfg.priceFeed != address(0)
                ? _readFeedWad(stableCfg.priceFeed)
                : WAD
        });

        if (inp.isBuy) {
            uint256 available = IStockFacet(diamond).getPendingStockFees(
                inp.meToken,
                snap.hubAsset
            );
            effectiveAmountIn = inp.amountIn < available
                ? inp.amountIn
                : available;

            if (inp.asKeeper) {
                uint256 keeperCap = _computeKeeperBuyCap(
                    snap,
                    inp.stock,
                    octx.stableDecimals,
                    octx.stablePriceWad
                );
                if (effectiveAmountIn > keeperCap) {
                    effectiveAmountIn = keeperCap;
                }
            }
            require(effectiveAmountIn > 0, "executable buy amount == 0");
        } else {
            uint256 rawBal = IStockFacet(diamond)
                .getCreatorStockPosition(inp.meToken, inp.stock)
                .rawBalance;
            effectiveAmountIn = inp.amountIn < rawBal ? inp.amountIn : rawBal;

            if (inp.asKeeper) {
                uint256 keeperCap = _computeKeeperSellCap(
                    snap,
                    inp.stock,
                    rawBal,
                    octx.stockDecimals,
                    octx.stockPriceWad
                );
                if (effectiveAmountIn > keeperCap) {
                    effectiveAmountIn = keeperCap;
                }
            }
            require(effectiveAmountIn > 0, "executable sell amount == 0");
        }
    }

    function _computeMinOut(
        bool isBuy,
        uint256 amountIn,
        OracleContext memory octx
    ) private pure returns (uint256) {
        if (isBuy) {
            uint256 usdWad = (amountIn * octx.stablePriceWad) /
                (10**octx.stableDecimals);
            uint256 expectedStock = (usdWad * (10**octx.stockDecimals)) /
                octx.stockPriceWad;
            return
                (expectedStock * (BPS_DENOMINATOR - octx.maxSlippageBps)) /
                BPS_DENOMINATOR;
        } else {
            uint256 usdWad = (amountIn * octx.stockPriceWad) /
                (10**octx.stockDecimals);
            uint256 expectedStable = (usdWad * (10**octx.stableDecimals)) /
                octx.stablePriceWad;
            return
                (expectedStable * (BPS_DENOMINATOR - octx.maxSlippageBps)) /
                BPS_DENOMINATOR;
        }
    }

    function _computeKeeperBuyCap(
        IStockIndexFacet.HybridIndexSnapshotView memory snap,
        address stock,
        uint8 stableDecimals,
        uint256 stablePriceWad
    ) private pure returns (uint256) {
        require(snap.totalVaultUsdWad > 0, "empty vault");
        (
            bool found,
            uint16 weight,
            uint256 currentStockUsd
        ) = _findStockSnapshot(snap, stock);
        require(found && weight > 0, "stock not in basket");

        uint256 targetStockUsd = (snap.totalVaultUsdWad *
            uint256(snap.targetStockBps) *
            uint256(weight)) / (BPS_DENOMINATOR * BPS_DENOMINATOR);
        require(currentStockUsd < targetStockUsd, "stock not underweight");
        uint256 allowedUsd = targetStockUsd - currentStockUsd;

        uint256 minCashReserveUsd = (snap.totalVaultUsdWad *
            (BPS_DENOMINATOR - uint256(snap.targetStockBps))) / BPS_DENOMINATOR;
        require(
            snap.stableCashUsdWad > minCashReserveUsd,
            "cash reserve reached"
        );
        uint256 excessCashUsd = snap.stableCashUsdWad - minCashReserveUsd;
        if (excessCashUsd < allowedUsd) {
            allowedUsd = excessCashUsd;
        }

        return (allowedUsd * (10**stableDecimals)) / stablePriceWad;
    }

    function _computeKeeperSellCap(
        IStockIndexFacet.HybridIndexSnapshotView memory snap,
        address stock,
        uint256 rawBal,
        uint8 stockDecimals,
        uint256 stockPriceWad
    ) private pure returns (uint256) {
        (, uint16 weight, uint256 currentStockUsd) = _findStockSnapshot(
            snap,
            stock
        );
        if (weight == 0) return rawBal;

        require(snap.totalVaultUsdWad > 0, "empty vault");
        uint256 targetStockUsd = (snap.totalVaultUsdWad *
            uint256(snap.targetStockBps) *
            uint256(weight)) / (BPS_DENOMINATOR * BPS_DENOMINATOR);
        require(currentStockUsd > targetStockUsd, "stock not overweight");

        uint256 excessUsd = currentStockUsd - targetStockUsd;
        uint256 maxSellRaw = (excessUsd * (10**stockDecimals)) / stockPriceWad;
        return maxSellRaw < rawBal ? maxSellRaw : rawBal;
    }
}
