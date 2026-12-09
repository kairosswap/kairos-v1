# Kairos Protocol: Scope Assumptions for Security Audit

**Version**: 1.0
**Last Updated**: 2026-10-05
**Protocol**: Kairos Interest Rate Swap AMM

---

## Overview

This document defines scope assumptions for security analysis of the Kairos protocol. These assumptions clarify the system's intended behavior, trust boundaries, and security model for auditors who cannot ask clarifying questions.

**Guiding principle**: These are inputs describing the system's design, not assertions that the system is secure or validated.

### Contracts Out of Scope for This Snapshot (`contracts/v1.2/`)

The contracts below are **out of audit and bug-bounty scope** for this snapshot. They have not yet
been through a security review and are expected to enter scope once one completes. Their source is
**not shipped** with this export, and neither are the Foundry suites that target them. Parts of this
document and `ARCHITECTURE.md` may still describe them, because some are deployed — that context is
provided to explain how the in-scope contracts are used, not to place these contracts in scope.

| Area | Contracts |
|------|-----------|
| Fluid oracles | `CumulativeIndexBorrowFluid`, `FluidKinkRateMaximum`, `IFluidLiquidity` (`interfaces/fluid/`) |
| Capped base rate | `CappableIndexBaseRateV1`, `CappedIndexBaseRateV1`, `IBaseRateMaximum` |
| Pricing oracle | `FixedRatePricingOracle` |
| Oracle wrappers | `UpgradableCumulativeRateOracle` (the `cumulative` wrapper kind was removed from deploy tooling after an audit finding; `BaseUpgradableOracleWrapper` and the rate / tenor / sided wrappers remain in scope) |

`CumulativeIndexBorrowAave`, `AbstractCumulativeIndex`, `IndexBaseRateV1`, `BaseTimelockedOracle`
and `BaseUpgradableOracleWrapper` remain **in scope** — the excluded contracts above are siblings or
subclasses of them, not replacements.

The `MockVaultV2` / `MockVaultV2Factory` test doubles for the Morpho Vault V2 interfaces ship under
`test-foundry/mocks/v1.1/` so the adapter suites run; like every mock, they are not in scope.

---

## 1. System Context

### What Kairos Is

Kairos is a **decentralized interest rate swap automated market maker (AMM)**. It enables two participant types:

- **Liquidity Providers (LPs)**: Supply collateral to markets and earn fees from swap transactions
- **Buyers**: Enter interest rate swap positions by providing collateral to trade rate exposure

Each underlying rate market consists of **two paired sub-markets**:
- **Fixed Rate Market** (rateType = 0): Buyers pay fixed rates, receive floating rates
- **Floating Rate Market** (rateType = 1): Buyers pay floating rates, receive fixed rates

Swap pricing is determined by:
1. Base rate from oracle(s). The baseRateOracle is shared between corresponding markets.
2. Utilization fee (kinked model based on LP liquidity usage)
3. Optional risk premium. riskPremiumOracles can be shared or unique between corresponding markets.

### What Kairos Is Not (Out of Scope)

- **Not** a lending protocol (collateral is for swap payment obligations, not borrowing)
- **Not** a derivatives exchange with order books (AMM-based pricing only)
- **Not** a cross-chain protocol (single-chain deployment assumed)
- **Partially upgradeable**: SwapCore logic sits behind `SwapStore` (ERC-1967 delegatecall store) and is replaceable ONLY via `SwapStoreGovernor`'s 3-day timelocked queue → activate flow, until the one-way timelocked renounce freezes it permanently. Admin, libraries, oracles, and satellites remain immutable post-deployment (oracle wrappers keep their own pointer-repoint layer).
- **Not** a governance-minimized protocol (owner roles exist with meaningful powers)

### Consensus-Critical vs. Non-Consensus Elements

**Consensus-critical** (deterministic, must match across all nodes):
- Swap ID generation: `keccak256(marketId, userAddress, timestamp, nonce)`
- Bucket assignment: `(entryTimestamp / bucketInterval) % numBuckets` — deterministic by design, allows users to influence bucket via entry timing
- Payment calculations given oracle rates
- Collateral requirement calculations
- Liquidation trigger conditions (accrued payment ≥ available collateral)

**Non-consensus** (dependent on external data or off-chain inputs):
- Oracle rate values (trusted external dependency)
- Block timestamp (15-second miner manipulation window on L1)
- Cumulative rate index (dependent on oracle updates and time elapsed)

---

## 2. Trust Boundaries

### Trusted Contracts & External Dependencies

#### **External Oracles (Trusted)**

Kairos trusts three oracle types to provide accurate rate data:

