// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IStockFacet} from "../../contracts/interfaces/IStockFacet.sol";
import {IStockIndexFacet} from "../../contracts/interfaces/IStockIndexFacet.sol";
import {StockFacet} from "../../contracts/facets/StockFacet.sol";
import {StockIndexFacet} from "../../contracts/facets/StockIndexFacet.sol";
import {MockB20Asset} from "../../contracts/mocks/MockB20Asset.sol";
import {MockAggregatorV3} from "../../contracts/mocks/MockAggregatorV3.sol";
import {MockStockSwapAdapter} from "../../contracts/mocks/MockStockSwapAdapter.sol";
import {DeployStockIndexFacetBase} from "../../script/DeployStockIndexFacetBase.s.sol";
import {GeneratePhase3DiamondCutCalldataBase} from "../../script/GeneratePhase3DiamondCutCalldataBase.s.sol";

interface VmIdxFork {
    function prank(address) external;

    function startPrank(address) external;

    function stopPrank() external;

    function warp(uint256) external;

    function skip(bool) external;
}

/// @title Live Base Mainnet Phase 3 (`HYBRID_INDEX`) Upgrade & Rebalance Fork Test
/// @notice Forks live Base Mainnet Diamond (10 facets — Phase 1 & Phase 2 live),
///         rehearses the 2-cut Phase 3 `diamondCut` (Replace StockFacet + Add StockIndexFacet,
///         10 -> 11 facets), verifies Phase 1 + Phase 2 state preservation, approves a second
///         B20 stock on the fork, configures a 2-stock `HYBRID_INDEX`, and exercises BOTH
///         `rebalanceBuyFromStable` and `rebalanceSellToStable` with oracle-consistent bounds.
///
/// Run:
///   forge test --match-contract StockIndexBaseForkTest \
///     --fork-url https://mainnet.base.org --hardfork base:Denim -vv
contract StockIndexBaseForkTest is GeneratePhase3DiamondCutCalldataBase {
    VmIdxFork internal constant vmFork =
        VmIdxFork(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant CRTVAI_METOKEN =
        0xecb695544A3d2A64d579b3828F3f60F6932f4846;
    address internal constant CRTVAI_OWNER =
        0xdE4b0371BBa20602685916ceeE5B22025a811734;
    address internal constant BASE_USDC_WHALE =
        0x3304E22DDaa22bCdC5fCa2269b418046aE7b566A;
    address internal constant FORK_KEEPER = address(0x4EE9);

    function test_BaseMainnetFork_Phase3UpgradeAndHybridIndexRebalance()
        public
    {
        if (block.chainid != 8453) {
            vmFork.skip(true);
            return;
        }

        // 1. Rehearse exact Phase 3 diamondCut on live Base Diamond (10 -> 11 facets)
        (, , , DeployStockIndexFacetBase.Phase3Artifacts memory deployed) = this
            .runRehearsal();
        require(deployed.stockIndexFacet != address(0), "index facet zero");

        // 2. Deploy a mock 2nd B20 stock ($200/share) + feed + swap adapter on fork
        MockB20Asset secondStock = new MockB20Asset(
            "Apple Tokenized Stock",
            "AAPLc",
            8
        );
        MockAggregatorV3 secondFeed = new MockAggregatorV3(8, 200 * 1e8);
        MockStockSwapAdapter mockAdapter = new MockStockSwapAdapter();
        // Buy: 1e6 USDC -> 5e5 AAPLc ($200/share); Sell: 1e8 AAPLc -> 200e6 USDC
        mockAdapter.setRate(BASE_USDC, address(secondStock), 5e17);
        mockAdapter.setRate(address(secondStock), BASE_USDC, 2e18);
        secondStock.mint(address(mockAdapter), 1000 * 1e8);
        vmFork.prank(BASE_USDC_WHALE);
        IERC20(BASE_USDC).transfer(address(mockAdapter), 10_000 * 1e6);

        vmFork.startPrank(TREASURY_SAFE);
        IStockFacet(DIAMOND).setStockAsset(
            address(secondStock),
            true,
            8,
            address(secondFeed)
        );
        IStockFacet(DIAMOND).setSwapAdapter(address(mockAdapter), true);
        IStockFacet(DIAMOND).setStockKeeper(FORK_KEEPER, true);
        vmFork.stopPrank();

        // 3. Configure CRTVAI as a 2-stock HYBRID_INDEX (50% GOOGLc, 50% AAPLc, 80% target stocks)
        address[] memory stocks = new address[](2);
        stocks[0] = BASE_GOOGLC;
        stocks[1] = address(secondStock);
        uint16[] memory weights = new uint16[](2);
        weights[0] = 5000;
        weights[1] = 5000;

        vmFork.prank(CRTVAI_OWNER);
        IStockIndexFacet(DIAMOND).configureHybridIndex(
            IStockIndexFacet.HybridIndexConfigParams({
                meToken: CRTVAI_METOKEN,
                feeToStockBps: 2000,
                maxSlippageBps: 500,
                targetStockBps: 8000,
                driftThresholdBps: 500,
                rebalanceCooldown: 60,
                allowKeeperExecution: true,
                beneficiary: CRTVAI_OWNER,
                basketStocks: stocks,
                basketWeightsBps: weights
            })
        );

        // 4. Fund vault with $1,000 USDC
        vmFork.prank(BASE_USDC_WHALE);
        IERC20(BASE_USDC).transfer(CRTVAI_OWNER, 1_000 * 1e6);

        vmFork.startPrank(CRTVAI_OWNER);
        IERC20(BASE_USDC).approve(DIAMOND, 1_000 * 1e6);
        IStockFacet(DIAMOND).fundStockVault(
            CRTVAI_METOKEN,
            BASE_USDC,
            1_000 * 1e6
        );
        vmFork.stopPrank();

        IStockIndexFacet.HybridIndexSnapshotView memory snap = IStockIndexFacet(
            DIAMOND
        ).getHybridIndexSnapshot(CRTVAI_METOKEN);
        require(
            snap.totalVaultUsdWad >= 1_000 * 1e18,
            "snapshot total USD too low"
        );

        // Compute oracle-consistent minStockOut for 40% target buy (~$400+ -> >= 1.92 AAPLc at $200/share)
        // Use capped spend = 400 USDC (40% of $1,000) -> expected 2.00 AAPLc -> 96% = 1.92e8
        uint256 pendingBeforeBuy = IStockFacet(DIAMOND).getPendingStockFees(
            CRTVAI_METOKEN,
            BASE_USDC
        );
        vmFork.prank(FORK_KEEPER);
        uint256 bought = IStockIndexFacet(DIAMOND).rebalanceBuyFromStable(
            IStockIndexFacet.RebalanceBuyParams({
                meToken: CRTVAI_METOKEN,
                stockOut: address(secondStock),
                maxAssetAmountIn: 400 * 1e6,
                adapter: address(mockAdapter),
                minStockOut: 192 * 1e6, // 1.92 AAPLc (above 95% oracle floor for $400)
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        require(bought >= 192 * 1e6, "expected >= 1.92 AAPLc bought");
        uint256 pendingAfterBuy = IStockFacet(DIAMOND).getPendingStockFees(
            CRTVAI_METOKEN,
            BASE_USDC
        );
        require(
            pendingAfterBuy < pendingBeforeBuy,
            "pending USDC should decrease after buy"
        );

        // 5. Warp past cooldown, double AAPLc price ($200 -> $400) so it becomes overweight,
        //    and verify keeper rebalanceSellToStable trims excess back into pendingFees[USDC]
        vmFork.warp(block.timestamp + 120);
        secondFeed.setPrice(400 * 1e8, block.timestamp);
        mockAdapter.setRate(address(secondStock), BASE_USDC, 4e18); // $400/AAPLc

        uint256 balBeforeSell = IStockFacet(DIAMOND)
            .getCreatorStockPosition(CRTVAI_METOKEN, address(secondStock))
            .rawBalance;
        // Trim 0.50 AAPLc ($200 at $400/share) -> 96% = $192 USDC (above 95% oracle floor)
        vmFork.prank(FORK_KEEPER);
        uint256 soldUsdc = IStockIndexFacet(DIAMOND).rebalanceSellToStable(
            IStockIndexFacet.RebalanceSellParams({
                meToken: CRTVAI_METOKEN,
                stockIn: address(secondStock),
                maxStockAmountIn: 50 * 1e6, // 0.50 AAPLc
                adapter: address(mockAdapter),
                minAssetOut: 192 * 1e6,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        require(
            soldUsdc >= 192 * 1e6,
            "expected >= 192 USDC from sell rebalance"
        );
        require(
            IStockFacet(DIAMOND)
                .getCreatorStockPosition(CRTVAI_METOKEN, address(secondStock))
                .rawBalance < balBeforeSell,
            "secondStock balance should decrease after sell"
        );
        require(
            IStockFacet(DIAMOND).getPendingStockFees(
                CRTVAI_METOKEN,
                BASE_USDC
            ) == pendingAfterBuy + soldUsdc,
            "pending USDC should increase by soldUsdc"
        );
    }

    function test_BaseMainnetFork_LegacyOffBasketHoldingBackfillBeforeKeeper()
        public
    {
        if (block.chainid != 8453) {
            vmFork.skip(true);
            return;
        }

        // 1. BEFORE Phase 3 diamondCut (still on live Phase 2 StockFacet):
        //    create a legacy position in `legacyStock` ($100/share), then remove it from the
        //    Phase 1/2 basket so it is absent from both old and new baskets.
        MockB20Asset legacyStock = new MockB20Asset(
            "Legacy Tokenized Stock",
            "LGCYc",
            8
        );
        MockAggregatorV3 legacyFeed = new MockAggregatorV3(8, 100 * 1e8);
        MockB20Asset secondStock = new MockB20Asset(
            "Apple Tokenized Stock",
            "AAPLc",
            8
        );
        MockAggregatorV3 secondFeed = new MockAggregatorV3(8, 200 * 1e8);
        MockStockSwapAdapter mockAdapter = new MockStockSwapAdapter();

        mockAdapter.setRate(BASE_USDC, address(legacyStock), 1e18); // $100/LGCYc
        mockAdapter.setRate(address(legacyStock), BASE_USDC, 1e18);
        legacyStock.mint(address(mockAdapter), 1000 * 1e8);
        vmFork.prank(BASE_USDC_WHALE);
        IERC20(BASE_USDC).transfer(address(mockAdapter), 10_000 * 1e6);
        vmFork.prank(BASE_USDC_WHALE);
        IERC20(BASE_USDC).transfer(CRTVAI_OWNER, 1_000 * 1e6);

        vmFork.startPrank(TREASURY_SAFE);
        IStockFacet(DIAMOND).setStockAsset(
            address(legacyStock),
            true,
            8,
            address(legacyFeed)
        );
        IStockFacet(DIAMOND).setStockAsset(
            address(secondStock),
            true,
            8,
            address(secondFeed)
        );
        IStockFacet(DIAMOND).setSwapAdapter(address(mockAdapter), true);
        IStockFacet(DIAMOND).setStockKeeper(FORK_KEEPER, true);
        vmFork.stopPrank();

        // Buy $300 of legacyStock while on Phase 2 StockFacet (no trackedStocks yet)
        {
            address[] memory legacyBasket = new address[](1);
            legacyBasket[0] = address(legacyStock);
            uint16[] memory legacyWeights = new uint16[](1);
            legacyWeights[0] = 10_000;

            vmFork.startPrank(CRTVAI_OWNER);
            IStockFacet(DIAMOND).configureStockStrategy(
                CRTVAI_METOKEN,
                IStockFacet.StockStrategyMode.RETIREMENT_VAULT,
                2000,
                500,
                false,
                CRTVAI_OWNER,
                legacyBasket,
                legacyWeights
            );
            IERC20(BASE_USDC).approve(DIAMOND, 300 * 1e6);
            IStockFacet(DIAMOND).fundAndConvertStock(
                IStockFacet.ConversionParams({
                    meToken: CRTVAI_METOKEN,
                    assetIn: BASE_USDC,
                    amountIn: 300 * 1e6,
                    stockOut: address(legacyStock),
                    adapter: address(mockAdapter),
                    minStockOut: 290 * 1e6,
                    deadline: block.timestamp + 300,
                    swapData: ""
                })
            );

            // Switch Phase 2 basket away from legacyStock to GOOGLc before Phase 3 upgrade
            address[] memory googlBasket = new address[](1);
            googlBasket[0] = BASE_GOOGLC;
            IStockFacet(DIAMOND).configureStockStrategy(
                CRTVAI_METOKEN,
                IStockFacet.StockStrategyMode.RETIREMENT_VAULT,
                2000,
                500,
                false,
                CRTVAI_OWNER,
                googlBasket,
                legacyWeights
            );
            vmFork.stopPrank();
        }

        // 2. Execute Phase 3 diamondCut WITHOUT running syncTrackedStocks yet
        {
            bytes memory cutCalldata = encodePhase3GovernanceCalldata(
                address(new StockFacet()),
                address(new StockIndexFacet())
            );
            vmFork.prank(DIAMOND_CONTROLLER);
            (bool cutOk, bytes memory cutRet) = DIAMOND.call(cutCalldata);
            if (!cutOk) {
                assembly {
                    revert(add(cutRet, 32), mload(cutRet))
                }
            }
        }

        // 3. Attempting to enable keeper execution BEFORE backfill MUST revert!
        {
            address[] memory idxStocks = new address[](2);
            idxStocks[0] = BASE_GOOGLC;
            idxStocks[1] = address(secondStock);
            uint16[] memory idxWeights = new uint16[](2);
            idxWeights[0] = 5000;
            idxWeights[1] = 5000;

            vmFork.prank(CRTVAI_OWNER);
            (bool preOk, ) = DIAMOND.call(
                abi.encodeWithSelector(
                    IStockIndexFacet.configureHybridIndex.selector,
                    IStockIndexFacet.HybridIndexConfigParams({
                        meToken: CRTVAI_METOKEN,
                        feeToStockBps: 2000,
                        maxSlippageBps: 500,
                        targetStockBps: 8000,
                        driftThresholdBps: 500,
                        rebalanceCooldown: 60,
                        allowKeeperExecution: true,
                        beneficiary: CRTVAI_OWNER,
                        basketStocks: idxStocks,
                        basketWeightsBps: idxWeights
                    })
                )
            );
            require(!preOk, "keeper enablement must revert before backfill");

            // Configuring with allowKeeperExecution: false succeeds prior to backfill
            vmFork.prank(CRTVAI_OWNER);
            IStockIndexFacet(DIAMOND).configureHybridIndex(
                IStockIndexFacet.HybridIndexConfigParams({
                    meToken: CRTVAI_METOKEN,
                    feeToStockBps: 2000,
                    maxSlippageBps: 500,
                    targetStockBps: 8000,
                    driftThresholdBps: 500,
                    rebalanceCooldown: 60,
                    allowKeeperExecution: false,
                    beneficiary: CRTVAI_OWNER,
                    basketStocks: idxStocks,
                    basketWeightsBps: idxWeights
                })
            );
        }

        // Before backfill, legacyStock ($300) is omitted from snapshot
        IStockIndexFacet.HybridIndexSnapshotView
            memory snapBefore = IStockIndexFacet(DIAMOND)
                .getHybridIndexSnapshot(CRTVAI_METOKEN);
        require(
            snapBefore.stocks.length == 2,
            "expected 2 stocks before backfill"
        );

        // 4. Step A: Register legacyStock with markComplete=false (partial registration)
        //    -> stock is now tracked in snapshot, BUT keeper enablement MUST STILL REVERT!
        {
            address[] memory toSync = new address[](1);
            toSync[0] = address(legacyStock);
            vmFork.prank(TREASURY_SAFE);
            IStockIndexFacet(DIAMOND).syncTrackedStocks(
                CRTVAI_METOKEN,
                toSync,
                false
            );
            require(
                !IStockIndexFacet(DIAMOND)
                    .getHybridIndexConfig(CRTVAI_METOKEN)
                    .trackedStocksSynced,
                "partial registration must not set trackedStocksSynced"
            );

            address[] memory idxStocks = new address[](2);
            idxStocks[0] = BASE_GOOGLC;
            idxStocks[1] = address(secondStock);
            uint16[] memory idxWeights = new uint16[](2);
            idxWeights[0] = 5000;
            idxWeights[1] = 5000;

            vmFork.prank(CRTVAI_OWNER);
            (bool partialOk, ) = DIAMOND.call(
                abi.encodeWithSelector(
                    IStockIndexFacet.configureHybridIndex.selector,
                    IStockIndexFacet.HybridIndexConfigParams({
                        meToken: CRTVAI_METOKEN,
                        feeToStockBps: 2000,
                        maxSlippageBps: 500,
                        targetStockBps: 8000,
                        driftThresholdBps: 500,
                        rebalanceCooldown: 60,
                        allowKeeperExecution: true,
                        beneficiary: CRTVAI_OWNER,
                        basketStocks: idxStocks,
                        basketWeightsBps: idxWeights
                    })
                )
            );
            require(
                !partialOk,
                "keeper enablement must still revert after partial registration"
            );

            // Step B: Controller confirms full reconciled inventory (markComplete=true)
            vmFork.prank(TREASURY_SAFE);
            IStockIndexFacet(DIAMOND).syncTrackedStocks(
                CRTVAI_METOKEN,
                new address[](0),
                true
            );
            require(
                IStockIndexFacet(DIAMOND)
                    .getHybridIndexConfig(CRTVAI_METOKEN)
                    .trackedStocksSynced,
                "controller confirmation must set trackedStocksSynced"
            );
        }

        // After backfill, legacyStock ($300) is immediately reflected in totalVaultUsdWad
        IStockIndexFacet.HybridIndexSnapshotView
            memory snapAfter = IStockIndexFacet(DIAMOND).getHybridIndexSnapshot(
                CRTVAI_METOKEN
            );
        require(
            snapAfter.stocks.length == 3,
            "expected 3 stocks after backfill"
        );
        require(
            snapAfter.stocks[2] == address(legacyStock),
            "expected legacyStock as off-basket entry"
        );
        require(
            snapAfter.targetWeightsBps[2] == 0,
            "off-basket target weight must be 0"
        );
        require(
            snapAfter.totalVaultUsdWad ==
                snapBefore.totalVaultUsdWad + 300 * 1e18,
            "legacy holding value not added to totalVaultUsdWad"
        );

        // 5. Now enable keeper and verify keeper can cleanly liquidate the backfilled off-basket stock
        {
            address[] memory idxStocks = new address[](2);
            idxStocks[0] = BASE_GOOGLC;
            idxStocks[1] = address(secondStock);
            uint16[] memory idxWeights = new uint16[](2);
            idxWeights[0] = 5000;
            idxWeights[1] = 5000;

            vmFork.prank(CRTVAI_OWNER);
            IStockIndexFacet(DIAMOND).configureHybridIndex(
                IStockIndexFacet.HybridIndexConfigParams({
                    meToken: CRTVAI_METOKEN,
                    feeToStockBps: 2000,
                    maxSlippageBps: 500,
                    targetStockBps: 8000,
                    driftThresholdBps: 500,
                    rebalanceCooldown: 60,
                    allowKeeperExecution: true,
                    beneficiary: CRTVAI_OWNER,
                    basketStocks: idxStocks,
                    basketWeightsBps: idxWeights
                })
            );
        }

        vmFork.prank(FORK_KEEPER);
        uint256 exitedUsdc = IStockIndexFacet(DIAMOND).rebalanceSellToStable(
            IStockIndexFacet.RebalanceSellParams({
                meToken: CRTVAI_METOKEN,
                stockIn: address(legacyStock),
                maxStockAmountIn: 300 * 1e6, // 3.00 LGCYc
                adapter: address(mockAdapter),
                minAssetOut: 290 * 1e6,
                deadline: block.timestamp + 300,
                swapData: ""
            })
        );
        require(
            exitedUsdc >= 290 * 1e6,
            "expected legacy stock exit >= 290 USDC"
        );
        require(
            IStockIndexFacet(DIAMOND)
                .getHybridIndexSnapshot(CRTVAI_METOKEN)
                .stocks
                .length == 2,
            "legacy stock should untrack after full exit"
        );
    }
}
