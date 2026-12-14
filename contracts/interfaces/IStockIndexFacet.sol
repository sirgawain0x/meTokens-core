// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

/// @title meTokens Stock Index Facet Interface (Phase 3 — HYBRID_INDEX)
/// @notice Sibling ERC-2535 Diamond facet for creator-curated 2–5 stock indexes
///         with target stock/stablecoin allocation and bounded oracle-verified rebalancing.
interface IStockIndexFacet {
    struct HybridIndexConfigParams {
        address meToken;
        uint16 feeToStockBps;
        uint16 maxSlippageBps;
        uint16 targetStockBps;
        uint16 driftThresholdBps;
        uint32 rebalanceCooldown;
        bool allowKeeperExecution;
        address beneficiary;
        address[] basketStocks;
        uint16[] basketWeightsBps;
    }

    struct RebalanceSellParams {
        address meToken;
        address stockIn;
        uint256 maxStockAmountIn;
        address adapter;
        uint256 minAssetOut;
        uint256 deadline;
        bytes swapData;
    }

    struct RebalanceBuyParams {
        address meToken;
        address stockOut;
        uint256 maxAssetAmountIn;
        address adapter;
        uint256 minStockOut;
        uint256 deadline;
        bytes swapData;
    }

    struct HybridIndexConfigView {
        uint16 targetStockBps;
        uint16 driftThresholdBps;
        uint32 rebalanceCooldown;
        uint64 lastRebalanceAt;
        bool trackedStocksSynced;
    }

    struct HybridIndexSnapshotView {
        address hubAsset;
        uint256 totalVaultUsdWad;
        uint256 stableCashUsdWad;
        uint256 totalStocksUsdWad;
        uint16 targetStockBps;
        uint16 actualStockBps;
        address[] stocks;
        uint16[] targetWeightsBps;
        uint16[] actualWeightsBps;
        uint256[] stockUsdValuesWad;
        int256[] driftBps;
        bool needsRebalance;
    }

    event HybridIndexConfigured(
        address indexed meToken,
        address indexed owner,
        uint16 targetStockBps,
        uint16 driftThresholdBps,
        uint32 rebalanceCooldown,
        address[] basketStocks,
        uint16[] basketWeightsBps
    );

    event HybridIndexRebalanced(
        address indexed meToken,
        bool indexed isBuy,
        address indexed stock,
        address hubAsset,
        address adapter,
        uint256 amountIn,
        uint256 amountOut
    );

    function configureHybridIndex(HybridIndexConfigParams calldata params)
        external;

    function rebalanceSellToStable(RebalanceSellParams calldata params)
        external
        returns (uint256 assetReceived);

    function rebalanceBuyFromStable(RebalanceBuyParams calldata params)
        external
        returns (uint256 stockReceived);

    function getHybridIndexConfig(address meToken)
        external
        view
        returns (HybridIndexConfigView memory);

    function getHybridIndexSnapshot(address meToken)
        external
        view
        returns (HybridIndexSnapshotView memory);

    function syncTrackedStocks(
        address meToken,
        address[] calldata stocks,
        bool markComplete
    ) external;
}
