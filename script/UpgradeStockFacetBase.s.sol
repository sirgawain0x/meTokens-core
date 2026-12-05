// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IDiamondCutFacet} from "../contracts/interfaces/IDiamondCutFacet.sol";
import {IDiamondLoupeFacet} from "../contracts/interfaces/IDiamondLoupeFacet.sol";
import {StockFacet} from "../contracts/facets/StockFacet.sol";
import {IStockFacet} from "../contracts/interfaces/IStockFacet.sol";
import {FoundryFacet} from "../contracts/facets/FoundryFacet.sol";
import {IFoundryFacet} from "../contracts/interfaces/IFoundryFacet.sol";
import {LibStockStorage} from "../contracts/libs/LibStockStorage.sol";
import {UniswapV3StockSwapAdapter} from "../contracts/adapters/UniswapV3StockSwapAdapter.sol";

interface VmScript {
    function startBroadcast() external;
    function startBroadcast(address signer) external;
    function stopBroadcast() external;
    function envOr(string calldata name, uint256 defaultValue)
        external
        view
        returns (uint256);
}

/// @title Atomic DiamondCut Initializer for StockFacet
/// @notice Executed via delegatecall inside `diamondCut(cuts, init, data)` so
///         the facet cut and initial Base configuration land atomically in a single tx.
contract StockFacetInit {
    struct InitArgs {
        address stockController;
        address sequencerUptimeFeed;
        uint256 sequencerGracePeriod;
        address stableAsset;
        uint8 stableDecimals;
        address stockAsset;
        uint8 stockDecimals;
        address stockPriceFeed;
        address swapAdapter;
        uint16 maxFeeToStockBps;
    }

    function init(InitArgs calldata args) external {
        require(args.stockController != address(0), "!stockController");
        require(args.maxFeeToStockBps <= LibStockStorage.BPS_DENOMINATOR, "maxFeeToStockBps > 100%");
        require(args.stableAsset != address(0) && args.stockAsset != address(0), "address(0)");
        require(args.swapAdapter != address(0), "address(0)");

        LibStockStorage.StockStorage storage ss = LibStockStorage.stockStorage();
        ss.stockController = args.stockController;
        ss.sequencerUptimeFeed = args.sequencerUptimeFeed;
        ss.sequencerGracePeriod = args.sequencerGracePeriod;
        ss.approvedStables[args.stableAsset] = IStockFacet.StableAssetConfig({
            active: true,
            decimals: args.stableDecimals,
            priceFeed: address(0)
        });
        ss.approvedStocks[args.stockAsset] = IStockFacet.StockAssetConfig({
            active: true,
            decimals: args.stockDecimals,
            priceFeed: args.stockPriceFeed
        });
        ss.approvedAdapters[args.swapAdapter] = true;
        ss.maxFeeToStockBps = args.maxFeeToStockBps;
    }
}

