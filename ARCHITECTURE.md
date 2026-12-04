# KairosSwap — Architecture & Money-Movement Guide

Audience: **humans and AI agents** onboarding to the protocol — especially agents
assisting bounty participants. Everything here is verified against source at the
cited `file:line` locations; if this doc and the code disagree, the code wins and
this doc should be fixed.

**Reading order for a new agent/auditor:**
1. `contracts/CLAUDE.md` — authoritative file map, lifecycle, invariants & gotchas
2. `contracts/interfaces/Types.sol` — structs/enums, incl. the RateConvention hazards
3. `contracts/lib/Errors.sol` + `ERROR_CODES.md` — error-code families
4. `test-foundry/AuditorIntro.t.sol` — executable 9-chapter walkthrough (`forge test --match-contract AuditorIntroTest -vvvv`)
5. This doc — architecture, then §3 money movement
6. `SCOPE_ASSUMPTIONS.md`, `test-foundry/README.md` (suite layout + test-authoring footguns)

---

## 1. What it is

On-chain **interest-rate swaps**. A "market" is a paired `(BUY_FIXED, BUY_FLOATING)`
instance over one ERC20 `swapToken`, two oracles (reference/floating index + base
swap rate), and a fixed `swapTerm`. **LPs** supply the token to a share-based pool
that backs the floating side of every trade. **Buyers** post a leveraged sliver of
collateral (the rate-carry of the notional, not the notional) and get a fixed-term
position that nets fixed-vs-floating at expiry, earlier by choice, or forcibly when
underwater.

Numeric conventions: token amounts in **native token decimals**; rates/fees in
**WAD** (1e18); oracle indices in **RAY** (1e27); `YEAR = 31536000`. Rates are
`int256` throughout — negative rates are valid on spot conventions; never cast to
`uint` when reasoning about them.

## 2. Contract architecture

```
                          ┌────────────┐  fees/config (timelocked)
                          │  Admin.sol │◄─────── owner (7d timelock, 2-step)
                          └─────┬──────┘
                                │ reads fee rates / multisig / vest window
┌──────────────┐  DELEGATECALL  ▼
│ SwapFormulas │◄──┐   ┌──────────────────┐      ┌─────────────────────┐
│  (pure math) │   ├───┤   SwapCore.sol    │◄────►│ Oracles              │
├──────────────┤   │   │  ALL state lives  │      │  RiskRateOracle      │
│ Utils        │◄──┤   │  here; libraries  │      │  IndexBaseRateV1     │
│ (biz logic)  │   │   │  run in its ctx   │      │  cumulativeIndex/*   │
├──────────────┤   │   └───┬──────────┬────┘      │  wrappers/Upgradable*│
│ RateIndexLib │◄──┤       │          │           └─────────────────────┘
│ VirtualShare │◄──┘       │          │
└──────────────┘           ▼          ▼
              ┌────────────────┐  ┌──────────────────────────┐
              │ SwapPosition-  │  │ Morpho VaultV2 adapters   │
              │ Wrapper (ERC721│  │  KairosMarketAdapter (LP) │
              │ custody NFT)   │  │  KairosBuyerAdapter (buy) │
              └────────────────┘  └──────────────────────────┘
```

Key structural facts:

- **`SwapStore` holds all funds and all state; `SwapCore.sol` is a stateless
  logic module.** The store (`SwapStore.sol`) delegatecalls every call into the
  current SwapCore implementation, so SwapCore's storage layout is executed in
  the store's context and all tokens sit at the store's address — which is the
  protocol address users, satellites, and indexers bind to, stable across logic
  upgrades. `Utils`, `SwapFormulas`, `RateIndexLib`, `VirtualShareLib` are
  linked libraries executed via **DELEGATECALL** (store → SwapCore code →
  library code, all in the store's context) — every "transfer inside Utils"
  moves funds from/to the **store's** balance with the original caller as
  `msg.sender` (Utils.sol:1238-1240). When auditing a Utils function, its
  storage IS SwapStore's storage. All protocol events emit under the store
  address.
- **`SwapFormulas` is pure** — never touches storage; auditable as a unit.
- **Markets are created in pairs** sharing token/term/oracles/buckets,
  cross-linked via `correspondingMarketId`.
- **The rate index is global per-oracle** (append-only snapshots, binary search,
  12s dedup gap) and its `RateConvention` is **immutable after first use** (E607):
  every market sharing an oracle shares index history and convention.
- **Positional getters are load-bearing.** `markets()` returns a 22-field tuple,
  `swapPositions()` a 14-field tuple; consumers decode BY POSITION, and the 22-way
  destructure doesn't even fit the EVM stack (tests use `staticcall` +
  `abi.decode` — see AuditorIntro `_market()`). Reordering `Types.Market` fields
  silently corrupts every consumer.
