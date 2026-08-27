// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "./mocks/SwapFormulasTestWrapper.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/// @title CompoundAccruedFixedPaymentTest
/// @notice Unit tests for SwapFormulas.calculateCompoundAccruedFixedPayment — the interim fixed-leg
///         accrual used by the liquidation gate and net-amount view under the Cumulative convention.
///
///         A full-tenor compounded-equivalent (bumped) base quote is a rate B with
///         B·term/YEAR == exp(r·term/YEAR) − 1. Straight-line proration of B overstates the
///         fixed leg before maturity (chord above the convex curve), which can flag a fairly-priced
///         swap as liquidatable mid-life. The compounded accrual notional·((1 + B·term/YEAR)^(t/term) − 1)
///         == notional·(exp(r·t/YEAR) − 1) mirrors the convex floating leg, collapsing the phantom.
contract CompoundAccruedFixedPaymentTest is Test {
    uint256 constant WAD = 1e18;
    int256 constant WAD_INT = 1e18;
    uint256 constant YEAR = 31536000;

    SwapFormulasTestWrapper internal f;

    function setUp() public {
        f = new SwapFormulasTestWrapper();
    }

    // ── Helpers ────────────────────────────────────────────────────────

    /// @dev Compounded-equivalent (bumped) full-tenor rate B from a continuously-compounded annual rate
    ///      r over `term`: B = (exp(r·term/YEAR) − 1)·YEAR/term.
    function _bumpedRate(int256 rWad, uint256 term) internal pure returns (int256) {
        int256 x = (rWad * int256(term)) / int256(YEAR);
        int256 growth = FixedPointMathLib.expWad(x) - WAD_INT;
        return (growth * int256(YEAR)) / int256(term);
    }

    /// @dev Independent expected value: notional·(exp(r·elapsed/YEAR) − 1).
    function _expectedCompound(uint256 notional, int256 rWad, uint256 elapsed) internal pure returns (uint256) {
        int256 e = (rWad * int256(elapsed)) / int256(YEAR);
        int256 growth = FixedPointMathLib.expWad(e) - WAD_INT;
        return (notional * uint256(growth)) / WAD;
    }

    // ── Tests ──────────────────────────────────────────────────────────

    /// At maturity (elapsed == term) the compounded value must equal the straight line exactly, so
    /// settlement — which values over the full term — is provably unchanged by the fix.
    function test_MaturityInvariance() public view {
        uint256 notional = 1_000_000e6;
        uint256[3] memory terms = [uint256(7 days), 90 days, 365 days];
        int256[3] memory rates = [int256(0.03e18), int256(0.2e18), int256(0.9e18)];
        for (uint256 i; i < terms.length; i++) {
            int256 B = _bumpedRate(rates[i], terms[i]);
            int256 compound = f.calculateCompoundAccruedFixedPayment(notional, B, terms[i], terms[i]);
            int256 linear = f.calculateSwapPayment(notional, B, terms[i], 0, 0);
            assertEq(compound, linear, "compound must equal linear at maturity");
        }
    }

    /// Interior of the term: compounded accrual sits strictly below the straight line for a positive
    /// rate (a convex curve lies under its chord). This is the phantom the fix removes.
    function test_InteriorStrictlyBelowLinear() public view {
        uint256 notional = 1_000_000e6;
        uint256 term = 365 days;
        int256 B = _bumpedRate(0.5e18, term); // 50% continuously-compounded
        uint256 half = term / 2;
        int256 compound = f.calculateCompoundAccruedFixedPayment(notional, B, half, term);
        int256 linear = f.calculateSwapPayment(notional, B, half, 0, 0);
        assertGt(compound, 0, "compound positive");
        assertLt(compound, linear, "compound below linear mid-life (positive convexity)");
    }

    /// The compounded accrual matches the exact exponential notional·(exp(r·t/YEAR) − 1) — the same
    /// value a Cumulative floating leg realizes when the swap is fairly priced, so net ≈ 0 mid-life.
    function test_MatchesExactExponential() public view {
        uint256 notional = 1_000_000e6;
        uint256 term = 365 days;
        int256 r = 0.5e18;
        int256 B = _bumpedRate(r, term);
        uint256[3] memory ts = [uint256(1 days), term / 2, term - 1 days];
        for (uint256 i; i < ts.length; i++) {
            uint256 got = uint256(f.calculateCompoundAccruedFixedPayment(notional, B, ts[i], term));
            uint256 want = _expectedCompound(notional, r, ts[i]);
            // ln/exp round-trip + integer B: tolerate 0.01% relative.
            assertApproxEqRel(got, want, 1e14, "compound must equal exact exponential");
        }
    }

    /// Quantifies the two closed forms at half term: linear == notional·(exp(x)−1)/2 while
    /// compound == notional·(exp(x/2)−1), and the gap (linear − compound) is strictly positive.
    function test_PhantomGapMatchesFindingFormula() public view {
        uint256 notional = 1_000_000e6;
        uint256 term = 365 days;
        int256 r = 0.5e18;
        int256 x = (r * int256(term)) / int256(YEAR); // r·T/YEAR
        int256 B = _bumpedRate(r, term);
        uint256 half = term / 2;

        uint256 linear = uint256(f.calculateSwapPayment(notional, B, half, 0, 0));
        uint256 compound = uint256(f.calculateCompoundAccruedFixedPayment(notional, B, half, term));

        // linear == notional·(exp(x) − 1)·(half/term) == notional·(exp(x) − 1)/2
        uint256 linWant = (notional * uint256(FixedPointMathLib.expWad(x) - WAD_INT)) / WAD / 2;
        // compound == notional·(exp(x/2) − 1)
        uint256 cmpWant = (notional * uint256(FixedPointMathLib.expWad(x / 2) - WAD_INT)) / WAD;

        assertApproxEqRel(linear, linWant, 1e14, "linear == chord of the full-term leg");
        assertApproxEqRel(compound, cmpWant, 1e14, "compound == exp(x/2) - 1");
        assertGt(linear, compound, "phantom gap is positive");
    }

    /// Degenerate inputs return 0 without reverting.
    function test_ZeroAndDegenerate() public view {
        uint256 notional = 1_000_000e6;
        uint256 term = 365 days;
        int256 B = _bumpedRate(0.2e18, term);
        assertEq(f.calculateCompoundAccruedFixedPayment(notional, B, 0, term), 0, "elapsed 0");
        assertEq(f.calculateCompoundAccruedFixedPayment(notional, B, term / 2, 0), 0, "term 0");
        assertEq(f.calculateCompoundAccruedFixedPayment(notional, 0, term / 2, term), 0, "rate 0");
        assertEq(f.calculateCompoundAccruedFixedPayment(0, B, term / 2, term), 0, "notional 0");
    }

    /// Negative fixed rate: still collapses to the straight line at maturity and stays signed,
    /// with no revert (lnWad domain guarded by the straight-line fallback).
    function test_NegativeRate() public view {
        uint256 notional = 1_000_000e6;
        uint256 term = 365 days;
        int256 B = -0.1e18; // negative fixed rate quoted directly
        uint256 half = term / 2;
        assertEq(
            f.calculateCompoundAccruedFixedPayment(notional, B, term, term),
            f.calculateSwapPayment(notional, B, term, 0, 0),
            "negative rate: maturity invariance"
        );
        assertLt(f.calculateCompoundAccruedFixedPayment(notional, B, half, term), 0, "negative mid-life");
    }

    // ── accruedFixedLeg: base compounds, fee slice stays linear ────────

    /// The fee slice (utilFee + riskPremium) accrues LINEARLY on top of the compounded base — it is
    /// NOT folded into the compounded curve. Guards against understating high-fee BUY_FIXED legs.
    function test_AccruedFixedLeg_FeesLinearNotCompounded() public view {
        uint256 notional = 1_000_000e6;
        uint256 term = 365 days;
        int256 base = _bumpedRate(0.5e18, term); // compounded-equivalent (bumped) base
        uint256 fee = 0.05e18; // 5% — high-fee market
        uint256 half = term / 2;

        int256 got = f.accruedFixedLeg(notional, base, fee, 0, half, term, true);
        int256 want = f.calculateCompoundAccruedFixedPayment(notional, base, half, term)
            + f.calculateSwapPayment(notional, int256(0), half, fee, 0);
        assertEq(got, want, "fee slice must be linear on top of the compounded base");

        // Must differ from (and exceed) compounding the all-in rate — proving fees aren't swallowed.
        int256 allInCompound = f.calculateCompoundAccruedFixedPayment(notional, base + int256(fee), half, term);
        assertGt(got, allInCompound, "decomposition exceeds compounding the all-in rate");
    }

    /// compound == false → linear base + linear fee == straight-line all-in (swapRate) proration.
    function test_AccruedFixedLeg_LinearWhenNotCompounded() public view {
        uint256 notional = 1_000_000e6;
        uint256 term = 365 days;
        int256 base = 0.1e18;
        uint256 fee = 0.02e18;
        uint256 half = term / 2;
        int256 got = f.accruedFixedLeg(notional, base, fee, 0, half, term, false);
        int256 want = f.calculateSwapPayment(notional, base + int256(fee), half, 0, 0);
        assertEq(got, want, "non-compound path == linear swapRate");
    }

    /// At maturity the compounded base collapses to the straight line, so base + fee == linear swapRate
    /// over the full term — settlement is unchanged regardless of the fee split.
    function test_AccruedFixedLeg_MaturityEqualsLinearSwapRate() public view {
        uint256 notional = 1_000_000e6;
        uint256 term = 365 days;
        int256 base = _bumpedRate(0.3e18, term);
        uint256 fee = 0.03e18;
        int256 got = f.accruedFixedLeg(notional, base, fee, 0, term, term, true);
        int256 want = f.calculateSwapPayment(notional, base + int256(fee), term, 0, 0);
        assertEq(got, want, "maturity: compounded base + linear fee == linear swapRate");
    }

    /// Property: for a positive bumped rate, compounded accrual never exceeds the straight line, and
    /// equals it exactly at maturity — across a wide band of notional/rate/term/elapsed.
    function testFuzz_CompoundNeverExceedsLinear(
        uint256 notional,
        uint256 rRaw,
        uint256 term,
        uint256 elapsed
    ) public view {
        notional = bound(notional, 1e6, 1e15);
        int256 r = int256(bound(rRaw, 1e15, 2e18)); // 0.1% .. 200%
        term = bound(term, 1 days, 5 * 365 days); // keeps x = r·term/YEAR <= ~10, well inside expWad
        elapsed = bound(elapsed, 0, term);
        int256 B = _bumpedRate(r, term);

        int256 compound = f.calculateCompoundAccruedFixedPayment(notional, B, elapsed, term);
        int256 linear = f.calculateSwapPayment(notional, B, elapsed, 0, 0);
        assertLe(compound, linear, "convex <= chord for positive rate");
        if (elapsed == term) assertEq(compound, linear, "exact at maturity");
    }

    /// Regression: the non-compound (BUY_FIXED) path must not introduce a revert a swap that opened
    /// cannot otherwise hit. At entry swapRate is built as baseRate + safeCast(utilFee) +
    /// safeCast(riskPremium) — each cast in range, the running sum kept in range by a negative baseRate
    /// offset. Casting the COMBINED utilFee+riskPremium would overflow int256 here even though swapRate
    /// is valid; separate casts (matching entry) must not revert and must equal the stored-swapRate path.
    function test_AccruedFixedLeg_NoOverflowRevert_WhenFeesSumExceedsInt256() public view {
        uint256 hugeUtilFee = uint256(type(int256).max);
        uint256 riskPremium = 1; // utilFee + riskPremium == 2^255 > int256.max -> combined cast reverts
        int256 baseRate = -type(int256).max; // offsets utilFee so swapRate stays in range (== 1)

        // swapRate == baseRate + int(utilFee) + int(riskPremium) == 1 — a swap with these fees opens fine.
        int256 swapRate = baseRate + int256(hugeUtilFee) + int256(riskPremium);
        assertEq(swapRate, int256(1), "swapRate in range via negative baseRate offset");

        // Must not revert (pre-fix reverts on safeCast(utilFee + riskPremium)) and must match swapRate path.
        int256 got = f.accruedFixedLeg(1_000_000e6, baseRate, hugeUtilFee, riskPremium, 30 days, 365 days, false);
        int256 want = f.calculateSwapPayment(1_000_000e6, swapRate, 30 days, 0, 0);
        assertEq(got, want, "accrued == calculateSwapPayment(swapRate), no revert");
    }
}
