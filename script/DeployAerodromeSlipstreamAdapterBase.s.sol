// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {AerodromeSlipstreamStockSwapAdapter} from "../contracts/adapters/AerodromeSlipstreamStockSwapAdapter.sol";

interface VmDeployAero {
    function startBroadcast() external;

    function stopBroadcast() external;
}

interface ISlipstreamRouterFactory {
    function factory() external view returns (address);
}

/// @title Deploy Stateless Aerodrome Slipstream Stock Swap Adapter on Base Mainnet
/// @notice Deploys ONLY the stateless adapter wired to Dromos / Aero Slipstream SwapRouter
///         (0x9Ee35Bf1bd69a03c6F0393582030fCe8Bb93D418 -> CLFactory 0x9CB220581b91b0C83223012FE69688b92aD07a76),
///         which routes all 13 Coinbase B20/USDC tickSpacing=10 pools on Base.
///         Does NOT touch the live Diamond; approve the deployed address via Treasury Safe
///         `setSwapAdapter(adapter, true)`.
///
/// Dry-run:
///   forge script script/DeployAerodromeSlipstreamAdapterBase.s.sol:DeployAerodromeSlipstreamAdapterBase \
///     --rpc-url https://mainnet.base.org -vv
///
/// Broadcast + verify:
///   forge script script/DeployAerodromeSlipstreamAdapterBase.s.sol:DeployAerodromeSlipstreamAdapterBase \
///     --rpc-url https://mainnet.base.org --broadcast --verify -vv
contract DeployAerodromeSlipstreamAdapterBase {
    VmDeployAero internal constant vm =
        VmDeployAero(address(uint160(uint256(keccak256("hevm cheat code")))));

    address public constant BASE_DROMOS_SLIPSTREAM_ROUTER =
        0x9Ee35Bf1bd69a03c6F0393582030fCe8Bb93D418;
    address public constant BASE_AERO_B20_CL_FACTORY =
        0x9CB220581b91b0C83223012FE69688b92aD07a76;

    function run() external returns (address adapter) {
        require(
            ISlipstreamRouterFactory(BASE_DROMOS_SLIPSTREAM_ROUTER).factory() ==
                BASE_AERO_B20_CL_FACTORY,
            "unexpected slipstream factory"
        );

        vm.startBroadcast();
        AerodromeSlipstreamStockSwapAdapter deployed = new AerodromeSlipstreamStockSwapAdapter(
                BASE_DROMOS_SLIPSTREAM_ROUTER
            );
        vm.stopBroadcast();

        adapter = address(deployed);
    }
}
