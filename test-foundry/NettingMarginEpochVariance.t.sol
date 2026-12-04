// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";

/// @title NettingMarginEpochVariance
/// @notice Pins both fused Var(t) reconstructions (nettingMargin and the netted accrued mark's
///         _fixedLegConvexityCorrection) against epoch-scale timestamp rounding.
///         The margin must be a function of the cohort's SHAPE (notional weights + entry-time
///         offsets), not of where on the unix clock the cohort sits: computing
///         E[t²] − E[t]² with two separately-floored divisions injects noise of order 2·t̄
///         (a phantom multi-hour entry spread) once t̄ is epoch-scale, while the same cohort at
///         small test timestamps reads its true variance. Regression for the fused-division fix;
///         the mainnet cohort this was measured on carried a ~22,000x Var(t) inflation, ~79% of
///         its live mint/burn spread.
contract NettingMarginEpochVariance is Test {
    uint256 internal constant EPOCH_BASE = 1_788_183_949; // real mainnet entry timestamp
    uint256 internal constant SMALL_BASE = 100_000; // legacy test-scale timestamp

    // Six-member cohort (the live 2026-08-31 kUSD bucket): 6-decimal notionals, entry offsets.
    function _members() internal pure returns (uint256[6] memory n, uint256[6] memory dt) {
        n = [uint256(192_360_810e6), 77_819_219e6, 236_571_396e6, 118_285e6, 447_072_700e6, 55_634_401e6];
        dt = [uint256(0), 236, 570, 596, 638, 1348];
    }

    function _bucketAt(uint256 baseTs) internal pure returns (Types.Bucket memory b) {
        (uint256[6] memory n, uint256[6] memory dt) = _members();
        for (uint256 i = 0; i < 6; i++) {
            uint256 t = baseTs + dt[i];
            b.lpNotional += n[i];
            b.weightedEntryTime += n[i] * t;
            b.weightedTimeSq += n[i] * t * t;
        }
        b.weightedLpRate = int256(b.lpNotional) * 0.043833e18 / 1e18;
        b.memberCount = 6;
    }

    /// The margin is time-translation invariant: shifting every entry timestamp by a constant
    /// changes E[t] but not Var(t), so the epoch-anchored and small-anchored margins must agree
    /// EXACTLY — the shift adds only integer terms inside the fused division, so the floor lands
    /// identically. Pre-fix the epoch margins read ~5x wider.
    function test_margin_timeTranslationInvariant() public pure {
        (uint256 fairSmall, uint256 accSmall) = SwapFormulas.nettingMargin(_bucketAt(SMALL_BASE), 0.043833e18, 0);
        (uint256 fairEpoch, uint256 accEpoch) = SwapFormulas.nettingMargin(_bucketAt(EPOCH_BASE), 0.043833e18, 0);
        assertEq(fairEpoch, fairSmall, "fairMargin must not depend on timestamp magnitude");
        assertEq(accEpoch, accSmall, "accruedMargin must not depend on timestamp magnitude");
    }

    /// Absolute pin at epoch scale: for this cohort the true Var(t) is ~1.0e5 s^2, making the
    /// quadratic base term dust — the accrued margin is the linear tail + dust (~$0.55 on this
    /// book). Pre-fix the floored Var(t) read 2,281,664,039 s^2 and the margin $2.78.
    function test_epochMargin_atTrueVarianceScale() public pure {
        (uint256 fairM, uint256 accM) = SwapFormulas.nettingMargin(_bucketAt(EPOCH_BASE), 0.043833e18, 0);
        assertLt(accM, 700_000, "accrued margin must sit at true-Var(t) scale (~$0.55), not phantom scale");
        assertLt(fairM, 5_000_000, "fair margin must sit at true-Var(t) scale (~$4.43), not phantom scale");
    }

    /// Degenerate cohort at epoch scale: all members at ONE timestamp must yield the dust-only
    /// margin (true Var(t) = 0) — the case the floored form most visibly corrupted.
    function test_epochMargin_homogeneousTimeIsDustOnly() public pure {
        (uint256[6] memory n, ) = _members();
        Types.Bucket memory b;
        for (uint256 i = 0; i < 6; i++) {
            b.lpNotional += n[i];
            b.weightedEntryTime += n[i] * EPOCH_BASE;
            b.weightedTimeSq += n[i] * EPOCH_BASE * EPOCH_BASE;
        }
        b.weightedLpRate = int256(b.lpNotional) * 0.043833e18 / 1e18;
        b.memberCount = 6;
        (uint256 fairM, uint256 accM) = SwapFormulas.nettingMargin(b, 0.043833e18, 0);
        uint256 dust = 6 * 64 + (b.lpNotional * 2048) / 1e18;
        assertEq(fairM, dust, "zero time spread must give dust-only fair margin");
        assertEq(accM, dust, "zero time spread must give dust-only accrued margin");
    }

    // ── Second fused site: the convexity-corrected netted accrued mark ─────────────────────────

    uint32 internal constant TERM = 1 days;
    uint256 internal constant ELAPSED = 12 hours; // valuation offset from the anchor (< TERM)
    uint256 internal constant INITIAL_INDEX = 1e27;

    /// Per-member base rates: dispersed so Var(B) and Cov(B,t) are live alongside Var(t).
    function _rates() internal pure returns (int256[6] memory r) {
        r = [int256(0.0430e18), 0.0435e18, 0.0440e18, 0.0438e18, 0.0442e18, 0.0436e18];
    }

    /// Full-moment twin of _bucketAt for calculateBucketUnrealizedPnL: mirrors Utils.addSwapToBucket's
    /// second moments, every member at INITIAL_INDEX (harmonic moment == lpNotional), fee-free,
    /// collateral caps that never bind.
    function _markBucketAt(uint256 baseTs) internal pure returns (Types.Bucket memory b) {
        (uint256[6] memory n, uint256[6] memory dt) = _members();
        int256[6] memory r = _rates();
        for (uint256 i = 0; i < 6; i++) {
            uint256 t = baseTs + dt[i];
            b.lpNotional += n[i];
            b.weightedEntryTime += n[i] * t;
            b.weightedTimeSq += n[i] * t * t;
            b.weightedLpRate += r[i] * int256(n[i]);
            b.weightedRateSq += (n[i] * uint256(r[i]) * uint256(r[i])) / 1e18;
            b.weightedRateTime += r[i] * int256(n[i] * t);
        }
        b.weightedInverseIndex = b.lpNotional;
        b.totalBuyerCollateral = type(uint128).max;
        b.totalPoolBacking = type(uint128).max;
        b.memberCount = 6;
    }

    /// Netted accrued mark on the compounded Cumulative BUY_FIXED path — the only route that reaches
    /// _fixedLegConvexityCorrection. The floating index has grown 12h at 5% simple: identical at
    /// both anchors, as is every elapsed-time input.
    function _accruedMark(uint256 baseTs) internal pure returns (int256) {
        uint256 oracleIndex = INITIAL_INDEX + (INITIAL_INDEX * 5 * ELAPSED) / (100 * 365 days);
        return SwapFormulas.calculateBucketUnrealizedPnL(
            _markBucketAt(baseTs),
            TERM,
            Types.RateType.BUY_FIXED,
            0,
            oracleIndex,
            0,
            Types.RateConvention.Cumulative,
            true,
            true,
            baseTs + ELAPSED
        );
    }

    /// The convexity-corrected accrued mark is time-translation invariant too. Only its g_tt·Var(t)
    /// term is timestamp-magnitude sensitive; on the pre-fix split form the epoch mark read
    /// 1,151,641 atoms above the small-anchor mark (½·g_tt·(2·t̄·δ)·n with g_tt WAD-quantized to
    /// 1e-18/s² at this term; the live 1d book read ~$2.3). Tolerance covers the ≤1 s² floor of the
    /// fused division and the sub-atom drift of the floored Cov(B,t) reconstruction under the shift.
    function test_accruedMark_timeTranslationInvariant() public pure {
        // Positive control: this anchor IS phantom-exposed — the split form the fix replaced reads
        // ≥ 1e9 s² above the fused Var(t) on this cohort (2.28e9 vs 1.02e5).
        Types.Bucket memory b = _markBucketAt(EPOCH_BASE);
        uint256 n = b.lpNotional;
        uint256 split = b.weightedTimeSq / n - (b.weightedEntryTime / n) * (b.weightedEntryTime / n);
        uint256 fused = (b.weightedTimeSq - (b.weightedEntryTime * b.weightedEntryTime) / n) / n;
        assertGt(split - fused, 1e9, "epoch anchor must be phantom-exposed (positive control)");

        int256 small = _accruedMark(SMALL_BASE);
        int256 epoch = _accruedMark(EPOCH_BASE);
        // Floating grew at 5% against a ~4.4% fixed leg: the BUY_FIXED LP mark is a live loss.
        assertLt(small, 0, "accrued mark must be live (positive control)");
        assertApproxEqAbs(epoch, small, 2, "accrued mark must not depend on timestamp magnitude");
    }
}
