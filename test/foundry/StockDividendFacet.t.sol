// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Diamond} from "../../contracts/Diamond.sol";
import {DiamondCutFacet} from "../../contracts/facets/DiamondCutFacet.sol";
import {IDiamondCutFacet} from "../../contracts/interfaces/IDiamondCutFacet.sol";
import {StockFacet} from "../../contracts/facets/StockFacet.sol";
import {StockDividendFacet} from "../../contracts/facets/StockDividendFacet.sol";
import {IStockFacet} from "../../contracts/interfaces/IStockFacet.sol";
import {IStockDividendFacet} from "../../contracts/interfaces/IStockDividendFacet.sol";
import {FoundryFacet} from "../../contracts/facets/FoundryFacet.sol";
import {MeTokenRegistryFacet} from "../../contracts/facets/MeTokenRegistryFacet.sol";
import {IMeTokenRegistryFacet} from "../../contracts/interfaces/IMeTokenRegistryFacet.sol";
import {SingleAssetVault} from "../../contracts/vaults/SingleAssetVault.sol";
import {MeToken} from "../../contracts/MeToken.sol";
import {LibAppStorage, AppStorage} from "../../contracts/libs/LibAppStorage.sol";
import {MockB20Asset} from "../../contracts/mocks/MockB20Asset.sol";
import {MockStockSwapAdapter} from "../../contracts/mocks/MockStockSwapAdapter.sol";
import {MockAggregatorV3} from "../../contracts/mocks/MockAggregatorV3.sol";
import {MockUSDC, TestDiamondInit, Vm} from "./StockFacet.t.sol";

contract TestMigrationSetter {
    function setMigration(address token, address migration) external {
        AppStorage storage s = LibAppStorage.diamondStorage();
        s.meTokens[token].migration = migration;
    }
}

