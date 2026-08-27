// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Types } from "../interfaces/Types.sol";
import { SwapFormulas } from "./SwapFormulas.sol";
import { Errors } from "./Errors.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/// @title PoolInternalsLib
/// @notice Leaf-level pool internals kept out of Utils for EIP-170 headroom: the early-exit /
///         buyer-liquidation NAV-crystallization vesting (a forced settlement's value beyond the
///         swap's conservative marginal mark — the LOWER of its accrued-only and fair marks, the
///         same min the burn price transacts on — is diverted into the market's VestingReserve and
///         streamed back over the canceled remaining term. This keeps the transactable share-price
///         bases continuous across the exit: the burn basis exactly, and the accrued-basis mint
///         price can only dip, never step up — so a share minted an instant before the exit has
///         nothing to skim. The informational fair midpoint (getPoolSharePrice) may dip and drip
///         back when the withheld value exceeds the fair jump — see Types.VestingReserve).
/// @dev LEAF library: depends only on SwapFormulas (+ Math). It never calls back into Utils, so
///      Utils can call into it without forming a linking cycle (Utils → PoolInternalsLib →
///      SwapFormulas is one-directional). The Utils-derived input the marginal mark needs — the
///      swap's sub-bucket id — is computed by the caller and passed in via EarlyExitVestCtx rather
///      than recomputed here.
///      Events are declared locally (mirroring SwapEvents) so the library can emit them under
///      SwapCore's address through DELEGATECALL, matching how Utils emits its events.
library PoolInternalsLib {
    event EarlyExitValueVested(bytes32 indexed marketId, bytes32 indexed swapId, uint256 amount, uint64 dripEnd);
    event LiquidationValueVested(bytes32 indexed marketId, bytes32 indexed swapId, uint256 amount, uint64 dripEnd);
    event SettlementVestingClipped(
        bytes32 indexed marketId, bytes32 indexed swapId, uint256 clipped, uint256 booked, bool isLiquidation
    );


    /// @dev Bundles the forced-settlement-local values for vestSettlementJump (early exit and
    ///      liquidation) so the call stays within the stack limit. `realizedNavChange` = the signed
    ///      change to pool NAV; the original collateral values are the PRE-settlement amounts (the
    ///      caller zeroes them before the vesting step) and rebuild the pre-removal bucket's P&L caps
    ///      when reconstructing the "with swap" mark. `bucketId` is passed in (the caller derives it
    ///      via Utils) to keep this a leaf library with no Utils dependency.
    struct EarlyExitVestCtx {
        int256 projectedRate;
        uint256 effectiveIndex;
        int256 realizedNavChange;
        uint256 originalBuyerCollateral;
        uint256 originalPoolBacking;
        uint256 bucketId;
        // Utils.compoundedAccrualBasis(convention, rateType), passed in (like bucketId) to keep
        // this a leaf library. Applied to the accrued marginal mark only, so it prices on the same
        // basis as the mint/burn bounds (BucketBoundsLib.poolBounds); the fair mark is always
        // straight-line.
        bool compoundAccrued;
        // False only on the liquidation path when the base-rate quote was unavailable and
        // `projectedRate` is a stale entry-rate placeholder. Marking off that placeholder is not a
        // conservative bound, so vestSettlementJump fails closed on gain recognition instead.
        bool baseQuoteLive;
    }

    /// @notice Outstanding still-withheld early-exit vesting as of now, decaying linearly from
    ///         `amount` at `dripStart` to zero at `dripEnd`. Pure function of block.timestamp — no
    ///         state changes, nothing to poke. NAV / capacity / withdrawal reads subtract this.
    /// @dev `public` so VirtualShareLib and SwapCore reach it through one library stub (delegatecall)
    ///      rather than inlining the body — EIP-170 headroom.
    function vestingOutstanding(Types.VestingReserve storage v) public view returns (uint256) {
        uint256 amount = v.amount;
        if (amount == 0) return 0;
        uint256 nowTs = block.timestamp;
        uint256 end = v.dripEnd;
        if (nowTs >= end) return 0; // fully dripped in
        uint256 start = v.dripStart;
        if (nowTs <= start) return amount;
        // Linear decay: amount * (end - now) / (end - start), rounded UP (result <= amount since the
        // fraction < 1, so never withholding more than was booked). Ceil keeps >= 1 atom withheld
        // until dripEnd, making `outstanding > 0` exactly `amount > 0 && now < dripEnd` — the cheap
        // condition SwapCore's E419 last-LP guard checks without a delegatecall.
        return Math.mulDiv(amount, end - nowTs, end - start, Math.Rounding.Ceil);
    }

    /// @notice Diverts a forced settlement's NAV jump — realized value beyond the swap's
    ///         conservative marginal mark, min(accrued-only, fair) — into the vesting reserve.
    ///         Shared by the early-exit and buyer-side-liquidation paths; the only difference is
    ///         which event fires.
    /// @dev The min is the burn-price basis (BucketBoundsLib.poolBurnPrice takes the lower of the
    ///      fair/accrued bounds), so the withheld amount is the rise above the most conservative
    ///      transactable mark. Sizing against fair alone under-withholds whenever the projected
    ///      remaining leg favors the pool (fair > accrued): that leg is priced into fair but NOT
    ///      into the accrued-basis mint price, so its crystallization would step the mint basis up
    ///      and let a share minted an instant earlier skim it after the profit-vest window. When
    ///      accrued >= fair the min degrades to the original fair sizing.
    /// @param isLiquidation Selects LiquidationValueVested (true) vs EarlyExitValueVested (false).
    function vestSettlementJump(
        Types.VestingReserve storage vesting,
        Types.Market storage market,
        Types.SwapPosition storage swap,
        Types.Pool storage pool,
        mapping(uint256 => Types.Bucket) storage buckets,
        Types.RateConvention convention,
        bytes32 swapId,
        EarlyExitVestCtx memory ctx,
        bool isLiquidation
    ) public {
        // jump = realizedNavChange - the swap's marginal contribution to the pre-exit transactable NAV,
        // on the conservative min(accrued, fair) basis (see @dev). Two guards decide whether that
        // contribution is measured exactly or replaced by a conservative floor:
        //
        // (1) Bucket homogeneity. _swapMarginalMtmPnL prices the bucket as if every member were live at
        //     ctx.projectedRate/effectiveIndex — true for the departing swap (a forced exit is pre-maturity)
        //     but NOT for a co-member that has matured and is still unsettled (a wide bucketInterval, or a
        //     recycled slot). Such a bystander is mispriced, and the nonlinear netted mark (collateral caps,
        //     index means) does not cancel it in the with/without delta, so the exact jump can under- or
        //     over-book. E415 keeps LP mint/burn out of this state; the forced-exit paths do not. Precondition
        //     to trust the exact mark: no survivor may have matured. buckets[ctx.bucketId] is the post-removal
        //     survivor bucket, and minEntryTime is a provable LOWER bound on every survivor's entry time
        //     (widen-only min, or the certifiedBoxTighten Samuelson lo), so `minEntryTime + swapTerm <= now`
        //     fires whenever one may have — fail-closed, never a false negative. Empty bucket => sole member
        //     => no bystander (minEntryTime is zeroed there, hence the lpNotional guard).
        //
        // (2) Live base quote. Off a possibly-mixed bucket OR a non-live base quote (a stale entry-rate
        //     placeholder), book jump = realizedNavChange + originalPoolBacking. The floor covers every
        //     TRANSACTABLE release of this swap: the bracket route caps its loss-side contribution at
        //     originalPoolBacking per member, and the netting gate admits a mark only when no per-swap
        //     cap can bind — there the netted point is the true per-swap sum, so the marginal is this
        //     swap's own cap-slack value >= -originalPoolBacking. It is NOT an upper bound on the raw
        //     netted marginal: with the with-mark pinned at the bucket-LEVEL loss clamp and survivors
        //     net positive, the exact branch measures a jump larger by up to the survivors' caps —
        //     excess living only on marks the netting gate keeps out of transactable prices
        //     (VestConservativeFloorCapPinned.t.sol pins both directions). It over-reserves in the
        //     common case — _bookVesting clamps the excess to free collateral and it drips back over the
        //     canceled term. A pool-side liquidation is a NAV decrease (realizedNavChange <= 0, backing
        //     released not seized), so this no-ops. Booking realizedNavChange alone is NOT enough: when the
        //     swap marks the pool DOWN the conservative mark is < 0 and the true jump exceeds seized collateral.
        Types.Bucket storage survivorBucket = buckets[ctx.bucketId];
        bool mayContainMatured = survivorBucket.lpNotional > 0
            && uint256(survivorBucket.minEntryTime) + market.swapTerm <= block.timestamp;
        int256 jump;
        if (ctx.baseQuoteLive && !mayContainMatured) {
            (int256 accruedPnL, int256 fairPnL) = _swapMarginalMtmPnL(market, swap, buckets, convention, ctx);
            int256 conservativePnL = accruedPnL < fairPnL ? accruedPnL : fairPnL;
            jump = ctx.realizedNavChange - conservativePnL;
        } else {
            jump = ctx.realizedNavChange + SwapFormulas.safeCast(ctx.originalPoolBacking);
        }
        if (jump <= 0) return;
        // remainingTerm == the canceled portion of the term (forced exit ⇒ elapsed < swapTerm).
        uint256 remainingTerm = market.swapTerm - (block.timestamp - swap.entryTimestamp);
        uint256 booked = _bookVesting(vesting, pool, uint256(jump), remainingTerm);
        if (booked > 0) {
            if (isLiquidation) emit LiquidationValueVested(swap.marketId, swapId, booked, vesting.dripEnd);
            else emit EarlyExitValueVested(swap.marketId, swapId, booked, vesting.dripEnd);
        }
        // Underwater pool (totalCollateral < live): the clamp withheld less than the jump; the rest
        // stayed in NAV. Also the only event when booked==0.
        uint256 clipped = uint256(jump) - booked;
        if (clipped > 0) emit SettlementVestingClipped(swap.marketId, swapId, clipped, booked, isLiquidation);
    }

    /// @notice Records `amount` of an early-exit crystallization into the vesting reserve, held out
    ///         of NAV and decaying back in over the swap's canceled remaining term. No tokens move:
    ///         the value stays in pool.totalCollateral, and vestingOutstanding subtracts it from
    ///         every NAV/capacity read until it fully drips. Blends with any live reserve — the
    ///         combined outstanding re-bases to now and drips over the later of the two horizons
    ///         (holds longer, never shorter).
    /// @dev Withholds the FULL jump, capped only at the physically-present, not-already-withheld
    ///      collateral (totalCollateral − live) — a solvency net so the reserve can never withhold
    ///      value the pool does not hold, not a throttle.
    /// @return booked The amount actually recorded (clamped below `amount` only in a near-wiped pool).
    function _bookVesting(
        Types.VestingReserve storage v,
        Types.Pool storage pool,
        uint256 amount,
        uint256 remainingTerm
    ) internal returns (uint256 booked) {
        if (amount == 0 || remainingTerm == 0) return 0;
        uint256 live = vestingOutstanding(v);
        uint256 free = pool.totalCollateral > live ? pool.totalCollateral - live : 0;
        booked = amount > free ? free : amount;
        if (booked == 0) return 0;
        uint256 nowTs = block.timestamp;
        uint64 newEnd = uint64(nowTs + remainingTerm);
        if (live > 0 && v.dripEnd > newEnd) newEnd = v.dripEnd;
        // Solvency floor: booked ≤ free = totalCollateral − live, so v.amount ≤ totalCollateral ALWAYS
        // (⇒ vestingOutstanding ≤ totalCollateral). Do not remove the clamp above: an unbacked reserve
        // withholds value the pool doesn't hold, under-valuing every NAV/capacity read that excludes it
        // (VestingClamp.t.sol pins this).
        v.amount = live + booked;
        v.dripStart = uint64(nowTs);
        v.dripEnd = newEnd;
    }

    /// @notice This swap's TRUE marginal contribution to the pool's mark-to-market NAV on BOTH
    ///         bases — exactly the amounts the accrued-basis (mint/burn bounds) and fair-basis
    ///         (getPoolSharePrice) marks release when the swap leaves its bucket:
    ///         mark(bucket WITH the swap) − mark(bucket WITHOUT it), both run through the same
    ///         aggregated netted valuation the share-price paths use. Measuring the difference
    ///         through the aggregate closes (by construction) the residual share-price jump a
    ///         standalone single-swap mark would leave when a bucket holds heterogeneous-rate
    ///         swaps near a collateral cap.
    /// @dev settleSwap has already removed the swap from the live bucket, so the live bucket IS the
    ///      "without" state; "with" is reconstructed in memory by re-adding the swap's weighted terms
    ///      (inverse of removeSwapFromBucket, using ctx's PRE-settlement collateral for the caps). The
    ///      bucket is loaded twice so the two marks use independent memory copies (memory-to-memory
    ///      assignment would alias). Both marks use ctx.projectedRate/effectiveIndex, so any
    ///      per-bucket-tenor approximation cancels in the delta. ctx.bucketId is the swap's sub-bucket
    ///      (computed by the caller via Utils.getBucketId).
    /// @return accruedPnL The marginal delta of the accrued-only netted mark (mint/burn basis).
    /// @return fairPnL The marginal delta of the fair netted mark (getPoolSharePrice basis).
    function _swapMarginalMtmPnL(
        Types.Market storage market,
        Types.SwapPosition storage swap,
        mapping(uint256 => Types.Bucket) storage buckets,
        Types.RateConvention convention,
        EarlyExitVestCtx memory ctx
    ) internal view returns (int256 accruedPnL, int256 fairPnL) {
        Types.Bucket memory without = buckets[ctx.bucketId]; // swap already removed by settleSwap
        Types.Bucket memory with_ = buckets[ctx.bucketId]; // independent copy; re-add this swap's terms below

        uint256 notional = swap.notionalAmount;
        int256 lpRate = swap.baseRate; // the banding/moment key — see Utils.lpRateOf
        with_.lpNotional += notional;
        with_.weightedLpRate += lpRate * SwapFormulas.safeCast(notional);
        with_.weightedEntryTime += swap.entryTimestamp * notional;
        with_.weightedInverseIndex += Math.mulDiv(notional, SwapFormulas.INITIAL_INDEX, swap.entryFloatingIndex);
        // Arithmetic index moment — unconditional (mirror of Utils.addSwapToBucket).
        with_.weightedEntryIndex += notional * swap.entryFloatingIndex;
        if (convention == Types.RateConvention.SpotCompoundRate) {
            with_.weightedLnIndex += SwapFormulas.lnIndexMoment(notional, swap.entryFloatingIndex);
        }
        with_.weightedUtilFee += swap.utilFee * notional;
        with_.weightedRiskPremium += swap.riskPremium * notional;
        with_.weightedFeeTime += (swap.utilFee + swap.riskPremium) * notional * swap.entryTimestamp;
        // (baseRate, entryTime) second moments — the accrued mark's covariance corrections read them
        // (weightedRateTime in the straight-line cross term, all three under the compound basis).
        // Mirror of Utils.addSwapToBucket; without these the two legs' corrections desync and the
        // accrued delta picks up a spurious term. The certified-tightening moments (the skip set
        // Utils.copyBucketHot documents) stay unreconstructed — the netted marks never read them,
        // and certifiedBoxTighten is never invoked on a virtual bucket.
        uint256 absRate = SwapFormulas.abs(swap.baseRate);
        with_.weightedRateSq += Math.mulDiv(notional, absRate * absRate, WAD);
        with_.weightedRateTime += swap.baseRate * SwapFormulas.safeCast(notional * swap.entryTimestamp);
        with_.weightedTimeSq += notional * (swap.entryTimestamp * swap.entryTimestamp);
        // memberCount gates those corrections (> 1): restore it too, or a 2-member bucket's with_
        // leg skips the correction the live pre-exit accrued mark applied.
        with_.memberCount += 1;
        // Restore the pre-settlement collateral so the caps match the live bucket at deposit time.
        with_.totalBuyerCollateral += ctx.originalBuyerCollateral;
        with_.totalPoolBacking += ctx.originalPoolBacking;

        (int256 accWith, int256 fairWith) = _markActiveBucket(with_, market, convention, ctx);
        (int256 accWithout, int256 fairWithout) = _markActiveBucket(without, market, convention, ctx);
        return (accWith - accWithout, fairWith - fairWithout);
    }

    /// @dev Marks a bucket as an active (unexpired) bucket at ctx.projectedRate/effectiveIndex on
    ///      both bases from one shared prelude — one call site so both legs of the marginal delta
    ///      go through the same code. calculateBucketNettedDual is internal — its dispatch compiles
    ///      in and both marks share one prelude per bucket (its leg assembly still delegatecalls
    ///      SwapFormulas' public payment helpers, exactly as the old single-mark call did
    ///      internally). The accrued tail uses ctx.compoundAccrued so it prices on the same basis
    ///      as the mint/burn bounds; the fair tail is always straight-line and must match
    ///      getPoolSharePrice's mark, or the withheld jump desyncs from what the fair share price
    ///      releases (a compounded fair basis over-sizes the vest by the compounding term on
    ///      Cumulative BUY_FIXED).
    function _markActiveBucket(
        Types.Bucket memory b,
        Types.Market storage market,
        Types.RateConvention convention,
        EarlyExitVestCtx memory ctx
    ) internal view returns (int256 accrued, int256 fair) {
        return SwapFormulas.calculateBucketNettedDual(
            b,
            market.swapTerm,
            market.rateType,
            ctx.projectedRate,
            ctx.effectiveIndex,
            0, // expiryRateDuration 0 = active bucket (swap is live at early exit / liquidation)
            convention,
            ctx.compoundAccrued,
            block.timestamp
        );
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Certified box tightening (post-removal ghost-corner repair)
    //  Hosted here rather than in BucketBoundsLib: Utils delegatecalls these, and
    //  BucketBoundsLib links Utils — a Utils <-> BucketBoundsLib cycle would be
    //  unsatisfiable for hardhat-deploy's sequential linking. This library is a LEAF
    //  (never calls back into Utils), so the edge stays one-directional.
    // ─────────────────────────────────────────────────────────────────────────

    uint256 private constant WAD = 1e18;

    /// @notice The member's cap-surplus coordinate (see Types.Bucket): the LARGEST fee-like delta d
    ///         with calculateBuyerCollateral(notional, lpRate, feeSum + d, 0, term, leverage) <=
    ///         buyerCollateral, recovered by exactly inverting that formula's two ceil steps
    ///         (ceil(x/q) <= c ⟺ x <= c·q, applied to each mulDiv). A pure function of STORED
    ///         position fields, so the add and remove paths derive bit-identical values and the
    ///         axis moments stay in exact lockstep. Never overstates a member's cap by
    ///         construction; understates the true paired-quote bump by at most the double-ceil
    ///         quantization slack (~leverage·YEAR/(notional·term) WAD-rate — sub-dust at any real
    ///         notional, and an understatement only degrades toward the pre-surplus behavior).
    /// @dev    PRECONDITION: every argument is frozen from the bucket add until the removal path
    ///         captures it (collateralBalance included — settlement/liquidation mutate it only
    ///         AFTER capturing originalBuyerCollateral). A feature that mutates one mid-life
    ///         (collateral top-up, partial payment) must remove the member at the old values and
    ///         re-add at the new — an in-place mutation desyncs the axis moments in the
    ///         anti-conservative direction: certification can then place minCapSurplus above a
    ///         live member's surplus, overstating every reconstructed buyer cap.
    ///         The zero guards keep the removal path revert-free (notional and term are divisors);
    ///         production market/swap validation bars all three zeros.
    function capSurplusOf(
        uint256 buyerCollateral,
        uint256 notional,
        int256 lpRate,
        uint256 feeSum,
        uint256 term,
        uint256 leverage
    ) internal pure returns (uint256) {
        if (notional == 0 || term == 0 || leverage == 0) return 0;
        // Largest rateTimeFraction with ceil(notional·RTF/leverage) <= buyerCollateral.
        uint256 rtfMax = Math.mulDiv(buyerCollateral, leverage, notional);
        // Largest rate sum s with ceil(s·term/YEAR) <= rtfMax.
        uint256 sMax = Math.mulDiv(rtfMax, SwapFormulas.SECONDS_IN_YEAR, term);
        uint256 base = SwapFormulas.effectiveRate(lpRate) + feeSum;
        return sMax > base ? sMax - base : 0;
    }

    /// @notice Maintains the certified-tightening moments on a bucket ADD (second moments of
    ///         lpRate/entryIndex/feeSum, the notional square sum, and the running min member
    ///         notional), plus the cap-surplus axis (box AND moments — the surplus is derived
    ///         here via capSurplusOf, so the whole axis lives beside its derivation). Housed here
    ///         (not inlined in Utils.addSwapToBucket) purely for EIP-170 headroom; checked adds
    ///         revert the buy on overflow, exactly like the box casts. `opening` seeds
    ///         minMemberNotional and the surplus box on (re)open. `feeSum` is the member's merged
    ///         (utilFee + riskPremium) — the ONE fee coordinate the boxes carry.
    ///         `buyerCollateral` is the position's collateralBalance (bounty-excluded).
    function certifiedMomentsOnAdd(
        Types.Bucket storage bucket,
        int256 lpRate,
        uint256 notional,
        uint256 entryIndex,
        uint256 feeSum,
        bool opening,
        uint256 buyerCollateral,
        uint256 term,
        uint256 leverage
    ) public {
        uint256 absLpRate = SwapFormulas.abs(lpRate);
        bucket.weightedLpRateSq += Math.mulDiv(notional, absLpRate * absLpRate, WAD);
        // 512-bit product BEFORE the ÷INITIAL floor: per-term loss < 1, which is what
        // _certHalf's +memberCount pad covers. (notional·entryIndex is the same checked
        // product addSwapToBucket already folds into weightedEntryIndex.)
        bucket.weightedIndexSq +=
            Math.mulDiv(notional * entryIndex, entryIndex, SwapFormulas.INITIAL_INDEX);
        // Unscaled square (exact removal subtraction): its checked product is the tightest
        // per-member notional cap, 2^128 — ~3.4e20 whole tokens at 18 decimals, far beyond any
        // reachable buy.
        bucket.sumNotionalSq += notional * notional;
        bucket.weightedFeeSq += Math.mulDiv(notional, feeSum * feeSum, WAD);
        if (opening || notional < bucket.minMemberNotional) bucket.minMemberNotional = notional;

        // Cap-surplus axis: box (point-reset on (re)open, widen otherwise — the same discipline
        // as addSwapToBucket's inline boxes) and moments. The uint128 cast is checked BEFORE the
        // squares, so the squared products below cannot overflow.
        uint256 surplus = capSurplusOf(buyerCollateral, notional, lpRate, feeSum, term, leverage);
        uint128 surplus128 = SafeCast.toUint128(surplus);
        if (opening) {
            bucket.minCapSurplus = surplus128;
            bucket.maxCapSurplus = surplus128;
        } else {
            if (surplus128 < bucket.minCapSurplus) bucket.minCapSurplus = surplus128;
            if (surplus128 > bucket.maxCapSurplus) bucket.maxCapSurplus = surplus128;
        }
        bucket.weightedCapSurplus += surplus * notional;
        bucket.weightedCapSurplusSq += Math.mulDiv(notional, surplus * surplus, WAD);
    }

    /// @notice Re-certifies a bucket's value boxes from the SURVIVORS' moments after a member is
    ///         removed, replacing the widen-only stale box with the tightest range the aggregates
    ///         provably contain. Called by Utils.removeSwapFromBucket whenever a swap settles /
    ///         early-exits / liquidates out of a bucket that still has members.
    ///
    /// @dev WHY. Value boxes are widen-only: a departed member leaves its corner behind, so the
    ///      survivors are priced against a ghost extreme (a liquidated member IS the cap-binding
    ///      corner, so this is the norm in the liquidation flow — the DbgStaleBox probes measured
    ///      31–75bp of survivor exit tax at 2.5–4× leverage). The maintained second moments let us
    ///      recover a CONTAINING box without enumerating members.
    ///
    ///      SOUNDNESS. For notional-weighted members (weights pᵢ = nᵢ/N, Σpᵢ = 1) with weighted
    ///      mean μ and weighted variance σ², every member satisfies the weighted Samuelson bound
    ///          |xᵢ − μ| ≤ σ·√((1 − pᵢ)/pᵢ)  ≤  σ·√((N − nₘᵢₙ)/nₘᵢₙ)
    ///      (the bound widens as the weight shrinks, so the min member weight gives the envelope for
    ///      ALL members). The certified interval [μ − half, μ + half] therefore contains every
    ///      survivor. We then INTERSECT with the incoming (stale) box: an intersection of two
    ///      supersets of the survivor set is still a superset, so containment — the one invariant
    ///      the whole bounds stack rests on — is preserved even if the certified half is somehow
    ///      mis-sized. Every rounding step is OUTWARD (variance up via a memberCount pad + ceil
    ///      scale-back, μ² down via floored μ, √ and ratio up via ceil), so `half` is an upper
    ///      bound on the true half-width; a too-wide box only forgoes tightening, never breaks
    ///      containment. The certified interval can never invert the box in-sync: μ is a weighted
    ///      mean of member values that all lie inside the stale box, so max(staleLo, lo) ≤ μ ≤
    ///      min(staleHi, hi). Narrowing casts are range-guarded with SKIP semantics (see below) so
    ///      even a desynced bound degrades to "no tightening", never truncation or a revert.
    ///
    ///      SCALE. `half = ceilSqrt(varScaled)·ceilSqrt(ratio)` keeps both factors ≤ ~2^100 for any
    ///      reachable inputs, so the product never overflows and the function never reverts on the
    ///      removal path (a revert here would brick settlement/liquidation). Certifies lpRate,
    ///      entryIndex, entryTime, the merged fee sum, and the cap surplus — every box dimension
    ///      the danger gate and the bracket corners read (the fee axis is unbanded — see
    ///      Types.Bucket — so it is the axis a departed extreme reaches without any rate
    ///      dispersion at all).
    ///
    ///      Verified: BucketCertifiedTighten.t.sol (differential containment fuzz over random
    ///      open/remove/liquidate sequences incl. whale+minnow weightings) + the end-to-end tax
    ///      regression that reproduces the DbgStaleBox scenarios through the live pricing path.
    function certifiedBoxTighten(
        Types.Bucket storage bucket,
        int256 removedLpRate,
        uint256 removedNotional,
        uint256 removedIndex,
        uint256 removedFeeSum,
        uint256 removedBuyerCollateral,
        uint256 term,
        uint256 leverage
    ) public {
        // Subtract the removed swap's second moments first (mirror of certifiedMomentsOnAdd).
        uint256 absRm = SwapFormulas.abs(removedLpRate);
        uint256 rmRateSq = Math.mulDiv(removedNotional, absRm * absRm, WAD);
        bucket.weightedLpRateSq = rmRateSq <= bucket.weightedLpRateSq ? bucket.weightedLpRateSq - rmRateSq : 0;
        uint256 rmIdxSq = Math.mulDiv(removedNotional * removedIndex, removedIndex, SwapFormulas.INITIAL_INDEX);
        bucket.weightedIndexSq = rmIdxSq <= bucket.weightedIndexSq ? bucket.weightedIndexSq - rmIdxSq : 0;
        uint256 rmNSq = removedNotional * removedNotional;
        bucket.sumNotionalSq = rmNSq <= bucket.sumNotionalSq ? bucket.sumNotionalSq - rmNSq : 0;
        uint256 rmFeeSq = Math.mulDiv(removedNotional, removedFeeSum * removedFeeSum, WAD);
        bucket.weightedFeeSq = rmFeeSq <= bucket.weightedFeeSq ? bucket.weightedFeeSq - rmFeeSq : 0;
        // Cap-surplus moments: capSurplusOf is a pure function of stored position fields
        // (removedBuyerCollateral is the PRE-settlement collateralBalance the caller threads), so
        // this recomputes bit-for-bit what certifiedMomentsOnAdd added, and the clamps are pure
        // desync defense like the four above. The >> 128 guard keeps this path revert-free: every
        // member that passed the add path fits uint128 (checked cast there), so a larger value is
        // only reachable for members that predate the axis — the MIXED-coverage shape the upgrade
        // checklist bars outright (docs/UPGRADE_SAFETY.md, bucket-moment coverage) — and skipping
        // their subtraction is the never-revert response.
        {
            uint256 rmSur =
                capSurplusOf(removedBuyerCollateral, removedNotional, removedLpRate, removedFeeSum, term, leverage);
            if ((rmSur >> 128) == 0) {
                uint256 rmSurLin = rmSur * removedNotional;
                bucket.weightedCapSurplus =
                    rmSurLin <= bucket.weightedCapSurplus ? bucket.weightedCapSurplus - rmSurLin : 0;
                uint256 rmSurSq = Math.mulDiv(removedNotional, rmSur * rmSur, WAD);
                bucket.weightedCapSurplusSq =
                    rmSurSq <= bucket.weightedCapSurplusSq ? bucket.weightedCapSurplusSq - rmSurSq : 0;
            }
        }

        uint256 n = bucket.lpNotional;
        uint256 memberCount = bucket.memberCount;
        uint256 nMin = bucket.minMemberNotional;
        // The stored min is the min over all members EVER added (raising it on removal would need
        // enumeration), so it goes stale-low when the historical minimum departs and the ratio below
        // degenerates — the certifier no-ops and the departed extreme's ghost corner survives.
        // Recover a FRESH bound from the notional moments instead: by the equal-weight Samuelson
        // inequality over the k survivors' notionals, every survivor's notional ≥ μ − σ·√(k−1),
        // and sumNotionalSq subtracts exactly on removal. Both are sound lower bounds on the
        // surviving minimum (every survivor was once added), so their max is too. Rounding keeps
        // the bound LOW (μ floored; σ² and √(k−1) ceiled — _certHalf at scale 1 with the divisor k
        // is exactly this shape): understating nMin only loosens the envelope, never breaks
        // containment. PRECONDITION: sumNotionalSq covers every current member — guaranteed from
        // genesis; a logic upgrade introducing the moment onto occupied buckets must keep the
        // sumNotionalSq == 0 gate and drain MIXED (partially-covered) buckets before trusting it.
        // The Cauchy–Schwarz tripwire below (S ≥ ⌊N²/k⌋ — exact, S is unscaled, so a complete
        // cohort always passes with uniform cohorts ON the equality line) catches only GROSS
        // partiality and gross maintenance desyncs, skip-only; a small missing square (missing
        // dust) passes it yet still over-tightens, so it does NOT discharge the drain requirement.
        // N ≥ 2^128 would overflow the square: treated conservatively as uncovered (skip). A
        // complete cohort CAN exist there for k ≥ 2 (e.g. four members of 2^126), but the regime
        // is economically absurd, skipping is the safe direction — and the guard doubles as the
        // never-revert cover for this block: without it, muN ≥ 2^128 reaches _certHalf's checked
        // absMu·absMu and reverts on the removal path.
        if (
            memberCount > 0 && bucket.sumNotionalSq != 0 && (n >> 128) == 0
                && bucket.sumNotionalSq >= (n * n) / memberCount
        ) {
            uint256 muN = n / memberCount;
            uint256 samHalf = _certHalf(
                bucket.sumNotionalSq, muN, memberCount, 0, 1, Math.sqrt(memberCount - 1, Math.Rounding.Ceil)
            );
            uint256 samMin = muN > samHalf ? muN - samHalf : 0;
            if (samMin > nMin) nMin = samMin;
        }
        // Nothing to certify: empty bucket (caller zeroes it), or desynced aggregates (SKIP, keep
        // the stale box). nMin == n collapses the box to μ via ratio = 0 — the single-survivor /
        // uniform-notional exact point.
        if (n == 0 || nMin == 0 || nMin > n) return;
        // ratio = ceil((N − nMin) / nMin); zero when one member holds the whole notional (box → μ).
        uint256 ratio = n > nMin ? Math.ceilDiv(n - nMin, nMin) : 0;
        uint256 sqrtRatio = Math.sqrt(ratio, Math.Rounding.Ceil);

        // Tighten-only updates. Every narrowing cast is range-guarded with SKIP semantics: an
        // out-of-range bound is only reachable through moment desync, and the safe response is
        // keeping the stale box — never a silent mod-2ⁿ truncation (box corruption) and never a
        // revert (would brick settlement/liquidation). In-sync the guards are unreachable: the
        // tighten direction pins each bound between μ and the already-typed stale extreme.

        // lpRate (signed): μ and half in WAD-rate units. scale = WAD (weightedLpRateSq ÷ WAD).
        {
            int256 mu = bucket.weightedLpRate / SwapFormulas.safeCast(n);
            uint256 half = _certHalf(bucket.weightedLpRateSq, SwapFormulas.abs(mu), n, memberCount, WAD, sqrtRatio);
            int256 lo = mu - SwapFormulas.safeCast(half);
            int256 hi = mu + SwapFormulas.safeCast(half);
            if (lo > int256(bucket.minLpRate) && lo <= int256(type(int128).max)) bucket.minLpRate = int128(lo);
            if (hi < int256(bucket.maxLpRate) && hi >= int256(type(int128).min)) bucket.maxLpRate = int128(hi);
        }
        // entryIndex (unsigned): scale = INITIAL_INDEX (weightedIndexSq ÷ INITIAL_INDEX).
        {
            uint256 mu = bucket.weightedEntryIndex / n;
            uint256 half = _certHalf(bucket.weightedIndexSq, mu, n, memberCount, SwapFormulas.INITIAL_INDEX, sqrtRatio);
            uint256 lo = mu > half ? mu - half : 0;
            uint256 hi = mu + half;
            if (lo > uint256(bucket.minEntryIndex) && lo <= type(uint112).max) bucket.minEntryIndex = uint112(lo);
            if (hi < uint256(bucket.maxEntryIndex) && hi <= type(uint112).max) bucket.maxEntryIndex = uint112(hi);
        }
        // entryTime (unsigned): scale = 1 (weightedTimeSq is the raw square sum).
        {
            uint256 mu = bucket.weightedEntryTime / n;
            uint256 half = _certHalf(bucket.weightedTimeSq, mu, n, memberCount, 1, sqrtRatio);
            uint256 lo = mu > half ? mu - half : 0;
            uint256 hi = mu + half;
            if (lo > uint256(bucket.minEntryTime) && lo <= type(uint40).max) bucket.minEntryTime = uint40(lo);
            if (hi < uint256(bucket.maxEntryTime) && hi <= type(uint40).max) bucket.maxEntryTime = uint40(hi);
        }
        // feeSum (unsigned, WAD): the merged (utilFee + riskPremium) axis; μ comes free from the
        // linear fee moments, survivor-only by this point (the caller subtracts them before
        // certifying). scale = WAD (weightedFeeSq ÷ WAD). GATE: certify only when weightedFeeSq
        // covers every member — nonzero, or a genuinely all-zero-fee cohort (μ = half's pad only,
        // and the zero-point box can't tighten further). Zero moment beside nonzero linear fee
        // moments means members predate the moment (logic upgrade onto occupied buckets — same
        // precondition as sumNotionalSq above): SKIP, keep the stale box.
        {
            uint256 feeLinear = bucket.weightedUtilFee + bucket.weightedRiskPremium;
            if (bucket.weightedFeeSq != 0 || feeLinear == 0) {
                uint256 mu = feeLinear / n;
                uint256 half = _certHalf(bucket.weightedFeeSq, mu, n, memberCount, WAD, sqrtRatio);
                uint256 lo = mu > half ? mu - half : 0;
                uint256 hi = mu + half;
                if (lo > uint256(bucket.minFeeSum) && lo <= type(uint128).max) bucket.minFeeSum = uint128(lo);
                if (hi < uint256(bucket.maxFeeSum) && hi <= type(uint128).max) bucket.maxFeeSum = uint128(hi);
            }
        }
        // capSurplus (unsigned, WAD rate): same shape as the fee axis — μ from its own linear
        // moment, survivor-only by this point. Same coverage GATE (a zero square moment beside a
        // nonzero linear moment means members predate the axis: SKIP, keep the stale box); a
        // genuinely all-zero-surplus cohort certifies through the linear == 0 disjunct. Departed
        // extremes matter here in BOTH directions: a departed low-surplus ghost pins minCapSurplus
        // stale-LOW, understating every reconstructed buyer cap — the exact staleness this
        // certification repairs.
        {
            if (bucket.weightedCapSurplusSq != 0 || bucket.weightedCapSurplus == 0) {
                uint256 mu = bucket.weightedCapSurplus / n;
                uint256 half = _certHalf(bucket.weightedCapSurplusSq, mu, n, memberCount, WAD, sqrtRatio);
                uint256 lo = mu > half ? mu - half : 0;
                uint256 hi = mu + half;
                if (lo > uint256(bucket.minCapSurplus) && lo <= type(uint128).max) bucket.minCapSurplus = uint128(lo);
                if (hi < uint256(bucket.maxCapSurplus) && hi <= type(uint128).max) bucket.maxCapSurplus = uint128(hi);
            }
        }
    }

    /// @dev Outward-rounded Samuelson half-width for one dimension. `wSecond` is Σ nᵢ·xᵢ²/scale;
    ///      `absMu` is |μ| in native units; `sqrtRatio` = ceilSqrt((N−nMin)/nMin). Returns an UPPER
    ///      bound on σ·√((N−nMin)/nMin): E[x²] is scaled back up with a +memberCount pad (covers the
    ///      per-term ÷scale floor loss) and Ceil rounding; μ² uses the floored μ (understates → var
    ///      overstated); ceilSqrt(var)·sqrtRatio ≥ √(var·ratio). Never reverts (both √ factors are
    ///      ≤ ~2^100 for reachable inputs, product ≤ ~2^200). Also reused equal-weighted for the
    ///      survivor-min notional bound: scale 1, divisor `n` = memberCount, sqrtRatio = ceilSqrt(k−1).
    function _certHalf(
        uint256 wSecond,
        uint256 absMu,
        uint256 n,
        uint256 memberCount,
        uint256 scale,
        uint256 sqrtRatio
    ) internal pure returns (uint256) {
        // E[x²] ≥ true, scaled back to native² units with a per-term floor-loss pad.
        uint256 e2 = scale == 1
            ? Math.ceilDiv(wSecond, n)
            : Math.mulDiv(wSecond + memberCount, scale, n, Math.Rounding.Ceil);
        uint256 muSq = absMu * absMu; // floored μ ⇒ understates μ² ⇒ overstates var (outward)
        if (e2 <= muSq) return 0; // degenerate / rounding — collapse to the mean (still ∩ stale box)
        uint256 varUp = e2 - muSq;
        // ceilSqrt(a)*ceilSqrt(b) >= sqrt(a*b), so the ceil-rounded factors keep the bound outward.
        return Math.sqrt(varUp, Math.Rounding.Ceil) * sqrtRatio;
    }

}
