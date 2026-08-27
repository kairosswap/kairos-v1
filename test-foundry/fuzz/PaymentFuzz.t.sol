// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";

/// @title PaymentFuzz
/// @notice Fuzz tests for swap payment calculation functions
contract PaymentFuzz is BaseTest {
    // ── Fixed Payment ─────────────────────────────────────────────────

    function testFuzz_paymentSignMatchesRate(uint256 notional, int256 rate, uint256 timeElapsed) public pure {
        notional = bound(notional, 1e6, 1e12);
        rate = bound(rate, -1e18, 2e18);
        timeElapsed = bound(timeElapsed, 1, 365 days);

        // Skip zero rate (sign is undefined)
        if (rate == 0) return;

        int256 payment = SwapFormulas.calculateSwapPayment(notional, rate, timeElapsed, 0, 0);

        if (rate > 0) {
            assertGe(payment, int256(0), "Positive rate must give non-negative payment");
        } else {
            assertLe(payment, int256(0), "Negative rate must give non-positive payment");
        }
    }

    function testFuzz_paymentScalesWithNotional(uint256 notional, uint256 rate, uint256 timeElapsed) public pure {
        notional = bound(notional, 1e6, 5e11);
        rate = bound(rate, 1e14, 1e18);
        timeElapsed = bound(timeElapsed, 3600, 365 days);

        int256 p1 = SwapFormulas.calculateSwapPayment(notional, int256(rate), timeElapsed, 0, 0);
        int256 p2 = SwapFormulas.calculateSwapPayment(notional * 2, int256(rate), timeElapsed, 0, 0);

        // p2 should be approximately 2 * p1 (within rounding)
        assertApproxEqAbs(uint256(p2), uint256(p1) * 2, 2, "Payment should scale linearly with notional");
    }

    function testFuzz_paymentScalesWithTime(uint256 notional, uint256 rate, uint256 time1, uint256 time2) public pure {
        notional = bound(notional, 1e6, 1e12);
        rate = bound(rate, 1e14, 1e18);
        time1 = bound(time1, 3600, 180 days);
        time2 = bound(time2, time1 + 1, 365 days);

        int256 p1 = SwapFormulas.calculateSwapPayment(notional, int256(rate), time1, 0, 0);
        int256 p2 = SwapFormulas.calculateSwapPayment(notional, int256(rate), time2, 0, 0);

        assertGe(p2, p1, "Payment must increase with time for positive rate");
    }

    function testFuzz_paymentIncludesFees(
        uint256 notional,
        uint256 rate,
        uint256 timeElapsed,
        uint256 utilFee,
        uint256 riskPremium
    ) public pure {
        notional = bound(notional, 1e6, 1e12);
        rate = bound(rate, 0.01e18, 1e18);
        timeElapsed = bound(timeElapsed, 3600, 365 days);
        utilFee = bound(utilFee, 0.001e18, 0.1e18);
        riskPremium = bound(riskPremium, 0.001e18, 0.05e18);

        int256 paymentNoFees = SwapFormulas.calculateSwapPayment(notional, int256(rate), timeElapsed, 0, 0);
        int256 paymentWithFees = SwapFormulas.calculateSwapPayment(
            notional,
            int256(rate),
            timeElapsed,
            utilFee,
            riskPremium
        );

        assertGe(paymentWithFees, paymentNoFees, "Fees must increase payment amount");
    }

    // ── Floating Rate Derivation ──────────────────────────────────────

    function testFuzz_deriveRatePositiveGrowth(uint256 entryIndex, uint256 growth, uint256 timeElapsed) public pure {
        entryIndex = bound(entryIndex, 0.5e27, 2e27);
        // Ensure growth is large enough to not round to zero in the division
        // growth/entryIndex * WAD must be >= 1 for non-zero rate
        // So growth must be >= entryIndex / WAD ≈ 1e9 for 1e27 entry index
        growth = bound(growth, entryIndex / WAD + 1, entryIndex);
        timeElapsed = bound(timeElapsed, 1, 365 days);

        uint256 closingIndex = entryIndex + growth;

        int256 rate = SwapFormulas.deriveRateFromIndex(entryIndex, closingIndex, timeElapsed, Types.RateConvention.Cumulative);

        assertGt(rate, int256(0), "Rate must be positive when index grew");
    }

    function testFuzz_deriveRateNegativeGrowth(uint256 entryIndex, uint256 decline, uint256 timeElapsed) public pure {
        entryIndex = bound(entryIndex, 0.5e27, 2e27);
        decline = bound(decline, 1, entryIndex - 1); // closingIndex < entryIndex, > 0
        timeElapsed = bound(timeElapsed, 1, 365 days);

        uint256 closingIndex = entryIndex - decline;

        int256 rate = SwapFormulas.deriveRateFromIndex(entryIndex, closingIndex, timeElapsed, Types.RateConvention.Cumulative);

        assertLt(rate, int256(0), "Rate must be negative when index declined");
    }

    function testFuzz_deriveRateZeroWhenEqual(uint256 index, uint256 timeElapsed) public pure {
        index = bound(index, 0.5e27, 2e27);
        timeElapsed = bound(timeElapsed, 1, 365 days);

        int256 rate = SwapFormulas.deriveRateFromIndex(index, index, timeElapsed, Types.RateConvention.Cumulative);

        assertEq(rate, int256(0), "Rate must be zero when indices are equal");
    }

    // ── Index Round-Trip ──────────────────────────────────────────────

    function testFuzz_indexUpdateRoundTrip(uint256 startIndex, int256 rate, uint256 timeElapsed) public pure {
        startIndex = bound(startIndex, 0.5e27, 2e27);
        rate = bound(rate, -0.3e18, 1e18); // Conservative to avoid revert
        timeElapsed = bound(timeElapsed, 3600, 180 days);

        // Check if the multiplier would go negative
        int256 rateAdjustment = (rate * int256(timeElapsed)) / int256(SECONDS_IN_YEAR);
        if (int256(1e18) + rateAdjustment <= 0) return; // skip — would revert

        uint256 newIndex = SwapFormulas.calculateNewRateIndex(startIndex, rate, timeElapsed);

        // Derive rate back
        int256 derivedRate = SwapFormulas.deriveRateFromIndex(startIndex, newIndex, timeElapsed, Types.RateConvention.Cumulative);

        // Should be approximately equal (allow rounding tolerance)
        // The tolerance grows with the rate magnitude due to intermediate rounding
        uint256 tolerance = uint256(SwapFormulas.abs(rate)) / 1e10 + 1e6;
        assertApproxEqAbs(
            uint256(SwapFormulas.abs(derivedRate)),
            uint256(SwapFormulas.abs(rate)),
            tolerance,
            "Round-trip rate derivation must be approximately equal"
        );

        // Signs must match
        if (rate > 0) assertGe(derivedRate, int256(0), "Positive rate round-trip sign mismatch");
        if (rate < 0) assertLe(derivedRate, int256(0), "Negative rate round-trip sign mismatch");
    }

    // ── Index Never Negative ──────────────────────────────────────────

    function testFuzz_indexPreservedWhenTooNegative(uint256 startIndex, uint256 timeElapsed) public {
        startIndex = bound(startIndex, 0.5e27, 2e27);
        timeElapsed = bound(timeElapsed, 180 days, 365 days);

        // Rate so negative the multiplier would go to zero or negative
        // multiplier = WAD + rate * time / SECONDS_IN_YEAR <= 0
        // rate * time / SECONDS_IN_YEAR <= -WAD
        // rate <= -WAD * SECONDS_IN_YEAR / time
        int256 extremeNegRate = -int256((WAD * SECONDS_IN_YEAR) / timeElapsed) - 1;

        uint256 newIndex = SwapFormulas.calculateNewRateIndex(startIndex, extremeNegRate, timeElapsed);
        assertEq(newIndex, 1e6, "Index should floor at MIN_INDEX when multiplier is non-positive");
    }

    // ── Net Obligation ────────────────────────────────────────────────

    function testFuzz_netObligationSymmetry(int256 fixedPayment, int256 floatingPayment) public pure {
        fixedPayment = bound(fixedPayment, -1e12, 1e12);
        floatingPayment = bound(floatingPayment, -1e12, 1e12);

        (uint256 netObligation, bool buyerOwes) = SwapFormulas.calculateNetObligation(fixedPayment, floatingPayment);

        int256 net = fixedPayment - floatingPayment;
        uint256 expectedNet = SwapFormulas.abs(net);
        bool expectedBuyerOwes = net > 0;

        assertEq(netObligation, expectedNet, "Net obligation must equal abs(fixed - floating)");
        assertEq(buyerOwes, expectedBuyerOwes, "Buyer owes direction must match");
    }
}
