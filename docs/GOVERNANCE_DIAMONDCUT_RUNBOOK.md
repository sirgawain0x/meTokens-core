# Base Mainnet Governance `diamondCut` Runbook (`StockFacet` Dark Install — `0` bps)

This runbook documents the **2-step governance flow** to install `StockFacet` and upgraded `FoundryFacet` on the live Base Mainnet meTokens Diamond (`0xba5502db2aC2cBff189965e991C07109B14eB3f5`) with `maxFeeToStockBps = 0` (fee diversion disabled initially).

## Verified Live Base Mainnet Addresses
| Role | Address |
| :--- | :--- |
| meTokens Diamond | `0xba5502db2aC2cBff189965e991C07109B14eB3f5` |
| `diamondController` / `feesController` (signs `diamondCut`) | `0x1Fde40a4046Eda0cA0539Dd6c77ABF8933B94260` |
| `stockController` (Treasury Safe multisig — set atomically in `StockFacetInit`) | `0xf46F1BA19A9280F752a451d0973b047D81c63D70` |
| Legacy `FoundryFacet` (pre-cut) | `0xA360aeb1C0915E1ebb5F83c533d94ae2EB827Ea8` |
| Base `USDC` | `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913` |
| Base Uniswap V3 `SwapRouter02` | `0x2626664c2603336E57B271c5C0b26F421741e481` |
| Base L2 Sequencer Uptime Feed | `0xBCF85224fc0756B9Fa45aA7892530B47e10b6433` |
| Coinbase B20 `GOOGLc` | `0xb2000000000000000000002D0BA3164cc74f58B7` |
| Chainlink `GOOGLc / USD` Total-Return Feed | `0x5bF49E0ffA937CE2FfF033c739aD7C634c4D34F2` |

## Signer Roles & Verification Notes
- **`0x1Fde40a4046Eda0cA0539Dd6c77ABF8933B94260`** (`diamondController` & `feesController`): Retains upgrade (`diamondCut`) and fee-cap (`setMaxFeeToStockBps`) authority.
- **`0xf46F1BA19A9280F752a451d0973b047D81c63D70`** (2-of-2 Treasury Safe, no enabled modules): Receives `stockController` authority atomically inside `StockFacetInit` for ongoing StockFacet administration (stock/stable/adapter/keeper registries, pause, sequencer feed). Note: fork tests impersonate the Safe to verify authorization; test a real 2-of-2 Safe signature flow on Base before raising `maxFeeToStockBps` above `0`.
- **Bytecode verification:** Step 2 (`GenerateDiamondCutCalldataBase.runCalldata()`) verifies exact `extcodehash` parity for all 4 deployed contracts against the reviewed local build, including `UniswapV3StockSwapAdapter.swapRouter() == BASE_SWAP_ROUTER02`.

---

## Step 1: Deploy the 4 Stateless Contracts (No Diamond State Changes)

Any funded Base wallet can deploy `StockFacet`, `FoundryFacet`, `UniswapV3StockSwapAdapter`, and `StockFacetInit`.

```bash
# Dry-run first
forge script script/DeployStockFacetImplsBase.s.sol:DeployStockFacetImplsBase \
  --fork-url https://mainnet.base.org --hardfork base:Denim -vv

# Broadcast & verify on Basescan when ready
forge script script/DeployStockFacetImplsBase.s.sol:DeployStockFacetImplsBase \
  --rpc-url https://mainnet.base.org --broadcast --verify -vv
```

Record the 4 deployed addresses: `STOCK_FACET`, `FOUNDRY_FACET`, `SWAP_ADAPTER`, and `INIT_CONTRACT`.

---

## Step 2: Generate & Fork-Verify Exact `0`-bps `diamondCut` Calldata

This command **never broadcasts**. It verifies live bytecode at all 4 deployed addresses, checks the 8-facet pre-cut `DiamondLoupeFacet` baseline, simulates executing the exact raw calldata as `0x1Fde40a4046Eda0cA0539Dd6c77ABF8933B94260`, verifies the 9-facet post-cut state and `getMaxFeeToStockBps() == 0`, and prints the exact `diamondCutCalldata` hex payload.

```bash
STOCK_FACET=0x... \
FOUNDRY_FACET=0x... \
SWAP_ADAPTER=0x... \
INIT_CONTRACT=0x... \
MAX_FEE_TO_STOCK_BPS=0 \
forge script script/GenerateDiamondCutCalldataBase.s.sol:GenerateDiamondCutCalldataBase \
  --sig "runCalldata()" \
  --fork-url https://mainnet.base.org --hardfork base:Denim -vv
```

---

## Step 3: Sign & Submit Governance `diamondCut` (`0x1Fde40a4046Eda0cA0539Dd6c77ABF8933B94260`)

Submit the single atomic transaction with:
- **To:** `0xba5502db2aC2cBff189965e991C07109B14eB3f5`
- **Value:** `0`
- **Data:** `<diamondCutCalldata from Step 2>`

```bash
# Example via cast (or paste To/Value/Data into Safe / hardware wallet signer):
cast send 0xba5502db2aC2cBff189965e991C07109B14eB3f5 "<diamondCutCalldata>" \
  --rpc-url https://mainnet.base.org --ledger # or --interactive
```

---

## Step 4: Post-Cut Verification on Base Mainnet

```bash
RPC="https://mainnet.base.org"
DIAMOND="0xba5502db2aC2cBff189965e991C07109B14eB3f5"

# 1. Confirm 9 facets (StockFacet added, FoundryFacet replaced)
cast call $DIAMOND "facets()((address,bytes4[])[])" --rpc-url $RPC

# 2. Confirm Treasury Safe is stockController & 0 bps dark-install fee cap
cast call $DIAMOND "getStockController()(address)" --rpc-url $RPC
cast call $DIAMOND "getMaxFeeToStockBps()(uint16)" --rpc-url $RPC

# 3. Confirm Base Sequencer Uptime Feed & GOOGLc config
cast call $DIAMOND "getSequencerUptimeFeed()(address,uint256)" --rpc-url $RPC
cast call $DIAMOND "getStockAssetConfig(address)(bool,uint8,address)" 0xb2000000000000000000002D0BA3164cc74f58B7 --rpc-url $RPC
```

## Step 5 (Later): Enable Fee Diversion After Live Verification

Once live trading and a small manual `GOOGLc` smoke test are verified on Base Mainnet, `feesController` (`0x1Fde40a4046Eda0cA0539Dd6c77ABF8933B94260`) can enable fee routing by calling:
```bash
# Example: set maxFeeToStockBps to 2500 (25%)
cast send 0xba5502db2aC2cBff189965e991C07109B14eB3f5 "setMaxFeeToStockBps(uint16)" 2500 \
  --rpc-url https://mainnet.base.org --ledger
```
