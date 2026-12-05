// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IStockFacet} from "../../contracts/interfaces/IStockFacet.sol";
import {IFoundryFacet} from "../../contracts/interfaces/IFoundryFacet.sol";
import {IFeesFacet} from "../../contracts/interfaces/IFeesFacet.sol";
import {IB20Asset} from "../../contracts/interfaces/IB20Asset.sol";
import {IAggregatorV3} from "../../contracts/interfaces/IAggregatorV3.sol";
import {UpgradeStockFacetBase} from "../../script/UpgradeStockFacetBase.s.sol";

interface VmFork {
    function prank(address) external;
    function startPrank(address) external;
    function stopPrank() external;
    function skip(bool) external;
    function expectRevert() external;
    function addr(uint256 privateKey) external returns (address);
    function sign(uint256 privateKey, bytes32 digest)
        external
        returns (uint8 v, bytes32 r, bytes32 s);
}

interface IUSDCBase is IERC20 {
    function DOMAIN_SEPARATOR() external view returns (bytes32);
    function nonces(address owner) external view returns (uint256);
}

interface IVaultView {
    function accruedFees(address asset) external view returns (uint256);
}

interface IB20PolicyView {
    function TRANSFER_RECEIVER_POLICY() external view returns (bytes32);
    function policyId(bytes32 policyScope) external view returns (uint64);
}

interface IPolicyRegistry {
    function policyAdmin(uint64 policyId) external view returns (address);
    function isAuthorized(uint64 policyId, address account)
        external
        view
        returns (bool);
    function updateBlocklist(
        uint64 policyId,
        bool blocked,
        address[] calldata accounts
    ) external;
}

