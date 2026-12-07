// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IStockFacet} from "../interfaces/IStockFacet.sol";
import {IStockDividendFacet} from "../interfaces/IStockDividendFacet.sol";

/// @title Isolated Diamond Storage for StockFacet
/// @notice Uses a dedicated storage slot separate from AppStorage (slot 0) so
///         StockFacet can be safely added to a live meTokens Diamond via diamondCut.
library LibStockStorage {
    bytes32 internal constant STORAGE_POSITION =
        keccak256("metokens.stock.storage.v1");

    uint256 internal constant BPS_DENOMINATOR = 10_000;
    uint256 internal constant MAX_SLIPPAGE_BPS = 1_000; // 10% hard cap
    uint256 internal constant MAX_BASKET_SIZE = 5;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant DEFAULT_MAX_ORACLE_STALENESS = 1 hours;
    uint256 internal constant DEFAULT_SEQUENCER_GRACE_PERIOD = 1 hours;

    struct MeTokenStockConfig {
        bool enabled;
        bool allowKeeperExecution;
        IStockFacet.StockStrategyMode mode;
        uint16 feeToStockBps;
        uint16 maxSlippageBps;
        uint16 targetStockBps; // Reserved for Phase 3 (HYBRID_INDEX)
        address beneficiary;
        address[] basketStocks;
        mapping(address => uint16) basketWeightsBps;
    }

    struct StockStorage {
        address stockController;
        bool paused;
        uint16 maxFeeToStockBps; // Governance cap (default 0) set by feesController
        uint256 maxOracleStaleness;
        address sequencerUptimeFeed; // Base L2 Sequencer Uptime Feed
        uint256 sequencerGracePeriod;
        mapping(address => IStockFacet.StockAssetConfig) approvedStocks;
        mapping(address => IStockFacet.StableAssetConfig) approvedStables;
        mapping(address => bool) approvedAdapters;
        mapping(address => bool) authorizedKeepers;
        mapping(address => MeTokenStockConfig) meTokenConfigs;
        /// @dev meToken => stableAsset => unconverted fee/deposit balance
        mapping(address => mapping(address => uint256)) pendingFees;
        /// @dev meToken => b20Stock => raw ERC-20 balance held by the Diamond
        mapping(address => mapping(address => uint256)) stockBalances;
        /// @dev meToken => b20Stock => asset => cumulative settlement asset spent acquiring this stock
        mapping(address => mapping(address => mapping(address => uint256))) costBasisByAsset;
        /// @dev meToken => b20Stock => cumulative scaled shares acquired at purchase multipliers
        mapping(address => mapping(address => uint256)) principalScaledBalances;
        /// @dev Settlement asset of each open position, preserved across hub changes.
        mapping(address => mapping(address => address)) costBasisAssets;
        // --- Phase 2: Dividend Buyback storage (APPEND-ONLY — never reorder above) ---
        /// @dev Addresses authorized by stockController to attest stock corporate actions (splits)
        mapping(address => bool) authorizedAttestors;
        /// @dev b20Stock => verified corporate-action state (splitFactorWad + multiplier ceiling)
        mapping(address => IStockDividendFacet.StockCorporateAction) stockCorporateActions;
        /// @dev meToken => b20Stock => split-adjusted principal scaled balance for dividend harvesting
        mapping(address => mapping(address => uint256)) principalDividendScaledBalances;
        /// @dev meToken => hubAsset => cumulative stablecoin donated to locked backing via Phase 2
        mapping(address => mapping(address => uint256)) cumulativeDividendDonations;
    }

    function stockStorage() internal pure returns (StockStorage storage ss) {
        bytes32 position = STORAGE_POSITION;
        assembly {
            ss.slot := position
        }
    }

    /// @notice Calculates how much of a mint/burn fee should be routed to StockFacet.
    /// @dev Returns 0 if paused, governance cap is 0, strategy disabled, or feeToStockBps == 0.
    ///      Clamps creator's feeToStockBps to governance's maxFeeToStockBps.
    function computeStockFeeSplit(address meToken, uint256 totalFee)
        internal
        view
        returns (uint256 stockFee)
    {
        if (totalFee == 0) return 0;
        StockStorage storage ss = stockStorage();
        if (ss.paused || ss.maxFeeToStockBps == 0) return 0;
        MeTokenStockConfig storage cfg = ss.meTokenConfigs[meToken];
        if (!cfg.enabled || cfg.feeToStockBps == 0) return 0;
        uint256 effectiveBps = cfg.feeToStockBps <= ss.maxFeeToStockBps
            ? cfg.feeToStockBps
            : ss.maxFeeToStockBps;
        stockFee = (totalFee * effectiveBps) / BPS_DENOMINATOR;
    }
}
