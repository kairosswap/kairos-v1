// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { Utils } from "../contracts/lib/Utils.sol";

/// @notice Twin-market staging for a fee-box extreme set by a small member. Two BUY_FIXED
///         Cumulative markets ("stale" and "clean") share one set of mock oracles and identical
///         funding. A DUST swap opens the target bucket in both; the clean twin exits it before the
///         cohort arrives (its bucket reopens on the cohort), the stale twin exits it after the
///         cohort is in (or keeps it, `dustStays`). SMALL and LARGE then enter both twins at the
///         same instants and premiums, the reference rate drops 6.5% → 3% so buyer caps bind, and
///         the twins are priced ~86 days in. Any burn-price gap is the dust member's footprint on
///         the stale twin's value boxes.
abstract contract FeeGhostStage is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;

    uint32 internal constant TERM = 90 days;
    uint32 internal constant BI = 15 days; // TERM / MAX_ACTIVE_WINDOWS
    uint32 internal constant NB = 8;
    uint64 internal constant LEV = 1.75e18;
    uint256 internal constant FUND_EACH = 10_000_000e6;
    uint256 internal constant DUST = 1_000e6;
    uint256 internal constant SMALL = 30_000_000e6;
    uint256 internal constant LARGE = 300_000_000e6;
    int256 internal constant BASE = 0.065e18;
    int256 internal constant REF_LATER = 0.03e18;
    uint256 internal constant START = 1_900_022_400; // one day into a 15-day window
    uint256 internal constant HOLD_DAYS = 78; // LARGE is 78d old, SMALL 86d: both live

    struct Run {
        bytes32 staleId;
        bytes32 cleanId;
        bytes32 dustS;
        bytes32 smallS;
        bytes32 largeS;
        uint256 bucketId;
    }

    struct Out {
        uint256 burnS;
        uint256 burnC;
        uint256 minFeeS;
        uint256 minFeeC;
        uint256 maxFeeS;
        uint256 maxFeeC;
        uint256 smallFee;
        uint256 largeFee;
        bool bindsS;
        bool bindsC;
    }

    function _market() internal returns (bytes32 id) {
        (id, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            LEV, TERM, 0.01e18, 0.85e18, 0.20e18, true, DEFAULT_EARLY_EXIT_FEE, 0.02e18, NB, BI,
            address(rpO), address(rpO), false, 5e6, Types.RateConvention.Cumulative, 0, false,
            address(0), 0, type(uint256).max
        );
    }

    function _setRef(int256 rate) internal {
        (uint256 cur, ) = refO.getCumulativeIndex();
        refO.setCumulativeIndex(cur); // re-anchor so the new rate projects forward only
        refO.setValue(rate);
    }

    /// @dev Clock anchor in storage: via_ir folds repeated `block.timestamp` reads within a frame,
    ///      so `warp(block.timestamp + 1 days)` in a loop would land on the same instant.
    uint256 internal clock;

    function _tickDays(Run memory r, uint256 d) internal {
        for (uint256 i = 0; i < d; i++) {
            clock += 1 days;
            vm.warp(clock);
            swapCore.updateMarketRateIndex(r.staleId);
            swapCore.updateMarketRateIndex(r.cleanId);
        }
    }

    function _exit(bytes32 id, address who) internal {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: id, minExitAmount: 0 });
        vm.prank(who);
        swapCore.exitSwapEarly(reqs, who);
    }

    function _fee(bytes32 id) internal view returns (uint256) {
        (, , , , , , , , , , , uint256 u, uint256 rp, ) = swapCore.swapPositions(id);
        return u + rp;
    }

    function _bucketOf(bytes32 id) internal view returns (uint256) {
        (, , , , , , int256 b, , uint256 t, , , , , ) = swapCore.swapPositions(id);
        return Utils.getBucketId(t, b, BI, NB, Types.RateConvention.Cumulative);
    }

    /// @dev Stages both twins up to (and including) the reference-rate drop; returns before the
    ///      hold period so callers can scan it.
    function _stage(int256 smallPrem, int256 largePrem, bool dustStays) internal returns (Run memory r) {
        clock = START;
        vm.warp(START);
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        baseO.setCompoundedQuote(true);
        baseO.setValue(BASE);
        floatBaseO.setValue(BASE);
        refO.setValue(BASE);
        rpO.setValue(0);

        r.staleId = _market();
        r.cleanId = _market();
        _supplyCollateral(lp1, r.staleId, FUND_EACH);
        _supplyCollateral(lp2, r.staleId, FUND_EACH);
        _supplyCollateral(lp1, r.cleanId, FUND_EACH);
        _supplyCollateral(lp2, r.cleanId, FUND_EACH);
        _tickDays(r, 1); // season the utilization EMA so the dust pays the calm fee

        r.dustS = _buySwap(buyer1, r.staleId, DUST);
        bytes32 dustC = _buySwap(buyer1, r.cleanId, DUST);
        r.bucketId = _bucketOf(r.dustS);

        _tickDays(r, 1);
        _exit(dustC, buyer1); // clean bucket empties before the cohort
        _tickDays(r, 1);
        rpO.setValue(smallPrem);
        _tickDays(r, 1);
        r.smallS = _buySwap(buyer2, r.staleId, SMALL);
        bytes32 smallC = _buySwap(buyer2, r.cleanId, SMALL);

        // Eight daily premium steps from the SMALL premium to the LARGE premium.
        for (uint256 j = 1; j <= 8; j++) {
            _tickDays(r, 1);
            rpO.setValue(smallPrem + (largePrem - smallPrem) * int256(j) / 8);
        }
        r.largeS = _buySwap(buyer3, r.staleId, LARGE);
        bytes32 largeC = _buySwap(buyer3, r.cleanId, LARGE);
        if (!dustStays) _exit(r.dustS, buyer1);

        // Positive controls: one bucket, the intended membership, identical survivor books.
        assertEq(_bucketOf(r.smallS), r.bucketId, "small co-bucketed");
        assertEq(_bucketOf(r.largeS), r.bucketId, "large co-bucketed");
        assertEq(_bucketOf(smallC), r.bucketId, "clean small co-bucketed");
        assertEq(_bucketOf(largeC), r.bucketId, "clean large co-bucketed");
        Types.Bucket memory s = _bucketAt(r.staleId, r.bucketId);
        Types.Bucket memory c = _bucketAt(r.cleanId, r.bucketId);
        assertEq(s.memberCount, dustStays ? 3 : 2, "stale membership");
        assertEq(c.memberCount, 2, "clean membership");
        assertEq(s.lpNotional, c.lpNotional + (dustStays ? DUST : 0), "same survivor notional");

        _setRef(REF_LATER);
    }

    function _measure(Run memory r) internal returns (Out memory o) {
        swapCore.updateMarketRateIndex(r.staleId);
        swapCore.updateMarketRateIndex(r.cleanId);
        vm.roll(block.number + 1);
        (, o.burnS) = swapCore.getPoolMintAndBurnPrice(r.staleId);
        (, o.burnC) = swapCore.getPoolMintAndBurnPrice(r.cleanId);
        Types.Bucket memory s = _bucketAt(r.staleId, r.bucketId);
        Types.Bucket memory c = _bucketAt(r.cleanId, r.bucketId);
        o.minFeeS = s.minFeeSum;
        o.minFeeC = c.minFeeSum;
        o.maxFeeS = s.maxFeeSum;
        o.maxFeeC = c.maxFeeSum;
        o.smallFee = _fee(r.smallS);
        o.largeFee = _fee(r.largeS);
        o.bindsS = swapCore.anyBucketCapBinds(r.staleId);
        o.bindsC = swapCore.anyBucketCapBinds(r.cleanId);
    }

    /// @dev LP1's full exit from each twin (the realized cost of any burn-price gap).
    function _lp1Exits(Run memory r) internal returns (uint256 outS, uint256 outC) {
        vm.prank(lp1);
        outS = swapCore.withdrawCollateral(r.staleId, type(uint256).max, lp1, lp1, 0, 0);
        vm.prank(lp1);
        outC = swapCore.withdrawCollateral(r.cleanId, type(uint256).max, lp1, lp1, 0, 0);
    }

    function _gapBps(uint256 burnS, uint256 burnC) internal pure returns (uint256) {
        return burnS >= burnC ? 0 : ((burnC - burnS) * 10_000) / burnC;
    }
}