- **SwapCore sits behind `SwapStore`** (standard ERC-1967 implementation slot;
  the store declares ZERO ordinary storage — any state variable added to it
  would alias a SwapCore slot). Its sole upgrade authority is the immutable
  `SwapStoreGovernor`: `Ownable2Step` (7-day ownership timelock), 3-day
  queue → activate implementation repoint with admin-pinning
  (`newImpl.admin() == currentImpl.admin()`), and a one-way, 3-day-timelocked
  renounce that freezes the pointer forever — mirroring the oracle wrappers'
  governance shape. Every matured pending change (implementation, renouncement,
  ownership acceptance) expires 14 days after its eta (`ACTIVATION_WINDOW`) and
  must be re-queued, and a cancel-only `guardian` key — self-transferable,
  untouchable by the owner, retired at renounce — can veto any pending change,
  so owner-key compromise alone cannot push an upgrade through the timelock. **Admin and the libraries remain proxy-free** (their
  upgrade = redeploy + a timelocked SwapCore logic upgrade that links them).
  SwapCore's storage layout is live proxy storage: append-only forever, no
  reorders/retypes, `ReentrancyGuard` stays the first storage-bearing base.
- Oracle *wrappers* (`BaseUpgradableOracleWrapper`) are the upgrade layer **for
  the base-rate and risk-premium slots only**: timelocked downstream swap,
  emergency cutoff, permanent renounce. They must NOT front a
  Cumulative-convention `referenceRateOracle` — the reference index is
  level-valued and a downstream repoint would splice unrelated accumulators
  (audit finding); Cumulative reference rates read first-party
  `cumulativeIndex/*` adapters directly.
- **No global pause.** Per-market `terminateMarket` stops new buys (E304) but
  supply/withdraw/settlement/early-exit keep working for existing exposure.
- **Admin can never move protocol-held funds.** Its levers are fee rates
  (protocol fee ≤ 3%, 3-day timelock to raise, instant disable; creator share
  ≤ 25%), multisig rotation, creation fee, vest window — fees only stream out at
  buy/create time (Admin.sol:11-36, 144-283).
- **The SwapStoreGovernor owner CAN, until renounced, replace the logic that
  custodies all funds** — including, via the satellites' standing infinite
  allowances to the store address, adapter-held balances. The protection is a
  3-day public queue (`ImplementationQueued`) that watchers must alarm on, plus
  admin-pinning and the health probe. Renouncing upgradability (one-way,
  timelocked) permanently restores the "nobody can move protocol funds"
  invariant.

## 3. Money movement

The core mental model: **tokens sit in SwapCore; most "movements" are accounting.**
Three real custody pools inside SwapCore's single token balance:

| Bucket | Meaning |
|---|---|
| `pool.totalCollateral` | LP-owned assets (per market). Grows on supply, buyer losses, early-exit fees; shrinks on withdraw, buyer wins. |
| `pool.lockedCollateral` | **Pure earmark**, a slice of `totalCollateral` reserved as max-loss backing for open swaps. `buySwap` increments it with NO token transfer (SwapCore.sol:902). |
| Everything above pool totals | Buyer `collateralBalance`s + prefunded `liquidationBounty`s + `escrowedCollateral` — held by SwapCore but NOT pool state. |

Asserted on-chain-ish invariants (`test-foundry/invariants/PoolAccountingInvariant.t.sol`):
`locked ≤ total` per market; `token.balanceOf(SwapCore) ≥ Σ totalCollateral`
(deliberately a lower bound — buyer money sits on top); share price ≥ 1e12 floor.

