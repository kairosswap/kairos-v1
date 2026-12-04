// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./BaseTest.sol";
import { BucketBoundsLib } from "../../contracts/lib/BucketBoundsLib.sol";

/// @notice The E729-ceiling occupancy book the gas gates measure: market seeding, the 9-band ×
///         7-window fill in every regime (calm / max-dispersion / single-mark / mass-cap), the
///         axis-liveness pins and the snapshot discipline. Shared by MaxOccupancyGasBudget (direct
///         LP paths) and MarketAdapterOccupancyGasBudget (the vault path) so both gates price the
///         same worst-case book. Constants, regimes and helpers are documented in place; the
///         parent gate's header explains the regimes and why every number needs --isolate.
abstract contract OccupancyBookBase is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 365 days;
    uint32 internal constant BI = 61200; // 17h
    uint32 internal constant TERM = 367200; // 102h = BI * MAX_ACTIVE_WINDOWS (exact E729 floor)
    uint32 internal constant NBUCK = 181; // MAX_NUM_BUCKETS
    uint256 internal constant SETUP = (1_900_000_000 / uint256(BI)) * uint256(BI); // window-aligned
    uint256 internal constant BANDS = 9; // uniform ladder: 0 (low cap) + 1..7 narrow + 8 (>28%) open cap
    uint256 internal constant HARD_CAP = 16_777_216; // EIP-7825 per-tx gas cap (the funds-safety limit)
    uint256 internal constant CALM_BUDGET = 11_870_000; // regression alarm for the netting calm path at 63 sub-buckets (isolated: 11.84M — includes the clamp envelope on the open-band bracketed columns, the per-mark netting trio on the calm books' day-0 fair-bound low bands, the (18.5,28] band as a narrow enumerated column, and the mass-cap pair screen on the bracketed columns) + margin
    uint256 internal constant WORST_BUDGET = 11_480_000; // max-dispersion (bracketed) ceiling; < HARD_CAP (16.777M) with drift margin. Isolated: 11.44M (incl. the mass-cap pair screen and the clamp envelope across the bracketed book) + margin
    uint256 internal constant LOWLEV_BUDGET = 13_190_000; // regime (e'): mass-cap book at 1x low drift (isolated 12.89M) and on the 2x single-mark book (13.15M) + margin
    uint256 internal constant FOLDATTEMPT_BUDGET = 11_490_000; // regime (f): isolated 11.43M (the attempt budget's 24 reads) + margin; uncapped, all 63 buckets pay the square reads and the moment math
    uint256 internal constant MIXEDFOLD_BUDGET = 13_390_000; // regime (g): 16 empty attempts + 8 applied folds; isolated 12.43M at MAX_LEVERAGE, 13.11M at 1x, 13.32M on the 2x single-mark book + margin
    uint256 internal constant MASSCAP_BUDGET = 12_290_000; // regime (e): bracket book + valve × applied fold (square reads + clamped enumeration); must hold under HARD_CAP with margin. Isolated: 12.26M (valve 8) + margin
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
    bool internal maxSpread; // false -> calm center+-2bp (nets); true -> full-width band edges (brackets)
    bool internal singleMark; // true -> near-flat index during fill + tenor rate decoupled at valuation (regime (c))
    bool internal massCapBook; // true -> whale cohort + band-edge dust extreme per bucket (regime (e))
    uint256 internal constant MASSCAP_DUST_NOTIONAL = 1_000e6; // the live extreme: tiny vs the whale, above min collateral
    bool internal threeMemberBook; // true -> a third equal member at the band center per bucket (regime (f))
    // true -> regime (g): the first MIXED_EMPTY_ATTEMPTS sub-buckets in scan order take the
    // fold-attempt shape, the rest the mass-cap shape, so the valve's attempt budget is spent on
    // empty attempts exactly as far as it still leaves every applied fold in reach.
    bool internal mixedFoldBook;
    uint256 internal constant MIXED_EMPTY_ATTEMPTS =
        BucketBoundsLib.MASS_CAP_MAX_ATTEMPTS_PER_SCAN - BucketBoundsLib.MASS_CAP_MAX_PER_SCAN;
    uint256 internal fillWindow; // the window _fill is on, for the per-bucket shape of regime (g)
    uint256 internal driftWad; // floating-index drift override (0 -> the regime default)

    bytes32 internal lastSwapId;
    // Every low-side / high-side fill, pushed in identical (window, band) order, so index i pairs
    // the two members of one sub-bucket. Consumed by the axis-liveness pin, reset by _fill.
    bytes32[] internal loIds;
    bytes32[] internal hiIds;
    bytes32[] internal midIds; // regime (f) center members, same (window, band) order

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
            Types.RateConvention.Cumulative, 0, false, address(0), type(uint256).max, type(uint256).max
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
    ///      dispersion), which at MAX_LEVERAGE makes every narrow band bracket. bands 0 and 8 (the
    ///      open caps) bracket regardless; the narrow bands 1..7 are where the dispersion bites. whichHi=false -> low edge, true -> high edge.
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
        uint256 drift = driftWad != 0 ? driftWad : singleMark ? SINGLEMARK_DRIFT : 0.08e18;
        refO.setCumulativeIndex(RAY + drift * 1e9 * (t - SETUP) / YEAR);
        swapCore.updateMarketRateIndex(mkt);
    }

    /// @dev Regime (g): whether the sub-bucket at fill position (window, band) takes the fold-attempt
    ///      shape. Fill position is scan order: ids ascend window-major, band-minor, and the fill's
    ///      windows do not wrap the ring (asserted in _assertMixedFoldBookLive).
    function _emptyAttemptSlot(uint256 window, uint256 band) internal view returns (bool) {
        return mixedFoldBook && window * BANDS + band < MIXED_EMPTY_ATTEMPTS;
    }

    function _buyAt(uint256 t, uint256 band, bool hiSide, uint256 notional) internal {
        _warpAndPoke(t);
        bool emptyAttempt = _emptyAttemptSlot(fillWindow, band);
        int256 r = maxSpread || emptyAttempt
            ? _bandEdge(band, hiSide)
            : _bandRate(band) + (hiSide ? int256(0.0002e18) : -int256(0.0002e18));
        // Regime (e): the high side is a small live extreme at the band's high edge beside a whale
        // cohort at the center — the live dust-extreme shape whose concentrated variance makes the
        // Chebyshev thresholds clamp and the mass cap's clamped enumeration actually run.
        if ((massCapBook || (mixedFoldBook && !emptyAttempt)) && hiSide) {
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
        delete midIds;
        for (uint256 k = 0; k < windows; k++) {
            fillWindow = k;
            uint256 base = SETUP + k * BI;
            (uint256 o1, uint256 o2) = k == 0 ? (uint256(BI) * 85 / 100, uint256(BI) * 95 / 100) : (uint256(BI) / 10, uint256(BI) * 6 / 10);
            for (uint256 b = 0; b < BANDS; b++) {
                _buyAt(base + o1 + b * 7 + 7, b, false, notional);
            }
            for (uint256 b = 0; b < BANDS; b++) {
                if (threeMemberBook || _emptyAttemptSlot(k, b)) _buyMidAt(base + (o1 + o2) / 2 + b * 7 + 7, b, notional);
            }
            for (uint256 b = 0; b < BANDS; b++) {
                _buyAt(base + o2 + b * 7 + 7, b, true, notional);
            }
        }
        // Boundary window: filled at its very start so window 0's late entries are still < TERM old.
        fillWindow = windows;
        uint256 bBase = SETUP + windows * BI;
        for (uint256 b = 0; b < BANDS; b++) {
            _buyAt(bBase + 60 + b * 7 + 7, b, false, notional);
        }
        for (uint256 b = 0; b < BANDS; b++) {
            if (threeMemberBook || _emptyAttemptSlot(windows, b)) _buyMidAt(bBase + 680 + b * 7 + 7, b, notional);
        }
        for (uint256 b = 0; b < BANDS; b++) {
            _buyAt(bBase + 1300 + b * 7 + 7, b, true, notional);
        }
    }

    /// @dev Regime (f) center member: band-center rate, the premium midpoint, entered between the
    ///      bucket's low and high members, so each axis holds three equal members at its two ends
    ///      and its middle.
    function _buyMidAt(uint256 t, uint256 band, uint256 notional) internal {
        _warpAndPoke(t);
        int256 r = _bandRate(band);
        fixedO.setValue(r);
        floatO.setValue(r);
        rpO.setValue(int256((PREM_LO + PREM_HI) / 2));
        vm.prank(buyer);
        lastSwapId = swapCore.buySwap(mkt, notional, buyer, type(int256).max, type(uint256).max, type(uint256).max);
        midIds.push(lastSwapId);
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
        _afterSeed();
        _fund(lp, 1_000_000e6);
        vm.prank(lp);
        swapCore.supplyCollateral(mkt, 1_000_000e6, lp, 0);
        _fill(windows, notional);
        _assertPremiumAxisLive();
        if (massCapBook) _assertMassCapAxesLive();
        if (threeMemberBook) _assertFoldAttemptsLive();
        if (mixedFoldBook) _assertMixedFoldBookLive();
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

    /// @dev Regime-(f) premise: every bucket holds three equal members, so it passes the pair screen
    ///      and reaches the fold's cold reads, yet nothing can tighten — Chebyshev cannot clamp and
    ///      the box edges are live members. Each scanned bucket is an attempted fold that applies
    ///      nothing.
    function _assertFoldAttemptsLive() internal view {
        assertEq(midIds.length, loIds.length, "fold-attempt book: every bucket needs its center member");
        for (uint256 i = 0; i < loIds.length; i++) {
            uint256 id = _bucketIdOf(loIds[i], Types.RateConvention.Cumulative);
            assertEq(_bucketIdOf(midIds[i], Types.RateConvention.Cumulative), id, "fold-attempt book: center member must co-locate");
            Types.Bucket memory bk = _bucketAt(mkt, id);
            assertEq(bk.memberCount, 3, "fold-attempt book: three members per bucket");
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
            assertTrue(!a.any || a.m >= bk.lpNotional, "fold-attempt book: Chebyshev must not clamp");
        }
        assertTrue(swapCore.anyBucketCapBinds(mkt), "fold-attempt book: buckets must bracket to reach the fold");
    }

    /// @dev Regime-(g) premise: the leading MIXED_EMPTY_ATTEMPTS sub-buckets hold the fold-attempt
    ///      shape (three members, Chebyshev cannot clamp), every later one the mass-cap shape
    ///      (thresholds clamp on a minority near mass, the pair screen passes), at least
    ///      MASS_CAP_MAX_PER_SCAN of them, and the scan reaches every empty attempt before any of them.
    function _assertMixedFoldBookLive() internal view {
        assertGe(loIds.length, MIXED_EMPTY_ATTEMPTS + BucketBoundsLib.MASS_CAP_MAX_PER_SCAN, "mixed book: too few sub-buckets");
        uint256 lastEmpty;
        uint256 firstApplying = type(uint256).max;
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
            if (i < MIXED_EMPTY_ATTEMPTS) {
                assertEq(bk.memberCount, 3, "mixed book: empty attempts hold three members");
                assertTrue(!a.any || a.m >= bk.lpNotional, "mixed book: Chebyshev must not clamp an empty attempt");
                if (id > lastEmpty) lastEmpty = id;
            } else {
                assertEq(bk.memberCount, 2, "mixed book: applying buckets hold the whale+dust pair");
                assertTrue(a.any && a.m < bk.lpNotional, "mixed book: thresholds must clamp on a minority near mass");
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
                    "mixed book: the pair screen must not skip the whale+dust shape"
                );
                if (id < firstApplying) firstApplying = id;
            }
        }
        assertLt(lastEmpty, firstApplying, "mixed book: the scan must reach every empty attempt first");
    }

    /// @dev Subclass hook: runs right after the market is seeded and before the fill, so a gate can
    ///      add its own LP (the vault adapter) underneath the whole book.
    function _afterSeed() internal virtual {}
}
