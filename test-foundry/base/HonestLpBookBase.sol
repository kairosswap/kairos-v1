// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @notice Shared honest-LP book fixture: a realistic multi-band BUY_FIXED book (6 netting bands,
///         quartile in-band dispersion or calm band-center control) with a mint/hold-1d/burn LP
///         probe, plus the steady-state tranche machine, float-path stepping and liquidation-keeper
///         helpers. Consumed by two contracts:
///          - DbgHonestLpRoundTrip (Dbg = CI-excluded): the full measurement battery — see its
///            header for book construction and probe semantics.
///          - LpRoundTripTaxCeiling (CI-visible): asserted ceilings on the round-trip spread this
///            book prints, red-lighting a mint/burn tax regression.
abstract contract HonestLpBookBase is BaseTest {
    uint32 internal constant TERM = 7_776_000; // 90 days
    uint32 internal constant BI = 1_296_000; // 15 days (E729: BI * 6 >= TERM)
    uint32 internal constant NBUCK = 10;
    uint256 internal constant SETUP = (1_900_000_000 / uint256(BI)) * uint256(BI);
    uint256 internal constant DAY = 86_400;

    /// @dev The market's geometry: the standard book's above, unless a suite sets its own before `_seed`
    ///      (LpRoundTripTaxCompoundUsdcBorrow). SETUP is a whole number of 5-day and of 10-day buckets too.
    uint32 internal term = TERM;
    uint32 internal bucketInterval = BI;
    uint32 internal numBuckets = NBUCK;

    int256 internal constant FLOAT_RATE = 0.05e18; // starting reference (floating) rate
    int256 internal curFloat; // current floating environment (float-path runs step this)
    uint256 internal notionalAmt = 150_000e6; // per member (steady-state runs shrink it for capacity)
    uint256 internal lpSupply = 50_000e6;
    uint256 internal constant PROBE_DEPOSIT = 10_000e6;

    MockOracle internal refO;
    MockOracle internal fixedO;
    MockOracle internal floatO;
    bytes32 internal mkt;

    address internal lp = makeAddr("lp_honest_base");
    address internal buyer = makeAddr("buyer_honest");
    address internal probe = makeAddr("lp_honest_probe");

    uint256 internal blockNo;
    Types.RateConvention internal conv = Types.RateConvention.Cumulative;

    function _convName() internal view returns (string memory) {
        if (conv == Types.RateConvention.SpotRate) return "SpotRate";
        if (conv == Types.RateConvention.SpotCompoundRate) return "SpotCompound";
        return "Cumulative";
    }

    /// @dev The optimizer caches block.number within a call frame, so vm.roll(block.number + 1)
    ///      can re-set the SAME height (observed: two roll(2) calls) — keep an explicit counter
    ///      (same pattern as the hardcoded-SETUP warp anchor).
    function _rollNext() internal {
        blockNo += 1;
        vm.roll(blockNo);
    }

    function _fund(address a, uint256 amt) internal {
        token.mint(a, amt);
        vm.prank(a);
        token.approve(address(swapCore), type(uint256).max);
    }

    function _seed(uint64 leverage) internal {
        vm.warp(SETUP);
        blockNo = block.number;
        refO = new MockOracle();
        fixedO = new MockOracle();
        floatO = new MockOracle();
        curFloat = FLOAT_RATE;
        refO.setValue(FLOAT_RATE);
        fixedO.setValue(FLOAT_RATE);
        floatO.setValue(FLOAT_RATE);
        // E613: the BUY_FIXED slot attests compounded on Cumulative only (Spot conventions
        // require a simple quote — the mock's default).
        if (conv == Types.RateConvention.Cumulative) fixedO.setCompoundedQuote(true);
        (mkt,) = swapCore.createMarket(
            address(refO), address(fixedO), address(floatO), address(token),
            leverage, term, 0.01e18, 0.7e18, 0, true, 0, 0.05e18, numBuckets, bucketInterval,
            address(0), address(0), false, 1,
            conv, 0, false, address(0), type(uint256).max, type(uint256).max
        );
        _fund(buyer, 100_000_000e6);
        _fund(lp, lpSupply);
        vm.prank(lp);
        swapCore.supplyCollateral(mkt, lpSupply, lp, 0);
        delete ssIds;
        delete ssExp;
        ssSettled = 0;
    }

    bytes32[] internal ssIds;
    uint256[] internal ssExp;
    uint256 internal ssSettled; // FIFO pointer: entry order == expiry order

    function _buy(int256 rate) internal {
        fixedO.setValue(rate);
        floatO.setValue(rate);
        vm.prank(buyer);
        bytes32 id = swapCore.buySwap(mkt, notionalAmt, buyer, type(int256).max, type(uint256).max, type(uint256).max);
        ssIds.push(id);
        ssExp.push(block.timestamp + term);
    }

    /// @dev Settle every matured swap (E415 blocks LP ops while expired-unsettled swaps remain).
    function _settleExpired() internal {
        uint256 n = ssIds.length;
        uint256 cnt;
        while (ssSettled + cnt < n && ssExp[ssSettled + cnt] <= block.timestamp) cnt++;
        if (cnt == 0) return;
        bytes32[] memory due = new bytes32[](cnt);
        for (uint256 i = 0; i < cnt; i++) due[i] = ssIds[ssSettled + i];
        swapCore.makePayment(due);
        ssSettled += cnt;
    }

    /// @dev ~25th / 75th percentile of each netting band, and its center — realistic dispersion.
    function _bandRates() internal pure returns (int256[6] memory loR, int256[6] memory hiR, int256[6] memory midR) {
        loR = [int256(0.0170e18), 0.0258e18, 0.0391e18, 0.0595e18, 0.0904e18, 0.1374e18];
        hiR = [int256(0.0209e18), 0.0317e18, 0.0481e18, 0.0732e18, 0.1111e18, 0.1691e18];
        midR = [int256(0.0189e18), 0.0287e18, 0.0436e18, 0.0663e18, 0.1008e18, 0.1533e18];
    }

    /// @dev dispersed=false is the CALM CONTROL: identical band/NAV structure, window-0 members at
    ///      the band center +/- 0.0002 (degenerate boxes). The control's spread is the protocol's
    ///      deliberate mint/burn basis asymmetry (deferral); dispersed-minus-control isolates the
    ///      dispersion-attributable tax.
    function _fill(bool dispersed) internal {
        _fillSides(dispersed, dispersed);
    }

    /// @dev Side-split fill: bands 1-3 (array idx 0-2, at/below the 5% float — buyers WINNING,
    ///      pool-side loss path) and bands 4-6 (idx 3-5, above float — buyers LOSING, buyer-cap
    ///      gain path) get dispersion independently; the calm side sits at band centers.
    function _fillSides(bool dispBelow, bool dispAbove) internal {
        _fillMask(dispBelow ? 0x07 : 0x00 | (dispAbove ? 0x38 : 0x00));
    }

    /// @dev mask bit b => band array index b gets dispersion; calm centers otherwise.
    function _fillMask(uint256 mask) internal {
        (int256[6] memory loR, int256[6] memory hiR, int256[6] memory midR) = _bandRates();
        vm.warp(SETUP + 100);
        swapCore.updateMarketRateIndex(mkt);
        for (uint256 b = 0; b < 6; b++) {
            bool d = (mask >> b) & 1 == 1;
            _buy(d ? loR[b] : midR[b] - 0.0002e18);
        }
        vm.warp(SETUP + 200);
        for (uint256 b = 0; b < 6; b++) {
            bool d = (mask >> b) & 1 == 1;
            _buy(d ? hiR[b] : midR[b] + 0.0002e18);
        }
        vm.warp(SETUP + 16 * DAY); // entry window 1 (BI = 15d)
        swapCore.updateMarketRateIndex(mkt);
        for (uint256 b = 0; b < 6; b++) _buy(midR[b]);
        fixedO.setValue(curFloat); // valuation-time tenor rate = the floating environment
    }

    function _logBps(string memory tag, int256 num, int256 den) internal pure {
        int256 bps = (num * 10_000) / den;
        if (bps >= 0) console.log(tag, uint256(bps));
        else console.log(string.concat(tag, " -"), uint256(-bps));
    }

    function _probeAt(uint256 d) internal returns (uint256 mintP, uint256 fairP, uint256 burnP) {
        return _probeAtOffset(d * DAY);
    }

    /// @dev The probe at SETUP + `offset` seconds, for books whose cycle is not a whole number of days.
    function _probeAtOffset(uint256 offset) internal returns (uint256 mintP, uint256 fairP, uint256 burnP) {
        uint256 d = offset / DAY;
        vm.warp(SETUP + offset);
        _rollNext(); // E413: warp does not advance blocks; separate from the prior probe's withdraw
        swapCore.updateMarketRateIndex(mkt);
        _settleExpired();
        fairP = swapCore.getPoolSharePrice(mkt);
        burnP = swapCore.getPoolBurnPrice(mkt);
        bool bound = swapCore.anyBucketCapBinds(mkt);

        _fund(probe, PROBE_DEPOSIT);
        vm.prank(probe);
        swapCore.supplyCollateral(mkt, PROBE_DEPOSIT, probe, 0);
        uint256 sh = swapCore.getLpPosition(mkt, probe).shares;
        mintP = (PROBE_DEPOSIT * 1e18) / sh;

        vm.warp(SETUP + offset + DAY); // clears the 12h vest window + 1-block lock
        _rollNext();
        swapCore.updateMarketRateIndex(mkt);
        uint256 b0 = token.balanceOf(probe);
        vm.prank(probe);
        swapCore.withdrawCollateral(mkt, type(uint256).max, probe, probe, 0, 0);
        uint256 out = token.balanceOf(probe) - b0;

        console.log("day:", d, " capBinds:", bound);
        console.log("  mint(wad):", mintP);
        console.log("  fair(wad):", fairP);
        console.log("  burn(wad):", burnP);
        _logBps("  mintPremium(bps of fair):", int256(mintP) - int256(fairP), int256(fairP));
        _logBps("  burnDiscount(bps of fair):", int256(fairP) - int256(burnP), int256(fairP));
        _logBps("  totalSpread(bps of fair):", int256(mintP) - int256(burnP), int256(fairP));
        _logBps("  REALIZED 1-day roundTripCost(bps of deposit):", int256(PROBE_DEPOSIT) - int256(out), int256(PROBE_DEPOSIT));
        console.log("");
    }

    function _run(uint64 lev, bool dispersed) internal {
        _seed(lev);
        _fill(dispersed);
        console.log(string.concat("==== honest-LP round trip, ", _convName(), " BUY_FIXED, 6 netting bands x 2 windows"));
        console.log("     leverage(wad):", uint256(lev), dispersed ? " book: DISPERSED (quartile rates)" : " book: CALM CONTROL (band centers)");
        (uint256 shares, uint256 coll,) = swapCore.getPoolMetrics(mkt);
        console.log("  pool totalShares:", shares, " totalCollateral(6dp):", coll);
        uint256[9] memory grid = [uint256(18), 30, 45, 60, 70, 75, 80, 85, 88];
        for (uint256 i = 0; i < grid.length; i++) _probeAt(grid[i]);
    }

    /// @dev One tranche = the window-0 shape of _fill: 2 members per band (quartiles when
    ///      dispersed, center +/- 0.0002 when calm) = 12 swaps.
    function _buyTranche(uint256 baseTs, bool dispersed) internal {
        (int256[6] memory loR, int256[6] memory hiR, int256[6] memory midR) = _bandRates();
        vm.warp(baseTs + 100);
        swapCore.updateMarketRateIndex(mkt);
        for (uint256 b = 0; b < 6; b++) _buy(dispersed ? loR[b] : midR[b] - 0.0002e18);
        vm.warp(baseTs + 200);
        for (uint256 b = 0; b < 6; b++) _buy(dispersed ? hiR[b] : midR[b] + 0.0002e18);
        fixedO.setValue(curFloat); // valuation-time tenor rate = the floating environment
    }

    /// @dev STEADY STATE: a tranche every 15d window (days 0..120), swaps settled as they mature,
    ///      probes once the age mixture is full (days 92-122, staggered within the window cycle).
    ///      Events interleaved in time order; buys never coincide with an unsettled expiry.
    function _runSteady(uint64 lev, bool dispersed) internal {
        notionalAmt = 40_000e6;
        lpSupply = 60_000e6;
        _seed(lev);
        console.log(string.concat("==== STEADY-STATE honest-LP round trip (", _convName(), "), tranche per window, 6 netting bands"));
        console.log("     leverage(wad):", uint256(lev), dispersed ? " book: DISPERSED (quartile rates)" : " book: CALM CONTROL (band centers)");
        for (uint256 k = 0; k <= 6; k++) _buyTranche(SETUP + k * 15 * DAY, dispersed);
        _probeAt(92); // settles tranche 0
        _probeAt(100);
        _buyTranche(SETUP + 105 * DAY, dispersed);
        _probeAt(107); // settles tranche 1
        _probeAt(115);
        _buyTranche(SETUP + 120 * DAY, dispersed);
        _probeAt(122); // settles tranche 2
    }

    /// @dev Pool-side hypothesis discriminator: pre-onset (2x binds ~day 66; grid stops at 60),
    ///      disperse ONLY one side of the float and see which side carries the tax.
    function _runSplit(bool dispBelow, bool dispAbove, string memory label) internal {
        notionalAmt = 150_000e6;
        lpSupply = 50_000e6;
        _seed(2e18);
        _fillSides(dispBelow, dispAbove);
        console.log(string.concat("==== SIDE-SPLIT honest-LP probe (", _convName(), "), 2x, pre-onset; "), label);
        uint256[4] memory grid = [uint256(18), 30, 45, 60];
        for (uint256 i = 0; i < grid.length; i++) _probeAt(grid[i]);
    }

    function _runMask(uint256 mask, string memory label) internal {
        notionalAmt = 150_000e6;
        lpSupply = 50_000e6;
        _seed(2e18);
        _fillMask(mask);
        console.log(string.concat("==== SIDE-SPLIT honest-LP probe (", _convName(), "), 2x, pre-onset; "), label);
        uint256[4] memory grid = [uint256(18), 30, 45, 60];
        for (uint256 i = 0; i < grid.length; i++) _probeAt(grid[i]);
    }

    // ── Float-path support ───────────────────────────────────────────────────────────────────
    //
    // The fair-bind thresholds are FLOAT-KEYED (buyer-side r > float*lev/(lev-1), pool-side
    // r < float*lev/(lev+1)), so a moving float repopulates the cap-bound set MID-LIFE. Steps
    // are exact piecewise-constant on all three conventions: the mock's Cumulative projection
    // is re-anchored at the step (setValue alone rewrites the whole elapsed window
    // retroactively) and the market index is updated BEFORE the switch (Spot CRT accrues the
    // elapsed window at the pre-step rate).

    /// @dev Step the floating environment to `r` at the current (already-warped) instant.
    function _setFloat(int256 r) internal {
        (uint256 idx,) = refO.getCumulativeIndex();
        refO.setCumulativeIndex(idx); // re-anchor the projection at the pre-step accrual
        swapCore.updateMarketRateIndex(mkt); // accrue the pre-step window (exact for Spot CRT)
        refO.setValue(r);
        fixedO.setValue(r); // valuation-time tenor rate follows the environment
        floatO.setValue(r);
        curFloat = r;
        if (r >= 0) console.log("  >> float step ->", uint256(r));
        else console.log("  >> float step -> -", uint256(-r));
    }

    /// @dev Single-tranche book, one float step at day 45: baseline probes 18/30/42, then 48-85.
    function _runShock(uint64 lev, bool dispersed, int256 postRate, string memory label) internal {
        notionalAmt = 150_000e6;
        lpSupply = 50_000e6;
        _seed(lev);
        _fill(dispersed);
        console.log(string.concat("==== FLOAT-SHOCK honest-LP probe (", _convName(), "); "), label);
        console.log("     leverage(wad):", uint256(lev), dispersed ? " book: DISPERSED (quartile rates)" : " book: CALM CONTROL (band centers)");
        _probeAt(18);
        _probeAt(30);
        _probeAt(42);
        vm.warp(SETUP + 45 * DAY);
        _rollNext();
        _setFloat(postRate);
        _probeAt(48);
        _probeAt(55);
        _probeAt(65);
        _probeAt(75);
        _probeAt(85);
    }

    /// @dev Single-tranche book, gradual drift: five `stepWad` steps at days 30/40/50/60/70
    ///      (5% -> 5% + 5*stepWad), probing 3 days after each step.
    function _runTrend(uint64 lev, bool dispersed, int256 stepWad, string memory label) internal {
        notionalAmt = 150_000e6;
        lpSupply = 50_000e6;
        _seed(lev);
        _fill(dispersed);
        console.log(string.concat("==== FLOAT-TREND honest-LP probe (", _convName(), "); "), label);
        console.log("     leverage(wad):", uint256(lev), dispersed ? " book: DISPERSED (quartile rates)" : " book: CALM CONTROL (band centers)");
        _probeAt(18);
        _probeAt(27);
        for (uint256 k = 0; k < 5; k++) {
            vm.warp(SETUP + (30 + 10 * k) * DAY);
            _rollNext();
            _setFloat(curFloat + stepWad);
            _probeAt(33 + 10 * k);
        }
        _probeAt(80);
        _probeAt(85);
    }

    /// @dev STEADY-STATE book (the _runSteady tranche machine) with one float step at day 96,
    ///      once the age mixture is full. Post-step tranches keep the same band-rate
    ///      composition — the rolling book is held fixed so the schedule isolates the path.
    function _runSteadyShock(uint64 lev, bool dispersed, int256 postRate) internal {
        notionalAmt = 40_000e6;
        lpSupply = 60_000e6;
        _seed(lev);
        console.log(string.concat("==== STEADY-STATE FLOAT-SHOCK honest-LP (", _convName(), "), step at day 96"));
        console.log("     leverage(wad):", uint256(lev), dispersed ? " book: DISPERSED (quartile rates)" : " book: CALM CONTROL (band centers)");
        for (uint256 k = 0; k <= 6; k++) _buyTranche(SETUP + k * 15 * DAY, dispersed);
        _probeAt(92); // settles tranche 0
        _probeAt(94);
        vm.warp(SETUP + 96 * DAY);
        _rollNext();
        _setFloat(postRate);
        _probeAt(98);
        _buyTranche(SETUP + 105 * DAY, dispersed);
        _probeAt(107); // settles tranche 1
        _probeAt(115);
        _buyTranche(SETUP + 120 * DAY, dispersed);
        _probeAt(122); // settles tranche 2
    }

    // ── Liquidation-keeper support ───────────────────────────────────────────────────────────

    address internal keeper = makeAddr("keeper_liq");
    uint256 internal liqCount; // cumulative liquidations executed in the current run
    bool internal liqQuiet; // suppress sweep logs (console output survives state reverts)

    /// @dev Liquidate every currently-liquidatable open swap (E507 = not due, skipped).
    function _liquidateDue() internal returns (uint256 n) {
        for (uint256 i = ssSettled; i < ssIds.length; i++) {
            vm.prank(keeper);
            try swapCore.liquidateSwap(ssIds[i]) {
                n++;
            } catch {}
        }
        if (n > 0 && !liqQuiet) {
            liqCount += n;
            console.log("  >> keeper liquidated:", n, " cumulative:", liqCount);
        }
    }

    /// @dev Count liquidatable swaps without mutating (snapshot + sweep + revert).
    function _liquidatableCount() internal returns (uint256 n) {
        uint256 snap = vm.snapshotState();
        liqQuiet = true;
        n = _liquidateDue();
        liqQuiet = false;
        vm.revertToState(snap);
    }

    function _runLiqBook(uint64 lev, bool dispersed, uint256 sweepEvery, int256 postRate, string memory label) internal {
        notionalAmt = 150_000e6;
        lpSupply = 50_000e6;
        _seed(lev);
        _fill(dispersed);
        liqCount = 0;
        console.log(string.concat("==== LIQUIDATION-BOOK honest-LP probe (", _convName(), "); "), label);
        console.log("     leverage(wad):", uint256(lev), dispersed ? " book: DISPERSED (quartile rates)" : " book: CALM CONTROL (band centers)");
        _probeAt(18);
        _probeAt(30);
        _probeAt(42);
        vm.warp(SETUP + 45 * DAY);
        _rollNext();
        _setFloat(postRate);
        for (uint256 d = 46; d <= 85; d++) {
            vm.warp(SETUP + d * DAY);
            _rollNext();
            if (sweepEvery != 0 && (d - 46) % sweepEvery == 0) _liquidateDue();
            if (d == 48 || d == 55 || d == 65 || d == 75 || d == 85) {
                console.log("  liquidatable now:", _liquidatableCount());
                _probeAt(d);
            }
        }
    }
}