### 3.1 Flow-by-flow

**createMarket** (SwapCore.sol:174-296) — creator pays the market-creation fee if
configured. ETH path: fee forwarded to multisig post-state; if the multisig can't
receive, the fee is **foregone** and refunded; a failed excess-refund reverts the
whole creation (E151) so ETH never strands. ERC20 path: pull-then-forward with an
exact-receipt check (E152 — the only balance-diff check in the protocol) and
refund-on-undeliverable (Utils.sol:1298-1310).

**supplyCollateral** (SwapCore.sol:544-703) — pulls `amount` from **msg.sender**
(bundler pattern; credits shares to `onBehalfOf`). Shares minted at
`getPoolSharePrice` (first deposit = 1 WAD exactly). Stamps the profit-vest anchor:
`entryPrice` + `vestEndTimestamp = now + lpProfitVestSeconds` (default 12h).
Gated by E414 (underwater pool), E415 (expired-unsettled swaps), E728 (index at
floor), E201 (whitelist, when enabled).

**withdrawCollateral** (SwapCore.sol; the burn body is `VirtualShareLib.withdraw`) — pays
`receiver` (operator routing via `setAuthorization`, E206). **Vest cap**: while vesting and
share price > entry, burns at `entryPrice` — i.e. `min(current, entry)` — the
anti-NAV-sandwich rule. Last-LP guards: 1-share retention with active swaps
(E416), capped idle full-exit refused (E417), clean last exit sweeps dust. Can
never dip into `lockedCollateral` (E405). `withdrawCollateralWithValuation` is the vault
adapter's entry to the same burn: one book valuation prices it, runs the permissionless
forced-exit guards (E420–E422) and returns the position's post-withdraw value.

**buySwap** (SwapCore.sol:724-942) — ONE pull from the buyer
(`totalBuyerRequired`, SwapCore.sol:853/907), then routed:

| Component | Formula (source) | Destination |
|---|---|---|
| Buyer collateral | `ceil(notional·ceil((|baseRate|+utilFee+riskPremium)·term/YEAR)/leverage)` (SwapFormulas.sol:105-123) | stays in SwapCore as `swap.collateralBalance` |
| Utilization fee + risk premium | integral over `[uPre,uPost]` — path-independent (splitting a trade changes nothing) | **not transferred anywhere at buy time** — they inflate collateral and are baked into `swapRate`; they reach the LP pool only through settlement netting |
| Protocol fee | `mulDiv(notional, feeRate·term, YEAR·WAD)` (SwapCore.sol:845) | split immediately: creator gets `× creatorFeeShare`, remainder → multisig; **if the multisig can't receive, refunded to the payer** (forego, Utils.sol:1270-1276) |
| Liquidation bounty | `collateral × liquidationIncentive / WAD` (SwapCore.sol:850) | **prefunded** by the buyer, held OUTSIDE `collateralBalance`; paid to a liquidator or refunded at healthy settlement |

Simultaneously `pool.lockedCollateral += LP backing` (accounting only). Slippage
gates in order of interest: E510 (rateBound), E511 (maxMarkup), E513 (maxTotalIn —
needed because collateral uses `abs(baseRate)`, so a rate move can pass rateBound
yet inflate the pull).

**makePayment / settlement** (SwapCore.sol:1373-1505 → Utils.settleSwap:334-525) —
permissionless, batch. Normal expiry uses the **stored** entry rates (no oracle
call) but requires an index snapshot **at/after maturity — E450, never
extrapolates**; keepers must poke `updateMarketRateIndex`. Net obligation is
capped at the loser's posted amount (`collateralZeroed` if the pool side binds):
- buyer owes → `pool.totalCollateral += net` (accounting); buyer receives
  `collateral − net + bounty` via `_transferOrEscrow`.
- LP owes → `pool.totalCollateral −= net` (capped at backing); buyer receives
  `collateral + net + bounty` in one transfer.
- always: backing unlocks (`lockedCollateral −=`), bounty returns to the buyer.
- `settlementPayouts[swapId]` records the payout **XOR** the transfer failed and
  the full amount sits in `escrowedCollateral[swapId]` — mutually exclusive
  (SwapCore.sol:1345-1350).

