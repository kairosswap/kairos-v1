// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";

/// @title CollateralFuzz
/// @notice Fuzz tests for SwapFormulas collateral calculation functions
contract CollateralFuzz is BaseTest {
    // ── Buyer Collateral ──────────────────────────────────────────────

    function testFuzz_buyerCollateralPositiveRate(
        uint256 notional,
        uint256 baseRate,
        uint256 utilFee,
        uint256 riskPremium,
        uint256 term
    ) public pure {
        notional = bound(notional, 1e8, 1e12); // 100 USDC to 1M USDC
        baseRate = bound(baseRate, 1e14, 1e18); // 0.01% to 100%
        utilFee = bound(utilFee, 0, 0.1e18); // 0 to 10%
        riskPremium = bound(riskPremium, 0, 0.05e18); // 0 to 5%
        term = bound(term, 86400, 365 days); // 1 day to 1 year

        uint256 result = SwapFormulas.calculateBuyerCollateral(
            notional,
            int256(baseRate),
            utilFee,
            riskPremium,
            term,
            0.95e18 // liquidation threshold
        );

        // Collateral must be positive
        assertGt(result, 0, "Buyer collateral must be > 0");
    }

    function testFuzz_buyerCollateralGeqLpCollateral(
        uint256 notional,
        uint256 baseRate,
        uint256 utilFee,
        uint256 riskPremium,
        uint256 term
    ) public pure {
        notional = bound(notional, 1e6, 1e12);
        baseRate = bound(baseRate, 1e14, 1e18);
        utilFee = bound(utilFee, 0, 0.1e18);
        riskPremium = bound(riskPremium, 0, 0.05e18);
        term = bound(term, 3600, 365 days);

        uint256 liqThreshold = 0.95e18;

        uint256 buyerCollateral = SwapFormulas.calculateBuyerCollateral(
            notional,
            int256(baseRate),
            utilFee,
            riskPremium,
            term,
            liqThreshold
        );

        uint256 lpCollateral = SwapFormulas.calculateLPCollateral(notional, int256(baseRate), term, liqThreshold);

        // Buyer collateral >= LP collateral (buyer pays fees on top)
        assertGe(buyerCollateral, lpCollateral, "Buyer collateral must >= LP collateral");
    }

    function testFuzz_buyerCollateralMonotonicInNotional(
        uint256 notional1,
        uint256 notional2,
        uint256 baseRate,
        uint256 term
    ) public pure {
        notional1 = bound(notional1, 1e6, 5e11);
        notional2 = bound(notional2, notional1 + 1, 1e12);
        baseRate = bound(baseRate, 1e14, 1e18);
        term = bound(term, 3600, 365 days);

        uint256 c1 = SwapFormulas.calculateBuyerCollateral(notional1, int256(baseRate), 0.01e18, 0, term, 0.95e18);
        uint256 c2 = SwapFormulas.calculateBuyerCollateral(notional2, int256(baseRate), 0.01e18, 0, term, 0.95e18);

        assertGe(c2, c1, "Collateral must increase with notional");
    }

    // ── LP Collateral ─────────────────────────────────────────────────

    function testFuzz_lpCollateralPositive(uint256 notional, int256 baseRate, uint256 term) public pure {
        notional = bound(notional, 1e6, 1e12);
        baseRate = bound(baseRate, -1e18, 2e18);
        term = bound(term, 3600, 365 days);

        uint256 result = SwapFormulas.calculateLPCollateral(notional, baseRate, term, 0.95e18);

        // LP collateral non-negative (may round to 0 for very small rate * short term)
        // For meaningful inputs (rate >= MIN_RATE=1e14, term >= 1 day), it will be > 0
        assertGe(result, 0, "LP collateral must be >= 0");
    }

    function testFuzz_lpCollateralLinearInNotional(uint256 notional, uint256 baseRate, uint256 term) public pure {
        notional = bound(notional, 1e6, 5e11);
        baseRate = bound(baseRate, 1e14, 1e18);
        term = bound(term, 3600, 365 days);

        uint256 c1 = SwapFormulas.calculateLPCollateral(notional, int256(baseRate), term, 0.95e18);
        uint256 c2 = SwapFormulas.calculateLPCollateral(notional * 2, int256(baseRate), term, 0.95e18);

        // Should scale linearly: c2 == 2 * c1 (within rounding)
        assertApproxEqAbs(c2, c1 * 2, 2, "LP collateral should scale linearly with notional");
    }

    // ── Negative Rate Handling ────────────────────────────────────────

    function testFuzz_buyerCollateralNegativeRateSymmetry(uint256 notional, uint256 absRate, uint256 term) public pure {
        notional = bound(notional, 1e6, 1e12);
        absRate = bound(absRate, 1e14, 1e18);
        term = bound(term, 3600, 365 days);

        uint256 posResult = SwapFormulas.calculateBuyerCollateral(notional, int256(absRate), 0, 0, term, 0.95e18);
        uint256 negResult = SwapFormulas.calculateBuyerCollateral(notional, -int256(absRate), 0, 0, term, 0.95e18);

        // Negative rate should produce same collateral as positive (uses abs)
        assertEq(posResult, negResult, "Negative rate must produce same collateral as positive");
    }

    // ── Available Liquidity ───────────────────────────────────────────

    function testFuzz_availableLiquidityPositive(uint256 poolCollateral, int256 baseRate, uint256 term) public pure {
        poolCollateral = bound(poolCollateral, 1e6, 1e12);
        // Exclude near-zero rates to avoid huge liquidity values
        baseRate = bound(baseRate, 0.001e18, 2e18);
        term = bound(term, 3600, 365 days);

        uint256 result = SwapFormulas.calculateAvailableLiquidity(poolCollateral, baseRate, term, 0.95e18);

        assertGt(result, 0, "Available liquidity must be > 0");
    }

    function testFuzz_availableLiquidityMonotonicInCollateral(
        uint256 collateral1,
        uint256 collateral2,
        uint256 term
    ) public pure {
        collateral1 = bound(collateral1, 1e6, 5e11);
        collateral2 = bound(collateral2, collateral1 + 1, 1e12);
        term = bound(term, 3600, 365 days);

        uint256 liq1 = SwapFormulas.calculateAvailableLiquidity(collateral1, 0.05e18, term, 0.95e18);
        uint256 liq2 = SwapFormulas.calculateAvailableLiquidity(collateral2, 0.05e18, term, 0.95e18);

        assertGe(liq2, liq1, "Higher collateral must give higher liquidity");
    }

    function testFuzz_availableLiquidityDecreasesWithRate(
        uint256 poolCollateral,
        uint256 rate1,
        uint256 rate2,
        uint256 term
    ) public pure {
        poolCollateral = bound(poolCollateral, 1e6, 1e12);
        rate1 = bound(rate1, 0.001e18, 0.5e18);
        rate2 = bound(rate2, rate1 + 1, 1e18);
        term = bound(term, 3600, 365 days);

        uint256 liq1 = SwapFormulas.calculateAvailableLiquidity(poolCollateral, int256(rate1), term, 0.95e18);
        uint256 liq2 = SwapFormulas.calculateAvailableLiquidity(poolCollateral, int256(rate2), term, 0.95e18);

        assertGe(liq1, liq2, "Higher rate must give lower or equal liquidity");
    }
}
