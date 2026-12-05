// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

/// @title meTokens Stock Facet Interface
/// @notice Modular ERC-2535 facet for Base B20 Tokenized Stock vaults, fee-to-stock
///         retirement portfolios, and future dividend buyback / hybrid index strategies.
interface IStockFacet {
    enum StockStrategyMode {
        NONE,
        RETIREMENT_VAULT,
        DIVIDEND_BUYBACK,
        HYBRID_INDEX
    }

    struct StockAssetConfig {
        bool active;
        uint8 decimals;
        address priceFeed; // Chainlink Tokenized Equity Feed (USD)
    }

    struct StableAssetConfig {
        bool active;
        uint8 decimals;
        address priceFeed; // Optional Chainlink USD feed; if address(0), assumes $1.00 peg
    }

    struct StockPositionView {
        uint256 rawBalance;
        uint256 scaledBalance;
        uint256 currentMultiplier;
        uint256 principalScaledBalance;
        /// @notice Settlement asset used to acquire the open position. Zero when empty.
        address costBasisAsset;
        uint256 costBasis;
        /// @notice Raw-token equivalent of total multiplier growth since acquisition
        ///         (includes BOTH stock splits and reinvested dividends; do not treat
        ///         as pure dividend yield without separating corporate split factors).
        uint256 multiplierDeltaRaw;
    }

    struct ConversionParams {
        address meToken;
        address assetIn;
        uint256 amountIn;
        address stockOut;
        address adapter;
        uint256 minStockOut;
        uint256 deadline;
        bytes swapData;
    }

    struct LiquidationParams {
        address meToken;
        address stockIn;
        uint256 stockAmountIn;
        address assetOut;
        address adapter;
        uint256 minAssetOut;
        uint256 deadline;
        address recipient;
        bytes swapData;
    }

    struct MeTokenStockConfigView {
        bool enabled;
        bool allowKeeperExecution;
        StockStrategyMode mode;
        uint16 feeToStockBps;
        uint16 maxSlippageBps;
        uint16 targetStockBps;
        address beneficiary;
        address[] basketStocks;
        uint16[] basketWeightsBps;
    }

    // --- Admin Events ---
    event StockControllerUpdated(address indexed previousController, address indexed newController);
    event StockPausedSet(bool paused);
    event MaxFeeToStockBpsUpdated(uint16 maxFeeToStockBps);
    event MaxOracleStalenessUpdated(uint256 maxStaleness);
    event SequencerUptimeFeedUpdated(address indexed feed, uint256 gracePeriod);
    event StockAssetConfigured(address indexed stock, bool active, uint8 decimals, address priceFeed);
    event StableAssetConfigured(address indexed asset, bool active, uint8 decimals, address priceFeed);
    event SwapAdapterUpdated(address indexed adapter, bool approved);
    event StockKeeperUpdated(address indexed keeper, bool authorized);

    // --- Creator & Vault Events ---
    event StockStrategyConfigured(
        address indexed meToken,
        address indexed owner,
        StockStrategyMode mode,
        uint16 feeToStockBps,
        uint16 maxSlippageBps,
        bool allowKeeperExecution,
        address beneficiary,
        address[] basketStocks,
        uint16[] basketWeightsBps
    );
    event StockStrategyDisabled(address indexed meToken, address indexed owner);
    event StockVaultFunded(
        address indexed meToken,
        address indexed asset,
        address indexed funder,
        uint256 amount
    );
    event StockConverted(
        address indexed meToken,
        address indexed assetIn,
        address indexed stockOut,
        address adapter,
        uint256 amountIn,
        uint256 stockReceived,
        uint256 multiplierAtExecution
    );
    event StockWithdrawn(
        address indexed meToken,
        address indexed stock,
        address indexed recipient,
        uint256 rawAmount
    );
    event StockLiquidated(
        address indexed meToken,
        address indexed stockIn,
        address indexed assetOut,
        address recipient,
        uint256 stockAmountIn,
        uint256 assetOutReceived
    );
    event PendingFeesWithdrawn(
        address indexed meToken,
        address indexed asset,
        address indexed recipient,
        uint256 amount
    );

    // --- Admin Functions ---
    function setStockController(address newController) external;
    function setStockPaused(bool paused) external;
    function setMaxFeeToStockBps(uint16 maxFeeToStockBps) external;
    function setMaxOracleStaleness(uint256 maxStaleness) external;
    function setSequencerUptimeFeed(address feed, uint256 gracePeriod) external;
    function setStockAsset(address stock, bool active, uint8 decimals, address priceFeed) external;
    function setStableAsset(address asset, bool active, uint8 decimals, address priceFeed) external;
    function setSwapAdapter(address adapter, bool approved) external;
    function setStockKeeper(address keeper, bool authorized) external;

    // --- Creator Strategy Configuration ---
    /// @notice Configure the creator's stock strategy and target basket weights.
    /// @dev `basketWeightsBps` are target allocation weights (1..5 distinct approved stocks,
    ///      each > 0, summing to 10_000 bps) used by UIs and off-chain keeper rebalancers.
    ///      Onchain conversion enforces basket membership (`basketWeightsBps[stockOut] > 0`),
    ///      Chainlink oracle slippage floors, and Base L2 sequencer health, rather than
    ///      per-trade weight caps.
    function configureStockStrategy(
        address meToken,
        StockStrategyMode mode,
        uint16 feeToStockBps,
        uint16 maxSlippageBps,
        bool allowKeeperExecution,
        address beneficiary,
        address[] calldata basketStocks,
        uint16[] calldata basketWeightsBps
    ) external;
    function disableStockStrategy(address meToken) external;

    // --- Funding & Conversion (Creator Retirement Fund) ---
    function fundStockVault(address meToken, address asset, uint256 amount) external;
    function executeStockConversion(ConversionParams calldata params)
        external
        returns (uint256 stockReceived);
    function fundAndConvertStock(ConversionParams calldata params)
        external
        returns (uint256 stockReceived);

    // --- Creator Withdrawals & Liquidation ---
    function withdrawStock(address meToken, address stock, uint256 rawAmount, address recipient) external;
    function liquidateStock(LiquidationParams calldata params)
        external
        returns (uint256 assetReceived);
    function withdrawPendingStockFees(address meToken, address asset, uint256 amount, address recipient) external;

    // --- Views ---
    function getStockController() external view returns (address);
    function isStockPaused() external view returns (bool);
    function getMaxFeeToStockBps() external view returns (uint16);
    function getMaxOracleStaleness() external view returns (uint256);
    function getSequencerUptimeFeed() external view returns (address feed, uint256 gracePeriod);
    function getStockAssetConfig(address stock) external view returns (StockAssetConfig memory);
    function getStableAssetConfig(address asset) external view returns (StableAssetConfig memory);
    function isSwapAdapterApproved(address adapter) external view returns (bool);
    function isStockKeeperAuthorized(address keeper) external view returns (bool);
    function getMeTokenStockConfig(address meToken) external view returns (MeTokenStockConfigView memory);
    function getPendingStockFees(address meToken, address asset) external view returns (uint256);
    function getCreatorStockPosition(address meToken, address stock) external view returns (StockPositionView memory);
}
