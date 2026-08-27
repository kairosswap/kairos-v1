// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "forge-std/console.sol";
import "../contracts/lib/SwapFormulas.sol";
import { Types } from "../contracts/interfaces/Types.sol";

/// @notice Demonstrates the semantic gap between two ways of deriving a realized rate
///         over a swap window in SpotRate / SpotCompoundRate convention markets:
///           1. Index-ratio path used today: deriveRateFromIndex(index(t1), index(t2), elapsed)
///           2. CRT-diff path proposed in the security review: (CRT2 - CRT1) / elapsed
///
///         Settlement currently uses path (1). Path (2) is the underlying truth — it equals
///         the time-weighted average of the spot rate the oracle reported during the window.
contract IndexRatioVsCrtDiffTest is Test {
    uint256 constant WAD = 1e18;
    int256 constant WAD_INT = 1e18;
    uint256 constant SECONDS_IN_YEAR = 31536000;

    /// @notice Truth scenario: rate = 10% during year 1, 20% during year 2.
    ///         Average rate over year 2 = 20% by construction.
    ///
    ///         CRT after year 1: 0.10 * WAD * YEAR
    ///         CRT after year 2: (0.10 + 0.20) * WAD * YEAR
    ///
    ///         Both methods are computed for the [t=1y, t=2y] window.
    function test_spotRate_constantRateInWindow_indexRatioBiased() public pure {
        int256 yearInt = int256(SECONDS_IN_YEAR);

        // CRT accumulates as rateWad * elapsed
        int256 crt1 = int256(0.10e18) * yearInt;             // after year 1 of 10%
        int256 crt2 = crt1 + int256(0.20e18) * yearInt;      // after year 2 (10% + 20%)

        uint256 index1 = SwapFormulas.indexFromCumulativeRateTime(crt1);
        uint256 index2 = SwapFormulas.indexFromCumulativeRateTime(crt2);

        // Method 1 (current settlement path): derive rate from index ratio
        int256 rateViaIndex = SwapFormulas.deriveRateFromIndex(index1, index2, SECONDS_IN_YEAR, Types.RateConvention.Cumulative);

        // Method 2 (CRT-diff): truth, equals the actual time-weighted average over [t=1y, t=2y]
        int256 rateViaCrt = (crt2 - crt1) / yearInt;

        // Truth: 20% sustained = 0.20e18 in WAD
        assertEq(rateViaCrt, 0.20e18, "CRT-diff should give exactly 20%");

        // Index-ratio gives (1.30 / 1.10 - 1) = 0.18181818... in WAD
        // Let's pin the expected value: 1.30e18 * WAD / 1.10e18 - WAD
        //                             = 1_181_818_181_818_181_818 - 1e18
        //                             = 181_818_181_818_181_818
        assertEq(rateViaIndex, 181_818_181_818_181_818, "index-ratio biased to ~18.18%");

        // The bias is ~1.82 percentage points — material for a swap settlement
        int256 bias = rateViaCrt - rateViaIndex;
        assertEq(bias, 18_181_818_181_818_182, "bias ~= 1.82pp");
    }

    /// @notice Bias grows with the size of CRT_1 (i.e. older oracles or larger prior accumulation).
    ///         Same window-rate (20%), but increasing prior accumulation amplifies the discrepancy
    ///         in the *opposite* direction: larger prior CRT → ratio closer to 1 → derived rate
    ///         further BELOW true 20%.
    function test_spotRate_biasGrowsWithPriorAccumulation() public pure {
        int256 yearInt = int256(SECONDS_IN_YEAR);
        int256 windowRate = 0.20e18;
        int256 windowCrt  = windowRate * yearInt;

        int256[3] memory priorCRTs = [
            int256(0.10e18) * yearInt,  // young oracle: 10% accrued before the swap
            int256(0.50e18) * yearInt,  // mid:          50% accrued
            int256(2.00e18) * yearInt   // old:         200% accrued
        ];

        int256 prevBias = type(int256).min;
        for (uint256 i = 0; i < priorCRTs.length; i++) {
            int256 crt1 = priorCRTs[i];
            int256 crt2 = crt1 + windowCrt;

            uint256 idx1 = SwapFormulas.indexFromCumulativeRateTime(crt1);
            uint256 idx2 = SwapFormulas.indexFromCumulativeRateTime(crt2);

            int256 rateViaIndex = SwapFormulas.deriveRateFromIndex(idx1, idx2, SECONDS_IN_YEAR, Types.RateConvention.Cumulative);
            int256 rateViaCrt   = (crt2 - crt1) / yearInt;

            assertEq(rateViaCrt, windowRate, "CRT-diff is invariant to prior accumulation");
            // Cumulative path (no SpotRate correction) underestimates the window rate
            assertLt(rateViaIndex, windowRate, "Cumulative-path call underestimates window rate");

            int256 bias = rateViaCrt - rateViaIndex;
            assertGt(bias, prevBias, "bias must grow as prior CRT grows");
            prevBias = bias;
        }
    }

    /// @notice For SpotCompoundRate, the (Cumulative-style ratio - 1) path overshoots the truth.
    ///         The SpotCompoundRate convention applies lnWad to recover the exact rate.
    function test_spotCompoundRate_indexRatioVsCrtDiff() public pure {
        int256 yearInt = int256(SECONDS_IN_YEAR);

        int256 crt1 = int256(0.10e18) * yearInt;
        int256 crt2 = crt1 + int256(0.20e18) * yearInt;

        uint256 index1 = SwapFormulas.indexFromCumulativeRateTimeCompound(crt1);
        uint256 index2 = SwapFormulas.indexFromCumulativeRateTimeCompound(crt2);

        // Pre-fix path (Cumulative branch — no lnWad correction)
        int256 rateBiased = SwapFormulas.deriveRateFromIndex(index1, index2, SECONDS_IN_YEAR, Types.RateConvention.Cumulative);
        // Post-fix path (SpotCompoundRate branch — applies lnWad)
        int256 rateFixed  = SwapFormulas.deriveRateFromIndex(index1, index2, SECONDS_IN_YEAR, Types.RateConvention.SpotCompoundRate);
        int256 rateViaCrt = (crt2 - crt1) / yearInt;

        // CRT-diff = continuously-compounded rate over the window = 20% by construction
        assertEq(rateViaCrt, 0.20e18, "CRT-diff = 20% continuously-compounded");

        // Cumulative-path overshoots: e^0.2 - 1 ~= 0.22140 (i.e. 22.14% > 20%)
        assertGt(rateBiased, rateViaCrt, "Cumulative path overshoots truth under compounding");
        assertApproxEqAbs(rateBiased, 221_402_758_160_169_834, 1e10, "biased rate ~ 22.14%");

        // Post-fix recovers truth (within lnWad approximation tolerance — Solady's rational
        // approximation is accurate to ~1e-12 of WAD).
        int256 diff = rateFixed > rateViaCrt ? rateFixed - rateViaCrt : rateViaCrt - rateFixed;
        assertLt(diff, int256(1e6), "lnWad-based correction recovers truth within ~1e-12 WAD");
    }

    /// @notice Dollar impact of the bias on a $10M notional, 1-year swap (USDC-style 6-decimal token).
    ///         Settlement payment for 1y is exactly notional × rate / WAD, so dollar bias = notional × |rateBias| / WAD.
    ///         We log each scenario so the results are visible via `forge test -vv`.
    function test_dollarImpact_10MNotional_1yearSwap() public view {
        // $10M in 6-dec USDC units
        uint256 notional = 10_000_000 * 1e6;
        int256 yearInt = int256(SECONDS_IN_YEAR);

        console.log("=== Dollar bias on $10M notional, 1-year SpotRate swap ===");

        // ── Scenario A: fresh oracle, swap opens immediately, 5% sustained ──
        _logScenario(
            "A. Fresh oracle, 5% sustained",
            int256(0),                                      // entryCRT
            int256(0.05e18) * yearInt,                       // exitCRT (after 1y at 5%)
            notional,
            yearInt
        );

        // ── Scenario B: oracle alive 1y at 5%, swap then runs 1y at 5% ──
        _logScenario(
            "B. 1y-old oracle (5%), swap 1y at 5%",
            int256(0.05e18) * yearInt,                       // 5% accrued before swap
            int256(0.10e18) * yearInt,                       // 10% total after swap
            notional,
            yearInt
        );

        // ── Scenario C: oracle alive 5y at 5%, swap then runs 1y at 5% ──
        _logScenario(
            "C. 5y-old oracle (5%), swap 1y at 5%",
            int256(0.25e18) * yearInt,                       // 25% accrued before swap
            int256(0.30e18) * yearInt,                       // 30% total after swap
            notional,
            yearInt
        );

        // ── Scenario D: 10y old at 5%, swap 1y at 5% ──
        _logScenario(
            "D. 10y-old oracle (5%), swap 1y at 5%",
            int256(0.50e18) * yearInt,                       // 50% accrued before swap
            int256(0.55e18) * yearInt,                       // 55% total after swap
            notional,
            yearInt
        );

        // ── Scenario E: rate spike — oracle accrued 10% then swap window sees 20% sustained ──
        _logScenario(
            "E. 1y old @10%, swap window 20%",
            int256(0.10e18) * yearInt,
            int256(0.30e18) * yearInt,
            notional,
            yearInt
        );

        // ── Scenario F: realistic stress — oracle alive 3y averaging 8%, swap window 12% ──
        _logScenario(
            "F. 3y-old (avg 8%), swap window 12%",
            int256(0.24e18) * yearInt,                       // 24% prior accrual
            int256(0.36e18) * yearInt,                       // +12% in the window
            notional,
            yearInt
        );
    }

    /// @dev Helper: derives both rates, computes dollar payment under each, and logs the gap.
    function _logScenario(
        string memory label,
        int256 entryCrt,
        int256 exitCrt,
        uint256 notional,
        int256 yearInt
    ) private view {
        uint256 idx1 = SwapFormulas.indexFromCumulativeRateTime(entryCrt);
        uint256 idx2 = SwapFormulas.indexFromCumulativeRateTime(exitCrt);

        // Pre-fix behavior: Cumulative path = no SpotRate correction = biased
        int256 rateBiased  = SwapFormulas.deriveRateFromIndex(idx1, idx2, SECONDS_IN_YEAR, Types.RateConvention.Cumulative);
        // Post-fix behavior: SpotRate convention applies the entryIndex/INITIAL correction
        int256 rateFixed   = SwapFormulas.deriveRateFromIndex(idx1, idx2, SECONDS_IN_YEAR, Types.RateConvention.SpotRate);
        int256 rateViaCrt  = (exitCrt - entryCrt) / yearInt;

        // Settlement payment for a 1-year swap: notional × rate / WAD (signed)
        int256 paymentTruth   = (int256(notional) * rateViaCrt)  / WAD_INT;
        int256 paymentBiased  = (int256(notional) * rateBiased)  / WAD_INT;
        int256 paymentFixed   = (int256(notional) * rateFixed)   / WAD_INT;
        int256 dollarBias     = paymentTruth - paymentBiased;
        int256 absDollarBias  = dollarBias < 0 ? -dollarBias : dollarBias;

        // Log: rates in basis-points (rate * 10000 / WAD), dollars in whole USDC (÷ 1e6)
        console.log(label);
        console.log("  truth rate (bps):                       ", uint256(rateViaCrt * 10000 / WAD_INT));
        console.log("  pre-fix (Cumulative path) rate (bps):   ", uint256(rateBiased * 10000 / WAD_INT));
        console.log("  post-fix (SpotRate corrected) rate (bps):", uint256(rateFixed * 10000 / WAD_INT));
        console.log("  truth payment (USDC):                   ", uint256(paymentTruth) / 1e6);
        console.log("  pre-fix payment (USDC):                 ", uint256(paymentBiased) / 1e6);
        console.log("  post-fix payment (USDC):                ", uint256(paymentFixed) / 1e6);
        console.log("  $ underpaid by pre-fix settlement:      ", uint256(absDollarBias) / 1e6);

        // Hard assertion: post-fix payment matches truth to within 1 wei (mulDiv rounding floor).
        // Pre-patch the gap was thousands-to-hundreds-of-thousands of dollars (see "$ underpaid" log).
        int256 fixDiff = paymentFixed > paymentTruth ? paymentFixed - paymentTruth : paymentTruth - paymentFixed;
        assertLe(fixDiff, int256(1), "post-fix payment must equal truth payment within 1 wei");
    }

    /// @notice After the patch, calling deriveRateFromIndex with SpotRate convention should
    ///         exactly recover the truth (CRT-diff) for every scenario. This is the post-fix
    ///         verification that the algebraic correction zeros out the bias completely.
    function test_spotRateCorrection_zerosOutBiasAcrossScenarios() public pure {
        int256 yearInt = int256(SECONDS_IN_YEAR);

        // (entryCRT, exitCRT) pairs spanning the same scenarios as the dollar-impact test
        int256[2][6] memory scenarios = [
            [int256(0),                       int256(0.05e18) * yearInt],  // fresh oracle
            [int256(0.05e18) * yearInt,       int256(0.10e18) * yearInt],  // 1y old @ 5%
            [int256(0.25e18) * yearInt,       int256(0.30e18) * yearInt],  // 5y old @ 5%
            [int256(0.50e18) * yearInt,       int256(0.55e18) * yearInt],  // 10y old @ 5%
            [int256(0.10e18) * yearInt,       int256(0.30e18) * yearInt],  // rate spike to 20%
            [int256(0.24e18) * yearInt,       int256(0.36e18) * yearInt]   // 3y old → window 12%
        ];

        for (uint256 i = 0; i < scenarios.length; i++) {
            int256 entryCrt = scenarios[i][0];
            int256 exitCrt  = scenarios[i][1];

            uint256 idx1 = SwapFormulas.indexFromCumulativeRateTime(entryCrt);
            uint256 idx2 = SwapFormulas.indexFromCumulativeRateTime(exitCrt);

            int256 rateFixed  = SwapFormulas.deriveRateFromIndex(idx1, idx2, SECONDS_IN_YEAR, Types.RateConvention.SpotRate);
            int256 rateTruth  = (exitCrt - entryCrt) / yearInt;

            // The correction should recover the truth to within 1 wei (mulDiv rounding floor)
            int256 diff = rateFixed > rateTruth ? rateFixed - rateTruth : rateTruth - rateFixed;
            assertLe(diff, int256(1), "SpotRate correction must zero out the bias to <=1 wei");
        }
    }

    /// @notice Same scenario sweep as the SpotRate test, but verifying the SpotCompoundRate
    ///         convention (lnWad path) recovers the true continuously-compounded rate.
    function test_spotCompoundRateCorrection_zerosOutBiasAcrossScenarios() public pure {
        int256 yearInt = int256(SECONDS_IN_YEAR);

        int256[2][6] memory scenarios = [
            [int256(0),                       int256(0.05e18) * yearInt],  // fresh oracle, 5%
            [int256(0.05e18) * yearInt,       int256(0.10e18) * yearInt],  // 5% prior, +5% window
            [int256(0.25e18) * yearInt,       int256(0.30e18) * yearInt],  // 25% prior, +5% window
            [int256(0.50e18) * yearInt,       int256(0.55e18) * yearInt],  // 50% prior, +5% window
            [int256(0.10e18) * yearInt,       int256(0.30e18) * yearInt],  // 10% prior, +20% window
            [int256(0.24e18) * yearInt,       int256(0.36e18) * yearInt]   // 24% prior, +12% window
        ];

        for (uint256 i = 0; i < scenarios.length; i++) {
            int256 entryCrt = scenarios[i][0];
            int256 exitCrt  = scenarios[i][1];

            uint256 idx1 = SwapFormulas.indexFromCumulativeRateTimeCompound(entryCrt);
            uint256 idx2 = SwapFormulas.indexFromCumulativeRateTimeCompound(exitCrt);

            int256 rateFixed = SwapFormulas.deriveRateFromIndex(idx1, idx2, SECONDS_IN_YEAR, Types.RateConvention.SpotCompoundRate);
            int256 rateTruth = (exitCrt - entryCrt) / yearInt;

            // lnWad has rational-approximation error (~1e-12 of WAD = 1e6 wei tolerance).
            // Compounding through expWad+lnWad both adds ~1ulp each; allow modest tolerance.
            int256 diff = rateFixed > rateTruth ? rateFixed - rateTruth : rateTruth - rateFixed;
            assertLt(diff, int256(1e8), "SpotCompoundRate correction recovers truth within ~1e-10 WAD");
        }
    }

    /// @notice Negative-rate sanity: the sign of the corrected rate must match the underlying CRT delta.
    function test_spotRateCorrection_handlesNegativeRates() public pure {
        int256 yearInt = int256(SECONDS_IN_YEAR);

        // Prior accrual of +20%, then window of -5% (rate went negative for the swap window)
        int256 entryCrt = int256(0.20e18) * yearInt;
        int256 exitCrt  = entryCrt + int256(-0.05e18) * yearInt;

        uint256 idx1 = SwapFormulas.indexFromCumulativeRateTime(entryCrt);
        uint256 idx2 = SwapFormulas.indexFromCumulativeRateTime(exitCrt);

        int256 rateFixed  = SwapFormulas.deriveRateFromIndex(idx1, idx2, SECONDS_IN_YEAR, Types.RateConvention.SpotRate);
        int256 rateTruth  = (exitCrt - entryCrt) / yearInt;

        assertEq(rateTruth, -0.05e18, "truth = -5%");
        assertLt(rateFixed, int256(0), "corrected rate must be negative");
        // Within 1 wei of truth
        int256 diff = rateFixed > rateTruth ? rateFixed - rateTruth : rateTruth - rateFixed;
        assertLe(diff, int256(1), "negative-rate correction within 1 wei of truth");
    }

    /// @notice Cumulative convention path must remain unchanged after the patch (same answer as pre-patch).
    function test_cumulativeConvention_isUnchangedByPatch() public pure {
        // Use any two index values — for Cumulative, the function must give the raw ratio rate
        uint256 idx1 = 1.10e27;
        uint256 idx2 = 1.30e27;

        int256 rate = SwapFormulas.deriveRateFromIndex(idx1, idx2, SECONDS_IN_YEAR, Types.RateConvention.Cumulative);
        // (1.30/1.10 - 1) = 0.18181818…
        assertEq(rate, 181_818_181_818_181_818, "Cumulative path unchanged: raw ratio rate preserved");
    }

    /// @notice For very short windows / tiny rate movements, the two methods converge.
    ///         This proves the discrepancy is structural to non-trivial windows, not a
    ///         constant offset.
    function test_spotRate_smallMovementsConverge() public pure {
        // 5% for 1 day, then 5% for 1 more day (constant rate, very small accumulation)
        int256 oneDay = int256(86400);
        int256 crt1 = int256(0.05e18) * oneDay;
        int256 crt2 = int256(0.05e18) * (oneDay + oneDay);

        uint256 index1 = SwapFormulas.indexFromCumulativeRateTime(crt1);
        uint256 index2 = SwapFormulas.indexFromCumulativeRateTime(crt2);

        int256 rateViaIndex = SwapFormulas.deriveRateFromIndex(index1, index2, uint256(oneDay), Types.RateConvention.Cumulative);
        int256 rateViaCrt   = (crt2 - crt1) / oneDay;

        // Truth = 5%
        assertEq(rateViaCrt, 0.05e18, "CRT-diff = 5%");

        // Index-ratio should be close to 5%, with bias < 1 basis point (~1e14 in WAD)
        int256 bias = rateViaCrt - rateViaIndex;
        if (bias < 0) bias = -bias;
        assertLt(bias, 1e14, "small-window bias < 1bp");
    }
}