1. **Reference Rate Oracle** (IKairosRateOracle)
   - **Purpose**: Provides floating rate for cumulative index accumulation
   - **Trust assumption**: Returns accurate rates via `getRate() → (int256 rate, bool isValid)`
   - **Staleness protection**: If `isValid = false`, transaction reverts
   - **What crosses this boundary**: Floating rate values (signed int256) used to calculate floating payments
   - **Rate range**: Can be negative; protocol supports negative rates across all calculations
   - **Index scale (Cumulative convention)**: The live index must stay at or below `32 × RAY` (3.2e28). This assumption is **not enforced on-chain**.
     - *Why*: buckets value the floating leg from a harmonic mean of entry indices that is rebuilt from per-swap floored terms `floor(notional × RAY / entryIndex)`. That rebuild overstates the mean entry index, misvaluing a bucket by up to `memberCount × index / RAY` token atoms. The amount grows linearly with the absolute index level. `nettingMargin` absorbs it with a flat 64-atom-per-member floor. At the 32 × RAY limit the rebuild uses at most half that floor, leaving the rest for the rounding the floor was sized for.
     - *Failure mode above the limit*: the error moves LP share pricing in the direction of the market. On a BUY_FIXED market it overstates the burn bound, so an exiting LP takes value from the LPs who remain. On a BUY_FLOATING market it understates the mint bound, so a depositor dilutes existing LPs. In a demonstration at about 5 × 10⁶ RAY, 32 swaps of 1,000,000 six-decimal tokens moved about 80 tokens between two LPs. The effect is small relative to pool value but extractable.
     - *Supported sources*: Aave V3 liquidity and variable-borrow indexes (RAY-native, ≈1.0–1.3 × RAY), Compound V3 base indexes (1e15 scale, multiplied to RAY by the adapter, ≈1 × RAY), and Morpho Blue share ratios (assets per share × 1e27, starting near 1e21) are all well inside the limit. An index that starts near RAY needs decades of compounding at typical rates to reach it.
     - *Operational control*: onboarding a new Cumulative reference source, or replacing one, requires confirming that its current level and its realistic growth over the market's lifetime stay within the limit (launch checklist item 4 in `docs/launch-checklist-and-audit-scope.md`). Market creation is permissionless, so LPs should check this for any market created outside the protocol's deploy tooling. Regression coverage: `test-foundry/CumulativeIndexScaleEnvelope.t.sol`.
   - **Source accrual frequency (Cumulative convention)**: the underlying lending market is assumed to accrue interest frequently relative to the remaining term of open swaps. This assumption is **not enforced on-chain**.
     - *Why*: an early exit or closeout projects the remaining floating leg of a Cumulative BUY_FLOATING swap as `notional × (exp(r × T) − 1)`, where `r` is the raw base quote and `T` the remaining term (`SwapFormulas.cumulativeRemainingCorrection`). That matches the source only if it compounds continuously. A source that credits suppliers a share `k < 1` of compounded borrow interest (a Morpho Blue supply index, `k` = utilization × (1 − fee)) grows by `k × (exp(r × T / k) − 1)` over a single accrual, which is more.
     - *Failure mode*: with sparse accrual the projection understates what the buyer owes, so an early exit collects less than holding to maturity would realize, and `getBuyerCloseoutValue` / `getBuyerSettlementValue` (buyer-adapter NAV) overstate the position by the same gap. The direction always favors the buyer.
     - *Magnitude*: to first order the gap is `exp(r × T) × (1 − k)/(2k) × r² × T × Δt` of notional, where `Δt` is the interval between source accruals (all in years). It vanishes as accrual becomes frequent: at 8% supply rate, `k` = 0.81 and a 90-day remainder it is about 0.5 USDC per 1M notional with daily accrual and about 50 per 1M with a single accrual over the whole remainder. A demonstration at a 200% borrow rate, the maximum Morpho fee and no accrual for 229 days moved roughly 30% of the position's LP backing.
     - *Supported sources*: borrow indices (Aave V3, Compound V3 and Morpho Blue variable borrow, `k` = 1) are exact under any accrual pattern. Every market in `tasks/prodMarkets.config.ts` references a borrow index.
     - *Why not fixed on-chain*: projecting the single-accrual bound would overcharge every exiting buyer whenever the source accrues normally, which is the expected case.
     - *Operational control*: list a supply-side Cumulative market (Morpho Blue supply in particular) only on an underlying market that accrues frequently. Morpho Blue accrues on every supply, borrow, repay, withdraw and liquidation, so an active market meets this through normal use; where activity can lapse, a keeper calling the source's own accrual function (`Morpho.accrueInterest`) is the backstop. Poking the Kairos index adapter (`CumulativeIndexSupplyMorpho.poke`) checkpoints the Kairos index only and does not accrue the underlying market.
   - **Stepped staking source (Cumulative convention, `CumulativeIndexLidoStaking`)** *(Lido stack with `SettlementHighWaterGuard`; not in bounty scope)*: the reference is `wstETH.stEthPerToken()` scaled WAD → RAY (about 1.25 × RAY in December 2026, inside the index-scale limit above). Lido's wstETH and its accounting oracle are trusted: the adapter forwards the stored share rate and has no plausibility bound of its own.
     - *Step timing*: the share rate changes once per Lido oracle report (about every 24h), and the size of the next report can be estimated from public beacon-chain data before it lands. A buyer can therefore enter just before a step and try to exit just after it. This is **not prevented on chain**; it is limited by market parameters (no term below 30 days, the early-exit fee, `capEarlyExitGain`), which are set per market at creation. Market creation is permissionless, so LPs should check these on any market that uses the adapter.
     - *Settlement interpolation*: the index at a swap's expiry is interpolated between the snapshots around it, so a report that lands between two snapshots is credited in part. The error is bounded by one report step and shrinks with keeper snapshot frequency.
     - *Negative rebase*: a report with penalties above rewards lowers the share rate. The adapter forwards it; `RateIndexLib` holds the index at its high-water, so the floating leg pays zero (never negative) until the rate passes its previous peak.
     - *Base-rate guard*: the base-rate ring for this source reads `SettlementHighWaterGuard`, which reports invalid while the live share rate is below the index SwapCore last recorded for the adapter, so no swap is priced at a positive base rate while the floating leg is frozen. This is a deployment property: SwapCore accepts any base-rate oracle, and a ring built directly on the adapter has only `IndexBaseRateV1`'s own rollback guard, which can miss a peak its ring did not record.
     - *What the guard closes, and for how long*: the guard has no tolerance, so a share rate one wei under the recorded index closes the quote. While it is closed everything SwapCore prices off the base rate reverts (`E611`) on every market that reads this ring: `buySwap`, `exitSwapEarly`, and `supplyCollateral`, `withdrawCollateral`, `getPoolSharePrice` and `getLpValue` on a pool with open swaps. Index updates, liquidation, settlement and an idle pool's LP flows are unaffected. The quote reopens only when the share rate is back at the recorded index, which takes the size of the drop divided by the staking rate (about 16 days per 0.1% at a 2.3% rate), not one report. LPs in a pool with open swaps cannot withdraw for that time unless those swaps settle first; the longest term listed on the ring bounds it. Staking, the permissionless action on the share rate's inputs, mints shares rounded down and so can only raise the rate by dust between reports; any other move down between reports would be a change on Lido's side and closes the quote the same way.
     - *Coupling to SwapCore*: the guard reads `getOracleIndexData(address)` at the SwapStore address it was deployed with and has no owner or setter. It tracks only that store: a market on another SwapStore that uses this ring is not guarded. A SwapCore logic upgrade must keep that view and its four return values; if the view reverts or returns fewer values the guard reverts or reads invalid, the quote closes as above, and the remedy is a new guard and ring behind the tenor wrappers' 3-day downstream timelock.

   - **Update timing (SpotRate / SpotCompoundRate conventions)**: `RateIndexLib.update` applies the rate it reads to the whole interval since that oracle's previous index update, and `updateMarketRateIndex` is permissionless. Whoever updates the index around a change in the reference value therefore decides which value the open interval accrues at. This is **not prevented by SwapCore**; it is closed or bounded by how the reference is fed:
     - *Chainlink references*: a round cannot be checkpointed in the transaction that writes it. The interval between the last index update and a new round accrues at the new round's value, so the error is the rate change over that gap and is bounded by keeper cadence.
     - *Convention binding*: an oracle's rate convention is fixed by the first market created on it, and `createMarket` is permissionless. A reference wrapper that has been deployed but has no market yet can be bound to the other spot convention by anyone; the intended market then cannot be created on that wrapper and a new wrapper is needed. No funds are at risk. The reference wrapper and its first market are deployed back to back.
     - *Stale reference*: once the stored value is older than the adapter's `maxAge`, no index update is possible until a new value arrives, and the interval since the last successful update accrues at that new value.
   - **Unit (Chainlink references)** *(SOFR-stack `ChainlinkAdapter`; not in bounty scope)*: `ChainlinkAdapter` takes the feed's unit (`RateUnit.Fraction` or `.Percent`) as a constructor argument. Nothing on chain distinguishes a percent-quoted feed from a fraction-quoted one; a wrong unit is a 100x error. Market creation is permissionless, so LPs should check the adapter's `rateUnit()` against the feed.

