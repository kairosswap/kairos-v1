// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { Types } from "../interfaces/Types.sol";
import { SwapFormulas } from "./SwapFormulas.sol";
import { Utils } from "./Utils.sol";
import { RateIndexLib } from "./RateIndexLib.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @title BucketBoundsLib
 * @notice Conservative [lower, upper] bounds on a bucket's TRUE LP PnL — the sum of its members'
 *         INDIVIDUALLY collateral-clamped position values — computed from aggregates and the
 *         bucket's value boxes alone, with no member enumeration.
 *
 * @dev WHY. `SwapFormulas.calculateBucketUnrealizedPnL` values a bucket as one weighted position
 *      and clamps ONCE against aggregate collateral. Clamping is nonlinear, so the aggregate mark
 *      can under- or over-state the realizable sum while every member is active, two ways:
 *      opposite-sign member PnLs net before an individual clamp is applied, and even same-sign
 *      members share collateral headroom (one member past its own cap borrows another's unused
 *      cap under the aggregate clamp). Rather than reconstruct the
 *      exact sum (impossible from aggregates; O(members) to enumerate), this library brackets it:
 *
 *          trueSum ∈ [lower, upper],   lower = pnlLo − gainOvershoot − liqExt − dust
 *                                      upper = pnlHi + lossOvershoot + dust
 *
 *      where [pnlLo, pnlHi] is the member-PnL RANGE (memberPnlRange) and the overshoot terms bound
 *      how much a member's value can sit beyond its own collateral caps (the only source of clamp
 *      nonlinearity). Every member's per-unit value lies in the per-unit corner range and Σ Nᵢ = n,
 *      so the UNCAPPED sum Σ Nᵢ·uᵢ ∈ [pnlLo, pnlHi] BY CONSTRUCTION — no aggregation ("covariance")
 *      envelope to derive; the adversarial heterogeneous-active fuzz (BucketBoundsAdversarial)
 *      pins the containment. Both bounds intersect
 *      with the aggregate collateral totals, so they stay finite even for the open-ended rate
 *      bands. Share-mutating callers price mints at `upper` and burns at `lower`, making every
 *      error direction incumbent-favored.
 *
 *      SELF-COLLAPSE. Every term of the spread is zero for a homogeneous bucket (all boxes
 *      degenerate) and the overshoots are zero whenever no member cap can bind at a box corner —
 *      so in calm states lower == upper == netted and conservative pricing costs nothing.
 *
 *      SOUNDNESS ARGUMENT:
 *      - memberPnlRange values the box CORNERS of (rate, index, fee, entryTime) — the fee axis is
 *        the merged member (utilFee + riskPremium) sum — through
 *        the SAME audited body the netted mark uses (calculateBucketUnrealizedPnL on a synthetic
 *        single-profile bucket holding the whole notional, uncapped), except that a zero-elapsed
 *        corner prices its index's realized growth over 1s rather than skipping it (see
 *        SwapFormulas.calculateBucketPnLCornerRange). Corner evaluation is valid
 *        because each leg is componentwise-monotone in the boxed variables (rate/fee: linear;
 *        index: monotone in the ratio, Cumulative cross-term sign-aligned since the projected rate
 *        is gated non-negative; entryTime: monotone on each SIDE of the maturity kink). The
 *        maturity kink (elapsed = swapTerm) is where the timeElapsed cap makes v(entryTime)
 *        non-monotone over a straddling box — so the enumeration evaluates the interior kink point
 *        tK = now − swapTerm as a third entry-time corner (SwapFormulas._entryTimeCorners): v is
 *        monotone on [tLo, tK] and [tK, tHi], so {tLo, tK, tHi} brackets the whole box and the
 *        range contains the extreme of the UNCAPPED sum by construction (BucketStraddleKink pins
 *        tightness; the adversarial straddle fuzz pins whole-bound containment). Straddling boxes
 *        are ROUTINE, not exotic: value boxes are widen-only, so a dying bucket's box straddles
 *        maturity for its whole last window even after its expired members settle out — pricing it
 *        tight here (instead of a full-collateral bracket) is what keeps the mint/burn spread flat
 *        through cohort turnover.
 *      - A homogeneous cohort has degenerate boxes, so the range is exactly its netted value — the
 *        overshoot terms then vanish unless a cap genuinely binds (self-collapse).
 *      - The per-member collateral caps depend only on the same boxed variables (both swap sides
 *        scale linearly with notional, so caps and liquidatability are notional-independent).
 *        The buyer-side gain overshoot is RATE- AND FEE-COUPLED: each (rate, fee)
 *        evaluation point's PnL is measured against that point's own buyer cap
 *        (SwapFormulas._foldOvershoot), point-attained because PnL and cap are both linear in
 *        the fee sum at fixed other corners and piecewise-linear across the rate axis — the
 *        cap's ±MIN_RATE kinks are injected as extra rate evaluation points, and the fold's pads
 *        carry the integer-quantization and compound-concavity residuals the real-arithmetic
 *        attainment argument leaves. The compound negative-fold regime (synthetic-only) bails to
 *        the box-minimum-|base| cap: sound-loose there, fully coupled everywhere real.
 *      The containment fuzz (BucketBounds.t.sol) and the adversarial straddle/heterogeneous probes
 *      (BucketBoundsAdversarial.t.sol) differentially verify the whole bound against exact per-swap
 *      clamp-then-sum ground truth across every regime.
 *
 *      Rounding: aggregate-vs-per-swap valuation rounding drift is covered by a per-member dust
 *      margin (DUST_PER_MEMBER × memberCount), zero for a single-member bucket (no aggregation).
 */