contract StockDividendFacetTest {
    Vm internal constant vm =
        Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal controller = address(0xC011);
    address internal attestor = address(0xA77E);
    address internal creator = address(0xC8EA);
    address internal beneficiary = address(0xBE1E);
    address internal keeper = address(0x4EE9);
    address internal stranger = address(0x578A);

    Diamond internal diamond;
    IStockFacet internal stockFacet;
    IStockDividendFacet internal dividendFacet;
    IMeTokenRegistryFacet internal registryFacet;
    SingleAssetVault internal vault;
    MeToken internal meToken;
    MockUSDC internal usdc;
    MockB20Asset internal nvdac;
    MockStockSwapAdapter internal adapter;
    MockAggregatorV3 internal nvdaFeed;
    MockAggregatorV3 internal sequencerFeed;

    uint256 internal constant WAD = 1e18;

    function setUp() public {
        vm.warp(1_700_000_000);

        DiamondCutFacet cutFacet = new DiamondCutFacet();
        diamond = new Diamond(address(this), address(cutFacet));

        usdc = new MockUSDC();
        nvdac = new MockB20Asset("NVIDIA Tokenized Stock", "NVDAc", 8);
        vault = new SingleAssetVault(controller, address(diamond));
        meToken = new MeToken("Creator Token", "CRTV", address(diamond));

        // Add StockFacet, StockDividendFacet, FoundryFacet, MeTokenRegistryFacet
        StockFacet sfImpl = new StockFacet();
        StockDividendFacet sdfImpl = new StockDividendFacet();
        FoundryFacet ffImpl = new FoundryFacet();
        MeTokenRegistryFacet regImpl = new MeTokenRegistryFacet();
        TestDiamondInit initContract = new TestDiamondInit();

        IDiamondCutFacet.FacetCut[]
            memory cuts = new IDiamondCutFacet.FacetCut[](4);
        cuts[0] = IDiamondCutFacet.FacetCut({
            facetAddress: address(sfImpl),
            action: IDiamondCutFacet.FacetCutAction.Add,
            functionSelectors: _stockFacetSelectors()
        });
        cuts[1] = IDiamondCutFacet.FacetCut({
            facetAddress: address(sdfImpl),
            action: IDiamondCutFacet.FacetCutAction.Add,
            functionSelectors: _dividendFacetSelectors()
        });
        bytes4[] memory foundrySels = new bytes4[](2);
        foundrySels[0] = FoundryFacet.mint.selector;
        foundrySels[1] = FoundryFacet.donate.selector;
        cuts[2] = IDiamondCutFacet.FacetCut({
            facetAddress: address(ffImpl),
            action: IDiamondCutFacet.FacetCutAction.Add,
            functionSelectors: foundrySels
        });
        bytes4[] memory regSels = new bytes4[](1);
        regSels[0] = IMeTokenRegistryFacet.getMeTokenInfo.selector;
        cuts[3] = IDiamondCutFacet.FacetCut({
            facetAddress: address(regImpl),
            action: IDiamondCutFacet.FacetCutAction.Add,
            functionSelectors: regSels
        });

        bytes memory initData = abi.encodeWithSelector(
            TestDiamondInit.init.selector,
            controller,
            address(meToken),
            creator,
            address(usdc),
            address(vault)
        );
        IDiamondCutFacet(address(diamond)).diamondCut(
            cuts,
            address(initContract),
            initData
        );

        stockFacet = IStockFacet(address(diamond));
        dividendFacet = IStockDividendFacet(address(diamond));
        registryFacet = IMeTokenRegistryFacet(address(diamond));

        // Deploy mocks: NVDAc = $100 (8 decimals), sequencer up for 2 hours
        adapter = new MockStockSwapAdapter();
        nvdaFeed = new MockAggregatorV3(8, 100 * 1e8);
        sequencerFeed = new MockAggregatorV3(0, 0);
        sequencerFeed.setPrice(0, block.timestamp - 2 hours);

        // Configure StockFacet via controller
        vm.startPrank(controller);
        stockFacet.setMaxFeeToStockBps(2500);
        stockFacet.setSequencerUptimeFeed(address(sequencerFeed), 1 hours);
        stockFacet.setStableAsset(address(usdc), true, 6, address(0));
        stockFacet.setStockAsset(address(nvdac), true, 8, address(nvdaFeed));
        stockFacet.setSwapAdapter(address(adapter), true);
        stockFacet.setStockKeeper(keeper, true);
        dividendFacet.setCorporateActionAttestor(attestor, true);
        vm.stopPrank();

        // Liquidity for swap adapter: USDC <-> NVDAc at $100/share
        // Buy: 100 USDC (100e6) -> 1 NVDAc (1e8) => rate = 1e8 / 100e6 = 1e20 / 1e18 = 100 * 1e18
        adapter.setRate(address(usdc), address(nvdac), 1e18); // 1e6 -> 1e6 (0.01 NVDAc per 1 USDC)
        // Sell: 1 NVDAc (1e8) -> 100 USDC (100e6) => rate = 100e6 / 1e8 = 1e18
        adapter.setRate(address(nvdac), address(usdc), 1e18);

        nvdac.mint(address(adapter), 1000 * 1e8);
        usdc.mint(address(adapter), 100_000 * 1e6);
        usdc.mint(creator, 50_000 * 1e6);
    }

    function _configureStrategy(
        IStockFacet.StockStrategyMode mode,
        bool allowKeeper
    ) internal {
        address[] memory basket = new address[](1);
        basket[0] = address(nvdac);
        uint16[] memory weights = new uint16[](1);
        weights[0] = 10_000;

        vm.prank(creator);
        stockFacet.configureStockStrategy(
            address(meToken),
            mode,
            2000,
            500, // 5% max slippage
            allowKeeper,
            beneficiary,
            basket,
            weights
        );
    }

    function _fundAndBuyNVDA(uint256 usdcAmount) internal returns (uint256) {
        vm.startPrank(creator);
        usdc.approve(address(diamond), usdcAmount);
        uint256 stockOut = stockFacet.fundAndConvertStock(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: usdcAmount,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 1,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        vm.stopPrank();
        return stockOut;
    }

    // =========================================================================
    // 1. Corporate-Action Attestor Role & Access Control
    // =========================================================================

    function test_AttestorDelegationAndRevocation() public {
        require(
            dividendFacet.isCorporateActionAttestor(attestor),
            "attestor should be active"
        );

        // Delegated attestor can attest
        vm.prank(attestor);
        dividendFacet.attestCorporateAction(address(nvdac), WAD, WAD);
        IStockDividendFacet.StockCorporateAction memory ca = dividendFacet
            .getStockCorporateAction(address(nvdac));
        require(ca.splitFactorWad == WAD, "splitFactor mismatch");
        require(ca.maxVerifiedMultiplier == WAD, "maxMult mismatch");

        // Stranger cannot attest
        vm.prank(stranger);
        vm.expectRevert("!attestor");
        dividendFacet.attestCorporateAction(address(nvdac), WAD, WAD);

        // Revoke attestor
        vm.prank(controller);
        dividendFacet.setCorporateActionAttestor(attestor, false);
        require(
            !dividendFacet.isCorporateActionAttestor(attestor),
            "should be revoked"
        );

        vm.prank(attestor);
        vm.expectRevert("!attestor");
        dividendFacet.attestCorporateAction(address(nvdac), WAD, WAD);

        // stockController can still attest directly
        vm.prank(controller);
        dividendFacet.attestCorporateAction(address(nvdac), WAD, 1.05e18);
    }

    // =========================================================================
    // 2. Pure Dividend Buyback -> Locked Backing Donation
    // =========================================================================

    function test_PureDividendHarvestDonatesToLockedBackingAndPreservesPrincipal()
        public
    {
        // Attest initial state (1x split, 1.0x multiplier) BEFORE purchase so baseline auto-initializes
        vm.prank(attestor);
        dividendFacet.attestCorporateAction(address(nvdac), WAD, WAD);

        _configureStrategy(
            IStockFacet.StockStrategyMode.DIVIDEND_BUYBACK,
            true
        );

        // Buy 100 NVDAc ($10,000 USDC)
        uint256 bought = _fundAndBuyNVDA(10_000 * 1e6);
        require(bought == 100 * 1e8, "expected 100 NVDAc");

        IStockDividendFacet.DividendPositionView
            memory posBefore = dividendFacet.getDividendPosition(
                address(meToken),
                address(nvdac)
            );
        require(posBefore.corporateActionVerified, "should be verified");
        require(
            posBefore.baselineInitialized,
            "baseline should be initialized"
        );
        require(posBefore.harvestableDividendRaw == 0, "no dividend yet");

        // Simulate 2% reinvested cash dividend (multiplier 1.00 -> 1.02, no split)
        nvdac.setMultiplier(1.02e18);
        vm.prank(attestor);
        dividendFacet.attestCorporateAction(address(nvdac), WAD, 1.02e18);

        IStockDividendFacet.DividendPositionView memory posDiv = dividendFacet
            .getDividendPosition(address(meToken), address(nvdac));
        // Expected harvestable: (100e8 * 1.02 - 100e8) / 1.02 = 1.96078431 NVDAc
        require(
            posDiv.harvestableDividendRaw == 196_078_431,
            "unexpected harvestableRaw"
        );

        uint256 lockedBefore = registryFacet
            .getMeTokenInfo(address(meToken))
            .balanceLocked;
        uint256 vaultBalBefore = usdc.balanceOf(address(vault));

        // Keeper harvests full dividend -> donated into locked backing
        // Oracle price of 1.96078431 NVDAc at $100 = $196.078431 USDC; 5% slippage floor = ~186.27 USDC
        vm.prank(keeper);
        uint256 donated = dividendFacet.harvestDividends(
            IStockDividendFacet.DividendHarvestParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                maxStockAmountIn: type(uint256).max,
                adapter: address(adapter),
                minAssetOut: 190 * 1e6,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );

        require(donated == 196_078_431, "expected 196.078431 USDC donated");
        uint256 lockedAfter = registryFacet
            .getMeTokenInfo(address(meToken))
            .balanceLocked;
        require(
            lockedAfter == lockedBefore + donated,
            "balanceLocked not increased"
        );
        require(
            usdc.balanceOf(address(vault)) == vaultBalBefore + donated,
            "vault USDC balance mismatch"
        );
        require(
            dividendFacet.getCumulativeDividendDonations(
                address(meToken),
                address(usdc)
            ) == donated,
            "cumulative donations mismatch"
        );

        // Principal and costBasis must remain intact; harvestable must now be 0
        IStockFacet.StockPositionView memory stockPos = stockFacet
            .getCreatorStockPosition(address(meToken), address(nvdac));
        require(
            stockPos.costBasis == 10_000 * 1e6,
            "costBasis should stay intact"
        );
        require(
            stockPos.rawBalance == 100 * 1e8 - 196_078_431,
            "rawBalance mismatch"
        );

        IStockDividendFacet.DividendPositionView memory posAfter = dividendFacet
            .getDividendPosition(address(meToken), address(nvdac));
        require(
            posAfter.harvestableDividendRaw == 0,
            "should not be double-harvestable"
        );

        // Attempting a second harvest reverts
        vm.prank(keeper);
        vm.expectRevert("no harvestable dividend");
        dividendFacet.harvestDividends(
            IStockDividendFacet.DividendHarvestParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                maxStockAmountIn: type(uint256).max,
                adapter: address(adapter),
                minAssetOut: 1,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
    }

    // =========================================================================
    // 3. Stock Split Protection (Zero Principal Loss!)
    // =========================================================================

    function test_StockSplitOnlyYieldsZeroHarvestableAndUnattestedSplitReverts()
        public
    {
        vm.prank(attestor);
        dividendFacet.attestCorporateAction(address(nvdac), WAD, WAD);
        _configureStrategy(
            IStockFacet.StockStrategyMode.DIVIDEND_BUYBACK,
            true
        );
        _fundAndBuyNVDA(10_000 * 1e6);

        // 2-for-1 stock split occurs on-chain BEFORE attestor updates splitFactor
        nvdac.setMultiplier(2e18);

        // Race-condition protection: harvest MUST revert because multiplier > maxVerifiedMultiplier
        vm.prank(keeper);
        vm.expectRevert("multiplier exceeds verified ceiling");
        dividendFacet.harvestDividends(
            IStockDividendFacet.DividendHarvestParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                maxStockAmountIn: type(uint256).max,
                adapter: address(adapter),
                minAssetOut: 1,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );

        // Attestor records the 2:1 split (splitFactor = 2e18, maxVerifiedMultiplier = 2e18)
        vm.prank(attestor);
        dividendFacet.attestCorporateAction(address(nvdac), 2e18, 2e18);

        IStockDividendFacet.DividendPositionView memory pos = dividendFacet
            .getDividendPosition(address(meToken), address(nvdac));
        require(
            pos.corporateActionVerified,
            "should be verified after split attestation"
        );
        require(
            pos.harvestableDividendRaw == 0,
            "2:1 split alone must have 0 harvestable dividend"
        );

        // Now add a 2% dividend ON TOP of the 2:1 split (multiplier = 2.04e18, splitFactor = 2e18)
        nvdac.setMultiplier(2.04e18);
        vm.prank(attestor);
        dividendFacet.attestCorporateAction(address(nvdac), 2e18, 2.04e18);

        IStockDividendFacet.DividendPositionView
            memory posCombined = dividendFacet.getDividendPosition(
                address(meToken),
                address(nvdac)
            );
        // Only the 2% dividend (not the 2x split!) is harvestable
        require(
            posCombined.harvestableDividendRaw == 196_078_431,
            "combined split+dividend should only harvest 2% dividend"
        );
    }

    // =========================================================================
    // 4. Phase 1 Existing Position -> Explicit Baseline Sync Requirement
    // =========================================================================

    function test_ExistingPhase1PositionRequiresBaselineSyncBeforeHarvest()
        public
    {
        // Buy in Phase 1 BEFORE corporate action is ever attested (simulates live Phase 1 position)
        _configureStrategy(
            IStockFacet.StockStrategyMode.RETIREMENT_VAULT,
            true
        );
        _fundAndBuyNVDA(10_000 * 1e6);

        // Switch to Phase 2 and attest corporate action
        _configureStrategy(
            IStockFacet.StockStrategyMode.DIVIDEND_BUYBACK,
            true
        );
        nvdac.setMultiplier(1.05e18);
        vm.prank(attestor);
        dividendFacet.attestCorporateAction(address(nvdac), WAD, 1.05e18);

        // Even an add-on purchase while baseline == 0 MUST keep baseline == 0 (fails closed!)
        _fundAndBuyNVDA(1_000 * 1e6);

        IStockDividendFacet.DividendPositionView
            memory posUnsynced = dividendFacet.getDividendPosition(
                address(meToken),
                address(nvdac)
            );
        require(
            !posUnsynced.baselineInitialized,
            "baseline must remain uninitialized"
        );
        require(
            posUnsynced.harvestableDividendRaw == 0,
            "unsynced must report 0 harvestable"
        );

        vm.prank(creator);
        vm.expectRevert("principal baseline not initialized");
        dividendFacet.harvestDividends(
            IStockDividendFacet.DividendHarvestParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                maxStockAmountIn: type(uint256).max,
                adapter: address(adapter),
                minAssetOut: 1,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );

        // Creator explicitly syncs baseline at 1.05e18
        vm.prank(creator);
        dividendFacet.syncDividendPrincipalBaseline(
            address(meToken),
            address(nvdac)
        );

        // Future 2% dividend (1.05 -> 1.071) is now harvestable
        nvdac.setMultiplier(1.071e18);
        vm.prank(attestor);
        dividendFacet.attestCorporateAction(address(nvdac), WAD, 1.071e18);

        IStockDividendFacet.DividendPositionView memory posReady = dividendFacet
            .getDividendPosition(address(meToken), address(nvdac));
        require(posReady.baselineInitialized, "baseline should be synced");
        require(
            posReady.harvestableDividendRaw > 0,
            "future dividend should be harvestable"
        );
    }

    // =========================================================================
    // 5. Partial Harvest, Keeper Oracle Floor, Pause & Migration Guards
    // =========================================================================

    function test_PartialHarvestAndGuards() public {
        vm.prank(attestor);
        dividendFacet.attestCorporateAction(address(nvdac), WAD, WAD);
        _configureStrategy(
            IStockFacet.StockStrategyMode.DIVIDEND_BUYBACK,
            true
        );
        _fundAndBuyNVDA(10_000 * 1e6);

        nvdac.setMultiplier(1.02e18);
        vm.prank(attestor);
        dividendFacet.attestCorporateAction(address(nvdac), WAD, 1.02e18);

        // Keeper with minAssetOut below oracle floor reverts
        vm.prank(keeper);
        vm.expectRevert("minAssetOut < oracle floor");
        dividendFacet.harvestDividends(
            IStockDividendFacet.DividendHarvestParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                maxStockAmountIn: 100_000_000, // 1 NVDAc = $100, 5% slippage floor = $95
                adapter: address(adapter),
                minAssetOut: 90 * 1e6,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );

        // Partial harvest of 1.00 NVDAc by creator
        vm.prank(creator);
        uint256 firstDonated = dividendFacet.harvestDividends(
            IStockDividendFacet.DividendHarvestParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                maxStockAmountIn: 100_000_000,
                adapter: address(adapter),
                minAssetOut: 95 * 1e6,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        require(firstDonated == 100_000_000, "first partial harvest mismatch");

        // Remaining harvestable should be ~0.96078431 NVDAc
        IStockDividendFacet.DividendPositionView memory posMid = dividendFacet
            .getDividendPosition(address(meToken), address(nvdac));
        require(
            posMid.harvestableDividendRaw == 96_078_431,
            "remaining harvestable mismatch"
        );

        // Paused blocks harvest
        vm.prank(controller);
        stockFacet.setStockPaused(true);
        vm.prank(creator);
        vm.expectRevert("stock paused");
        dividendFacet.harvestDividends(
            IStockDividendFacet.DividendHarvestParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                maxStockAmountIn: type(uint256).max,
                adapter: address(adapter),
                minAssetOut: 1,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        vm.prank(controller);
        stockFacet.setStockPaused(false);

        // Migrating MeToken blocks harvest
        TestMigrationSetter migSetter = new TestMigrationSetter();
        IDiamondCutFacet.FacetCut[]
            memory emptyCuts = new IDiamondCutFacet.FacetCut[](0);
        vm.prank(controller);
        IDiamondCutFacet(address(diamond)).diamondCut(
            emptyCuts,
            address(migSetter),
            abi.encodeWithSelector(
                TestMigrationSetter.setMigration.selector,
                address(meToken),
                address(0x9999)
            )
        );
        vm.prank(creator);
        vm.expectRevert("meToken resubscribing");
        dividendFacet.harvestDividends(
            IStockDividendFacet.DividendHarvestParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                maxStockAmountIn: type(uint256).max,
                adapter: address(adapter),
                minAssetOut: 1,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
    }

    function _stockFacetSelectors() internal pure returns (bytes4[] memory s) {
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

    function _dividendFacetSelectors()
        internal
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
}
