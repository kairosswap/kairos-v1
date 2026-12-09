# SwapCore Architecture Reference

> Context for Claude when working on `packages/hardhat/contracts/`. The protocol is non-trivial — read this before making non-cosmetic changes to SwapCore or its libraries.

## TL;DR

KairosSwap is an on-chain interest rate swap protocol. Each "market" is a paired (`BUY_FIXED`, `BUY_FLOATING`) instance over a single `swapToken`, two oracles (reference rate + base swap rate) and a fixed `swapTerm`. LPs supply `swapToken` to a share-based pool that backs the floating side; buyers post collateral and receive a fixed-term swap NFT-able position. Settlement happens at expiry (`makePayment`), or earlier via `exitSwapEarly` / `liquidateSwap`. Math is in WAD (1e18); oracle indices are in RAY (1e27).

## File Map

```
contracts/
├── SwapStore.sol             ← THE protocol address: holds all storage + all funds, delegatecalls into SwapCore (ERC-1967)
├── SwapStoreGovernor.sol     ← sole upgrade authority: 3-day timelocked impl repoint, one-way renounce
├── SwapCore.sol              ← logic module (~1900 lines), storage layout + entry points, executed in SwapStore's context
├── Admin.sol                 ← protocol fees, multisig, timelocks
├── KairosKrystals.sol        ← reward ERC20 (KTK)
├── KlaimKrystals.sol         ← claims rewards for settled swaps (in lib/)
├── krystals/KrystalsDistributor.sol ← cumulative merkle claim minting KTK on Base (lambda KMS key posts roots only; owner pauses)
├── OracleFactory.sol         ← deploys SimpleOracle pairs from Chainlink feeds
├── ReferralIdGenerator.sol   ← deterministic referral codes (off-protocol)
├── SwapPositionWrapper.sol   ← ERC721 wrapper for swap positions (custodial)
│
├── interfaces/
│   ├── ISwapCore.sol         ← public API
│   ├── ISwapPositionWrapper.sol
│   ├── Types.sol             ← all shared structs/enums (READ THIS FIRST)
│   └── External.sol          ← oracle interfaces (IRateOracle, ITenorRateOracle)
│
├── lib/
│   ├── Utils.sol             ← business logic (~2600 lines): settle, liquidate, MTM, share price
│   ├── SwapFormulas.sol      ← pure math (WAD): rates, util fees, payments
│   ├── RateIndexLib.sol      ← global oracle index storage + historical resolution
│   ├── VirtualShareLib.sol   ← virtual-settlement share price (getVirtualSharePrice)
│   ├── Views.sol             ← read-only helpers (UI/indexer)
│   ├── KlaimKrystals.sol     ← KTK claim logic
│   ├── SwapEvents.sol        ← all events
│   ├── Errors.sol            ← E1xx-E7xx error codes (categorized)
│   └── Whitelist.sol         ← global role-based whitelist (buyer/LP/creator)
│
├── oracles/                  ← reference oracle implementations + adapters (Chainlink, Pyth, cumulativeIndex/, SpotTenorBaseRate: pass-through base rate for spot-reference markets — SpotTenorBaseRate and ChainlinkAdapter are not in bounty scope, nor is the Lido pair cumulativeIndex/CumulativeIndexLidoStaking + SettlementHighWaterGuard; the reviewed Chainlink adapter is ChainlinkAdapterV0)
├── v1.1/                     ← Morpho adapters + Morpho/Compound/Aave-supply oracles, reviewed by Guardian — IN audit/bounty scope
├── v1.2/                     ← not yet reviewed — OUT of audit/bounty scope (mirrors the layout above)
└── mocks/                    ← test mocks
```

> **`contracts/v1.1/`** holds the contracts Guardian's updates review covered; they are in audit/bug-bounty
> scope. Its `v1.1/mocks/` (the Morpho Vault V2 test doubles) ships as test support, relocated to
> `test-foundry/mocks/v1.1/`, and is not scope.
>
> **`contracts/v1.2/`** holds contracts not yet security-reviewed; some are deployed (the Fluid USDC borrow
> stack). The directory mirrors the tree above (`v1.2/oracles/...`) so files move into scope by changing
> the path prefix. Their Foundry suites live in `test-foundry/v1.2/` and still run normally. The bounty
> export excludes both paths and **fails closed** if a shipped file's import graph reaches
> `contracts/v1.2/` — see `bounty/bounty.config.ts`. A new unreviewed contract goes in `v1.2/`.

## Core Types ([Types.sol](interfaces/Types.sol))

### Market (22 fields, paired BUY_FIXED + BUY_FLOATING)
Static config first (so the auto-getter returns it), then `Pool`, then admin/control fields. Key fields:
- `referenceRateOracle` — provides the floating rate (cumulative index or spot)
- `baseSwapRateOracle` — provides the fixed-side base rate (tenor-aware via `getRateByTenor`)
- `riskPremiumOracle` — optional add-on premium (0 = none)
- `swapTerm` (uint32 secs), `leverageMultiplier` (uint64), `numBuckets` / `bucketInterval`
- Fee curve: `utilFeeSlopeWad` (linear), `kinkUtilization`, `maxKinkFeeWad` (quadratic above kink)
- `correspondingMarketId` — the paired market (BUY_FIXED ↔ BUY_FLOATING)
- `Pool pool` — embedded `{totalShares, totalCollateral, lockedCollateral}`

