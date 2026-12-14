// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {Diamond} from "../../contracts/Diamond.sol";
import {DiamondCutFacet} from "../../contracts/facets/DiamondCutFacet.sol";
import {IDiamondCutFacet} from "../../contracts/interfaces/IDiamondCutFacet.sol";
import {StockFacet} from "../../contracts/facets/StockFacet.sol";
import {StockDividendFacet} from "../../contracts/facets/StockDividendFacet.sol";
import {StockIndexFacet} from "../../contracts/facets/StockIndexFacet.sol";
import {IStockFacet} from "../../contracts/interfaces/IStockFacet.sol";
import {IStockDividendFacet} from "../../contracts/interfaces/IStockDividendFacet.sol";
import {IStockIndexFacet} from "../../contracts/interfaces/IStockIndexFacet.sol";
import {SingleAssetVault} from "../../contracts/vaults/SingleAssetVault.sol";
import {MeToken} from "../../contracts/MeToken.sol";
import {MockB20Asset} from "../../contracts/mocks/MockB20Asset.sol";
import {MockStockSwapAdapter} from "../../contracts/mocks/MockStockSwapAdapter.sol";
import {MockAggregatorV3} from "../../contracts/mocks/MockAggregatorV3.sol";
import {MockUSDC, TestDiamondInit, Vm} from "./StockFacet.t.sol";
import {RebalanceHybridIndexBase} from "../../script/RebalanceHybridIndexBase.s.sol";

