// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { console } from "forge-std/console.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/// @title NettingMarginClosedForm
/// @notice Executable companion to docs/netting-margin-closed-form.md. Turns the derivation into a
///         regression:
///           (A) SOUNDNESS — the shipped margins dominate the ACTUAL measured residual across the full
///               reachable bucket width (fairMargin ≥ |fair leak|, accruedMargin ≥ |accrued leak|).
///           (B) PREDICTION — the derived closed form `base = n·avgRate²·Var(t)/(WAD²·YEAR²)` PREDICTS
///               the fair leak (|fair leak| ≈ base within a tight band), confirming the leak's functional
///               form is the covariance identity Cov(realized-growth, remaining-time) = −(ρ/Y)·Var(t),
///               not merely a fitted envelope.
///           (C) HIGHER-ORDER — the accrued mark's residual is far below `base` (both 2nd-order
///               corrections cancel ⇒ width⁴ leftover), so accruedMargin = base/2 over-covers.
///         Path-consistent Cumulative index (idx = RAY·exp(rate·(t−seed)/YEAR)) so the harmonic-mean
///         floating leg is exact and the ONLY leak is term 5 (the remaining cross-term) — the isolation
///         the closed form is derived under.
contract NettingMarginClosedForm is Test {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant YEAR = 365 days;
    uint256 internal constant BIG = 1e30; // caps never bind ⇒ raw netting arithmetic
    uint256 internal constant SEED = 2_000_000; // index-path origin (< every entry time)

    // ── Path-consistent bucket construction ────────────────────────────

    function _idxAt(int256 rate, uint256 t) internal pure returns (uint256) {
        int256 x = (rate * int256(t - SEED)) / int256(YEAR);
        return uint256(FixedPointMathLib.expWad(x)) * (RAY / WAD);
    }

    /// @dev K members, one rate, entry times spread bimodally (half at each window end — the
    ///      max-Var(t) worst case), entry index on the rate's own Cumulative path.
    function _cluster(uint256 K, int256 rate, uint256 t0, uint256 window, uint256 notional)
        internal
        pure
        returns (Types.Bucket memory agg)
    {
        for (uint256 i = 0; i < K; i++) {
            uint256 t = i < K / 2 ? t0 : t0 + window; // bimodal ⇒ maximal Var(t)
            uint256 idx = _idxAt(rate, t);
            _addMember(agg, i == 0, notional, rate, t, idx);
        }
    }

    function _addMember(
        Types.Bucket memory b,
        bool first,
        uint256 n,
        int256 rate,
        uint256 t,
        uint256 idx
    ) internal pure {
        b.lpNotional += n;
        b.weightedLpRate += rate * int256(n); // BUY_FIXED fee-free: lpRate == baseRate
        b.weightedEntryTime += t * n;
        b.weightedInverseIndex += Math.mulDiv(n, RAY, idx);
        b.weightedFeeTime += 0;
        uint256 absR = rate < 0 ? uint256(-rate) : uint256(rate);
        b.weightedRateSq += Math.mulDiv(n, absR * absR, WAD);
        b.weightedRateTime += rate * int256(n * t);
        b.weightedTimeSq += n * t * t;
        b.totalBuyerCollateral += BIG;
        b.totalPoolBacking += BIG;
        b.memberCount += 1;
        int128 r128 = int128(rate);
        uint112 i112 = uint112(idx);
        uint40 t40 = uint40(t);
        if (first) {
            b.minLpRate = r128;
            b.maxLpRate = r128;
            b.minEntryIndex = i112;
            b.maxEntryIndex = i112;
            b.minEntryTime = t40;
            b.maxEntryTime = t40;
        } else {
            if (r128 < b.minLpRate) b.minLpRate = r128;
            if (r128 > b.maxLpRate) b.maxLpRate = r128;
            if (i112 < b.minEntryIndex) b.minEntryIndex = i112;
            if (i112 > b.maxEntryIndex) b.maxEntryIndex = i112;
            if (t40 < b.minEntryTime) b.minEntryTime = t40;
            if (t40 > b.maxEntryTime) b.maxEntryTime = t40;
        }
    }

    function _member(uint256 n, int256 rate, uint256 t, uint256 idx) internal pure returns (Types.Bucket memory b) {
        _addMember(b, true, n, rate, t, idx);
    }

    // ── Residual measurement (netted − Σ per-member), unclamped ────────

    function _fairResidual(Types.Bucket memory agg, Types.Bucket[] memory members, uint32 term, int256 proj, uint256 idxNow, uint256 nowT)
        internal
        pure
        returns (int256)
    {
        int256 netted = SwapFormulas.calculateBucketUnrealizedPnL(
            agg, term, Types.RateType.BUY_FIXED, proj, idxNow, 0, Types.RateConvention.Cumulative, false, false, nowT
        );
        int256 sum;
        for (uint256 i = 0; i < members.length; i++) {
            sum += SwapFormulas.calculateBucketUnrealizedPnL(
                members[i], term, Types.RateType.BUY_FIXED, proj, idxNow, 0, Types.RateConvention.Cumulative, false, false, nowT
            );
        }
        return netted - sum;
    }

    function _accResidual(Types.Bucket memory agg, Types.Bucket[] memory members, uint32 term, uint256 idxNow, uint256 nowT)
        internal
        pure
        returns (int256)
    {
        int256 netted = SwapFormulas.calculateBucketUnrealizedPnL(
            agg, term, Types.RateType.BUY_FIXED, 0, idxNow, 0, Types.RateConvention.Cumulative, true, true, nowT
        );
        int256 sum;
        for (uint256 i = 0; i < members.length; i++) {
            sum += SwapFormulas.calculateBucketUnrealizedPnL(
                members[i], term, Types.RateType.BUY_FIXED, 0, idxNow, 0, Types.RateConvention.Cumulative, true, true, nowT
            );
        }
        return netted - sum;
    }

    /// @dev The derived closed form `base = n·avgRate²·Var(t)/(WAD²·YEAR²)` — recomputed here
    ///      independently of nettingMargin (which folds base into 2·base+lin), so the prediction check
    ///      compares the raw derived quantity against the measured leak.
    function _base(Types.Bucket memory b) internal pure returns (uint256) {
        uint256 n = b.lpNotional;
        uint256 avgT = b.weightedEntryTime / n;
        uint256 varT = b.weightedTimeSq / n - avgT * avgT;
        uint256 absRate = uint256(b.weightedLpRate / int256(n) < 0 ? -(b.weightedLpRate / int256(n)) : b.weightedLpRate / int256(n));
        uint256 x = Math.mulDiv(absRate, absRate, WAD);
        x = Math.mulDiv(n, x, WAD);
        return Math.mulDiv(x, varT, YEAR * YEAR);
    }

    function _abs(int256 v) internal pure returns (uint256) {
        return v < 0 ? uint256(-v) : uint256(v);
    }

    // Rebuild the per-member bucket list matching a _cluster call (for the Σ side).
    function _members(uint256 K, int256 rate, uint256 t0, uint256 window, uint256 notional)
        internal
        pure
        returns (Types.Bucket[] memory ms)
    {
        ms = new Types.Bucket[](K);
        for (uint256 i = 0; i < K; i++) {
            uint256 t = i < K / 2 ? t0 : t0 + window;
            ms[i] = _member(notional, rate, t, _idxAt(rate, t));
        }
    }

    // ── (A)+(B)+(C): sweep the full reachable bucket width ─────────────

    /// Windows from the E729 floor (term/10) to E704's max (the whole term), at a high interior rate —
    /// the worst compounding convexity. Asserts soundness (margins ≥ measured), prediction (base ≈ fair
    /// leak), and the accrued higher-order gap, logging headroom at each width.
    function test_closedForm_dominatesAndPredicts_acrossWidth() public {
        uint32 term = 90 days;
        int256 rate = 0.14e18;
        uint256 K = 10;
        uint256 notional = 250_000e6;
        uint256 t0 = SEED + 30 days;

        uint256[5] memory windows =
            [uint256(term) / 10, uint256(term) / 4, uint256(term) / 2, (uint256(term) * 3) / 4, uint256(term) - 1 days];
        console.log("== closed-form base vs measured netting residual (K=10, 14%, 90d, bimodal) ==");
        for (uint256 w = 0; w < windows.length; w++) {
            // now sits AFTER the last entry (t0+window) and before the earliest expiry (t0+term), so
            // every member is active mid-life: nowT = t0 + window + (term-window)/2.
            uint256 nowT = t0 + windows[w] + (uint256(term) - windows[w]) / 2;
            uint256 idxNow = _idxAt(rate, nowT);
            Types.Bucket memory agg = _cluster(K, rate, t0, windows[w], notional);
            Types.Bucket[] memory ms = _members(K, rate, t0, windows[w], notional);

            int256 fairRes = _fairResidual(agg, ms, term, rate, idxNow, nowT);
            int256 accRes = _accResidual(agg, ms, term, idxNow, nowT);
            uint256 base = _base(agg);
            (uint256 fairMargin, uint256 accMargin) = SwapFormulas.nettingMargin(agg, 0, 0);

            console.log("  window (days):", windows[w] / 1 days);
            console.log("    |fair leak|:", _abs(fairRes));
            console.log("    base       :", base);
            console.log("    fairMargin :", fairMargin);
            console.log("    accMargin  :", accMargin);
            console.log("    |acc leak| :", _abs(accRes));

            // (A) SOUNDNESS: shipped margins dominate the actual measured residual, both marks.
            assertGe(fairMargin, _abs(fairRes), "fairMargin must dominate the measured fair leak");
            assertGe(accMargin, _abs(accRes), "accruedMargin must dominate the measured accrued leak");

            // (B) PREDICTION: the derived base predicts the fair leak (functional form is the covariance
            //     identity, not a loose envelope). Band [0.6, 1.5]× absorbs the higher-order 0.05 excess
            //     and the small-window linear tail; the point is base TRACKS the leak, order-1.
            assertGe(_abs(fairRes) * 100, base * 60, "fair leak must be >= 0.6x base (base is not loose)");
            assertLe(_abs(fairRes) * 100, base * 150, "fair leak must be <= 1.5x base (base predicts it)");

            // (C) HIGHER-ORDER: the accrued residual is far below base — both 2nd-order corrections
            //     cancel, leaving the width⁴ leftover. accMargin = base/2 (+tail) then over-covers.
            assertLe(_abs(accRes) * 2, base, "accrued leak must be << base (2nd-order corrections cancel)");
        }
    }

    /// Fair-margin headroom stays ≥ ~1.5× the measured leak across the width (the shipped 2×-base
    /// posture), so the netted burn floor can never over-value — theft is bounded to tax.
    function test_fairMargin_headroom_atLeast_1_5x() public pure {
        uint32 term = 90 days;
        int256 rate = 0.12e18;
        uint256 K = 8;
        uint256 notional = 200_000e6;
        uint256 t0 = SEED + 30 days;

        uint256[3] memory windows = [uint256(term) / 10, uint256(term) / 2, uint256(term) - 1 days];
        for (uint256 w = 0; w < windows.length; w++) {
            uint256 nowT = t0 + windows[w] + (uint256(term) - windows[w]) / 2;
            uint256 idxNow = _idxAt(rate, nowT);
            Types.Bucket memory agg = _cluster(K, rate, t0, windows[w], notional);
            Types.Bucket[] memory ms = _members(K, rate, t0, windows[w], notional);
            int256 fairRes = _fairResidual(agg, ms, term, rate, idxNow, nowT);
            (uint256 fairMargin,) = SwapFormulas.nettingMargin(agg, 0, 0);
            assertGe(fairMargin * 2, _abs(fairRes) * 3, "fairMargin must be >= 1.5x the measured leak");
        }
    }
}
