// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title SpotRateConventionTest
/// @notice Integration tests for the SpotRate rate convention (true simple interest accumulation)
contract SpotRateConventionTest is BaseTest {
    // Separate oracle for SpotRate (can't reuse referenceRateOracle — already initialized as Cumulative)
    MockOracle public spotRefOracle;

    bytes32 public spotFixedMarketId;
    bytes32 public spotFloatingMarketId;

    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;
    uint256 constant INITIAL_INDEX = 1e27;
    uint256 constant MIN_INDEX = 1e6;

    function setUp() public override {
        super.setUp();

        // Deploy separate oracle for SpotRate markets
        spotRefOracle = new MockOracle();
        spotRefOracle.setValue(DEFAULT_REF_RATE); // 5%

        // Create SpotRate market pair
        (spotFixedMarketId, spotFloatingMarketId) = swapCore.createMarket(
            address(spotRefOracle),
            address(floatingBaseSwapRateOracle), // fixedBaseSwapRateOracle (un-attested: Spot slots forbid the compounded attestation)
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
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
            false, // lpWhitelistEnabled
            1, // minCollateral
            Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Fund LP
        _supplyCollateral(lp1, spotFixedMarketId, LP_AMOUNT);
        _supplyCollateral(lp1, spotFloatingMarketId, LP_AMOUNT);

        // Also fund default Cumulative markets for coexistence test
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
    }

    // ── Initialization ───────────────────────────────────────────────

    function test_spotRate_initialization() public {
        // Buy swap to observe entry index
        bytes32 swapId = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);

        // entryFloatingIndex is field index 9 in swapPositions
        (,,,,,,,,, uint256 entryFloatingIndex,,,,) = swapCore.swapPositions(swapId);
        assertEq(entryFloatingIndex, INITIAL_INDEX, "SpotRate should start at INITIAL_INDEX (1e27)");

        // Share price should be WAD (1:1) with no active swaps affecting it meaningfully
        uint256 sharePrice = swapCore.getPoolSharePrice(spotFixedMarketId);
        assertTrue(sharePrice > 0, "share price should be positive");
    }

    // ── Simple interest accumulation ─────────────────────────────────

    function test_spotRate_simpleInterestAccumulation() public {
        // 5% rate for 1 year should produce index = 1.05e27 exactly
        vm.warp(block.timestamp + SECONDS_IN_YEAR);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        // Buy swap to observe the current index
        bytes32 swapId = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 entryFloatingIndex,,,,) = swapCore.swapPositions(swapId);

        // CRT = 0.05e18 * 31536000 = 1576800000000000000000000
        // index = 1e27 * (WAD*YEAR + CRT) / (WAD*YEAR) = 1e27 * 1.05 = 1.05e27
        assertEq(entryFloatingIndex, 1.05e27, "5% for 1 year should produce exactly 1.05e27");
    }

    // ── Frequency independence ───────────────────────────────────────

    function test_spotRate_frequencyIndependence() public {
        // Scenario A: single update after 1 year
        uint256 snap = vm.snapshotState();

        vm.warp(block.timestamp + SECONDS_IN_YEAR);
        swapCore.updateMarketRateIndex(spotFixedMarketId);
        bytes32 swapA = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 indexA,,,,) = swapCore.swapPositions(swapA);

        // Scenario B: 365 daily updates
        vm.revertToState(snap);

        for (uint256 i = 0; i < 365; i++) {
            vm.warp(vm.getBlockTimestamp() + 86400);
            swapCore.updateMarketRateIndex(spotFixedMarketId);
        }
        // Advance remaining seconds (SECONDS_IN_YEAR - 365 * 86400 = 31536000 - 31536000 = 0 for non-leap year)
        bytes32 swapB = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 indexB,,,,) = swapCore.swapPositions(swapB);

        assertEq(indexA, indexB, "simple interest must be frequency-independent");
    }

    // ── Negative rate ────────────────────────────────────────────────

    function test_spotRate_negativeRate() public {
        // -10% for 1 year → index = 0.9e27
        spotRefOracle.setValue(-0.10e18);

        vm.warp(block.timestamp + SECONDS_IN_YEAR);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        bytes32 swapId = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 index1,,,,) = swapCore.swapPositions(swapId);
        assertEq(index1, 0.9e27, "-10% for 1 year should produce 0.9e27");
    }

    function test_spotRate_extremeNegativeRate_clampsAtMinIndex() public {
        // -200% for 1 year from INITIAL_INDEX → multiplier < 0 → MIN_INDEX
        spotRefOracle.setValue(-2.0e18);

        vm.warp(block.timestamp + SECONDS_IN_YEAR);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        // Verify the index did floor at MIN_INDEX
        (uint256 storedIndex, , , ) = swapCore.getOracleIndexData(address(spotRefOracle));
        assertEq(storedIndex, MIN_INDEX, "extreme negative should clamp oracle index at MIN_INDEX");

        // Buy swap must now revert with E728 — the floor gate refuses entry to prevent the
        // recovery-amplification exploit (see MinIndexFloorGate.t.sol for full coverage).
        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E728.selector);
        swapCore.buySwap(spotFixedMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
    }

    // ── Rate change mid-period ───────────────────────────────────────

    function test_spotRate_rateChangeMidPeriod() public {
        // 5% for 6 months, then 10% for 6 months → effective 7.5% over 1 year → 1.075e27
        uint256 halfYear = SECONDS_IN_YEAR / 2;

        vm.warp(block.timestamp + halfYear);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        spotRefOracle.setValue(0.10e18); // switch to 10%

        vm.warp(block.timestamp + halfYear);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        bytes32 swapId = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 entryFloatingIndex,,,,) = swapCore.swapPositions(swapId);
        assertEq(entryFloatingIndex, 1.075e27, "5% + 10% averaged over year should give 1.075e27");
    }

    // ── Convention mismatch ──────────────────────────────────────────

    function test_spotRate_conventionMismatchReverts() public {
        // referenceRateOracle is already initialized as Cumulative by BaseTest
        // Attempting to create a SpotRate market with same oracle should revert
        vm.expectRevert(Errors.E607.selector);
        swapCore.createMarket(
            address(referenceRateOracle), // already Cumulative
            address(floatingBaseSwapRateOracle), // fixedBaseSwapRateOracle (un-attested: Spot slots forbid the compounded attestation)
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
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
            Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    // ── Full swap lifecycle ──────────────────────────────────────────

    function test_spotRate_fullSwapLifecycle() public {
        bytes32 swapId = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);

        // Advance past expiry and create snapshots
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM / 2);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        vm.warp(block.timestamp + DEFAULT_SWAP_TERM / 2 + 1);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        // Settle
        _settleSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "swap should settle successfully");

        uint256 payout = swapCore.settlementPayouts(swapId);
        assertTrue(payout > 0, "settlement payout should be non-zero");
    }

    // ── Fresh index projection ───────────────────────────────────────

    function test_spotRate_freshIndexProjection() public {
        bytes32 swapId = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);

        // Advance time but do NOT call updateMarketRateIndex
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM + 1);

        // getSwapNetAmount uses _getFreshIndex internally for MtM
        (uint256 netAmount,) = swapCore.getSwapNetAmount(swapId);
        // Should return a non-zero result even without an explicit update
        assertTrue(netAmount > 0, "fresh index projection should produce non-zero net amount");
    }

    // ── Coexistence with Cumulative ──────────────────────────────────

    function test_spotRate_coexistenceWithCumulative() public {
        // Buy swaps on both convention types
        bytes32 cumulativeSwap = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        bytes32 spotSwap = _buySwap(buyer2, spotFixedMarketId, NOTIONAL);

        // Advance past expiry
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM + 1);

        // Update both market indices
        swapCore.updateMarketRateIndex(fixedMarketId);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        // Settle both
        _settleSwap(cumulativeSwap);
        _settleSwap(spotSwap);

        (, , , bool settled1) = _getSwapState(cumulativeSwap);
        (, , , bool settled2) = _getSwapState(spotSwap);
        assertTrue(settled1, "Cumulative swap should settle");
        assertTrue(settled2, "SpotRate swap should settle");
    }

    // ── Zero elapsed ─────────────────────────────────────────────────

    function test_spotRate_zeroElapsed() public {
        // Advance and update to move past initial state
        vm.warp(block.timestamp + 3600);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        bytes32 swap1 = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 index1,,,,) = swapCore.swapPositions(swap1);

        // Update again in the same block (zero elapsed)
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        bytes32 swap2 = _buySwap(buyer2, spotFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 index2,,,,) = swapCore.swapPositions(swap2);

        assertEq(index1, index2, "zero elapsed should return cached index");
    }

    // ── getSwapNetAmount graceful fallback (no E450 revert) ─────────

    function test_getSwapNetAmount_expiredSwap_noRevert() public {
        // Buy a swap, let it expire, call getSwapNetAmount without
        // updating the rate index first. Should NOT revert.
        bytes32 swapId = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);

        // Advance past expiry without calling updateMarketRateIndex
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM + 1);

        // This previously would revert with E450 if getIndexAt returned 0
        (uint256 netAmount,) = swapCore.getSwapNetAmount(swapId);
        assertTrue(netAmount > 0, "expired swap should return non-zero net");
    }

    function test_getSwapNetAmount_expiredSwap_withUpdate() public {
        // Buy swap, update index, expire, update again, then query
        bytes32 swapId = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);

        // Create mid-term snapshot
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM / 2);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        // Advance past expiry and update again
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM / 2 + 1);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        // getSwapNetAmount should use interpolated expiry index
        (uint256 netAmount,) = swapCore.getSwapNetAmount(swapId);
        assertTrue(netAmount > 0, "should use interpolated expiry index");
    }

    // ── Bucket arithmetic-moment maintenance (production path) ───────

    /// @dev Sum lpNotional and weightedEntryIndex over the whole bucket id space
    ///      (numBuckets × NUM_RATE_BANDS; occupancy words live at OCCUPANCY_KEY_BASE+, outside it).
    ///      Summing over all buckets makes the assertions independent of which bucket each swap lands in.
    function _momentTotals(bytes32 marketId) internal view returns (uint256 lpN, uint256 moment) {
        for (uint256 id = 0; id < DEFAULT_NUM_BUCKETS * Utils.NUM_RATE_BANDS; id++) {
            Types.Bucket memory b = _bucketAt(marketId, id);
            lpN += b.lpNotional;
            moment += b.weightedEntryIndex;
        }
    }

    function _notionalAndEntryIndex(bytes32 swapId) internal view returns (uint256 n, uint256 idx) {
        (, , , , , n, , , , idx, , , , ) = swapCore.swapPositions(swapId);
    }

    /// The arithmetic moment through the REAL production chain: buySwap → early exit with a live
    /// survivor → settlement drain → refill. Pins that SwapCore plumbs the SpotRate convention into
    /// Utils.add/removeSwapFromBucket (and PoolInternalsLib's marginal-MTM re-add executes on the
    /// SpotRate branch during the early exit) and that the moment tracks Σ n·entryIdx exactly.
    function test_spotRate_bucketMoment_productionLifecycle() public {
        bytes32 s1 = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);
        // Let the index accrue so the second entry snapshots a genuinely different entryFloatingIndex.
        _advanceTime(2 hours);
        swapCore.updateMarketRateIndex(spotFixedMarketId);
        bytes32 s2 = _buySwap(buyer2, spotFixedMarketId, NOTIONAL / 2);

        (uint256 n1, uint256 i1) = _notionalAndEntryIndex(s1);
        (uint256 n2, uint256 i2) = _notionalAndEntryIndex(s2);
        assertTrue(i1 != i2, "entry indices must differ for a meaningful pin");

        (uint256 lpN, uint256 m) = _momentTotals(spotFixedMarketId);
        assertEq(lpN, n1 + n2, "lpNotional after adds");
        assertEq(m, n1 * i1 + n2 * i2, "moment == exact sum of n*entryIdx after adds");

        // Early exit s1 — removeSwapFromBucket with a live survivor.
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: s1, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);

        (lpN, m) = _momentTotals(spotFixedMarketId);
        assertEq(lpN, n2, "survivor notional only");
        assertEq(m, n2 * i2, "survivor keeps exactly its own contribution");

        // Drain: settle s2 past expiry — the emptied slot must carry no moment residue.
        _advanceTime(DEFAULT_SWAP_TERM / 2);
        swapCore.updateMarketRateIndex(spotFixedMarketId);
        _advanceTime(DEFAULT_SWAP_TERM / 2 + 1);
        swapCore.updateMarketRateIndex(spotFixedMarketId);
        _settleSwap(s2);

        (lpN, m) = _momentTotals(spotFixedMarketId);
        assertEq(lpN, 0, "drained");
        assertEq(m, 0, "drained buckets carry no moment residue");

        // Refill: a fresh buy must start from the exact point value, not inherit residue.
        bytes32 s3 = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);
        (uint256 n3, uint256 i3) = _notionalAndEntryIndex(s3);
        (, m) = _momentTotals(spotFixedMarketId);
        assertEq(m, n3 * i3, "refilled bucket starts at the exact fresh value");
    }

    /// weightedEntryIndex is now maintained on EVERY convention (it anchors BucketBoundsLib's
    /// certified box tightening — the arithmetic index mean/second-moment feed the entry-index
    /// dimension). It is CONSUMED for netting on SpotRate only; on Cumulative it is maintained but
    /// unread by the netting path. So on a Cumulative buy the moment must be the swap's exact
    /// contribution (notional * entryFloatingIndex), not zero.
    function test_cumulative_bucketMoment_maintainedForCertifier() public {
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        (uint256 lpN, uint256 m) = _momentTotals(fixedMarketId);
        assertGt(lpN, 0, "swap landed in a bucket");
        assertGt(m, 0, "Cumulative now maintains weightedEntryIndex for the certifier");
    }

    /// H-01-class invariant on VirtualShareLib's SpotRate branch: the virtual share price (expired
    /// swap virtually settled, moment virtually subtracted) must not move when a third party
    /// actually settles — the storage removal (Utils) and the virtual mirror must agree.
    function test_spotRate_virtualSharePrice_stableAcrossSettle() public {
        bytes32 s1 = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);
        _advanceTime(6 hours);
        swapCore.updateMarketRateIndex(spotFixedMarketId);
        _buySwap(buyer2, spotFixedMarketId, NOTIONAL / 2);

        // s1 expired-unsettled, s2 (bought 6h later) still live.
        _advanceTime(DEFAULT_SWAP_TERM - 6 hours + 1 hours);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        uint256 pBefore = swapCore.getVirtualSharePrice(spotFixedMarketId, Types.PriceMode.Fair);
        _settleSwap(s1);
        uint256 pAfter = swapCore.getVirtualSharePrice(spotFixedMarketId, Types.PriceMode.Fair);
        assertEq(pAfter, pBefore, "virtual price invariant across permissionless settle (SpotRate)");
    }
}
