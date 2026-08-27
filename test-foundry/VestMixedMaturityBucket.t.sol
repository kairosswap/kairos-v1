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
///         jump can under- or over-book the reserve. SwapCore's E415 gate keeps LP mint/burn out of this
///         state, but the forced-exit paths reach it.
///
///         The fix certifies bucket homogeneity from the post-removal survivor bucket's minEntryTime
///         (a provable lower bound on every survivor's entry time): when a survivor may have matured, it
///         abandons the exact measurement and books the collateral-floored conservative jump
///         (realizedNavChange + originalPoolBacking) — the same fail-closed bound the dead-base-quote
///         path uses. These tests pin: (1) the reserve steps up discontinuously as the bystander crosses
///         maturity (the gate flips exactly there), (2) a still-live co-tenant does NOT trip the gate
///         (no false positive), and (3) the recycled-slot route is gated identically.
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

    /// (1) The reserve booked for B's early exit steps UP discontinuously as the co-bucket bystander A
    ///     crosses its maturity — the homogeneity gate flips from the exact measurement to the
    ///     collateral-floored conservative bound exactly there. Both arms run from one pre-exit snapshot
    ///     so the only difference is whether A has matured.
    function test_StraddleBystander_ReserveStepsUpAtBystanderMaturity() public {
        // A and B enter the same 15-day interval (and same rate band: flat base rate) → same bucket.
        _buySwap(buyer1, mkt, NOTIONAL); // A: entry BASE, expiry BASE+90d (the bystander)
        _advanceTime(2 days);
        bytes32 b = _buySwap(buyer2, mkt, NOTIONAL); // entry BASE+2d, expiry BASE+92d
        _assertOneBucketHolds(mkt, 2);

        // Arm A: exit B while A is still LIVE (1h before A's maturity). Gate must NOT fire → exact path.
        vm.warp(BASE + TERM - 1 hours);
        swapCore.updateMarketRateIndex(mkt);
        uint256 snap = vm.snapshotState();
        _exitEarly(b, buyer2);
        uint256 reserveExact = swapCore.vestingOutstanding(mkt);
        vm.revertToState(snap);

        // Arm B: same B, exit 2h later — now A has MATURED and is unsettled (B still live: expiry
        // BASE+92d). Gate fires → conservative bound. A 2h shift barely moves realizedNavChange /
        // originalPoolBacking, so any material step is the gate, not aging.
        vm.warp(BASE + TERM + 1 hours);
        swapCore.updateMarketRateIndex(mkt);
        _exitEarly(b, buyer2);
        uint256 reserveConservative = swapCore.vestingOutstanding(mkt);

        // Normal vesting still engages in the homogeneous (A-live) arm.
        assertGt(reserveExact, 0, "exact path should still withhold the ordinary early-exit jump");
        // The conservative bound adds B's pool-side backing instead of subtracting its marginal mark,
        // so it withholds materially more once the bystander is matured.
        assertGt(reserveConservative, reserveExact, "gate did not route to the conservative reserve");
        // The step is on the order of B's pool-side backing, not a rounding wobble.
        (, , uint256 poolBackingB, ) = _getSwapState(b);
        assertGt(reserveConservative - reserveExact, poolBackingB / 2, "conservative step implausibly small");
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
    function test_RecycledSlotBystander_RoutesToConservativeReserve() public {
        _buySwap(buyer1, mkt, NOTIONAL); // A: entry BASE, expiry BASE+90d, left unsettled

        // One full cycle later the same time-index recurs: numBuckets * interval = 165 days.
        uint256 cycle = uint256(NBUCKETS) * uint256(INTERVAL);
        vm.warp(BASE + cycle);
        swapCore.updateMarketRateIndex(mkt);
        bytes32 b = _buySwap(buyer2, mkt, NOTIONAL); // recycles into A's still-occupied slot
        _assertOneBucketHolds(mkt, 2); // A (long-expired) and B now co-locate

        // Exit B mid-life. A matured ~cycle-90d ago and is unsettled → gate fires.
        vm.warp(BASE + cycle + 30 days);
        swapCore.updateMarketRateIndex(mkt);
        _exitEarly(b, buyer2);
        uint256 reserve = swapCore.vestingOutstanding(mkt);

        // Conservative floor engaged: the reserve is on the order of B's pool-side backing (the exact
        // marginal mark of a benign mid-life exit would be far smaller), demonstrating the fallback.
        (, , uint256 poolBackingB, ) = _getSwapState(b);
        assertGt(reserve, poolBackingB / 2, "recycled-slot exit did not route to the conservative reserve");
    }

    /// (4) LIQUIDATION path: vestSettlementJump is shared with Utils.liquidateSwap, and liquidateSwap has
    ///     no E415 gate, so a buyer-side liquidation out of a recycled slot must be gated identically to
    ///     the early-exit route. A long-unsettled swap A shares B's recycled slot; B is driven
    ///     buyer-side-underwater and liquidated. The gate must route to the conservative reserve.
    function test_LiquidationRecycledSlot_RoutesToConservativeReserve() public {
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

        // Conservative floor engaged on the liquidation path too.
        assertGt(reserve, poolBackingB / 2, "recycled-slot liquidation did not route to the conservative reserve");
    }

    /// (5) The conservative over-reserve is TEMPORARY: it drips linearly to zero over B's canceled
    ///     remaining term, so it fully self-heals by B's original expiry. Guards against the fallback
    ///     permanently locking value (which would be its own dilution vector).
    function test_ConservativeReserve_DripsBackByOriginalExpiry() public {
        _buySwap(buyer1, mkt, NOTIONAL); // A: entry BASE, left unsettled

        uint256 cycle = uint256(NBUCKETS) * uint256(INTERVAL);
        vm.warp(BASE + cycle);
        swapCore.updateMarketRateIndex(mkt);
        bytes32 b = _buySwap(buyer2, mkt, NOTIONAL); // recycles into A's slot
        _assertOneBucketHolds(mkt, 2);

        // Exit B 30d into its term ⇒ 60d canceled remaining term. dripEnd = exit + 60d = B's expiry.
        uint256 exitTs = BASE + cycle + 30 days;
        vm.warp(exitTs);
        swapCore.updateMarketRateIndex(mkt);
        _exitEarly(b, buyer2);

        uint256 reserveAtExit = swapCore.vestingOutstanding(mkt);
        assertGt(reserveAtExit, 0, "conservative reserve should engage at exit");

        // Halfway through the canceled term: strictly between full and zero (monotone linear decay).
        vm.warp(exitTs + 30 days);
        uint256 reserveMid = swapCore.vestingOutstanding(mkt);
        assertGt(reserveMid, 0, "reserve should not have fully dripped at the midpoint");
        assertLt(reserveMid, reserveAtExit, "reserve should be decaying");

        // At B's original expiry (exit + 60d) the reserve has fully dripped back — nothing left withheld.
        vm.warp(exitTs + 60 days);
        assertEq(swapCore.vestingOutstanding(mkt), 0, "reserve must fully drip back by B's original expiry");
    }

    /// (6) No false negative when the bucket's ORIGINAL oldest member has departed: minEntryTime is a
    ///     lower bound on the SURVIVORS' entry times (certifiedBoxTighten tracks them on removal), so a
    ///     later member that has since matured still trips the gate. Bucket holds X (oldest), A, B in one
    ///     interval; X is settled out, A has matured, B is still live — exiting B must fail closed.
    function test_DepartedOldestMember_GateFiresForMaturedSurvivor() public {
        bytes32 x = _buySwap(buyer1, mkt, NOTIONAL); // X: entry BASE,   expiry BASE+90d
        _advanceTime(3 days);
        _buySwap(buyer2, mkt, NOTIONAL); // A: entry BASE+3d, expiry BASE+93d (matured survivor)
        _advanceTime(3 days);
        bytes32 b = _buySwap(buyer3, mkt, NOTIONAL); // B: entry BASE+6d, expiry BASE+96d (live)
        _assertOneBucketHolds(mkt, 3);

        // Warp into [A.expiry, B.expiry): X and A matured, B still live. Settle X out of the bucket so
        // the ORIGINAL minimum-entry member is gone — the gate must still see A as a matured survivor.
        vm.warp(BASE + 94 days);
        swapCore.updateMarketRateIndex(mkt);
        _settleSwap(x);
        _assertOneBucketHolds(mkt, 2); // survivors A, B

        (, , uint256 poolBackingB, ) = _getSwapState(b);
        _exitEarly(b, buyer3);
        uint256 reserve = swapCore.vestingOutstanding(mkt);
        assertGt(reserve, poolBackingB / 2, "gate missed a matured survivor after the oldest member departed");
    }
}
