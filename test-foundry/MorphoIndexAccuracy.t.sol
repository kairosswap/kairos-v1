// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/lib/SwapFormulas.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

/// @title MorphoIndexAccuracyTest
/// @notice Compares cumulative share-price index (Morpho adapter approach) vs
///         spot-rate-compounded index (SpotCompoundRate approach) against a
///         high-precision reference, measuring drift from each method.
contract MorphoIndexAccuracyTest is Test {
    uint256 constant WAD = 1e18;
    uint256 constant RAY = 1e27;
    uint256 constant SECONDS_IN_YEAR = 31536000;
    uint256 constant VIRTUAL_ASSETS = 1;
    uint256 constant VIRTUAL_SHARES = 1e6;

    // ── Morpho Taylor series: e^x - 1 ≈ x + x²/2 + x³/6 ───────────
    // Input x is in WAD-seconds (rate_wad * elapsed_seconds)
    function _wTaylor(uint256 x) internal pure returns (uint256) {
        uint256 first = x;
        uint256 second = Math.mulDiv(first, first, 2 * WAD);
        uint256 third = Math.mulDiv(second, first, 3 * WAD);
        return first + second + third;
    }

    // ── Accrue interest on Morpho assets ─────────────────────────────
    // rateWad is annual rate in WAD (e.g., 0.05e18 = 5% APR)
    // Morpho uses per-second rate internally, so convert first
    function _accrueInterest(uint256 assets, uint256 rateWad, uint256 elapsed) internal pure returns (uint256) {
        // Convert annual rate to per-second rate (WAD scale)
        uint256 ratePerSecond = rateWad / SECONDS_IN_YEAR;
        uint256 rateTime = ratePerSecond * elapsed;
        uint256 interest = Math.mulDiv(assets, _wTaylor(rateTime), WAD);
        return assets + interest;
    }

    // ── Morpho share-price index (RAY scale) ─────────────────────────
    function _shareIndex(uint256 assets, uint256 shares) internal pure returns (uint256) {
        return (assets + VIRTUAL_ASSETS) * RAY / (shares + VIRTUAL_SHARES);
    }

    // ── Morpho borrow: mint shares rounding UP ───────────────────────
    function _toSharesUp(uint256 assets, uint256 totalAssets, uint256 totalShares) internal pure returns (uint256) {
        return (assets * (totalShares + VIRTUAL_SHARES) + (totalAssets + VIRTUAL_ASSETS) - 1)
            / (totalAssets + VIRTUAL_ASSETS);
    }

    // ── Morpho repay: burn shares rounding DOWN ──────────────────────
    function _toSharesDown(uint256 assets, uint256 totalAssets, uint256 totalShares) internal pure returns (uint256) {
        return (assets * (totalShares + VIRTUAL_SHARES)) / (totalAssets + VIRTUAL_ASSETS);
    }

    // ── SpotCompound index from CRT ──────────────────────────────────
    function _spotCompoundIndex(int256 crt) internal pure returns (uint256) {
        return SwapFormulas.indexFromCumulativeRateTimeCompound(crt);
    }

    // ═══════════════════════════════════════════════════════════════════
    // Test 1: Confirm rounding can decrease the share-price index
    // ═══════════════════════════════════════════════════════════════════

    function test_roundingCanDecreaseIndex() public pure {
        uint256 assets = 10_000_000e6;
        uint256 shares = 10_000_000e6;
        uint256 indexBefore = _shareIndex(assets, shares);

        // Borrow 1 wei — shares rounded UP
        uint256 newShares = _toSharesUp(1, assets, shares);
        assets += 1;
        shares += newShares;

        // Immediate repay — shares rounded DOWN
        uint256 burnShares = _toSharesDown(1, assets, shares);
        assets -= 1;
        shares -= burnShares;

        uint256 indexAfter = _shareIndex(assets, shares);
        assertTrue(indexAfter <= indexBefore, "rounding can decrease index");
    }

    // ═══════════════════════════════════════════════════════════════════
    // Test 2: Cumulative rounding drift — heavy churn over 30 days
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Simulate hourly borrow/repay cycles for 30 days and measure
    ///         how much the share-price index drifts from a no-rounding reference.
    function test_cumulativeDrift_heavyChurn() public pure {
        uint256 rate = 0.05e18; // 5% APR
        uint256 stepTime = 1 hours;
        uint256 steps = 24 * 30; // 30 days
        uint256 borrowRepayAmount = 1_000e6;

        uint256 mAssets = 10_000_000e6;
        uint256 mShares = 10_000_000e6;
        uint256 startIndex = _shareIndex(mAssets, mShares);

        // Reference: same interest, no share operations
        uint256 refAssets = mAssets;

        for (uint256 i = 0; i < steps; i++) {
            // Accrue interest on both
            mAssets = _accrueInterest(mAssets, rate, stepTime);
            refAssets = _accrueInterest(refAssets, rate, stepTime);

            // Borrow + immediate repay (rounding noise)
            uint256 newShares = _toSharesUp(borrowRepayAmount, mAssets, mShares);
            mAssets += borrowRepayAmount;
            mShares += newShares;

            uint256 burnShares = _toSharesDown(borrowRepayAmount, mAssets, mShares);
            mAssets -= borrowRepayAmount;
            mShares -= burnShares;
        }

        uint256 cumIndex = _shareIndex(mAssets, mShares);
        uint256 refIndex = _shareIndex(refAssets, 10_000_000e6); // ref has unchanged shares

        // Measure drift as ratio difference (in WAD)
        uint256 cumGrowth = cumIndex * WAD / startIndex;
        uint256 refGrowth = refIndex * WAD / startIndex;
        uint256 cumDrift = refGrowth > cumGrowth ? refGrowth - cumGrowth : cumGrowth - refGrowth;

        // Rounding inflates shares
        assertTrue(mShares > 10_000_000e6, "shares inflated by rounding");
        uint256 extraShares = mShares - 10_000_000e6;
        assertTrue(extraShares <= 2 * steps, "extra shares bounded by 2 per op");

        // Drift should be negligible — well under 1 basis point (1e14 in WAD)
        assertTrue(cumDrift < 1e14, "cumulative drift < 1bp over 30 days");
    }

    // ═══════════════════════════════════════════════════════════════════
    // Test 3: Cumulative rounding drift with volatile rates
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Same methodology as test 2 but with alternating rates and
    ///         heavier churn to stress-test under volatility.
    function test_cumulativeDrift_volatileRates() public {
        uint256 stepTime = 1 hours;
        uint256 steps = 24 * 30; // 30 days
        uint256 borrowRepayAmount = 10_000e6;

        // Morpho market state (with rounding)
        uint256 mAssets = 10_000_000e6;
        uint256 mShares = 10_000_000e6;
        uint256 startIndex = _shareIndex(mAssets, mShares);

        // Reference (same interest, no share operations)
        uint256 refAssets = 10_000_000e6;

        // Alternate rates to simulate volatility
        uint256[4] memory rates = [uint256(0.03e18), uint256(0.08e18), uint256(0.05e18), uint256(0.12e18)];

        for (uint256 i = 0; i < steps; i++) {
            uint256 rate = rates[i % 4];

            // Accrue interest on both (same Taylor, same rate)
            mAssets = _accrueInterest(mAssets, rate, stepTime);
            refAssets = _accrueInterest(refAssets, rate, stepTime);

            // Borrow + repay cycle (rounding on cumulative only)
            uint256 newShares = _toSharesUp(borrowRepayAmount, mAssets, mShares);
            mAssets += borrowRepayAmount;
            mShares += newShares;

            uint256 burnShares = _toSharesDown(borrowRepayAmount, mAssets, mShares);
            mAssets -= borrowRepayAmount;
            mShares -= burnShares;
        }

        uint256 cumIndex = _shareIndex(mAssets, mShares);
        uint256 refIndex = _shareIndex(refAssets, 10_000_000e6);

        uint256 cumGrowth = cumIndex * WAD / startIndex;
        uint256 refGrowth = refIndex * WAD / startIndex;
        uint256 cumDrift = refGrowth > cumGrowth ? refGrowth - cumGrowth : cumGrowth - refGrowth;

        emit log_named_uint("cumDrift volatile (WAD)", cumDrift);
        emit log_named_uint("cumGrowth (WAD)", cumGrowth);
        emit log_named_uint("refGrowth (WAD)", refGrowth);
        emit log_named_uint("extraShares", mShares - 10_000_000e6);

        // Drift should still be negligible under volatility
        assertTrue(cumDrift < 1e14, "cumulative drift < 1bp under volatile rates");
    }

    // ═══════════════════════════════════════════════════════════════════
    // Test 4: Head-to-head with parameterized SpotCompound update frequency
    // ═══════════════════════════════════════════════════════════════════

    /// @dev Shared logic: Morpho accrues hourly with churn. SpotCompound samples
    ///      the rate every `spotUpdateInterval` seconds. Both compared to reference.
    function _runHeadToHead(uint256 spotUpdateInterval) internal returns (uint256 cumDrift, uint256 spotDrift) {
        uint256 stepTime = 1 hours;
        uint256 steps = 24 * 365; // 1 year
        uint256 borrowRepayAmount = 10_000e6;

        uint256 mAssets = 10_000_000e6;
        uint256 mShares = 10_000_000e6;
        uint256 cumStartIndex = _shareIndex(mAssets, mShares);

        uint256 refAssets = 10_000_000e6;

        int256 crt = 0;
        uint256 elapsedSinceSpotUpdate = 0;
        uint256 lastSpotRate = 0;

        uint256[4] memory rates = [uint256(0.03e18), uint256(0.08e18), uint256(0.05e18), uint256(0.12e18)];

        for (uint256 i = 0; i < steps; i++) {
            uint256 rate = rates[i % 4];

            // Morpho + reference accrue every step (hourly)
            mAssets = _accrueInterest(mAssets, rate, stepTime);
            refAssets = _accrueInterest(refAssets, rate, stepTime);

            // SpotCompound: only samples the rate at its update interval
            // Between updates, it uses the last sampled rate
            elapsedSinceSpotUpdate += stepTime;
            if (i == 0) lastSpotRate = rate; // initial sample

            if (elapsedSinceSpotUpdate >= spotUpdateInterval) {
                // CRT accumulated using the last sampled rate for the full interval
                crt += int256(lastSpotRate) * int256(elapsedSinceSpotUpdate);
                lastSpotRate = rate; // sample new rate
                elapsedSinceSpotUpdate = 0;
            }

            // Borrow + repay (rounding on cumulative only)
            uint256 newShares = _toSharesUp(borrowRepayAmount, mAssets, mShares);
            mAssets += borrowRepayAmount;
            mShares += newShares;

            uint256 burnShares = _toSharesDown(borrowRepayAmount, mAssets, mShares);
            mAssets -= borrowRepayAmount;
            mShares -= burnShares;
        }

        // Flush any remaining SpotCompound accumulation
        if (elapsedSinceSpotUpdate > 0) {
            crt += int256(lastSpotRate) * int256(elapsedSinceSpotUpdate);
        }

        uint256 cumIndex = _shareIndex(mAssets, mShares);
        uint256 spotIndex = _spotCompoundIndex(crt);

        uint256 cumGrowth = cumIndex * WAD / cumStartIndex;
        uint256 spotGrowth = spotIndex * WAD / SwapFormulas.INITIAL_INDEX;
        uint256 refGrowth = refAssets * WAD / 10_000_000e6;

        cumDrift = cumGrowth > refGrowth ? cumGrowth - refGrowth : refGrowth - cumGrowth;
        spotDrift = spotGrowth > refGrowth ? spotGrowth - refGrowth : refGrowth - spotGrowth;

        emit log_named_uint("cumDrift (WAD)", cumDrift);
        emit log_named_uint("spotDrift (WAD)", spotDrift);
        emit log_named_uint("cumGrowth (WAD)", cumGrowth);
        emit log_named_uint("spotGrowth (WAD)", spotGrowth);
        emit log_named_uint("refGrowth (WAD)", refGrowth);
    }

    /// @notice Head-to-head: SpotCompound updates every 5 minutes
    function test_headToHead_spotEvery5min() public {
        (uint256 cumDrift, uint256 spotDrift) = _runHeadToHead(5 minutes);
        assertTrue(cumDrift < 1e14, "cumulative drift < 1bp");
        assertTrue(spotDrift < 1e14, "spot compound drift < 1bp");
    }

    /// @notice Head-to-head: SpotCompound updates every 1 hour
    function test_headToHead_spotEvery1hr() public {
        (uint256 cumDrift, uint256 spotDrift) = _runHeadToHead(1 hours);
        assertTrue(cumDrift < 1e14, "cumulative drift < 1bp");
        assertTrue(spotDrift < 1e14, "spot compound drift < 1bp");
    }

    /// @notice Head-to-head: SpotCompound updates every 4 hours
    ///         SpotCompound drift exceeds 1bp here — demonstrates sampling error
    ///         at lower update frequencies while cumulative remains negligible.
    function test_headToHead_spotEvery4hr() public {
        (uint256 cumDrift, uint256 spotDrift) = _runHeadToHead(4 hours);
        assertTrue(cumDrift < 1e14, "cumulative drift < 1bp");
        // SpotCompound drift is large at 4hr update frequency — log for comparison
        emit log_named_uint("spotDrift exceeds 1bp (WAD)", spotDrift);
        assertTrue(spotDrift > 1e14, "spot compound drift > 1bp at 4hr updates");
    }

    // ═══════════════════════════════════════════════════════════════════
    // Test 5: Worst case — low rate, heavy churn, small market
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Stress test: maximize rounding impact relative to interest.
    function test_worstCase_lowRateHeavyChurn() public pure {
        uint256 rate = 0.001e18; // 0.1% APR
        uint256 stepTime = 10 minutes;
        uint256 steps = 6 * 24 * 7; // 1 week at 10-min intervals
        uint256 borrowRepayAmount = 100_000e6; // large relative to market

        uint256 mAssets = 1_000_000e6;
        uint256 mShares = 1_000_000e6;
        uint256 startIndex = _shareIndex(mAssets, mShares);

        uint256 refAssets = 1_000_000e6;

        for (uint256 i = 0; i < steps; i++) {
            mAssets = _accrueInterest(mAssets, rate, stepTime);
            refAssets = _accrueInterest(refAssets, rate, stepTime);

            uint256 newShares = _toSharesUp(borrowRepayAmount, mAssets, mShares);
            mAssets += borrowRepayAmount;
            mShares += newShares;

            uint256 burnShares = _toSharesDown(borrowRepayAmount, mAssets, mShares);
            mAssets -= borrowRepayAmount;
            mShares -= burnShares;
        }

        uint256 cumIndex = _shareIndex(mAssets, mShares);
        uint256 refIndex = _shareIndex(refAssets, 1_000_000e6);

        uint256 cumGrowth = cumIndex * WAD / startIndex;
        uint256 refGrowth = refIndex * WAD / startIndex;
        uint256 cumDrift = refGrowth > cumGrowth ? refGrowth - cumGrowth : cumGrowth - refGrowth;

        // Even in worst case, drift should be negligible
        assertTrue(cumDrift < 1e14, "worst-case cumulative drift < 1bp");
    }

    // ═══════════════════════════════════════════════════════════════════
    // Test 5: Quantify share inflation over long period
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Measure share inflation and index drift over 1 year
    ///         with hourly borrow/repay cycles.
    function test_shareInflationAndDrift_oneYear() public {
        uint256 rate = 0.05e18;
        uint256 stepTime = 1 hours;
        uint256 steps = 24 * 365; // 1 year
        uint256 borrowRepayAmount = 1_000e6;

        uint256 mAssets = 10_000_000e6;
        uint256 mShares = 10_000_000e6;
        uint256 initialShares = mShares;
        uint256 startIndex = _shareIndex(mAssets, mShares);

        uint256 refAssets = mAssets;

        for (uint256 i = 0; i < steps; i++) {
            mAssets = _accrueInterest(mAssets, rate, stepTime);
            refAssets = _accrueInterest(refAssets, rate, stepTime);

            uint256 newShares = _toSharesUp(borrowRepayAmount, mAssets, mShares);
            mAssets += borrowRepayAmount;
            mShares += newShares;

            uint256 burnShares = _toSharesDown(borrowRepayAmount, mAssets, mShares);
            mAssets -= borrowRepayAmount;
            mShares -= burnShares;
        }

        uint256 extraShares = mShares - initialShares;
        assertTrue(extraShares <= 2 * steps, "share inflation bounded");

        uint256 inflationPpm = extraShares * 1_000_000 / mShares;
        assertTrue(inflationPpm < 1, "share inflation < 1 ppm over 1 year");

        uint256 cumIndex = _shareIndex(mAssets, mShares);
        uint256 refIndex = _shareIndex(refAssets, initialShares);
        uint256 cumGrowth = cumIndex * WAD / startIndex;
        uint256 refGrowth = refIndex * WAD / startIndex;
        uint256 cumDrift = refGrowth > cumGrowth ? refGrowth - cumGrowth : cumGrowth - refGrowth;

        emit log_named_uint("1yr cumDrift (WAD)", cumDrift);
        emit log_named_uint("1yr extraShares", extraShares);
        assertTrue(cumDrift < 1e14, "1yr cumulative drift < 1bp");
    }

    // ═══════════════════════════════════════════════════════════════════
    // Test 6: Index drift over 3 years
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Extended stress test: 3 years of hourly churn.
    function test_cumulativeDrift_threeYears() public {
        uint256 rate = 0.05e18;
        uint256 stepTime = 1 hours;
        uint256 steps = 24 * 365 * 3; // 3 years
        uint256 borrowRepayAmount = 1_000e6;

        uint256 mAssets = 10_000_000e6;
        uint256 mShares = 10_000_000e6;
        uint256 startIndex = _shareIndex(mAssets, mShares);

        uint256 refAssets = mAssets;

        for (uint256 i = 0; i < steps; i++) {
            mAssets = _accrueInterest(mAssets, rate, stepTime);
            refAssets = _accrueInterest(refAssets, rate, stepTime);

            uint256 newShares = _toSharesUp(borrowRepayAmount, mAssets, mShares);
            mAssets += borrowRepayAmount;
            mShares += newShares;

            uint256 burnShares = _toSharesDown(borrowRepayAmount, mAssets, mShares);
            mAssets -= borrowRepayAmount;
            mShares -= burnShares;
        }

        uint256 cumIndex = _shareIndex(mAssets, mShares);
        uint256 refIndex = _shareIndex(refAssets, 10_000_000e6);
        uint256 cumGrowth = cumIndex * WAD / startIndex;
        uint256 refGrowth = refIndex * WAD / startIndex;
        uint256 cumDrift = refGrowth > cumGrowth ? refGrowth - cumGrowth : cumGrowth - refGrowth;

        uint256 extraShares = mShares - 10_000_000e6;

        emit log_named_uint("3yr cumDrift (WAD)", cumDrift);
        emit log_named_uint("3yr extraShares", extraShares);
        emit log_named_uint("3yr cumGrowth (WAD)", cumGrowth);
        emit log_named_uint("3yr refGrowth (WAD)", refGrowth);

        assertTrue(cumDrift < 1e14, "3yr cumulative drift < 1bp");
    }
}
