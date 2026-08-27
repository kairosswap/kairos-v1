// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { BucketBoundsTest } from "./BucketBounds.t.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { BucketBoundsRef } from "./base/BucketBoundsRef.sol";

/// @title BucketStraddleKinkTest
/// @notice Deterministic regression for the maturity-kink entry-time corner
///         (SwapFormulas._entryTimeCorners) that replaced the old maturity-straddle guard.
///
///         Across the kink tK = now − swapTerm the `timeElapsed` cap makes v(entryTime)
///         non-monotone, and the interior extreme sits at the kink — which 2-corner evaluation
///         over {tLo, tHi} missed (~1.55e9 atoms on the pinned config below; the old P1-premise
///         breach). The enumeration now evaluates tK as a third entry-time corner, so the range
///         contains the extreme BY CONSTRUCTION — v is monotone on [tLo, tK] and [tK, tHi] — and
///         straddling buckets price through the normal tight path instead of the unconditional
///         full-collateral bracket [−totalPoolBacking, +totalBuyerCollateral].
///
///         Pins: (1) tightness — the 3-point range contains the true UNCAPPED sum on the config
///         that used to breach it; (2) whole-bound containment unchanged; (3) anti-rot — a calm
///         straddling bucket's bound is strictly TIGHTER than the full-collateral bracket, so
///         re-introducing a straddle→bracket fallback fails here; (4) an interior entry-time grid
///         across the kink is contained by the 3-point range for all conventions and both marks.
contract BucketStraddleKinkTest is BucketBoundsTest {
    // Rounding slack for interior-point comparisons: far above mulDiv noise, far below the
    // ~1.5e9-atom miss scale this suite exists to catch.
    int256 internal constant KINK_DUST = 1e6;

    function _pinnedScenario() internal pure returns (Scenario memory s, Member[] memory members) {
        // The historical max-P1-miss config: SpotRate / BUY_FIXED / accrued mark, oracleIndex
        // 1.96×, base rate 40%, entry index 2×RAY, fees on.
        s.rateType = Types.RateType.BUY_FIXED;
        s.convention = Types.RateConvention.SpotRate;
        s.accruedOnly = true;
        s.leverage = 6e18;
        s.liqIncentive = 0;
        s.projectedRate = 0;
        s.currentTime = T0 + TERM + 2 * INTERVAL;
        s.oracleIndex = RAY * 196 / 100;

        uint256 mat = s.currentTime - TERM; // entryTime whose elapsed == swapTerm (the kink)
        members = new Member[](3);
        members[0] = Member(1_000_000e6, 0.4e18, 0.04e18, 0.02e18, mat - INTERVAL, 2 * RAY); // expired
        members[1] = Member(1_000_000e6, 0.4e18, 0.04e18, 0.02e18, mat, 2 * RAY); // exactly at kink
        members[2] = Member(1_000_000e6, 0.4e18, 0.04e18, 0.02e18, mat + INTERVAL, 2 * RAY); // active
    }

    /// (1) + (2): on the config that used to under-state the uncapped sum by ~1.55e9 atoms, the
    /// 3-point range now CONTAINS it, and the whole bound still contains the clamped truth.
    function test_straddleKink_threePointRangeContainsKinkExtreme() public pure {
        (Scenario memory s, Member[] memory members) = _pinnedScenario();
        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) = _build(members, s);

        int256 trueSum = 0;
        int256 uncappedSum = 0;
        for (uint256 m = 0; m < 3; m++) {
            trueSum += _clampedMemberValue(members[m], s, ctx);
            uncappedSum += _unclampedMemberValue(members[m], s, ctx);
        }

        // Premise self-check: the kink member must still be a MATERIAL interior extreme (above both
        // edge members by far more than dust) — otherwise containment holds for ANY corner set and
        // this pin rots silently if the config stops stressing the kink.
        {
            int256 vKink = _unclampedMemberValue(members[1], s, ctx);
            int256 vLoEdge = _unclampedMemberValue(members[0], s, ctx);
            int256 vHiEdge = _unclampedMemberValue(members[2], s, ctx);
            int256 vEdgeMax = vLoEdge > vHiEdge ? vLoEdge : vHiEdge;
            assertGt(vKink - vEdgeMax, 1e9, "premise: interior kink extreme must stay economically material");
        }

        BucketBoundsLib.Boxes memory bx = BucketBoundsLib.decodeBoxes(bucket, ctx);
        (int256 pnlLo, int256 pnlHi,) = BucketBoundsRef.memberPnlRange(bucket, bx, ctx);
        assertGe(pnlHi + KINK_DUST, uncappedSum, "3-point corner upper must contain the uncapped sum");
        assertLe(pnlLo - KINK_DUST, uncappedSum, "3-point corner lower must contain the uncapped sum");

        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(bucket, ctx);
        assertLe(lower, trueSum, "lower must not exceed trueSum");
        assertGe(upper, trueSum, "upper must not fall below trueSum");
    }

    /// (3) Anti-rot: a CALM straddling bucket (no cap can bind) must price strictly tighter than
    /// the full-collateral bracket on both sides. If a straddle→unconditional-bracket fallback is
    /// ever re-introduced, both assertions fail.
    function test_straddleKink_calmStraddle_strictlyTighterThanCollateralBracket() public pure {
        Scenario memory s;
        s.rateType = Types.RateType.BUY_FIXED;
        s.convention = Types.RateConvention.Cumulative;
        s.accruedOnly = true;
        s.leverage = 2e18;
        s.liqIncentive = 0;
        s.projectedRate = 0;
        s.currentTime = T0 + TERM + 2 * INTERVAL;
        s.oracleIndex = RAY + RAY / 250; // mild drift — nothing near a cap

        // Unequal notionals keep avgEntryTime on the ACTIVE side of the kink (equal weights would
        // land it exactly at now − TERM, a state poolBounds would classify as expired) — this is
        // the production-plausible dying-bucket shape: a small settled-out stale corner plus a
        // dominant live cohort.
        uint256 mat = s.currentTime - TERM;
        Member[] memory members = new Member[](2);
        members[0] = Member(500_000e6, 0.05e18, 0.004e18, 0.002e18, mat - INTERVAL / 2, RAY);
        members[1] = Member(1_500_000e6, 0.052e18, 0.004e18, 0.002e18, mat + INTERVAL / 2, RAY);

        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) = _build(members, s);
        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(bucket, ctx);

        int256 trueSum = _clampedMemberValue(members[0], s, ctx) + _clampedMemberValue(members[1], s, ctx);
        assertLe(lower, trueSum, "containment (lower)");
        assertGe(upper, trueSum, "containment (upper)");

        assertGt(lower, -SwapFormulas.safeCast(bucket.totalPoolBacking), "calm straddle must beat the -poolBacking floor");
        assertLt(upper, SwapFormulas.safeCast(bucket.totalBuyerCollateral), "calm straddle must beat the +buyerCollateral cap");
    }

    /// (4) The direct lemma check: with only entry time heterogeneous, the 3-point range must
    /// contain the full-notional single-profile value at a dense interior grid across the kink —
    /// for every convention, both marks, both rate types, and (Spot conventions) a falling oracle.
    function test_straddleKink_interiorGrid_containedAllConventions() public pure {
        for (uint256 conv = 0; conv < 3; conv++) {
            for (uint256 mark = 0; mark < 2; mark++) {
                for (uint256 rt = 0; rt < 2; rt++) {
                    _gridCase(Types.RateConvention(conv), mark == 0, Types.RateType(rt), false);
                }
            }
        }
        // Falling oracle (below every entry index) — the negative-accrual regime legal for Spot.
        _gridCase(Types.RateConvention.SpotRate, true, Types.RateType.BUY_FIXED, true);
        _gridCase(Types.RateConvention.SpotRate, false, Types.RateType.BUY_FLOATING, true);
        _gridCase(Types.RateConvention.SpotCompoundRate, true, Types.RateType.BUY_FIXED, true);
    }

    function _gridCase(Types.RateConvention conv, bool accruedOnly, Types.RateType rt, bool falling) internal pure {
        Scenario memory s;
        s.rateType = rt;
        s.convention = conv;
        s.accruedOnly = accruedOnly;
        s.leverage = 2e18;
        s.liqIncentive = 0;
        s.projectedRate = accruedOnly ? int256(0) : int256(0.05e18);
        s.currentTime = T0 + TERM + 2 * INTERVAL;
        s.oracleIndex = falling ? RAY - RAY / 20 : RAY + RAY / 100;

        uint256 mat = s.currentTime - TERM;
        uint256 tLo = mat - INTERVAL;
        uint256 tHi = mat + INTERVAL;

        // Two members heterogeneous ONLY in entry time — the box is degenerate in every other
        // dimension, so the range is exactly the entry-time sweep of the single profile.
        Member[] memory members = new Member[](2);
        members[0] = Member(1_000_000e6, 0.05e18, 0.004e18, 0.002e18, tLo, RAY);
        members[1] = Member(1_000_000e6, 0.05e18, 0.004e18, 0.002e18, tHi, RAY);
        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) = _build(members, s);

        BucketBoundsLib.Boxes memory bx = BucketBoundsLib.decodeBoxes(bucket, ctx);
        (int256 pnlLo, int256 pnlHi,) = BucketBoundsRef.memberPnlRange(bucket, bx, ctx);

        // Dense interior sample, clustered around the kink where the extreme lives.
        uint256[9] memory samples =
            [tLo + 1, tLo + INTERVAL / 3, mat - 1000, mat - 1, mat, mat + 1, mat + 1000, tHi - INTERVAL / 3, tHi - 1];
        for (uint256 i = 0; i < samples.length; i++) {
            Member memory probe = Member(2_000_000e6, 0.05e18, 0.004e18, 0.002e18, samples[i], RAY);
            int256 v = _unclampedMemberValue(probe, s, ctx);
            assertLe(pnlLo - KINK_DUST, v, "interior entry time below 3-point lower");
            assertGe(pnlHi + KINK_DUST, v, "interior entry time above 3-point upper");
        }
    }
}
