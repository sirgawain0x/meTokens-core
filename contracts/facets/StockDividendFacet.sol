// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Modifiers} from "../libs/LibAppStorage.sol";
import {LibMeta} from "../libs/LibMeta.sol";
import {LibMeToken, MeTokenInfo} from "../libs/LibMeToken.sol";
import {HubInfo} from "../libs/LibHub.sol";
import {LibStockStorage} from "../libs/LibStockStorage.sol";
import {LibStockCommon} from "../libs/LibStockCommon.sol";
import {IStockFacet} from "../interfaces/IStockFacet.sol";
import {IStockDividendFacet} from "../interfaces/IStockDividendFacet.sol";
import {IVault} from "../interfaces/IVault.sol";

/// @title meTokens Stock Dividend Facet (Phase 2 — DIVIDEND_BUYBACK)
/// @notice Sibling ERC-2535 Diamond facet sharing LibStockStorage with StockFacet.
///         Converts verified B20 dividend proceeds (strictly separated from stock splits)
///         into the MeToken's current hub stablecoin and routes 100% into locked backing.
contract StockDividendFacet is IStockDividendFacet, Modifiers {
    using SafeERC20 for IERC20;

    /// @dev Matches IFoundryFacet.Donate so indexers/subgraphs track Phase 2 locked-backing donations.
    event Donate(
        address meToken,
        address asset,
        address donor,
        uint256 assetsDeposited
    );

    struct DividendHarvestContext {
        bool isKeeper;
        address hubAsset;
        address hubVault;
        uint256 stockAmountIn;
        uint256 currentMult;
        uint256 splitFactorWad;
    }

    modifier onlyStockController() {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        address controller = ss.stockController != address(0)
            ? ss.stockController
            : s.diamondController;
        require(LibMeta.msgSender() == controller, "!stockController");
        _;
    }

    modifier onlyCorporateActionAttestor() {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        address sender = LibMeta.msgSender();
        address controller = ss.stockController != address(0)
            ? ss.stockController
            : s.diamondController;
        require(
            sender == controller || ss.authorizedAttestors[sender],
            "!attestor"
        );
        _;
    }

    modifier whenStockNotPaused() {
        require(!LibStockStorage.stockStorage().paused, "stock paused");
        _;
    }

    // =========================================================================
    // Corporate-Action Attestation (Governance / Delegated Attestor)
    // =========================================================================

    function setCorporateActionAttestor(address attestor, bool authorized)
        external
        override
        onlyStockController
    {
        require(attestor != address(0), "address(0)");
        LibStockStorage.stockStorage().authorizedAttestors[
            attestor
        ] = authorized;
        emit CorporateActionAttestorUpdated(attestor, authorized);
    }

    function attestCorporateAction(
        address stock,
        uint256 splitFactorWad,
        uint256 maxVerifiedMultiplier
    ) external override onlyCorporateActionAttestor {
        require(stock != address(0), "address(0)");
        require(splitFactorWad > 0, "splitFactor == 0");
        require(
            maxVerifiedMultiplier >= splitFactorWad,
            "maxMultiplier < splitFactor"
        );
        LibStockStorage.stockStorage().stockCorporateActions[
                stock
            ] = StockCorporateAction({
            splitFactorWad: splitFactorWad,
            maxVerifiedMultiplier: maxVerifiedMultiplier,
            verifiedAt: uint64(block.timestamp)
        });
        emit CorporateActionAttested(
            stock,
            splitFactorWad,
            maxVerifiedMultiplier,
            LibMeta.msgSender()
        );
    }

    // =========================================================================
    // Baseline Sync & Dividend Buyback Execution
    // =========================================================================

    function syncDividendPrincipalBaseline(address meToken, address stock)
        external
        override
        nonReentrant
    {
        address owner = s.meTokens[meToken].owner;
        require(owner != address(0), "!meToken");
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        address sender = LibMeta.msgSender();
        address controller = ss.stockController != address(0)
            ? ss.stockController
            : s.diamondController;
        require(
            sender == owner || sender == controller,
            "!owner or stockController"
        );

        uint256 rawBal = ss.stockBalances[meToken][stock];
        require(rawBal > 0, "no stock balance");

        StockCorporateAction memory ca = ss.stockCorporateActions[stock];
        require(ca.splitFactorWad > 0, "corporate action not verified");

        uint256 currentMult = LibStockCommon.readMultiplier(stock);
        require(
            currentMult <= ca.maxVerifiedMultiplier,
            "multiplier exceeds verified ceiling"
        );

        uint256 dividendMult = (currentMult * LibStockStorage.WAD) /
            ca.splitFactorWad;
        uint256 baseline = (rawBal * dividendMult) / LibStockStorage.WAD;
        require(baseline > 0, "baseline == 0");

        ss.principalDividendScaledBalances[meToken][stock] = baseline;
        emit DividendPrincipalBaselineSynced(meToken, stock, rawBal, baseline);
    }

    function harvestDividends(DividendHarvestParams calldata params)
        external
        override
        nonReentrant
        whenStockNotPaused
        returns (uint256 assetDonated)
    {
        DividendHarvestContext memory ctx = _validateDividendHarvest(params);

        uint256 actualSpent;
        (assetDonated, actualSpent) = LibStockCommon.swapViaAdapter(
            params.stockIn,
            ctx.hubAsset,
            ctx.stockAmountIn,
            params.adapter,
            params.minAssetOut,
            params.deadline,
            address(this),
            params.swapData
        );

        require(
            actualSpent > 0 && actualSpent <= ctx.stockAmountIn,
            "invalid spend"
        );
        require(assetDonated > 0, "assetDonated == 0");

        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        if (ctx.isKeeper && actualSpent < ctx.stockAmountIn) {
            uint256 actualOracleMin = LibStockCommon.computeOracleMinStableOut(
                params.stockIn,
                ctx.hubAsset,
                actualSpent,
                ss.meTokenConfigs[params.meToken].maxSlippageBps
            );
            require(
                assetDonated >= actualOracleMin,
                "oracle slippage exceeded"
            );
        }

        // Debit ONLY raw stock balance — principalDividendScaledBalances & costBasis remain
        // intact so remaining principal is preserved and harvested yield cannot be double-counted.
        ss.stockBalances[params.meToken][params.stockIn] -= actualSpent;

        // Route 100% of harvested stablecoin proceeds into locked MeToken backing via Vault donation.
        IERC20(ctx.hubAsset).safeApprove(ctx.hubVault, 0);
        IERC20(ctx.hubAsset).safeApprove(ctx.hubVault, assetDonated);
        IVault(ctx.hubVault).handleDeposit(
            address(this),
            ctx.hubAsset,
            assetDonated,
            0
        );
        IERC20(ctx.hubAsset).safeApprove(ctx.hubVault, 0);

        LibMeToken.updateBalanceLocked(true, params.meToken, assetDonated);
        ss.cumulativeDividendDonations[params.meToken][
            ctx.hubAsset
        ] += assetDonated;

        emit Donate(params.meToken, ctx.hubAsset, address(this), assetDonated);
        emit DividendBuybackExecuted(
            params.meToken,
            params.stockIn,
            ctx.hubAsset,
            params.adapter,
            actualSpent,
            assetDonated,
            ctx.currentMult,
            ctx.splitFactorWad
        );
    }

    // =========================================================================
    // View Functions
    // =========================================================================

    function isCorporateActionAttestor(address attestor)
        external
        view
        override
        returns (bool)
    {
        return LibStockStorage.stockStorage().authorizedAttestors[attestor];
    }

    function getStockCorporateAction(address stock)
        external
        view
        override
        returns (StockCorporateAction memory)
    {
        return LibStockStorage.stockStorage().stockCorporateActions[stock];
    }

    function getDividendPosition(address meToken, address stock)
        external
        view
        override
        returns (DividendPositionView memory divPos)
    {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        StockCorporateAction memory ca = ss.stockCorporateActions[stock];
        uint256 currentMult = LibStockCommon.readMultiplier(stock);
        uint256 principalDivScaled = ss.principalDividendScaledBalances[
            meToken
        ][stock];

        divPos.splitFactorWad = ca.splitFactorWad;
        divPos.maxVerifiedMultiplier = ca.maxVerifiedMultiplier;
        divPos.principalDividendScaledBalance = principalDivScaled;
        divPos.baselineInitialized = principalDivScaled > 0;
        divPos.corporateActionVerified =
            ca.splitFactorWad > 0 &&
            currentMult <= ca.maxVerifiedMultiplier;

        if (ca.splitFactorWad > 0) {
            uint256 dividendMult = (currentMult * LibStockStorage.WAD) /
                ca.splitFactorWad;
            divPos.currentDividendMultiplier = dividendMult;
            if (
                divPos.corporateActionVerified &&
                principalDivScaled > 0 &&
                dividendMult > 0
            ) {
                uint256 currentDivScaled = (ss.stockBalances[meToken][stock] *
                    dividendMult) / LibStockStorage.WAD;
                if (currentDivScaled > principalDivScaled) {
                    divPos.harvestableDividendRaw =
                        ((currentDivScaled - principalDivScaled) *
                            LibStockStorage.WAD) /
                        dividendMult;
                }
            }
        }

        MeTokenInfo memory mtInfo = s.meTokens[meToken];
        if (mtInfo.owner != address(0)) {
            address hubAsset = s.hubs[mtInfo.hubId].asset;
            if (hubAsset != address(0)) {
                divPos.cumulativeDonated = ss.cumulativeDividendDonations[
                    meToken
                ][hubAsset];
            }
        }
    }

    function getCumulativeDividendDonations(address meToken, address asset)
        external
        view
        override
        returns (uint256)
    {
        return
            LibStockStorage.stockStorage().cumulativeDividendDonations[meToken][
                asset
            ];
    }

    // =========================================================================
    // Internal Helpers
    // =========================================================================

    function _validateDividendHarvest(DividendHarvestParams calldata params)
        private
        view
        returns (DividendHarvestContext memory ctx)
    {
        MeTokenInfo memory meTokenInfo = s.meTokens[params.meToken];
        require(meTokenInfo.owner != address(0), "!meToken");
        require(meTokenInfo.migration == address(0), "meToken resubscribing");

        HubInfo memory hubInfo = s.hubs[meTokenInfo.hubId];
        ctx.hubAsset = hubInfo.asset;
        ctx.hubVault = hubInfo.vault;
        require(
            ctx.hubAsset != address(0) && ctx.hubVault != address(0),
            "!hub"
        );

        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        LibStockStorage.MeTokenStockConfig storage cfg = ss.meTokenConfigs[
            params.meToken
        ];
        require(cfg.enabled, "strategy disabled");
        require(
            cfg.mode == IStockFacet.StockStrategyMode.DIVIDEND_BUYBACK,
            "mode != DIVIDEND_BUYBACK"
        );

        address sender = LibMeta.msgSender();
        if (sender != meTokenInfo.owner) {
            require(ss.authorizedKeepers[sender], "!owner or keeper");
            require(cfg.allowKeeperExecution, "keeper execution disabled");
            ctx.isKeeper = true;
        }

        require(ss.approvedAdapters[params.adapter], "adapter not approved");
        require(params.maxStockAmountIn > 0, "amount == 0");
        require(params.minAssetOut > 0, "minAssetOut == 0");
        require(block.timestamp <= params.deadline, "deadline expired");

        StockCorporateAction memory ca = ss.stockCorporateActions[
            params.stockIn
        ];
        require(ca.splitFactorWad > 0, "corporate action not verified");
        ctx.splitFactorWad = ca.splitFactorWad;

        ctx.currentMult = LibStockCommon.readMultiplier(params.stockIn);
        require(
            ctx.currentMult <= ca.maxVerifiedMultiplier,
            "multiplier exceeds verified ceiling"
        );

        uint256 principalDivScaled = ss.principalDividendScaledBalances[
            params.meToken
        ][params.stockIn];
        require(principalDivScaled > 0, "principal baseline not initialized");

        uint256 dividendMult = (ctx.currentMult * LibStockStorage.WAD) /
            ctx.splitFactorWad;
        uint256 currentDivScaled = (ss.stockBalances[params.meToken][
            params.stockIn
        ] * dividendMult) / LibStockStorage.WAD;
        require(
            currentDivScaled > principalDivScaled,
            "no harvestable dividend"
        );

        uint256 harvestableRaw = ((currentDivScaled - principalDivScaled) *
            LibStockStorage.WAD) / dividendMult;
        require(harvestableRaw > 0, "no harvestable dividend");

        ctx.stockAmountIn = params.maxStockAmountIn < harvestableRaw
            ? params.maxStockAmountIn
            : harvestableRaw;

        if (ctx.isKeeper) {
            uint256 oracleMinOut = LibStockCommon.computeOracleMinStableOut(
                params.stockIn,
                ctx.hubAsset,
                ctx.stockAmountIn,
                cfg.maxSlippageBps
            );
            require(
                params.minAssetOut >= oracleMinOut,
                "minAssetOut < oracle floor"
            );
        }
    }
}
