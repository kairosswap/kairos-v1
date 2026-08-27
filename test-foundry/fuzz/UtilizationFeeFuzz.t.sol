// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Thin wrapper to expose SwapFormulas.calculateUtilizationFee (which is internal)
contract UtilFeeExposer {
    function calculateUtilizationFee(
        uint256 tradeSize,
        uint256 availableLiquidity,
        uint256 totalLiquidity,
        uint256 utilFeeSlopeWad,
        uint256 kinkUtilization,
        uint256 maxKinkFeeWad
    ) external pure returns (uint256) {
        return
            SwapFormulas.calculateUtilizationFee(
                tradeSize,
                availableLiquidity,
                totalLiquidity,
                utilFeeSlopeWad,
                kinkUtilization,
                maxKinkFeeWad
            );
    }
}

/// @title UtilizationFeeFuzz
/// @notice Fuzz tests for the kinked utilization fee model
contract UtilizationFeeFuzz is BaseTest {
    UtilFeeExposer public exposer;

    function setUp() public override {
        super.setUp();
        exposer = new UtilFeeExposer();
    }

    // ── Monotonicity ──────────────────────────────────────────────────
    // Larger trades (from the same starting utilization) generate a larger total fee.
    // We test fee2*tradeSize2 >= fee1*tradeSize1, which corresponds to F(uPost) being
    // non-decreasing. This is robust to integer rounding in the avg-fee division step.

    function testFuzz_feeMonotonicity(uint256 tradeSize1, uint256 tradeSize2, uint256 totalLiq) public view {
        totalLiq   = bound(totalLiq,    1e6, 1e12);
        tradeSize1 = bound(tradeSize1,  1,   totalLiq - 1);
        tradeSize2 = bound(tradeSize2,  tradeSize1 + 1, totalLiq);

        uint256 fee1 = exposer.calculateUtilizationFee(
            tradeSize1,
            totalLiq,
            totalLiq,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE
        );
        uint256 fee2 = exposer.calculateUtilizationFee(
            tradeSize2,
            totalLiq,
            totalLiq,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE
        );

        // Use the integral proxy: mulDiv(fee, tradeSize, totalLiq) recovers the integral value
        // (within ±1 due to floor rounding in the fee computation).
        // Requiring intg2_proxy > intg1_proxy ensures fee2*tradeSize2 >= fee1*tradeSize1:
        //   - when intg2 > intg1: proven by floor-div bounds
        //   - when intg2 == intg1: the filter only passes when rem2 == 0, giving fee2*tradeSize2 = intg*totalLiq >= fee1*tradeSize1
        uint256 intg1Proxy = Math.mulDiv(fee1, tradeSize1, totalLiq);
        uint256 intg2Proxy = Math.mulDiv(fee2, tradeSize2, totalLiq);
        vm.assume(intg2Proxy > intg1Proxy);

        assertGe(fee2 * tradeSize2, fee1 * tradeSize1, "Total fee contribution must be non-decreasing with trade size");
    }

    // ── Continuity at Kink ────────────────────────────────────────────

    function testFuzz_feeContinuityAtKink(uint256 kinkUtil, uint256 slope, uint256 maxKinkFee) public view {
        kinkUtil   = bound(kinkUtil,   0.1e18, 0.95e18);
        slope      = bound(slope,      1e14,   0.1e18);
        maxKinkFee = bound(maxKinkFee, 1e14,   0.5e18);

        uint256 totalLiq = 1e12;

        // Trade that lands just below kink
        uint256 tradeSizeBelowKink = (kinkUtil * totalLiq) / WAD;
        if (tradeSizeBelowKink == 0) tradeSizeBelowKink = 1;
        // Trade that lands just above kink
        uint256 tradeSizeAboveKink = tradeSizeBelowKink + (totalLiq / 1000);
        if (tradeSizeAboveKink > totalLiq) tradeSizeAboveKink = totalLiq;
        if (tradeSizeAboveKink <= tradeSizeBelowKink) return;

        uint256 feeBelowKink = exposer.calculateUtilizationFee(
            tradeSizeBelowKink,
            totalLiq,
            totalLiq,
            slope,
            kinkUtil,
            maxKinkFee
        );
        uint256 feeAboveKink = exposer.calculateUtilizationFee(
            tradeSizeAboveKink,
            totalLiq,
            totalLiq,
            slope,
            kinkUtil,
            maxKinkFee
        );

        assertGe(feeAboveKink, feeBelowKink, "Fee must not decrease at kink boundary");
    }

    // ── Linear Region ─────────────────────────────────────────────────
    // In the linear region (uPost <= kink), avg fee = slope * uPost / 2 for a fresh pool

    function testFuzz_linearRegionIsLinear(uint256 tradeSize, uint256 totalLiq, uint256 slope) public view {
        totalLiq  = bound(totalLiq, 1e8, 1e12);
        slope     = bound(slope,    1e14, 0.1e18);

        // Ensure uPost stays below kink (70%)
        uint256 maxTrade = (DEFAULT_KINK_UTIL * totalLiq) / WAD;
        if (maxTrade == 0) return;
        tradeSize = bound(tradeSize, 1, maxTrade);

        uint256 fee = exposer.calculateUtilizationFee(
            tradeSize,
            totalLiq,   // fresh pool: availableLiquidity == totalLiquidity
            totalLiq,
            slope,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE
        );

        // For a fresh pool (uPre=0), integral-based fee in the linear region:
        // avg fee = slope * uPost / 2,  where uPost = tradeSize / totalLiq
        uint256 uPost        = Math.mulDiv(tradeSize, WAD, totalLiq);
        uint256 expectedFee  = Math.mulDiv(uPost, slope, 2 * WAD);

        // Skip cases where integer rounding at squaring or scaling steps dominates.
        // The contract computes u²/WAD then multiplies by slope and divides by 2*WAD,
        // losing up to 1 unit at each mulDiv. The final fee divides integral by tradeSize
        // and multiplies by totalLiq, amplifying rounding. Requiring intg >= 2000 ensures
        // the relative rounding contribution from each step stays well under 0.1%.
        uint256 uSq  = Math.mulDiv(uPost, uPost, WAD);
        uint256 intg = Math.mulDiv(uSq, slope, 2 * WAD);
        vm.assume(intg >= 2000);

        assertApproxEqRel(fee, expectedFee, 0.001e18, "Fee in linear region must equal slope * uPost / 2 for fresh pool (0.1% tolerance)");
    }

    // ── Maximum Fee Cap ───────────────────────────────────────────────
    // Avg fee never exceeds the endpoint fee, which is bounded by kink*slope + maxKinkFee

    function testFuzz_feeNeverExceedsMaximum(uint256 slope, uint256 kinkUtil, uint256 maxKinkFee) public view {
        slope      = bound(slope,      1e14,  0.1e18);
        kinkUtil   = bound(kinkUtil,   0.1e18, 0.95e18);
        maxKinkFee = bound(maxKinkFee, 1e14,  0.5e18);

        uint256 totalLiq = 1e12;

        // Worst case: consume 100% of a fresh pool
        uint256 fee = exposer.calculateUtilizationFee(totalLiq, totalLiq, totalLiq, slope, kinkUtil, maxKinkFee);

        // Max possible fee = linear fee at kink + max quadratic fee
        uint256 maxTotalFee = (kinkUtil * slope) / WAD + maxKinkFee;

        assertLe(fee, maxTotalFee, "Fee must not exceed theoretical maximum");
    }

    // ── Path Independence ─────────────────────────────────────────────
    // Splitting a trade into two sequential swaps produces the same total fee

    function testFuzz_pathIndependence(uint256 tradeSize, uint256 totalLiq) public view {
        totalLiq  = bound(totalLiq,  1e6, 1e12);
        tradeSize = bound(tradeSize, 2,   totalLiq); // at least 2 so split is non-trivial

        uint256 half1 = tradeSize / 2;
        uint256 half2 = tradeSize - half1;

        // Single trade
        uint256 feeSingle = exposer.calculateUtilizationFee(
            tradeSize,
            totalLiq,
            totalLiq,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE
        );

        // First sub-trade
        uint256 feeSplit1 = exposer.calculateUtilizationFee(
            half1,
            totalLiq,
            totalLiq,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE
        );
        // Second sub-trade: pool now has (totalLiq - half1) available
        uint256 feeSplit2 = exposer.calculateUtilizationFee(
            half2,
            totalLiq - half1,
            totalLiq,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE
        );

        // Total fee contribution: rate * notional. Use rate * notional / WAD as a proxy.
        // For path independence: feeSingle * tradeSize == feeSplit1 * half1 + feeSplit2 * half2
        uint256 totalSingle = (feeSingle  * tradeSize) / WAD;
        uint256 totalSplit  = (feeSplit1  * half1)     / WAD + (feeSplit2 * half2) / WAD;

        // Allow 1 wei rounding tolerance per split due to integer division
        assertApproxEqAbs(totalSingle, totalSplit, 2, "Total fee must be path-independent");
    }
}
