// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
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
///           (a) CALM (2x leverage, +-2bp wiggle -> the netting certificate FIRES on every narrow
///               bucket): a perf regression against CALM_BUDGET (guards e.g. copyBucketHot's cold-SLOAD
///               skips).
///           (b) MAX-DISPERSION (MAX_LEVERAGE, members straddle the FULL band width -> the cert MISSES
///               and the corner enumeration runs on every narrow bucket): the funds-safety gate. This
///               is the hard worst case an adversary can pin; it MUST stay under EIP-7825's 16,777,216
///               per-tx cap or an LP withdraw can revert (funds-lock DoS). The calm path alone is NOT a
///               safe gate — it under-measures max-dispersion by ~0.7M and the binding
///               single-mark book by ~1.5M.
///           (c) SINGLE-MARK (2x leverage, full band-width dispersion, near-flat floating index, tenor
///               rate decoupled at valuation): every narrow bucket fails the FAIR gate clauses while the
///               ACCRUED clauses pass on the young half of the book — those buckets net the accrued
///               mark (paying the netted trio on top of the enumeration, per-mark gate) while the fair
///               mark keeps its bracket; the old half is both-marks-failed. Measures ABOVE (b) on
///               every convention (isolated: 15.33M here vs 14.50M; SpotCompound 13.83M vs 13.09M), so
///               it is the binding worst case and is gated directly against the EIP-7825 HARD cap.
///               This Cumulative book is the book-wide binding worst case (~1.45M under the cap).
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
contract MaxOccupancyGasBudget is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 365 days;
    uint32 internal constant BI = 61200; // 17h
    uint32 internal constant TERM = 367200; // 102h = BI * MAX_ACTIVE_WINDOWS (exact E729 floor)
    uint32 internal constant NBUCK = 181; // MAX_NUM_BUCKETS
    uint256 internal constant SETUP = (1_900_000_000 / uint256(BI)) * uint256(BI); // window-aligned
    uint256 internal constant BANDS = 9; // uniform ladder: 0 (low cap) + 1..7 narrow + 8 (>28%) open cap
    uint256 internal constant HARD_CAP = 16_777_216; // EIP-7825 per-tx gas cap (the funds-safety limit)
    uint256 internal constant CALM_BUDGET = 14_400_000; // regression alarm for the cert-FIRING calm path at 63 sub-buckets (isolated: 14.31M — includes the per-mark netting trio on the calm books' day-0 fair-bound low bands, the (18.5,28] band as a narrow enumerated column, and the mass-cap pair screen on the bracketed columns) + margin
    uint256 internal constant WORST_BUDGET = 15_150_000; // max-dispersion (cert-MISS) ceiling; < HARD_CAP (16.777M) with drift margin. Isolated worst: 15.02M (incl. the mass-cap pair screen across the bracketed book) + margin
    uint256 internal constant MASSCAP_BUDGET = 16_100_000; // regime (e): bracket book + valve × clamped-enumeration ΔE; must hold under HARD_CAP with margin. Isolated: 15.90M (valve 8, ~139k per applied fold) + margin
    // LIVE RISK-PREMIUM AXIS. The premium is oracle-posted (RiskRateOracle; the deployed config
    // re-posts on a <=24h staleness bound and a 4h minimum interval), so members of one bucket carry
    // DIFFERENT premiums in normal operation — a 5-day production window spans up to 30 posts. The
    // gate previously passed address(0) for both premium slots, which pinned every swap at premium 0
    // and silently removed a whole valuation axis from the worst case it claims to bound. These two
    // values are ladder-realistic (the live 30d premiums sit at ~1.75-2%) and, more to the point,
    // DIFFERENT: the cost is set by the axis being non-degenerate, not by the spread's magnitude.
    uint256 internal constant PREM_LO = 0.0175e18;
    uint256 internal constant PREM_HI = 0.02e18;
    int256 internal constant SINGLEMARK_PROJ = 0.005e18; // decoupled valuation-time tenor rate: under half of band 1's low edge, so every narrow band clears the day-0 fair-bind threshold r > proj*lev/(lev-1) = 2*proj at 2x
    uint256 internal constant SINGLEMARK_DRIFT = 0.002e18; // near-flat floating index: buyers accrue ~their full fixed leg, twice the 2x-leverage cap over a term

    MockOracle internal refO;
    MockOracle internal fixedO;
    MockOracle internal floatO;
    MockOracle internal rpO; // live risk-premium oracle — see _premiumAt
    bytes32 internal mkt;
    bool internal maxSpread; // false -> calm center+-2bp (cert fires); true -> full-width band edges (cert misses)
    bool internal singleMark; // true -> near-flat index during fill + tenor rate decoupled at valuation (regime (c))
    bool internal massCapBook; // true -> whale cohort + band-edge dust extreme per bucket (regime (e))
    uint256 internal constant MASSCAP_DUST_NOTIONAL = 1_000e6; // the live extreme: tiny vs the whale, above min collateral

    bytes32 internal lastSwapId;
    // Every low-side / high-side fill, pushed in identical (window, band) order, so index i pairs
    // the two members of one sub-bucket. Consumed by the axis-liveness pin, reset by _fill.
    bytes32[] internal loIds;
    bytes32[] internal hiIds;

    address internal incumbent = makeAddr("incumbent");
    address internal lp = makeAddr("lp");
    address internal buyer = makeAddr("buyer");

    function _fund(address a, uint256 amt) internal {
        token.mint(a, amt);
        vm.prank(a);
        token.approve(address(swapCore), type(uint256).max);
    }

    function _seed(uint64 leverage) internal {
        vm.warp(SETUP);
        refO = new MockOracle();
        fixedO = new MockOracle();
        floatO = new MockOracle();
        rpO = new MockOracle();
        rpO.setValue(int256(PREM_LO));
        refO.setValue(0);
        refO.setCumulativeIndex(RAY);
        fixedO.setValue(0.145e18);
        fixedO.setCompoundedQuote(true);
        floatO.setValue(0.145e18);
        (mkt,) = swapCore.createMarket(
            address(refO), address(fixedO), address(floatO), address(token),
            leverage, TERM, 0.01e18, 0.7e18, 0, true, 0, 0.05e18, NBUCK, BI,
            address(rpO), address(rpO), false, 1,
            Types.RateConvention.Cumulative, address(0), type(uint256).max, type(uint256).max
        );
        _fund(incumbent, 100_000_000e6);
        vm.prank(incumbent);
        swapCore.supplyCollateral(mkt, 100_000_000e6, incumbent, 0);
        _fund(buyer, 100_000_000e6);
    }

    /// @dev Band-interior (center) base rate for band b under the uniform 9-band geometric ladder:
    ///      band 0 is the low open cap, filled with a sub-1.5% POSITIVE rate (Cumulative bars
    ///      negatives, E512); 1..7 geometric narrow centers; 8 is the > 28% open cap. Fees are carried
    ///      as separate moments under base-banding, so they do not shift the band — centers only need
    ///      to keep the base rate (and the ±2bp wiggle) inside the band.
    function _bandRate(uint256 b) internal pure returns (int256) {
        if (b == 0) return 0.01e18; // (0, 1.5%] low open cap (positive, above dust)
        if (b == 1) return 0.019e18; // (1.5, 2.28]
        if (b == 2) return 0.029e18; // (2.28, 3.46]
        if (b == 3) return 0.043e18; // (3.46, 5.26]
        if (b == 4) return 0.066e18; // (5.26, 8]
        if (b == 5) return 0.10e18; // (8, 12.15]
        if (b == 6) return 0.15e18; // (12.15, 18.5]
        if (b == 7) return 0.23e18; // (18.5, 28] narrow
        return 0.32e18; // > 28% open high cap
    }

    /// @dev FULL-WIDTH band edges: the two per-bucket members straddle the whole band (max in-band
    ///      dispersion), which at MAX_LEVERAGE forces the certificate to MISS on every narrow band, so
    ///      the corner enumeration runs. bands 0 and 8 (the open caps) bracket regardless; the
    ///      narrow bands 1..7 are where the miss bites. whichHi=false -> low edge, true -> high edge.
    function _bandEdge(uint256 b, bool whichHi) internal pure returns (int256) {
        if (b == 0) return whichHi ? int256(0.014e18) : int256(0.008e18); // low open cap (positive, bucket above dust). A +MIN_RATE-straddling lo edge (5e13, kink injection nA = 3) measures ~1.3M CHEAPER isolated — fold cost rides the members' rate scale, not the kink count — so these edges stay the binding worst case.
        if (b == 1) return whichHi ? int256(0.0228e18) : int256(0.015e18 + 1);
        if (b == 2) return whichHi ? int256(0.0346e18) : int256(0.0228e18 + 1);
        if (b == 3) return whichHi ? int256(0.0526e18) : int256(0.0346e18 + 1);
        if (b == 4) return whichHi ? int256(0.08e18) : int256(0.0526e18 + 1);
        if (b == 5) return whichHi ? int256(0.1215e18) : int256(0.08e18 + 1);
        if (b == 6) return whichHi ? int256(0.185e18) : int256(0.1215e18 + 1);
        if (b == 7) return whichHi ? int256(0.28e18) : int256(0.185e18 + 1); // (18.5, 28] narrow
        return whichHi ? int256(2.0e18) : int256(0.29e18); // > 28% open high cap
    }

    /// @dev Premium posted for a given fill leg. Alternating by side makes every sub-bucket's two
    ///      members straddle the premium range, which is what a re-posting oracle produces.
    function _premiumAt(bool hiSide) internal pure returns (int256) {
        return int256(hiSide ? PREM_HI : PREM_LO);
    }

    function _warpAndPoke(uint256 t) internal {
        vm.warp(t);
        uint256 drift = singleMark ? SINGLEMARK_DRIFT : 0.08e18;
        refO.setCumulativeIndex(RAY + drift * 1e9 * (t - SETUP) / YEAR);
        swapCore.updateMarketRateIndex(mkt);
    }

    function _buyAt(uint256 t, uint256 band, bool hiSide, uint256 notional) internal {
        _warpAndPoke(t);
        int256 r = maxSpread
            ? _bandEdge(band, hiSide)
            : _bandRate(band) + (hiSide ? int256(0.0002e18) : -int256(0.0002e18));
        // Regime (e): the high side is a small live extreme at the band's high edge beside a whale
        // cohort at the center — the live dust-extreme shape whose concentrated variance makes the
        // Chebyshev thresholds clamp and the mass cap's clamped enumeration actually run.
        if (massCapBook && hiSide) {
            r = _bandEdge(band, true);
            notional = MASSCAP_DUST_NOTIONAL;
        }
        fixedO.setValue(r);
        floatO.setValue(r);
        rpO.setValue(_premiumAt(hiSide));
        vm.prank(buyer);
        lastSwapId = swapCore.buySwap(mkt, notional, buyer, type(int256).max, type(uint256).max, type(uint256).max);
        if (hiSide) hiIds.push(lastSwapId);
        else loIds.push(lastSwapId);
    }

    /// @dev Fill `windows` consecutive time windows × all BANDS reachable bands (0..BANDS-1) with 2
    ///      staggered swaps each — first pass on the LOW side of every band, second on the HIGH side.
    ///      Window 0 is filled LATE in its interval so that when the boundary window (index `windows`)
    ///      is filled EARLY, all `windows`+1 windows stay simultaneously active (no expired-unsettled
    ///      ⇒ no E415).
    function _fill(uint256 windows, uint256 notional) internal {
        delete loIds;
        delete hiIds;
        for (uint256 k = 0; k < windows; k++) {
            uint256 base = SETUP + k * BI;
            (uint256 o1, uint256 o2) = k == 0 ? (uint256(BI) * 85 / 100, uint256(BI) * 95 / 100) : (uint256(BI) / 10, uint256(BI) * 6 / 10);
            for (uint256 b = 0; b < BANDS; b++) {
                _buyAt(base + o1 + b * 7 + 7, b, false, notional);
            }
            for (uint256 b = 0; b < BANDS; b++) {
                _buyAt(base + o2 + b * 7 + 7, b, true, notional);
            }
        }
        // Boundary window: filled at its very start so window 0's late entries are still < TERM old.
        uint256 bBase = SETUP + windows * BI;
        for (uint256 b = 0; b < BANDS; b++) {
            _buyAt(bBase + 60 + b * 7 + 7, b, false, notional);
        }
        for (uint256 b = 0; b < BANDS; b++) {
            _buyAt(bBase + 1300 + b * 7 + 7, b, true, notional);
        }
    }

    // Above-dust ceiling notionals: the dust short-circuit skips buckets whose aggregate collateral is
    // ≤ pool.totalCollateral / DUST_BUCKET_DIVISOR (~101 tokens here), so the REAL worst case needs
    // per-bucket collateral above that. The worst case runs at MAX_LEVERAGE (thinner collateral), so
    // its notional is scaled up to stay above dust.
    uint256 internal constant CALM_NOTIONAL = 1_000_000e6;
    uint256 internal constant WORST_NOTIONAL = 6_000_000e6;

    /// @dev utilFee + riskPremium recorded on a settled-in swap position (fields 11/12 of the
    ///      14-field tuple).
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
    ///      ASSERTED pairwise over the whole fill. getBucketId keys (window, band), so each occupied
    ///      sub-bucket holds exactly one such pair; a single degenerate pair ANYWHERE would let part
    ///      of the measured book price a collapsed fee axis (cheaper corner loop) while the gate
    ///      still claims a worst case. Without this, a harness change that flattens the premium
    ///      (the address(0) this gate used to carry) would silently drop a valuation axis and
    ///      under-measure the worst case it exists to bound.
    ///      The AXIS is the member (utilFee + riskPremium) SUM (Types.Bucket.minFeeSum), so differing
    ///      premiums alone no longer prove it live — a utilFee drift that exactly cancels the premium
    ///      step would collapse the sums. The liveness assert is on the sums.
    function _assertPremiumAxisLive() internal view {
        assertEq(loIds.length, hiIds.length, "liveness premise: every low-side fill needs a high-side twin");
        for (uint256 i = 0; i < loIds.length; i++) {
            assertEq(
                _bucketIdOf(loIds[i], Types.RateConvention.Cumulative),
                _bucketIdOf(hiIds[i], Types.RateConvention.Cumulative),
                "liveness premise: each lo/hi pair must share a sub-bucket"
            );
            (uint256 loUf, uint256 loRp) = _feesOf(loIds[i]);
            (uint256 hiUf, uint256 hiRp) = _feesOf(hiIds[i]);
            assertEq(loRp, PREM_LO, "low-side fill must carry the posted low premium");
            assertEq(hiRp, PREM_HI, "high-side fill must carry the posted high premium");
            assertTrue(loUf + loRp != hiUf + hiRp, "co-bucket members must differ on the merged fee-sum axis");
        }
    }

    /// @dev Build the book: seed the market, fill `windows`+1 active windows (occ = (windows+1)*BANDS),
    ///      pin the regime invariants, and leave a funded LP ready to supply/withdraw. Returns the
    ///      snapshot id the caller MUST revert to — every measurement runs on a fresh book.
    ///      NOTE: state written after this point does not survive `vm.revertToState`, so measurement
    ///      results must travel back as return values, never as storage on this contract.
    function _buildBook(uint256 windows, uint256 notional, uint64 leverage) internal returns (uint256 snap) {
        snap = vm.snapshotState();
        _seed(leverage);
        _fund(lp, 1_000_000e6);
        vm.prank(lp);
        swapCore.supplyCollateral(mkt, 1_000_000e6, lp, 0);
        _fill(windows, notional);
        _assertPremiumAxisLive();
        if (massCapBook) _assertMassCapAxesLive();
        if (singleMark) {
            fixedO.setValue(SINGLEMARK_PROJ); // decouple the valuation-time tenor rate from the book
            // Regime pin, old half: the book is deliberately a young-nets / old-brackets MIXTURE
            // (an all-single-mark book is geometrically impossible at the E729 ceiling — see the
            // caller's note), so the old cohorts' accrued overshoots must exist. A drift that let
            // the whole book net would flip this false and silently cheapen the measured worst
            // case. The young-nets half is pinned by the relative-gas assert in the caller.
            assertTrue(swapCore.anyBucketCapBinds(mkt), "single-mark book: old half must carry accrued overshoots");
        }
        vm.roll(block.number + 10); // clear the 1-block LP deposit lock
        _fund(lp, 1_000e6);
    }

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

    /// (a) CALM regression: 2x leverage, cert fires; slope at 27 / 45 / 63 occupied sub-buckets.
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

    /// (b) MAX-DISPERSION funds-safety gate: MAX_LEVERAGE, members straddle the full band width so the
    ///     cert misses and the corner enumeration runs on every narrow bucket. The true worst case; it
    ///     must stay under the EIP-7825 hard cap (a withdraw over it reverts -> DoS).
    function test_gas_worstCase_maxDispersion() public {
        // Pure-netting baseline: SAME notional / occupancy at LOW leverage (2x, thick collateral) with
        // tiny dispersion so the cert FIRES. At MAX_LEVERAGE even a calm bucket cap-binds, so the
        // netting baseline must be taken at low leverage.
        maxSpread = false;
        (uint256 gNet,) = _measure(6, WORST_NOTIONAL, 2e18);
        // Worst case: MAX_LEVERAGE + full band-width dispersion -> the cert MISSES -> corner enumeration.
        maxSpread = true;
        (uint256 gW, uint256 gS) = _measure(6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        maxSpread = false;
        console.log("== Cumulative WORST-CASE (max dispersion, MAX_LEVERAGE), 63 sub-buckets ==");
        console.log("  netting-baseline(2x) / max-dispersion(12x) withdraw gas:", gNet, gW);
        if (gW > HARD_CAP) console.log("  >>> OVER EIP-7825 HARD CAP by:", gW - HARD_CAP);
        // Only meaningful if the worst case takes the ENUMERATION path: same occupancy, so the delta is
        // the corner-enumeration cost the cert skips when it fires. A regression that makes it net fails here.
        assertGt(gW, gNet + 300_000, "worst-case must exercise cert-miss enumeration, not pure netting");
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
    ///     Measured ABOVE the max-dispersion book on every convention (isolated: 15.33M vs 14.50M
    ///     here) — the true worst case was never (b). Asserted against the HARD cap, not
    ///     WORST_BUDGET: this Cumulative book is the book-wide binding worst case (~1.45M under
    ///     EIP-7825; the Spot twins measure 13.83M/12.97M on their 63-bucket books).
    function test_gas_singleMarkBook() public {
        // Netting baseline for the enumeration-path assert: same notional/occupancy, calm + coupled.
        maxSpread = false;
        (uint256 gNet,) = _measure(6, WORST_NOTIONAL, 2e18);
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
        console.log("  netting-baseline(2x) / max-dispersion(2x) / single-mark(2x) withdraw gas:", gNet, gMaxDisp, gW);
        console.log("  single-mark supply gas:", gS);
        if (gW > HARD_CAP) console.log("  >>> OVER EIP-7825 HARD CAP by:", gW - HARD_CAP);
        assertGt(gW, gNet + 300_000, "single-mark book must exercise the enumeration path, not pure netting");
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

    /// @dev Regime-(e) liveness premise: the fill must actually produce the shape it claims — on
    ///      every sampled sub-bucket the Chebyshev thresholds clamp strictly inside the box with a
    ///      minority near mass, so the measured book genuinely exercises the applied path (a
    ///      harness drift that stopped the cap applying would silently under-measure the gate).
    function _assertMassCapAxesLive() internal view {
        for (uint256 i = 0; i < loIds.length; i++) {
            uint256 id = _bucketIdOf(loIds[i], Types.RateConvention.Cumulative);
            Types.Bucket memory bk = _bucketAt(mkt, id);
            SwapFormulas.MassAxes memory a = SwapFormulas.massCapAxes(
                bk.lpNotional,
                bk.memberCount,
                bk.weightedLpRate,
                bk.weightedRateSq,
                bk.weightedUtilFee + bk.weightedRiskPremium,
                bk.weightedFeeSq,
                int256(bk.minLpRate),
                int256(bk.maxLpRate),
                uint256(bk.minFeeSum),
                uint256(bk.maxFeeSum)
            );
            assertTrue(a.any, "mass-cap book: thresholds must clamp on every filled bucket");
            assertLt(a.m, bk.lpNotional, "mass-cap book: near mass must stay a strict minority");
            if (bk.memberCount == 2) {
                assertFalse(
                    SwapFormulas.massCapPairSkip(
                        bk.lpNotional,
                        bk.weightedLpRate,
                        bk.weightedUtilFee + bk.weightedRiskPremium,
                        int256(bk.minLpRate),
                        int256(bk.maxLpRate),
                        uint256(bk.minFeeSum),
                        uint256(bk.maxFeeSum)
                    ),
                    "mass-cap book: the pair screen must not skip the whale+dust shape"
                );
            }
        }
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

        massCapBook = false;
        _assertFitsCap("calm", 6, CALM_NOTIONAL, 2e18);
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
