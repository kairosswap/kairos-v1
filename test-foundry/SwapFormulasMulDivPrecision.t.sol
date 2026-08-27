// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/lib/SwapFormulas.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title SwapFormulasMulDivPrecisionTest
/// @notice Unit tests for the single-rounding, overflow-safe refactor of calculateAvailableLiquidity
///         and calculateMaxLeverage (audit finding L-02).
///
///         Pre-refactor, both functions divided by effectiveRate first and only then scaled by
///         SECONDS_IN_YEAR/term (or WAD/term). That intermediate floor could zero out real capacity
///         when effectiveRate exceeded the first product — reachable because baseRate is oracle-driven
///         and uncapped. The refactor computes one full-precision value via a 512-bit decomposition:
///         mulDiv(., leverageFactor, effectiveRate) / term, relying on the floor-nesting identity
///         floor(floor(x/R)/T) == floor(x/(R*T)). This both removes the premature floor-to-zero and
///         avoids ever forming the effectiveRate*term plain-uint256 denominator, which would overflow
///         (and revert) at a large oracle rate.
contract SwapFormulasMulDivPrecisionTest is Test {
    uint256 constant SECONDS_IN_YEAR = 31536000;
    uint256 constant WAD = 1e18;
    // Smallest createMarket-valid swapTerm: E704 floors bucketInterval at 1200s and caps it at
    // swapTerm, and E729 (bucketInterval * MAX_ACTIVE_WINDOWS(7) >= swapTerm) is satisfied by
    // interval == term, so term == 1200s is valid — and it maximizes the SECONDS_IN_YEAR/term
    // rounding effects these tests stress.
    uint256 constant MIN_TERM = 1200;

    /// @dev External helper so a plain effectiveRate*term multiply can be wrapped in expectRevert,
    ///      documenting the overflow the decomposition avoids.
    function plainDenominator(uint256 effRate, uint256 term) external pure returns (uint256) {
        return effRate * term;
    }

    // Pre-refactor two-step forms, reproduced verbatim, so tests can prove the new code never returns
    // less than the old and recovers value the old discarded.
    function _oldAvailableLiquidity(
        uint256 poolCollateral,
        int256 baseRate,
        uint256 term,
        uint256 leverageMultiplier
    ) internal pure returns (uint256) {
        uint256 numerator = Math.mulDiv(poolCollateral, leverageMultiplier, SwapFormulas.effectiveRate(baseRate));
        return Math.mulDiv(numerator, SECONDS_IN_YEAR, term);
    }

    function _oldMaxLeverage(
        int256 swapRateWad,
        uint256 term,
        uint256 leverageMultiplierWad
    ) internal pure returns (uint256) {
        uint256 numerator = Math.mulDiv(leverageMultiplierWad, SECONDS_IN_YEAR, SwapFormulas.effectiveRate(swapRateWad));
        return Math.mulDiv(numerator, WAD, term);
    }

    // ───────────────────────── calculateAvailableLiquidity ─────────────────────────

    /// @notice In the normal regime (no intermediate flooring) the refactor matches the old two-step.
    function test_availableLiquidity_parity_normalRegime() public pure {
        uint256 pool = 1_000_000e6; // 1M USDC
        int256 rate = 0.05e18; // 5%
        uint256 term = 30 days;
        uint256 lev = 1e18; // 1x

        uint256 newVal = SwapFormulas.calculateAvailableLiquidity(pool, rate, term, lev);
        uint256 oldVal = _oldAvailableLiquidity(pool, rate, term, lev);
        assertEq(newVal, oldVal, "normal-regime parity");
    }

    /// @notice The refactor recovers capacity the two-step floored to zero.
    /// @dev effectiveRate (2e24) exceeds poolCollateral*leverageMultiplier (1e24), so the old first
    ///      division floored to 0 and the short-tenor multiplier had nothing to scale. The rate is
    ///      exaggerated to make the flooring visible at a clean pool size; the mechanism is identical
    ///      at smaller scales and is reachable because baseRate is oracle-driven and uncapped.
    function test_availableLiquidity_recoversCapacity() public pure {
        uint256 pool = 1e6; // 1 USDC
        int256 rate = 2e24;
        uint256 term = MIN_TERM;
        uint256 lev = 1e18;

        assertEq(_oldAvailableLiquidity(pool, rate, term, lev), 0, "old two-step floored to zero");

        uint256 newVal = SwapFormulas.calculateAvailableLiquidity(pool, rate, term, lev);
        uint256 expected = Math.mulDiv(pool, lev * SECONDS_IN_YEAR, SwapFormulas.effectiveRate(rate)) / term;
        assertEq(newVal, expected, "new equals full-precision value");
        assertGt(newVal, 0, "new recovers non-zero capacity");
    }

    /// @notice The refactor is never less than the two-step and exceeds it by < SECONDS_IN_YEAR/term.
    function test_availableLiquidity_conservativeAndBounded() public pure {
        uint256 pool = 7; // dust-scale pool to exercise the rounding edge
        int256 rate = 3e18; // 300%
        uint256 term = MIN_TERM;
        uint256 lev = 1e18;

        uint256 oldVal = _oldAvailableLiquidity(pool, rate, term, lev);
        uint256 newVal = SwapFormulas.calculateAvailableLiquidity(pool, rate, term, lev);

        assertGe(newVal, oldVal, "new >= old (never less capacity)");
        assertLe(newVal - oldVal, SECONDS_IN_YEAR / term + 1, "difference bounded by YEAR/term");
    }

    /// @notice A huge oracle rate makes effectiveRate*term overflow uint256; the decomposition still
    ///         returns a correct (zero) capacity instead of reverting — important because this function
    ///         feeds view/oracle read paths (ImpliedBaseRate, Views) where a revert has wide blast radius.
    function test_availableLiquidity_hugeRate_noRevert() public {
        uint256 pool = 1e30;
        int256 rate = type(int256).max; // effectiveRate ~5.78e76
        uint256 term = 1e10;
        uint256 lev = 18e18;

        // The plain effectiveRate*term denominator the naive single-mulDiv would form overflows.
        vm.expectRevert(stdError.arithmeticError);
        this.plainDenominator(SwapFormulas.effectiveRate(rate), term);

        // The decomposition does not form it, so it returns 0 without reverting.
        assertEq(SwapFormulas.calculateAvailableLiquidity(pool, rate, term, lev), 0, "huge rate -> 0, no revert");
    }

    /// @notice Regression: zero pool collateral still yields zero liquidity.
    function test_availableLiquidity_zeroCollateral() public pure {
        assertEq(SwapFormulas.calculateAvailableLiquidity(0, 0.05e18, 30 days, 1e18), 0);
    }

    /// @notice Monotonic in poolCollateral — preserves availableLiquidity <= totalLiquidity (E707).
    function test_availableLiquidity_monotonicInCollateral() public pure {
        int256 rate = 0.07e18;
        uint256 term = 30 days;
        uint256 lev = 2e18;
        uint256 less = SwapFormulas.calculateAvailableLiquidity(500_000e6, rate, term, lev);
        uint256 more = SwapFormulas.calculateAvailableLiquidity(1_000_000e6, rate, term, lev);
        assertGe(more, less, "more collateral -> >= liquidity");
    }

    // ───────────────────────── calculateMaxLeverage ─────────────────────────

    function test_maxLeverage_parity_normalRegime() public pure {
        int256 rate = 0.08e18;
        uint256 term = 90 days;
        uint256 lev = 2e18;

        uint256 newVal = SwapFormulas.calculateMaxLeverage(rate, term, lev);
        uint256 oldVal = _oldMaxLeverage(rate, term, lev);
        assertEq(newVal, oldVal, "normal-regime parity");
    }

    function test_maxLeverage_recoversValue() public pure {
        int256 rate = 1e26; // exceeds leverageMultiplierWad*SECONDS_IN_YEAR (~3.15e25)
        uint256 term = MIN_TERM;
        uint256 lev = 1e18;

        assertEq(_oldMaxLeverage(rate, term, lev), 0, "old two-step floored to zero");

        uint256 newVal = SwapFormulas.calculateMaxLeverage(rate, term, lev);
        uint256 expected = Math.mulDiv(lev, WAD * SECONDS_IN_YEAR, SwapFormulas.effectiveRate(rate)) / term;
        assertEq(newVal, expected, "new equals full-precision value");
        assertGt(newVal, 0, "new recovers non-zero value");
    }

    function test_maxLeverage_hugeRate_noRevert() public {
        int256 rate = type(int256).max;
        uint256 term = 1e10;
        uint256 lev = 18e18;

        vm.expectRevert(stdError.arithmeticError);
        this.plainDenominator(SwapFormulas.effectiveRate(rate), term);

        assertEq(SwapFormulas.calculateMaxLeverage(rate, term, lev), 0, "huge rate -> 0, no revert");
    }

    function test_maxLeverage_zeroLeverage() public pure {
        assertEq(SwapFormulas.calculateMaxLeverage(0.05e18, 30 days, 0), 0);
    }
}
