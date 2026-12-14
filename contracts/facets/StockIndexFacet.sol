// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {Modifiers} from "../libs/LibAppStorage.sol";
import {LibMeta} from "../libs/LibMeta.sol";
import {MeTokenInfo} from "../libs/LibMeToken.sol";
import {HubInfo} from "../libs/LibHub.sol";
import {LibStockStorage} from "../libs/LibStockStorage.sol";
import {LibStockCommon} from "../libs/LibStockCommon.sol";
import {IStockFacet} from "../interfaces/IStockFacet.sol";
import {IStockDividendFacet} from "../interfaces/IStockDividendFacet.sol";
import {IStockIndexFacet} from "../interfaces/IStockIndexFacet.sol";

/// @title meTokens Stock Index Facet (Phase 3 — HYBRID_INDEX)
/// @notice Sibling ERC-2535 Diamond facet sharing LibStockStorage with StockFacet and
///         StockDividendFacet. Enables creator-curated 2–5 stock indexes with a target
///         stock/stablecoin split and bounded, oracle-verified keeper rebalancing while
///         keeping hub collateral and fan mint/burn trades 100% stablecoin-backed.
contract StockIndexFacet is IStockIndexFacet, Modifiers {
    /// @dev Matches IStockFacet.StockStrategyConfigured for backwards-compatible indexing.
    event StockStrategyConfigured(
        address indexed meToken,
        address indexed owner,
        IStockFacet.StockStrategyMode mode,
        uint16 feeToStockBps,
        uint16 maxSlippageBps,
        bool allowKeeperExecution,
        address beneficiary,
        address[] basketStocks,
        uint16[] basketWeightsBps
    );

    struct RebalanceContext {
        bool isKeeper;
        address hubAsset;
        uint256 effectiveAmountIn;
        uint16 maxSlippageBps;
    }

    modifier onlyMeTokenOwner(address meToken) {
        _checkMeTokenOwner(meToken);
        _;
    }

    modifier whenStockNotPaused() {
        _checkNotPaused();
        _;
    }

    function _checkNotPaused() private view {
        require(!LibStockStorage.stockStorage().paused, "stock paused");
    }

    function _checkMeTokenOwner(address meToken) private view {
        address owner = s.meTokens[meToken].owner;
        require(owner != address(0), "!meToken");
        require(LibMeta.msgSender() == owner, "!owner");
    }

    // =========================================================================
    // Creator Index Configuration
    // =========================================================================

    /// @inheritdoc IStockIndexFacet
    function configureHybridIndex(HybridIndexConfigParams calldata params)
        external
        override
        onlyMeTokenOwner(params.meToken)
        whenStockNotPaused
    {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        require(
            params.feeToStockBps <= ss.maxFeeToStockBps,
            "feeToStockBps > max"
        );
        require(
            params.maxSlippageBps <= LibStockStorage.MAX_SLIPPAGE_BPS,
            "maxSlippageBps > 10%"
        );
        LibStockStorage.MeTokenStockConfig storage cfg = ss.meTokenConfigs[
            params.meToken
        ];
        if (cfg.beneficiary == address(0)) {
            ss.trackedStocksSynced[params.meToken] = true;
        }
        if (params.allowKeeperExecution) {
            require(params.maxSlippageBps > 0, "maxSlippageBps == 0");
            require(
                ss.trackedStocksSynced[params.meToken],
                "legacy backfill required"
            );
        }
        require(
            params.targetStockBps > 0 &&
                params.targetStockBps <= LibStockStorage.BPS_DENOMINATOR,
            "invalid targetStockBps"
        );

        uint16 resolvedDrift = params.driftThresholdBps == 0
            ? LibStockStorage.DEFAULT_INDEX_DRIFT_BPS
            : params.driftThresholdBps;
        require(
            resolvedDrift >= LibStockStorage.MIN_INDEX_DRIFT_BPS &&
                resolvedDrift <= LibStockStorage.MAX_INDEX_DRIFT_BPS,
            "invalid driftThresholdBps"
        );

        uint32 resolvedCooldown = params.rebalanceCooldown == 0
            ? LibStockStorage.DEFAULT_REBALANCE_COOLDOWN
            : params.rebalanceCooldown;

        _setIndexBasket(
            params.meToken,
            cfg,
            params.basketStocks,
            params.basketWeightsBps
        );

        address owner = s.meTokens[params.meToken].owner;
        address resolvedBeneficiary = params.beneficiary != address(0)
            ? params.beneficiary
            : owner;

        cfg.enabled = true;
        cfg.allowKeeperExecution = params.allowKeeperExecution;
        cfg.mode = IStockFacet.StockStrategyMode.HYBRID_INDEX;
        cfg.feeToStockBps = params.feeToStockBps;
        cfg.maxSlippageBps = params.maxSlippageBps;
        cfg.targetStockBps = params.targetStockBps;
        cfg.beneficiary = resolvedBeneficiary;

        ss.indexDriftThresholdBps[params.meToken] = resolvedDrift;
        ss.indexRebalanceCooldown[params.meToken] = resolvedCooldown;

        _emitHybridConfigured(
            params,
            owner,
            resolvedBeneficiary,
            resolvedDrift,
            resolvedCooldown
        );
    }

    function _emitHybridConfigured(
        HybridIndexConfigParams calldata params,
        address owner,
        address resolvedBeneficiary,
        uint16 resolvedDrift,
        uint32 resolvedCooldown
    ) private {
        emit StockStrategyConfigured(
            params.meToken,
            owner,
            IStockFacet.StockStrategyMode.HYBRID_INDEX,
            params.feeToStockBps,
            params.maxSlippageBps,
            params.allowKeeperExecution,
            resolvedBeneficiary,
            params.basketStocks,
            params.basketWeightsBps
        );

        emit HybridIndexConfigured(
            params.meToken,
            owner,
            params.targetStockBps,
            resolvedDrift,
            resolvedCooldown,
            params.basketStocks,
            params.basketWeightsBps
        );
    }

    // =========================================================================
    // Bounded Oracle-Verified Index Rebalancing
    // =========================================================================

    /// @inheritdoc IStockIndexFacet
    function rebalanceSellToStable(RebalanceSellParams calldata params)
        external
        override
        nonReentrant
        whenStockNotPaused
        returns (uint256 assetReceived)
    {
        RebalanceContext memory ctx = _validateRebalanceSell(params);

        uint256 actualSpent;
        (assetReceived, actualSpent) = LibStockCommon.swapViaAdapter(
            params.stockIn,
            ctx.hubAsset,
            ctx.effectiveAmountIn,
            params.adapter,
            params.minAssetOut,
            params.deadline,
            address(this),
            params.swapData
        );

        _checkSpend(actualSpent, ctx.effectiveAmountIn);
        require(assetReceived > 0, "assetReceived == 0");

        if (ctx.isKeeper && actualSpent < ctx.effectiveAmountIn) {
            uint256 actualOracleMin = LibStockCommon.computeOracleMinStableOut(
                params.stockIn,
                ctx.hubAsset,
                actualSpent,
                ctx.maxSlippageBps
            );
            require(
                assetReceived >= actualOracleMin,
                "oracle slippage exceeded"
            );
        }

        _debitStockBalance(params.meToken, params.stockIn, actualSpent);

        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        ss.pendingFees[params.meToken][ctx.hubAsset] += assetReceived;
        if (ctx.isKeeper) {
            _assertPostSellIndexBounds(
                params.meToken,
                ctx.hubAsset,
                params.stockIn
            );
        }
        ss.lastIndexRebalanceAt[params.meToken] = uint64(block.timestamp);

        emit HybridIndexRebalanced(
            params.meToken,
            false,
            params.stockIn,
            ctx.hubAsset,
            params.adapter,
            actualSpent,
            assetReceived
        );
    }

    /// @inheritdoc IStockIndexFacet
    function rebalanceBuyFromStable(RebalanceBuyParams calldata params)
        external
        override
        nonReentrant
        whenStockNotPaused
        returns (uint256 stockReceived)
    {
        RebalanceContext memory ctx = _validateAndDebitRebalanceBuy(params);

        uint256 actualSpent;
        (stockReceived, actualSpent) = LibStockCommon.swapViaAdapter(
            ctx.hubAsset,
            params.stockOut,
            ctx.effectiveAmountIn,
            params.adapter,
            params.minStockOut,
            params.deadline,
            address(this),
            params.swapData
        );

        _checkSpend(actualSpent, ctx.effectiveAmountIn);
        require(stockReceived > 0, "stockReceived == 0");

        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        if (actualSpent < ctx.effectiveAmountIn) {
            ss.pendingFees[params.meToken][ctx.hubAsset] += (ctx
                .effectiveAmountIn - actualSpent);
            if (ctx.isKeeper) {
                uint256 actualOracleMin = LibStockCommon
                    .computeOracleMinStockOut(
                        ctx.hubAsset,
                        actualSpent,
                        params.stockOut,
                        ctx.maxSlippageBps
                    );
                require(
                    stockReceived >= actualOracleMin,
                    "oracle slippage exceeded"
                );
            }
        }

        _creditStockBalance(
            params.meToken,
            ctx.hubAsset,
            params.stockOut,
            actualSpent,
            stockReceived
        );
        if (ctx.isKeeper) {
            _assertPostBuyIndexBounds(
                params.meToken,
                ctx.hubAsset,
                params.stockOut
            );
        }
        ss.lastIndexRebalanceAt[params.meToken] = uint64(block.timestamp);

        emit HybridIndexRebalanced(
            params.meToken,
            true,
            params.stockOut,
            ctx.hubAsset,
            params.adapter,
            actualSpent,
            stockReceived
        );
    }

    /// @inheritdoc IStockIndexFacet
    function syncTrackedStocks(
        address meToken,
        address[] calldata stocks,
        bool markComplete
    ) external override {
        address owner = s.meTokens[meToken].owner;
        require(owner != address(0), "!meToken");
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        address sender = LibMeta.msgSender();
        address ctrl = ss.stockController != address(0)
            ? ss.stockController
            : s.diamondController;
        if (markComplete) {
            require(sender == ctrl, "!controller");
        } else {
            require(
                sender == owner ||
                    sender == ctrl ||
                    ss.authorizedKeepers[sender],
                "!authorized"
            );
        }
        for (uint256 i = 0; i < stocks.length; i++) {
            address stock = stocks[i];
            if (ss.stockBalances[meToken][stock] > 0) {
                LibStockStorage.trackStock(ss, meToken, stock);
            } else {
                LibStockStorage.untrackStock(ss, meToken, stock);
            }
        }
        if (markComplete) {
            ss.trackedStocksSynced[meToken] = true;
        }
    }

    // =========================================================================
    // View Functions
    // =========================================================================

    /// @inheritdoc IStockIndexFacet
    function getHybridIndexConfig(address meToken)
        external
        view
        override
        returns (HybridIndexConfigView memory cfgView)
    {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        uint16 drift = ss.indexDriftThresholdBps[meToken];
        uint32 cooldown = ss.indexRebalanceCooldown[meToken];

        cfgView.targetStockBps = ss.meTokenConfigs[meToken].targetStockBps;
        cfgView.driftThresholdBps = drift > 0
            ? drift
            : LibStockStorage.DEFAULT_INDEX_DRIFT_BPS;
        cfgView.rebalanceCooldown = cooldown > 0
            ? cooldown
            : LibStockStorage.DEFAULT_REBALANCE_COOLDOWN;
        cfgView.lastRebalanceAt = ss.lastIndexRebalanceAt[meToken];
        cfgView.trackedStocksSynced = ss.trackedStocksSynced[meToken];
    }

    /// @inheritdoc IStockIndexFacet
    function getHybridIndexSnapshot(address meToken)
        external
        view
        override
        returns (HybridIndexSnapshotView memory snap)
    {
        MeTokenInfo memory mtInfo = s.meTokens[meToken];
        if (mtInfo.owner == address(0)) return snap;

        address hubAsset = s.hubs[mtInfo.hubId].asset;
        snap.hubAsset = hubAsset;

        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        snap.targetStockBps = ss.meTokenConfigs[meToken].targetStockBps;

        if (hubAsset != address(0) && ss.approvedStables[hubAsset].active) {
            snap.stableCashUsdWad = LibStockCommon.stableUsdValueWad(
                hubAsset,
                ss.pendingFees[meToken][hubAsset]
            );
        }

        uint256 totalStocksUsd = _populateSnapshotStocks(meToken, snap);
        snap.totalStocksUsdWad = totalStocksUsd;
        snap.totalVaultUsdWad = snap.stableCashUsdWad + totalStocksUsd;

        if (snap.totalVaultUsdWad > 0) {
            snap.actualStockBps = uint16(
                (totalStocksUsd * LibStockStorage.BPS_DENOMINATOR) /
                    snap.totalVaultUsdWad
            );
            _populateSnapshotDrift(meToken, snap);
        }
    }

    function _populateSnapshotStocks(
        address meToken,
        HybridIndexSnapshotView memory snap
    ) private view returns (uint256 totalStocksUsd) {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        LibStockStorage.MeTokenStockConfig storage cfg = ss.meTokenConfigs[
            meToken
        ];
        uint256 basketLen = cfg.basketStocks.length;
        {
            uint256 extraCount;
            address[] storage tracked = ss.trackedStocks[meToken];
            for (uint256 i = 0; i < tracked.length; i++) {
                address sAddr = tracked[i];
                if (
                    cfg.basketWeightsBps[sAddr] == 0 &&
                    ss.stockBalances[meToken][sAddr] > 0
                ) {
                    extraCount++;
                }
            }
            uint256 len = basketLen + extraCount;
            snap.stocks = new address[](len);
            snap.targetWeightsBps = new uint16[](len);
            snap.actualWeightsBps = new uint16[](len);
            snap.stockUsdValuesWad = new uint256[](len);
            snap.driftBps = new int256[](len);
        }

        for (uint256 i = 0; i < basketLen; i++) {
            address stock = cfg.basketStocks[i];
            snap.stocks[i] = stock;
            snap.targetWeightsBps[i] = cfg.basketWeightsBps[stock];
            uint256 val = LibStockCommon.stockUsdValueWad(
                stock,
                ss.stockBalances[meToken][stock]
            );
            snap.stockUsdValuesWad[i] = val;
            totalStocksUsd += val;
        }

        {
            uint256 cursor = basketLen;
            address[] storage tracked = ss.trackedStocks[meToken];
            for (uint256 i = 0; i < tracked.length; i++) {
                address sAddr = tracked[i];
                if (
                    cfg.basketWeightsBps[sAddr] == 0 &&
                    ss.stockBalances[meToken][sAddr] > 0
                ) {
                    snap.stocks[cursor] = sAddr;
                    snap.targetWeightsBps[cursor] = 0;
                    uint256 val = LibStockCommon.stockUsdValueWad(
                        sAddr,
                        ss.stockBalances[meToken][sAddr]
                    );
                    snap.stockUsdValuesWad[cursor] = val;
                    totalStocksUsd += val;
                    cursor++;
                }
            }
        }
    }

    function _populateSnapshotDrift(
        address meToken,
        HybridIndexSnapshotView memory snap
    ) private view {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        uint16 driftThresh = _effectiveDriftBps(ss, meToken);
        uint256 len = snap.stocks.length;
        for (uint256 i = 0; i < len; i++) {
            uint256 actualOfVaultBps = (snap.stockUsdValuesWad[i] *
                LibStockStorage.BPS_DENOMINATOR) / snap.totalVaultUsdWad;
            if (snap.totalStocksUsdWad > 0) {
                snap.actualWeightsBps[i] = uint16(
                    (snap.stockUsdValuesWad[i] *
                        LibStockStorage.BPS_DENOMINATOR) /
                        snap.totalStocksUsdWad
                );
            }
            uint256 targetOfVaultBps = (uint256(snap.targetStockBps) *
                uint256(snap.targetWeightsBps[i])) /
                LibStockStorage.BPS_DENOMINATOR;
            int256 diff = int256(actualOfVaultBps) - int256(targetOfVaultBps);
            snap.driftBps[i] = diff;
            uint256 absDiff = diff >= 0 ? uint256(diff) : uint256(-diff);
            if (absDiff >= driftThresh) {
                snap.needsRebalance = true;
            }
        }
    }

    // =========================================================================
    // Internal Helpers
    // =========================================================================

    function _setIndexBasket(
        address meToken,
        LibStockStorage.MeTokenStockConfig storage cfg,
        address[] calldata basketStocks,
        uint16[] calldata basketWeightsBps
    ) private {
        uint256 len = basketStocks.length;
        require(
            len >= LibStockStorage.MIN_INDEX_BASKET_SIZE &&
                len <= LibStockStorage.MAX_BASKET_SIZE,
            "index requires 2-5 stocks"
        );
        require(len == basketWeightsBps.length, "length mismatch");

        uint256 prevLen = cfg.basketStocks.length;
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        for (uint256 i = 0; i < prevLen; i++) {
            address prevStock = cfg.basketStocks[i];
            if (ss.stockBalances[meToken][prevStock] > 0) {
                LibStockStorage.trackStock(ss, meToken, prevStock);
            }
            delete cfg.basketWeightsBps[prevStock];
        }
        delete cfg.basketStocks;

        uint256 totalWeight;
        for (uint256 i = 0; i < len; i++) {
            address stock = basketStocks[i];
            uint16 weight = basketWeightsBps[i];
            require(ss.approvedStocks[stock].active, "stock not approved");
            require(weight > 0, "weight == 0");
            require(cfg.basketWeightsBps[stock] == 0, "duplicate stock");

            cfg.basketStocks.push(stock);
            cfg.basketWeightsBps[stock] = weight;
            if (ss.stockBalances[meToken][stock] > 0) {
                LibStockStorage.trackStock(ss, meToken, stock);
            }
            totalWeight += weight;
        }
        require(
            totalWeight == LibStockStorage.BPS_DENOMINATOR,
            "weights != 10000"
        );
    }

    function _validateCommonRebalance(address meToken, address adapter)
        private
        view
        returns (RebalanceContext memory ctx)
    {
        MeTokenInfo memory mtInfo = s.meTokens[meToken];
        require(mtInfo.owner != address(0), "!meToken");
        ctx.hubAsset = s.hubs[mtInfo.hubId].asset;
        require(ctx.hubAsset != address(0), "!hubAsset");

        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        LibStockStorage.MeTokenStockConfig storage cfg = ss.meTokenConfigs[
            meToken
        ];
        require(cfg.enabled, "strategy disabled");
        require(
            cfg.mode == IStockFacet.StockStrategyMode.HYBRID_INDEX,
            "mode != HYBRID_INDEX"
        );
        require(cfg.targetStockBps > 0, "targetStockBps == 0");
        require(
            cfg.basketStocks.length >= LibStockStorage.MIN_INDEX_BASKET_SIZE,
            "index requires 2-5 stocks"
        );

        address sender = LibMeta.msgSender();
        if (sender != mtInfo.owner) {
            require(ss.authorizedKeepers[sender], "!owner or keeper");
            require(cfg.allowKeeperExecution, "keeper execution disabled");
            uint64 lastAt = ss.lastIndexRebalanceAt[meToken];
            require(
                lastAt == 0 ||
                    block.timestamp >=
                    uint256(lastAt) + _effectiveCooldown(ss, meToken),
                "rebalance cooldown"
            );
            ctx.isKeeper = true;
        }

        require(ss.approvedAdapters[adapter], "adapter not approved");
        ctx.maxSlippageBps = cfg.maxSlippageBps;
    }

    function _checkTradeParams(
        uint256 amountIn,
        uint256 minOut,
        uint256 deadline
    ) private view {
        require(amountIn > 0, "amount == 0");
        require(minOut > 0, "minOut == 0");
        require(block.timestamp <= deadline, "deadline expired");
    }

    function _validateRebalanceSell(RebalanceSellParams calldata params)
        private
        view
        returns (RebalanceContext memory ctx)
    {
        _checkTradeParams(
            params.maxStockAmountIn,
            params.minAssetOut,
            params.deadline
        );

        ctx = _validateCommonRebalance(params.meToken, params.adapter);

        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        uint256 rawBal = ss.stockBalances[params.meToken][params.stockIn];
        require(rawBal > 0, "insufficient stock balance");

        ctx.effectiveAmountIn = params.maxStockAmountIn < rawBal
            ? params.maxStockAmountIn
            : rawBal;

        if (ctx.isKeeper) {
            uint256 maxAllowedSellRaw = _computeKeeperMaxSellRaw(
                params.meToken,
                ctx.hubAsset,
                params.stockIn,
                rawBal
            );
            if (ctx.effectiveAmountIn > maxAllowedSellRaw) {
                ctx.effectiveAmountIn = maxAllowedSellRaw;
            }
            require(ctx.effectiveAmountIn > 0, "drift below threshold");

            uint256 oracleMinOut = LibStockCommon.computeOracleMinStableOut(
                params.stockIn,
                ctx.hubAsset,
                ctx.effectiveAmountIn,
                ctx.maxSlippageBps
            );
            require(
                params.minAssetOut >= oracleMinOut,
                "minAssetOut < oracle floor"
            );
        }
    }

    function _validateAndDebitRebalanceBuy(RebalanceBuyParams calldata params)
        private
        returns (RebalanceContext memory ctx)
    {
        _checkTradeParams(
            params.maxAssetAmountIn,
            params.minStockOut,
            params.deadline
        );

        ctx = _validateCommonRebalance(params.meToken, params.adapter);

        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        LibStockStorage.MeTokenStockConfig storage cfg = ss.meTokenConfigs[
            params.meToken
        ];
        require(
            ss.approvedStocks[params.stockOut].active,
            "stock not approved"
        );
        require(
            cfg.basketWeightsBps[params.stockOut] > 0,
            "stock not in basket"
        );
        address basisAsset = ss.costBasisAssets[params.meToken][
            params.stockOut
        ];
        require(
            basisAsset == address(0) || ctx.hubAsset == basisAsset,
            "!costBasisAsset"
        );

        uint256 available = ss.pendingFees[params.meToken][ctx.hubAsset];
        require(available > 0, "insufficient pending fees");

        ctx.effectiveAmountIn = params.maxAssetAmountIn < available
            ? params.maxAssetAmountIn
            : available;

        if (ctx.isKeeper) {
            uint256 maxAllowedSpend = _computeKeeperMaxBuyStable(
                params.meToken,
                ctx.hubAsset,
                params.stockOut
            );
            if (ctx.effectiveAmountIn > maxAllowedSpend) {
                ctx.effectiveAmountIn = maxAllowedSpend;
            }
            require(ctx.effectiveAmountIn > 0, "drift below threshold");

            uint256 oracleMinOut = LibStockCommon.computeOracleMinStockOut(
                ctx.hubAsset,
                ctx.effectiveAmountIn,
                params.stockOut,
                ctx.maxSlippageBps
            );
            require(
                params.minStockOut >= oracleMinOut,
                "minStockOut < oracle floor"
            );
        }

        ss.pendingFees[params.meToken][ctx.hubAsset] =
            available -
            ctx.effectiveAmountIn;
    }

    function _computeKeeperMaxSellRaw(
        address meToken,
        address hubAsset,
        address stockIn,
        uint256 rawBal
    ) private view returns (uint256 maxSellRaw) {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        LibStockStorage.MeTokenStockConfig storage cfg = ss.meTokenConfigs[
            meToken
        ];
        uint16 weight = cfg.basketWeightsBps[stockIn];
        // Removed stock (weight == 0) can be fully sold down to 0
        if (weight == 0) return rawBal;

        uint256 totalVaultUsd = _totalVaultUsdWad(meToken, hubAsset);
        require(totalVaultUsd > 0, "empty vault");

        uint256 currentStockUsd = LibStockCommon.stockUsdValueWad(
            stockIn,
            rawBal
        );
        uint256 targetStockUsd = _targetStockUsd(
            totalVaultUsd,
            cfg.targetStockBps,
            weight
        );

        require(currentStockUsd > targetStockUsd, "stock not overweight");
        uint256 excessUsd = currentStockUsd - targetStockUsd;
        require(
            (excessUsd * LibStockStorage.BPS_DENOMINATOR) / totalVaultUsd >=
                _effectiveDriftBps(ss, meToken),
            "drift below threshold"
        );

        maxSellRaw =
            (excessUsd * (10**ss.approvedStocks[stockIn].decimals)) /
            LibStockCommon.readPriceWad(ss.approvedStocks[stockIn].priceFeed);
        if (maxSellRaw > rawBal) maxSellRaw = rawBal;
    }

    function _computeKeeperMaxBuyStable(
        address meToken,
        address hubAsset,
        address stockOut
    ) private view returns (uint256 maxSpendStable) {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        LibStockStorage.MeTokenStockConfig storage cfg = ss.meTokenConfigs[
            meToken
        ];
        uint256 totalVaultUsd = _totalVaultUsdWad(meToken, hubAsset);
        require(totalVaultUsd > 0, "empty vault");

        uint256 allowedUsd;
        {
            uint256 currentStockUsd = LibStockCommon.stockUsdValueWad(
                stockOut,
                ss.stockBalances[meToken][stockOut]
            );
            uint256 targetStockUsd = _targetStockUsd(
                totalVaultUsd,
                cfg.targetStockBps,
                cfg.basketWeightsBps[stockOut]
            );

            require(currentStockUsd < targetStockUsd, "stock not underweight");
            allowedUsd = targetStockUsd - currentStockUsd;
            require(
                (allowedUsd * LibStockStorage.BPS_DENOMINATOR) /
                    totalVaultUsd >=
                    _effectiveDriftBps(ss, meToken),
                "drift below threshold"
            );
        }

        // Enforce cash reserve: keeper cannot spend below (10_000 - targetStockBps) of totalVaultUsd
        {
            uint256 stableCashUsd = LibStockCommon.stableUsdValueWad(
                hubAsset,
                ss.pendingFees[meToken][hubAsset]
            );
            uint256 minCashReserveUsd = _minCashReserveUsd(
                totalVaultUsd,
                cfg.targetStockBps
            );
            require(stableCashUsd > minCashReserveUsd, "cash reserve reached");
            uint256 excessCashUsd = stableCashUsd - minCashReserveUsd;
            if (excessCashUsd < allowedUsd) {
                allowedUsd = excessCashUsd;
            }
        }

        IStockFacet.StableAssetConfig memory stableCfg = ss.approvedStables[
            hubAsset
        ];
        uint256 stablePriceWad = stableCfg.priceFeed != address(0)
            ? LibStockCommon.readPriceWad(stableCfg.priceFeed)
            : LibStockStorage.WAD;
        maxSpendStable =
            (allowedUsd * (10**stableCfg.decimals)) /
            stablePriceWad;
    }

    function _assertPostBuyIndexBounds(
        address meToken,
        address hubAsset,
        address stockOut
    ) private view {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        LibStockStorage.MeTokenStockConfig storage cfg = ss.meTokenConfigs[
            meToken
        ];
        uint256 postTotalUsd = _totalVaultUsdWad(meToken, hubAsset);
        if (postTotalUsd == 0) return;

        // 1 bps tolerance for integer division rounding dust
        uint256 dustTol = postTotalUsd / LibStockStorage.BPS_DENOMINATOR;

        uint256 postCashUsd = LibStockCommon.stableUsdValueWad(
            hubAsset,
            ss.pendingFees[meToken][hubAsset]
        );
        uint256 postMinCashUsd = _minCashReserveUsd(
            postTotalUsd,
            cfg.targetStockBps
        );
        require(
            postCashUsd + dustTol >= postMinCashUsd,
            "post-buy cash reserve breached"
        );

        uint256 postStockUsd = LibStockCommon.stockUsdValueWad(
            stockOut,
            ss.stockBalances[meToken][stockOut]
        );
        uint256 postTargetStockUsd = _targetStockUsd(
            postTotalUsd,
            cfg.targetStockBps,
            cfg.basketWeightsBps[stockOut]
        );
        require(
            postStockUsd <= postTargetStockUsd + dustTol,
            "post-buy target weight exceeded"
        );
    }

    function _assertPostSellIndexBounds(
        address meToken,
        address hubAsset,
        address stockIn
    ) private view {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        LibStockStorage.MeTokenStockConfig storage cfg = ss.meTokenConfigs[
            meToken
        ];
        uint16 weight = cfg.basketWeightsBps[stockIn];
        if (weight == 0) return;

        uint256 postTotalUsd = _totalVaultUsdWad(meToken, hubAsset);
        if (postTotalUsd == 0) return;

        uint256 dustTol = postTotalUsd / LibStockStorage.BPS_DENOMINATOR;
        uint256 postStockUsd = LibStockCommon.stockUsdValueWad(
            stockIn,
            ss.stockBalances[meToken][stockIn]
        );
        uint256 postTargetStockUsd = _targetStockUsd(
            postTotalUsd,
            cfg.targetStockBps,
            weight
        );
        require(
            postStockUsd + dustTol >= postTargetStockUsd,
            "post-sell target weight breached"
        );
    }

    function _checkSpend(uint256 spent, uint256 cap) private pure {
        require(spent > 0 && spent <= cap, "invalid spend");
    }

    function _minCashReserveUsd(uint256 totalUsd, uint16 targetStockBps)
        private
        pure
        returns (uint256)
    {
        return
            (totalUsd *
                (LibStockStorage.BPS_DENOMINATOR - uint256(targetStockBps))) /
            LibStockStorage.BPS_DENOMINATOR;
    }

    function _targetStockUsd(
        uint256 totalUsd,
        uint16 targetStockBps,
        uint16 weightBps
    ) private pure returns (uint256) {
        return
            (totalUsd * uint256(targetStockBps) * uint256(weightBps)) /
            (LibStockStorage.BPS_DENOMINATOR * LibStockStorage.BPS_DENOMINATOR);
    }

    function _totalVaultUsdWad(address meToken, address hubAsset)
        private
        view
        returns (uint256 totalUsd)
    {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        totalUsd = LibStockCommon.stableUsdValueWad(
            hubAsset,
            ss.pendingFees[meToken][hubAsset]
        );

        address[] storage basket = ss.meTokenConfigs[meToken].basketStocks;
        uint256 basketLen = basket.length;
        for (uint256 i = 0; i < basketLen; i++) {
            address stock = basket[i];
            totalUsd += LibStockCommon.stockUsdValueWad(
                stock,
                ss.stockBalances[meToken][stock]
            );
        }

        // Also include any removed / off-basket stocks that still hold a non-zero balance
        address[] storage tracked = ss.trackedStocks[meToken];
        uint256 trackedLen = tracked.length;
        for (uint256 i = 0; i < trackedLen; i++) {
            address sAddr = tracked[i];
            if (ss.meTokenConfigs[meToken].basketWeightsBps[sAddr] == 0) {
                totalUsd += LibStockCommon.stockUsdValueWad(
                    sAddr,
                    ss.stockBalances[meToken][sAddr]
                );
            }
        }
    }

    function _debitStockBalance(
        address meToken,
        address stock,
        uint256 rawAmount
    ) private {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        uint256 currentBal = ss.stockBalances[meToken][stock];
        require(rawAmount <= currentBal, "insufficient stock balance");

        address basisAsset = ss.costBasisAssets[meToken][stock];
        uint256 prevBasis = ss.costBasisByAsset[meToken][stock][basisAsset];
        ss.costBasisByAsset[meToken][stock][basisAsset] =
            prevBasis -
            ((prevBasis * rawAmount) / currentBal);

        uint256 prevPrincipal = ss.principalScaledBalances[meToken][stock];
        ss.principalScaledBalances[meToken][stock] =
            prevPrincipal -
            ((prevPrincipal * rawAmount) / currentBal);

        uint256 prevDivPrincipal = ss.principalDividendScaledBalances[meToken][
            stock
        ];
        if (prevDivPrincipal > 0) {
            ss.principalDividendScaledBalances[meToken][stock] =
                prevDivPrincipal -
                ((prevDivPrincipal * rawAmount) / currentBal);
        }

        ss.stockBalances[meToken][stock] = currentBal - rawAmount;
        if (rawAmount == currentBal) {
            delete ss.costBasisAssets[meToken][stock];
            delete ss.principalDividendScaledBalances[meToken][stock];
            LibStockStorage.untrackStock(ss, meToken, stock);
        }
    }

    function _creditStockBalance(
        address meToken,
        address hubAsset,
        address stockOut,
        uint256 actualSpent,
        uint256 stockReceived
    ) private {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        uint256 currentMult = LibStockCommon.readMultiplier(stockOut);
        uint256 prevBal = ss.stockBalances[meToken][stockOut];
        if (prevBal == 0) {
            ss.costBasisAssets[meToken][stockOut] = hubAsset;
        }
        ss.stockBalances[meToken][stockOut] = prevBal + stockReceived;
        if (stockReceived > 0) {
            LibStockStorage.trackStock(ss, meToken, stockOut);
        }
        ss.principalScaledBalances[meToken][stockOut] +=
            (stockReceived * currentMult) /
            LibStockStorage.WAD;
        ss.costBasisByAsset[meToken][stockOut][hubAsset] += actualSpent;

        IStockDividendFacet.StockCorporateAction memory ca = ss
            .stockCorporateActions[stockOut];
        uint256 prevDivPrincipal = ss.principalDividendScaledBalances[meToken][
            stockOut
        ];
        if (
            ca.splitFactorWad > 0 &&
            currentMult <= ca.maxVerifiedMultiplier &&
            (prevBal == 0 || prevDivPrincipal > 0)
        ) {
            uint256 dividendMult = (currentMult * LibStockStorage.WAD) /
                ca.splitFactorWad;
            ss.principalDividendScaledBalances[meToken][stockOut] =
                prevDivPrincipal +
                ((stockReceived * dividendMult) / LibStockStorage.WAD);
        } else if (prevBal > 0 && prevDivPrincipal > 0) {
            ss.principalDividendScaledBalances[meToken][stockOut] = 0;
        }
    }

    function _effectiveDriftBps(
        LibStockStorage.StockStorage storage ss,
        address meToken
    ) private view returns (uint16) {
        uint16 drift = ss.indexDriftThresholdBps[meToken];
        return drift > 0 ? drift : LibStockStorage.DEFAULT_INDEX_DRIFT_BPS;
    }

    function _effectiveCooldown(
        LibStockStorage.StockStorage storage ss,
        address meToken
    ) private view returns (uint32) {
        uint32 cd = ss.indexRebalanceCooldown[meToken];
        return cd > 0 ? cd : LibStockStorage.DEFAULT_REBALANCE_COOLDOWN;
    }
}
