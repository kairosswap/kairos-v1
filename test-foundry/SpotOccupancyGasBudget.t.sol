// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @notice CI GAS GATE: the SPOT-convention twin of MaxOccupancyGasBudget — the worst-case
///         O(occupied sub-bucket) LP-op gas for SpotRate and SpotCompoundRate books at the E729
///         occupancy ceiling — (6+1) windows x 9 bands = 63 sub-buckets, uniform with Cumulative
///         (the ladder is convention-uniform; Spot additionally reaches band 0 via NEGATIVE rates,
///         which are legal outside Cumulative BUY_FIXED's E512 gate — effectiveRate collateralizes
///         them at |rate| with the MIN_RATE floor). SpotCompound buckets pay the geometric recon's
///         hoisted lnWad+expWad pair per index corner, making them the book-wide worst case.
///
///         Every regime is gated ISOLATED (`forge test --isolate`; --gas-report is NOT isolation).
///         The binding CI enforcement is the dedicated "Run occupancy gas gates ISOLATED" step in
///         .github/workflows/foundry-tests.yaml — see MaxOccupancyGasBudget's header:
///           (a) CALM (2x leverage, +-2bp wiggle -> the netting certificate FIRES on every narrow
///               bucket): a perf regression against CALM_BUDGET.
///           (b) MAX-DISPERSION (MAX_LEVERAGE, members straddle the FULL band width -> the cert MISSES
///               and the expensive corner enumeration runs on every narrow bucket): the funds-safety
///               gate. This is the adversarial worst case an attacker can pin; it MUST stay under
///               EIP-7825's 16,777,216 per-tx cap or an LP withdraw can revert (funds-lock DoS). The
///               calm path alone is NOT a safe gate — it under-measures max-dispersion by
///               ~0.8-0.9M per convention and the single-mark books by ~1.5-1.6M.
///           (c) SINGLE-MARK (2x leverage, full band-width dispersion, near-flat floating rate, tenor
///               rate decoupled at valuation): every narrow bucket fails the FAIR gate clauses while
///               the ACCRUED clauses pass on the young half of the book, which nets the accrued mark
///               under the per-mark gate (netted trio, fair tail skipped) on top of the enumeration
///               (see MaxOccupancyGasBudget.test_gas_singleMarkBook for the full geometry note).
///               Measures ABOVE (b) on every convention (isolated: SpotCompound 13.83M vs 13.09M,
///               SpotRate 12.97M vs 12.26M) and is gated directly against the HARD cap; the
///               book-wide binding worst case is the Cumulative twin (15.33M).
contract SpotOccupancyGasBudget is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 365 days;
    uint32 internal constant BI = 61200; // 17h
    uint32 internal constant TERM = 367200; // 102h = BI * MAX_ACTIVE_WINDOWS (exact E729 floor)
    uint32 internal constant NBUCK = 181; // MAX_NUM_BUCKETS
    uint256 internal constant SETUP = (1_900_000_000 / uint256(BI)) * uint256(BI); // window-aligned
    uint256 internal constant BANDS = 9; // Spot-reachable: 0 (low cap) + 1..6 narrow + 7 (18.5,28] narrow + 8 open cap
    uint256 internal constant HARD_CAP = 16_777_216; // EIP-7825 per-tx gas cap (the funds-safety limit)
    // Both Spot books run with all four box dimensions live, the risk premium included — see the
    // rationale on MaxOccupancyGasBudget. _assertPremiumAxisLive pins it on every measured book.
    uint256 internal constant CALM_BUDGET = 12_800_000; // regression alarm for the cert-FIRING calm path at 63 sub-buckets (isolated: SpotRate 11.90M / SpotCompound 12.69M incl. the per-mark netting trio on the calm books' day-0 fair-bound low bands and the mass-cap pair screen on the bracketed columns) + margin
    uint256 internal constant WORST_BUDGET = 13_700_000; // max-dispersion (cert-MISS) ceiling; < HARD_CAP (16.777M) with wide drift margin. Isolated worst (band-0 ±MIN_RATE straddle): SpotRate 12.78M / SpotCompound 13.61M (incl. the mass-cap pair screen) + margin
    int256 internal constant SINGLEMARK_PROJ = 0.005e18; // decoupled valuation-time tenor rate: under half of band 1's low edge, so every narrow band clears the day-0 fair-bind threshold r > proj*lev/(lev-1) = 2*proj at 2x
    int256 internal constant SINGLEMARK_FLOAT = 0.002e18; // near-flat floating spot rate: buyers accrue ~their full fixed leg, twice the 2x-leverage cap over a term

    MockOracle internal refO;
    MockOracle internal fixedO;
    MockOracle internal floatO;
    MockOracle internal rpO; // live risk-premium oracle — see _premiumAt
    bytes32 internal mkt;
    bool internal maxSpread; // false -> calm center+-2bp (cert fires); true -> full-width band edges (cert misses)
    bool internal singleMark; // true -> near-flat floating rate during fill + tenor rate decoupled at valuation (regime (c))

    address internal incumbent = makeAddr("incumbent");
    address internal lp = makeAddr("lp");
    address internal buyer = makeAddr("buyer");

    function _fund(address a, uint256 amt) internal {
        token.mint(a, amt);
        vm.prank(a);
        token.approve(address(swapCore), type(uint256).max);
    }

    /// @dev Spot-convention market: the reference oracle is a plain spot-rate mock (RateIndexLib
    ///      accumulates CRT), and the fixed slot carries NO compounded attestation (E613 forbids it
    ///      for Spot). Held at 8% so the index drifts like the Cumulative probe's path. `leverage`
    ///      is parameterized so the calm regime seeds at 2x and the worst case at MAX_LEVERAGE.
    function _seed(Types.RateConvention conv, uint64 leverage) internal {
        vm.warp(SETUP);
        refO = new MockOracle();
        fixedO = new MockOracle();
        floatO = new MockOracle();
        rpO = new MockOracle();
        rpO.setValue(int256(PREM_LO));
        refO.setValue(singleMark ? SINGLEMARK_FLOAT : int256(0.08e18));
        fixedO.setValue(0.145e18);
        floatO.setValue(0.145e18);
        (mkt,) = swapCore.createMarket(
            address(refO), address(fixedO), address(floatO), address(token),
            leverage, TERM, 0.01e18, 0.7e18, 0, true, 0, 0.05e18, NBUCK, BI,
            address(rpO), address(rpO), false, 1,
            conv, address(0), type(uint256).max, type(uint256).max
        );
        _fund(incumbent, 100_000_000e6);
        vm.prank(incumbent);
        swapCore.supplyCollateral(mkt, 100_000_000e6, incumbent, 0);
        _fund(buyer, 100_000_000e6);
    }

    /// @dev Band-interior (center) base rate for band b under the 9-band geometric ladder (ρ≈1.52):
    ///      0 -> -1% (Spot-only low cap); 1..6 -> geometric centers; 7 -> 23% ((18.5,28] narrow);
    ///      8 -> 32% (> 28% open cap). Used by the CALM fill (center +- 2bp).
    function _bandRate(uint256 b) internal pure returns (int256) {
        if (b == 0) return -0.01e18; // low open cap (negatives + sub-1.5%)
        if (b == 1) return 0.019e18; // (1.5, 2.28]
        if (b == 2) return 0.029e18; // (2.28, 3.46]
        if (b == 3) return 0.043e18; // (3.46, 5.26]
        if (b == 4) return 0.066e18; // (5.26, 8]
        if (b == 5) return 0.10e18; // (8, 12.15]
        if (b == 6) return 0.15e18; // (12.15, 18.5]
        if (b == 7) return 0.23e18; // (18.5, 28] Spot narrow
        return 0.32e18; // > 28% Spot open high cap
    }

    /// @dev FULL-WIDTH band edges: the two per-bucket members straddle the whole band (max in-band
    ///      dispersion), which at MAX_LEVERAGE forces the certificate to MISS (binding needs spread
    ///      >= rate/leverage; at 12x that collapses on every narrow band), so the expensive corner
    ///      enumeration runs. whichHi=false -> band low edge, true -> band high edge.
    function _bandEdge(uint256 b, bool whichHi) internal pure returns (int256) {
        if (b == 0) return whichHi ? int256(0.015e18) : -int256(0.20e18); // low open cap straddling ±MIN_RATE (kink injection: nA = 4; ~300k costlier isolated than the two-negatives config — binding worst case)
        if (b == 1) return whichHi ? int256(0.0228e18) : int256(0.015e18 + 1);
        if (b == 2) return whichHi ? int256(0.0346e18) : int256(0.0228e18 + 1);
        if (b == 3) return whichHi ? int256(0.0526e18) : int256(0.0346e18 + 1);
        if (b == 4) return whichHi ? int256(0.08e18) : int256(0.0526e18 + 1);
        if (b == 5) return whichHi ? int256(0.1215e18) : int256(0.08e18 + 1);
        if (b == 6) return whichHi ? int256(0.185e18) : int256(0.1215e18 + 1);
        if (b == 7) return whichHi ? int256(0.28e18) : int256(0.185e18 + 1); // Spot (18.5,28] narrow
        return whichHi ? int256(2.0e18) : int256(0.29e18); // Spot > 28% open high cap
    }

    function _warpAndPoke(uint256 t) internal {
        vm.warp(t);
        swapCore.updateMarketRateIndex(mkt); // CRT accrues from refO's held 8% spot rate
    }

    function _buyAt(uint256 t, uint256 band, bool hiSide, uint256 notional) internal {
        _warpAndPoke(t);
        int256 r = maxSpread
            ? _bandEdge(band, hiSide)
            : _bandRate(band) + (hiSide ? int256(0.0002e18) : -int256(0.0002e18));
        fixedO.setValue(r);
        floatO.setValue(r);
        rpO.setValue(int256(hiSide ? PREM_HI : PREM_LO));
        vm.prank(buyer);
        bytes32 id = swapCore.buySwap(mkt, notional, buyer, type(int256).max, type(uint256).max, type(uint256).max);
        if (hiSide) hiIds.push(id);
        else loIds.push(id);
    }

    /// @dev Fill `windows` consecutive time windows x all BANDS Spot-reachable bands with 2 staggered
    ///      swaps each — the first pass on the LOW side of every band, the second on the HIGH side, so
    ///      each bucket holds a low+high pair (calm: a 4bp wiggle; worst: the full band width). Window
    ///      0 late, boundary window early, so all `windows`+1 windows — 8 at full fill — stay
    ///      simultaneously active (no E415).
    function _fill(uint256 windows, uint256 notional) internal {
        delete loIds;
        delete hiIds;
        for (uint256 k = 0; k < windows; k++) {
            uint256 base = SETUP + k * BI;
            (uint256 o1, uint256 o2) =
                k == 0 ? (uint256(BI) * 85 / 100, uint256(BI) * 95 / 100) : (uint256(BI) / 10, uint256(BI) * 6 / 10);
            for (uint256 b = 0; b < BANDS; b++) {
                _buyAt(base + o1 + b * 7 + 7, b, false, notional);
            }
            for (uint256 b = 0; b < BANDS; b++) {
                _buyAt(base + o2 + b * 7 + 7, b, true, notional);
            }
        }
        uint256 bBase = SETUP + windows * BI;
        for (uint256 b = 0; b < BANDS; b++) {
            _buyAt(bBase + 60 + b * 7 + 7, b, false, notional);
        }
        for (uint256 b = 0; b < BANDS; b++) {
            _buyAt(bBase + 1300 + b * 7 + 7, b, true, notional);
        }
    }

    // Above-dust ceiling notionals: sized so per-bucket collateral clears the DUST_BUCKET_DIVISOR
    // short-circuit at a 100M pool (else buckets price at ~2 SLOADs and the scan is not worst-case).
    // The worst case runs at MAX_LEVERAGE, so its notional is scaled up to keep collateral above dust.
    // LIVE RISK-PREMIUM AXIS — mirrors MaxOccupancyGasBudget; see the rationale there. The premium is
    // oracle-posted and re-posted at least daily, so co-bucket members carry different premiums in
    // normal operation; pinning it at zero (the address(0) this gate used to pass) drops a valuation
    // axis from the worst case the suite claims to bound.
    uint256 internal constant PREM_LO = 0.0175e18;
    uint256 internal constant PREM_HI = 0.02e18;

    uint256 internal constant CALM_NOTIONAL = 1_000_000e6;
    uint256 internal constant WORST_NOTIONAL = 6_000_000e6;

    // Every low-side / high-side fill, pushed in identical (window, band) order, so index i pairs
    // the two members of one sub-bucket. Consumed by the axis-liveness pin, reset by _fill.
    bytes32[] internal loIds;
    bytes32[] internal hiIds;

    /// @dev utilFee + riskPremium recorded on a swap position (fields 11/12 of the 14-field tuple).
    function _feesOf(bytes32 swapId) internal view returns (uint256 uf, uint256 rp) {
        (,,,,,,,,,,, uf, rp,) = swapCore.swapPositions(swapId);
    }

    /// @dev A swap's sub-bucket id from its recorded position (baseRate field 6, entryTimestamp
    ///      field 8; Utils.lpRateOf keys both rate types on baseRate).
    function _bucketIdOf(bytes32 swapId, Types.RateConvention conv) internal view returns (uint256) {
        (,,,,,, int256 br,, uint256 ts,,,,,) = swapCore.swapPositions(swapId);
        return Utils.getBucketId(ts, br, BI, NBUCK, conv);
    }

    /// @dev EVERY (window, band) lo/hi pair lands in ONE shared sub-bucket with differing fee sums —
    ///      ASSERTED pairwise over the whole fill (getBucketId keys (window, band), so each occupied
    ///      sub-bucket holds exactly one pair). A single degenerate pair anywhere would let part of
    ///      the measured book price a collapsed fee axis while the gate still claims a worst case.
    ///      The AXIS is the member (utilFee + riskPremium) SUM (Types.Bucket.minFeeSum), so the
    ///      liveness assert is on the sums — differing premiums alone would not prove it.
    function _assertPremiumAxisLive(Types.RateConvention conv) internal view {
        assertEq(loIds.length, hiIds.length, "liveness premise: every low-side fill needs a high-side twin");
        for (uint256 i = 0; i < loIds.length; i++) {
            assertEq(
                _bucketIdOf(loIds[i], conv),
                _bucketIdOf(hiIds[i], conv),
                "liveness premise: each lo/hi pair must share a sub-bucket"
            );
            (uint256 loUf, uint256 loRp) = _feesOf(loIds[i]);
            (uint256 hiUf, uint256 hiRp) = _feesOf(hiIds[i]);
            assertEq(loRp, PREM_LO, "low-side fill must carry the posted low premium");
            assertEq(hiRp, PREM_HI, "high-side fill must carry the posted high premium");
            assertTrue(loUf + loRp != hiUf + hiRp, "co-bucket members must differ on the merged fee-sum axis");
        }
    }

    /// @dev Build the book and leave a funded LP ready to supply/withdraw; returns the snapshot the
    ///      caller must revert to. State written after this does NOT survive vm.revertToState, so
    ///      results must travel back as return values, never as storage.
    function _buildBook(Types.RateConvention conv, uint256 windows, uint256 notional, uint64 leverage)
        internal
        returns (uint256 snap)
    {
        snap = vm.snapshotState();
        _seed(conv, leverage);
        _fund(lp, 1_000_000e6);
        vm.prank(lp);
        swapCore.supplyCollateral(mkt, 1_000_000e6, lp, 0);
        _fill(windows, notional);
        _assertPremiumAxisLive(conv);
        if (singleMark) {
            fixedO.setValue(SINGLEMARK_PROJ); // decouple the valuation-time tenor rate from the book
            // Regime pin, old half of the young-nets / old-brackets mixture (see MaxOccupancyGasBudget).
            assertTrue(swapCore.anyBucketCapBinds(mkt), "single-mark book: old half must carry accrued overshoots");
        }
        vm.roll(block.number + 10);
        _fund(lp, 1_000e6);
    }

    function _measure(Types.RateConvention conv, uint256 windows, uint256 notional, uint64 leverage)
        internal
        returns (uint256 gWithdraw, uint256 gSupply)
    {
        uint256 snap = _buildBook(conv, windows, notional, leverage);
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

    /// @dev Same book, both LP ops funded with EXACTLY the EIP-7825 allowance — see the Cumulative
    ///      twin's test_hardCapLiveness_everyRegimeFitsTheCap for why this complements the budgets.
    function _measureCapped(Types.RateConvention conv, uint256 windows, uint256 notional, uint64 leverage)
        internal
        returns (bool okSupply, bool okWithdraw, uint256 supplyRetLen, uint256 withdrawRetLen)
    {
        uint256 snap = _buildBook(conv, windows, notional, leverage);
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

    /// (a) CALM regression: 2x leverage, cert fires on every narrow bucket, 63 sub-buckets.
    function _probeCalm(Types.RateConvention conv, string memory label) internal {
        console.log(label);
        maxSpread = false;
        (uint256 gW, uint256 gS) = _measure(conv, 6, CALM_NOTIONAL, 2e18);
        console.log("  63 occupied sub-buckets (calm): withdraw gas:", gW, " supply gas:", gS);
        assertLt(gW, CALM_BUDGET, "calm Spot withdraw must stay inside the regression budget");
        assertLt(gS, CALM_BUDGET, "calm Spot supply must stay inside the regression budget");
    }

    /// (b) MAX-DISPERSION funds-safety gate: MAX_LEVERAGE, members straddle the full band width so
    ///     the cert misses and the corner enumeration runs on every narrow bucket. This is the true
    ///     worst case; it must stay under the EIP-7825 hard cap (a withdraw over it reverts -> DoS).
    function _probeWorstCase(Types.RateConvention conv, string memory label) internal {
        console.log(label);
        // Pure-netting baseline: SAME notional / occupancy at LOW leverage (2x, thick collateral) with
        // tiny dispersion, so the certificate FIRES on every narrow bucket (netting, enumeration
        // skipped). At MAX_LEVERAGE even a calm bucket cap-binds, so the netting baseline must be taken
        // at low leverage.
        maxSpread = false;
        (uint256 gNet,) = _measure(conv, 6, WORST_NOTIONAL, 2e18);
        // Worst case: MAX_LEVERAGE + members straddle the full band width -> the cert MISSES on every
        // narrow bucket -> corner enumeration.
        maxSpread = true;
        (uint256 gW, uint256 gS) = _measure(conv, 6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        maxSpread = false;
        console.log("  63 sub-buckets  netting-baseline(2x) / max-dispersion(12x) withdraw gas:", gNet, gW);
        if (gW > HARD_CAP) console.log("  >>> OVER EIP-7825 HARD CAP by:", gW - HARD_CAP);
        // The gate is only meaningful if the worst case actually takes the ENUMERATION path. Same
        // occupancy, so this delta is the corner-enumeration cost the cert skips when it fires — a
        // regression that makes the "worst case" net (the blind spot this gate closes) fails here.
        assertGt(gW, gNet + 300_000, "worst-case must exercise cert-miss enumeration, not pure netting");
        assertLt(gW, WORST_BUDGET, "worst-case Spot withdraw must stay inside the regression budget (EIP-7825 headroom guard)");
        assertLt(gS, WORST_BUDGET, "worst-case Spot supply must stay inside the regression budget (EIP-7825 headroom guard)");
    }

    /// (c) SINGLE-MARK regime book: 2x leverage, full band-width dispersion, near-flat floating rate,
    ///     tenor rate decoupled to 0.5% at valuation — every narrow bucket fails the FAIR gate clauses
    ///     from entry while the ACCRUED clauses pass on the young half of the book (entries older than
    ///     ~TERM/2 have consumed their accrued cap and are both-marks-failed). The young half nets the
    ///     accrued mark under the per-mark gate — trio on top of enumeration — which is why this book
    ///     prices above (b). See MaxOccupancyGasBudget.test_gas_singleMarkBook for why this young/old
    ///     mixture is the adversarial frontier at the E729 ceiling.
    ///
    ///     Asserted against the HARD cap, not WORST_BUDGET, mirroring the Cumulative twin (the
    ///     book-wide binding worst case at 15.33M): SpotCompound measures 13.83M isolated here
    ///     (SpotRate 12.97M).
    function _probeSingleMark(Types.RateConvention conv, string memory label) internal {
        console.log(label);
        // Netting baseline for the enumeration-path assert: same notional/occupancy, calm + coupled.
        maxSpread = false;
        (uint256 gNet,) = _measure(conv, 6, WORST_NOTIONAL, 2e18);
        maxSpread = true;
        singleMark = true;
        (uint256 gW, uint256 gS) = _measure(conv, 6, WORST_NOTIONAL, 2e18);
        maxSpread = false;
        singleMark = false;
        console.log("  63 sub-buckets  netting-baseline(2x) / single-mark(2x) withdraw gas:", gNet, gW);
        console.log("  single-mark supply gas:", gS);
        if (gW > HARD_CAP) console.log("  >>> OVER EIP-7825 HARD CAP by:", gW - HARD_CAP);
        assertGt(gW, gNet + 300_000, "single-mark book must exercise the enumeration path, not pure netting");
        assertLt(gW, HARD_CAP, "single-mark Spot withdraw must stay under the EIP-7825 cap");
        assertLt(gS, HARD_CAP, "single-mark Spot supply must stay under the EIP-7825 cap");
    }

    /// HARD-CAP LIVENESS (both Spot conventions, every regime): the LP paths are executed through
    /// calls funded with EXACTLY the EIP-7825 allowance, so a book that no longer fits fails as the
    /// out-of-gas revert an LP would actually hit, not as a console number. MUST be run under
    /// --isolate (CI has a dedicated isolated step for these two suites) — warm state makes it
    /// optimistic by ~25%, so the budget assertions stay the primary gate.
    function _probeHardCapLiveness(Types.RateConvention conv, string memory label) internal {
        console.log(label);
        maxSpread = true;
        _assertFitsCap(conv, "  max-dispersion", WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        singleMark = true;
        _assertFitsCap(conv, "  single-mark", WORST_NOTIONAL, 2e18);
        maxSpread = false;
        singleMark = false;
        _assertFitsCap(conv, "  calm", CALM_NOTIONAL, 2e18);
    }

    function _assertFitsCap(Types.RateConvention conv, string memory label, uint256 notional, uint64 leverage)
        internal
    {
        (bool okS, bool okW, uint256 lenS, uint256 lenW) = _measureCapped(conv, 6, notional, leverage);
        console.log(label, okS && okW ? " fits the EIP-7825 allowance" : " OVER the EIP-7825 allowance");
        // Empty return data on failure == out of gas; non-empty would be a broken harness, not a cap breach.
        if (!okS) assertEq(lenS, 0, "capped supply failed with a revert reason, not out-of-gas");
        if (!okW) assertEq(lenW, 0, "capped withdraw failed with a revert reason, not out-of-gas");
        assertTrue(okS, string.concat(label, ": supply must fit the EIP-7825 allowance"));
        assertTrue(okW, string.concat(label, ": withdraw must fit the EIP-7825 allowance"));
    }

    function test_hardCapLiveness_spotRate() public {
        _probeHardCapLiveness(Types.RateConvention.SpotRate, "== SpotRate HARD-CAP LIVENESS ==");
    }

    function test_hardCapLiveness_spotCompound() public {
        _probeHardCapLiveness(Types.RateConvention.SpotCompoundRate, "== SpotCompound HARD-CAP LIVENESS ==");
    }

    function test_gas_spotRate_singleMarkBook() public {
        _probeSingleMark(Types.RateConvention.SpotRate, "== SpotRate SINGLE-MARK book (2x, decoupled float) ==");
    }

    function test_gas_spotCompound_singleMarkBook() public {
        _probeSingleMark(
            Types.RateConvention.SpotCompoundRate, "== SpotCompound SINGLE-MARK book (2x, decoupled float) =="
        );
    }

    /// Geometry pin: the fill must track the DEPLOYED constants, not this file's literals. Spot books
    /// reach every band (band 0 is legal outside Cumulative BUY_FIXED's E512 gate), so the occupancy
    /// ceiling is (MAX_ACTIVE_WINDOWS+1) x NUM_RATE_BANDS sub-buckets. A constant or band-ladder change
    /// fails here before either gas budget can silently under-measure. Both the band CENTERS and the
    /// full-width EDGES are pinned into their band.
    function test_geometryTracksDeployedConstants() public pure {
        assertEq(uint256(TERM), uint256(BI) * Utils.MAX_ACTIVE_WINDOWS, "TERM must sit at the exact E729 floor");
        assertEq(BANDS, Utils.NUM_RATE_BANDS, "fill must cover every Spot-reachable band");
        assertEq(uint256(NBUCK), Utils.MAX_NUM_BUCKETS, "fill must run at the bucket-count ceiling");
        Types.RateConvention spot = Types.RateConvention.SpotRate; // band 8 (> 28%) only exists under Spot
        for (uint256 b = 0; b < BANDS; b++) {
            assertEq(Utils.rateBandIndex(_bandRate(b), spot), b, "band center drifted out of its band");
            assertEq(Utils.rateBandIndex(_bandEdge(b, false), spot), b, "band low edge drifted out of its band");
            assertEq(Utils.rateBandIndex(_bandEdge(b, true), spot), b, "band high edge drifted out of its band");
        }
        // Single-mark book: every NARROW band's low edge must clear the day-0 fair-bind threshold
        // r > proj * lev/(lev-1) = 2*proj at 2x, so the decoupled tenor rate projection-cap-binds
        // the fair mark on every narrow bucket from entry (bands 0 and BANDS-1 bracket as open caps).
        for (uint256 b = 1; b + 1 < BANDS; b++) {
            assertGt(_bandEdge(b, false), SINGLEMARK_PROJ * 2, "narrow band low edge under the day-0 fair-bind threshold");
        }
    }

    function test_gas_spotRate_calm() public {
        _probeCalm(Types.RateConvention.SpotRate, "== SpotRate CALM 7x9 = 63 sub-bucket ceiling ==");
    }

    function test_gas_spotCompound_calm() public {
        _probeCalm(Types.RateConvention.SpotCompoundRate, "== SpotCompound CALM 7x9 = 63 sub-bucket ceiling ==");
    }

    function test_gas_spotRate_worstCase_maxDispersion() public {
        _probeWorstCase(Types.RateConvention.SpotRate, "== SpotRate WORST-CASE (max dispersion, MAX_LEVERAGE) ==");
    }

    function test_gas_spotCompound_worstCase_maxDispersion() public {
        _probeWorstCase(
            Types.RateConvention.SpotCompoundRate, "== SpotCompound WORST-CASE (max dispersion, MAX_LEVERAGE) =="
        );
    }

    /// @dev Measures the withdraw-gas SLOPE per occupied sub-bucket at 27 / 45 / 63 sub-buckets
    ///      (Ws = 2/4/6 × 9 bands), the Spot twin of MaxOccupancyGasBudget.test_gas_vs_occupancy.
    ///      Reported for BOTH Spot conventions because their per-bucket cost differs (SpotCompound
    ///      pays the geometric recon's lnWad+expWad pair). MUST be read from an ISOLATED run (cold
    ///      access); plain `forge test` pre-warms and undercounts the slope ~25%.
    function _sweep(Types.RateConvention conv, string memory label) internal {
        maxSpread = false;
        uint256[3] memory Ws = [uint256(2), 4, 6];
        console.log(label);
        uint256 prevG;
        uint256 prevOcc;
        for (uint256 i = 0; i < Ws.length; i++) {
            (uint256 gW,) = _measure(conv, Ws[i], CALM_NOTIONAL, 2e18);
            uint256 occ = (Ws[i] + 1) * BANDS;
            console.log("  occupied sub-buckets:", occ);
            console.log("     withdraw gas:", gW);
            if (i > 0) {
                console.log("     marginal gas/bucket since last:", (gW - prevG) / (occ - prevOcc));
            }
            prevG = gW;
            prevOcc = occ;
        }
    }

    function test_gas_vs_occupancy() public {
        _sweep(Types.RateConvention.SpotRate, "== SpotRate: LP-op gas vs occupied sub-buckets (9 bands, above-dust) ==");
        _sweep(
            Types.RateConvention.SpotCompoundRate,
            "== SpotCompound: LP-op gas vs occupied sub-buckets (9 bands, above-dust) =="
        );
    }
}
