// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Utils.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { BucketBoundsRef } from "./base/BucketBoundsRef.sol";

/// @notice Stage 1 of the netting index-residual study. Measures
///         `residual = nettedMark − Σ(exact per-member mark)` for a CALM bucket whose members differ
///         ONLY in entry index (same entry time, rate, fees, notional). netting folds the entry-index
///         dimension through a HARMONIC mean (SwapFormulas.calculateBucketUnrealizedPnL:796,
///         avgEntryIndex = n·INITIAL_INDEX / weightedInverseIndex) and feeds it into the leg math; any
///         netted-vs-true gap the collateral caps don't see lives here.
///
///         Method: a PURE differential on SwapFormulas.calculateBucketUnrealizedPnL (public, UNCLAMPED —
///         so this is the raw netting arithmetic, exactly the "error the caps don't see"). _memberBucket
///         builds one single-member Bucket exactly as Utils.addSwapToBucket's open case; _aggBucket folds
///         K of them by the same additive/widen rules addSwapToBucket uses, so the aggregate is faithful
///         by construction. test_memberBucket_matchesRealAddSwap pins that faithfulness against a real buy.
///
///         Isolation: identical entry TIME across members ⇒ the entry-time covariance corrections
///         (_fixedLegConvexityCorrection :870, crossGap :894) contribute zero, so the measured residual is
///         purely the harmonic-index effect.
contract NettingIndexResidual is BaseTest {
    uint8 internal constant NETTED_BOTH = SwapFormulas.NETTED_ACCRUED | SwapFormulas.NETTED_FAIR;
    uint256 internal constant RAY = 1e27; // INITIAL_INDEX
    uint256 internal constant POOLED_DUST = 1e4; // BucketBoundsLib.POOLED_DUST — the "is it dust?" yardstick
    // calculateBucketUnrealizedPnL clamps the mark to ±backing; huge caps ⇒ UNCLAMPED (isolates netting arithmetic).
    uint256 internal constant BIG_CAP = 1e30;

    struct Member {
        uint256 notional;
        int256 baseRate; // base rate excl fees (WAD)
        uint256 utilFee; // WAD
        uint256 riskPremium; // WAD
        uint256 entryTime; // unix secs
        uint256 entryIndex; // RAY cumulative index at entry
    }

    // ── Bucket builders (mirror Utils.addSwapToBucket exactly) ───────────────

    function _lpRate(Types.RateType, Member memory m) internal pure returns (int256) {
        // Banding key is baseRate for both sides now (fees carried as separate weighted moments) —
        // mirrors Utils.lpRateOf.
        return m.baseRate;
    }

    function _memberBucket(Member memory m, Types.RateType rt) internal pure returns (Types.Bucket memory b) {
        int256 lpRate = _lpRate(rt, m);
        uint256 n = m.notional;
        b.lpNotional = n;
        b.weightedLpRate = lpRate * int256(n);
        b.weightedEntryTime = m.entryTime * n;
        uint256 inv = Math.mulDiv(n, RAY, m.entryIndex);
        b.weightedInverseIndex = inv;
        // Set unconditionally (production maintains them per-convention): the sweeps mark ONE built
        // bucket under all three conventions, and the monolith reads each moment only under its own
        // convention (arithmetic: SpotRate; log: SpotCompound).
        b.weightedEntryIndex = n * m.entryIndex;
        b.weightedLnIndex = SwapFormulas.lnIndexMoment(n, m.entryIndex);
        b.weightedUtilFee = m.utilFee * n;
        b.weightedRiskPremium = m.riskPremium * n;
        b.weightedFeeTime = (m.utilFee + m.riskPremium) * n * m.entryTime;
        uint256 absR = m.baseRate < 0 ? uint256(-m.baseRate) : uint256(m.baseRate);
        b.weightedRateSq = Math.mulDiv(n, absR * absR, WAD);
        b.weightedRateTime = m.baseRate * int256(n * m.entryTime);
        b.weightedTimeSq = n * m.entryTime * m.entryTime;
        // Huge caps ⇒ the ±backing clamp never binds ⇒ we measure the raw netting arithmetic.
        b.totalBuyerCollateral = BIG_CAP;
        b.totalPoolBacking = BIG_CAP;
        b.minLpRate = int128(lpRate);
        b.maxLpRate = int128(lpRate);
        b.minEntryIndex = uint112(m.entryIndex);
        b.maxEntryIndex = uint112(m.entryIndex);
        b.minFeeSum = uint128(m.utilFee + m.riskPremium);
        b.maxFeeSum = uint128(m.utilFee + m.riskPremium);
        b.minEntryTime = uint40(m.entryTime);
        b.maxEntryTime = uint40(m.entryTime);
        b.memberCount = 1;
    }

    function _aggBucket(Member[] memory ms, Types.RateType rt) internal pure returns (Types.Bucket memory agg) {
        for (uint256 i = 0; i < ms.length; i++) {
            Types.Bucket memory b = _memberBucket(ms[i], rt);
            agg.lpNotional += b.lpNotional;
            agg.weightedLpRate += b.weightedLpRate;
            agg.weightedEntryTime += b.weightedEntryTime;
            agg.weightedInverseIndex += b.weightedInverseIndex;
            agg.weightedEntryIndex += b.weightedEntryIndex;
            agg.weightedLnIndex += b.weightedLnIndex;
            agg.weightedUtilFee += b.weightedUtilFee;
            agg.weightedRiskPremium += b.weightedRiskPremium;
            agg.weightedFeeTime += b.weightedFeeTime;
            agg.weightedRateSq += b.weightedRateSq;
            agg.weightedRateTime += b.weightedRateTime;
            agg.weightedTimeSq += b.weightedTimeSq;
            agg.totalBuyerCollateral += b.totalBuyerCollateral;
            agg.totalPoolBacking += b.totalPoolBacking;
            if (i == 0) {
                agg.minLpRate = b.minLpRate;
                agg.maxLpRate = b.maxLpRate;
                agg.minEntryIndex = b.minEntryIndex;
                agg.maxEntryIndex = b.maxEntryIndex;
                agg.minFeeSum = b.minFeeSum;
                agg.maxFeeSum = b.maxFeeSum;
                agg.minEntryTime = b.minEntryTime;
                agg.maxEntryTime = b.maxEntryTime;
            } else {
                if (b.minLpRate < agg.minLpRate) agg.minLpRate = b.minLpRate;
                if (b.maxLpRate > agg.maxLpRate) agg.maxLpRate = b.maxLpRate;
                if (b.minEntryIndex < agg.minEntryIndex) agg.minEntryIndex = b.minEntryIndex;
                if (b.maxEntryIndex > agg.maxEntryIndex) agg.maxEntryIndex = b.maxEntryIndex;
                if (b.minFeeSum < agg.minFeeSum) agg.minFeeSum = b.minFeeSum;
                if (b.maxFeeSum > agg.maxFeeSum) agg.maxFeeSum = b.maxFeeSum;
                if (b.minEntryTime < agg.minEntryTime) agg.minEntryTime = b.minEntryTime;
                if (b.maxEntryTime > agg.maxEntryTime) agg.maxEntryTime = b.maxEntryTime;
            }
            agg.memberCount += 1;
        }
    }

    function _markC(
        Types.Bucket memory b,
        Types.RateType rt,
        bool accruedOnly,
        bool compound,
        int256 projRate,
        uint256 idx,
        uint256 nowT,
        Types.RateConvention conv
    ) internal pure returns (int256) {
        return SwapFormulas.calculateBucketUnrealizedPnL(
            b, DEFAULT_SWAP_TERM, rt, projRate, idx, 0, conv, accruedOnly, compound, nowT
        );
    }

    function _mark(
        Types.Bucket memory b,
        Types.RateType rt,
        bool accruedOnly,
        bool compound,
        int256 projRate,
        uint256 idx,
        uint256 nowT
    ) internal pure returns (int256) {
        return _markC(b, rt, accruedOnly, compound, projRate, idx, nowT, Types.RateConvention.Cumulative);
    }

    /// netted (aggregate) and Σ single-member marks under the same context and convention.
    function _residualC(
        Member[] memory ms,
        Types.RateType rt,
        bool accruedOnly,
        bool compound,
        int256 projRate,
        uint256 idx,
        uint256 nowT,
        Types.RateConvention conv
    ) internal pure returns (int256 netted, int256 sum) {
        netted = _markC(_aggBucket(ms, rt), rt, accruedOnly, compound, projRate, idx, nowT, conv);
        for (uint256 i = 0; i < ms.length; i++) {
            sum += _markC(_memberBucket(ms[i], rt), rt, accruedOnly, compound, projRate, idx, nowT, conv);
        }
    }

    function _residual(
        Member[] memory ms,
        Types.RateType rt,
        bool accruedOnly,
        bool compound,
        int256 projRate,
        uint256 idx,
        uint256 nowT
    ) internal pure returns (int256 netted, int256 sum) {
        return _residualC(ms, rt, accruedOnly, compound, projRate, idx, nowT, Types.RateConvention.Cumulative);
    }

    // ── Members that differ ONLY in entry index ──────────────────────────────

    /// K equal members (same time/rate/fees/notional); entry indices spread linearly across [I0, I0·(1+Δbps/1e4)].
    function _indexSpread(uint256 K, uint256 deltaBps, uint256 entryTime, int256 baseRate, uint256 notional)
        internal
        pure
        returns (Member[] memory ms)
    {
        ms = new Member[](K);
        uint256 hi = RAY + (RAY * deltaBps) / 10_000;
        for (uint256 i = 0; i < K; i++) {
            uint256 idx = K == 1 ? RAY : RAY + ((hi - RAY) * i) / (K - 1);
            ms[i] = Member({
                notional: notional,
                baseRate: baseRate,
                utilFee: 0.005e18,
                riskPremium: 0.001e18,
                entryTime: entryTime,
                entryIndex: idx
            });
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Deterministic grid: residual vs index spread Δ (isolated), both marks + rate types
    // ─────────────────────────────────────────────────────────────────────────

    /// The compound flag the real netted path uses: Utils.compoundedAccrualBasis(Cumulative, rt) == (rt==BUY_FIXED).
    function _accruedCompound(Types.RateType rt) internal pure returns (bool) {
        return rt == Types.RateType.BUY_FIXED;
    }

    function _reportRow(string memory label, Member[] memory ms, Types.RateType rt, uint256 nowT) internal {
        // Accrued (compounded iff BUY_FIXED — the supply-path basis) and fair (remaining leg at the base rate).
        (int256 nA, int256 sA) = _residual(ms, rt, true, _accruedCompound(rt), 0, RAY + RAY / 20, nowT); // idx +5%
        (int256 nF, int256 sF) = _residual(ms, rt, false, false, ms[0].baseRate, RAY + RAY / 20, nowT);
        emit log_named_int(string.concat(label, " accrued residual"), nA - sA);
        emit log_named_int(string.concat(label, " fair residual   "), nF - sF);
    }

    function test_indexResidual_grid_fixed() public {
        uint256 t0 = 1_000_000;
        uint256 nowT = t0 + DEFAULT_SWAP_TERM / 2;
        uint256 n = 250_000e6;
        emit log_string("== BUY_FIXED, Cumulative, K=8, notional 250k, elapsed 50%, idx +5% ==");
        uint256[5] memory deltasBps = [uint256(0), 1, 10, 100, 400]; // 0, 0.01%, 0.1%, 1%, 4% index spread
        for (uint256 i = 0; i < deltasBps.length; i++) {
            Member[] memory ms = _indexSpread(8, deltasBps[i], t0, 0.05e18, n);
            _reportRow(string.concat("dBps=", vm.toString(deltasBps[i])), ms, Types.RateType.BUY_FIXED, nowT);
        }
        // Δ=0 (identical indices): residual is pure aggregation rounding — K separate floor-divisions vs one
        // aggregate division, so it's O(K) atoms, NOT a heterogeneity effect. Bound it well under dust.
        Member[] memory flat = _indexSpread(8, 0, t0, 0.05e18, n);
        (int256 nA, int256 sA) = _residual(flat, Types.RateType.BUY_FIXED, true, true, 0, RAY + RAY / 20, nowT);
        (int256 nF, int256 sF) = _residual(flat, Types.RateType.BUY_FIXED, false, false, 0.05e18, RAY + RAY / 20, nowT);
        assertApproxEqAbs(nA, sA, 100, "homogeneous-index accrued residual must be rounding-dust only");
        assertApproxEqAbs(nF, sF, 100, "homogeneous-index fair residual must be rounding-dust only");
    }

    function test_indexResidual_grid_floating() public {
        uint256 t0 = 1_000_000;
        uint256 nowT = t0 + DEFAULT_SWAP_TERM / 2;
        uint256 n = 250_000e6;
        emit log_string("== BUY_FLOATING, Cumulative, K=8, notional 250k, elapsed 50%, idx +5% ==");
        uint256[5] memory deltasBps = [uint256(0), 1, 10, 100, 400];
        for (uint256 i = 0; i < deltasBps.length; i++) {
            Member[] memory ms = _indexSpread(8, deltasBps[i], t0, 0.05e18, n);
            _reportRow(string.concat("dBps=", vm.toString(deltasBps[i])), ms, Types.RateType.BUY_FLOATING, nowT);
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Realistic Δ: the max index spread that actually fits inside one bucketInterval
    //  (Δ/I ≈ rate·interval/YEAR). This is the number that decides "is B dust-sized?" per interval.
    // ─────────────────────────────────────────────────────────────────────────

    function test_indexResidual_realisticDelta_perInterval() public {
        uint256 t0 = 1_000_000;
        uint256 nowT = t0 + DEFAULT_SWAP_TERM / 2;
        uint256 n = 250_000e6;
        int256 rate = 0.16e18; // high end of the narrow bands → worst realistic Δ
        emit log_string("== realistic delta per bucketInterval (rate 16%, K=8, notional 250k), accrued+fair residual ==");
        uint256[4] memory intervals = [uint256(3600), 6 * 3600, 24 * 3600, 7 * 24 * 3600]; // 1h,6h,24h,7d
        for (uint256 i = 0; i < intervals.length; i++) {
            // Δ/I ≈ rate·interval/YEAR, in bps: rate(WAD)·interval/YEAR / 1e18 · 1e4
            uint256 deltaBps = (uint256(rate) * intervals[i] * 10_000) / (SECONDS_IN_YEAR * WAD);
            if (deltaBps == 0) deltaBps = 1;
            Member[] memory ms = _indexSpread(8, deltaBps, t0, rate, n);
            (int256 nA, int256 sA) = _residual(ms, Types.RateType.BUY_FIXED, true, true, 0, RAY + RAY / 20, nowT);
            (int256 nF, int256 sF) =
                _residual(ms, Types.RateType.BUY_FIXED, false, false, rate, RAY + RAY / 20, nowT);
            emit log_named_uint(string.concat("interval(s)=", vm.toString(intervals[i]), " dBps"), deltaBps);
            emit log_named_int("   accrued residual (atoms)", nA - sA);
            emit log_named_int("   fair residual (atoms)   ", nF - sF);
            emit log_named_uint("   POOLED_DUST yardstick   ", POOLED_DUST);
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Realistic cluster: members spread across a real bucketInterval in BOTH entry time AND entry index
    //  (correlated, as they actually arrive). This captures the FULL netting residual — harmonic index +
    //  entry-time convexity/crossGap corrections + their covariance — the true "cost of a wider time bucket".
    // ─────────────────────────────────────────────────────────────────────────

    /// K members arriving uniformly over [t0, t0+W]; entry index grows with time at `rate` (Cumulative accrual).
    function _realisticCluster(uint256 K, uint256 W, uint256 t0, int256 rate, uint256 notional)
        internal
        pure
        returns (Member[] memory ms)
    {
        ms = new Member[](K);
        for (uint256 i = 0; i < K; i++) {
            uint256 dt = K == 1 ? 0 : (W * i) / (K - 1);
            // idx = RAY·(1 + rate·dt/YEAR): the cumulative index that would have accrued by this entry.
            uint256 idx = RAY + Math.mulDiv(RAY, uint256(rate) * dt, SECONDS_IN_YEAR * WAD);
            ms[i] = Member({
                notional: notional,
                baseRate: rate,
                utilFee: 0.005e18,
                riskPremium: 0.001e18,
                entryTime: t0 + dt,
                entryIndex: idx
            });
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  RATE-DIMENSION leak (band-width study): members spread across a RATE BAND, IDENTICAL entry
    //  time + index. Isolates the base-rate heterogeneity the netted mark folds through its mean rate.
    //
    //  KEY RESULT — why widening bands barely moves the leak (the counter-intuitive part):
    //  The naive intuition "wider band ⇒ more rate dispersion ⇒ leak ∝ Var(rate)" describes the RAW
    //  Jensen gap of the convex compounded fixed leg. But that 2nd-order term is EXACTLY CANCELLED by
    //  the in-mark varB convexity correction (calculateBucketUnrealizedPnL:1509, the reason
    //  weightedRateSq is stored). What survives is the 4th-order leftover (the 3rd-order term vanishes
    //  for a ~symmetric spread), so the ACCRUED residual grows as width⁴, NOT width². Measured
    //  (center 14%, K=10, $2.5M, mid-term 90d): 1pp→4, 2pp→6, 4pp→19, 8pp→247, 12pp→1228, 16pp→3873
    //  atoms — each width-doubling ~16×'s it (quartic), and it only reaches POOLED_DUST (1e4) near ~18pp,
    //  far past any band we'd ship. The FAIR mark leaks ~0 at every width: it prices the accrued fixed
    //  leg straight-line (linear in the swap's own rate ⇒ no convexity ⇒ nothing to leak).
    //  Conclusion: widening the 1pp bands to 1.5/2pp is soundness-safe — the rate leak stays deep dust;
    //  the margin (entry-time only) is not even needed here. The band-width cost is the cap-binding
    //  BRACKET tax (BucketBandTax.test_tax_vsBandWidth), not the netting leak.
    // ─────────────────────────────────────────────────────────────────────────

    /// K members with lpRates spread evenly across a band of width `bandWidthWad` centered at `center`,
    /// all sharing ONE entry time and entry index (so varT == 0 → the entry-time margin is ~inert and we
    /// see the pure rate-convexity residual).
    function _rateSpread(uint256 K, uint256 bandWidthWad, uint256 t0, int256 center, uint256 notional)
        internal
        pure
        returns (Member[] memory ms)
    {
        ms = new Member[](K);
        int256 lo = center - int256(bandWidthWad) / 2;
        for (uint256 i = 0; i < K; i++) {
            int256 r = K == 1 ? center : lo + (int256(bandWidthWad) * int256(i)) / int256(K - 1);
            ms[i] = Member({
                notional: notional,
                baseRate: r,
                utilFee: 0.005e18,
                riskPremium: 0.001e18,
                entryTime: t0,
                entryIndex: RAY
            });
        }
    }

    function test_rateBandLeak_vsWidth() public {
        uint256 t0 = 1_000_000;
        uint256 n = 250_000e6; // K=10 -> $2.5M bucket
        uint256 K = 10;
        uint32 term = 90 days;
        uint256 nowT = t0 + uint256(term) / 2; // mid-term, all members active
        uint256 oracleIdx = RAY + RAY / 20; // +5% index
        int256 center = 0.14e18; // HIGH interior rate — worst compounding convexity
        emit log_string("== RATE-band netting leak vs band width (BUY_FIXED, K=10, $2.5M, center 14%, mid-term 90d) ==");
        emit log_string("   (netting fires only when NO cap binds; a cap-binding heterogeneous bucket brackets - see BucketBandTax)");
        // 1pp (current) .. 16pp (absurd, far past any real band): SENSITIVITY CHECK. The varB convexity
        // correction supplies the 2nd-order (Jensen) gap exactly, so the residual is the 4th-order leftover
        // (3rd vanishes for a ~symmetric spread) — it should grow ~QUARTICALLY in width, not linearly. If it
        // stayed flat even at 16pp the test would not be exercising the rate dimension; it must climb here.
        uint256[6] memory widths = [uint256(0.01e18), 0.02e18, 0.04e18, 0.08e18, 0.12e18, 0.16e18];
        for (uint256 i = 0; i < widths.length; i++) {
            Member[] memory ms = _rateSpread(K, widths[i], t0, center, n);
            Types.Bucket memory agg = _aggBucket(ms, Types.RateType.BUY_FIXED);
            // Fair mark (remaining leg at the mean base rate) and accrued mark (compounded).
            int256 fairNet = SwapFormulas.calculateBucketUnrealizedPnL(
                agg, term, Types.RateType.BUY_FIXED, center, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
            );
            int256 accNet = SwapFormulas.calculateBucketUnrealizedPnL(
                agg, term, Types.RateType.BUY_FIXED, 0, oracleIdx, 0, Types.RateConvention.Cumulative, true, true, nowT
            );
            int256 fairSum = 0;
            int256 accSum = 0;
            for (uint256 j = 0; j < K; j++) {
                Types.Bucket memory mb = _memberBucket(ms[j], Types.RateType.BUY_FIXED);
                fairSum += SwapFormulas.calculateBucketUnrealizedPnL(
                    mb, term, Types.RateType.BUY_FIXED, ms[j].baseRate, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
                );
                accSum += SwapFormulas.calculateBucketUnrealizedPnL(
                    mb, term, Types.RateType.BUY_FIXED, 0, oracleIdx, 0, Types.RateConvention.Cumulative, true, true, nowT
                );
            }
            int256 fairRes = fairNet - fairSum;
            int256 accRes = accNet - accSum;
            uint256 fairAbs = fairRes < 0 ? uint256(-fairRes) : uint256(fairRes);
            (uint256 fm,) = SwapFormulas.nettingMargin(agg, 0, 0);
            emit log_named_uint("band width (1e15=0.1pp)", widths[i] / 1e15);
            emit log_named_int("   fair rate residual (atoms)", fairRes);
            emit log_named_int("   accrued rate residual (atoms)", accRes);
            emit log_named_uint("   fair residual bps-of-notional (1e-4bps)", (fairAbs * 10_000 * 10_000) / (n * K));
            emit log_named_uint("   x POOLED_DUST(1e4)", fairAbs / POOLED_DUST);
            emit log_named_uint("   nettingMargin.fair (atoms, time-based)", fm);
            emit log_named_uint("   margin covers rate leak? (1=yes)", fm >= fairAbs ? 1 : 0);
        }
    }

    function test_fullResidual_realisticCluster() public {
        uint256 t0 = 1_000_000;
        uint256 n = 250_000e6;
        int256 rate = 0.16e18; // worst realistic narrow-band rate
        emit log_string("== FULL residual (time+index co-varying) over a real bucketInterval, BUY_FIXED 16%, K=10 ==");
        uint256[4] memory Ws = [uint256(3600), 6 * 3600, 12 * 3600, 20 * 3600]; // all < swapTerm(1d)
        for (uint256 i = 0; i < Ws.length; i++) {
            uint256 W = Ws[i];
            uint256 nowT = t0 + W + (DEFAULT_SWAP_TERM - W) / 2; // all members active, mid-term-ish
            Member[] memory ms = _realisticCluster(10, W, t0, rate, n);
            (int256 nA, int256 sA) = _residual(ms, Types.RateType.BUY_FIXED, true, true, 0, RAY + RAY / 20, nowT);
            (int256 nF, int256 sF) = _residual(ms, Types.RateType.BUY_FIXED, false, false, rate, RAY + RAY / 20, nowT);
            int256 accAbs = nA - sA < 0 ? sA - nA : nA - sA;
            int256 fairAbs = nF - sF < 0 ? sF - nF : nF - sF;
            emit log_named_uint("interval(s)", W);
            emit log_named_int("   full accrued residual (atoms)", nA - sA);
            emit log_named_int("   full fair residual (atoms)   ", nF - sF);
            emit log_named_uint("   fair exceeds POOLED_DUST?    ", fairAbs >= int256(POOLED_DUST) ? 1 : 0);
            // FINDING: the ACCRUED (supply/mint) leg stays dust-scale for any realistic interval — the harmonic
            // index mean is essentially exact and the accrued entry-time covariance is corrected (crossGap).
            assertLt(accAbs, int256(POOLED_DUST), "accrued residual is dust for any realistic interval");
            // The FAIR (remaining) leg residual is O(W^2) in the interval — the entry-time convexity the
            // crossGap correction does NOT cover (it's gated to accruedOnly). It breaches POOLED_DUST by ~12h,
            // so wider WITHDRAW buckets need a scaled fair margin / a fair-leg crossGap. Bounded here (no blowup).
            assertLt(fairAbs, int256(1e6), "fair residual bounded (O(W^2), documented)");
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Wide-bucket regime: 3–7 day WITHDRAW buckets need a long swapTerm (bucketInterval < swapTerm).
    //  Measures the Cumulative fair residual at the intervals we actually want to ship, in atoms /
    //  bps-of-notional / USDC. This is the "do we need a fair margin at 3–7d?" number.
    // ─────────────────────────────────────────────────────────────────────────
    function test_wideBucketResidual_cumulative() public {
        uint256 t0 = 1_000_000;
        uint256 n = 250_000e6; // $250k/member (6-dec token), K=10 -> $2.5M bucket
        uint256 K = 10;
        int256 rate = 0.16e18; // worst realistic narrow-band rate
        uint32 term = 90 days; // long enough that 3–7d buckets are mid-term
        uint256 oracleIdx = RAY + RAY / 20; // +5% current index
        emit log_string("== WIDE-bucket Cumulative fair residual (BUY_FIXED 16%, K=10, $2.5M bucket, term=90d) ==");
        uint256[4] memory Ws = [uint256(1 days), 3 days, 5 days, 7 days];
        for (uint256 i = 0; i < Ws.length; i++) {
            uint256 W = Ws[i];
            uint256 nowT = t0 + W + (uint256(term) - W) / 2; // all members active, mid-term
            Member[] memory ms = _realisticCluster(K, W, t0, rate, n);
            int256 netted = SwapFormulas.calculateBucketUnrealizedPnL(
                _aggBucket(ms, Types.RateType.BUY_FIXED), term, Types.RateType.BUY_FIXED,
                rate, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
            );
            int256 sum = 0;
            for (uint256 j = 0; j < K; j++) {
                sum += SwapFormulas.calculateBucketUnrealizedPnL(
                    _memberBucket(ms[j], Types.RateType.BUY_FIXED), term, Types.RateType.BUY_FIXED,
                    rate, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
                );
            }
            int256 res = netted - sum;
            uint256 absRes = res < 0 ? uint256(-res) : uint256(res);
            uint256 bucketNotional = n * K; // atoms of notional
            emit log_named_uint("interval(days)", W / 1 days);
            emit log_named_int("   fair residual (atoms)", res);
            emit log_named_uint("   fair residual (USDC 1e-2)", absRes / 10_000); // atoms(1e-6) -> cents
            emit log_named_uint("   as bps of bucket notional (1e-4bps)", (absRes * 10_000 * 10_000) / bucketNotional);
            emit log_named_uint("   x POOLED_DUST(1e4)", absRes / POOLED_DUST);
        }
    }


    function _accruedRes(Member[] memory ms, uint32 term, uint256 idx, uint256 nowT) internal view returns (int256) {
        int256 netted = SwapFormulas.calculateBucketUnrealizedPnL(
            _aggBucket(ms, Types.RateType.BUY_FIXED), term, Types.RateType.BUY_FIXED, 0, idx, 0, Types.RateConvention.Cumulative, true, true, nowT
        );
        int256 sum = 0;
        for (uint256 j = 0; j < ms.length; j++) {
            sum += SwapFormulas.calculateBucketUnrealizedPnL(
                _memberBucket(ms[j], Types.RateType.BUY_FIXED), term, Types.RateType.BUY_FIXED, 0, idx, 0, Types.RateConvention.Cumulative, true, true, nowT
            );
        }
        return netted - sum;
    }

    /// The soundness contract, factored so it runs identically at any swapTerm: the margined fair burn
    /// floor (fairNet − B) never over-values the true per-swap sum, and the accrued margin covers the
    /// accrued leak both directions. `rate` is the shared cluster rate (also the fair projection rate).
    function _assertMarginSound(Member[] memory ms, uint32 term, int256 rate, uint256 oracleIdx, uint256 nowT)
        internal
        view
    {
        Types.Bucket memory agg = _aggBucket(ms, Types.RateType.BUY_FIXED);
        int256 netted = SwapFormulas.calculateBucketUnrealizedPnL(
            agg, term, Types.RateType.BUY_FIXED, rate, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
        );
        int256 sum = 0;
        for (uint256 j = 0; j < ms.length; j++) {
            sum += SwapFormulas.calculateBucketUnrealizedPnL(
                _memberBucket(ms[j], Types.RateType.BUY_FIXED), term, Types.RateType.BUY_FIXED,
                rate, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
            );
        }
        (uint256 fm, uint256 am) = SwapFormulas.nettingMargin(agg, 0, 0);
        assertLe(netted - int256(fm), sum, "margined fair floor must be <= true fair sum");
        int256 accRes = _accruedRes(ms, term, oracleIdx, nowT);
        int256 absAcc = accRes < 0 ? -accRes : accRes;
        assertGe(int256(am), absAcc, "accruedMargin must cover the accrued leak (both directions)");
    }

    /// Fuzz body shared by the 90/180/365-day narrow-window entrypoints (linearized index, rates to
    /// 40% — beyond any nettable band, pure conservatism headroom). The widths the shipped bounds
    /// actually permit (E729 floor term/7 up to E704's term) are covered by
    /// testFuzz_nettingMargin_fullWidth on the compounding index path.
    function _fuzzMarginBody(
        uint32 term,
        uint256 maxW,
        uint256 K,
        uint256 W,
        uint256 rateWad,
        uint256 elapsedFrac,
        uint256 notional
    ) internal view {
        K = bound(K, 2, 16);
        W = bound(W, 1 hours, maxW);
        rateWad = bound(rateWad, 0.001e18, 0.40e18);
        notional = bound(notional, 1_000e6, 5_000_000e6);
        // No maturity straddle: earliest-entry elapsed = W + term·frac/100 must stay < term. With
        // frac ≤ 70% and maxW ≤ 30% of term (365d: 30d/365d ≈ 8%; 180d: 15d/180d ≈ 8%) this holds.
        // Deep-elapsed regime included: fraction of the REMAINING (term − W) span, so the oldest
        // member never straddles maturity for any W (live netted buckets reach ~99% elapsed —
        // where the accrued legs dominate and the exp/ln chain peaks).
        elapsedFrac = bound(elapsedFrac, 10, 99);
        uint256 t0 = 1_000_000;
        int256 rate = int256(rateWad);
        uint256 nowT = t0 + W + ((uint256(term) - W) * elapsedFrac) / 100;
        uint256 oracleIdx = RAY + RAY / 20;
        Member[] memory ms = _realisticCluster(K, W, t0, rate, notional);
        _assertMarginSound(ms, term, rate, oracleIdx, nowT);
    }


    /// Pin the rate-exponent of the fair leak: sweep rate at a fixed 7d interval. If residual ~doubles
    /// per rate-doubling it is LINEAR in rate (floating-leg linearization); if ~4x it is quadratic
    /// (compound convexity). idx growth is tied to `rate` here (as swaps actually arrive), so this is
    /// the COMBINED exponent keyed on the bucket's avg rate — exactly what a rate-keyed margin needs.
    function test_wideBucketResidual_rateExponent() public {
        uint256 t0 = 1_000_000;
        uint256 n = 2_500_000e6;
        uint256 K = 10;
        uint32 term = 90 days;
        uint256 W = 7 days;
        uint256 nowT = t0 + W + (uint256(term) - W) / 2;
        uint256 oracleIdx = RAY + RAY / 20;
        emit log_string("== fair leak vs rate @ 7d bucket (K=10, $2.5M): QUADRATIC (x4 per rate-doubling) ==");
        int256[4] memory rates = [int256(0.04e18), 0.08e18, 0.16e18, 0.32e18];
        for (uint256 i = 0; i < rates.length; i++) {
            int256 rate = rates[i];
            Member[] memory ms = _realisticCluster(K, W, t0, rate, n);
            int256 netted = SwapFormulas.calculateBucketUnrealizedPnL(
                _aggBucket(ms, Types.RateType.BUY_FIXED), term, Types.RateType.BUY_FIXED,
                rate, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
            );
            int256 sum = 0;
            for (uint256 j = 0; j < K; j++) {
                sum += SwapFormulas.calculateBucketUnrealizedPnL(
                    _memberBucket(ms[j], Types.RateType.BUY_FIXED), term, Types.RateType.BUY_FIXED,
                    rate, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
                );
            }
            emit log_named_int("rate(1e16=1pct)", rate / 1e16);
            emit log_named_int("   fair residual (atoms)", netted - sum);
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  ASSERTING GUARD: the shipped SwapFormulas.nettingMargin must cover the measured fair leak, and
    //  the margined burn floor (fairNet − B) must never exceed the true per-swap sum. This is the
    //  soundness contract the danger gate relies on for wide Cumulative buckets.
    // ─────────────────────────────────────────────────────────────────────────
    function test_nettingMargin_coversFairLeak() public {
        uint256 t0 = 1_000_000;
        uint256 n = 250_000e6;
        uint256 K = 10;
        uint32 term = 90 days;
        uint256 oracleIdx = RAY + RAY / 20;
        uint256[4] memory Ws = [uint256(1 days), 3 days, 5 days, 7 days];
        int256[4] memory rates = [int256(0.04e18), 0.08e18, 0.16e18, 0.32e18];
        for (uint256 a = 0; a < Ws.length; a++) {
            for (uint256 c = 0; c < rates.length; c++) {
                uint256 W = Ws[a];
                int256 rate = rates[c];
                uint256 nowT = t0 + W + (uint256(term) - W) / 2;
                Member[] memory ms = _realisticCluster(K, W, t0, rate, n);
                Types.Bucket memory agg = _aggBucket(ms, Types.RateType.BUY_FIXED);
                int256 netted = SwapFormulas.calculateBucketUnrealizedPnL(
                    agg, term, Types.RateType.BUY_FIXED, rate, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
                );
                int256 sum = 0;
                for (uint256 j = 0; j < K; j++) {
                    sum += SwapFormulas.calculateBucketUnrealizedPnL(
                        _memberBucket(ms[j], Types.RateType.BUY_FIXED), term, Types.RateType.BUY_FIXED,
                        rate, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
                    );
                }
                (uint256 fm, uint256 am) = SwapFormulas.nettingMargin(agg, 0, 0);
                int256 absRes = netted - sum < 0 ? sum - netted : netted - sum;
                // FAIR: margin covers the leak; the margined burn floor never over-values (theft-free).
                assertGe(int256(fm), absRes, "fairMargin must cover the measured fair leak");
                assertLe(netted - int256(fm), sum, "margined fair floor must be <= true fair sum");
                // ACCRUED (mint/burn): accruedMargin must cover the accrued leak BOTH directions, so the
                // mint upper (accNet + am) never under-values and the accrued burn (accNet - am) never over-values.
                int256 accRes = _accruedRes(ms, term, oracleIdx, nowT);
                int256 absAcc = accRes < 0 ? -accRes : accRes;
                assertGe(int256(am), absAcc, "accruedMargin must cover the accrued leak (both directions)");
            }
        }
    }

    /// Deterministic soundness + measurement at the LONG terms (180d, 365d) on narrow-side widths.
    /// Asserts the margin holds and logs the fair leak vs the margin it charges, so the bucket
    /// spread at these terms is visible, not just implied by the fuzz. All widths here sit BELOW
    /// the E729 interval floor (term/7 = ~25.7d / ~52d) — narrow-side stress; the reachable wide
    /// widths are covered by test_nettingMargin_fullReachableWidth and the full-width fuzz.
    function test_nettingMargin_longTerms() public {
        uint256 t0 = 1_000_000;
        uint256 n = 250_000e6; // K=10 -> $2.5M bucket
        uint256 K = 10;
        int256 rate = 0.16e18; // worst realistic narrow-band rate
        uint256 oracleIdx = RAY + RAY / 20;
        uint32[2] memory terms = [uint32(180 days), uint32(365 days)];
        // Per term: 1d, then two mid widths (7d/14d for 180d, 15d/30d for 365d).
        uint256[3][2] memory Ws = [[uint256(1 days), 7 days, 14 days], [uint256(1 days), 15 days, 30 days]];
        for (uint256 t = 0; t < terms.length; t++) {
            uint32 term = terms[t];
            emit log_named_uint("== term(days) ==", uint256(term) / 1 days);
            for (uint256 i = 0; i < 3; i++) {
                uint256 W = Ws[t][i];
                uint256 nowT = t0 + W + (uint256(term) - W) / 2; // all members active, mid-term
                Member[] memory ms = _realisticCluster(K, W, t0, rate, n);
                // The soundness contract must hold at every one of these points.
                _assertMarginSound(ms, term, rate, oracleIdx, nowT);
                // Surface the numbers: actual fair leak, and the margin the pool charges to cover it.
                Types.Bucket memory agg = _aggBucket(ms, Types.RateType.BUY_FIXED);
                int256 netted = SwapFormulas.calculateBucketUnrealizedPnL(
                    agg, term, Types.RateType.BUY_FIXED, rate, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
                );
                int256 sum = 0;
                for (uint256 j = 0; j < K; j++) {
                    sum += SwapFormulas.calculateBucketUnrealizedPnL(
                        _memberBucket(ms[j], Types.RateType.BUY_FIXED), term, Types.RateType.BUY_FIXED,
                        rate, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
                    );
                }
                (uint256 fm,) = SwapFormulas.nettingMargin(agg, 0, 0);
                int256 res = netted - sum;
                uint256 absRes = res < 0 ? uint256(-res) : uint256(res);
                emit log_named_uint("  interval(days)", W / 1 days);
                emit log_named_int("     fair leak (atoms)", res);
                emit log_named_uint("     fair margin charged (atoms)", fm);
                emit log_named_uint("     margin/leak headroom (x100)", absRes == 0 ? 0 : fm * 100 / absRes);
            }
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  FULL-WIDTH coverage: the margins validated at the widths the shipped bounds ACTUALLY permit.
    //  E729 floors bucketInterval at term/MAX_ACTIVE_WINDOWS(7) and E704 caps it at term itself, so a
    //  reachable bucket window W runs up to the full swapTerm — far past the 14-30d the legacy fuzz
    //  stressed (whose comments cited the obsolete term/24 ceiling). The fuzz floor below stays at
    //  term/10 — a strict SUPERSET of the reachable [term/7, term], deliberate over-coverage so a
    //  future MAX_ACTIVE_WINDOWS bump inside [7, 10] needs no re-fit. Two upgrades over _realisticCluster:
    //    - COMPOUNDING index path (idx = RAY·exp(rate·dt/YEAR)) — real Cumulative indices compound; the
    //      linearized path understates the index curvature the harmonic mean must absorb at large rate·W.
    //    - BIMODAL arrivals (half at t0, half at t0+W) — maximizes Var(t) ≈ (W/2)², the margin's driver;
    //      uniform arrivals only reach Var(t) ≈ W²/12.
    //  Fee spread is included (members differ in utilFee) since fee-heterogeneous buckets net in prod.
    //  Oracle index is PATH-CONSISTENT (same compounding curve at nowT), keeping the Cumulative
    //  monotonicity invariant entryIdx ≤ oracleIdx that a real market provides.
    // ─────────────────────────────────────────────────────────────────────────

    /// K members on a compounding index path over [t0, t0+W]; bimodal or uniform arrivals; per-member
    /// utilFee wiggle (±20% of the 0.5% base, band-preserving).
    function _compoundCluster(uint256 K, uint256 W, uint256 t0, int256 rate, uint256 notional, bool bimodal)
        internal
        pure
        returns (Member[] memory ms)
    {
        ms = new Member[](K);
        for (uint256 i = 0; i < K; i++) {
            uint256 dt;
            if (bimodal) {
                dt = i < K / 2 ? 0 : W;
            } else {
                dt = K == 1 ? 0 : (W * i) / (K - 1);
            }
            ms[i] = Member({
                notional: notional,
                baseRate: rate,
                utilFee: 0.004e18 + (i % 3) * 0.001e18, // 0.4-0.6% spread: fee-heterogeneous, in-band
                riskPremium: 0.001e18,
                entryTime: t0 + dt,
                entryIndex: _idxAt(rate, dt)
            });
        }
    }

    /// Compounding Cumulative index at elapsed `dt` on a constant-rate path: RAY·exp(rate·dt/YEAR).
    function _idxAt(int256 rate, uint256 dt) internal pure returns (uint256) {
        int256 u = int256(Math.mulDiv(uint256(rate), dt, SECONDS_IN_YEAR));
        return Math.mulDiv(RAY, uint256(FixedPointMathLib.expWad(u)), WAD);
    }

    /// Deterministic full-width grid: terms × {term/10 (sub-floor; the E729 floor is term/7),
    /// term/3, term/2, term} × {uniform, bimodal} × band-reachable rates. Asserts the soundness
    /// contract at every point and logs the headroom.
    function test_nettingMargin_fullReachableWidth() public {
        uint256 t0 = 1_000_000;
        uint256 n = 250_000e6;
        uint256 K = 10;
        uint32[2] memory terms = [uint32(90 days), uint32(365 days)];
        int256[2] memory rates = [int256(0.04e18), 0.16e18]; // low/high narrow-band interior
        for (uint256 t = 0; t < terms.length; t++) {
            uint32 term = terms[t];
            uint256[4] memory Ws =
                [uint256(term) / 10, uint256(term) / 3, uint256(term) / 2, uint256(term)];
            emit log_named_uint("== term(days) ==", uint256(term) / 1 days);
            for (uint256 i = 0; i < 4; i++) {
                for (uint256 c = 0; c < rates.length; c++) {
                    for (uint256 shape = 0; shape < 2; shape++) {
                        uint256 W = Ws[i];
                        int256 rate = rates[c];
                        // Mid-life of the REMAINING span: every member active (earliest elapsed < term).
                        uint256 nowT = t0 + W + (uint256(term) - W) / 2;
                        Member[] memory ms = _compoundCluster(K, W, t0, rate, n, shape == 1);
                        uint256 oracleIdx = _idxAt(rate, nowT - t0);
                        _assertMarginSound(ms, term, rate, oracleIdx, nowT);
                        if (c == 1 && shape == 1) {
                            Types.Bucket memory agg = _aggBucket(ms, Types.RateType.BUY_FIXED);
                            (uint256 fm,) = SwapFormulas.nettingMargin(agg, 0, 0);
                            int256 netted = SwapFormulas.calculateBucketUnrealizedPnL(
                                agg, term, Types.RateType.BUY_FIXED, rate, oracleIdx, 0,
                                Types.RateConvention.Cumulative, false, false, nowT
                            );
                            int256 sum = 0;
                            for (uint256 j = 0; j < K; j++) {
                                sum += SwapFormulas.calculateBucketUnrealizedPnL(
                                    _memberBucket(ms[j], Types.RateType.BUY_FIXED), term, Types.RateType.BUY_FIXED,
                                    rate, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
                                );
                            }
                            int256 res = netted - sum;
                            uint256 absRes = res < 0 ? uint256(-res) : uint256(res);
                            emit log_named_uint("  W(days) [bimodal, 16%]", W / 1 days);
                            emit log_named_int("     fair leak (atoms)", res);
                            emit log_named_uint("     fair margin (atoms)", fm);
                            emit log_named_uint("     headroom (x100)", absRes == 0 ? 0 : fm * 100 / absRes);
                        }
                    }
                }
            }
        }
    }

    /// Full-width fuzz: W up to the whole swapTerm, compounding index, uniform AND bimodal shapes, fee
    /// spread. Rate is bounded to the netting-reachable region (bands 1..9: lpRate ≤ 18%; base ≤ ~17.4%
    /// after the fee fold) plus small headroom — rates beyond band 9 can NEVER net (open-cap bracket), so
    /// the margin owes no coverage there.
    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_nettingMargin_fullWidth(
        uint256 termIdx,
        uint256 K,
        uint256 W,
        uint256 rateWad,
        uint256 elapsedFrac,
        uint256 notional,
        bool bimodal
    ) public view {
        uint32[3] memory terms = [uint32(90 days), uint32(180 days), uint32(365 days)];
        uint32 term = terms[bound(termIdx, 0, 2)];
        K = bound(K, 2, 16);
        W = bound(W, uint256(term) / 10, uint256(term)); // superset of E729 floor (term/7) .. E704 max
        rateWad = bound(rateWad, 0.001e18, 0.20e18);
        notional = bound(notional, 1_000e6, 5_000_000e6);
        elapsedFrac = bound(elapsedFrac, 5, 90); // of the REMAINING (term − W) span: no straddle for any W
        uint256 t0 = 1_000_000;
        int256 rate = int256(rateWad);
        uint256 nowT = t0 + W + ((uint256(term) - W) * elapsedFrac) / 100;
        Member[] memory ms = _compoundCluster(K, W, t0, rate, notional, bimodal);
        _assertMarginSound(ms, term, rate, _idxAt(rate, nowT - t0), nowT);
    }

    /// Fuzz the margin's coverage across K / interval / rate / elapsed / notional. The C=2 headroom must
    /// hold everywhere the deterministic grid does not pin (esp. elapsed fraction and member count).
    function testFuzz_nettingMargin_covers(
        uint256 K,
        uint256 W,
        uint256 rateWad,
        uint256 elapsedFrac,
        uint256 notional
    ) public view {
        // 90d term, narrow-window regime (to 14d) at rates past band 9 (to 40%) — the high-rate
        // conservatism band. Full reachable widths live in testFuzz_nettingMargin_fullWidth.
        _fuzzMarginBody(90 days, 14 days, K, W, rateWad, elapsedFrac, notional);
    }

    /// Same soundness contract at a 180-day term, narrow-window regime (to 15d), rates to 40%.
    function testFuzz_nettingMargin_covers_180d(
        uint256 K,
        uint256 W,
        uint256 rateWad,
        uint256 elapsedFrac,
        uint256 notional
    ) public view {
        _fuzzMarginBody(180 days, 15 days, K, W, rateWad, elapsedFrac, notional);
    }

    /// Same soundness contract at a 365-day term, narrow-window regime (to 30d), rates to 40%.
    /// The margin formula is term-independent, so this confirms no long-term regression.
    function testFuzz_nettingMargin_covers_365d(
        uint256 K,
        uint256 W,
        uint256 rateWad,
        uint256 elapsedFrac,
        uint256 notional
    ) public view {
        _fuzzMarginBody(365 days, 30 days, K, W, rateWad, elapsedFrac, notional);
    }

    //  Fuzz: max |residual| across index spread / K / notional / rate / elapsed / index move
    // ─────────────────────────────────────────────────────────────────────────

    function testFuzz_indexResidual(
        uint256 K,
        uint256 deltaBps,
        uint256 notional,
        uint256 rateWad,
        uint256 elapsedFrac,
        uint256 idxMoveBps
    ) public {
        K = bound(K, 2, 16);
        deltaBps = bound(deltaBps, 0, 2000); // up to 20% index spread (far beyond any real interval) to expose the curve
        notional = bound(notional, 1_000e6, 5_000_000e6);
        rateWad = bound(rateWad, 0.011e18, 0.155e18); // interior narrow bands
        elapsedFrac = bound(elapsedFrac, 1, 99);
        idxMoveBps = bound(idxMoveBps, 0, 30_000); // current index up to +300% vs entry base

        uint256 t0 = 1_000_000;
        uint256 nowT = t0 + (uint256(DEFAULT_SWAP_TERM) * elapsedFrac) / 100;
        uint256 curIdx = RAY + (RAY * idxMoveBps) / 10_000;
        // current index must be >= the highest entry index for a valid (grown) Cumulative state
        uint256 hi = RAY + (RAY * deltaBps) / 10_000;
        if (curIdx < hi) curIdx = hi;

        Member[] memory ms = _indexSpread(K, deltaBps, t0, int256(rateWad), notional);

        (int256 nA, int256 sA) = _residual(ms, Types.RateType.BUY_FIXED, true, true, 0, curIdx, nowT);
        (int256 nF, int256 sF) = _residual(ms, Types.RateType.BUY_FIXED, false, false, int256(rateWad), curIdx, nowT);

        // Homogeneous index ⇒ only aggregation rounding (O(K) atoms), no heterogeneity residual.
        if (deltaBps == 0) {
            assertApproxEqAbs(nA, sA, 100, "fuzz: homogeneous accrued residual must be rounding-dust only");
            assertApproxEqAbs(nF, sF, 100, "fuzz: homogeneous fair residual must be rounding-dust only");
        }
        // Hard bound: across the whole swept space (index spread up to 20%, index move up to +300%,
        // K up to 16), the netting residual stays dust-scale.
        assertLt(nA - sA < 0 ? sA - nA : nA - sA, int256(POOLED_DUST), "fuzz: accrued residual must be dust");
        assertLt(nF - sF < 0 ? sF - nF : nF - sF, int256(POOLED_DUST), "fuzz: fair residual must be dust");
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Sign check: is the FAIR (burn-floor) netting residual always ≤ dust (conservative)?
    //  Burn uses the LOWER bound, so netted ≤ true (residual ≤ 0) is the SAFE direction. If the residual can
    //  rise materially above 0 for some config, netting over-values the floor and the fair leg needs a margin.
    // ─────────────────────────────────────────────────────────────────────────

    function testFuzz_fairResidual_signCheck(
        uint256 rtSel,
        uint256 rateWad,
        uint256 idxMoveBps,
        uint256 Wsecs,
        uint256 K,
        uint256 notional
    ) public {
        Types.RateType rt = rtSel % 2 == 0 ? Types.RateType.BUY_FIXED : Types.RateType.BUY_FLOATING;
        rateWad = bound(rateWad, 0.011e18, 0.155e18);
        idxMoveBps = bound(idxMoveBps, 0, 30_000);
        Wsecs = bound(Wsecs, 3600, uint256(DEFAULT_SWAP_TERM) - 3600); // interval < swapTerm
        K = bound(K, 2, 16);
        notional = bound(notional, 1_000e6, 5_000_000e6);

        uint256 t0 = 1_000_000;
        uint256 nowT = t0 + Wsecs + (uint256(DEFAULT_SWAP_TERM) - Wsecs) / 2;
        Member[] memory ms = _realisticCluster(K, Wsecs, t0, int256(rateWad), notional);
        uint256 curIdx = ms[K - 1].entryIndex + (RAY * idxMoveBps) / 10_000; // ≥ every entry index

        (int256 nF, int256 sF) = _residual(ms, rt, false, false, int256(rateWad), curIdx, nowT);
        int256 fairRes = nF - sF;
        emit log_named_int("fair residual (netted - sum)", fairRes);
        // FINDING: the fair residual is NOT one-directional — it can be POSITIVE (netted above the true sum),
        // i.e. netting can OVER-value the burn floor (unsafe direction). So the fair leg needs an explicit
        // conservative margin (not merely a tax); "already conservative" does not hold. Bounded here — no blowup.
        int256 fairAbs = fairRes < 0 ? -fairRes : fairRes;
        assertLt(fairAbs, int256(1e8), "fair netting residual is bounded (magnitude, both directions)");
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Convention coverage: does the harmonic index aggregation bite SpotRate / SpotCompoundRate?
    //  (SwapFormulas.sol:793 notes SpotRate is additive in CRT ⇒ harmonic is a systematic bias there.)
    // ─────────────────────────────────────────────────────────────────────────

    function _convName(Types.RateConvention c) internal pure returns (string memory) {
        if (c == Types.RateConvention.Cumulative) return "Cumulative";
        if (c == Types.RateConvention.SpotRate) return "SpotRate";
        return "SpotCompoundRate";
    }

    function _reportConv(Member[] memory ms, uint256 nowT, int256 rate) internal {
        Types.RateConvention[3] memory convs =
            [Types.RateConvention.Cumulative, Types.RateConvention.SpotRate, Types.RateConvention.SpotCompoundRate];
        for (uint256 i = 0; i < 3; i++) {
            bool cmp = convs[i] == Types.RateConvention.Cumulative; // BUY_FIXED here; compound only for Cumulative
            (int256 nA, int256 sA) = _residualC(ms, Types.RateType.BUY_FIXED, true, cmp, 0, RAY + RAY / 20, nowT, convs[i]);
            (int256 nF, int256 sF) =
                _residualC(ms, Types.RateType.BUY_FIXED, false, false, rate, RAY + RAY / 20, nowT, convs[i]);
            emit log_named_string("convention", _convName(convs[i]));
            emit log_named_int("   accrued residual (atoms)", nA - sA);
            emit log_named_int("   fair residual (atoms)   ", nF - sF);
        }
    }

    /// Isolated INDEX heterogeneity (identical entry times) — exposes the pure harmonic-mean bias per convention.
    function test_convention_isolatedIndex() public {
        uint256 t0 = 1_000_000;
        uint256 nowT = t0 + DEFAULT_SWAP_TERM / 2;
        emit log_string("== isolated index residual (4% index spread, identical entry times), by convention ==");
        Member[] memory ms = _indexSpread(8, 400, t0, 0.05e18, 250_000e6);
        _reportConv(ms, nowT, 0.05e18);
    }

    /// Full realistic cluster (time + index) over a 6h interval — the residual a real multi-convention book carries.
    function test_convention_realisticCluster() public {
        uint256 t0 = 1_000_000;
        uint256 W = 6 * 3600;
        uint256 nowT = t0 + W + (DEFAULT_SWAP_TERM - W) / 2;
        emit log_string("== full-cluster residual (6h interval), by convention ==");
        Member[] memory ms = _realisticCluster(8, W, t0, 0.05e18, 250_000e6);
        _reportConv(ms, nowT, 0.05e18);
    }

    /// WIDE-bucket sweep by convention: realistic time+index cluster at the intervals we actually want to ship
    /// (1d..30d), long 365d term so all are mid-term, worst realistic narrow-band rate (16%). This isolates
    /// the SpotRate/SpotCompound harmonic-index leak vs the Cumulative baseline in the regime that matters.
    function test_convention_wideBucketSweep() public {
        uint256 t0 = 1_000_000;
        uint32 term = 365 days;
        uint256 n = 250_000e6; // K=10 -> $2.5M bucket
        int256 rate = 0.16e18;
        uint256 oracleIdx = RAY + RAY / 20;
        uint256[4] memory Ws = [uint256(1 days), 7 days, 15 days, 30 days];
        Types.RateConvention[3] memory convs =
            [Types.RateConvention.Cumulative, Types.RateConvention.SpotRate, Types.RateConvention.SpotCompoundRate];
        emit log_string("== WIDE-bucket fair residual by convention (BUY_FIXED 16%, K=10, $2.5M, term=365d) ==");
        for (uint256 a = 0; a < Ws.length; a++) {
            uint256 W = Ws[a];
            uint256 nowT = t0 + W + (uint256(term) - W) / 2;
            Member[] memory ms = _realisticCluster(10, W, t0, rate, n);
            emit log_named_uint("interval(days)", W / 1 days);
            for (uint256 c = 0; c < 3; c++) {
                bool cmp = convs[c] == Types.RateConvention.Cumulative;
                int256 netted = SwapFormulas.calculateBucketUnrealizedPnL(
                    _aggBucketT(ms, term), term, Types.RateType.BUY_FIXED, rate, oracleIdx, 0, convs[c], false, cmp, nowT
                );
                int256 sum = 0;
                for (uint256 j = 0; j < ms.length; j++) {
                    sum += SwapFormulas.calculateBucketUnrealizedPnL(
                        _memberBucket(ms[j], Types.RateType.BUY_FIXED), term, Types.RateType.BUY_FIXED, rate, oracleIdx, 0, convs[c], false, cmp, nowT
                    );
                }
                int256 res = netted - sum;
                uint256 absRes = res < 0 ? uint256(-res) : uint256(res);
                emit log_named_string("   convention", _convName(convs[c]));
                emit log_named_int("      fair residual (atoms)", res);
                emit log_named_uint("      fair residual (USDC 1e-2)", absRes / 10_000);
                emit log_named_uint("      as bps of notional (1e-4bps)", (absRes * 10_000 * 10_000) / (n * ms.length));
                emit log_named_uint("      x POOLED_DUST(1e4)", absRes / POOLED_DUST);
            }
        }
    }

    /// _aggBucket ignoring rateType override needed for the term-scoped sweep (BUY_FIXED only).
    function _aggBucketT(Member[] memory ms, uint32) internal pure returns (Types.Bucket memory) {
        return _aggBucket(ms, Types.RateType.BUY_FIXED);
    }

    /// DECISIVE: does the convention-blind nettingMargin cover the SPOT fair residual across the whole
    /// space, INCLUDING the high-rate corner where the harmonic-index bias (zero for Cumulative, nonzero
    /// for Spot) is largest? If yes at every fuzz point, arithmetic-mean netting is NOT required for
    /// soundness — the shipped margin already contains the Spot leak. `convSel` picks SpotRate/SpotCompound.
    function _fuzzSpotMarginBody(uint256 convSel, uint256 K, uint256 W, uint256 rateWad, uint256 elapsedFrac, uint256 notional)
        internal
    {
        Types.RateConvention conv =
            convSel % 2 == 0 ? Types.RateConvention.SpotRate : Types.RateConvention.SpotCompoundRate;
        uint32 term = 365 days;
        K = bound(K, 2, 16);
        // ALL-ACTIVE netting domain, at widths past the E729 floor (term/7) up to a day inside
        // E704's term cap. W == term is excluded as unreachable for a NETTED bucket: it forces
        // either a member past maturity (expired-unsettled — E415 blocks mint/burn; views take the
        // documented bracket-bounded approximation) or a member entering AT the valuation instant
        // whose fuzzed entry index contradicts the live oracle snapshot (production entries record
        // the current index, E728-guarded). Measured at that corner the "residual" is exactly
        // n_young·(entryIdx − oracleIdx) — an artifact of the impossible state, not a netting leak.
        W = bound(W, 1 hours, uint256(term) - 1 days);
        rateWad = bound(rateWad, 0.001e18, 0.40e18); // include the 40% rate corner (worst harmonic bias)
        // Deep-elapsed regime included: fraction of the REMAINING (term − W) span, so the oldest
        // member never straddles maturity for any W (live netted buckets reach ~99% elapsed —
        // where the accrued legs dominate and the exp/ln chain peaks).
        elapsedFrac = bound(elapsedFrac, 10, 99);
        notional = bound(notional, 1_000e6, 5_000_000e6);
        uint256 t0 = 1_000_000;
        int256 rate = int256(rateWad);
        uint256 nowT = t0 + W + ((uint256(term) - W) * elapsedFrac) / 100;
        uint256 oracleIdx = RAY + RAY / 20;
        Member[] memory ms = _realisticCluster(K, W, t0, rate, notional);
        Types.Bucket memory agg = _aggBucket(ms, Types.RateType.BUY_FIXED);
        int256 netted = SwapFormulas.calculateBucketUnrealizedPnL(
            agg, term, Types.RateType.BUY_FIXED, rate, oracleIdx, 0, conv, false, false, nowT
        );
        int256 sum = 0;
        for (uint256 j = 0; j < ms.length; j++) {
            sum += SwapFormulas.calculateBucketUnrealizedPnL(
                _memberBucket(ms[j], Types.RateType.BUY_FIXED), term, Types.RateType.BUY_FIXED, rate, oracleIdx, 0, conv, false, false, nowT
            );
        }
        (uint256 fm,) = SwapFormulas.nettingMargin(agg, 0, 0);
        int256 res = netted - sum;
        uint256 absRes = res < 0 ? uint256(-res) : uint256(res);
        // The convention-blind margin (now carrying the flat per-member floor) covers the Spot leak strictly,
        // and the margined burn floor never over-values the true per-swap sum — the same soundness contract
        // Cumulative gets, across the whole space including the 40% rate corner and full-term-wide buckets.
        assertGe(fm, absRes, "nettingMargin must cover the SPOT fair leak");
        assertLe(netted - int256(fm), sum, "margined SPOT fair floor must be <= true fair sum");
    }

    function testFuzz_spotMargin_covers_spotRate(uint256 K, uint256 W, uint256 rateWad, uint256 elapsedFrac, uint256 notional) public {
        _fuzzSpotMarginBody(0, K, W, rateWad, elapsedFrac, notional);
    }

    function testFuzz_spotMargin_covers_spotCompound(uint256 K, uint256 W, uint256 rateWad, uint256 elapsedFrac, uint256 notional) public {
        _fuzzSpotMarginBody(1, K, W, rateWad, elapsedFrac, notional);
    }

    /// SPOTRATE EXACTNESS (the arithmetic-moment payoff): with weightedEntryIndex the netted SpotRate
    /// ACCRUED mark equals Σ per-member marks to mulDiv rounding dust — within the margin's 64/member
    /// floor budget — across SIMULTANEOUS time+index+rate+fee heterogeneity, BOTH rate types (fees
    /// ride the fixed leg for BUY_FIXED and the float leg for BUY_FLOATING), and a CONTINUOUS oracle
    /// range [RAY/2, 2·RAY] covering deep falls (negative realized rates pull the oracle BELOW every
    /// entry index; legal for SpotRate). The fair mark's only residual is avgEntryTime flooring on
    /// the projected float leg (the fixed leg's elapsed cancels across accrued+remaining), inside
    /// the margin's linear tail — vs the old harmonic-bias fair residual of O(W²·rate²), orders of
    /// magnitude larger at wide buckets. elapsedFrac stays inside the all-active region: buckets
    /// straddling or past maturity never reach netting (straddle guard + E415 flush).
    function testFuzz_spotRateNetting_exact(
        uint256 K,
        uint256 W,
        uint256 rateWad,
        uint256 elapsedFrac,
        uint256 notional,
        uint256 idxSeed,
        bool floatSide
    ) public {
        uint32 term = 365 days;
        K = bound(K, 2, 16);
        W = bound(W, 1 hours, uint256(term) - 1 days); // all-active domain — see _fuzzSpotMarginBody's W bound
        rateWad = bound(rateWad, 0.001e18, 0.40e18);
        // Deep-elapsed regime included: fraction of the REMAINING (term − W) span, so the oldest
        // member never straddles maturity for any W (live netted buckets reach ~99% elapsed —
        // where the accrued legs dominate and the exp/ln chain peaks).
        elapsedFrac = bound(elapsedFrac, 10, 99);
        notional = bound(notional, 1_000e6, 5_000_000e6);
        uint256 t0 = 1_000_000;
        uint256 nowT = t0 + W + ((uint256(term) - W) * elapsedFrac) / 100;
        uint256 oracleIdx = bound(idxSeed, RAY / 2, 2 * RAY);
        Types.RateType rt = floatSide ? Types.RateType.BUY_FLOATING : Types.RateType.BUY_FIXED;
        Member[] memory ms = _realisticCluster(K, W, t0, int256(rateWad), notional);
        // Full-dims heterogeneity: perturb each member's rate and fee off the cluster base.
        for (uint256 j = 0; j < ms.length; j++) {
            ms[j].baseRate += int256(j * 0.001e18);
            ms[j].utilFee = j * 0.0002e18;
        }
        Types.Bucket memory agg = _aggBucket(ms, rt);
        Types.RateConvention sr = Types.RateConvention.SpotRate;

        int256 nettedAcc = SwapFormulas.calculateBucketUnrealizedPnL(
            agg, term, rt, 0, oracleIdx, 0, sr, true, false, nowT
        );
        int256 nettedFair = SwapFormulas.calculateBucketUnrealizedPnL(
            agg, term, rt, int256(rateWad), oracleIdx, 0, sr, false, false, nowT
        );
        int256 sumAcc = 0;
        int256 sumFair = 0;
        for (uint256 j = 0; j < ms.length; j++) {
            Types.Bucket memory one = _memberBucket(ms[j], rt);
            sumAcc += SwapFormulas.calculateBucketUnrealizedPnL(
                one, term, rt, 0, oracleIdx, 0, sr, true, false, nowT
            );
            sumFair += SwapFormulas.calculateBucketUnrealizedPnL(
                one, term, rt, int256(rateWad), oracleIdx, 0, sr, false, false, nowT
            );
        }
        (uint256 fm, uint256 am) = SwapFormulas.nettingMargin(agg, 0, 0);
        uint256 absAcc = SwapFormulas.abs(nettedAcc - sumAcc);
        uint256 absFair = SwapFormulas.abs(nettedFair - sumFair);
        assertLe(absAcc, uint256(agg.memberCount) * 64, "SpotRate accrued netting exact to rounding dust");
        assertLe(absAcc, am, "accruedMargin covers the SpotRate accrued residual");
        assertLe(absFair, fm, "fairMargin covers the SpotRate fair residual");
        assertLe(nettedFair - int256(fm), sumFair, "margined SpotRate fair floor <= true fair sum");
    }

    /// SPOTCOMPOUND EXACTNESS (the log-moment payoff): with weightedLnIndex the netted SpotCompound
    /// ACCRUED mark equals Σ per-member marks to the exp/ln quantization budget — the margin's
    /// 64/member atoms plus the notional-proportional term (WAD-log ulps scale with the payment,
    /// unlike the RAY-quantized moments) — across the same simultaneous heterogeneity, BOTH rate
    /// types, a continuous oracle range, and entry indices BELOW INITIAL (negative realized rates,
    /// legal for perp-funding-style SpotCompound markets; exercises the signed moment's negative
    /// branch). Fair-mark residual structure matches SpotRate (elapsed cancellation on the fixed
    /// leg; avgEntryTime flooring on the projected float leg, inside the margin's linear tail).
    function testFuzz_spotCompoundNetting_exact(
        uint256 K,
        uint256 W,
        uint256 rateWad,
        uint256 elapsedFrac,
        uint256 notional,
        uint256 idxSeed,
        bool floatSide,
        bool lowIndexRegime
    ) public {
        uint32 term = 365 days;
        K = bound(K, 2, 16);
        W = bound(W, 1 hours, uint256(term) - 1 days); // all-active domain — see _fuzzSpotMarginBody's W bound
        rateWad = bound(rateWad, 0.001e18, 0.40e18);
        // Deep-elapsed regime included: fraction of the REMAINING (term − W) span, so the oldest
        // member never straddles maturity for any W (live netted buckets reach ~99% elapsed —
        // where the accrued legs dominate and the exp/ln chain peaks).
        elapsedFrac = bound(elapsedFrac, 10, 99);
        notional = bound(notional, 1_000e6, 5_000_000e6);
        uint256 t0 = 1_000_000;
        uint256 nowT = t0 + W + ((uint256(term) - W) * elapsedFrac) / 100;
        uint256 oracleIdx = bound(idxSeed, RAY / 2, 2 * RAY);
        Types.RateType rt = floatSide ? Types.RateType.BUY_FLOATING : Types.RateType.BUY_FIXED;
        Member[] memory ms = _realisticCluster(K, W, t0, int256(rateWad), notional);
        for (uint256 j = 0; j < ms.length; j++) {
            ms[j].baseRate += int256(j * 0.001e18);
            ms[j].utilFee = j * 0.0002e18;
            // Negative-log regime: entries below INITIAL (falling CRT before entry), heterogeneous.
            if (lowIndexRegime) ms[j].entryIndex = RAY / 2 + j * (RAY / 64);
        }
        Types.Bucket memory agg = _aggBucket(ms, rt);
        Types.RateConvention sc = Types.RateConvention.SpotCompoundRate;

        int256 nettedAcc = SwapFormulas.calculateBucketUnrealizedPnL(
            agg, term, rt, 0, oracleIdx, 0, sc, true, false, nowT
        );
        int256 nettedFair = SwapFormulas.calculateBucketUnrealizedPnL(
            agg, term, rt, int256(rateWad), oracleIdx, 0, sc, false, false, nowT
        );
        int256 sumAcc = 0;
        int256 sumFair = 0;
        for (uint256 j = 0; j < ms.length; j++) {
            Types.Bucket memory one = _memberBucket(ms[j], rt);
            sumAcc += SwapFormulas.calculateBucketUnrealizedPnL(
                one, term, rt, 0, oracleIdx, 0, sc, true, false, nowT
            );
            sumFair += SwapFormulas.calculateBucketUnrealizedPnL(
                one, term, rt, int256(rateWad), oracleIdx, 0, sc, false, false, nowT
            );
        }
        (uint256 fm, uint256 am) = SwapFormulas.nettingMargin(agg, 0, 0);
        uint256 dust = uint256(agg.memberCount) * 64 + Math.mulDiv(agg.lpNotional, 2048, WAD);
        uint256 absAcc = SwapFormulas.abs(nettedAcc - sumAcc);
        uint256 absFair = SwapFormulas.abs(nettedFair - sumFair);
        assertLe(absAcc, dust, "SpotCompound accrued netting exact to the exp/ln quantization budget");
        assertLe(absAcc, am, "accruedMargin covers the SpotCompound accrued residual");
        assertLe(absFair, fm, "fairMargin covers the SpotCompound fair residual");
        assertLe(nettedFair - int256(fm), sumFair, "margined SpotCompound fair floor <= true fair sum");
    }

    /// Boundary pins for the lnIndexMoment contribution itself — round-trip fuzzes compare the
    /// helper against itself and cannot catch a value-level regression (scale slip, wrong branch
    /// at the INITIAL boundary, a revert re-introduced near MIN_INDEX).
    function test_lnIndexMoment_boundaryPins() public {
        uint256 n = 1_000_000e6;
        // idx == INITIAL: contribution exactly 0 — the legitimate-zero value the presence-keying
        // design (eligibility on weightedInverseIndex) exists to accommodate.
        assertEq(SwapFormulas.lnIndexMoment(n, RAY), 0, "INITIAL entry contributes exactly zero");
        // Old brick region (MIN_INDEX, INITIAL/WAD]: naive lnWad(idx*WAD/INITIAL) reverts here.
        // Symmetric-ratio identity: the contribution equals the negated inverted-ratio log.
        int256 c = SwapFormulas.lnIndexMoment(n, 1e9);
        assertEq(
            c,
            -(int256(n) * FixedPointMathLib.lnWad(int256(Math.mulDiv(RAY, WAD, 1e9)))),
            "symmetric-ratio identity in the old brick region"
        );
        // Deepest admissible entry: total, negative, |log| ~ ln(1e-21) = -48.3543e18 per unit.
        int256 deep = SwapFormulas.lnIndexMoment(n, SwapFormulas.MIN_INDEX + 1);
        assertApproxEqRel(deep, -int256(n) * 48.35428695e18, 1e13, "MIN_INDEX-scale magnitude");
        // uint112 box-cap scale on the positive branch: ln(2^112/1e27) ~ 15.4627e18 per unit.
        int256 high = SwapFormulas.lnIndexMoment(n, type(uint112).max);
        assertApproxEqRel(high, int256(n) * 15.46269e18, 1e15, "uint112-cap-scale magnitude");
        // int256 headroom: a notional far beyond any real book times the deepest log stays checked-safe.
        SwapFormulas.lnIndexMoment(1e30, SwapFormulas.MIN_INDEX + 1);
    }

    /// CLIFF REGRESSION (deep-decay reconstruction): entries in (MIN_INDEX, 1e9] — the exact
    /// region lnIndexMoment un-bricked on the write side. Pre-fix, _geoMeanIndex fed expWad the
    /// NEGATIVE mean log, which returns 0 below -41.4465e18, collapsing the reconstruction to
    /// MIN_INDEX (up to ln(1000) ≈ 6.9 of float-leg error per unit notional). The symmetric
    /// reconstruction must keep netted-vs-sum within the integer-RAY quantization envelope
    /// (~lpNotional/minIdx) even here. Netting itself is floor-gated out of this regime
    /// (SPOT_COMPOUND_NETTING_INDEX_FLOOR); this path still prices bracket corners.
    function test_spotCompound_deepDecayRecon_noCliff() public {
        uint256 t0 = 1_000_000;
        Member[] memory ms = new Member[](2);
        // Same entry time isolates the index effect (covariance corrections vanish).
        ms[0] = Member(1_000_000e6, 0.05e18, 0, 0, t0, 8e8);
        ms[1] = Member(1_000_000e6, 0.05e18, 0, 0, t0, 9e8);
        uint256 nowT = t0 + 180 days;
        uint256 oracleIdx = 1e9;
        Types.RateConvention sc = Types.RateConvention.SpotCompoundRate;

        Types.Bucket memory agg = _aggBucket(ms, Types.RateType.BUY_FIXED);
        int256 nettedAcc = SwapFormulas.calculateBucketUnrealizedPnL(
            agg, 365 days, Types.RateType.BUY_FIXED, 0, oracleIdx, 0, sc, true, false, nowT
        );
        int256 sumAcc = 0;
        for (uint256 j = 0; j < 2; j++) {
            sumAcc += SwapFormulas.calculateBucketUnrealizedPnL(
                _memberBucket(ms[j], Types.RateType.BUY_FIXED), 365 days, Types.RateType.BUY_FIXED, 0, oracleIdx, 0, sc, true, false, nowT
            );
        }
        // Quantization envelope: the reconstructed index is an integer in RAY, so each side's log
        // error is <= ~1/idx; 4x covers netted + both member roundtrips with slack.
        uint256 envelope = uint256(agg.memberCount) * 64 + 4 * (agg.lpNotional / uint256(agg.minEntryIndex));
        assertLe(SwapFormulas.abs(nettedAcc - sumAcc), envelope, "deep-decay recon inside the integer-RAY envelope");
        // Teeth: the pre-fix cliff error was ~6.9x lpNotional — a million times this bound.
        assertLt(SwapFormulas.abs(nettedAcc - sumAcc), agg.lpNotional / 1e6, "no MIN_INDEX-collapse cliff");
    }

    /// DEEP-INDEX EXACTNESS: the SpotCompound netting fuzz across the FULL gate-admissible index
    /// range — entries from the netting index floor (1000x decay, the deepest indices the gate
    /// nets) to 1000x INITIAL compounding — where the standard dust budget must still hold. The
    /// main exactness fuzz never leaves [RAY/2, 2·RAY].
    function testFuzz_spotCompoundNetting_exact_deepIndexRegime(
        uint256 K,
        uint256 W,
        uint256 idxSeed,
        uint256 notional,
        bool floatSide,
        bool deepLow
    ) public {
        uint32 term = 365 days;
        K = bound(K, 2, 12);
        W = bound(W, 1 hours, uint256(term) - 1 days); // all-active domain — see _fuzzSpotMarginBody's W bound
        notional = bound(notional, 1_000e6, 5_000_000e6);
        uint256 base = deepLow
            ? bound(idxSeed, SwapFormulas.SPOT_COMPOUND_NETTING_INDEX_FLOOR, RAY / 100)
            : bound(idxSeed, 10 * RAY, 1000 * RAY);
        uint256 t0 = 1_000_000;
        // Half the remaining span (min 1h) keeps the OLDEST member strictly inside term at every W —
        // a fixed term/2 tail would push it past maturity for W > term/2 (an E415-gated state the
        // netted mark never prices; per-member elapsed clamps there while the aggregate's does not).
        uint256 tail = (uint256(term) - W) / 2;
        if (tail < 1 hours) tail = 1 hours;
        uint256 nowT = t0 + W + tail;
        uint256 oracleIdx = base + base / 3;
        Types.RateType rt = floatSide ? Types.RateType.BUY_FLOATING : Types.RateType.BUY_FIXED;
        Member[] memory ms = _realisticCluster(K, W, t0, 0.05e18, notional);
        for (uint256 j = 0; j < ms.length; j++) {
            ms[j].entryIndex = base + j * (base / 64); // heterogeneous, all >= base (gate-admissible)
        }
        Types.Bucket memory agg = _aggBucket(ms, rt);
        Types.RateConvention sc = Types.RateConvention.SpotCompoundRate;

        int256 nettedAcc = SwapFormulas.calculateBucketUnrealizedPnL(
            agg, term, rt, 0, oracleIdx, 0, sc, true, false, nowT
        );
        int256 nettedFair = SwapFormulas.calculateBucketUnrealizedPnL(
            agg, term, rt, 0.05e18, oracleIdx, 0, sc, false, false, nowT
        );
        int256 sumAcc = 0;
        int256 sumFair = 0;
        for (uint256 j = 0; j < ms.length; j++) {
            Types.Bucket memory one = _memberBucket(ms[j], rt);
            sumAcc += SwapFormulas.calculateBucketUnrealizedPnL(
                one, term, rt, 0, oracleIdx, 0, sc, true, false, nowT
            );
            sumFair += SwapFormulas.calculateBucketUnrealizedPnL(
                one, term, rt, 0.05e18, oracleIdx, 0, sc, false, false, nowT
            );
        }
        (uint256 fm, uint256 am) = SwapFormulas.nettingMargin(agg, 0, 0);
        uint256 dust = uint256(agg.memberCount) * 64 + Math.mulDiv(agg.lpNotional, 2048, WAD);
        assertLe(SwapFormulas.abs(nettedAcc - sumAcc), dust, "deep-regime accrued netting inside the dust budget");
        assertLe(SwapFormulas.abs(nettedAcc - sumAcc), am, "accruedMargin covers the deep-regime residual");
        assertLe(SwapFormulas.abs(nettedFair - sumFair), fm, "fairMargin covers the deep-regime fair residual");
        assertLe(nettedFair - int256(fm), sumFair, "margined fair floor <= true fair sum");
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Faithfulness guard: _memberBucket == the real Utils.addSwapToBucket bucket for one live buy.
    // ─────────────────────────────────────────────────────────────────────────

    function test_memberBucket_matchesRealAddSwap() public {
        bytes32 mkt = fixedMarketId;
        _supplyCollateral(makeAddr("nir-lp"), mkt, 50_000_000e6);

        uint256 t0 = block.timestamp;
        _advanceTime(600);
        swapCore.updateMarketRateIndex(mkt);
        bytes32 swapId = _buySwap(buyer1, mkt, 300_000e6);

        // Read the live swap position fields.
        (
            , // marketId
            , // userAddress
            , // settled
            , // isEarlyExit
            uint256 collateralBalance,
            uint256 notionalAmount,
            int256 baseRate,
            int256 swapRate,
            uint256 entryTimestamp,
            uint256 entryFloatingIndex,
            uint256 poolCollateralBacking,
            uint256 utilFee,
            uint256 riskPremium,
        ) = swapCore.swapPositions(swapId);
        swapRate; // silence unused

        Member memory m = Member({
            notional: notionalAmount,
            baseRate: baseRate,
            utilFee: utilFee,
            riskPremium: riskPremium,
            entryTime: entryTimestamp,
            entryIndex: entryFloatingIndex
        });
        Types.Bucket memory built = _memberBucket(m, Types.RateType.BUY_FIXED);
        // Match the real bucket's caps so the ±backing clamp is identical on both sides.
        built.totalBuyerCollateral = collateralBalance;
        built.totalPoolBacking = poolCollateralBacking;

        uint256 bId = Utils.getBucketId(entryTimestamp, baseRate, DEFAULT_BUCKET_INTERVAL, DEFAULT_NUM_BUCKETS, Types.RateConvention.Cumulative);
        Types.Bucket memory real = _bucketAt(mkt, bId);

        assertEq(built.lpNotional, real.lpNotional, "lpNotional");
        assertEq(built.weightedLpRate, real.weightedLpRate, "weightedLpRate");
        assertEq(built.weightedEntryTime, real.weightedEntryTime, "weightedEntryTime");
        assertEq(built.weightedInverseIndex, real.weightedInverseIndex, "weightedInverseIndex");
        assertEq(built.weightedUtilFee, real.weightedUtilFee, "weightedUtilFee");
        assertEq(built.weightedRiskPremium, real.weightedRiskPremium, "weightedRiskPremium");
        assertEq(built.weightedFeeTime, real.weightedFeeTime, "weightedFeeTime");
        assertEq(built.weightedRateSq, real.weightedRateSq, "weightedRateSq");
        assertEq(built.weightedRateTime, real.weightedRateTime, "weightedRateTime");
        assertEq(built.weightedTimeSq, real.weightedTimeSq, "weightedTimeSq");
        // weightedEntryIndex is maintained on EVERY convention now (it anchors the certified box
        // tightening), so it matches the builder's unconditional value. The log moment stays
        // per-convention (zero on Cumulative). Production-side fidelity of the Spot netting moments
        // is pinned by the moment-lifecycle tests (SpotRateConvention / SpotCompoundConvention).
        assertEq(built.weightedEntryIndex, real.weightedEntryIndex, "weightedEntryIndex (all conventions)");
        assertEq(real.weightedLnIndex, 0, "Cumulative carries no log index moment");
        assertEq(real.totalBuyerCollateral, collateralBalance, "totalBuyerCollateral");
        assertEq(real.totalPoolBacking, poolCollateralBacking, "totalPoolBacking");
        // Marks must agree too (the real bucket is single-member here).
        int256 markBuilt = _mark(built, Types.RateType.BUY_FIXED, true, true, 0, entryFloatingIndex + RAY / 50, t0 + DEFAULT_SWAP_TERM / 2);
        int256 markReal = _mark(real, Types.RateType.BUY_FIXED, true, true, 0, entryFloatingIndex + RAY / 50, t0 + DEFAULT_SWAP_TERM / 2);
        assertEq(markBuilt, markReal, "mark(built)==mark(real)");
    }

    // ── Decoupled-rate regime + pre-liquidation gate window (production-path regressions) ────
    //
    // Two soundness holes in the netted path, pinned here after the fix:
    // (1) nettingMargin's entry-rate base does not bound the fair cross-term when the projection
    //     or the realized index growth decouple from the cohort's entry rates (rates moved after
    //     entry); the covBound term (fairCrossTerm) must carry the coverage there.
    // (2) The gate's accrued leg must refuse a bucket whose worst loss sits in the pre-liquidation
    //     reward window [capPoolMin − reward, capPoolMin), where composeBounds charges liqExt —
    //     a netted burn must not dodge the reward slice.

    /// Cluster whose entry-index path grows at `pathRate` while members' fixed baseRate is `entryRate`.
    function _decoupledCluster(
        uint256 K,
        uint256 W,
        uint256 t0,
        int256 entryRate,
        int256 pathRate,
        uint256 notional
    ) internal pure returns (Member[] memory ms) {
        ms = new Member[](K);
        for (uint256 i = 0; i < K; i++) {
            uint256 dt = K == 1 ? 0 : (W * i) / (K - 1);
            uint256 idx = RAY + Math.mulDiv(RAY, uint256(pathRate) * dt, uint256(365 days) * WAD);
            ms[i] = Member({
                notional: notional,
                baseRate: entryRate,
                utilFee: 0.005e18,
                riskPremium: 0.001e18,
                entryTime: t0 + dt,
                entryIndex: idx
            });
        }
    }

    /// The DualCornerParams poolBounds would build for this aggregate (fresh boxes).
    function _dpOfAgg(
        Types.Bucket memory agg,
        Types.RateType rt,
        uint32 term,
        uint256 nowT,
        uint256 oracleIdx,
        int256 projRate,
        uint256 liqInc,
        Types.RateConvention conv
    ) internal pure returns (SwapFormulas.DualCornerParams memory dp) {
        dp.notional = agg.lpNotional;
        dp.rLo = agg.minLpRate;
        dp.rHi = agg.maxLpRate;
        dp.iLo = agg.minEntryIndex;
        dp.iHi = agg.maxEntryIndex;
        dp.fLo = agg.minFeeSum;
        dp.fHi = agg.maxFeeSum;
        dp.tLo = agg.minEntryTime;
        dp.tHi = agg.maxEntryTime;
        dp.swapTerm = term;
        dp.rateType = rt;
        dp.oracleIndex = oracleIdx;
        dp.convention = conv;
        dp.currentTime = nowT;
        dp.leverageMultiplier = 1e18;
        dp.liquidationIncentive = liqInc;
        // Compounded accrued quotes exist only on Cumulative (E613 bars them for Spot conventions).
        dp.accruedCompound = conv == Types.RateConvention.Cumulative && rt == Types.RateType.BUY_FIXED;
        dp.fairProjectedRate = projRate;
    }

    /// The spike regime that broke the entry-rate-only margin: entered at 2%, floating path 20%
    /// during the entry window, projection back at 2% at valuation. covBound must dominate the
    /// fair leak; the sentinel pins that the entry-rate base alone does NOT (the pre-fix hole).
    function test_decoupledSpike_covBoundCoversFairLeak() public pure {
        uint256 t0 = 1_000_000;
        uint32 term = 90 days;
        uint256 W = 7 days;
        uint256 nowT = t0 + W + (uint256(term) - W) / 2;
        uint256 oracleIdx = RAY + RAY / 20;
        int256 projRate = 0.02e18;
        Member[] memory ms = _decoupledCluster(10, W, t0, 0.02e18, 0.20e18, 250_000e6);
        Types.Bucket memory agg = _aggBucket(ms, Types.RateType.BUY_FLOATING);

        int256 fairNet = SwapFormulas.calculateBucketUnrealizedPnL(
            agg, term, Types.RateType.BUY_FLOATING, projRate, oracleIdx, 0,
            Types.RateConvention.Cumulative, false, false, nowT
        );
        int256 fairSum;
        for (uint256 j = 0; j < ms.length; j++) {
            fairSum += SwapFormulas.calculateBucketUnrealizedPnL(
                _memberBucket(ms[j], Types.RateType.BUY_FLOATING), term, Types.RateType.BUY_FLOATING,
                projRate, oracleIdx, 0, Types.RateConvention.Cumulative, false, false, nowT
            );
        }
        uint256 leak = fairNet > fairSum ? uint256(fairNet - fairSum) : uint256(fairSum - fairNet);

        SwapFormulas.DualCornerParams memory dp = _dpOfAgg(
            agg, Types.RateType.BUY_FLOATING, term, nowT, oracleIdx, projRate, 0,
            Types.RateConvention.Cumulative
        );
        (uint256 fm,) = SwapFormulas.nettingMargin(agg, uint256(projRate), SwapFormulas.fairCrossTerm(dp));
        assertGe(fm, leak, "covBound must dominate the decoupled fair leak");
        (uint256 fm0,) = SwapFormulas.nettingMargin(agg, 0, 0);
        assertLt(fm0, leak, "sentinel: the entry-rate base alone under-covers this regime");
    }

    /// FUZZ (production path): fully decoupled entry rate / index-path rate / projected rate with
    /// realistic prefunded collateral, across ALL THREE netting conventions. Whenever the gate nets,
    /// the margined trio must stay sound on all three marks: fair burn floor <= true fair sum,
    /// accrued burn floor <= true accrued sum, mint upper >= true accrued sum.
    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_decoupledRates_gateNeverNetsTheft(
        uint256 entryRaw,
        uint256 pathRaw,
        uint256 projRaw,
        uint256 elapRaw,
        uint256 oiRaw,
        uint256 mixRaw
    ) public pure {
        int256 entryRate = int256(bound(entryRaw, 0.005e18, 0.16e18));
        int256 pathRate = int256(bound(pathRaw, 0.005e18, 0.60e18));
        int256 projRate = int256(bound(projRaw, 0.005e18, 0.60e18));
        uint32 term = 90 days;
        uint256 t0 = 1_000_000;
        uint256 K = 10;
        uint256 W = 7 days;
        uint256 nowT = t0 + W + bound(elapRaw, 1 days, uint256(term) - W - 1 days);
        uint256 oracleIdx = RAY + bound(oiRaw, RAY / 1000, RAY / 4);
        Types.RateType rt = mixRaw % 2 == 0 ? Types.RateType.BUY_FLOATING : Types.RateType.BUY_FIXED;
        Types.RateConvention conv = Types.RateConvention((mixRaw / 2) % 3);

        Member[] memory ms = _decoupledCluster(K, W, t0, entryRate, pathRate, 250_000e6);
        Types.Bucket memory agg = _aggBucket(ms, rt);
        // REACHABILITY: a Cumulative index is MONOTONE — the valuation-time oracle index can never
        // sit below any recorded entry index (the decoupled entry path can out-grow the drawn
        // oracle; late members would carry negative realized growth, unreachable on-chain). Floor
        // it. Spot conventions keep the unconstrained draw: negative rates genuinely pull their
        // oracle index below entries.
        if (conv == Types.RateConvention.Cumulative && oracleIdx < uint256(agg.maxEntryIndex)) {
            oracleIdx = uint256(agg.maxEntryIndex);
        }
        uint256 buyerColl =
            SwapFormulas.calculateBuyerCollateral(agg.lpNotional, entryRate, 0.005e18, 0.001e18, term, 1e18);
        uint256 lpColl = SwapFormulas.calculateLPCollateral(agg.lpNotional, entryRate, term, 1e18);
        agg.totalBuyerCollateral = buyerColl;
        agg.totalPoolBacking = lpColl;

        SwapFormulas.DualCornerParams memory dp =
            _dpOfAgg(agg, rt, term, nowT, oracleIdx, projRate, 0.05e18, conv);
        SwapFormulas.BucketPriceResult memory pr = SwapFormulas.priceBucketForPool(dp, agg, true);
        // vm.assume, not a silent return: if a gate change made the drawn population never net,
        // the campaign fails on rejection count instead of passing 2048 vacuous runs.
        vm.assume(pr.nettedFlags != 0);

        int256 fairSum;
        int256 accSum;
        for (uint256 j = 0; j < K; j++) {
            Types.Bucket memory mb = _memberBucket(ms[j], rt);
            mb.totalBuyerCollateral = buyerColl / K;
            mb.totalPoolBacking = lpColl / K;
            fairSum += SwapFormulas.calculateBucketUnrealizedPnL(
                mb, term, rt, projRate, oracleIdx, 0, conv, false, false, nowT
            );
            accSum += SwapFormulas.calculateBucketUnrealizedPnL(
                mb, term, rt, 0, oracleIdx, 0, conv, true, dp.accruedCompound, nowT
            );
        }
        // Per-mark envelope: only a netted mark's outputs are populated — never compare a
        // zero-default trio field. The accrued asserts re-fuzz the margin envelope on the
        // fairOk-failing population (the population that now ships accrued-netted outputs).
        if (pr.nettedFlags & SwapFormulas.NETTED_FAIR != 0) {
            assertLe(pr.fairLower, fairSum, "netted fair burn floor over-values the true sum");
        }
        if (pr.nettedFlags & SwapFormulas.NETTED_ACCRUED != 0) {
            assertLe(pr.accruedLower, accSum, "netted accrued burn floor over-values the true sum");
            assertGe(pr.mintUpper, accSum, "netted mint upper under-values the true sum");
        }
    }

    /// The accrued gate's pre-liquidation backstop: sweep the oracle index upward so the bucket's
    /// worst accrued loss crosses the reward window [capPoolMin − reward, capPoolMin). In the window
    /// the liqInc=0 gate still nets (control) while the production gate (liqInc=5%) must bracket —
    /// composeBounds charges liqExt exactly there. The backstop may only ever REFUSE nettings.
    function test_gate_refusesNetting_inPreLiquidationRewardWindow() public pure {
        uint32 term = 90 days;
        uint256 t0 = 1_000_000;
        Member[] memory ms = new Member[](2);
        ms[0] = Member({
            notional: 1_000_000e6,
            baseRate: 0.045e18,
            utilFee: 0.004e18,
            riskPremium: 0.001e18,
            entryTime: t0,
            entryIndex: RAY
        });
        ms[1] = Member({
            notional: 600_000e6,
            baseRate: 0.047e18,
            utilFee: 0.005e18,
            riskPremium: 0.001e18,
            entryTime: t0 + 6 hours,
            entryIndex: RAY + RAY / 10000
        });
        Types.RateType rt = Types.RateType.BUY_FIXED;
        Types.Bucket memory agg = _aggBucket(ms, rt);
        uint256 nowT = t0 + 30 days;

        bool foundWindow;
        for (uint256 s = 0; s <= 400; s++) {
            uint256 oracleIdx = RAY + (RAY * s) / 10000; // 0..4% index growth, 1bp steps
            SwapFormulas.BucketPriceResult memory prLiq = SwapFormulas.priceBucketForPool(
                _dpOfAgg(agg, rt, term, nowT, oracleIdx, 0.045e18, 0.05e18, Types.RateConvention.Cumulative), agg, true
            );
            SwapFormulas.BucketPriceResult memory pr0 = SwapFormulas.priceBucketForPool(
                _dpOfAgg(agg, rt, term, nowT, oracleIdx, 0.045e18, 0, Types.RateConvention.Cumulative), agg, true
            );
            bool liqBoth = prLiq.nettedFlags == NETTED_BOTH;
            bool zeroBoth = pr0.nettedFlags == NETTED_BOTH;
            assertFalse(liqBoth && !zeroBoth, "backstop may only refuse nettings, never admit");
            if (zeroBoth && !liqBoth) {
                foundWindow = true;
                // The reward backoff is an ACCRUED-clause backstop: in the window it flips only
                // bit0; the fair mark's clauses are untouched and keep netting.
                assertEq(
                    uint256(prLiq.nettedFlags), uint256(SwapFormulas.NETTED_FAIR),
                    "reward window must refuse only the accrued mark"
                );
            }
            if (!zeroBoth && foundWindow) break; // swept past the window into cap-binding territory
        }
        assertTrue(foundWindow, "sweep must cross the reward window where only the backstop refuses");
    }

    // ── Per-mark routing pins + FORCED partial-netting populations ───────────
    //
    // The partial-netting populations are CONSTRUCTED here, not sampled for: the accOk-only
    // regime (fair mark projection-cap-bound from day 0 — the measured honest-LP-tax book) and
    // the fairOk-only regime (the pre-liquidation reward window, its one organic trigger —
    // near-zero organic coverage elsewhere). Each population pins BOTH halves of the routing:
    //   · a set bit's outputs are exactly the margined netted trio for that mark;
    //   · a clear bit's mark composes from the shared dual range, bit-identical to the
    //     standalone per-member oracle chain (BucketBoundsRef);
    // and every selected output brackets the exact per-member individually-clamped sum.

    struct PmEnv {
        Types.RateType rt;
        Types.RateConvention conv;
        uint32 term;
        uint256 lev; // WAD
        uint256 liqInc; // WAD
        uint256 nowT;
        uint256 oracleIdx; // RAY
        int256 projRate; // WAD (fair projection)
    }

    function _pmCaps(Member memory m, uint32 term, uint256 lev) internal pure returns (uint256 buyerCap, uint256 poolCap) {
        buyerCap = SwapFormulas.calculateBuyerCollateral(m.notional, m.baseRate, m.utilFee, m.riskPremium, term, lev);
        poolCap = SwapFormulas.calculateLPCollateral(m.notional, m.baseRate, term, lev);
    }

    /// Aggregate with REAL summed per-member collateral (overrides _aggBucket's BIG_CAP defaults).
    function _pmBook(Member[] memory ms, PmEnv memory e) internal pure returns (Types.Bucket memory agg) {
        agg = _aggBucket(ms, e.rt);
        uint256 bSum;
        uint256 pSum;
        for (uint256 i = 0; i < ms.length; i++) {
            (uint256 bc, uint256 pc) = _pmCaps(ms[i], e.term, e.lev);
            bSum += bc;
            pSum += pc;
        }
        agg.totalBuyerCollateral = bSum;
        agg.totalPoolBacking = pSum;
    }

    /// The DualCornerParams _activeBucketBounds would build (boxes straight off the aggregate,
    /// entry-time box clamped to the valuation time exactly as decodeBoxes does).
    function _pmDp(Types.Bucket memory agg, PmEnv memory e) internal pure returns (SwapFormulas.DualCornerParams memory dp) {
        dp.notional = agg.lpNotional;
        dp.rLo = agg.minLpRate;
        dp.rHi = agg.maxLpRate;
        dp.iLo = agg.minEntryIndex;
        dp.iHi = agg.maxEntryIndex;
        dp.fLo = agg.minFeeSum;
        dp.fHi = agg.maxFeeSum;
        dp.tLo = agg.minEntryTime;
        dp.tHi = agg.maxEntryTime;
        if (dp.tHi > e.nowT) dp.tHi = e.nowT;
        if (dp.tLo > dp.tHi) dp.tLo = dp.tHi;
        dp.swapTerm = e.term;
        dp.rateType = e.rt;
        dp.oracleIndex = e.oracleIdx;
        dp.convention = e.conv;
        dp.currentTime = e.nowT;
        dp.leverageMultiplier = e.lev;
        dp.liquidationIncentive = e.liqInc;
        dp.accruedCompound = e.conv == Types.RateConvention.Cumulative && e.rt == Types.RateType.BUY_FIXED;
        dp.fairProjectedRate = e.projRate;
    }

    /// The Ctx the standalone reference chain prices one mark with (accrued: projection zeroed,
    /// compound per the market shape; fair: the projection, straight-line accrued base).
    function _pmCtx(SwapFormulas.DualCornerParams memory dp, bool accruedOnly)
        internal
        pure
        returns (BucketBoundsLib.Ctx memory c)
    {
        c = BucketBoundsLib.Ctx({
            swapTerm: dp.swapTerm,
            rateType: dp.rateType,
            projectedRate: accruedOnly ? int256(0) : dp.fairProjectedRate,
            oracleIndex: dp.oracleIndex,
            convention: dp.convention,
            accruedOnly: accruedOnly,
            compoundAccruedBase: accruedOnly ? dp.accruedCompound : false,
            currentTime: dp.currentTime,
            leverageMultiplier: dp.leverageMultiplier,
            liquidationIncentive: dp.liquidationIncentive
        });
    }

    /// Mirror of _activeBucketBounds' compose branch: the clear-bit mark's bracket from the SAME
    /// dual range the netted mark consumed, intersected with the clamp envelope of that range.
    function _pmComposed(
        SwapFormulas.BucketPriceResult memory pr,
        Types.Bucket memory agg,
        uint256 liqInc,
        bool accruedOnly
    ) internal pure returns (int256 lo, int256 hi) {
        (int256 pnlLo, int256 pnlHi, uint256 over) = accruedOnly
            ? (pr.dual.accruedLo, pr.dual.accruedHi, pr.dual.accGainOvershoot)
            : (pr.dual.fairLo, pr.dual.fairHi, pr.dual.fairGainOvershoot);
        (lo, hi) = BucketBoundsLib.composeBounds(
            pnlLo, pnlHi, over, pr.dual.capPoolMin, pr.dual.capPoolMax, agg.memberCount, liqInc, accruedOnly,
            agg.totalBuyerCollateral, agg.totalPoolBacking
        );
        (int256 eLo, int256 eHi) = BucketBoundsLib.clampEnvelope(
            pnlLo, pnlHi, pr.dual.capBuyerMin, pr.dual.capPoolMin, pr.dual.capPoolMax, agg.memberCount, liqInc,
            accruedOnly, agg.totalBuyerCollateral, agg.totalPoolBacking
        );
        if (eLo > lo) lo = eLo;
        if (eHi < hi) hi = eHi;
        if (lo > hi) lo = hi;
    }

    /// Exact per-member individually-clamped sums, both marks — each member valued through the
    /// audited aggregate body with its OWN collateral caps (the BucketBounds ground truth).
    function _pmTruth(Member[] memory ms, SwapFormulas.DualCornerParams memory dp)
        internal
        pure
        returns (int256 accSum, int256 fairSum)
    {
        for (uint256 i = 0; i < ms.length; i++) {
            Types.Bucket memory mb = _memberBucket(ms[i], dp.rateType);
            (mb.totalBuyerCollateral, mb.totalPoolBacking) = _pmCaps(ms[i], dp.swapTerm, dp.leverageMultiplier);
            accSum += SwapFormulas.calculateBucketUnrealizedPnL(
                mb, dp.swapTerm, dp.rateType, 0, dp.oracleIndex, 0, dp.convention, true, dp.accruedCompound,
                dp.currentTime
            );
            fairSum += SwapFormulas.calculateBucketUnrealizedPnL(
                mb, dp.swapTerm, dp.rateType, dp.fairProjectedRate, dp.oracleIndex, 0, dp.convention, false, false,
                dp.currentTime
            );
        }
    }

    /// High-band cluster over a LOW float path: entry (fixed) rates disperse inside
    /// [rBase, rBase+rDisp], all far above the realized path and the projection — the fair mark
    /// projects an LP gain past the buyer-collateral cap (bind iff blendedFloat < (r+fees)/lev,
    /// guaranteed by the caller's parameter ranges) while the young accrued mark stays uncapped.
    function _pmHighBandCluster(
        uint256 K,
        uint256 t0,
        uint256 W,
        int256 rBase,
        int256 rDisp,
        int256 pathRate,
        uint256 notional
    ) internal pure returns (Member[] memory ms) {
        ms = new Member[](K);
        for (uint256 i = 0; i < K; i++) {
            uint256 dt = K == 1 ? 0 : (W * i) / (K - 1);
            ms[i] = Member({
                notional: notional,
                baseRate: rBase + (K == 1 ? int256(0) : (rDisp * int256(i)) / int256(K - 1)),
                utilFee: 0.003e18 + 0.0005e18 * i,
                riskPremium: 0.001e18,
                entryTime: t0 + dt,
                entryIndex: RAY + Math.mulDiv(RAY, uint256(pathRate) * dt, uint256(365 days) * WAD)
            });
        }
    }

    /// Shared assertion body for the accOk-only population (deterministic pin + fuzz).
    function _pmCheckAccOkOnly(Member[] memory ms, PmEnv memory e) internal pure {
        Types.Bucket memory agg = _pmBook(ms, e);
        SwapFormulas.DualCornerParams memory dp = _pmDp(agg, e);
        SwapFormulas.BucketPriceResult memory pr = SwapFormulas.priceBucketForPool(dp, agg, true);

        // Routing: accrued clauses pass, fair is buyer-side projection-cap-bound — bit0 only, and
        // the consumer's capBinds signal (accrued overshoot) stays zero.
        assertEq(uint256(pr.nettedFlags), uint256(SwapFormulas.NETTED_ACCRUED), "regime must net the accrued mark only");
        assertGt(pr.dual.fairGainOvershoot, 0, "fair mark must be buyer-cap-bound");
        assertEq(pr.dual.accGainOvershoot, 0, "accrued overshoot (capBinds signal) must be zero");

        // Set bit: exactly the margined netted accrued mark, fair margin keys zeroed.
        (int256 accNet,) = SwapFormulas.calculateBucketNettedDual(
            agg, e.term, e.rt, e.projRate, e.oracleIdx, 0, e.conv, dp.accruedCompound, e.nowT
        );
        (, uint256 am) = SwapFormulas.nettingMargin(agg, 0, 0);
        assertEq(pr.mintUpper, accNet + SwapFormulas.safeCast(am), "mintUpper must be netted + accruedMargin");
        assertEq(pr.accruedLower, accNet - SwapFormulas.safeCast(am), "accruedLower must be netted - accruedMargin");

        // Clear bit: the fair mark composes from the SAME dual range, bit-identical to the
        // standalone per-member oracle chain.
        (int256 fairLoComposed,) = _pmComposed(pr, agg, e.liqInc, false);
        (int256 refFairLo,) = BucketBoundsRef.bucketPnLBounds(agg, _pmCtx(dp, false));
        assertEq(fairLoComposed, refFairLo, "composed fair leg must equal the standalone bracket");

        // Containment: every selected output brackets the exact per-member clamped sum.
        (int256 accSum, int256 fairSum) = _pmTruth(ms, dp);
        assertLe(pr.accruedLower, accSum, "netted accrued lower must not exceed the clamped sum");
        assertGe(pr.mintUpper, accSum, "netted mint upper must not undercut the clamped sum");
        assertLe(fairLoComposed, fairSum, "composed fair lower must not exceed the clamped sum");
    }

    /// The measured honest-LP-tax regime, pinned deterministically: a 2x book whose band sits far
    /// above the float — fair cap-bound from day 0, accrued netting cleanly.
    function test_perMarkRouting_accOkOnly_buyerSideFairCapBound() public pure {
        uint256 t0 = 1_000_000;
        PmEnv memory e = PmEnv({
            rt: Types.RateType.BUY_FIXED,
            conv: Types.RateConvention.Cumulative,
            term: 90 days,
            lev: 2e18,
            liqInc: 0.05e18,
            nowT: t0 + 25 days,
            oracleIdx: RAY + Math.mulDiv(RAY, uint256(0.03e18) * 25 days, uint256(365 days) * WAD),
            projRate: 0.03e18
        });
        Member[] memory ms = _pmHighBandCluster(6, t0, 3 days, 0.11e18, 0.02e18, 0.03e18, 400_000e6);
        _pmCheckAccOkOnly(ms, e);
    }

    /// FUZZ (forced population): the accOk-only regime across all three conventions. Parameter
    /// ranges guarantee the regime — fair bind needs blendedFloat < (r_lo+fees)/2 (path, proj
    /// <= 4% vs r_lo >= 11% at 2x); accrued no-bind needs the worst gain corner under the coupled
    /// cap ((r_hi - path_lo) * 28d << (r_hi+fees) / 2 * term) — so the routing bits are asserted,
    /// not assumed, on every draw.
    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_perMarkRouting_accOkOnly_containment(
        uint256 rRaw,
        uint256 dRaw,
        uint256 pathRaw,
        uint256 projRaw,
        uint256 elapRaw,
        uint256 mixRaw
    ) public pure {
        uint256 t0 = 1_000_000;
        int256 pathRate = int256(bound(pathRaw, 0.01e18, 0.04e18));
        PmEnv memory e;
        e.rt = Types.RateType.BUY_FIXED;
        e.conv = Types.RateConvention(mixRaw % 3);
        e.term = 90 days;
        e.lev = 2e18;
        e.liqInc = 0.05e18;
        e.nowT = t0 + bound(elapRaw, 10 days, 28 days);
        e.oracleIdx = RAY + Math.mulDiv(RAY, uint256(pathRate) * (e.nowT - t0), uint256(365 days) * WAD);
        e.projRate = int256(bound(projRaw, 0.01e18, 0.04e18));
        Member[] memory ms = _pmHighBandCluster(
            2 + ((mixRaw / 3) % 5),
            t0,
            3 days,
            int256(bound(rRaw, 0.11e18, 0.13e18)),
            int256(bound(dRaw, 0.002e18, 0.02e18)),
            pathRate,
            400_000e6
        );
        _pmCheckAccOkOnly(ms, e);
    }

    /// fairOk-only (forced): sweep into the pre-liquidation reward window — the one organic
    /// trigger, where the accrued clause fails on the _accGateCap backoff while fair's plain
    /// >= -poolCap holds — then pin the full routing at the first fairOk-only point.
    function test_perMarkRouting_fairOkOnly_rewardWindow() public pure {
        uint256 t0 = 1_000_000;
        Member[] memory ms = new Member[](2);
        ms[0] = Member({
            notional: 1_000_000e6,
            baseRate: 0.045e18,
            utilFee: 0.004e18,
            riskPremium: 0.001e18,
            entryTime: t0,
            entryIndex: RAY
        });
        ms[1] = Member({
            notional: 600_000e6,
            baseRate: 0.047e18,
            utilFee: 0.005e18,
            riskPremium: 0.001e18,
            entryTime: t0 + 6 hours,
            entryIndex: RAY + RAY / 10000
        });
        PmEnv memory e = PmEnv({
            rt: Types.RateType.BUY_FIXED,
            conv: Types.RateConvention.Cumulative,
            term: 90 days,
            lev: 1e18,
            liqInc: 0.05e18,
            nowT: t0 + 30 days,
            oracleIdx: 0,
            projRate: 0.045e18
        });
        Types.Bucket memory agg = _pmBook(ms, e);

        bool found;
        for (uint256 s = 0; s <= 400 && !found; s++) {
            e.oracleIdx = RAY + (RAY * s) / 10000; // 0..4% index growth, 1bp steps
            SwapFormulas.DualCornerParams memory dp = _pmDp(agg, e);
            SwapFormulas.BucketPriceResult memory pr = SwapFormulas.priceBucketForPool(dp, agg, true);
            if (pr.nettedFlags != SwapFormulas.NETTED_FAIR) continue;
            found = true;

            // Set bit: exactly the margined netted fair mark (full fair margin keys).
            (, int256 fairNet) = SwapFormulas.calculateBucketNettedDual(
                agg, e.term, e.rt, e.projRate, e.oracleIdx, 0, e.conv, dp.accruedCompound, e.nowT
            );
            (uint256 fm,) =
                SwapFormulas.nettingMargin(agg, uint256(e.projRate), SwapFormulas.fairCrossTerm(dp));
            assertEq(pr.fairLower, fairNet - SwapFormulas.safeCast(fm), "fairLower must be netted - fairMargin");

            // Clear bit: the accrued mark composes (mint upper + accrued lower), bit-identical to
            // the standalone chain — the liqExt reward slice is charged, not dodged.
            (int256 accLoComposed, int256 accHiComposed) = _pmComposed(pr, agg, e.liqInc, true);
            (int256 refAccLo, int256 refAccHi) = BucketBoundsRef.bucketPnLBounds(agg, _pmCtx(dp, true));
            assertEq(accLoComposed, refAccLo, "composed accrued lower must equal the standalone bracket");
            assertEq(accHiComposed, refAccHi, "composed accrued upper must equal the standalone bracket");

            // Containment on both marks' selected outputs.
            (int256 accSum, int256 fairSum) = _pmTruth(ms, dp);
            assertLe(accLoComposed, accSum, "composed accrued lower must not exceed the clamped sum");
            assertGe(accHiComposed, accSum, "composed accrued upper must not undercut the clamped sum");
            assertLe(pr.fairLower, fairSum, "netted fair lower must not exceed the clamped sum");
        }
        assertTrue(found, "sweep must reach a fairOk-only point inside the reward window");
    }

    /// Both clauses pass: the trio is the full margined netted output on all three fields —
    /// value-identical whether the certificate fast path or the enumerated gate routed it.
    function test_perMarkRouting_bothPass_trioMatchesNettedMargins() public pure {
        uint256 t0 = 1_000_000;
        PmEnv memory e = PmEnv({
            rt: Types.RateType.BUY_FIXED,
            conv: Types.RateConvention.Cumulative,
            term: 90 days,
            lev: 2e18,
            liqInc: 0.05e18,
            nowT: t0 + 25 days,
            oracleIdx: RAY + Math.mulDiv(RAY, uint256(0.03e18) * 25 days, uint256(365 days) * WAD),
            projRate: 0.12e18 // projection at the band: no mark can approach a cap
        });
        Member[] memory ms = _pmHighBandCluster(6, t0, 3 days, 0.11e18, 0.02e18, 0.03e18, 400_000e6);
        Types.Bucket memory agg = _pmBook(ms, e);
        SwapFormulas.DualCornerParams memory dp = _pmDp(agg, e);
        SwapFormulas.BucketPriceResult memory pr = SwapFormulas.priceBucketForPool(dp, agg, true);

        assertEq(uint256(pr.nettedFlags), uint256(NETTED_BOTH), "calm regime must net both marks");
        (int256 accNet, int256 fairNet) = SwapFormulas.calculateBucketNettedDual(
            agg, e.term, e.rt, e.projRate, e.oracleIdx, 0, e.conv, dp.accruedCompound, e.nowT
        );
        (uint256 fm, uint256 am) =
            SwapFormulas.nettingMargin(agg, uint256(e.projRate), SwapFormulas.fairCrossTerm(dp));
        assertEq(pr.mintUpper, accNet + SwapFormulas.safeCast(am), "mintUpper must be netted + accruedMargin");
        assertEq(pr.accruedLower, accNet - SwapFormulas.safeCast(am), "accruedLower must be netted - accruedMargin");
        assertEq(pr.fairLower, fairNet - SwapFormulas.safeCast(fm), "fairLower must be netted - fairMargin");
    }

    /// Both clauses fail: no bit set, and BOTH marks compose from the dual range bit-identical to
    /// the standalone chain (the pre-split bracket, unchanged).
    function test_perMarkRouting_bothFail_composedMatchesRef() public pure {
        uint256 t0 = 1_000_000;
        PmEnv memory e = PmEnv({
            rt: Types.RateType.BUY_FIXED,
            conv: Types.RateConvention.Cumulative,
            term: 90 days,
            lev: 1e18,
            liqInc: 0.05e18,
            nowT: t0 + 30 days,
            oracleIdx: RAY + Math.mulDiv(RAY, uint256(0.40e18) * 30 days, uint256(365 days) * WAD),
            projRate: 0.40e18 // float ran far above the band and is projected to stay there
        });
        Member[] memory ms = _pmHighBandCluster(4, t0, 3 days, 0.04e18, 0.01e18, 0.40e18, 400_000e6);
        Types.Bucket memory agg = _pmBook(ms, e);
        SwapFormulas.DualCornerParams memory dp = _pmDp(agg, e);
        SwapFormulas.BucketPriceResult memory pr = SwapFormulas.priceBucketForPool(dp, agg, true);

        assertEq(uint256(pr.nettedFlags), 0, "deep-loss regime must refuse both marks");

        (int256 accLoC, int256 accHiC) = _pmComposed(pr, agg, e.liqInc, true);
        (int256 refAccLo, int256 refAccHi) = BucketBoundsRef.bucketPnLBounds(agg, _pmCtx(dp, true));
        assertEq(accLoC, refAccLo, "composed accrued lower must equal the standalone bracket");
        assertEq(accHiC, refAccHi, "composed accrued upper must equal the standalone bracket");

        (int256 fairLoC,) = _pmComposed(pr, agg, e.liqInc, false);
        (int256 refFairLo,) = BucketBoundsRef.bucketPnLBounds(agg, _pmCtx(dp, false));
        assertEq(fairLoC, refFairLo, "composed fair lower must equal the standalone bracket");

        (int256 accSum, int256 fairSum) = _pmTruth(ms, dp);
        assertLe(accLoC, accSum, "composed accrued lower must not exceed the clamped sum");
        assertGe(accHiC, accSum, "composed accrued upper must not undercut the clamped sum");
        assertLe(fairLoC, fairSum, "composed fair lower must not exceed the clamped sum");
    }
}