2. **Base Swap Rate Oracle** (IBaseRateOracle / IKairosRateOracle)
   - **Purpose**: Provides baseline swap pricing; may aggregate multiple sources (e.g., weighted average of Chainlink feeds)
   - **Trust assumption**: Returns market-appropriate base rate for swap pricing
   - **What crosses this boundary**: Base rate used for buyer/LP collateral calculations and swap rate determination
   - **Spot-reference markets (quote gate)** *(`SpotTenorBaseRate` and the SOFR-stack `ChainlinkAdapter`; not in bounty scope)*: `oracles/adapters/SpotTenorBaseRate` quotes one spot adapter's current value for every tenor. That adapter is a **quote adapter**, a second instance on the reference feed, separate from the index adapter under `referenceRateOracle`. The index adapter accepts an old value so the index, liquidation and settlement keep working while the underlying market is closed; the quote adapter reads valid only while the value is fit to price new exposure (outside a daily closed window set by the UTC clock around the feed's publication time, and with the latest round older than a settle delay and younger than a max age).
     - *Chainlink closed window*: the window is immutable, in UTC seconds of the day, and does not follow daylight saving. It **assumes the feed keeps publishing at the same local time** (SOFR: 08:00 New York, so 12:00 or 13:00 UTC; the window spans both). A change in the publication time is not detected on chain: the quote adapter must then be replaced and the base-rate wrapper repointed through its timelock, and until that completes only the settle delay and max age close the quote. A **same-day revision** of a fixing (the New York Fed can republish SOFR at about 14:30 New York; the feed's history to date has none) is published outside the window and is not covered by it; only the settle delay after the revised round applies.
     - *What the gate blocks*: while the quote is invalid, everything SwapCore prices off the base rate reverts (`E611`): `buySwap`, `exitSwapEarly`, and `supplyCollateral`, `withdrawCollateral`, `getPoolSharePrice` and `getLpValue` on a pool with open swaps. Index updates, liquidation, settlement and an idle pool's LP flows do not read the base rate and are unaffected. LP valuation cannot be read on chain while the quote is closed, so an integration that needs a continuous on-chain NAV (a vault adapter) is not supported on such a market.
     - *The gate is a deployment property, not an on-chain rule*: SwapCore accepts any base-rate oracle. A market whose `SpotTenorBaseRate` reads the index adapter has no gate. Market creation is permissionless, so LPs should check that `SpotTenorBaseRate.source()` is a distinct adapter on the reference's feed with a closed window and settle delay (`create-markets` refuses a row whose base rate reads the index adapter or another feed).
     - *Residual*: the base rate is the last published value with no forward component. A change that is known earlier than the quote adapter's daily window closes (a scheduled policy change, for example) is not priced by the base rate. The risk premium, the buy-rate limit and leverage are the only protections against it.
     - *Plausibility bounds*: `ChainlinkAdapter` takes an immutable `maxRateWad`; a value above it reads invalid (it is not clamped), which also stops index accrual until the feed returns below it.

3. **Risk Premium Oracle** (IKairosRateOracle, optional)
   - **Purpose**: Provides additional rate premium buyers must pay
   - **Trust assumption**: If set, premium is added to buyer costs (collateral + swap rate)
   - **What crosses this boundary**: Risk premium (additive to swap rate)
   - **Side wiring is not enforced**: `createMarket` probes each premium slot with `getRate()` only, so it cannot tell which side of a two-sided feed a slot reads. The BUY_FIXED market must read the upper premium (`UpgradableSidedPremiumOracle` with `isUpperSide = true`) and the BUY_FLOATING market the lower one. A swapped wiring stores the smaller premium on BUY_FIXED buys; the premium is the LP's loss cushion (it enters buyer collateral but not LP backing), so that lowers the pool-side liquidation trigger and can let a capacity-sized buyer liquidate the pool at rates a correctly wired market would survive. Market creation is permissionless, so LPs should check the wiring of any market they supply; the only on-chain trace is the wrapper address.

**Oracle failure modes**:
- If oracle returns `isValid = false`, transaction reverts (no default/fallback rate)
- If oracle rate is stale, behavior depends on oracle implementation (KairosOracleBeta reverts if stale)
- If oracle rate is manipulated, protocol has no on-chain detection

#### **ERC20 Swap Tokens (Trusted to Standard)**

- **Trust assumption**: Swap token (collateral denomination) is a standard ERC20 implementing `transfer()`, `transferFrom()`, `approve()`, `decimals()`
- **What crosses this boundary**: Collateral transfers between users and SwapCore contract
- **Not trusted for**: Reentrancy (SwapCore uses `nonReentrant` modifier on state-changing functions)
- **No rebasing tokens**: Protocol assumes token balances are static (no positive/negative rebasing)
- **No fee-on-transfer tokens**: Protocol assumes `transferFrom(amount)` results in exactly `amount` received
- **No transfer-callback tokens (ERC777-class)**: `transfer()` must not hand control to the sender or the recipient
  - **Why**: `Utils._transferOrEscrow` forwards uncapped gas to `transfer()` and materializes the token's full `returndata` before it can persist the escrow fallback. A payout recipient that can run code inside `transfer()` may bubble an adaptively-sized revert payload (a "return bomb") whose `returndatacopy` exhausts the settlement frame — the payload is sized from the gas it is handed, so no transaction gas limit escapes it.
  - **Consequence**: `makePayment` reverts instead of escrowing. The swap never settles, holds the expiry-queue head, and freezes `supplyCollateral` / `withdrawCollateral` for that market permanently (`E415`). `liquidateSwap` and `exitSwapEarly` are blocked the same way whenever a buyer payout is due. The settlement-grace oracle fallback does not help — the reference oracle is healthy; the payout transfer is the blocker.
  - **Scope**: a per-market property. Market creation is permissionless, so an LP must check `swapToken` before supplying; markets on tokens with no transfer hooks are unaffected.
  - **If this assumption is ever relaxed**, the transfer must move to a gas-capped assembly call with a zero-length output buffer and a bounded `returndatacopy`, with gas reserved for the escrow write — the pattern `OraclePokeLib` already uses for `poke()` and the ERC-165 probe.

#### **Market Creation Fee Token (Trusted)**

- **Trust assumption**: `Admin.CREATE_MARKET_FEE_TOKEN` (`address(0)` = native ETH) is governance-configured behind `FEE_RATE_TIMELOCK` and is assumed to be a standard ERC20 with predictable, bounded-gas `transfer()`
- **Fail-open by design**: delivery of the collected fee to `PROTOCOL_MULTISIG` is graceful (`Utils.deliverCreationFeeOrRefund`) so a token the multisig cannot receive can never brick market creation — the fee is refunded to the creator and `MarketCreationFeeForegone` is emitted
- **Consequence**: a fee token with unusually expensive transfer logic lets a creator fail delivery via the 63/64 gas-forwarding rule while leaving enough gas for the refund; a token-level pause or a blacklist authority over `PROTOCOL_MULTISIG` blocks delivery the same way. Either case results in a market created with the fee foregone rather than collected
- **Fee cannot be dodged silently**: the pull from the payer still reverts on insufficient funds/allowance, and a short receipt (fee-on-transfer / down-rebasing fee token) fails closed with `E152`

#### **Morpho Vaults (Integration, Not Trusted)**

- Morpho Vaults interact via `KairosMarketAdapter` and `KairosBuyerAdapter`. LPs can choose to supply liquidity to vaults which allocate to markets or they can supply directly to markets. 
- **Trust boundary**: Vaults are treated as external users (same permission model)
- **What crosses this boundary**: `allocate()` and `deallocate()` calls; adapters report `realAssets()` back to Vault
- **Not assumed secure**: Vault implementations are outside audit scope; adapters defensively validate Vault calls

---

### Adversarial Boundaries

#### **User Inputs (Adversarial)**

All user-supplied parameters are treated as potentially adversarial:

- **buySwap() parameters**: `marketId`, `notional`, `onBehalfOf`, `authorizedCaller`
  - No trust: Protocol validates collateral sufficiency, available liquidity, market existence
  - Attack surface: Griefing via dust trades (mitigated by MIN_TRADE_SIZE), attempting to buy with insufficient collateral

- **supplyCollateral() parameters**: `marketId`, `amount`, `onBehalfOf`
  - No trust: LP whitelist checked if enabled; collateral transferred via SafeERC20
  - Attack surface: Supplying to manipulate mark-to-market (mitigated by share price calculation at entry)

- **withdrawCollateral() parameters**: `marketId`, `amount`, `onBehalfOf`, `receiver`, `minCollateralOut`
  - No trust: Validates available (unlocked) collateral; checks authorization if `onBehalfOf != msg.sender`
  - Attack surface: Withdrawing while swaps active (prevented by `lockedCollateral` check)
  - **Amount semantics**: Any `amount` at or above the LP's current position value triggers
    a full withdrawal (all shares burned, realized amount returned). Smaller values are
    treated as exact-amount partial withdrawals. `amount == 0` reverts with E400.
    `type(uint256).max` is a safe "withdraw everything" convention that doesn't require
    knowing the current position value off-chain.
  - **Receiver routing (caller chooses destination)**:
    - Owner and authorized operator alike may pass any non-zero `receiver` — enables bundler
      custody, direct cross-protocol routing, marketplace settlement, cold→hot redirect, etc.
    - `receiver == address(0)` always reverts (`E103`) to prevent accidental burns and to
      fail fast before any state mutation.
    - Settlement, liquidation, `exitSwapEarly`, and `claimEscrow` route to the position owner
      (swap.userAddress) because the caller doesn't supply a receiver on those paths — funds
      follow ownership by construction, not by an extra check.

- **transferSwapPosition() parameters**: `swapId`, `newOwner`, `onBehalfOf`
  - Owner and authorized operator alike may transfer to any non-zero `newOwner` — supports
    marketplace sale, wrapper-takes-custody, return-to-owner, and similar flows atomically.
  - `newOwner == address(0)` always reverts (`E103`).

- **Authorization grants**: `setAuthorization(authorized, isAuthorized)`
  - Users can authorize third parties to act on their behalf (withdraw, exit swaps early,
    transfer swap ownership, etc.)
  - **Authorization grants full control**, not action-only power: an authorized operator can
    redirect withdrawal proceeds to any address and reassign swap ownership to any address.
    This mirrors Morpho's authorization model and ERC-4626 `withdraw(..., receiver, ...)`
    semantics, and enables bundler / marketplace composability. Settlement, liquidation,
    early exit, and escrow still route to `swap.userAddress` by construction.
  - Users who need per-action constraints (e.g., a hot wallet that can manage but not drain
    an LP position) should approve a purpose-built wrapper contract that enforces those
    constraints internally, rather than granting unconditional authorization.
  - No protocol-level revocation mechanism (users must call `setAuthorization(addr, false)`)

#### **Cross-Contract Calls (Adversarial if External)**

- **Token transfers**: All ERC20 interactions use SafeERC20 (revert on failure)
- **Oracle calls**: `getRate()` must return or revert; no callback/reentrancy risk from oracles
- **Adapter calls**: Morpho Vault adapters call back to SwapCore; protected by `nonReentrant`

---

## 3. Privilege and Permissions

### Privileged Roles & Capabilities

#### **SwapCore Owner** (Ownable2Step)

Can perform:
- **Transfer ownership** (two-step process via Ownable2Step)

**Cannot** perform:
- Withdraw user collateral directly
- Modify user swap positions
- Change swap rates retroactively
- Disable liquidations
- Bypass whitelists (if whitelist is enabled, owner must also be whitelisted)

#### **Admin Owner** (Ownable2Step, separate from SwapCore owner)

Can perform:
- **Set protocol fee parameters** (with 3-day timelock via queue/activate pattern):
  - Protocol fee rate (capped at 3% = 0.03e18, `MAX_PROTOCOL_FEE_RATE` in `Admin.sol`)
  - Protocol fee enabled/disabled toggle (requires multisig address to be set first)
- **Set protocol multisig address** (recipient of fees, immediate)
- **Set market creation fee parameters** (immediate):
  - Fee token address (ERC20 or address(0) for ETH)
  - Fee amount
- **Transfer ownership** (7-day timelock via queue/accept pattern, can be cancelled)

**Cannot** perform:
- Access user funds directly
- Create or modify markets
- Renounce ownership (explicitly disabled, always reverts)

#### **Market Owner** (Per-Market, Optional)

- Set at market creation via `createMarket()`; defaults to `msg.sender`
- Can **transfer market ownership** via `setMarketOwner()`
- Can **terminate market** permanently (prevents new swaps, existing swaps settle normally)
- Can **manage LP whitelist** if `lpWhitelistEnabled` is true:
  - `addToMarketLpWhitelist()` — allows an address to supply LP collateral
  - `removeFromMarketLpWhitelist()` — revokes LP supply access
- Cannot affect other markets

#### **Market Creation** (Permissionless)

- `createMarket()` is callable by anyone (no whitelist or owner restriction)
- A market creation fee may be charged (set by Admin owner, paid in ERC20 or ETH)
- All market parameters are validated via `validateMarketParams()` at creation
- Creates a paired BUY_FIXED and BUY_FLOATING market with shared parameters
- **The first market on a reference oracle permanently binds its rate convention.** Later markets on that address must pass the same convention or revert E607.
  - A healthy spot oracle passes the same probe under `SpotRate` and `SpotCompoundRate`, so anyone paying the creation fee can front-run a pending creation on an unbound spot adapter with the opposite convention. No funds are at risk, and bound oracles are unaffected.
  - Cumulative adapters cannot be pinned this way: they expose no `getRate()`.
  - **Deployers:** use a fresh adapter address per intended convention. Before creating, check `SwapCore.getOracleIndexData(oracle)`: `lastUpdate == 0` means unbound. If the adapter was pinned to the wrong convention, redeploy it.

#### **Protocol Multisig** (Fee Recipient)

- Designated by Admin owner
- Passively receives protocol fees when enabled
- Receives market creation fees (if configured)
- No active protocol control (fee recipient only)
- Must be set before protocol fee collection can be enabled

---

### Time-Locks, Multi-Sigs, Constraints

- **Protocol fee rate changes**: 3-day timelock (`FEE_RATE_TIMELOCK` in `Admin.sol`). Owner queues a new rate, then activates after the delay.
- **Admin ownership transfer**: 7-day timelock (`OWNERSHIP_TIMELOCK` in `Admin.sol`). Owner initiates transfer, new owner accepts after the delay. Can be cancelled by current owner.
- **Renounce ownership disabled**: `renounceOwnership()` always reverts in `Admin.sol`
- **No on-chain multi-sig**: Protocol multisig is an external address (could be Gnosis Safe, etc.)
- **SwapCore ownership transfer**: Two-step via Ownable2Step (no additional timelock)
- **Parameter caps**: Hard-coded limits prevent extreme values:
  - Protocol fee ≤ 3%
  - Utilization fee slope ≤ 1000%
  - Max kink fee ≤ 1000%
  - Early exit fee ≤ 100%
  - Liquidation incentive < 100%

---

## 4. Determinism Model

### Deterministic Execution Paths

#### **Swap ID Generation** (Consensus-Critical)

```solidity
keccak256(abi.encodePacked(marketId, userAddress, block.timestamp, nonce))
```

- Deterministic given inputs
- Nonce auto-incremented per user to ensure uniqueness
- Block timestamp inclusion prevents front-running (miner manipulation limited to ~15 seconds)

#### **Bucket Assignment** (Intentionally Deterministic)

```solidity
bucketId = (swap.entryTimestamp / market.bucketInterval) % market.numBuckets
```

- **Design choice**: Users can influence bucket by choosing entry time
- **Rationale**: Predictability traded off against volatility (self-mitigating per protocol design docs)
- **Not randomized**: No pseudo-random assignment

#### **Payment Calculations** (Deterministic Given Inputs)

All payment formulas are pure functions:
- Fixed payment: `notional × swapRate × timeElapsed / SECONDS_IN_YEAR`
- Floating payment: `notional × derivedFloatingRate × timeElapsed / SECONDS_IN_YEAR`
- Net obligation: `|fixedPayment - floatingPayment|`

Determinism depends on:
- Oracle rate values (external, trusted)
- Time elapsed (block.timestamp)

---

### Non-Deterministic Elements

#### **Oracle Rates** (External Dependency)

- Reference rate, base swap rate, risk premium are fetched from external oracles
- **Staleness risk**: If oracle not updated, stale rate may be used (depends on oracle implementation)
- **Manipulation risk**: Oracle compromise can affect all swap pricing and liquidations
- **No on-chain fallback**: If oracle returns `isValid = false`, transaction reverts

#### **Block Timestamp** (15-Second Miner Manipulation Window)

- Used for:
  - Rate index updates: `updateIndex()` calculates time delta since last update
  - Swap entry timestamps (bucket assignment)
  - Payment accrual calculations

- **Miner manipulation risk**: Miners can manipulate timestamp by ±15 seconds on L1
  - Impact: Could slightly shift bucket assignment
  - Impact: Could slightly alter accrued interest calculations
  - Mitigation: Economic impact of 15-second shift is minimal for term swaps (e.g., 1-day swaps)

#### **Cumulative Rate Index** (Derived from Oracle + Time)

- Updated via `updateIndex()` before each rate-dependent operation
- Formula: `newIndex = oldIndex × (1 + referenceRate × timeDelta / SECONDS_IN_YEAR)`
- Each step applies simple interest, but successive multiplicative updates produce discrete compounding that converges toward `e^(r·t)` as update frequency increases
- Because any market interaction sharing the same oracle triggers an update, higher-activity markets naturally produce more accurate rate tracking
- Depends on:
  - Oracle reference rate (external)
  - Time elapsed since last update (block.timestamp)

---

### Randomness

**Not used**: Kairos does not use pseudo-random number generation, VRF, or block hash randomness.

---

## 5. Resource Model

### Protocol-Level Limits (Enforced)

| Parameter | Limit | Enforcement | Consensus-Critical? |
|-----------|-------|-------------|---------------------|
| **MAX_PROTOCOL_FEE_RATE** | 3% (0.03e18) | Hard-coded constant in `Admin.sol` | Yes |
| **minCollateral** | Per-market, must be > 0 | Set at market creation via `createMarket()`, immutable | Yes |
| **MIN_SHARE_PRICE** | 1e12 WAD | Hard-coded floor | Yes |
| **MIN_RATE** | 0.01% (1e14 WAD) | Used in formulas to prevent zero division | Yes |

### Market-Level Limits (Enforced at Creation/Update)

| Parameter | Limit | Enforcement | Adjustable Post-Creation? |
|-----------|-------|-------------|---------------------------|
| **utilFeeSlopeWad** | ≤ 1000% (10e18) | Validation in `validateMarketParams()` | Yes (if market.isAdjustable) |
| **maxKinkFeeWad** | ≤ 1000% (10e18) | Validation in `validateMarketParams()` | Yes (if market.isAdjustable) |
| **kinkUtilization** | 0 < x < 100% | Must be in (0, 1e18) | Yes (if market.isAdjustable) |
| **earlyExitFee** | ≤ 100% (1e18) | Validation in `validateMarketParams()` | Yes (owner can update) |
| **liquidationThreshold** | 0 < x ≤ 100% | Validation in `validateMarketParams()` | No (immutable) |
| **liquidationIncentive** | < 100% (1e18) | Validation in `validateMarketParams()` | No (immutable) |
| **numBuckets** | 1–365 | Validation in `validateMarketParams()` | No (immutable) |

**Not enforced — very short terms with high leverage.** A bucket's average entry time is floored to the second, so its fair mark can run up to one second of projected floating payment short. The `NETTED_FAIR` netting margin covers that within supported parameters; it can stop covering it once the projected rate climbs to roughly 3× the cohort's entry rate on a market with a very short term, high leverage and notional far above pool backing, letting a withdrawal take slightly more than its exact share. Curators should avoid that combination (`SwapFormulas.nettingMargin`, entry-time truncation).

### Unbounded Resources (Intentional)

The following have **no explicit caps**:

- **Number of markets**: Can create unlimited markets (gas cost is only limit)
- **Number of swaps per market**: Can create unlimited swaps (gas + available liquidity are limits)
- **Number of LPs per market**: Unlimited LPs can supply collateral
- **Number of buckets per market**: Set at market creation, capped at 365 (supports up to 1-year terms with daily buckets)

**Potential DoS vectors**:
- Creating markets with high `numBuckets` (up to 365) could make mark-to-market calculations gas-intensive if all buckets are populated
  - Mitigation: Hard cap of 365 buckets enforced in `validateMarketParams()`; at worst-case full saturation, `getPoolSharePrice` stays within ~5.1M gas
- Supplying/withdrawing tiny amounts to create many LP positions
  - Mitigation: MIN_TRADE_SIZE applies to swap notionals, not LP supplies (potential griefing vector if no min LP supply)

### Gas-Intensive Operations

#### **High Gas Operations (200k+ gas estimated)**:

1. **buySwap()**: Transfers, state updates, bucket aggregation, index updates
2. **calculateLpSharePrice()**: Iterates over all buckets, calculates unrealized P&L per bucket
3. **makePayment() on settlement**: Updates index, calculates payment, updates bucket state, transfers collateral
4. **liquidateSwap()**: Similar to makePayment but with liquidation incentive calculation

#### **Bounded Iteration**:

- Bucket aggregation: Iterates `numBuckets` times (set at market creation, max 365; e.g., 24 buckets for 1-hour intervals over 1 day)
- No unbounded loops over user arrays or swap arrays

---

## 6. Settlement & Liquidation Model

### Settlement Triggers

**Normal settlement** (swap reaches maturity):
- Buyer or any third party calls `makePayment(swapId)`
- Payment calculated as: `fixedPayment - floatingPayment`
- If buyer owes: Settlement amount deducted from buyer collateral, remainder returned to buyer
- If pool owes: Settlement amount deducted from LP backing, released from locked collateral
- Swap marked as settled; cannot be liquidated after settlement

**Early exit** (before maturity):
- Buyer calls `exitSwapEarly(swapId)`
- Internally calls `makePayment()` with early exit flag
- Remaining future payments discounted by `earlyExitDiscountFactorWad`
- Early exit fee applied to net settlement amount
- Buyer forfeits gains in their direction (e.g., if buyer would profit, profit is reduced/eliminated)

### Liquidation Triggers

**Liquidation conditions** (both must be true):
1. Accrued payment obligation ≥ available collateral (buyer's or pool's, depending on direction)
2. Swap is not settled and not expired (but not yet settled)

**Key distinction**: Liquidation is based on **accrued payments to date**, not projected future payments.

**Who can liquidate**: Anyone (permissionless)

**Liquidation outcomes**:

- **If buyer is underwater**:
  - Liquidator receives: `buyerCollateral × liquidationIncentive`
  - Pool receives: `buyerCollateral - liquidatorReward`
  - Pool's locked collateral released
  - Buyer loses all collateral

- **If pool is underwater**:
  - Liquidator receives: `lpBacking × liquidationIncentive`
  - Buyer receives: `lpBacking - liquidatorReward + buyerCollateral` (gets their collateral back plus remaining pool value)
  - LP pool loses backing for this swap

**Liquidation incentive**: Set per market by owner (e.g., 5%); provides economic incentive to call liquidation.

---

## 7. Fee Model

### Fee Types & Recipients

#### **Utilization Fee** (Goes to LP Pool)

- **Formula**: Kinked model
  - Linear region (utilization ≤ kink): `utilization × utilFeeSlopeWad`
  - Quadratic region (utilization > kink): `linearComponent + (excessUtil² × maxKinkFeeWad)`
- **Charged to**: Buyer (included in swap rate)
- **Beneficiary**: LP pool (increases pool value via mark-to-market)
- **Caps**: Slope ≤ 1000%, maxKinkFee ≤ 1000%

#### **Protocol Fee** (Goes to Protocol Multisig)

- **Formula**: `(notional × protocolFeeRate × term) / (365 days × 1e18)`
- **Charged to**: Buyer (deducted from buyer collateral at swap creation)
- **Beneficiary**: Protocol multisig address
- **Cap**: ≤ 1% annually
- **Enablement**: Only collected if `protocolFeeRate > 0` and multisig address is set

#### **Risk Premium** (Included in Swap Rate)

- **Source**: Optional risk premium oracle
- **Charged to**: Buyer (added to swap rate and collateral requirement)
- **Beneficiary**: LP pool (via increased swap rate)
- **No cap**: Determined by oracle; protocol trusts oracle to return reasonable values

#### **Early Exit Fee** (Goes to LP Pool)

- **Formula**: `settlementAmount × earlyExitFee`
- **Charged to**: Buyer exiting early
- **Beneficiary**: LP pool
- **Cap**: ≤ 20%

---

## 8. Mark-to-Market & LP Share Pricing

### LP Share Valuation Model

**Share price calculation** (`calculateLpSharePrice()`):

1. **Bucket aggregation**: All swaps grouped by entry time into `numBuckets` deterministic buckets
2. **Per-bucket unrealized P&L**: Calculated using weighted average entry rates, notionals, and current rates
3. **Pool total value**: `totalCollateral + sum(bucket unrealized P&L)`
4. **Share price**: `poolValue / totalShares`
5. **Floor enforcement**: `max(sharePrice, MIN_SHARE_PRICE)` to prevent overflow

**Entry valuation**:
- New LPs receive shares at current share price (calculated via mark-to-market)
- Prevents share dilution attacks (supplying right before profitable settlement)
- Prevents LPs withdrawing collateral ahead of unprofitable settlements

**Exit valuation**:
- LPs withdraw collateral proportional to shares × share price
- Cannot withdraw if `available collateral < requested amount` (locked collateral check)

### Bucket Aggregation Security

**Deterministic bucket assignment**:
- `bucketId = (swap.entryTimestamp / bucketInterval) % numBuckets`
- Users can influence bucket by timing their entry

**Rationale** (per protocol design):
- Self-mitigating: Predictability of bucket ↔ volatility exposure tradeoff
- Prevents attacks where bucket prediction enables adverse selection

**Potential manipulation**:
- Users could wait for favorable oracle rates before entering
- Mitigation: Market is two-sided (paired markets with opposite exposures)

### Forced-Exit Vesting Reserve (Known, Accepted)

**Behavior**: an early exit or buyer-side liquidation withholds the NAV it crystallizes in `vestingReserve[marketId]` and drips it back over at most `MAX_VEST_DRIP` (30 days). `PoolInternalsLib.vestSettlementJump` sizes the jump as `realized − min(ΔA, ΔF)`, the min of the swap's own accrued and fair marginal marks taken after differencing, while the burn basis is the pool-wide `min(Σaccrued, Σfair)`.

**Consequence**:
- The reserve is never smaller than the exact pool-wide windfall, so no forced exit or permissionless liquidation can step the transactable NAV up.
- It can be larger, by `min(|ΔA − ΔF|, |pool accrued − fair gap|)`, when the swap's marginal gap and the rest of the pool's gap have opposite signs. The excess is backed (clamped to free collateral) and returns to the remaining LPs within the drip window.
- Direct LP deposits mint without the reserve deduction and cannot capture the drip. A Morpho VaultV2 deposit made while the reserve drains can, because `KairosMarketAdapter.realAssets()` reports NAV net of the reserve; this dilutes incumbent vault depositors, not the pool.

**Why accepted**: a per-bucket `min(with) − min(without)` under-withholds whenever other buckets bind the pool to the other leg, reopening the NAV step a liquidation could trigger. The exact fix needs both legs summed over the whole book inside the liquidation or early-exit transaction, which adds an O(occupied buckets) valuation pass to a path that must stay liveness-safe. The over-withhold is the conservative error. Curator-side mitigation: `docs/vault-adapter-integration.md` → Known limits.

**Not in scope as a finding**: reports that the reserve exceeds the exact windfall, or that VaultV2 deposits during the drip receive part of it, describe this accepted behavior.

### Open-Band Rate Dispersion on the Accrued Mark (Known, Accepted)

**Behavior**: on Cumulative BUY_FIXED markets the netted accrued bucket mark compounds the fixed leg once at the bucket's mean rate and entry time, then adds `SwapFormulas._fixedLegConvexityCorrection`, a second-order expansion in Var(rate), Cov(rate, entry time) and Var(entry time). The expansion has no remainder bound. Interior rate bands 1–7 keep the spread narrow enough for it; open band 8 (`Utils.rateBandIndex`, rates above 28%) has no upper edge, so one bucket can hold, for example, a 30% swap and a several-hundred-percent swap, where the correction can exceed the members' total accrual and under-mark the bucket.

**Consequence**:
- LP mint and burn prices are unaffected: `BucketBoundsLib.poolBounds` brackets band 8 instead of using the netted mark.
- The forced-exit vesting reserve is affected: `PoolInternalsLib._markActiveBucket` uses the netted mark, so an early exit or buyer-side liquidation from a dispersed band-8 bucket books a reserve larger than the real NAV change. A direct LP who withdraws before it drips back (up to 30 days) burns at the reduced price, and the difference passes to the LPs who stay. LPs who hold through the drip are made whole. Without such an exit there is no reserve and direct LPs are unaffected.
- `KairosMarketAdapter.realAssets()` is affected without any exit: it reads the Conservative virtual share price, which uses the netted mark, so vault NAV is understated while the dispersed bucket exists and a vault deposit made then dilutes incumbent depositors.
- Modelled error (90-day term valued at day 60, a 30% swap plus a later higher-rate swap, as a share of locked LP backing at 1x leverage; grows with leverage): about 26 bp with the second swap at up to 200%, 1.1% at 400%, 3.9% at 800%. At rates around 10,000% the mark reaches the backing floor.

**Why accepted**: reaching the affected range needs a base quote of several hundred percent within one bucket window. Index-backed base oracles damp spikes through a TWAR window and a blend toward the target rate, so the source's own rate must sit there for weeks (Morpho Blue's AdaptiveCurve IRM tops out at 4× its 200% rate-at-target ceiling). The available fixes each move error to another path: bounding the correction from above does not stop an under-mark, and dropping it on band 8 restores the uncorrected Jensen gap, which over-marks the same consumers in the burn direction. A remainder-bounded correction over the bucket's rate box is the open upgrade.