/// @notice Regression: once a small member departs, a two-survivor bucket of unequal notionals
///         must certify its fee box to the survivors' true range on the small member's side, so
///         the stale twin burns like the clean twin. The single-root half-width is exact there
///         (for two points the weighted Samuelson bound is attained by the lighter member).
contract BucketFeeGhostBurn is FeeGhostStage {
    function test_departedDust_twoSurvivors_burnMatchesCleanTwin() public {
        Run memory r = _stage(0.01e18, 0.05e18, false);
        _tickDays(r, HOLD_DAYS);
        Out memory o = _measure(r);

        assertTrue(o.bindsS && o.bindsC, "buyer caps must bind (mechanism engaged)");
        assertLt(o.smallFee, o.largeFee, "SMALL holds the low fee corner");
        // The twins' fees differ by the dust's utilization footprint (~5e9 WAD).
        assertApproxEqAbs(o.minFeeC, o.smallFee, 1e10, "clean fee floor is the twin's live minimum");
        // Certified floor may sit below the live minimum only by rounding dust.
        assertLe(o.minFeeS, o.smallFee, "certified floor contains the survivor");
        assertApproxEqAbs(o.minFeeS, o.smallFee, 1e9, "certified floor recovers the live minimum");
        assertApproxEqRel(o.burnS, o.burnC, 1e12, "stale twin burns like the clean twin");

        (uint256 outS, uint256 outC) = _lp1Exits(r);
        assertApproxEqRel(outS, outC, 1e12, "LP1 exit matches the clean twin");
    }

    /// The heavy member owns the low fee corner: two survivors' moments cannot tell which side the
    /// light member sits on, so the certified floor stays loose. The box must still contain both
    /// survivors, and the stale twin must never price above the clean twin (up to the twins'
    /// 1 ppm economic noise: the dust's utilization footprint and early-exit fee).
    function test_departedDust_heavyOwnsLowCorner_staysConservative() public {
        Run memory r = _stage(0.05e18, 0.01e18, false);
        _tickDays(r, HOLD_DAYS);
        Out memory o = _measure(r);

        assertTrue(o.bindsS && o.bindsC, "buyer caps must bind (mechanism engaged)");
        assertGt(o.smallFee, o.largeFee, "LARGE holds the low fee corner");
        assertLe(o.minFeeS, o.largeFee, "certified floor contains the heavy survivor");
        assertGe(o.maxFeeS, o.smallFee, "certified ceiling contains the light survivor");
        assertLe(o.burnS, o.burnC + o.burnC / 1e6, "stale twin never burns above the clean twin");

        (uint256 outS, uint256 outC) = _lp1Exits(r);
        assertLe(outS, outC + outC / 1e6, "LP1 never exits above the clean twin");
    }
}

