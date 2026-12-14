// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IDiamondCutFacet} from "../contracts/interfaces/IDiamondCutFacet.sol";
import {IDiamondLoupeFacet} from "../contracts/interfaces/IDiamondLoupeFacet.sol";
import {IStockFacet} from "../contracts/interfaces/IStockFacet.sol";
import {IStockDividendFacet} from "../contracts/interfaces/IStockDividendFacet.sol";
import {IStockIndexFacet} from "../contracts/interfaces/IStockIndexFacet.sol";
import {StockFacet} from "../contracts/facets/StockFacet.sol";
import {StockIndexFacet} from "../contracts/facets/StockIndexFacet.sol";
import {UpgradeStockFacetBase} from "./UpgradeStockFacetBase.s.sol";
import {DeployStockIndexFacetBase} from "./DeployStockIndexFacetBase.s.sol";

interface VmCalldataPhase3 {
    function envAddress(string calldata name) external view returns (address);

    function envAddress(string calldata name, string calldata delim)
        external
        view
        returns (address[] memory);

    function envOr(string calldata name, bool defaultValue)
        external
        view
        returns (bool);

    function prank(address) external;
}

/// @title Phase 3 Step 2: Generate & Fork-Verify Governance `diamondCut` Calldata for Base Mainnet
/// @notice Builds the exact 2-cut `IDiamondCutFacet.diamondCut(cuts, address(0), "")` calldata
///         for `DIAMOND_CONTROLLER` (0x1Fde40a4046Eda0cA0539Dd6c77ABF8933B94260) on Base Diamond
///         (0xba5502db2aC2cBff189965e991C07109B14eB3f5):
///         - Cut 0: Replace 29 StockFacet selectors (gates legacy keeper path from HYBRID_INDEX)
///         - Cut 1: Add 6 StockIndexFacet selectors (10 -> 11 facets)
///
/// Usage (after Step 1 deploy):
///   STOCK_FACET=0x... STOCK_INDEX_FACET=0x... \
///   forge script script/GeneratePhase3DiamondCutCalldataBase.s.sol:GeneratePhase3DiamondCutCalldataBase \
///     --sig "runCalldata()" --fork-url https://mainnet.base.org --hardfork base:Denim -vv
///
/// Full dry-run rehearsal on live Base fork (no env vars required):
///   forge script script/GeneratePhase3DiamondCutCalldataBase.s.sol:GeneratePhase3DiamondCutCalldataBase \
///     --sig "runRehearsal()" --fork-url https://mainnet.base.org --hardfork base:Denim -vv
contract GeneratePhase3DiamondCutCalldataBase is UpgradeStockFacetBase {
    VmCalldataPhase3 internal constant vmData =
        VmCalldataPhase3(
            address(uint160(uint256(keccak256("hevm cheat code"))))
        );

    address public constant BASE_CRTVAI_METOKEN =
        0xecb695544A3d2A64d579b3828F3f60F6932f4846;

    function stockIndexFacetSelectors()
        public
        pure
        returns (bytes4[] memory s)
    {
        s = new bytes4[](6);
        s[0] = IStockIndexFacet.configureHybridIndex.selector;
        s[1] = IStockIndexFacet.rebalanceSellToStable.selector;
        s[2] = IStockIndexFacet.rebalanceBuyFromStable.selector;
        s[3] = IStockIndexFacet.getHybridIndexConfig.selector;
        s[4] = IStockIndexFacet.getHybridIndexSnapshot.selector;
        s[5] = IStockIndexFacet.syncTrackedStocks.selector;
    }

    function buildPhase3Cuts(address stockImpl, address indexImpl)
        public
        pure
        returns (IDiamondCutFacet.FacetCut[] memory cuts)
    {
        cuts = new IDiamondCutFacet.FacetCut[](2);
        cuts[0] = IDiamondCutFacet.FacetCut({
            facetAddress: stockImpl,
            action: IDiamondCutFacet.FacetCutAction.Replace,
            functionSelectors: stockFacetSelectors()
        });
        cuts[1] = IDiamondCutFacet.FacetCut({
            facetAddress: indexImpl,
            action: IDiamondCutFacet.FacetCutAction.Add,
            functionSelectors: stockIndexFacetSelectors()
        });
    }

    function encodeSyncTrackedStocksCalldata(
        address meToken,
        address[] memory stocks,
        bool markComplete
    ) public pure returns (bytes memory syncCalldata) {
        syncCalldata = abi.encodeWithSelector(
            IStockIndexFacet.syncTrackedStocks.selector,
            meToken,
            stocks,
            markComplete
        );
    }

    function encodePhase3GovernanceCalldata(
        address stockFacet,
        address stockIndexFacet
    ) public pure returns (bytes memory diamondCutCalldata) {
        diamondCutCalldata = abi.encodeWithSelector(
            IDiamondCutFacet.diamondCut.selector,
            buildPhase3Cuts(stockFacet, stockIndexFacet),
            address(0),
            bytes("")
        );
    }

    function _codeHash(address account) internal view returns (bytes32 h) {
        assembly {
            h := extcodehash(account)
        }
    }

    function _assertExactPhase3Bytecodes(
        address stockFacet,
        address stockIndexFacet
    ) internal {
        require(
            _codeHash(stockFacet) == _codeHash(address(new StockFacet())),
            "STOCK_FACET bytecode mismatch"
        );
        require(
            _codeHash(stockIndexFacet) ==
                _codeHash(address(new StockIndexFacet())),
            "STOCK_INDEX_FACET bytecode mismatch"
        );
    }

    function assertPhase3PreCutBaseline() public view {
        IDiamondLoupeFacet loupe = IDiamondLoupeFacet(DIAMOND);
        IDiamondLoupeFacet.Facet[] memory preFacets = loupe.facets();
        require(
            preFacets.length == 10,
            "expected 10 pre-cut facets (Phase 2 live)"
        );
        require(
            loupe.facetAddress(IStockFacet.configureStockStrategy.selector) !=
                address(0),
            "Phase 1 StockFacet missing"
        );
        require(
            loupe.facetAddress(IStockDividendFacet.harvestDividends.selector) !=
                address(0),
            "Phase 2 StockDividendFacet missing"
        );
        require(
            loupe.facetAddress(
                IStockIndexFacet.configureHybridIndex.selector
            ) == address(0),
            "Phase 3 StockIndexFacet already installed"
        );
    }

    function assertPhase3PostCutState(
        address stockFacet,
        address stockIndexFacet,
        uint16 expectedMaxFeeBps
    ) public view {
        IDiamondLoupeFacet loupe = IDiamondLoupeFacet(DIAMOND);
        IDiamondLoupeFacet.Facet[] memory postFacets = loupe.facets();
        require(postFacets.length == 11, "expected 11 post-cut facets");

        bytes4[] memory stockSels = stockFacetSelectors();
        for (uint256 i = 0; i < stockSels.length; i++) {
            require(
                loupe.facetAddress(stockSels[i]) == stockFacet,
                "StockFacet selector mismatch"
            );
        }

        bytes4[] memory indexSels = stockIndexFacetSelectors();
        for (uint256 i = 0; i < indexSels.length; i++) {
            require(
                loupe.facetAddress(indexSels[i]) == stockIndexFacet,
                "StockIndexFacet selector mismatch"
            );
        }

        // Verify Phase 1 & Phase 2 state preserved
        require(
            IStockFacet(DIAMOND).getStockController() == TREASURY_SAFE,
            "stockController changed"
        );
        require(
            IStockFacet(DIAMOND).getMaxFeeToStockBps() == expectedMaxFeeBps,
            "maxFeeToStockBps changed"
        );
        require(
            IStockFacet(DIAMOND).getStockAssetConfig(BASE_GOOGLC).active,
            "GOOGLc inactive"
        );
        require(
            IStockDividendFacet(DIAMOND)
                .getStockCorporateAction(BASE_GOOGLC)
                .splitFactorWad > 0,
            "GOOGLc corporate action missing"
        );
    }

    function runCalldata()
        external
        returns (
            address target,
            uint256 value,
            bytes memory diamondCutCalldata
        )
    {
        address stockFacet = vmData.envAddress("STOCK_FACET");
        address stockIndexFacet = vmData.envAddress("STOCK_INDEX_FACET");
        _assertExactPhase3Bytecodes(stockFacet, stockIndexFacet);
        assertPhase3PreCutBaseline();

        uint16 prevMaxFeeBps = IStockFacet(DIAMOND).getMaxFeeToStockBps();
        diamondCutCalldata = encodePhase3GovernanceCalldata(
            stockFacet,
            stockIndexFacet
        );

        vmData.prank(DIAMOND_CONTROLLER);
        (bool ok, bytes memory ret) = DIAMOND.call(diamondCutCalldata);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }

        assertPhase3PostCutState(stockFacet, stockIndexFacet, prevMaxFeeBps);
        target = DIAMOND;
        value = 0;
    }

    function runRehearsal()
        external
        returns (
            address target,
            uint256 value,
            bytes memory diamondCutCalldata,
            DeployStockIndexFacetBase.Phase3Artifacts memory deployed
        )
    {
        assertPhase3PreCutBaseline();
        uint16 prevMaxFeeBps = IStockFacet(DIAMOND).getMaxFeeToStockBps();

        deployed = DeployStockIndexFacetBase.Phase3Artifacts({
            stockFacet: address(new StockFacet()),
            stockIndexFacet: address(new StockIndexFacet())
        });
        _assertExactPhase3Bytecodes(
            deployed.stockFacet,
            deployed.stockIndexFacet
        );

        diamondCutCalldata = encodePhase3GovernanceCalldata(
            deployed.stockFacet,
            deployed.stockIndexFacet
        );

        vmData.prank(DIAMOND_CONTROLLER);
        (bool ok, bytes memory ret) = DIAMOND.call(diamondCutCalldata);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }

        assertPhase3PostCutState(
            deployed.stockFacet,
            deployed.stockIndexFacet,
            prevMaxFeeBps
        );

        // Rehearse legacy holdings registration (markComplete=false) then controller confirmation (markComplete=true)
        address[] memory legacyStocks = new address[](1);
        legacyStocks[0] = BASE_GOOGLC;
        bytes memory syncCalldata = encodeSyncTrackedStocksCalldata(
            BASE_CRTVAI_METOKEN,
            legacyStocks,
            false
        );
        vmData.prank(TREASURY_SAFE);
        (bool syncOk, bytes memory syncRet) = DIAMOND.call(syncCalldata);
        if (!syncOk) {
            assembly {
                revert(add(syncRet, 32), mload(syncRet))
            }
        }
        require(
            !IStockIndexFacet(DIAMOND)
                .getHybridIndexConfig(BASE_CRTVAI_METOKEN)
                .trackedStocksSynced,
            "partial sync must not mark complete"
        );

        bytes memory confirmCalldata = encodeSyncTrackedStocksCalldata(
            BASE_CRTVAI_METOKEN,
            new address[](0),
            true
        );
        vmData.prank(TREASURY_SAFE);
        (bool confirmOk, bytes memory confirmRet) = DIAMOND.call(
            confirmCalldata
        );
        if (!confirmOk) {
            assembly {
                revert(add(confirmRet, 32), mload(confirmRet))
            }
        }
        require(
            IStockIndexFacet(DIAMOND)
                .getHybridIndexConfig(BASE_CRTVAI_METOKEN)
                .trackedStocksSynced,
            "controller confirm must mark complete"
        );

        target = DIAMOND;
        value = 0;
    }

    /// @notice Generates & fork-verifies TREASURY_SAFE calldata to register legacy pre-Phase-3
    ///         holdings (comma-separated `LEGACY_STOCKS`) and optionally confirm backfill
    ///         completion (`MARK_COMPLETE=true`, defaults to `false` so partial batches never
    ///         unlock keeper execution prematurely).
    /// Usage:
    ///   METOKEN=0x... LEGACY_STOCKS=0x...,0x... MARK_COMPLETE=true \
    ///   forge script script/GeneratePhase3DiamondCutCalldataBase.s.sol:GeneratePhase3DiamondCutCalldataBase \
    ///     --sig "runLegacyBackfillCalldata()" --fork-url https://mainnet.base.org --hardfork base:Denim -vv
    function runLegacyBackfillCalldata()
        external
        returns (
            address target,
            uint256 value,
            bytes memory syncCalldata
        )
    {
        address meToken = vmData.envAddress("METOKEN");
        address[] memory stocks = vmData.envAddress("LEGACY_STOCKS", ",");
        bool markComplete = vmData.envOr("MARK_COMPLETE", false);
        require(meToken != address(0), "zero meToken");
        require(
            stocks.length > 0 || markComplete,
            "empty stocks without markComplete"
        );

        syncCalldata = encodeSyncTrackedStocksCalldata(
            meToken,
            stocks,
            markComplete
        );

        vmData.prank(TREASURY_SAFE);
        (bool ok, bytes memory ret) = DIAMOND.call(syncCalldata);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        target = DIAMOND;
        value = 0;
    }
}
