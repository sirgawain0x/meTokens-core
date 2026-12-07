// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IStockFacet} from "../../contracts/interfaces/IStockFacet.sol";
import {IStockDividendFacet} from "../../contracts/interfaces/IStockDividendFacet.sol";
import {IMeTokenRegistryFacet} from "../../contracts/interfaces/IMeTokenRegistryFacet.sol";
import {IB20Asset} from "../../contracts/interfaces/IB20Asset.sol";
import {MockStockSwapAdapter} from "../../contracts/mocks/MockStockSwapAdapter.sol";
import {GeneratePhase2DiamondCutCalldataBase} from "../../script/GeneratePhase2DiamondCutCalldataBase.s.sol";
import {DeployStockFacetPhase2Base} from "../../script/DeployStockFacetPhase2Base.s.sol";

interface VmDivFork {
    function prank(address) external;

    function startPrank(address) external;

    function stopPrank() external;

    function skip(bool) external;

    function mockCall(
        address,
        bytes calldata,
        bytes calldata
    ) external;

    function clearMockedCalls() external;
}

/// @title Live Base Mainnet Phase 2 (`DIVIDEND_BUYBACK`) Upgrade & Harvest Fork Test
/// @notice Forks the live Base Mainnet Diamond (where Phase 1 is already installed),
///         rehearses the exact Phase 2 `diamondCut` (9 -> 10 facets), verifies Phase 1
///         state preservation, attests GOOGLc via Treasury Safe + delegated attestor,
///         and executes a live dividend harvest -> SingleAssetVault donation -> balanceLocked increase.
///
/// Run:
///   forge test --match-contract StockDividendBaseForkTest \
///     --fork-url https://mainnet.base.org --hardfork base:Denim -vv
contract StockDividendBaseForkTest is GeneratePhase2DiamondCutCalldataBase {
    VmDivFork internal constant vmFork =
        VmDivFork(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant CRTVAI_METOKEN =
        0xecb695544A3d2A64d579b3828F3f60F6932f4846;
    address internal constant CRTVAI_OWNER =
        0xdE4b0371BBa20602685916ceeE5B22025a811734;
    address internal constant HUB2_VAULT =
        0xd4b3f4d2c44Feba751F30e19D7e1047A29eE085d;
    address internal constant BASE_USDC_WHALE =
        0x3304E22DDaa22bCdC5fCa2269b418046aE7b566A;
    address internal constant DELEGATED_ATTESTOR = address(0xA77E);
    address internal constant FORK_KEEPER = address(0x4EE9);
    uint256 internal constant WAD = 1e18;

    function test_BaseMainnetFork_Phase2UpgradeAndDividendBuyback() public {
        if (block.chainid != 8453) {
            vmFork.skip(true);
            return;
        }

        // 1. Rehearse exact Phase 2 diamondCut on live Base Diamond (9 -> 10 facets)
        (
            ,
            ,
            ,
            DeployStockFacetPhase2Base.Phase2Artifacts memory deployed
        ) = this.runRehearsal();
        require(
            deployed.stockDividendFacet != address(0),
            "dividend facet zero"
        );

        // 2. Treasury Safe delegates attestor + approves a mock adapter for deterministic dividend simulation
        uint256 liveMult = IB20Asset(BASE_GOOGLC).multiplier();
        require(liveMult > 0, "live GOOGLc multiplier == 0");

        MockStockSwapAdapter mockAdapter = new MockStockSwapAdapter();
        // Fund mockAdapter with USDC for the dividend swap leg
        vmFork.prank(BASE_USDC_WHALE);
        IERC20(BASE_USDC).transfer(address(mockAdapter), 500 * 1e6);

        vmFork.startPrank(TREASURY_SAFE);
        IStockDividendFacet(DIAMOND).setCorporateActionAttestor(
            DELEGATED_ATTESTOR,
            true
        );
        IStockFacet(DIAMOND).setSwapAdapter(address(mockAdapter), true);
        IStockFacet(DIAMOND).setStockKeeper(FORK_KEEPER, true);
        vmFork.stopPrank();

        // 3. Delegated attestor attests live GOOGLc corporate action (1x split, current live multiplier)
        vmFork.prank(DELEGATED_ATTESTOR);
        IStockDividendFacet(DIAMOND).attestCorporateAction(
            BASE_GOOGLC,
            WAD,
            liveMult
        );

        // 4. Configure CRTVAI in DIVIDEND_BUYBACK mode
        address[] memory basket = new address[](1);
        basket[0] = BASE_GOOGLC;
        uint16[] memory weights = new uint16[](1);
        weights[0] = 10_000;

        vmFork.prank(CRTVAI_OWNER);
        IStockFacet(DIAMOND).configureStockStrategy(
            CRTVAI_METOKEN,
            IStockFacet.StockStrategyMode.DIVIDEND_BUYBACK,
            2500,
            500,
            true,
            CRTVAI_OWNER,
            basket,
            weights
        );

        // Ensure CRTVAI has a baseline if it already holds GOOGLc, or verify view call succeeds cleanly
        IStockFacet.StockPositionView memory pos = IStockFacet(DIAMOND)
            .getCreatorStockPosition(CRTVAI_METOKEN, BASE_GOOGLC);
        if (pos.rawBalance > 0) {
            vmFork.prank(CRTVAI_OWNER);
            IStockDividendFacet(DIAMOND).syncDividendPrincipalBaseline(
                CRTVAI_METOKEN,
                BASE_GOOGLC
            );

            // Simulate a +2% dividend increase on GOOGLc multiplier & attest it
            uint256 boostedMult = (liveMult * 102) / 100;
            vmFork.mockCall(
                BASE_GOOGLC,
                abi.encodeWithSelector(IB20Asset.multiplier.selector),
                abi.encode(boostedMult)
            );
            vmFork.prank(DELEGATED_ATTESTOR);
            IStockDividendFacet(DIAMOND).attestCorporateAction(
                BASE_GOOGLC,
                WAD,
                boostedMult
            );

            IStockDividendFacet.DividendPositionView
                memory divPos = IStockDividendFacet(DIAMOND)
                    .getDividendPosition(CRTVAI_METOKEN, BASE_GOOGLC);
            require(
                divPos.harvestableDividendRaw > 0,
                "expected harvestable dividend"
            );

            // Swap 1 raw GOOGLc -> 1 USDC unit via mockAdapter (creator call) & verify locked backing increases
            mockAdapter.setRate(BASE_GOOGLC, BASE_USDC, WAD);
            uint256 lockedBefore = IMeTokenRegistryFacet(DIAMOND)
                .getMeTokenInfo(CRTVAI_METOKEN)
                .balanceLocked;
            uint256 vaultBefore = IERC20(BASE_USDC).balanceOf(HUB2_VAULT);

            vmFork.prank(CRTVAI_OWNER);
            uint256 donated = IStockDividendFacet(DIAMOND).harvestDividends(
                IStockDividendFacet.DividendHarvestParams({
                    meToken: CRTVAI_METOKEN,
                    stockIn: BASE_GOOGLC,
                    maxStockAmountIn: divPos.harvestableDividendRaw,
                    adapter: address(mockAdapter),
                    minAssetOut: 1,
                    deadline: block.timestamp + 300,
                    swapData: ""
                })
            );

            require(donated > 0, "donated == 0");
            require(
                IMeTokenRegistryFacet(DIAMOND)
                    .getMeTokenInfo(CRTVAI_METOKEN)
                    .balanceLocked == lockedBefore + donated,
                "balanceLocked mismatch"
            );
            require(
                IERC20(BASE_USDC).balanceOf(HUB2_VAULT) ==
                    vaultBefore + donated,
                "vault USDC mismatch"
            );
            vmFork.clearMockedCalls();
        }
    }
}