**Operational control (required)**:
- Alert when the base quote of any Cumulative BUY_FIXED market with early exit enabled exceeds 200%, the top of the measured low-impact range.
- On an alert, the market owner tightens `setBuyRateLimit` toward zero, which takes effect immediately, to stop new entries forming a dispersed band-8 bucket. Open positions, early exits and LP operations continue; loosening again waits `BUY_RATE_LOOSEN_DELAY` (3 days).
- No `KairosMarketAdapter` may allocate to a Cumulative BUY_FIXED market with early exit enabled until this behavior is fixed or re-reviewed for that vault.

**Not in scope as a finding**: reports that a widely dispersed open-band bucket under-marks the vesting reserve or `KairosMarketAdapter` NAV describe this accepted behavior. See also `docs/launch-checklist-and-audit-scope.md` (accepted gap: rate dispersion on the accrued marks).

### Burn-Side Liquidation Reward on Wide Open-Band Boxes (Known, Accepted)

**Behavior**: the burn bracket sizes the pool-side liquidation reward as the bucket's whole notional at the box-max rate (`BucketBoundsLib.composeBounds`, `clampEnvelope`, and the mass-cap near-slice correction). When an open-band bucket (base rate ≤ 1.5% or > 28%) holds members whose base rates spread widely within one bucket window, the bracket can reach the liquidation trigger while every member is solvent and withhold more than the members' liquidations could pay, at most the bucket's backing.

