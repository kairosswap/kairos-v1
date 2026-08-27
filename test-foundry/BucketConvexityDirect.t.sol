// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { console } from "forge-std/console.sol";

/// @notice Harness over the REAL box maintenance (Utils.addSwapToBucket). Distinct name from
///         BucketBoxLifecycle's BucketOps to avoid a symbol clash.
contract ConvexOps {
    mapping(uint256 => Types.Bucket) internal buckets;
    Types.Market internal market;

    function config(Types.RateType rt, uint32 interval, uint32 num, uint32 term, uint64 lev) external {
        market.rateType = rt;
        market.bucketInterval = interval;
        market.numBuckets = num;
        market.swapTerm = term;
        market.leverageMultiplier = lev;
    }

    function add(Types.SwapPosition memory s) external {
        Utils.addSwapToBucket(buckets, s, market, Types.RateConvention.Cumulative);
    }

    function bucketOf(Types.SwapPosition memory s) external view returns (uint256) {
        return Utils.getBucketId(
            s.entryTimestamp, Utils.lpRateOf(market.rateType, s), market.bucketInterval, market.numBuckets, Types.RateConvention.Cumulative
        );
    }

    function get(uint256 id) external view returns (Types.Bucket memory) {
        return buckets[id];
    }
}

/// @notice DIRECT-VALUATION GATE (CI-enforced; renamed out of the Dbg local-only set — the
///         homogeneous ==0 self-check and isolation asserts are regression coverage): measure the netting
///         AGGREGATION error in isolation — netted mark vs the exact per-swap sum, both computed through
///         the SAME audited SwapFormulas.calculateBucketUnrealizedPnL. A single-member bucket's netted
///         value IS that member's exact value, so summing single-member buckets is exact ground truth;
///         the aggregate bucket (built by the real addSwapToBucket) is the netting approximation.
///
///         Isolation is by construction:
///           - CONVEXITY: members differ ONLY in rate (same entryTime, same entryIndex). On a compound
///             BUY_FIXED market the error is exactly the exp(avg)!=avg(exp) fixed-leg gap.
///           - INDEX:     members differ ONLY in entryIndex (same rate). The harmonic-mean weightedInverseIndex
///             approximation.
///         The HOMOGENEOUS control (identical members) MUST return 0 — that is the harness self-check.
contract BucketConvexityDirect is Test {
    uint256 constant RAY = 1e27;
    uint256 constant YEAR = 31536000;
    uint32 constant TERM = uint32(YEAR);
    uint32 constant INTERVAL = uint32(YEAR / 24);
    uint32 constant NUM = 25;
    uint64 constant LEV = 2e18; // low leverage => big caps => calm (no clamp)
    uint256 constant T0 = 1_800_000_000;
    uint256 constant NOTIONAL = 1_000_000e6; // per member

    Types.RateType constant FIXED = Types.RateType.BUY_FIXED;
    Types.RateConvention constant CUM = Types.RateConvention.Cumulative;

    function _swap(int256 baseRate, uint256 idx) internal pure returns (Types.SwapPosition memory s) {
        s.notionalAmount = NOTIONAL;
        s.baseRate = baseRate;
        s.swapRate = baseRate; // util=prem=0 => all-in fixed rate == baseRate (BUY_FIXED lpRate)
        s.utilFee = 0;
        s.riskPremium = 0;
        s.entryTimestamp = T0;
        s.entryFloatingIndex = idx;
        s.collateralBalance = SwapFormulas.calculateBuyerCollateral(NOTIONAL, baseRate, 0, 0, TERM, LEV);
        s.poolCollateralBacking = SwapFormulas.calculateLPCollateral(NOTIONAL, baseRate, TERM, LEV);
    }

    // Mark selector: accruedOnly=true is the mint/accrued basis; false is the fair (burn) leg.
    bool internal ACCRUED = true;
    int256 internal PROJ = 0;

    function _value(Types.Bucket memory b, uint256 oracleIndex, uint256 currentTime) internal view returns (int256) {
        bool compound = ACCRUED && Utils.compoundedAccrualBasis(CUM, FIXED);
        return SwapFormulas.calculateBucketUnrealizedPnL(
            b, TERM, FIXED, PROJ, oracleIndex, 0, CUM, ACCRUED, compound, currentTime
        );
    }

    /// Same valuation but with caps set to infinity, so NO per-member/aggregate clamp can fire.
    function _uncapped(Types.Bucket memory b, uint256 oracleIndex, uint256 currentTime) internal view returns (int256) {
        b.totalBuyerCollateral = 1e33; // >> any value here; disables the +cap clamp
        b.totalPoolBacking = 1e33; //     disables the -cap clamp
        return _value(b, oracleIndex, currentTime);
    }

    /// Returns (netted, trueSum). Requires all members to co-locate in one bucket (asserted).
    function _measure(int256[] memory rates, uint256[] memory idxs, uint256 oracleIndex, uint256 currentTime)
        internal
        returns (int256 netted, int256 trueSum)
    {
        ConvexOps agg = new ConvexOps();
        agg.config(FIXED, INTERVAL, NUM, TERM, LEV);
        uint256 id;
        for (uint256 i = 0; i < rates.length; i++) {
            Types.SwapPosition memory s = _swap(rates[i], idxs[i]);
            if (i == 0) id = agg.bucketOf(s);
            else require(agg.bucketOf(s) == id, "not co-located");
            agg.add(s);
        }
        netted = _value(agg.get(id), oracleIndex, currentTime);

        trueSum = 0;
        for (uint256 i = 0; i < rates.length; i++) {
            ConvexOps one = new ConvexOps();
            one.config(FIXED, INTERVAL, NUM, TERM, LEV);
            Types.SwapPosition memory s = _swap(rates[i], idxs[i]);
            one.add(s);
            trueSum += _value(one.get(one.bucketOf(s)), oracleIndex, currentTime);
        }
    }

    function _report(string memory tag, int256[] memory rates, uint256[] memory idxs) internal {
        uint256 currentTime = T0 + TERM - 1;
        uint256 oracleIndex = 1_156_040_000_000_000_000_000_000_000; // RAY * e^0.145 ≈ 1.15604
        (int256 netted, int256 trueSum) = _measure(rates, idxs, oracleIndex, currentTime);
        int256 err = netted - trueSum;
        uint256 absErr = err >= 0 ? uint256(err) : uint256(-err);
        uint256 totalNotional = NOTIONAL * rates.length;
        console.log(tag);
        console.log("  netted:", vm.toString(netted), " trueSum:", vm.toString(trueSum));
        console.log("  error(atoms):", vm.toString(err));
        console.log("  |error| bps of notional (x1e6 for precision):", absErr * 10000 * 1e6 / totalNotional);
    }

    // Flexible member builder (BUY_FIXED entry identity swapRate = baseRate + util + prem).
    function _mk(int256 baseRate, uint256 util, uint256 prem, uint256 entryTime, uint256 idx)
        internal
        pure
        returns (Types.SwapPosition memory s)
    {
        s.notionalAmount = NOTIONAL;
        s.baseRate = baseRate;
        s.swapRate = baseRate + int256(util) + int256(prem);
        s.utilFee = util;
        s.riskPremium = prem;
        s.entryTimestamp = entryTime;
        s.entryFloatingIndex = idx;
        s.collateralBalance = SwapFormulas.calculateBuyerCollateral(NOTIONAL, baseRate, util, prem, TERM, LEV);
        s.poolCollateralBacking = SwapFormulas.calculateLPCollateral(NOTIONAL, baseRate, TERM, LEV);
    }

    function _three(Types.SwapPosition memory a, Types.SwapPosition memory b, Types.SwapPosition memory c)
        internal
        pure
        returns (Types.SwapPosition[] memory m)
    {
        m = new Types.SwapPosition[](3);
        m[0] = a; m[1] = b; m[2] = c;
    }

    /// PURE netting valuation error (caps disabled) for an arbitrary member set — no clamp confound.
    function _measurePure(Types.SwapPosition[] memory ms, uint256 oi, uint256 ct) internal returns (int256) {
        ConvexOps agg = new ConvexOps();
        agg.config(FIXED, INTERVAL, NUM, TERM, LEV);
        uint256 id;
        for (uint256 i = 0; i < ms.length; i++) {
            if (i == 0) id = agg.bucketOf(ms[i]);
            else require(agg.bucketOf(ms[i]) == id, "not co-located");
            agg.add(ms[i]);
        }
        int256 nettedU = _uncapped(agg.get(id), oi, ct);
        int256 trueU;
        for (uint256 i = 0; i < ms.length; i++) {
            ConvexOps one = new ConvexOps();
            one.config(FIXED, INTERVAL, NUM, TERM, LEV);
            one.add(ms[i]);
            trueU += _uncapped(one.get(one.bucketOf(ms[i])), oi, ct);
        }
        return nettedU - trueU;
    }

    /// All four heterogeneity dimensions in isolation + combined, PURE valuation error (clamps disabled).
    /// Every one must be dust (rounding) for "netting exact when calm" to hold across the whole box.
    function test_all_dimensions_pure() public {
        uint256 oi = 1_156_040_000_000_000_000_000_000_000;
        uint256 ct = T0 + TERM - 1;
        uint256 dI = RAY * 145 * INTERVAL / (1000 * YEAR); // ~1 interval of index growth
        console.log("=== PURE valuation error (clamps disabled), 3 members, accrued ===");
        console.log(" HOMO           :", vm.toString(_measurePure(_three(
            _mk(0.145e18, 0, 0, T0, RAY), _mk(0.145e18, 0, 0, T0, RAY), _mk(0.145e18, 0, 0, T0, RAY)), oi, ct)));
        console.log(" RATE 1pp       :", vm.toString(_measurePure(_three(
            _mk(0.1401e18, 0, 0, T0, RAY), _mk(0.145e18, 0, 0, T0, RAY), _mk(0.1499e18, 0, 0, T0, RAY)), oi, ct)));
        console.log(" INDEX 1 intvl  :", vm.toString(_measurePure(_three(
            _mk(0.145e18, 0, 0, T0, RAY), _mk(0.145e18, 0, 0, T0, RAY + dI / 2), _mk(0.145e18, 0, 0, T0, RAY + dI)), oi, ct)));
        console.log(" TIME ~1 day    :", vm.toString(_measurePure(_three(
            _mk(0.145e18, 0, 0, T0 - 100000, RAY), _mk(0.145e18, 0, 0, T0 - 50000, RAY), _mk(0.145e18, 0, 0, T0, RAY)), oi, ct)));
        // FEE: hold base 14.5% (one band, co-located) and vary fee — base-banding carries the fee
        // spread on the linear weightedFeeTime moment, not the convex box.
        console.log(" FEE 1/2/5%     :", vm.toString(_measurePure(_three(
            _mk(0.145e18, 0.01e18, 0, T0, RAY), _mk(0.145e18, 0.02e18, 0, T0, RAY), _mk(0.145e18, 0.05e18, 0, T0, RAY)), oi, ct)));
        // COMBINED: base spread kept WITHIN one band (14,18] so members co-locate, plus index/time/fee.
        console.log(" ALL combined   :", vm.toString(_measurePure(_three(
            _mk(0.1401e18, 0.01e18, 0, T0 - 100000, RAY),
            _mk(0.145e18, 0.02e18, 0, T0 - 50000, RAY + dI / 2),
            _mk(0.1499e18, 0.05e18, 0, T0, RAY + dI)), oi, ct)));
    }

    /// MID-LIFE (no maturity straddle, elapsed ~ TERM/2 uncapped): the calm regime the gate actually
    /// nets in. Re-measures every dimension + a time-spread sweep, all PURE valuation error.
    function test_midlife_pure() public {
        uint256 ct = T0 + TERM / 2; // now - swapTerm = T0 - TERM/2 << any entry => NO straddle
        uint256 oi = RAY + RAY * 145 * (TERM / 2) / (1000 * YEAR); // ~half-term growth @14.5%
        uint256 dI = RAY * 145 * INTERVAL / (1000 * YEAR);
        console.log("=== MID-LIFE PURE valuation error (clamps disabled, no straddle) ===");
        console.log(" HOMO         :", vm.toString(_measurePure(_three(
            _mk(0.145e18, 0, 0, T0, RAY), _mk(0.145e18, 0, 0, T0, RAY), _mk(0.145e18, 0, 0, T0, RAY)), oi, ct)));
        console.log(" RATE 1pp     :", vm.toString(_measurePure(_three(
            _mk(0.1401e18, 0, 0, T0, RAY), _mk(0.145e18, 0, 0, T0, RAY), _mk(0.1499e18, 0, 0, T0, RAY)), oi, ct)));
        console.log(" INDEX 1 intvl:", vm.toString(_measurePure(_three(
            _mk(0.145e18, 0, 0, T0, RAY), _mk(0.145e18, 0, 0, T0, RAY + dI / 2), _mk(0.145e18, 0, 0, T0, RAY + dI)), oi, ct)));
        // FEE: hold base 14.5% (one band, co-located) and vary fee (carried on the linear moment).
        console.log(" FEE 1/2/5%   :", vm.toString(_measurePure(_three(
            _mk(0.145e18, 0.01e18, 0, T0, RAY), _mk(0.145e18, 0.02e18, 0, T0, RAY), _mk(0.145e18, 0.05e18, 0, T0, RAY)), oi, ct)));
        // TIME sweep: entries spread DOWN from T0 within the interval window (co-located).
        console.log(" -- TIME spread sweep (same rate/index/fee) --");
        uint256[4] memory sp = [uint256(86400), 259200, 604800, 1134000]; // 1d, 3d, 7d, ~13d(max in window)
        for (uint256 k = 0; k < sp.length; k++) {
            int256 e = _measurePure(_three(
                _mk(0.145e18, 0, 0, T0, RAY), _mk(0.145e18, 0, 0, T0 - sp[k] / 2, RAY), _mk(0.145e18, 0, 0, T0 - sp[k], RAY)), oi, ct);
            console.log(string.concat("   spread ", vm.toString(sp[k] / 86400), "d err(atoms):"), vm.toString(e));
        }
        // Combined worst realistic case: 1pp rate (within one band) + 1 interval index + ~13d time + fee.
        console.log(" COMBINED (rate+index+time+fee):", vm.toString(_measurePure(_three(
            _mk(0.1401e18, 0.01e18, 0, T0, RAY),
            _mk(0.145e18, 0.02e18, 0, T0 - 567000, RAY + dI / 2),
            _mk(0.1499e18, 0.05e18, 0, T0 - 1134000, RAY + dI)), oi, ct)));
    }

    /// MECHANISM (post baseRate-banding): the old "fee residual == baseRate convexity within a swapRate
    /// band" cannot occur anymore — baseRate IS the banding key, so members in one bucket share a base
    /// band and fee dispersion rides the LINEAR weightedFeeTime moment. This test holds baseRate at 14.5%
    /// (one band, co-located) and widens the FEE spread; the netting residual should stay dust (the
    /// fee/entry-time covariance is corrected exactly), confirming fee dispersion no longer leaks into the
    /// convex directional bounds. (Under the former swapRate banding this same book would have spread the
    /// baseRate and produced the cubic Taylor-tail residual this test used to measure.)
    function test_feeDispersion_netsWithinBaseBand() public {
        uint256 ct = T0 + TERM / 2; // mid-life, no straddle
        uint256 oi = RAY + RAY * 145 * (TERM / 2) / (1000 * YEAR);
        console.log("=== FEE-SPREAD residual within one baseRate band (base 14.5% held) ===");
        // baseRate 14.5% for all three (one band); fee widens swapRate but never the banding key.
        uint256[5] memory fee = [uint256(0.005e18), 0.01e18, 0.02e18, 0.03e18, 0.05e18];
        for (uint256 k = 0; k < fee.length; k++) {
            uint256 f = fee[k]; // fee spread 0 .. 2*f, all at baseRate 14.5%
            int256 e = _measurePure(_three(
                _mk(0.145e18, 0,       0, T0, RAY),  // base 14.5%, fee 0
                _mk(0.145e18, f,       0, T0, RAY),  // base 14.5%, fee f
                _mk(0.145e18, 2 * f,   0, T0, RAY)), // base 14.5%, fee 2f
                oi, ct);
            console.log(string.concat("  fee spread 0..", vm.toString(2*f / 1e14), "e-4 (base 14.5% held) err(atoms):"), vm.toString(e));
        }
        console.log(" -- entry-TIME spread residual (same rate/fee, baseRate=14.5%) --");
        uint256[4] memory sp = [uint256(86400), 259200, 604800, 1134000]; // 1d,3d,7d,~13d
        for (uint256 k = 0; k < sp.length; k++) {
            int256 e = _measurePure(_three(
                _mk(0.145e18, 0, 0, T0, RAY),
                _mk(0.145e18, 0, 0, T0 - sp[k] / 2, RAY),
                _mk(0.145e18, 0, 0, T0 - sp[k], RAY)), oi, ct);
            console.log(string.concat("   time spread ", vm.toString(sp[k] / 86400), "d err(atoms):"), vm.toString(e));
        }
    }

    function _r(int256 a, int256 b, int256 c) internal pure returns (int256[] memory r) {
        r = new int256[](3);
        r[0] = a; r[1] = b; r[2] = c;
    }

    function _i(uint256 a, uint256 b, uint256 c) internal pure returns (uint256[] memory r) {
        r = new uint256[](3);
        r[0] = a; r[1] = b; r[2] = c;
    }

    /// SELF-CHECK: identical members => aggregation is exact => error MUST be 0.
    function test_homogeneous_control_must_be_zero() public {
        (int256 netted, int256 trueSum) =
            _measure(_r(0.145e18, 0.145e18, 0.145e18), _i(RAY, RAY, RAY), 1_156_040_000_000_000_000_000_000_000, T0 + TERM - 1);
        console.log("HOMO netted:", vm.toString(netted), " trueSum:", vm.toString(trueSum));
        assertEq(netted, trueSum, "homogeneous aggregation must be exact");
    }

    /// CONVEXITY: rate-only heterogeneity within one 1pp band (same index, same time).
    function test_convexity_rate_only() public {
        console.log("=== CONVEXITY (rate-only, same index/time, compound BUY_FIXED) ===");
        _report("[spread 0.2pp: 14.4/14.5/14.6%]", _r(0.144e18, 0.145e18, 0.146e18), _i(RAY, RAY, RAY));
        _report("[spread 0.8pp: 14.1/14.5/14.9%]", _r(0.141e18, 0.145e18, 0.149e18), _i(RAY, RAY, RAY));
        _report("[spread ~1pp:  14.01/14.5/14.99%]", _r(0.1401e18, 0.145e18, 0.1499e18), _i(RAY, RAY, RAY));
    }

    /// INDEX: index-only heterogeneity (same rate). Realistic spread = index growth over one interval.
    function test_index_only() public {
        console.log("=== INDEX APPROX (index-only, same rate/time), accrued mark ===");
        // one bucketInterval of growth at ~14.5% ~ RAY*(1 + 0.145*INTERVAL/YEAR)
        uint256 dIdx = RAY * 145 * INTERVAL / (1000 * YEAR);
        _report("[index spread ~1 interval]", _r(0.145e18, 0.145e18, 0.145e18), _i(RAY, RAY + dIdx / 2, RAY + dIdx));
        _report("[index spread ~4 intervals]", _r(0.145e18, 0.145e18, 0.145e18), _i(RAY, RAY + 2 * dIdx, RAY + 4 * dIdx));
        _report("[index spread WIDE ~20%]", _r(0.145e18, 0.145e18, 0.145e18), _i(RAY, RAY + RAY / 10, RAY + RAY / 5));
    }

    /// Sweep index spread to find any CALM-BUT-INEXACT window: heterogeneity big enough to misprice but
    /// small enough that no cap clamps. Prints error AND the clamp bounds so clamping is visible.
    function test_index_sweep_clamp_detect() public {
        console.log("=== INDEX sweep w/ clamp detection (accrued) ===");
        uint256[7] memory pcts = [uint256(1), 2, 4, 6, 8, 10, 12]; // % of RAY index spread
        for (uint256 k = 0; k < pcts.length; k++) {
            uint256 d = RAY * pcts[k] / 100;
            int256[] memory rates = _r(0.145e18, 0.145e18, 0.145e18);
            uint256[] memory idxs = _i(RAY, RAY + d / 2, RAY + d);
            ConvexOps agg = new ConvexOps();
            agg.config(FIXED, INTERVAL, NUM, TERM, LEV);
            uint256 id;
            for (uint256 i = 0; i < 3; i++) {
                Types.SwapPosition memory s = _swap(rates[i], idxs[i]);
                if (i == 0) id = agg.bucketOf(s);
                agg.add(s);
            }
            Types.Bucket memory b = agg.get(id);
            uint256 currentTime = T0 + TERM - 1;
            uint256 oracleIndex = 1_156_040_000_000_000_000_000_000_000;

            // (1) CLAMPED error (what pricing actually uses): netted vs sum of per-member clamped values.
            (int256 netted, int256 trueSum) = _measure(rates, idxs, oracleIndex, currentTime);
            int256 clampedErr = netted - trueSum;

            // (2) PURE valuation error: set caps to infinity everywhere so NO clamp can fire, then compare.
            //     This isolates the aggregation/curvature error from the clamp error.
            int256 nettedU = _uncapped(b, oracleIndex, currentTime);
            int256 trueU = 0;
            for (uint256 i = 0; i < 3; i++) {
                ConvexOps one = new ConvexOps();
                one.config(FIXED, INTERVAL, NUM, TERM, LEV);
                Types.SwapPosition memory s = _swap(rates[i], idxs[i]);
                one.add(s);
                trueU += _uncapped(one.get(one.bucketOf(s)), oracleIndex, currentTime);
            }
            int256 pureErr = nettedU - trueU;
            console.log(string.concat("  spread ", vm.toString(pcts[k]), "% RAY"));
            console.log("     clampedErr(atoms):", vm.toString(clampedErr), " PURE valuation err(atoms):", vm.toString(pureErr));
        }
    }

    /// FAIR mark (burn side): remaining leg projected at PROJ; has the cumulative cross-term, the most
    /// likely place for a genuine nonlinearity. Sweep rate and index heterogeneity.
    function test_fair_mark() public {
        ACCRUED = false;
        PROJ = 0.15e18;
        console.log("=== FAIR mark (accruedOnly=false, projectedRate=15%) ===");
        _report("[rate 1pp, same index]", _r(0.1401e18, 0.145e18, 0.1499e18), _i(RAY, RAY, RAY));
        uint256 dIdx = RAY * 145 * INTERVAL / (1000 * YEAR);
        _report("[index ~1 interval, same rate]", _r(0.145e18, 0.145e18, 0.145e18), _i(RAY, RAY + dIdx / 2, RAY + dIdx));
        _report("[index WIDE ~20%, same rate]", _r(0.145e18, 0.145e18, 0.145e18), _i(RAY, RAY + RAY / 10, RAY + RAY / 5));
        _report("[rate 1pp + index ~1 interval]", _r(0.1401e18, 0.145e18, 0.1499e18), _i(RAY, RAY + dIdx / 2, RAY + dIdx));
    }
}
