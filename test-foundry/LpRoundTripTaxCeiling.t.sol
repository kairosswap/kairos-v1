// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/HonestLpBookBase.sol";

/// @notice CI red-light on the honest-LP mint/burn tax: asserted CEILINGS on the round-trip
///         spread of the steady-state multi-band book (HonestLpBookBase — the exact book the
///         DbgHonestLpRoundTrip measurement battery runs). Every other CI pin on this surface is
///         a zero-on-calm equality or a floor; without a ceiling, a regression that multiplies
///         the honest-LP round-trip cost (still tax, not theft — ordering and no-profit pins all
///         hold) passes CI silently. That is precisely how the ~399 bps dual-mark AND-fallback
///         tax shipped undetected (docs/lp-withdraw-tax-findings.md Part 11).
///
///         Measured baselines on this book at 2x (Part 11/12, post per-mark-netting):
///           dispersed steady state: 110-230 bps total spread, oscillating with tranche phase
///           calm control:           5-12 bps (geometry-margin dust)
///           pre-fix dispersed:      ~399 bps  <- the regression class the ceiling must catch
///         Ceilings: 300 bps dispersed (~30% above the observed max; the known regression fails
///         it ~1.3x over) and 25 bps calm (~2x observed). Loose enough to absorb margin retunes,
///         tight enough that a reopened netting-fallback channel red-lights.
///
///         The spread is asserted at three probe days spanning the tranche-phase oscillation.
///         Diagnostics (per-day tables, side splits, float paths, keeper variants) live in the
///         CI-excluded Dbg battery — on a failure here, run DbgHonestLpRoundTrip locally first.
contract LpRoundTripTaxCeiling is HonestLpBookBase {
    int256 internal constant DISPERSED_CEILING_BPS = 300;
    int256 internal constant CALM_CEILING_BPS = 25;

    /// @dev Steady-state book (tranche per 15d window, FIFO settlement), spread asserted once
    ///      the age mixture is full. Mirrors _runSteady's schedule through day 115.
    function _assertSteadySpreads(bool dispersed, int256 capBps) internal {
        notionalAmt = 40_000e6;
        lpSupply = 60_000e6;
        _seed(2e18);
        for (uint256 k = 0; k <= 6; k++) _buyTranche(SETUP + k * 15 * DAY, dispersed);
        uint256[3] memory grid = [uint256(92), 100, 115];
        for (uint256 i = 0; i < grid.length; i++) {
            if (grid[i] > 105) _buyTranche(SETUP + 105 * DAY, dispersed);
            (uint256 mintP, uint256 fairP, uint256 burnP) = _probeAt(grid[i]);
            int256 spreadBps = ((int256(mintP) - int256(burnP)) * 10_000) / int256(fairP);
            assertGe(spreadBps, 0, "mint below burn: ordering violated");
            assertLe(spreadBps, capBps, "honest-LP round-trip spread exceeds ceiling: tax regression");
        }
    }

    function test_steadyState_dispersed_spreadCeiling_2x() public {
        _assertSteadySpreads(true, DISPERSED_CEILING_BPS);
    }

    function test_steadyState_calmControl_spreadCeiling_2x() public {
        _assertSteadySpreads(false, CALM_CEILING_BPS);
    }

    // ── End-to-end per-mark routing pins through the REAL consumer ───────────────────────────
    //
    // The per-mark routing pins in NettingIndexResidual run against SwapFormulas plus a
    // test-side transcription of the consumer's compose branch; these two drive the production
    // BucketBoundsLib._activeBucketBounds path through asserted partial-netting regimes on a
    // live market, in both directions.

    /// @dev accOk-only regime end-to-end: bands 5-6 dispersed above the 2x fair-bind threshold
    ///      (fair mark projection-cap-bound from day 0), probed pre-onset. Under per-mark
    ///      routing the accrued marks net, so the book prices like calm (measured 39-48 bps).
    ///      A consumer regression that drops the netted accrued outputs — or consumes a
    ///      zero-default trio field — re-brackets the population and blows the ceiling.
    function test_accOkOnly_regime_netsThroughRealConsumer() public {
        notionalAmt = 150_000e6;
        lpSupply = 50_000e6;
        _seed(2e18);
        _fillMask(0x30); // bands 5-6 dispersed (9-17% vs 5% float), bands 1-4 calm centers
        (uint256 mintP, uint256 fairP, uint256 burnP) = _probeAt(45);
        assertFalse(swapCore.anyBucketCapBinds(mkt), "regime: accrued overshoots must be zero pre-onset");
        int256 spreadBps = ((int256(mintP) - int256(burnP)) * 10_000) / int256(fairP);
        assertLe(spreadBps, 60, "accOk-only book must net through the real consumer (calm-like spread)");
    }

    /// @dev Both-fail regime end-to-end: the up-shock book (5% -> 8% at day 45) puts bands 1-3
    ///      pool-side fair-bound with buyer-gain overshoots accumulating — by day 75 the book
    ///      carries a genuinely cap-bound population that must pay the conservative bracket
    ///      (measured 80 bps with the clamp envelope; netting it would be value extraction from
    ///      staying LPs, the CAND-003 class). A consumer that spuriously nets both-fail buckets
    ///      collapses the spread to the calm-like 39-48 bps the accOk-only book measures, below
    ///      the floor.
    function test_bothFail_regime_paysBracketThroughRealConsumer() public {
        notionalAmt = 150_000e6;
        lpSupply = 50_000e6;
        _seed(2e18);
        _fill(true);
        vm.warp(SETUP + 45 * DAY);
        _rollNext();
        _setFloat(0.08e18);
        (uint256 mintP, uint256 fairP, uint256 burnP) = _probeAt(75);
        assertTrue(swapCore.anyBucketCapBinds(mkt), "regime: accrued overshoots must exist post-onset");
        int256 spreadBps = ((int256(mintP) - int256(burnP)) * 10_000) / int256(fairP);
        assertGe(spreadBps, 60, "both-fail book must pay the conservative bracket (no spurious netting)");
        assertLe(spreadBps, 400, "both-fail bracket wider than every measurement on this book");
    }
}
