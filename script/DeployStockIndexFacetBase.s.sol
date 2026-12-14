// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {StockFacet} from "../contracts/facets/StockFacet.sol";
import {StockIndexFacet} from "../contracts/facets/StockIndexFacet.sol";

interface VmDeployPhase3 {
    function startBroadcast() external;

    function stopBroadcast() external;
}

/// @title Phase 3 Step 1: Deploy Stateless StockFacet & StockIndexFacet on Base
/// @notice Deploys the updated StockFacet (gating legacy keeper path from HYBRID_INDEX
///         and tracking held stocks) plus the new StockIndexFacet. Does NOT touch the Diamond.
///
/// Dry-run:
///   forge script script/DeployStockIndexFacetBase.s.sol:DeployStockIndexFacetBase \
///     --fork-url https://mainnet.base.org --hardfork base:Denim -vv
///
/// Broadcast:
///   forge script script/DeployStockIndexFacetBase.s.sol:DeployStockIndexFacetBase \
///     --rpc-url https://mainnet.base.org --broadcast --verify --interactive -vv
contract DeployStockIndexFacetBase {
    struct Phase3Artifacts {
        address stockFacet;
        address stockIndexFacet;
    }

    VmDeployPhase3 internal constant vm =
        VmDeployPhase3(address(uint160(uint256(keccak256("hevm cheat code")))));

    function run() external returns (Phase3Artifacts memory deployed) {
        vm.startBroadcast();
        StockFacet stockImpl = new StockFacet();
        StockIndexFacet indexImpl = new StockIndexFacet();
        vm.stopBroadcast();

        deployed = Phase3Artifacts({
            stockFacet: address(stockImpl),
            stockIndexFacet: address(indexImpl)
        });
    }
}