/// @title Base Mainnet StockFacet + FoundryFacet DiamondCut Upgrade & Rehearsal Script
/// @notice Executes the diamondCut + initial configuration atomically via `StockFacetInit`,
///         and also exposes a recovery-only `configureExistingUpgrade` entrypoint in case
///         post-cut configuration ever needs to be re-applied against already-installed facets.
///
/// Rehearsal (dry-run, NO broadcast):
///   forge script script/UpgradeStockFacetBase.s.sol:UpgradeStockFacetBase \
///     --fork-url https://mainnet.base.org --hardfork base:Denim \
///     --sender 0x1Fde40a4046Eda0cA0539Dd6c77ABF8933B94260 -vv
contract UpgradeStockFacetBase {
    VmScript internal constant vm =
        VmScript(address(uint160(uint256(keccak256("hevm cheat code")))));

    // Live Base Mainnet (chainId 8453) addresses
    address public constant DIAMOND = 0xba5502db2aC2cBff189965e991C07109B14eB3f5;
    address public constant DIAMOND_CONTROLLER = 0x1Fde40a4046Eda0cA0539Dd6c77ABF8933B94260;
    address public constant TREASURY_SAFE = 0xf46F1BA19A9280F752a451d0973b047D81c63D70;
    address public constant LEGACY_FOUNDRY_FACET = 0xA360aeb1C0915E1ebb5F83c533d94ae2EB827Ea8;
    address public constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address public constant BASE_SWAP_ROUTER02 = 0x2626664c2603336E57B271c5C0b26F421741e481;
    address public constant BASE_SEQUENCER_FEED = 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;
    address public constant BASE_GOOGLC = 0xb2000000000000000000002D0BA3164cc74f58B7;
    address public constant BASE_GOOGLC_FEED = 0x5bF49E0ffA937CE2FfF033c739aD7C634c4D34F2;

    struct UpgradeArtifacts {
        address stockFacet;
        address foundryFacet;
        address swapAdapter;
        address initContract;
    }

    function stockFacetSelectors() public pure returns (bytes4[] memory s) {
        s = new bytes4[](29);
        s[0] = IStockFacet.setStockController.selector;
        s[1] = IStockFacet.setStockPaused.selector;
        s[2] = IStockFacet.setMaxFeeToStockBps.selector;
        s[3] = IStockFacet.setMaxOracleStaleness.selector;
        s[4] = IStockFacet.setSequencerUptimeFeed.selector;
        s[5] = IStockFacet.setStockAsset.selector;
        s[6] = IStockFacet.setStableAsset.selector;
        s[7] = IStockFacet.setSwapAdapter.selector;
        s[8] = IStockFacet.setStockKeeper.selector;
        s[9] = IStockFacet.configureStockStrategy.selector;
        s[10] = IStockFacet.disableStockStrategy.selector;
        s[11] = IStockFacet.fundStockVault.selector;
        s[12] = IStockFacet.executeStockConversion.selector;
        s[13] = IStockFacet.fundAndConvertStock.selector;
        s[14] = IStockFacet.withdrawStock.selector;
        s[15] = IStockFacet.liquidateStock.selector;
        s[16] = IStockFacet.withdrawPendingStockFees.selector;
        s[17] = IStockFacet.getStockController.selector;
        s[18] = IStockFacet.isStockPaused.selector;
        s[19] = IStockFacet.getMaxFeeToStockBps.selector;
        s[20] = IStockFacet.getMaxOracleStaleness.selector;
        s[21] = IStockFacet.getSequencerUptimeFeed.selector;
        s[22] = IStockFacet.getStockAssetConfig.selector;
        s[23] = IStockFacet.getStableAssetConfig.selector;
        s[24] = IStockFacet.isSwapAdapterApproved.selector;
        s[25] = IStockFacet.isStockKeeperAuthorized.selector;
        s[26] = IStockFacet.getMeTokenStockConfig.selector;
        s[27] = IStockFacet.getPendingStockFees.selector;
        s[28] = IStockFacet.getCreatorStockPosition.selector;
    }

    function foundryFacetSelectors() public pure returns (bytes4[] memory s) {
        s = new bytes4[](6);
        s[0] = IFoundryFacet.mint.selector;
        s[1] = IFoundryFacet.mintWithPermit.selector;
        s[2] = IFoundryFacet.burn.selector;
        s[3] = IFoundryFacet.donate.selector;
        s[4] = IFoundryFacet.calculateMeTokensMinted.selector;
        s[5] = IFoundryFacet.calculateAssetsReturned.selector;
    }

    function buildCuts(address stockImpl, address foundryImpl)
        public
        pure
        returns (IDiamondCutFacet.FacetCut[] memory cuts)
    {
        cuts = new IDiamondCutFacet.FacetCut[](2);
        cuts[0] = IDiamondCutFacet.FacetCut({
            facetAddress: stockImpl,
            action: IDiamondCutFacet.FacetCutAction.Add,
            functionSelectors: stockFacetSelectors()
        });
        cuts[1] = IDiamondCutFacet.FacetCut({
            facetAddress: foundryImpl,
            action: IDiamondCutFacet.FacetCutAction.Replace,
            functionSelectors: foundryFacetSelectors()
        });
    }

    /// @notice Verifies the direct RPC DiamondLoupe pre-cut baseline on Base Mainnet.
    function assertPreCutBaseline() public view {
        IDiamondLoupeFacet loupe = IDiamondLoupeFacet(DIAMOND);
        IDiamondLoupeFacet.Facet[] memory preFacets = loupe.facets();
        require(preFacets.length == 8, "expected 8 pre-cut facets");
        require(
            loupe.facetAddress(IFoundryFacet.mint.selector) ==
                LEGACY_FOUNDRY_FACET,
            "unexpected pre-cut FoundryFacet"
        );
        require(
            loupe.facetAddress(IStockFacet.configureStockStrategy.selector) ==
                address(0),
            "StockFacet already present"
        );
    }

    /// @notice Verifies post-cut DiamondLoupe state (9 facets, StockFacet added, FoundryFacet replaced).
    function assertPostCutState(UpgradeArtifacts memory deployed) public view {
        IDiamondLoupeFacet loupe = IDiamondLoupeFacet(DIAMOND);
        IDiamondLoupeFacet.Facet[] memory postFacets = loupe.facets();
        require(postFacets.length == 9, "expected 9 post-cut facets");
        require(
            loupe.facetAddress(IFoundryFacet.mint.selector) ==
                deployed.foundryFacet,
            "FoundryFacet not replaced"
        );
        require(
            loupe.facetAddress(IFoundryFacet.mintWithPermit.selector) ==
                deployed.foundryFacet,
            "mintWithPermit not replaced"
        );
        require(
            loupe.facetAddress(IStockFacet.configureStockStrategy.selector) ==
                deployed.stockFacet,
            "StockFacet not added"
        );
        require(
            loupe.facetAddress(IStockFacet.executeStockConversion.selector) ==
                deployed.stockFacet,
            "executeStockConversion not added"
        );
        require(
            loupe.facetAddress(IStockFacet.withdrawStock.selector) ==
                deployed.stockFacet,
            "withdrawStock not added"
        );
    }

    /// @notice Executes the full deployment, atomic diamondCut + StockFacetInit, and Loupe verification.
    ///         Caller must already be broadcasting or pranking as `DIAMOND_CONTROLLER`.
    function executeUpgrade(uint16 maxFeeToStockBps)
        public
        returns (UpgradeArtifacts memory deployed)
    {
        assertPreCutBaseline();

        StockFacet stockImpl = new StockFacet();
        FoundryFacet foundryImpl = new FoundryFacet();
        UniswapV3StockSwapAdapter v3Adapter = new UniswapV3StockSwapAdapter(
            BASE_SWAP_ROUTER02
        );
        StockFacetInit initContract = new StockFacetInit();

        deployed = UpgradeArtifacts({
            stockFacet: address(stockImpl),
            foundryFacet: address(foundryImpl),
            swapAdapter: address(v3Adapter),
            initContract: address(initContract)
        });

        bytes memory initData = abi.encodeWithSelector(
            StockFacetInit.init.selector,
            StockFacetInit.InitArgs({
                stockController: TREASURY_SAFE,
                sequencerUptimeFeed: BASE_SEQUENCER_FEED,
                sequencerGracePeriod: 1 hours,
                stableAsset: BASE_USDC,
                stableDecimals: 6,
                stockAsset: BASE_GOOGLC,
                stockDecimals: 8,
                stockPriceFeed: BASE_GOOGLC_FEED,
                swapAdapter: deployed.swapAdapter,
                maxFeeToStockBps: maxFeeToStockBps
            })
        );

        // Atomic cut + initialization in a single transaction
        IDiamondCutFacet(DIAMOND).diamondCut(
            buildCuts(deployed.stockFacet, deployed.foundryFacet),
            deployed.initContract,
            initData
        );

        assertPostCutState(deployed);
    }

    /// @notice Configuration-only recovery path for `stockController` (`TREASURY_SAFE`)
    ///         if facets are already installed on DIAMOND. Verifies the expected installed
    ///         facet addresses via DiamondLoupe before applying StockFacet settings.
    ///         (`setMaxFeeToStockBps` is separately governed by `feesController`.)
    function configureExistingUpgrade(
        address expectedStockFacet,
        address expectedFoundryFacet,
        address swapAdapter
    ) public {
        assertPostCutState(
            UpgradeArtifacts({
                stockFacet: expectedStockFacet,
                foundryFacet: expectedFoundryFacet,
                swapAdapter: swapAdapter,
                initContract: address(0)
            })
        );

        IStockFacet stock = IStockFacet(DIAMOND);
        stock.setSequencerUptimeFeed(BASE_SEQUENCER_FEED, 1 hours);
        stock.setStableAsset(BASE_USDC, true, 6, address(0));
        stock.setStockAsset(BASE_GOOGLC, true, 8, BASE_GOOGLC_FEED);
        stock.setSwapAdapter(swapAdapter, true);
    }

    /// @notice Entrypoint for `forge script` dry-run rehearsal (do NOT pass --broadcast until ready).
    ///         Defaults to 0 bps fee diversion unless MAX_FEE_TO_STOCK_BPS is explicitly provided.
    function run() external returns (UpgradeArtifacts memory deployed) {
        uint256 cap = vm.envOr("MAX_FEE_TO_STOCK_BPS", uint256(0));
        require(cap <= LibStockStorage.BPS_DENOMINATOR, "maxFeeToStockBps > 100%");
        vm.startBroadcast(DIAMOND_CONTROLLER);
        deployed = executeUpgrade(uint16(cap));
        vm.stopBroadcast();
    }
}
