// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {StockFacet} from "../contracts/facets/StockFacet.sol";
import {FoundryFacet} from "../contracts/facets/FoundryFacet.sol";
import {UniswapV3StockSwapAdapter} from "../contracts/adapters/UniswapV3StockSwapAdapter.sol";
import {StockFacetInit, UpgradeStockFacetBase} from "./UpgradeStockFacetBase.s.sol";

interface VmDeploy {
    function startBroadcast() external;
    function stopBroadcast() external;
}

/// @title Step 1: Deploy Stateless StockFacet Upgrade Implementations on Base
/// @notice Deploys ONLY the 4 stateless contracts (StockFacet, FoundryFacet,
///         UniswapV3StockSwapAdapter, StockFacetInit). Does NOT touch the live Diamond.
///         Can be broadcast by any funded Base deployer wallet.
///
/// Dry-run:
///   forge script script/DeployStockFacetImplsBase.s.sol:DeployStockFacetImplsBase \
///     --fork-url https://mainnet.base.org --hardfork base:Denim -vv
///
/// Broadcast (when ready):
///   forge script script/DeployStockFacetImplsBase.s.sol:DeployStockFacetImplsBase \
///     --rpc-url https://mainnet.base.org --broadcast --verify -vv
contract DeployStockFacetImplsBase {
    address public constant BASE_SWAP_ROUTER02 = 0x2626664c2603336E57B271c5C0b26F421741e481;

    VmDeploy internal constant vm =
        VmDeploy(address(uint160(uint256(keccak256("hevm cheat code")))));

    function run()
        external
        returns (UpgradeStockFacetBase.UpgradeArtifacts memory deployed)
    {
        vm.startBroadcast();
        StockFacet stockImpl = new StockFacet();
        FoundryFacet foundryImpl = new FoundryFacet();
        UniswapV3StockSwapAdapter v3Adapter = new UniswapV3StockSwapAdapter(
            BASE_SWAP_ROUTER02
        );
        StockFacetInit initContract = new StockFacetInit();
        vm.stopBroadcast();

        deployed = UpgradeStockFacetBase.UpgradeArtifacts({
            stockFacet: address(stockImpl),
            foundryFacet: address(foundryImpl),
            swapAdapter: address(v3Adapter),
            initContract: address(initContract)
        });
    }
}
