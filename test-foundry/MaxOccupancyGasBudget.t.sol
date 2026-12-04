// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/OccupancyBookBase.sol";
import { console } from "forge-std/console.sol";

/// @notice CI GAS GATE: worst-case poolBounds gas at the E729 occupancy ceiling — the griefing
///         surface the MAX_ACTIVE_WINDOWS floor was sized against. Non-Dbg name ON PURPOSE: CI runs
///         forge test with --no-match-contract "Dbg", and this suite carries EIP-7825 budget
///         assertions (a regression pushing the worst-case scan past the alarm must fail CI, not merge
///         silently). SpotOccupancyGasBudget gates the Spot-convention twin.
///
///         Market at the exact E729 floor (bucketInterval = swapTerm / MAX_ACTIVE_WINDOWS), so active
///         windows are maximal: 7 (6 full + the boundary overlap). Every band of the uniform 9-band
///         geometric ladder is filled — Cumulative reaches all of them: the low cap (0,1.5%] via a
///         sub-floor positive base rate (negatives stay barred by E512), the (18.5,28] narrow band and
///         the > 28% open cap via high entry rates — giving 7 × 9 = 63 active sub-buckets.
///
///         Every regime is gated ISOLATED — `forge test --isolate` (cold access + per-call intrinsic
///         gas, the on-chain-honest mode). The binding CI enforcement is the dedicated
///         "Run occupancy gas gates ISOLATED" step in .github/workflows/foundry-tests.yaml, which
///         matches these two suites by name. NOTE: --gas-report is NOT --isolate; it only changes
///         reporting, so the plain and gas-report CI steps both pre-warm the book during the fill and
///         measure these LP ops ~25% LOW. Never size a budget from them:
///           (a) CALM (2x leverage, +-2bp wiggle -> every narrow bucket nets): a perf regression
///               against CALM_BUDGET (guards e.g. copyBucketHot's cold-SLOAD skips).
///           (b) MAX-DISPERSION (MAX_LEVERAGE, members straddle the FULL band width -> every narrow
///               bucket brackets): the funds-safety gate; it MUST stay under EIP-7825's 16,777,216
///               per-tx cap or an LP withdraw can revert (funds-lock DoS). No regime bounds the
///               others (calm nets, max-dispersion brackets, single-mark does both across the book),
///               so each is gated.
///           (c) SINGLE-MARK (2x leverage, full band-width dispersion, near-flat floating index, tenor
///               rate decoupled at valuation): every narrow bucket fails the FAIR gate clauses while the
///               ACCRUED clauses pass on the young half of the book — those buckets net the accrued
///               mark (paying the netted trio on top of the enumeration, per-mark gate) while the fair
///               mark keeps its bracket; the old half is both-marks-failed. Measures ABOVE (b) on
///               every convention (isolated: 12.23M here vs 11.74M; SpotCompound 10.76M vs 10.04M), so
///               it is gated directly against the EIP-7825 HARD cap (~4.55M under it). The
///               low-leverage mass-cap book, regime (e'), measures above it (13.14M).
///           (d) HARD-CAP LIVENESS: every regime re-run with both LP paths funded through a call
///               given EXACTLY 16,777,216 gas, so a breach fails the way an LP experiences it (an
///               out-of-gas revert on withdraw) rather than as a console number.
///
///         ALL FOUR DIMENSIONS ARE LIVE, including the risk premium. The premium is oracle-posted
///         (RiskRateOracle: <=24h staleness, 4h minimum interval), so co-bucket members carry
///         different premiums in ordinary operation. This suite previously passed address(0) for
///         both premium slots, which pinned every swap at premium 0 and removed that axis from the
///         "worst case" entirely — with the axis restored and utilFee/riskPremium carried as SEPARATE
///         box dimensions the single-mark book measured 22.19M, ~5.4M OVER the cap. They are one
///         dimension now (Types.Bucket stores the member (utilFee + riskPremium) sum's extremes;
///         the valuation depends on the pair only through that sum), which is what keeps this book
///         inside the cap. _assertPremiumAxisLive pins the axis on every measured book so it cannot
///         silently go degenerate again.
contract MaxOccupancyGasBudget is OccupancyBookBase {
    /// @dev Measure both O(occupied) LP paths at `windows`+1 active windows (occ = (windows+1)*BANDS).
    function _measure(uint256 windows, uint256 notional, uint64 leverage)
        internal
        returns (uint256 gWithdraw, uint256 gSupply)
    {
        uint256 snap = _buildBook(windows, notional, leverage);
        vm.prank(lp);
        uint256 g0 = gasleft();
        swapCore.supplyCollateral(mkt, 1_000e6, lp, 0);
        gSupply = g0 - gasleft();
        vm.roll(block.number + 1);
        vm.prank(lp);
        g0 = gasleft();
        swapCore.withdrawCollateral(mkt, type(uint256).max, lp, lp, 0, 0);
        gWithdraw = g0 - gasleft();
        require(vm.revertToState(snap), "revert");
    }

    /// @dev Same book, but both LP ops run through calls funded with EXACTLY the EIP-7825 allowance.
    ///      Returns whether each completed — false with EMPTY return data is the out-of-gas failure
    ///      an LP would hit on-chain; false with non-empty data would be an ordinary revert (a broken
    ///      harness), so the length is returned too and asserted by the caller.
    function _measureCapped(uint256 windows, uint256 notional, uint64 leverage)
        internal
        returns (bool okSupply, bool okWithdraw, uint256 supplyRetLen, uint256 withdrawRetLen)
    {
        uint256 snap = _buildBook(windows, notional, leverage);
        bytes memory ret;
        vm.prank(lp);
        (okSupply, ret) = address(swapCore).call{ gas: HARD_CAP }(
            abi.encodeWithSignature(
                "supplyCollateral(bytes32,uint256,address,uint256)", mkt, uint256(1_000e6), lp, uint256(0)
            )
        );
        supplyRetLen = ret.length;
        vm.roll(block.number + 1);
        vm.prank(lp);
        (okWithdraw, ret) = address(swapCore).call{ gas: HARD_CAP }(
            abi.encodeWithSignature(
                "withdrawCollateral(bytes32,uint256,address,address,uint256,uint256)",
                mkt, type(uint256).max, lp, lp, uint256(0), uint256(0)
            )
        );
        withdrawRetLen = ret.length;
        require(vm.revertToState(snap), "revert");
    }

    /// Geometry pin: the fill must track the DEPLOYED constants, not this file's literals. E729 admits
    /// exactly MAX_ACTIVE_WINDOWS full windows (+1 boundary overlap) at the floor interval, the ladder
    /// is uniform across conventions (Cumulative reaches every band — band 0 via a positive sub-floor
    /// rate, E512 bars only negatives), and every fill rate (centers AND full-width edges) must land in
    /// its intended band. A MAX_ACTIVE_WINDOWS or band-ladder change fails here before either gas
    /// budget can silently under-measure the new worst case.
    function test_geometryTracksDeployedConstants() public pure {
        assertEq(uint256(TERM), uint256(BI) * Utils.MAX_ACTIVE_WINDOWS, "TERM must sit at the exact E729 floor");
        // Reachable bands are contiguous 0..openCap, so the count == open-cap index + 1.
        assertEq(
            BANDS,
            Utils.rateBandIndex(type(int256).max, Types.RateConvention.Cumulative) + 1,
            "fill must cover every band (0..openCap)"
        );
        assertEq(uint256(NBUCK), Utils.MAX_NUM_BUCKETS, "fill must run at the bucket-count ceiling");
        Types.RateConvention cum = Types.RateConvention.Cumulative;
        for (uint256 b = 0; b < BANDS; b++) {
            assertEq(Utils.rateBandIndex(_bandRate(b), cum), b, "band center drifted out of its band");
            assertEq(Utils.rateBandIndex(_bandEdge(b, false), cum), b, "band low edge drifted out of its band");
            assertEq(Utils.rateBandIndex(_bandEdge(b, true), cum), b, "band high edge drifted out of its band");
        }
        // Single-mark book: every NARROW band's low edge must clear the day-0 fair-bind threshold
        // r > proj * lev/(lev-1) = 2*proj at 2x, so the decoupled tenor rate projection-cap-binds
        // the fair mark on every narrow bucket from entry (bands 0 and BANDS-1 bracket as open caps).
        for (uint256 b = 1; b + 1 < BANDS; b++) {
            assertGt(_bandEdge(b, false), SINGLEMARK_PROJ * 2, "narrow band low edge under the day-0 fair-bind threshold");
        }
    }

    /// (a) CALM regression: 2x leverage, every narrow bucket nets; slope at 27 / 45 / 63 occupied sub-buckets.
    function test_gas_vs_occupancy() public {
        maxSpread = false;
        uint256[3] memory Ws = [uint256(2), 4, 6];
        console.log("== CALM LP-op gas vs occupied sub-buckets (E729 ceiling, 9 bands, above-dust) ==");
        uint256 prevG;
        uint256 prevOcc;
        for (uint256 i = 0; i < Ws.length; i++) {
            (uint256 gW, uint256 gS) = _measure(Ws[i], CALM_NOTIONAL, 2e18);
            uint256 occ = (Ws[i] + 1) * BANDS;
            console.log("  occupied sub-buckets:", occ);
            console.log("     withdraw gas:", gW, " supply gas:", gS);
            if (i > 0) {
                console.log("     marginal gas/bucket since last:", (gW - prevG) / (occ - prevOcc));
            }
            prevG = gW;
            prevOcc = occ;
        }
        (uint256 gMax,) = _measure(6, CALM_NOTIONAL, 2e18);
        assertLt(gMax, CALM_BUDGET, "calm worst-case withdraw must stay inside the regression budget");
    }

    /// (b) MAX-DISPERSION funds-safety gate: MAX_LEVERAGE, members straddle the full band width so
    ///     every narrow bucket brackets; it must stay under the EIP-7825 hard cap (a withdraw over it
    ///     reverts -> DoS).
    function test_gas_worstCase_maxDispersion() public {
        maxSpread = true;
        // Regime pin: a regression that makes this book net would gate a cheaper regime than intended.
        uint256 snap = _buildBook(6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        assertTrue(swapCore.anyBucketCapBinds(mkt), "max-dispersion book must bracket (a buyer cap can bind)");
        require(vm.revertToState(snap), "revert");
        (uint256 gW, uint256 gS) = _measure(6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        maxSpread = false;
        console.log("== Cumulative WORST-CASE (max dispersion, MAX_LEVERAGE), 63 sub-buckets ==");
        console.log("  max-dispersion(12x) withdraw gas:", gW);
        if (gW > HARD_CAP) console.log("  >>> OVER EIP-7825 HARD CAP by:", gW - HARD_CAP);
        assertLt(gW, WORST_BUDGET, "worst-case withdraw must stay inside the regression budget (EIP-7825 headroom guard)");
        assertLt(gS, WORST_BUDGET, "worst-case supply must stay inside the regression budget (EIP-7825 headroom guard)");
    }

    /// (c) SINGLE-MARK regime book: 2x leverage, full band-width dispersion, near-flat floating index,
    ///     tenor rate decoupled to 0.5% at valuation. Every narrow bucket then fails the FAIR gate
    ///     clauses from entry (total fixed-vs-float loss ~= twice the 2x-leverage cap), while the
    ///     ACCRUED clauses pass on the young half of the book; entries older than ~TERM/2 have
    ///     consumed their accrued cap and are both-marks-failed (the max-dispersion regime). An
    ///     all-single-mark book is geometrically impossible at the E729 ceiling — entry ages span
    ///     ~[0, 0.86*TERM] and a shared floating index cannot keep accrued inside every band's cap
    ///     for entries older than TERM/leverage — so this young/old mixture IS the adversarial
    ///     frontier, and it matches the organic shape of the netting-fallback book
    ///     DbgHonestLpRoundTrip measured (65% accOk-only / 35% both-fail). Under the per-mark gate
    ///     the young half NETS THE ACCRUED MARK — paying the netted trio (fair tail skipped) on top
    ///     of the enumeration plus the fair bracket — which is why this book prices above (b).
    ///
    ///     Measured ABOVE the max-dispersion book on every convention (isolated: 12.23M vs 11.74M
    ///     here). Asserted against the HARD cap, not WORST_BUDGET (~4.55M under EIP-7825; the Spot
    ///     twins measure 10.76M/10.21M on their 63-bucket books).
    function test_gas_singleMarkBook() public {
        // Max-dispersion reference (book (b)): the single-mark book must price ABOVE it — the
        // young half pays the netted trio on top of the enumeration. If the young half stopped
        // netting, this book degrades toward (b) and the hard-cap gate would silently measure a
        // regime that is no longer the binding worst case.
        maxSpread = true;
        (uint256 gMaxDisp,) = _measure(6, WORST_NOTIONAL, 2e18);
        singleMark = true;
        (uint256 gW, uint256 gS) = _measure(6, WORST_NOTIONAL, 2e18);
        maxSpread = false;
        singleMark = false;
        console.log("== Cumulative SINGLE-MARK book (2x, decoupled float), 63 sub-buckets ==");
        console.log("  max-dispersion(2x) / single-mark(2x) withdraw gas:", gMaxDisp, gW);
        console.log("  single-mark supply gas:", gS);
        if (gW > HARD_CAP) console.log("  >>> OVER EIP-7825 HARD CAP by:", gW - HARD_CAP);
        assertGt(gW, gMaxDisp, "single-mark book must price above max-dispersion (young half pays the netted trio)");
        assertLt(gW, HARD_CAP, "single-mark withdraw must stay under the EIP-7825 cap");
        assertLt(gS, HARD_CAP, "single-mark supply must stay under the EIP-7825 cap");
    }

    /// (e) MASS-CAP book: whale cohort + band-edge live extreme in every sub-bucket at
    ///     MAX_LEVERAGE, so every narrow bucket cap-binds (brackets) AND the Chebyshev thresholds
    ///     clamp — the mass cap's clamped enumeration runs, bounded by the per-scan valve
    ///     (MASS_CAP_MAX_PER_SCAN applications; the rest keep the full-box bracket). This is the
    ///     adversarial shape for the mass cap's OWN cost: the gate bounds valve × ΔE on top of the
    ///     bracket book against the hard cap.
    function test_gas_massCapBook() public {
        massCapBook = true;
        (uint256 gW, uint256 gS) = _measure(6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        massCapBook = false;
        console.log("== Cumulative MASS-CAP book (whale + band-edge dust, MAX_LEVERAGE), 63 sub-buckets ==");
        console.log("  withdraw gas:", gW, " supply gas:", gS);
        if (gW > HARD_CAP) console.log("  >>> OVER EIP-7825 HARD CAP by:", gW - HARD_CAP);
        assertLt(gW, MASSCAP_BUDGET, "mass-cap book withdraw must stay inside the regression budget");
        assertLt(gS, MASSCAP_BUDGET, "mass-cap book supply must stay inside the regression budget");
    }

    /// (e') MASS-CAP book at low leverage: at 1x and low drift thick collateral keeps every member
    ///      short of liquidation, so the bracket pays the full per-mark composition on every bucket —
    ///      the costliest base the valve's folds sit on; and the mass-cap shape on the single-mark
    ///      book (2x), where the young half also pays the netted trio.
    function test_gas_massCapBook_lowLeverage() public {
        massCapBook = true;
        driftWad = SINGLEMARK_DRIFT;
        (uint256 gW, uint256 gS) = _measure(6, WORST_NOTIONAL, 1e18);
        driftWad = 0;
        maxSpread = true;
        singleMark = true;
        (uint256 gSm,) = _measure(6, WORST_NOTIONAL, 2e18);
        maxSpread = false;
        singleMark = false;
        massCapBook = false;
        console.log("== Cumulative MASS-CAP book at low leverage, 63 sub-buckets ==");
        console.log("  withdraw gas 1x low drift / single-mark 2x:", gW, gSm);
        console.log("  supply gas 1x:", gS);
        assertLt(gW, LOWLEV_BUDGET, "1x mass-cap withdraw must stay inside the regression budget");
        assertLt(gS, LOWLEV_BUDGET, "1x mass-cap supply must stay inside the regression budget");
        assertLt(gSm, LOWLEV_BUDGET, "single-mark mass-cap withdraw must stay inside the regression budget");
    }

    /// (f) FOLD-ATTEMPT book: three equal members per bucket at the band's low edge, center and
    ///     high edge, MAX_LEVERAGE. Every bucket brackets and passes the pair screen, so each one
    ///     reaches the fold's cold reads (the square moments), yet nothing can tighten. The valve must
    ///     charge those attempts: uncharged, all 63 buckets would pay the reads.
    function test_gas_foldAttemptBook() public {
        threeMemberBook = true;
        maxSpread = true;
        (uint256 gW, uint256 gS) = _measure(6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        maxSpread = false;
        threeMemberBook = false;
        console.log("== Cumulative FOLD-ATTEMPT book (3 equal members, MAX_LEVERAGE), 63 sub-buckets ==");
        console.log("  withdraw gas:", gW, " supply gas:", gS);
        if (gW > HARD_CAP) console.log("  >>> OVER EIP-7825 HARD CAP by:", gW - HARD_CAP);
        assertLt(gW, FOLDATTEMPT_BUDGET, "fold-attempt book withdraw must stay inside the regression budget");
        assertLt(gS, FOLDATTEMPT_BUDGET, "fold-attempt book supply must stay inside the regression budget");
    }

    /// (g) MIXED FOLD book: the valve's worst case. The first 16 sub-buckets in scan order take the
    ///     fold-attempt shape (empty attempts that spend only the attempt budget), the rest the
    ///     mass-cap shape, so the scan pays 16 empty attempts AND 8 applied folds — at MAX_LEVERAGE,
    ///     at 1x low drift and on the 2x single-mark book. Each must price above its mass-cap twin:
    ///     the applied folds still run behind the empty attempts.
    function test_gas_mixedFoldBook() public {
        mixedFoldBook = true;
        (uint256 gW, uint256 gS) = _measure(6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        driftWad = SINGLEMARK_DRIFT;
        (uint256 g1x,) = _measure(6, WORST_NOTIONAL, 1e18);
        driftWad = 0;
        maxSpread = true;
        singleMark = true;
        (uint256 gSm,) = _measure(6, WORST_NOTIONAL, 2e18);
        mixedFoldBook = false;
        massCapBook = true;
        (uint256 gSmRef,) = _measure(6, WORST_NOTIONAL, 2e18);
        maxSpread = false;
        singleMark = false;
        (uint256 gRef,) = _measure(6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        driftWad = SINGLEMARK_DRIFT;
        (uint256 g1xRef,) = _measure(6, WORST_NOTIONAL, 1e18);
        driftWad = 0;
        massCapBook = false;
        console.log("== Cumulative MIXED FOLD book (16 empty attempts, then whale + dust), 63 sub-buckets ==");
        console.log("  withdraw gas MAX_LEVERAGE / 1x low drift / single-mark 2x:", gW, g1x, gSm);
        console.log("  mass-cap twins:", gRef, g1xRef, gSmRef);
        console.log("  supply gas MAX_LEVERAGE:", gS);
        assertGt(gW, gRef, "mixed book must price above its mass-cap twin (folds run behind the empty attempts)");
        assertGt(g1x, g1xRef, "1x mixed book must price above its mass-cap twin");
        assertGt(gSm, gSmRef, "single-mark mixed book must price above its mass-cap twin");
        assertLt(gW, MIXEDFOLD_BUDGET, "mixed book withdraw must stay inside the regression budget");
        assertLt(gS, MIXEDFOLD_BUDGET, "mixed book supply must stay inside the regression budget");
        assertLt(g1x, MIXEDFOLD_BUDGET, "1x mixed book withdraw must stay inside the regression budget");
        assertLt(gSm, MIXEDFOLD_BUDGET, "single-mark mixed book withdraw must stay inside the regression budget");
    }

    /// @notice HARD-CAP LIVENESS. The budgets above measure cost; this measures the consequence —
    ///         both O(occupied) LP paths are executed through calls funded with EXACTLY the EIP-7825
    ///         allowance (16,777,216), across every regime this suite knows how to build. A book that
    ///         no longer fits comes back false, which is precisely what an LP hits on-chain: a
    ///         withdraw that reverts with empty return data and a pool it cannot exit.
    ///
    ///         MUST be run under --isolate, which is why CI has a dedicated isolated step for these
    ///         two suites: warm state makes the capped call optimistic by ~25%, so run non-isolated
    ///         this test is nearly vacuous. The budget assertions above stay the primary gate; this
    ///         is the liveness backstop, not a replacement.
    function test_hardCapLiveness_everyRegimeFitsTheCap() public {
        maxSpread = true;
        _assertFitsCap("max-dispersion", 6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));

        singleMark = true;
        _assertFitsCap("single-mark", 6, WORST_NOTIONAL, 2e18);

        maxSpread = false;
        singleMark = false;
        massCapBook = true;
        _assertFitsCap("mass-cap", 6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));

        driftWad = SINGLEMARK_DRIFT;
        _assertFitsCap("mass-cap 1x", 6, WORST_NOTIONAL, 1e18);
        driftWad = 0;
        maxSpread = true;
        singleMark = true;
        _assertFitsCap("single-mark mass-cap 2x", 6, WORST_NOTIONAL, 2e18);
        singleMark = false;
        massCapBook = false;

        threeMemberBook = true;
        _assertFitsCap("fold-attempt", 6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        threeMemberBook = false;
        maxSpread = false;

        _assertFitsCap("calm", 6, CALM_NOTIONAL, 2e18);
    }

    /// @notice The same liveness on the mixed-fold books (split out: one test cannot build every
    ///         book inside forge's block gas limit).
    function test_hardCapLiveness_mixedFoldFitsTheCap() public {
        mixedFoldBook = true;
        _assertFitsCap("mixed fold", 6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        driftWad = SINGLEMARK_DRIFT;
        _assertFitsCap("mixed fold 1x", 6, WORST_NOTIONAL, 1e18);
        driftWad = 0;
        maxSpread = true;
        singleMark = true;
        _assertFitsCap("single-mark mixed fold 2x", 6, WORST_NOTIONAL, 2e18);
        maxSpread = false;
        singleMark = false;
        mixedFoldBook = false;
    }

    function _assertFitsCap(string memory label, uint256 windows, uint256 notional, uint64 leverage) internal {
        (bool okS, bool okW, uint256 lenS, uint256 lenW) = _measureCapped(windows, notional, leverage);
        console.log(label, okS && okW ? "  fits the EIP-7825 allowance" : "  OVER the EIP-7825 allowance");
        // Empty return data on failure == out of gas. Non-empty means the harness broke (a real
        // revert), which must not be reported as a cap breach.
        if (!okS) assertEq(lenS, 0, "capped supply failed with a revert reason, not out-of-gas");
        if (!okW) assertEq(lenW, 0, "capped withdraw failed with a revert reason, not out-of-gas");
        assertTrue(okS, string.concat(label, ": supply must fit the EIP-7825 allowance"));
        assertTrue(okW, string.concat(label, ": withdraw must fit the EIP-7825 allowance"));
    }

    /// The cheap-grief scenario the dust short-circuit neutralizes: same 63-sub-bucket fill but with
    /// minimum-scale swaps (the pre-dust harness default). Every bucket lands under the dust threshold
    /// (~101 tokens/side vs ~0.2-4 tokens posted), so the scan pays ~2 SLOADs + bracket adds per
    /// bucket instead of ~150k tight valuations. Forcing the real ceiling now requires
    /// > pool/1e6 collateral in EVERY sub-bucket (see CALM_NOTIONAL / WORST_NOTIONAL).
    function test_gas_dustSpam() public {
        (uint256 gW, uint256 gS) = _measure(6, 1_000e6, 2e18);
        console.log("== dust-spam (63 sub-buckets, 1k-notional swaps) ==");
        console.log("  withdraw gas:", gW, " supply gas:", gS);
        assertLt(gW, 6_000_000, "dust spam must not force tight valuations");
    }
}