/// @title Pinned Base Mainnet B20 (GOOGLc) Smoke Test & DiamondCut Rehearsal
/// @notice Uses the exact UpgradeStockFacetBase deployment script to rehearse the
///         live Diamond upgrade (pre-cut 8 facets -> post-cut 9 facets) and exercises
///         a real live Coinbase B20 GOOGLc buy -> partial sell -> policy-blocked revert ->
///         eligible withdrawal flow on Base Mainnet.
///
/// Run with Foundry v1.8.4+ (v1.10.1+ recommended):
///   forge test --match-path test/foundry/StockFacetBaseFork.t.sol \
///     --fork-url https://mainnet.base.org --fork-block-number 66173442 \
///     --hardfork base:Denim -vv
contract StockFacetBaseForkTest is UpgradeStockFacetBase {
    VmFork internal constant vmFork =
        VmFork(address(uint160(uint256(keccak256("hevm cheat code")))));

    // Additional live Base Mainnet (chainId 8453) test addresses
    address internal constant CRTVAI_METOKEN = 0xecb695544A3d2A64d579b3828F3f60F6932f4846;
    address internal constant CRTVAI_OWNER = 0xdE4b0371BBa20602685916ceeE5B22025a811734;
    address internal constant HUB2_VAULT = 0xd4b3f4d2c44Feba751F30e19D7e1047A29eE085d;
    address internal constant BASE_USDC_WHALE = 0x3304E22DDaa22bCdC5fCa2269b418046aE7b566A;
    address internal constant POLICY_REGISTRY = 0x8453000000000000000000000000000000000002;
    uint24 internal constant GOOGLC_USDC_FEE = 3000;

    address internal constant FORK_KEEPER = address(0x4EE9);
    address internal constant BLOCKED_WALLET = address(0xB10C);
    address internal constant ELIGIBLE_WALLET = address(0xE116);

    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256(
            "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
        );

    UpgradeArtifacts internal deployed;

    function test_BaseMainnetFork_RehearsalAndLiveB20GOOGLcSmokeTest() public {
        // Explicitly report [SKIP] when running local unit tests without --fork-url
        if (block.chainid != 8453) {
            vmFork.skip(true);
            return;
        }

        // 1. Rehearse the exact atomic deployment script with 0 bps production default
        //    and TREASURY_SAFE assigned as stockController, then verify recovery & keeper setup.
        vmFork.startPrank(DIAMOND_CONTROLLER);
        deployed = executeUpgrade(0);
        require(
            IStockFacet(DIAMOND).getStockController() == TREASURY_SAFE,
            "stockController should be TREASURY_SAFE"
        );
        require(
            IStockFacet(DIAMOND).getMaxFeeToStockBps() == 0,
            "default production cap should be 0"
        );
        // feesController (DIAMOND_CONTROLLER) raises cap to 5000 bps for the smoke test
        IStockFacet(DIAMOND).setMaxFeeToStockBps(5000);
        if (IFeesFacet(DIAMOND).mintFee() == 0) {
            IFeesFacet(DIAMOND).setMintFee(2e16); // 2%
        }
        if (IFeesFacet(DIAMOND).burnBuyerFee() == 0) {
            IFeesFacet(DIAMOND).setBurnBuyerFee(2e16); // 2%
        }
        vmFork.stopPrank();

        // TREASURY_SAFE (stockController) exercises recovery config and authorizes keeper
        vmFork.startPrank(TREASURY_SAFE);
        configureExistingUpgrade(
            deployed.stockFacet,
            deployed.foundryFacet,
            deployed.swapAdapter
        );
        IStockFacet(DIAMOND).setStockKeeper(FORK_KEEPER, true);
        vmFork.stopPrank();

        // 2. Configure CRTVAI Retirement Vault for 100% GOOGLc (with keeper + 5% slippage floor)
        _configureCrtvaiForGOOGLc();

        // 3. Exercise live EIP-2612 mintWithPermit + burn fee routing into pendingFees
        uint256 accruedUsdc = _exerciseMintWithPermitAndBurn();

        // 4. Live B20 GOOGLc BUY -> PARTIAL SELL -> POLICY-BLOCK REVERT -> ELIGIBLE WITHDRAW
        _exerciseLiveGOOGLcSmokeTest(accruedUsdc);
    }

    function _configureCrtvaiForGOOGLc() internal {
        address[] memory basket = new address[](1);
        basket[0] = BASE_GOOGLC;
        uint16[] memory weights = new uint16[](1);
        weights[0] = 10_000;

        vmFork.prank(CRTVAI_OWNER);
        IStockFacet(DIAMOND).configureStockStrategy(
            CRTVAI_METOKEN,
            IStockFacet.StockStrategyMode.RETIREMENT_VAULT,
            5000, // 50% of protocol mint/burn fees
            500, // 5% max slippage enforced against live Chainlink GOOGLc/USD + Base Sequencer feed
            true, // enable keeper execution
            ELIGIBLE_WALLET,
            basket,
            weights
        );
    }

    function _exerciseMintWithPermitAndBurn() internal returns (uint256) {
        uint256 fanPk = 0xA11CE;
        address fan = vmFork.addr(fanPk);
        uint256 deposit = 500 * 1e6;
        vmFork.prank(BASE_USDC_WHALE);
        IERC20(BASE_USDC).transfer(fan, deposit);

        uint256 permitDeadline = block.timestamp + 300;
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                IUSDCBase(BASE_USDC).DOMAIN_SEPARATOR(),
                keccak256(
                    abi.encode(
                        PERMIT_TYPEHASH,
                        fan,
                        HUB2_VAULT,
                        deposit,
                        IUSDCBase(BASE_USDC).nonces(fan),
                        permitDeadline
                    )
                )
            )
        );
        (uint8 v, bytes32 r, bytes32 sSig) = vmFork.sign(fanPk, digest);

        uint256 vaultAccruedBefore = IVaultView(HUB2_VAULT).accruedFees(BASE_USDC);

        vmFork.prank(fan);
        uint256 minted = IFoundryFacet(DIAMOND).mintWithPermit(
            CRTVAI_METOKEN,
            deposit,
            fan,
            permitDeadline,
            v,
            r,
            sSig
        );
        require(minted > 0, "fork mintWithPermit failed");

        uint256 pendingAfterMint = IStockFacet(DIAMOND).getPendingStockFees(
            CRTVAI_METOKEN,
            BASE_USDC
        );
        require(pendingAfterMint == 5 * 1e6, "50% of 2% mintFee should be 5 USDC");
        require(
            IVaultView(HUB2_VAULT).accruedFees(BASE_USDC) - vaultAccruedBefore ==
                5 * 1e6,
            "vault should keep 50% of mintFee"
        );

        vmFork.prank(fan);
        IFoundryFacet(DIAMOND).burn(CRTVAI_METOKEN, minted / 2, fan);

        uint256 pendingAfterBurn = IStockFacet(DIAMOND).getPendingStockFees(
            CRTVAI_METOKEN,
            BASE_USDC
        );
        require(pendingAfterBurn > pendingAfterMint, "burn fee not routed");
        return pendingAfterBurn;
    }

    function _exerciseLiveGOOGLcSmokeTest(uint256 usdcToConvert) internal {
        uint256 googlBought = _buyGOOGLc(usdcToConvert);
        (uint256 remainingAmount, uint256 expectedCostBasis) = _partialSellGOOGLc(
            googlBought,
            usdcToConvert
        );
        _verifyPolicyBlockAndWithdraw(remainingAmount, expectedCostBasis);
    }

    function _buyGOOGLc(uint256 usdcToConvert)
        internal
        returns (uint256 googlBought)
    {
        IStockFacet stock = IStockFacet(DIAMOND);
        (, int256 googlPrice, , , ) = IAggregatorV3(BASE_GOOGLC_FEED)
            .latestRoundData();
        // USDC (6 dec) -> GOOGLc (8 dec), feed (8 dec): expected = usdc * 1e10 / googlPrice
        uint256 expectedGoogl = (usdcToConvert * 1e10) / uint256(googlPrice);
        uint256 minGooglOut = (expectedGoogl * 9550) / 10_000;

        vmFork.prank(FORK_KEEPER);
        googlBought = stock.executeStockConversion(
            IStockFacet.ConversionParams({
                meToken: CRTVAI_METOKEN,
                assetIn: BASE_USDC,
                amountIn: usdcToConvert,
                stockOut: BASE_GOOGLC,
                adapter: deployed.swapAdapter,
                minStockOut: minGooglOut,
                deadline: block.timestamp + 300,
                swapData: abi.encode(GOOGLC_USDC_FEE)
            })
        );
        require(googlBought >= minGooglOut, "live GOOGLc buy < minGooglOut");
        require(
            IERC20(BASE_USDC).balanceOf(deployed.swapAdapter) == 0,
            "USDC stranded in adapter"
        );

        IStockFacet.StockPositionView memory posAfterBuy = stock
            .getCreatorStockPosition(CRTVAI_METOKEN, BASE_GOOGLC);
        require(posAfterBuy.rawBalance == googlBought, "rawBalance mismatch");
        require(posAfterBuy.costBasisAsset == BASE_USDC, "costBasisAsset mismatch");
        require(posAfterBuy.costBasis == usdcToConvert, "costBasis mismatch");
        require(
            posAfterBuy.currentMultiplier == IB20Asset(BASE_GOOGLC).multiplier() &&
                posAfterBuy.currentMultiplier > 1e18,
            "live GOOGLc multiplier mismatch"
        );
        require(
            posAfterBuy.scaledBalance > posAfterBuy.rawBalance,
            "scaledBalance should exceed rawBalance"
        );
    }

    function _partialSellGOOGLc(uint256 googlBought, uint256 usdcToConvert)
        internal
        returns (uint256 remainingAmount, uint256 costBasisAfterSell)
    {
        IStockFacet stock = IStockFacet(DIAMOND);
        uint256 sellAmount = (googlBought * 4000) / 10_000;
        remainingAmount = googlBought - sellAmount;
        uint256 ownerUsdcBefore = IERC20(BASE_USDC).balanceOf(CRTVAI_OWNER);

        vmFork.prank(CRTVAI_OWNER);
        uint256 usdcBack = stock.liquidateStock(
            IStockFacet.LiquidationParams({
                meToken: CRTVAI_METOKEN,
                stockIn: BASE_GOOGLC,
                stockAmountIn: sellAmount,
                assetOut: BASE_USDC,
                adapter: deployed.swapAdapter,
                minAssetOut: (usdcToConvert * 3500) / 10_000,
                deadline: block.timestamp + 300,
                recipient: CRTVAI_OWNER,
                swapData: abi.encode(GOOGLC_USDC_FEE)
            })
        );
        require(usdcBack > 0, "live GOOGLc partial sell returned 0");
        require(
            IERC20(BASE_USDC).balanceOf(CRTVAI_OWNER) == ownerUsdcBefore + usdcBack,
            "owner did not receive liquidated USDC"
        );
        require(
            IERC20(BASE_GOOGLC).balanceOf(deployed.swapAdapter) == 0,
            "GOOGLc stranded in adapter"
        );

        IStockFacet.StockPositionView memory posAfterSell = stock
            .getCreatorStockPosition(CRTVAI_METOKEN, BASE_GOOGLC);
        require(posAfterSell.rawBalance == remainingAmount, "remaining rawBalance mismatch");
        require(posAfterSell.costBasis < usdcToConvert, "costBasis did not decrease");
        costBasisAfterSell = posAfterSell.costBasis;
    }

    function _verifyPolicyBlockAndWithdraw(
        uint256 remainingAmount,
        uint256 expectedCostBasis
    ) internal {
        IStockFacet stock = IStockFacet(DIAMOND);

        // --- C. POLICY-BLOCKED TRANSFER REVERTS & LEAVES BALANCE INTACT ---
        uint64 receiverPolicyId = IB20PolicyView(BASE_GOOGLC).policyId(
            IB20PolicyView(BASE_GOOGLC).TRANSFER_RECEIVER_POLICY()
        );
        address policyAdmin = IPolicyRegistry(POLICY_REGISTRY).policyAdmin(
            receiverPolicyId
        );
        require(policyAdmin != address(0), "policyAdmin == 0");

        address[] memory toBlock = new address[](1);
        toBlock[0] = BLOCKED_WALLET;
        vmFork.prank(policyAdmin);
        IPolicyRegistry(POLICY_REGISTRY).updateBlocklist(
            receiverPolicyId,
            true,
            toBlock
        );
        require(
            !IPolicyRegistry(POLICY_REGISTRY).isAuthorized(
                receiverPolicyId,
                BLOCKED_WALLET
            ),
            "BLOCKED_WALLET should be unauthorized"
        );

        vmFork.prank(CRTVAI_OWNER);
        vmFork.expectRevert();
        stock.withdrawStock(
            CRTVAI_METOKEN,
            BASE_GOOGLC,
            remainingAmount,
            BLOCKED_WALLET
        );

        // Verify position balance & costBasis remain completely intact after blocked revert
        IStockFacet.StockPositionView memory posAfterBlocked = stock
            .getCreatorStockPosition(CRTVAI_METOKEN, BASE_GOOGLC);
        require(
            posAfterBlocked.rawBalance == remainingAmount,
            "rawBalance altered after blocked revert"
        );
        require(
            posAfterBlocked.costBasis == expectedCostBasis,
            "costBasis altered after blocked revert"
        );

        // --- D. WITHDRAW REMAINING GOOGLc TO ELIGIBLE WALLET ---
        require(
            IPolicyRegistry(POLICY_REGISTRY).isAuthorized(
                receiverPolicyId,
                ELIGIBLE_WALLET
            ),
            "ELIGIBLE_WALLET should be authorized"
        );
        uint256 eligibleBefore = IERC20(BASE_GOOGLC).balanceOf(ELIGIBLE_WALLET);

        vmFork.prank(CRTVAI_OWNER);
        stock.withdrawStock(
            CRTVAI_METOKEN,
            BASE_GOOGLC,
            remainingAmount,
            address(0) // resolves to configured beneficiary (ELIGIBLE_WALLET)
        );

        require(
            IERC20(BASE_GOOGLC).balanceOf(ELIGIBLE_WALLET) ==
                eligibleBefore + remainingAmount,
            "eligible wallet did not receive GOOGLc"
        );
        require(
            stock.getCreatorStockPosition(CRTVAI_METOKEN, BASE_GOOGLC).rawBalance ==
                0,
            "position should be empty after full withdrawal"
        );
    }
}
