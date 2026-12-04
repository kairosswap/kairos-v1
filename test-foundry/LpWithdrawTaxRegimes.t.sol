// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @title LpWithdrawTaxRegimes
/// @notice Pins the LP-facing "bounds-conservatism tax" — the fair→burn share-price gap an LP eats on
///         withdrawal — across the regimes that govern it, through the REAL supplyCollateral/buySwap
///         path (not bucket-level bps-of-notional, which understates the LP-facing cost by the
///         notional/capital amplification; see BucketBandTax.t.sol for that separate quantity).
///
///         Findings pinned here (all at 100% concentration — one heterogeneous sub-bucket IS the pool —
///         then diluted linearly; see test_dilution_linear). Numbers reflect the danger-gated netting +
///         narrow geometric rate bands (9-band ladder): a CALM heterogeneous bucket now nets to its
///         single mark and pays NO tax; the tax survives only where a per-swap cap binds (so the gate
///         must fall back to the bracket).
///
///           • HOMOGENEOUS bucket             -> 0 gap at every leverage/stress (aggregate clamp == exact)
///           • CALM HETEROGENEOUS (no cap)    -> 0 gap. The gate nets (mint == burn), eliminating the
///                                             corner-bracketing residual. This same 1x/4x flat-floating
///                                             bucket cost ~73/~164 bps under bracket-everywhere; netting
///                                             removes it — the headline win (test_calmHeterogeneous...).
///           • CAP-BINDING heterogeneous      -> a real bracket gap (~90 bps here): a bound cap forces the
///                                             gate off netting onto the protective bracket. Smaller than
///                                             the legacy ~500+ bps because the narrow bands cap the
///                                             in-bucket rate spread.
///           • Scales LINEARLY with the bucket's fraction of pool NAV (90 -> 45 -> 22 in the cap regime).
///           • liquidationIncentive does NOT change the gap (the burn floor is full-backing-based).
///
///         So the LP-facing tax = (per-bucket bracket ceiling) × (that bucket's share of pool NAV), is 0
///         for homogeneous / calm-netted / held-to-settlement, nonzero only when a cap binds, and is
///         shrunk further by tighter bands / bucketInterval (magnitude) and diversification (fraction).
///         Snapshot bps below are regression anchors with wide tolerances — they pin RELATIONSHIPS and
///         orders of magnitude, not exact wei.
///         forge test --match-contract LpWithdrawTaxRegimes -vv
contract LpWithdrawTaxRegimesTest is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;

    uint32 internal constant TERM = 90 days;
    uint32 internal constant NB = 25;
    // E729: BI * MAX_ACTIVE_WINDOWS(6) >= term. NB=25 >= term/BI + 1 (E705).
    uint32 internal constant BI = (uint32(TERM) + 5) / 6;

    // ── band-edge rate anchors (9-band geometric ladder; see Utils.rateBandIndex) ────────────────
    // The band-edge heterogeneous bucket lives entirely in narrow band 3 = (3.46%, 5.26%], with the
    // flat floating (FLOAT) set BELOW the binding member so a per-swap cap still binds at ~6x. On the
    // OLD ladder this bucket sat in band (4,6] with floating 5%; band 3 is the new co-location home
    // (band 4 = (5.26,8] cannot straddle a sub-5% floating, so the wide opposite-signed pair can't be
    // staged there — see the file header).
    int256 internal constant R_HI = 0.0516e18;    // binding / homogeneous member; binds vs FLOAT at 5.16/(5.16-4.3) = 6x
    int256 internal constant R_WIDE = 0.035e18;   // wide member, BELOW FLOAT (opposite-signed); ~1.66pp band-3 spread
    int256 internal constant R_TIGHT = 0.049e18;  // tight member, above FLOAT (same-signed as R_HI); ~0.26pp spread
    int256 internal constant R_REAL = 0.051e18;   // realistic ~0.06pp organic cluster just under R_HI
    int256 internal constant FLOAT = 0.043e18;    // flat floating spot rate; below R_HI so R_HI's buyer cap binds at 6x

    // ── helpers ─────────────────────────────────────────────────────────

    function _freshOracles(bool compoundedFixed) internal {
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        rpO.setValue(0);
        if (compoundedFixed) baseO.setCompoundedQuote(true); // Cumulative fixed slot requires it (E613)
        refO.setValue(0.05e18);
        baseO.setValue(0.05e18);
        floatBaseO.setValue(0.05e18);
    }

    /// @dev The withdrawal cost an LP eats: (fair − burn) in bps of the fair share price.
    function _exitBps(bytes32 mkt) internal view returns (uint256) {
        uint256 fair = swapCore.getPoolSharePrice(mkt);
        uint256 burn = swapCore.getPoolBurnPrice(mkt);
        if (fair == 0 || burn >= fair) return 0;
        return ((fair - burn) * 10000) / fair;
    }

    /// @dev Cumulative BUY_FIXED market; two swaps in ONE sub-bucket at R_HI (5.16%) and
    ///      (homogeneous ? R_HI : R_TIGHT) base — both in band 3 = (3.46%, 5.26%], same interval.
    ///      Floating stays FLAT (monotone index, never below entry: no negative floating => no gain-side
    ///      cap can bind at low leverage). `extraLp` adds idle LP capital to dilute the bucket's share.
    function _stageFlat(uint64 lev, bool homogeneous, uint256 extraLp) internal returns (bytes32 mkt) {
        return _stageFlatAt(lev, homogeneous ? R_HI : R_TIGHT, extraLp);
    }

    /// @dev Core of _stageFlat with the second swap's base rate explicit; both rates must co-locate in
    ///      one band (util slope 0 => swapRate == baseRate). rB2 = R_WIDE stages the full band-3 edge
    ///      spread (~1.66pp) — the true Cumulative twin of the band-edge Spot buckets.
    function _stageFlatAt(uint64 lev, int256 rB2, uint256 extraLp) internal returns (bytes32 mkt) {
        _freshOracles(true);
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            lev, TERM, 0 /*zero util slope => swapRate==baseRate*/, 0.9e18, 0,
            true, DEFAULT_EARLY_EXIT_FEE, 0, NB, BI, address(rpO), address(rpO), false, 1,
            Types.RateConvention.Cumulative, 0, false, address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, mkt, 500_000e6);
        _supplyCollateral(lp2, mkt, 500_000e6);
        if (extraLp > 0) _supplyCollateral(lp3, mkt, extraLp);
        refO.setValue(FLOAT); // flat floating twin of the Spot helpers (was 5%); keeps R_WIDE below floating
        baseO.setValue(R_HI); floatBaseO.setValue(R_HI); swapCore.updateMarketRateIndex(mkt);
        _buySwap(buyer1, mkt, 1_000_000e6);
        baseO.setValue(rB2); floatBaseO.setValue(rB2);
        _buySwap(buyer2, mkt, 1_000_000e6);
        refO.setValue(FLOAT);
        _advanceTime(TERM - 1 days);
        swapCore.updateMarketRateIndex(mkt);
    }

    /// @dev SpotRate BUY_FIXED; heterogeneous 6%/5.5% (both band 4 = (5.26,8], co-located); floating
    ///      driven sharply NEGATIVE so the LP gain exceeds buyer collateral and the buyer-side caps BIND
    ///      (the cap-after-netting regime).
    function _stageDeepGainCap(uint64 lev, uint256 extraLp) internal returns (bytes32 mkt) {
        _freshOracles(false); // Spot conventions forbid the compounded quote (E613)
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            lev, TERM, 0, 0.9e18, 0, true, DEFAULT_EARLY_EXIT_FEE, 0, NB, BI,
            address(rpO), address(rpO), false, 1, Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, mkt, 300_000e6);
        if (extraLp > 0) _supplyCollateral(lp3, mkt, extraLp); // idle capital dilutes the bucket's pool share
        baseO.setValue(0.06e18); floatBaseO.setValue(0.06e18); swapCore.updateMarketRateIndex(mkt);
        _buySwap(buyer1, mkt, 1_000_000e6);
        baseO.setValue(0.055e18); floatBaseO.setValue(0.055e18); // same band 4 (5.26,8] as swap 1 (6%) -> co-locate
        _buySwap(buyer2, mkt, 1_000_000e6);
        refO.setValue(-2.0e18); // negative realized floating -> gain past buyer collateral -> cap binds
        _advanceTime(TERM - 1 days);
        swapCore.updateMarketRateIndex(mkt);
    }

    /// @dev SPOT twin of _stageFlat (SpotRate or SpotCompoundRate). Same calm heterogeneous setup — two
    ///      swaps co-located in one band 3 sub-bucket (R_HI and, if !homogeneous, R_TIGHT base), flat floating
    ///      for the whole term so no per-swap cap binds. The ONLY difference from _stageFlat is the
    ///      convention: Spot markets are gated OUT of the danger-gate netting (harmonic-mean index
    ///      aggregation is exact only for the Cumulative ratio leg), so a calm heterogeneous Spot bucket
    ///      takes the conservative composition bracket instead of netting to a point. This isolates the
    ///      Spot-vs-Cumulative tax asymmetry: identical calm bucket, Cumulative nets to 0, Spot brackets.
    ///      `rB2` is the second swap's base rate; both must land in band 3 = (3.46%, 5.26%] (~1.8pp
    ///      wide, see Utils.rateBandIndex) to co-locate. Pass R_HI for homogeneous, or a lower in-band
    ///      rate to set the intra-bucket spread (R_WIDE ≈ the full band-3 edge).
    function _stageFlatSpot(uint64 lev, int256 rB2, Types.RateConvention conv) internal returns (bytes32 mkt) {
        return _stageSpotUtil(lev, 1_000_000e6, rB2, conv);
    }

    /// @dev Fresh Spot-convention market (E613: no compounded quote) + the standard 1M LP base
    ///      (lp1/lp2 500k each) + a t0 reference snapshot at 5%. Shared by every Spot stage helper so
    ///      the staged market shape cannot drift between them.
    function _createSpotMarket(uint64 lev, Types.RateConvention conv) internal returns (bytes32 mkt) {
        _freshOracles(false);
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            lev, TERM, 0 /*zero util slope => swapRate==baseRate*/, 0.9e18, 0,
            true, DEFAULT_EARLY_EXIT_FEE, 0, NB, BI, address(rpO), address(rpO), false, 1,
            conv, 0, false, address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, mkt, 500_000e6);
        _supplyCollateral(lp2, mkt, 500_000e6);
        refO.setValue(FLOAT);
        swapCore.updateMarketRateIndex(mkt);
    }

    /// @dev Band-edge Spot bucket with PARAMETERIZED per-swap notional, so utilization can be driven up
    ///      to find the worst-case tax. Returns the market; caller reads getPoolMetrics for utilization.
    function _stageSpotUtil(uint64 lev, uint256 notionalPerSwap, int256 rB2, Types.RateConvention conv)
        internal
        returns (bytes32 mkt)
    {
        mkt = _createSpotMarket(lev, conv);
        baseO.setValue(R_HI); floatBaseO.setValue(R_HI); swapCore.updateMarketRateIndex(mkt);
        _buySwap(buyer1, mkt, notionalPerSwap);
        baseO.setValue(rB2); floatBaseO.setValue(rB2);
        _buySwap(buyer2, mkt, notionalPerSwap);
        refO.setValue(FLOAT); // flat positive spot rate (below R_HI) -> R_HI's buyer cap binds only past ~6x
        _advanceTime(TERM - 1 days);
        swapCore.updateMarketRateIndex(mkt);
    }

    function _util(bytes32 mkt) internal view returns (uint256 pct) {
        (, uint256 total, uint256 locked) = swapCore.getPoolMetrics(mkt);
        return total == 0 ? 0 : locked * 100 / total;
    }

    /// @dev Band-edge heterogeneous Spot pairs in up to two DIFFERENT time windows, measured at ONE common
    ///      final timestamp regardless of which windows are populated — so bucket A alone, bucket B alone,
    ///      and A+B are all valued under IDENTICAL remaining-time conditions. This is the clean
    ///      additivity harness: it isolates the across-sub-bucket composition without the
    ///      different-remaining-time confound of a naive one-vs-two comparison. Same LP capital in all
    ///      cases (swaps lock capital, they do not add NAV), so bps add iff the brackets add.
    function _stageSpotWindows(uint64 lev, Types.RateConvention conv, bool w1, bool w2)
        internal
        returns (bytes32 mkt)
    {
        mkt = _createSpotMarket(lev, conv);
        // Window 1 (t0): band-edge pair (R_HI and R_WIDE, both band 3).
        if (w1) {
            baseO.setValue(R_HI); floatBaseO.setValue(R_HI); swapCore.updateMarketRateIndex(mkt);
            _buySwap(buyer1, mkt, 1_000_000e6);
            baseO.setValue(R_WIDE); floatBaseO.setValue(R_WIDE);
            _buySwap(buyer2, mkt, 1_000_000e6);
        }
        _advanceTime(uint256(BI) + 1 days); // cross into the next bucket window
        refO.setValue(FLOAT); swapCore.updateMarketRateIndex(mkt);
        // Window 2 (t0 + ~10d): identical band-edge pair, DIFFERENT time window ⇒ different sub-bucket.
        if (w2) {
            baseO.setValue(R_HI); floatBaseO.setValue(R_HI); swapCore.updateMarketRateIndex(mkt);
            _buySwap(buyer3, mkt, 1_000_000e6);
            baseO.setValue(R_WIDE); floatBaseO.setValue(R_WIDE);
            _buySwap(buyer1, mkt, 1_000_000e6);
        }
        refO.setValue(FLOAT);
        _advanceTime(TERM - uint256(BI) - 10 days); // common final time; both windows still active (no E415)
        swapCore.updateMarketRateIndex(mkt);
    }

    /// @dev Splits a FIXED total notional across `numWindows` distinct time-window sub-buckets, each a
    ///      heterogeneous pair (R_HI and rB2, both band 3) at per-swap notional = total/(2·numWindows). LP
    ///      capital and total locked notional (⇒ utilization) are IDENTICAL across all numWindows values —
    ///      only the CELL COUNT changes. Flat positive floating, no cap binds. This isolates the question
    ///      "does more occupied sub-buckets multiply the tax?" from the confound of adding exposure.
    function _stageSpotSplit(uint256 totalNotional, uint256 numWindows, int256 rB2, Types.RateConvention conv)
        internal
        returns (bytes32 mkt)
    {
        mkt = _createSpotMarket(4e18, conv);
        uint256 perSwap = totalNotional / (numWindows * 2); // 2 swaps (the hetero pair) per window
        for (uint256 w = 0; w < numWindows; w++) {
            baseO.setValue(R_HI); floatBaseO.setValue(R_HI); swapCore.updateMarketRateIndex(mkt);
            _buySwap(buyer1, mkt, perSwap);
            baseO.setValue(rB2); floatBaseO.setValue(rB2);
            _buySwap(buyer2, mkt, perSwap);
            if (w + 1 < numWindows) {
                _advanceTime(uint256(BI) + 1 days); // cross into the next bucket window
                refO.setValue(FLOAT); swapCore.updateMarketRateIndex(mkt);
            }
        }
        refO.setValue(FLOAT);
        _advanceTime(5 days); // common final time; the FIRST window (numWindows≤5 ⇒ <50d in) is still active
        swapCore.updateMarketRateIndex(mkt);
    }

    /// @dev THREE Cumulative swaps co-located in ONE band (band 4 = (5.26,8] for the 6-8% rates used
    ///      below), rates `r0<r1<r2` within the band (genuine
    ///      MULTI-member within-band heterogeneity — not the single-member exact-collapse of CAND-003).
    ///      `capBind=false`: calm flat positive floating, no per-swap cap binds. `capBind=true`: floating
    ///      index grown above the low legs so they lose past their backing at high leverage (the straddle).
    ///      Returns the market AND asserts the three legs actually co-locate in one sub-bucket.
    function _stage3InBand(uint64 lev, int256 r0, int256 r1, int256 r2, bool capBind) internal returns (bytes32 mkt) {
        _freshOracles(true);
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            lev, TERM, 0, 0.9e18, 0, true, DEFAULT_EARLY_EXIT_FEE, 0, NB, BI,
            address(rpO), address(rpO), false, 1, Types.RateConvention.Cumulative, 0, false, address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, mkt, 500_000e6);
        _supplyCollateral(lp2, mkt, 500_000e6);
        int256[3] memory rates = [r0, r1, r2];
        address[3] memory buyers = [buyer1, buyer2, buyer3];
        for (uint256 i = 0; i < 3; i++) {
            baseO.setValue(rates[i]); floatBaseO.setValue(rates[i]); swapCore.updateMarketRateIndex(mkt);
            _buySwap(buyers[i], mkt, 1_000_000e6);
        }
        refO.setValue(capBind ? int256(0.5e18) : int256(0.05e18)); // grown-high floating binds low-leg caps
        _advanceTime(TERM - 1 days);
        swapCore.updateMarketRateIndex(mkt);
    }

    /// The CAND-003 0-bps result is NOT purely a single-member artifact: THREE co-located Cumulative swaps
    /// spanning ~1.8pp within one band (band 4) still pay ~0 tax when CALM, because the danger gate NETS the
    /// multi-member bucket to its single mark (mint == burn). Only when a per-swap cap binds does the gate
    /// fall back to the bracket and a bounded tax appears — and even then the mint/burn prices reflect the
    /// TRUE capped value (bracket = tax, not the CAND-003 concealment). Pins both: netted-0 when calm,
    /// bounded bracket when capped.
    function test_threeCoLocated_inBand_calmNetsCappedBrackets() public {
        // Control: 3 HOMOGENEOUS swaps (all 7%) — isolates deep-ITM cap-binding from heterogeneity.
        uint256 gHomog = _exitBps(_stage3InBand(4e18, 0.07e18, 0.07e18, 0.07e18, false));
        // Heterogeneous, widening spread within ONE band (band 4), at 4x.
        uint256 gTight = _exitBps(_stage3InBand(4e18, 0.069e18, 0.07e18, 0.071e18, false)); // 0.2pp
        uint256 gWide = _exitBps(_stage3InBand(4e18, 0.061e18, 0.07e18, 0.079e18, false)); // ~1.8pp
        console.log("3-in-band Cumulative exit bps  homog / tight(0.2pp) / wide(1.8pp):", gHomog, gTight, gWide);

        // Leverage sweep on the wide case: 1x (thick backing, no cap) vs 4x/12x (thin, cap binds).
        uint256 w1 = _exitBps(_stage3InBand(1e18, 0.061e18, 0.07e18, 0.079e18, false));
        uint256 w4 = _exitBps(_stage3InBand(4e18, 0.061e18, 0.07e18, 0.079e18, false));
        uint256 w12 = _exitBps(_stage3InBand(12e18, 0.061e18, 0.07e18, 0.079e18, false));
        console.log("  wide-case exit bps by leverage 1x/4x/12x:", w1, w4, w12);

        // Confirm the wide case is TAX (burn < fair, two-sided), and mint reflects true value (not theft).
        bytes32 wideMkt = _stage3InBand(4e18, 0.061e18, 0.07e18, 0.079e18, false);
        uint256 mintP = swapCore.getPoolSharePrice(wideMkt);
        uint256 burnP = swapCore.getPoolBurnPrice(wideMkt);
        console.log("  wide-case mint / burn (WAD):", mintP, burnP);
        assertGt(mintP, burnP, "wide co-located bucket: mint > burn (a real two-sided bracket = TAX, not theft)");
    }

    /// @dev Same 3-in-band Cumulative bucket, but the realized floating level is EXPLICIT so we can sweep
    ///      how far floating has moved from the swaps' ~7% entry fixed rate. Lower floatPct ⇒ larger
    ///      divergence ⇒ deeper buyer-side loss ⇒ eventually a cap binds.
    function _stage3InBandAtFloat(uint64 lev, int256 floatRate) internal returns (bytes32 mkt) {
        _freshOracles(true);
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            lev, TERM, 0, 0.9e18, 0, true, DEFAULT_EARLY_EXIT_FEE, 0, NB, BI,
            address(rpO), address(rpO), false, 1, Types.RateConvention.Cumulative, 0, false, address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, mkt, 500_000e6);
        _supplyCollateral(lp2, mkt, 500_000e6);
        int256[3] memory rates = [int256(0.061e18), 0.07e18, 0.079e18];
        address[3] memory buyers = [buyer1, buyer2, buyer3];
        for (uint256 i = 0; i < 3; i++) {
            baseO.setValue(rates[i]); floatBaseO.setValue(rates[i]); swapCore.updateMarketRateIndex(mkt);
            _buySwap(buyers[i], mkt, 1_000_000e6);
        }
        refO.setValue(floatRate);
        _advanceTime(TERM - 1 days);
        swapCore.updateMarketRateIndex(mkt);
    }

    /// The tax vs how far realized floating has drifted from the ~7% entry fixed rate (4x, 1.8pp spread).
    /// Near the entry rate NO cap binds ⇒ the gate nets ⇒ 0 tax however heterogeneous. As floating drifts,
    /// the buyer-side loss deepens until a cap binds and the gate brackets ⇒ tax appears and grows (bounded
    /// by band width). Confirms: significant floating divergence from entry is what triggers cap-binding.
    function test_coLocatedTax_vsFloatingDivergence() public {
        int256[7] memory floats = [int256(0.07e18), 0.06e18, 0.05e18, 0.04e18, 0.03e18, 0.02e18, 0.01e18];
        for (uint256 i = 0; i < floats.length; i++) {
            uint256 g = _exitBps(_stage3InBandAtFloat(4e18, floats[i]));
            console.log("floating level (1e16=1pp), exit bps:", uint256(floats[i]) / 1e16, g);
        }
    }

    /// Fine leverage sweep of the wide (1.8pp) co-located Cumulative bucket's tax. Answers "does keeping
    /// leverage below 4x reduce the tax?" — the relationship is a HUMP, not monotone: 0 while backing is
    /// thick enough that no cap binds (the gate nets), rising as leverage thins backing past the
    /// cap-binding threshold, peaking, then falling as very thin collateral clamps the bracket. So the tax
    /// is minimized at the EXTREMES (low leverage where no cap binds → 0) and worst in the MIDDLE.
    function test_coLocatedTax_vsLeverage() public {
        uint64[8] memory levs = [uint64(1e18), 2e18, 3e18, 4e18, 5e18, 6e18, 8e18, 12e18];
        for (uint256 i = 0; i < levs.length; i++) {
            uint256 g = _exitBps(_stage3InBand(levs[i], 0.061e18, 0.07e18, 0.079e18, false));
            console.log("wide 1.8pp co-located: lev(WAD), exit bps:", levs[i], g);
        }
    }

    /// @dev `numWindows` cap-binding heterogeneous Cumulative sub-buckets, one per time window, each a
    ///      (6.1%,7.9%) band-edge pair at `perSwap` notional, floating driven to `floatRate` so buyer caps
    ///      bind. All windows valued at ONE common final timestamp (same remaining life — the clean
    ///      additivity harness, mirroring _stageSpotWindows). Total exposure = numWindows·2·perSwap.
    function _stageCumWindows(uint256 numWindows, uint256 perSwap, int256 floatRate) internal returns (bytes32 mkt) {
        _freshOracles(true);
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            4e18, TERM, 0, 0.9e18, 0, true, DEFAULT_EARLY_EXIT_FEE, 0, NB, BI,
            address(rpO), address(rpO), false, 1, Types.RateConvention.Cumulative, 0, false, address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, mkt, 500_000e6);
        _supplyCollateral(lp2, mkt, 500_000e6);
        refO.setValue(0.05e18); swapCore.updateMarketRateIndex(mkt);
        for (uint256 w = 0; w < numWindows; w++) {
            baseO.setValue(0.061e18); floatBaseO.setValue(0.061e18); swapCore.updateMarketRateIndex(mkt);
            _buySwap(buyer1, mkt, perSwap);
            baseO.setValue(0.079e18); floatBaseO.setValue(0.079e18); swapCore.updateMarketRateIndex(mkt);
            _buySwap(buyer2, mkt, perSwap);
            if (w + 1 < numWindows) { _advanceTime(uint256(BI) + 1 days); refO.setValue(0.05e18); swapCore.updateMarketRateIndex(mkt); }
        }
        refO.setValue(floatRate); // diverge from ~7% entry -> buyer caps bind on each bucket
        // Common final time: earliest window entered at t0, latest at t0+(numWindows-1)(BI+1d); keep all active.
        _advanceTime(uint256(TERM) - (numWindows - 1) * (uint256(BI) + 1 days) - 5 days);
        swapCore.updateMarketRateIndex(mkt);
    }

    /// Is the 147-bps cap-binding tax PER cap-binding sub-bucket (additive) or a pool-wide total? Both, in
    /// the precise sense: poolBounds SUMS each occupied cap-binding bucket's bracket, but each bracket is
    /// proportional to THAT bucket's notional. So splitting a FIXED exposure across 2 buckets is ~flat (each
    /// half the bracket, summing to the same total); adding a SECOND bucket's worth of FRESH notional
    /// ~doubles it. The 147 is the tax for ONE cap-binding bucket that IS the whole pool — additive in
    /// EXPOSURE (utilization), not a free multiplier on cell count.
    function test_cumCapBinding_additiveInExposure_notCellCount() public {
        uint256 one = _exitBps(_stageCumWindows(1, 1_000_000e6, 0.03e18)); // 1 bucket, 2M total
        uint256 twoSplit = _exitBps(_stageCumWindows(2, 500_000e6, 0.03e18)); // 2 buckets, 2M total (split)
        uint256 twoFresh = _exitBps(_stageCumWindows(2, 1_000_000e6, 0.03e18)); // 2 buckets, 4M total (fresh)
        console.log("cum cap-binding exit bps  1-bkt(2M) / 2-bkt-split(2M) / 2-bkt-fresh(4M):", one, twoSplit, twoFresh);
        // Fixed exposure split across 2 buckets ~ same as 1 (cell count is not a multiplier).
        assertApproxEqAbs(twoSplit, one, one / 3, "splitting fixed exposure across buckets ~ flat");
        // A second bucket's worth of FRESH notional ~ doubles it (additive in exposure).
        assertGt(twoFresh, (one * 3) / 2, "fresh per-bucket exposure IS additive (~2x)");
    }

    /// RECONCILIATION (Part 8.6): does shipped SpotRate netting reach Cumulative-parity ZERO on a CALM
    /// band-edge bucket? IDENTICAL structure (4.1%/6% band-edge pair, flat positive floating, same LP
    /// capital), convention the ONLY difference, swept across leverage. At low leverage no per-swap cap
    /// binds — Cumulative nets to 0 there. If SpotRate stays > 0 at the same (calm) point, the shipped
    /// SpotRate netting has an eligibility/coverage gap; if it also hits 0, it reached parity and any
    /// nonzero at high leverage is just the shared cap-binding bracket.
    function test_spotRateNetting_vsCumulative_bandEdgeParity() public {
        uint64[4] memory levs = [uint64(1e18), 2e18, 4e18, 8e18];
        for (uint256 i = 0; i < levs.length; i++) {
            uint256 cum = _exitBps(_stageFlatAt(levs[i], R_WIDE, 0));
            uint256 spot = _exitBps(_stageFlatSpot(levs[i], R_WIDE, Types.RateConvention.SpotRate));
            console.log("band-edge calm lev(WAD):", levs[i]);
            console.log("   Cumulative bps / SpotRate bps:", cum, spot);
        }
    }

    /// SpotCompoundRate now NETS via the log moment (weightedLnIndex — its ln payment is linear in
    /// ln(idx), so the geometric mean is exact), reaching full SpotRate parity on the same
    /// band-edge utilization sweep: both collapse to the bounded cap-binding tax, and the rows
    /// must MATCH. Answers "is SpotCompound ~ SpotRate?" — yes, since the log moment shipped.
    function test_spotCompound_vs_spotRate_worstCase_vsUtilization() public {
        uint256[5] memory notionals = [uint256(1_000_000e6), 10_000_000e6, 50_000_000e6, 100_000_000e6, 150_000_000e6];
        for (uint256 i = 0; i < notionals.length; i++) {
            bytes32 srMkt = _stageSpotUtil(4e18, notionals[i], R_WIDE, Types.RateConvention.SpotRate);
            uint256 sr = _exitBps(srMkt);
            uint256 srUtil = _util(srMkt);
            bytes32 scMkt = _stageSpotUtil(4e18, notionals[i], R_WIDE, Types.RateConvention.SpotCompoundRate);
            uint256 sc = _exitBps(scMkt);
            console.log("band-edge util%:", srUtil);
            console.log("   SpotRate bps / SpotCompound bps:", sr, sc);
            assertEq(sc, sr, "SpotCompound must match SpotRate at every utilization (netting parity)");
        }
    }

    /// @dev Cumulative BUY_FIXED, homogeneous, REVERSING pool-side liquidation (accrued loss past the
    ///      pool trigger, projected forward rate low so fair expects recovery). liqInc-parameterized.
    function _stageReversing(uint256 liqInc) internal returns (bytes32 mkt) {
        _freshOracles(true);
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            1e18, TERM, 0, 0.9e18, 0, true, DEFAULT_EARLY_EXIT_FEE, liqInc, NB, BI,
            address(rpO), address(rpO), false, 1, Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, mkt, 500_000e6);
        _supplyCollateral(lp2, mkt, 500_000e6);
        _buySwap(buyer1, mkt, 2_000_000e6);
        _advanceTime(30 days);
        refO.setValue(0.21e18);
        baseO.setValue(0.001e18);
        floatBaseO.setValue(0.001e18);
        swapCore.updateMarketRateIndex(mkt);
    }

    // ── regime pins ─────────────────────────────────────────────────────

    /// A HOMOGENEOUS bucket collapses to the exact netted mark: zero withdrawal gap at every leverage.
    function test_homogeneous_zeroGap() public {
        assertEq(_exitBps(_stageFlat(1e18, true, 0)), 0, "1x homogeneous must have 0 gap");
        assertEq(_exitBps(_stageFlat(4e18, true, 0)), 0, "4x homogeneous must have 0 gap");
        assertEq(_exitBps(_stageFlat(12e18, true, 0)), 0, "12x homogeneous must have 0 gap");
    }

    /// A calm HETEROGENEOUS bucket now NETS to ZERO gap. With flat positive floating no per-swap cap can
    /// bind, so the danger gate prices the bucket at its single netted mark (mint == burn) instead of the
    /// conservative composition bracket — eliminating the honest-LP conservatism tax that the
    /// bracket-everywhere valuation used to charge here (this same 1x/4x flat-floating heterogeneous
    /// bucket was ~73/~164 bps before the danger-gated netting). This is the headline win of the netting
    /// path: a calm heterogeneous withdraw costs the same as a homogeneous one.
    function test_calmHeterogeneous_netsToZeroGap() public {
        uint256 g1 = _exitBps(_stageFlat(1e18, false, 0));
        uint256 g2 = _exitBps(_stageFlat(2e18, false, 0));
        uint256 g4 = _exitBps(_stageFlat(4e18, false, 0));
        console.log("calm hetero flat-floating exit bps 1x/2x/4x:", g1, g2, g4);
        assertEq(g1, 0, "1x calm hetero nets to 0 gap");
        assertEq(g2, 0, "2x calm hetero nets to 0 gap");
        assertEq(g4, 0, "4x calm hetero nets to 0 gap");
    }

    /// A binding cap OPENS a real gap where calm netting has none: the deep-gain Spot bucket cannot net
    /// (a per-swap cap binds -> the gate routes to the protective composition bracket), so the withdrawal
    /// carries a bracket gap while the calm baseline is 0. The gap is small (~10 bps): the narrow bands
    /// cap the within-bucket rate spread and the clamp envelope holds the bracket near the capped sum.
    function test_bindingCap_opensGap() public {
        uint256 baseline = _exitBps(_stageFlat(4e18, false, 0)); // calm hetero -> 0 (nets)
        uint256 capped = _exitBps(_stageDeepGainCap(4e18, 0));   // cap binds -> brackets -> ~10 bps
        console.log("calm-baseline vs cap-binding exit bps:", baseline, capped);
        assertEq(baseline, 0, "calm heterogeneous nets to 0");
        assertGt(capped, 0, "cap-binding opens a real bracket gap");
        assertGt(capped, baseline, "cap gap exceeds the (zero) calm baseline");
    }

    /// @dev Same-instant deposit -> full-withdraw round trip on an ACTIVE book: shares mint at the
    ///      accrued-upper price (undeducted for vesting) and burn at the conservative lower
    ///      (vest-capped), so the trip pays the spread. Timestamp unchanged between the legs (roll
    ///      clears only the 1-block deposit lock): zero accrual, so any profit would be a pure
    ///      mint-vs-burn pricing inversion.
    function _assertRoundTripNoProfit(bytes32 mkt) internal {
        (, , uint256 locked) = swapCore.getPoolMetrics(mkt);
        assertGt(locked, 0, "staged book must be active (pin not vacuous)");
        uint256 inAmt = 200_000e6;
        _supplyCollateral(lp3, mkt, inAmt);
        vm.roll(block.number + 1);
        vm.prank(lp3);
        uint256 out = swapCore.withdrawCollateral(mkt, type(uint256).max, lp3, lp3, 0, 0);
        assertGt(out, 0, "withdraw must succeed");
        assertLe(out, inAmt, "same-instant deposit->withdraw round trip must not profit");
    }

    /// MINT-PATH pin for all three conventions (mint >= burn was previously exercised only on
    /// Cumulative books): the round trip can never profit on a calm active band-edge bucket under
    /// any convention, NOR in the cap-binding bracketed regime — the two routing regimes a
    /// netted-vs-bracket mint/burn asymmetry could monetize. Each market is round-tripped
    /// immediately after staging (staging the next advances time past the previous book's life).
    function test_depositWithdrawRoundTrip_neverProfits_allConventions() public {
        _assertRoundTripNoProfit(_stageFlatAt(1e18, R_TIGHT, 0));
        _assertRoundTripNoProfit(_stageFlatSpot(1e18, R_TIGHT, Types.RateConvention.SpotRate));
        _assertRoundTripNoProfit(_stageFlatSpot(1e18, R_TIGHT, Types.RateConvention.SpotCompoundRate));
        _assertRoundTripNoProfit(_stageDeepGainCap(4e18, 0)); // cap binds -> bracket routing
    }

    /// The surviving (cap-binding, bracketed) gap scales LINEARLY with the heterogeneous bucket's fraction
    /// of total pool NAV — diluting the pool with idle capital shrinks it proportionally. (The calm-netted
    /// gap is 0 at any concentration, so linearity is pinned on the bracketed regime that still has a gap.)
    function test_dilution_linear() public {
        uint256 full = _exitBps(_stageDeepGainCap(4e18, 0));               // 100% concentration
        uint256 half = _exitBps(_stageDeepGainCap(4e18, 300_000e6));       // pool doubled -> ~50%
        uint256 quarter = _exitBps(_stageDeepGainCap(4e18, 900_000e6));    // pool 4x -> ~25%
        console.log("dilution exit bps 100/50/25 pct:", full, half, quarter);
        assertGt(full, 0, "full concentration has a real gap");
        assertApproxEqAbs(half, full / 2, full / 6, "50% pool ~ half the gap");
        assertApproxEqAbs(quarter, full / 4, full / 6, "25% pool ~ quarter the gap");
    }

    /// SPOT netting pin (the headline win of the index moments). A calm heterogeneous SpotRate
    /// bucket nets via the arithmetic moment, and a SpotCompound one via the log moment's
    /// geometric mean — both pay 0 round-trip tax at ANY in-band spread, matching Cumulative.
    /// This pins full three-convention parity at tight AND band-edge spread (the old asymmetry —
    /// SpotCompound bracket-taxed at 46bp here — closed when weightedLnIndex shipped).
    function test_calmHeterogeneous_spot_taxEliminatedForSpotRate() public {
        // Homogeneous Spot: exact mark, no gap (both conventions).
        assertEq(_exitBps(_stageFlatSpot(4e18, R_HI, Types.RateConvention.SpotRate)), 0, "homog SpotRate -> 0 gap");
        assertEq(
            _exitBps(_stageFlatSpot(4e18, R_HI, Types.RateConvention.SpotCompoundRate)), 0, "homog SpotCompound -> 0 gap"
        );

        uint256 srTight = _exitBps(_stageFlatSpot(4e18, R_TIGHT, Types.RateConvention.SpotRate));
        uint256 srWide = _exitBps(_stageFlatSpot(4e18, R_WIDE, Types.RateConvention.SpotRate));
        uint256 scWide = _exitBps(_stageFlatSpot(4e18, R_WIDE, Types.RateConvention.SpotCompoundRate));
        // The TRUE Cumulative twin — the SAME band-edge spread — nets to 0. (Cumulative netting is
        // spread-independent within the band; the tight case is test_calmHeterogeneous_netsToZeroGap.)
        uint256 cumWide = _exitBps(_stageFlatAt(4e18, R_WIDE, 0));
        console.log("calm-hetero exit bps  SpotRate tight / wide:", srTight, srWide);
        console.log("calm-hetero exit bps  SpotCompound wide / Cumulative:", scWide, cumWide);

        assertEq(cumWide, 0, "Cumulative calm hetero nets to 0 (baseline)");
        assertEq(srTight, 0, "SpotRate calm hetero NETS -> 0 tax (tight spread)");
        assertEq(srWide, 0, "SpotRate calm hetero NETS -> 0 tax (full band-edge spread)");
        assertEq(scWide, 0, "SpotCompound calm hetero NETS -> 0 tax (log moment; was 46bp bracketed)");
    }

    /// Across-sub-bucket composition, CLEANLY isolated: bucket A alone, bucket B alone, and A+B together,
    /// all valued at the SAME final timestamp (same remaining time, same LP capital), so the only variable
    /// is whether one or both sub-buckets are occupied. The Spot bracket tax is ADDITIVE: tax(A+B) ≈
    /// tax(A) + tax(B), because poolBounds sums each occupied sub-bucket's bracket while the swaps only
    /// LOCK existing LP capital rather than add NAV (denominator ~unchanged). (Contrast: DILUTING with
    /// IDLE capital raises NAV and shrinks the tax — test_dilution_linear. Opposite directions.) This is
    /// the same mechanism behind the pre-netting starvation tax. NOTE (post-SpotRate-netting): these
    /// window-staged buckets sit in the CAP-BINDING regime — band-edge spread × their longer remaining
    /// term at 4x makes a per-swap cap bindable, so the gate correctly refuses to net and the
    /// protective bracket (whose additivity this pins) still applies. Calm SpotRate buckets net to 0
    /// (see test_calmHeterogeneous_spot_taxEliminatedForSpotRate).
    function test_spot_acrossSubBuckets_taxIsAdditive() public {
        Types.RateConvention sr = Types.RateConvention.SpotRate;
        uint256 taxA = _exitBps(_stageSpotWindows(4e18, sr, true, false));  // window-1 sub-bucket only
        uint256 taxB = _exitBps(_stageSpotWindows(4e18, sr, false, true));  // window-2 sub-bucket only
        uint256 taxAB = _exitBps(_stageSpotWindows(4e18, sr, true, true));  // both — same final time
        console.log("Spot exit bps  A / B / A+B:", taxA, taxB);
        console.log("Spot exit bps  sum(A,B) vs A+B:", taxA + taxB, taxAB);
        assertGt(taxA, 0, "A alone has a real tax");
        assertGt(taxB, 0, "B alone has a real tax");
        // Additive within ~10%: the pool tax is the SUM of the per-sub-bucket brackets.
        assertApproxEqAbs(taxAB, taxA + taxB, (taxA + taxB) / 10, "pool tax = sum of per-sub-bucket brackets");
    }

    /// CELL COUNT is NOT a tax multiplier at fixed exposure. Splitting the SAME total notional (2M) across
    /// 1, 2, or 4 heterogeneous sub-buckets — identical utilization, identical spread — leaves the tax
    /// ~FLAT, because each cell's bracket ∝ its own (now smaller) notional and the K cells sum back to the
    /// same total. So "40 cells × 12 bps = 480 bps" is WRONG: it silently assumes 40× the exposure. The
    /// tax is bound by (total heterogeneous notional × spread)/NAV — i.e. UTILIZATION — not by how many
    /// cells the book is chopped into. (Adding a cell's worth of NEW notional IS additive — that is
    /// test_spot_acrossSubBuckets_taxIsAdditive — but that raises utilization; it is not free cell count.)
    /// NOTE (post-SpotRate-netting): like the additivity pin, these long-remaining split cells sit in
    /// the cap-binding regime, so the bracket — and this composition property — still applies.
    function test_spot_cellCount_notATaxMultiplier() public {
        Types.RateConvention sr = Types.RateConvention.SpotRate;
        uint256 k1 = _exitBps(_stageSpotSplit(2_000_000e6, 1, R_TIGHT, sr));
        uint256 k2 = _exitBps(_stageSpotSplit(2_000_000e6, 2, R_TIGHT, sr));
        uint256 k4 = _exitBps(_stageSpotSplit(2_000_000e6, 4, R_TIGHT, sr));
        console.log("Spot fixed-exposure tax by cell count k=1/2/4:", k1, k2, k4);
        assertGt(k1, 0, "one heterogeneous cell has a real tax");
        // If cell count multiplied the tax, k4 would be ~4x k1. Instead it stays within a tight band of k1.
        assertApproxEqAbs(k2, k1, k1 / 3, "2 cells at fixed exposure ~ same tax as 1");
        assertApproxEqAbs(k4, k1, k1 / 3, "4 cells at fixed exposure ~ same tax as 1 (NOT 4x)");
        assertLt(k4, k1 * 2, "4 cells is NOT 4x the tax - cell count is not a multiplier");
    }

    /// Leverage sensitivity of the SpotRate band-edge bucket under netting. At moderate leverage
    /// (thick collateral, ≤4x here) no per-swap cap can bind, the danger gate NETS, and the tax is 0.
    /// At high leverage the collateral backing (∝ 1/leverage) thins below the band-edge PnL spread,
    /// a cap CAN bind, the gate correctly refuses, and the protective bracket persists (44/34/23 bps
    /// at 6x/8x/12x — decreasing because the cap also CLAMPS the bracket tighter). This is the
    /// designed boundary: netting exactly where it is provably safe, bracket where it is not.
    function test_spot_leverageSensitivity() public {
        Types.RateConvention sr = Types.RateConvention.SpotRate;
        uint64[6] memory levs = [uint64(1e18), 2e18, 4e18, 6e18, 8e18, 12e18];
        uint256 g6x;
        uint256 gHi;
        for (uint256 i = 0; i < levs.length; i++) {
            uint256 g = _exitBps(_stageFlatSpot(levs[i], R_WIDE, sr));
            console.log("Spot band-edge calm-bucket: lev(WAD), exit bps:", levs[i], g);
            if (i < 3) assertEq(g, 0, "thick collateral (<=4x): gate nets -> 0 tax");
            if (i == 3) g6x = g;
            if (i == levs.length - 1) gHi = g;
        }
        assertGt(g6x, 0, "thin collateral (6x): cap can bind -> gate refuses -> protective bracket");
        assertLt(gHi, g6x, "higher leverage clamps the bracket tighter (cap-limited)");
    }

    /// SpotRate band-edge tax vs utilization, POST-NETTING: the calm band-edge bucket nets at every
    /// utilization, so the old bracket scaling (46 → 467 → 2308 → 4550 → 6728 bps at 0 → 93% util —
    /// effectively untradeable near full utilization) collapses to 0 / 5 / 25 / 50 / 74 bps. The
    /// small residual is NOT Spot bracket conservatism: it is the convention-independent
    /// accrued-vs-fair mark gap (the burn floor takes the accrued mark, which defers the remaining
    /// 1d of unaccrued net income — the no-jump-at-open design — and that deferral scales with
    /// notional/NAV, i.e. utilization). Ceiling 100 pins the ~91x reduction without pinning wei.
    function test_spot_worstCase_vsUtilization() public {
        Types.RateConvention sr = Types.RateConvention.SpotRate;
        uint256[5] memory notionals = [uint256(1_000_000e6), 10_000_000e6, 50_000_000e6, 100_000_000e6, 150_000_000e6];
        for (uint256 i = 0; i < notionals.length; i++) {
            bytes32 mkt = _stageSpotUtil(4e18, notionals[i], R_WIDE, sr);
            uint256 g = _exitBps(mkt);
            console.log("Spot band-edge: util%, exit bps:", _util(mkt), g);
            assertLe(g, 100, "SpotRate band-edge tax stays ~dust at every utilization (was up to 6728 bps)");
        }
    }

    /// REALISTIC Spot market: organic buckets are mostly homogeneous or tight-spread, not band-edge.
    /// Two co-located swaps at a TIGHT ~0.06pp spread (typical organic clustering), high utilization.
    /// Post-netting this residual is near-dust (cap-binding only at the margin); homogeneous is 0.
    function test_spot_realistic_normalMarket() public {
        Types.RateConvention sr = Types.RateConvention.SpotRate;
        // ~0.06pp spread (5.1%/5.16%, both band 3), pushed to high util via notional. Read immediately
        // (each _stageSpotUtil advances ~90d, so a later re-read would see expired swaps).
        bytes32 tight = _stageSpotUtil(4e18, 115_000_000e6, R_REAL, sr);
        uint256 tightBps = _exitBps(tight);
        console.log("Spot REALISTIC (tight spread, high util): util%, exit bps:", _util(tight), tightBps);
        // A homogeneous bucket at the same util (the common organic case): ~0.
        bytes32 homog = _stageSpotUtil(4e18, 115_000_000e6, R_HI, sr);
        uint256 homogBps = _exitBps(homog);
        console.log("Spot homogeneous (~70% util): util%, exit bps:", _util(homog), homogBps);
        assertEq(homogBps, 0, "homogeneous Spot bucket -> 0 tax at any utilization");
        assertLt(tightBps, 10, "tight-spread SpotRate residual is near-dust post-netting");
    }

    /// liquidationIncentive does NOT move the burn floor (it is full-backing-based, not reward-based),
    /// even in the reversing pool-liquidatable regime where the floor is otherwise active.
    function test_liqIncentive_doesNotAffectGap() public {
        uint256 g0 = _exitBps(_stageReversing(0));
        uint256 g25 = _exitBps(_stageReversing(0.025e18));
        uint256 g5 = _exitBps(_stageReversing(0.05e18));
        console.log("reversing pool-liq exit bps liqInc 0/2.5/5 pct:", g0, g25, g5);
        assertGt(g0, 0, "reversing regime has a real gap");
        assertEq(g0, g25, "liqInc 2.5% must not change the gap");
        assertEq(g0, g5, "liqInc 5% must not change the gap");
    }

    /// STRADDLE-STALE REGIME (production path): two swaps in ONE time window; the first expires and
    /// is SETTLED (E415 closed) while the second is still live. The widen-only box keeps the settled
    /// member's entry-time corner, so the bucket's box straddles now − TERM with NO live member past
    /// maturity — the exact state every dying bucket passes through each window. Pre-kink-corner,
    /// the straddle guard priced this bucket at the full-collateral bracket (~poolBacking-of-bucket
    /// over NAV of exit tax, ~70bp in this config); with the interior kink corner it prices tight.
    function test_straddleStale_dyingBucket_exitTaxGone() public {
        _freshOracles(true);
        (bytes32 mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            4e18, TERM, 0, 0.9e18, 0, true, DEFAULT_EARLY_EXIT_FEE, 0, NB, BI,
            address(rpO), address(rpO), false, 1, Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, mkt, 1_000_000e6);
        // Align to a window boundary so both buys land in one time bucket despite the 2d gap.
        vm.warp(((block.timestamp / BI) + 1) * uint256(BI));
        baseO.setValue(0.06e18);
        floatBaseO.setValue(0.06e18);
        swapCore.updateMarketRateIndex(mkt);
        bytes32 s1 = _buySwap(buyer1, mkt, 1_000_000e6);
        _advanceTime(2 days);
        swapCore.updateMarketRateIndex(mkt);
        bytes32 s2 = _buySwap(buyer2, mkt, 1_000_000e6);
        refO.setValue(0.05e18); // flat floating — calm bucket, no cap can bind

        // Cross s1's maturity only (s2 live for another ~2d), settle s1 — E415 closes, the stale
        // box now straddles: minEntryTime (settled s1) < now − TERM < entryTime (live s2).
        _advanceTime(TERM / 2);
        swapCore.updateMarketRateIndex(mkt);
        _advanceTime(uint256(TERM) / 2 - 2 days + 1 hours);
        swapCore.updateMarketRateIndex(mkt);
        _settleSwap(s1);

        // Premise self-check: both swaps co-locate in ONE sub-bucket and the surviving box
        // straddles now − TERM — without this, a split or non-straddling bucket would make the
        // assertion below pass vacuously (exit tax is trivially ~0 there too).
        (, , , , , , int256 r1, , uint256 ts1, , , , , ) = swapCore.swapPositions(s1);
        (, , , , , , int256 r2, , uint256 ts2, , , , , ) = swapCore.swapPositions(s2);
        assertEq(
            Utils.getBucketId(ts1, r1, BI, NB, Types.RateConvention.Cumulative),
            Utils.getBucketId(ts2, r2, BI, NB, Types.RateConvention.Cumulative),
            "premise: both swaps must co-locate in one sub-bucket"
        );
        assertGt(block.timestamp - TERM, ts1, "premise: settled member's entry must sit below the kink");
        assertLt(block.timestamp - TERM, ts2, "premise: live member's entry must sit above the kink");

        uint256 g = _exitBps(mkt);
        console.log("straddle-stale dying bucket (production path), exit bps:", g);
        assertLt(g, 20, "settled-out member's stale corner must not re-open the full-collateral bracket");
    }
}