**exitSwapEarly** (SwapCore.sol:993-1032) — same settlement engine, asymmetric
pricing: accrued leg at the LIVE index + projected remainder closed out at a
FRESH base rate for the remaining tenor (stale oracle reverts). The early-exit
fee (`net × earlyExitFee`) is charged **against the buyer in either direction**
and nets into the LP pool — it can even flip who pays (Utils.sol:626-640). E552
guards the buyer's total entitlement (payout + escrow). Carries the same E415
gate as LP supply/withdraw: while a matured-unsettled swap sits at the market's
expiry-queue head the exit refuses, because the forced-exit vesting hook
(`PoolInternalsLib.vestSettlementJump`) can only trust its exact marginal mark
on a bucket with no matured bystander. Settling the head is permissionless and
needs less than early exit does (no base-rate quote), so the caller can always
clear it first. Any NAV the exit crystallizes beyond the pool's conservative
mark is vested back over `min(canceled term, MAX_VEST_DRIP = 30d)`, not credited
to share price at once.

**liquidateSwap** (SwapCore.sol:1092-1178 → Utils:1048-1165) — permissionless,
pre-expiry only, triggered on **accrued** payments only (no projection):
- buyer underwater (`net ≥ collateral`): liquidator gets the prefunded bounty;
  ALL buyer collateral accrues to the pool; buyer gets nothing.
- pool underwater (`net ≥ backing − reward`): liquidator gets
  `backing × incentive`; buyer gets `backing − reward + own collateral + own
  bounty` via `_transferOrEscrow`; pool loses the backing (can zero).
- The liquidator payout is a plain `safeTransfer` (a blacklisted liquidator's own
  call reverts — someone else liquidates); only BUYER payouts use escrow.

**claimEscrow** (SwapCore.sol:494-512) — owner or authorized delegate may call,
but funds go **only to `swap.userAddress`**. CEI (zeroed before transfer);
reverts if the recipient still can't receive — retry later.

### 3.2 The escrow rule (critical invariant)

Every buyer-bound payout goes through `Utils._transferOrEscrow`:
a raw call decoding optional returns (USDT-safe), where failure — revert OR
`false` — does **not** revert settlement; the payout is credited to
`escrowedCollateral`. Why it matters: settlement unlocks LP backing and clears
the E415 gate. If a blacklisted receiver could revert settlement, one poisoned
position would freeze LP entry/exit for the whole market forever.
**Flag any new `safeTransfer(buyer, …)` path in review** (rule 9 in contracts/CLAUDE.md).

**Bound on the rule**: the fallback survives a recipient that *cannot* receive,
not one that can *run code* — see SCOPE_ASSUMPTIONS.md §ERC20 Swap Tokens, which
puts callback-capable (ERC777-class) `swapToken`s outside the supported set
rather than defending against them.

### 3.3 Token assumptions & places funds can sit

- **Fee-on-transfer / rebasing tokens are unsupported** for `swapToken`
  (`createMarket` natspec): accounting trusts nominal amounts everywhere except the
  creation-fee pull (E152). A deflationary token silently breaks solvency.
- **Transfer-callback (ERC777-class) tokens are unsupported** for `swapToken`:
  `transfer()` must not hand control to the recipient, or the escrow fallback is
  defeatable (§3.2). Market creation is permissionless, so this is a per-market
  property an LP must check before supplying.
- Funds can legitimately sit in: `escrowedCollateral` (until claimable); a wiped
  pool's dead shares (fresh deposits diluted — SwapCore.sol:527-538; the LP
  adapter refuses these pools); E415/E450/E417 temporary freezes.
- **SwapCore has no sweep/rescue** — tokens donated directly to it are absorbed
  into the solvency buffer permanently. Adapters recover donations only via
  their vault's `ACTION_SWEEP`.
- `KlaimKrystals` hardcodes a 6→18 decimal multiplier (KlaimKrystals.sol:41) and
  reads `swap.collateralBalance` for settled swaps — which settlement zeroes
  (Utils.sol:509). Rewards-only surface, but inconsistent by construction.

## 4. Where bugs are most likely to live (agent triage map)

Ranked areas to steer bounty hunters toward, with the tests that pin current behavior:

