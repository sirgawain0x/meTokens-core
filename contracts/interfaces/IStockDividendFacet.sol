// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

/// @title meTokens Stock Dividend Facet Interface (Phase 2 — DIVIDEND_BUYBACK)
/// @notice Sibling ERC-2535 Diamond facet for verified B20 dividend harvesting
///         into locked MeToken backing.
interface IStockDividendFacet {
    struct StockCorporateAction {
        uint256 splitFactorWad;
        uint256 maxVerifiedMultiplier;
        uint64 verifiedAt;
    }

    struct DividendHarvestParams {
        address meToken;
        address stockIn;
        uint256 maxStockAmountIn;
        address adapter;
        uint256 minAssetOut;
        uint256 deadline;
        bytes swapData;
    }

    struct DividendPositionView {
        bool corporateActionVerified;
        bool baselineInitialized;
        uint256 splitFactorWad;
        uint256 maxVerifiedMultiplier;
        uint256 currentDividendMultiplier;
        uint256 principalDividendScaledBalance;
        uint256 harvestableDividendRaw;
        uint256 cumulativeDonated;
    }

    event CorporateActionAttestorUpdated(
        address indexed attestor,
        bool authorized
    );
    event CorporateActionAttested(
        address indexed stock,
        uint256 splitFactorWad,
        uint256 maxVerifiedMultiplier,
        address indexed attestor
    );
    event DividendPrincipalBaselineSynced(
        address indexed meToken,
        address indexed stock,
        uint256 rawBalance,
        uint256 principalDividendScaled
    );
    event DividendBuybackExecuted(
        address indexed meToken,
        address indexed stockIn,
        address indexed hubAsset,
        address adapter,
        uint256 stockHarvested,
        uint256 stableDonated,
        uint256 multiplierAtExecution,
        uint256 splitFactorWad
    );

    function setCorporateActionAttestor(address attestor, bool authorized)
        external;

    function attestCorporateAction(
        address stock,
        uint256 splitFactorWad,
        uint256 maxVerifiedMultiplier
    ) external;

    function syncDividendPrincipalBaseline(address meToken, address stock)
        external;

    function harvestDividends(DividendHarvestParams calldata params)
        external
        returns (uint256 assetDonated);

    function isCorporateActionAttestor(address attestor)
        external
        view
        returns (bool);

    function getStockCorporateAction(address stock)
        external
        view
        returns (StockCorporateAction memory);

    function getDividendPosition(address meToken, address stock)
        external
        view
        returns (DividendPositionView memory);

    function getCumulativeDividendDonations(address meToken, address asset)
        external
        view
        returns (uint256);
}