### SwapPosition (14 fields, 12 slots)
`userAddress + settled + isEarlyExit` pack into one slot. **`baseRate` and `swapRate` are `int256`** — negative rates are valid. `swapRate == 0` is the convention for `BUY_FLOATING` (floating leg derived at settlement from index ratio). `liquidationBounty` is prefunded from buyer collateral at entry and excluded from bucket aggregates.

### LpPosition (4 fields)
`shares`, `lastDepositBlock` (1-block deposit↔withdraw lock), plus the profit-vest anchor pair: `entryPrice` (WAD share-price anchor for the current vest window — set at the deposit that opened the window, and blended **down** to a share-weighted average on a below-anchor mid-vest top-up) and `vestEndTimestamp` (uint64). While `block.timestamp < vestEndTimestamp`, `withdrawCollateral` caps the burn price at `min(currentSharePrice, entryPrice)` — see Lifecycle §2.

### Bucket (per-market, time-bucketed swap aggregate)
Used for MTM share-price computation, not for settlement of individual swaps. Stores weighted sums: `lpNotional`, `weightedLpRate` (int256), `weightedEntryTime`, `weightedInverseIndex` (harmonic mean of entry indices, RAY-scaled), `weightedEntryIndex` (arithmetic index moment — every convention; consumed for exact netting on SpotRate, anchors the certified box tightening everywhere), `weightedLnIndex` (signed log index moment — SpotCompoundRate markets only, powers exact SpotCompound netting via the geometric mean; see `SwapFormulas.lnIndexMoment`), `weightedUtilFee`, `weightedRiskPremium`, `weightedFeeTime`, plus `totalBuyerCollateral` and `totalPoolBacking` for liquidation/MTM checks, and the certified-tightening moments `weightedLpRateSq` / `weightedIndexSq` / `minMemberNotional` / `sumNotionalSq` / `weightedFeeSq` / `weightedCapSurplus` / `weightedCapSurplusSq` (consumed by `PoolInternalsLib.certifiedBoxTighten`, which re-derives the value boxes — fee-sum box and cap-surplus box (`minCapSurplus`/`maxCapSurplus`) included — from survivor aggregates on removal, flooring nₘᵢₙ at the fresh survivor-min bound from `sumNotionalSq`). The cap-surplus box tracks the per-member paired-collateral sizing headroom (`PoolInternalsLib.capSurplusOf`, derived from stored fields only); its box-min shifts the fee coordinate at every buyer-cap reconstruction so caps sized off the larger paired quote aren't understated. `weightedRateSq` and `weightedFeeSq` additionally drive the bracket's Chebyshev mass cap (lazily SLOADed from storage only when a scanned bucket lands on the bracketed route — they stay cold on netted books): on a bracketed (cap-bound) bucket, the weighted variance about the hot rate/fee means bounds the notional that can sit near a box extreme (`SwapFormulas.massCapAxes`), and the bracket re-prices as the whole bucket on the clamped box plus a near-mass correction charged at the full-box extreme (`BucketBoundsLib._massCapFold` → `composeMassCapBounds`), so a small live extreme member cannot commandeer the whole bracket; applications are bounded per scan by `MASS_CAP_MAX_PER_SCAN` and attempts by `MASS_CAP_MAX_ATTEMPTS_PER_SCAN`, and every gate skips back to the full-box bracket. **Adds and removes update *all* weighted terms** (`weightedLnIndex` conditionally on the market's convention — every add/remove path must pass the same convention or the moments desync) — see `Utils.addSwapToBucket` / `removeSwapFromBucket`.

### RateConvention (oracle-side semantics)
- `Cumulative` (default, 0) — oracle returns a monotone index (Aave/Morpho/Compound style); RateIndexLib stores as-is.
- `SpotRate` — oracle returns instantaneous rate; lib accumulates `cumulativeRateTime += rate * elapsed` and derives `index = INITIAL_INDEX * (1 + crt/YEAR)` (linear simple interest).
- `SpotCompoundRate` — same CRT accumulation but `index = INITIAL_INDEX * exp(crt/YEAR)`. Update-frequency-independent (no manipulation by faster polling).

Convention is **per-oracle**, set on first use, immutable thereafter (E607 on mismatch).

## Lifecycle

### 1. Market creation — `SwapCore.createMarket` ([SwapCore.sol:213](SwapCore.sol#L213))
Caller pays the optional creation fee (Admin), supplies a `CreateMarketParams`. Two markets are minted in one tx: BUY_FIXED + BUY_FLOATING, sharing oracles/token/term/buckets. `_initializeMarket` validates oracles by probing them (`getRateByTenor`, `getRate`) and reverts on failure or unhealthy reading. `rateIndex.initialize(oracle, convention)` snapshots t=0 for the reference oracle (idempotent across markets).

### 2. LP supply / withdraw — `supplyCollateral` / `withdrawCollateral` ([SwapCore.sol:611](SwapCore.sol#L611), [:381](SwapCore.sol#L381))
Share-based pool (DAI-vault style). 1-block lock between deposit and withdraw (`lastDepositBlock`). Both entry points call `_revertIfExpiredUnsettled` — **LP operations are blocked while any expired-unsettled swap remains in the queue head** (E415). Withdrawal also enforces an under-collateralization guard; `terminateMarket` flips off new buys but doesn't free LPs from existing exposure.

The withdrawal body (pricing, profit-vest cap, last-LP guards, pool mutation) lives in `VirtualShareLib.withdraw` (EIP-170 headroom); `withdrawCollateral` is a stub around it. `withdrawCollateralWithValuation` is the vault adapter's entry to the same burn: one occupied-book valuation prices the burn, runs the permissionless forced-exit guards (E420 vest cap, E421 liquidation gap, E422 value leak — reported-mark spread, withheld settlement reserve, floor, rounding — admitting up to the caller's `leakToleranceWad` of the amount, floored at 1 ppm; the adapter passes the vault's `forceDeallocatePenalty`, which the forcer pays into the vault; Vault V2 recognizes it only as interest at up to `maxRate`, so it repays remaining depositors over time and never at a `maxRate` of zero) and returns the position's post-withdraw value, so a vault exit never stacks a second book scan on top of the withdrawal's own (the composition did not fit the EIP-7825 cap at the occupancy ceiling — `MarketAdapterOccupancyGasBudget` gates it). The vault path still reaches the fold two call frames deeper than a direct withdrawal, and each frame keeps 1/64 of what it forwards, so at the 63-sub-bucket ceiling the single-mark and mass-cap books fit the cap directly but not through the vault; the gate pins their requirement until the occupancy ceiling (`MAX_ACTIVE_WINDOWS`) is recalibrated against the vault transaction. Curator/allocator guidance, fit points and the per-adapter accrual-walk cost: `docs/vault-adapter-integration.md`.

**Profit-vest cap.** Each deposit records a profit-vest anchor on the `LpPosition` — `entryPrice` (share price at deposit) and `vestEndTimestamp` (`block.timestamp + admin.lpProfitVestSeconds()`; default 12h, bounded [1h, 7d], timelocked). While the window is active, `withdrawCollateral` burns shares at `min(currentSharePrice, entryPrice)` rather than the live price (anti-NAV-sandwich; `CollateralTokenWithdrawn.capApplied` records when it binds). The cap is one-directional (only the upside is capped; below-anchor exits take the full loss) and uniform across the position. Within a vest window the anchor never ratchets up: a mid-vest top-up **at or above** the anchor holds it steady (an upward move would let existing shares chase the price out of the cap), a top-up **below** the anchor blends it **down** to the share-weighted average of the existing and new shares (so fresh capital can't inherit a stale-high anchor and withdraw a below-anchor recovery uncapped), and it fully resets to the current sharePrice once the window expires or the position fully exits. `vestEndTimestamp` is likewise a **forward-only ratchet** on a still-vesting nonzero position — a top-up stamps `max(vestEndTimestamp, now + lpProfitVestSeconds())`, so a governance *decrease* cannot be pulled onto already-protected capital by a dust deposit; the shorter duration applies to windows opened after it (fresh deposit, expired vest, full exit). A full last-LP exit of an idle pool while capped reverts **E417**. `getLpValue` and `Views.getLpVestState` mirror the cap for off-chain reads.

### 3. Buy — `buySwap` ([SwapCore.sol:814](SwapCore.sol#L814))
Buyer specifies `notionalAmount`, `rateBound` (rate slippage cap), `maxMarkup` (fee+premium cap), `maxTotalIn` (cap on total tokens pulled = buyer collateral + `protocolFee` + `liquidationBounty`; reverts **E513**), and `onBehalfOf`. SwapCore:
1. Computes `availableLiquidity` (LP-side capacity given current pool, base rate, term, leverage)
2. Computes utilization fee via path-independent integral over `[uPre, uPost]` ([SwapFormulas.calculateUtilizationFee](lib/SwapFormulas.sol)) — splitting trades doesn't change total fee
3. Reads `riskPremium` from oracle (0 if none)
4. Charges buyer `notional * (baseRate + utilFee + riskPremium) * term / (leverage * YEAR)` plus `liquidationBounty`
5. Locks LP collateral `notional * baseRate * term / (leverage * YEAR)` from `pool.totalCollateral` into `pool.lockedCollateral`, first charging it against the market's **buy-rate limit** (`VirtualShareLib.consumeBuyRateLimit`, **E423**): a token bucket of `maxWad × seasoned totalCollateral` refilling over `SwapFormulas.BUY_RATE_WINDOW` (1h), so a mispriced quote can't hand out the whole pool in one block. The creator chooses the starting value with `createMarket`'s `buyRateLimitWad` (0 = disabled; `prodMarkets.config.ts` sets it per row) — note a fresh pool's seasoned total is zero, so the budget only ramps in as the first deposit seasons. Tuned per market by the owner via `setBuyRateLimit`: tightening is immediate, loosening/disabling waits `BUY_RATE_LOOSEN_DELAY` (3d) and is promoted lazily by the next buy or setter call (emitting `BuyRateLimitSet`). The budget uses the same JIT-resistant `min(EMA, spot)` basis as the util fee, and only buys add to it (exits/settlement don't refund)
6. Snapshots `entryFloatingIndex` from `rateIndex` and writes `SwapPosition`
7. Adds to bucket `(entryTimestamp / bucketInterval) % numBuckets` and appends to `expiryQueue[marketId]`

For `BUY_FLOATING`, `swap.swapRate` is left at 0 — the floating rate is derived at settlement from `entryFloatingIndex` vs `expiryIndex`.

### 4. Index updates — `updateMarketRateIndex` ([SwapCore.sol:1342](SwapCore.sol#L1342))
Permissionless. Snapshots into `rateIndex.snapshots[oracle]` (uint48 ts + uint208 value). Dedup window is `MIN_SNAPSHOT_GAP` (12s) — within that, the last entry is overwritten. Settlement requires a snapshot **at or after** the target time; if none exists it reverts **E450** — but only until `expiry + admin.settlementGracePeriodSec()` (default 14d, bounds [7d, 90d], timelocked); past that, settlement falls back to the extrapolated last-known index (see §5).

### 5. Settlement — `makePayment(swapIds[])` → `_settleSwaps` ([SwapCore.sol:1608](SwapCore.sol#L1608))
For each swap:
1. Reverts E500 if missing, E501 if already settled, E506 if not yet expired (or, for early exit, `block.timestamp < swapExpiry`).
2. **Normal expiry uses stored `swap.baseRate` — no oracle call.** Only `isEarlyExit` paths fetch fresh base rate via `Utils.getBaseRateOracle(oracle, remainingTenor)`, which reverts on stale.
3. Best-effort calls `updateMarketRateIndex` while inside the settlement grace window (a REAL oracle read is attempted first, in the same tx; past the grace this uncapped attempt is **skipped** so a gas-burning reference dependency cannot eat all but 1/64 of the tx gas and leave `resolveExpiryIndex`'s E451 gas gate unpassable at any gas limit — there, the fixed-budget adjudication retry is the first oracle attempt), then resolves the index via `Utils.resolveExpiryIndex`: if no snapshot exists at or after `entryTimestamp + swapTerm`, it **reverts E450 while inside `expiry + admin.settlementGracePeriodSec()`** (default 14d; keepers must snapshot post-maturity for settlement to proceed in this window). Once the grace elapses, the failed update is **adjudicated before any fallback**: it is retried once with a guaranteed gas budget (`E451` if the caller can't fund it — gas starvation can never force the fallback), and a successful retry resolves on real data. Only when the update fails despite the guaranteed budget (genuinely dead/invalid/garbage oracle) does settlement proceed at `getIndexAt`'s extrapolation of the frozen snapshot history (deterministic; emits `ExpiryIndexExtrapolated`) and **terminate the market for new swaps** (same effect/event as `terminateMarket`). This is what keeps a permanently dead oracle from bricking settlement or holding the E415 LP freeze open forever. Past the grace, the same guaranteed-budget update also runs when the only post-maturity snapshot is still inside its `MIN_SNAPSHOT_GAP` window (the condition `hasSnapshotAtOrAfter` reports false for), so the realized index cannot depend on whether someone called `updateMarketRateIndex` — which overwrites that snapshot — before `makePayment`; the expired-swap views price exactly that update. If it fails there, settlement resolves on the stored snapshot (no fallback, no termination).
4. Calls `Utils.settleSwap(...)` which:
   - Derives floating rate from `entryFloatingIndex → expiryIndex` (convention-aware) for `BUY_FLOATING`
   - Computes net obligation (fixed payment − floating payment)
   - Routes payment between buyer collateral and LP pool, capping at available collateral if underwater (`collateralZeroed` flag)
   - Releases the LP-locked portion from `pool.lockedCollateral`
   - Calls `_transferOrEscrow` — on transfer failure (e.g. USDC blacklist), credits `escrowedCollateral[swapId]` and emits `BuyerTransferFailed`
   - Removes the swap from its bucket (subtracts all weighted terms)
5. Records `settlementPayouts[swapId] = buyerCollateralReleased` (used by SwapPositionWrapper)
6. `tryAdvanceExpiryPointer` skips past now-settled queue entries

### 6. Early exit — `exitSwapEarly` ([SwapCore.sol:1125](SwapCore.sol#L1125))
Only if `market.earlyExitAllowed`. Sets `swap.isEarlyExit = true` and falls through to `_settleSwaps`. The fee is applied inside `Utils.calculateEarlyExitSettlement` and accrues to LPs.

**Payout cap (`earlyExitGainCapped[marketId]`, per pair, fixed at `createMarket`'s `capEarlyExitGain`; off by default, so off on every market created before it existed).** On a capped market the payout is at most the buyer's own collateral + bounty: a buyer-favorable net (accrued gain, and the already-forfeited favorable remaining leg) is retained by the pool in full and reported as `earlyExitFee` (backing-capped in `settleSwap`), so early exit only cuts losses; the fee rate applies only when the buyer owes. The retained gain is a NAV jump and is vested like any other. `getBuyerCloseoutValue` (buyer-vault NAV) applies neither the cap nor the early-exit fee, on any market and on both the buyer-owed and buyer-owes sides: the position is valued at its net including any adverse remaining leg (collateral/backing-capped), since holding to expiry settles without either. Valuing at the exit payout would step the retained amount into NAV at expiry, a jump a vault deposit could be timed around. The cost is that an allocator early exit realizes below the mark by what the pool retains. The switch lives in a side mapping (not the `Market` struct, whose getter arity is frozen) and is read only on a buyer-owed early exit or closeout; it is committed in the market ID and announced by `EarlyExitGainCapped` (emitted only when on).

**E415-gated, like LP supply/withdraw** (checked after the E502 maturity check, so a matured swap still reports E502): while a matured-unsettled swap sits at the market's expiry-queue head, early exit refuses. The forced-exit vesting hook (`PoolInternalsLib.vestSettlementJump`) can only trust its exact marginal mark when no survivor in the exiting swap's bucket has matured; with a matured bystander it falls back to marking the departing swap on its own. Refusing is safe because settling the head is permissionless and needs less than early exit does (normal expiry marks off the stored `swap.baseRate`; early exit reverts on a stale base quote) — frontends should `makePayment` the expired swaps first, as `SupplyLiquidityWidget` already does for LP ops. `_settleSwaps` passes `marketHasExpiredUnsettled = !swap.isEarlyExit` to `Utils.settleSwap` on the strength of this gate, so **every path that sets `isEarlyExit` must carry it.** Liquidation deliberately has no such gate (an underwater position must stay liquidatable); there the fallback stays live. With a live base quote it books exactly what the exact path would for a sole member. With no quote it marks the swap at the lowest fair mark its side can reach: a zero quote for BUY_FLOATING on a Cumulative market, otherwise the swap's backing floor. That is never less than a live quote would reserve. A worst-case reserve is not "conservative" here: it steps the vesting-deducted NAV down, and the vault adapter mints at that price. The backing-floor case still books one, an accepted residual documented in `vestSettlementJump`.

**Forced-exit vesting.** Any NAV an early exit or buyer-side liquidation crystallizes beyond the pool's conservative mark is diverted into `vestingReserve[marketId]` (withheld from every NAV read, no tokens move) and drips back linearly over `min(canceled remaining term, MAX_VEST_DRIP = 30 days)`; a later booking re-bases the reserve and keeps the later horizon. While the reserve is outstanding a full last-LP exit reverts E419. The jump is sized as `realized − min(ΔA, ΔF)` over the swap's own accrued/fair marginals, which is never below the exact pool-wide change but can exceed it when the pool's binding leg differs from the swap's; the excess drips back to remaining LPs and is accepted. Do not replace it with a per-bucket `min(with) − min(without)`: the burn basis is the pool-wide min, so that under-withholds when other buckets bind the other leg. The only exact fix is a whole-book pass on both legs (see `vestSettlementJump`'s `@dev`).

### 7. Liquidation — `liquidateSwap` ([SwapCore.sol:1224](SwapCore.sol#L1224))
Anyone can call. `Utils.isSwapLiquidatable` checks if either side's prefunded collateral is insufficient to cover MTM at current index. If liquidatable, `Utils.liquidateSwap` force-settles and pays the liquidator the prefunded `liquidationBounty`. Bounty is **always** prefunded — non-liquidated swaps return it to the buyer at normal expiry.

## Where state mutations live

| State                             | Owner                                                  |
|-----------------------------------|--------------------------------------------------------|
| `markets`, `allMarketIds`         | SwapCore (init via `Utils.initializeMarket`)           |
| `swapPositions`                   | SwapCore (writes via `Utils.settleSwap`, `liquidateSwap`) |
| `markets[id].pool`                | `Utils._applyPoolValueChanges`, `_applyLockedCollateralReduction` (settlement/liquidation); SwapCore directly on supply, `VirtualShareLib.withdraw` on the burn. **Every `totalCollateral` mutation must be preceded by a pre-mutation `Utils.accrueUtilAvg` — see gotcha 15** |
| `buckets`                         | `Utils.addSwapToBucket` / `removeSwapFromBucket`       |
| `lpPositions`                     | SwapCore directly (`supplyCollateral` / `withdrawCollateral`) |
| `rateIndex` (indices, snapshots, CRT, conventions) | `RateIndexLib` only |
| `expiryQueue`, `expiryQueuePointer` | SwapCore append; `Utils.tryAdvanceExpiryPointer` advances |
| `buyRateLimit`                    | `VirtualShareLib.setBuyRateLimit` / `consumeBuyRateLimit` (buySwap) |
| `earlyExitGainCapped`             | `Utils.initializeMarket` only (immutable)              |
| `escrowedCollateral`              | `Utils._transferOrEscrow` writes; `SwapCore.claimEscrow` zeros |
| `settlementPayouts`               | `SwapCore._settleSwaps` writes                         |

`SwapFormulas` is **pure** — never reads or writes storage.

## Math conventions

- **WAD = 1e18** for all rates/fees/utilizations
- **RAY = 1e27** for oracle indices and cumulative-index style accumulators
- **YEAR = 31536000** seconds (no leap-second handling)
- `INITIAL_INDEX = 1e27`, `MIN_INDEX = 1e6`, `MIN_RATE = 1e14` (safety floors in `SwapFormulas`)
- Token amounts use the swap token's native decimals — convert with `Utils.toWad` / `Utils.normalizeToWadSigned`

## Non-obvious invariants & gotchas

1. **Oracle indices are global per-oracle, not per-market.** Multiple markets sharing an oracle share index history and CRT. Saves gas, but means once the convention is set, every market on that oracle is locked to it.
2. **`baseRate` / `swapRate` are signed (`int256`).** Negative rates are valid throughout; don't introduce `uint256` casts that would reject them. `weightedLpRate` is also signed.
3. **`BUY_FLOATING.swapRate == 0` is a sentinel,** not a real rate. `Views.calculateSwapRate` returns a *preview* for UI only — actual rate is derived at settlement.
4. **`bucketInterval × MAX_ACTIVE_WINDOWS ≥ swapTerm`** (E729) — a DoS *ceiling* on active windows (hence occupied sub-buckets in the O(occupied) mint/burn scan), NOT the old accuracy floor. It was inverted (was `× MIN_BUCKETS_FOR_SAFETY ≤ swapTerm`, forcing ≥24 small buckets) once `SwapFormulas.nettingMargin` + the varB correction made within-bucket variance sound at any width — the old floor mandated the very occupancy that enables the withdraw-DoS. The legacy `bucketInterval ≥ 3600` floor referred to an older epoch-scan system replaced by `expiryQueuePointer` (see project memory) — don't reintroduce that constraint.
5. **An oracle index at or below `MIN_INDEX` reverts on entry (E728 — the check is `<=`, so stored `entryFloatingIndex` is strictly above the floor).** Protects against corrupted-index growth math.
6. **`expiryQueue` is append-only.** Settled entries are zeroed but the array doesn't shrink; `expiryQueuePointer` is the source of truth for "earliest unsettled". Bounded scan via `MAX_POINTER_ADVANCE` to prevent gas griefing.
7. **LP entry/exit and early exit block while expired-unsettled swaps exist** (`_revertIfExpiredUnsettled`, E415). Bucket MTM is only accurate when expired-unsettled positions are flushed first — this invariant guards `_resolveBucketExpiryIndices` correctness, and on `exitSwapEarly` it is what lets the forced-exit vesting hook use its exact marginal mark (Lifecycle §6). Liquidation is deliberately NOT gated. A dead reference oracle no longer holds this gate open forever: each stuck swap becomes fallback-settleable at `expiry + admin.settlementGracePeriodSec()`, so a market winds down within `swapTerm + grace` of oracle death, after which `lockedCollateral == 0` and LPs exit via the oracle-free idle-pool path. Deposits stay blocked during the outage (`supplyCollateral` requires a live index update) — no new money can enter an unpriceable market.
8. **Settlement is order-independent across the same `makePayment` batch.** Pool-side underwater conditions can occur if many late-settled swaps converge — that's what `liquidateSwap` and `collateralZeroed` are for. Don't add per-swap "must settle in order" assumptions.
9. **Escrow fallback is critical for blacklisted recipients.** Any new transfer path must use `Utils._transferOrEscrow` or equivalent; never `SafeERC20.safeTransfer` to a buyer address directly without escrow fallback. The fallback holds only for tokens whose `transfer()` cannot hand control to the recipient; callback-capable (ERC777-class) `swapToken`s are documented unsupported (`SCOPE_ASSUMPTIONS.md` §ERC20 Swap Tokens), not defended against.
10. **`onBehalfOf` authorization is bidirectional consent.** `setAuthorization(operator, true)` lets operator act on caller's behalf. `SwapPositionWrapper.wrap` requires the buyer to authorize the wrapper, then calls `transferSwapPosition` to take custody.
11. **Market struct field order is load-bearing for the positional getter tuple.** Don't reorder without updating callers that destructure it. The auto-getter returns **all 22 fields including the nested `Pool` substruct** (verified against the compiled ABI — `Market` has no mappings or dynamic arrays, so nothing truncates the tuple).
12. **`deployedContracts.ts` is regenerated on deploy and currently matches `Types.sol`** (verified Aug 2026 across chains 1/8453/11155111, including the nested `Pool` tuple). `Types.sol` remains the source of truth if they ever diverge — but don't assume the ABI is stale.
13. **LP withdrawals are profit-vest-capped.** While an LP's vest window is active, `withdrawCollateral` burns at `min(currentSharePrice, entryPrice)`, not the live share price (anti-NAV-sandwich; see Lifecycle §2). The cap is one-directional — the anchor never ratchets up mid-vest, blends **down** (share-weighted) on a below-anchor top-up, and resets only on vest expiry or full exit; new withdraw/transfer paths must respect it. `getLpValue` mirrors it; `getVirtualSharePrice` does **not** (pool-level, no per-LP cap).
14. **A Cumulative pair's fixed/floating base oracles must share ONE observation ring.** `RawIndexBaseRateV1` / `RawMorphoBaseRateV1` are VIEWS over their compounded parent (`IndexBaseRateV1` / `MorphoBaseRateV1`) — they hold no ring, no `poke()`, and read the parent's `realizedTwar()` / `blendedCcForTenor()`. This makes the raw (floating) quote and the compounded (fixed) quote two transforms of one snapshot, so `compounded ≥ raw` at every block by the convexity of the tenor bump; independent rings could invert and let a paired equal-notional position drain both LP pools (and the transient-liquidity trick rode on that inversion). `createMarket` enforces it via `Utils.enforceSharedBaseRing` (**E615**): if either slot advertises `ISharedRingBaseRate.baseRateRing()`, both must resolve to the same non-zero ring. The `UpgradableTenorRateOracle` wrapper freezes the ring identity at construction and rejects a retarget to a different ring (check (D)). **Only the compounded parent is poked** — one ring feeds both sides. Non-ring base oracles (mocks, Chainlink-fed) advertise no ring and are unaffected.

15. **Every `pool.totalCollateral` mutation must be preceded by `Utils.accrueUtilAvg` on the PRE-mutation total.** The utilization-fee EMA (`utilAcc`) is the anti-JIT defense, and `SwapFormulas.projectUtilAvg` credits whatever spot it is handed with the full elapsed window — so mutating first and accruing later grants value residence time it never had. There are four write sites: `supplyCollateral` in SwapCore, the burn inside **`VirtualShareLib.withdraw`** (both `withdrawCollateral` and `withdrawCollateralWithValuation` route through it), and `Utils._applyPoolValueChanges` reached from `settleSwap` / `liquidateSwap`, hooked at their SwapCore callers (`_settleSwaps`, inside the per-swap loop, and `liquidateSwap`). On the SwapCore sites use `SwapCore._accrueUtilAvgPreMutation(marketId, pool)` — it stores the clamped `min(EMA, spot)` return, never the raw EMA. The withdraw burn is the one deliberate exception: it calls `Utils.accrueUtilAvg` directly on the pre-mutation total, **discards** the return, and hard-ratchets `acc.avgTotalCollateral` DOWN to the POST-withdrawal pool instead. That exception now lives in a library rather than in SwapCore — the `acc` accumulator is passed in as a storage pointer and resolves to the same slot under DELEGATECALL, so the discipline is unchanged but the code to keep an eye on has moved. The discipline is by-convention at the call site — `_applyPoolValueChanges` cannot reach the accumulator slot, which lives in SwapCore — **so any new pool-mutating path must add the hook itself.** Regression coverage: `test-foundry/SeasonedUtilFee.t.sol` §8 and `test-foundry/zz_POCs/M19PoolGainSeasoning_Resolved.t.sol`.

## Access control

- **Protocol-level**: `SwapCore` itself is **ownerless** — it has no `owner()` and no `onlyOwner` entry points. All protocol-level authority lives in the separate `Admin` contract (`Ownable2Step`), which owns fee config + multisig behind its own timelock; `SwapCore` reads it through the `admin` pointer.
- **Upgrade-level**: the `SwapStore` (the protocol address) can be repointed at new SwapCore logic ONLY by its immutable `SwapStoreGovernor` — `Ownable2Step` (7-day ownership timelock, renounce-ownership disabled), 3-day queue → activate with admin-pinning and code-health probes at both ends, cancellable, plus a one-way 3-day-timelocked `queueRenounceUpgradability` → `activateRenounceUpgradability` that freezes the implementation forever. Two owner-compromise bounds: every matured pending (implementation, renouncement, ownership acceptance) expires `ACTIVATION_WINDOW` (14 days) after its eta and must be re-queued; and a cancel-only `guardian` key (self-transferable only, owner can't touch it, retired at renounce) can veto any pending change. Until renounced, the governor owner is the most powerful principal in the protocol (a logic swap can move all store-held funds and reach satellite allowances) — see `docs/UPGRADE_SAFETY.md`.
- **Market-level**: `marketOwner` per market, with two-step transfer (`transferMarketOwnership` → `acceptMarketOwnership`). Owner controls `lpWhitelistEnabled`, `terminateMarket`, the per-market LP whitelist, and `setBuyRateLimit` (tightening is immediate, loosening waits `BUY_RATE_LOOSEN_DELAY`, so a near-zero limit is a reversible buy pause with a 3-day resume).
- **Caller-level**: `isAuthorized[user][operator]` for `onBehalfOf` flows (used by SwapPositionWrapper and integrators).
- **Whitelist** ([lib/Whitelist.sol](lib/Whitelist.sol)) is a *global* role registry overlaid on per-market whitelist. Disabled by default; off-by-default returns true from `isWhitelisted`.

## Fees

| Fee              | Charged where                          | Recipient                  | Source of rate                  |
|------------------|----------------------------------------|----------------------------|---------------------------------|
| Utilization fee  | `buySwap` (integral fee curve)         | LP pool                    | Market `utilFeeSlopeWad`/kink/`maxKinkFeeWad` |
| Risk premium     | `buySwap` (oracle read)                | LP pool                    | `riskPremiumOracle.getRate()`   |
| Early exit fee   | `exitSwapEarly`                        | LP pool                    | Market `earlyExitFee`           |
| Liquidation bounty | `buySwap` (prefunded)                | Liquidator (or returned to buyer at normal expiry) | Market `liquidationIncentive` |
| Protocol fee     | `Admin.PROTOCOL_FEE_RATE` (timelock)   | `PROTOCOL_MULTISIG`        | Admin (3-day timelock, 0–3%)    |
| Creator fee      | Share of protocol fee                  | `marketOwner`              | `Admin.CREATOR_FEE_SHARE` (0–25%) |
| Market creation  | `createMarket` (one-shot, ETH or ERC20) | `PROTOCOL_MULTISIG`       | Admin                           |

## Working on this code: rules of thumb

- **Run `pnpm test` after any contract change.** Many invariants are checked only at runtime (bucket sums, pool accounting, settlement neutrality). Foundry tests in particular cover edge cases.
- **SwapCore's storage layout is LIVE proxy storage** (executed inside `SwapStore` via delegatecall) and is **append-only forever**: never reorder, insert, remove, or retype a state variable; new variables go at the END of the declarations. `ReentrancyGuard` must remain the first storage-bearing base (`_status` = slot 0 — `isLocked()` and satellite deferral logic depend on it), `SwapEvents` must never gain storage, and public getter tuple arity is frozen (`markets` 22 fields, `swapPositions` 14 — deployed satellites decode positionally and would brick). New per-swap/per-market data goes in NEW side mappings, the way `settlementPayouts` did — the `SwapCore.sol` TODO about folding it into the struct is now permanently off the table. Verify with `forge inspect SwapCore storage-layout` against the previous release before queueing any logic upgrade.
- **Check `Errors.sol` before adding a new revert.** Codes are categorized (1xx config, 2xx auth, 3xx market, 4xx pool, 5xx swap, 6xx oracle, 7xx validation). Reuse where possible.
- **All math goes through `SwapFormulas`.** Don't inline rate calculations in `Utils` or `SwapCore` — the formulas are audited as a unit.
- **Indices in the `Market` struct comments (`// 0`, `// 1`, …)** are positional indices into the auto-getter tuple, not storage slots. Don't reorder without updating callers that destructure the tuple.
- **For new tests, prefer Foundry** over Hardhat unless extending an existing Hardhat suite (per project CLAUDE.md).
- **Cumulative reference rates are NEVER wrapper-fronted** (audit finding). A Cumulative market's `referenceRateOracle` must be the raw first-party adapter (`oracles/cumulativeIndex/*`). `RateIndexLib` keys history on the oracle address and records the adapter's absolute index level, so repointing an upgradable wrapper's downstream would splice two unrelated accumulators under one key — an upward level jump manufactures phantom floating accrual for every open swap, a downward one is clamped and silently freezes accrual — and the wrapper's emergency cutoff would hard-revert every index update (E606) until the settlement-grace fallback terminates the market. Deploy tooling refuses this topology (deploy script 23, `deploy-upgradable-wrapper`, and the `create-markets` guard).
- **A stepped Cumulative source needs the settlement high-water guard on its ring.** *(Lido stack; not in bounty scope.)* `CumulativeIndexLidoStaking` (wstETH share rate, WAD → RAY) moves once per Lido report and can fall on a negative rebase. `RateIndexLib` clamps to its high-water, so the floating leg then accrues nothing until the rate recovers. `IndexBaseRateV1`'s own rollback guard only knows the peaks its ring recorded, and a ring with multi-day spacing misses daily peaks, so the ring's source is `SettlementHighWaterGuard` over the adapter (invalid while live < `getOracleIndexData(adapter).currentIndex`). The market's `referenceRateOracle` stays the raw adapter (rule above). `deploy-index-base-rate` wires this for the `lido-staking` family; see `tasks/README.md`, "Lido staking stack".
- **Cumulative reference indexes must stay ≤ 32 × RAY** (not enforced on-chain). The bucket's harmonic entry index is rebuilt from floored `n·RAY/I` terms, which misvalues the float leg by < `memberCount · I/RAY` atoms. Only `NETTING_DUST_PER_MEMBER`'s flat 64 covers that, so the error scales with the absolute index level. Above the limit it over-values BUY_FIXED burns and under-values BUY_FLOATING mints. Aave/Compound V3 (≈1 × RAY) and Morpho share ratios (~1e21) are far inside it. Check any new or replacement Cumulative source against launch checklist item 4 (`docs/launch-checklist-and-audit-scope.md`); `CumulativeIndexScaleEnvelope.t.sol` pins the bound. Don't change the dust floor or the inverse-index encoding without re-running it.
- **Prefer wrapper-fronted oracles for the base-rate and premium slots** (`oracles/wrappers/BaseUpgradableOracleWrapper`, 3-day downstream timelock). Those slots are rate-valued — no level/path continuity requirement — so governance can repoint a failed feed without distorting settlement of open positions. Tenor wrappers carry an immutable `rateConvention` numeric-domain profile (constructor param); Cumulative-profile wrappers reject negative downstream probes at activation and invalidate negative runtime reads, and the premium wrappers (`UpgradableSidedPremiumOracle`, `UpgradableRateOracle` with `requireNonNegative`) do the same unconditionally/opt-in.
- **Never push directly to `main` or `dev`** — feature branches + PRs only.

## Quick navigation

- Settlement core: [Utils.settleSwap](lib/Utils.sol) (line 679), [SwapCore._settleSwaps](SwapCore.sol#L1608)
- Buy logic: [SwapCore.buySwap](SwapCore.sol#L814)
- Bucket math: [Utils.addSwapToBucket](lib/Utils.sol) / `removeSwapFromBucket` (weighted sums + per-member value boxes), `SwapFormulas.calculateBucketUnrealizedPnL` (one aggregate netted-then-capped mark)
- Bucket NAV bounds: [BucketBoundsLib](lib/BucketBoundsLib.sol) — conservative per-bucket `[lower, upper]` bracket of the exact per-swap-clamped PnL, from aggregates + the value boxes, no member enumeration. Mints price at `upper`, burns at `lower`; both collapse to the exact netted mark when no member cap can bind, and bracketed buckets are Chebyshev-mass-capped (a concentrated cohort beside a live box extreme prices the extreme against only the variance-bounded near mass — `SwapFormulas.massCapAxes`, `_massCapFold`/`composeMassCapBounds`). Every bracketed mark is then intersected with `clampEnvelope` (`[min(pnlLo, capBuyerMin), max(pnlHi, −capPoolMin)]`): composeBounds alone pairs the low corner's value with the high corner's overshoot, which on a wide open-band box reaches the backing floor. Also now hosts the exact netted valuation stack (`calculateTotalUnrealizedPnL` / `calculateLpSharePrice` / `computePoolSharePrice`), relocated from Utils for EIP-170 headroom.
- Fee curve: [SwapFormulas.calculateUtilizationFee](lib/SwapFormulas.sol)
- Index resolution: [RateIndexLib.getIndexAt](lib/RateIndexLib.sol), `update`, `initialize`
- Liquidation: [Utils.isSwapLiquidatable](lib/Utils.sol) (line 1497), `liquidateSwap` (line 1568)
- Share price (mint/burn): [VirtualShareLib.poolMintAndAnchorPrices](lib/VirtualShareLib.sol) (mint = accrued-only upper bound, no vesting deduction; anchor = burn price), `quoteDeposit` (what `supplyCollateral` prices off: the same pair plus the shares minted and the post-mint position at the fold's reported-mark bound — never below `getVirtualSharePrice(Conservative)`, within the netting margin of it on a netted book — both returned to the caller — the vault adapter books the latter as its allocation) and `poolBurnPrice` (min of fair/accrued **lower** bounds, vesting-deducted, liquidation-threshold-aware). `getPoolSharePrice` stays the informational netted-fair midpoint (non-transactable). Virtual MTM: `VirtualShareLib.computeVirtualSharePrice`.
- Wrapper: [SwapPositionWrapper.sol](SwapPositionWrapper.sol)
