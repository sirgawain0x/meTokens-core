// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {StockFacet} from "../contracts/facets/StockFacet.sol";
import {StockDividendFacet} from "../contracts/facets/StockDividendFacet.sol";

interface VmDeployPhase2 {
    function startBroadcast() external;

    function stopBroadcast() external;
}

/// @title Phase 2 Step 1: Deploy Stateless StockFacet & StockDividendFacet on Base
/// @notice Deploys ONLY the 2 stateless facets (updated StockFacet + new StockDividendFacet).
///         Does NOT touch the live Diamond. Can be broadcast by any funded Base wallet.
///
/// Dry-run:
///   forge script script/DeployStockFacetPhase2Base.s.sol:DeployStockFacetPhase2Base \
///     --fork-url https://mainnet.base.org --hardfork base:Denim -vv
///
/// Broadcast (when ready):
///   forge script script/DeployStockFacetPhase2Base.s.sol:DeployStockFacetPhase2Base \
///     --rpc-url https://mainnet.base.org --broadcast --verify -vv
contract DeployStockFacetPhase2Base {
    struct Phase2Artifacts {
        address stockFacet;
        address stockDividendFacet;
    }

    VmDeployPhase2 internal constant vm =
        VmDeployPhase2(address(uint160(uint256(keccak256("hevm cheat code")))));

    function run() external returns (Phase2Artifacts memory deployed) {
        vm.startBroadcast();
        StockFacet stockImpl = new StockFacet();
        StockDividendFacet dividendImpl = new StockDividendFacet();
        vm.stopBroadcast();

        deployed = Phase2Artifacts({
            stockFacet: address(stockImpl),
            stockDividendFacet: address(dividendImpl)
        });
    }
}
