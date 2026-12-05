// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IDiamondCutFacet} from "../contracts/interfaces/IDiamondCutFacet.sol";
import {IStockFacet} from "../contracts/interfaces/IStockFacet.sol";
import {StockFacet} from "../contracts/facets/StockFacet.sol";
import {FoundryFacet} from "../contracts/facets/FoundryFacet.sol";
import {UniswapV3StockSwapAdapter} from "../contracts/adapters/UniswapV3StockSwapAdapter.sol";
import {StockFacetInit, UpgradeStockFacetBase} from "./UpgradeStockFacetBase.s.sol";

interface VmCalldata {
    function envAddress(string calldata name) external view returns (address);
    function envOr(string calldata name, uint256 defaultValue)
        external
        view
        returns (uint256);
    function envOr(string calldata name, bool defaultValue)
        external
        view
        returns (bool);
    function prank(address) external;
}

/// @title Step 2: Generate & Verify Governance `diamondCut` Calldata for Base Mainnet
/// @notice Builds the exact `IDiamondCutFacet.diamondCut(cuts, initContract, initData)` calldata
///         for `DIAMOND_CONTROLLER` (0x1Fde40a4046Eda0cA0539Dd6c77ABF8933B94260) on Base Diamond
///         (0xba5502db2aC2cBff189965e991C07109B14eB3f5), defaulting `MAX_FEE_TO_STOCK_BPS` to `0`.
///
///         When run against a Base Mainnet fork (`--fork-url https://mainnet.base.org --hardfork base:Denim`):
///         1. Verifies all 4 deployed addresses have live bytecode (`extcodesize > 0`).
///         2. Verifies the 8-facet pre-cut DiamondLoupe baseline.
///         3. Simulates the exact raw calldata via `call` as `DIAMOND_CONTROLLER`.
///         4. Verifies the 9-facet post-cut DiamondLoupe state and exact `getMaxFeeToStockBps()`.
///         5. Returns the exact `target` and `calldataBytes` (never broadcasts).
///
/// Usage:
///   STOCK_FACET=0x... FOUNDRY_FACET=0x... SWAP_ADAPTER=0x... INIT_CONTRACT=0x... \
///   MAX_FEE_TO_STOCK_BPS=0 \
///   forge script script/GenerateDiamondCutCalldataBase.s.sol:GenerateDiamondCutCalldataBase \
///     --fork-url https://mainnet.base.org --hardfork base:Denim -vv
contract GenerateDiamondCutCalldataBase is UpgradeStockFacetBase {
    VmCalldata internal constant vmData =
        VmCalldata(address(uint160(uint256(keccak256("hevm cheat code")))));

    function encodeGovernanceCalldata(
        address stockFacet,
        address foundryFacet,
        address swapAdapter,
        address initContract,
        uint16 maxFeeToStockBps
    ) public pure returns (bytes memory diamondCutCalldata, bytes memory initData) {
        initData = abi.encodeWithSelector(
            StockFacetInit.init.selector,
            StockFacetInit.InitArgs({
                stockController: TREASURY_SAFE,
                sequencerUptimeFeed: BASE_SEQUENCER_FEED,
                sequencerGracePeriod: 1 hours,
                stableAsset: BASE_USDC,
                stableDecimals: 6,
                stockAsset: BASE_GOOGLC,
                stockDecimals: 8,
                stockPriceFeed: BASE_GOOGLC_FEED,
                swapAdapter: swapAdapter,
                maxFeeToStockBps: maxFeeToStockBps
            })
        );

        diamondCutCalldata = abi.encodeWithSelector(
            IDiamondCutFacet.diamondCut.selector,
            buildCuts(stockFacet, foundryFacet),
            initContract,
            initData
        );
    }

    function _codeHash(address account) internal view returns (bytes32 h) {
        assembly {
            h := extcodehash(account)
        }
    }

    /// @notice Verifies that all 4 deployed addresses match the exact compiled runtime bytecode
    ///         of the reviewed build (including the adapter's immutable BASE_SWAP_ROUTER02).
    function _assertExactBytecodes(
        address stockFacet,
        address foundryFacet,
        address swapAdapter,
        address initContract
    ) internal {
        require(
            _codeHash(stockFacet) == _codeHash(address(new StockFacet())),
            "STOCK_FACET bytecode mismatch"
        );
        require(
            _codeHash(foundryFacet) == _codeHash(address(new FoundryFacet())),
            "FOUNDRY_FACET bytecode mismatch"
        );
        require(
            _codeHash(swapAdapter) ==
                _codeHash(address(new UniswapV3StockSwapAdapter(BASE_SWAP_ROUTER02))),
            "SWAP_ADAPTER bytecode mismatch"
        );
        require(
            address(UniswapV3StockSwapAdapter(swapAdapter).swapRouter()) ==
                BASE_SWAP_ROUTER02,
            "SWAP_ADAPTER router mismatch"
        );
        require(
            _codeHash(initContract) == _codeHash(address(new StockFacetInit())),
            "INIT_CONTRACT bytecode mismatch"
        );
    }

    /// @notice Generates and fork-verifies exact governance `diamondCut` calldata (no broadcast).
    function runCalldata()
        external
        returns (
            address target,
            uint256 value,
            bytes memory diamondCutCalldata,
            uint16 maxFeeToStockBps
        )
    {
        address stockFacet = vmData.envAddress("STOCK_FACET");
        address foundryFacet = vmData.envAddress("FOUNDRY_FACET");
        address swapAdapter = vmData.envAddress("SWAP_ADAPTER");
        address initContract = vmData.envAddress("INIT_CONTRACT");
        uint256 cap = vmData.envOr("MAX_FEE_TO_STOCK_BPS", uint256(0));
        require(cap <= 10_000, "maxFeeToStockBps > 100%");
        maxFeeToStockBps = uint16(cap);

        _assertExactBytecodes(
            stockFacet,
            foundryFacet,
            swapAdapter,
            initContract
        );

        assertPreCutBaseline();

        (diamondCutCalldata, ) = encodeGovernanceCalldata(
            stockFacet,
            foundryFacet,
            swapAdapter,
            initContract,
            maxFeeToStockBps
        );

        // Simulate executing the exact raw calldata as DIAMOND_CONTROLLER on the fork
        vmData.prank(DIAMOND_CONTROLLER);
        (bool ok, bytes memory ret) = DIAMOND.call(diamondCutCalldata);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }

        assertPostCutState(
            UpgradeArtifacts({
                stockFacet: stockFacet,
                foundryFacet: foundryFacet,
                swapAdapter: swapAdapter,
                initContract: initContract
            })
        );
        require(
            IStockFacet(DIAMOND).getStockController() == TREASURY_SAFE,
            "post-cut stockController mismatch"
        );
        require(
            IStockFacet(DIAMOND).getMaxFeeToStockBps() == maxFeeToStockBps,
            "post-cut maxFeeToStockBps mismatch"
        );
        require(
            IStockFacet(DIAMOND).isSwapAdapterApproved(swapAdapter),
            "post-cut adapter not approved"
        );
        require(
            IStockFacet(DIAMOND).getStockAssetConfig(BASE_GOOGLC).active,
            "post-cut GOOGLc not active"
        );

        target = DIAMOND;
        value = 0;
    }

    /// @notice Full 2-step dry-run rehearsal on a Base fork: deploys the 4 stateless contracts,
    ///         encodes the exact raw `diamondCut` calldata (defaulting to 0 bps), simulates executing
    ///         that raw calldata as `DIAMOND_CONTROLLER`, and verifies post-cut state.
    function runRehearsal()
        external
        returns (
            address target,
            uint256 value,
            bytes memory diamondCutCalldata,
            uint16 maxFeeToStockBps,
            UpgradeArtifacts memory deployed
        )
    {
        uint256 cap = vmData.envOr("MAX_FEE_TO_STOCK_BPS", uint256(0));
        require(cap <= 10_000, "maxFeeToStockBps > 100%");
        maxFeeToStockBps = uint16(cap);

        assertPreCutBaseline();

        deployed = UpgradeArtifacts({
            stockFacet: address(new StockFacet()),
            foundryFacet: address(new FoundryFacet()),
            swapAdapter: address(new UniswapV3StockSwapAdapter(BASE_SWAP_ROUTER02)),
            initContract: address(new StockFacetInit())
        });

        _assertExactBytecodes(
            deployed.stockFacet,
            deployed.foundryFacet,
            deployed.swapAdapter,
            deployed.initContract
        );

        (diamondCutCalldata, ) = encodeGovernanceCalldata(
            deployed.stockFacet,
            deployed.foundryFacet,
            deployed.swapAdapter,
            deployed.initContract,
            maxFeeToStockBps
        );

        vmData.prank(DIAMOND_CONTROLLER);
        (bool ok, bytes memory ret) = DIAMOND.call(diamondCutCalldata);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }

        assertPostCutState(deployed);
        require(
            IStockFacet(DIAMOND).getStockController() == TREASURY_SAFE,
            "post-cut stockController mismatch"
        );
        require(
            IStockFacet(DIAMOND).getMaxFeeToStockBps() == maxFeeToStockBps,
            "post-cut maxFeeToStockBps mismatch"
        );
        require(
            IStockFacet(DIAMOND).isSwapAdapterApproved(deployed.swapAdapter),
            "post-cut adapter not approved"
        );
        require(
            IStockFacet(DIAMOND).getStockAssetConfig(BASE_GOOGLC).active,
            "post-cut GOOGLc not active"
        );

        target = DIAMOND;
        value = 0;
    }
}
