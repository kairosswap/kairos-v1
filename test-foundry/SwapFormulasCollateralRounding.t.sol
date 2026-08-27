// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/lib/SwapFormulas.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title SwapFormulasCollateralRoundingTest
/// @notice Unit/fuzz tests for the ceiling-rounding fix in calculateBuyerCollateral and
///         calculateLPCollateral.
///
///         Pre-fix both functions floored (Math.mulDiv) the per-swap collateral, so a buyer could
///         split one exposure into many small swaps and keep the discarded fractional collateral on
///         every leg. The aggregate split position then locked materially less buyer/LP collateral
///         than the unsplit formula. The fix rounds UP both steps of the mulDiv decomposition (ceiling a
///         single folded expression would form an overflow-prone collateralRate*term product). This makes
///         splitting never cheaper than the unsplit position (ceil is super-additive: ceil(x)+ceil(y) >=
///         ceil(x+y)) and never under-collateralizes a single swap.
contract SwapFormulasCollateralRoundingTest is Test {
    uint256 constant SECONDS_IN_YEAR = 31536000;
    uint256 constant WAD = 1e18;

    // Pre-fix floored forms, reproduced verbatim, so tests can prove the new code never returns less
    // than the old and that the old was exploitable by splitting.
    function _oldBuyer(
        uint256 notional,
        int256 baseRate,
        uint256 utilFee,
        uint256 riskPremium,
        uint256 term,
        uint256 lev
    ) internal pure returns (uint256) {
        uint256 collateralRate = SwapFormulas.effectiveRate(baseRate) + utilFee + riskPremium;
        uint256 rtf = Math.mulDiv(collateralRate, term, SECONDS_IN_YEAR);
        return Math.mulDiv(notional, rtf, lev);
    }

    function _oldLP(uint256 notional, int256 baseRate, uint256 term, uint256 lev) internal pure returns (uint256) {
        uint256 rtf = Math.mulDiv(SwapFormulas.effectiveRate(baseRate), term, SECONDS_IN_YEAR);
        return Math.mulDiv(notional, rtf, lev);
    }

    // ───────────────────────── the finding's worked example ─────────────────────────

    /// @notice Zero-decimal market, 5% base rate, 1y term, 1x leverage, no fees: a 39-notional swap
    ///         has an exact requirement of 1.95 tokens. The old floor returned 1; the fix returns 2.
    function test_example_roundsUpInsteadOfDown() public pure {
        uint256 notional = 39;
        int256 rate = 0.05e18;
        uint256 term = SECONDS_IN_YEAR;
        uint256 lev = 1e18;

        assertEq(_oldLP(notional, rate, term, lev), 1, "old floored 1.95 -> 1");
        assertEq(_oldBuyer(notional, rate, 0, 0, term, lev), 1, "old floored 1.95 -> 1 (buyer)");

        assertEq(SwapFormulas.calculateLPCollateral(notional, rate, term, lev), 2, "fix ceils 1.95 -> 2");
        assertEq(SwapFormulas.calculateBuyerCollateral(notional, rate, 0, 0, term, lev), 2, "fix ceils 1.95 -> 2 (buyer)");
    }

    /// @notice The split arbitrage: 99 swaps of 39 notional vs one swap of 3861 notional.
    ///         Old: 99 * 1 = 99 locked < 193 unsplit (buyer captured the gap). Fixed: 99 * 2 = 198
    ///         locked >= 194 unsplit, so splitting is strictly non-beneficial.
    function test_splitIsNeverCheaperThanUnsplit() public pure {
        int256 rate = 0.05e18;
        uint256 term = SECONDS_IN_YEAR;
        uint256 lev = 1e18;
        uint256 unit = 39;
        uint256 n = 99;
        uint256 whole = unit * n; // 3861

        // Pre-fix the aggregate split position locked far less than the unsplit formula required.
        assertLt(n * _oldLP(unit, rate, term, lev), _oldLP(whole, rate, term, lev), "old: split < unsplit (the bug)");

        // Post-fix splitting can never lower the locked total below the unsplit requirement.
        uint256 splitTotal = n * SwapFormulas.calculateLPCollateral(unit, rate, term, lev);
        uint256 unsplit = SwapFormulas.calculateLPCollateral(whole, rate, term, lev);
        assertGe(splitTotal, unsplit, "fix: split >= unsplit");

        uint256 splitBuyer = n * SwapFormulas.calculateBuyerCollateral(unit, rate, 0, 0, term, lev);
        uint256 unsplitBuyer = SwapFormulas.calculateBuyerCollateral(whole, rate, 0, 0, term, lev);
        assertGe(splitBuyer, unsplitBuyer, "fix: split >= unsplit (buyer)");
    }

    // ───────────────────────── invariants ─────────────────────────

    /// @notice The fix never under-collateralizes: it is always >= the true full-precision ceiling and
    ///         never below the old floor. Double-ceil may exceed the exact ceiling by a bounded,
    ///         protocol-favorable amount (see test_realisticOverChargeIsSmall for the realistic bound).
    ///         Inputs are bounded to the regime reachable through buySwap, where rate*term is finite.
    function testFuzz_neverUnderCollateralized(
        uint256 notional,
        uint256 rate,
        uint256 term,
        uint256 lev
    ) public pure {
        notional = bound(notional, 0, 1e30);
        rate = bound(rate, 1, 5e18); // up to 500%; effectiveRate floors small values at MIN_RATE
        term = bound(term, 1200, 3650 days);
        lev = bound(lev, 1e16, 100e18); // 0.01x .. 100x

        // True single-rounding ceiling of notional*rate*term/(lev*YEAR), computed in a regime where the
        // rate*term product does not overflow (which is exactly why the contract decomposes instead).
        uint256 exactCeil = Math.mulDiv(
            notional,
            SwapFormulas.effectiveRate(int256(rate)) * term,
            lev * SECONDS_IN_YEAR,
            Math.Rounding.Ceil
        );

        uint256 newLP = SwapFormulas.calculateLPCollateral(notional, int256(rate), term, lev);
        assertGe(newLP, exactCeil, "new >= exact ceiling (no under-collateralization)");
        assertGe(newLP, _oldLP(notional, int256(rate), term, lev), "new >= old floor (never less)");
    }

    /// @notice At realistic scale (notional/leverage < 1) the double-ceil over-charge above the old floor
    ///         is at most one atomic unit — the notional/leverage-scaled term only matters at absurd ratios
    ///         unreachable through buySwap.
    function test_realisticOverChargeIsSmall() public pure {
        // 1M USDC (6-dec) notional, 5% rate, 30d term, 1x leverage.
        uint256 notional = 1_000_000e6;
        int256 rate = 0.05e18;
        uint256 term = 30 days;
        uint256 lev = 1e18;
        uint256 newLP = SwapFormulas.calculateLPCollateral(notional, rate, term, lev);
        uint256 oldLP = _oldLP(notional, rate, term, lev);
        assertLe(newLP - oldLP, 1, "realistic over-charge <= 1 atomic unit");
    }

    /// @notice Super-additivity is the security property: splitting any notional into two pieces can
    ///         never reduce the locked LP collateral. Generalizes to any number of pieces.
    function testFuzz_splitNeverReducesCollateral(
        uint256 a,
        uint256 b,
        uint256 rate,
        uint256 term,
        uint256 lev
    ) public pure {
        a = bound(a, 0, type(uint128).max);
        b = bound(b, 0, type(uint128).max);
        rate = bound(rate, 1, 5e18);
        term = bound(term, 1200, 3650 days);
        lev = bound(lev, 1e16, 100e18);

        uint256 split = SwapFormulas.calculateLPCollateral(a, int256(rate), term, lev) +
            SwapFormulas.calculateLPCollateral(b, int256(rate), term, lev);
        uint256 whole = SwapFormulas.calculateLPCollateral(a + b, int256(rate), term, lev);
        assertGe(split, whole, "ceil is super-additive: split >= whole");
    }

    /// @notice A genuinely zero exposure stays zero — ceiling only lifts nonzero fractional amounts.
    function test_zeroExposureStaysZero() public pure {
        assertEq(SwapFormulas.calculateLPCollateral(0, 0.05e18, SECONDS_IN_YEAR, 1e18), 0, "zero notional -> 0");
        assertEq(SwapFormulas.calculateBuyerCollateral(0, 0.05e18, 0, 0, SECONDS_IN_YEAR, 1e18), 0, "zero notional -> 0 (buyer)");
    }

    /// @notice When the requirement is exact (no remainder) the fix charges nothing extra over floor.
    function test_exactRequirementNoOverCharge() public pure {
        // 18-decimal token, 100 tokens notional, 5% rate, 1y, 1x => exactly 5e18, no fractional part.
        uint256 notional = 100e18;
        int256 rate = 0.05e18;
        uint256 lev = 1e18;
        uint256 v = SwapFormulas.calculateLPCollateral(notional, rate, SECONDS_IN_YEAR, lev);
        assertEq(v, 5e18, "exact requirement -> no rounding up");
        assertEq(v, _oldLP(notional, rate, SECONDS_IN_YEAR, lev), "ceil == floor when exact");
    }
}
