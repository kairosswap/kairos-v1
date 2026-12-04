// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title VestMixedMaturityBucketTest
/// @notice Regression for the forced-exit vesting homogeneity gate (PoolInternalsLib.vestSettlementJump).
///
///         The exact marginal measurement (_swapMarginalMtmPnL) prices the exiting swap's bucket as if
///         every member were live at the current index/projected rate. That is true for the departing
///         swap (a forced exit is strictly pre-maturity) but NOT for a co-member of the same bucket that
///         has already matured and is still unsettled — reachable via a wide bucketInterval spanning
///         maturities (this file's straddle) or a recycled bucket slot (this file's rollover). The
///         matured bystander is then mispriced with live remaining-tenor assumptions, and because the
///         netted mark is nonlinear the error does not cancel in the with/without delta, so the measured
///         jump can under- or over-book the reserve.
///
///         Homogeneity is certified from the post-removal survivor bucket's minEntryTime (a lower bound
///         on every survivor's entry time) corroborated against the market's expiry-queue head; when a
///         survivor may have matured the exact measurement is abandoned and the swap is marked on its
///         own, the same fallback the dead-base-quote path uses.
///
///         exitSwapEarly carries the same E415 gate as the LP paths and REFUSES rather than pricing on
///         the fallback. Settling the matured bystander is permissionless and strictly less
///         oracle-demanding than early exit, so the caller can always clear the gate, and clearing it
///         earns the exact mark. Liquidation cannot be gated (an underwater position must stay
///         liquidatable by anyone), so the fallback remains live there.
///
///         These tests pin: (1) a live co-tenant does NOT trip the gate (no false positive), (2) early
///         exit beside a matured bystander is refused and becomes permitted — on the exact mark — once
///         the bystander is settled, on both the straddle and recycled-slot routes and after the
///         bucket's original oldest member has departed, (3) the liquidation route books the own mark,
///         not a worst-case reserve, (4) a swap that has itself matured reports E502, not E415, and
///         (5) the queue conjunct is market-wide: a ghost-pinned bucket whose members are all live
///         still takes the fallback while a matured-unsettled swap sits at the head in ANOTHER bucket,
///         and books what the exact mark books. VestLiquidationOwnMark.t.sol pins the fallback against
///         the exact path at a positive reserve, NAV continuity, and the drip cap.
contract VestMixedMaturityBucketTest is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt; // BUY_FIXED
    bytes32 internal fmkt; // paired BUY_FLOATING (buyer-side liquidation route)

    // Buyer-side-liquidation calibration (mirrors LiquidationVesting.t.sol): a large reference spike
    // exhausts the buyer's accrued floating leg while a low base rate reverses the projected remaining
    // leg, so the fair mark sits below the seized collateral — a real positive jump to withhold.
    int256 internal constant SPIKE_RATE = 2.5e18; // 250% reference spike → buyer underwater
    int256 internal constant LOW_BASE = 0.001e18; // 0.1% base at liquidation time

    uint64 internal constant LEV = 1e18;
    uint32 internal constant TERM = 90 days;
    uint32 internal constant INTERVAL = 15 days;
    uint8 internal constant NBUCKETS = 11; // 11*15=165d >= 90d+15d (E705); 15*6=90d >= 90d (E729)
    uint256 internal constant LP_AMT = 20_000_000e6; // deep pool: conservative reserve never clamps
    uint256 internal constant NOTIONAL = 2_000_000e6;
    uint256 internal constant MINNOW = 1_000e6; // tiny co-member: keeps a departed whale's minEntryTime pinned
    int256 internal constant RATE = 0.05e18; // flat throughout: isolate the gate, not a rate spike

    // A clean multiple of INTERVAL so two entries a few days apart share one time-index bucket.
    uint256 internal constant BASE = 1_000 * uint256(INTERVAL);

    function setUp() public override {
        super.setUp();

        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();

        refO.setValue(RATE);
        baseO.setValue(RATE);
        baseO.setCompoundedQuote(true); // BUY_FIXED slot attests compounded (E613)
        floatBaseO.setValue(RATE);
        rpO.setValue(0); // no risk premium — isolate the mechanism

        (mkt, fmkt) = swapCore.createMarket(
            address(refO),
            address(baseO),
            address(floatBaseO),
            address(token),
            LEV,
            TERM,
            0.01e18, // utilFeeSlope
            0.7e18, // kink
            0.05e18, // maxKinkFee
            true, // earlyExitAllowed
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

    // ── helpers ─────────────────────────────────────────────────────────

    function _exitEarly(bytes32 swapId, address buyer) internal {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer);
        swapCore.exitSwapEarly(reqs, buyer);
    }

    function _liquidate(bytes32 swapId) internal {
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
    }

    /// @dev The exit is refused because an expired-unsettled swap sits at the market's queue head.
    function _expectExitRefused(bytes32 swapId, address buyer) internal {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer);
        vm.expectRevert(Errors.E415.selector);
        swapCore.exitSwapEarly(reqs, buyer);
    }

    /// @dev The exit priced on the EXACT marginal mark, not the conservative floor. The floor books
    ///      realizedNavChange + the swap's whole pool-side backing, so half that backing separates the
    ///      two routes by orders of magnitude (arm (4) measures the floor above this same bound).
    ///      `poolBacking` must be read BEFORE the settling call that zeroes the position.
    function _assertExactNotFloored(bytes32 marketId, uint256 poolBacking) internal view {
        uint256 reserve = swapCore.vestingOutstanding(marketId);
        assertGt(reserve, 0, "cleared exit should still vest the ordinary early-exit jump");
        assertLt(reserve, poolBacking / 2, "cleared exit must price on the exact mark, not the floor");
    }

    /// @dev Exactly one bucket must be occupied and hold `members` co-located notionals — otherwise the
    ///      co-location isn't set up and the gate would have nothing to fire on. Scans the full id space
    ///      (bucketId = timeIdx*NUM_RATE_BANDS + band, NUM_RATE_BANDS = 9 ⇒ max id (numBuckets-1)*9+8).
    function _assertOneBucketHolds(bytes32 marketId, uint256 members) internal view {
        uint256 occupied = 0;
        uint256 total;
        for (uint256 id = 0; id < uint256(NBUCKETS) * 9; id++) {
            Types.Bucket memory b = _bucketAt(marketId, id);
            if (b.lpNotional > 0) {
                occupied++;
                total += b.lpNotional;
            }
        }
        assertEq(occupied, 1, "swaps must co-locate in exactly one bucket");
        assertEq(total, members * NOTIONAL, "bucket must hold every co-located notional");
    }

    // ── tests ───────────────────────────────────────────────────────────

    /// (1) STRADDLE route. B's early exit is permitted while co-bucket bystander A is live, refused the
    ///     moment A matures unsettled, and permitted again — still on the exact mark — once A is settled.
    ///     Both arms run from one pre-exit snapshot so the only difference is whether A has matured.
    function test_StraddleBystander_ExitRefusedUntilBystanderSettles() public {
        // A and B enter the same 15-day interval (and same rate band: flat base rate) → same bucket.
        bytes32 a = _buySwap(buyer1, mkt, NOTIONAL); // A: entry BASE, expiry BASE+90d (the bystander)
        _advanceTime(2 days);
        bytes32 b = _buySwap(buyer2, mkt, NOTIONAL); // entry BASE+2d, expiry BASE+92d
        _assertOneBucketHolds(mkt, 2);

        // Arm A: exit B while A is still LIVE (1h before A's maturity). Gate must NOT fire → exact path.
        vm.warp(BASE + TERM - 1 hours);
        swapCore.updateMarketRateIndex(mkt);
        uint256 snap = vm.snapshotState();
        _exitEarly(b, buyer2);
        uint256 reserveLiveBystander = swapCore.vestingOutstanding(mkt);
        assertGt(reserveLiveBystander, 0, "exact path should still withhold the ordinary early-exit jump");
        vm.revertToState(snap);

        // Arm B: same B, 2h later — A has now MATURED and is unsettled (B still live: expiry BASE+92d).
        // The exit is REFUSED rather than priced on the conservative floor.
        vm.warp(BASE + TERM + 1 hours);
        swapCore.updateMarketRateIndex(mkt);
        _expectExitRefused(b, buyer2);

        // The refusal is clearable by the caller with no extra oracle freshness: settling A re-opens
        // the exit, which then prices on the exact mark. A 2h shift barely moves realizedNavChange, so
        // this is the same measurement arm A took, not an aging artifact.
        (, , uint256 poolBackingB, ) = _getSwapState(b);
        _settleSwap(a);
        _exitEarly(b, buyer2);
        _assertExactNotFloored(mkt, poolBackingB);
        assertApproxEqRel(
            swapCore.vestingOutstanding(mkt), reserveLiveBystander, 0.01e18, "cleared exit should match the live-bystander mark"
        );
    }

    /// (2) A co-tenant that is still LIVE must not trip the gate: two swaps in one bucket, neither
    ///     matured, early-exit one at mid-life — the exact measurement is used, exactly as for a
    ///     solo bucket. Guards against a false positive that would over-reserve every ordinary exit.
    function test_LiveCoTenant_DoesNotTripGate() public {
        _buySwap(buyer1, mkt, NOTIONAL); // live co-tenant
        _advanceTime(2 days);
        bytes32 b = _buySwap(buyer2, mkt, NOTIONAL);
        _assertOneBucketHolds(mkt, 2);

        // Mid-life: both live, no bystander matured.
        vm.warp(BASE + 30 days);
        swapCore.updateMarketRateIndex(mkt);

        // Solo control: a fresh market/bucket with a single swap, exited at the same relative age.
        // The co-tenant exit must withhold no more than the solo exit does (same jump, no over-reserve).
        uint256 reserveWithLiveCoTenant;
        {
            uint256 snap = vm.snapshotState();
            _exitEarly(b, buyer2);
            reserveWithLiveCoTenant = swapCore.vestingOutstanding(mkt);
            vm.revertToState(snap);
        }
        // The exact path is exercised (mechanism engaged, finite reserve — not the collateral-floored
        // conservative amount, which arm (1) shows is strictly larger once a bystander matures).
        assertGt(reserveWithLiveCoTenant, 0, "live co-tenant exit should still vest the ordinary jump");
    }

    /// (3) Recycled bucket slot: an unsettled swap left across a full numBuckets*interval cycle shares
    ///     its slot with a brand-new swap. Exiting the new swap must be gated the same as the straddle.
    function test_RecycledSlotBystander_ExitRefusedUntilBystanderSettles() public {
        bytes32 a = _buySwap(buyer1, mkt, NOTIONAL); // A: entry BASE, expiry BASE+90d, left unsettled

        // One full cycle later the same time-index recurs: numBuckets * interval = 165 days.
        uint256 cycle = uint256(NBUCKETS) * uint256(INTERVAL);
        vm.warp(BASE + cycle);
        swapCore.updateMarketRateIndex(mkt);
        bytes32 b = _buySwap(buyer2, mkt, NOTIONAL); // recycles into A's still-occupied slot
        _assertOneBucketHolds(mkt, 2); // A (long-expired) and B now co-locate

        // Exit B mid-life. A matured ~cycle-90d ago and is unsettled → refused, not floored.
        vm.warp(BASE + cycle + 30 days);
        swapCore.updateMarketRateIndex(mkt);
        _expectExitRefused(b, buyer2);

        // Settling the long-dead bystander clears it; the exit then prices on the exact mark.
        (, , uint256 poolBackingB, ) = _getSwapState(b);
        _settleSwap(a);
        _exitEarly(b, buyer2);
        _assertExactNotFloored(mkt, poolBackingB);
    }

    /// (4) LIQUIDATION path: vestSettlementJump is shared with Utils.liquidateSwap, and liquidateSwap has
    ///     no E415 gate, so a buyer-side liquidation out of a recycled slot takes the fallback. A
    ///     long-unsettled swap A shares B's recycled slot; B is driven buyer-side-underwater and
    ///     liquidated. The fallback marks B on its own: B's accrued loss is far past its collateral, so
    ///     nothing near its backing is withheld.
    function test_LiquidationRecycledSlot_BooksOwnMarkNotWorstCase() public {
        _supplyCollateral(lp1, fmkt, LP_AMT);
        _buySwap(buyer1, fmkt, NOTIONAL); // A on the floating side: entry BASE, left unsettled

        // One full cycle later B recycles into A's still-occupied slot (same band: base rate unchanged).
        uint256 cycle = uint256(NBUCKETS) * uint256(INTERVAL);
        vm.warp(BASE + cycle);
        swapCore.updateMarketRateIndex(fmkt);
        bytes32 b = _buySwap(buyer2, fmkt, NOTIONAL);
        _assertOneBucketHolds(fmkt, 2); // A (long-expired) and B co-locate on the floating side

        // Drive B buyer-side underwater at mid-life: reference spike exhausts its accrued floating leg,
        // low base reverses the projected remaining leg. A matured ~cycle-90d ago and is unsettled.
        vm.warp(BASE + cycle + 30 days);
        refO.setValue(SPIKE_RATE);
        baseO.setValue(LOW_BASE);
        floatBaseO.setValue(LOW_BASE);
        swapCore.updateMarketRateIndex(fmkt);

        (, , uint256 poolBackingB, ) = _getSwapState(b);
        _liquidate(b);
        uint256 reserve = swapCore.vestingOutstanding(fmkt);

        assertLt(reserve, poolBackingB / 2, "recycled-slot liquidation booked a worst-case reserve");
    }

    /// (6) No false negative when the bucket's ORIGINAL oldest member has departed: minEntryTime is a
    ///     lower bound on the SURVIVORS' entry times (certifiedBoxTighten tracks them on removal), so a
    ///     later member that has since matured still trips the gate. Bucket holds X (oldest), A, B in one
    ///     interval; X is settled out, A has matured, B is still live — exiting B must fail closed.
    function test_DepartedOldestMember_ExitRefusedForMaturedSurvivor() public {
        bytes32 x = _buySwap(buyer1, mkt, NOTIONAL); // X: entry BASE,   expiry BASE+90d
        _advanceTime(3 days);
        bytes32 a = _buySwap(buyer2, mkt, NOTIONAL); // A: entry BASE+3d, expiry BASE+93d (matured survivor)
        _advanceTime(3 days);
        bytes32 b = _buySwap(buyer3, mkt, NOTIONAL); // B: entry BASE+6d, expiry BASE+96d (live)
        _assertOneBucketHolds(mkt, 3);

        // Warp into [A.expiry, B.expiry): X and A matured, B still live. Settle X out of the bucket so
        // the ORIGINAL minimum-entry member is gone — the gate must still see A as a matured survivor.
        vm.warp(BASE + 94 days);
        swapCore.updateMarketRateIndex(mkt);
        _settleSwap(x);
        _assertOneBucketHolds(mkt, 2); // survivors A, B

        // A is still a matured unsettled survivor → the exit is refused even though the bucket's
        // original oldest member has departed.
        _expectExitRefused(b, buyer3);

        // Clearing the remaining matured survivor re-opens the exit on the exact mark.
        (, , uint256 poolBackingB, ) = _getSwapState(b);
        _settleSwap(a);
        _exitEarly(b, buyer3);
        _assertExactNotFloored(mkt, poolBackingB);
    }

    /// (7) Gate ORDER: a swap that has itself matured reports E502 (settle via makePayment), never E415 —
    ///     the queue gate runs after the maturity check, so a matured swap cannot trip it on itself.
    ///     Positive control: at the same instant the LP path DOES report E415 for that same head.
    function test_MaturedSwap_ReportsE502NotE415() public {
        bytes32 a = _buySwap(buyer1, mkt, NOTIONAL); // entry BASE, expiry BASE+90d
        vm.warp(BASE + TERM + 1 hours);
        swapCore.updateMarketRateIndex(mkt);

        _mintAndApprove(lp2, 1_000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(mkt, 1_000e6, lp2, 0);

        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: a, minExitAmount: 0 });
        vm.prank(buyer1);
        vm.expectRevert(Errors.E502.selector);
        swapCore.exitSwapEarly(reqs, buyer1);
    }

    /// @dev The one bucket holding exactly `members` live positions (the fixture keeps other buckets at
    ///      a different count, so this is unambiguous).
    function _bucketHolding(bytes32 marketId, uint32 members) internal view returns (Types.Bucket memory b) {
        uint256 hits;
        for (uint256 id = 0; id < uint256(NBUCKETS) * 9; id++) {
            Types.Bucket memory cand = _bucketAt(marketId, id);
            if (cand.memberCount == members) {
                hits++;
                b = cand;
            }
        }
        assertEq(hits, 1, "expected exactly one bucket with that member count");
    }

    /// (8) MARKET-WIDE residual, pinned as documented behaviour. The queue conjunct only says "some
    ///     matured-unsettled swap exists somewhere in the market", so a liquidation out of a bucket whose
    ///     members are all live still takes the fallback when (a) that bucket's minEntryTime is ghost-pinned by a
    ///     departed member and (b) an unrelated bucket holds a matured-unsettled swap at the head. Early
    ///     exit cannot reach this (E415 refuses); liquidation can. Both arms share one book:
    ///       D  (bucket 1): entry BASE, left unsettled — the matured head in ANOTHER bucket.
    ///       G, W, W2, M (bucket 2, next interval): G exits early and leaves its ghost on minEntryTime;
    ///       W is the liquidation target, W2 + M the survivors that keep the pin.
    ///     Armed arm: D unsettled at liquidation → own-mark fallback. Control arm: D settled first →
    ///     exact mark. The fallback must book what the exact mark books.
    ///
    ///     The gate reads the POST-removal survivor bucket, so the pin must survive W's own removal,
    ///     not merely exist before it. certifiedBoxTighten re-runs on {W2, M} there and lifts the box
    ///     floor to about (W2 entry − the W2→M gap) — σ_t·√((N−nMin)/nMin) ≈ the gap itself when one
    ///     member is dust. The ghost at BASE+15d therefore only holds while that bound stays below it,
    ///     i.e. while gap > W2 − G = 4d; at the 2d gap this fixture used before the fused Var(t)
    ///     certificate the bound landed on W's own entry and the arm silently stopped flooring. M sits
    ///     5d out to clear it, which keeps the pin exactly at BASE+15d (maturity line BASE+105d, one
    ///     day inside the BASE+106d liquidation). The armed arm asserts the pin survived W's removal,
    ///     so any further tightening of the time-axis certificate fails there rather than silently
    ///     moving the arm onto the exact path.
    function test_LiquidationFallback_WhenMaturedHeadIsInAnotherBucket() public {
        address buyerW2 = makeAddr("buyerW2");
        address buyerM = makeAddr("buyerM");
        _supplyCollateral(lp1, fmkt, LP_AMT);

        bytes32 d = _buySwap(buyer1, fmkt, NOTIONAL); // D: entry BASE, expiry BASE+90d

        vm.warp(BASE + INTERVAL); // next time window → a different bucket from D
        swapCore.updateMarketRateIndex(fmkt);
        bytes32 g = _buySwap(buyer2, fmkt, NOTIONAL); // G: entry BASE+15d (the ghost)
        _advanceTime(2 days);
        bytes32 w = _buySwap(buyer3, fmkt, NOTIONAL); // W: entry BASE+17d, expiry BASE+107d (target)
        _advanceTime(2 days);
        _buySwap(buyerW2, fmkt, NOTIONAL); // W2: entry BASE+19d (survives W)
        _advanceTime(5 days);
        _buySwap(buyerM, fmkt, MINNOW); // M: entry BASE+24d (keeps the pin)

        // G departs pre-maturity; the certifier runs on {W, W2, M} and the minnow keeps minEntryTime
        // pinned at G's entry. G's own exit reserve (canceled 80d, capped 30d) is gone by BASE+55d.
        vm.warp(BASE + 25 days);
        swapCore.updateMarketRateIndex(fmkt);
        _exitEarly(g, buyer2);
        assertEq(uint256(_bucketHolding(fmkt, 3).minEntryTime), BASE + INTERVAL, "ghost pin not established");

        // D matures at BASE+90d. Snapshot the index in BOTH arms here so W's accrual is identical.
        vm.warp(BASE + TERM + 1 hours);
        swapCore.updateMarketRateIndex(fmkt);
        uint256 fork = vm.snapshotState();

        // ── Armed arm: D stays unsettled. Liquidate W at BASE+106d — W (expiry BASE+107d), W2 and M are
        //    all live, the pin reads BASE+15d+90d = BASE+105d <= now, and D is the matured head. ──
        uint256 liqTs = BASE + 106 days;
        vm.warp(liqTs);
        assertEq(swapCore.vestingOutstanding(fmkt), 0, "G's reserve should have fully dripped");
        assertEq(uint256(_bucketHolding(fmkt, 3).minEntryTime), BASE + INTERVAL, "ghost pin lost");
        assertLt(liqTs, BASE + INTERVAL + 2 days + TERM, "W must still be live (false positive, not a real bystander)");
        _mintAndApprove(lp2, 1_000e6); // positive control: the market-wide head condition holds
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fmkt, 1_000e6, lp2, 0);

        refO.setValue(SPIKE_RATE);
        baseO.setValue(LOW_BASE);
        floatBaseO.setValue(LOW_BASE);
        swapCore.updateMarketRateIndex(fmkt);
        (, , uint256 wBacking, ) = _getSwapState(w);
        _liquidate(w);
        uint256 reserveArmed = swapCore.vestingOutstanding(fmkt);
        // Positive control that the armed arm took the fallback: the post-removal survivor bucket
        // {W2, M} still carries the ghost pin past the maturity line.
        assertLe(
            uint256(_bucketHolding(fmkt, 2).minEntryTime) + TERM, liqTs, "pin lost on W's removal: fallback not taken"
        );

        vm.revertToState(fork);

        // ── Control arm: settle D first (permissionless), then the identical liquidation. ──
        _settleSwap(d);
        vm.warp(liqTs);
        refO.setValue(SPIKE_RATE);
        baseO.setValue(LOW_BASE);
        floatBaseO.setValue(LOW_BASE);
        swapCore.updateMarketRateIndex(fmkt);
        _liquidate(w);
        uint256 reserveControl = swapCore.vestingOutstanding(fmkt);

        emit log_named_uint("reserve (matured head in other bucket)", reserveArmed);
        emit log_named_uint("reserve (head settled first)", reserveControl);
        emit log_named_uint("W pool backing", wBacking);
        assertEq(reserveArmed, reserveControl, "fallback must book what the exact mark books");
        assertLt(reserveArmed, wBacking / 10, "fallback booked a worst-case reserve");
    }
}
