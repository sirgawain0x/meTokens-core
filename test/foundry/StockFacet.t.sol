// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Diamond} from "../../contracts/Diamond.sol";
import {DiamondCutFacet} from "../../contracts/facets/DiamondCutFacet.sol";
import {IDiamondCutFacet} from "../../contracts/interfaces/IDiamondCutFacet.sol";
import {StockFacet} from "../../contracts/facets/StockFacet.sol";
import {IStockFacet} from "../../contracts/interfaces/IStockFacet.sol";
import {FoundryFacet} from "../../contracts/facets/FoundryFacet.sol";
import {IFoundryFacet} from "../../contracts/interfaces/IFoundryFacet.sol";
import {SingleAssetVault} from "../../contracts/vaults/SingleAssetVault.sol";
import {MeToken} from "../../contracts/MeToken.sol";
import {LibAppStorage, AppStorage} from "../../contracts/libs/LibAppStorage.sol";
import {LibCurve} from "../../contracts/libs/LibCurve.sol";
import {ABDKMathQuad} from "../../contracts/utils/ABDKMathQuad.sol";
import {MockB20Asset} from "../../contracts/mocks/MockB20Asset.sol";
import {MockStockSwapAdapter} from "../../contracts/mocks/MockStockSwapAdapter.sol";
import {MockAggregatorV3} from "../../contracts/mocks/MockAggregatorV3.sol";
import {UniswapV3StockSwapAdapter, IV3SwapRouter02} from "../../contracts/adapters/UniswapV3StockSwapAdapter.sol";

interface Vm {
    function prank(address) external;
    function startPrank(address) external;
    function stopPrank() external;
    function warp(uint256) external;
    function chainId(uint256) external;
    function expectRevert(bytes calldata) external;
}

/// @notice Minimal 6-decimal USDC mock for testing.
contract MockUSDC is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Mock SwapRouter02 supporting configurable single-hop & multi-hop fill ratios.
contract MockPartialFillV3Router is IV3SwapRouter02 {
    using SafeERC20 for IERC20;

    mapping(address => uint256) public fillBpsByTokenIn;

    function setFillBps(address tokenIn, uint256 bps) external {
        fillBpsByTokenIn[tokenIn] = bps;
    }

    function exactInputSingle(ExactInputSingleParams calldata params)
        external
        payable
        override
        returns (uint256 amountOut)
    {
        uint256 bps = fillBpsByTokenIn[params.tokenIn];
        if (bps == 0) bps = 5000; // default 50%
        uint256 toPull = (params.amountIn * bps) / 10_000;
        IERC20(params.tokenIn).safeTransferFrom(msg.sender, address(this), toPull);
        // 1:1 in raw units for test clarity
        amountOut = toPull;
        require(amountOut >= params.amountOutMinimum, "minOut");
        IERC20(params.tokenOut).safeTransfer(params.recipient, amountOut);
    }
}

/// @notice Minimal Diamond initializer for tests: wires controllers, reentrancy guard, Hub 1 (USDC), and a real MeToken.
contract TestDiamondInit {
    using ABDKMathQuad for uint256;

    function init(
        address controller,
        address testMeToken,
        address testMeTokenOwner,
        address usdcAsset,
        address vault
    ) external {
        AppStorage storage s = LibAppStorage.diamondStorage();
        LibAppStorage.initControllers(controller);
        s.PRECISION = 1e18;
        s.MAX_REFUND_RATIO = 1e6;
        s.MAX_FEE = 1e17; // 10%
        s.mintFee = 2e16; // 2%
        s.burnBuyerFee = 2e16; // 2%
        s.burnOwnerFee = 1e16; // 1%
        s.NOT_ENTERED = 1;
        s.ENTERED = 2;
        s.reentrancyStatus = 1;
        s.diamond = address(this);

        // Initialize Bancor curve constants & Hub 1 with USDC + SingleAssetVault
        LibCurve.CurveStorage storage cs = LibCurve.curveStorage();
        cs.one = (uint256(1)).fromUInt();
        cs.maxWeight = uint256(LibCurve.MAX_WEIGHT).fromUInt();
        cs.baseX = uint256(1 ether).fromUInt();

        s.hubCount = 1;
        s.hubs[1].active = true;
        s.hubs[1].owner = controller;
        s.hubs[1].vault = vault;
        s.hubs[1].asset = usdcAsset;
        s.hubs[1].refundRatio = 800_000; // 80%
        LibCurve.register(1, 1e6, 500_000);

        // Register real MeToken owned by creator on Hub 1
        s.meTokens[testMeToken].owner = testMeTokenOwner;
        s.meTokens[testMeToken].hubId = 1;
        s.meTokenOwners[testMeTokenOwner] = testMeToken;
    }

    function switchHub(address token, address asset) external {
        AppStorage storage s = LibAppStorage.diamondStorage();
        s.hubs[2].asset = asset;
        s.meTokens[token].hubId = 2;
    }
}

