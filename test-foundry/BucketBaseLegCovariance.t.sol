// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/// @title BucketBaseLegCovarianceTest
/// @notice Pins the accrued-only STRAIGHT-LINE base-leg covariance correction in
///         calculateBucketUnrealizedPnL — the !compoundAccruedBase complement of the compounded-leg
///         Taylor correction (BucketFixedLegConvexity) and the base-rate twin of the fee correction
///         (BucketFeeLegCovariance). The linear accrued base baked into the averaged leg is
///         avgBaseRate·(now − avgEntryTime); when base rates and entry times are correlated it drops
///         Σ nᵢ·bᵢ·tᵢ, which weightedRateTime preserves exactly. Cumulative BUY_FLOATING is the
///         production regime (compoundedAccrualBasis is Cumulative BUY_FIXED only, so its fixed leg is
///         always straight-line); Spot BUY_FIXED shares the same path.
/// @dev All members enter at RAY with the oracle index at RAY, so the floating leg is exactly zero and
///      the mark isolates the fixed leg. Fees are zero except where a test proves fee/base disjointness.
contract BucketBaseLegCovarianceTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 31536000;
    uint32 internal constant TERM = uint32(365 days);
    uint32 internal constant INTERVAL = uint32(uint256(TERM) / 24);
    uint256 internal constant N = 1_000_000_000e6; // 1e15, per swap

    /// Two-member BUY_FLOATING bucket, mirroring Utils.addSwapToBucket: lpRate == swap.baseRate (fees
    /// ride the floating leg and are zero here), both entering at RAY.
    function _floatingBucket(int256 b1, uint256 t1, int256 b2, uint256 t2) internal pure returns (Types.Bucket memory bk) {
        bk.lpNotional = 2 * N;
        bk.weightedLpRate = b1 * int256(N) + b2 * int256(N);
        bk.weightedEntryTime = t1 * N + t2 * N;
        bk.weightedInverseIndex = 2 * N; // both entryIndex == RAY
        uint256 a1 = SwapFormulas.abs(b1);
        uint256 a2 = SwapFormulas.abs(b2);
        bk.weightedRateSq = FixedPointMathLib.mulDiv(N, a1 * a1, WAD) + FixedPointMathLib.mulDiv(N, a2 * a2, WAD);
        bk.weightedRateTime = b1 * int256(N * t1) + b2 * int256(N * t2);
        bk.weightedTimeSq = N * (t1 * t1) + N * (t2 * t2);
        bk.memberCount = 2;
        bk.totalBuyerCollateral = uint256(type(int256).max);
        bk.totalPoolBacking = uint256(type(int256).max);
    }

    /// Two-member Spot BUY_FIXED bucket with per-member fees: lpRate == baseRate (banding key; fees ride
    /// separate weighted moments), all moments on baseRate — mirroring Utils.addSwapToBucket exactly.
    function _fixedBucket(int256 b1, uint256 f1, uint256 t1, int256 b2, uint256 f2, uint256 t2)
        internal pure returns (Types.Bucket memory bk)
    {
        bk = _floatingBucket(b1, t1, b2, t2);
        bk.weightedLpRate = b1 * int256(N) + b2 * int256(N);
        bk.weightedUtilFee = f1 * N + f2 * N;
        bk.weightedFeeTime = f1 * N * t1 + f2 * N * t2;
    }

    /// Generic n-member BUY_FLOATING bucket (equal notionals, all entering at RAY), mirroring
    /// Utils.addSwapToBucket for every weighted term.
    function _bucketN(int256[] memory rates, uint256[] memory times) internal pure returns (Types.Bucket memory bk) {
        uint256 m = rates.length;
        bk.lpNotional = m * N;
        for (uint256 i = 0; i < m; i++) {
            bk.weightedLpRate += rates[i] * int256(N);
            bk.weightedEntryTime += times[i] * N;
            uint256 a = SwapFormulas.abs(rates[i]);
            bk.weightedRateSq += FixedPointMathLib.mulDiv(N, a * a, WAD);
            bk.weightedRateTime += rates[i] * int256(N * times[i]);
            bk.weightedTimeSq += N * (times[i] * times[i]);
        }
        bk.weightedInverseIndex = m * N; // all entryIndex == RAY
        bk.memberCount = uint32(m);
        bk.totalBuyerCollateral = uint256(type(int256).max);
        bk.totalPoolBacking = uint256(type(int256).max);
    }

    function _exactN(int256[] memory rates, uint256[] memory times, uint256 nowTs) internal pure returns (int256 s) {
        for (uint256 i = 0; i < rates.length; i++) {
            s -= SwapFormulas.calculateSwapPayment(N, rates[i], nowTs - times[i], 0, 0);
        }
    }

    /// BUY_FLOATING accrued-only mark. compoundAccruedBase is false on this side by construction
    /// (Utils.compoundedAccrualBasis is Cumulative BUY_FIXED only) — only the linear correction can fire.
    function _accruedFloating(Types.Bucket memory bk, uint256 nowTs) internal pure returns (int256) {
        return SwapFormulas.calculateBucketUnrealizedPnL(
            bk, TERM, Types.RateType.BUY_FLOATING, int256(0), RAY, 0, Types.RateConvention.Cumulative, true, false, nowTs
        );
    }

    /// Spot BUY_FIXED accrued-only mark (straight-line base by convention).
    function _accruedFixedSpot(Types.Bucket memory bk, uint256 nowTs) internal pure returns (int256) {
        return SwapFormulas.calculateBucketUnrealizedPnL(
            bk, TERM, Types.RateType.BUY_FIXED, int256(0), RAY, 0, Types.RateConvention.SpotRate, true, false, nowTs
        );
    }

    /// Exact per-swap BUY_FLOATING accrued LP PnL: floating (zero) − Σ straight-line fixed.
    function _exactFloating(int256 b1, uint256 t1, int256 b2, uint256 t2, uint256 nowTs) internal pure returns (int256) {
        return -SwapFormulas.calculateSwapPayment(N, b1, nowTs - t1, 0, 0)
            - SwapFormulas.calculateSwapPayment(N, b2, nowTs - t2, 0, 0);
    }

    function _abs(int256 v) internal pure returns (uint256) {
        return v >= 0 ? uint256(v) : uint256(-v);
    }

    /// @notice The finding's direction: the higher base rate enters LATE, so the averaged leg overstates
    ///         the fixed accrual the LP pays — a synthetic loss no individual swap has. The correction
    ///         restores the exact per-swap sum to dust (linear ⇒ no Taylor residual).
    function test_syntheticLoss_correctionTracksExact() public {
        int256 b1 = 0.12e18; // lower rate enters early — both in band 7 (10%, 20%]
        int256 b2 = 0.18e18; // higher rate enters late
        uint256 t1 = 2_200_000_000;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 100 days;

        Types.Bucket memory bk = _floatingBucket(b1, t1, b2, t2);
        Types.Bucket memory naiveBk = _floatingBucket(b1, t1, b2, t2);
        naiveBk.memberCount = 1; // gate off ⇒ the pre-fix averaged mark

        int256 exact = _exactFloating(b1, t1, b2, t2, nowTs);
        int256 corrected = _accruedFloating(bk, nowTs);
        int256 naive = _accruedFloating(naiveBk, nowTs);

        emit log_named_int("exact per-swap LP PnL", exact);
        emit log_named_int("naive averaged error (synthetic loss)", naive - exact);
        emit log_named_int("corrected error", corrected - exact);

        uint256 naiveErr = _abs(naive - exact);
        assertGt(naiveErr, 100_000e6, "precondition: averaged base bias is material (>$100k)");
        assertLt(naive, exact, "naive understates LP PnL (the finding's synthetic loss)");
        assertLt(_abs(corrected - exact), 1_000e6, "corrected within $1k of exact");
        assertLt(_abs(corrected - exact), naiveErr / 100, "corrected error is <1% of naive error");
    }

    /// @notice Mirror correlation: higher rate enters EARLY, so the averaged leg understates the fixed
    ///         accrual and OVERSTATES LP PnL (redeem-too-much variant). Exercises the opposite sign.
    function test_overstatement_correctionSubtracts() public {
        int256 b1 = 0.18e18; // higher rate enters early
        int256 b2 = 0.12e18;
        uint256 t1 = 2_200_000_000;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 100 days;

        Types.Bucket memory bk = _floatingBucket(b1, t1, b2, t2);
        Types.Bucket memory naiveBk = _floatingBucket(b1, t1, b2, t2);
        naiveBk.memberCount = 1;

        int256 exact = _exactFloating(b1, t1, b2, t2, nowTs);
        int256 corrected = _accruedFloating(bk, nowTs);
        int256 naive = _accruedFloating(naiveBk, nowTs);

        assertGt(naive, exact, "naive overstates LP PnL when the high rate enters early");
        assertLt(corrected, naive, "correction lowers the mark toward exact");
        assertLt(_abs(corrected - exact), 1_000e6, "corrected within $1k of exact");
    }

    /// @notice Spot BUY_FIXED with heterogeneous fees AND base rates: the base correction (net-of-fee
    ///         weightedLpRate vs weightedRateTime) and the fee correction (weightedFees vs
    ///         weightedFeeTime) are disjoint and compose to the exact per-swap sum — no double count.
    function test_spotBuyFixed_baseAndFeeCorrectionsCompose() public {
        int256 b1 = 0.18e18;
        uint256 f1 = 0.03e18;
        int256 b2 = 0.12e18;
        uint256 f2 = 0.01e18;
        uint256 t1 = 2_200_000_000;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 100 days;

        Types.Bucket memory bk = _fixedBucket(b1, f1, t1, b2, f2, t2);
        Types.Bucket memory naiveBk = _fixedBucket(b1, f1, t1, b2, f2, t2);
        naiveBk.memberCount = 1;

        // exact per-swap fixed leg (LP receives): straight-line base + linear fee, per member.
        int256 exact = SwapFormulas.calculateSwapPayment(N, b1, nowTs - t1, f1, 0)
            + SwapFormulas.calculateSwapPayment(N, b2, nowTs - t2, f2, 0);
        int256 corrected = _accruedFixedSpot(bk, nowTs);
        int256 naive = _accruedFixedSpot(naiveBk, nowTs);

        emit log_named_int("spot BUY_FIXED naive error", naive - exact);
        emit log_named_int("spot BUY_FIXED corrected error", corrected - exact);

        uint256 naiveErr = _abs(naive - exact);
        assertGt(naiveErr, 100_000e6, "precondition: combined base+fee bias is material");
        assertLt(_abs(corrected - exact), 1_000e6, "base+fee corrections compose to exact within $1k");
        assertLt(_abs(corrected - exact), naiveErr / 100, "corrected error is <1% of naive error");
    }

    /// @notice Three members: the correction is a general Σ over members, not a two-body coincidence.
    ///         Monotone rate/time correlation (high rate earliest) maximizes the dropped cross-moment.
    function test_threeMembers_tracksExact() public {
        int256[] memory rates = new int256[](3);
        uint256[] memory times = new uint256[](3);
        uint256 base = 2_200_000_000;
        rates[0] = 0.19e18; times[0] = base;                 // high rate, earliest — all band 7
        rates[1] = 0.15e18; times[1] = base + INTERVAL / 2;  // mid
        rates[2] = 0.11e18; times[2] = base + INTERVAL - 1;  // low rate, latest
        uint256 nowTs = base + 120 days;

        Types.Bucket memory bk = _bucketN(rates, times);
        Types.Bucket memory naiveBk = _bucketN(rates, times);
        naiveBk.memberCount = 1;

        int256 exact = _exactN(rates, times, nowTs);
        int256 corrected = _accruedFloating(bk, nowTs);
        int256 naive = _accruedFloating(naiveBk, nowTs);

        emit log_named_int("3-member naive error", naive - exact);
        emit log_named_int("3-member corrected error", corrected - exact);

        uint256 naiveErr = _abs(naive - exact);
        assertGt(naiveErr, 100_000e6, "precondition: 3-member averaged bias is material");
        assertLt(_abs(corrected - exact), 1_000e6, "3-member corrected within $1k of exact");
        assertLt(_abs(corrected - exact), naiveErr / 100, "3-member corrected <1% of naive error");
    }

    /// @notice Negative base rate (Spot regime): the signed cross-moment arithmetic handles a
    ///         negative-rate member without sign errors.
    function test_negativeRate_signedArithmetic() public pure {
        int256 b1 = -0.05e18; // negative rate enters early (legal off-Cumulative)
        int256 b2 = 0.04e18;
        uint256 t1 = 2_200_000_000;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 100 days;

        Types.Bucket memory bk = _floatingBucket(b1, t1, b2, t2);
        int256 exact = _exactFloating(b1, t1, b2, t2, nowTs);
        int256 corrected = SwapFormulas.calculateBucketUnrealizedPnL(
            bk, TERM, Types.RateType.BUY_FLOATING, int256(0), RAY, 0, Types.RateConvention.SpotRate, true, false, nowTs
        );
        assertLt(_abs(corrected - exact), 1_000e6, "negative-rate member tracked within $1k");
    }

    /// @notice Homogeneous bucket ⇒ zero covariance ⇒ correction is dust.
    function test_homogeneous_correctionNegligible() public pure {
        int256 b = 0.15e18;
        uint256 t = 2_200_000_000 + INTERVAL;
        uint256 nowTs = t + 50 days;
        Types.Bucket memory bk = _floatingBucket(b, t, b, t);
        int256 corrected = _accruedFloating(bk, nowTs);
        int256 exact = _exactFloating(b, t, b, t, nowTs);
        assertLt(_abs(corrected - exact), 1000, "homogeneous bucket: correction is dust");
    }

    /// @notice Single-profile guard: memberCount <= 1 (BucketBoundsLib corner shape) skips the
    ///         correction — perturbing weightedRateTime must not move the mark.
    function test_singleProfile_correctionSkipped() public pure {
        int256 b1 = 0.12e18;
        int256 b2 = 0.18e18;
        uint256 t1 = 2_200_000_000;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 80 days;

        Types.Bucket memory one = _floatingBucket(b1, t1, b2, t2);
        one.memberCount = 1;
        Types.Bucket memory zeroed = _floatingBucket(b1, t1, b2, t2);
        zeroed.memberCount = 1;
        zeroed.weightedRateTime = 0;
        assertEq(_accruedFloating(one, nowTs), _accruedFloating(zeroed, nowTs), "single-profile: weightedRateTime unused");
    }

    /// @notice Scoping guard: fair mode never applies the linear correction (the full-term fixed leg
    ///         avgRate·term aggregates exactly, so correcting there would double-count). Proven by
    ///         weightedRateTime invariance in fair mode vs sensitivity in accrued mode.
    function test_scoping_correctionIsAccruedOnly() public pure {
        int256 b1 = 0.12e18;
        int256 b2 = 0.18e18;
        uint256 t1 = 2_200_000_000;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 60 days;

        Types.Bucket memory withMoment = _floatingBucket(b1, t1, b2, t2);
        Types.Bucket memory zeroed = _floatingBucket(b1, t1, b2, t2);
        zeroed.weightedRateTime = 0;

        int256 fairA = SwapFormulas.calculateBucketUnrealizedPnL(
            withMoment, TERM, Types.RateType.BUY_FLOATING, int256(0.05e18), RAY, 0, Types.RateConvention.Cumulative, false, false, nowTs
        );
        int256 fairB = SwapFormulas.calculateBucketUnrealizedPnL(
            zeroed, TERM, Types.RateType.BUY_FLOATING, int256(0.05e18), RAY, 0, Types.RateConvention.Cumulative, false, false, nowTs
        );
        assertEq(fairA, fairB, "fair mode must not read weightedRateTime");
        assertTrue(_accruedFloating(withMoment, nowTs) != _accruedFloating(zeroed, nowTs), "accrued mode applies the correction");
    }

    /// @notice Fuzz: within one rate band and one bucket interval the corrected mark tracks the exact
    ///         per-swap sum to dust across rates, entry times, and valuation instants.
    function testFuzz_correctionTracksExact(uint256 seed) public pure {
        int256 b1 = int256(bound(uint256(keccak256(abi.encode(seed, 1))), 0.101e18, 0.20e18)); // band 7
        int256 b2 = int256(bound(uint256(keccak256(abi.encode(seed, 2))), 0.101e18, 0.20e18));
        uint256 base = 2_200_000_000;
        uint256 t1 = base + bound(uint256(keccak256(abi.encode(seed, 3))), 0, INTERVAL - 1);
        uint256 t2 = base + bound(uint256(keccak256(abi.encode(seed, 4))), 0, INTERVAL - 1);
        uint256 nowTs = base + INTERVAL + bound(uint256(keccak256(abi.encode(seed, 5))), 1 days, TERM - INTERVAL - 1 days);

        Types.Bucket memory bk = _floatingBucket(b1, t1, b2, t2);
        int256 exact = _exactFloating(b1, t1, b2, t2, nowTs);
        int256 corrected = _accruedFloating(bk, nowTs);
        assertLt(_abs(corrected - exact), 1_000e6, "corrected tracks exact within $1k across the band");
    }
}
