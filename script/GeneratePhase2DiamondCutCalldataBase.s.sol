// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IDiamondCutFacet} from "../contracts/interfaces/IDiamondCutFacet.sol";
import {IDiamondLoupeFacet} from "../contracts/interfaces/IDiamondLoupeFacet.sol";
import {IStockFacet} from "../contracts/interfaces/IStockFacet.sol";
import {IStockDividendFacet} from "../contracts/interfaces/IStockDividendFacet.sol";
import {StockFacet} from "../contracts/facets/StockFacet.sol";
import {StockDividendFacet} from "../contracts/facets/StockDividendFacet.sol";
import {UpgradeStockFacetBase} from "./UpgradeStockFacetBase.s.sol";
import {DeployStockFacetPhase2Base} from "./DeployStockFacetPhase2Base.s.sol";

interface VmCalldataPhase2 {
    function envAddress(string calldata name) external view returns (address);

    function prank(address) external;
}

/// @title Phase 2 Step 2: Generate & Fork-Verify Governance `diamondCut` Calldata for Base Mainnet
/// @notice Builds the exact `IDiamondCutFacet.diamondCut(cuts, address(0), "")` calldata
///         for `DIAMOND_CONTROLLER` (0x1Fde40a4046Eda0cA0539Dd6c77ABF8933B94260) on Base Diamond
///         (0xba5502db2aC2cBff189965e991C07109B14eB3f5):
///         - Cut 0: Replace all 29 existing StockFacet selectors with the updated StockFacet
///         - Cut 1: Add all 8 new StockDividendFacet selectors (Phase 2 DIVIDEND_BUYBACK)
///
///         No init contract or FoundryFacet replacement is needed — Phase 1 storage is preserved.
///
/// Usage (after Step 1 deploy):
///   STOCK_FACET=0x... STOCK_DIVIDEND_FACET=0x... \
///   forge script script/GeneratePhase2DiamondCutCalldataBase.s.sol:GeneratePhase2DiamondCutCalldataBase \
///     --sig "runCalldata()" --fork-url https://mainnet.base.org --hardfork base:Denim -vv
///
/// Full 2-step dry-run rehearsal on live Base fork (no env vars required):
///   forge script script/GeneratePhase2DiamondCutCalldataBase.s.sol:GeneratePhase2DiamondCutCalldataBase \
///     --sig "runRehearsal()" --fork-url https://mainnet.base.org --hardfork base:Denim -vv
contract GeneratePhase2DiamondCutCalldataBase is UpgradeStockFacetBase {
    VmCalldataPhase2 internal constant vmData =
        VmCalldataPhase2(
            address(uint160(uint256(keccak256("hevm cheat code"))))
        );

    function stockDividendFacetSelectors()
        public
        pure
        returns (bytes4[] memory s)
    {
        s = new bytes4[](8);
        s[0] = IStockDividendFacet.setCorporateActionAttestor.selector;
        s[1] = IStockDividendFacet.attestCorporateAction.selector;
        s[2] = IStockDividendFacet.syncDividendPrincipalBaseline.selector;
        s[3] = IStockDividendFacet.harvestDividends.selector;
        s[4] = IStockDividendFacet.isCorporateActionAttestor.selector;
        s[5] = IStockDividendFacet.getStockCorporateAction.selector;
        s[6] = IStockDividendFacet.getDividendPosition.selector;
        s[7] = IStockDividendFacet.getCumulativeDividendDonations.selector;
    }

    function buildPhase2Cuts(address stockImpl, address dividendImpl)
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
            facetAddress: dividendImpl,
            action: IDiamondCutFacet.FacetCutAction.Add,
            functionSelectors: stockDividendFacetSelectors()
        });
    }

    function encodePhase2GovernanceCalldata(
        address stockFacet,
        address stockDividendFacet
    ) public pure returns (bytes memory diamondCutCalldata) {
        diamondCutCalldata = abi.encodeWithSelector(
            IDiamondCutFacet.diamondCut.selector,
            buildPhase2Cuts(stockFacet, stockDividendFacet),
            address(0),
            bytes("")
        );
    }

    function _codeHash(address account) internal view returns (bytes32 h) {
        assembly {
            h := extcodehash(account)
        }
    }

    function _assertExactPhase2Bytecodes(
        address stockFacet,
        address stockDividendFacet
    ) internal {
        require(
            _codeHash(stockFacet) == _codeHash(address(new StockFacet())),
            "STOCK_FACET bytecode mismatch"
        );
        require(
            _codeHash(stockDividendFacet) ==
                _codeHash(address(new StockDividendFacet())),
            "STOCK_DIVIDEND_FACET bytecode mismatch"
        );
    }

    function assertPhase2PreCutBaseline() public view {
        IDiamondLoupeFacet loupe = IDiamondLoupeFacet(DIAMOND);
        IDiamondLoupeFacet.Facet[] memory preFacets = loupe.facets();
        require(
            preFacets.length == 9,
            "expected 9 pre-cut facets (Phase 1 live)"
        );
        require(
            loupe.facetAddress(IStockFacet.configureStockStrategy.selector) !=
                address(0),
            "Phase 1 StockFacet missing"
        );
        require(
            loupe.facetAddress(IStockDividendFacet.harvestDividends.selector) ==
                address(0),
            "Phase 2 StockDividendFacet already installed"
        );
    }

    function assertPhase2PostCutState(
        address stockFacet,
        address stockDividendFacet,
        uint16 expectedMaxFeeBps
    ) public view {
        IDiamondLoupeFacet loupe = IDiamondLoupeFacet(DIAMOND);
        IDiamondLoupeFacet.Facet[] memory postFacets = loupe.facets();
        require(postFacets.length == 10, "expected 10 post-cut facets");

        bytes4[] memory stockSels = stockFacetSelectors();
        for (uint256 i = 0; i < stockSels.length; i++) {
            require(
                loupe.facetAddress(stockSels[i]) == stockFacet,
                "StockFacet selector mismatch"
            );
        }

        bytes4[] memory divSels = stockDividendFacetSelectors();
        for (uint256 i = 0; i < divSels.length; i++) {
            require(
                loupe.facetAddress(divSels[i]) == stockDividendFacet,
                "StockDividendFacet selector mismatch"
            );
        }

        // Verify Phase 1 storage state is 100% preserved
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
    }

    /// @notice Generates and fork-verifies exact governance `diamondCut` calldata (no broadcast).
    function runCalldata()
        external
        returns (
            address target,
            uint256 value,
            bytes memory diamondCutCalldata
        )
    {
        address stockFacet = vmData.envAddress("STOCK_FACET");
        address stockDividendFacet = vmData.envAddress("STOCK_DIVIDEND_FACET");

        _assertExactPhase2Bytecodes(stockFacet, stockDividendFacet);
        assertPhase2PreCutBaseline();

        uint16 prevMaxFeeBps = IStockFacet(DIAMOND).getMaxFeeToStockBps();
        diamondCutCalldata = encodePhase2GovernanceCalldata(
            stockFacet,
            stockDividendFacet
        );

        vmData.prank(DIAMOND_CONTROLLER);
        (bool ok, bytes memory ret) = DIAMOND.call(diamondCutCalldata);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }

        assertPhase2PostCutState(stockFacet, stockDividendFacet, prevMaxFeeBps);

        target = DIAMOND;
        value = 0;
    }

    /// @notice Full 2-step dry-run rehearsal on live Base Mainnet fork (no env vars required).
    function runRehearsal()
        external
        returns (
            address target,
            uint256 value,
            bytes memory diamondCutCalldata,
            DeployStockFacetPhase2Base.Phase2Artifacts memory deployed
        )
    {
        assertPhase2PreCutBaseline();
        uint16 prevMaxFeeBps = IStockFacet(DIAMOND).getMaxFeeToStockBps();

        deployed = DeployStockFacetPhase2Base.Phase2Artifacts({
            stockFacet: address(new StockFacet()),
            stockDividendFacet: address(new StockDividendFacet())
        });

        _assertExactPhase2Bytecodes(
            deployed.stockFacet,
            deployed.stockDividendFacet
        );

        diamondCutCalldata = encodePhase2GovernanceCalldata(
            deployed.stockFacet,
            deployed.stockDividendFacet
        );

        vmData.prank(DIAMOND_CONTROLLER);
        (bool ok, bytes memory ret) = DIAMOND.call(diamondCutCalldata);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }

        assertPhase2PostCutState(
            deployed.stockFacet,
            deployed.stockDividendFacet,
            prevMaxFeeBps
        );

        target = DIAMOND;
        value = 0;
    }
}
