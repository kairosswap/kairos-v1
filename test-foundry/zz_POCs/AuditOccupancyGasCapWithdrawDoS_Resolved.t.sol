// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @notice AUDIT PoC — "LP share mutations exceed the EIP-7825 gas cap at the occupancy ceiling".
///
///         REPORTED: BucketBoundsLib._boundsFallback enumerates 2^5 = 32 box corners (base rate,
///         entry index, utilFee, riskPremium, entry time). Over a fully occupied book the
///         O(occupied) scan in supplyCollateral / withdrawCollateral was measured at 21,029,379
///         gas — above EIP-7825's 16,777,216 per-transaction cap — so an LP cannot withdraw and
///         the market is bricked for share mutations.
///
///         This file rebuilds the reported configuration EXACTLY as published, so the finding can
///         be re-run against any commit rather than argued by analogy to the gate suites:
///           - 30-day swap term, 5-day bucket interval  (= the E729 floor: 30d / 5d == 6 ==
///             Utils.MAX_ACTIVE_WINDOWS, so the book carries 7 simultaneously-active time windows)
///           - 9 rate bands, every one occupied         (7 x 9 = 63 active sub-buckets, the ceiling)
///           - 3.5x leverage
///           - the withdrawal executed through a call funded with EXACTLY 16,777,216 gas, which is
///             the mechanism the report used and the one an LP actually meets on-chain
///
///         STATUS: RESOLVED. The breach was real and reproducible; the root cause was that utilFee
///         and riskPremium were carried as two SEPARATE box dimensions while every valuation
///         consumes them only through their SUM, so the corner count was 2x larger than the
///         geometry requires. Types.Bucket now stores the per-member (utilFee + riskPremium) sum's
///         extremes as ONE axis and the premium coordinate is gone from the enumeration.
///
///         MEASURED, this file run unmodified against both trees (forge test --isolate, the
///         on-chain-honest mode — see the RUNNING note). It compiles against both because it uses
///         only the public API, so the two columns are the same code on two commits:
///
///                                          pre-fix (a12bdd55)   post-fix (fee-sum axis)
///           max-dispersion withdraw            20,965,202            14,729,751
///           single-mark    withdraw            21,882,821            15,085,989
///           call funded with exactly 2^24      out of gas            completes
///
///         The pre-fix max-dispersion figure lands within 0.3% of the reported 21,029,379, which is
///         what establishes this reproduction as faithful to the one submitted rather than merely
///         analogous to it. Post-fix worst case leaves 1,691,227 gas of headroom under the cap.
///
///         RUNNING: MUST be run under `--isolate` (cold access + per-call intrinsic gas). Run warm,
///         this same book measures 12.58M / 12.94M — understating by ~15% and reporting 3.84M of
///         headroom where the honest figure is 1.69M, i.e. more than double. The suite still PASSES
///         warm, which is exactly the hazard: it would look like coverage while tolerating a ~2M
///         regression that bricks withdrawals on-chain. CI therefore runs it in the dedicated
///         isolated step alongside MaxOccupancyGasBudget / SpotOccupancyGasBudget. Ongoing budget
///         enforcement lives in those suites; this file is the finding's own reproduction.
contract AuditOccupancyGasCapWithdrawDoS_Resolved is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 365 days;

    // ── The reported configuration ────────────────────────────────────────────
    uint32 internal constant BI = 5 days; // 432,000 — reported bucket interval
    uint32 internal constant TERM = 30 days; // 2,592,000 — reported swap term (== BI * 6)
    uint64 internal constant LEVERAGE = 3.5e18; // reported leverage
    uint256 internal constant BANDS = 9; // reported rate-band count
    uint256 internal constant WINDOWS = 6; // full windows; +1 boundary overlap = 7 active
    uint32 internal constant NBUCK = 181; // MAX_NUM_BUCKETS

    uint256 internal constant HARD_CAP = 16_777_216; // EIP-7825 per-transaction gas cap
    uint256 internal constant SETUP = (1_900_000_000 / uint256(BI)) * uint256(BI); // window-aligned

    // Live risk-premium axis — the premise of the finding. The premium is oracle-posted
    // (RiskRateOracle: <=24h staleness, 4h minimum interval), so a 5-day production window spans up
    // to 30 posts and co-bucket members carry DIFFERENT premiums in ordinary operation. The cost is
    // set by the axis being non-degenerate, not by the spread's magnitude.
    uint256 internal constant PREM_LO = 0.0175e18;
    uint256 internal constant PREM_HI = 0.02e18;

    // Locked-collateral budget: 126 swaps at 3.5x must stay inside the pool. Sized so the book's
    // utilization tracks the gate suites' worst case rather than reverting on capacity (E-util).
    uint256 internal constant NOTIONAL = 1_750_000e6;

    // Single-mark regime (the binding worst case): near-flat floating index during the fill, tenor
    // rate decoupled at valuation. Every narrow band must clear the day-0 fair-bind threshold
    // r > proj * lev/(lev-1), which at 3.5x is proj * 1.4.
    int256 internal constant SINGLEMARK_PROJ = 0.005e18;
    uint256 internal constant SINGLEMARK_DRIFT = 0.002e18;

    MockOracle internal refO;
    MockOracle internal fixedO;
    MockOracle internal floatO;
    MockOracle internal rpO;
    bytes32 internal mkt;
    bool internal maxSpread;
    bool internal singleMark;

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

    function _seed() internal {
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
            LEVERAGE, TERM, 0.01e18, 0.7e18, 0, true, 0, 0.05e18, NBUCK, BI,
            address(rpO), address(rpO), false, 1,
            Types.RateConvention.Cumulative, 0, false, address(0), type(uint256).max, type(uint256).max
        );
        _fund(incumbent, 100_000_000e6);
        vm.prank(incumbent);
        swapCore.supplyCollateral(mkt, 100_000_000e6, incumbent, 0);
        _fund(buyer, 100_000_000e6);
    }

    /// @dev Band-interior centers of the uniform 9-band geometric ladder (band 0 is the low open
    ///      cap, filled with a sub-floor POSITIVE rate since Cumulative bars negatives per E512;
    ///      band 8 is the > 28% open cap).
    function _bandRate(uint256 b) internal pure returns (int256) {
        if (b == 0) return 0.01e18;
        if (b == 1) return 0.019e18;
        if (b == 2) return 0.029e18;
        if (b == 3) return 0.043e18;
        if (b == 4) return 0.066e18;
        if (b == 5) return 0.10e18;
        if (b == 6) return 0.15e18;
        if (b == 7) return 0.23e18;
        return 0.32e18;
    }

    /// @dev FULL-WIDTH band edges: the two members of each sub-bucket straddle the whole band, which
    ///      is what forces the netting certificate to MISS and the corner enumeration to run — the
    ///      code path the finding is about.
    function _bandEdge(uint256 b, bool whichHi) internal pure returns (int256) {
        if (b == 0) return whichHi ? int256(0.014e18) : int256(0.008e18);
        if (b == 1) return whichHi ? int256(0.0228e18) : int256(0.015e18 + 1);
        if (b == 2) return whichHi ? int256(0.0346e18) : int256(0.0228e18 + 1);
        if (b == 3) return whichHi ? int256(0.0526e18) : int256(0.0346e18 + 1);
        if (b == 4) return whichHi ? int256(0.08e18) : int256(0.0526e18 + 1);
        if (b == 5) return whichHi ? int256(0.1215e18) : int256(0.08e18 + 1);
        if (b == 6) return whichHi ? int256(0.185e18) : int256(0.1215e18 + 1);
        if (b == 7) return whichHi ? int256(0.28e18) : int256(0.185e18 + 1);
        return whichHi ? int256(2.0e18) : int256(0.29e18);
    }

    function _warpAndPoke(uint256 t) internal {
        vm.warp(t);
        uint256 drift = singleMark ? SINGLEMARK_DRIFT : 0.08e18;
        refO.setCumulativeIndex(RAY + drift * 1e9 * (t - SETUP) / YEAR);
        swapCore.updateMarketRateIndex(mkt);
    }

    function _buyAt(uint256 t, uint256 band, bool hiSide) internal {
        _warpAndPoke(t);
        int256 r = maxSpread
            ? _bandEdge(band, hiSide)
            : _bandRate(band) + (hiSide ? int256(0.0002e18) : -int256(0.0002e18));
        fixedO.setValue(r);
        floatO.setValue(r);
        rpO.setValue(int256(hiSide ? PREM_HI : PREM_LO));
        vm.prank(buyer);
        bytes32 id = swapCore.buySwap(mkt, NOTIONAL, buyer, type(int256).max, type(uint256).max, type(uint256).max);
        if (hiSide) hiIds.push(id);
        else loIds.push(id);
    }

    /// @dev Fill all 7 active windows x 9 bands with 2 staggered swaps each (low then high side of
    ///      every band). Window 0 is filled LATE in its interval so that when the boundary window is
    ///      filled EARLY, all 7 windows stay simultaneously active (no expired-unsettled => no E415).
    function _fill() internal {
        delete loIds;
        delete hiIds;
        for (uint256 k = 0; k < WINDOWS; k++) {
            uint256 base = SETUP + k * BI;
            (uint256 o1, uint256 o2) = k == 0
                ? (uint256(BI) * 85 / 100, uint256(BI) * 95 / 100)
                : (uint256(BI) / 10, uint256(BI) * 6 / 10);
            for (uint256 b = 0; b < BANDS; b++) _buyAt(base + o1 + b * 7 + 7, b, false);
            for (uint256 b = 0; b < BANDS; b++) _buyAt(base + o2 + b * 7 + 7, b, true);
        }
        uint256 bBase = SETUP + WINDOWS * BI;
        for (uint256 b = 0; b < BANDS; b++) _buyAt(bBase + 60 + b * 7 + 7, b, false);
        for (uint256 b = 0; b < BANDS; b++) _buyAt(bBase + 1300 + b * 7 + 7, b, true);
    }

    function _feesOf(bytes32 id) internal view returns (uint256 uf, uint256 rp) {
        (,,,,,,,,,,, uf, rp,) = swapCore.swapPositions(id);
    }

    function _bucketIdOf(bytes32 id) internal view returns (uint256) {
        (,,,,,, int256 br,, uint256 ts,,,,,) = swapCore.swapPositions(id);
        return Utils.getBucketId(ts, br, BI, NBUCK, Types.RateConvention.Cumulative);
    }

    /// @dev The finding's premise, asserted rather than assumed: every occupied sub-bucket holds two
    ///      members whose FEE SUMS differ. If any pair went degenerate the book would price a
    ///      collapsed axis and this PoC would under-reproduce the very cost it exists to measure.
    function _assertOccupancyAndAxisLive() internal view {
        assertEq(loIds.length, hiIds.length, "every low-side fill needs a high-side twin");
        assertEq(loIds.length, (WINDOWS + 1) * BANDS, "must occupy exactly 7 windows x 9 bands");
        uint256 distinct;
        uint256[] memory seen = new uint256[](loIds.length);
        for (uint256 i = 0; i < loIds.length; i++) {
            uint256 id = _bucketIdOf(loIds[i]);
            assertEq(id, _bucketIdOf(hiIds[i]), "each lo/hi pair must share a sub-bucket");
            (uint256 loUf, uint256 loRp) = _feesOf(loIds[i]);
            (uint256 hiUf, uint256 hiRp) = _feesOf(hiIds[i]);
            assertEq(loRp, PREM_LO, "low-side fill must carry the posted low premium");
            assertEq(hiRp, PREM_HI, "high-side fill must carry the posted high premium");
            assertTrue(loUf + loRp != hiUf + hiRp, "co-bucket members must differ on the fee-sum axis");
            bool dup;
            for (uint256 j = 0; j < distinct; j++) if (seen[j] == id) dup = true;
            if (!dup) seen[distinct++] = id;
        }
        assertEq(distinct, (WINDOWS + 1) * BANDS, "book must reach the 63 active sub-bucket ceiling");
    }

    /// @dev Build the reported book and leave a funded LP holding shares. Returns the snapshot the
    ///      caller MUST revert to — state written after this point does not survive vm.revertToState,
    ///      so measurements travel back as RETURN VALUES, never as storage on this contract.
    function _buildBook() internal returns (uint256 snap) {
        snap = vm.snapshotState();
        _seed();
        _fund(lp, 1_000_000e6);
        vm.prank(lp);
        swapCore.supplyCollateral(mkt, 1_000_000e6, lp, 0);
        _fill();
        _assertOccupancyAndAxisLive();
        if (singleMark) {
            fixedO.setValue(SINGLEMARK_PROJ);
            assertTrue(swapCore.anyBucketCapBinds(mkt), "single-mark book: old half must carry accrued overshoots");
        }
        vm.roll(block.number + 10); // clear the 1-block LP deposit lock
        _fund(lp, 1_000e6);
    }

    /// @dev Uncapped measurement — the gas NUMBER the finding reports.
    function _measure() internal returns (uint256 gWithdraw, uint256 gSupply) {
        uint256 snap = _buildBook();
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

    /// @dev The finding's own mechanism — the LP paths executed through calls funded with EXACTLY
    ///      the EIP-7825 allowance. `false` with EMPTY return data is the out-of-gas failure an LP
    ///      meets on-chain; `false` with non-empty data would be an ordinary revert (a broken
    ///      harness), so the lengths come back too and are asserted by the caller.
    function _measureCapped()
        internal
        returns (bool okSupply, bool okWithdraw, uint256 supplyRetLen, uint256 withdrawRetLen)
    {
        uint256 snap = _buildBook();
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

    /// @notice Geometry pin: the reproduction must track the DEPLOYED constants, not this file's
    ///         literals. If MAX_ACTIVE_WINDOWS or the band ladder moves, the reported configuration
    ///         no longer denotes the occupancy ceiling and this PoC stops reproducing the finding —
    ///         that must fail loudly here rather than silently pass a weaker book.
    function test_reportedConfigurationIsTheOccupancyCeiling() public pure {
        assertEq(uint256(TERM), uint256(BI) * Utils.MAX_ACTIVE_WINDOWS, "30d term / 5d interval must be the E729 floor");
        assertEq(WINDOWS, Utils.MAX_ACTIVE_WINDOWS, "reported window count must be the deployed maximum");
        assertEq(
            BANDS,
            Utils.rateBandIndex(type(int256).max, Types.RateConvention.Cumulative) + 1,
            "reported band count must cover the deployed ladder"
        );
        assertLe(uint256(LEVERAGE), Utils.MAX_LEVERAGE, "reported leverage must be admissible");
        Types.RateConvention cum = Types.RateConvention.Cumulative;
        for (uint256 b = 0; b < BANDS; b++) {
            assertEq(Utils.rateBandIndex(_bandRate(b), cum), b, "band center drifted out of its band");
            assertEq(Utils.rateBandIndex(_bandEdge(b, false), cum), b, "band low edge drifted out of its band");
            assertEq(Utils.rateBandIndex(_bandEdge(b, true), cum), b, "band high edge drifted out of its band");
        }
        // Narrow bands must clear the day-0 fair-bind threshold r > proj * lev/(lev-1) at 3.5x.
        for (uint256 b = 1; b + 1 < BANDS; b++) {
            assertGt(
                _bandEdge(b, false) * 25 / 10,
                SINGLEMARK_PROJ * 35 / 10,
                "narrow band low edge under the 3.5x day-0 fair-bind threshold"
            );
        }
    }

    /// @notice THE PoC. The reported book, the reported mechanism: a withdrawal funded with exactly
    ///         16,777,216 gas. Reported outcome was an out-of-gas revert (funds locked); the
    ///         assertion here is that it completes.
    ///
    ///         Run in BOTH worst-case regimes the reported configuration admits:
    ///           max-dispersion — members straddle the full band width, certificate misses, the
    ///                            corner enumeration named in the finding runs on every narrow bucket
    ///           single-mark    — the same dispersion with a near-flat index and a decoupled tenor
    ///                            rate, so the young half of the book ALSO pays the netted trio on
    ///                            top of the enumeration. This is the binding worst case and prices
    ///                            above max-dispersion; the finding did not reach it.
    function test_reportedWithdrawal_fitsTheEip7825Allowance() public {
        maxSpread = true;
        _assertFitsCap("max-dispersion (as reported)");

        singleMark = true;
        _assertFitsCap("single-mark (binding worst case)");
    }

    function _assertFitsCap(string memory label) internal {
        (bool okS, bool okW, uint256 lenS, uint256 lenW) = _measureCapped();
        console.log(label, okS && okW ? ": fits the EIP-7825 allowance" : ": OVER the EIP-7825 allowance");
        // Empty return data on failure == out of gas. Non-empty means the harness broke (a real
        // revert), which must not be reported as a cap breach.
        if (!okS) assertEq(lenS, 0, "capped supply failed with a revert reason, not out-of-gas");
        if (!okW) assertEq(lenW, 0, "capped withdraw failed with a revert reason, not out-of-gas");
        assertTrue(okS, string.concat(label, ": supply must fit the EIP-7825 allowance"));
        assertTrue(okW, string.concat(label, ": withdraw must fit the EIP-7825 allowance"));
    }

    /// @notice The reported NUMBER, for direct comparison against the finding's 21,029,379.
    ///
    ///         NON-VACUITY is guaranteed STRUCTURALLY by _assertOccupancyAndAxisLive rather than by
    ///         a gas-delta proxy: that helper asserts the book reaches 63 DISTINCT active
    ///         sub-buckets and that every one of them holds two members with DIFFERING fee sums. A
    ///         harness drift that shrank the book or collapsed the valuation axis — the two ways
    ///         this file could quietly stop reproducing the finding — fails there, on the exact
    ///         property, instead of being inferred from a cost comparison.
    ///
    ///         (No netting-vs-enumeration baseline is asserted here: at the reported 3.5x leverage
    ///         even a calm book cap-binds and misses the certificate — measured 14.68M calm vs
    ///         14.73M dispersed — so a same-config netting control does not exist. That comparison
    ///         is made at 2x in MaxOccupancyGasBudget, where it is meaningful.)
    function test_reportedConfiguration_gasNumbers() public {
        maxSpread = true;
        (uint256 gDisp, uint256 gDispS) = _measure();

        singleMark = true;
        (uint256 gSingle, uint256 gSingleS) = _measure();
        maxSpread = false;
        singleMark = false;

        console.log("== AUDIT PoC: 30d term / 5d interval / 3.5x / 63 active sub-buckets ==");
        console.log("  reported breach was 21,029,379 gas against a cap of", HARD_CAP);
        console.log("  max-dispersion (as reported)  withdraw / supply gas:", gDisp, gDispS);
        console.log("  single-mark (binding worst)   withdraw / supply gas:", gSingle, gSingleS);
        uint256 worst = gSingle > gDisp ? gSingle : gDisp;
        if (worst > HARD_CAP) console.log("  >>> OVER the EIP-7825 cap by:", worst - HARD_CAP);
        else console.log("  headroom under the EIP-7825 cap:", HARD_CAP - worst);

        // The single-mark book must remain the dearer of the two: its young half pays the netted
        // trio on top of the enumeration. If it stopped doing so, the cap assertions below would be
        // gating a regime that is no longer the worst case this configuration admits.
        assertGt(gSingle, gDisp, "single-mark must price above max-dispersion (young half pays the netted trio)");
        assertLt(gDisp, HARD_CAP, "max-dispersion withdraw must stay under the EIP-7825 cap");
        assertLt(gDispS, HARD_CAP, "max-dispersion supply must stay under the EIP-7825 cap");
        assertLt(gSingle, HARD_CAP, "single-mark withdraw must stay under the EIP-7825 cap");
        assertLt(gSingleS, HARD_CAP, "single-mark supply must stay under the EIP-7825 cap");
    }
}
