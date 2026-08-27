// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/lib/SwapFormulas.sol";
import {Types} from "../contracts/interfaces/Types.sol";

/// @title EarlyExitCrossTermConvention
/// @notice Guards the early-exit floating-leg consistency across all three rate conventions.
///
/// Background (Guardian/Sentry finding): early-exit settlement prices the *accrued* floating leg
/// from the index that `deriveRateFromIndex` returns for the market's convention, and the
/// *remaining* floating leg as a simple `notional·projectedRate·Δt/YEAR` payment.
///
///   - SpotRate / SpotCompoundRate: `deriveRateFromIndex` linearizes the accrued leg back into
///     cumulative rate·time space (the `entryIdx/INITIAL` correction and the `ln` respectively),
///     so accrued and remaining are already in the same additive space and compose with NO
///     cross-term. The fix must be a strict no-op here.
///
///   - Cumulative (the convention used by every production market): the accrued leg is
///     multiplicative, `notional·(currentIdx/entryIdx − 1)`, so the full-term floating leg
///     `notional·(closeIdx/entryIdx − 1)` carries a `currentIdx/entryIdx` factor on the remaining
///     piece. Dropping it understates the remaining leg and can flip `projectedFavorsBuyer`.
///
/// `SwapFormulas.cumulativeRemainingCrossTerm` supplies the missing piece for Cumulative and
/// returns 0 for the additive conventions. These tests pin both halves of that contract.
contract EarlyExitCrossTermConventionTest is Test {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 31536000;
    uint256 internal constant HALF_YEAR = YEAR / 2;

    // The finding's validated scenario: 1y BUY_FLOATING, exited at half-term.
    uint256 internal constant NOTIONAL = 1_000_000e6; // 1e12, 1M USDC at 6 decimals
    uint256 internal constant ENTRY_IDX = RAY; // entered at INITIAL_INDEX
    uint256 internal constant CURRENT_IDX = 1.149e27; // ~29.8% APR over half a year (1 + 0.298*0.5)
    int256 internal constant PROJECTED_RATE = 0.299e18; // 29.9% projected remaining rate

    /// @dev Fee-free remaining floating base used throughout: notional·projectedRate·remaining/YEAR.
    function _remainingBase() internal pure returns (int256) {
        return SwapFormulas.calculateSwapPayment(NOTIONAL, PROJECTED_RATE, HALF_YEAR, 0, 0);
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Cumulative: the cross-term is present and closes the full-term gap exactly.
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice accrued + remaining + crossTerm must equal the full-term floating leg derived
    ///         independently by projecting a closing index forward (Cumulative convention).
    function test_cumulative_crossTerm_closesFullTermGap() public pure {
        int256 remainingBase = _remainingBase();

        // Accrued leg [entry, now], priced exactly as settlement does.
        int256 accruedRate = SwapFormulas.deriveRateFromIndex(ENTRY_IDX, CURRENT_IDX, HALF_YEAR, Types.RateConvention.Cumulative);
        int256 accruedBase = SwapFormulas.calculateSwapPayment(NOTIONAL, accruedRate, HALF_YEAR, 0, 0);

        // The fix's correction term.
        int256 crossTerm = SwapFormulas.cumulativeRemainingCrossTerm(
            remainingBase, ENTRY_IDX, CURRENT_IDX, Types.RateConvention.Cumulative
        );

        // Independent ground truth: project the closing index multiplicatively from the current
        // index, then derive the full-term leg over [entry, close]. This path never touches the
        // cross-term helper, so matching it proves the helper's algebra.
        uint256 closeIdx = SwapFormulas.calculateNewRateIndex(CURRENT_IDX, PROJECTED_RATE, HALF_YEAR);
        int256 fullRate = SwapFormulas.deriveRateFromIndex(ENTRY_IDX, closeIdx, YEAR, Types.RateConvention.Cumulative);
        int256 fullLeg = SwapFormulas.calculateSwapPayment(NOTIONAL, fullRate, YEAR, 0, 0);

        int256 reconstructed = accruedBase + remainingBase + crossTerm;

        // Two independent computations of the full-term floating leg agree to within rounding.
        assertApproxEqAbs(uint256(reconstructed), uint256(fullLeg), 1e4, "cross-term must close full-term gap");

        // The gap the OLD code left (full - accrued - remaining) is exactly the cross-term.
        int256 oldGap = fullLeg - accruedBase - remainingBase;
        assertApproxEqAbs(uint256(oldGap), uint256(crossTerm), 1e4, "dropped gap == cross-term");

        // And it is material: ~2.2% of notional in this scenario, not dust.
        assertGt(uint256(crossTerm), (NOTIONAL * 2) / 100, "cross-term should exceed 2% of notional here");
    }

    /// @notice Pin the exact cross-term value for the finding's scenario (regression anchor).
    function test_cumulative_crossTerm_exactValue() public pure {
        // remainingBase = 1e12 * 0.299 * 0.5 = 149_500_000_000
        // crossTerm     = remainingBase * (1.149e27 - 1e27) / 1e27 = remainingBase * 0.149
        //               = 149_500_000_000 * 0.149 = 22_275_500_000  (~2.22755% of notional)
        int256 crossTerm = SwapFormulas.cumulativeRemainingCrossTerm(
            _remainingBase(), ENTRY_IDX, CURRENT_IDX, Types.RateConvention.Cumulative
        );
        assertEq(crossTerm, int256(22_275_500_000), "exact cross-term for finding's scenario");
    }

    /// @notice Negative remaining base (negative projected rate) keeps the cross-term sign.
    function test_cumulative_crossTerm_signPreserved() public pure {
        int256 pos = SwapFormulas.cumulativeRemainingCrossTerm(
            _remainingBase(), ENTRY_IDX, CURRENT_IDX, Types.RateConvention.Cumulative
        );
        int256 neg = SwapFormulas.cumulativeRemainingCrossTerm(
            -_remainingBase(), ENTRY_IDX, CURRENT_IDX, Types.RateConvention.Cumulative
        );
        assertEq(neg, -pos, "cross-term sign follows the base sign");
    }

    /// @notice The crux of the finding: in a Cumulative BUY_FLOATING market the dropped cross-term
    ///         flips `projectedFavorsBuyer` from TRUE (buyer forfeits the remaining leg and walks)
    ///         to FALSE (buyer still owes the pool). Reconstructs the exact comparison settlement
    ///         makes — `remainingFixedPayment > remainingFloatingPayment` — for the finding's numbers.
    ///         Fees are left at 0 (the hardest case: real BUY_FLOATING fees only enlarge the floating
    ///         leg, strengthening the flip).
    function test_cumulative_BUY_FLOATING_projectedFavorsBuyer_flip() public pure {
        // Fixed leg the buyer receives: 30% base rate over the remaining half-term.
        int256 remainingFixed = SwapFormulas.calculateSwapPayment(NOTIONAL, 0.30e18, HALF_YEAR, 0, 0);
        // Floating leg the buyer pays, as the OLD code priced it (simple, no cross-term).
        int256 remainingFloatingNoCross = _remainingBase();
        // Same leg with the fix applied.
        int256 crossTerm = SwapFormulas.cumulativeRemainingCrossTerm(
            remainingFloatingNoCross, ENTRY_IDX, CURRENT_IDX, Types.RateConvention.Cumulative
        );
        int256 remainingFloatingFixed = remainingFloatingNoCross + crossTerm;

        // BUY_FLOATING: projectedFavorsBuyer == (remainingFixed > remainingFloating).
        bool favorsBuyer_oldCode = remainingFixed > remainingFloatingNoCross;
        bool favorsBuyer_fixed = remainingFixed > remainingFloatingFixed;

        assertTrue(favorsBuyer_oldCode, "OLD: buyer wrongly classified as favored -> forfeits & walks");
        assertFalse(favorsBuyer_fixed, "FIXED: buyer correctly owes the remaining leg");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Additive conventions: the fix must be a strict no-op (zero cross-term).
    // ─────────────────────────────────────────────────────────────────────────

    function test_spotRate_crossTerm_isZero() public pure {
        // Even with a fully grown index, SpotRate gets no correction — deriveRateFromIndex
        // already linearized the accrued leg into rate·time space.
        int256 crossTerm = SwapFormulas.cumulativeRemainingCrossTerm(
            _remainingBase(), ENTRY_IDX, CURRENT_IDX, Types.RateConvention.SpotRate
        );
        assertEq(crossTerm, int256(0), "SpotRate must receive no cross-term");
    }

    function test_spotCompoundRate_crossTerm_isZero() public pure {
        int256 crossTerm = SwapFormulas.cumulativeRemainingCrossTerm(
            _remainingBase(), ENTRY_IDX, CURRENT_IDX, Types.RateConvention.SpotCompoundRate
        );
        assertEq(crossTerm, int256(0), "SpotCompoundRate must receive no cross-term");
    }

    /// @notice Fuzz the index across both additive conventions: always zero, never a regression.
    function testFuzz_additiveConventions_crossTermAlwaysZero(uint256 currentIdx, int256 base) public pure {
        currentIdx = bound(currentIdx, 1, 1e40);
        base = bound(base, int256(0), int256(type(int128).max));
        assertEq(
            SwapFormulas.cumulativeRemainingCrossTerm(base, ENTRY_IDX, currentIdx, Types.RateConvention.SpotRate),
            int256(0),
            "SpotRate cross-term must be zero for any index"
        );
        assertEq(
            SwapFormulas.cumulativeRemainingCrossTerm(base, ENTRY_IDX, currentIdx, Types.RateConvention.SpotCompoundRate),
            int256(0),
            "SpotCompoundRate cross-term must be zero for any index"
        );
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Cumulative edge cases: only a strictly grown index contributes.
    // ─────────────────────────────────────────────────────────────────────────

    function test_cumulative_flatIndex_isZero() public pure {
        int256 crossTerm = SwapFormulas.cumulativeRemainingCrossTerm(
            _remainingBase(), ENTRY_IDX, ENTRY_IDX, Types.RateConvention.Cumulative
        );
        assertEq(crossTerm, int256(0), "no growth => no cross-term");
    }

    function test_cumulative_indexBelowEntry_isZero() public pure {
        // Cumulative is monotonic-non-decreasing in practice; defensively, a below-entry read
        // must not produce a negative correction.
        int256 crossTerm = SwapFormulas.cumulativeRemainingCrossTerm(
            _remainingBase(), ENTRY_IDX, ENTRY_IDX - 1, Types.RateConvention.Cumulative
        );
        assertEq(crossTerm, int256(0), "index below entry => no cross-term");
    }

    function test_cumulative_zeroEntryIndex_isZero() public pure {
        int256 crossTerm = SwapFormulas.cumulativeRemainingCrossTerm(
            _remainingBase(), 0, CURRENT_IDX, Types.RateConvention.Cumulative
        );
        assertEq(crossTerm, int256(0), "zero entry index guarded (no div-by-zero)");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // cumulativeRemainingCorrection: raw-quote compounding + cross-term.
    // The raw BUY_FLOATING quote is continuously compounded; pricing it linearly
    // projects currentIdx·(1 + u) while the reference index realizes
    // currentIdx·exp(u), u = r·Δt/YEAR. The correction adds the convexity
    // N·(exp(u) − 1 − u) and applies the cross-term to the compounded base.
    // The bumped BUY_FIXED quote already collapses to exp(u) − 1 under linear
    // pricing, so its correction is the cross-term alone.
    // ─────────────────────────────────────────────────────────────────────────

    uint256 internal constant WAD = 1e18;

    function _correction(Types.RateType rateType) internal pure returns (int256) {
        return SwapFormulas.cumulativeRemainingCorrection(
            NOTIONAL, PROJECTED_RATE, HALF_YEAR, ENTRY_IDX, CURRENT_IDX, Types.RateConvention.Cumulative, rateType
        );
    }

    /// @notice BUY_FIXED (bumped quote): the correction must be exactly the legacy cross-term
    ///         on the linear base — compounding a compounded-equivalent quote again would
    ///         double-count.
    function test_correction_buyFixed_equalsCrossTermOnly() public pure {
        int256 crossTerm = SwapFormulas.cumulativeRemainingCrossTerm(
            _remainingBase(), ENTRY_IDX, CURRENT_IDX, Types.RateConvention.Cumulative
        );
        assertEq(_correction(Types.RateType.BUY_FIXED), crossTerm, "BUY_FIXED must not gain a convexity term");
    }

    /// @notice BUY_FLOATING (raw quote): linear base + correction must equal the leg implied by
    ///         the compounded closing index, N·(exp(u) − 1)·currentIdx/entryIdx.
    function test_correction_buyFloating_matchesCompoundedClosingIndex() public pure {
        int256 projected = _remainingBase() + _correction(Types.RateType.BUY_FLOATING);

        uint256 u = (uint256(PROJECTED_RATE) * HALF_YEAR) / YEAR;
        uint256 expGrowth = uint256(FixedPointMathLib.expWad(int256(u))) - WAD; // exp(u) − 1
        uint256 expected = Math.mulDiv(Math.mulDiv(NOTIONAL, expGrowth, WAD), CURRENT_IDX, ENTRY_IDX);

        assertApproxEqAbs(uint256(projected), expected, 10, "raw-quote leg must project currentIdx*exp(u)");
        // And the convexity is material here: > 1% of notional beyond the legacy pricing.
        int256 legacy = _remainingBase() + _correction(Types.RateType.BUY_FIXED);
        assertGt(projected - legacy, int256(NOTIONAL / 100), "omitted compounding was material");
    }

    /// @notice Full-term consistency: accrued (realized index growth) + corrected remaining must
    ///         equal the leg over [entry, close] with close = currentIdx·exp(u) — the closing
    ///         index a continuously compounding cumulative source realizes at the projected rate.
    function test_correction_buyFloating_closesCompoundedFullTermGap() public pure {
        int256 accruedRate = SwapFormulas.deriveRateFromIndex(
            ENTRY_IDX, CURRENT_IDX, HALF_YEAR, Types.RateConvention.Cumulative
        );
        int256 accrued = SwapFormulas.calculateSwapPayment(NOTIONAL, accruedRate, HALF_YEAR, 0, 0);
        int256 remaining = _remainingBase() + _correction(Types.RateType.BUY_FLOATING);

        uint256 u = (uint256(PROJECTED_RATE) * HALF_YEAR) / YEAR;
        uint256 closeIdx = Math.mulDiv(CURRENT_IDX, uint256(FixedPointMathLib.expWad(int256(u))), WAD);
        uint256 fullLeg = Math.mulDiv(NOTIONAL, closeIdx - ENTRY_IDX, ENTRY_IDX);

        assertApproxEqAbs(uint256(accrued + remaining), fullLeg, 1e4, "accrued + remaining == compounded full-term leg");
    }

    /// @notice Additive conventions take no correction for either side.
    function test_correction_additiveConventions_zero() public pure {
        assertEq(
            SwapFormulas.cumulativeRemainingCorrection(
                NOTIONAL, PROJECTED_RATE, HALF_YEAR, ENTRY_IDX, CURRENT_IDX,
                Types.RateConvention.SpotRate, Types.RateType.BUY_FLOATING
            ),
            int256(0),
            "SpotRate correction must be zero"
        );
        assertEq(
            SwapFormulas.cumulativeRemainingCorrection(
                NOTIONAL, PROJECTED_RATE, HALF_YEAR, ENTRY_IDX, CURRENT_IDX,
                Types.RateConvention.SpotCompoundRate, Types.RateType.BUY_FIXED
            ),
            int256(0),
            "SpotCompoundRate correction must be zero"
        );
    }

    /// @notice Degenerate inputs contribute no convexity: zero remaining time is fully zero;
    ///         a non-positive projected rate falls back to the legacy cross-term on the
    ///         (possibly negative) linear base.
    function test_correction_degenerateInputs() public pure {
        assertEq(
            SwapFormulas.cumulativeRemainingCorrection(
                NOTIONAL, PROJECTED_RATE, 0, ENTRY_IDX, CURRENT_IDX,
                Types.RateConvention.Cumulative, Types.RateType.BUY_FLOATING
            ),
            int256(0),
            "zero remaining time => zero correction"
        );
        int256 negBase = SwapFormulas.calculateSwapPayment(NOTIONAL, -PROJECTED_RATE, HALF_YEAR, 0, 0);
        int256 negCrossTerm = SwapFormulas.cumulativeRemainingCrossTerm(
            negBase, ENTRY_IDX, CURRENT_IDX, Types.RateConvention.Cumulative
        );
        assertEq(
            SwapFormulas.cumulativeRemainingCorrection(
                NOTIONAL, -PROJECTED_RATE, HALF_YEAR, ENTRY_IDX, CURRENT_IDX,
                Types.RateConvention.Cumulative, Types.RateType.BUY_FLOATING
            ),
            negCrossTerm,
            "negative rate => cross-term only, no convexity"
        );
    }

    /// @notice An exponent past expWad's domain falls back to the linear base (no revert) —
    ///         NAV/view callers must never brick on a malformed oracle rate.
    function test_correction_oversizedExponent_fallsBackLinear() public pure {
        int256 hugeRate = 1000e18; // u = 1000 >> MAX_EXP_INPUT_WAD
        int256 linearBase = SwapFormulas.calculateSwapPayment(NOTIONAL, hugeRate, YEAR, 0, 0);
        int256 crossTerm = SwapFormulas.cumulativeRemainingCrossTerm(
            linearBase, ENTRY_IDX, CURRENT_IDX, Types.RateConvention.Cumulative
        );
        assertEq(
            SwapFormulas.cumulativeRemainingCorrection(
                NOTIONAL, hugeRate, YEAR, ENTRY_IDX, CURRENT_IDX,
                Types.RateConvention.Cumulative, Types.RateType.BUY_FLOATING
            ),
            crossTerm,
            "oversized exponent must degrade to linear pricing, not revert"
        );
    }

    /// @notice The paired-market wedge the correction closes: without it, the same remaining
    ///         index growth is priced as exp on the BUY_FIXED side (bumped quote) but linearly
    ///         on the BUY_FLOATING side (raw quote). With it, both sides project the identical
    ///         closing index.
    function test_correction_closesPairedMarketWedge() public pure {
        uint256 u = (uint256(PROJECTED_RATE) * HALF_YEAR) / YEAR;
        // Bumped quote for the same underlying rate over the same remaining tenor.
        int256 bumpedQuote = ((FixedPointMathLib.expWad(int256(u)) - int256(WAD)) * int256(YEAR)) / int256(HALF_YEAR);

        // BUY_FIXED side: linear pricing of the bumped quote + cross-term.
        int256 fixedSide = SwapFormulas.calculateSwapPayment(NOTIONAL, bumpedQuote, HALF_YEAR, 0, 0)
            + SwapFormulas.cumulativeRemainingCorrection(
                NOTIONAL, bumpedQuote, HALF_YEAR, ENTRY_IDX, CURRENT_IDX,
                Types.RateConvention.Cumulative, Types.RateType.BUY_FIXED
            );
        // BUY_FLOATING side: linear pricing of the raw quote + correction.
        int256 floatingSide = _remainingBase() + _correction(Types.RateType.BUY_FLOATING);

        assertApproxEqAbs(uint256(fixedSide), uint256(floatingSide), 1e4, "both sides must project the same closing index");
    }

    /// @notice Fuzz: on the raw-quote side the convexity term is always non-negative — the
    ///         correction never prices the remaining leg below the legacy cross-term pricing.
    function testFuzz_correction_convexityNonNegative(uint256 rate, uint256 remaining, uint256 currentIdx) public pure {
        rate = bound(rate, 0, 5e18); // 0–500% APR
        remaining = bound(remaining, 0, 2 * YEAR);
        currentIdx = bound(currentIdx, ENTRY_IDX, 10 * ENTRY_IDX);

        int256 linearBase = SwapFormulas.calculateSwapPayment(NOTIONAL, int256(rate), remaining, 0, 0);
        int256 crossTermOnly = SwapFormulas.cumulativeRemainingCrossTerm(
            linearBase, ENTRY_IDX, currentIdx, Types.RateConvention.Cumulative
        );
        int256 corrected = SwapFormulas.cumulativeRemainingCorrection(
            NOTIONAL, int256(rate), remaining, ENTRY_IDX, currentIdx,
            Types.RateConvention.Cumulative, Types.RateType.BUY_FLOATING
        );
        assertGe(corrected, crossTermOnly, "convexity must never reduce the projected leg");
    }
}