1. **RateConvention MIN_INDEX floor hazards** — SpotRate silently understates
   negative accrual; SpotCompound bricks settlement near the floor (`lnWad(0)`).
   Docs in Types.sol/External.sol; gates in `MinIndexFloorGate.t.sol`,
   `NegativeBaseRateGate.t.sol`. Any oracle adapter that can return negative
   rates un-clamped is a finding. Also a finding: any deploy/config path that
   puts an upgradable wrapper in front of a Cumulative `referenceRateOracle`
   (forbidden — audit finding; see contracts/CLAUDE.md).
2. **Settlement index resolution** — E450 no-extrapolation, snapshot
   interpolation, keeper liveness (`SettleOracleStale.t.sol`,
   `OracleIndexDrift.t.sol`, `ExtrapolationTest.t.sol`).
3. **Bucket MtM accuracy** — buckets are weighted aggregates used ONLY for share
   pricing, never settlement; E415/E729 protect them
   (`BucketAggregationBias.t.sol`, `ExpiredUnsettledGate.t.sol`,
   `SurgicalTimeDiscount.t.sol`). Any path that mutates a swap without updating
   ALL bucket weighted terms is a finding.
4. **LP share-price manipulation** — vest cap (`min(current, entry)` burn,
   one-directional blend-down anchors), 1-block lock, JIT/seasoned utilization
   fee (`LpProfitVest.t.sol`, `SeasonedUtilFee.t.sol`, `SharePriceFuzz.t.sol`).
5. **Escrow discipline** — §3.2. Also the `settlementPayouts` XOR
   `escrowedCollateral` bookkeeping consumed by the NFT wrapper and buyer
   adapter (`SwapPositionWrapper.t.sol`, `BuyerAdapterCloseoutNav.t.sol`).
6. **Authorization surface** — `setAuthorization` grants FULL financial control
   (routing withdrawals anywhere, reassigning positions) BY DESIGN
   (`OperatorAuthorization.t.sol` documents the intent). Bugs live in paths that
   *forget* the gate, not in its breadth.
7. **Decimals/scaling seams** — native decimals × WAD × RAY conversions
   (`Utils.toWad`, `normalizeToWadSigned`; `MultiDecimalToken.t.sol` covers
   6/8/18).
8. **Adapter NAV honesty** — buyer-adapter `realAssets()` is running MTM, not a
   realizable quote; permissionless `makePayment` must not move NAV
   (`H01*Invariant.t.sol` files).

BUY_FIXED buyer-side liquidation under the Cumulative convention depends on
leverage. The buyer prefunds `1/L` of the full-term fixed leg, and the monotone
index clamp keeps the floating leg `>= 0`. At `L <= 1` the prefund covers the
whole term, so it is unreachable (`Liquidation.t.sol` pins this at the fixture's
L = 0.95; the Hardhat suite silently skipped it). At `L > 1` — every live
mainnet market (1.75-8) — it IS reachable: once the fixed leg accrued net of
the floating leg exceeds the prefund, roughly after `T/L` of the term if the
floating rate collapses to 0 (`test-foundry/fixedrate/FixedRateLoanBandFloor.t.sol`
pins this at L = 2).

## 5. Practical notes for agents

- Error families (lib/Errors.sol): E1xx config · E2xx auth · E3xx market ·
  E4xx pool (E45x settlement index) · E5xx swap · E6xx oracle · E7xx validation.
  Full list in `ERROR_CODES.md`.
- Test commands, suite layout, and test-authoring footguns (via-IR + `vm.warp`
  timestamp caching, MockOracle back-fill semantics, halmos/forge build-cache
  races, positional-getter stack depth): `test-foundry/README.md`.
- The bounty export ships the onboarding docs (this file, `contracts/CLAUDE.md`,
  `ERROR_CODES.md`, `SCOPE_ASSUMPTIONS.md`, `test-foundry/README.md`, `LICENSE`)
  verbatim and hash-pinned — the list lives in `bounty/bounty.config.ts` → `docs`.
  Add new docs there; the export fails closed if one goes missing.
- `contracts/dev/**` and `deploy/deprecated/**` are out of audit scope signal —
  see `SCOPE_ASSUMPTIONS.md`.
