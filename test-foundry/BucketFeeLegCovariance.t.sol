// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Types } from "../contracts/interfaces/Types.sol";

/// @title BucketFeeLegCovarianceTest
/// @notice Pins the accrued-only fee-leg covariance correction in calculateBucketUnrealizedPnL. The fee
///         income baked into the averaged accrued legs is avgFee·(now − avgEntryTime), which drops the
///         fee/entry-time covariance the same way the compounded base leg drops the rate/entry-time
///         covariance. When a bucket holds swaps with different fees entering at different times, the
///         averaged fee mismarks; the correction restores the exact per-swap accrual via weightedFeeTime.
/// @dev The base rate is set to 0 and both members enter at RAY (entry index == oracle index), so the
///      fixed base leg and the floating leg are exactly zero — the whole mark is fee content, isolating
///      the fee correction from the base-rate convexity correction (proven separately in
///      BucketFixedLegConvexity).
contract BucketFeeLegCovarianceTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 31536000;
    uint32 internal constant TERM = uint32(365 days);
    uint32 internal constant INTERVAL = uint32(uint256(TERM) / 24);
    uint256 internal constant N = 1_000_000_000e6; // 1e15, per swap

    /// Build a two-member Cumulative BUY_FIXED bucket with base rate 0 (fee-only), both entering at RAY.
    /// Mirrors Utils.addSwapToBucket for every weighted term. util fees f1/f2 and entry times t1/t2
    /// differ to create the fee/entry-time covariance; risk premium is 0.
    function _bucket(uint256 f1, uint256 t1, uint256 f2, uint256 t2) internal pure returns (Types.Bucket memory bk) {
        bk.lpNotional = 2 * N;
        // Banding key is baseRate now (fees ride separate weighted moments); baseRate 0 ⇒ weightedLpRate 0.
        bk.weightedLpRate = 0;
        bk.weightedEntryTime = t1 * N + t2 * N;
        bk.weightedInverseIndex = 2 * N; // both entryIndex == RAY ⇒ mulDiv(N, RAY, RAY) == N
        bk.weightedUtilFee = f1 * N + f2 * N;
        bk.weightedRiskPremium = 0;
        bk.weightedFeeTime = f1 * N * t1 + f2 * N * t2; // Σ (util+risk)·n·t
        // base-rate second moments are all zero (baseRate 0) ⇒ base convexity correction is inert here
        bk.weightedRateSq = 0;
        bk.weightedRateTime = 0;
        bk.weightedTimeSq = N * (t1 * t1) + N * (t2 * t2);
        bk.memberCount = 2;
        bk.totalBuyerCollateral = uint256(type(int256).max);
        bk.totalPoolBacking = uint256(type(int256).max);
    }

    /// BUY_FLOATING fee-only bucket: the fixed leg is swap.baseRate (0 here), so weightedLpRate is 0 and
    /// the fees ride the floating leg. Everything else mirrors _bucket.
    function _floatingBucket(uint256 f1, uint256 t1, uint256 f2, uint256 t2) internal pure returns (Types.Bucket memory bk) {
        bk = _bucket(f1, t1, f2, t2);
        bk.weightedLpRate = 0; // BUY_FLOATING lpRate == baseRate == 0
    }

    /// accrued-only mark (the conservative adapter NAV basis). compoundAccruedBase = true, projectedRate
    /// and oracleIndex arranged so base + floating legs are zero.
    function _accruedPnL(Types.Bucket memory bk, uint256 nowTs) internal pure returns (int256) {
        return SwapFormulas.calculateBucketUnrealizedPnL(
            bk, TERM, Types.RateType.BUY_FIXED, int256(0), RAY, 0, Types.RateConvention.Cumulative, true, true, nowTs
        );
    }

    /// BUY_FLOATING accrued-only mark. compoundAccruedBase = false (Utils.compoundedAccrualBasis is
    /// Cumulative BUY_FIXED only), so the base convexity correction can NOT fire here — the fee
    /// correction must still restore the fee/entry-time covariance on its own.
    function _accruedPnLFloating(Types.Bucket memory bk, uint256 nowTs) internal pure returns (int256) {
        return SwapFormulas.calculateBucketUnrealizedPnL(
            bk, TERM, Types.RateType.BUY_FLOATING, int256(0), RAY, 0, Types.RateConvention.Cumulative, true, false, nowTs
        );
    }

    /// exact per-swap accrued fee (base leg is zero, so this is the whole exact mark)
    function _exact(uint256 f1, uint256 t1, uint256 f2, uint256 t2, uint256 nowTs) internal pure returns (int256) {
        return SwapFormulas.calculateSwapPayment(N, int256(0), nowTs - t1, f1, 0)
            + SwapFormulas.calculateSwapPayment(N, int256(0), nowTs - t2, f2, 0);
    }

    /// Generic n-member fee-only BUY_FIXED bucket (base rate 0, all entering at RAY). fees[i] is the
    /// member's total fee (all booked as utilFee; the correction sums util + risk, so the split is inert).
    function _bucketN(uint256[] memory fees, uint256[] memory times) internal pure returns (Types.Bucket memory bk) {
        uint256 m = fees.length;
        bk.lpNotional = m * N;
        for (uint256 i = 0; i < m; i++) {
            // weightedLpRate stays 0: banding key is baseRate, and baseRate == 0 here (fee-only bucket).
            bk.weightedEntryTime += times[i] * N;
            bk.weightedUtilFee += fees[i] * N;
            bk.weightedFeeTime += fees[i] * N * times[i];
            bk.weightedTimeSq += N * (times[i] * times[i]);
        }
        bk.weightedInverseIndex = m * N; // all entryIndex == RAY
        bk.weightedRiskPremium = 0;
        bk.weightedRateSq = 0;
        bk.weightedRateTime = 0;
        bk.memberCount = uint32(m);
        bk.totalBuyerCollateral = uint256(type(int256).max);
        bk.totalPoolBacking = uint256(type(int256).max);
    }

    function _exactN(uint256[] memory fees, uint256[] memory times, uint256 nowTs) internal pure returns (int256 s) {
        for (uint256 i = 0; i < fees.length; i++) {
            s += SwapFormulas.calculateSwapPayment(N, int256(0), nowTs - times[i], fees[i], 0);
        }
    }

    function _abs(int256 v) internal pure returns (uint256) {
        return v >= 0 ? uint256(v) : uint256(-v);
    }

    /// @notice High fee enters earlier (accrues longer), low fee later — the correlation that makes the
    ///         averaged fee UNDERSTATE the pool's accrued fee income. The correction recovers it to dust.
    function test_correctionTracksExactFeeAccrual() public {
        uint256 f1 = 0.03e18; // 3% enters early
        uint256 f2 = 0.01e18; // 1% enters late
        uint256 t1 = 2_200_000_000;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 100 days; // both active: now − t2 < TERM

        Types.Bucket memory bk = _bucket(f1, t1, f2, t2);

        // naive: same bucket, memberCount 1 ⇒ correction gate skips ⇒ the pre-fix averaged fee mark.
        Types.Bucket memory naiveBk = _bucket(f1, t1, f2, t2);
        naiveBk.memberCount = 1;

        int256 exact = _exact(f1, t1, f2, t2, nowTs);
        int256 corrected = _accruedPnL(bk, nowTs);
        int256 naive = _accruedPnL(naiveBk, nowTs);

        emit log_named_int("exact per-swap fee", exact);
        emit log_named_int("naive averaged error", naive - exact);
        emit log_named_int("corrected error", corrected - exact);

        uint256 naiveErr = _abs(naive - exact);
        uint256 corrErr = _abs(corrected - exact);

        // The averaged fee understates by a material amount (the fee/entry-time covariance)...
        assertGt(naiveErr, 100_000e6, "precondition: averaged fee bias is material (>$100k)");
        // ...and the correction closes essentially all of it (linear ⇒ exact up to fee-average dust).
        assertLt(corrErr, 1_000e6, "corrected within $1k of exact");
        assertLt(corrErr, naiveErr / 100, "corrected error is <1% of naive error");
        // Direction: the averaged mark was BELOW exact (understatement), corrected is not.
        assertLt(naive, exact, "naive understates");
        assertGe(corrected, naive, "correction lifts the mark toward exact");
    }

    /// @notice BUY_FLOATING: fees ride the floating leg and compoundAccruedBase is false, so the base
    ///         convexity correction never fires — only the fee correction can restore the covariance.
    ///         Proves the fee fix is NOT gated behind compoundAccruedBase (the finding notes BUY_FLOATING
    ///         is affected too). Exact per-swap fee is identical to the BUY_FIXED case (base leg is 0).
    function test_buyFloating_correctionTracksExactFeeAccrual() public {
        uint256 f1 = 0.03e18; // enters early
        uint256 f2 = 0.01e18; // enters late
        uint256 t1 = 2_200_000_000;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 100 days;

        Types.Bucket memory bk = _floatingBucket(f1, t1, f2, t2);
        Types.Bucket memory naiveBk = _floatingBucket(f1, t1, f2, t2);
        naiveBk.memberCount = 1;

        int256 exact = _exact(f1, t1, f2, t2, nowTs); // LP receives floating(0)+fees ⇒ same fee sum
        int256 corrected = _accruedPnLFloating(bk, nowTs);
        int256 naive = _accruedPnLFloating(naiveBk, nowTs);

        emit log_named_int("BUY_FLOATING naive error", naive - exact);
        emit log_named_int("BUY_FLOATING corrected error", corrected - exact);

        uint256 naiveErr = _abs(naive - exact);
        assertGt(naiveErr, 100_000e6, "precondition: averaged fee bias is material for BUY_FLOATING");
        assertLt(_abs(corrected - exact), 1_000e6, "BUY_FLOATING corrected within $1k of exact");
        assertLt(_abs(corrected - exact), naiveErr / 100, "BUY_FLOATING corrected <1% of naive error");
    }

    /// @notice The opposite correlation: high fee enters LATE (accrues less), so the averaged fee
    ///         OVERSTATES the pool's accrued income. Exercises the subtractive branch of the correction
    ///         (feesAtAvgEntry < weightedFeeTime), the mirror of the understatement case.
    function test_overstatement_correctionSubtracts() public {
        uint256 f1 = 0.01e18; // low fee enters early
        uint256 f2 = 0.03e18; // high fee enters late
        uint256 t1 = 2_200_000_000;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 100 days;

        Types.Bucket memory bk = _bucket(f1, t1, f2, t2);
        Types.Bucket memory naiveBk = _bucket(f1, t1, f2, t2);
        naiveBk.memberCount = 1;

        int256 exact = _exact(f1, t1, f2, t2, nowTs);
        int256 corrected = _accruedPnL(bk, nowTs);
        int256 naive = _accruedPnL(naiveBk, nowTs);

        emit log_named_int("overstatement naive error", naive - exact);
        emit log_named_int("overstatement corrected error", corrected - exact);

        assertGt(naive, exact, "naive overstates when high fee enters late");
        assertLt(corrected, naive, "correction lowers the mark toward exact (subtractive branch)");
        assertLt(_abs(corrected - exact), 1_000e6, "corrected within $1k of exact");
    }

    /// @notice riskPremium is summed with utilFee by the correction (weightedUtilFee + weightedRiskPremium).
    ///         Splitting each member's fee across both slots must give the same mark as booking it all as
    ///         utilFee — proving the risk-premium term is not dropped.
    function test_riskPremiumIncluded() public pure {
        uint256 t1 = 2_200_000_000;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 90 days;

        // member1 total 0.03 = 0.02 util + 0.01 risk (early); member2 total 0.01 = 0.006 util + 0.004 risk (late)
        Types.Bucket memory split = _bucket(0.03e18, t1, 0.01e18, t2); // start from the util-only bucket
        // move part of each fee into the risk-premium slot, holding totals (and weightedFeeTime) fixed
        split.weightedUtilFee = 0.02e18 * N + 0.006e18 * N;
        split.weightedRiskPremium = 0.01e18 * N + 0.004e18 * N;

        Types.Bucket memory utilOnly = _bucket(0.03e18, t1, 0.01e18, t2);

        // Same totals ⇒ identical correction ⇒ identical mark, and both track the exact per-swap fee.
        assertEq(_accruedPnL(split, nowTs), _accruedPnL(utilOnly, nowTs), "risk premium summed with util fee");
        int256 exact = _exact(0.03e18, t1, 0.01e18, t2, nowTs);
        assertLt(_abs(_accruedPnL(split, nowTs) - exact), 1_000e6, "risk-split bucket tracks exact");
    }

    /// @notice Three members: the correction is a general Σ over members, not a two-body coincidence.
    function test_threeMembers_tracksExact() public {
        uint256[] memory fees = new uint256[](3);
        uint256[] memory times = new uint256[](3);
        uint256 base = 2_200_000_000;
        fees[0] = 0.03e18; times[0] = base;                    // high fee, earliest
        fees[1] = 0.02e18; times[1] = base + INTERVAL / 2;     // mid
        fees[2] = 0.005e18; times[2] = base + INTERVAL - 1;    // low fee, latest
        uint256 nowTs = base + 120 days;

        Types.Bucket memory bk = _bucketN(fees, times);
        Types.Bucket memory naiveBk = _bucketN(fees, times);
        naiveBk.memberCount = 1;

        int256 exact = _exactN(fees, times, nowTs);
        int256 corrected = _accruedPnL(bk, nowTs);
        int256 naive = _accruedPnL(naiveBk, nowTs);

        emit log_named_int("3-member naive error", naive - exact);
        emit log_named_int("3-member corrected error", corrected - exact);
        uint256 naiveErr = _abs(naive - exact);
        assertGt(naiveErr, 100_000e6, "precondition: 3-member averaged bias is material");
        assertLt(_abs(corrected - exact), 1_000e6, "3-member corrected within $1k of exact");
        assertLt(_abs(corrected - exact), naiveErr / 100, "3-member corrected <1% of naive error");
    }

    /// @notice Cap edge: once the bucket-average elapsed reaches the term (timeElapsed capped at
    ///         swapTerm), the correction is skipped — the averaged accrual is no longer uncapped, so the
    ///         exact/averaged identity the correction relies on does not hold. Proven by memberCount
    ///         invariance: with timeElapsed == swapTerm the mark is the same for memberCount 1 and 2.
    function test_expiredAverage_correctionSkipped() public pure {
        uint256 f1 = 0.03e18;
        uint256 f2 = 0.01e18;
        uint256 t1 = 2_200_000_000;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 avgEntry = (t1 + t2) / 2;
        uint256 nowTs = avgEntry + TERM + 10 days; // timeElapsed caps at swapTerm ⇒ gate false

        Types.Bucket memory m2 = _bucket(f1, t1, f2, t2);
        Types.Bucket memory m1 = _bucket(f1, t1, f2, t2);
        m1.memberCount = 1;
        assertEq(_accruedPnL(m2, nowTs), _accruedPnL(m1, nowTs), "correction skipped once avg elapsed >= term");
    }

    /// @notice Homogeneous fees and entry times ⇒ zero covariance ⇒ correction is dust and the mark
    ///         equals the exact per-swap sum.
    function test_homogeneous_correctionNegligible() public pure {
        uint256 f = 0.02e18;
        uint256 t = 2_200_000_000 + INTERVAL;
        uint256 nowTs = t + 50 days;
        Types.Bucket memory bk = _bucket(f, t, f, t);
        int256 corrected = _accruedPnL(bk, nowTs);
        int256 exact = _exact(f, t, f, t, nowTs);
        assertLt(_abs(corrected - exact), 1000, "homogeneous bucket: correction is dust");
    }

    /// @notice Single-profile guard: a memberCount <= 1 bucket (as BucketBoundsLib's corner valuations
    ///         construct) skips the fee correction, so corner values — and the conservative bounds — are
    ///         byte-identical to the uncorrected averaged aggregate.
    function test_singleProfile_correctionSkipped() public pure {
        uint256 f1 = 0.03e18;
        uint256 f2 = 0.01e18;
        uint256 t1 = 2_200_000_000;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 80 days;

        Types.Bucket memory one = _bucket(f1, t1, f2, t2);
        one.memberCount = 1;
        Types.Bucket memory zeroedFeeTime = _bucket(f1, t1, f2, t2);
        zeroedFeeTime.memberCount = 1;
        // With memberCount 1 the correction never reads weightedFeeTime, so perturbing it must not change
        // the mark — proving the gate holds.
        zeroedFeeTime.weightedFeeTime = 0;
        assertEq(_accruedPnL(one, nowTs), _accruedPnL(zeroedFeeTime, nowTs), "single-profile: weightedFeeTime unused");
    }

    /// @notice Scoping guard: the fee correction applies ONLY in accrued-only mode. In fair mode the
    ///         exact accrual already flows through the timeRemaining > 0 fee-exclusion block, so the
    ///         accrued-only correction must not fire (double-count). Toggling weightedFeeTime in fair mode
    ///         still changes the mark (via the fair exclusion), so we assert the accrued-only correction's
    ///         signature instead: accrued mode is sensitive to memberCount, fair mode is not.
    function test_scoping_correctionIsAccruedOnly() public pure {
        uint256 f1 = 0.03e18;
        uint256 f2 = 0.01e18;
        uint256 t1 = 2_200_000_000;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 60 days;

        Types.Bucket memory m2 = _bucket(f1, t1, f2, t2); // memberCount 2
        Types.Bucket memory m1 = _bucket(f1, t1, f2, t2);
        m1.memberCount = 1;

        // Fair mode: memberCount does not gate anything ⇒ marks are identical.
        int256 fair2 = SwapFormulas.calculateBucketUnrealizedPnL(
            m2, TERM, Types.RateType.BUY_FIXED, int256(0.05e18), RAY, 0, Types.RateConvention.Cumulative, false, false, nowTs
        );
        int256 fair1 = SwapFormulas.calculateBucketUnrealizedPnL(
            m1, TERM, Types.RateType.BUY_FIXED, int256(0.05e18), RAY, 0, Types.RateConvention.Cumulative, false, false, nowTs
        );
        assertEq(fair2, fair1, "fair mode must not gate on memberCount");
        // Accrued mode: the correction fires only for memberCount > 1 ⇒ marks differ.
        assertTrue(_accruedPnL(m2, nowTs) != _accruedPnL(m1, nowTs), "accrued mode applies the correction");
    }

    /// @notice Fuzz: the corrected accrued fee never drifts materially from the exact per-swap sum, for
    ///         fees and entry times within one band / one bucket interval.
    function testFuzz_correctionTracksExact(uint256 seed) public pure {
        uint256 f1 = bound(uint256(keccak256(abi.encode(seed, 1))), 0.0001e18, 0.05e18);
        uint256 f2 = bound(uint256(keccak256(abi.encode(seed, 2))), 0.0001e18, 0.05e18);
        uint256 base = 2_200_000_000;
        uint256 t1 = base + bound(uint256(keccak256(abi.encode(seed, 3))), 0, INTERVAL - 1);
        uint256 t2 = base + bound(uint256(keccak256(abi.encode(seed, 4))), 0, INTERVAL - 1);
        uint256 nowTs = base + INTERVAL + bound(uint256(keccak256(abi.encode(seed, 5))), 1 days, TERM - INTERVAL - 1 days);

        Types.Bucket memory bk = _bucket(f1, t1, f2, t2);
        int256 exact = _exact(f1, t1, f2, t2, nowTs);
        int256 corrected = _accruedPnL(bk, nowTs);
        // Linear correction: exact up to the sub-unit dust of the averaged legs' fee rounding.
        assertLt(_abs(corrected - exact), 1_000e6, "corrected tracks exact within $1k across the band");
    }
}
