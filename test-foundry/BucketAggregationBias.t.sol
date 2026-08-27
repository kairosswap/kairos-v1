// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "forge-std/console.sol";
import "../contracts/lib/SwapFormulas.sol";
import { Types } from "../contracts/interfaces/Types.sol";

/// @notice Quantifies the LP share-price bias from harmonic-mean bucket aggregation under
///         the worst-case parameters still permitted by E729 (bucketInterval ≤ swapTerm/24).
///
///         The bias is the difference between:
///           • Σ per-swap MtM using the correct per-swap deriveRateFromIndex math
///           • Bucket-aggregate MtM using harmonic-mean of entry indices (current code)
///
///         By construction harmonic-mean is algebraically exact for `Cumulative` convention
///         (zero bias). For `SpotRate` and `SpotCompoundRate` it produces a bounded overstatement.
///         This test pins the dollar magnitude in pathological-but-legal scenarios so the
///         security ceiling is visible and regression-protected.
contract BucketAggregationBiasTest is Test {
    uint256 constant WAD = 1e18;
    int256 constant WAD_INT = 1e18;
    uint256 constant SECONDS_IN_YEAR = 31536000;
    uint256 constant INITIAL_INDEX = 1e27;

    /// @notice Compute the harmonic mean of (notional-weighted) entry indices.
    ///         Mirrors how the current bucket stores and recovers the aggregate.
    function _harmonicMean(uint256[] memory indices, uint256[] memory notionals)
        internal
        pure
        returns (uint256 avgIndex, uint256 totalNotional)
    {
        uint256 acc;
        for (uint256 i = 0; i < indices.length; i++) {
            totalNotional += notionals[i];
            acc += (notionals[i] * INITIAL_INDEX) / indices[i];
        }
        avgIndex = (totalNotional * INITIAL_INDEX) / acc;
    }

    /// @notice Sum per-swap payments computed using the correct per-swap derivation,
    ///         return the total as an int256 (can be negative for rate decreases).
    function _sumPerSwapPayments(
        uint256[] memory indices,
        uint256[] memory notionals,
        uint256 closingIndex,
        uint256 elapsed,
        Types.RateConvention convention
    ) internal pure returns (int256 totalPayment) {
        for (uint256 i = 0; i < indices.length; i++) {
            int256 rate = SwapFormulas.deriveRateFromIndex(indices[i], closingIndex, elapsed, convention);
            // payment = notional × rate × elapsed / YEAR / WAD (rate is annualized, in WAD)
            int256 notionalInt = int256(notionals[i]);
            int256 absPayment = (notionalInt * (rate < 0 ? -rate : rate) * int256(elapsed)) /
                int256(SECONDS_IN_YEAR) / int256(WAD);
            totalPayment += rate < 0 ? -absPayment : absPayment;
        }
    }

    /// @notice Compute the bucket-aggregate payment using harmonic-mean-derived rate.
    ///         Mirrors calculateBucketUnrealizedPnL's rate derivation.
    function _bucketPayment(
        uint256[] memory indices,
        uint256[] memory notionals,
        uint256 closingIndex,
        uint256 elapsed,
        Types.RateConvention convention
    ) internal pure returns (int256) {
        (uint256 avgIndex, uint256 totalNotional) = _harmonicMean(indices, notionals);
        int256 rate = SwapFormulas.deriveRateFromIndex(avgIndex, closingIndex, elapsed, convention);
        int256 absPayment = (int256(totalNotional) * (rate < 0 ? -rate : rate) * int256(elapsed)) /
            int256(SECONDS_IN_YEAR) / int256(WAD);
        return rate < 0 ? -absPayment : absPayment;
    }

    /// @notice Cumulative convention: harmonic mean is algebraically exact. Bias is zero
    ///         regardless of entry-index spread within the bucket.
    function test_cumulative_zeroBias() public pure {
        // Build a bucket with 2 swaps at the extremes of a bucketInterval (worst case spread)
        // under the max allowed ratio: bucketInterval = swapTerm/24.
        //
        // swapTerm = 90 days, bucketInterval = 3.75 days, rate context ≈ 10% sustained.
        // Swap A enters at start of bucket. Swap B enters 3.75 days later at higher index.
        int256 yearInt = int256(SECONDS_IN_YEAR);
        uint256 swapTerm = 90 days;
        uint256 bucketInterval = swapTerm / 24;

        int256 crtA = int256(0.05e18) * yearInt;              // mid-market accrual
        int256 crtB = crtA + int256(0.10e18) * int256(bucketInterval);
        int256 crtClose = crtB + int256(0.10e18) * int256(swapTerm);

        uint256[] memory indices = new uint256[](2);
        uint256[] memory notionals = new uint256[](2);
        indices[0] = SwapFormulas.indexFromCumulativeRateTime(crtA);
        indices[1] = SwapFormulas.indexFromCumulativeRateTime(crtB);
        notionals[0] = 5_000_000 * 1e6;                         // $5M USDC
        notionals[1] = 5_000_000 * 1e6;                         // $5M USDC

        uint256 closingIdx = SwapFormulas.indexFromCumulativeRateTime(crtClose);

        int256 sumPer = _sumPerSwapPayments(indices, notionals, closingIdx, swapTerm, Types.RateConvention.Cumulative);
        int256 bucket = _bucketPayment(indices, notionals, closingIdx, swapTerm, Types.RateConvention.Cumulative);

        int256 bias = bucket - sumPer;
        console.log("=== Cumulative convention (exact) ===");
        console.log("Per-swap sum (USDC 6-dec):", uint256(sumPer));
        console.log("Bucket aggregate (USDC 6-dec):", uint256(bucket));
        console.log("Bias (should be 0):", uint256(bias >= 0 ? bias : -bias));

        assertApproxEqAbs(bias, 0, 1, "Cumulative harmonic mean is exact (within rounding)");
    }

    /// @notice SpotRate convention under E729 worst-case: bucketInterval = swapTerm/24.
    ///         Two swaps at bucket extremes, $5M each, 90-day term, ~10% rate.
    ///         Quantify the bucket-vs-per-swap gap in dollars.
    function test_spotRate_worstCaseE729() public pure {
        int256 yearInt = int256(SECONDS_IN_YEAR);
        uint256 swapTerm = 90 days;
        uint256 bucketInterval = swapTerm / 24;

        // Oracle assumed mid-life: 1 year's accrual at ~8% before any swap opens.
        int256 crtA = int256(0.08e18) * yearInt;
        // B opens bucketInterval later during ~10% sustained rate.
        int256 crtB = crtA + int256(0.10e18) * int256(bucketInterval);
        // Close: 90 days later at ~10% sustained.
        int256 crtClose = crtB + int256(0.10e18) * int256(swapTerm);

        uint256[] memory indices = new uint256[](2);
        uint256[] memory notionals = new uint256[](2);
        indices[0] = SwapFormulas.indexFromCumulativeRateTime(crtA);
        indices[1] = SwapFormulas.indexFromCumulativeRateTime(crtB);
        notionals[0] = 5_000_000 * 1e6;
        notionals[1] = 5_000_000 * 1e6;

        uint256 closingIdx = SwapFormulas.indexFromCumulativeRateTime(crtClose);

        int256 sumPer = _sumPerSwapPayments(indices, notionals, closingIdx, swapTerm, Types.RateConvention.SpotRate);
        int256 bucket = _bucketPayment(indices, notionals, closingIdx, swapTerm, Types.RateConvention.SpotRate);

        int256 bias = bucket - sumPer;
        uint256 biasAbs = uint256(bias >= 0 ? bias : -bias);

        console.log("=== SpotRate: worst-case E729 (bucketInterval = swapTerm/24) ===");
        console.log("$10M total notional, 90-day term, ~10% sustained");
        console.log("Per-swap sum (USDC 6-dec):     ", uint256(sumPer));
        console.log("Bucket aggregate (USDC 6-dec): ", uint256(bucket));
        console.log("Bias (cents):                  ", biasAbs);
        console.log("Bias as fraction of notional (1e-9):", (biasAbs * 1e9) / 10_000_000e6);

        // Bucket over-states floating payment (bias ≥ 0).
        assertGe(bias, 0, "bucket should over-state vs per-swap");

        // Theoretical bound from formula: N × ε²/4 where ε = rate × bucketInterval/YEAR.
        // For ε = 0.10 × (90/24)/365 = 0.001027, ε²/4 ≈ 2.64e-7.
        // Max bias = $10M × 2.64e-7 ≈ $2.64 ≈ 2,640,000 wei (in 6-dec USDC units).
        assertLt(biasAbs, 3_000_000, "bias < $3 at E729 worst-case");
    }

    /// @notice SpotCompoundRate convention under E729 worst-case.
    function test_spotCompoundRate_worstCaseE729() public pure {
        int256 yearInt = int256(SECONDS_IN_YEAR);
        uint256 swapTerm = 90 days;
        uint256 bucketInterval = swapTerm / 24;

        int256 crtA = int256(0.08e18) * yearInt;
        int256 crtB = crtA + int256(0.10e18) * int256(bucketInterval);
        int256 crtClose = crtB + int256(0.10e18) * int256(swapTerm);

        uint256[] memory indices = new uint256[](2);
        uint256[] memory notionals = new uint256[](2);
        indices[0] = SwapFormulas.indexFromCumulativeRateTimeCompound(crtA);
        indices[1] = SwapFormulas.indexFromCumulativeRateTimeCompound(crtB);
        notionals[0] = 5_000_000 * 1e6;
        notionals[1] = 5_000_000 * 1e6;

        uint256 closingIdx = SwapFormulas.indexFromCumulativeRateTimeCompound(crtClose);

        int256 sumPer = _sumPerSwapPayments(indices, notionals, closingIdx, swapTerm, Types.RateConvention.SpotCompoundRate);
        int256 bucket = _bucketPayment(indices, notionals, closingIdx, swapTerm, Types.RateConvention.SpotCompoundRate);

        int256 bias = bucket - sumPer;
        uint256 biasAbs = uint256(bias >= 0 ? bias : -bias);

        console.log("=== SpotCompoundRate: worst-case E729 ===");
        console.log("$10M total notional, 90-day term, ~10% sustained");
        console.log("Per-swap sum (USDC 6-dec):     ", uint256(sumPer));
        console.log("Bucket aggregate (USDC 6-dec): ", uint256(bucket));
        console.log("Bias (cents):                  ", biasAbs);

        // Bucket over-states floating payment (bias ≥ 0).
        assertGe(bias, 0, "bucket should over-state vs per-swap");
        assertLt(biasAbs, 5_000_000, "bias < $5 at E729 worst-case (extra slack for lnWad/expWad)");
    }

    /// @notice Pathological-but-legal: 20% rate, 10× leverage conceptually applied via swap sizing.
    ///         Here we simulate by using larger notional + higher rates while respecting E729.
    function test_spotRate_pathologicalLegalParams() public pure {
        int256 yearInt = int256(SECONDS_IN_YEAR);
        uint256 swapTerm = 30 days;
        uint256 bucketInterval = swapTerm / 24;

        // 20% sustained rate environment — stress scenario
        int256 crtA = int256(0.50e18) * yearInt; // 2.5y at 20%
        int256 crtB = crtA + int256(0.20e18) * int256(bucketInterval);
        int256 crtClose = crtB + int256(0.20e18) * int256(swapTerm);

        uint256[] memory indices = new uint256[](2);
        uint256[] memory notionals = new uint256[](2);
        indices[0] = SwapFormulas.indexFromCumulativeRateTime(crtA);
        indices[1] = SwapFormulas.indexFromCumulativeRateTime(crtB);
        // $50M each = $100M total notional
        notionals[0] = 50_000_000 * 1e6;
        notionals[1] = 50_000_000 * 1e6;

        uint256 closingIdx = SwapFormulas.indexFromCumulativeRateTime(crtClose);

        int256 sumPer = _sumPerSwapPayments(indices, notionals, closingIdx, swapTerm, Types.RateConvention.SpotRate);
        int256 bucket = _bucketPayment(indices, notionals, closingIdx, swapTerm, Types.RateConvention.SpotRate);

        int256 bias = bucket - sumPer;
        uint256 biasAbs = uint256(bias >= 0 ? bias : -bias);

        console.log("=== SpotRate: pathological (20% rate, $100M notional, 30d term) ===");
        console.log("Per-swap sum (USDC 6-dec):     ", uint256(sumPer));
        console.log("Bucket aggregate (USDC 6-dec): ", uint256(bucket));
        console.log("Bias (cents):                  ", biasAbs);
        console.log("Annualized as bps of notional: ", (biasAbs * 365 * 10000) / (30 * 100_000_000e6));

        assertGe(bias, 0, "bucket over-states vs per-swap");

        // Cap: even at pathological params, bias stays bounded
        assertLt(biasAbs, 50_000_000, "bias < $50 even at 20% rate, $100M notional, 30d term");
    }

    /// @notice 1-year swap term under E729 worst case. This is the "natural" annualized view —
    ///         bias amounts equal annualized figures since the term itself is one year.
    function test_spotRate_365DayTerm() public pure {
        int256 yearInt = int256(SECONDS_IN_YEAR);
        uint256 swapTerm = 365 days;
        uint256 bucketInterval = swapTerm / 24; // ~15.21 days, max allowed under E729

        int256 crtA = int256(0.08e18) * yearInt;
        int256 crtB = crtA + int256(0.10e18) * int256(bucketInterval);
        int256 crtClose = crtB + int256(0.10e18) * int256(swapTerm);

        uint256[] memory indices = new uint256[](2);
        uint256[] memory notionals = new uint256[](2);
        indices[0] = SwapFormulas.indexFromCumulativeRateTime(crtA);
        indices[1] = SwapFormulas.indexFromCumulativeRateTime(crtB);
        notionals[0] = 5_000_000 * 1e6;
        notionals[1] = 5_000_000 * 1e6;

        uint256 closingIdx = SwapFormulas.indexFromCumulativeRateTime(crtClose);

        int256 sumPer = _sumPerSwapPayments(indices, notionals, closingIdx, swapTerm, Types.RateConvention.SpotRate);
        int256 bucket = _bucketPayment(indices, notionals, closingIdx, swapTerm, Types.RateConvention.SpotRate);

        int256 bias = bucket - sumPer;
        uint256 biasAbs = uint256(bias >= 0 ? bias : -bias);

        console.log("=== SpotRate: 365-day term, E729 worst case ===");
        console.log("$10M total notional, 1-year term, ~10% sustained");
        console.log("Per-swap sum (USDC 6-dec):     ", uint256(sumPer));
        console.log("Bucket aggregate (USDC 6-dec): ", uint256(bucket));
        console.log("Bias (USDC 6-dec):             ", biasAbs);
        console.log("Bias in dollars (approx):      ", biasAbs / 1e6);
        console.log("Annualized bps of notional:    ", (biasAbs * 10000) / 10_000_000e6);

        assertGe(bias, 0, "bucket over-states vs per-swap");
        // Worst-case bound for 365-day term at 10% rate, E729 cap:
        // ε = rate × bucketInterval/YEAR = 0.10 × 15.21/365 ≈ 0.00417
        // ε²/4 ≈ 4.34e-6, applied to $10M notional ≈ $43 of bias.
        assertLt(biasAbs, 50_000_000, "bias < $50 for $10M / 1-year / 10% at E729 worst case");
    }

    /// @notice Pathological 365-day: 20% sustained rate, $100M notional, E729 worst-case bucketInterval.
    ///         Shows the absolute worst case an attacker could ever face on a 1-year market.
    function test_spotRate_365Day_pathological() public pure {
        int256 yearInt = int256(SECONDS_IN_YEAR);
        uint256 swapTerm = 365 days;
        uint256 bucketInterval = swapTerm / 24;

        int256 crtA = int256(0.50e18) * yearInt;
        int256 crtB = crtA + int256(0.20e18) * int256(bucketInterval);
        int256 crtClose = crtB + int256(0.20e18) * int256(swapTerm);

        uint256[] memory indices = new uint256[](2);
        uint256[] memory notionals = new uint256[](2);
        indices[0] = SwapFormulas.indexFromCumulativeRateTime(crtA);
        indices[1] = SwapFormulas.indexFromCumulativeRateTime(crtB);
        notionals[0] = 50_000_000 * 1e6;
        notionals[1] = 50_000_000 * 1e6;

        uint256 closingIdx = SwapFormulas.indexFromCumulativeRateTime(crtClose);

        int256 sumPer = _sumPerSwapPayments(indices, notionals, closingIdx, swapTerm, Types.RateConvention.SpotRate);
        int256 bucket = _bucketPayment(indices, notionals, closingIdx, swapTerm, Types.RateConvention.SpotRate);

        int256 bias = bucket - sumPer;
        uint256 biasAbs = uint256(bias >= 0 ? bias : -bias);

        console.log("=== SpotRate: 365-day pathological (20% rate, $100M notional) ===");
        console.log("Per-swap sum (USDC 6-dec):     ", uint256(sumPer));
        console.log("Bucket aggregate (USDC 6-dec): ", uint256(bucket));
        console.log("Bias in dollars (approx):      ", biasAbs / 1e6);
        console.log("Annualized bps of notional:    ", (biasAbs * 10000) / 100_000_000e6);

        assertGe(bias, 0, "bucket over-states vs per-swap");
        assertLt(biasAbs, 2_000_000_000, "bias < $2,000 even at worst pathological params");
    }

    /// @notice Verify E729 is actually binding: without the cap, bias explodes.
    ///         This test uses bucketInterval = swapTerm (the old max) for comparison only.
    function test_withoutE729_biasExplodes() public pure {
        int256 yearInt = int256(SECONDS_IN_YEAR);
        uint256 swapTerm = 90 days;
        // Imagine E729 didn't exist and bucketInterval = swapTerm (the old max).
        uint256 bucketInterval = swapTerm;

        int256 crtA = int256(0.08e18) * yearInt;
        int256 crtB = crtA + int256(0.10e18) * int256(bucketInterval);
        int256 crtClose = crtB + int256(0.10e18) * int256(swapTerm);

        uint256[] memory indices = new uint256[](2);
        uint256[] memory notionals = new uint256[](2);
        indices[0] = SwapFormulas.indexFromCumulativeRateTime(crtA);
        indices[1] = SwapFormulas.indexFromCumulativeRateTime(crtB);
        notionals[0] = 5_000_000 * 1e6;
        notionals[1] = 5_000_000 * 1e6;

        uint256 closingIdx = SwapFormulas.indexFromCumulativeRateTime(crtClose);

        int256 sumPer = _sumPerSwapPayments(indices, notionals, closingIdx, swapTerm, Types.RateConvention.SpotRate);
        int256 bucket = _bucketPayment(indices, notionals, closingIdx, swapTerm, Types.RateConvention.SpotRate);

        int256 bias = bucket - sumPer;
        uint256 biasAbs = uint256(bias >= 0 ? bias : -bias);

        console.log("=== Without E729 (bucketInterval = swapTerm, old worst case) ===");
        console.log("$10M total notional, 90-day term, ~10% sustained");
        console.log("Bias (cents):                  ", biasAbs);

        // Without the cap, bias is ~576× larger (quadratic in bucketInterval/swapTerm)
        // than the E729-capped case. Demonstrates why the cap matters.
        assertGt(biasAbs, 500_000_000, "uncapped bias > $500 - E729 reduces this by ~576x");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Compounded fixed-leg aggregation (accrued-only basis on Cumulative BUY_FIXED)
    //
    // The accrued-only mark compounds the bucket's AVERAGE bumped rate over the AVERAGE
    // elapsed time (calculateBucketUnrealizedPnL with compoundAccruedBase), while the
    // per-swap basis compounds each swap individually. (1+y)^(t/T) is concave in y and
    // convex in t, so intra-bucket dispersion biases the aggregate:
    //   • rate dispersion   → bucket OVER-states Σ per-swap (inflates accrued-only, the
    //     direction that can trip the forceDeallocate liquidation-gap guard), and
    //   • entry-time spread → bucket UNDER-states (opposite sign, partially offsetting).
    // Both are second-order in the spread (vs the first-order chord bias the compounded
    // basis removed) and transient — each settlement writes the bucket back to truth.
    // ─────────────────────────────────────────────────────────────────────────

    /// Mirrors the bucket path: compound the notional-weighted average rate at the
    /// notional-weighted average elapsed (floor divisions as in calculateBucketUnrealizedPnL).
    function _bucketCompoundedFixed(
        uint256[] memory notionals,
        int256[] memory rates,
        uint256[] memory elapseds,
        uint256 term
    ) internal pure returns (int256 bucketLeg, int256 perSwapSum) {
        uint256 totalNotional;
        int256 weightedRate;
        uint256 weightedElapsed;
        for (uint256 i = 0; i < notionals.length; i++) {
            totalNotional += notionals[i];
            weightedRate += rates[i] * int256(notionals[i]);
            weightedElapsed += elapseds[i] * notionals[i];
            perSwapSum += SwapFormulas.accruedFixedLeg(notionals[i], rates[i], 0, 0, elapseds[i], term, true);
        }
        bucketLeg = SwapFormulas.accruedFixedLeg(
            totalNotional,
            weightedRate / int256(totalNotional),
            0,
            0,
            weightedElapsed / totalNotional,
            term,
            true
        );
    }

    /// @notice Rate dispersion at a pathological-but-legal extreme: 1% and 10% bumped quotes
    ///         land in the SAME bucket (the 30d tenor quote moved 9 points within one
    ///         bucketInterval), $5M each, 90-day term, valued at half-term (max curvature).
    function test_compoundedFixedLeg_rateDispersionBias() public pure {
        uint256 swapTerm = 90 days;
        uint256[] memory notionals = new uint256[](2);
        int256[] memory rates = new int256[](2);
        uint256[] memory elapseds = new uint256[](2);
        notionals[0] = 5_000_000e6;
        notionals[1] = 5_000_000e6;
        rates[0] = 0.01e18;
        rates[1] = 0.10e18;
        elapseds[0] = swapTerm / 2; // identical elapsed isolates the rate-dispersion term
        elapseds[1] = swapTerm / 2;

        (int256 bucket, int256 sumPer) = _bucketCompoundedFixed(notionals, rates, elapseds, swapTerm);
        int256 bias = bucket - sumPer;

        console.log("=== Compounded fixed leg: 1%/10% rate dispersion, half-term ===");
        console.log("Per-swap sum (USDC 6-dec):     ", uint256(sumPer));
        console.log("Bucket aggregate (USDC 6-dec): ", uint256(bucket));
        console.log("Bias (USDC 6-dec):             ", uint256(bias >= 0 ? bias : -bias));

        // Concavity in the rate: bucket over-states the accrued fixed leg.
        assertGt(bias, 0, "rate dispersion: bucket must over-state (concave in y)");
        // Jensen bound: |f''|/2 x Var(y) with y = B x T/YEAR. Spread 9pts over 90d gives
        // Var(y) ~ 1.23e-4, |f''| ~ 1/4 => ~1.5e-5 of notional ~ $154 on $10M.
        assertLt(bias, int256(uint256(250e6)), "bias bounded ~ $250 at 9-point intra-bucket spread");
    }

    /// @notice Entry-time dispersion at the E729 worst case (bucketInterval = swapTerm/24):
    ///         same 5% quote, entries at the two edges of one bucket, valued mid-term.
    function test_compoundedFixedLeg_entryTimeDispersionBias() public pure {
        uint256 swapTerm = 90 days;
        uint256 bucketInterval = swapTerm / 24;
        uint256[] memory notionals = new uint256[](2);
        int256[] memory rates = new int256[](2);
        uint256[] memory elapseds = new uint256[](2);
        notionals[0] = 5_000_000e6;
        notionals[1] = 5_000_000e6;
        rates[0] = 0.05e18;
        rates[1] = 0.05e18;
        elapseds[0] = swapTerm / 2 + bucketInterval / 2; // entered at bucket start
        elapseds[1] = swapTerm / 2 - bucketInterval / 2; // entered at bucket end

        (int256 bucket, int256 sumPer) = _bucketCompoundedFixed(notionals, rates, elapseds, swapTerm);
        int256 bias = bucket - sumPer;

        console.log("=== Compounded fixed leg: entry-time spread, E729 worst case ===");
        console.log("Per-swap sum (USDC 6-dec):     ", uint256(sumPer));
        console.log("Bucket aggregate (USDC 6-dec): ", uint256(bucket));
        int256 biasAbs = bias >= 0 ? bias : -bias;
        console.log("Bias (USDC 6-dec):             ", uint256(biasAbs));

        // Convexity in elapsed: bucket under-states the accrued fixed leg (bias <= 0), and the
        // magnitude is dust: (r/YEAR)^2/2 x Var(t) ~ 2e-9 of notional ~ $0.02 on $10M.
        assertLe(bias, 0, "time dispersion: bucket must under-state (convex in t)");
        assertLt(biasAbs, int256(uint256(1e6)), "bias bounded < $1 at E729 worst-case spread");
    }
}
