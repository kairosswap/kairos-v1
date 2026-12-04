// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @notice Reconciles the CAND-003 cap-after-netting POC against CURRENT code (9-band geometric sub-bucketing +
///         danger gate). The POC put two swaps whose fixed rates straddle the floating rate (LP loses ~367
///         on one, gains ~367 on the other) into ONE bucket: the netted mark cancels to ~par (-31 atoms),
///         but the losing leg's raw -367 loss is not realizable — capped at its 122 pool backing — so the
///         TRUE per-swap-capped value is +244. Netting-then-capping-ONCE hid a collateral-scale claim.
///
///         Claim under test: on current code rate-BANDING puts those two swaps in DIFFERENT sub-buckets
///         (baseRates 15% and 45% land in bands 6 and 7), so each is a single-member bucket that caps
///         INDEPENDENTLY. The netted mid then equals the true capped sum — the CAND-003 divergence is closed
///         by construction, without relying on the danger gate at all. We show both: the separated (current)
///         value is the correct +244-scale claim, while forcing the two into one combined bucket reproduces
///         the POC's ~par mark.
contract Cand003BandingReconcile is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 365 days;
    uint256 internal constant SETUP = 1_900_000_000;

    uint256 internal constant POOL = 1_000e6;
    uint256 internal constant NOTIONAL = 2_449_489_742; // POC notional
    uint64 internal constant LEVERAGE = 2e18;
    uint256 internal constant LIQ_INC = 0.05e18;
    uint32 internal constant TERM = uint32(YEAR);
    uint32 internal constant NB = 25;
    uint32 internal constant BI = uint32((YEAR + 5) / 6); // >= term/MAX_ACTIVE_WINDOWS (E729 DoS floor)

    MockOracle internal refO;
    MockOracle internal fixedO;
    MockOracle internal floatO;
    bytes32 internal mkt;
    bytes32 internal swapA;
    bytes32 internal swapB;

    address internal incumbent = makeAddr("incumbent");
    address internal buyerA = makeAddr("buyerA");
    address internal buyerB = makeAddr("buyerB");

    function _fund(address a, uint256 amt) internal {
        token.mint(a, amt);
        vm.prank(a);
        token.approve(address(swapCore), type(uint256).max);
    }

    function setUp() public override {
        super.setUp();
        vm.warp(SETUP);
        refO = new MockOracle();
        fixedO = new MockOracle();
        floatO = new MockOracle();
        refO.setValue(0);
        refO.setCumulativeIndex(RAY);
        fixedO.setValue(0.15e18);
        fixedO.setCompoundedQuote(true);
        floatO.setValue(0.15e18);

        // No util fee (slope=0, maxKinkFee=0) so the stored all-in fixed rate == the base rate we set per
        // buy. That lets us place the two legs at the POC's far-apart fixed rates (15% and 45%) directly and
        // watch where CURRENT banding files them.
        (mkt,) = swapCore.createMarket(
            address(refO), address(fixedO), address(floatO), address(token),
            LEVERAGE, TERM, 0, 0, 0, true, 0, LIQ_INC, NB, BI,
            address(0), address(0), false, 1,
            Types.RateConvention.Cumulative, 0, false, address(0), type(uint256).max, type(uint256).max
        );

        _fund(incumbent, POOL);
        vm.prank(incumbent);
        swapCore.supplyCollateral(mkt, POOL, incumbent, 0);
        _fund(buyerA, 100_000e6);
        _fund(buyerB, 100_000e6);

        // Leg A at 15% fixed; leg B at 45% fixed — same entry time/index, differ only in fixed rate.
        fixedO.setValue(0.15e18); floatO.setValue(0.15e18);
        vm.prank(buyerA);
        swapA = swapCore.buySwap(mkt, NOTIONAL, buyerA, type(int256).max, 0, type(uint256).max);
        fixedO.setValue(0.45e18); floatO.setValue(0.45e18);
        vm.prank(buyerB);
        swapB = swapCore.buySwap(mkt, NOTIONAL, buyerB, type(int256).max, 0, type(uint256).max);
    }

    struct S {
        uint256 collateral;
        uint256 notional;
        int256 baseRate;
        int256 swapRate;
        uint256 entryTs;
        uint256 entryIdx;
        uint256 backing;
        uint256 utilFee;
        uint256 riskPrem;
    }

    function _load(bytes32 id) internal view returns (S memory s) {
        (,,,, s.collateral, s.notional, s.baseRate, s.swapRate, s.entryTs, s.entryIdx, s.backing, s.utilFee, s.riskPrem,) =
            swapCore.swapPositions(id);
    }

    /// Field-wise sum of two real single-member buckets into one combined bucket (the ONLY thing that
    /// differs from current code — co-locating the two legs). Second moments + collateral summed; the netted
    /// mark ignores the value boxes.
    function _combine(Types.Bucket memory x, Types.Bucket memory y) internal pure returns (Types.Bucket memory c) {
        c.lpNotional = x.lpNotional + y.lpNotional;
        c.weightedLpRate = x.weightedLpRate + y.weightedLpRate;
        c.weightedEntryTime = x.weightedEntryTime + y.weightedEntryTime;
        c.weightedInverseIndex = x.weightedInverseIndex + y.weightedInverseIndex;
        c.weightedUtilFee = x.weightedUtilFee + y.weightedUtilFee;
        c.weightedRiskPremium = x.weightedRiskPremium + y.weightedRiskPremium;
        c.weightedFeeTime = x.weightedFeeTime + y.weightedFeeTime;
        c.weightedRateSq = x.weightedRateSq + y.weightedRateSq;
        c.weightedRateTime = x.weightedRateTime + y.weightedRateTime;
        c.weightedTimeSq = x.weightedTimeSq + y.weightedTimeSq;
        c.totalBuyerCollateral = x.totalBuyerCollateral + y.totalBuyerCollateral;
        c.totalPoolBacking = x.totalPoolBacking + y.totalPoolBacking;
        c.memberCount = x.memberCount + y.memberCount;
    }

    function _netMark(Types.Bucket memory b, uint256 idx, uint256 nowT) internal view returns (int256) {
        return SwapFormulas.calculateBucketUnrealizedPnL(
            b, TERM, Types.RateType.BUY_FIXED, 0, idx, 0, Types.RateConvention.Cumulative, false, false, nowT
        );
    }

    function test_bandingSeparatesLegs_andClosesTheDivergence() public {
        S memory a = _load(swapA);
        S memory b = _load(swapB);

        uint256 idA = Utils.getBucketId(a.entryTs, a.baseRate, BI, NB, Types.RateConvention.Cumulative);
        uint256 idB = Utils.getBucketId(b.entryTs, b.baseRate, BI, NB, Types.RateConvention.Cumulative);
        console.log("baseRate A (1e16=1pp):", uint256(a.baseRate) / 1e16, " bucketId:", idA);
        console.log("baseRate B (1e16=1pp):", uint256(b.baseRate) / 1e16, " bucketId:", idB);
        console.log("  band A:", idA % Utils.NUM_RATE_BANDS, " band B:", idB % Utils.NUM_RATE_BANDS);

        // CLAIM (a): banding puts the two legs in different sub-buckets.
        assertTrue(idA != idB, "CAND-003 legs must land in DIFFERENT sub-buckets under current banding");
        assertEq(a.entryTs, b.entryTs, "same entry time (only rate band differs)");

        // Value 1s before maturity with floating grown to the combined average fixed rate => the two legs
        // straddle par and the loser's raw loss exceeds its backing (cap binds), exactly as CAND-003.
        Types.Bucket memory bA = _bucketAt(mkt, idA);
        Types.Bucket memory bB = _bucketAt(mkt, idB);
        Types.Bucket memory combined = _combine(bA, bB);
        int256 avgRate = combined.weightedLpRate / int256(combined.lpNotional);
        uint256 valIdx = RAY + uint256(avgRate) * 1e9;

        vm.warp(SETUP + TERM - 1);
        fixedO.setValue(0);
        refO.setCumulativeIndex(valIdx);
        swapCore.updateMarketRateIndex(mkt);
        uint256 nowT = block.timestamp;

        // Current code: each leg is its own single-member bucket, capped INDEPENDENTLY.
        int256 separated = _netMark(bA, valIdx, nowT) + _netMark(bB, valIdx, nowT);
        // POC code path: both legs folded into one bucket, netted then capped ONCE.
        int256 combinedMark = _netMark(combined, valIdx, nowT);

        console.log("== reconciliation (1s before maturity, floating = avg fixed) ==");
        emit log_named_int("  separated (current, per-bucket capped)", separated);
        emit log_named_int("  combined  (POC, netted-then-capped-once)", combinedMark);

        // CLAIM (b): current (separated) valuation recovers the true collateral-scale claim; the combined
        // (POC) mark hides it at ~par. The gap is the whole CAND-003 finding — and banding is what removes it.
        assertGt(separated, int256(100e6), "current banded valuation recovers the +244-scale LP claim");
        assertLt(_abs(combinedMark), 1e6, "combined single-bucket mark cancels to ~par (the POC's -31)");
        assertGt(_abs(separated - combinedMark), 100e6, "banding closes a collateral-scale divergence");

        // And the informational mid the POC flagged (getPoolSharePrice) now consumes the SEPARATED value,
        // because the pool holds two distinct single-member buckets. So even the non-transactable mid is sound.
        uint256 sharePrice = swapCore.getPoolSharePrice(mkt);
        // price = (poolCollateral + separated)/shares ; poolCollateral==POOL, shares==POOL (1:1 seed).
        assertGt(sharePrice, WAD, "getPoolSharePrice reflects the positive LP claim, not ~par");
        emit log_named_uint("  getPoolSharePrice (WAD)", sharePrice);
    }

    function _abs(int256 v) internal pure returns (uint256) {
        return v >= 0 ? uint256(v) : uint256(-v);
    }

    /// The LP-facing MINT and BURN prices in the exact CAND-003 valuation instant, through the pool's real
    /// transactable surfaces (getPoolSharePrice = informational netted-fair mid; getPoolBurnPrice = the
    /// conservative LOWER-bound an LP actually redeems at). Banding files the two straddling legs into
    /// SEPARATE single-member sub-buckets, so each bucket's value box has min==max on every dimension and
    /// its bracket collapses to the exact per-swap-capped mark — the mint upper and burn lower coincide, so
    /// the LP round-trip tax is ~0 while BOTH prices reflect the TRUE +183 collateral claim (not the POC's
    /// ~par mark that concealed it). This is the ideal outcome: theft closed AND no conservatism tax.
    function test_mintBurnPrice_andTax_inCand003Scenario() public {
        S memory a = _load(swapA);
        S memory b = _load(swapB);
        Types.Bucket memory bA = _bucketAt(mkt, Utils.getBucketId(a.entryTs, a.baseRate, BI, NB, Types.RateConvention.Cumulative));
        Types.Bucket memory bB = _bucketAt(mkt, Utils.getBucketId(b.entryTs, b.baseRate, BI, NB, Types.RateConvention.Cumulative));
        Types.Bucket memory combined = _combine(bA, bB);
        int256 avgRate = combined.weightedLpRate / int256(combined.lpNotional);
        uint256 valIdx = RAY + uint256(avgRate) * 1e9; // floating grown to the avg fixed => straddle + cap

        vm.warp(SETUP + TERM - 1);
        fixedO.setValue(0);
        refO.setCumulativeIndex(valIdx);
        swapCore.updateMarketRateIndex(mkt);

        uint256 mintPrice = swapCore.getPoolSharePrice(mkt); // informational netted-fair mid
        uint256 burnPrice = swapCore.getPoolBurnPrice(mkt); // conservative lower-bound (what LP redeems at)
        uint256 taxBps = mintPrice > burnPrice ? (mintPrice - burnPrice) * 10_000 / mintPrice : 0;
        emit log_named_uint("  MINT price  (getPoolSharePrice, WAD)", mintPrice);
        emit log_named_uint("  BURN price  (getPoolBurnPrice,  WAD)", burnPrice);
        emit log_named_uint("  LP round-trip tax (bps)", taxBps);

        // Both prices reflect the true positive LP claim (>1.0 WAD), NOT the POC's ~par concealment.
        assertGt(mintPrice, WAD, "mint price reflects the true +183 claim, not ~par");
        assertGt(burnPrice, WAD, "burn price ALSO reflects the true claim (banded single-member exact mark)");
        // Separate single-member buckets collapse to the exact mark => negligible round-trip tax.
        assertLt(taxBps, 5, "CAND-003 legs banded apart => single-member exact => ~0 LP tax");
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Does the cap-after-netting error grow with band width? Sweep the rate spread of a straddling pair
    //  that shares ONE bucket, with REALISTIC per-leg backing (= notional·rate/leverage, the locked
    //  collateral), and measure the hidden value (separated-capped sum − netted-once mark). The cap only
    //  bites once a leg's straddle loss EXCEEDS its backing — which needs a large spread — and a large
    //  spread is exactly what banding files into separate buckets (last column). So the in-one-bucket error
    //  and co-location are in tension: the error is ~0 across the widths a single band actually admits.
    // ─────────────────────────────────────────────────────────────────────────

    /// Synthetic single-member bucket with realistic caps; rate is the all-in fixed (swapRate == baseRate).
    function _leg(uint256 N, int256 rate, uint256 backing, uint256 buyerColl) internal pure returns (Types.Bucket memory b) {
        b.lpNotional = N;
        b.weightedLpRate = rate * int256(N);
        b.weightedEntryTime = SETUP * N;
        b.weightedInverseIndex = N; // entryIndex == RAY
        b.weightedRateSq = uint256(rate * rate) / WAD * N;
        b.weightedRateTime = rate * int256(SETUP * N);
        b.weightedTimeSq = N * SETUP * SETUP;
        b.totalBuyerCollateral = buyerColl;
        b.totalPoolBacking = backing;
        b.memberCount = 1;
    }

    function test_capAfterNettingError_vsSpread() public {
        uint256 N = NOTIONAL;
        int256 center = 0.10e18; // narrow-band rate; keeps every swept leg positive (2%..18%)
        uint256 L = 2; // realistic leverage
        // Value ~full-term with floating grown to `center` so the pair straddles (low leg loses, high gains).
        uint256 nowT = SETUP + TERM - 1;
        uint256 valIdx = RAY + uint256(center) * 1e9;
        uint256[6] memory spreads = [uint256(0.01e18), 0.02e18, 0.04e18, 0.08e18, 0.12e18, 0.16e18];
        emit log_string("== cap-after-netting error vs rate spread (center 10%, 2x lev, realistic backing) ==");
        uint256 errAt4pp;
        uint256 errAt16pp;
        for (uint256 i = 0; i < spreads.length; i++) {
            int256 W = int256(spreads[i]);
            int256 rLo = center - W / 2;
            int256 rHi = center + W / 2;
            // Backing = locked collateral = notional·rate/leverage; buyer collateral generous (only the
            // pool-side loser cap is the one that can bind here).
            uint256 backLo = Math.mulDiv(N, uint256(rLo), L * WAD);
            uint256 backHi = Math.mulDiv(N, uint256(rHi), L * WAD);
            Types.Bucket memory legLo = _leg(N, rLo, backLo, N);
            Types.Bucket memory legHi = _leg(N, rHi, backHi, N);
            Types.Bucket memory combined = _combine(legLo, legHi);

            int256 separated = _netMark(legLo, valIdx, nowT) + _netMark(legHi, valIdx, nowT);
            int256 combinedMark = _netMark(combined, valIdx, nowT);
            uint256 err = _abs(separated - combinedMark);

            // Would current banding co-locate them?
            uint256 bLo = Utils.rateBandIndex(rLo, Types.RateConvention.Cumulative);
            uint256 bHi = Utils.rateBandIndex(rHi, Types.RateConvention.Cumulative);

            emit log_named_uint("spread (1e15=0.1pp)", uint256(W) / 1e15);
            emit log_named_uint("   cap-after-netting error (atoms)", err);
            emit log_named_uint("   error (bps of notional)", err * 10_000 / N);
            emit log_named_uint("   co-located under current bands? (1=yes)", bLo == bHi ? 1 : 0);
            if (i == 2) errAt4pp = err; // 4pp
            if (i == 5) errAt16pp = err; // 16pp
        }
        // FINDING: at realistic leverage the loser's straddle loss stays below its backing for any spread a
        // 1-4pp band admits, so NO cap binds and the cap-after-netting error is dust (<= a few atoms). It only
        // turns collateral-scale once the spread is wide enough to bind a cap (~8pp here) — and that spread is
        // cross-band, so banding files the two legs into separate buckets before the error can form.
        assertLt(errAt4pp, 1000, "cap-after-netting error is dust at <=4pp band width (no cap binds)");
        assertGt(errAt16pp, 1e6, "cap-after-netting error is collateral-scale only at cross-band spreads");
    }
}
