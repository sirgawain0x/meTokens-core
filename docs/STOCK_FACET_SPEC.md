# Modular `StockFacet` Architecture Specification (Base B20 Tokenized Stocks)

## 1. Overview & Design Goals

This specification defines a modular **ERC-2535 Diamond Facet** (`StockFacet`) for `meTokens-core` on **Base** that integrates Coinbase's **B20 Tokenized Stocks** (ERC-8056 scaled-multiplier equities such as `GOOGLc`, `TSLAc`, `RKTc`, etc.) without altering the safety or global accessibility of stablecoin-backed ME tokens.

### Core Principles

1. **Stablecoins remain the bonding-curve floor:** `SingleAssetVault` + `FoundryFacet` continue backing ME tokens 1:1 with hub stablecoins (USDC, GHO, DAI, USDS). No double-volatility risk on the curve.
2. **Storage-safe live upgrade:** `StockFacet` uses an isolated Diamond Storage slot (`keccak256("metokens.stock.storage.v1")`), completely separate from `AppStorage` at slot `0`.
3. **Reg S compliance isolation:** B20 tokens enforce transfer-scoped compliance policies (non-US under Reg S). Fee routing in `LibFoundry` moves only the hub's stablecoin (`SingleAssetVault` → Diamond `pendingFees`) during `mint` / `mintWithPermit` / `burn`, so US fans never touch a B20 contract during bonding-curve trades.
4. **B20 Multiplier-native accounting:** B20 tokens use **8 decimals** and an **ERC-8056 onchain `multiplier()`** (`WAD = 1e18`) that reflects **both** stock splits and reinvested dividends. `StockFacet` stores raw ERC-20 balances (immune to rebasing bugs) and tracks `principalScaledBalances` across multi-tranche purchases, reporting `multiplierDeltaRaw` (combined corporate-action delta—not pure cash dividend yield without a separate split factor).
5. **DEX-agnostic, partial-fill-safe swap routing:** Swaps execute through allowlisted `IStockSwapAdapter` contracts (`UniswapV3StockSwapAdapter`) with endpoint validation, hop-by-hop multi-hop execution (reverting on partial intermediate hops), unspent input refunds, and exact-spend accounting.

### Base Mainnet Deployment