contract StockFacetTest {
    Vm internal constant vm =
        Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal controller = address(0xC011);
    address internal creator = address(0xC8EA);
    address internal beneficiary = address(0xBE1E);
    address internal keeper = address(0x4EE9);
    address internal usFan = address(0xFA11);

    Diamond internal diamond;
    IStockFacet internal stockFacet;
    IFoundryFacet internal foundryFacet;
    SingleAssetVault internal vault;
    MeToken internal meToken;
    MockUSDC internal usdc;
    MockB20Asset internal nvdac;
    MockB20Asset internal aaplc;
    MockStockSwapAdapter internal adapter;
    MockAggregatorV3 internal nvdaFeed;
    MockAggregatorV3 internal aaplFeed;
    MockAggregatorV3 internal sequencerFeed;

    function setUp() public {
        vm.warp(1_700_000_000);

        // 1. Deploy core Diamond with DiamondCutFacet
        DiamondCutFacet cutFacet = new DiamondCutFacet();
        diamond = new Diamond(address(this), address(cutFacet));

        // 2. Deploy tokens, vault, and MeToken
        usdc = new MockUSDC();
        nvdac = new MockB20Asset("NVIDIA Tokenized Stock", "NVDAc", 8);
        aaplc = new MockB20Asset("Apple Tokenized Stock", "AAPLc", 8);
        vault = new SingleAssetVault(controller, address(diamond));
        meToken = new MeToken("Creator Token", "CRTV", address(diamond));

        // 3. Deploy StockFacet, FoundryFacet & test initializer
        StockFacet stockImpl = new StockFacet();
        FoundryFacet foundryImpl = new FoundryFacet();
        TestDiamondInit diamondInit = new TestDiamondInit();

        // 4. Cut StockFacet + FoundryFacet selectors onto the Diamond
        bytes4[] memory stockSelectors = new bytes4[](29);
        stockSelectors[0] = IStockFacet.setStockController.selector;
        stockSelectors[1] = IStockFacet.setStockPaused.selector;
        stockSelectors[2] = IStockFacet.setMaxFeeToStockBps.selector;
        stockSelectors[3] = IStockFacet.setMaxOracleStaleness.selector;
        stockSelectors[4] = IStockFacet.setSequencerUptimeFeed.selector;
        stockSelectors[5] = IStockFacet.setStockAsset.selector;
        stockSelectors[6] = IStockFacet.setStableAsset.selector;
        stockSelectors[7] = IStockFacet.setSwapAdapter.selector;
        stockSelectors[8] = IStockFacet.setStockKeeper.selector;
        stockSelectors[9] = IStockFacet.configureStockStrategy.selector;
        stockSelectors[10] = IStockFacet.disableStockStrategy.selector;
        stockSelectors[11] = IStockFacet.fundStockVault.selector;
        stockSelectors[12] = IStockFacet.executeStockConversion.selector;
        stockSelectors[13] = IStockFacet.fundAndConvertStock.selector;
        stockSelectors[14] = IStockFacet.withdrawStock.selector;
        stockSelectors[15] = IStockFacet.liquidateStock.selector;
        stockSelectors[16] = IStockFacet.withdrawPendingStockFees.selector;
        stockSelectors[17] = IStockFacet.getStockController.selector;
        stockSelectors[18] = IStockFacet.isStockPaused.selector;
        stockSelectors[19] = IStockFacet.getMaxFeeToStockBps.selector;
        stockSelectors[20] = IStockFacet.getMaxOracleStaleness.selector;
        stockSelectors[21] = IStockFacet.getSequencerUptimeFeed.selector;
        stockSelectors[22] = IStockFacet.getStockAssetConfig.selector;
        stockSelectors[23] = IStockFacet.getStableAssetConfig.selector;
        stockSelectors[24] = IStockFacet.isSwapAdapterApproved.selector;
        stockSelectors[25] = IStockFacet.isStockKeeperAuthorized.selector;
        stockSelectors[26] = IStockFacet.getMeTokenStockConfig.selector;
        stockSelectors[27] = IStockFacet.getPendingStockFees.selector;
        stockSelectors[28] = IStockFacet.getCreatorStockPosition.selector;

        bytes4[] memory foundrySelectors = new bytes4[](5);
        foundrySelectors[0] = IFoundryFacet.mint.selector;
        foundrySelectors[1] = IFoundryFacet.burn.selector;
        foundrySelectors[2] = IFoundryFacet.donate.selector;
        foundrySelectors[3] = IFoundryFacet.calculateMeTokensMinted.selector;
        foundrySelectors[4] = IFoundryFacet.calculateAssetsReturned.selector;

        IDiamondCutFacet.FacetCut[] memory cuts = new IDiamondCutFacet.FacetCut[](2);
        cuts[0] = IDiamondCutFacet.FacetCut({
            facetAddress: address(stockImpl),
            action: IDiamondCutFacet.FacetCutAction.Add,
            functionSelectors: stockSelectors
        });
        cuts[1] = IDiamondCutFacet.FacetCut({
            facetAddress: address(foundryImpl),
            action: IDiamondCutFacet.FacetCutAction.Add,
            functionSelectors: foundrySelectors
        });

        bytes memory initData = abi.encodeWithSelector(
            TestDiamondInit.init.selector,
            controller,
            address(meToken),
            creator,
            address(usdc),
            address(vault)
        );
        IDiamondCutFacet(address(diamond)).diamondCut(cuts, address(diamondInit), initData);

        stockFacet = IStockFacet(address(diamond));
        foundryFacet = IFoundryFacet(address(diamond));

        // 5. Deploy Chainlink price feed mocks & swap adapter
        // NVDAc = $100.00 (8 dec), AAPLc = $200.00 (8 dec)
        nvdaFeed = new MockAggregatorV3(8, 100 * 1e8);
        aaplFeed = new MockAggregatorV3(8, 200 * 1e8);
        // Sequencer UP (answer = 0) started 2 hours ago
        sequencerFeed = new MockAggregatorV3(0, 0);
        sequencerFeed.setPrice(0, block.timestamp - 2 hours);
        adapter = new MockStockSwapAdapter();

        // 1 USDC (1e6) -> 0.01 NVDAc (1e6 raw of 8-dec token, $100/share) => rate = 1e18
        adapter.setRate(address(usdc), address(nvdac), 1e18);
        adapter.setRate(address(nvdac), address(usdc), 1e18);

        // 1 USDC (1e6) -> 0.005 AAPLc (5e5 raw of 8-dec token, $200/share) => rate = 5e17
        adapter.setRate(address(usdc), address(aaplc), 5e17);
        adapter.setRate(address(aaplc), address(usdc), 2e18);

        // Seed liquidity & users
        nvdac.mint(address(adapter), 10_000 * 1e8);
        aaplc.mint(address(adapter), 10_000 * 1e8);
        usdc.mint(address(adapter), 1_000_000 * 1e6);
        usdc.mint(usFan, 50_000 * 1e6);
        usdc.mint(creator, 50_000 * 1e6);

        // 6. Register B20 stocks, stablecoin, adapter, sequencer feed, and keeper as controller
        vm.startPrank(controller);
        stockFacet.setMaxFeeToStockBps(5000); // Governance approves up to 50% fee split
        stockFacet.setSequencerUptimeFeed(address(sequencerFeed), 1 hours);
        stockFacet.setStockAsset(address(nvdac), true, 8, address(nvdaFeed));
        stockFacet.setStockAsset(address(aaplc), true, 8, address(aaplFeed));
        stockFacet.setStableAsset(address(usdc), true, 6, address(0));
        stockFacet.setSwapAdapter(address(adapter), true);
        stockFacet.setStockKeeper(keeper, true);
        vm.stopPrank();
    }

    function _configureDefaultBasket(bool allowKeeper) internal {
        address[] memory stocks = new address[](2);
        stocks[0] = address(nvdac);
        stocks[1] = address(aaplc);

        uint16[] memory weights = new uint16[](2);
        weights[0] = 6000; // 60% NVDAc
        weights[1] = 4000; // 40% AAPLc

        vm.prank(creator);
        stockFacet.configureStockStrategy(
            address(meToken),
            IStockFacet.StockStrategyMode.RETIREMENT_VAULT,
            5000, // 50% of protocol mint/burn fees routed to creator's stock vault
            200, // 2% maxSlippageBps
            allowKeeper,
            beneficiary,
            stocks,
            weights
        );
    }

    function test_DiamondCutAndStorageIsolation() public view {
        require(stockFacet.getStockController() == controller, "controller mismatch");
        require(!stockFacet.isStockPaused(), "should not be paused");
        require(stockFacet.getMaxOracleStaleness() == 1 hours, "default staleness mismatch");
        require(stockFacet.isSwapAdapterApproved(address(adapter)), "adapter not approved");
        require(stockFacet.isStockKeeperAuthorized(keeper), "keeper not authorized");

        IStockFacet.StockAssetConfig memory cfg = stockFacet.getStockAssetConfig(address(nvdac));
        require(cfg.active && cfg.decimals == 8 && cfg.priceFeed == address(nvdaFeed), "nvdac config mismatch");
    }

    function test_KeeperEnforcesOptInAndOraclePriceFloor() public {
        // 1. Configure with allowKeeperExecution = false -> keeper must revert
        _configureDefaultBasket(false);

        uint256 fundAmount = 300 * 1e6;
        vm.startPrank(usFan);
        usdc.approve(address(diamond), fundAmount);
        stockFacet.fundStockVault(address(meToken), address(usdc), fundAmount);
        vm.stopPrank();

        vm.prank(keeper);
        vm.expectRevert(bytes("keeper execution disabled"));
        stockFacet.executeStockConversion(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: fundAmount,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 3 * 1e8,
                deadline: block.timestamp + 60,
                swapData: ""
            })
        );

        // 2. Enable keeper execution with 2% maxSlippageBps (oracleMinOut for 300 USDC @ $100 = 2.94 NVDAc)
        _configureDefaultBasket(true);

        // Keeper trying to pass minStockOut = 1 wei (below 2.94e8 oracle floor) must revert!
        vm.prank(keeper);
        vm.expectRevert(bytes("minStockOut < oracle floor"));
        stockFacet.executeStockConversion(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: fundAmount,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 1,
                deadline: block.timestamp + 60,
                swapData: ""
            })
        );

        // 3. Stale oracle price must revert
        vm.warp(block.timestamp + 2 hours);
        vm.prank(keeper);
        vm.expectRevert(bytes("stale oracle price"));
        stockFacet.executeStockConversion(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: fundAmount,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 294 * 1e6,
                deadline: block.timestamp + 60,
                swapData: ""
            })
        );

        // 4. Fresh oracle price + valid minStockOut >= oracle floor succeeds
        nvdaFeed.setPrice(100 * 1e8, block.timestamp);
        vm.prank(keeper);
        uint256 received = stockFacet.executeStockConversion(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: fundAmount,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 294 * 1e6, // 2.94 NVDAc
                deadline: block.timestamp + 60,
                swapData: ""
            })
        );
        require(received == 3 * 1e8, "received NVDAc mismatch");
    }

    function test_PartialFillRefundsUnspentInputInConversionAndLiquidation() public {
        _configureDefaultBasket(false);

        uint256 fundAmount = 500 * 1e6;
        vm.startPrank(creator);
        usdc.approve(address(diamond), fundAmount);
        stockFacet.fundStockVault(address(meToken), address(usdc), fundAmount);
        vm.stopPrank();

        // Simulate 60% partial fill (300 USDC spent, 200 USDC refunded to Diamond)
        adapter.setFillBps(6000);

        vm.prank(creator);
        uint256 received = stockFacet.executeStockConversion(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: 500 * 1e6,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 3 * 1e8,
                deadline: block.timestamp + 60,
                swapData: ""
            })
        );

        require(received == 3 * 1e8, "partial fill NVDAc mismatch");
        require(usdc.balanceOf(address(adapter)) == 1_000_000 * 1e6 + 300 * 1e6, "adapter kept unspent USDC");
        require(
            stockFacet.getPendingStockFees(address(meToken), address(usdc)) == 200 * 1e6,
            "unspent USDC not refunded to pendingFees"
        );

        IStockFacet.StockPositionView memory pos = stockFacet.getCreatorStockPosition(
            address(meToken),
            address(nvdac)
        );
        require(pos.costBasis == 300 * 1e6, "costBasis should reflect actualSpent only");

        // Now test partial fill on liquidateStock (60% of 3 NVDAc = 1.8 NVDAc spent, 1.2 NVDAc stays in balance)
        vm.prank(creator);
        uint256 usdcOut = stockFacet.liquidateStock(
            IStockFacet.LiquidationParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                stockAmountIn: 3 * 1e8,
                assetOut: address(usdc),
                adapter: address(adapter),
                minAssetOut: 180 * 1e6,
                deadline: block.timestamp + 60,
                recipient: beneficiary,
                swapData: ""
            })
        );
        require(usdcOut == 180 * 1e6, "liquidate partial USDC mismatch");

        IStockFacet.StockPositionView memory posAfter = stockFacet.getCreatorStockPosition(
            address(meToken),
            address(nvdac)
        );
        require(posAfter.rawBalance == 120 * 1e6, "unspent NVDAc not preserved");
        require(posAfter.costBasis == 120 * 1e6, "costBasis after partial liquidate mismatch");
    }

    function test_UniswapV3AdapterRefundsUnspentOnPartialFill() public {
        MockPartialFillV3Router mockRouter = new MockPartialFillV3Router();
        UniswapV3StockSwapAdapter v3Adapter = new UniswapV3StockSwapAdapter(address(mockRouter));

        nvdac.mint(address(mockRouter), 1000 * 1e8);
        usdc.mint(address(this), 200 * 1e6);
        usdc.approve(address(v3Adapter), 200 * 1e6);

        uint256 beforeBal = usdc.balanceOf(address(this));
        uint256 out = v3Adapter.swapExactInput(
            address(usdc),
            address(nvdac),
            200 * 1e6,
            100 * 1e6,
            beneficiary,
            block.timestamp + 60,
            abi.encode(uint24(3000))
        );

        require(out == 100 * 1e6, "v3 partial output mismatch");
        require(usdc.balanceOf(address(v3Adapter)) == 0, "v3Adapter stranded unspent USDC");
        require(beforeBal - usdc.balanceOf(address(this)) == 100 * 1e6, "caller not refunded unspent USDC");
    }

    function test_EndToEndFoundryMintBurnFeeRoutingWithBlockedUSFan() public {
        _configureDefaultBasket(true);

        // Block US fan on B20 stock compliance policy
        nvdac.setBlocked(usFan, true);
        aaplc.setBlocked(usFan, true);

        // 1. US fan mints MeToken with 1,000 USDC (approving SingleAssetVault, NOT Diamond)
        //    mintFee = 2% -> totalFee = 20 USDC -> feeToStockBps = 50% -> 10 USDC to StockFacet, 10 USDC to Vault.accruedFees
        uint256 deposit = 1_000 * 1e6;
        vm.startPrank(usFan);
        usdc.approve(address(vault), deposit);
        uint256 minted = foundryFacet.mint(address(meToken), deposit, usFan);
        vm.stopPrank();

        require(minted > 0, "mint failed");
        require(
            stockFacet.getPendingStockFees(address(meToken), address(usdc)) == 10 * 1e6,
            "mint stockFee not routed"
        );
        require(vault.accruedFees(address(usdc)) == 10 * 1e6, "vault mint accruedFees mismatch");
        require(usdc.balanceOf(address(vault)) == 990 * 1e6, "vault USDC balance mismatch after mint");

        // 2. US fan burns half their MeTokens -> burnBuyerFee = 2% -> 50% of burn fee routes to StockFacet
        uint256 burnAmount = minted / 2;
        uint256 pendingBeforeBurn = stockFacet.getPendingStockFees(address(meToken), address(usdc));
        uint256 vaultAccruedBeforeBurn = vault.accruedFees(address(usdc));

        vm.prank(usFan);
        uint256 assetsReturned = foundryFacet.burn(address(meToken), burnAmount, usFan);
        require(assetsReturned > 0, "burn failed");

        uint256 pendingAfterBurn = stockFacet.getPendingStockFees(address(meToken), address(usdc));
        uint256 vaultAccruedAfterBurn = vault.accruedFees(address(usdc));
        require(pendingAfterBurn > pendingBeforeBurn, "burn stockFee not routed");
        uint256 stockBurnFee = pendingAfterBurn - pendingBeforeBurn;
        uint256 vaultBurnFee = vaultAccruedAfterBurn - vaultAccruedBeforeBurn;
        require(
            vaultBurnFee >= stockBurnFee && vaultBurnFee - stockBurnFee <= 1,
            "50/50 burn fee split mismatch"
        );

        // 3. Keeper converts accrued USDC fees into NVDAc for non-US creator beneficiary
        uint256 toConvert = pendingAfterBurn;
        vm.prank(keeper);
        uint256 nvdaReceived = stockFacet.executeStockConversion(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: toConvert,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: (toConvert * 98) / 100, // within 2% oracle floor
                deadline: block.timestamp + 60,
                swapData: ""
            })
        );
        require(nvdaReceived == toConvert, "keeper conversion mismatch");

        // 4. Withdrawing B20 to US fan reverts; withdrawing to eligible beneficiary succeeds
        vm.prank(creator);
        vm.expectRevert(bytes("B20: compliance blocked"));
        stockFacet.withdrawStock(address(meToken), address(nvdac), nvdaReceived, usFan);

        vm.prank(creator);
        stockFacet.withdrawStock(address(meToken), address(nvdac), nvdaReceived, address(0));
        require(nvdac.balanceOf(beneficiary) == nvdaReceived, "beneficiary did not receive NVDAc");
    }

    function test_MultiTrancheB20MultiplierAccounting() public {
        _configureDefaultBasket(false);

        // Tranche 1: Buy 10 NVDAc at multiplier 1.0x (principalScaled = 10.0)
        vm.startPrank(creator);
        usdc.approve(address(diamond), 2_000 * 1e6);
        stockFacet.fundAndConvertStock(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: 1_000 * 1e6,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 10 * 1e8,
                deadline: block.timestamp + 60,
                swapData: ""
            })
        );

        // Multiplier grows 25% to 1.25x -> 10 raw tokens = 12.5 scaled shares (surplus = 2.5 scaled = 2.0 raw)
        nvdac.setMultiplier(1.25e18);

        // Tranche 2: Buy another 10 NVDAc at multiplier 1.25x (adds 12.5 scaled principal -> total principalScaled = 22.5)
        stockFacet.fundAndConvertStock(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: 1_000 * 1e6,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 10 * 1e8,
                deadline: block.timestamp + 60,
                swapData: ""
            })
        );
        vm.stopPrank();

        IStockFacet.StockPositionView memory pos = stockFacet.getCreatorStockPosition(
            address(meToken),
            address(nvdac)
        );
        require(pos.rawBalance == 20 * 1e8, "rawBalance mismatch");
        require(pos.scaledBalance == 25 * 1e8, "scaledBalance should be 25.0 shares");
        require(pos.principalScaledBalance == 225 * 1e7, "principalScaled should be 22.5 shares");
        // Surplus is still 2.5 scaled shares / 1.25 = 2.0 raw (Tranche 2 principal NOT counted in delta)
        require(pos.multiplierDeltaRaw == 2 * 1e8, "multiplierDeltaRaw mismatch");
    }

    function test_WithdrawAndLiquidateEvenWhenPaused() public {
        _configureDefaultBasket(false);

        vm.startPrank(creator);
        usdc.approve(address(diamond), 400 * 1e6);
        stockFacet.fundAndConvertStock(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: 400 * 1e6,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 4 * 1e8,
                deadline: block.timestamp + 60,
                swapData: ""
            })
        );
        vm.stopPrank();

        vm.prank(controller);
        stockFacet.setStockPaused(true);

        // New funding reverts while paused
        vm.startPrank(usFan);
        usdc.approve(address(diamond), 50 * 1e6);
        vm.expectRevert(bytes("stock paused"));
        stockFacet.fundStockVault(address(meToken), address(usdc), 50 * 1e6);
        vm.stopPrank();

        // Creator escape hatches still work while paused
        vm.prank(creator);
        stockFacet.withdrawStock(address(meToken), address(nvdac), 1 * 1e8, beneficiary);
        require(nvdac.balanceOf(beneficiary) == 1 * 1e8, "withdraw failed");

        vm.prank(creator);
        uint256 usdcOut = stockFacet.liquidateStock(
            IStockFacet.LiquidationParams({
                meToken: address(meToken),
                stockIn: address(nvdac),
                stockAmountIn: 3 * 1e8,
                assetOut: address(usdc),
                adapter: address(adapter),
                minAssetOut: 300 * 1e6,
                deadline: block.timestamp + 60,
                recipient: beneficiary,
                swapData: ""
            })
        );
        require(usdcOut == 300 * 1e6, "liquidate failed");
    }

    function test_FeeDiversionRequiresFeesControllerApproval() public {
        // Non-feesController cannot raise maxFeeToStockBps
        vm.prank(creator);
        vm.expectRevert(bytes("!feesController"));
        stockFacet.setMaxFeeToStockBps(10000);

        // Creator cannot configure feeToStockBps above governance cap (5000)
        address[] memory stocks = new address[](1);
        stocks[0] = address(nvdac);
        uint16[] memory weights = new uint16[](1);
        weights[0] = 10000;

        vm.prank(creator);
        vm.expectRevert(bytes("feeToStockBps > max"));
        stockFacet.configureStockStrategy(
            address(meToken),
            IStockFacet.StockStrategyMode.RETIREMENT_VAULT,
            6000, // exceeds 5000 cap
            200,
            false,
            beneficiary,
            stocks,
            weights
        );

        // Configure within cap (5000), then governance lowers cap to 0 -> 0 fees diverted on mint
        _configureDefaultBasket(false);
        vm.prank(controller);
        stockFacet.setMaxFeeToStockBps(0);

        vm.startPrank(usFan);
        usdc.approve(address(vault), 1_000 * 1e6);
        foundryFacet.mint(address(meToken), 1_000 * 1e6, usFan);
        vm.stopPrank();

        require(
            stockFacet.getPendingStockFees(address(meToken), address(usdc)) == 0,
            "fees should not divert when cap == 0"
        );
        require(vault.accruedFees(address(usdc)) == 20 * 1e6, "vault should receive 100% of mintFee");
    }

    function test_SequencerUptimeFeedGatesKeeperPricing() public {
        _configureDefaultBasket(true);

        uint256 fundAmount = 300 * 1e6;
        vm.startPrank(usFan);
        usdc.approve(address(diamond), fundAmount);
        stockFacet.fundStockVault(address(meToken), address(usdc), fundAmount);
        vm.stopPrank();

        // 1. Sequencer DOWN (answer == 1) -> keeper reverts
        sequencerFeed.setPrice(1, block.timestamp);
        vm.prank(keeper);
        vm.expectRevert(bytes("sequencer down"));
        stockFacet.executeStockConversion(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: fundAmount,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 294 * 1e6,
                deadline: block.timestamp + 60,
                swapData: ""
            })
        );

        // 2. Sequencer just came back UP (within 1h grace period) -> keeper reverts
        sequencerFeed.setPrice(0, block.timestamp - 30 minutes);
        vm.prank(keeper);
        vm.expectRevert(bytes("sequencer grace period"));
        stockFacet.executeStockConversion(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: fundAmount,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 294 * 1e6,
                deadline: block.timestamp + 60,
                swapData: ""
            })
        );

        // 3. Past grace period -> keeper succeeds
        sequencerFeed.setPrice(0, block.timestamp - 2 hours);
        vm.prank(keeper);
        uint256 received = stockFacet.executeStockConversion(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(usdc),
                amountIn: fundAmount,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 294 * 1e6,
                deadline: block.timestamp + 60,
                swapData: ""
            })
        );
        require(received == 3 * 1e8, "keeper should succeed when sequencer healthy");

        // 4. Unset sequencer feed on Base Mainnet (chainId 8453) -> keeper MUST revert
        vm.startPrank(usFan);
        usdc.approve(address(diamond), fundAmount);
        stockFacet.fundStockVault(address(meToken), address(usdc), fundAmount);
        vm.stopPrank();

        vm.prank(controller);
        stockFacet.setSequencerUptimeFeed(address(0), 1 hours);

        IStockFacet.ConversionParams memory params = IStockFacet.ConversionParams({
            meToken: address(meToken),
            assetIn: address(usdc),
            amountIn: fundAmount,
            stockOut: address(nvdac),
            adapter: address(adapter),
            minStockOut: 294 * 1e6,
            deadline: block.timestamp + 60,
            swapData: ""
        });
        uint256 initialChainId = block.chainid;
        vm.chainId(8453);
        vm.prank(keeper);
        vm.expectRevert(bytes("sequencer feed not set"));
        stockFacet.executeStockConversion(params);

        vm.chainId(84532);
        vm.prank(keeper);
        vm.expectRevert(bytes("sequencer feed not set"));
        stockFacet.executeStockConversion(params);
        vm.chainId(initialChainId);

        // The owner cannot convert a non-hub asset.
        MockUSDC otherStable = new MockUSDC();
        otherStable.mint(creator, 100 * 1e6);
        vm.startPrank(creator);
        otherStable.approve(address(diamond), 100 * 1e6);
        vm.expectRevert(bytes("!hubAsset"));
        stockFacet.fundAndConvertStock(
            IStockFacet.ConversionParams({
                meToken: address(meToken),
                assetIn: address(otherStable),
                amountIn: 100 * 1e6,
                stockOut: address(nvdac),
                adapter: address(adapter),
                minStockOut: 1,
                deadline: block.timestamp + 60,
                swapData: ""
            })
        );
        vm.stopPrank();
    }

    function test_CostBasisSurvivesHubAssetChangeUntilPositionCloses() public {
        _configureDefaultBasket(false);
        uint256 amount = 100 * 1e6;
        IStockFacet.ConversionParams memory params = IStockFacet.ConversionParams({
            meToken: address(meToken),
            assetIn: address(usdc),
            amountIn: amount,
            stockOut: address(nvdac),
            adapter: address(adapter),
            minStockOut: amount,
            deadline: block.timestamp + 60,
            swapData: ""
        });
        vm.startPrank(creator);
        usdc.approve(address(diamond), amount);
        stockFacet.fundAndConvertStock(params);
        vm.stopPrank();

        MockUSDC newHubAsset = new MockUSDC();
        TestDiamondInit hubUpdater = new TestDiamondInit();
        vm.prank(controller);
        IDiamondCutFacet(address(diamond)).diamondCut(
            new IDiamondCutFacet.FacetCut[](0),
            address(hubUpdater),
            abi.encodeWithSelector(
                TestDiamondInit.switchHub.selector,
                address(meToken),
                address(newHubAsset)
            )
        );
        newHubAsset.mint(creator, amount);
        adapter.setRate(address(newHubAsset), address(nvdac), 1e18);

        vm.startPrank(creator);
        newHubAsset.approve(address(diamond), amount);
        params.assetIn = address(newHubAsset);
        vm.expectRevert(bytes("!costBasisAsset"));
        stockFacet.fundAndConvertStock(params);

        stockFacet.withdrawStock(address(meToken), address(nvdac), amount / 2, creator);
        IStockFacet.StockPositionView memory position = stockFacet.getCreatorStockPosition(
            address(meToken),
            address(nvdac)
        );
        require(position.costBasisAsset == address(usdc), "original basis asset lost");
        require(position.costBasis == amount / 2, "original basis not reduced");

        stockFacet.withdrawStock(address(meToken), address(nvdac), amount / 2, creator);
        position = stockFacet.getCreatorStockPosition(address(meToken), address(nvdac));
        require(
            position.costBasis == 0 && position.costBasisAsset == address(0),
            "closed basis not cleared"
        );

        stockFacet.fundAndConvertStock(params);
        vm.stopPrank();
        position = stockFacet.getCreatorStockPosition(address(meToken), address(nvdac));
        require(position.costBasisAsset == address(newHubAsset), "new basis asset mismatch");
        require(position.costBasis == amount, "new basis amount mismatch");
    }

    function test_MultiHopAdapterPreventsStrandedIntermediateTokens() public {
        MockPartialFillV3Router mockRouter = new MockPartialFillV3Router();
        UniswapV3StockSwapAdapter v3Adapter = new UniswapV3StockSwapAdapter(address(mockRouter));
        MockUSDC wethHop = new MockUSDC();

        wethHop.mint(address(mockRouter), 1000 * 1e6);
        nvdac.mint(address(mockRouter), 1000 * 1e8);
        usdc.mint(address(this), 200 * 1e6);
        usdc.approve(address(v3Adapter), 200 * 1e6);

        // Hop 1 (USDC -> WETH) fills 100%, Hop 2 (WETH -> NVDAc) only fills 50% -> MUST revert!
        mockRouter.setFillBps(address(usdc), 10_000);
        mockRouter.setFillBps(address(wethHop), 5000);

        bytes memory path = abi.encodePacked(
            address(usdc),
            uint24(500),
            address(wethHop),
            uint24(3000),
            address(nvdac)
        );

        vm.expectRevert(bytes("partial intermediate hop"));
        v3Adapter.swapExactInput(
            address(usdc),
            address(nvdac),
            200 * 1e6,
            50 * 1e6,
            beneficiary,
            block.timestamp + 60,
            path
        );

        // Now Hop 2 fills 100% -> succeeds and leaves 0 intermediate tokens in adapter
        mockRouter.setFillBps(address(wethHop), 10_000);
        uint256 out = v3Adapter.swapExactInput(
            address(usdc),
            address(nvdac),
            200 * 1e6,
            200 * 1e6,
            beneficiary,
            block.timestamp + 60,
            path
        );
        require(out == 200 * 1e6, "multi-hop output mismatch");
        require(wethHop.balanceOf(address(v3Adapter)) == 0, "intermediate WETH stranded");
        require(usdc.balanceOf(address(v3Adapter)) == 0, "input USDC stranded");
    }
}
