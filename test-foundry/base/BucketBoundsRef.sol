// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Types } from "../../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../../contracts/lib/SwapFormulas.sol";
import { BucketBoundsLib } from "../../contracts/lib/BucketBoundsLib.sol";

/// @notice TEST-ONLY reference implementation of the standalone per-bucket bounds chain
///         (bucketPnLBounds → _tightBounds → memberPnlRange), relocated VERBATIM out of
///         BucketBoundsLib: production prices exclusively through the fused
///         poolBounds/_activeBucketBounds pass, so the standalone chain had no production caller
///         and cost deployed library bytecode (bucketPnLBounds was public). It remains the
///         DIFFERENTIAL ORACLE the containment suites assert against — BucketBoxLifecycle pins the
///         fused path bit-identical to this chain — and stays honest by composing the SAME
///         production primitives (decodeBoxes, _boundsFallback, _boxMinCaps, composeBounds,
///         massCapPairSkip/massCapAxes/massCapTight*/composeMassCapBounds,
///         calculateBucketPnLCornerRange with its coupled gain overshoot) in the same order; only
///         the composition lives here. The mass-cap
///         mirror applies whenever the thresholds clamp (production gates additionally on the
///         per-scan valve and the netted marks — callers pinning fused==ref stage within budget
///         on bracketed buckets); on the fair mark only the LOWER leg is tightened, matching the
///         production consumption (the fair upper is discarded there).
library BucketBoundsRef {
    /// @notice Bounds on the sum of individually-clamped member PnLs for one bucket.
    /// @param bucket A MEMORY copy of the bucket (callers already copy storage buckets for
    ///        valuation; virtual pipelines pass synthetic copies).
    /// @return lower Conservative lower bound (burn side; ≤ trueSum)
    /// @return upper Conservative upper bound (mint side; ≥ trueSum)
    function bucketPnLBounds(
        Types.Bucket memory bucket,
        BucketBoundsLib.Ctx memory ctx
    ) internal pure returns (int256 lower, int256 upper) {
        if (bucket.lpNotional == 0) return (0, 0);

        BucketBoundsLib.Boxes memory bx = BucketBoundsLib.decodeBoxes(bucket, ctx);

        (bool early, int256 loE, int256 hiE) = BucketBoundsLib._boundsFallback(bucket, bx);
        if (early) return (loE, hiE);

        (uint256 capBuyerMin, uint256 capPoolMin, uint256 capPoolMax) = BucketBoundsLib._boxMinCaps(bucket, bx, ctx);
        (lower, upper) = _tightBounds(bucket, bx, capPoolMin, capPoolMax, ctx);

        // Intersected with the clamp envelope of the same range, as _activeBucketBounds does for a
        // bracketed mark.
        (int256 pnlLo, int256 pnlHi,) = memberPnlRange(bucket, bx, ctx);
        (int256 eLo, int256 eHi) = BucketBoundsLib.clampEnvelope(
            pnlLo, pnlHi, capBuyerMin, capPoolMin, capPoolMax, bucket.memberCount, ctx.liquidationIncentive,
            ctx.accruedOnly, bucket.totalBuyerCollateral, bucket.totalPoolBacking
        );
        if (eLo > lower) lower = eLo;
        if (eHi < upper) upper = eHi;
        if (lower > upper) lower = upper;
    }

    /// @notice The exact tight (corner-enumeration) branch: bracket the uncapped sum off the
    ///         member-PnL range, then apply the clamp corrections via composeBounds — the buyer-side
    ///         gain overshoot comes fee-corner-coupled from the enumeration itself. When the
    ///         Chebyshev thresholds clamp, a second enumeration on the clamped box feeds the
    ///         mass-cap combine, mirroring priceBucketForPool's bracketed route.
    function _tightBounds(
        Types.Bucket memory bucket,
        BucketBoundsLib.Boxes memory bx,
        uint256 capPoolMin,
        uint256 capPoolMax,
        BucketBoundsLib.Ctx memory ctx
    ) private pure returns (int256 lower, int256 upper) {
        // Bracket the UNCAPPED sum Σ Nᵢ·uᵢ directly off the member-PnL range: every member's
        // per-unit value uᵢ lies in [pnlLo/n, pnlHi/n] and Σ Nᵢ = n, so Σ Nᵢ·uᵢ ∈ [pnlLo, pnlHi]
        // by construction. The clamp corrections then widen by the overshoot terms (composeBounds,
        // the symbolically-proven algebra — see BucketBoundsHalmos).
        (int256 pnlLo, int256 pnlHi, uint256 gainOvershoot) = memberPnlRange(bucket, bx, ctx);

        // NOTE: the squares are read off the MEMORY bucket here (the reference is fed full copies);
        // production lazy-loads them from storage on its bracketed route — the equivalence is
        // pinned by the BucketBoxLifecycle routing differentials against real storage buckets.
        SwapFormulas.MassAxes memory a = SwapFormulas.massCapAxes(
            bucket.lpNotional,
            bucket.memberCount,
            bucket.weightedLpRate,
            bucket.weightedRateSq,
            bucket.weightedUtilFee + bucket.weightedRiskPremium,
            bucket.weightedFeeSq,
            bx.rLo,
            bx.rHi,
            bx.fLo,
            bx.fHi
        );
        bool pairSkip = bucket.memberCount == 2
            && SwapFormulas.massCapPairSkip(
                bucket.lpNotional,
                bucket.weightedLpRate,
                bucket.weightedUtilFee + bucket.weightedRiskPremium,
                bx.rLo,
                bx.rHi,
                bx.fLo,
                bx.fHi
            );
        if (a.any && a.m < bucket.lpNotional && !pairSkip) {
            return _massCapBounds(
                bucket, bx, a, pnlLo, pnlHi, gainOvershoot, capPoolMin, capPoolMax, ctx
            );
        }

        (lower, upper) = BucketBoundsLib.composeBounds(
            pnlLo,
            pnlHi,
            gainOvershoot,
            capPoolMin,
            capPoolMax,
            bucket.memberCount,
            ctx.liquidationIncentive,
            ctx.accruedOnly,
            bucket.totalBuyerCollateral,
            bucket.totalPoolBacking
        );
    }

    /// @dev The mass-cap route, composed from the same production primitives priceBucketForPool
    ///      uses: clamped-box enumeration + massCapTight* + massCapNearLiqExt (accrued mark only)
    ///      + composeMassCapBounds. Fair marks tighten only the lower (production discards the
    ///      fair upper) — the hiT slot carries the untightened pnlHi there.
    function _massCapBounds(
        Types.Bucket memory bucket,
        BucketBoundsLib.Boxes memory bx,
        SwapFormulas.MassAxes memory a,
        int256 pnlLo,
        int256 pnlHi,
        uint256 gainOvershoot,
        uint256 capPoolMin,
        uint256 capPoolMax,
        BucketBoundsLib.Ctx memory ctx
    ) private pure returns (int256 lower, int256 upper) {
        (int256 orLo, int256 orHi, uint256 ofLo, uint256 ofHi) = (bx.rLo, bx.rHi, bx.fLo, bx.fHi);
        (bx.rLo, bx.rHi, bx.fLo, bx.fHi) = (a.rcLo, a.rcHi, a.fcLo, a.fcHi);
        (int256 farLo, int256 farHi, uint256 farOver) = memberPnlRange(bucket, bx, ctx);
        (bx.rLo, bx.rHi, bx.fLo, bx.fHi) = (orLo, orHi, ofLo, ofHi);

        uint256 n = bucket.lpNotional;
        int256 loT = SwapFormulas.massCapTightLo(pnlLo, farLo, a.m, n);
        int256 hiT = ctx.accruedOnly ? SwapFormulas.massCapTightHi(pnlHi, farHi, a.m, n) : pnlHi;
        uint256 overT = SwapFormulas.massCapTightOver(gainOvershoot, farOver, a.m, n);
        uint256 nearLiqExt = ctx.accruedOnly
            ? SwapFormulas.massCapNearLiqExt(pnlLo, loT, capPoolMin, capPoolMax, ctx.liquidationIncentive, a.m, n)
            : 0;
        return BucketBoundsLib.composeMassCapBounds(
            pnlLo,
            pnlHi,
            gainOvershoot,
            loT,
            hiT,
            overT,
            nearLiqExt,
            capPoolMin,
            capPoolMax,
            bucket.memberCount,
            ctx.liquidationIncentive,
            ctx.accruedOnly,
            bucket.totalBuyerCollateral,
            bucket.totalPoolBacking
        );
    }

    /// @dev Range of "whole bucket held at ONE member profile" PnL over the boxes (plus the coupled
    ///      per-fee-corner gain overshoot for the mark) — delegated to
    ///      SwapFormulas.calculateBucketPnLCornerRange, the same audited single-profile corner
    ///      enumeration the production dual-range path hoists.
    function memberPnlRange(
        Types.Bucket memory bucket,
        BucketBoundsLib.Boxes memory bx,
        BucketBoundsLib.Ctx memory ctx
    ) internal pure returns (int256 pnlLo, int256 pnlHi, uint256 gainOvershoot) {
        return SwapFormulas.calculateBucketPnLCornerRange(
            SwapFormulas.CornerRangeParams({
                notional: bucket.lpNotional,
                rLo: bx.rLo,
                rHi: bx.rHi,
                iLo: bx.iLo,
                iHi: bx.iHi,
                fLo: bx.fLo,
                fHi: bx.fHi,
                dLo: bx.dLo,
                tLo: bx.tLo,
                tHi: bx.tHi,
                swapTerm: ctx.swapTerm,
                rateType: ctx.rateType,
                projectedRate: ctx.projectedRate,
                oracleIndex: ctx.oracleIndex,
                convention: ctx.convention,
                accruedOnly: ctx.accruedOnly,
                compoundAccruedBase: ctx.compoundAccruedBase,
                currentTime: ctx.currentTime,
                leverageMultiplier: ctx.leverageMultiplier
            })
        );
    }
}
