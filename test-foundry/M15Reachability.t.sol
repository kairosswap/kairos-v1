// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { console } from "forge-std/console.sol";

/// @notice REACHABILITY GATE (CI-enforced; renamed out of the Dbg local-only set — its routing
///         asserts are regression coverage): is M-15 ("Bucket averages break compounded accrued
///         NAV") reachable after the
///         banding/bracketing changes? Drives the REAL market (real getBucketId routing) and isolates
///         the compounded fixed-leg convexity by holding the floating leg at zero (entryIndex == oracle
///         index == RAY), so the netted aggregate mark vs the exact per-swap sum differ only by the
///         M-15 term. Three branches:
///           (c) original POC rates (16.18% / 10.52%) — must SPLIT into different sub-buckets (no aggregation)
///           (b) narrow band, entry-time spread — must AGGREGATE but the M-15 correction keeps it dust
///           (a) open cap band (>28%), wide rate spread — netting WOULD misprice, but routing brackets it
contract M15Reachability is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 365 days;
    uint32 internal constant TERM = uint32(YEAR);
    uint32 internal constant INTERVAL = uint32((YEAR + 5) / 6); // E729 floor: bucketInterval * MAX_ACTIVE_WINDOWS >= swapTerm
    uint32 internal constant NBUCK = 25;
    uint64 internal constant LEVERAGE = 12e18; // MAX_LEVERAGE (POC's 18e18 is itself now stale: E713)
    uint256 internal constant NOTIONAL = 1_000_000e6;
    uint256 internal constant POOL = 200_000_000e6;

    Types.RateType internal constant FIXED = Types.RateType.BUY_FIXED;
    Types.RateConvention internal constant CUM = Types.RateConvention.Cumulative;

    uint256 internal T0;

    function _mkMarket() internal returns (bytes32 id) {
        // Cumulative markets require a compounded-tenor fixed quote (E613); keep the default true.
        // stored swapRate == the value we set (MockOracle.getRateByTenor returns _value), banding verified below.
        referenceRateOracle.setCumulativeIndex(RAY);
        referenceRateOracle.setValue(0);
        riskPremiumOracle.setValue(0);
        (id,) = swapCore.createMarket(
            address(referenceRateOracle), address(baseSwapRateOracle), address(floatingBaseSwapRateOracle),
            address(token),
            LEVERAGE, TERM,
            0, 0, 0,           // utilSlope, kinkUtil, maxKinkFee = 0  → utilFee 0 → swapRate == baseRate
            true, 0, 0,        // earlyExit, earlyExitFee, liqIncentive
            NBUCK, INTERVAL,
            address(riskPremiumOracle), address(riskPremiumOracle),
            false, 1, CUM, 0, false, address(0), 0, type(uint256).max
        );
        _supplyCollateral(makeAddr("m15-lp"), id, POOL);
    }

    function _buyAt(bytes32 id, int256 rate, uint256 entryTime) internal returns (bytes32 sid) {
        vm.warp(entryTime);
        baseSwapRateOracle.setValue(rate);
        floatingBaseSwapRateOracle.setValue(rate);
        referenceRateOracle.setCumulativeIndex(RAY); // keep ref index flat → entryFloatingIndex == RAY
        swapCore.updateMarketRateIndex(id);
        sid = _buySwap(buyer1, id, NOTIONAL);
    }

    function _swap(bytes32 sid)
        internal view returns (uint256 notional, int256 swapRate, uint256 entryTs, uint256 entryIdx)
    {
        (,,,,, uint256 n, , int256 sr, uint256 ets, uint256 eidx,,,,) = swapCore.swapPositions(sid);
        return (n, sr, ets, eidx);
    }

    /// Exact per-swap compounded accrued PnL (floating = 0 by construction: entryIdx == curIdx == RAY).
    function _exact(bytes32 sid, uint256 curIdx, uint256 curTime) internal view returns (int256) {
        (,,,,, uint256 n, int256 baseRate,, uint256 ets, uint256 eidx, , uint256 uf, uint256 rp,) =
            swapCore.swapPositions(sid);
        uint256 elapsed = curTime - ets;
        int256 fixedPay = SwapFormulas.accruedFixedLeg(n, baseRate, uf, rp, elapsed, TERM, true);
        int256 fr = SwapFormulas.deriveRateFromIndex(eidx, curIdx, elapsed, CUM);
        int256 floatPay = SwapFormulas.calculateSwapPayment(n, fr, elapsed, 0, 0);
        return fixedPay - floatPay;
    }

    /// Netted aggregate accrued mark for a bucket, clamps disabled so only the valuation error shows.
    function _netted(bytes32 id, uint256 bucketId, uint256 curIdx, uint256 curTime) internal view returns (int256) {
        Types.Bucket memory b = _bucketAt(id, bucketId);
        b.totalBuyerCollateral = 1e33;
        b.totalPoolBacking = 1e33;
        return SwapFormulas.calculateBucketUnrealizedPnL(b, TERM, FIXED, 0, curIdx, 0, CUM, true, true, curTime);
    }

    function _bid(uint256 entryTs, int256 swapRate) internal pure returns (uint256) {
        return Utils.getBucketId(entryTs, swapRate, INTERVAL, NBUCK, Types.RateConvention.Cumulative);
    }

    function _abs(int256 v) internal pure returns (uint256) { return v >= 0 ? uint256(v) : uint256(-v); }

    // ── (c) original POC rates must split into different sub-buckets ────────────────────────────────
    function test_c_originalRates_splitAcrossBuckets() public {
        T0 = ((block.timestamp / INTERVAL) + 2) * INTERVAL;
        bytes32 id = _mkMarket();
        // POC continuous rates 0.15 / 0.10 → simple swapRate e^r-1 ≈ 16.18% / 10.52%.
        int256 r1 = int256(uint256(FixedPointMathLib.expWad(0.15e18)) - WAD); // 16.18%
        int256 r2 = int256(uint256(FixedPointMathLib.expWad(0.10e18)) - WAD); // 10.52%
        bytes32 s1 = _buyAt(id, r1, T0);
        bytes32 s2 = _buyAt(id, r2, T0 + INTERVAL - 1);
        (, int256 sr1, uint256 e1,) = _swap(s1);
        (, int256 sr2, uint256 e2,) = _swap(s2);
        uint256 b1 = _bid(e1, sr1);
        uint256 b2 = _bid(e2, sr2);
        console.log("(c) swapRate1 band:", Utils.rateBandIndex(sr1, Types.RateConvention.Cumulative), " swapRate2 band:", Utils.rateBandIndex(sr2, Types.RateConvention.Cumulative));
        console.log("    bucketId1:", b1, " bucketId2:", b2);
        console.log("    memberCount1:", _bucketAt(id, b1).memberCount, " memberCount2:", _bucketAt(id, b2).memberCount);
        assertTrue(b1 != b2, "original heterogeneous rates must NOT co-locate under banding");
        assertEq(_bucketAt(id, b1).memberCount, 1, "bucket 1 is single-member (exact, no aggregation)");
        assertEq(_bucketAt(id, b2).memberCount, 1, "bucket 2 is single-member (exact, no aggregation)");
    }

    // ── (b) narrow band + entry-time spread: aggregates, but M-15 correction keeps it dust ──────────
    function test_b_narrowBand_timeSpread_isDust() public {
        T0 = ((block.timestamp / INTERVAL) + 2) * INTERVAL;
        bytes32 id = _mkMarket();
        int256 r = 0.125e18; // band 6, (12.15,18.5] (narrow)
        bytes32 s1 = _buyAt(id, r, T0);
        bytes32 s2 = _buyAt(id, r, T0 + INTERVAL - 1); // same band, ~full-interval entry-time spread
        (, int256 sr1, uint256 e1,) = _swap(s1);
        (, int256 sr2, uint256 e2,) = _swap(s2);
        uint256 b1 = _bid(e1, sr1);
        require(b1 == _bid(e2, sr2), "setup: must co-locate");
        assertTrue(Utils.isNarrowBand(Utils.rateBandIndex(sr1, Types.RateConvention.Cumulative), Types.RateConvention.Cumulative), "band 6 must be narrow (netting path)");
        assertEq(_bucketAt(id, b1).memberCount, 2, "must aggregate two members");

        uint256 curTime = T0 + TERM / 2;
        uint256 curIdx = RAY; // floating leg == 0
        int256 netted = _netted(id, b1, curIdx, curTime);
        int256 exact = _exact(s1, curIdx, curTime) + _exact(s2, curIdx, curTime);
        int256 gap = netted - exact;
        console.log("(b) netted:", vm.toString(netted), " exact:", vm.toString(exact));
        console.log("    gap(atoms):", vm.toString(gap), " |gap| bps of notional x1e6:", _abs(gap) * 10000 * 1e6 / (2 * NOTIONAL));
        // A false loss of the M-15 magnitude was >$1.1M; with E729-floored (term/6, ~61-day)
        // windows the corrected residual measures ~$11.40 on $2M notional — require under $15 (0.075 bps).
        assertLt(_abs(gap), 15e6, "narrow-band netting mark must track exact per-swap sum to dust");
    }

    // ── (a) open cap band (>28%), wide rate spread: netting WOULD misprice → routing must bracket it ────
    function test_a_openBandCap_routesToBracket() public {
        T0 = ((block.timestamp / INTERVAL) + 2) * INTERVAL;
        bytes32 id = _mkMarket();
        int256 r1 = 0.30e18; // open high cap (> 28%)
        int256 r2 = 0.40e18; // open high cap (10pp spread, co-located)
        bytes32 s1 = _buyAt(id, r1, T0);
        bytes32 s2 = _buyAt(id, r2, T0);
        (, int256 sr1, uint256 e1,) = _swap(s1);
        (, int256 sr2, uint256 e2,) = _swap(s2);
        // The uniform ladder's open high cap is its top band (> 28%).
        uint256 openCap = Utils.rateBandIndex(type(int256).max, CUM);
        assertEq(Utils.rateBandIndex(sr1, CUM), openCap, "r1 in the open high cap");
        assertEq(Utils.rateBandIndex(sr2, CUM), openCap, "r2 in the open high cap");
        uint256 b1 = _bid(e1, sr1);
        require(b1 == _bid(e2, sr2), "setup: both in the open cap co-locate");
        assertEq(_bucketAt(id, b1).memberCount, 2, "open-cap bucket aggregates");

        // Netting on this bucket WOULD misprice (wide rate spread) — show the raw error is material...
        uint256 curTime = T0 + TERM / 2;
        int256 netted = _netted(id, b1, RAY, curTime);
        int256 exact = _exact(s1, RAY, curTime) + _exact(s2, RAY, curTime);
        console.log("(a) raw netting error on open-cap bucket (atoms):", vm.toString(netted - exact));
        // ...but the open cap is NOT narrow, so production routes it to the bracket (containment-proven safe).
        assertTrue(!Utils.isNarrowBand(openCap, CUM), "open cap must route to bracket, not netting");
    }
}