/// @notice PROBE (CI-excluded): burn-price gap between the twins across the orderings the
///         single-root fix does and does not reach. Logs, per scenario, the fee boxes, the gap at
///         the measurement day, LP1's realized exit on each twin, and a daily scan of when the gap
///         opens versus when each survivor first becomes liquidatable (a keeper's window).
///           original : SMALL 1% / LARGE 5%, dust exits  — the small member owns the low corner
///           flipped  : SMALL 5% / LARGE 1%, dust exits  — the heavy member owns the low corner
///           liveDust : SMALL 1% / LARGE 5%, dust stays  — no departure at all
contract DbgBucketFeeGhostBurn is FeeGhostStage {
    function test_dbg_original() public {
        _report("original", 0.01e18, 0.05e18, false);
    }

    function test_dbg_flipped() public {
        _report("flipped", 0.05e18, 0.01e18, false);
    }

    function test_dbg_liveDust() public {
        _report("liveDust", 0.01e18, 0.05e18, true);
    }

    function test_dbg_liveDustFlipped() public {
        _report("liveDustFlipped", 0.05e18, 0.01e18, true);
    }

    function _liquidatable(bytes32 id) internal returns (bool ok) {
        uint256 snap = vm.snapshotState();
        vm.prank(liquidator);
        try swapCore.liquidateSwap(id) {
            ok = true;
        } catch { }
        vm.revertToState(snap);
    }

    function _report(string memory label, int256 smallPrem, int256 largePrem, bool dustStays) internal {
        Run memory r = _stage(smallPrem, largePrem, dustStays);
        uint256 gapOpen;
        uint256 smallLiq;
        uint256 largeLiq;
        for (uint256 d = 1; d <= HOLD_DAYS; d++) {
            _tickDays(r, 1);
            if (gapOpen == 0) {
                (, uint256 bS) = swapCore.getPoolMintAndBurnPrice(r.staleId);
                (, uint256 bC) = swapCore.getPoolMintAndBurnPrice(r.cleanId);
                if (_gapBps(bS, bC) > 0) gapOpen = d;
            }
            if (smallLiq == 0 && _liquidatable(r.smallS)) smallLiq = d;
            if (largeLiq == 0 && _liquidatable(r.largeS)) largeLiq = d;
        }
        Out memory o = _measure(r);
        (uint256 outS, uint256 outC) = _lp1Exits(r);

        emit log_named_string("== scenario", label);
        emit log_named_decimal_uint("small fee %", o.smallFee * 100, 18);
        emit log_named_decimal_uint("large fee %", o.largeFee * 100, 18);
        emit log_named_decimal_uint("stale minFee %", o.minFeeS * 100, 18);
        emit log_named_decimal_uint("clean minFee %", o.minFeeC * 100, 18);
        emit log_named_decimal_uint("stale maxFee %", o.maxFeeS * 100, 18);
        emit log_named_decimal_uint("clean maxFee %", o.maxFeeC * 100, 18);
        emit log_named_uint("binds stale", o.bindsS ? 1 : 0);
        emit log_named_uint("binds clean", o.bindsC ? 1 : 0);
        emit log_named_decimal_uint("burn stale", o.burnS, 18);
        emit log_named_decimal_uint("burn clean", o.burnC, 18);
        emit log_named_uint("burn gap bps (day 78)", _gapBps(o.burnS, o.burnC));
        emit log_named_decimal_uint("LP1 exit stale", outS, 6);
        emit log_named_decimal_uint("LP1 exit clean", outC, 6);
        emit log_named_decimal_uint("LP1 shortfall", outC > outS ? outC - outS : 0, 6);
        emit log_named_uint("gap opens (hold day, 0 = never)", gapOpen);
        emit log_named_uint("SMALL liquidatable from (hold day)", smallLiq);
        emit log_named_uint("LARGE liquidatable from (hold day)", largeLiq);
    }
}
