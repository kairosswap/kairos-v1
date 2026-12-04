// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { Errors } from "../contracts/lib/Errors.sol";
import { Utils } from "../contracts/lib/Utils.sol";

/// @title VestLiquidationOwnMarkTest
/// @notice When a buyer-side liquidation cannot use the exact marginal mark (a matured-unsettled
///         co-member in its bucket, or no live base quote), PoolInternalsLib.vestSettlementJump marks
///         the swap on its own. A worst-case reserve (seized collateral + the swap's whole pool
///         backing) is not conservative: it withholds value the pool already carried, steps the
///         vesting-deducted NAV down, and a vault adapter mints at that price.
///
///         Fixture: a dust swap A left unsettled for one bucket-ring cycle, then a whale B recycled
///         into A's still-occupied slot on the BUY_FLOATING side. B is driven just past its buyer
///         liquidation line by setting the reference index directly, and a low base quote makes its
///         projected remaining leg pool-adverse, so the correct reserve is positive rather than 0.
///         Pins:
///           (1) the fallback books exactly what the exact path books once A is settled (B is then
///               its bucket's sole member, where the exact marginal IS the own mark), and the
///               reserve is strictly positive, so the equality is not two zeros;
///           (2) the vesting-deducted Conservative price is continuous across the liquidation:
///               neither the step down the worst-case reserve caused nor a step up;
///           (3) with the base quote dead (BUY_FLOATING, Cumulative), the fair price is unreadable
///               and the swap is marked at a zero quote: at least the live-quote reserve, so
///               nothing steps up when prices resume, and well below the worst case.
contract VestLiquidationOwnMarkTest is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt; // BUY_FIXED
    bytes32 internal fmkt; // BUY_FLOATING: its buyer pays floating, the buyer-side liquidation route

    uint64 internal constant LEV = 1e18;
    uint32 internal constant TERM = 90 days;
    uint32 internal constant INTERVAL = 15 days;
    uint8 internal constant NBUCKETS = 11; // ring 165d > TERM: a recycled slot holds an expired member
    uint256 internal constant LP_AMT = 20_000_000e6; // deep pool: _bookVesting's clamp never binds
    uint256 internal constant DUST = 1_000e6;
    uint256 internal constant WHALE = 2_000_000e6;
    int256 internal constant RATE = 0.05e18;
    int256 internal constant LOW_BASE = 0.001e18;
    uint256 internal constant LIQ_AFTER = 30 days; // 60d of B's term remain at liquidation

    uint256 internal constant BASE = 1_000 * uint256(INTERVAL);
    uint256 internal constant CYCLE = uint256(NBUCKETS) * uint256(INTERVAL);

    function setUp() public override {
        super.setUp();

        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        refO.setValue(RATE);
        baseO.setValue(RATE);
        baseO.setCompoundedQuote(true);
        floatBaseO.setValue(RATE);
        rpO.setValue(0);

        (mkt, fmkt) = swapCore.createMarket(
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
            0,
            false,
            address(0),
            0,
            type(uint256).max
        );

        vm.warp(BASE);
        swapCore.updateMarketRateIndex(fmkt);
        _supplyCollateral(lp1, fmkt, LP_AMT);
    }

    // ── helpers ─────────────────────────────────────────────────────────

    /// @dev A at BASE, left unsettled; B one ring cycle later, recycled into A's slot.
    function _armRecycledSlot() internal returns (bytes32 a, bytes32 b) {
        a = _buySwap(buyer1, fmkt, DUST);
        vm.warp(BASE + CYCLE);
        swapCore.updateMarketRateIndex(fmkt);
        b = _buySwap(buyer2, fmkt, WHALE);
        assertEq(_bucketOf(a), _bucketOf(b), "B must recycle into A's slot");
    }

    /// @dev Puts B 20% past its buyer liquidation line on accrued P&L, then sets the base quote. The
    ///      reference index is set outright (the mock otherwise projects the whole elapsed span at
    ///      the current rate), so the overshoot is calibrated rather than incidental.
    function _driveBuyerUnderwater(bytes32 b, int256 baseQuote) internal {
        vm.warp(BASE + CYCLE + LIQ_AFTER);
        (uint256 collateral, uint256 notional, uint256 entryIdx, int256 baseRate) = _terms(b);
        // Buyer pays floating growth g and receives the fixed leg; liquidatable once the net reaches
        // collateral. Fixed accrual is bounded above by baseRate plus slack for fees.
        uint256 fixedAccrued = (uint256(baseRate) + 0.01e18) * LIQ_AFTER / SECONDS_IN_YEAR;
        uint256 g = (collateral * 12 / 10) * WAD / notional + fixedAccrued;
        refO.setCumulativeIndex(entryIdx * (WAD + g) / WAD);
        floatBaseO.setValue(baseQuote);
        baseO.setValue(baseQuote);
        swapCore.updateMarketRateIndex(fmkt);
    }

    function _terms(bytes32 id)
        internal
        view
        returns (uint256 collateral, uint256 notional, uint256 entryIdx, int256 baseRate)
    {
        (, , , , collateral, notional, baseRate, , , entryIdx, , , , ) = swapCore.swapPositions(id);
    }

    function _bucketOf(bytes32 id) internal view returns (uint256) {
        (, , , , , , int256 baseRate, , uint256 entryTs, , , , , ) = swapCore.swapPositions(id);
        return Utils.getBucketId(entryTs, baseRate, INTERVAL, NBUCKETS, Types.RateConvention.Cumulative);
    }

    function _liquidate(bytes32 id) internal {
        vm.prank(liquidator);
        swapCore.liquidateSwap(id);
    }

    function _settle(bytes32 id) internal {
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = id;
        swapCore.makePayment(ids);
    }

    // ── tests ───────────────────────────────────────────────────────────

    /// (1) + (2): the fallback books the exact sole-member reserve, and NAV is continuous.
    function test_mixedBucketFallback_matchesExact_andNavContinuous() public {
        (bytes32 a, bytes32 b) = _armRecycledSlot();
        _driveBuyerUnderwater(b, LOW_BASE);
        (, , uint256 backing, ) = _getSwapState(b);
        uint256 fork = vm.snapshotState();

        // Armed: A matured and unsettled in B's bucket and at the queue head, so the exact path is
        // refused and the fallback runs. Positive control on the trigger: LP entry is E415-gated.
        _mintAndApprove(lp2, 1_000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fmkt, 1_000e6, lp2, 0);

        uint256 priceBefore = swapCore.getVirtualSharePrice(fmkt, Types.PriceMode.Conservative);
        _liquidate(b);
        uint256 reserveArmed = swapCore.vestingOutstanding(fmkt);
        uint256 priceAfter = swapCore.getVirtualSharePrice(fmkt, Types.PriceMode.Conservative);

        vm.revertToState(fork);

        // Control: settle A first, so B is its bucket's sole member and the exact path prices it.
        _settle(a);
        _liquidate(b);
        uint256 reserveControl = swapCore.vestingOutstanding(fmkt);

        emit log_named_uint("reserve, fallback (A unsettled)", reserveArmed);
        emit log_named_uint("reserve, exact (A settled first)", reserveControl);
        emit log_named_uint("B pool backing", backing);
        emit log_named_uint("Conservative price before", priceBefore);
        emit log_named_uint("Conservative price after", priceAfter);

        assertGt(reserveControl, 0, "fixture must produce a positive jump");
        assertEq(reserveArmed, reserveControl, "fallback must book the exact sole-member reserve");
        assertLt(reserveArmed, backing, "reserve must not approach the worst case");
        assertApproxEqRel(priceAfter, priceBefore, 1e9, "Conservative price must be continuous");
    }

    /// The fallback reserve drips linearly to zero over min(canceled remaining term, MAX_VEST_DRIP).
    function test_fallbackReserve_dripsBackWithinCap() public {
        (, bytes32 b) = _armRecycledSlot();
        _driveBuyerUnderwater(b, LOW_BASE);
        uint256 liqTs = block.timestamp;
        _liquidate(b);

        uint256 reserveAtLiq = swapCore.vestingOutstanding(fmkt);
        assertGt(reserveAtLiq, 0, "fixture must book a reserve");

        vm.warp(liqTs + 15 days);
        uint256 reserveMid = swapCore.vestingOutstanding(fmkt);
        assertGt(reserveMid, 0, "reserve should not have fully dripped at the midpoint");
        assertLt(reserveMid, reserveAtLiq, "reserve should be decaying");

        vm.warp(liqTs + 30 days);
        assertEq(swapCore.vestingOutstanding(fmkt), 0, "reserve must fully drip back within MAX_VEST_DRIP");
        // 60d of B's term were canceled, so the 30d horizon above is the cap binding.
        assertLt(liqTs + 30 days, BASE + CYCLE + TERM, "cap must bite strictly before the original expiry");
    }

    /// Fuzz of (3)'s safety property: on BUY_FLOATING Cumulative, a dead quote never reserves less
    /// than the exact path with a live quote, across leverage, notional, liquidation time, buyer
    /// overshoot and the live quote. Sole-member book: the live arm then runs the exact path.
    function testFuzz_deadBaseQuote_neverReservesBelowLiveQuote(
        uint256 levSeed,
        uint256 notionalSeed,
        uint256 liqDaySeed,
        uint256 overshootSeed,
        uint256 quoteSeed
    ) public {
        uint64 lev = uint64(bound(levSeed, 1, 12)) * 1e18; // Utils.MAX_LEVERAGE
        uint256 notional = bound(notionalSeed, 100_000e6, 50_000_000e6);
        uint256 liqAfter = bound(liqDaySeed, 1, 85) * 1 days;
        uint256 overshootBps = bound(overshootSeed, 10_000, 30_000);
        int256 quote = int256(bound(quoteSeed, 0, 0.30e18));

        MockOracle ref = new MockOracle();
        MockOracle fixedBase = new MockOracle();
        MockOracle floatBase = new MockOracle();
        ref.setValue(RATE);
        fixedBase.setValue(RATE);
        fixedBase.setCompoundedQuote(true);
        floatBase.setValue(RATE);
        (, bytes32 m) = swapCore.createMarket(
            address(ref),
            address(fixedBase),
            address(floatBase),
            address(token),
            lev,
            TERM,
            0.01e18,
            0.7e18,
            0.05e18,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            NBUCKETS,
            INTERVAL,
            address(0),
            address(0),
            false,
            1,
            Types.RateConvention.Cumulative,
            0,
            false,
            address(0),
            0,
            type(uint256).max
        );
        swapCore.updateMarketRateIndex(m);
        _supplyCollateral(lp2, m, LP_AMT * 5);
        bytes32 id = _buySwap(buyer3, m, notional);

        uint256 liqTs = block.timestamp + liqAfter;
        vm.warp(liqTs);
        (uint256 collateral, , uint256 entryIdx, int256 baseRate) = _terms(id);
        uint256 fixedAccrued = (uint256(baseRate) + 0.01e18) * liqAfter / SECONDS_IN_YEAR;
        uint256 g = (collateral * overshootBps / 10_000) * WAD / notional + fixedAccrued;
        ref.setCumulativeIndex(entryIdx * (WAD + g) / WAD);
        floatBase.setValue(quote);
        fixedBase.setValue(quote);
        swapCore.updateMarketRateIndex(m);
        uint256 fork = vm.snapshotState();

        _liquidate(id);
        uint256 reserveLive = swapCore.vestingOutstanding(m);
        vm.revertToState(fork);

        floatBase.setShouldRevert(true);
        _liquidate(id);
        uint256 reserveDead = swapCore.vestingOutstanding(m);

        assertGe(reserveDead, reserveLive, "a dead quote must not reserve less than a live one");
    }

    struct FuzzBook {
        MockOracle ref;
        MockOracle fixedBase;
        MockOracle floatBase;
        bytes32 m;
        bytes32 a;
        bytes32 w;
    }

    /// The fallback must never block a liquidation the exact path allows: an underwater position has
    /// to stay liquidatable. Both sides, leverage, a matured co-member from dust to whale size, the
    /// liquidation time, the quote, and a live or dead base quote. Control: settle the co-member
    /// first so the exact path runs; runs where that does not liquidate are rejected.
    function testFuzz_fallback_neverBlocksALiquidationTheExactPathAllows(
        bool floating,
        uint256 levSeed,
        uint256 coSeed,
        uint256 whaleSeed,
        uint256 liqDaySeed,
        uint256 quoteSeed,
        bool deadQuote
    ) public {
        FuzzBook memory f;
        f.ref = new MockOracle();
        f.fixedBase = new MockOracle();
        f.floatBase = new MockOracle();
        f.ref.setValue(RATE);
        f.fixedBase.setValue(RATE);
        f.fixedBase.setCompoundedQuote(true);
        f.floatBase.setValue(RATE);
        bytes32 fixedM;
        bytes32 floatM;
        (fixedM, floatM) = swapCore.createMarket(
            address(f.ref),
            address(f.fixedBase),
            address(f.floatBase),
            address(token),
            uint64(bound(levSeed, 1, 12)) * 1e18,
            TERM,
            0.01e18,
            0.7e18,
            0.05e18,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            NBUCKETS,
            INTERVAL,
            address(0),
            address(0),
            false,
            1,
            Types.RateConvention.Cumulative,
            0,
            false,
            address(0),
            0,
            type(uint256).max
        );
        f.m = floating ? floatM : fixedM;
        swapCore.updateMarketRateIndex(f.m);
        _supplyCollateral(lp2, f.m, LP_AMT * 5);
        f.a = _buySwap(buyer1, f.m, bound(coSeed, 1e6, 5_000_000e6));

        vm.warp(block.timestamp + CYCLE);
        swapCore.updateMarketRateIndex(f.m);
        f.w = _buySwap(buyer2, f.m, bound(whaleSeed, 100_000e6, 50_000_000e6));
        assertEq(_bucketOf(f.w), _bucketOf(f.a), "W must recycle into the co-member's slot");

        uint256 liqAfter = bound(liqDaySeed, 1, 85) * 1 days;
        vm.warp(block.timestamp + liqAfter);
        (uint256 collateral, uint256 notional, uint256 entryIdx, int256 baseRate) = _terms(f.w);
        if (floating) {
            // Buyer pays floating: grow the index past the collateral line.
            uint256 fixedAccrued = (uint256(baseRate) + 0.01e18) * liqAfter / SECONDS_IN_YEAR;
            f.ref.setCumulativeIndex(entryIdx * (WAD + (collateral * 12 / 10) * WAD / notional + fixedAccrued) / WAD);
        } else {
            // Buyer pays fixed: hold the index flat so the fixed leg runs against the collateral.
            f.ref.setCumulativeIndex(entryIdx);
        }
        int256 quote = int256(bound(quoteSeed, 0, 0.30e18));
        f.fixedBase.setValue(quote);
        f.floatBase.setValue(quote);
        swapCore.updateMarketRateIndex(f.m);
        (, , uint256 backing, ) = _getSwapState(f.w);
        uint256 fork = vm.snapshotState();

        _settle(f.a);
        vm.prank(liquidator);
        bool ok;
        try swapCore.liquidateSwap(f.w) {
            ok = true;
        } catch {}
        vm.assume(ok);
        vm.revertToState(fork);

        if (deadQuote) (floating ? f.floatBase : f.fixedBase).setShouldRevert(true);
        _liquidate(f.w); // must not revert
        assertLe(swapCore.vestingOutstanding(f.m), collateral + backing, "never above the old worst case");
    }

    /// (3): base quote dead at liquidation, BUY_FLOATING on a Cumulative market. The swap is marked at
    ///      a zero quote, its lowest reachable fair mark: never below the reserve a live quote books
    ///      (a pre-outage vault entrant must not collect the difference when prices resume), and far
    ///      below the collateral + backing worst case.
    function test_deadBaseQuote_reservesAtLeastLiveQuote_belowWorstCase() public {
        (, bytes32 b) = _armRecycledSlot();
        _driveBuyerUnderwater(b, LOW_BASE);
        (uint256 collateral, , , ) = _terms(b);
        (, , uint256 backing, ) = _getSwapState(b);
        uint256 priceBefore = swapCore.getVirtualSharePrice(fmkt, Types.PriceMode.Conservative);
        uint256 fork = vm.snapshotState();

        _liquidate(b);
        uint256 reserveLive = swapCore.vestingOutstanding(fmkt);
        vm.revertToState(fork);

        // Premise: without the quote the fair (hence Conservative) price cannot be read at all.
        floatBaseO.setShouldRevert(true);
        vm.expectRevert();
        swapCore.getVirtualSharePrice(fmkt, Types.PriceMode.Conservative);

        _liquidate(b);
        uint256 reserveDead = swapCore.vestingOutstanding(fmkt);
        floatBaseO.setShouldRevert(false);
        uint256 priceAfter = swapCore.getVirtualSharePrice(fmkt, Types.PriceMode.Conservative);

        emit log_named_uint("reserve, live quote", reserveLive);
        emit log_named_uint("reserve, dead quote", reserveDead);
        emit log_named_uint("worst case (collateral + backing)", collateral + backing);
        emit log_named_uint("Conservative price before", priceBefore);
        emit log_named_uint("Conservative price after recovery", priceAfter);

        assertGt(reserveLive, 0, "fixture must produce a positive jump");
        assertGe(reserveDead, reserveLive, "a dead quote must not reserve less than a live one");
        assertLt(reserveDead, (collateral + backing) / 2, "dead-quote reserve must sit well below the worst case");
        assertLe(priceAfter, priceBefore, "no step up when prices resume");
    }
}
