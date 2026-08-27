// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/HonestLpBookBase.sol";

/// @notice LOCAL-ONLY probe (Dbg* excluded from CI). Measures the honest-LP mint / fair / burn
///         spread on a REALISTIC multi-band book, complementing DbgCapBindTax whose
///         tables are worst-case single-bucket concentration (NAV weight ~1). Here the book-level
///         number is MEASURED, not inferred by dividing by a NAV weight. Convention-parameterized:
///         the same book/probe battery runs on Cumulative (the prod convention, the full battery)
///         and on SpotRate / SpotCompoundRate (dev-only today; steady-state + single-tranche +
///         threshold clones). The mock reference oracle serves all three: Cumulative auto-projects
///         its index from the current rate; the Spot conventions accumulate CRT from getRate() in
///         RateIndexLib — with a piecewise-constant float the accrual is exact at any update
///         cadence (see HonestLpBookBase._setFloat for the step mechanics).
///
///         Book shape (one market = one leverageMultiplier; 2x and 3x are separate markets):
///          - All six Cumulative NETTING bands occupied: (1.5,2.28] (2.28,3.46] (3.46,5.26]
///            (5.26,8] (8,12.15] (12.15,18.5]. Band 0 (<=1.5%) and band 7 (>18.5% open cap)
///            are left empty — realistic books avoid the open caps by construction.
///          - Per band: two members at the band's ~25th/75th percentile rates in entry window 0
///            (realistic in-band dispersion, NOT the adversarial full-width edges) plus one
///            member at the band center in entry window 1 (day 16) -> 12 occupied sub-buckets
///            of the 60 possible (6 bands x 10 entry windows): "every band filled, not every
///            sub-bucket filled".
///          - Reference (floating) rate starts at 5%: bands 1-3 sit at/below float (buyer carry
///            gain -> pool-cap side), bands 5-6 above (buyer carry loss -> buyer-cap side, the
///            late-life cap-bind driver). Valuation-time tenor rate tracks the environment.
///            The constant-float battery holds 5% for the whole run; the FLOAT-PATH section
///            steps it mid-life (the fair-bind set is float-keyed, so paths repopulate it).
///
///         Probe: at each grid day an honest LP deposits PROBE_DEPOSIT (implied mint price =
///         deposit * WAD / sharesMinted), holds one day (clears the 12h profit-vest window and
///         the 1-block lock), and withdraws fully. Printed per day: mint/fair/burn prices, the
///         mint premium / burn discount / total spread in bps of fair, and the REALIZED
///         round-trip cost in bps of the deposit (negative cost = the 1-day carry yield exceeded
///         the spread). getPoolBurnPrice is exactly what withdrawCollateral pays, so the realized
///         number cross-checks the price-level one.
///
///         The CI-visible ceiling on this book's steady-state spread lives in
///         LpRoundTripTaxCeiling.t.sol — this battery is the diagnostic layer under it.
contract DbgHonestLpRoundTrip is HonestLpBookBase {
    /// @dev Fair-projection threshold check: at 2x/5% float the fair mark cap-binds from day 0
    ///      iff r > float*lev/(lev-1) = 10%. Prediction: band 4 alone (5.95-7.32%) ~zero tax,
    ///      bands 5-6 alone (9-17%) reproduce the whole above-side tax.
    function test_dbg_honestLp_thresholdCheck_2x() public {
        _runMask(0x00, "book: CALM-CTL");
        _runMask(0x08, "book: BAND4-ONLY dispersed (below 10pct fair-bind threshold)");
        _runMask(0x30, "book: BANDS56-ONLY dispersed (above 10pct fair-bind threshold)");
    }

    function test_dbg_honestLp_sideSplit_2x() public {
        _runSplit(true, true, "book: BOTH-DISPERSED");
        _runSplit(false, false, "book: CALM");
        _runSplit(true, false, "book: BELOW-ONLY dispersed (pool-loss side)");
        _runSplit(false, true, "book: ABOVE-ONLY dispersed (buyer-gain side)");
    }

    function test_dbg_honestLp_steadyState_2x() public {
        _runSteady(2e18, true);
        _runSteady(2e18, false);
    }

    function test_dbg_honestLp_steadyState_3x() public {
        _runSteady(3e18, true);
        _runSteady(3e18, false);
    }

    function test_dbg_honestLp_roundTrip_2x() public {
        _run(2e18, true);
    }

    function test_dbg_honestLp_roundTrip_3x() public {
        _run(3e18, true);
    }

    function test_dbg_honestLp_calmControl_2x() public {
        _run(2e18, false);
    }

    function test_dbg_honestLp_calmControl_3x() public {
        _run(3e18, false);
    }

    // ── Float-path scenarios (moving reference rate) ─────────────────────────────────────────
    //
    // At 2x:
    //   float 5.0% -> buyer-bound r > 10%  (band 6 + band-5 tops)  | pool-bound r < 3.33% (bands 1-2 partial)
    //   float 2.5% -> buyer-bound r > 5%   (bands 4-6 ENTIRELY)    | pool-bound none
    //   float 8.0% -> buyer-bound r > 16%  (band-6 hi only)        | pool-bound r < 5.33% (bands 1-3 entirely)
    // The shock-down book also drives bands 5-6 buyers underwater past their 2x collateral
    // (cap-clamped, unliquidated) — deliberately kept: that IS the post-shock cap-bound
    // population. Book composition is held FIXED across the step (no re-centering) so the
    // number isolates the float path. Probes never straddle a step, and the step moves NAV
    // genuinely in BOTH books — read dispersed-minus-calm to isolate the dispersion tax.

    /// @dev Adverse direction: rates fall, the whole above-float half of the book (bands 4-6)
    ///      crosses the buyer-side fair-bind threshold mid-life.
    function test_dbg_honestLp_floatShockDown_2x() public {
        _runShock(2e18, true, 0.025e18, "shock 5% -> 2.5% at day 45 (bands 4-6 buyer-fair-bound after)");
        _runShock(2e18, false, 0.025e18, "shock 5% -> 2.5% at day 45 (calm control)");
    }

    /// @dev Mirror direction: rates rise, bands 1-3 cross the pool-side threshold while band 6
    ///      un-binds on the buyer side.
    function test_dbg_honestLp_floatShockUp_2x() public {
        _runShock(2e18, true, 0.08e18, "shock 5% -> 8% at day 45 (bands 1-3 pool-fair-bound after)");
        _runShock(2e18, false, 0.08e18, "shock 5% -> 8% at day 45 (calm control)");
    }

    /// @dev Same terminal float as the down-shock, reached gradually (-0.5pp per 10 days).
    function test_dbg_honestLp_floatTrendDown_2x() public {
        _runTrend(2e18, true, -0.005e18, "trend 5% -> 2.5%, -0.5pp at days 30/40/50/60/70");
        _runTrend(2e18, false, -0.005e18, "trend 5% -> 2.5% (calm control)");
    }

    /// @dev The realistic composite: rolling multi-age book hit by the down-shock.
    function test_dbg_honestLp_steadyShockDown_2x() public {
        _runSteadyShock(2e18, true, 0.025e18);
        _runSteadyShock(2e18, false, 0.025e18);
    }

    /// @dev Convention sanity off the constant-rate path: the piecewise-exact accrual argument
    ///      (mock re-anchor + update-before-switch) is what makes Spot numbers comparable here.
    function test_dbgSpotCompound_honestLp_floatShockDown_2x() public {
        conv = Types.RateConvention.SpotCompoundRate;
        _runShock(2e18, true, 0.025e18, "shock 5% -> 2.5% at day 45 (bands 4-6 buyer-fair-bound after)");
        _runShock(2e18, false, 0.025e18, "shock 5% -> 2.5% at day 45 (calm control)");
    }

    // ── Liquidation-book scenarios (keeper latency as the tax lever) ─────────────────────────
    //
    // The same shock-down book as the float-path battery (5% -> 2.5% at day 45) drives the
    // above-float bands underwater at 2x: accrued losses cross buyer collateral from ~day 63
    // (band 6) / ~day 74 (band 5), so probes 48-85 straddle liquidatable onset. Liquidation is
    // accrued-based and permissionless; the keeper sweeps every `sweepEvery` days
    // (1 = zero-latency keeper, 0 = never). Liquidating removes the cap-bound members from
    // their buckets, so the hypothesis under measurement is: prompt liquidation collapses the
    // dispersed book's spread back toward calm, and the no-keeper book's schedule IS the
    // keeper-latency tax. The calm control liquidates too (band CENTERS go underwater — the
    // dispersed/calm split is within-band width, not level), so calm-with-keeper is the
    // like-for-like control. Bounties are buyer-prefunded: the keeper's reward is LP-neutral.

    /// @dev Zero-latency keeper: liquidatable members leave the book the day they cross.
    function test_dbg_honestLp_liqKeeperPrompt_2x() public {
        _runLiqBook(2e18, true, 1, 0.025e18, "shock 5% -> 2.5% at day 45, keeper sweeps DAILY");
        _runLiqBook(2e18, false, 1, 0.025e18, "shock 5% -> 2.5% at day 45, keeper sweeps DAILY (calm control)");
    }

    /// @dev Realistic operational latency: sweeps every 10 days.
    function test_dbg_honestLp_liqKeeperLagged_2x() public {
        _runLiqBook(2e18, true, 10, 0.025e18, "shock 5% -> 2.5% at day 45, keeper sweeps every 10 DAYS");
    }

    /// @dev No keeper: liquidatable swaps linger for life — the float-shock schedule,
    ///      instrumented with the liquidatable population per probe.
    function test_dbg_honestLp_liqKeeperNone_2x() public {
        _runLiqBook(2e18, true, 0, 0.025e18, "shock 5% -> 2.5% at day 45, NO keeper (liquidatables linger)");
    }

    /// @dev The adverse direction (rates UP: pool-side fair binding, ~181 bps differential in the
    ///      float-path battery) with and without a prompt keeper — pool-side liquidations
    ///      (buyers winning past pool backing) are the removable population here.
    function test_dbg_honestLp_liqKeeperUpShock_2x() public {
        _runLiqBook(2e18, true, 1, 0.08e18, "shock 5% -> 8% at day 45, keeper sweeps DAILY");
        _runLiqBook(2e18, true, 0, 0.08e18, "shock 5% -> 8% at day 45, NO keeper");
    }

    // ── Spot-convention clones (dev-only conventions today; run before any Spot prod ship) ──
    //
    // Same book, probes, and grids as the Cumulative battery — the fair-bind thresholds
    // (r > float*lev/(lev-1) buyer-side, r < float*lev/(lev+1) pool-side) and the uniform band
    // ladder are convention-generic, so the numbers are directly comparable across conventions.

    function test_dbgSpotRate_honestLp_steadyState_2x() public {
        conv = Types.RateConvention.SpotRate;
        _runSteady(2e18, true);
        _runSteady(2e18, false);
    }

    function test_dbgSpotRate_honestLp_steadyState_3x() public {
        conv = Types.RateConvention.SpotRate;
        _runSteady(3e18, true);
        _runSteady(3e18, false);
    }

    function test_dbgSpotRate_honestLp_roundTrip_2x() public {
        conv = Types.RateConvention.SpotRate;
        _run(2e18, true);
        _run(2e18, false);
    }

    function test_dbgSpotRate_honestLp_thresholdCheck_2x() public {
        conv = Types.RateConvention.SpotRate;
        _runMask(0x00, "book: CALM-CTL");
        _runMask(0x08, "book: BAND4-ONLY dispersed (below 10pct fair-bind threshold)");
        _runMask(0x30, "book: BANDS56-ONLY dispersed (above 10pct fair-bind threshold)");
    }

    function test_dbgSpotCompound_honestLp_steadyState_2x() public {
        conv = Types.RateConvention.SpotCompoundRate;
        _runSteady(2e18, true);
        _runSteady(2e18, false);
    }

    function test_dbgSpotCompound_honestLp_steadyState_3x() public {
        conv = Types.RateConvention.SpotCompoundRate;
        _runSteady(3e18, true);
        _runSteady(3e18, false);
    }

    function test_dbgSpotCompound_honestLp_roundTrip_2x() public {
        conv = Types.RateConvention.SpotCompoundRate;
        _run(2e18, true);
        _run(2e18, false);
    }

    function test_dbgSpotCompound_honestLp_thresholdCheck_2x() public {
        conv = Types.RateConvention.SpotCompoundRate;
        _runMask(0x00, "book: CALM-CTL");
        _runMask(0x08, "book: BAND4-ONLY dispersed (below 10pct fair-bind threshold)");
        _runMask(0x30, "book: BANDS56-ONLY dispersed (above 10pct fair-bind threshold)");
    }
}
