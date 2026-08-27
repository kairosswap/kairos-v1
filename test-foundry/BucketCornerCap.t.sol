// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { BucketBoundsTest } from "./BucketBounds.t.sol";
import { console } from "forge-std/console.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { BucketBoundsRef } from "./base/BucketBoundsRef.sol";

/// @title BucketCornerCapTest
/// @notice Corner-enumeration cost + tightness regression (formerly the corner-count cap regression).
///
///         A sub-bucket cohorts by (time-interval, rate-band) but its members can still differ in
///         (rate-within-band, entryIndex, utilFee, riskPremium, entryTime). Each non-degenerate BOX
///         dimension DOUBLES the number of box corners `memberPnlRange` evaluates — but utilFee and
///         riskPremium are ONE box dimension, not two: the valuation depends on them only through
///         their sum, so the bucket stores the per-member sum's extremes (Types.Bucket.minFeeSum /
///         maxFeeSum, maintained by Utils.addSwapToBucket) and decodeBoxes reads them as the single
///         merged fee axis. MAX_CORNERS is the
///         resulting 4-dimension maximum (16), so the corner-count fallback is unreachable and every
///         non-straddling bucket takes the exact tight path — including the realistic prod bucket
///         (fee-slope + index + entry-time heterogeneous) that the old cap of 4 pushed onto the
///         aggregate-collateral bracket (a ~2×-utilization mint/burn spread; see
///         ProdHeterogeneousBucketTax.t.sol). This is affordable because the enumeration's only
///         expensive term — the deriveRateFromIndex exp/ln — is hoisted per (index, entryTime) corner
///         (≤4 evals per bucket regardless of corner count); the rest is mulDiv-level leg assembly.
///
///         This suite pins: (a) the full 16-corner enumeration's ABSOLUTE gas ceiling (the liveness
///         property the old cap provided, now delivered by hoisting instead of by giving up bound
///         tightness); (b) that 3+-dim buckets stay on the TIGHT path (strictly inside the
///         aggregate-collateral bracket) and still contain the true clamped sum; (c) the FEE MERGE —
///         a bucket heterogeneous in the risk premium costs the same as one heterogeneous only in
///         the utilization fee. (c) is a funds-safety pin, not a perf nicety: the premium is
///         oracle-posted (RiskRateOracle re-posts at least daily), so it is non-degenerate in normal
///         production, and un-merging it doubles every occupied bucket's enumeration — ~5.9M gas
///         across the occupancy ceiling, which put the worst-case LP withdraw over the EIP-7825
///         per-tx cap (an unwithdrawable pool). MaxOccupancyGasBudget gates the book-level number;
///         this is the per-bucket root cause.
///
///         Every test threads a FUZZED `salt` into member notionals. The valuation is otherwise built
///         from compile-time constants, which the optimizer constant-folds — reporting ~0 gas for the
///         corner loop and even mis-evaluating the branch under test. A fuzz argument is non-foldable,
///         so the enumeration runs for real. `salt` perturbs magnitude only; the corner COUNT (set by
///         which dimensions are spread) is unaffected.
contract BucketCornerCapTest is BucketBoundsTest {
    uint256 internal constant BLOCK_GAS = 30_000_000;

    /// @dev Two members, memberCount fixed at 2 so the ONLY variable is the corner count. Each
    ///      `spread*` flag makes that box dimension non-degenerate, adding a factor of 2 — EXCEPT
    ///      `sPrem`, which shares the merged fee axis with `sFee` and so adds a factor of 2 only when
    ///      `sFee` is false. All false → 1 corner; all true → 16. Entry times stay inside one interval and well after
    ///      `currentTime − swapTerm`, so the maturity-straddle guard never fires and the corner path
    ///      (or its cap) is what runs.
    function _spreadMembers(uint256 salt, bool sRate, bool sIndex, bool sFee, bool sPrem, bool sTime)
        internal
        pure
        returns (Member[] memory members)
    {
        uint256 n = 1_000_000e6 + (salt % 1e6); // fuzz-perturbed notional: blocks constant folding
        members = new Member[](2);
        members[0] = Member({
            notional: n,
            baseRate: 0.05e18,
            utilFee: 0.01e18,
            riskPremium: 0.01e18,
            entryTime: T0,
            entryIndex: RAY
        });
        // Build member b INDEPENDENTLY. `Member memory b = members[0]` would alias the same memory,
        // so field writes below would mutate member 0 too — collapsing the bucket to homogeneous.
        members[1] = Member({
            notional: n,
            baseRate: sRate ? int256(0.30e18) : int256(0.05e18),
            utilFee: sFee ? uint256(0.04e18) : uint256(0.01e18),
            riskPremium: sPrem ? uint256(0.02e18) : uint256(0.01e18),
            entryTime: sTime ? T0 + INTERVAL - 1 : T0,
            entryIndex: sIndex ? (RAY * 105) / 100 : RAY
        });
    }

    /// @dev Same shape as `_spreadMembers` but with TINY spreads, so the enumerated (uncapped) bound
    ///      stays well inside the aggregate-collateral bracket rather than clamping to it under a large
    ///      rate swing. This lets the correctness tests DISTINGUISH "enumeration ran and stayed tight"
    ///      (≤ MAX_CORNERS) from "the cap fell back to the full bracket" (> MAX_CORNERS): with calm
    ///      spreads only the cap can produce the full [−backing, +col] bracket.
    function _calmMembers(uint256 salt, bool sRate, bool sIndex, bool sFee, bool sPrem, bool sTime)
        internal
        pure
        returns (Member[] memory members)
    {
        uint256 n = 1_000_000e6 + (salt % 1e6);
        members = new Member[](2);
        members[0] = Member(n, 0.05e18, 0.01e18, 0.01e18, T0, RAY);
        members[1] = Member({
            notional: n,
            baseRate: sRate ? int256(0.051e18) : int256(0.05e18),
            utilFee: sFee ? uint256(0.011e18) : uint256(0.01e18),
            riskPremium: sPrem ? uint256(0.011e18) : uint256(0.01e18),
            entryTime: sTime ? T0 + INTERVAL / 10 : T0,
            entryIndex: sIndex ? (RAY * 1001) / 1000 : RAY
        });
    }

    function _scenario() internal pure returns (Scenario memory s) {
        s.rateType = Types.RateType.BUY_FIXED;
        s.convention = Types.RateConvention.SpotRate;
        s.accruedOnly = false; // fair mark
        s.oracleIndex = RAY;
        s.projectedRate = 0.06e18;
        s.currentTime = T0 + INTERVAL; // 1 interval in — no straddle (mat << T0)
        s.leverage = 3e18;
        s.liqIncentive = 0;
    }

    function _measure(uint256 salt, string memory label, bool sR, bool sI, bool sF, bool sP, bool sT)
        internal
        view
        returns (uint256 gasUsed)
    {
        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) =
            _build(_spreadMembers(salt, sR, sI, sF, sP, sT), _scenario());
        uint256 g0 = gasleft();
        BucketBoundsRef.bucketPnLBounds(bucket, ctx);
        gasUsed = g0 - gasleft();
        console.log(label, gasUsed);
    }

    // ── Raw per-corner cost (uncapped memberPnlRange) — WHY the cap is needed ──────────────

    /// @notice memberPnlRange has no cap (the cap is in bucketPnLBounds); it enumerates all corners.
    ///         Confirms the fully-heterogeneous range is both wide (corners genuinely diverge) and
    ///         far costlier than the homogeneous case (the per-corner gas the cap exists to bound).
    /// forge-config: default.fuzz.runs = 4
    function testFuzz_rawCornerCostExistsAndDiverges(uint256 salt) public view {
        Scenario memory s = _scenario();
        (Types.Bucket memory b1, BucketBoundsLib.Ctx memory c1) = _build(_spreadMembers(salt, false, false, false, false, false), s);
        (Types.Bucket memory b16, BucketBoundsLib.Ctx memory c16) = _build(_spreadMembers(salt, true, true, true, true, true), s);
        BucketBoundsLib.Boxes memory bx1 = BucketBoundsLib.decodeBoxes(b1, c1);
        BucketBoundsLib.Boxes memory bx16 = BucketBoundsLib.decodeBoxes(b16, c16);

        uint256 g = gasleft();
        BucketBoundsRef.memberPnlRange(b1, bx1, c1);
        uint256 raw1 = g - gasleft();
        g = gasleft();
        (int256 pnlLo, int256 pnlHi,) = BucketBoundsRef.memberPnlRange(b16, bx16, c16);
        uint256 raw16 = g - gasleft();

        console.log("[uncapped memberPnlRange gas]  1-corner:", raw1, " 16-corner:", raw16);

        assertGt(pnlHi - pnlLo, int256(1e9), "16 corners must produce a wide (non-collapsed) range");
        assertGt(raw16, raw1 + 50_000, "16-corner enumeration must be far costlier (the cost the cap bounds)");
    }

    /// @notice THE FEE-MERGE PIN. The bucket stores utilFee + riskPremium as ONE range
    ///         (minFeeSum/maxFeeSum, tracked at addSwapToBucket time), so a bucket heterogeneous
    ///         in BOTH prices the same CORNER COUNT as one heterogeneous in the fee alone — one fee
    ///         dimension, same gas (the sum box is wider when the premium spread adds to it, which
    ///         only moves mulDiv operand sizes). Without the merge the premium is a 5th dimension
    ///         that doubles every occupied bucket's enumeration; at the occupancy ceiling that is
    ///         the difference between a withdrawable and an unwithdrawable pool
    ///         (MaxOccupancyGasBudget). Pinned on the RAW uncapped enumeration so no downstream
    ///         gate can mask a regression.
    /// forge-config: default.fuzz.runs = 4
    function testFuzz_premiumSpreadIsFreeOnTheMergedFeeAxis(uint256 salt) public view {
        Scenario memory s = _scenario();
        (Types.Bucket memory bF, BucketBoundsLib.Ctx memory cF) = _build(_spreadMembers(salt, true, true, true, false, true), s);
        (Types.Bucket memory bFP, BucketBoundsLib.Ctx memory cFP) = _build(_spreadMembers(salt, true, true, true, true, true), s);
        BucketBoundsLib.Boxes memory bxF = BucketBoundsLib.decodeBoxes(bF, cF);
        BucketBoundsLib.Boxes memory bxFP = BucketBoundsLib.decodeBoxes(bFP, cFP);

        // The box IS the stored merged axis: min/max of (utilFee + riskPremium) over the members.
        assertEq(bxFP.fLo, uint256(bFP.minFeeSum), "merged fee box lower");
        assertEq(bxFP.fHi, uint256(bFP.maxFeeSum), "merged fee box upper");
        // Pin the stored sums to the member literals: 0.01+0.01 and 0.04+0.02.
        assertEq(uint256(bFP.minFeeSum), 0.02e18, "min member fee sum");
        assertEq(uint256(bFP.maxFeeSum), 0.06e18, "max member fee sum");

        uint256 g = gasleft();
        BucketBoundsRef.memberPnlRange(bF, bxF, cF);
        uint256 rawFee = g - gasleft();
        g = gasleft();
        BucketBoundsRef.memberPnlRange(bFP, bxFP, cFP);
        uint256 rawFeePrem = g - gasleft();

        console.log("[raw memberPnlRange gas]  fee-spread:", rawFee, " fee+premium-spread:", rawFeePrem);
        // Same corner count => same enumeration cost. Allow only magnitude-driven jitter (the wider
        // fee box shifts mulDiv operand sizes), never a doubling.
        assertLt(rawFeePrem, rawFee + rawFee / 10, "premium spread must not add a corner dimension");
    }

    // ── Gas: the full enumeration stays cheap at every corner count (hoisting, not fallback) ─────

    /// @notice The absolute per-bucket gas ceiling of the 16-corner enumeration through
    ///         `bucketPnLBounds` — the liveness property MAX_CORNERS==4 used to provide by giving up
    ///         tightness, now delivered by the (index, entryTime) exp/ln hoist. The worst-case
    ///         mint/burn scan budget (Utils.MAX_ACTIVE_WINDOWS sizing) rests on this per-bucket bound:
    ///         at the 63-sub-bucket occupancy ceiling the book-level scan is ~63× this number, so a
    ///         per-bucket regression here is an EIP-7825 breach there.
    /// forge-config: default.fuzz.runs = 2
    function testFuzz_gas_fullEnumerationBounded(uint256 salt) public view {
        console.log("[bucketPnLBounds gas by spread dims, memberCount=2, MAX_CORNERS=16]");
        uint256 g1 = _measure(salt, "   1 corner  (0 dims)     :", false, false, false, false, false);
        uint256 g2 = _measure(salt, "   2 corners (rate)       :", true, false, false, false, false);
        uint256 g4 = _measure(salt, "   4 corners (r,time)     :", true, false, false, false, true);
        uint256 g8 = _measure(salt, "   8 corners (r,idx,t)    :", true, true, false, false, true);
        uint256 g16 = _measure(salt, "  16 corners (+fee)       :", true, true, true, false, true);
        uint256 g16p = _measure(salt, "  16 corners (+premium)   :", true, true, true, true, true);
        console.log("  buckets to a 30M block at 16 corners:", BLOCK_GAS / g16p);

        assertGt(g4, g2, "corner count must cost real (monotone) gas on the tight path");
        assertGt(g16, g8, "monotone through the full enumeration");
        // The expensive exp/ln is hoisted per (index, entryTime) corner, so the fee doubling adds only
        // cheap leg assembly: the FULL 16-corner enumeration must stay within a hard per-bucket ceiling
        // (occupancy-scan budget: see Utils.MAX_ACTIVE_WINDOWS) and within a small multiple of the
        // 8-corner cost.
        assertLt(g16p, 200_000, "full enumeration must stay under the per-bucket gas ceiling");
        assertLt(g16p, g8 * 4, "fee corner doubling must add only cheap leg assembly");
        // The premium rides the merged fee axis — adding it must not add a dimension (see
        // testFuzz_premiumSpreadIsFreeOnTheMergedFeeAxis for the raw-enumeration twin).
        assertLt(g16p, g16 + g16 / 10, "premium spread must not add a corner dimension");
    }

    /// @notice MERGED-AXIS CONTAINMENT — the soundness premise the fee merge rests on. The
    ///         enumeration evaluates only the endpoints of (utilFee + riskPremium), so a member whose
    ///         individual fee/premium coordinates are NOT box corners, and whose SUM lands strictly
    ///         inside the merged range, must still be contained. This is not a new premise: a real
    ///         member's (fee, premium) pair need not have matched any of the old 2-axis enumeration's
    ///         four corners either — every corner value is linear in the sum, so interior sums lie
    ///         between the endpoint values. The merge just makes the reliance explicit, so pin it.
    /// forge-config: default.fuzz.runs = 64
    function testFuzz_mergedFeeAxis_interiorSumContained(uint256 salt) public pure {
        Scenario memory s = _scenario();
        uint256 n = 1_000_000e6 + (salt % 1e6);
        Member[] memory members = new Member[](3);
        // Merged fee box = [min, max] of the per-member (fee + premium) sum = [0.02e18, 0.06e18].
        members[0] = Member(n, 0.05e18, 0.010e18, 0.010e18, T0, RAY);
        members[1] = Member(n, 0.052e18, 0.040e18, 0.020e18, T0 + INTERVAL / 4, RAY * 101 / 100);
        // Interior on the merged axis (sum 0.05e18), and neither coordinate is a box endpoint.
        members[2] = Member(n, 0.051e18, 0.038e18, 0.012e18, T0 + INTERVAL / 8, RAY * 1005 / 1000);

        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) = _build(members, s);
        BucketBoundsLib.Boxes memory bx = BucketBoundsLib.decodeBoxes(bucket, ctx);
        uint256 interiorSum = members[2].utilFee + members[2].riskPremium;
        assertGt(interiorSum, bx.fLo, "interior member must sit strictly inside the merged fee box");
        assertLt(interiorSum, bx.fHi, "interior member must sit strictly inside the merged fee box");

        _checkContainment(members, s);
    }

    // ── Tightness: every corner count stays on the tight path and always contains truth ──

    function _aggregateBracket(Types.Bucket memory bucket) internal pure returns (int256 lo, int256 hi) {
        lo = -SwapFormulas.safeCast(bucket.totalPoolBacking);
        hi = SwapFormulas.safeCast(bucket.totalBuyerCollateral);
    }

    function _truth(Member[] memory members, Scenario memory s, BucketBoundsLib.Ctx memory ctx)
        internal
        pure
        returns (int256 t)
    {
        for (uint256 m = 0; m < members.length; m++) t += _clampedMemberValue(members[m], s, ctx);
    }

    /// @notice A CALM 8-corner bucket (3 spread dims — the shape the old MAX_CORNERS=4 pushed onto the
    ///         full collateral bracket) now stays on the exact tight path: the bound is strictly INSIDE
    ///         the aggregate-collateral bracket and still contains the true clamped sum. This is the
    ///         realistic prod shape (entry time + entry index + rate/fee drift), so its tightness is
    ///         what keeps the LP mint/burn spread at netting/tight-bracket levels instead of
    ///         ~2× bucket utilization.
    /// forge-config: default.fuzz.runs = 64
    function testFuzz_tightPath_threeSpreadDims(uint256 salt) public view {
        Scenario memory s = _scenario();
        Member[] memory members = _calmMembers(salt, true, true, false, false, true); // 8 corners (r,idx,t)
        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) = _build(members, s);

        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(bucket, ctx);
        (int256 aggLo, int256 aggHi) = _aggregateBracket(bucket);
        assertTrue(lower > aggLo || upper < aggHi, "8-corner bucket must stay tighter than the aggregate bracket");

        int256 truth = _truth(members, s, ctx);
        assertLe(lower, truth, "tight bound contains truth (lower)");
        assertGe(upper, truth, "tight bound contains truth (upper)");
    }

    /// @notice The FULL calm bucket (all 5 member axes spread — 4 box dimensions, 16 corners, since
    ///         the premium rides the merged fee axis) also stays tight and contains truth: the
    ///         corner-count fallback is unreachable by construction (MAX_CORNERS == 2^4).
    /// forge-config: default.fuzz.runs = 64
    function testFuzz_tightPath_allSpreadDims(uint256 salt) public view {
        Scenario memory s = _scenario();
        Member[] memory members = _calmMembers(salt, true, true, true, true, true); // 16 corners (fee+premium merged)
        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) = _build(members, s);

        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(bucket, ctx);
        (int256 aggLo, int256 aggHi) = _aggregateBracket(bucket);
        assertTrue(lower > aggLo || upper < aggHi, "16-corner bucket must stay tighter than the aggregate bracket");

        int256 truth = _truth(members, s, ctx);
        assertLe(lower, truth, "tight bound contains truth (lower)");
        assertGe(upper, truth, "tight bound contains truth (upper)");
    }

    /// @notice A 4-corner bucket (2 spread dims == MAX_CORNERS) stays on the exact tight path: the
    ///         bound is strictly INSIDE the aggregate-collateral bracket (so the cap did NOT fire),
    ///         and still contains the true clamped sum. This pins the threshold boundary.
    /// forge-config: default.fuzz.runs = 64
    function testFuzz_cap_tightPathAtThreshold(uint256 salt) public view {
        Scenario memory s = _scenario();
        Member[] memory members = _calmMembers(salt, true, false, false, false, true); // 4 corners (r,t)
        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) = _build(members, s);

        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(bucket, ctx);
        (int256 aggLo, int256 aggHi) = _aggregateBracket(bucket);
        // Tight path: at least one side is strictly inside the full collateral swing (the fallback
        // would pin BOTH sides to it). A calm 2-dim bucket does not exhaust member collateral.
        assertTrue(lower > aggLo || upper < aggHi, "4-corner bucket must stay tighter than the aggregate bracket");

        int256 truth = _truth(members, s, ctx);
        assertLe(lower, truth, "tight bound contains truth (lower)");
        assertGe(upper, truth, "tight bound contains truth (upper)");
    }
}
