// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Modifiers} from "../libs/LibAppStorage.sol";
import {LibMeta} from "../libs/LibMeta.sol";
import {LibStockStorage} from "../libs/LibStockStorage.sol";
import {IStockFacet} from "../interfaces/IStockFacet.sol";
import {IStockDividendFacet} from "../interfaces/IStockDividendFacet.sol";
import {IB20Asset} from "../interfaces/IB20Asset.sol";
import {IStockSwapAdapter} from "../interfaces/IStockSwapAdapter.sol";
import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";

/// @title meTokens Stock Facet
/// @notice ERC-2535 Diamond Facet integrating Base B20 Tokenized Stocks into meTokens.
///         Phase 1 implements the Creator Retirement Fund (fee/deposit -> B20 stock vault)
///         with isolated Diamond Storage, Reg S compliance isolation, Chainlink oracle
///         slippage floors on keeper executions, exact-spend partial-fill accounting,
///         and B20 ERC-8056 multiplier-native principal tracking.
contract StockFacet is IStockFacet, Modifiers {
    using SafeERC20 for IERC20;

    modifier onlyStockController() {
        _checkStockController();
        _;
    }

    modifier onlyMeTokenOwner(address meToken) {
        _checkMeTokenOwner(meToken);
        _;
    }

    modifier whenStockNotPaused() {
        _checkStockNotPaused();
        _;
    }

    function _checkStockController() private view {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        address controller = ss.stockController != address(0)
            ? ss.stockController
            : s.diamondController;
        require(LibMeta.msgSender() == controller, "!stockController");
    }

    function _checkMeTokenOwner(address meToken) private view {
        address owner = s.meTokens[meToken].owner;
        require(owner != address(0), "!meToken");
        require(LibMeta.msgSender() == owner, "!owner");
    }

    function _checkStockNotPaused() private view {
        require(!LibStockStorage.stockStorage().paused, "stock paused");
    }

    // =========================================================================
    // Admin / Governance
    // =========================================================================

    /// @inheritdoc IStockFacet
    function setStockController(address newController)
        external
        override
        onlyStockController
    {
        require(newController != address(0), "address(0)");
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        address prev = ss.stockController != address(0)
            ? ss.stockController
            : s.diamondController;
        ss.stockController = newController;
        emit StockControllerUpdated(prev, newController);
    }

    /// @inheritdoc IStockFacet
    function setStockPaused(bool paused) external override onlyStockController {
        LibStockStorage.stockStorage().paused = paused;
        emit StockPausedSet(paused);
    }

    /// @inheritdoc IStockFacet
    function setMaxFeeToStockBps(uint16 maxFeeToStockBps)
        external
        override
        onlyFeesController
    {
        require(
            maxFeeToStockBps <= LibStockStorage.BPS_DENOMINATOR,
            "maxFeeToStockBps > 100%"
        );
        LibStockStorage.stockStorage().maxFeeToStockBps = maxFeeToStockBps;
        emit MaxFeeToStockBpsUpdated(maxFeeToStockBps);
    }

    /// @inheritdoc IStockFacet
    function setMaxOracleStaleness(uint256 maxStaleness)
        external
        override
        onlyStockController
    {
        require(maxStaleness > 0, "staleness == 0");
        LibStockStorage.stockStorage().maxOracleStaleness = maxStaleness;
        emit MaxOracleStalenessUpdated(maxStaleness);
    }

    /// @inheritdoc IStockFacet
    function setSequencerUptimeFeed(address feed, uint256 gracePeriod)
        external
        override
        onlyStockController
    {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        ss.sequencerUptimeFeed = feed;
        ss.sequencerGracePeriod = gracePeriod;
        emit SequencerUptimeFeedUpdated(feed, gracePeriod);
    }

    /// @inheritdoc IStockFacet
    function setStockAsset(
        address stock,
        bool active,
        uint8 decimals,
        address priceFeed
    ) external override onlyStockController {
        require(stock != address(0), "address(0)");
        require(decimals > 0 && decimals <= 18, "invalid decimals");
        LibStockStorage.stockStorage().approvedStocks[
            stock
        ] = StockAssetConfig({
            active: active,
            decimals: decimals,
            priceFeed: priceFeed
        });
        emit StockAssetConfigured(stock, active, decimals, priceFeed);
    }

    /// @inheritdoc IStockFacet
    function setStableAsset(
        address asset,
        bool active,
        uint8 decimals,
        address priceFeed
    ) external override onlyStockController {
        require(asset != address(0), "address(0)");
        require(decimals > 0 && decimals <= 18, "invalid decimals");
        LibStockStorage.stockStorage().approvedStables[
            asset
        ] = StableAssetConfig({
            active: active,
            decimals: decimals,
            priceFeed: priceFeed
        });
        emit StableAssetConfigured(asset, active, decimals, priceFeed);
    }

    /// @inheritdoc IStockFacet
    function setSwapAdapter(address adapter, bool approved)
        external
        override
        onlyStockController
    {
        require(adapter != address(0), "address(0)");
        LibStockStorage.stockStorage().approvedAdapters[adapter] = approved;
        emit SwapAdapterUpdated(adapter, approved);
    }

    /// @inheritdoc IStockFacet
    function setStockKeeper(address keeper, bool authorized)
        external
        override
        onlyStockController
    {
        require(keeper != address(0), "address(0)");
        LibStockStorage.stockStorage().authorizedKeepers[keeper] = authorized;
        emit StockKeeperUpdated(keeper, authorized);
    }

    // =========================================================================
    // Creator Strategy Configuration
    // =========================================================================

    /// @inheritdoc IStockFacet
    function configureStockStrategy(
        address meToken,
        StockStrategyMode mode,
        uint16 feeToStockBps,
        uint16 maxSlippageBps,
        bool allowKeeperExecution,
        address beneficiary,
        address[] calldata basketStocks,
        uint16[] calldata basketWeightsBps
    ) external override onlyMeTokenOwner(meToken) whenStockNotPaused {
        require(
            mode != StockStrategyMode.NONE &&
                mode != StockStrategyMode.HYBRID_INDEX,
            "invalid mode"
        );
        require(
            feeToStockBps <= LibStockStorage.stockStorage().maxFeeToStockBps,
            "feeToStockBps > max"
        );
        require(
            maxSlippageBps <= LibStockStorage.MAX_SLIPPAGE_BPS,
            "maxSlippageBps > 10%"
        );
        if (allowKeeperExecution) {
            require(maxSlippageBps > 0, "maxSlippageBps == 0");
        }

        LibStockStorage.MeTokenStockConfig storage cfg = LibStockStorage
            .stockStorage()
            .meTokenConfigs[meToken];
        _setBasket(cfg, basketStocks, basketWeightsBps);

        address resolvedBeneficiary = beneficiary != address(0)
            ? beneficiary
            : s.meTokens[meToken].owner;

        cfg.enabled = true;
        cfg.allowKeeperExecution = allowKeeperExecution;
        cfg.mode = mode;
        cfg.feeToStockBps = feeToStockBps;
        cfg.maxSlippageBps = maxSlippageBps;
        cfg.beneficiary = resolvedBeneficiary;

        emit StockStrategyConfigured(
            meToken,
            s.meTokens[meToken].owner,
            mode,
            feeToStockBps,
            maxSlippageBps,
            allowKeeperExecution,
            resolvedBeneficiary,
            basketStocks,
            basketWeightsBps
        );
    }

    /// @inheritdoc IStockFacet
    function disableStockStrategy(address meToken)
        external
        override
        onlyMeTokenOwner(meToken)
    {
        LibStockStorage.MeTokenStockConfig storage cfg = LibStockStorage
            .stockStorage()
            .meTokenConfigs[meToken];
        cfg.enabled = false;
        cfg.allowKeeperExecution = false;
        cfg.mode = StockStrategyMode.NONE;
        emit StockStrategyDisabled(meToken, s.meTokens[meToken].owner);
    }

    // =========================================================================
    // Funding & Conversion (Creator Retirement Fund)
    // =========================================================================

    /// @inheritdoc IStockFacet
    function fundStockVault(
        address meToken,
        address asset,
        uint256 amount
    ) external override nonReentrant whenStockNotPaused {
        require(s.meTokens[meToken].owner != address(0), "!meToken");
        require(asset != address(0), "address(0)");
        require(amount > 0, "amount == 0");

        address sender = LibMeta.msgSender();
        uint256 received = _pullTokens(asset, sender, amount);
        require(received > 0, "received == 0");

        LibStockStorage.stockStorage().pendingFees[meToken][asset] += received;
        emit StockVaultFunded(meToken, asset, sender, received);
    }

    /// @inheritdoc IStockFacet
    function executeStockConversion(ConversionParams calldata params)
        external
        override
        nonReentrant
        whenStockNotPaused
        returns (uint256 stockReceived)
    {
        stockReceived = _executeConversion(params, params.amountIn);
    }

    /// @inheritdoc IStockFacet
    function fundAndConvertStock(ConversionParams calldata params)
        external
        override
        nonReentrant
        whenStockNotPaused
        returns (uint256 stockReceived)
    {
        require(s.meTokens[params.meToken].owner != address(0), "!meToken");
        require(params.assetIn != address(0), "address(0)");
        require(params.amountIn > 0, "amount == 0");

        address sender = LibMeta.msgSender();
        uint256 received = _pullTokens(params.assetIn, sender, params.amountIn);
        require(received > 0, "received == 0");

        LibStockStorage.stockStorage().pendingFees[params.meToken][
            params.assetIn
        ] += received;
        emit StockVaultFunded(params.meToken, params.assetIn, sender, received);

        stockReceived = _executeConversion(params, received);
    }

    // =========================================================================
    // Creator Withdrawals & Liquidation (Never Blocked by Pause)
    // =========================================================================

    /// @inheritdoc IStockFacet
    function withdrawStock(
        address meToken,
        address stock,
        uint256 rawAmount,
        address recipient
    ) external override nonReentrant onlyMeTokenOwner(meToken) {
        require(rawAmount > 0, "amount == 0");
        _debitStockBalance(meToken, stock, rawAmount);

        address to = _resolveRecipient(meToken, recipient);
        IERC20(stock).safeTransfer(to, rawAmount);
        emit StockWithdrawn(meToken, stock, to, rawAmount);
    }

    /// @inheritdoc IStockFacet
    function liquidateStock(LiquidationParams calldata params)
        external
        override
        nonReentrant
        onlyMeTokenOwner(params.meToken)
        returns (uint256 assetReceived)
    {
        require(params.stockAmountIn > 0, "amount == 0");
        require(params.assetOut != address(0), "address(0)");
        require(params.minAssetOut > 0, "minAssetOut == 0");
        require(block.timestamp <= params.deadline, "deadline expired");

        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        require(ss.approvedAdapters[params.adapter], "adapter not approved");
        require(
            params.stockAmountIn <=
                ss.stockBalances[params.meToken][params.stockIn],
            "insufficient stock balance"
        );

        address to = _resolveRecipient(params.meToken, params.recipient);
        uint256 actualSpent;
        (assetReceived, actualSpent) = _swapViaAdapter(
            params.stockIn,
            params.assetOut,
            params.stockAmountIn,
            params.adapter,
            params.minAssetOut,
            params.deadline,
            to,
            params.swapData
        );

        require(
            actualSpent > 0 && actualSpent <= params.stockAmountIn,
            "invalid spend"
        );
        _debitStockBalance(params.meToken, params.stockIn, actualSpent);

        emit StockLiquidated(
            params.meToken,
            params.stockIn,
            params.assetOut,
            to,
            actualSpent,
            assetReceived
        );
    }

    /// @inheritdoc IStockFacet
    function withdrawPendingStockFees(
        address meToken,
        address asset,
        uint256 amount,
        address recipient
    ) external override nonReentrant onlyMeTokenOwner(meToken) {
        require(amount > 0, "amount == 0");
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        uint256 available = ss.pendingFees[meToken][asset];
        require(amount <= available, "insufficient pending fees");

        address to = _resolveRecipient(meToken, recipient);
        ss.pendingFees[meToken][asset] = available - amount;

        IERC20(asset).safeTransfer(to, amount);
        emit PendingFeesWithdrawn(meToken, asset, to, amount);
    }

    // =========================================================================
    // View Functions
    // =========================================================================

    /// @inheritdoc IStockFacet
    function getStockController() external view override returns (address) {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        return
            ss.stockController != address(0)
                ? ss.stockController
                : s.diamondController;
    }

    /// @inheritdoc IStockFacet
    function isStockPaused() external view override returns (bool) {
        return LibStockStorage.stockStorage().paused;
    }

    /// @inheritdoc IStockFacet
    function getMaxFeeToStockBps() external view override returns (uint16) {
        return LibStockStorage.stockStorage().maxFeeToStockBps;
    }

    /// @inheritdoc IStockFacet
    function getMaxOracleStaleness() external view override returns (uint256) {
        uint256 staleness = LibStockStorage.stockStorage().maxOracleStaleness;
        return
            staleness > 0
                ? staleness
                : LibStockStorage.DEFAULT_MAX_ORACLE_STALENESS;
    }

    /// @inheritdoc IStockFacet
    function getSequencerUptimeFeed()
        external
        view
        override
        returns (address feed, uint256 gracePeriod)
    {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        feed = ss.sequencerUptimeFeed;
        gracePeriod = ss.sequencerGracePeriod > 0
            ? ss.sequencerGracePeriod
            : LibStockStorage.DEFAULT_SEQUENCER_GRACE_PERIOD;
    }

    /// @inheritdoc IStockFacet
    function getStockAssetConfig(address stock)
        external
        view
        override
        returns (StockAssetConfig memory)
    {
        return LibStockStorage.stockStorage().approvedStocks[stock];
    }

    /// @inheritdoc IStockFacet
    function getStableAssetConfig(address asset)
        external
        view
        override
        returns (StableAssetConfig memory)
    {
        return LibStockStorage.stockStorage().approvedStables[asset];
    }

    /// @inheritdoc IStockFacet
    function isSwapAdapterApproved(address adapter)
        external
        view
        override
        returns (bool)
    {
        return LibStockStorage.stockStorage().approvedAdapters[adapter];
    }

    /// @inheritdoc IStockFacet
    function isStockKeeperAuthorized(address keeper)
        external
        view
        override
        returns (bool)
    {
        return LibStockStorage.stockStorage().authorizedKeepers[keeper];
    }

    /// @inheritdoc IStockFacet
    function getMeTokenStockConfig(address meToken)
        external
        view
        override
        returns (MeTokenStockConfigView memory viewCfg)
    {
        LibStockStorage.MeTokenStockConfig storage cfg = LibStockStorage
            .stockStorage()
            .meTokenConfigs[meToken];

        uint256 len = cfg.basketStocks.length;
        address[] memory stocks = new address[](len);
        uint16[] memory weights = new uint16[](len);
        for (uint256 i = 0; i < len; i++) {
            stocks[i] = cfg.basketStocks[i];
            weights[i] = cfg.basketWeightsBps[stocks[i]];
        }

        viewCfg = MeTokenStockConfigView({
            enabled: cfg.enabled,
            allowKeeperExecution: cfg.allowKeeperExecution,
            mode: cfg.mode,
            feeToStockBps: cfg.feeToStockBps,
            maxSlippageBps: cfg.maxSlippageBps,
            targetStockBps: cfg.targetStockBps,
            beneficiary: cfg.beneficiary,
            basketStocks: stocks,
            basketWeightsBps: weights
        });
    }

    /// @inheritdoc IStockFacet
    function getPendingStockFees(address meToken, address asset)
        external
        view
        override
        returns (uint256)
    {
        return LibStockStorage.stockStorage().pendingFees[meToken][asset];
    }

    /// @inheritdoc IStockFacet
    function getCreatorStockPosition(address meToken, address stock)
        external
        view
        override
        returns (StockPositionView memory pos)
    {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        uint256 rawBal = ss.stockBalances[meToken][stock];
        uint256 currentMult = _readMultiplier(stock);
        uint256 principalScaled = ss.principalScaledBalances[meToken][stock];

        uint256 scaledBal = (rawBal * currentMult) / LibStockStorage.WAD;
        uint256 multDeltaRaw = 0;
        if (scaledBal > principalScaled && currentMult > 0) {
            multDeltaRaw =
                ((scaledBal - principalScaled) * LibStockStorage.WAD) /
                currentMult;
        }

        address basisAsset = ss.costBasisAssets[meToken][stock];
        pos = StockPositionView({
            rawBalance: rawBal,
            scaledBalance: scaledBal,
            currentMultiplier: currentMult,
            principalScaledBalance: principalScaled,
            costBasisAsset: basisAsset,
            costBasis: ss.costBasisByAsset[meToken][stock][basisAsset],
            multiplierDeltaRaw: multDeltaRaw
        });
    }

    // =========================================================================
    // Internal Helpers
    // =========================================================================

    function _setBasket(
        LibStockStorage.MeTokenStockConfig storage cfg,
        address[] calldata basketStocks,
        uint16[] calldata basketWeightsBps
    ) private {
        uint256 len = basketStocks.length;
        require(
            len > 0 && len <= LibStockStorage.MAX_BASKET_SIZE,
            "invalid basket size"
        );
        require(len == basketWeightsBps.length, "length mismatch");

        uint256 prevLen = cfg.basketStocks.length;
        for (uint256 i = 0; i < prevLen; i++) {
            delete cfg.basketWeightsBps[cfg.basketStocks[i]];
        }
        delete cfg.basketStocks;

        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        uint256 totalWeight;
        for (uint256 i = 0; i < len; i++) {
            address stock = basketStocks[i];
            uint16 weight = basketWeightsBps[i];
            require(ss.approvedStocks[stock].active, "stock not approved");
            require(weight > 0, "weight == 0");
            require(cfg.basketWeightsBps[stock] == 0, "duplicate stock");

            cfg.basketStocks.push(stock);
            cfg.basketWeightsBps[stock] = weight;
            totalWeight += weight;
        }
        require(
            totalWeight == LibStockStorage.BPS_DENOMINATOR,
            "weights != 10000"
        );
    }

    function _executeConversion(
        ConversionParams calldata params,
        uint256 effectiveAmountIn
    ) private returns (uint256 stockReceived) {
        (bool isKeeper, uint256 effectiveMinOut) = _validateAndDebitConversion(
            params,
            effectiveAmountIn
        );

        uint256 actualSpent;
        (stockReceived, actualSpent) = _swapViaAdapter(
            params.assetIn,
            params.stockOut,
            effectiveAmountIn,
            params.adapter,
            effectiveMinOut,
            params.deadline,
            address(this),
            params.swapData
        );

        require(
            actualSpent > 0 && actualSpent <= effectiveAmountIn,
            "invalid spend"
        );

        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();

        // Refund any unspent input tokens from a partial fill back to pendingFees
        if (actualSpent < effectiveAmountIn) {
            ss.pendingFees[params.meToken][
                params.assetIn
            ] += (effectiveAmountIn - actualSpent);
            if (isKeeper) {
                uint256 actualOracleMin = _computeOracleMinOut(
                    params.assetIn,
                    actualSpent,
                    params.stockOut,
                    ss.meTokenConfigs[params.meToken].maxSlippageBps
                );
                require(
                    stockReceived >= actualOracleMin,
                    "oracle slippage exceeded"
                );
            }
        }

        uint256 currentMult = _readMultiplier(params.stockOut);
        uint256 prevBal = ss.stockBalances[params.meToken][params.stockOut];
        if (prevBal == 0) {
            ss.costBasisAssets[params.meToken][params.stockOut] = params
                .assetIn;
        }
        ss.stockBalances[params.meToken][params.stockOut] =
            prevBal +
            stockReceived;
        if (stockReceived > 0) {
            LibStockStorage.trackStock(ss, params.meToken, params.stockOut);
        }
        ss.principalScaledBalances[params.meToken][params.stockOut] +=
            (stockReceived * currentMult) /
            LibStockStorage.WAD;
        ss.costBasisByAsset[params.meToken][params.stockOut][
            params.assetIn
        ] += actualSpent;

        _updateDividendBaselineOnPurchase(
            params.meToken,
            params.stockOut,
            prevBal,
            stockReceived,
            currentMult
        );

        emit StockConverted(
            params.meToken,
            params.assetIn,
            params.stockOut,
            params.adapter,
            actualSpent,
            stockReceived,
            currentMult
        );
    }

    function _validateAndDebitConversion(
        ConversionParams calldata params,
        uint256 effectiveAmountIn
    ) private returns (bool isKeeper, uint256 effectiveMinOut) {
        address owner = s.meTokens[params.meToken].owner;
        require(owner != address(0), "!meToken");
        require(
            params.assetIn != address(0) &&
                params.assetIn ==
                s.hubs[s.meTokens[params.meToken].hubId].asset,
            "!hubAsset"
        );

        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        address basisAsset = ss.costBasisAssets[params.meToken][
            params.stockOut
        ];
        require(
            basisAsset == address(0) || params.assetIn == basisAsset,
            "!costBasisAsset"
        );
        address sender = LibMeta.msgSender();
        LibStockStorage.MeTokenStockConfig storage cfg = ss.meTokenConfigs[
            params.meToken
        ];

        if (sender != owner) {
            require(ss.authorizedKeepers[sender], "!owner or keeper");
            require(cfg.allowKeeperExecution, "keeper execution disabled");
            require(
                cfg.mode != StockStrategyMode.HYBRID_INDEX,
                "use StockIndexFacet"
            );
            isKeeper = true;
        }

        require(cfg.enabled, "strategy disabled");
        require(
            ss.approvedStocks[params.stockOut].active,
            "stock not approved"
        );
        require(
            cfg.basketWeightsBps[params.stockOut] > 0,
            "stock not in basket"
        );
        require(ss.approvedAdapters[params.adapter], "adapter not approved");
        require(effectiveAmountIn > 0, "amount == 0");
        require(params.minStockOut > 0, "minStockOut == 0");
        require(block.timestamp <= params.deadline, "deadline expired");

        effectiveMinOut = params.minStockOut;
        if (isKeeper) {
            uint256 oracleMinOut = _computeOracleMinOut(
                params.assetIn,
                effectiveAmountIn,
                params.stockOut,
                cfg.maxSlippageBps
            );
            require(
                params.minStockOut >= oracleMinOut,
                "minStockOut < oracle floor"
            );
            effectiveMinOut = params.minStockOut;
        }

        uint256 available = ss.pendingFees[params.meToken][params.assetIn];
        require(effectiveAmountIn <= available, "insufficient pending fees");
        ss.pendingFees[params.meToken][params.assetIn] =
            available -
            effectiveAmountIn;
    }

    function _computeOracleMinOut(
        address assetIn,
        uint256 amountIn,
        address stockOut,
        uint16 maxSlippageBps
    ) private view returns (uint256 oracleMinOut) {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        StockAssetConfig memory stockCfg = ss.approvedStocks[stockOut];
        StableAssetConfig memory stableCfg = ss.approvedStables[assetIn];

        require(stableCfg.active, "stable not approved for keeper");
        require(stockCfg.priceFeed != address(0), "stock priceFeed not set");

        uint256 stockPriceWad = _readPriceWad(stockCfg.priceFeed);
        uint256 stablePriceWad = stableCfg.priceFeed != address(0)
            ? _readPriceWad(stableCfg.priceFeed)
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

    function _readPriceWad(address feed) private view returns (uint256) {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
        _checkSequencerUptime(ss);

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

    function _checkSequencerUptime(LibStockStorage.StockStorage storage ss)
        private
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

    function _updateDividendBaselineOnPurchase(
        address meToken,
        address stockOut,
        uint256 prevBal,
        uint256 stockReceived,
        uint256 currentMult
    ) private {
        LibStockStorage.StockStorage storage ss = LibStockStorage
            .stockStorage();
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

    function _swapViaAdapter(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        address adapter,
        uint256 minAmountOut,
        uint256 deadline,
        address recipient,
        bytes calldata swapData
    ) private returns (uint256 amountReceived, uint256 actualSpent) {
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

    function _pullTokens(
        address token,
        address from,
        uint256 amount
    ) private returns (uint256 received) {
        uint256 balBefore = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(from, address(this), amount);
        received = IERC20(token).balanceOf(address(this)) - balBefore;
    }

    function _resolveRecipient(address meToken, address recipient)
        private
        view
        returns (address)
    {
        if (recipient != address(0)) return recipient;
        address beneficiary = LibStockStorage
            .stockStorage()
            .meTokenConfigs[meToken]
            .beneficiary;
        return
            beneficiary != address(0) ? beneficiary : s.meTokens[meToken].owner;
    }

    function _readMultiplier(address stock) private view returns (uint256) {
        try IB20Asset(stock).multiplier() returns (uint256 mult) {
            return mult > 0 ? mult : LibStockStorage.WAD;
        } catch {
            return LibStockStorage.WAD;
        }
    }
}