library BucketBoundsLib {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant YEAR = 31536000;
    /// @notice Per-member rounding-drift allowance (token atoms) separating per-swap valuation
    ///         rounding from aggregate valuation rounding. Generous vs the handful of mulDiv
    ///         floors per member; negligible vs any real position (sub-microtoken at 6 decimals).
    uint256 internal constant DUST_PER_MEMBER = 64;
    /// @notice Dust-bucket short-circuit divisor: a bucket whose totalBuyerCollateral AND
    ///         totalPoolBacking are both ≤ pool.totalCollateral / this divisor is priced at its
    ///         unconditional aggregate-collateral bracket (sound for ANY config) instead of the tight
    ///         valuation — its mispricing potential is bounded by its own (dust) collateral, so tight
    ///         pricing buys nothing. This makes the O(occupied) scan's cost proportional to
    ///         ECONOMICALLY SIGNIFICANT occupancy: a spam campaign of minimum-collateral swaps pays
    ///         ~2 SLOADs per bucket instead of forcing a ~150k tight valuation each, and forcing the
    ///         full worst-case scan requires posting > 1e-6 of pool collateral into EVERY sub-bucket.
    ///         Price impact is one-sided (mint up, burns down — conservative) and bounded: each dust
    ///         bucket widens the mint/burn bracket by its actual posted collateral, capped at
    ///         2 × totalCollateral/1e6 per bucket ⇒ ≤ ~0.02% of pool across the full 63-sub-bucket
    ///         occupancy ceiling ((MAX_ACTIVE_WINDOWS+1) windows × NUM_RATE_BANDS = 7×9 uniform
    ///         across conventions), and that ceiling requires the attacker to hold near-threshold
    ///         positions in every bucket; cheap spam widens only by its own negligible collateral.
    ///         The permissionless-exit leak check (VirtualShareLib.withdraw) does not count that
    ///         width: a vault exit forfeits at most its slice of it, the discount a direct burn takes
    ///         too, whereas at 1 ppm of the exit a couple of dust swaps would otherwise close the
    ///         exit for their whole term.
    ///         The same exemption extends to the forced-exit LIQUIDATION-GAP signal, and that is the
    ///         less obvious half. A dust bucket prices at −poolBacking on BOTH legs, so its
    ///         contribution cancels out of `accruedLower` and adds nothing to `fairSpread`: a gap
    ///         living entirely in dust buckets is invisible to the accrued-lower-vs-fair-upper
    ///         comparison in VirtualShareLib._requireForcedExitOpen, where the pre-bracket guard
    ///         (an exact-mark comparison, with no dust short-circuit) would have fired. The
    ///         `capBinds` signal was already dust-blind, so nothing now sees dust. Accepted on the
    ///         same terms as the leak exemption and bounded by the same quantity — the pending
    ///         recovery a dust bucket can hide is its own backing, ≤ 2 × totalCollateral/1e6 per
    ///         bucket — and closing it would re-shut the exit the dust hatch exists to keep open.
    ///         If the aggregate ever needs bounding, `poolBounds` already returns `dustWidth` and
    ///         _requireForcedExitOpen already receives it on BurnQuote.
    ///         Regression: DustBucketShortCircuit.t.sol, MarketAdapterDustHatch.t.sol.
    uint256 internal constant DUST_BUCKET_DIVISOR = 1e6;
    /// @notice Corner-enumeration cap — set to the 4-dimension maximum (2^4 = 16), so the fallback is
    ///         unreachable on corner count and EVERY bucket takes the exact tight path. The four box
    ///         dimensions are base rate, entry index, combined fee (the member (utilFee + riskPremium)
    ///         sum — ONE axis end-to-end, see Types.Bucket.minFeeSum) and entry time. (A maturity-
    ///         straddling bucket evaluates a third entry-time point — up to 24 corner evaluations —
    ///         but that is a per-axis point, not a dimension, and is not counted here.)
    ///         Affordable because the enumeration is no longer one full valuation per corner: the only
    ///         expensive term (the deriveRateFromIndex exp/ln) depends solely on the (index, entryTime)
    ///         corners, so SwapFormulas hoists it to ≤6 evaluations per bucket (6 only when straddling)
    ///         regardless of corner count; the remaining per-corner work is mulDiv-level leg assembly.
    ///         A full 16-corner bucket therefore costs the same order as a 4-corner one
    ///         (BucketCornerCap pins the curve), and the worst-case mint/burn scan stays budgeted
    ///         via the occupancy ceiling (Utils.MAX_ACTIVE_WINDOWS sizing, measured at FULL
    ///         dimensionality in MaxOccupancyGasBudget / SpotOccupancyGasBudget).
    ///         "Same order" is not "free" — each dimension still multiplies the per-bucket leg
    ///         assembly, ~5.9M gas across the book at the occupancy ceiling — so the fee merge is
    ///         load-bearing, not cosmetic.
    ///         Tightness matters here as much as gas: realistic prod buckets are heterogeneous in ALL
    ///         four dimensions (entry time + entry index always; fee via the utilization-fee slope
    ///         and the risk-premium oracle's re-posts; rate via in-band drift), and enumerating every
    ///         dimension keeps them on the narrow-band netting
    ///         gate (~zero spread) rather than the aggregate-collateral bracket — a mint/burn spread
    ///         of ~2× bucket utilization. Kept as a formal backstop: if a 5th box dimension is ever
    ///         added (or the fee axis is re-split), the fallback re-engages instead of silently
    ///         doubling enumeration cost — the doubling the occupancy gas gates cannot absorb.
    uint256 internal constant MAX_CORNERS = 16;
    /// @notice Per-scan budgets for the mass-cap fold, a pure gas valve: skipping past either is
    ///         always sound (the bucket keeps the full-box bracket). An APPLIED fold costs one
    ///         clamped dual enumeration; every ATTEMPT past the hot pair screen pays the fold's cold
    ///         reads (the square moments), tightening or not. Charging the two separately keeps the
    ///         expensive term at 8 while attempts that tighten nothing (~10k gas each) cannot spend
    ///         it, so a run of them ahead in scan order no longer costs later buckets their fold.
    ///         The adversarial worst case is 8 applied folds plus 16 empty attempts, gated against
    ///         the EIP-7825 per-transaction cap; honest books (a handful of cap-bound buckets at a
    ///         time) hit neither budget.
    ///         Past either budget a bucket's price depends on the buckets scanned before it: the
    ///         full-box bracket lowers the burn price (the discount stays with the remaining LPs),
    ///         and a permissionless exit refuses with E422 when it exceeds the caller's tolerance.
    uint256 internal constant MASS_CAP_MAX_PER_SCAN = 8;
    uint256 internal constant MASS_CAP_MAX_ATTEMPTS_PER_SCAN = 24;

    /// @notice Valuation context: market parameters + which mark is being bounded.
    struct Ctx {
        uint32 swapTerm;
        Types.RateType rateType;
        int256 projectedRate; // fair mode only (remaining leg); ignored under accruedOnly
        uint256 oracleIndex;
        Types.RateConvention convention;
        bool accruedOnly; // true: accrued-to-now mark (mint / burn floor); false: fair mark
        bool compoundAccruedBase; // accruedOnly Cumulative BUY_FIXED: base rides the compounded curve
        uint256 currentTime;
        uint256 leverageMultiplier; // WAD
        uint256 liquidationIncentive; // WAD
    }

    /// @dev Internal working boxes decoded from the bucket, in valuation units.
    struct Boxes {
        int256 rLo; // member lpRate range (WAD)
        int256 rHi;
        uint256 iLo; // member entry index range (RAY)
        uint256 iHi;
        uint256 fLo; // combined fee range: member (utilFee + riskPremium) sums (WAD) — ONE axis, see decodeBoxes
        uint256 fHi;
        // Box-min cap surplus (WAD rate): buyer-cap reconstruction only — a constant fee-coordinate
        // shift, never a PnL input and never an enumeration axis (no corner-count contribution).
        // See Types.Bucket.minCapSurplus / SwapFormulas.CornerRangeParams.dLo.
        uint256 dLo;
        uint256 tLo; // entry-time window (derived; see decodeBoxes)
        uint256 tHi;
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Exact netted valuation (relocated from Utils for EIP-170 headroom)
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Total unrealized LP P&L across all buckets — the EXACT netted-then-capped mark
    ///         (each bucket clamped once against its aggregate collateral). The conservative
    ///         bounds above are the [lower, upper] bracket of this value's true per-swap-clamped
    ///         counterpart. Two-pass batch-oracle loop: pass 1 collects active tenors and values
    ///         expired buckets; pass 2 values active buckets from the single batched base-rate read.
    function calculateTotalUnrealizedPnL(
        mapping(uint256 => Types.Bucket) storage buckets,
        Types.Market storage market,
        uint256 oracleIndex,
        uint256[] memory bucketExpiryIndices,
        Types.RateConvention convention,
        bool accruedOnly
    ) internal view returns (int256 totalLpPnL) {
        (uint256[] memory occupiedIds, uint256 occupiedCount) = Utils.occupiedBucketIds(buckets, market.numBuckets);
        uint256[] memory tenors = new uint256[](occupiedCount);
        uint256[] memory activeBucketIds = new uint256[](occupiedCount);
        uint256 activeCount = 0;

        bool compoundAccruedBase = accruedOnly && Utils.compoundedAccrualBasis(convention, market.rateType);

        for (uint256 k = 0; k < occupiedCount; k++) {
            uint256 i = occupiedIds[k];
            Types.Bucket storage bucket = buckets[i];
            if (bucket.lpNotional == 0) continue;

            uint256 avgEntryTime = bucket.weightedEntryTime / bucket.lpNotional;
            uint256 timeElapsed = block.timestamp > avgEntryTime ? block.timestamp - avgEntryTime : 0;
            if (timeElapsed > market.swapTerm) timeElapsed = market.swapTerm;
            uint256 remainingTenor = market.swapTerm - timeElapsed;

            if (remainingTenor > 0) {
                tenors[activeCount] = remainingTenor;
                activeBucketIds[activeCount] = i;
                activeCount++;
            } else {
                uint256 effectiveIndex = oracleIndex;
                uint256 expiryRateDuration = 0;
                if (i < bucketExpiryIndices.length && bucketExpiryIndices[i] != 0) {
                    effectiveIndex = bucketExpiryIndices[i];
                    expiryRateDuration = market.swapTerm;
                }
                totalLpPnL += SwapFormulas.calculateBucketUnrealizedPnL(
                    bucket, market.swapTerm, market.rateType, 0, effectiveIndex, expiryRateDuration, convention, accruedOnly, compoundAccruedBase, block.timestamp
                );
            }
        }

        if (activeCount == 0) return totalLpPnL;

        uint256[] memory trimmedTenors = new uint256[](activeCount);
        for (uint256 i = 0; i < activeCount; i++) {
            trimmedTenors[i] = tenors[i];
        }

        int256[] memory rates = accruedOnly
            ? new int256[](activeCount)
            : Utils.getBaseRateOracleBatch(market.baseSwapRateOracle, trimmedTenors);

        for (uint256 i = 0; i < activeCount; i++) {
            if (!accruedOnly) Utils.requireNonNegativeCumulativeRate(rates[i], convention);
            totalLpPnL += SwapFormulas.calculateBucketUnrealizedPnL(
                buckets[activeBucketIds[i]], market.swapTerm, market.rateType, rates[i], oracleIndex, 0, convention, accruedOnly, compoundAccruedBase, block.timestamp
            );
        }
    }

    /// @notice LP share price from the exact netted mark: (totalCollateral + netted PnL)/shares.
    function calculateLpSharePrice(
        mapping(uint256 => Types.Bucket) storage buckets,
        Types.Market storage market,
        uint256 oracleIndex,
        uint256[] memory bucketExpiryIndices,
        Types.RateConvention convention,
        bool accruedOnly
    ) public view returns (uint256) {
        Types.Pool storage pool = market.pool;
        if (pool.totalShares == 0) return WAD;
        int256 unrealizedPnL =
            calculateTotalUnrealizedPnL(buckets, market, oracleIndex, bucketExpiryIndices, convention, accruedOnly);
        return _computeSharePrice(pool.totalCollateral, pool.totalShares, unrealizedPnL, 0);
    }

    /// @notice Share price from total collateral, shares, signed P&L, and a virtual-settlement
    ///         collateral delta. Floors at MIN_SHARE_PRICE (bounds shares minted; keeps wiped-pool
    ///         recovery alive; the floor is also the withdrawal burn price when a non-idle pool is
    ///         underwater past it — dust-bounded, self-resolving once underwater swaps settle).
    function _computeSharePrice(
        uint256 totalCollateral,
        uint256 totalShares,
        int256 unrealizedPnL,
        int256 collateralDelta
    ) internal pure returns (uint256 sharePrice) {
        int256 adjustedCollateral = SwapFormulas.safeCast(totalCollateral) + collateralDelta;
        if (adjustedCollateral < 0) adjustedCollateral = 0;

        int256 mtmValue;
        if (unrealizedPnL >= 0) {
            mtmValue = adjustedCollateral + unrealizedPnL;
        } else {
            uint256 absLoss = uint256(-unrealizedPnL);
            if (absLoss >= uint256(adjustedCollateral)) return Utils.MIN_SHARE_PRICE;
            mtmValue = adjustedCollateral - SwapFormulas.safeCast(absLoss);
        }

        sharePrice = Math.mulDiv(uint256(mtmValue), WAD, totalShares);
        if (sharePrice < Utils.MIN_SHARE_PRICE) sharePrice = Utils.MIN_SHARE_PRICE;
    }

    /// @notice Oracle-priced LP share price from storage buckets (fair mark) — the fresh-index
    ///         read, per-bucket expiry-index resolution, and share-price calc bundled so
    ///         SwapCore.getPoolSharePrice carries one library stub. Caller handles the
    ///         market-exists / zero-shares / idle-pool short-circuits.
    function computePoolSharePrice(
        Types.Market storage market,
        mapping(uint256 => Types.Bucket) storage buckets,
        RateIndexLib.RateIndex storage rateIndex
    ) public view returns (uint256) {
        address oracle = market.referenceRateOracle;
        uint256 freshIndex = Utils.getFreshIndex(oracle, rateIndex);
        uint256[] memory expiryIndices = Utils.resolveBucketExpiryIndices(market, buckets, rateIndex, oracle, freshIndex);
        return calculateLpSharePrice(
            buckets, market, freshIndex, expiryIndices, RateIndexLib.getConvention(rateIndex, oracle), false
        );
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Entry points
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Fused one-pass market-wide conservative bound — the three per-mark totals the
    ///         mint/burn paths need, from a single occupancy scan and one per-bucket loop:
    ///           mintUpper    == Σ per-bucket accrued UPPER (mint price basis)
    ///           accruedLower == Σ per-bucket accrued LOWER (burn accrued leg)
    ///           fairLower    == Σ per-bucket fair LOWER    (burn fair leg)
    ///         The accrued upper/lower share ONE dual-range evaluation per active bucket, and expiry
    ///         indices are resolved inline. Expired buckets fall back to the exact netted-capped
    ///         valuation on all three totals: the share-mutating callers sit behind the E415
    ///         expired-unsettled gate, so an expired bucket is unreachable there; the fallback keeps
    ///         passive views revert-free and matches what settlement is about to realize.
    ///         `accruedSpread` / `fairSpread` bound how far each burn leg can sit below the exact netted
    ///         mark the same book is reported at (VirtualShareLib.withdraw's forced-exit leak check):
    ///         the netting margin on a netted bucket, the full bracket width on a bracketed or
    ///         fallback bucket, nothing on an expired (exact) bucket. Dust buckets are left out on
    ///         purpose: their bracket is the collateral-bounded discount every burn accepts
    ///         (DUST_BUCKET_DIVISOR), and charging it would let a few dust swaps close that exit.
    ///         `dustWidth` carries that bracket on its own (Σ buyer collateral + pool backing over
    ///         the dust buckets) for a caller that must not under-state the reported mark.
    ///         Regression: the BucketBounds containment fuzz + MintBurnPriceTable /
    ///         LpWithdrawTaxRegimes snapshots + BucketBoxLifecycle routing pins.
    function poolBounds(
        mapping(uint256 => Types.Bucket) storage buckets,
        Types.Market storage market,
        RateIndexLib.RateIndex storage rateIndex,
        uint256 oracleIndex,
        Types.RateConvention convention,
        uint256 poolTotalCollateral
    )
        public
        view
        returns (
            int256 mintUpper,
            int256 accruedLower,
            int256 fairLower,
            bool capBinds,
            uint256 accruedSpread,
            uint256 fairSpread,
            uint256 dustWidth
        )
    {
        (uint256[] memory occupiedIds, uint256 occupiedCount) = Utils.occupiedBucketIds(buckets, market.numBuckets);
        uint256[] memory tenors = new uint256[](occupiedCount);
        uint256[] memory activeBucketIds = new uint256[](occupiedCount);
        uint256 activeCount = 0;
        uint256 dustCap = poolTotalCollateral / DUST_BUCKET_DIVISOR;

        // Accrued-path compound flag (the accrued marks' basis). The fair mark always prices its
        // accrued fixed leg straight-line (compoundAccruedBase=false).
        // Loop-constant market fields cached once (each in-loop `market.<field>` read is a warm
        // SLOAD; at the 63-sub-bucket ceiling the loops re-read them hundreds of times).
        uint32 swapTerm = market.swapTerm;
        Types.RateType rateType = market.rateType;
        address refOracle = market.referenceRateOracle;
        uint256 lev = market.leverageMultiplier;
        uint256 liqInc = market.liquidationIncentive;
        bool compoundAccrued = Utils.compoundedAccrualBasis(convention, rateType);

        for (uint256 k = 0; k < occupiedCount; k++) {
            uint256 i = occupiedIds[k];
            Types.Bucket storage bucket = buckets[i];
            uint256 lpN = bucket.lpNotional;
            if (lpN == 0) continue;

            // Dust-bucket short-circuit (see DUST_BUCKET_DIVISOR): an economically negligible bucket
            // is priced at its unconditional aggregate-collateral bracket — mint at +totalBuyerCollateral,
            // both burn legs at −totalPoolBacking — sound for ANY config and bounded by the bucket's own
            // posted (dust) collateral. Skips the struct copy, box decode, corner enumeration, netting
            // AND the active/expired classification (the bracket is valid in both states). Note the fair
            // base rate is not fetched/validated for dust-only books: bracket pricing does not consume
            // it, and a broken oracle then degrades to conservative pricing instead of a revert.
            {
                uint256 dustBuyerCol = bucket.totalBuyerCollateral;
                uint256 dustPoolBack = bucket.totalPoolBacking;
                if (dustBuyerCol <= dustCap && dustPoolBack <= dustCap) {
                    mintUpper += SwapFormulas.safeCast(dustBuyerCol);
                    int256 back = SwapFormulas.safeCast(dustPoolBack);
                    accruedLower -= back;
                    fairLower -= back;
                    // Not spread: the bracket's width is the discount every burn accepts, not slack
                    // a forced exit forfeits (see DUST_BUCKET_DIVISOR). Reported on its own.
                    dustWidth += dustBuyerCol + dustPoolBack;
                    continue;
                }
            }

            uint256 avgEntryTime = bucket.weightedEntryTime / lpN;
            uint256 timeElapsed = block.timestamp > avgEntryTime ? block.timestamp - avgEntryTime : 0;
            if (timeElapsed > swapTerm) timeElapsed = swapTerm;
            uint256 remainingTenor = swapTerm - timeElapsed;

            if (remainingTenor > 0) {
                tenors[activeCount] = remainingTenor;
                activeBucketIds[activeCount] = i;
                activeCount++;
            } else {
                // Expiry index resolved INLINE (Tier-1: no precomputed 1810-word array, no second
                // occupancy scan) — through the ONE shared per-bucket policy
                // (Utils.resolveBucketExpiryIndex, also the resolveBucketExpiryIndices body).
                uint256 effectiveIndex = oracleIndex;
                uint256 expiryRateDuration = 0;
                uint256 expiryTime = avgEntryTime + swapTerm;
                if (block.timestamp > expiryTime) {
                    uint256 resolved = Utils.resolveBucketExpiryIndex(rateIndex, refOracle, expiryTime, oracleIndex);
                    if (resolved != 0) {
                        effectiveIndex = resolved;
                        expiryRateDuration = swapTerm;
                    }
                }
                // Expired buckets are valued at their exact point (lo == hi == point); the accrued
                // point feeds both mintUpper and accruedLower, the fair point feeds fairLower.
                // One dual call = one struct marshal + delegatecall for both marks.
                (int256 accruedPoint, int256 fairPoint) = SwapFormulas.calculateBucketNettedDual(
                    bucket, swapTerm, rateType, 0, effectiveIndex, expiryRateDuration, convention, compoundAccrued, block.timestamp
                );
                mintUpper += accruedPoint;
                accruedLower += accruedPoint;
                fairLower += fairPoint;
            }
        }

        if (activeCount == 0) return (mintUpper, accruedLower, fairLower, false, accruedSpread, fairSpread, dustWidth);

        uint256[] memory trimmedTenors = new uint256[](activeCount);
        for (uint256 i = 0; i < activeCount; i++) {
            trimmedTenors[i] = tenors[i];
        }
        // Base rates only for the fair leg (accrued leg passes projectedRate 0, no oracle read).
        int256[] memory fairRates = Utils.getBaseRateOracleBatch(market.baseSwapRateOracle, trimmedTenors);

        // Mass-cap gas valve — see MASS_CAP_MAX_PER_SCAN. Both budgets are consumed first-come in
        // scan order: pricing stays deterministic per scan, and once either runs out the remaining
        // buckets keep the always-sound full-box bracket. Packed in one word (applied folds high,
        // attempts low) that _activeBucketBounds charges and hands back.
        uint256 massCapBudget = (MASS_CAP_MAX_PER_SCAN << 128) | MASS_CAP_MAX_ATTEMPTS_PER_SCAN;

        for (uint256 i = 0; i < activeCount; i++) {
            // Single storage->memory copy shared by both marks; skips the removal-only certified moments
            // AND the convention-unread index/compound moments (see Utils.copyBucketHot — fewer cold
            // SLOADs/bucket, the dominant term in the O(occupied) worst-case withdraw gas).
            Types.Bucket memory b = Utils.copyBucketHot(buckets[activeBucketIds[i]], convention, compoundAccrued, true);

            // Accrued context — shared by the danger gate and the tight (bracket) path; the tight path
            // yields BOTH mint upper (hi) and accrued lower (lo).
            Ctx memory actx = Ctx({
                swapTerm: swapTerm,
                rateType: rateType,
                projectedRate: 0,
                oracleIndex: oracleIndex,
                convention: convention,
                accruedOnly: true,
                compoundAccruedBase: compoundAccrued,
                currentTime: block.timestamp,
                leverageMultiplier: lev,
                liquidationIncentive: liqInc
            });
            Boxes memory bx = decodeBoxes(b, actx);

            // Corner-count backstop (unreachable at MAX_CORNERS == 16). Maturity-straddling boxes
            // need no guard: the enumeration evaluates the interior kink point as a third entry-time
            // corner, so their ranges contain the extreme by construction (see the header and
            // SwapFormulas._entryTimeCorners) and they price through the normal tight path.
            (bool early, int256 loE, int256 hiE) = _boundsFallback(b, bx);
            if (early) {
                mintUpper += hiE;
                accruedLower += loE;
                Utils.requireNonNegativeCumulativeRate(fairRates[i], convention);
                fairLower += loE;
                accruedSpread += uint256(hiE - loE);
                fairSpread += uint256(hiE - loE);
                continue;
            }

            // Validate the fair base rate before it feeds the dual valuation (Cumulative markets forbid a
            // negative projected rate). Ordered here — before any use of fairRates[i].
            Utils.requireNonNegativeCumulativeRate(fairRates[i], convention);

            // ONE batched dual-range call yields both marks' member ranges + caps. _activeBucketBounds then
            // NETS each mark whose danger-gate clauses pass (no per-swap cap can bind on that mark, and —
            // accrued side — no member can be past the pre-liquidation trigger: the netted point equals
            // that mark's true per-swap sum, zero spread → zero tax) and brackets the rest from that SAME
            // range — no second enumeration. Extracted to a helper so the dual-range tuple, the
            // DualCornerParams literal and the composeBounds calls don't co-occupy the loop's stack.
            bool narrow = Utils.isNarrowBand(activeBucketIds[i] % Utils.NUM_RATE_BANDS, convention);
            (int256 mintUp, int256 accLo, int256 fairLo, bool cb, uint256 mcLeft, uint256 aSp, uint256 fSp) =
                _activeBucketBounds(buckets[activeBucketIds[i]], b, bx, actx, fairRates[i], narrow, massCapBudget);
            massCapBudget = mcLeft;
            mintUpper += mintUp;
            accruedLower += accLo;
            fairLower += fairLo;
            if (cb) capBinds = true;
            accruedSpread += aSp;
            fairSpread += fSp;
        }
    }

    /// @dev The active-bucket path: ONE dual-range call (both marks' member ranges + folded caps), then
    ///      PER MARK either the DANGER-GATED netted point (narrow band, no cap can bind on that mark) or
    ///      composeBounds FROM THAT SAME range. Returns the bucket's contributions to
    ///      (mintUpper, accruedLower, fairLower). Extracted from poolBounds' loop to stay within the stack
    ///      limit. The gate reads the dual result's ranges/caps directly, so the narrow path costs no extra
    ///      enumeration over the bracket path (removes the earlier gate-then-rebracket double enumeration).
    /// @dev SOUNDNESS SCOPE (netted path): rests on "no member cap binds ⟹ netted point == Σ vᵢ". Exact for
    ///      the linear dims (rate/fee) and for the index leg on every netting convention (Cumulative:
    ///      harmonic-mean weightedInverseIndex for the ratio payment; SpotRate: arithmetic
    ///      weightedEntryIndex for the additive payment; SpotCompound: geometric-mean weightedLnIndex
    ///      for the ln payment, exp/ln dust covered by the margin's notional term). The
    ///      residual is the entry-time convexity family (index × entry-time coupling included), measured in
    ///      NettingIndexResidual and covered one-sidedly on all three marks by SwapFormulas.nettingMargin
    ///      (theft → bounded tax; see the margin's doc for the coefficient details), except the accrued
    ///      marks' Cumulative rate-dispersion tail, an accepted gap documented there. Coverage: the margin
    ///      coefficients are empirically fitted; the soundness contract (margined floor ≤ true sum, margin
    ///      ≥ |leak| both directions) is fuzz-validated across the FULL reachable width — bucket windows
    ///      from the E729 floor (term/6) up to E704's maximum (the whole swapTerm), on a compounding
    ///      index path with bimodal (max-Var(t)) arrivals and fee spread, at all nettable rates — with
    ///      ~2× observed headroom throughout (NettingIndexResidual.testFuzz_nettingMargin_fullWidth /
    ///      test_nettingMargin_fullReachableWidth). The first-order fair cross-term additionally carries
    ///      a closed-form Cauchy–Schwarz cover keyed to the FAIR PROJECTION and the entry-index box
    ///      (nettingMargin's covBound), so projection/entry-rate decoupling does not lean on the fitted
    ///      coefficients; the higher-order tail remains empirical — a symbolic bound on its leak/base
    ///      coefficient would upgrade this from fuzz-validated to proven.
    ///      Stale-wide boxes (a departed member's corner persists until the next removal re-certifies
    ///      it, see PoolInternalsLib.certifiedBoxTighten) only WIDEN the ranges and LOWER the box-min
    ///      cap floors — both directions conservative — and a re-certified box still CONTAINS every
    ///      live member, so "ranges within caps ⟹ no live member cap binds" holds for stale and
    ///      freshly-certified boxes alike, including maturity-straddling ones (kink corner, see
    ///      _boundsFallback). One documented view-only caveat: on E415-open
    ///      states (an expired-unsettled member exists — LP ops revert, getVirtualSharePrice settles
    ///      it virtually first), an informational read like Views.getLpValue can price a bucket whose
    ///      LIVE members genuinely straddle maturity via the netted path, where the aggregate elapsed
    ///      clamp diverges from per-member clamps beyond the validated margin envelope — strictly
    ///      better-informed than the old full-collateral bracket, but an approximation.
    /// @dev Chebyshev mass-cap fold for one bracketed bucket — the tightened bracket inputs
    ///      composeMassCapBounds consumes. `applied == false` leaves every field zero-default and
    ///      the caller keeps the plain composeBounds bracket; `attempted` marks a fold that passed
    ///      the pair screen and paid the cold reads, applied or not (charged to the attempt budget).
    struct MassFold {
        bool attempted;
        bool applied;
        int256 accLoT; // tightened accrued lower
        int256 accHiT; // tightened accrued upper
        int256 fairLoT; // tightened fair lower (the fair upper is unconsumed — never tightened)
        uint256 accOverT; // tightened gain overshoots (P2'-sound: both min arms dominate Σ escapes)
        uint256 fairOverT;
        uint256 nearLiqExt; // near-slice liquidation correction (SwapFormulas.massCapNearLiqExt)
    }

    /// @dev What one bucket's fold charges poolBounds' packed valve word: an attempt takes one from
    ///      the attempt budget (low half); an applied fold also takes one from the applied budget
    ///      (high half). Charged only while both halves are nonzero, so neither underflows.
    uint256 private constant FOLD_ATTEMPTED = 1;
    uint256 private constant FOLD_APPLIED = (1 << 128) | 1;

    /// @dev The bracketed route's Chebyshev tightening: lazy square SLOADs (this route only — the
    ///      calm/netted scan never touches the cold slots), thresholds via massCapAxes, ONE
    ///      clamped dual enumeration through the same public entry the full box used, and the
    ///      two-region composite per consumed output. Pool caps stay FULL-box (they must
    ///      under-approximate near members' backing too) — the clamped call's own pool caps are
    ///      discarded and its buyer cap serves only as its overshoot-screen input. `dp` is not
    ///      reused by the caller after the full-box pricing call, so the clamped boxes are written
    ///      in place.
    /// @dev KNOWN LIMITATION: only rate and fee are clamped. Entry time and entry index are
    ///      enumerated independently, so a corner can pair one member's time with another's
    ///      index. When the index grows by more than ~swapRate * swapTerm / leverage between two
    ///      same-band entries, the buyer cap appears to bind with every member solvent, and exits
    ///      pay a discount (bounded by clampEnvelope) until those members leave, unless their
    ///      minCollateralOut / maxSharesToRedeem is set against the fair mark (then they revert).
    ///      Closing it needs a joint time/index bound; the mass cap cannot (equal members leave
    ///      nothing to clamp).
    function _massCapFold(
        Types.Bucket storage sb,
        Types.Bucket memory b,
        SwapFormulas.DualCornerParams memory dp,
        SwapFormulas.DualResult memory r,
        uint256 liquidationIncentive
    ) private view returns (MassFold memory mf) {
        // Nothing can clamp a lone member, a box that is a point on rate and fee (the only axes
        // massCapAxes clamps), or an oversized notional (massCapAxes refuses it): return before
        // any cold read, so they never spend the valve.
        if (b.memberCount < 2 || (b.lpNotional >> 128) != 0 || (dp.rLo == dp.rHi && dp.fLo == dp.fHi)) {
            return mf;
        }
        // Pair screen next — hot-data-only, so the 2-member books every calm/netting scan is
        // built from decide "cannot clamp" without touching the cold square slots.
        if (
            b.memberCount == 2
                && SwapFormulas.massCapPairSkip(
                    b.lpNotional,
                    b.weightedLpRate,
                    b.weightedUtilFee + b.weightedRiskPremium,
                    dp.rLo,
                    dp.rHi,
                    dp.fLo,
                    dp.fHi
                )
        ) return mf;
        mf.attempted = true;
        SwapFormulas.MassAxes memory a = SwapFormulas.massCapAxes(
            b.lpNotional,
            b.memberCount,
            b.weightedLpRate,
            sb.weightedRateSq,
            b.weightedUtilFee + b.weightedRiskPremium,
            sb.weightedFeeSq,
            dp.rLo,
            dp.rHi,
            dp.fLo,
            dp.fHi
        );
        if (!a.any || a.m >= b.lpNotional) return mf;
        (dp.rLo, dp.rHi, dp.fLo, dp.fHi) = (a.rcLo, a.rcHi, a.fcLo, a.fcHi);
        SwapFormulas.DualResult memory far = SwapFormulas.calculateBucketPnLDualRange(dp);
        uint256 n = b.lpNotional;
        mf.applied = true;
        mf.accLoT = SwapFormulas.massCapTightLo(r.accruedLo, far.accruedLo, a.m, n);
        mf.accHiT = SwapFormulas.massCapTightHi(r.accruedHi, far.accruedHi, a.m, n);
        mf.fairLoT = SwapFormulas.massCapTightLo(r.fairLo, far.fairLo, a.m, n);
        mf.accOverT = SwapFormulas.massCapTightOver(r.accGainOvershoot, far.accGainOvershoot, a.m, n);
        mf.fairOverT = SwapFormulas.massCapTightOver(r.fairGainOvershoot, far.fairGainOvershoot, a.m, n);
        mf.nearLiqExt = SwapFormulas.massCapNearLiqExt(
            r.accruedLo, mf.accLoT, r.capPoolMin, r.capPoolMax, liquidationIncentive, a.m, n
        );
    }

    function _activeBucketBounds(
        Types.Bucket storage sb,
        Types.Bucket memory b,
        Boxes memory bx,
        Ctx memory actx,
        int256 fairRate,
        bool narrow,
        uint256 massCapBudget
    )
        private
        view
        returns (
            int256 mintUp,
            int256 accruedLo,
            int256 fairLo,
            bool buyerCapBinds,
            uint256 massCapLeft,
            uint256 accruedSpread,
            uint256 fairSpread
        )
    {
        // Build the params struct field-by-field (not as one literal) to avoid a stack-too-deep temporary.
        SwapFormulas.DualCornerParams memory dp;
        dp.notional = b.lpNotional;
        dp.rLo = bx.rLo;
        dp.rHi = bx.rHi;
        dp.iLo = bx.iLo;
        dp.iHi = bx.iHi;
        dp.fLo = bx.fLo;
        dp.fHi = bx.fHi;
        dp.dLo = bx.dLo;
        dp.tLo = bx.tLo;
        dp.tHi = bx.tHi;
        dp.swapTerm = actx.swapTerm;
        dp.rateType = actx.rateType;
        dp.oracleIndex = actx.oracleIndex;
        dp.convention = actx.convention;
        dp.currentTime = actx.currentTime;
        dp.leverageMultiplier = actx.leverageMultiplier;
        dp.liquidationIncentive = actx.liquidationIncentive;
        dp.accruedCompound = actx.compoundAccruedBase;
        dp.fairProjectedRate = fairRate;

        // ONE delegatecall prices the bucket: the dual range + folded caps, and — per mark, when that
        // mark's narrow-band danger gate clauses pass — the margined netted output (netted point ± the
        // conservative entry-time convexity margins). The gate and margin application live in
        // SwapFormulas.priceBucketForPool (see its doc + nettingMargin / NettingIndexResidual).
        SwapFormulas.BucketPriceResult memory pr = SwapFormulas.priceBucketForPool(dp, b, narrow);
        SwapFormulas.DualResult memory r = pr.dual;

        // Chebyshev mass-cap fold — whenever a consumed mark stayed bracketed (cap-bound or not:
        // pool-side liquidation danger alone brackets a bucket with inert buyer caps, and the
        // corner tax is the same). Netted/calm books never reach it; 2-member books decide
        // "cannot clamp" from hot data before the fold's lazy square SLOADs (pair screen).
        massCapLeft = massCapBudget;
        MassFold memory mf;
        if (
            massCapBudget >> 128 != 0 && uint128(massCapBudget) != 0
                && pr.nettedFlags != (SwapFormulas.NETTED_ACCRUED | SwapFormulas.NETTED_FAIR)
        ) {
            mf = _massCapFold(sb, b, dp, r, actx.liquidationIncentive);
            if (mf.attempted) massCapLeft -= mf.applied ? FOLD_APPLIED : FOLD_ATTEMPTED;
        }

        // Per-mark selection: a netted mark consumes its margined outputs; a bracketed mark composes
        // from the dual range — through the mass-cap combine whenever the Chebyshev tightening
        // applied (cap-bound or not; both compose arms are sound at zero overshoot).
        // Accrued mark -> mint upper (hi) + accrued lower (lo).
        if (pr.nettedFlags & SwapFormulas.NETTED_ACCRUED != 0) {
            mintUp = pr.mintUpper;
            accruedLo = pr.accruedLower;
            accruedSpread = pr.accruedMargin;
        } else if (mf.applied) {
            (accruedLo, mintUp) = composeMassCapBounds(
                r.accruedLo, r.accruedHi, r.accGainOvershoot, mf.accLoT, mf.accHiT, mf.accOverT,
                mf.nearLiqExt, r.capPoolMin, r.capPoolMax, b.memberCount, actx.liquidationIncentive,
                true, b.totalBuyerCollateral, b.totalPoolBacking
            );
        } else {
            int256 aHi;
            (accruedLo, aHi) = composeBounds(
                r.accruedLo, r.accruedHi, r.accGainOvershoot, r.capPoolMin, r.capPoolMax, b.memberCount,
                actx.liquidationIncentive, true, b.totalBuyerCollateral, b.totalPoolBacking
            );
            mintUp = aHi;
        }
        // A bracketed mark is intersected with the clamp envelope, then its exact point can sit
        // anywhere in [lo, hi]: charge the full width.
        if (pr.nettedFlags & SwapFormulas.NETTED_ACCRUED == 0) {
            (accruedLo, mintUp) = _withEnvelope(accruedLo, mintUp, r.accruedLo, r.accruedHi, r, b, actx.liquidationIncentive, true);
            accruedSpread = uint256(mintUp - accruedLo);
        }

        // Fair mark -> fair lower (its upper is unconsumed, so the fair tightening carries only the
        // lower leg; nearLiqExt is an accrued-mark quantity — the fair compose charges no liqExt).
        if (pr.nettedFlags & SwapFormulas.NETTED_FAIR != 0) {
            fairLo = pr.fairLower;
            fairSpread = pr.fairMargin;
        } else {
            int256 fHi;
            if (mf.applied) {
                (fairLo, fHi) = composeMassCapBounds(
                    r.fairLo, r.fairHi, r.fairGainOvershoot, mf.fairLoT, r.fairHi, mf.fairOverT,
                    0, r.capPoolMin, r.capPoolMax, b.memberCount, actx.liquidationIncentive, false,
                    b.totalBuyerCollateral, b.totalPoolBacking
                );
            } else {
                (fairLo, fHi) = composeBounds(
                    r.fairLo, r.fairHi, r.fairGainOvershoot, r.capPoolMin, r.capPoolMax, b.memberCount,
                    actx.liquidationIncentive, false, b.totalBuyerCollateral, b.totalPoolBacking
                );
            }
            (fairLo, fHi) = _withEnvelope(fairLo, fHi, r.fairLo, r.fairHi, r, b, actx.liquidationIncentive, false);
            fairSpread = uint256(fHi - fairLo);
        }

        // Buyer-side cap binds when some accrued (rate, fee) evaluation point's gain exceeds that
        // point's own buyer cap — a member's realized gain can exceed a member's posted collateral,
        // i.e. that buyer is liquidatable and liquidating it would seize collateral into the pool.
        // This is the pending-recovery signal the forceDeallocate guard needs, and it is NOT
        // maskable: a solvent co-bucket member widens the box but cannot restore the liquidatable
        // member's collateral, and the coupled fold over-approximates every member's own
        // (gain − cap)⁺ (premise P2′, BucketCapCouplingPremise) — so that member keeps the
        // overshoot positive (the exact composeBounds trigger). Zero whenever the accrued mark
        // netted (its gate requires it).
        buyerCapBinds = r.accGainOvershoot > 0;
    }

    /// @notice The one context-independent early exit — the corner-count backstop (see the
    ///         MAX_CORNERS doc for the full rationale) — returning the unconditional
    ///         aggregate-collateral bracket. The decision depends ONLY on the boxes (not on
    ///         accruedOnly / projectedRate / oracleIndex), so a caller pricing several marks of the
    ///         same bucket (poolBounds) evaluates this once and applies the same bracket to each.
    ///         `internal` (not private) so the test-side reference chain (BucketBoundsRef —
    ///         the standalone bucketPnLBounds oracle the fused path is differentially pinned
    ///         against) composes the same primitive.
    ///         Maturity-straddling boxes need no early exit: the enumeration evaluates the interior
    ///         kink corner (SwapFormulas._entryTimeCorners), so they take the tight path.
    /// @return early true when a fallback bracket applies and the tight corner path is skipped.
    function _boundsFallback(
        Types.Bucket memory bucket,
        Boxes memory bx
    ) internal pure returns (bool early, int256 lower, int256 upper) {
        // Dimension-product count over the Boxes axes (the kink corner is a third point on the
        // entry-time AXIS, not a new dimension — deliberately uncounted; likewise the cap-surplus
        // box, consumed only as its min (Boxes.dLo), a constant fee-coordinate shift at the
        // buyer-cap sites — never an enumerated axis, so it contributes no corners). Cannot fire at
        // MAX_CORNERS == 2^4; kept so a 5th box dimension re-engages the always-sound
        // aggregate-collateral bracket instead of silently doubling the enumeration. The fee axis
        // is the merged (utilFee + riskPremium) sum END-TO-END — storage (Types.Bucket), Boxes and
        // SwapFormulas' enumeration all carry ONE fee coordinate — so no split parameterization
        // exists for a caller to reach around this count.
        // Regression: BucketCornerCap.t.sol.
        uint256 corners = (bx.rLo == bx.rHi ? 1 : 2) * (bx.iLo == bx.iHi ? 1 : 2) * (bx.fLo == bx.fHi ? 1 : 2)
            * (bx.tLo == bx.tHi ? 1 : 2);
        if (corners > MAX_CORNERS) {
            return (
                true,
                -SwapFormulas.safeCast(bucket.totalPoolBacking),
                SwapFormulas.safeCast(bucket.totalBuyerCollateral)
            );
        }
        return (false, int256(0), int256(0));
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Boxes
    // ─────────────────────────────────────────────────────────────────────────

    function decodeBoxes(Types.Bucket memory bucket, Ctx memory ctx) internal pure returns (Boxes memory bx) {
        bx.rLo = int256(bucket.minLpRate);
        bx.rHi = int256(bucket.maxLpRate);
        bx.iLo = uint256(bucket.minEntryIndex);
        bx.iHi = uint256(bucket.maxEntryIndex);
        // ONE merged fee axis (see Types.Bucket): the valuation depends on utilFee and riskPremium
        // only through their SUM — the accrued/remaining fee slices (SwapFormulas.calculateSwapPayment),
        // the fair-mark fee exclusion and the buyer cap (calculateBuyerCollateral) each form
        // (utilFee + riskPremium) before doing anything else with it — so the member SUM range is
        // the exact box at half the corners of a split parameterization (~5.9M gas across the
        // occupancy ceiling, the difference between a withdrawable and an unwithdrawable pool;
        // MaxOccupancyGasBudget). Tracking the sum per member (rather than summing per-axis
        // extremes) also keeps the box tight when members' fee/premium are anticorrelated —
        // equal sums collapse the axis entirely.
        bx.fLo = uint256(bucket.minFeeSum);
        bx.fHi = uint256(bucket.maxFeeSum);
        // Buyer caps were sized off the PAIR-level base rate at entry (SwapCore.buySwap); the
        // box-min cap surplus restores that basis wherever a buyer cap is rebuilt from this
        // market's own rate box. Zero on legacy buckets — reconstruction then degrades to the
        // (sound, looser) local-basis cap.
        bx.dLo = uint256(bucket.minCapSurplus);
        bx.tLo = uint256(bucket.minEntryTime);
        bx.tHi = uint256(bucket.maxEntryTime);
        // Entries cannot postdate the valuation time (production invariant; defensive clamp).
        if (bx.tHi > ctx.currentTime) bx.tHi = ctx.currentTime;
        if (bx.tLo > bx.tHi) bx.tLo = bx.tHi;
    }

    /// @dev |b| range over a signed interval (abs is not monotone across zero — handled exactly).
    function _absRange(int256 lo, int256 hi) private pure returns (uint256 absLo, uint256 absHi) {
        uint256 aLo = lo < 0 ? uint256(-lo) : uint256(lo);
        uint256 aHi = hi < 0 ? uint256(-hi) : uint256(hi);
        absHi = aLo > aHi ? aLo : aHi;
        absLo = (lo <= 0 && hi >= 0) ? 0 : (aLo < aHi ? aLo : aHi);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Overshoots — member PnL beyond the member's own collateral caps
    // ─────────────────────────────────────────────────────────────────────────

    /// @dev All values are totals: "the whole bucket at the worst admissible member profile".
    ///      A member holding fraction w of notional contributes w × (per-notional overshoot),
    ///      and Σ over members ≤ 1 × worst profile — so totals compose soundly.
    ///      gainOvershoot: member PnL above its own buyer-collateral cap (inflates netted vs true
    ///      on the way UP — burn-side risk). lossOvershoot: member loss beyond its own pool
    ///      backing (deflates netted vs true — mint-side risk). liqExt: pool-side liquidation
    ///      transfers FULL backing once accrued loss reaches backing − reward; when a member
    ///      could be past that (netted) trigger, the burn side additionally covers the reward
    ///      slice so a pre-liquidation burn cannot dodge it. Applied on the accrued mark only —
    ///      the basis the liquidation trigger reads.
    function _boxMinCaps(
        Types.Bucket memory bucket,
        Boxes memory bx,
        Ctx memory ctx
    ) internal pure returns (uint256 capBuyerMin, uint256 capPoolMin, uint256 capPoolMax) {
        // The lpRate box IS the base-rate box (fees are carried as separate boxes — see
        // Utils.lpRateOf) — read the member base range straight off it.
        (int256 bLo, int256 bHi) = (bx.rLo, bx.rHi);
        (uint256 bAbsLo, uint256 bAbsHi) = _absRange(bLo, bHi);
        uint256 n = bucket.lpNotional;

        // Smallest |base rate| ⇒ smallest admissible caps, so every real member's own cap is ≥ these
        // (the buyer cap adds the box-min cap surplus — every member's posted cap carries at least
        // that pair-level basis; pool caps stay surplus-free, LP backing is own-rate-sized).
        // capPoolMin feeds composeBounds' loss side; capBuyerMin feeds only the box-min
        // netting gates and the cap-identity differentials — the bracket's buyer side consumes the
        // rate/fee-coupled overshoot (SwapFormulas._foldOvershoot). capPoolMax uses the
        // largest |base rate| for the liquidation-slice term; computed unconditionally (a single
        // extra mulDiv on the burn path) so the whole netting algebra is one pure, provable unit.
        capBuyerMin = SwapFormulas.calculateBuyerCollateral(
            n, SwapFormulas.safeCast(bAbsLo), bx.fLo + bx.dLo, 0, ctx.swapTerm, ctx.leverageMultiplier
        );
        capPoolMin = SwapFormulas.calculateLPCollateral(
            n, SwapFormulas.safeCast(bAbsLo), ctx.swapTerm, ctx.leverageMultiplier
        );
        capPoolMax = SwapFormulas.calculateLPCollateral(
            n, SwapFormulas.safeCast(bAbsHi), ctx.swapTerm, ctx.leverageMultiplier
        );
    }

    /// @notice The cap-after-netting algebra, isolated as a PURE, divisor-free function: given the
    ///         uncapped-sum bracket [pnlLo, pnlHi], the precomputed coupled gain overshoot, and the
    ///         box-minimum pool caps, produce the conservative [lower, upper]. Containing NO mulDiv
    ///         with a symbolic divisor (only the two reward terms, dividing by the constant WAD),
    ///         this is decidable under symbolic execution — BucketBoundsHalmos proves
    ///         Σ clamp(vᵢ, −backingᵢ, colᵢ) ∈ [lower, upper] for genuinely heterogeneous members,
    ///         under the corner/overshoot premises that the differential fuzz + premise carriers
    ///         (BucketCornerPremise, BucketCapCouplingPremise) carry.
    /// @dev gainOvershoot: an upper bound on Σ member PnL above the member's OWN buyer-collateral
    ///      cap (inflates netted vs true on the way UP — burn-side risk), computed rate/fee-coupled
    ///      in SwapFormulas._foldOvershoot and passed in per mark. lossOvershoot: member loss beyond
    ///      its own pool backing (deflates netted — mint-side risk). liqExt: once accrued loss
    ///      reaches backing − reward, pool-side liquidation transfers FULL backing; the burn side
    ///      additionally covers the reward slice so a pre-liquidation burn cannot dodge it (accrued
    ///      mark only — the basis the liquidation trigger reads; the box-min trigger can lag a
    ///      member's own by a few atoms, see VirtualShareLib.poolBurnPrice). The reward is sized at
    ///      capPoolMax (the whole notional at the box-max |rate|), not the members' own backing, so a
    ///      wide box can over-withhold by up to (capPoolMax − totalPoolBacking) × incentive, within
    ///      the −totalPoolBacking floor; material only on dispersed open-band buckets
    ///      (SCOPE_ASSUMPTIONS.md). Caps are per-notional-independent, so box-min totals and the
    ///      coupled overshoot compose.
    function composeBounds(
        int256 pnlLo,
        int256 pnlHi,
        uint256 gainOvershoot,
        uint256 capPoolMin,
        uint256 capPoolMax,
        uint256 memberCount,
        uint256 liquidationIncentive,
        bool accruedOnly,
        uint256 totalBuyerCollateral,
        uint256 totalPoolBacking
    ) internal pure returns (int256 lower, int256 upper) {
        uint256 lossOvershoot;
        uint256 liqExt;

        uint256 lossHi = pnlLo < 0 ? uint256(-pnlLo) : 0;
        if (lossHi > capPoolMin) lossOvershoot = lossHi - capPoolMin;

        if (accruedOnly && lossHi > 0) {
            uint256 rewardAtMin = Math.mulDiv(capPoolMin, liquidationIncentive, WAD);
            if (lossHi >= capPoolMin - rewardAtMin) {
                liqExt = Math.mulDiv(capPoolMax, liquidationIncentive, WAD);
            }
        }

        // Per-member rounding-drift margin (aggregate-vs-per-swap mulDiv floors). Zero for a
        // single-member bucket — no aggregation, so getLpValue/getPoolBurnPrice stay exact for the
        // common single-swap pool.
        int256 dust = memberCount > 1 ? int256(memberCount * DUST_PER_MEMBER) : int256(0);

        lower = pnlLo - SwapFormulas.safeCast(gainOvershoot) - int256(liqExt) - dust;
        upper = pnlHi + int256(lossOvershoot) + dust;

        // Aggregate collateral intersection: the realizable sum is hard-bounded by what the two
        // sides posted, no matter how wide the boxes are (closes the open-ended rate bands).
        int256 floorV = -SwapFormulas.safeCast(totalPoolBacking);
        int256 capV = SwapFormulas.safeCast(totalBuyerCollateral);
        if (lower < floorV) lower = floorV;
        if (upper > capV) upper = capV;
        // Boxes can be stale-wide; never let the intersection invert the interval.
        if (lower > upper) lower = upper;
    }

    /// @notice Per-member clamp envelope of Σ clamp(vᵢ, −backingᵢ, colᵢ). Each member's clamped value
    ///         lies in [min(vᵢ, colᵢ), max(vᵢ, −backingᵢ)], and the box-minimum caps are at most every
    ///         member's own per-notional caps, so the sum lies in
    ///         [min(pnlLo, capBuyerMin), max(pnlHi, −capPoolMin)], widened by the same liquidation
    ///         slice and dust composeBounds charges and intersected with the posted collateral.
    ///         composeBounds subtracts the overshoot at the box's high-rate corner from the value at
    ///         its low-rate corner, a pairing no member can hold at once; on a wide rate box (the open
    ///         bands) that drives its lower bound to the backing floor. Callers keep the tighter of
    ///         the two brackets.
    function clampEnvelope(
        int256 pnlLo,
        int256 pnlHi,
        uint256 capBuyerMin,
        uint256 capPoolMin,
        uint256 capPoolMax,
        uint256 memberCount,
        uint256 liquidationIncentive,
        bool accruedOnly,
        uint256 totalBuyerCollateral,
        uint256 totalPoolBacking
    ) internal pure returns (int256 lower, int256 upper) {
        int256 dust = memberCount > 1 ? int256(memberCount * DUST_PER_MEMBER) : int256(0);
        int256 capB = SwapFormulas.safeCast(capBuyerMin);
        lower = (pnlLo < capB ? pnlLo : capB) - dust;
        if (accruedOnly && pnlLo < 0) {
            uint256 rewardAtMin = Math.mulDiv(capPoolMin, liquidationIncentive, WAD);
            if (uint256(-pnlLo) >= capPoolMin - rewardAtMin) {
                lower -= int256(Math.mulDiv(capPoolMax, liquidationIncentive, WAD));
            }
        }
        int256 negPool = -SwapFormulas.safeCast(capPoolMin);
        upper = (pnlHi > negPool ? pnlHi : negPool) + dust;

        int256 floorV = -SwapFormulas.safeCast(totalPoolBacking);
        int256 capV = SwapFormulas.safeCast(totalBuyerCollateral);
        if (lower < floorV) lower = floorV;
        if (upper > capV) upper = capV;
    }

    /// @dev Intersects a composed bracket with the clamp envelope of the same mark's range.
    function _withEnvelope(
        int256 lo,
        int256 hi,
        int256 pnlLo,
        int256 pnlHi,
        SwapFormulas.DualResult memory r,
        Types.Bucket memory b,
        uint256 liquidationIncentive,
        bool accruedOnly
    ) private pure returns (int256, int256) {
        (int256 eLo, int256 eHi) = clampEnvelope(
            pnlLo, pnlHi, r.capBuyerMin, r.capPoolMin, r.capPoolMax, b.memberCount, liquidationIncentive,
            accruedOnly, b.totalBuyerCollateral, b.totalPoolBacking
        );
        if (eLo > lo) lo = eLo;
        if (eHi < hi) hi = eHi;
        if (lo > hi) lo = hi;
        return (lo, hi);
    }

    /// @dev Mass-cap compose: combines the full-box and Chebyshev-tightened bracket inputs through
    ///      the UNCHANGED composeBounds algebra with mixed arguments — composeBounds itself is not
    ///      edited, so its symbolic proofs stand. Both compositions bound the same clamped sum, so
    ///      max of lowers / min of uppers is sound. The asymmetries are deliberate:
    ///        - the mint upper takes (pnlLoFull, hiT): lossOvershoot must come from the FULL-box
    ///          loss floor — a near member's per-notional loss can sit at the full-box extreme, so
    ///          feeding the tightened lower would understate the clamp inflation (mint-side risk);
    ///        - the tightened lower subtracts nearLiqExt (SwapFormulas.massCapNearLiqExt): when
    ///          only the FULL-box loss reaches the liquidation trigger, the near slice may hold a
    ///          member past it whose reward slice the tightened compose would drop. Re-floored at
    ///          −totalPoolBacking (the physical bound survives any correction).
    ///      Divisor-free like composeBounds (every mulDiv precomputed upstream) — the symbolic
    ///      target for the mass-cap containment property.
    function composeMassCapBounds(
        int256 pnlLoFull,
        int256 pnlHiFull,
        uint256 overFull,
        int256 loT,
        int256 hiT,
        uint256 overT,
        uint256 nearLiqExt,
        uint256 capPoolMin,
        uint256 capPoolMax,
        uint256 memberCount,
        uint256 liquidationIncentive,
        bool accruedOnly,
        uint256 totalBuyerCollateral,
        uint256 totalPoolBacking
    ) internal pure returns (int256 lower, int256 upper) {
        (int256 l1, int256 u1) = composeBounds(
            pnlLoFull, pnlHiFull, overFull, capPoolMin, capPoolMax, memberCount, liquidationIncentive,
            accruedOnly, totalBuyerCollateral, totalPoolBacking
        );
        (int256 l2,) = composeBounds(
            loT, hiT, overT, capPoolMin, capPoolMax, memberCount, liquidationIncentive, accruedOnly,
            totalBuyerCollateral, totalPoolBacking
        );
        if (nearLiqExt != 0) {
            l2 -= SwapFormulas.safeCast(nearLiqExt);
            int256 floorV = -SwapFormulas.safeCast(totalPoolBacking);
            if (l2 < floorV) l2 = floorV;
        }
        (, int256 u3) = composeBounds(
            pnlLoFull, hiT, overFull, capPoolMin, capPoolMax, memberCount, liquidationIncentive, accruedOnly,
            totalBuyerCollateral, totalPoolBacking
        );
        lower = l1 > l2 ? l1 : l2;
        upper = u1 < u3 ? u1 : u3;
        if (lower > upper) lower = upper;
    }

    // Certified box tightening (certifiedMomentsOnAdd / certifiedBoxTighten) lives in
    // PoolInternalsLib: Utils must delegatecall it, and this library links Utils (occupiedBucketIds
    // etc.), so hosting it here would form a Utils ↔ BucketBoundsLib deploy-link cycle that
    // hardhat-deploy's sequential address resolution cannot satisfy. PoolInternalsLib is the leaf
    // library Utils already links.
}