**Phase 1 (`RETIREMENT_VAULT`)** was installed on the [Base Mainnet diamond](https://basescan.org/address/0xba5502db2aC2cBff189965e991C07109B14eB3f5) via [upgrade transaction](https://basescan.org/tx/0x01cb5cf2fd890047443f1a10069a6e84db45c39b8a2dc8341513b8358df7cf17) (`StockFacet` + `FoundryFacet` replacement) at block `66256702`.

- The initial fee diversion cap was `0` bps. The live cap verified on December 4 & 6, 2026 was `2_500` bps (25% of eligible fees).
- The [2-of-2 Treasury Safe](https://basescan.org/address/0xf46F1BA19A9280F752a451d0973b047D81c63D70) holds the `stockController` role.
- The [diamond controller](https://basescan.org/address/0x1Fde40a4046Eda0cA0539Dd6c77ABF8933B94260) authorizes `diamondCut`.

**Phase 2 (`DIVIDEND_BUYBACK`)** is live on Base Mainnet (deployed from commit `fcc44e1`):

- **Deployed Facets (block `67136571`):**
  - Updated [`StockFacet`](https://basescan.org/address/0x5abbe823288C17532106704e7Eee7227304e0938): `0x5abbe823288C17532106704e7Eee7227304e0938` (tx `0x40fa754739906aa276e32dd763f1427f269e61f9fc5e96fa94765395b52daa94`)
  - New [`StockDividendFacet`](https://basescan.org/address/0xa06f2A8E1069381D6dd1f0795bDC78Bf7e715001): `0xa06f2A8E1069381D6dd1f0795bDC78Bf7e715001` (tx `0x8170957c96a1c22b115913d08bdafc835edc276d2b2219426e9621eed166540f`)
- **Governance `diamondCut` (block `67139581`):** [`0xf07483367d46685a909d818d2cca1eed26f848dd127fe65744b169efd59b0c8b`](https://basescan.org/tx/0xf07483367d46685a909d818d2cca1eed26f848dd127fe65744b169efd59b0c8b) — replaced 29 `StockFacet` selectors (`0x005d14ed` verified) and added 8 `StockDividendFacet` selectors (`0x153f48f8` verified) while preserving all Phase 1 settings (`stockController`, `2500` bps cap, active `GOOGLc` feed).
- **Treasury Safe `GOOGLc` Corporate-Action Attestation:** Safe multisig tx [`0x1e168a4ceac6d18136781c47aa10b1542e5a22e207a4415333d92d49a76febd8`](https://app.safe.global/transactions/tx?safe=base:0xf46F1BA19A9280F752a451d0973b047D81c63D70&id=multisig_0xf46F1BA19A9280F752a451d0973b047D81c63D70_0x1e168a4ceac6d18136781c47aa10b1542e5a22e207a4415333d92d49a76febd8)
  - `splitFactorWad`: `1000000000000000000` (`1e18`)
  - `maxVerifiedMultiplier`: `1000377118676784179`
  - `verifiedAt`: `1796619323`
- **Pending Phase 2 Verification:**
  - Stock Vault UI mode switch to `DIVIDEND_BUYBACK` (pending)
  - Existing position `syncDividendPrincipalBaseline` smoke test (pending)
  - First live keeper/CLI `harvestDividends` execution once the next verified `GOOGLc` dividend accrues (pending)

---

## 2. Three-Phase Modularity

| Phase       | Mode (`StockStrategyMode`) | Status                                        | Behavior                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| :---------- | :------------------------- | :-------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **Phase 1** | `RETIREMENT_VAULT`         | **Live on Base**                              | Creator configures a weighted B20 stock basket (up to 5 stocks, each weight > 0, sum = `10_000` bps), optional keeper opt-in + max slippage, and `feeToStockBps <= maxFeeToStockBps`. `basketWeightsBps` serve as **target allocation weights** for UI/off-chain keeper rebalancing; onchain `executeStockConversion` enforces basket membership (`weight > 0`), Chainlink oracle slippage floors, and Base sequencer health. `LibFoundry` routes the approved slice of `mint` / `mintWithPermit` / `burn` fees into `pendingFees[meToken][hubAsset]`, which converts into B20 stocks held in the creator's vault. Creators can withdraw B20 shares or liquidate back to stablecoins at any time. |
| **Phase 2** | `DIVIDEND_BUYBACK`         | **Live on Base (UI & first harvest pending)** | Sibling ERC-2535 facet sharing `LibStockStorage` (keeps `StockFacet` and `StockDividendFacet` both under EIP-170). Requires governance- or delegated-attestor-verified corporate-action split factor (`attestCorporateAction`) and explicit principal baseline (`syncDividendPrincipalBaseline` for existing Phase 1 positions). `harvestDividends` converts verified dividend-attributable B20 delta into the current hub stablecoin and routes 100% into `balanceLocked` via `IVault.handleDeposit` + `LibMeToken.updateBalanceLocked`, emitting both `Donate` and `DividendBuybackExecuted`.                                                                                                   |
| **Phase 3** | `HYBRID_INDEX`             | **Implemented (`StockIndexFacet`)**           | Sibling ERC-2535 facet sharing `LibStockStorage` (keeps all 3 stock facets under EIP-170; 2-cut Base `diamondCut` replaces `StockFacet` to gate legacy keeper conversions from `HYBRID_INDEX` and adds `StockIndexFacet`). Enforces 2–5 approved B20 stocks summing to `10_000` bps, `targetStockBps` (`1..10_000`) with strict cash-reserve + post-buy target checks, `driftThresholdBps`, `rebalanceCooldown`, and `trackedStocks` valuation for removed holdings until exited. Hubs remain 100% stablecoin-backed.                                                                                                                                                                             |

---

## 3. Diamond Storage Layout (`LibStockStorage.sol`)

Storage slot: `keccak256("metokens.stock.storage.v1")`.

- **`stockController`**: Governance address for B20 assets, stablecoins, swap adapters, keepers, pause, oracle staleness, and sequencer uptime feed.
- **`paused`**: Global circuit breaker for funding/conversions/config (withdrawals and liquidations remain enabled).
- **`maxFeeToStockBps`**: Governance cap on protocol fee diversion (defaults to `0`, settable **only** by `onlyFeesController`, dynamically clamped in `computeStockFeeSplit`).
- **`maxOracleStaleness`** & **`sequencerUptimeFeed`** / **`sequencerGracePeriod`**: Chainlink staleness cap (default `1 hour`) and Base L2 Sequencer Uptime Feed (**mandatory** on Base Mainnet `8453` and Base Sepolia `84532`).
- **`approvedStocks[address]`** → `StockAssetConfig` (`active`, `decimals`, `priceFeed`).
- **`approvedStables[address]`** → `StableAssetConfig` (`active`, `decimals`, `priceFeed`).
- **`approvedAdapters[address]`** & **`authorizedKeepers[address]`**.
- **`meTokenConfigs[address]`** → `MeTokenStockConfig` (`enabled`, `allowKeeperExecution`, `mode`, `feeToStockBps`, `maxSlippageBps`, `targetStockBps`, `beneficiary`, `basketStocks`, `basketWeightsBps`).
- **`pendingFees[meToken][asset]`**: Unconverted stablecoins queued for `meToken`.
- **`stockBalances[meToken][stock]`**: Raw B20 ERC-20 balance held by the Diamond for `meToken`.
- **`costBasisByAsset[meToken][stock][asset]`**: Cost of the open position in raw units of its recorded settlement asset. `costBasisAssets[meToken][stock]` records that asset until the position closes.
- **`principalScaledBalances[meToken][stock]`**: Cumulative multiplier-scaled share units acquired at purchase multipliers.
- **Phase 2 append-only fields**:
  - `authorizedAttestors[address]`: Optional delegated corporate-action attestors managed by `stockController`.
  - `stockCorporateActions[stock]`: Verified `splitFactorWad`, `maxVerifiedMultiplier`, and `verifiedAt` timestamp (fail-closed if uninitialized or if live `multiplier() > maxVerifiedMultiplier`).
  - `principalDividendScaledBalances[meToken][stock]`: Split-adjusted principal baseline preserved across dividend harvests and reduced proportionally on principal withdrawals/liquidations.
  - `cumulativeDividendDonations[meToken][asset]`: Cumulative hub stablecoin donated into locked backing via `harvestDividends`.
- **Phase 3 append-only fields**:
  - `indexDriftThresholdBps[meToken]`: Minimum allocation drift (bps of total vault USD, default `500` = 5%) required before a keeper may execute a rebalance.
  - `indexRebalanceCooldown[meToken]`: Minimum cooldown seconds between keeper rebalances (default `1 hour`).
  - `lastIndexRebalanceAt[meToken]`: Timestamp of the most recent rebalance execution.
  - `trackedStocks[meToken]` & `isTrackedStock[meToken][stock]`: Active non-zero stock positions (including removed off-basket stocks) kept in vault valuation and snapshots until closed.

---

## 4. Security & Edge-Case Invariants

1. **Governance-gated fee diversion:** `maxFeeToStockBps` defaults to `0` and is controlled exclusively by `onlyFeesController`.
2. **Keeper price & L2 sequencer protection:** Keeper conversions require creator opt-in (`allowKeeperExecution`), `maxSlippageBps <= 10%`, fresh Chainlink prices, `minStockOut >= oracleMinOut`, and a healthy Base L2 Sequencer Uptime Feed past its recovery grace period (mandatory on Base `8453` / `84532`).
3. **Zero stranded funds on partial fills:** `UniswapV3StockSwapAdapter` refunds unspent hop-0 `tokenIn` to the Diamond and executes multi-hop paths hop-by-hop, reverting if any intermediate hop leaves unspent tokens. `StockFacet` accounts by `actualSpent` and re-credits unspent amounts.
4. **Consistent cost-basis unit:** Purchases use the current hub asset. An open position keeps its original settlement asset across hub changes. If the new hub uses a different asset, the creator can withdraw or liquidate the existing position, then open a new position in the new asset. `StockPositionView` exposes the basis amount and its asset.
5. **Non-custodial exit paths:** `withdrawStock`, `liquidateStock`, and `withdrawPendingStockFees` are never blocked by `paused`.
6. **Phase 3 post-trade bounds & legacy backfill rollout:** Keeper buys enforce post-fill cash-reserve and target-weight ceilings (`_assertPostBuyIndexBounds`), and keeper sells of in-basket stocks enforce post-fill target-weight floors (`_assertPostSellIndexBounds`). During Phase 3 rollout, immediately after executing the `diamondCut` (`Replace` 29 `StockFacet` selectors + `Add` 6 `StockIndexFacet` selectors), operators **must** backfill any existing MeToken vault that ever held pre-Phase-3 stock positions in two explicit steps **before** `allowKeeperExecution` can be enabled on `HYBRID_INDEX`:
   - **Step A (Registration):** Call `syncTrackedStocks(meToken, stocks, false)` (or generate Safe calldata via `METOKEN=0x... LEGACY_STOCKS=0x...,0x... MARK_COMPLETE=false forge script script/GeneratePhase3DiamondCutCalldataBase.s.sol:GeneratePhase3DiamondCutCalldataBase --sig "runLegacyBackfillCalldata()" ...`) for all historical stock holdings. Registration with `markComplete = false` leaves `trackedStocksSynced == false` and keeper execution blocked.
   - **Step B (Controller Confirmation):** Once the full legacy inventory for `meToken` is reconciled, `stockController` (`TREASURY_SAFE`) calls `syncTrackedStocks(meToken, [], true)` (for confirmation-only calldata via `runLegacyBackfillCalldata()`, pass `LEGACY_STOCKS=''` explicitly alongside `MARK_COMPLETE=true`) to set `trackedStocksSynced = true` and unlock keeper opt-in on `configureHybridIndex`.