contract StockIndexFacetTest {
    Vm internal constant vm =
        Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal controller = address(0xC011);
    address internal creator = address(0xC8EA);
    address internal beneficiary = address(0xBE1E);
    address internal keeper = address(0x4EE9);

    Diamond internal diamond;
    IStockFacet internal stockFacet;
    IStockIndexFacet internal indexFacet;
    SingleAssetVault internal vault;
    MeToken internal meToken;
    MockUSDC internal usdc;
    MockB20Asset internal nvdac;
    MockB20Asset internal aaplc;
    MockB20Asset internal tslac;
    MockStockSwapAdapter internal adapter;
    MockAggregatorV3 internal nvdaFeed;
    MockAggregatorV3 internal aaplFeed;
    MockAggregatorV3 internal tslaFeed;
    MockAggregatorV3 internal sequencerFeed;

    function setUp() public {
        vm.warp(1_700_000_000);

        DiamondCutFacet cutFacet = new DiamondCutFacet();
        diamond = new Diamond(address(this), address(cutFacet));

        usdc = new MockUSDC();
        nvdac = new MockB20Asset("NVIDIA Tokenized Stock", "NVDAc", 8);
        aaplc = new MockB20Asset("Apple Tokenized Stock", "AAPLc", 8);
        tslac = new MockB20Asset("Tesla Tokenized Stock", "TSLAc", 8);
        vault = new SingleAssetVault(controller, address(diamond));
        meToken = new MeToken("Creator Token", "CRTV", address(diamond));

        StockFacet sfImpl = new StockFacet();
        StockDividendFacet sdfImpl = new StockDividendFacet();
        StockIndexFacet sifImpl = new StockIndexFacet();
        TestDiamondInit initContract = new TestDiamondInit();

        IDiamondCutFacet.FacetCut[]
            memory cuts = new IDiamondCutFacet.FacetCut[](3);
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
        cuts[2] = IDiamondCutFacet.FacetCut({
            facetAddress: address(sifImpl),
            action: IDiamondCutFacet.FacetCutAction.Add,
            functionSelectors: _indexFacetSelectors()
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
        indexFacet = IStockIndexFacet(address(diamond));

        // NVDAc = $100, AAPLc = $200, TSLAc = $250
        nvdaFeed = new MockAggregatorV3(8, 100 * 1e8);
        aaplFeed = new MockAggregatorV3(8, 200 * 1e8);
        tslaFeed = new MockAggregatorV3(8, 250 * 1e8);
        sequencerFeed = new MockAggregatorV3(0, 0);
        sequencerFeed.setPrice(0, block.timestamp - 2 hours);
        adapter = new MockStockSwapAdapter();

        vm.startPrank(controller);
        stockFacet.setMaxFeeToStockBps(2500);
        stockFacet.setSequencerUptimeFeed(address(sequencerFeed), 1 hours);
        stockFacet.setStableAsset(address(usdc), true, 6, address(0));
        stockFacet.setStockAsset(address(nvdac), true, 8, address(nvdaFeed));
        stockFacet.setStockAsset(address(aaplc), true, 8, address(aaplFeed));
        stockFacet.setStockAsset(address(tslac), true, 8, address(tslaFeed));
        stockFacet.setSwapAdapter(address(adapter), true);
        stockFacet.setStockKeeper(keeper, true);
        vm.stopPrank();

        // Adapter rates matching oracle prices:
        // NVDAc ($100): 1e6 USDC -> 1e6 NVDAc (rate 1e18), reverse 1e18
        adapter.setRate(address(usdc), address(nvdac), 1e18);
        adapter.setRate(address(nvdac), address(usdc), 1e18);
        // AAPLc ($200): 1e6 USDC -> 5e5 AAPLc (rate 5e17), reverse 2e18
        adapter.setRate(address(usdc), address(aaplc), 5e17);
        adapter.setRate(address(aaplc), address(usdc), 2e18);
        // TSLAc ($250): 1e6 USDC -> 4e5 TSLAc (rate 4e17), reverse 25e17
        adapter.setRate(address(usdc), address(tslac), 4e17);
        adapter.setRate(address(tslac), address(usdc), 25e17);

        nvdac.mint(address(adapter), 10_000 * 1e8);
        aaplc.mint(address(adapter), 10_000 * 1e8);
        tslac.mint(address(adapter), 10_000 * 1e8);
        usdc.mint(address(adapter), 500_000 * 1e6);
        usdc.mint(creator, 100_000 * 1e6);
    }

    function _configureTwoStockIndex(
        uint16 targetStockBps,
        uint16 driftThresholdBps,
        uint32 cooldown
    ) internal {
        address[] memory stocks = new address[](2);
        stocks[0] = address(nvdac);
        stocks[1] = address(aaplc);
        uint16[] memory weights = new uint16[](2);
        weights[0] = 6000; // 60% NVDAc
        weights[1] = 4000; // 40% AAPLc

        vm.prank(creator);
        indexFacet.configureHybridIndex(
            IStockIndexFacet.HybridIndexConfigParams({
                meToken: address(meToken),
                feeToStockBps: 2000,
                maxSlippageBps: 500,
                targetStockBps: targetStockBps,
                driftThresholdBps: driftThresholdBps,
                rebalanceCooldown: cooldown,
                allowKeeperExecution: true,
                beneficiary: beneficiary,
                basketStocks: stocks,
                basketWeightsBps: weights
            })
        );
    }

    function _fundVault(uint256 usdcAmount) internal {
        vm.startPrank(creator);
        usdc.approve(address(diamond), usdcAmount);
        stockFacet.fundStockVault(address(meToken), address(usdc), usdcAmount);
        vm.stopPrank();
    }

    function test_ConfigureValidationRequiresTwoToFiveStocksAndValidBounds()
        public
    {
        address[] memory singleStock = new address[](1);
        singleStock[0] = address(nvdac);
        uint16[] memory singleWeight = new uint16[](1);
        singleWeight[0] = 10_000;

        vm.prank(creator);
        vm.expectRevert("index requires 2-5 stocks");
        indexFacet.configureHybridIndex(
            IStockIndexFacet.HybridIndexConfigParams({
                meToken: address(meToken),
                feeToStockBps: 2000,
                maxSlippageBps: 500,
                targetStockBps: 8000,
                driftThresholdBps: 500,
                rebalanceCooldown: 3600,
                allowKeeperExecution: true,
                beneficiary: beneficiary,
                basketStocks: singleStock,
                basketWeightsBps: singleWeight
            })
        );

        address[] memory twoStocks = new address[](2);
        twoStocks[0] = address(nvdac);
        twoStocks[1] = address(aaplc);
        uint16[] memory twoWeights = new uint16[](2);
        twoWeights[0] = 6000;
        twoWeights[1] = 4000;

        vm.prank(creator);
        vm.expectRevert("invalid targetStockBps");
        indexFacet.configureHybridIndex(
            IStockIndexFacet.HybridIndexConfigParams({
                meToken: address(meToken),
                feeToStockBps: 2000,
                maxSlippageBps: 500,
                targetStockBps: 0,
                driftThresholdBps: 500,
                rebalanceCooldown: 3600,
                allowKeeperExecution: true,
                beneficiary: beneficiary,
                basketStocks: twoStocks,
                basketWeightsBps: twoWeights
            })
        );
    }

    function test_KeeperBuyRebalanceCapsOvershootAndEnforcesCooldown() public {
        // 80% stocks (60% NVDAc = 48% of vault, 40% AAPLc = 32% of vault), 20% cash buffer
        _configureTwoStockIndex(8000, 500, 3600);
        _fundVault(10_000 * 1e6); // $10,000 USDC

        IStockIndexFacet.HybridIndexSnapshotView memory snapBefore = indexFacet
            .getHybridIndexSnapshot(address(meToken));
        require(
            snapBefore.totalVaultUsdWad == 10_000 * 1e18,
            "totalVaultUsd mismatch"
        );
        require(snapBefore.actualStockBps == 0, "actualStockBps should be 0");
        require(snapBefore.needsRebalance, "should need rebalance");

        // Keeper tries to spend $10,000 on NVDAc — contract caps strictly to $4,800 (48% target)
        vm.prank(keeper);
        uint256 nvdaOut = indexFacet.rebalanceBuyFromStable(
            IStockIndexFacet.RebalanceBuyParams({
                meToken: address(meToken),
                stockOut: address(nvdac),
                maxAssetAmountIn: 10_000 * 1e6,
                adapter: address(adapter),
                minStockOut: 46 * 1e8, // >= 95% of 48 NVDAc
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        require(nvdaOut == 48 * 1e8, "expected capped 48 NVDAc ($4800)");
        require(
            stockFacet.getPendingStockFees(address(meToken), address(usdc)) ==
                5_200 * 1e6,
            "remaining USDC should be $5200"
        );

        // Immediate second keeper call reverts due to cooldown
        vm.prank(keeper);
        vm.expectRevert("rebalance cooldown");
        indexFacet.rebalanceBuyFromStable(
            IStockIndexFacet.RebalanceBuyParams({
                meToken: address(meToken),
                stockOut: address(aaplc),
                maxAssetAmountIn: 5_000 * 1e6,
                adapter: address(adapter),
                minStockOut: 15 * 1e8,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );

        // Warp past cooldown & refresh feeds, then buy AAPLc (capped to $3,200 = 16 AAPLc)
        vm.warp(block.timestamp + 3601);
        nvdaFeed.setPrice(100 * 1e8, block.timestamp);
        aaplFeed.setPrice(200 * 1e8, block.timestamp);

        vm.prank(keeper);
        uint256 aaplOut = indexFacet.rebalanceBuyFromStable(
            IStockIndexFacet.RebalanceBuyParams({
                meToken: address(meToken),
                stockOut: address(aaplc),
                maxAssetAmountIn: 5_000 * 1e6,
                adapter: address(adapter),
                minStockOut: 155 * 1e7, // >= 95% of 16 AAPLc
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        require(aaplOut == 16 * 1e8, "expected capped 16 AAPLc ($3200)");
        require(
            stockFacet.getPendingStockFees(address(meToken), address(usdc)) ==
                2_000 * 1e6,
            "20% cash buffer ($2000) should be preserved"
        );

        IStockIndexFacet.HybridIndexSnapshotView
            memory snapBalanced = indexFacet.getHybridIndexSnapshot(
                address(meToken)
            );
        require(
            snapBalanced.actualStockBps == 8000,
            "actualStockBps should be 8000"
        );
        require(
            !snapBalanced.needsRebalance,
            "balanced index should not need rebalance"
        );
    }

    function test_KeeperSellRebalanceTrimsOverweightAndAllowsRemovedStockExit()
        public
    {
        _configureTwoStockIndex(8000, 500, 60);
        _fundVault(10_000 * 1e6);

        // Creator buys initial $4800 NVDAc (48 shares) + $3200 AAPLc (16 shares)
        vm.startPrank(creator);
        indexFacet.rebalanceBuyFromStable(
            IStockIndexFacet.RebalanceBuyParams({
                meToken: address(meToken),
                stockOut: address(nvdac),
                maxAssetAmountIn: 4_800 * 1e6,
                adapter: address(adapter),
                minStockOut: 48 * 1e8,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        indexFacet.rebalanceBuyFromStable(
            IStockIndexFacet.RebalanceBuyParams({
                meToken: address(meToken),
                stockOut: address(aaplc),
                maxAssetAmountIn: 3_200 * 1e6,
                adapter: address(adapter),
                minStockOut: 16 * 1e8,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        vm.stopPrank();

        // NVDAc doubles from $100 -> $200!
        // Vault: NVDAc = $9,600, AAPLc = $3,200, USDC = $2,000 => Total = $14,800
        // NVDAc target (48% of $14,800) = $7,104 => excess = $2,496 (~12.48 NVDAc)
        vm.warp(block.timestamp + 120);
        nvdaFeed.setPrice(200 * 1e8, block.timestamp);
        aaplFeed.setPrice(200 * 1e8, block.timestamp);
        adapter.setRate(address(nvdac), address(usdc), 2e18); // $200/NVDAc

        // Keeper with minAssetOut below oracle floor reverts
        vm.prank(keeper);
        vm.expectRevert("minAssetOut < oracle floor");
        indexFacet.rebalanceSellToStable(
            IStockIndexFacet.RebalanceSellParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                maxStockAmountIn: 48 * 1e8,
                adapter: address(adapter),
                minAssetOut: 100 * 1e6,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );

        // Keeper trims overweight NVDAc (capped strictly to $2,496 = 12.48 NVDAc)
        vm.prank(keeper);
        uint256 usdcReceived = indexFacet.rebalanceSellToStable(
            IStockIndexFacet.RebalanceSellParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                maxStockAmountIn: 48 * 1e8,
                adapter: address(adapter),
                minAssetOut: 2_400 * 1e6,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        require(usdcReceived == 2_496 * 1e6, "expected $2496 trimmed to USDC");

        // Now creator swaps basket to [AAPLc 50%, TSLAc 50%] (removing NVDAc!)
        address[] memory newStocks = new address[](2);
        newStocks[0] = address(aaplc);
        newStocks[1] = address(tslac);
        uint16[] memory newWeights = new uint16[](2);
        newWeights[0] = 5000;
        newWeights[1] = 5000;

        vm.prank(creator);
        indexFacet.configureHybridIndex(
            IStockIndexFacet.HybridIndexConfigParams({
                meToken: address(meToken),
                feeToStockBps: 2000,
                maxSlippageBps: 500,
                targetStockBps: 8000,
                driftThresholdBps: 500,
                rebalanceCooldown: 60,
                allowKeeperExecution: true,
                beneficiary: beneficiary,
                basketStocks: newStocks,
                basketWeightsBps: newWeights
            })
        );

        // Keeper can exit 100% of removed NVDAc into pendingFees[USDC]
        vm.warp(block.timestamp + 120);
        nvdaFeed.setPrice(200 * 1e8, block.timestamp);
        aaplFeed.setPrice(200 * 1e8, block.timestamp);
        tslaFeed.setPrice(250 * 1e8, block.timestamp);

        uint256 remainingNvda = stockFacet
            .getCreatorStockPosition(address(meToken), address(nvdac))
            .rawBalance;
        require(remainingNvda > 0, "should still hold NVDAc");

        vm.prank(keeper);
        uint256 exitUsdc = indexFacet.rebalanceSellToStable(
            IStockIndexFacet.RebalanceSellParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                maxStockAmountIn: remainingNvda,
                adapter: address(adapter),
                minAssetOut: 6_800 * 1e6,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        require(exitUsdc > 0, "exitUsdc == 0");
        require(
            stockFacet
                .getCreatorStockPosition(address(meToken), address(nvdac))
                .rawBalance == 0,
            "removed NVDAc should be fully exited"
        );
    }

    function test_LegacyKeeperPathBlockedAndCashReserveEnforced() public {
        // Legacy configureStockStrategy must reject HYBRID_INDEX
        address[] memory stocks = new address[](2);
        stocks[0] = address(nvdac);
        stocks[1] = address(aaplc);
        uint16[] memory weights = new uint16[](2);
        weights[0] = 6000;
        weights[1] = 4000;

        vm.prank(creator);
        vm.expectRevert("invalid mode");
        stockFacet.configureStockStrategy(
            address(meToken),
            IStockFacet.StockStrategyMode.HYBRID_INDEX,
            2000,
            500,
            true,
            beneficiary,
            stocks,
            weights
        );

        // Configure properly via StockIndexFacet: 80% stocks, 20% cash reserve
        _configureTwoStockIndex(8000, 500, 60);
        _fundVault(1_000 * 1e6); // $1,000 USDC

        // Legacy StockFacet.executeStockConversion MUST block keeper in HYBRID_INDEX mode
        vm.prank(keeper);
        vm.expectRevert("use StockIndexFacet");
        stockFacet.executeStockConversion(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: 500 * 1e6,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 48 * 1e7,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );

        // Creator buys $800 of NVDAc, leaving exactly $200 USDC (= 20% cash reserve)
        vm.prank(creator);
        indexFacet.rebalanceBuyFromStable(
            IStockIndexFacet.RebalanceBuyParams({
                meToken: address(meToken),
                stockOut: address(nvdac),
                maxAssetAmountIn: 800 * 1e6,
                adapter: address(adapter),
                minStockOut: 8 * 1e8,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );

        // Keeper tries to buy underweight AAPLc using the remaining $200 cash reserve -> MUST revert!
        vm.warp(block.timestamp + 120);
        nvdaFeed.setPrice(100 * 1e8, block.timestamp);
        aaplFeed.setPrice(200 * 1e8, block.timestamp);

        vm.prank(keeper);
        vm.expectRevert("cash reserve reached");
        indexFacet.rebalanceBuyFromStable(
            IStockIndexFacet.RebalanceBuyParams({
                meToken: address(meToken),
                stockOut: address(aaplc),
                maxAssetAmountIn: 200 * 1e6,
                adapter: address(adapter),
                minStockOut: 95 * 1e6,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
    }

    function test_FavorableFillOvershootRevertsAndRemovedStockStaysInSnapshot()
        public
    {
        _configureTwoStockIndex(8000, 500, 60);
        _fundVault(10_000 * 1e6);

        // Adapter gives 2x favorable fill on NVDAc (pushing NVDAc way past 48% target!)
        adapter.setRate(address(usdc), address(nvdac), 2e18);

        vm.prank(keeper);
        vm.expectRevert("post-buy target weight exceeded");
        indexFacet.rebalanceBuyFromStable(
            IStockIndexFacet.RebalanceBuyParams({
                meToken: address(meToken),
                stockOut: address(nvdac),
                maxAssetAmountIn: 4_800 * 1e6,
                adapter: address(adapter),
                minStockOut: 46 * 1e8,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );

        // Restore normal rate, buy $4,800 NVDAc, then remove NVDAc from basket
        adapter.setRate(address(usdc), address(nvdac), 1e18);
        vm.prank(creator);
        indexFacet.rebalanceBuyFromStable(
            IStockIndexFacet.RebalanceBuyParams({
                meToken: address(meToken),
                stockOut: address(nvdac),
                maxAssetAmountIn: 4_800 * 1e6,
                adapter: address(adapter),
                minStockOut: 48 * 1e8,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );

        address[] memory newStocks = new address[](2);
        newStocks[0] = address(aaplc);
        newStocks[1] = address(tslac);
        uint16[] memory newWeights = new uint16[](2);
        newWeights[0] = 5000;
        newWeights[1] = 5000;

        vm.prank(creator);
        indexFacet.configureHybridIndex(
            IStockIndexFacet.HybridIndexConfigParams({
                meToken: address(meToken),
                feeToStockBps: 2000,
                maxSlippageBps: 500,
                targetStockBps: 8000,
                driftThresholdBps: 500,
                rebalanceCooldown: 60,
                allowKeeperExecution: true,
                beneficiary: beneficiary,
                basketStocks: newStocks,
                basketWeightsBps: newWeights
            })
        );

        // Snapshot MUST still include removed NVDAc ($4,800) so totalVaultUsd == $10,000!
        IStockIndexFacet.HybridIndexSnapshotView memory snap = indexFacet
            .getHybridIndexSnapshot(address(meToken));
        require(
            snap.totalVaultUsdWad == 10_000 * 1e18,
            "removed stock missing from totalVaultUsd"
        );
        require(
            snap.stocks.length == 3,
            "removed stock missing from snapshot list"
        );
        require(
            snap.stocks[2] == address(nvdac),
            "expected NVDAc as off-basket entry"
        );
        require(
            snap.targetWeightsBps[2] == 0,
            "removed stock target weight must be 0"
        );
    }

    function test_KeeperSellRevertsIfFavorableFillBreachesTargetWeight()
        public
    {
        // Configure 80% target stocks: 50% NVDAc (40% of vault), 50% AAPLc (40% of vault), 20% cash
        address[] memory stocks = new address[](2);
        stocks[0] = address(nvdac);
        stocks[1] = address(aaplc);
        uint16[] memory weights = new uint16[](2);
        weights[0] = 5000;
        weights[1] = 5000;

        vm.prank(creator);
        indexFacet.configureHybridIndex(
            IStockIndexFacet.HybridIndexConfigParams({
                meToken: address(meToken),
                feeToStockBps: 2000,
                maxSlippageBps: 500,
                targetStockBps: 8000,
                driftThresholdBps: 500,
                rebalanceCooldown: 60,
                allowKeeperExecution: true,
                beneficiary: beneficiary,
                basketStocks: stocks,
                basketWeightsBps: weights
            })
        );

        // Fund $1,000 USDC -> owner buys $450 NVDAc + $350 AAPLc -> vault = $450 NVDAc + $350 AAPLc + $200 USDC
        _fundVault(1_000 * 1e6);
        vm.startPrank(creator);
        indexFacet.rebalanceBuyFromStable(
            IStockIndexFacet.RebalanceBuyParams({
                meToken: address(meToken),
                stockOut: address(nvdac),
                maxAssetAmountIn: 450 * 1e6,
                adapter: address(adapter),
                minStockOut: 450 * 1e6,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        indexFacet.rebalanceBuyFromStable(
            IStockIndexFacet.RebalanceBuyParams({
                meToken: address(meToken),
                stockOut: address(aaplc),
                maxAssetAmountIn: 350 * 1e6,
                adapter: address(adapter),
                minStockOut: 175 * 1e6,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        vm.stopPrank();

        vm.warp(block.timestamp + 120);

        // Favorable fill: selling 0.50 NVDAc ($50 at $100 oracle) returns $55 USDC (1.1x oracle).
        // Post-trade vault = $1,005 -> 40% target = $402, but remaining NVDAc = $400 < $402!
        adapter.setRate(address(nvdac), address(usdc), 11e17);
        vm.prank(keeper);
        vm.expectRevert("post-sell target weight breached");
        indexFacet.rebalanceSellToStable(
            IStockIndexFacet.RebalanceSellParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                maxStockAmountIn: 50 * 1e6, // 0.50 NVDAc
                adapter: address(adapter),
                minAssetOut: 48 * 1e6,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );

        // Now verify the keeper CLI simulator detects the favorable-fill bound revert on the
        // actual adapter route, scales down `effectiveAmountIn`, and executes cleanly!
        RebalanceHybridIndexBase cli = new RebalanceHybridIndexBase();
        RebalanceHybridIndexBase.QuoteResult memory q = cli
            .resolveExecutableQuote(
                address(diamond),
                keeper,
                RebalanceHybridIndexBase.RunInput({
                    meToken: address(meToken),
                    stock: address(nvdac),
                    adapter: address(adapter),
                    isBuy: false,
                    asKeeper: true,
                    amountIn: 100 * 1e6, // oversized request (1.00 NVDAc)
                    poolFee: 3000
                }),
                "",
                block.timestamp + 300
            );
        require(
            q.effectiveAmountIn > 0 && q.effectiveAmountIn < 50 * 1e6,
            "CLI should scale down below oracle cap on favorable fill"
        );
        vm.prank(keeper);
        uint256 soldUsdc = indexFacet.rebalanceSellToStable(
            IStockIndexFacet.RebalanceSellParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                maxStockAmountIn: q.effectiveAmountIn,
                adapter: address(adapter),
                minAssetOut: q.minOut,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        require(
            soldUsdc >= q.minOut,
            "scaled sell should succeed above minOut"
        );
    }

    function test_SyncTrackedStocksAuthorizationAndIdempotence() public {
        address[] memory stocks = new address[](2);
        stocks[0] = address(nvdac);
        stocks[1] = address(aaplc);
        uint16[] memory weights = new uint16[](2);
        weights[0] = 6000;
        weights[1] = 4000;

        vm.prank(creator);
        indexFacet.configureHybridIndex(
            IStockIndexFacet.HybridIndexConfigParams({
                meToken: address(meToken),
                feeToStockBps: 2000,
                maxSlippageBps: 500,
                targetStockBps: 8000,
                driftThresholdBps: 500,
                rebalanceCooldown: 60,
                allowKeeperExecution: true,
                beneficiary: beneficiary,
                basketStocks: stocks,
                basketWeightsBps: weights
            })
        );
        _fundVault(1_000 * 1e6);

        address[] memory list = new address[](2);
        list[0] = address(nvdac);
        list[1] = address(tslac);

        // Unauthorized caller reverts
        vm.prank(address(0xBAD));
        vm.expectRevert("!authorized");
        indexFacet.syncTrackedStocks(address(meToken), list, false);

        // Owner, stockController, and authorized keeper can register stocks (markComplete=false)
        vm.prank(creator);
        indexFacet.syncTrackedStocks(address(meToken), list, false);

        vm.prank(controller);
        indexFacet.syncTrackedStocks(address(meToken), list, false);

        vm.prank(keeper);
        indexFacet.syncTrackedStocks(address(meToken), list, false);

        // Only controller can confirm completion (markComplete=true)
        vm.prank(creator);
        vm.expectRevert("!controller");
        indexFacet.syncTrackedStocks(address(meToken), list, true);

        vm.prank(keeper);
        vm.expectRevert("!controller");
        indexFacet.syncTrackedStocks(address(meToken), list, true);

        vm.prank(controller);
        indexFacet.syncTrackedStocks(address(meToken), list, true);

        // Snapshot remains clean (zero-balance TSLAc is not added as off-basket entry)
        IStockIndexFacet.HybridIndexSnapshotView memory snap = indexFacet
            .getHybridIndexSnapshot(address(meToken));
        require(
            snap.stocks.length == 2,
            "zero-balance stock should not appear in snapshot"
        );
    }

    function test_PrePhase3VaultBlocksKeeperUntilBackfillSynced() public {
        // 1. Existing Phase 1 vault configured before Phase 3
        address[] memory p1Stocks = new address[](1);
        p1Stocks[0] = address(nvdac);
        uint16[] memory p1Weights = new uint16[](1);
        p1Weights[0] = 10_000;

        vm.prank(creator);
        stockFacet.configureStockStrategy(
            address(meToken),
            IStockFacet.StockStrategyMode.RETIREMENT_VAULT,
            2000,
            500,
            false,
            beneficiary,
            p1Stocks,
            p1Weights
        );

        // 2. Attempting to enable keeper execution on HYBRID_INDEX BEFORE syncTrackedStocks reverts!
        address[] memory idxStocks = new address[](2);
        idxStocks[0] = address(nvdac);
        idxStocks[1] = address(aaplc);
        uint16[] memory idxWeights = new uint16[](2);
        idxWeights[0] = 6000;
        idxWeights[1] = 4000;

        vm.prank(creator);
        vm.expectRevert("legacy backfill required");
        indexFacet.configureHybridIndex(
            IStockIndexFacet.HybridIndexConfigParams({
                meToken: address(meToken),
                feeToStockBps: 2000,
                maxSlippageBps: 500,
                targetStockBps: 8000,
                driftThresholdBps: 500,
                rebalanceCooldown: 60,
                allowKeeperExecution: true,
                beneficiary: beneficiary,
                basketStocks: idxStocks,
                basketWeightsBps: idxWeights
            })
        );

        // 3. Configuring with allowKeeperExecution = false is permitted prior to backfill
        vm.prank(creator);
        indexFacet.configureHybridIndex(
            IStockIndexFacet.HybridIndexConfigParams({
                meToken: address(meToken),
                feeToStockBps: 2000,
                maxSlippageBps: 500,
                targetStockBps: 8000,
                driftThresholdBps: 500,
                rebalanceCooldown: 60,
                allowKeeperExecution: false,
                beneficiary: beneficiary,
                basketStocks: idxStocks,
                basketWeightsBps: idxWeights
            })
        );
        require(
            !indexFacet
                .getHybridIndexConfig(address(meToken))
                .trackedStocksSynced,
            "expected trackedStocksSynced == false before backfill"
        );

        // 4. Empty or partial registration (markComplete=false) MUST NOT unlock keeper execution!
        vm.prank(controller);
        indexFacet.syncTrackedStocks(address(meToken), new address[](0), false);
        require(
            !indexFacet
                .getHybridIndexConfig(address(meToken))
                .trackedStocksSynced,
            "empty registration must not mark synced"
        );

        vm.prank(controller);
        indexFacet.syncTrackedStocks(address(meToken), p1Stocks, false);
        require(
            !indexFacet
                .getHybridIndexConfig(address(meToken))
                .trackedStocksSynced,
            "partial registration must not mark synced"
        );

        vm.prank(creator);
        vm.expectRevert("legacy backfill required");
        indexFacet.configureHybridIndex(
            IStockIndexFacet.HybridIndexConfigParams({
                meToken: address(meToken),
                feeToStockBps: 2000,
                maxSlippageBps: 500,
                targetStockBps: 8000,
                driftThresholdBps: 500,
                rebalanceCooldown: 60,
                allowKeeperExecution: true,
                beneficiary: beneficiary,
                basketStocks: idxStocks,
                basketWeightsBps: idxWeights
            })
        );

        // Creator cannot self-confirm completion
        vm.prank(creator);
        vm.expectRevert("!controller");
        indexFacet.syncTrackedStocks(address(meToken), p1Stocks, true);

        // 5. After controller confirms full backfill completion (markComplete=true), keeper enablement succeeds!
        vm.prank(controller);
        indexFacet.syncTrackedStocks(address(meToken), new address[](0), true);
        require(
            indexFacet
                .getHybridIndexConfig(address(meToken))
                .trackedStocksSynced,
            "expected trackedStocksSynced == true after controller confirm"
        );

        vm.prank(creator);
        indexFacet.configureHybridIndex(
            IStockIndexFacet.HybridIndexConfigParams({
                meToken: address(meToken),
                feeToStockBps: 2000,
                maxSlippageBps: 500,
                targetStockBps: 8000,
                driftThresholdBps: 500,
                rebalanceCooldown: 60,
                allowKeeperExecution: true,
                beneficiary: beneficiary,
                basketStocks: idxStocks,
                basketWeightsBps: idxWeights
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

    function _indexFacetSelectors() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](6);
        s[0] = IStockIndexFacet.configureHybridIndex.selector;
        s[1] = IStockIndexFacet.rebalanceSellToStable.selector;
        s[2] = IStockIndexFacet.rebalanceBuyFromStable.selector;
        s[3] = IStockIndexFacet.getHybridIndexConfig.selector;
        s[4] = IStockIndexFacet.getHybridIndexSnapshot.selector;
        s[5] = IStockIndexFacet.syncTrackedStocks.selector;
    }
}
