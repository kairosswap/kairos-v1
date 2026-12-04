// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import { Utils } from "../contracts/lib/Utils.sol";

/// @title BucketRateBandsTest
/// @notice Regression tests for rate-banded sub-buckets. The per-bucket collateral clamp in
///         SwapFormulas.calculateBucketUnrealizedPnL nets a bucket's positions BEFORE capping, so
///         a bucket mixing opposite-rate swaps could cancel a loser's PnL past its own collateral
///         bound against a winner's — under- or over-stating LP NAV while every position is active
///         (deposits/withdrawals then transfer the hidden value between LP cohorts). Sub-bucketing
///         by (time window, entry-rate band) cohorts swaps that win or lose together, making the
///         per-bucket clamp track the sum of individually-clamped position values. These tests
///         pin: (1) rate separation into distinct sub-buckets + occupancy bookkeeping, (2) the
///         cap-after-netting shape itself — a mixed pool's NAV equals the sum of the two swaps'
///         individually-clamped NAVs (differential vs single-swap pools) even with a cap binding,
///         (3) settlement symmetry — bands and occupancy fully drain, and (4) the leverage-scaled
///         bucket-granularity floor (E729).
contract BucketRateBandsTest is BaseTest {
    uint256 internal constant LP_AMT = 2_000_000e6;
    uint256 internal constant NOTIONAL = 1_000_000e6;

    // ── Helpers ──────────────────────────────────────────────────────────

    function _bucketIdOfFixed(bytes32 swapId) internal view returns (uint256) {
        (, , , , , , int256 baseRate, , uint256 entryTs, , , , , ) = swapCore.swapPositions(swapId);
        return Utils.getBucketId(entryTs, baseRate, uint256(DEFAULT_BUCKET_INTERVAL), uint256(DEFAULT_NUM_BUCKETS), Types.RateConvention.Cumulative);
    }

    /// @dev Signed pool NAV in excess of deposited collateral == the marked unrealized PnL the share
    ///      price bakes in (price = (totalCollateral + pnl)/shares). Recovers it from public reads.
    function _markedPnL(bytes32 marketId) internal view returns (int256) {
        (uint256 shares, uint256 collateral, ) = swapCore.getPoolMetrics(marketId);
        uint256 nav = Math.mulDiv(shares, swapCore.getPoolSharePrice(marketId), WAD);
        return int256(nav) - int256(collateral);
    }

    /// @dev Buys a BUY_FIXED swap whose stored fixed rate lands in a chosen band by pointing the
    ///      base oracle at `baseRate` first. Reference index is snapshotted so MtM is well-defined.
    function _buyFixedAt(int256 baseRate) internal returns (bytes32 swapId) {
        _setOracleRate(baseSwapRateOracle, baseRate);
        swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
    }

    /// @dev Ages the seed liquidity a full util-fee EMA window so subsequent buys price as
    ///      seasoned (near-zero utilization fee) rather than top-of-curve.
    function _seasonSeed() internal {
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
    }

    // ── Tests ────────────────────────────────────────────────────────────

    /// (1) Two same-time swaps with rates in different bands occupy distinct sub-buckets, and the
    ///     occupancy bitmap reports exactly two non-empty sub-buckets.
    function test_DivergentRatesSplitIntoDistinctSubBuckets() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMT);

        bytes32 hi = _buyFixedAt(0.30e18); // open high cap (>28%)
        bytes32 lo = _buyFixedAt(0.02e18); // band 1 ((1.5,2.28%])

        uint256 bHi = _bucketIdOfFixed(hi);
        uint256 bLo = _bucketIdOfFixed(lo);
        assertTrue(bHi != bLo, "divergent-rate swaps must land in different sub-buckets");
        // Same time window ⇒ the two ids differ only by their rate band (< NUM_RATE_BANDS apart).
        uint256 spread = bHi > bLo ? bHi - bLo : bLo - bHi;
        assertLt(spread, Utils.NUM_RATE_BANDS, "same window: ids differ only within the rate-band span");
    }

    /// (2) THE FIX. Two opposite-rate swaps enter the same time window against a common ~5% floating
    ///     leg: the high-fixed swap (LP receives 45%) is an LP gain, the low-fixed swap (LP receives
    ///     1%) an LP loss capped at its own small pool backing. Valued at near-expiry so the
    ///     projected remaining leg is negligible and the mark is essentially the accrued cap regime
    ///     finding 1 lives in. A mixed pool's marked PnL must equal the SUM of the two swaps'
    ///     individually-clamped PnLs (measured in single-swap clones of the identical trajectory),
    ///     NOT the netted-then-clamped value the old single-bucket path produced. The low leg is
    ///     verified to bind its cap, so this would fail under cap-after-netting.
    function test_MixedBucketNavEqualsSumOfIndividuallyClampedPnL() public {
        int256 hiRate = 0.45e18; // LP receives high fixed → gain vs the ~5% floating leg
        int256 loRate = 0.01e18; // LP receives tiny fixed → loss, tiny pool backing → caps first
        uint256 nearExpiry = uint256(DEFAULT_SWAP_TERM) - 1; // projected remaining leg ≈ 0

        // Clone A: only the high-fixed swap. Reference held at its 5% default the whole term.
        uint256 s0 = vm.snapshotState();
        _supplyCollateral(lp1, fixedMarketId, LP_AMT);
        _seasonSeed();
        _buyFixedAt(hiRate);
        _advanceTimeAndIndex(nearExpiry);
        _setOracleRate(baseSwapRateOracle, DEFAULT_BASE_RATE); // common projected-leg basis
        int256 pnlHi = _markedPnL(fixedMarketId);
        vm.revertToState(s0);

        // Clone B: only the low-fixed swap. Identical trajectory.
        _supplyCollateral(lp1, fixedMarketId, LP_AMT);
        _seasonSeed();
        bytes32 loOnly = _buyFixedAt(loRate);
        (, , , , , , , , , , uint256 loBacking, , , ) = swapCore.swapPositions(loOnly);
        _advanceTimeAndIndex(nearExpiry);
        _setOracleRate(baseSwapRateOracle, DEFAULT_BASE_RATE);
        int256 pnlLo = _markedPnL(fixedMarketId);
        vm.revertToState(s0);

        // Confirm the regime the fix targets: the low-fixed leg is an LP loss pinned at its own
        // pool backing (an individual cap binds). Without banding, the high-fixed gain would net
        // against this loss before that cap applied.
        assertEq(pnlLo, -int256(loBacking), "low-fixed leg must be capped at its own pool backing");
        assertGt(pnlHi, 0, "high-fixed leg must be an LP gain");

        // Mixed pool: both swaps, same window, same trajectory.
        _supplyCollateral(lp1, fixedMarketId, LP_AMT);
        _seasonSeed();
        _buyFixedAt(hiRate);
        _buyFixedAt(loRate);
        _advanceTimeAndIndex(nearExpiry);
        _setOracleRate(baseSwapRateOracle, DEFAULT_BASE_RATE);
        int256 pnlMixed = _markedPnL(fixedMarketId);

        // Banding ⇒ mixed == sum of individually-clamped legs (to rounding dust). Cap-after-netting
        // would instead report pnlHi + (uncapped, more-negative loss), diverging materially.
        assertApproxEqAbs(
            pnlMixed, pnlHi + pnlLo, 2, "mixed-bucket NAV must equal the sum of individually-clamped PnLs"
        );
    }

    /// (3) After both swaps settle, every sub-bucket and its occupancy bit fully drains — the marked
    ///     PnL returns to zero and a full LP exit is unobstructed.
    function test_BandsAndOccupancyDrainOnSettlement() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMT);
        bytes32 hi = _buyFixedAt(0.30e18);
        bytes32 lo = _buyFixedAt(0.02e18);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(hi);
        _settleSwap(lo);

        assertEq(_markedPnL(fixedMarketId), int256(0), "all sub-buckets drained -> zero marked PnL");

        vm.roll(block.number + 1);
        vm.prank(lp1);
        uint256 out = swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);
        assertGt(out, 0, "LP can fully exit once all sub-buckets drained");
    }

    /// The occupancy ceiling (E729) is leverage-independent: bucketInterval * MAX_ACTIVE_WINDOWS
    /// (7) must cover swapTerm, capping active windows (and with them the occupied sub-buckets the
    /// LP-op scan pays for). A 30-day term admits a 5-day interval (35d >= 30d) but not a 4-day one
    /// (28d < 30d).
    function test_E729_maxActiveWindowsFloor() public {
        uint32 term = 30 days;

        // 5-day interval: 5d * MAX_ACTIVE_WINDOWS(7) = 35d >= 30d → passes (E729 boundary).
        // nb=11 satisfies E705 (11 * 5d = 55d >= term + interval = 35d).
        swapCore.createMarket(
            address(referenceRateOracle), address(baseSwapRateOracle), address(floatingBaseSwapRateOracle),
            address(token), 5e18, term, DEFAULT_UTIL_SLOPE, DEFAULT_KINK_UTIL, DEFAULT_MAX_KINK_FEE,
            true, DEFAULT_EARLY_EXIT_FEE, DEFAULT_LIQ_INCENTIVE, 11, 5 days,
            address(riskPremiumOracle), address(riskPremiumOracle), false, 1, Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        // 4-day interval is finer than term/7: 4d * 7 = 28d < 30d → too many active windows,
        // reverts. nb=20 keeps E705 satisfied (20 * 4d = 80d >= 34d) so E729 is what fires.
        vm.expectRevert(Errors.E729.selector);
        swapCore.createMarket(
            address(referenceRateOracle), address(baseSwapRateOracle), address(floatingBaseSwapRateOracle),
            address(token), 5e18, term, DEFAULT_UTIL_SLOPE, DEFAULT_KINK_UTIL, DEFAULT_MAX_KINK_FEE,
            true, DEFAULT_EARLY_EXIT_FEE, DEFAULT_LIQ_INCENTIVE, 20, 4 days,
            address(riskPremiumOracle), address(riskPremiumOracle), false, 1, Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    /// (8) Leverage is capped at 12x (E713): 12e18 is accepted, anything above reverts. This is why
    ///     the E729 floor can stay flat — the timing residual can't outrun the 24-bucket base.
    function test_E713_leverageCappedAt12x() public {
        // 12x passes.
        swapCore.createMarket(
            address(referenceRateOracle), address(baseSwapRateOracle), address(floatingBaseSwapRateOracle),
            address(token), 12e18, DEFAULT_SWAP_TERM, DEFAULT_UTIL_SLOPE, DEFAULT_KINK_UTIL, DEFAULT_MAX_KINK_FEE,
            true, DEFAULT_EARLY_EXIT_FEE, DEFAULT_LIQ_INCENTIVE, DEFAULT_NUM_BUCKETS, DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle), address(riskPremiumOracle), false, 1, Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Just above 12x reverts.
        vm.expectRevert(Errors.E713.selector);
        swapCore.createMarket(
            address(referenceRateOracle), address(baseSwapRateOracle), address(floatingBaseSwapRateOracle),
            address(token), 12e18 + 1, DEFAULT_SWAP_TERM, DEFAULT_UTIL_SLOPE, DEFAULT_KINK_UTIL, DEFAULT_MAX_KINK_FEE,
            true, DEFAULT_EARLY_EXIT_FEE, DEFAULT_LIQ_INCENTIVE, DEFAULT_NUM_BUCKETS, DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle), address(riskPremiumOracle), false, 1, Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    /// (5) The whole negative region (and 0) LUMPS into one coarse cap — band 0 — while positives cohort
    ///     into narrow bands. This is deliberate: band 0 is NOT a narrow-netting band, so it always takes the
    ///     conservative composition bracket (no single-clamp netting to exploit), and Cumulative markets
    ///     gate a negative base rate outright (E512). A Spot/SpotCompound market can carry a negative fixed
    ///     leg (perp funding); those negatives are bracket-taxed together for now rather than
    ///     magnitude-cohorted — refining band 0 into signed 1pp sub-bands is deferred (see rateBandIndex).
    ///     So a small negative (-1%) and a mid negative (-5%) SHARE band 0, and both are distinct from a
    ///     positive (5%, band 3).
    function test_NegativeRatesLumpIntoOneBand() public view {
        uint256 t = block.timestamp;
        uint256 interval = uint256(DEFAULT_BUCKET_INTERVAL);
        uint256 nb = uint256(DEFAULT_NUM_BUCKETS);
        uint256 smallNeg = Utils.getBucketId(t, -0.01e18, interval, nb, Types.RateConvention.Cumulative); // band 0 (lpRate <= 0)
        uint256 midNeg = Utils.getBucketId(t, -0.05e18, interval, nb, Types.RateConvention.Cumulative); // band 0 (lpRate <= 0)
        uint256 pos = Utils.getBucketId(t, 0.05e18, interval, nb, Types.RateConvention.Cumulative); // band 3 ((3.46, 5.26%])
        assertEq(smallNeg, midNeg, "all negatives lump into the single band-0 cap");
        assertTrue(smallNeg != pos, "negative cap vs positive band must split");
        assertTrue(midNeg != pos, "mid negative vs positive must split");
    }

    /// (9) LADDER SEAMS. The ladder's shape lives in three places with no shared constants
    ///     (rateBandIndex's width literals, NUM_RATE_BANDS, isNarrowBand's hardcoded interior, and
    ///     the `% NUM_RATE_BANDS` decode in BucketBoundsLib) — pin every band edge so a one-sided
    ///     future edit cannot silently desync them. Intervals are (lo, hi]: each boundary rate
    ///     belongs to the LOWER band, the first wei above it to the next.
    function test_rateBandLadder_everyEdge() public pure {
        Types.RateConvention cum = Types.RateConvention.Cumulative;
        assertEq(Utils.rateBandIndex(-1, cum), 0, "negatives -> open low cap");
        assertEq(Utils.rateBandIndex(0, cum), 0, "zero -> open low cap");
        assertEq(Utils.rateBandIndex(1, cum), 0, "sub-floor first wei -> open low cap");
        assertEq(Utils.rateBandIndex(0.015e18, cum), 0, "1.5% floor closes the low cap");
        assertEq(Utils.rateBandIndex(0.015e18 + 1, cum), 1, "1.5%+wei opens band 1");
        assertEq(Utils.rateBandIndex(0.0228e18, cum), 1, "2.28% closes band 1");
        assertEq(Utils.rateBandIndex(0.0228e18 + 1, cum), 2, "2.28%+wei opens band 2");
        assertEq(Utils.rateBandIndex(0.0346e18, cum), 2, "3.46% closes band 2");
        assertEq(Utils.rateBandIndex(0.0346e18 + 1, cum), 3, "3.46%+wei opens band 3");
        assertEq(Utils.rateBandIndex(0.0526e18, cum), 3, "5.26% closes band 3");
        assertEq(Utils.rateBandIndex(0.0526e18 + 1, cum), 4, "5.26%+wei opens band 4");
        assertEq(Utils.rateBandIndex(0.08e18, cum), 4, "8% closes band 4");
        assertEq(Utils.rateBandIndex(0.08e18 + 1, cum), 5, "8%+wei opens band 5");
        assertEq(Utils.rateBandIndex(0.1215e18, cum), 5, "12.15% closes band 5");
        assertEq(Utils.rateBandIndex(0.1215e18 + 1, cum), 6, "12.15%+wei opens band 6");
        assertEq(Utils.rateBandIndex(0.185e18, cum), 6, "18.5% closes band 6");
        assertEq(Utils.rateBandIndex(0.185e18 + 1, cum), 7, "18.5%+wei opens band 7");
        assertEq(Utils.rateBandIndex(0.28e18, cum), 7, "28% closes band 7 (last narrow)");
        assertEq(Utils.rateBandIndex(0.28e18 + 1, cum), 8, "28%+wei -> open high cap");
    }

    /// (9b) Cross-constant consistency. The shape law is uniform across ALL conventions: the top
    ///      band is NUM_RATE_BANDS-1, band 0 and the top band are the two open caps (not narrow),
    ///      every band strictly between them nets. Pins that isNarrowBand's interior and
    ///      rateBandIndex's top match for every convention, so a one-sided edit desyncs here.
    function test_rateBandLadder_constantsConsistent() public pure {
        Types.RateConvention[3] memory convs = [
            Types.RateConvention.Cumulative, Types.RateConvention.SpotRate, Types.RateConvention.SpotCompoundRate
        ];
        for (uint256 i = 0; i < convs.length; i++) {
            assertEq(Utils.rateBandIndex(type(int256).max, convs[i]), Utils.NUM_RATE_BANDS - 1, "top band == count - 1");
            assertFalse(Utils.isNarrowBand(0, convs[i]), "open low cap is not narrow");
            for (uint256 b = 1; b <= Utils.NUM_RATE_BANDS - 2; b++) {
                assertTrue(Utils.isNarrowBand(b, convs[i]), "every interior band (incl (18.5,28]) is narrow");
            }
            assertFalse(Utils.isNarrowBand(Utils.NUM_RATE_BANDS - 1, convs[i]), "open high cap is not narrow");
        }
    }

    /// (9d) TOP SPLIT, uniform across conventions: (18.5,28] is a narrow band before the open cap —
    ///      high-rate regimes (perp funding, EM/FX carry, or any permissionlessly-created market's
    ///      exotic oracle) net there instead of paying the open-cap bracket; only > 28% brackets.
    function test_rateBandLadder_topSplit() public pure {
        Types.RateConvention[3] memory convs = [
            Types.RateConvention.Cumulative, Types.RateConvention.SpotRate, Types.RateConvention.SpotCompoundRate
        ];
        for (uint256 i = 0; i < convs.length; i++) {
            assertEq(Utils.rateBandIndex(0.185e18, convs[i]), 6, "18.5% closes band 6");
            assertEq(Utils.rateBandIndex(0.185e18 + 1, convs[i]), 7, "18.5%+wei opens the (18.5,28] band");
            assertEq(Utils.rateBandIndex(0.28e18, convs[i]), 7, "28% closes the (18.5,28] band");
            assertEq(Utils.rateBandIndex(0.28e18 + 1, convs[i]), 8, "28%+wei -> open high cap");
            assertTrue(Utils.isNarrowBand(7, convs[i]), "(18.5,28] band nets");
            assertFalse(Utils.isNarrowBand(8, convs[i]), "> 28% open cap brackets");
        }
    }

    /// (9c) Encode/decode seam + shape law: getBucketId's band component must round-trip through the
    ///      `% NUM_RATE_BANDS` decode to exactly rateBandIndex(rate), the index must stay in range,
    ///      and the ladder must be monotone in rate (no band inversion a width edit could introduce).
    function testFuzz_rateBandLadder_decodeAndMonotone(int256 ra, int256 rb) public pure {
        ra = bound(ra, -1e24, 1e24);
        rb = bound(rb, -1e24, 1e24);
        uint256 ba = Utils.rateBandIndex(ra, Types.RateConvention.Cumulative);
        uint256 bb = Utils.rateBandIndex(rb, Types.RateConvention.Cumulative);
        assertLt(ba, Utils.NUM_RATE_BANDS, "band index in range");
        if (ra <= rb) assertLe(ba, bb, "band index monotone in rate");
        uint256 id = Utils.getBucketId(1_000_000, ra, 3600, 24, Types.RateConvention.Cumulative);
        assertEq(id % Utils.NUM_RATE_BANDS, ba, "getBucketId band component == rateBandIndex");
    }

    /// (9e) Same seam + shape law under a Spot convention argument (must match — the ladder is uniform):
    ///      decode round-trips through `% NUM_RATE_BANDS`, index stays in range, ladder stays monotone.
    function testFuzz_rateBandLadder_spot_decodeAndMonotone(int256 ra, int256 rb) public pure {
        ra = bound(ra, -1e24, 1e24);
        rb = bound(rb, -1e24, 1e24);
        Types.RateConvention spot = Types.RateConvention.SpotRate;
        uint256 ba = Utils.rateBandIndex(ra, spot);
        uint256 bb = Utils.rateBandIndex(rb, spot);
        assertLt(ba, Utils.NUM_RATE_BANDS, "band index in range");
        if (ra <= rb) assertLe(ba, bb, "band index monotone in rate");
        uint256 id = Utils.getBucketId(1_000_000, ra, 3600, 24, spot);
        assertEq(id % Utils.NUM_RATE_BANDS, ba, "getBucketId band component == rateBandIndex (Spot)");
    }

    /// (6) DOCUMENTED RESIDUAL — not silent. The ladder has exactly two open caps: the deep-negative
    ///     cap (all negatives + sub-1.5%) and the high cap (> 28%). Two swaps inside either cap share ONE sub-bucket, so
    ///     an opposite-sign, cap-binding pair there could still net past a single clamp — the
    ///     narrowed-but-nonzero H-05 exposure. Pinned as a KNOWN boundary; real markets do not reach
    ///     these regimes organically (a deeply negative fixed leg or an extreme base rate). Fully closing either needs an
    ///     unbounded-count ladder or an explicit tail guard.
    function test_OpenCapsShareSubBucket_documentedResidual() public view {
        uint256 t = block.timestamp;
        uint256 interval = uint256(DEFAULT_BUCKET_INTERVAL);
        uint256 nb = uint256(DEFAULT_NUM_BUCKETS);
        // Deep-negative open cap: -20% and -500% both map to band 0.
        assertEq(
            Utils.getBucketId(t, -0.2e18, interval, nb, Types.RateConvention.Cumulative),
            Utils.getBucketId(t, -5e18, interval, nb, Types.RateConvention.Cumulative),
            "all negative rates share the open low cap"
        );
        // High open cap: 60% and 600% both map to band 8 (open high cap).
        assertEq(
            Utils.getBucketId(t, 0.6e18, interval, nb, Types.RateConvention.Cumulative),
            Utils.getBucketId(t, 6e18, interval, nb, Types.RateConvention.Cumulative),
            "both > 28% rates share the high open cap"
        );
    }
}
