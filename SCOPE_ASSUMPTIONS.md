# Kairos Protocol: Scope Assumptions for Security Audit

**Version**: 1.0
**Last Updated**: 2026-02-04
**Protocol**: Kairos Interest Rate Swap AMM

---

## Overview

This document defines scope assumptions for security analysis of the Kairos protocol. These assumptions clarify the system's intended behavior, trust boundaries, and security model for auditors who cannot ask clarifying questions.

**Guiding principle**: These are inputs describing the system's design, not assertions that the system is secure or validated.

### Contracts Out of Scope for This Snapshot (`contracts/v1.1/`)

The contracts below are **out of audit and bug-bounty scope** for this snapshot. They are under a
separate review that is still in progress and are expected to return to scope once it completes.
Their source is **not shipped** with this export, and neither are the Foundry suites that target
them. Parts of this document and `ARCHITECTURE.md` still describe them, because they remain part of
the live protocol — that context is provided to explain how the in-scope contracts are used, not to
place these contracts in scope.

| Area | Contracts |
|------|-----------|
| Morpho Vault adapters | `KairosMarketAdapter`, `KairosMarketAdapterFactory`, `KairosBuyerAdapter`, `KairosBuyerAdapterFactory` |
| Morpho base rate | `MorphoBaseRateV1`, `RawMorphoBaseRateV1` |
| Cumulative index oracles | `AbstractCumulativeIndexMorpho`, `CumulativeIndexBorrowMorpho`, `CumulativeIndexSupplyMorpho`, `CumulativeIndexBorrowCompound`, `CumulativeIndexSupplyCompound`, `CumulativeIndexSupplyAave` |
| Pricing oracle | `FixedRatePricingOracle` |
| Morpho Vault V2 interfaces | `IAdapter`, `IVaultV2` (`interfaces/morpho/`), plus the `MockVaultV2` / `MockVaultV2Factory` test doubles that implement them |
| Oracle wrappers | `UpgradableCumulativeRateOracle` (the `cumulative` wrapper kind was removed from deploy tooling after an audit finding; `BaseUpgradableOracleWrapper` and the rate / tenor / sided wrappers remain in scope) |

`CumulativeIndexBorrowAave`, `AbstractCumulativeIndex`, `IndexBaseRateV1`, and `BaseTimelockedOracle`
remain **in scope** — the excluded oracles above are siblings or subclasses of them, not replacements.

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

2. **Base Swap Rate Oracle** (IBaseRateOracle / IKairosRateOracle)
   - **Purpose**: Provides baseline swap pricing; may aggregate multiple sources (e.g., weighted average of Chainlink feeds)
   - **Trust assumption**: Returns market-appropriate base rate for swap pricing
   - **What crosses this boundary**: Base rate used for buyer/LP collateral calculations and swap rate determination

3. **Risk Premium Oracle** (IKairosRateOracle, optional)
   - **Purpose**: Provides additional rate premium buyers must pay
   - **Trust assumption**: If set, premium is added to buyer costs (collateral + swap rate)
   - **What crosses this boundary**: Risk premium (additive to swap rate)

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
- Vault calls `deallocate(shares)` → adapter calls `withdrawCollateral()`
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
