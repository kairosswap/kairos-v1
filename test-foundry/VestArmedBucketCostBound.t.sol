// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title VestArmedBucketCostBoundTest
/// @notice Bounds the cost of the H-06 homogeneity gate's departed-oldest FALSE positive
///         (ghost-corner-findings.md R4). The gate (PoolInternalsLib.vestSettlementJump) reads
///         `minEntryTime + swapTerm <= now`, and `minEntryTime` is a min-over-ever-added lifted
///         only by certifiedBoxTighten's Samuelson bound. In a whale+minnow survivor set the
///         notional ratio √((N−nMin)/nMin) inflates that bound's half-width, so after the oldest
///         member DEPARTS the certifier may fail to lift `minEntryTime` past the departed member's
///         entry time — leaving the gate armed on a bucket whose live survivors have NOT matured.
///
///         Unlike VestMixedMaturityBucket (which pins TRUE positives — a survivor really matured),
///         this file first establishes the FALSE positive is reachable end-to-end, then measures
///         and bounds the damage: per-event over-reserve is bounded by the exiting swap's backing
///         and fully drips back, so the concern is aggregate depression, not permanent loss.
///
///         MEASURED (this fixture: 2M-notional exit, 20M pool, 1× leverage): the armed false
///         positive reserves ~41,232 USDC against ~165 USDC on the exact path — a ~250× step,
///         ~0.2% of pool value depressed per event, capped at (exiting swap's collateral + pool
///         backing) and fully reversed by the swap's original expiry. Aggregate depression on a
///         churned armed bucket scales linearly with exit rate × per-event cap × canceled term;
///         no single event is unbounded and none is permanent. This is the cost input for the
///         R4 accept-vs-queue-gate decision.
contract VestArmedBucketCostBoundTest is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt;
    address internal buyer4;

    uint64 internal constant LEV = 1e18;
    uint32 internal constant TERM = 90 days;
    uint32 internal constant INTERVAL = 15 days;
    uint8 internal constant NBUCKETS = 11; // 11*15=165d >= 90d+15d (E705); 15*6=90d >= 90d (E729)
    uint256 internal constant LP_AMT = 20_000_000e6; // deep pool: conservative reserve never clamps
    uint256 internal constant WHALE = 2_000_000e6;
    uint256 internal constant MINNOW = 1_000e6; // tiny survivor → huge √ratio in the certifier
    int256 internal constant RATE = 0.05e18; // flat throughout: isolate the gate, not a rate move

    uint256 internal constant BASE = 1_000 * uint256(INTERVAL);

    function setUp() public override {
        super.setUp();

        buyer4 = makeAddr("buyer4");
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();

        refO.setValue(RATE);
        baseO.setValue(RATE);
        baseO.setCompoundedQuote(true);
        floatBaseO.setValue(RATE);
        rpO.setValue(0);

        (mkt, ) = swapCore.createMarket(
            address(refO),
            address(baseO),
            address(floatBaseO),
            address(token),
            LEV,
            TERM,
            0.01e18,
            0.7e18,
            0.05e18,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            NBUCKETS,
            INTERVAL,
            address(rpO),
            address(rpO),
            false,
            1,
            Types.RateConvention.Cumulative,
            address(0),
            0,
            type(uint256).max
        );

        vm.warp(BASE);
        swapCore.updateMarketRateIndex(mkt);
        _supplyCollateral(lp1, mkt, LP_AMT);
    }

    function _exitEarly(bytes32 swapId, address buyer) internal {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer);
        swapCore.exitSwapEarly(reqs, buyer);
    }

    /// Locate the single occupied bucket and return its id + a copy.
    function _theBucket(bytes32 marketId) internal view returns (uint256 id, Types.Bucket memory b) {
        uint256 occupied;
        for (uint256 i = 0; i < uint256(NBUCKETS) * 9; i++) {
            Types.Bucket memory cand = _bucketAt(marketId, i);
            if (cand.lpNotional > 0) {
                occupied++;
                id = i;
                b = cand;
            }
        }
        assertEq(occupied, 1, "expected exactly one occupied bucket");
    }

    /// PROBE: is the departed-oldest false arm reachable end-to-end? Ghost G at t0, then whale W and
    /// minnow M a few days later (same interval, same band → same bucket). Exit G. The certifier runs
    /// on {W, M}; the minnow's tiny notional inflates √((N−nMin)/nMin), so minEntryTime should stay
    /// pinned near t0 even though both survivors entered later. If it lifts, R4 is not reachable in
    /// this shape and the assertion message will say so.
    function test_probe_departedOldestPinsMinEntryTime() public {
        bytes32 g = _buySwap(buyer1, mkt, WHALE); // G: entry BASE (sets minEntryTime = BASE)
        _advanceTime(2 days);
        _buySwap(buyer2, mkt, WHALE); // W: entry BASE+2d
        _advanceTime(2 days);
        _buySwap(buyer3, mkt, MINNOW); // M: entry BASE+4d (tiny)

        (, Types.Bucket memory before) = _theBucket(mkt);
        assertEq(uint256(before.minEntryTime), BASE, "minEntryTime should start at G's entry");
        assertEq(before.memberCount, 3, "three co-located members expected");

        // Exit G at mid-life (well pre-maturity) → certifier runs on survivors {W, M}.
        vm.warp(BASE + 10 days);
        swapCore.updateMarketRateIndex(mkt);
        _exitEarly(g, buyer1);

        (, Types.Bucket memory after_) = _theBucket(mkt);
        emit log_named_uint("minEntryTime after G exit", uint256(after_.minEntryTime));
        emit log_named_uint("true survivor min entry (W)", BASE + 2 days);
        // Reachability check: the ghost pins minEntryTime strictly below the true survivor minimum.
        assertLt(
            uint256(after_.minEntryTime),
            BASE + 2 days,
            "certifier lifted minEntryTime past the ghost -> R4 false arm NOT reachable in this shape"
        );
    }

    /// Build the armed book: ghost G at BASE, exit target W at BASE+2d, surviving whale W2 at BASE+4d,
    /// minnow M at BASE+6d, then exit G at BASE+10d so its own vest reserve fully drips by BASE+90d
    /// (remainingTerm 80d ⇒ dripEnd BASE+90d). Returns W's id. The gate reads the POST-removal survivor
    /// bucket, so W2 must survive alongside M — a lone minnow would let the certifier lift minEntryTime
    /// to its real entry. With {W2, M} remaining, the minnow keeps √((N−nMin)/nMin) huge and the pin
    /// holds at BASE. After this helper, minEntryTime is ghost-pinned at BASE.
    function _armBook() internal returns (bytes32 w) {
        bytes32 g = _buySwap(buyer1, mkt, WHALE); // G: entry BASE (the ghost)
        _advanceTime(2 days);
        w = _buySwap(buyer2, mkt, WHALE); // W: entry BASE+2d, expiry BASE+92d (exit target)
        _advanceTime(2 days);
        _buySwap(buyer3, mkt, WHALE); // W2: entry BASE+4d, expiry BASE+94d (survives W's exit)
        _advanceTime(2 days);
        _buySwap(buyer4, mkt, MINNOW); // M: entry BASE+6d, expiry BASE+96d (keeps the pin)
        vm.warp(BASE + 10 days);
        swapCore.updateMarketRateIndex(mkt);
        _exitEarly(g, buyer1);
    }

    /// The FALSE-positive over-reserve: in the window [BASE+90d, BASE+92d) the ghost-pinned gate is
    /// armed but NO survivor has matured (W matures BASE+92d, M BASE+94d). Exiting W there books the
    /// conservative floor; the control book (no ghost, gate not armed) books the exact marginal. The
    /// difference is the griefing cost, bounded per event by W's seized collateral + pool backing.
    function test_falseArm_overReservesVsControl() public {
        uint256 clean = vm.snapshotState();

        // ── Armed arm ──
        bytes32 w = _armBook();
        (, Types.Bucket memory armedB) = _theBucket(mkt);
        assertEq(uint256(armedB.minEntryTime), BASE, "ghost pin lost");

        // Exit W at BASE+91d: gate armed (BASE+90d <= now) but W (expiry BASE+92d) and M (BASE+94d)
        // are both still live — a genuine false positive, not VestMixedMaturityBucket's true positive.
        vm.warp(BASE + 91 days);
        swapCore.updateMarketRateIndex(mkt);
        // G's own early-exit reserve (dripEnd BASE+90d) has fully dripped, so the baseline is clean
        // and reserveArmed below is W's booking alone.
        assertEq(swapCore.vestingOutstanding(mkt), 0, "G's reserve should have fully dripped by BASE+91d");
        assertGt(BASE + 92 days, block.timestamp, "W must still be pre-maturity (false positive)");
        (uint256 wCol, , uint256 wBacking, ) = _getSwapState(w);
        _exitEarly(w, buyer2);
        uint256 reserveArmed = swapCore.vestingOutstanding(mkt);

        vm.revertToState(clean);

        // ── Control arm: identical W, W2, M timing, NO ghost ⇒ minEntryTime = W's real entry (BASE+2d)
        //    ⇒ the same exit at the same instant is NOT armed. Only the 2-day-earlier ghost differs. ──
        _advanceTime(2 days);
        bytes32 wc = _buySwap(buyer2, mkt, WHALE); // W: entry BASE+2d
        _advanceTime(2 days);
        _buySwap(buyer3, mkt, WHALE); // W2: entry BASE+4d
        _advanceTime(2 days);
        _buySwap(buyer4, mkt, MINNOW); // M: entry BASE+6d
        (, Types.Bucket memory ctrlB) = _theBucket(mkt);
        assertEq(uint256(ctrlB.minEntryTime), BASE + 2 days, "control minEntryTime should be W's entry");

        vm.warp(BASE + 91 days);
        swapCore.updateMarketRateIndex(mkt);
        _exitEarly(wc, buyer2);
        uint256 reserveControl = swapCore.vestingOutstanding(mkt);

        emit log_named_uint("reserve (armed, false positive)", reserveArmed);
        emit log_named_uint("reserve (control, exact)", reserveControl);
        emit log_named_uint("false-positive over-reserve", reserveArmed - reserveControl);
        emit log_named_uint("W pool backing", wBacking);

        // The false arm over-reserves materially vs the exact path...
        assertGt(reserveArmed, reserveControl, "gate did not falsely route to the conservative reserve");
        assertGt(reserveArmed - reserveControl, wBacking / 2, "over-reserve implausibly small for a false arm");
        // ...but the per-event cost is bounded by what the exiting swap actually posted (seized
        // collateral + pool backing) — the conservative floor can never withhold more than that.
        assertLe(reserveArmed, wCol + wBacking, "per-event over-reserve exceeded the exiting swap's own funds");
    }

    /// The false-positive over-reserve is TEMPORARY: it drips linearly to zero over W's canceled
    /// remaining term and fully self-heals by W's original expiry. This is why the finding is
    /// bounded griefing (aggregate depression across many exits), not permanent value loss — each
    /// event's depression is capped and reverses on its own schedule.
    function test_falseArm_overReserveDripsBack() public {
        bytes32 w = _armBook();

        // Exit W at BASE+91d ⇒ elapsed 89d ⇒ remainingTerm 1d ⇒ dripEnd = BASE+92d (W's expiry).
        uint256 exitTs = BASE + 91 days;
        vm.warp(exitTs);
        swapCore.updateMarketRateIndex(mkt);
        _exitEarly(w, buyer2);

        uint256 reserveAtExit = swapCore.vestingOutstanding(mkt);
        assertGt(reserveAtExit, 0, "false-arm reserve should engage at exit");

        // Halfway through the 1d canceled term: strictly decaying, not yet zero.
        vm.warp(exitTs + 12 hours);
        uint256 reserveMid = swapCore.vestingOutstanding(mkt);
        assertGt(reserveMid, 0, "reserve should not have fully dripped at the midpoint");
        assertLt(reserveMid, reserveAtExit, "reserve should be decaying");

        // At W's original expiry the false-positive depression has fully reversed.
        vm.warp(exitTs + 1 days);
        assertEq(swapCore.vestingOutstanding(mkt), 0, "false-arm over-reserve must fully drip back by W's expiry");
    }
}
