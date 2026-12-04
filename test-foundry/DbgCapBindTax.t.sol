// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @notice LOCAL-ONLY probe (Dbg* excluded from CI). Measures the "cap-binding tax": the LP
///         withdraw (burn) share-price haircut when an in-band-dispersed sub-bucket cap-binds and
///         the netting gate fails, forcing the conservative composition bracket
///         (BucketBoundsLib), vs a CALM control cohort at the same rate where the bucket nets
///         (netted == bracket, zero spread).
///
///         Method: two identical single-bucket books, differing ONLY in in-band dispersion.
///          - CALM: two members at the band CENTER +/- 0.0002 (degenerate box -> nets).
///          - DISPERSED: two members at the band LOW and HIGH edges (max in-band spread -> the
///            gate can fail once a member's clamp binds).
///         The burn price is read via getPoolBurnPrice(mkt) — EXACTLY the share price
///         withdrawCollateral pays (SwapCore.withdrawCollateral: `sharePrice = getPoolBurnPrice`),
///         so it is the true LP-visible value. A parallel real withdraw cross-checks it.
///
///         Adverse driver: the reference (floating) rate is held BELOW the fixed band rate, so
///         BUY_FIXED buyers accrue a carry LOSS -> LP gain. As elapsed time grows the high-edge
///         member's LP-gain corner exceeds the box-minimum buyer collateral (gainOvershoot) and the
///         burn lower bound drops below the calm netted mark. Band 5 = (8%, 11%] (the current
///         ladder band nearest 9%; width 3pp — narrower than Option C's ~5.1pp geometric band, so
///         this UNDERSTATES the Option-C tax).
contract DbgCapBindTax is BaseTest {
    // Single-window geometry: TERM 90d, BI 15d (E729: BI*6 >= TERM), both buys in window 0.
    uint32 internal constant TERM = 7_776_000; // 90 days
    uint32 internal constant BI = 1_296_000; // 15 days
    uint32 internal constant NBUCK = 10;
    uint256 internal constant SETUP = (1_900_000_000 / uint256(BI)) * uint256(BI);
    uint256 internal constant DAY = 86_400;

    // Band 5 = (8%, 11%]: low edge just above 8%, high edge 11%, center 9.5%.
    int256 internal constant BAND_LO = 0.08e18 + 1;
    int256 internal constant BAND_HI = 0.11e18;
    int256 internal constant BAND_CENTER = 0.095e18;

    uint256 internal constant NOTIONAL = 500_000e6; // per member
    uint256 internal constant LP_SUPPLY = 25_000e6;

    // Adverse floating (reference) rate, held constant. Below the 8-11% fixed band -> buyer carry loss.
    int256 internal floatRate;

    MockOracle internal refO;
    MockOracle internal fixedO;
    MockOracle internal floatO;
    bytes32 internal mkt;

    address internal lp = makeAddr("lp_capbind");
    address internal buyer = makeAddr("buyer_capbind");
    address internal incumbent = makeAddr("incumbent_capbind");
    address internal attacker = makeAddr("attacker_capbind");
    uint256 internal incumbentSupply; // 0 for the intrinsic single-bucket tables; large for withdraw x-check

    function _fund(address a, uint256 amt) internal {
        token.mint(a, amt);
        vm.prank(a);
        token.approve(address(swapCore), type(uint256).max);
    }

    function _seed(Types.RateConvention conv, uint64 leverage) internal {
        vm.warp(SETUP);
        refO = new MockOracle();
        fixedO = new MockOracle();
        floatO = new MockOracle();
        refO.setValue(floatRate); // floating (reference) held constant, below fixed
        fixedO.setValue(BAND_CENTER);
        floatO.setValue(BAND_CENTER);
        if (conv == Types.RateConvention.Cumulative) {
            fixedO.setCompoundedQuote(true); // E613: BUY_FIXED slot on Cumulative must attest compounded
        }
        (mkt,) = swapCore.createMarket(
            address(refO), address(fixedO), address(floatO), address(token),
            leverage, TERM, 0.01e18, 0.7e18, 0, true, 0, 0.05e18, NBUCK, BI,
            address(0), address(0), false, 1,
            conv, 0, false, address(0), type(uint256).max, type(uint256).max
        );
        _fund(buyer, 100_000_000e6);
        if (incumbentSupply > 0) {
            _fund(incumbent, incumbentSupply);
            vm.prank(incumbent);
            swapCore.supplyCollateral(mkt, incumbentSupply, incumbent, 0);
        }
        _fund(lp, LP_SUPPLY);
        vm.prank(lp);
        swapCore.supplyCollateral(mkt, LP_SUPPLY, lp, 0);
    }

    bytes32 internal idLo;
    bytes32 internal idHi;

    function _buy(int256 rate) internal returns (bytes32 id) {
        fixedO.setValue(rate);
        floatO.setValue(rate);
        vm.prank(buyer);
        id = swapCore.buySwap(mkt, NOTIONAL, buyer, type(int256).max, type(uint256).max, type(uint256).max);
    }

    /// @dev Two members in ONE sub-bucket. dispersed=true -> low+high edges (max spread);
    ///      false -> center +/- 0.0002 (calm). Both buys land in window 0 (same bucket id) and
    ///      band 5 (same rate band) -> same sub-bucket.
    function _fillBucket(bool dispersed) internal {
        vm.warp(SETUP + 100);
        swapCore.updateMarketRateIndex(mkt);
        idLo = _buy(dispersed ? BAND_LO : BAND_CENTER - 0.0002e18);
        vm.warp(SETUP + 200);
        idHi = _buy(dispersed ? BAND_HI : BAND_CENTER + 0.0002e18);
        // Neutralize the fair-leg projection: both books read the SAME band-center tenor rate at
        // valuation, so the calm/dispersed burn-price gap is purely the netting-vs-bracket spread.
        fixedO.setValue(BAND_CENTER);
    }

    /// @dev Single member (its own sub-bucket -> the protocol clamps it individually and exactly).
    function _fillSingle(int256 rate, uint256 offset) internal {
        vm.warp(SETUP + offset);
        swapCore.updateMarketRateIndex(mkt);
        _buy(rate);
        fixedO.setValue(BAND_CENTER);
    }

    /// @dev The bucket's recognized LP PnL in token units, burn (min fair/accrued lower) basis.
    ///      pool.totalCollateral is unchanged by buys (only locked/unlocked split moves), and shares
    ///      were minted at price WAD, so nav = burn*shares/WAD and pnl = nav - totalCollateral.
    function _bucketPnL(uint256 dayOffset) internal returns (int256) {
        vm.warp(SETUP + dayOffset * DAY);
        swapCore.updateMarketRateIndex(mkt);
        uint256 burn = swapCore.getPoolBurnPrice(mkt);
        (uint256 shares, uint256 coll,) = swapCore.getPoolMetrics(mkt);
        int256 nav = int256((burn * shares) / 1e18);
        return nav - int256(coll);
    }

    function _burnAt(uint256 dayOffset) internal returns (uint256 burn, bool capBinds) {
        vm.warp(SETUP + dayOffset * DAY);
        swapCore.updateMarketRateIndex(mkt);
        burn = swapCore.getPoolBurnPrice(mkt);
        capBinds = swapCore.anyBucketCapBinds(mkt);
    }

    uint256[] internal daysGrid;

    function _measure(Types.RateConvention conv, uint64 leverage, string memory label) internal {
        // Dispersed timeline.
        _seed(conv, leverage);
        uint256 sharesLp = swapCore.getLpPosition(mkt, lp).shares;
        _fillBucket(true);
        uint256 n = daysGrid.length;
        uint256[] memory burnD = new uint256[](n);
        bool[] memory cbD = new bool[](n);
        for (uint256 i = 0; i < n; i++) {
            (burnD[i], cbD[i]) = _burnAt(daysGrid[i]);
        }

        // Calm timeline (fresh, identical seed/supply/anchor).
        _seed(conv, leverage);
        _fillBucket(false);
        uint256[] memory burnC = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            (burnC[i],) = _burnAt(daysGrid[i]);
        }

        console.log(label);
        console.log("  LP shares:", sharesLp, " bucket notional (2 members, token units):", 2 * NOTIONAL);
        // Cap-binding onset = first day the buyer-side cap binds (anyBucketCapBinds) -> the netting
        // netting gate fails and the bucket falls to the conservative composition bracket.
        uint256 onsetDay = 0;
        for (uint256 i = 0; i < n; i++) {
            if (cbD[i]) { onsetDay = daysGrid[i]; break; }
        }
        // Per-day trace.
        for (uint256 i = 0; i < n; i++) {
            (uint256 taxBps, uint256 gapTokens) = _tax(burnC[i], burnD[i], sharesLp);
            console.log("  day", daysGrid[i]);
            console.log("     burnCalm(wad):", burnC[i], " burnDisp(wad):", burnD[i]);
            console.log("     tax_bps_of_LPvalue:", taxBps, " gapTokens(6dp):", gapTokens);
            console.log("     capBindsDisp:", cbD[i]);
        }
        console.log("  >>> cap-binding onset day (first capBinds):", onsetDay);
        // Summary table for the target days.
        uint256[6] memory td = [uint256(53), 60, 64, 75, 80, 89];
        for (uint256 j = 0; j < td.length; j++) {
            for (uint256 i = 0; i < n; i++) {
                if (daysGrid[i] == td[j]) {
                    (uint256 taxBps, uint256 gapTokens) = _tax(burnC[i], burnD[i], sharesLp);
                    console.log("  SUMMARY day", td[j]);
                    console.log("     tax_bps:", taxBps, " gapTokens(6dp):", gapTokens);
                }
            }
        }
        console.log("");
    }

    function _tax(uint256 burnC, uint256 burnD, uint256 sharesLp)
        internal
        pure
        returns (uint256 taxBps, uint256 gapTokens)
    {
        uint256 tax = burnC > burnD ? burnC - burnD : 0;
        taxBps = burnC == 0 ? 0 : (tax * 10_000) / burnC;
        gapTokens = (sharesLp * tax) / 1e18;
    }

    function _setDays(uint256[] memory d) internal {
        delete daysGrid;
        for (uint256 i = 0; i < d.length; i++) daysGrid.push(d[i]);
    }

    function _fineDays() internal {
        delete daysGrid;
        for (uint256 d = 30; d <= 89; d++) daysGrid.push(d);
    }

    // ── Cumulative BUY_FIXED (prod convention) ──────────────────────────────
    function test_dbg_capBindTax_cumulative_table() public {
        floatRate = 0.065e18; // 6.5% floating vs 8-11% fixed -> high-edge carry 4.5%
        _fineDays();
        _measure(Types.RateConvention.Cumulative, 2e18, "== Cumulative BUY_FIXED, 2x, floating=6.5% ==");
        _measure(Types.RateConvention.Cumulative, 2.5e18, "== Cumulative BUY_FIXED, 2.5x, floating=6.5% ==");
        _measure(Types.RateConvention.Cumulative, 3e18, "== Cumulative BUY_FIXED, 3x, floating=6.5% ==");
    }

    // ── SpotCompoundRate BUY_FIXED (second table) ───────────────────────────
    function test_dbg_capBindTax_spotCompound_table() public {
        floatRate = 0.065e18;
        _fineDays();
        _measure(Types.RateConvention.SpotCompoundRate, 2e18, "== SpotCompound BUY_FIXED, 2x, floating=6.5% ==");
        _measure(Types.RateConvention.SpotCompoundRate, 2.5e18, "== SpotCompound BUY_FIXED, 2.5x, floating=6.5% ==");
        _measure(Types.RateConvention.SpotCompoundRate, 3e18, "== SpotCompound BUY_FIXED, 3x, floating=6.5% ==");
    }

    // ── Cross-check: real withdraw pays exactly getPoolBurnPrice ─────────────
    function test_dbg_capBindTax_withdrawCrossCheck() public {
        floatRate = 0.03e18;
        incumbentSupply = 10_000_000e6; // unlocked headroom so lp can fully withdraw
        // Dispersed, day 75, real full withdraw vs the view.
        _seed(Types.RateConvention.Cumulative, 3e18);
        uint256 sharesLp = swapCore.getLpPosition(mkt, lp).shares;
        _fillBucket(true);
        vm.warp(SETUP + 75 * DAY);
        swapCore.updateMarketRateIndex(mkt);
        uint256 burnView = swapCore.getPoolBurnPrice(mkt);
        uint256 expected = (sharesLp * burnView) / 1e18;
        vm.roll(block.number + 1);
        uint256 balBefore = token.balanceOf(lp);
        vm.prank(lp);
        swapCore.withdrawCollateral(mkt, type(uint256).max, lp, lp, 0, 0);
        uint256 got = token.balanceOf(lp) - balBefore;
        console.log("== withdraw cross-check (Cumulative 3x, dispersed, day 75) ==");
        console.log("  burnPrice view (wad):", burnView);
        console.log("  expected tokens (shares*burn):", expected, " actual withdrawn:", got);
    }

    function _one(uint256 d) internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = d;
    }

    // ══════════════════════════════════════════════════════════════════════
    //  MEASUREMENT A — MINT side: is the cap-bind an OPEN dilution vector?
    // ══════════════════════════════════════════════════════════════════════

    function _settleBoth() internal {
        bytes32[] memory ids = new bytes32[](2);
        ids[0] = idLo;
        ids[1] = idHi;
        swapCore.makePayment(ids);
    }

    uint256 internal constant PROBE_DAY = 80; // all three leverages are cap-bound by day 80 (onsets 76/61/51)
    uint256 internal constant ATT_DEPOSIT = 20_000e6;

    /// @dev Honest incumbent's realized token value after buys settle, WITH or WITHOUT an attacker
    ///      minting at PROBE_DAY. Runs on a `dispersed` (cap-bound) or a calm book. If the incumbent
    ///      dilution is the SAME on the dispersed and calm books, cap-binding adds no dilution.
    function _attackRun(uint64 lev, bool dispersed, bool withAttacker)
        internal
        returns (uint256 incumbentOut, uint256 attackerRT, uint256 mintP, uint256 burnP, uint256 fairP, bool bound)
    {
        incumbentSupply = 100_000e6;
        _seed(Types.RateConvention.Cumulative, lev); // supplies incumbent (100k) + lp (25k)
        _fillBucket(dispersed);

        vm.warp(SETUP + PROBE_DAY * DAY);
        swapCore.updateMarketRateIndex(mkt);
        burnP = swapCore.getPoolBurnPrice(mkt); // min(fair,accrued) LOWER
        fairP = swapCore.getPoolSharePrice(mkt); // exact netted-capped fair midpoint
        bound = swapCore.anyBucketCapBinds(mkt);

        if (withAttacker) {
            _fund(attacker, ATT_DEPOSIT);
            vm.prank(attacker);
            swapCore.supplyCollateral(mkt, ATT_DEPOSIT, attacker, 0);
            uint256 sh = swapCore.getLpPosition(mkt, attacker).shares;
            mintP = (ATT_DEPOSIT * 1e18) / sh; // realized mint price = amount*WAD/sharesMinted
        }

        // Advance past both expiries, snapshot, settle both buyer swaps -> pool idle at book value.
        vm.warp(SETUP + 200 + TERM + 300);
        swapCore.updateMarketRateIndex(mkt);
        _settleBoth();
        vm.roll(block.number + 1);

        // Attacker round-trip (vest window from the PROBE_DAY deposit long expired -> no cap).
        if (withAttacker) {
            uint256 b0 = token.balanceOf(attacker);
            vm.prank(attacker);
            swapCore.withdrawCollateral(mkt, type(uint256).max, attacker, attacker, 0, 0);
            attackerRT = token.balanceOf(attacker) - b0; // vs ATT_DEPOSIT
        }

        uint256 i0 = token.balanceOf(incumbent);
        vm.prank(incumbent);
        swapCore.withdrawCollateral(mkt, type(uint256).max, incumbent, incumbent, 0, 0);
        incumbentOut = token.balanceOf(incumbent) - i0;
    }

    function _mintProbe(uint64 lev) internal {
        // Dispersed (cap-bound) book: price ordering + attacker round-trip + incumbent dilution.
        (uint256 incWith, uint256 rt, uint256 mintP, uint256 burnP, uint256 fairP, bool bound) =
            _attackRun(lev, true, true);
        (uint256 incWithout,,,,,) = _attackRun(lev, true, false);
        // Calm control (no dispersion, no cap-bind): isolate generic late-deposit dilution.
        (uint256 incWithC,,,,,) = _attackRun(lev, false, true);
        (uint256 incWithoutC,,,,,) = _attackRun(lev, false, false);

        console.log("== MINT-side probe @ day 80, Cumulative BUY_FIXED, leverage(wad):", uint256(lev));
        console.log("   cap-bound at probe day?", bound);
        console.log("   mintPrice(wad):", mintP);
        console.log("   fairPrice(wad):", fairP, " burnPrice(wad):", burnP);
        console.log("   ordering mint>=fair>=burn (protective straddle)?", mintP >= fairP && fairP >= burnP);
        if (rt >= ATT_DEPOSIT) console.log("   attacker round-trip PROFIT(6dp):", rt - ATT_DEPOSIT);
        else console.log("   attacker round-trip LOSS(6dp):", ATT_DEPOSIT - rt);

        uint256 dilDisp = incWithout > incWith ? incWithout - incWith : 0;
        uint256 dilCalm = incWithoutC > incWithC ? incWithoutC - incWithC : 0;
        console.log("   incumbent dilution on DISPERSED (cap-bound) book (tokens):", dilDisp);
        console.log("   incumbent dilution on CALM control book (tokens):", dilCalm);
        // Cap-bind-attributable dilution = dispersed dilution beyond the calm baseline.
        if (dilDisp > dilCalm) {
            console.log("   >>> cap-bind-ATTRIBUTABLE incumbent dilution (tokens):", dilDisp - dilCalm, " => OPEN if >0");
        } else {
            console.log("   >>> cap-bind adds NO incumbent dilution (dispersed <= calm) => CLOSED");
        }
        console.log("");
    }

    function test_dbg_A_mintOrdering_and_attack() public {
        floatRate = 0.065e18;
        _mintProbe(2e18);
        _mintProbe(2.5e18);
        _mintProbe(3e18);
    }

    // ══════════════════════════════════════════════════════════════════════
    //  MEASUREMENT B — split the "tax" into correct cap-pricing vs excess conservatism
    // ══════════════════════════════════════════════════════════════════════

    /// @dev Three PnL marks for the SAME two dispersed members (low edge + high edge):
    ///        uncapped-calm : both members at the band CENTER (homogeneous -> exact netted).
    ///        true-clamped  : each member in its OWN single-member market (clamped individually
    ///                        and exactly), summed -> the economically-correct limited-liability value.
    ///        recognized    : both members in ONE bucket (dispersed) -> the protocol's bracket lower bound.
    ///      Split of (uncapped-calm - recognized):
    ///        correct cap pricing = uncapped-calm - true-clamped   (real, limited-liability haircut)
    ///        excess conservatism = true-clamped  - recognized     (the genuinely-conservative slack)
    function _splitProbe(uint64 lev) internal {
        uint256 n = daysGrid.length;
        int256[] memory calmP = new int256[](n);
        int256[] memory dispP = new int256[](n);
        int256[] memory loP = new int256[](n);
        int256[] memory hiP = new int256[](n);

        incumbentSupply = 0;
        _seed(Types.RateConvention.Cumulative, lev);
        _fillBucket(false);
        for (uint256 i = 0; i < n; i++) calmP[i] = _bucketPnL(daysGrid[i]);

        _seed(Types.RateConvention.Cumulative, lev);
        _fillBucket(true);
        for (uint256 i = 0; i < n; i++) dispP[i] = _bucketPnL(daysGrid[i]);

        _seed(Types.RateConvention.Cumulative, lev);
        _fillSingle(BAND_LO, 100);
        for (uint256 i = 0; i < n; i++) loP[i] = _bucketPnL(daysGrid[i]);

        _seed(Types.RateConvention.Cumulative, lev);
        _fillSingle(BAND_HI, 200);
        for (uint256 i = 0; i < n; i++) hiP[i] = _bucketPnL(daysGrid[i]);

        console.log("== CONSERVATISM SPLIT, Cumulative BUY_FIXED, leverage(wad):", uint256(lev));
        for (uint256 i = 0; i < n; i++) {
            int256 truePnl = loP[i] + hiP[i];
            int256 correctCap = calmP[i] - truePnl; // legitimate limited-liability haircut
            int256 excess = truePnl - dispP[i]; // bracket slack (the mispriced portion)
            // denominator: calm LP value = totalCollateral(25k) + calm PnL.
            int256 calmNav = int256(uint256(25_000e6)) + calmP[i];
            console.log("  day", daysGrid[i]);
            console.log("     PnL tokens(6dp) calm/true/recognized:");
            _logInt("       calm      :", calmP[i]);
            _logInt("       true-clamp:", truePnl);
            _logInt("       recognized:", dispP[i]);
            _logBps("     correct-cap-pricing bps:", correctCap, calmNav);
            _logBps("     excess-conservatism bps:", excess, calmNav);
        }
        console.log("");
    }

    function _logInt(string memory tag, int256 v) internal pure {
        console.log(tag);
        console.logInt(v);
    }

    function _logBps(string memory tag, int256 num, int256 den) internal pure {
        console.log(tag);
        if (den <= 0) {
            console.log("     n/a (calm NAV <= 0)");
            return;
        }
        console.logInt((num * 10_000) / den);
    }

    function test_dbg_B_conservatism_split() public {
        floatRate = 0.065e18;
        _setDays(_days3(75, 89));
        _splitProbe(2e18);
        _splitProbe(2.5e18);
        _splitProbe(3e18);
    }

    function _days3(uint256 a, uint256 b) internal pure returns (uint256[] memory d) {
        d = new uint256[](3);
        d[0] = 60;
        d[1] = a;
        d[2] = b;
    }

    // ══════════════════════════════════════════════════════════════════════
    //  PART 2 — FEE-dispersion channel: does per-member fee spread (SAME baseRate,
    //  mean-preserving) feed the cap-binding clamp under base-banding?
    // ══════════════════════════════════════════════════════════════════════
    // Fees injected via a risk-premium oracle (per-swap, set at buy). utilFeeSlope=0 so the ONLY
    // in-bucket fee spread is the premium we control. Mean-preserving: control = both P_AVG;
    // test = P_AVG-DELTA and P_AVG+DELTA (same average, dispersed). Base is band-center for BOTH.
    uint256 internal constant P_AVG = 0.02e18; // 2% average premium
    uint256 internal constant DELTA = 0.02e18; // +/-2% -> members at 0% and 4%
    MockOracle internal premO;

    function _seedFee(uint64 leverage) internal {
        vm.warp(SETUP);
        refO = new MockOracle();
        fixedO = new MockOracle();
        floatO = new MockOracle();
        premO = new MockOracle();
        refO.setValue(floatRate);
        fixedO.setValue(BAND_CENTER);
        floatO.setValue(BAND_CENTER);
        premO.setValue(int256(P_AVG));
        fixedO.setCompoundedQuote(true); // Cumulative BUY_FIXED
        (mkt,) = swapCore.createMarket(
            address(refO), address(fixedO), address(floatO), address(token),
            leverage, TERM, 0, 0.7e18, 0, true, 0, 0.05e18, NBUCK, BI, // utilFeeSlopeWad = 0
            address(premO), address(premO), false, 1,
            Types.RateConvention.Cumulative, 0, false, address(0), type(uint256).max, type(uint256).max
        );
        _fund(buyer, 100_000_000e6);
        _fund(lp, LP_SUPPLY);
        vm.prank(lp);
        swapCore.supplyCollateral(mkt, LP_SUPPLY, lp, 0);
    }

    function _buyFee(int256 baseRate, int256 premium) internal {
        fixedO.setValue(baseRate);
        floatO.setValue(baseRate);
        premO.setValue(premium);
        vm.prank(buyer);
        swapCore.buySwap(mkt, NOTIONAL, buyer, type(int256).max, type(uint256).max, type(uint256).max);
    }

    // mode 0 = fee CONTROL (both premium = P_AVG, base center)
    // mode 1 = fee TEST    (premium P_AVG-DELTA / P_AVG+DELTA, base center)  [mean-preserving spread]
    // mode 2 = base CALM   (both base center, premium 0)  [baseline for the base-channel sanity]
    // mode 3 = base TEST   (base low/high edge, premium 0) [known-active dispersion channel]
    function _fillFee(uint8 mode) internal {
        vm.warp(SETUP + 100);
        swapCore.updateMarketRateIndex(mkt);
        if (mode == 0) _buyFee(BAND_CENTER, int256(P_AVG));
        else if (mode == 1) _buyFee(BAND_CENTER, int256(P_AVG - DELTA));
        else if (mode == 2) _buyFee(BAND_CENTER, int256(0));
        else _buyFee(BAND_LO, int256(0));
        vm.warp(SETUP + 200);
        if (mode == 0) _buyFee(BAND_CENTER, int256(P_AVG));
        else if (mode == 1) _buyFee(BAND_CENTER, int256(P_AVG + DELTA));
        else if (mode == 2) _buyFee(BAND_CENTER, int256(0));
        else _buyFee(BAND_HI, int256(0));
        fixedO.setValue(BAND_CENTER);
    }

    function _runMode(uint64 lev, uint8 mode) internal returns (uint256[] memory burn, bool[] memory cb) {
        _seedFee(lev);
        _fillFee(mode);
        uint256 n = daysGrid.length;
        burn = new uint256[](n);
        cb = new bool[](n);
        for (uint256 i = 0; i < n; i++) (burn[i], cb[i]) = _burnAt(daysGrid[i]);
    }

    function _onset(bool[] memory cb) internal view returns (uint256) {
        for (uint256 i = 0; i < cb.length; i++) if (cb[i]) return daysGrid[i];
        return 0;
    }

    function _feeProbe(uint64 lev) internal {
        (uint256[] memory bCtrl, bool[] memory cbCtrl) = _runMode(lev, 0);
        (uint256[] memory bTest, bool[] memory cbTest) = _runMode(lev, 1);
        (uint256[] memory bBcalm,) = _runMode(lev, 2);
        (uint256[] memory bBdisp, bool[] memory cbBdisp) = _runMode(lev, 3);

        console.log("== FEE-dispersion probe, Cumulative BUY_FIXED, leverage(wad):", uint256(lev));
        console.log("   FEE channel: control=prem2%/2%, test=prem0%/4% (SAME base 9.5%, mean-preserving)");
        console.log("   fee-control onset day:", _onset(cbCtrl), " fee-test onset day:", _onset(cbTest));
        console.log("   BASE channel sanity: calm=base9.5%/9.5%, test=base8%/11% (prem 0)");
        console.log("   base-test onset day:", _onset(cbBdisp));
        uint256 n = daysGrid.length;
        for (uint256 i = 0; i < n; i++) {
            uint256 d = daysGrid[i];
            if (d != 60 && d != 75 && d != 89) continue;
            uint256 feeTax = bCtrl[i] > bTest[i] ? bCtrl[i] - bTest[i] : 0;
            uint256 feeBps = bCtrl[i] == 0 ? 0 : (feeTax * 10_000) / bCtrl[i];
            uint256 baseTax = bBcalm[i] > bBdisp[i] ? bBcalm[i] - bBdisp[i] : 0;
            uint256 baseBps = bBcalm[i] == 0 ? 0 : (baseTax * 10_000) / bBcalm[i];
            console.log("   day", d);
            console.log("     FEE-dispersion tax bps:", feeBps, " (burnCtrl,burnTest):", bCtrl[i]);
            console.log("       burnTest(wad):", bTest[i]);
            console.log("     BASE-dispersion tax bps (sanity):", baseBps);
        }
        console.log("");
    }

    function test_dbg_C_feeDispersion() public {
        floatRate = 0.065e18;
        _fineDays(); // 30..89 for onset detection
        _feeProbe(2e18);
        _feeProbe(2.5e18);
        _feeProbe(3e18);
    }

    // ══════════════════════════════════════════════════════════════════════
    //  MEASUREMENT D — FEE-channel real-vs-excess split (Measurement B applied
    //  to the fee-dispersion clamp). Sizes the per-member fee-coupling fix:
    //  how much of the fee-dispersion tax is a GENUINE limited-liability haircut
    //  (which the fix would ALSO incur -> unrecoverable) vs recoverable BRACKET
    //  conservatism (the slack a per-member fee-coupling computation reclaims)?
    //  If excess dominates, the fix is high-value; if correct-cap dominates, low.
    // ══════════════════════════════════════════════════════════════════════

    /// @dev A single fee-bearing member (premium `premium`, base band-center), alone in its own
    ///      market -> its box is degenerate, so the protocol clamps it EXACTLY (no bracket slack).
    function _fillSingleFee(int256 premium, uint256 offset) internal {
        vm.warp(SETUP + offset);
        swapCore.updateMarketRateIndex(mkt);
        _buyFee(BAND_CENTER, premium);
        fixedO.setValue(BAND_CENTER); // neutralize the fair-leg projection (same base at valuation)
    }

    /// @dev FEE-channel analogue of _splitProbe. Three burn-basis PnL marks for the SAME two
    ///      fee-dispersed members (premium 0% + premium 4%, mean-preserving around P_AVG=2%, SAME base
    ///      9.5%, so base-banding co-bands them -> intra-band FEE dispersion only):
    ///        uncapped-calm : both at premium P_AVG (homogeneous fee -> exact netted, no clamp).
    ///        true-clamped  : each member alone in its OWN market (clamped exactly), summed -> the
    ///                        economically-correct limited-liability value under per-member coupling.
    ///        recognized    : both in ONE bucket -> today's aggregate bracket lower bound.
    ///      Split of the fee-dispersion tax (uncapped-calm - recognized):
    ///        correct cap pricing = uncapped-calm - true-clamped  (REAL fee limited-liability haircut;
    ///                              a per-member fee-coupling fix incurs it too -> UNRECOVERABLE)
    ///        excess conservatism = true-clamped  - recognized    (bracket slack the fix RECOVERS)
    function _splitProbeFee(uint64 lev) internal {
        uint256 n = daysGrid.length;
        int256[] memory calmP = new int256[](n); // fee-control (both P_AVG)
        int256[] memory dispP = new int256[](n); // fee-test recognized (0%/4% in one bucket)
        int256[] memory loP = new int256[](n); // lone premium 0%
        int256[] memory hiP = new int256[](n); // lone premium 4%

        _seedFee(lev);
        _fillFee(0); // fee-control: homogeneous premium P_AVG
        for (uint256 i = 0; i < n; i++) calmP[i] = _bucketPnL(daysGrid[i]);

        _seedFee(lev);
        _fillFee(1); // fee-test: premium 0% / 4% dispersed in one bucket
        for (uint256 i = 0; i < n; i++) dispP[i] = _bucketPnL(daysGrid[i]);

        _seedFee(lev);
        _fillSingleFee(int256(P_AVG - DELTA), 100); // lone premium 0%
        for (uint256 i = 0; i < n; i++) loP[i] = _bucketPnL(daysGrid[i]);

        _seedFee(lev);
        _fillSingleFee(int256(P_AVG + DELTA), 200); // lone premium 4%
        for (uint256 i = 0; i < n; i++) hiP[i] = _bucketPnL(daysGrid[i]);

        console.log("== FEE CONSERVATISM SPLIT, Cumulative BUY_FIXED, leverage(wad):", uint256(lev));
        console.log("   prem 0%/4% (mean 2%), SAME base 9.5% co-banded; correct-cap=unrecoverable, excess=fix recovers");
        for (uint256 i = 0; i < n; i++) {
            int256 truePnl = loP[i] + hiP[i];
            int256 correctCap = calmP[i] - truePnl; // legitimate limited-liability haircut
            int256 excess = truePnl - dispP[i]; // bracket slack (the mispriced portion)
            int256 calmNav = int256(uint256(LP_SUPPLY)) + calmP[i]; // denominator: calm LP value
            console.log("  day", daysGrid[i]);
            console.log("     PnL tokens(6dp) calm/true/recognized:");
            _logInt("       calm      :", calmP[i]);
            _logInt("       true-clamp:", truePnl);
            _logInt("       recognized:", dispP[i]);
            _logBps("     correct-cap-pricing bps:", correctCap, calmNav);
            _logBps("     excess-conservatism bps:", excess, calmNav);
        }
        console.log("");
    }

    function test_dbg_D_feeConservatismSplit() public {
        floatRate = 0.065e18;
        _setDays(_days3(75, 89)); // days 60/75/89 (mirrors Measurement B)
        _splitProbeFee(2e18);
        _splitProbeFee(2.5e18);
        _splitProbeFee(3e18);
    }
}
