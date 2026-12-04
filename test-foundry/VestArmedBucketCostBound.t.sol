// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title VestArmedBucketCostBoundTest
/// @notice Bounds the cost of the H-06 homogeneity gate's departed-oldest FALSE positive
///         (ghost-corner-findings.md R4). The gate (PoolInternalsLib.vestSettlementJump) reads
///         `minEntryTime + swapTerm <= now`, and `minEntryTime` is a min-over-ever-added lifted
///         only by certifiedBoxTighten's Samuelson bound σ_t·√((N−nMin)/nMin). In a whale+minnow
///         survivor set that product is ≈ the whale-to-minnow entry GAP (σ_t ≈ √p·gap, √ratio ≈
///         1/√p), so after the oldest member DEPARTS the certifier can lift `minEntryTime` only to
///         about (whale entry − gap): a ghost that led the whales by LESS than the gap keeps the
///         gate armed on a bucket whose live survivors have NOT matured.
///
///         Unlike VestMixedMaturityBucket (which pins TRUE positives — a survivor really matured),
///         this file establishes that the FALSE positive is reachable end-to-end, pins the
///         reachability EDGE (a ghost leading by more than the gap is certified away, so the
///         certifier — not the ghost — sets the bound), and then pins that an armed ghost no longer
///         reaches the conservative floor. The book sits at an epoch-scale anchor so the entry-time
///         axis is certified from production-magnitude timestamps.
///
///         The box half of the gate is unfixable from bucket aggregates: buckets hold no member list,
///         so a departed member's entry time cannot be recovered after the fact, and a fixed-depth
///         tracker only raises the arming price by one dust swap per level. The gate instead takes a
///         second, independent conjunct from expiryQueue, which does not go stale — entry order is
///         expiry order under a shared swapTerm, and settlement advances the pointer past departed
///         members, so an unmatured queue head proves no bucket holds a matured bystander.
///
///         MEASURED (this fixture: 2M-notional exit, 20M pool, 1× leverage). Before the queue
///         conjunct the armed book reserved ~41,300 USDC against ~165 USDC on the exact path — a
///         ~250× step, ~0.2% of pool value per event. It now reserves ~165.36 USDC against ~165.27,
///         a ~0.09 USDC spread that is exact-mark rounding rather than a floor. test_probe_ below
///         still pins that the ghost pin itself remains reachable, so this is a fixed gate, not a
///         fixture that stopped arming.
///
///         Residual: the queue conjunct is market-wide, so a bucket whose own members are all
///         pre-maturity still routes to the floor while some OTHER bucket holds a matured-unsettled
///         member (reachable only via liquidation — early exit refuses E415). Pinned as documented
///         behaviour in VestMixedMaturityBucket.test_LiquidationFloors_WhenMaturedHeadIsInAnotherBucket.
///         Narrowing it to a per-bucket signal needs the queue walk, not a wider box.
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

    uint256 internal constant BASE = 1_000 * uint256(INTERVAL); // epoch-scale (1.296e9)

    // Armed book geometry (offsets from BASE). The certified lower bound after the oldest member
    // departs is ≈ W2 − (M − W2) = BASE − 1d, so the ghost at BASE pins with a day to spare; the
    // no-ghost control's minEntryTime is W's own entry, one day past the ghost.
    uint256 internal constant W_DT = 1 days; // exit target
    uint256 internal constant W2_DT = 2 days; // surviving whale
    uint256 internal constant M_DT = 5 days; // surviving minnow (3d gap keeps the pin)
    uint256 internal constant G_EXIT_DT = 10 days; // ghost's own reserve drips out by BASE+90d
    /// Exit W half a day before its own maturity: the gate (BASE + 90d) is armed, W (BASE+91d),
    /// W2 (BASE+92d) and M (BASE+95d) are all still live — a genuine false positive.
    uint256 internal constant W_EXIT_DT = 90 days + 12 hours;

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
            0, // buyRateLimitWad
            false, // capEarlyExitGain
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

    /// PROBE: is the departed-oldest false arm reachable end-to-end? Ghost G at t0, whale W a day
    /// later and minnow M three days after that (same interval, same band → same bucket). Exit G.
    /// The certifier runs on {W, M}: the minnow's tiny notional makes σ_t·√ratio ≈ the W→M gap
    /// (3 days), so the certified lower bound sits ~2 days BELOW t0 and minEntryTime stays pinned
    /// at t0 even though both survivors entered later. If it lifts, R4 is not reachable in this
    /// shape and the assertion message will say so.
    function test_probe_departedOldestPinsMinEntryTime() public {
        bytes32 g = _buySwap(buyer1, mkt, WHALE); // G: entry BASE (sets minEntryTime = BASE)
        _advanceTime(1 days);
        _buySwap(buyer2, mkt, WHALE); // W: entry BASE+1d
        _advanceTime(3 days);
        _buySwap(buyer3, mkt, MINNOW); // M: entry BASE+4d (tiny)

        (, Types.Bucket memory before) = _theBucket(mkt);
        assertEq(uint256(before.minEntryTime), BASE, "minEntryTime should start at G's entry");
        assertEq(before.memberCount, 3, "three co-located members expected");

        // Exit G at mid-life (well pre-maturity) → certifier runs on survivors {W, M}.
        vm.warp(BASE + G_EXIT_DT);
        swapCore.updateMarketRateIndex(mkt);
        _exitEarly(g, buyer1);

        (, Types.Bucket memory after_) = _theBucket(mkt);
        emit log_named_uint("minEntryTime after G exit", uint256(after_.minEntryTime));
        emit log_named_uint("true survivor min entry (W)", BASE + 1 days);
        // Reachability check: the ghost pins minEntryTime strictly below the true survivor minimum.
        assertLt(
            uint256(after_.minEntryTime),
            BASE + 1 days,
            "certifier lifted minEntryTime past the ghost -> R4 false arm NOT reachable in this shape"
        );
    }

    /// Build the armed book: ghost G at BASE, exit target W at BASE+1d, surviving whale W2 at
    /// BASE+2d, minnow M at BASE+5d, then exit G at BASE+10d so its own vest reserve fully drips by
    /// BASE+90d (remainingTerm 80d ⇒ dripEnd BASE+90d). Returns W's id. The gate reads the
    /// POST-removal survivor bucket, so W2 must survive alongside M — a lone minnow would let the
    /// certifier collapse the box to its real entry. With {W2, M} remaining the certified lower
    /// bound is ≈ W2 − 3d = BASE − 1d, so the pin holds at BASE. After this helper, minEntryTime is
    /// ghost-pinned at BASE.
    function _armBook() internal returns (bytes32 w) {
        bytes32 g = _buySwap(buyer1, mkt, WHALE); // G: entry BASE (the ghost)
        vm.warp(BASE + W_DT);
        w = _buySwap(buyer2, mkt, WHALE); // W: entry BASE+1d, expiry BASE+91d (exit target)
        vm.warp(BASE + W2_DT);
        _buySwap(buyer3, mkt, WHALE); // W2: entry BASE+2d, expiry BASE+92d (survives W's exit)
        vm.warp(BASE + M_DT);
        _buySwap(buyer4, mkt, MINNOW); // M: entry BASE+5d, expiry BASE+95d (keeps the pin)
        vm.warp(BASE + G_EXIT_DT);
        swapCore.updateMarketRateIndex(mkt);
        _exitEarly(g, buyer1);
    }

    /// The ghost pin no longer reaches the conservative floor. In the window [BASE+90d, BASE+91d) the
    /// box-derived half of the homogeneity gate still reads armed — the pin is asserted below, so this
    /// is not a fixture that quietly stopped arming — but NO survivor has matured (W matures BASE+91d,
    /// W2 BASE+92d, M BASE+95d) and no swap anywhere in the market is expired-unsettled. The
    /// queue-derived conjunct (vestSettlementJump's ctx.marketHasExpiredUnsettled) therefore vetoes the
    /// stale box, and the exit books the exact marginal instead of realizedNavChange +
    /// originalPoolBacking. Pinned against a ghost-free control book that runs the same W/W2/M timing
    /// and exits at the same instant: the two must now agree to within rounding, where the floor would
    /// have differed by ~W's pool backing.
    function test_ghostPinnedBucket_DoesNotRouteToConservativeFloor() public {
        uint256 clean = vm.snapshotState();

        // ── Armed arm ──
        bytes32 w = _armBook();
        (, Types.Bucket memory armedB) = _theBucket(mkt);
        assertEq(uint256(armedB.minEntryTime), BASE, "ghost pin lost");

        vm.warp(BASE + W_EXIT_DT);
        swapCore.updateMarketRateIndex(mkt);
        // G's own early-exit reserve (dripEnd BASE+90d) has fully dripped, so the baseline is clean
        // and reserveArmed below is W's booking alone.
        assertEq(swapCore.vestingOutstanding(mkt), 0, "G's reserve should have fully dripped");
        assertGt(BASE + W_DT + TERM, block.timestamp, "W must still be pre-maturity (false positive)");
        (uint256 wCol, , uint256 wBacking, ) = _getSwapState(w);
        _exitEarly(w, buyer2);
        uint256 reserveArmed = swapCore.vestingOutstanding(mkt);

        vm.revertToState(clean);

        // ── Control arm: identical W, W2, M timing, NO ghost ⇒ minEntryTime = W's real entry (BASE+1d)
        //    ⇒ the same exit at the same instant is NOT armed. Only the 1-day-earlier ghost differs. ──
        vm.warp(BASE + W_DT);
        bytes32 wc = _buySwap(buyer2, mkt, WHALE); // W: entry BASE+1d
        vm.warp(BASE + W2_DT);
        _buySwap(buyer3, mkt, WHALE); // W2: entry BASE+2d
        vm.warp(BASE + M_DT);
        _buySwap(buyer4, mkt, MINNOW); // M: entry BASE+5d
        (, Types.Bucket memory ctrlB) = _theBucket(mkt);
        assertEq(uint256(ctrlB.minEntryTime), BASE + W_DT, "control minEntryTime should be W's entry");

        vm.warp(BASE + W_EXIT_DT);
        swapCore.updateMarketRateIndex(mkt);
        _exitEarly(wc, buyer2);
        uint256 reserveControl = swapCore.vestingOutstanding(mkt);

        uint256 spread = reserveArmed > reserveControl ? reserveArmed - reserveControl : reserveControl - reserveArmed;
        emit log_named_uint("reserve (ghost-pinned book)", reserveArmed);
        emit log_named_uint("reserve (ghost-free control)", reserveControl);
        emit log_named_uint("spread", spread);
        emit log_named_uint("W pool backing", wBacking);

        // Both books took the exact marginal, so they agree to within its rounding. Stated relative to
        // the control rather than as an absolute: the exact mark is fee-sized and moves with the
        // fixture's rates, while the floor it replaced is backing-sized and cannot fit inside this.
        assertGt(reserveArmed, 0, "exit booked nothing at all: fixture no longer exercises the vest path");
        assertLt(spread, reserveControl / 100, "ghost-pinned book diverged from the exact control");
        // The floor is backing-sized. Had the stale box still carried the gate on its own, reserveArmed
        // would sit at or above W's pool backing rather than three orders of magnitude below it.
        assertLt(reserveArmed, wBacking / 10, "reserve is backing-sized: the conservative floor still engaged");
        // Per-event ceiling the floor obeyed, retained: whatever is booked can never exceed what the
        // exiting swap itself posted.
        assertLe(reserveArmed, wCol + wBacking, "reserve exceeded the exiting swap's own funds");
    }

    /// The false-positive over-reserve is TEMPORARY: it drips linearly to zero over W's canceled
    /// remaining term and fully self-heals by W's original expiry. This is why the finding is
    /// bounded griefing (aggregate depression across many exits), not permanent value loss — each
    /// event's depression is capped and reverses on its own schedule.
    function test_falseArm_overReserveDripsBack() public {
        bytes32 w = _armBook();

        // Exit W at BASE+90.5d ⇒ remainingTerm 12h ⇒ dripEnd = BASE+91d (W's expiry).
        uint256 exitTs = BASE + W_EXIT_DT;
        vm.warp(exitTs);
        swapCore.updateMarketRateIndex(mkt);
        _exitEarly(w, buyer2);

        uint256 reserveAtExit = swapCore.vestingOutstanding(mkt);
        assertGt(reserveAtExit, 0, "false-arm reserve should engage at exit");

        // Halfway through the 12h canceled term: strictly decaying, not yet zero.
        vm.warp(exitTs + 6 hours);
        uint256 reserveMid = swapCore.vestingOutstanding(mkt);
        assertGt(reserveMid, 0, "reserve should not have fully dripped at the midpoint");
        assertLt(reserveMid, reserveAtExit, "reserve should be decaying");

        // At W's original expiry the false-positive depression has fully reversed.
        vm.warp(exitTs + 12 hours);
        assertEq(swapCore.vestingOutstanding(mkt), 0, "false-arm over-reserve must fully drip back by W's expiry");
    }

    /// The reachability EDGE: a ghost leading the whales by MORE than the whale-to-minnow gap is
    /// certified away. Ghost at BASE, W at +2d, W2 at +4d, M at +6d — the survivor set {W2, M} has
    /// a 2-day gap, so the certified lower bound after W departs is ≈ BASE+2d, past the maturity
    /// line for an exit at BASE+91d. The ghost's pin survives G's own exit (three survivors, σ_t ≈
    /// 1d × √ratio 64 ≫ the lead) and is lifted only by W's removal — so this pins that the
    /// certifier, not the ghost, decides, and that the exact path is booked. A time-axis
    /// certificate loose by more than a day (e.g. one that reads the anchor's magnitude into
    /// Var(t)) leaves this armed and fails here.
    function test_ghostLeadBeyondGap_certifiedAway() public {
        bytes32 g = _buySwap(buyer1, mkt, WHALE); // G: entry BASE
        vm.warp(BASE + 2 days);
        bytes32 w = _buySwap(buyer2, mkt, WHALE); // W: entry BASE+2d, expiry BASE+92d
        vm.warp(BASE + 4 days);
        _buySwap(buyer3, mkt, WHALE); // W2: entry BASE+4d
        vm.warp(BASE + 6 days);
        _buySwap(buyer4, mkt, MINNOW); // M: entry BASE+6d
        vm.warp(BASE + G_EXIT_DT);
        swapCore.updateMarketRateIndex(mkt);
        _exitEarly(g, buyer1);
        (, Types.Bucket memory pinned) = _theBucket(mkt);
        // Positive control: the ghost pin is live going into W's exit.
        assertEq(uint256(pinned.minEntryTime), BASE, "ghost pin should survive G's own exit");

        vm.warp(BASE + 91 days);
        swapCore.updateMarketRateIndex(mkt);
        assertEq(swapCore.vestingOutstanding(mkt), 0, "G's reserve should have fully dripped");
        (, , uint256 wBacking, ) = _getSwapState(w);
        _exitEarly(w, buyer2);

        (, Types.Bucket memory after_) = _theBucket(mkt);
        emit log_named_uint("minEntryTime after W exit", uint256(after_.minEntryTime));
        assertGt(
            uint256(after_.minEntryTime) + TERM,
            block.timestamp,
            "certifier failed to lift minEntryTime past the maturity line -> gate falsely armed"
        );
        uint256 reserve = swapCore.vestingOutstanding(mkt);
        emit log_named_uint("reserve (exact path)", reserve);
        assertLt(reserve, wBacking / 100, "exact path should book a small marginal, not the floor");
    }
}