**Consequence**:
- Exits pay the larger discount until the members spreading the box leave the bucket; for the vault adapter, that makes E422 more likely.
- Mint prices are unaffected (the slice is burn-side only), and narrow bands 1–7 limit the excess to their width.

**Why accepted**: a buyer's bucket rate is the oracle's base quote at entry, so the spread needs a real rate swing inside one bucket window; it cannot be placed at will. No live market occupies the open bands; check before listing one. The fix, capping the reward at the bucket's total backing × incentive, is the open upgrade.

**Not in scope as a finding**: reports that a dispersed open-band bucket's burn bracket charges a liquidation reward above what its members' liquidations could pay describe this accepted behavior.

### Mint Price Omits a Pending Liquidation Reward (Known, Accepted)

**Behavior**: LP mints price at the accrued upper bound, which carries no pool-side liquidation-reward deduction (`VirtualShareLib` mint-price notes). The burn side's reward slice fires on a box-min trigger that any member could reach; carried into the mint, it would let deposits into multi-member buckets mint below true value.

**Consequence**: a deposit made while a pool-side liquidation is executable but not yet executed pays for the reward that liquidation removes, losing about `D × R / (V + D)` to the incumbent LPs when it lands (deposit `D`, reward `R`, pool value `V`). The minted shares match the quote, so `minSharesOut` does not catch it. A `KairosMarketAdapter` allocate is affected the same way.

