// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title SpotCompoundConventionTest
/// @notice Production-path pins for the SpotCompound log index moment (weightedLnIndex — powers
///         exact SpotCompound netting via the geometric mean). Mirrors SpotRateConvention's
///         arithmetic-moment suite: the moment must track Σ SwapFormulas.lnIndexMoment(n, entryIdx)
///         exactly through the REAL add/remove chain (buySwap → early exit with a live survivor →
///         settlement drain → refill), stay zero on other conventions, and agree between the
///         storage removal (Utils) and the virtual mirror (VirtualShareLib). The early-exit leg
///         also executes PoolInternalsLib's marginal-MTM re-add on the SpotCompound branch.
contract SpotCompoundConventionTest is BaseTest {
    MockOracle public scRefOracle;

    bytes32 public scFixedMarketId;
    bytes32 public scFloatingMarketId;

    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;
    uint256 constant INITIAL_INDEX = 1e27;

    function setUp() public override {
        super.setUp();
        scRefOracle = new MockOracle();
        scRefOracle.setValue(DEFAULT_REF_RATE); // 5%

        (scFixedMarketId, scFloatingMarketId) = swapCore.createMarket(
            address(scRefOracle),
            address(floatingBaseSwapRateOracle), // un-attested: Spot slots forbid the compounded attestation
            address(floatingBaseSwapRateOracle),
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.SpotCompoundRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );

        _supplyCollateral(lp1, scFixedMarketId, LP_AMOUNT);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT); // Cumulative control
    }

    /// @dev Sum lpNotional and the SIGNED log moment over the whole bucket id space.
    function _momentTotals(bytes32 marketId) internal view returns (uint256 lpN, int256 moment) {
        for (uint256 id = 0; id < DEFAULT_NUM_BUCKETS * Utils.NUM_RATE_BANDS; id++) {
            Types.Bucket memory b = _bucketAt(marketId, id);
            lpN += b.lpNotional;
            moment += b.weightedLnIndex;
        }
    }

    function _notionalAndEntryIndex(bytes32 swapId) internal view returns (uint256 n, uint256 idx) {
        (, , , , , n, , , , idx, , , , ) = swapCore.swapPositions(swapId);
    }

    /// The log moment through the REAL production chain, including a NEGATIVE-rate segment so one
    /// entry lands below INITIAL_INDEX and its contribution is negative (the signed branch).
    function test_spotCompound_bucketMoment_productionLifecycle() public {
        // Negative funding first: the index compounds BELOW INITIAL before the first entry.
        scRefOracle.setValue(-0.10e18);
        swapCore.updateMarketRateIndex(scFixedMarketId);
        _advanceTime(30 days);
        swapCore.updateMarketRateIndex(scFixedMarketId);
        bytes32 s1 = _buySwap(buyer1, scFixedMarketId, NOTIONAL);

        // Then positive funding: the second entry snapshots a different (rising) index.
        scRefOracle.setValue(0.15e18);
        swapCore.updateMarketRateIndex(scFixedMarketId);
        _advanceTime(2 hours);
        swapCore.updateMarketRateIndex(scFixedMarketId);
        bytes32 s2 = _buySwap(buyer2, scFixedMarketId, NOTIONAL / 2);

        (uint256 n1, uint256 i1) = _notionalAndEntryIndex(s1);
        (uint256 n2, uint256 i2) = _notionalAndEntryIndex(s2);
        assertTrue(i1 != i2, "entry indices must differ for a meaningful pin");
        assertLt(i1, INITIAL_INDEX, "first entry must sit below INITIAL (negative-log branch)");
        int256 c1 = SwapFormulas.lnIndexMoment(n1, i1);
        int256 c2 = SwapFormulas.lnIndexMoment(n2, i2);
        assertLt(c1, 0, "below-INITIAL entry contributes a negative log");

        (uint256 lpN, int256 m) = _momentTotals(scFixedMarketId);
        assertEq(lpN, n1 + n2, "lpNotional after adds");
        assertEq(m, c1 + c2, "moment == exact sum of lnIndexMoment contributions after adds");

        // Early exit s1 — removeSwapFromBucket with a live survivor (and PoolInternalsLib's
        // marginal-MTM re-add executes on the SpotCompound branch inside the exit).
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: s1, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);

        (lpN, m) = _momentTotals(scFixedMarketId);
        assertEq(lpN, n2, "survivor notional only");
        assertEq(m, c2, "survivor keeps exactly its own contribution");

        // Drain: settle s2 past expiry — the emptied slot must carry no moment residue.
        _advanceTime(DEFAULT_SWAP_TERM / 2);
        swapCore.updateMarketRateIndex(scFixedMarketId);
        _advanceTime(DEFAULT_SWAP_TERM / 2 + 1);
        swapCore.updateMarketRateIndex(scFixedMarketId);
        _settleSwap(s2);

        (lpN, m) = _momentTotals(scFixedMarketId);
        assertEq(lpN, 0, "drained");
        assertEq(m, 0, "drained buckets carry no moment residue");

        // Refill: a fresh buy must start from the exact point value, not inherit residue.
        bytes32 s3 = _buySwap(buyer1, scFixedMarketId, NOTIONAL);
        (uint256 n3, uint256 i3) = _notionalAndEntryIndex(s3);
        (, m) = _momentTotals(scFixedMarketId);
        assertEq(m, SwapFormulas.lnIndexMoment(n3, i3), "refilled bucket starts at the exact fresh value");
    }

    /// Conditional maintenance: the Cumulative production path must leave the log moment untouched.
    function test_cumulative_bucketMoment_carriesNoLnMoment() public {
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        (uint256 lpN, int256 m) = _momentTotals(fixedMarketId);
        assertGt(lpN, 0, "swap landed in a bucket");
        assertEq(m, 0, "Cumulative buckets must not carry weightedLnIndex");
    }

    /// H-01-class invariant on VirtualShareLib's SpotCompound branch: the virtual share price
    /// (expired swap virtually settled, moment virtually subtracted) must not move when a third
    /// party actually settles — the storage removal and the virtual mirror must agree.
    function test_spotCompound_virtualSharePrice_stableAcrossSettle() public {
        bytes32 s1 = _buySwap(buyer1, scFixedMarketId, NOTIONAL);
        _advanceTime(6 hours);
        swapCore.updateMarketRateIndex(scFixedMarketId);
        _buySwap(buyer2, scFixedMarketId, NOTIONAL / 2);

        _advanceTime(DEFAULT_SWAP_TERM - 6 hours + 1 hours);
        swapCore.updateMarketRateIndex(scFixedMarketId);

        uint256 pBefore = swapCore.getVirtualSharePrice(scFixedMarketId, Types.PriceMode.Fair);
        _settleSwap(s1);
        uint256 pAfter = swapCore.getVirtualSharePrice(scFixedMarketId, Types.PriceMode.Fair);
        assertEq(pAfter, pBefore, "virtual price invariant across permissionless settle (SpotCompound)");
    }

    /// LIQUIDATION removal: the fourth production removal path (Utils.liquidateSwap →
    /// removeSwapFromBucket) must subtract exactly the liquidated member's contribution while a
    /// live survivor keeps the bucket occupied — a desync here would keep NETTING with a corrupt
    /// geometric mean (presence keys on the harmonic moment), not fall back to the bracket.
    function test_spotCompound_bucketMoment_liquidationRemoval() public {
        _supplyCollateral(lp1, scFloatingMarketId, LP_AMOUNT);
        bytes32 s1 = _buySwap(buyer1, scFloatingMarketId, NOTIONAL);
        _advanceTime(1 hours);
        swapCore.updateMarketRateIndex(scFloatingMarketId);
        bytes32 s2 = _buySwap(buyer2, scFloatingMarketId, NOTIONAL / 2);

        (uint256 n1, uint256 i1) = _notionalAndEntryIndex(s1);
        (uint256 n2, uint256 i2) = _notionalAndEntryIndex(s2);
        (uint256 lpN, int256 m) = _momentTotals(scFloatingMarketId);
        assertEq(m, SwapFormulas.lnIndexMoment(n1, i1) + SwapFormulas.lnIndexMoment(n2, i2), "moment after adds");

        // Floating-payer buyers go underwater on a hard funding spike (300% for 12h ≫ the
        // 1x-leverage prefund at a 1-day term).
        scRefOracle.setValue(3e18);
        swapCore.updateMarketRateIndex(scFloatingMarketId);
        _advanceTime(12 hours);
        swapCore.updateMarketRateIndex(scFloatingMarketId);

        vm.prank(liquidator);
        swapCore.liquidateSwap(s1);

        (lpN, m) = _momentTotals(scFloatingMarketId);
        assertEq(lpN, n2, "survivor notional only after liquidation");
        assertEq(m, SwapFormulas.lnIndexMoment(n2, i2), "liquidation subtracts exactly the liquidated contribution");
        // Post-liquidation pricing smoke: the surviving bucket must still price cleanly.
        assertGt(swapCore.getVirtualSharePrice(scFloatingMarketId, Types.PriceMode.Fair), 0, "share price live");
    }

    /// BUY_FLOATING production lifecycle: bucket keying and the weighted terms ride lpRate ==
    /// baseRate (not swapRate) on the floating rate type — the moment maintenance must stay exact
    /// through the same add → early exit → drain chain as the fixed-side twin, including a
    /// below-INITIAL entry.
    function test_spotCompound_buyFloating_momentLifecycle() public {
        _supplyCollateral(lp1, scFloatingMarketId, LP_AMOUNT);

        scRefOracle.setValue(-0.10e18);
        swapCore.updateMarketRateIndex(scFloatingMarketId);
        _advanceTime(30 days);
        swapCore.updateMarketRateIndex(scFloatingMarketId);
        bytes32 s1 = _buySwap(buyer1, scFloatingMarketId, NOTIONAL);

        scRefOracle.setValue(0.15e18);
        swapCore.updateMarketRateIndex(scFloatingMarketId);
        _advanceTime(2 hours);
        swapCore.updateMarketRateIndex(scFloatingMarketId);
        bytes32 s2 = _buySwap(buyer2, scFloatingMarketId, NOTIONAL / 2);

        (uint256 n1, uint256 i1) = _notionalAndEntryIndex(s1);
        (uint256 n2, uint256 i2) = _notionalAndEntryIndex(s2);
        assertLt(i1, INITIAL_INDEX, "first entry below INITIAL (signed branch)");
        (uint256 lpN, int256 m) = _momentTotals(scFloatingMarketId);
        assertEq(lpN, n1 + n2, "lpNotional after adds");
        assertEq(m, SwapFormulas.lnIndexMoment(n1, i1) + SwapFormulas.lnIndexMoment(n2, i2), "moment after adds");

        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: s1, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);

        (lpN, m) = _momentTotals(scFloatingMarketId);
        assertEq(lpN, n2, "survivor notional only");
        assertEq(m, SwapFormulas.lnIndexMoment(n2, i2), "survivor keeps exactly its own contribution");

        _advanceTime(DEFAULT_SWAP_TERM / 2);
        swapCore.updateMarketRateIndex(scFloatingMarketId);
        _advanceTime(DEFAULT_SWAP_TERM / 2 + 1);
        swapCore.updateMarketRateIndex(scFloatingMarketId);
        _settleSwap(s2);

        (lpN, m) = _momentTotals(scFloatingMarketId);
        assertEq(lpN, 0, "drained");
        assertEq(m, 0, "drained buckets carry no moment residue");
    }

    /// High-index twin of the low-index pin: sustained positive funding compounds the index far
    /// ABOVE INITIAL (the >= INITIAL branch of lnIndexMoment at magnitude); entry stays live and
    /// the positive-log contribution is exact.
    function test_spotCompound_highIndexEntry_momentExact() public {
        scRefOracle.setValue(3e18); // extreme positive funding
        swapCore.updateMarketRateIndex(scFixedMarketId);
        _advanceTime(365 days); // CRT/Y = 3.0 -> index ~ e^3 ≈ 20x INITIAL
        swapCore.updateMarketRateIndex(scFixedMarketId);

        bytes32 s = _buySwap(buyer1, scFixedMarketId, NOTIONAL);
        (uint256 n, uint256 idx) = _notionalAndEntryIndex(s);
        assertGt(idx, 10 * INITIAL_INDEX, "index must have compounded far above INITIAL");
        (, int256 m) = _momentTotals(scFixedMarketId);
        assertGt(m, 0, "above-INITIAL entry contributes a positive log");
        assertEq(m, SwapFormulas.lnIndexMoment(n, idx), "high-index entry contributes exactly");
    }

    /// Entry never bricks across the admissible index range: deep-negative funding drives the
    /// index far below INITIAL (the naive ratio would floor to 0 and lnWad(0)-revert); the
    /// symmetric-ratio contribution must keep buySwap live and the moment exact.
    function test_spotCompound_lowIndexEntry_doesNotBrick() public {
        scRefOracle.setValue(-0.50e18); // deep negative funding
        swapCore.updateMarketRateIndex(scFixedMarketId);
        _advanceTime(600 days); // CRT/Y = -0.82 -> index ~0.44x INITIAL
        swapCore.updateMarketRateIndex(scFixedMarketId);

        bytes32 s = _buySwap(buyer1, scFixedMarketId, NOTIONAL);
        (uint256 n, uint256 idx) = _notionalAndEntryIndex(s);
        assertLt(idx, INITIAL_INDEX / 2, "index must have fallen well below INITIAL");
        (, int256 m) = _momentTotals(scFixedMarketId);
        assertEq(m, SwapFormulas.lnIndexMoment(n, idx), "deep-low entry contributes exactly");
    }
}
