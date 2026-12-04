// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { BucketBoundsRef } from "./base/BucketBoundsRef.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title BucketMassCapRange
/// @notice Differential for the Chebyshev mass-cap composition: BucketBoundsRef.bucketPnLBounds —
///         which composes the SAME internal primitives production's bracketed route inlines
///         (massCapAxes → clamped enumeration → massCapTight*/massCapNearLiqExt →
///         composeMassCapBounds) — must equal a reference built from a TRANSCRIBED threshold/mass
///         derivation plus two dual enumerations and the transcribed tighten arithmetic, fed into
///         the same (halmos-proven) compose layer. Exact equality. Production-vs-ref linkage is
///         closed by BucketBoxLifecycle's routing pins against real storage buckets; this file
///         pins ref-vs-math. Also pins the degenerate-box skip: a homogeneous box must price
///         byte-identically to the plain composeBounds bracket (self-collapse is untouched).
contract BucketMassCapRange is Test {
    uint256 internal constant RAY = 1e27;
    uint32 internal constant TERM = 30 days;
    uint256 internal constant T0 = 1_800_036_000;
    uint256 internal constant LIQ_INC = 0.05e18;

    struct Member {
        uint256 n;
        int256 rate;
        uint256 feeSum; // merged utilFee + riskPremium coordinate
        uint256 idx;
        uint256 t;
    }

    struct Fix {
        Types.Bucket b;
        Member[] members;
        uint256 lev;
        int256 proj;
        uint256 oracle;
        uint256 nowT;
        Types.RateType rt;
    }

    /// Cohort + candidate extreme: members 1..k-1 concentrated (the whale cohort), member 0
    /// drawn from a wider envelope (often small — the shape the mass cap targets).
    function _mkFix(uint256 seed) internal pure returns (Fix memory fx) {
        uint256 h = uint256(keccak256(abi.encode(seed)));
        uint256 k = 2 + (h % 5);
        fx.members = new Member[](k);
        int256 rC = int256(0.03e18 + ((h >> 8) % uint256(0.05e18)));
        uint256 fC = (h >> 32) % 0.01e18;
        for (uint256 i = 0; i < k; i++) {
            uint256 hi = uint256(keccak256(abi.encode(seed, i)));
            Member memory m;
            if (i == 0) {
                m.n = ((hi >> 200) & 3) == 0 ? 1e6 + (hi % 1e9) : 1e6 + (hi % 1e13);
                m.rate = rC + int256((hi >> 16) % uint256(0.06e18));
                m.feeSum = fC + ((hi >> 48) % 0.05e18);
            } else {
                m.n = 1e10 + (hi % 1e13);
                m.rate = rC + int256((hi >> 16) % uint256(0.002e18));
                m.feeSum = fC + ((hi >> 48) % 0.001e18);
            }
            m.idx = RAY + ((hi >> 80) % (RAY / 10));
            m.t = T0 + ((hi >> 112) % (uint256(TERM) / 3));
            fx.members[i] = m;
        }
        _aggregate(fx, h);
    }

    /// Aggregates members into a bucket the way the add path does — moments AND box fields (the
    /// reference chain decodes its boxes from the bucket, exactly like production).
    function _aggregate(Fix memory fx, uint256 h) internal pure {
        Types.Bucket memory b;
        b.minLpRate = type(int128).max;
        b.maxLpRate = type(int128).min;
        b.minFeeSum = type(uint128).max;
        b.minEntryIndex = type(uint112).max;
        b.minEntryTime = type(uint40).max;
        for (uint256 i = 0; i < fx.members.length; i++) {
            Member memory m = fx.members[i];
            b.lpNotional += m.n;
            b.weightedLpRate += m.rate * SwapFormulas.safeCast(m.n);
            b.weightedEntryTime += m.t * m.n;
            b.weightedInverseIndex += Math.mulDiv(m.n, RAY, m.idx);
            b.weightedEntryIndex += m.n * m.idx;
            b.weightedUtilFee += m.feeSum * m.n;
            b.weightedFeeTime += m.feeSum * m.n * m.t;
            uint256 absR = SwapFormulas.abs(m.rate);
            b.weightedRateSq += Math.mulDiv(m.n, absR * absR, 1e18);
            b.weightedRateTime += m.rate * SwapFormulas.safeCast(m.n * m.t);
            b.weightedTimeSq += m.n * (m.t * m.t);
            b.weightedFeeSq += Math.mulDiv(m.n, m.feeSum * m.feeSum, 1e18);
            b.memberCount += 1;
            int128 r128 = int128(m.rate);
            uint128 f128 = uint128(m.feeSum);
            uint112 i112 = uint112(m.idx);
            uint40 t40 = uint40(m.t);
            if (r128 < b.minLpRate) b.minLpRate = r128;
            if (r128 > b.maxLpRate) b.maxLpRate = r128;
            if (f128 < b.minFeeSum) b.minFeeSum = f128;
            if (f128 > b.maxFeeSum) b.maxFeeSum = f128;
            if (i112 < b.minEntryIndex) b.minEntryIndex = i112;
            if (i112 > b.maxEntryIndex) b.maxEntryIndex = i112;
            if (t40 < b.minEntryTime) b.minEntryTime = t40;
            if (t40 > b.maxEntryTime) b.maxEntryTime = t40;
        }
        b.totalBuyerCollateral = uint256(uint128(type(int128).max));
        b.totalPoolBacking = uint256(uint128(type(int128).max));
        b.minCapSurplus = ((h >> 128) & 3) == 0 ? 0 : uint128((h >> 130) % 0.02e18);
        fx.b = b;
        fx.rt = ((h >> 2) & 1) == 0 ? Types.RateType.BUY_FIXED : Types.RateType.BUY_FLOATING;
        fx.oracle = uint256(b.maxEntryIndex) + ((h >> 160) % (RAY / 2));
        fx.nowT = T0 + TERM - ((h >> 180) % (uint256(TERM) / 6)) - 1;
        fx.lev = 1e18 + ((h >> 200) % 11e18);
        fx.proj = int256((h >> 220) % uint256(0.2e18));
    }

    function _ctx(Fix memory fx, bool accruedOnly) internal pure returns (BucketBoundsLib.Ctx memory c) {
        c.swapTerm = TERM;
        c.rateType = fx.rt;
        c.projectedRate = accruedOnly ? int256(0) : fx.proj;
        c.oracleIndex = fx.oracle;
        c.convention = Types.RateConvention.Cumulative;
        c.accruedOnly = accruedOnly;
        c.compoundAccruedBase = accruedOnly && fx.rt == Types.RateType.BUY_FIXED;
        c.currentTime = fx.nowT;
        c.leverageMultiplier = fx.lev;
        c.liquidationIncentive = LIQ_INC;
    }

    // ── Reference transcription (independent of SwapFormulas.massCapAxes/massCapTight*) ─────────

    struct RefAxes {
        bool any;
        int256 rcLo;
        int256 rcHi;
        uint256 fcLo;
        uint256 fcHi;
        uint256 m;
    }

    function _refVarUp(uint256 wSecond, uint256 absMu, uint256 n, uint256 mc) internal pure returns (uint256) {
        uint256 e2 = Math.mulDiv(wSecond + mc, 1e18, n, Math.Rounding.Ceil);
        uint256 muSq = absMu * absMu;
        return e2 > muSq ? e2 - muSq : 0;
    }

    function _refAxes(Types.Bucket memory b) internal pure returns (RefAxes memory a) {
        int256 rLo = int256(b.minLpRate);
        int256 rHi = int256(b.maxLpRate);
        uint256 fLo = uint256(b.minFeeSum);
        uint256 fHi = uint256(b.maxFeeSum);
        a.rcLo = rLo;
        a.rcHi = rHi;
        a.fcLo = fLo;
        a.fcHi = fHi;
        uint256 n = b.lpNotional;
        if (b.memberCount < 2 || n == 0 || (n >> 128) != 0) return a;
        if (b.weightedRateSq != 0 || b.weightedLpRate == 0) {
            int256 mu = b.weightedLpRate / SwapFormulas.safeCast(n);
            if (mu >= rLo && mu <= rHi) {
                uint256 varUp = _refVarUp(b.weightedRateSq, SwapFormulas.abs(mu), n, b.memberCount);
                if (varUp != 0 && varUp <= 1e63) {
                    uint256 d = Math.sqrt(16 * varUp, Math.Rounding.Ceil);
                    uint256 mSide = Math.mulDiv(n, varUp, d * d, Math.Rounding.Ceil);
                    if (mu - SwapFormulas.safeCast(d) > rLo) {
                        a.rcLo = mu - SwapFormulas.safeCast(d);
                        a.m += mSide;
                    }
                    if (mu + SwapFormulas.safeCast(d) < rHi) {
                        a.rcHi = mu + SwapFormulas.safeCast(d);
                        a.m += mSide;
                    }
                }
            }
        }
        uint256 feeLinear = b.weightedUtilFee + b.weightedRiskPremium;
        if (b.weightedFeeSq != 0 || feeLinear == 0) {
            uint256 muF = feeLinear / n;
            if (muF >= fLo && muF <= fHi) {
                uint256 varUp = _refVarUp(b.weightedFeeSq, muF, n, b.memberCount);
                if (varUp != 0 && varUp <= 1e63) {
                    uint256 d = Math.sqrt(16 * varUp, Math.Rounding.Ceil);
                    uint256 mSide = Math.mulDiv(n, varUp, d * d, Math.Rounding.Ceil);
                    uint256 xLo = muF > d ? muF - d : 0;
                    if (xLo > fLo) {
                        a.fcLo = xLo;
                        a.m += mSide;
                    }
                    if (muF + d < fHi) {
                        a.fcHi = muF + d;
                        a.m += mSide;
                    }
                }
            }
        }
        a.any = a.rcLo != rLo || a.rcHi != rHi || a.fcLo != fLo || a.fcHi != fHi;
    }

    /// Transcribed pair screen: two-point variance from the hot linear moment; an axis cannot
    /// clamp when 16·var ≥ maxSide² (squared compare — mirrors SwapFormulas.massCapPairSkip).
    function _refPairSkip(Types.Bucket memory b) internal pure returns (bool) {
        uint256 n = b.lpNotional;
        int256 rLo = int256(b.minLpRate);
        int256 rHi = int256(b.maxLpRate);
        uint256 fLo = uint256(b.minFeeSum);
        uint256 fHi = uint256(b.maxFeeSum);
        if (
            n == 0 || (n >> 128) != 0 || rHi < rLo || fHi < fLo || rLo < -1e27 || rHi > 1e27
                || fHi > 1e27
        ) return false;
        int256 rOff = b.weightedLpRate - SwapFormulas.safeCast(n) * rLo;
        uint256 feeLinear = b.weightedUtilFee + b.weightedRiskPremium;
        if (rOff < 0 || feeLinear < n * fLo) return false;
        return _refAxisNoClamp(n, uint256(rOff), uint256(rHi - rLo))
            && _refAxisNoClamp(n, feeLinear - n * fLo, fHi - fLo);
    }

    function _refAxisNoClamp(uint256 n, uint256 linOff, uint256 width) internal pure returns (bool) {
        if (width == 0) return true;
        uint256 muOff = linOff / n;
        if (muOff > width) return false;
        uint256 maxSide = muOff > width - muOff ? muOff : width - muOff;
        uint256 nHi = linOff / width;
        if (nHi > n) return false;
        uint256 v = Math.mulDiv(nHi * (n - nHi), width * width, n * n);
        return 16 * v >= maxSide * maxSide;
    }

    function _refTightLo(int256 loFull, int256 loFar, uint256 m, uint256 n) internal pure returns (int256) {
        if (loFar <= loFull) return loFull;
        int256 t = loFar - SwapFormulas.safeCast(Math.mulDiv(m, uint256(loFar - loFull), n, Math.Rounding.Ceil)) - 8;
        return t > loFull ? t : loFull;
    }

    function _refTightHi(int256 hiFull, int256 hiFar, uint256 m, uint256 n) internal pure returns (int256) {
        if (hiFar >= hiFull) return hiFull;
        int256 t = hiFar + SwapFormulas.safeCast(Math.mulDiv(m, uint256(hiFull - hiFar), n, Math.Rounding.Ceil)) + 8;
        return t < hiFull ? t : hiFull;
    }

    function _refTightOver(uint256 oFull, uint256 oFar, uint256 m, uint256 n) internal pure returns (uint256) {
        if (oFar >= oFull) return oFull;
        uint256 t = oFar + Math.mulDiv(m, oFull - oFar, n, Math.Rounding.Ceil);
        return t < oFull ? t : oFull;
    }

    function _refNearLiqExt(int256 loFull, int256 loT, uint256 capPoolMin, uint256 capPoolMax, uint256 m, uint256 n)
        internal
        pure
        returns (uint256)
    {
        uint256 lossFull = loFull < 0 ? uint256(-loFull) : 0;
        uint256 lossT = loT < 0 ? uint256(-loT) : 0;
        uint256 trigFloor = capPoolMin - Math.mulDiv(capPoolMin, LIQ_INC, 1e18);
        if ((lossFull > 0 && lossFull >= trigFloor) && !(lossT > 0 && lossT >= trigFloor)) {
            return Math.mulDiv(m, Math.mulDiv(capPoolMax, LIQ_INC, 1e18), n, Math.Rounding.Ceil);
        }
        return 0;
    }

    /// The dual enumeration on a given (rate, fee) box, boxes threaded verbatim from the bucket
    /// (index/time axes untouched) — the same entry production's fold calls.
    function _dual(Fix memory fx, int256 rLo, int256 rHi, uint256 fLo, uint256 fHi, bool accruedOnly)
        internal
        pure
        returns (SwapFormulas.DualResult memory)
    {
        SwapFormulas.DualCornerParams memory dp;
        dp.notional = fx.b.lpNotional;
        dp.rLo = rLo;
        dp.rHi = rHi;
        dp.iLo = uint256(fx.b.minEntryIndex);
        dp.iHi = uint256(fx.b.maxEntryIndex);
        dp.fLo = fLo;
        dp.fHi = fHi;
        dp.dLo = uint256(fx.b.minCapSurplus);
        dp.tLo = uint256(fx.b.minEntryTime);
        dp.tHi = uint256(fx.b.maxEntryTime);
        dp.swapTerm = TERM;
        dp.rateType = fx.rt;
        dp.oracleIndex = fx.oracle;
        dp.convention = Types.RateConvention.Cumulative;
        dp.currentTime = fx.nowT;
        dp.leverageMultiplier = fx.lev;
        dp.liquidationIncentive = LIQ_INC;
        dp.accruedCompound = accruedOnly && fx.rt == Types.RateType.BUY_FIXED;
        dp.fairProjectedRate = accruedOnly ? int256(0) : fx.proj;
        return SwapFormulas.calculateBucketPnLDualRange(dp);
    }

    /// forge-config: default.fuzz.runs = 4096
    function testFuzz_refMatchesTranscription(uint256 seed) public pure {
        Fix memory fx = _mkFix(seed);
        RefAxes memory a = _refAxes(fx.b);

        // Reference marks (per accruedOnly leg, matching the ref chain's per-ctx form).
        _checkLeg(fx, a, true);
        _checkLeg(fx, a, false);
    }

    function _checkLeg(Fix memory fx, RefAxes memory a, bool accruedOnly) internal pure {
        (int256 refLower, int256 refUpper) = BucketBoundsRef.bucketPnLBounds(fx.b, _ctx(fx, accruedOnly));
        (int256 expLower, int256 expUpper) = _expectedLeg(fx, a, accruedOnly);
        assertEq(refLower, expLower, accruedOnly ? "accrued lower diverged" : "fair lower diverged");
        assertEq(refUpper, expUpper, accruedOnly ? "accrued upper diverged" : "fair upper diverged");
    }

    function _expectedLeg(Fix memory fx, RefAxes memory a, bool accruedOnly)
        internal
        pure
        returns (int256 expLower, int256 expUpper)
    {
        SwapFormulas.DualResult memory full =
            _dual(fx, int256(fx.b.minLpRate), int256(fx.b.maxLpRate), uint256(fx.b.minFeeSum), uint256(fx.b.maxFeeSum), accruedOnly);
        (int256 pnlLo, int256 pnlHi, uint256 over) = accruedOnly
            ? (full.accruedLo, full.accruedHi, full.accGainOvershoot)
            : (full.fairLo, full.fairHi, full.fairGainOvershoot);

        bool pairSkip = fx.b.memberCount == 2 && _refPairSkip(fx.b);
        if (!a.any || a.m >= fx.b.lpNotional || pairSkip) {
            (expLower, expUpper) = BucketBoundsLib.composeBounds(
                pnlLo, pnlHi, over, full.capPoolMin, full.capPoolMax, fx.b.memberCount, LIQ_INC,
                accruedOnly, fx.b.totalBuyerCollateral, fx.b.totalPoolBacking
            );
        } else {
            (int256 loT, int256 hiT, uint256 overT, uint256 nle) =
                _refTightened(fx, a, pnlLo, pnlHi, over, full, accruedOnly);
            (expLower, expUpper) = BucketBoundsLib.composeMassCapBounds(
                pnlLo, pnlHi, over, loT, hiT, overT, nle, full.capPoolMin, full.capPoolMax,
                fx.b.memberCount, LIQ_INC, accruedOnly, fx.b.totalBuyerCollateral, fx.b.totalPoolBacking
            );
        }
        return _intersectEnvelope(fx, full, pnlLo, pnlHi, accruedOnly, expLower, expUpper);
    }

    /// The composed bracket intersected with the clamp envelope of the full-box range.
    function _intersectEnvelope(
        Fix memory fx,
        SwapFormulas.DualResult memory full,
        int256 pnlLo,
        int256 pnlHi,
        bool accruedOnly,
        int256 lo,
        int256 hi
    ) internal pure returns (int256, int256) {
        (int256 eLo, int256 eHi) = BucketBoundsLib.clampEnvelope(
            pnlLo, pnlHi, full.capBuyerMin, full.capPoolMin, full.capPoolMax, fx.b.memberCount, LIQ_INC,
            accruedOnly, fx.b.totalBuyerCollateral, fx.b.totalPoolBacking
        );
        if (eLo > lo) lo = eLo;
        if (eHi < hi) hi = eHi;
        if (lo > hi) lo = hi;
        return (lo, hi);
    }

    function _refTightened(
        Fix memory fx,
        RefAxes memory a,
        int256 pnlLo,
        int256 pnlHi,
        uint256 over,
        SwapFormulas.DualResult memory full,
        bool accruedOnly
    ) internal pure returns (int256 loT, int256 hiT, uint256 overT, uint256 nle) {
        SwapFormulas.DualResult memory far = _dual(fx, a.rcLo, a.rcHi, a.fcLo, a.fcHi, accruedOnly);
        (int256 farLo, int256 farHi, uint256 farOver) = accruedOnly
            ? (far.accruedLo, far.accruedHi, far.accGainOvershoot)
            : (far.fairLo, far.fairHi, far.fairGainOvershoot);
        uint256 n = fx.b.lpNotional;
        loT = _refTightLo(pnlLo, farLo, a.m, n);
        hiT = accruedOnly ? _refTightHi(pnlHi, farHi, a.m, n) : pnlHi;
        overT = _refTightOver(over, farOver, a.m, n);
        nle = accruedOnly ? _refNearLiqExt(pnlLo, loT, full.capPoolMin, full.capPoolMax, a.m, n) : 0;
    }

    /// A homogeneous cohort's degenerate box admits no strictly-interior threshold — the ref must
    /// price byte-identically to the plain composeBounds bracket intersected with the clamp
    /// envelope, with no mass-cap tightening (self-collapse untouched).
    function test_degenerateBox_isPlainBracket() public pure {
        Fix memory fx = _mkFix(7);
        for (uint256 i = 0; i < fx.members.length; i++) {
            fx.members[i].rate = 0.04e18;
            fx.members[i].feeSum = 0.005e18;
        }
        _aggregate(fx, uint256(keccak256(abi.encode(uint256(7)))));

        SwapFormulas.DualResult memory full =
            _dual(fx, 0.04e18, 0.04e18, 0.005e18, 0.005e18, true);
        (int256 expLower, int256 expUpper) = BucketBoundsLib.composeBounds(
            full.accruedLo, full.accruedHi, full.accGainOvershoot, full.capPoolMin, full.capPoolMax,
            fx.b.memberCount, LIQ_INC, true, fx.b.totalBuyerCollateral, fx.b.totalPoolBacking
        );
        (expLower, expUpper) = _intersectEnvelope(fx, full, full.accruedLo, full.accruedHi, true, expLower, expUpper);
        (int256 refLower, int256 refUpper) = BucketBoundsRef.bucketPnLBounds(fx.b, _ctx(fx, true));
        assertEq(refLower, expLower, "degenerate box must keep the plain bracket lower");
        assertEq(refUpper, expUpper, "degenerate box must keep the plain bracket upper");
    }
}