**Why accepted**: the loss is bounded by the entrant's share of one pending reward, and it is avoidable: a wide gap between the two prices from `ISwapCore.getPoolMintAndBurnPrice` signals it, and calling `liquidateSwap` first (permissionless, the caller earns `R`) removes it.

**Not in scope as a finding**: reports that a deposit ahead of an executable pool-side liquidation mints above the post-liquidation value describe this accepted behavior.

### Aggregate Liquidation Trigger Rounding (Known, Accepted)

**Behavior**: the burn bracket's reward cover (`BucketBoundsLib.composeBounds`, `clampEnvelope`) and the netting and mass-cap gates test the pool-side liquidation trigger on bucket aggregates, whose caps and rewards round separately from each member's (`Utils.isSwapLiquidatable`). The aggregate trigger can sit a few token atoms of obligation past a member's own, even in a homogeneous bucket.

**Consequence**: a burn while a member's obligation is in that gap omits the whole reward slice, so an exiting LP can shift its share of an executable liquidation's reward onto the remaining LPs (about the exiting share fraction × the omitted reward), for example by withdrawing and then liquidating in one transaction.

**Why accepted**: the gap is a few atoms of obligation, so it is rarely open and closes once the obligation moves on or the member is liquidated.

**Not in scope as a finding**: reports that the burn price omits the reward cover while a member's obligation sits within rounding of its own liquidation trigger describe this accepted behavior.

