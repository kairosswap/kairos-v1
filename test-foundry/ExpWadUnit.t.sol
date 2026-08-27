// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/lib/SwapFormulas.sol";
import "../contracts/lib/Errors.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/// @notice Thin harness to expose internal expWad for direct testing
contract ExpWadHarness {
    function expWad(int256 x) external pure returns (int256) {
        return FixedPointMathLib.expWad(x);
    }

    function indexFromCumulativeRateTimeCompound(int256 crt) external pure returns (uint256) {
        return SwapFormulas.indexFromCumulativeRateTimeCompound(crt);
    }

    function indexFromCumulativeRateTime(int256 crt) external pure returns (uint256) {
        return SwapFormulas.indexFromCumulativeRateTime(crt);
    }
}

/// @title ExpWadUnitTest
/// @notice Unit tests for expWad and indexFromCumulativeRateTimeCompound
contract ExpWadUnitTest is Test {
    ExpWadHarness public h;

    uint256 constant WAD = 1e18;
    uint256 constant SECONDS_IN_YEAR = 31536000;
    uint256 constant INITIAL_INDEX = 1e27;
    uint256 constant MIN_INDEX = 1e6;

    function setUp() public {
        h = new ExpWadHarness();
    }

    // ── expWad: known values ─────────────────────────────────────────

    function test_expWad_zero() public view {
        int256 result = h.expWad(0);
        assertEq(result, 1e18, "exp(0) = 1");
    }

    function test_expWad_one() public view {
        int256 result = h.expWad(1e18);
        // e ~= 2.718281828459045
        assertApproxEqAbs(result, 2_718281828459045235, 1e3, "exp(1) ~= 2.718e18");
    }

    function test_expWad_negOne() public view {
        int256 result = h.expWad(-1e18);
        // 1/e ~= 0.367879441171442
        assertApproxEqAbs(result, 367879441171442321, 1e3, "exp(-1) ~= 0.368e18");
    }

    function test_expWad_small() public view {
        // exp(0.05) ~= 1.051271096376024
        int256 result = h.expWad(0.05e18);
        assertApproxEqAbs(result, 1_051271096376024000, 1e9, "exp(0.05) ~= 1.0513e18");
    }

    function test_expWad_negSmall() public view {
        // exp(-0.1) ~= 0.904837418035960
        int256 result = h.expWad(-0.1e18);
        assertApproxEqAbs(result, 904837418035959500, 1e9, "exp(-0.1) ~= 0.905e18");
    }

    function test_expWad_two() public view {
        // exp(2) ~= 7.389056098930650
        int256 result = h.expWad(2e18);
        assertApproxEqAbs(result, 7_389056098930650200, 1e3, "exp(2) ~= 7.389e18");
    }

    function test_expWad_negTwo() public view {
        // exp(-2) ~= 0.135335283236613
        int256 result = h.expWad(-2e18);
        assertApproxEqAbs(result, 135335283236612691, 1e3, "exp(-2) ~= 0.135e18");
    }

    // ── expWad: boundary checks ──────────────────────────────────────

    function test_expWad_lowerBound_returnsZero() public view {
        // At the lower boundary, result rounds to 0
        int256 result = h.expWad(-41446531673892822313);
        assertEq(result, 0, "exp(lower bound) = 0");
    }

    function test_expWad_belowLowerBound_returnsZero() public view {
        int256 result = h.expWad(-50e18);
        assertEq(result, 0, "exp(far below) = 0");
    }

    function test_expWad_upperBound_reverts() public {
        vm.expectRevert(FixedPointMathLib.ExpOverflow.selector);
        h.expWad(135305999368893231589);
    }

    function test_expWad_justBelowUpperBound() public view {
        // Should NOT revert
        int256 result = h.expWad(135305999368893231588);
        assertTrue(result > 0, "just below upper bound should not revert");
    }

    // ── expWad: monotonicity ─────────────────────────────────────────

    function test_expWad_monotonicallyIncreasing() public view {
        int256 prev = h.expWad(-10e18);
        for (int256 x = -9e18; x <= 10e18; x += 1e18) {
            int256 curr = h.expWad(x);
            assertTrue(curr > prev, "exp should be monotonically increasing");
            prev = curr;
        }
    }

    // ── indexFromCumulativeRateTimeCompound ───────────────────────────

    function test_indexFromCRT_zero() public view {
        // CRT = 0 → exp(0) = 1 → INITIAL_INDEX
        uint256 result = h.indexFromCumulativeRateTimeCompound(0);
        assertEq(result, INITIAL_INDEX, "CRT=0 should give INITIAL_INDEX");
    }

    function test_indexFromCRT_5pct_1year() public view {
        // CRT = 0.05e18 * YEAR
        int256 crt = 0.05e18 * int256(SECONDS_IN_YEAR);
        uint256 result = h.indexFromCumulativeRateTimeCompound(crt);
        // Expected: 1e27 * exp(0.05) ~= 1.05127e27
        uint256 expected = 1_051271096376024000e9; // exp(0.05) * 1e27
        assertApproxEqAbs(result, expected, 1e18, "5% compound 1yr index");
    }

    function test_indexFromCRT_negative_10pct() public view {
        // CRT = -0.1e18 * YEAR
        int256 crt = -0.1e18 * int256(SECONDS_IN_YEAR);
        uint256 result = h.indexFromCumulativeRateTimeCompound(crt);
        // Expected: 1e27 * exp(-0.1) ~= 0.90484e27
        uint256 expected = 904837418035959500e9;
        assertApproxEqAbs(result, expected, 1e18, "-10% compound 1yr index");
    }

    function test_indexFromCRT_100pct_1year() public view {
        // CRT = 1e18 * YEAR → exp(1) ~= 2.718
        int256 crt = 1e18 * int256(SECONDS_IN_YEAR);
        uint256 result = h.indexFromCumulativeRateTimeCompound(crt);
        uint256 expected = 2_718281828459045235e9;
        assertApproxEqAbs(result, expected, 1e18, "100% compound 1yr index");
    }

    function test_indexFromCRT_extremeNegative_clampsMinIndex() public view {
        // CRT so negative that exp → 0 → MIN_INDEX
        // -42e18 * YEAR → exponent = -42e18 → below expWad lower bound → returns 0
        int256 crt = -42e18 * int256(SECONDS_IN_YEAR);
        uint256 result = h.indexFromCumulativeRateTimeCompound(crt);
        assertEq(result, MIN_INDEX, "extreme negative CRT should clamp at MIN_INDEX");
    }

    // ── Compound vs Simple: divergence ───────────────────────────────

    function test_compound_higherThanSimple_positiveRate() public view {
        // For positive rates, compound > simple
        int256 crt = 0.05e18 * int256(SECONDS_IN_YEAR);
        uint256 compound = h.indexFromCumulativeRateTimeCompound(crt);
        uint256 simple = h.indexFromCumulativeRateTime(crt);
        assertTrue(compound > simple, "compound > simple for positive rates");
    }

    function test_compound_lowerThanSimple_negativeRate() public view {
        // For negative rates, compound > simple (less decay with exp)
        // exp(-0.1) ~= 0.9048 vs 1 - 0.1 = 0.9
        int256 crt = -0.1e18 * int256(SECONDS_IN_YEAR);
        uint256 compound = h.indexFromCumulativeRateTimeCompound(crt);
        uint256 simple = h.indexFromCumulativeRateTime(crt);
        assertTrue(compound > simple, "compound decays less than simple for negative rates");
    }

    function test_compound_convergesToSimple_smallRates() public view {
        // For very small rates, compound ~= simple (Taylor: e^x ~= 1+x for small x)
        int256 crt = 0.001e18 * int256(SECONDS_IN_YEAR); // 0.1% rate
        uint256 compound = h.indexFromCumulativeRateTimeCompound(crt);
        uint256 simple = h.indexFromCumulativeRateTime(crt);
        // Difference should be tiny (< 0.0001% of index)
        uint256 diff = compound > simple ? compound - simple : simple - compound;
        assertTrue(diff < INITIAL_INDEX / 1e6, "compound ~= simple for small rates");
    }
}
