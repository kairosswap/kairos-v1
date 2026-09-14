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
├── oracles/                  ← reference oracle implementations + adapters (Chainlink, Pyth, cumulativeIndex/)
├── v1.1/                     ← under separate review — OUT of audit/bounty scope (mirrors the layout above)
└── mocks/                    ← test mocks
```

> **`contracts/v1.1/`** holds contracts temporarily pulled from audit/bug-bounty scope while a separate
> review completes; they are still live protocol code. The directory mirrors the tree above
> (`v1.1/adapters/`, `v1.1/oracles/...`) so files move back by reversing the path prefix. Their Foundry
> suites live in `test-foundry/v1.1/` and still run normally. Mocks that only v1.1 code uses live in `v1.1/mocks/`
> (a mock under `contracts/mocks/` is an export root, so one importing v1.1 code would trip the guard). The bounty export excludes both paths and
> **fails closed** if a shipped file's import graph reaches `contracts/v1.1/` — see `bounty/bounty.config.ts`.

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
Used for MTM share-price computation, not for settlement of individual swaps. Stores weighted sums: `lpNotional`, `weightedLpRate` (int256), `weightedEntryTime`, `weightedInverseIndex` (harmonic mean of entry indices, RAY-scaled), `weightedEntryIndex` (arithmetic index moment — every convention; consumed for exact netting on SpotRate, anchors the certified box tightening everywhere), `weightedLnIndex` (signed log index moment — SpotCompoundRate markets only, powers exact SpotCompound netting via the geometric mean; see `SwapFormulas.lnIndexMoment`), `weightedUtilFee`, `weightedRiskPremium`, `weightedFeeTime`, plus `totalBuyerCollateral` and `totalPoolBacking` for liquidation/MTM checks, and the certified-tightening moments `weightedLpRateSq` / `weightedIndexSq` / `minMemberNotional` / `sumNotionalSq` / `weightedFeeSq` / `weightedCapSurplus` / `weightedCapSurplusSq` (consumed by `PoolInternalsLib.certifiedBoxTighten`, which re-derives the value boxes — fee-sum box and cap-surplus box (`minCapSurplus`/`maxCapSurplus`) included — from survivor aggregates on removal, flooring nₘᵢₙ at the fresh survivor-min bound from `sumNotionalSq`). The cap-surplus box tracks the per-member paired-collateral sizing headroom (`PoolInternalsLib.capSurplusOf`, derived from stored fields only); its box-min shifts the fee coordinate at every buyer-cap reconstruction so caps sized off the larger paired quote aren't understated. `weightedRateSq` and `weightedFeeSq` additionally drive the bracket's Chebyshev mass cap (lazily SLOADed from storage only when a scanned bucket lands on the bracketed route — they stay cold on netted books): on a bracketed (cap-bound) bucket, the weighted variance about the hot rate/fee means bounds the notional that can sit near a box extreme (`SwapFormulas.massCapAxes`), and the bracket re-prices as the whole bucket on the clamped box plus a near-mass correction charged at the full-box extreme (`BucketBoundsLib._massCapFold` → `composeMassCapBounds`), so a small live extreme member cannot commandeer the whole bracket; applications are bounded per scan by `MASS_CAP_MAX_PER_SCAN`, and every gate skips back to the full-box bracket. **Adds and removes update *all* weighted terms** (`weightedLnIndex` conditionally on the market's convention — every add/remove path must pass the same convention or the moments desync) — see `Utils.addSwapToBucket` / `removeSwapFromBucket`.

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

**Profit-vest cap.** Each deposit records a profit-vest anchor on the `LpPosition` — `entryPrice` (share price at deposit) and `vestEndTimestamp` (`block.timestamp + admin.lpProfitVestSeconds()`; default 12h, bounded [1h, 7d], timelocked). While the window is active, `withdrawCollateral` burns shares at `min(currentSharePrice, entryPrice)` rather than the live price (anti-NAV-sandwich; `CollateralTokenWithdrawn.capApplied` records when it binds). The cap is one-directional (only the upside is capped; below-anchor exits take the full loss) and uniform across the position. Within a vest window the anchor never ratchets up: a mid-vest top-up **at or above** the anchor holds it steady (an upward move would let existing shares chase the price out of the cap), a top-up **below** the anchor blends it **down** to the share-weighted average of the existing and new shares (so fresh capital can't inherit a stale-high anchor and withdraw a below-anchor recovery uncapped), and it fully resets to the current sharePrice once the window expires or the position fully exits. `vestEndTimestamp` is likewise a **forward-only ratchet** on a still-vesting nonzero position — a top-up stamps `max(vestEndTimestamp, now + lpProfitVestSeconds())`, so a governance *decrease* cannot be pulled onto already-protected capital by a dust deposit; the shorter duration applies to windows opened after it (fresh deposit, expired vest, full exit). A full last-LP exit of an idle pool while capped reverts **E417**. `getLpValue` and `Views.getLpVestState` mirror the cap for off-chain reads.

### 3. Buy — `buySwap` ([SwapCore.sol:814](SwapCore.sol#L814))
Buyer specifies `notionalAmount`, `rateBound` (rate slippage cap), `maxMarkup` (fee+premium cap), `maxTotalIn` (cap on total tokens pulled = buyer collateral + `protocolFee` + `liquidationBounty`; reverts **E513**), and `onBehalfOf`. SwapCore:
1. Computes `availableLiquidity` (LP-side capacity given current pool, base rate, term, leverage)
2. Computes utilization fee via path-independent integral over `[uPre, uPost]` ([SwapFormulas.calculateUtilizationFee](lib/SwapFormulas.sol)) — splitting trades doesn't change total fee
3. Reads `riskPremium` from oracle (0 if none)
4. Charges buyer `notional * (baseRate + utilFee + riskPremium) * term / (leverage * YEAR)` plus `liquidationBounty`
5. Locks LP collateral `notional * baseRate * term / (leverage * YEAR)` from `pool.totalCollateral` into `pool.lockedCollateral`
6. Snapshots `entryFloatingIndex` from `rateIndex` and writes `SwapPosition`
7. Adds to bucket `(entryTimestamp / bucketInterval) % numBuckets` and appends to `expiryQueue[marketId]`

For `BUY_FLOATING`, `swap.swapRate` is left at 0 — the floating rate is derived at settlement from `entryFloatingIndex` vs `expiryIndex`.

### 4. Index updates — `updateMarketRateIndex` ([SwapCore.sol:1342](SwapCore.sol#L1342))
Permissionless. Snapshots into `rateIndex.snapshots[oracle]` (uint48 ts + uint208 value). Dedup window is `MIN_SNAPSHOT_GAP` (12s) — within that, the last entry is overwritten. Settlement requires a snapshot **at or after** the target time; if none exists it reverts **E450** — but only until `expiry + admin.settlementGracePeriodSec()` (default 14d, bounds [7d, 90d], timelocked); past that, settlement falls back to the extrapolated last-known index (see §5).

### 5. Settlement — `makePayment(swapIds[])` → `_settleSwaps` ([SwapCore.sol:1608](SwapCore.sol#L1608))
For each swap:
1. Reverts E500 if missing, E501 if already settled, E506 if not yet expired (or, for early exit, `block.timestamp < swapExpiry`).
2. **Normal expiry uses stored `swap.baseRate` — no oracle call.** Only `isEarlyExit` paths fetch fresh base rate via `Utils.getBaseRateOracle(oracle, remainingTenor)`, which reverts on stale.
3. Best-effort calls `updateMarketRateIndex` while inside the settlement grace window (a REAL oracle read is attempted first, in the same tx; past the grace this uncapped attempt is **skipped** so a gas-burning reference dependency cannot eat all but 1/64 of the tx gas and leave `resolveExpiryIndex`'s E451 gas gate unpassable at any gas limit — there, the fixed-budget adjudication retry is the first oracle attempt), then resolves the index via `Utils.resolveExpiryIndex`: if no snapshot exists at or after `entryTimestamp + swapTerm`, it **reverts E450 while inside `expiry + admin.settlementGracePeriodSec()`** (default 14d; keepers must snapshot post-maturity for settlement to proceed in this window). Once the grace elapses, the failed update is **adjudicated before any fallback**: it is retried once with a guaranteed gas budget (`E451` if the caller can't fund it — gas starvation can never force the fallback), and a successful retry resolves on real data. Only when the update fails despite the guaranteed budget (genuinely dead/invalid/garbage oracle) does settlement proceed at `getIndexAt`'s extrapolation of the frozen snapshot history (deterministic; emits `ExpiryIndexExtrapolated`) and **terminate the market for new swaps** (same effect/event as `terminateMarket`). This is what keeps a permanently dead oracle from bricking settlement or holding the E415 LP freeze open forever.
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

### 7. Liquidation — `liquidateSwap` ([SwapCore.sol:1224](SwapCore.sol#L1224))
Anyone can call. `Utils.isSwapLiquidatable` checks if either side's prefunded collateral is insufficient to cover MTM at current index. If liquidatable, `Utils.liquidateSwap` force-settles and pays the liquidator the prefunded `liquidationBounty`. Bounty is **always** prefunded — non-liquidated swaps return it to the buyer at normal expiry.

## Where state mutations live

| State                             | Owner                                                  |
|-----------------------------------|--------------------------------------------------------|
| `markets`, `allMarketIds`         | SwapCore (init via `Utils.initializeMarket`)           |
| `swapPositions`                   | SwapCore (writes via `Utils.settleSwap`, `liquidateSwap`) |
| `markets[id].pool`                | `Utils._applyPoolValueChanges`, `_applyLockedCollateralReduction` (settlement/liquidation); SwapCore directly on supply/withdraw. **Every `totalCollateral` mutation must be preceded by a pre-mutation `Utils.accrueUtilAvg` — see gotcha 15** |
| `buckets`                         | `Utils.addSwapToBucket` / `removeSwapFromBucket`       |
| `lpPositions`                     | SwapCore directly (`supplyCollateral` / `withdrawCollateral`) |
| `rateIndex` (indices, snapshots, CRT, conventions) | `RateIndexLib` only |
| `expiryQueue`, `expiryQueuePointer` | SwapCore append; `Utils.tryAdvanceExpiryPointer` advances |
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
7. **LP entry/exit blocks while expired-unsettled swaps exist** (`_revertIfExpiredUnsettled`, E415). Bucket MTM is only accurate when expired-unsettled positions are flushed first — this invariant guards `_resolveBucketExpiryIndices` correctness. A dead reference oracle no longer holds this gate open forever: each stuck swap becomes fallback-settleable at `expiry + admin.settlementGracePeriodSec()`, so a market winds down within `swapTerm + grace` of oracle death, after which `lockedCollateral == 0` and LPs exit via the oracle-free idle-pool path. Deposits stay blocked during the outage (`supplyCollateral` requires a live index update) — no new money can enter an unpriceable market.
8. **Settlement is order-independent across the same `makePayment` batch.** Pool-side underwater conditions can occur if many late-settled swaps converge — that's what `liquidateSwap` and `collateralZeroed` are for. Don't add per-swap "must settle in order" assumptions.
9. **Escrow fallback is critical for blacklisted recipients.** Any new transfer path must use `Utils._transferOrEscrow` or equivalent; never `SafeERC20.safeTransfer` to a buyer address directly without escrow fallback.
10. **`onBehalfOf` authorization is bidirectional consent.** `setAuthorization(operator, true)` lets operator act on caller's behalf. `SwapPositionWrapper.wrap` requires the buyer to authorize the wrapper, then calls `transferSwapPosition` to take custody.
11. **Market struct field order is load-bearing for the positional getter tuple.** Don't reorder without updating callers that destructure it. The auto-getter returns **all 22 fields including the nested `Pool` substruct** (verified against the compiled ABI — `Market` has no mappings or dynamic arrays, so nothing truncates the tuple).
12. **`deployedContracts.ts` is regenerated on deploy and currently matches `Types.sol`** (verified Aug 2026 across chains 1/8453/11155111, including the nested `Pool` tuple). `Types.sol` remains the source of truth if they ever diverge — but don't assume the ABI is stale.
13. **LP withdrawals are profit-vest-capped.** While an LP's vest window is active, `withdrawCollateral` burns at `min(currentSharePrice, entryPrice)`, not the live share price (anti-NAV-sandwich; see Lifecycle §2). The cap is one-directional — the anchor never ratchets up mid-vest, blends **down** (share-weighted) on a below-anchor top-up, and resets only on vest expiry or full exit; new withdraw/transfer paths must respect it. `getLpValue` mirrors it; `getVirtualSharePrice` does **not** (pool-level, no per-LP cap).
14. **A Cumulative pair's fixed/floating base oracles must share ONE observation ring.** `RawIndexBaseRateV1` / `RawMorphoBaseRateV1` are VIEWS over their compounded parent (`IndexBaseRateV1` / `MorphoBaseRateV1`) — they hold no ring, no `poke()`, and read the parent's `realizedTwar()` / `blendedCcForTenor()`. This makes the raw (floating) quote and the compounded (fixed) quote two transforms of one snapshot, so `compounded ≥ raw` at every block by the convexity of the tenor bump; independent rings could invert and let a paired equal-notional position drain both LP pools (and the transient-liquidity trick rode on that inversion). `createMarket` enforces it via `Utils.enforceSharedBaseRing` (**E615**): if either slot advertises `ISharedRingBaseRate.baseRateRing()`, both must resolve to the same non-zero ring. The `UpgradableTenorRateOracle` wrapper freezes the ring identity at construction and rejects a retarget to a different ring (check (D)). **Only the compounded parent is poked** — one ring feeds both sides. Non-ring base oracles (mocks, Chainlink-fed) advertise no ring and are unaffected.

15. **Every `pool.totalCollateral` mutation must be preceded by `Utils.accrueUtilAvg` on the PRE-mutation total.** The utilization-fee EMA (`utilAcc`) is the anti-JIT defense, and `SwapFormulas.projectUtilAvg` credits whatever spot it is handed with the full elapsed window — so mutating first and accruing later grants value residence time it never had. There are four write sites: `supplyCollateral` and `withdrawCollateral` in SwapCore, and `Utils._applyPoolValueChanges` reached from `settleSwap` / `liquidateSwap`, hooked at their SwapCore callers (`_settleSwaps`, inside the per-swap loop, and `liquidateSwap`). Use `SwapCore._accrueUtilAvgPreMutation(marketId, pool)` — it stores the clamped `min(EMA, spot)` return, never the raw EMA. `withdrawCollateral` is the one deliberate exception: it discards the return and hard-ratchets to the POST-withdrawal pool instead. The discipline is by-convention at the call site — `_applyPoolValueChanges` cannot reach the accumulator slot, which lives in SwapCore — **so any new pool-mutating path must add the hook itself.** Regression coverage: `test-foundry/SeasonedUtilFee.t.sol` §8 and `test-foundry/zz_POCs/M19PoolGainSeasoning_Resolved.t.sol`.

## Access control

- **Protocol-level**: `SwapCore` itself is **ownerless** — it has no `owner()` and no `onlyOwner` entry points. All protocol-level authority lives in the separate `Admin` contract (`Ownable2Step`), which owns fee config + multisig behind its own timelock; `SwapCore` reads it through the `admin` pointer.
- **Upgrade-level**: the `SwapStore` (the protocol address) can be repointed at new SwapCore logic ONLY by its immutable `SwapStoreGovernor` — `Ownable2Step` (7-day ownership timelock, renounce-ownership disabled), 3-day queue → activate with admin-pinning and code-health probes at both ends, cancellable, plus a one-way 3-day-timelocked `queueRenounceUpgradability` → `activateRenounceUpgradability` that freezes the implementation forever. Two owner-compromise bounds: every matured pending (implementation, renouncement, ownership acceptance) expires `ACTIVATION_WINDOW` (14 days) after its eta and must be re-queued; and a cancel-only `guardian` key (self-transferable only, owner can't touch it, retired at renounce) can veto any pending change. Until renounced, the governor owner is the most powerful principal in the protocol (a logic swap can move all store-held funds and reach satellite allowances) — see `docs/UPGRADE_SAFETY.md`.
- **Market-level**: `marketOwner` per market, with two-step transfer (`transferMarketOwnership` → `acceptMarketOwnership`). Owner controls `lpWhitelistEnabled`, `terminateMarket`, and per-market LP whitelist.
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
- **Prefer wrapper-fronted oracles for the base-rate and premium slots** (`oracles/wrappers/BaseUpgradableOracleWrapper`, 3-day downstream timelock). Those slots are rate-valued — no level/path continuity requirement — so governance can repoint a failed feed without distorting settlement of open positions. Tenor wrappers carry an immutable `rateConvention` numeric-domain profile (constructor param); Cumulative-profile wrappers reject negative downstream probes at activation and invalidate negative runtime reads, and the premium wrappers (`UpgradableSidedPremiumOracle`, `UpgradableRateOracle` with `requireNonNegative`) do the same unconditionally/opt-in.
- **Never push directly to `main` or `dev`** — feature branches + PRs only.

## Quick navigation

- Settlement core: [Utils.settleSwap](lib/Utils.sol) (line 679), [SwapCore._settleSwaps](SwapCore.sol#L1608)
- Buy logic: [SwapCore.buySwap](SwapCore.sol#L814)
- Bucket math: [Utils.addSwapToBucket](lib/Utils.sol) / `removeSwapFromBucket` (weighted sums + per-member value boxes), `SwapFormulas.calculateBucketUnrealizedPnL` (one aggregate netted-then-capped mark)
- Bucket NAV bounds: [BucketBoundsLib](lib/BucketBoundsLib.sol) — conservative per-bucket `[lower, upper]` bracket of the exact per-swap-clamped PnL, from aggregates + the value boxes, no member enumeration. Mints price at `upper`, burns at `lower`; both collapse to the exact netted mark when no member cap can bind, and bracketed buckets are Chebyshev-mass-capped (a concentrated cohort beside a live box extreme prices the extreme against only the variance-bounded near mass — `SwapFormulas.massCapAxes`, `_massCapFold`/`composeMassCapBounds`). Also now hosts the exact netted valuation stack (`calculateTotalUnrealizedPnL` / `calculateLpSharePrice` / `computePoolSharePrice`), relocated from Utils for EIP-170 headroom.
- Fee curve: [SwapFormulas.calculateUtilizationFee](lib/SwapFormulas.sol)
- Index resolution: [RateIndexLib.getIndexAt](lib/RateIndexLib.sol), `update`, `initialize`
- Liquidation: [Utils.isSwapLiquidatable](lib/Utils.sol) (line 1497), `liquidateSwap` (line 1568)
- Share price (mint/burn): [VirtualShareLib.poolMintAndAnchorPrices](lib/VirtualShareLib.sol) (mint = accrued-only upper bound, no vesting deduction; anchor = burn price) and `poolBurnPrice` (min of fair/accrued **lower** bounds, vesting-deducted, liquidation-threshold-aware). `getPoolSharePrice` stays the informational netted-fair midpoint (non-transactable). Virtual MTM: `VirtualShareLib.computeVirtualSharePrice`.
- Wrapper: [SwapPositionWrapper.sol](SwapPositionWrapper.sol)