---

## 9. Pause Mechanics

### Pause Scope & Granularity

#### **Global Pause** (Admin owner)
- Pauses all operations across all markets
- Affects: `buySwap()`, `supplyCollateral()`, `withdrawCollateral()`
- **Does not affect**: `makePayment()`, `liquidateSwap()`, `exitSwapEarly()` (users must be able to settle and liquidate even when paused)

#### **Market-Specific Pause** (Market owner or SwapCore owner)
- Pauses operations for a single market
- Affects same functions as global pause (buy, supply, withdraw)
- **Does not affect**: Settlement, liquidation, early exit

#### **Unpause Authorization**:
- Global pause: Only Admin owner can unpause
- Market pause: Market owner can unpause their market (or SwapCore owner if no dedicated market owner)

### Emergency Actions

**What owners can do during pause**:
- Update fee parameters (if market is adjustable)
- We'll remove this ability ahead of launch
- Create new markets (global pause doesn't prevent market creation)
- Transfer ownership

**What owners cannot do**:
- Force-settle swaps
- Withdraw user funds
- Modify existing swap positions

---

## 10. Adapter Model (Morpho Integration)

### Adapter Trust Model

**KairosMarketAdapter** (LP adapter):
- Allows Morpho Vault to supply collateral as LP
- Vault calls `allocate(assets)` → adapter calls `supplyCollateral()`
- Vault calls `deallocate(assets)` / `forceDeallocate(assets)` → adapter calls `withdrawCollateralWithValuation()` (one book valuation; the forced path runs the E420–E422 guards)
- Adapter reports `realAssets()` to Vault for TVL tracking

**KairosBuyerAdapter** (Buyer adapter):
- Allows Morpho Vault to enter buyer positions
- Similar allocate/deallocate flow for buying swaps

**Security boundaries**:
- Adapters are deployed per Vault via factories
- Each adapter is tied to one Vault and one Market
- Vault is treated as external user (no special privileges)
- Adapter does not bypass whitelists (if LP whitelist enabled, adapter must be whitelisted)

**Assumptions**:
- Vault implementations are outside scope
- Adapters defensively validate Vault calls (check sender == vault)
- Adapters do not introduce reentrancy (inherit `nonReentrant` from base)

### Buyer-Adapter NAV Steps at the Liquidation Threshold (Known, Accepted)

**Behavior**: `VirtualShareLib.getBuyerSettlementValue` values a live buyer-owes position at collateral + prefunded liquidation bounty − obligation while the obligation is below the collateral, and at zero once it reaches it (`isSwapLiquidatable`). `KairosBuyerAdapter.realAssets()` sums these values, so the adapter's NAV drops by about the bounty (buyer collateral × `liquidationIncentive`) in the block a position crosses the threshold.

**Consequence**: a vault holder who redeems from idle liquidity just before the threshold avoids their share of the drop, and the remaining depositors bear it. A liquidator who also holds vault shares gains nothing beyond the bounty any liquidator receives plus the share of the drop any early redeemer avoids. The drop per position is bounded by its bounty.

**Why accepted**: the step is a real change in realizable value, not a mark error. Until the threshold the bounty is recoverable by the vault (at expiry, or by early exit where enabled); from that block anyone can liquidate and the bounty goes to the liquidator. Recognizing it gradually would under-mark a position that can still be realized in full, letting deposits mint below value, and would misprice positions whose obligation recedes before the threshold.

**Curator-side mitigation**: monitor buyer positions approaching the threshold. On early-exit markets, exit them (`ACTION_EARLY_EXIT`) before they cross; on non-early-exit markets the step is part of the hold-to-maturity exposure the adapter's NAV warning describes, and the vault should not offer instant redemption against it.

**Not in scope as a finding**: reports that buyer-adapter NAV steps down by the bounty at the liquidation threshold, or that a redemption just before it avoids the step, describe this accepted behavior.

---

## Summary: Critical Audit Focus Areas

Based on these assumptions, auditors should prioritize:

### **Highest Priority**:
1. **Liquidation logic**: Accrued-only settlement, collateral sufficiency checks, negative rate handling
2. **Payment calculations**: Signed integer arithmetic, rounding, BUY_FIXED vs BUY_FLOATING direction
3. **Mark-to-market valuation**: Bucket aggregation accuracy, underwater pool scenarios
4. **Oracle integration**: Staleness, negative rate support, rate normalization

### **High Priority**:
1. **Collateral sufficiency**: Available liquidity calculations, required collateral formulas
2. **Early exit mechanics**: Discount application, fee calculations, buyer forfeiture logic
3. **Bucket determinism**: Timestamp manipulation risk, adverse selection via timing

### **Medium Priority**:
1. **Reentrancy**: `nonReentrant` coverage, external call safety
2. **Whitelist enforcement**: Bypass checks, authorization validation
3. **Admin controls**: Pause mechanics, fee parameter validation
4. **Token transfers**: SafeERC20 usage, fee-on-transfer token compatibility

---

## Document Maintenance

**When to update this document**:
- Material changes to trust model (new privileged roles, oracle dependencies)
- Changes to resource limits or caps
- New external integrations
- Discovery of incorrect assumptions during audit

**Not every code change requires an update** — focus on changes that affect the assumptions an auditor would make about the system's security model.

---

**End of Scope Assumptions**
