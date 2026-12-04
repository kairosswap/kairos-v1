// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

/**
 * @title Types
 * @notice Common types and structs used across the protocol
 */
library Types {
    // Market role enumeration (used by Whitelist.sol)
    enum MarketRole {
        LP,
        Buyer,
        Creator
    }

    // Rate type enumeration
    enum RateType {
        // Direction is stated from the BUYER's side, "buy" meaning PAY:
        BUY_FIXED, // buyer pays fixed (swap.swapRate), receives floating
        BUY_FLOATING // buyer pays floating, receives fixed (the fixed leg is swap.baseRate;
                     // swap.swapRate is left 0 and unused — rateType is the discriminator)
    }

    /// @notice How the reference rate oracle provides its rate index
    /// @dev Cumulative = 0 (default) so uninitialized storage defaults to current behavior
    enum RateConvention {
        Cumulative,        // Oracle provides getCumulativeIndex() directly. RateIndexLib.update
                           // clamps this convention to a monotonic-non-decreasing floor: a
                           // reading below the last recorded index is raised back up to it
                           // (emits IndexClamped), so a decreasing source reads as flat.
        SpotRate,          // Oracle provides getRate(); library accumulates via true simple interest.
                           // Subject to non-directional sampling error: discrete rate reads approximate
                           // a continuous rate function, introducing noise that averages out over time.
                           // LIMITATION: the index is simple-interest, floored at MIN_INDEX. If negative
                           // rate·time drives the index to that floor, settlement/liquidation/MTM read
                           // only the floored index and understate the floating leg's negative magnitude
                           // (accrual below the floor is dropped). Adapters backing a SpotRate market
                           // MUST bound negative getRate() readings — see the IRateOracle.getRate note.
        SpotCompoundRate   // Oracle provides getRate(); library accumulates via continuous compounding.
                           // Uses additive CRT (same as SpotRate) but derives index via exp(crt/YEAR)
                           // instead of linear (1 + crt/YEAR). Better models DeFi borrow rates where
                           // debt compounds continuously. Update-frequency-independent (no exploitation).
                           // LIMITATION (floor): the index is floored at MIN_INDEX, so — exactly as for
                           // SpotRate — accrual below the floor is dropped and settlement/liquidation/MTM
                           // understate the negative floating leg. Settlement itself stays live:
                           // deriveRateFromIndex takes ln(closing) − ln(entry) on the raw indices instead of
                           // lnWad() of a WAD-rounded ratio, so a floored index no longer truncates to 0 and
                           // reverts. Adapters backing a SpotCompoundRate market MUST still bound negative
                           // getRate() readings to keep the floor out of reach — see the IRateOracle.getRate
                           // note.
                           // LIMITATION (interpolation): the index is encoded exponentially, but
                           // RateIndexLib.getIndexAt resolves between snapshots with arithmetic
                           // interpolation (exact only for SpotRate). When expiry falls strictly between
                           // snapshots, settlement reads a linear point on a convex curve, which overstates
                           // the geometric truth — a small one-sided bias on the floating leg that grows
                           // with bracket width and rate·time. Negligible in practice (sub-$1 on a
                           // $100k / 7d / 5% APR window) and self-correcting: either party can call
                           // updateMarketRateIndex near expiry to tighten the bracket toward zero error.
    }

    /// @notice LP share-price valuation mode for the virtual-settlement price read.
    /// @dev Fair marks buckets at accrued + projected P&L. AccruedOnly drops each active bucket's
    ///      projected leg. Conservative returns min(Fair, AccruedOnly): projected losses count,
    ///      projected gains don't, so the value never exceeds what a live pool-side liquidation
    ///      would leave in the pool (used by KairosMarketAdapter NAV).
    enum PriceMode {
        Fair,
        AccruedOnly,
        Conservative
    }

    // Market struct with all tracking fields
    // NOTE: All static fields must come first, and all dynamic arrays must be last, for the getter to return all static fields.
    struct Market {
        // Original market parameters
        address baseSwapRateOracle; // 0
        address referenceRateOracle; // 1
        address swapToken; // 2
        uint64 leverageMultiplier; // 3
        uint32 swapTerm; // 4 Duration of swaps in seconds
        RateType rateType; // 5,  0 = BUY_FIXED (buyer pays fixed, receives floating), 1 = BUY_FLOATING (buyer pays floating, receives fixed)
        // Note: cumulativeFloatingIndex and lastUpdate moved to global oracle-level storage
        // (oracleIndices and oracleLastUpdate mappings in SwapCore)
        uint32 numBuckets; // 6 number of buckets for swap aggregation (bucket IDs cycle via modulo)
        // Market existence tracking
        bool exists; // 7
        bytes32 correspondingMarketId; // 8
        Pool pool; // 9
        uint256 utilFeeSlopeWad; // 10 - Fee per unit utilization in linear portion (e.g., 0.01e18 = 1%)
        uint256 kinkUtilization; // 11 - Utilization level where quadratic fee kicks in (e.g., 0.7e18 = 70%)
        uint256 maxKinkFeeWad; // 12 - Max additional fee from quadratic portion (e.g., 0.05e18 = 5%)
        bool earlyExitAllowed; // 13
        uint256 earlyExitFee; // 14
        uint256 liquidationIncentive; // 15 - Percentage of collateral paid to liquidator (in WAD, e.g., 0.05e18 = 5%)
        // admin controls
        bool terminated; // 16
        address marketOwner; // 17
        uint32 bucketInterval; // 18 time interval in seconds for each bucket (e.g., 86400 for 1 day)
        address riskPremiumOracle; // 19 - optional oracle for risk premium added to buyer's swap rate (0 address = no premium)
        bool lpWhitelistEnabled; // 20 - if true, only whitelisted LPs can supply to this market
        uint88 minCollateral; // 21 - minimum collateral required from both buyer and LP per swap (in swap token decimals, must be > 0)
    }

    // LP position struct
    struct LpPosition {
        uint256 shares; // Pool shares owned by this LP
        // Profit-vest anchor. Stored as the sharePrice at the deposit that began the
        // current vest window. While block.timestamp < vestEndTimestamp, withdrawals
        // burn at min(currentSharePrice, entryPrice); see SwapCore.withdrawCollateral.
        // Mid-vest top-ups of a nonzero position never RAISE this value: a top-up at or
        // above the anchor holds it steady, while one below the anchor blends it DOWN to
        // the share-weighted average of existing and new shares — so fresh capital inherits
        // only a share-weighted FRACTION of a stale-high anchor, asymptotically all of it
        // for a dust top-up. The anchor is (re-)set only when the
        // prior vest has fully expired OR when the position has zero shares
        // outstanding — see SwapCore.supplyCollateral for the full invariant. (WAD)
        uint256 entryPrice;
        // lastDepositBlock and vestEndTimestamp share one storage slot — a block number
        // and a Unix-seconds timestamp, both with vast uint64 headroom.
        uint64 lastDepositBlock; // Block of most recent deposit (1-block withdrawal lock)
        // Unix seconds. The cap binds while block.timestamp < this. Always extended
        // on every deposit by the current admin.lpProfitVestSeconds() so the latest
        // deposit gets a full window of protection at whatever value is configured
        // at deposit time (existing positions are not re-derived on config changes).
        uint64 vestEndTimestamp;
    }

    // Add new Pool struct
    struct Pool {
        uint256 totalShares; // Total pool shares outstanding
        uint256 totalCollateral; // Total collateral in the pool
        uint256 lockedCollateral; // Collateral backing active swaps
    }

    // Per-market EMA of pool.totalCollateral, used only for utilization-fee seasoning.
    // Storage lives in SwapCore; Utils mutates the slot under DELEGATECALL. avgTotalCollateral is
    // uint256 to match pool.totalCollateral exactly — no silent truncation for high-supply or
    // high-decimal tokens. uint64 timestamp is millennia-safe.
    struct UtilAccumulator {
        uint256 avgTotalCollateral; // exponential moving average of totalCollateral
        uint64 lastUpdate; // timestamp of last accrual (0 = uninitialized)
    }

    // CANONICAL description of the vesting mechanism — other sites point here.
    // Per-market reserve for the NAV jump a forced settlement realizes beyond a swap's fair mark: an
    // early exit's forfeited buyer-favorable leg or unaccrued remaining-term fee, or a buyer-side
    // liquidation's seized collateral. That excess is recorded here and SUBTRACTED from NAV by
    // PoolInternalsLib.vestingOutstanding, decaying linearly from `amount` at `dripStart` to zero at
    // `dripEnd` — the swap's original expiry (now + its canceled remaining term), or the later of
    // that and a live reserve's horizon when a new crystallization blends in. No tokens move and
    // nothing is poked — the withheld
    // amount is a pure function of block.timestamp, so every share-price / capacity / withdrawal read
    // excludes it and it drips in on its own, keeping share price continuous across the settlement so
    // a share minted an instant before cannot capture the jump. The decay is ceil-rounded, so >= 1
    // atom stays withheld until dripEnd and `outstanding > 0` ⟺ `amount > 0 && now < dripEnd` (the
    // E419 last-LP guard's condition). Storage lives in SwapCore; written under DELEGATECALL.
    // uint64 timestamps are millennia-safe.
    struct VestingReserve {
        uint256 amount; // outstanding withheld amount as of dripStart (swap token decimals)
        uint64 dripStart; // timestamp the current outstanding baseline was set
        uint64 dripEnd; // horizon; outstanding decays to zero by this time
    }

    // Per-market cap on how fast buys can lock LP collateral: a token bucket holding at most
    // maxWad × seasoned totalCollateral, refilling linearly over SwapFormulas.BUY_RATE_WINDOW. Bounds
    // how much of the pool a mispriced quote can hand out before anyone can react. `used` only grows
    // on buys (settlement and exits don't refund it), so filling the budget costs real positions.
    // Markets start at createMarket's buyRateLimitWad. Tightening applies at once; loosening (incl.
    // disabling) waits SwapFormulas.BUY_RATE_LOOSEN_DELAY in pendingMaxWad and is promoted lazily by the
    // next buy or setter call (emitting BuyRateLimitSet). Storage lives in SwapCore; written under DELEGATECALL.
    struct BuyRateLimit {
        uint64 maxWad; // budget per window as a fraction of seasoned totalCollateral (WAD); 0 = disabled
        uint64 pendingMaxWad; // queued loosening, live from pendingEta
        uint64 pendingEta; // 0 = nothing queued
        uint64 lastUpdate; // timestamp `used` was last drained to
        uint256 used; // LP collateral locked by buys, draining at budget per window (token units)
    }

    // Aggregates swap positions per sub-bucket, keyed by (time interval, entry-rate band):
    // id = timeIdx * Utils.NUM_RATE_BANDS + rateBand (see Utils.getBucketId). Cohorting by rate as
    // well as time bounds within-bucket heterogeneity so the value boxes below stay tight. Keys at
    // Utils.OCCUPANCY_KEY_BASE+ are reserved for occupancy bitmap words (raw word in lpNotional).
    struct Bucket {
        uint256 lpNotional; // Total notional for LP positions in this bucket
        int256 weightedLpRate; // Sum of (lpRate * notional), where lpRate is swap.baseRate for BOTH rate types (see Utils.lpRateOf) - signed to support negative rates
        uint256 weightedEntryTime; // Sum of (entryTimestamp * notional) for duration calculations
        uint256 weightedInverseIndex; // Sum of (notional * RAY / entryFloatingIndex) for harmonic mean floating rate calculations
        // Arithmetic index moment: Sum of (notional * entryFloatingIndex). Maintained for EVERY
        // convention (it anchors the certified box tightening below); consumed for NETTING on
        // SpotRate only, where the accrued float payment n·(oracleIdx − entryIdx)/INITIAL_INDEX
        // is linear in the entry index, so this moment nets the bucket's float leg exactly where
        // the harmonic mean cannot. (token units × RAY)
        uint256 weightedEntryIndex;
        // Log index moment: Sum of (notional * WAD-log of entryIdx/INITIAL, symmetric-ratio form —
        // see SwapFormulas.lnIndexMoment, the ONE definition every maintenance site uses).
        // Maintained for SpotCompoundRate markets ONLY (conditional in Utils.add/removeSwapFromBucket;
        // convention is immutable per oracle so add/remove always agree): the SpotCompound float
        // payment n·ln(oracleIdx/entryIdx) is linear
        // in ln(entryIdx), so this moment nets the float leg exactly via the geometric mean.
        // SIGNED — entryIdx < INITIAL (negative rates) gives negative logs, and zero is a
        // legitimate value (entryIdx == INITIAL), so netting eligibility keys presence on
        // weightedInverseIndex instead. That makes the add/remove lockstep the correctness
        // invariant: a desynced log moment nets against a wrong geometric mean (zero
        // reconstructs to INITIAL), it does NOT fall back to the bracket. Zero on other
        // conventions.
        int256 weightedLnIndex;
        uint256 weightedUtilFee; // Sum of (utilFee * notional) for MTM fee-accrual term
        uint256 weightedRiskPremium; // Sum of (riskPremium * notional) for MTM fee-accrual term
        uint256 totalBuyerCollateral; // Sum of buyer collateralBalance for all swaps in this bucket
        uint256 totalPoolBacking; // Sum of poolCollateralBacking for all swaps in this bucket
        uint256 weightedFeeTime; // Sum of ((utilFee + riskPremium) * notional * entryTimestamp) — exact per-swap fee accrual (eliminates fee/entry-time covariance bias)
        // Second moments of (baseRate, entryTime), consumed by SwapFormulas.calculateBucketUnrealizedPnL
        // to correct the compounded fixed leg's base-rate/entry-time covariance (see that function for
        // the mechanism), and — weightedRateSq — by the bracket's Chebyshev mass cap as the rate-axis
        // variance (SwapFormulas.massCapAxes; lpRateOf keys both rate types on baseRate, so this IS
        // the lpRate-box axis square). baseRate is swap.baseRate (fees excluded). Maintained for every
        // bucket by Utils.addSwapToBucket / removeSwapFromBucket. weightedRateSq holds baseRate^2 / WAD
        // to keep the sum well inside uint256; weightedRateTime is signed (baseRate may be negative off
        // that path).
        uint256 weightedRateSq; // Sum of (notional * baseRate^2 / WAD)
        int256 weightedRateTime; // Sum of (notional * baseRate * entryTimestamp)
        uint256 weightedTimeSq; // Sum of (notional * entryTimestamp^2)
        // ── Value boxes: per-member parameter ranges for BucketBoundsLib's conservative NAV
        // bounds. INVARIANT: every active member's parameters lie inside these ranges. Adds widen
        // them (reset to the incoming swap's point values when an empty bucket is (re)opened);
        // removal re-certifies them from the survivors' moments (PoolInternalsLib.certifiedBoxTighten,
        // intersected with the pre-removal box so it can only tighten) — a departed extreme no
        // longer taxes the surviving cohort with its ghost corner. All narrowing casts are CHECKED
        // (revert, never saturate) so the invariant cannot be silently broken; the ranges dwarf
        // every protocol bound (MAX_RATE_WAD = 1e27 vs int128 ~1.7e38, uint112 index headroom
        // ~5e6x growth).
        int128 minLpRate; // WAD; the same rate addSwapToBucket folds into weightedLpRate
        int128 maxLpRate;
        uint112 minEntryIndex; // RAY
        uint112 maxEntryIndex;
        uint32 memberCount; // active members; scales the bounds' rounding-dust margin
        // ONE merged fee axis: min/max over members of (utilFee + riskPremium), WAD. Every
        // valuation consumes the pair only through its sum (SwapFormulas.calculateSwapPayment,
        // calculateBuyerCollateral, the fee exclusion), so the sum range is the exact box —
        // and tracking the SUM per member is strictly tighter than summing per-axis extremes
        // when members' fee/premium are anticorrelated (equal sums ⇒ a degenerate axis).
        uint128 minFeeSum;
        uint128 maxFeeSum;
        uint40 minEntryTime; // actual member entry-time range (tighter than the window)
        uint40 maxEntryTime;
        // ── Certified-tightening moments (PoolInternalsLib.certifiedBoxTighten): second moments of
        // the box dimensions that drive the danger gate (lpRate, entryIndex, feeSum; entryTime
        // reuses weightedTimeSq) + the minimum member notional, letting removal re-certify those
        // value boxes from survivor aggregates via the weighted Samuelson bound |xᵢ − μ| ≤
        // σ·√((N−nₘᵢₙ)/nₘᵢₙ) instead of leaving them stale-wide. minMemberNotional is the min over
        // every member EVER added (removal cannot raise it without enumeration); the certifier
        // floors nₘᵢₙ at the fresh survivor-min bound it derives from sumNotionalSq, so a departed
        // historical minimum cannot pin the envelope stale-wide. Squares are scaled (÷WAD, ÷INITIAL)
        // to stay inside uint256; the per-term floor loss is covered by a memberCount pad in the
        // certifier. weightedFeeSq certifies the merged fee-sum box (its mean comes free from
        // weightedUtilFee + weightedRiskPremium); the fee axis is UNBANDED (bucket key is baseRate
        // only), so it is the box a departed extreme most plausibly poisons.
        uint256 weightedLpRateSq; // Sum of (notional * lpRate^2 / WAD)
        uint256 weightedIndexSq; // Sum of (notional * entryFloatingIndex^2 / INITIAL_INDEX)
        uint256 minMemberNotional; // min notional over all members ever added (0 = never opened)
        uint256 sumNotionalSq; // Sum of (notional^2), unscaled — the checked add caps a member at 2^128
        uint256 weightedFeeSq; // Sum of (notional * (utilFee + riskPremium)^2 / WAD)
        // ── Cap-surplus axis: buyer collateral is sized off the PAIR-level base rate (the
        // larger-magnitude quote of the market and its twin — see SwapCore.buySwap), while the
        // lpRate box carries this market's own rate. A member's cap surplus is the fee-like
        // delta recovering its true posted cap: the LARGEST d with
        // calculateBuyerCollateral(n, lpRate, feeSum + d, 0, term, leverage) <= collateralBalance
        // (PoolInternalsLib.capSurplusOf — a pure function of stored position fields, so add and
        // remove derive identical values and the moments stay in exact lockstep). Reconstructing
        // buyer caps at (rate box, fee box + minCapSurplus) therefore never overstates any
        // member's real cap, and recovers the paired-collateral basis the local rate box omits —
        // without it the understated cap fires a false cap-bind and the bracket floor taxes LP
        // burns. WAD rate units; min/max maintained like the fee box, the square moment certifies
        // the box on removal (weightedCapSurplus supplies the mean).
        uint128 minCapSurplus;
        uint128 maxCapSurplus; // no pricing consumer — cap consumption is min-only for soundness; kept for slot-free box symmetry + containment testing
        uint256 weightedCapSurplus; // Sum of (capSurplus * notional)
        uint256 weightedCapSurplusSq; // Sum of (notional * capSurplus^2 / WAD)
    }

    // Swap position struct
    // Layout: 14 fields, 12 storage slots (userAddress + settled + isEarlyExit pack into 1 slot)
    struct SwapPosition {
        bytes32 marketId; // 0
        address userAddress; // 1 (20B, packed with settled + isEarlyExit)
        bool settled; // 1 (1B, packed)
        bool isEarlyExit; // 1 (1B, packed)
        uint256 collateralBalance; // 2 - bucket-moment input (capSurplusOf): mid-life mutation requires bucket remove/re-add — see PoolInternalsLib.capSurplusOf precondition
        uint256 notionalAmount; // 3
        int256 baseRate; // 4 - signed to support negative rates
        int256 swapRate; // 5 - signed to support negative rates (0 for BUY_FLOATING: rate derived from index at settlement)
        uint256 entryTimestamp; // 6
        uint256 entryFloatingIndex; // 7
        uint256 poolCollateralBacking; // 8
        uint256 utilFee; // 9
        uint256 riskPremium; // 10 - risk premium at time of swap entry (for BUY_FLOATING fee calculation)
        uint256 liquidationBounty; // 11 - prefunded liquidator reward, excluded from bucket totalBuyerCollateral
    }

    // Market creation parameters. Every oracle slot (referenceRateOracle, baseSwapRateOracle,
    // riskPremiumOracle) must satisfy IPokeable's read-invariance contract (External.sol).
    struct CreateMarketParams {
        address referenceRateOracle;
        address swapToken;
        uint64 leverageMultiplier;
        uint32 swapTerm;
        RateType rateType;
        address baseSwapRateOracle;
        bytes32 correspondingMarketId;
        uint256 utilFeeSlopeWad; // Fee per unit utilization in linear portion
        uint256 kinkUtilization; // Utilization level where quadratic fee kicks in
        uint256 maxKinkFeeWad; // Max additional fee from quadratic portion
        bool earlyExitAllowed;
        uint256 earlyExitFee;
        uint256 liquidationIncentive;
        uint32 numBuckets; // Number of buckets for swap aggregation
        uint32 bucketInterval; // Time interval in seconds for each bucket
        address riskPremiumOracle; // Optional oracle for risk premium (0 address = no premium)
        bool lpWhitelistEnabled; // If true, only whitelisted LPs can supply to this market
        uint88 minCollateral; // Minimum collateral required from both buyer and LP per swap (in swap token decimals, must be > 0)
        RateConvention rateConvention; // How the reference rate oracle provides index data
        bool earlyExitGainCapped; // If true, an early exit pays at most collateral + bounty (SwapCore.earlyExitGainCapped)
    }

    // Early exit request pairing a swap with its slippage guard
    struct ExitRequest {
        bytes32 swapId;
        uint256 minExitAmount; // Minimum buyer payout (0 to skip check)
    }

    // Settlement result returned by makePayment and exitSwapEarly
    struct SettlementResult {
        uint256 settlementAmount; // Net obligation in swap token decimals
        uint8 netRecipient; // 0 = LP receives, 1 = buyer receives
    }

}
