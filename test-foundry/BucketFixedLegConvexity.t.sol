// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/// @title BucketFixedLegConvexityTest
/// @notice Pins the second-order convexity correction in calculateBucketUnrealizedPnL against the exact
///         per-swap accrued fixed-leg sum for Cumulative BUY_FIXED buckets. The compounded fixed leg is
///         exp-nonlinear in (baseRate, entryTime); the uncorrected bucket average drops their covariance,
///         so two same-bucket swaps whose per-swap accruals sum to ~0 mark at a large false loss. Both
///         swaps share one entry index here so the floating leg is exactly zero and the fixed-leg
///         correction is measured in isolation.
contract BucketFixedLegConvexityTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 31536000;
    uint32 internal constant TERM = uint32(365 days);
    uint32 internal constant INTERVAL = uint32(uint256(TERM) / 24);
    uint256 internal constant N = 1_000_000_000e6; // 1e15, per swap

    /// full-tenor compounded-equivalent (bumped) quote for a continuous rate, T = YEAR ⇒ exp(r) − 1
    function _bumped(int256 ccRate) internal pure returns (int256) {
        int256 growth = FixedPointMathLib.expWad((ccRate * int256(uint256(TERM))) / int256(YEAR)) - int256(WAD);
        return (growth * int256(YEAR)) / int256(uint256(TERM));
    }

    /// Build a two-member Cumulative BUY_FIXED bucket, mirroring Utils.addSwapToBucket (fees = 0, both
    /// entering at RAY so the floating leg vanishes). Rates/entry-times differ to create the covariance.
    function _bucket(int256 b1, uint256 t1, int256 b2, uint256 t2) internal pure returns (Types.Bucket memory bk) {
        bk.lpNotional = 2 * N;
        bk.weightedLpRate = b1 * int256(N) + b2 * int256(N); // swapRate == baseRate (fees 0)
        bk.weightedEntryTime = t1 * N + t2 * N;
        bk.weightedInverseIndex = FixedPointMathLib.mulDiv(N, RAY, RAY) * 2; // both entryIndex == RAY
        uint256 a1 = SwapFormulas.abs(b1);
        uint256 a2 = SwapFormulas.abs(b2);
        bk.weightedRateSq = FixedPointMathLib.mulDiv(N, a1 * a1, WAD) + FixedPointMathLib.mulDiv(N, a2 * a2, WAD);
        bk.weightedRateTime = b1 * int256(N * t1) + b2 * int256(N * t2);
        bk.weightedTimeSq = N * (t1 * t1) + N * (t2 * t2);
        bk.memberCount = 2;
        bk.totalBuyerCollateral = uint256(type(int256).max);
        bk.totalPoolBacking = uint256(type(int256).max);
    }

    function _bucketPnL(Types.Bucket memory bk, uint256 nowTs) internal pure returns (int256) {
        return SwapFormulas.calculateBucketUnrealizedPnL(
            bk, TERM, Types.RateType.BUY_FIXED, int256(0), RAY, 0, Types.RateConvention.Cumulative, true, true, nowTs
        );
    }

    /// Fair-mode mark with compoundAccruedBase = true — the exact call PoolInternalsLib's vesting
    /// marginal-MtM makes (accruedOnly = false). projectedRate is a non-negative Cumulative floating rate.
    function _fairPnL(Types.Bucket memory bk, uint256 nowTs) internal pure returns (int256) {
        return SwapFormulas.calculateBucketUnrealizedPnL(
            bk, TERM, Types.RateType.BUY_FIXED, int256(0.10e18), RAY, 0, Types.RateConvention.Cumulative, false, true, nowTs
        );
    }

    /// exact per-swap accrued fixed leg (floating is zero: entry index == oracle index == RAY)
    function _exact(int256 b1, uint256 t1, int256 b2, uint256 t2, uint256 nowTs) internal pure returns (int256) {
        return SwapFormulas.accruedFixedLeg(N, b1, 0, 0, nowTs - t1, TERM, true)
            + SwapFormulas.accruedFixedLeg(N, b2, 0, 0, nowTs - t2, TERM, true);
    }

    /// uncorrected bucket average: one average rate accrued over one average elapsed
    function _naive(int256 b1, uint256 t1, int256 b2, uint256 t2, uint256 nowTs) internal pure returns (int256) {
        int256 avgB = (b1 + b2) / 2;
        uint256 avgT = (t1 + t2) / 2;
        return SwapFormulas.accruedFixedLeg(2 * N, avgB, 0, 0, nowTs - avgT, TERM, true);
    }

    /// @notice The production PoC configuration: 15% and 10% continuous, ~15.2 days apart, valued where
    ///         each swap's exact accrued fixed leg coincides. Naive marks a ~$1.24M false loss; the
    ///         corrected mark tracks the exact per-swap sum to within a few dollars.
    function test_poc_correctionRemovesFalseLoss() public {
        int256 b1 = _bumped(0.15e18);
        int256 b2 = _bumped(0.10e18);
        uint256 base = 2_200_000_000;
        uint256 t1 = base + INTERVAL - (base % INTERVAL);
        uint256 t2 = t1 + INTERVAL - 1;
        // attackTime: secondRemaining = r0·(t2−t1)/(r0−r1); now = t2 + TERM − secondRemaining
        uint256 secondRemaining = FixedPointMathLib.mulDiv(0.15e18, t2 - t1, 0.15e18 - 0.10e18);
        uint256 nowTs = t2 + TERM - secondRemaining;

        Types.Bucket memory bk = _bucket(b1, t1, b2, t2);
        int256 exact = _exact(b1, t1, b2, t2, nowTs);
        int256 naive = _naive(b1, t1, b2, t2, nowTs);
        int256 corrected = _bucketPnL(bk, nowTs);

        emit log_named_int("exact per-swap fixed leg", exact);
        emit log_named_int("naive aggregate error", naive - exact);
        emit log_named_int("corrected aggregate error", corrected - exact);

        // Naive understates by > $1M; correction must recover essentially all of it.
        assertGt(naive - exact < 0 ? -(naive - exact) : naive - exact, 1_000_000e6, "precondition: large naive error");
        uint256 corrErr = corrected >= exact ? uint256(corrected - exact) : uint256(exact - corrected);
        assertLt(corrErr, 1_000e6, "corrected within $1k of exact");
        // And strictly better than naive.
        uint256 naiveErr = naive >= exact ? uint256(naive - exact) : uint256(exact - naive);
        assertLt(corrErr, naiveErr / 100, "corrected error is <1% of naive error");
    }

    /// @notice Homogeneous bucket (identical rate and entry time): zero covariance ⇒ the correction is
    ///         negligible (a few wei of moment-reconstruction rounding), so the mark matches the exact
    ///         per-swap sum.
    function test_homogeneous_correctionNegligible() public pure {
        int256 b = _bumped(0.12e18);
        uint256 t = 2_200_000_000 + INTERVAL;
        uint256 nowTs = t + 10 days;
        Types.Bucket memory bk = _bucket(b, t, b, t);
        int256 corrected = _bucketPnL(bk, nowTs);
        int256 exact = _exact(b, t, b, t, nowTs);
        uint256 err = corrected >= exact ? uint256(corrected - exact) : uint256(exact - corrected);
        assertLt(err, 1000, "homogeneous bucket: correction is dust");
    }

    /// @notice Scoping guard: the convexity correction applies ONLY in accrued-only mode. Fair-mode
    ///         marks value the fixed leg straight-line (getPoolSharePrice) and must not read the moment
    ///         fields — otherwise the vesting marginal-MtM desyncs from getPoolSharePrice's fair basis and
    ///         reopens an early-exit/liquidation share-price jump. Proven by toggling the moments: fair
    ///         mode is invariant to them; accrued mode is not. A dropped `accruedOnly` gate fails here.
    function test_scoping_correctionIsAccruedOnly() public pure {
        int256 b1 = _bumped(0.15e18);
        int256 b2 = _bumped(0.10e18);
        uint256 base = 2_200_000_000;
        uint256 t1 = base + INTERVAL;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 20 days;

        Types.Bucket memory withMoments = _bucket(b1, t1, b2, t2); // memberCount 2, moments populated
        Types.Bucket memory zeroed = _bucket(b1, t1, b2, t2); // independent copy
        zeroed.weightedRateSq = 0;
        zeroed.weightedRateTime = 0;
        zeroed.weightedTimeSq = 0;

        // Fair mode: identical whether or not the moments are populated ⇒ correction did not fire.
        assertEq(_fairPnL(withMoments, nowTs), _fairPnL(zeroed, nowTs), "fair mode must not apply the correction");
        // Accrued mode: the moments change the mark ⇒ correction fired.
        assertTrue(_bucketPnL(withMoments, nowTs) != _bucketPnL(zeroed, nowTs), "accrued mode must apply the correction");
    }

    /// @notice The memberCount gate: a single-profile bucket (memberCount <= 1, as BucketBoundsLib's
    ///         corner valuations construct) skips the correction entirely, so corner values — and hence
    ///         the conservative bounds — are byte-identical to the uncorrected aggregate.
    function test_singleProfile_correctionSkippedExactly() public pure {
        int256 b1 = _bumped(0.15e18);
        int256 b2 = _bumped(0.10e18);
        uint256 base = 2_200_000_000;
        uint256 t1 = base + INTERVAL;
        uint256 t2 = t1 + INTERVAL - 1;
        uint256 nowTs = t1 + 100 days;
        Types.Bucket memory bk = _bucket(b1, t1, b2, t2);
        bk.memberCount = 1; // BucketBoundsLib syn corners carry memberCount 0/1
        int256 corrected = _bucketPnL(bk, nowTs);
        int256 naive = _naive(b1, t1, b2, t2, nowTs);
        assertEq(corrected, naive, "single-profile: correction skipped, equals uncorrected aggregate");
    }

    /// @notice Fuzz: for members inside one rate band and one bucket interval, the corrected mark must
    ///         never be materially worse than the naive mark, and typically far better.
    function testFuzz_correctionNeverMateriallyWorse(uint256 seed) public pure {
        // two continuous rates in (0%, 20%], entry times within one interval, valuation mid-life
        int256 r1 = int256(bound(uint256(keccak256(abi.encode(seed, 1))), 0.001e18, 0.20e18));
        int256 r2 = int256(bound(uint256(keccak256(abi.encode(seed, 2))), 0.001e18, 0.20e18));
        int256 b1 = _bumped(r1);
        int256 b2 = _bumped(r2);
        uint256 base = 2_200_000_000;
        uint256 t1 = base + bound(uint256(keccak256(abi.encode(seed, 3))), 0, INTERVAL - 1);
        uint256 t2 = base + bound(uint256(keccak256(abi.encode(seed, 4))), 0, INTERVAL - 1);
        uint256 nowTs = base + INTERVAL + bound(uint256(keccak256(abi.encode(seed, 5))), 1 days, TERM - INTERVAL - 1 days);

        Types.Bucket memory bk = _bucket(b1, t1, b2, t2);
        int256 exact = _exact(b1, t1, b2, t2, nowTs);
        int256 naive = _naive(b1, t1, b2, t2, nowTs);
        int256 corrected = _bucketPnL(bk, nowTs);

        uint256 naiveErr = naive >= exact ? uint256(naive - exact) : uint256(exact - naive);
        uint256 corrErr = corrected >= exact ? uint256(corrected - exact) : uint256(exact - corrected);

        // Allow a small slack for the residual second-order-of-second-order term (worst observed ~$14k
        // on a full 10pp band); never allow the correction to blow up beyond naive + slack.
        assertLe(corrErr, naiveErr + 20_000e6, "corrected must not be materially worse than naive");
    }
}
