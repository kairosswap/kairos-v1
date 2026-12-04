// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/lib/RateIndexLib.sol";
import "../contracts/lib/SwapFormulas.sol";
import "../contracts/interfaces/Types.sol";
import "./mocks/MockOracle.sol";

/// @notice Thin harness that owns RateIndexLib storage and exposes internal functions for testing
contract RateIndexHarness {
    using RateIndexLib for RateIndexLib.RateIndex;

    RateIndexLib.RateIndex internal rateIndex;

    function initialize(address oracle, Types.RateConvention convention) external {
        rateIndex.initialize(oracle, convention);
    }

    function update(address oracle) external returns (uint256) {
        return rateIndex.update(oracle);
    }

    function getIndexAt(address oracle, uint256 targetTime) external view returns (uint256) {
        return rateIndex.getIndexAt(oracle, targetTime);
    }

    function getIndex(address oracle) external view returns (uint256) {
        return rateIndex.getIndex(oracle);
    }

    function getCumulativeRateTime(address oracle) external view returns (int256) {
        return rateIndex.getCumulativeRateTime(oracle);
    }

    function getSnapshotCount(address oracle) external view returns (uint256) {
        return rateIndex.snapshots[oracle].length;
    }

    function getSnapshot(address oracle, uint256 idx) external view returns (uint48 timestamp, uint208 indexValue) {
        RateIndexLib.Snapshot storage s = rateIndex.snapshots[oracle][idx];
        return (s.timestamp, s.indexValue);
    }

    /// @dev Test-only: inject a raw snapshot to construct exact bracketing pairs
    ///      (e.g. a decreasing near-floor pair) that the SpotRate update() path
    ///      cannot deterministically reproduce. Timestamps must be appended in
    ///      strictly increasing order for getIndexAt's binary search to hold.
    function pushSnapshot(address oracle, uint48 ts, uint208 val) external {
        rateIndex.snapshots[oracle].push(RateIndexLib.Snapshot(ts, val));
    }

    function getLastAppendTime(address oracle) external view returns (uint256) {
        return rateIndex.lastAppendTime[oracle];
    }

    function hasSnapshotAtOrAfter(address oracle, uint256 targetTime) external view returns (bool) {
        return rateIndex.hasSnapshotAtOrAfter(oracle, targetTime);
    }

    function getIndexAtVirtual(
        address oracle,
        uint256 targetTime,
        uint256 virtualTs,
        uint256 virtualIdx
    ) external view returns (uint256) {
        return rateIndex.getIndexAtVirtual(oracle, targetTime, virtualTs, virtualIdx);
    }
}

/// @title RateIndexSnapshotTest
/// @notice Unit tests for getIndexAt() binary search, interpolation, extrapolation, and snapshot dedup
contract RateIndexSnapshotTest is Test {
    RateIndexHarness public harness;
    MockOracle public oracle;

    uint256 constant INITIAL_INDEX = 1e27;
    uint256 constant WAD = 1e18;
    uint256 constant SECONDS_IN_YEAR = 31536000;
    uint256 constant MIN_SNAPSHOT_GAP = 12;

    function setUp() public {
        harness = new RateIndexHarness();
        oracle = new MockOracle();
        oracle.setValue(0.05e18); // 5% rate

        vm.warp(1000); // ensure non-zero starting timestamp
        harness.initialize(address(oracle), Types.RateConvention.SpotRate);
        // First snapshot: t=1000, index=INITIAL_INDEX
    }

    // ── Edge cases: before / at / after single snapshot ──────────────

    function test_targetBeforeFirstSnapshot_returnsFirstSnapshotValue() public view {
        // When target is before the first snapshot, return the first snapshot's value
        // (conservative zero-growth assumption — prevents E450 bricking on settlement)
        assertEq(harness.getIndexAt(address(oracle), 999), INITIAL_INDEX, "before first snapshot should return first snapshot value");
        assertEq(harness.getIndexAt(address(oracle), 0), INITIAL_INDEX, "t=0 should return first snapshot value");
    }

    function test_singleSnapshot_exactMatch() public view {
        assertEq(harness.getIndexAt(address(oracle), 1000), INITIAL_INDEX, "exact match should return INITIAL_INDEX");
    }

    function test_singleSnapshot_targetAfter_zeroGrowth() public view {
        // With only one snapshot, extrapolation has no second point — returns same value (zero growth)
        assertEq(harness.getIndexAt(address(oracle), 2000), INITIAL_INDEX, "single snapshot should assume zero growth");
        assertEq(harness.getIndexAt(address(oracle), 100000), INITIAL_INDEX, "far future should still return INITIAL_INDEX");
    }

    // ── Two snapshots: exact match ───────────────────────────────────

    function test_twoSnapshots_exactMatchFirst() public {
        vm.warp(1100);
        harness.update(address(oracle));

        assertEq(harness.getIndexAt(address(oracle), 1000), INITIAL_INDEX, "exact match on first snapshot");
    }

    function test_twoSnapshots_exactMatchSecond() public {
        vm.warp(1100);
        harness.update(address(oracle));

        uint256 secondIndex = harness.getIndex(address(oracle));
        assertEq(harness.getIndexAt(address(oracle), 1100), secondIndex, "exact match on second snapshot");
    }

    // ── Two snapshots: interpolation ─────────────────────────────────

    function test_twoSnapshots_interpolation() public {
        vm.warp(1100);
        harness.update(address(oracle));

        uint256 index2 = harness.getIndex(address(oracle));
        // Midpoint at t=1050 should be linear average
        uint256 expected = INITIAL_INDEX + (index2 - INITIAL_INDEX) / 2;
        uint256 result = harness.getIndexAt(address(oracle), 1050);
        assertEq(result, expected, "midpoint interpolation should be exact linear average");
    }

    function test_twoSnapshots_interpolation_quarterPoint() public {
        vm.warp(1100);
        harness.update(address(oracle));

        uint256 index2 = harness.getIndex(address(oracle));
        // Quarter point at t=1025: 25/100 of the way
        uint256 indexDelta = index2 - INITIAL_INDEX;
        uint256 expected = INITIAL_INDEX + (indexDelta * 25) / 100;
        uint256 result = harness.getIndexAt(address(oracle), 1025);
        assertEq(result, expected, "quarter-point interpolation");
    }

    // ── Two snapshots: extrapolation ─────────────────────────────────

    function test_twoSnapshots_extrapolation() public {
        vm.warp(1100);
        harness.update(address(oracle));

        uint256 index2 = harness.getIndex(address(oracle));
        uint256 indexDelta = index2 - INITIAL_INDEX;

        // Query at t=1200 (100s past last snapshot)
        // _extrapolate: extrapDelta=100, extrapElapsed=200, result = prevIdx + indexDelta * 200 / 100
        uint256 expected = INITIAL_INDEX + indexDelta * 2;
        uint256 result = harness.getIndexAt(address(oracle), 1200);
        assertEq(result, expected, "extrapolation should extend linear slope");
    }

    // ── Many snapshots: binary search ────────────────────────────────

    function test_manySnapshots_binarySearch() public {
        // Create 20 snapshots at 100s intervals: t=1000 (setUp), 1100, 1200, ..., 2900
        uint256[] memory indices = new uint256[](20);
        indices[0] = INITIAL_INDEX;

        for (uint256 i = 1; i < 20; i++) {
            vm.warp(1000 + i * 100);
            harness.update(address(oracle));
            indices[i] = harness.getIndex(address(oracle));
        }

        assertEq(harness.getSnapshotCount(address(oracle)), 20, "should have 20 snapshots");

        // Exact match on snapshot 10 (t=2000)
        assertEq(harness.getIndexAt(address(oracle), 2000), indices[10], "exact match snap[10]");

        // Exact match on first (t=1000)
        assertEq(harness.getIndexAt(address(oracle), 1000), indices[0], "exact match snap[0]");

        // Exact match on last (t=2900)
        assertEq(harness.getIndexAt(address(oracle), 2900), indices[19], "exact match snap[19]");

        // Interpolation: t=1550 between snap[5] (t=1500) and snap[6] (t=1600)
        uint256 delta56 = indices[6] - indices[5];
        uint256 expected1550 = indices[5] + (delta56 * 50) / 100;
        assertEq(harness.getIndexAt(address(oracle), 1550), expected1550, "interpolation between snap[5] and snap[6]");

        // Interpolation: t=2875 between snap[18] (t=2800) and snap[19] (t=2900)
        uint256 delta1819 = indices[19] - indices[18];
        uint256 expected2875 = indices[18] + (delta1819 * 75) / 100;
        assertEq(harness.getIndexAt(address(oracle), 2875), expected2875, "interpolation between snap[18] and snap[19]");

        // Before first: t=999 — returns first snapshot value (conservative zero-growth)
        assertEq(harness.getIndexAt(address(oracle), 999), INITIAL_INDEX, "before first snapshot returns first snapshot value");

        // Extrapolation: t=3000 (100s past snap[19] at t=2900)
        // Uses snap[18] and snap[19] for extrapolation
        uint256 extrapDelta = 100; // 2900 - 2800
        uint256 extrapElapsed = 200; // 3000 - 2800
        uint256 expected3000 = indices[18] + (delta1819 * extrapElapsed) / extrapDelta;
        assertEq(harness.getIndexAt(address(oracle), 3000), expected3000, "extrapolation past last snapshot");
    }

    // ── Dedup behavior ───────────────────────────────────────────────

    function test_dedup_withinGap_overwritesSameSlot() public {
        assertEq(harness.getSnapshotCount(address(oracle)), 1, "starts with 1 snapshot");

        // Update 5s later (within MIN_SNAPSHOT_GAP of 12)
        vm.warp(1005);
        harness.update(address(oracle));

        assertEq(harness.getSnapshotCount(address(oracle)), 1, "should still have 1 snapshot (deduped)");

        (uint48 ts,) = harness.getSnapshot(address(oracle), 0);
        assertEq(ts, 1005, "timestamp should be updated to 1005");
    }

    function test_dedup_atExactBoundary_createsNewSlot() public {
        assertEq(harness.getSnapshotCount(address(oracle)), 1, "starts with 1 snapshot");

        // Update exactly 12s later (condition is < 12, so 12 is NOT deduped)
        vm.warp(1012);
        harness.update(address(oracle));

        assertEq(harness.getSnapshotCount(address(oracle)), 2, "12s gap should create new slot");

        (uint48 ts0,) = harness.getSnapshot(address(oracle), 0);
        (uint48 ts1,) = harness.getSnapshot(address(oracle), 1);
        assertEq(ts0, 1000, "first snapshot timestamp preserved");
        assertEq(ts1, 1012, "second snapshot at t=1012");
    }

    function test_dedup_atElevenSeconds_overwritesSameSlot() public {
        assertEq(harness.getSnapshotCount(address(oracle)), 1, "starts with 1 snapshot");

        // 11s is < 12, so should dedup
        vm.warp(1011);
        harness.update(address(oracle));

        assertEq(harness.getSnapshotCount(address(oracle)), 1, "11s gap should dedup");

        (uint48 ts,) = harness.getSnapshot(address(oracle), 0);
        assertEq(ts, 1011, "timestamp should be updated to 1011");
    }

    // ── Decreasing index (negative rate) ─────────────────────────────

    function test_decreasingIndex_interpolationAndExtrapolation() public {
        // Change to negative rate
        oracle.setValue(-0.10e18); // -10%

        // Create second snapshot with decreased index
        vm.warp(1100);
        harness.update(address(oracle));

        uint256 index2 = harness.getIndex(address(oracle));
        assertTrue(index2 < INITIAL_INDEX, "negative rate should decrease index");

        // Interpolation at midpoint: should be between index2 and INITIAL_INDEX
        uint256 midpoint = harness.getIndexAt(address(oracle), 1050);
        uint256 indexDelta = INITIAL_INDEX - index2;
        uint256 expectedMid = INITIAL_INDEX - (indexDelta * 50) / 100;
        assertEq(midpoint, expectedMid, "interpolation with decreasing index");
        assertTrue(midpoint < INITIAL_INDEX, "midpoint should be below initial");
        assertTrue(midpoint > index2, "midpoint should be above final");

        // Extrapolation: should continue decreasing
        uint256 extrapolated = harness.getIndexAt(address(oracle), 1200);
        assertTrue(extrapolated < index2, "extrapolation should continue decreasing");
    }

    // ── Extrapolation floor ──────────────────────────────────────────

    function test_extrapolationFloor_clampsAtMinIndex() public {
        // Set a very negative rate to get a significantly decreased second snapshot
        oracle.setValue(-0.50e18); // -50%

        // Create second snapshot 1 year later for a big decrease
        vm.warp(1000 + SECONDS_IN_YEAR);
        harness.update(address(oracle));

        uint256 index2 = harness.getIndex(address(oracle));
        assertTrue(index2 < INITIAL_INDEX, "index should have decreased");

        // Extrapolate very far into the future — should clamp at MIN_INDEX, not underflow
        uint256 farFuture = 1000 + SECONDS_IN_YEAR * 100;
        uint256 result = harness.getIndexAt(address(oracle), farFuture);
        assertEq(result, SwapFormulas.MIN_INDEX, "extreme negative extrapolation should clamp at MIN_INDEX");
    }

    // ── L-40: decreasing extrapolation must never resolve below MIN_INDEX ──
    //
    // A decreasing snapshot pair near the floor can project a positive value
    // below MIN_INDEX through the partial-drop branch (`prevIdx - projected`),
    // not only when the projection fully consumes prevIdx. Snapshots are injected
    // directly to bracket the floor precisely: prevIdx=3e6, lastIdx=2e6 over a
    // 100s delta, both above MIN_INDEX and decreasing.

    function test_extrapolation_partialDrop_belowFloor_clampsAtMinIndex() public {
        address mkt = address(0xBEEF);
        harness.pushSnapshot(mkt, 1000, 3e6);
        harness.pushSnapshot(mkt, 1100, 2e6);

        // projected = 2.5e6 < prevIdx (3e6), so the partial-drop branch is taken;
        // prevIdx - projected = 0.5e6 would be below MIN_INDEX — must clamp up.
        uint256 result = harness.getIndexAt(mkt, 1250);
        assertEq(result, SwapFormulas.MIN_INDEX, "sub-floor partial-drop extrapolation must clamp at MIN_INDEX");
        assertGe(result, SwapFormulas.MIN_INDEX, "result never below MIN_INDEX");
    }

    function test_extrapolation_partialDrop_aboveFloor_notClamped() public {
        // Regression guard against over-clamping: a partial-drop result that is
        // legitimately above MIN_INDEX must pass through unchanged.
        address mkt = address(0xCAFE);
        harness.pushSnapshot(mkt, 1000, 3e6);
        harness.pushSnapshot(mkt, 1100, 2e6);

        // At targetTime=1150: projected = 1e6 * 150 / 100 = 1.5e6; prevIdx - projected = 1.5e6 > MIN_INDEX.
        uint256 result = harness.getIndexAt(mkt, 1150);
        assertEq(result, 1.5e6, "above-floor partial drop must be returned exactly (no over-clamp)");
    }

    function test_extrapolation_fullConsumption_belowFloor_clampsAtMinIndex() public {
        // The pre-existing full-consumption branch (projected >= prevIdx), exercised
        // via direct injection for completeness alongside the partial-drop case.
        address mkt = address(0xD00D);
        harness.pushSnapshot(mkt, 1000, 3e6);
        harness.pushSnapshot(mkt, 1100, 2e6);

        // At targetTime=1400: projected = 1e6 * 400 / 100 = 4e6 >= prevIdx (3e6) -> MIN_INDEX.
        uint256 result = harness.getIndexAt(mkt, 1400);
        assertEq(result, SwapFormulas.MIN_INDEX, "full-consumption extrapolation clamps at MIN_INDEX");
    }

    // ── Guard: update() on uninitialized oracle reverts E608 ────────

    function test_update_uninitializedOracle_revertsE608() public {
        MockOracle uninitOracle = new MockOracle();
        uninitOracle.setValue(0.05e18);

        // update() without initialize() should revert E608
        vm.expectRevert(Errors.E608.selector);
        harness.update(address(uninitOracle));
    }

    // ── Guard: convention mismatch reverts E607 ─────────────────────

    function test_initialize_conventionMismatch_revertsE607() public {
        // oracle is already initialized as SpotRate in setUp()
        // Re-initializing with Cumulative should revert E607
        vm.expectRevert(Errors.E607.selector);
        harness.initialize(address(oracle), Types.RateConvention.Cumulative);
    }

    function test_initialize_sameConvention_noOp() public {
        // Re-initializing with same convention should be a no-op (no revert)
        uint256 indexBefore = harness.getIndex(address(oracle));
        harness.initialize(address(oracle), Types.RateConvention.SpotRate);
        uint256 indexAfter = harness.getIndex(address(oracle));
        assertEq(indexBefore, indexAfter, "re-init with same convention should be no-op");
    }

    // ── indexFromCumulativeRateTime MIN_INDEX floor ──────────────────

    function test_minIndexFloor_extremeNegativeRate() public {
        // -200% rate for 1 year: CRT = -2e18 * 31536000 -> multiplier < 0 -> MIN_INDEX
        oracle.setValue(-2.0e18);

        vm.warp(1000 + SECONDS_IN_YEAR);
        harness.update(address(oracle));

        uint256 idx = harness.getIndex(address(oracle));
        assertEq(idx, SwapFormulas.MIN_INDEX, "extreme negative should clamp at MIN_INDEX");
    }

    function test_minIndexFloor_exactlyNegative100Percent() public {
        // -100% rate for 1 year: CRT = -1e18 * 31536000 -> multiplier = 0 -> MIN_INDEX
        oracle.setValue(-1.0e18);

        vm.warp(1000 + SECONDS_IN_YEAR);
        harness.update(address(oracle));

        uint256 idx = harness.getIndex(address(oracle));
        assertEq(idx, SwapFormulas.MIN_INDEX, "-100% for 1 year should clamp at MIN_INDEX");
    }

    function test_minIndexFloor_slightlyAboveThreshold() public {
        // -99% rate for 1 year: multiplier slightly above 0 -> very small but above MIN_INDEX?
        // CRT = -0.99e18 * 31536000 -> multiplier = wadYear - 0.99*wadYear = 0.01*wadYear
        // index = 1e27 * 0.01 = 1e25 -> well above MIN_INDEX (1e6)
        oracle.setValue(-0.99e18);

        vm.warp(1000 + SECONDS_IN_YEAR);
        harness.update(address(oracle));

        uint256 idx = harness.getIndex(address(oracle));
        assertTrue(idx > SwapFormulas.MIN_INDEX, "-99% should produce index above MIN_INDEX");
        // 1% of INITIAL_INDEX = 1e25
        assertEq(idx, INITIAL_INDEX / 100, "-99% for 1 year should give 0.01 * INITIAL_INDEX");
    }
}

/// @title RateIndexCompoundTest
/// @notice Unit tests for SpotCompoundRate convention using the RateIndexHarness
contract RateIndexCompoundTest is Test {
    RateIndexHarness public harness;
    RateIndexHarness public harnessSpot; // separate harness for SpotRate comparison
    MockOracle public oracle;
    MockOracle public oracleSpot;

    uint256 constant INITIAL_INDEX = 1e27;
    uint256 constant WAD = 1e18;
    uint256 constant SECONDS_IN_YEAR = 31536000;
    uint256 constant MIN_INDEX = 1e6;
    uint256 constant MIN_SNAPSHOT_GAP = 12;

    function setUp() public {
        harness = new RateIndexHarness();
        harnessSpot = new RateIndexHarness();
        oracle = new MockOracle();
        oracleSpot = new MockOracle();
        oracle.setValue(0.05e18); // 5% rate
        oracleSpot.setValue(0.05e18);

        vm.warp(1000);
        harness.initialize(address(oracle), Types.RateConvention.SpotCompoundRate);
        harnessSpot.initialize(address(oracleSpot), Types.RateConvention.SpotRate);
    }

    // ── Initialization ───────────────────────────────────────────────

    function test_compound_initialization() public view {
        assertEq(harness.getIndex(address(oracle)), INITIAL_INDEX, "should start at INITIAL_INDEX");
        assertEq(harness.getCumulativeRateTime(address(oracle)), 0, "CRT should start at 0");
        assertEq(harness.getSnapshotCount(address(oracle)), 1, "should have 1 initial snapshot");
    }

    // ── CRT accumulation equivalence ─────────────────────────────────

    function test_compound_crtAccumulationSameAsSpotRate() public {
        // Same oracle rate and same elapsed -> same CRT value (only index derivation differs)
        vm.warp(1000 + SECONDS_IN_YEAR);
        harness.update(address(oracle));
        harnessSpot.update(address(oracleSpot));

        int256 crtCompound = harness.getCumulativeRateTime(address(oracle));
        int256 crtSpot = harnessSpot.getCumulativeRateTime(address(oracleSpot));

        assertEq(crtCompound, crtSpot, "CRT accumulation should be identical regardless of convention");
        // Expected CRT = 0.05e18 * 31536000
        int256 expectedCRT = 0.05e18 * int256(SECONDS_IN_YEAR);
        assertEq(crtCompound, expectedCRT, "CRT should equal rate * elapsed");
    }

    // ── Compound index values ────────────────────────────────────────

    function test_compound_5pct_1year() public {
        vm.warp(1000 + SECONDS_IN_YEAR);
        harness.update(address(oracle));

        uint256 idx = harness.getIndex(address(oracle));
        // exp(0.05) ≈ 1.051271096376024
        uint256 expectedIndex = 1_051271096376024000e9;
        assertApproxEqAbs(idx, expectedIndex, 1e18, "5% compound for 1 year");
    }

    function test_compound_negativeRate_exponentialDecay() public {
        oracle.setValue(-0.10e18);

        vm.warp(1000 + SECONDS_IN_YEAR);
        harness.update(address(oracle));

        uint256 idx = harness.getIndex(address(oracle));
        // exp(-0.1) ≈ 0.904837418035960
        uint256 expectedIndex = 904837418035959500e9;
        assertApproxEqAbs(idx, expectedIndex, 1e18, "-10% compound for 1 year");
    }

    function test_compound_indexHigherThanSpotRate() public {
        // For positive rates, compound index > simple interest index
        vm.warp(1000 + SECONDS_IN_YEAR);
        harness.update(address(oracle));
        harnessSpot.update(address(oracleSpot));

        uint256 compoundIdx = harness.getIndex(address(oracle));
        uint256 spotIdx = harnessSpot.getIndex(address(oracleSpot));

        assertTrue(compoundIdx > spotIdx, "compound > simple for positive rates");
        // SpotRate: 1.05e27, SpotCompoundRate: ~1.05127e27
        assertEq(spotIdx, 1.05e27, "SpotRate index should be exactly 1.05e27");
    }

    // ── MIN_INDEX floor ──────────────────────────────────────────────

    function test_compound_minIndexFloor_extremeNegativeRate() public {
        // -4200% for 1 year -> exponent = -42 -> below expWad lower bound -> 0 -> MIN_INDEX
        oracle.setValue(-42.0e18);

        vm.warp(1000 + SECONDS_IN_YEAR);
        harness.update(address(oracle));

        uint256 idx = harness.getIndex(address(oracle));
        assertEq(idx, MIN_INDEX, "extreme negative should clamp at MIN_INDEX");
    }

    function test_compound_neg200pct_stillAboveMinIndex() public {
        // -200% with compound: exp(-2) ≈ 0.1353 -> well above MIN_INDEX
        // Unlike SpotRate which clamps at MIN_INDEX for -200%
        oracle.setValue(-2.0e18);

        vm.warp(1000 + SECONDS_IN_YEAR);
        harness.update(address(oracle));

        uint256 idx = harness.getIndex(address(oracle));
        assertTrue(idx > MIN_INDEX, "compound -200% should be above MIN_INDEX");
        // exp(-2) * 1e27 ≈ 1.353e26
        assertApproxEqAbs(idx, 135335283236612691e9, 1e18, "-200% compound index");
    }

    // ── Convention mismatch ──────────────────────────────────────────

    function test_compound_conventionMismatch_revertsE607() public {
        // oracle already initialized as SpotCompoundRate
        vm.expectRevert(Errors.E607.selector);
        harness.initialize(address(oracle), Types.RateConvention.SpotRate);
    }

    function test_compound_conventionMismatch_withCumulative() public {
        vm.expectRevert(Errors.E607.selector);
        harness.initialize(address(oracle), Types.RateConvention.Cumulative);
    }

    function test_compound_sameConvention_noOp() public {
        uint256 indexBefore = harness.getIndex(address(oracle));
        harness.initialize(address(oracle), Types.RateConvention.SpotCompoundRate);
        uint256 indexAfter = harness.getIndex(address(oracle));
        assertEq(indexBefore, indexAfter, "re-init with same convention should be no-op");
    }

    // ── Snapshot interpolation with compound growth ──────────────────

    function test_compound_interpolation() public {
        vm.warp(1100);
        harness.update(address(oracle));

        uint256 index2 = harness.getIndex(address(oracle));
        // Linear interpolation at midpoint
        uint256 expected = INITIAL_INDEX + (index2 - INITIAL_INDEX) / 2;
        uint256 result = harness.getIndexAt(address(oracle), 1050);
        assertEq(result, expected, "midpoint interpolation");
    }

    function test_compound_extrapolation() public {
        vm.warp(1100);
        harness.update(address(oracle));

        uint256 index2 = harness.getIndex(address(oracle));
        uint256 indexDelta = index2 - INITIAL_INDEX;

        // Extrapolation at t=1200 (100s past last, 200s from first)
        uint256 expected = INITIAL_INDEX + indexDelta * 2;
        uint256 result = harness.getIndexAt(address(oracle), 1200);
        assertEq(result, expected, "extrapolation should extend linear slope");
    }

    // ── Dedup behavior ───────────────────────────────────────────────

    function test_compound_dedup_withinGap_overwritesSameSlot() public {
        assertEq(harness.getSnapshotCount(address(oracle)), 1, "starts with 1 snapshot");

        vm.warp(1005);
        harness.update(address(oracle));

        assertEq(harness.getSnapshotCount(address(oracle)), 1, "should still have 1 snapshot (deduped)");

        (uint48 ts,) = harness.getSnapshot(address(oracle), 0);
        assertEq(ts, 1005, "timestamp should be updated to 1005");
    }

    function test_compound_dedup_atExactBoundary_createsNewSlot() public {
        vm.warp(1012);
        harness.update(address(oracle));

        assertEq(harness.getSnapshotCount(address(oracle)), 2, "12s gap should create new slot");
    }

    // ── Frequency independence at harness level ──────────────────────

    function test_compound_frequencyIndependence_harness() public {
        // Scenario A: single update after 1 year
        uint256 snap = vm.snapshotState();

        vm.warp(1000 + SECONDS_IN_YEAR);
        harness.update(address(oracle));
        uint256 indexA = harness.getIndex(address(oracle));

        // Scenario B: 365 daily updates
        vm.revertToState(snap);

        for (uint256 i = 0; i < 365; i++) {
            vm.warp(1000 + (i + 1) * 86400);
            harness.update(address(oracle));
        }
        uint256 indexB = harness.getIndex(address(oracle));

        assertEq(indexA, indexB, "compound must be frequency-independent");
    }

    // ============ getIndexAt returns 0 for uninitialized oracle ============

    function test_getIndexAt_returnsZero_uninitializedOracle() public view {
        // An oracle that was never initialized has no snapshots.
        // getIndexAt returns 0 in this case (len == 0 early return).
        // This is the defensive path that computeVirtualSharePrice guards against
        // with: if (expiryIndex == 0) expiryIndex = freshIndex;
        address uninitializedOracle = address(0xdead);
        uint256 snapshotCount = harness.getSnapshotCount(uninitializedOracle);
        assertEq(snapshotCount, 0, "Uninitialized oracle should have zero snapshots");

        uint256 result = harness.getIndexAt(uninitializedOracle, block.timestamp);
        assertEq(result, 0, "getIndexAt should return 0 for uninitialized oracle");
    }

    // ============ Dedup anchor: prevents rolling-forward chain stagnation =============
    // Setup runs SpotRate at t=1000. We extend that here.

    function test_anchor_initSetsAppendTime() public view {
        assertEq(harness.getLastAppendTime(address(oracle)), 1000, "anchor should be init timestamp");
    }

    function test_anchor_overwriteDoesNotShiftAnchor() public {
        // Setup: anchor at 1000 from init. Update at t=1005 (within 12s window) — overwrites snap[0].
        vm.warp(1005);
        harness.update(address(oracle));
        assertEq(harness.getSnapshotCount(address(oracle)), 1, "still 1 snapshot post-overwrite");
        assertEq(harness.getLastAppendTime(address(oracle)), 1000, "anchor unchanged on overwrite");

        // Update at t=1010 — anchor is still 1000, so 10 < 12 -> overwrite again.
        vm.warp(1010);
        harness.update(address(oracle));
        assertEq(harness.getSnapshotCount(address(oracle)), 1, "still 1 snapshot");
        assertEq(harness.getLastAppendTime(address(oracle)), 1000, "anchor still at 1000");

        // Snapshot timestamp tracks the latest update, even though anchor doesn't.
        (uint48 ts,) = harness.getSnapshot(address(oracle), 0);
        assertEq(ts, 1010, "snapshot ts rolled to 1010");
    }

    function test_anchor_appendShiftsAnchorForward() public {
        // Update at t=1012 — 12 - 1000 = 12, NOT < 12 -> append. Anchor moves to 1012.
        vm.warp(1012);
        harness.update(address(oracle));
        assertEq(harness.getSnapshotCount(address(oracle)), 2);
        assertEq(harness.getLastAppendTime(address(oracle)), 1012, "anchor advances on append");

        // Then update at t=1018 — 1018 - 1012 = 6 < 12 -> overwrite snap[1].
        vm.warp(1018);
        harness.update(address(oracle));
        assertEq(harness.getSnapshotCount(address(oracle)), 2, "still 2 - overwrite");
        assertEq(harness.getLastAppendTime(address(oracle)), 1012, "anchor stays at 1012");
    }

    function test_anchor_preventsChainStagnation_sustainedSubGapUpdates() public {
        // BEFORE the fix: continuous sub-12s updates would roll one snapshot forever
        // (along with the init snapshot anchored at t=1000).
        // AFTER the fix: snapshots accumulate at the rate of ~1 per 12s wall clock,
        // regardless of update frequency.

        // 30 updates at 2s intervals starting at t=1002 — span 60s of wall-clock time.
        for (uint256 i = 1; i <= 30; i++) {
            vm.warp(1000 + i * 2);
            harness.update(address(oracle));
        }

        uint256 count = harness.getSnapshotCount(address(oracle));
        // 60s span / 12s per snapshot ≈ 5-6 snapshots (init at 1000 + 5 boundary appends:
        // 1012, 1024, 1036, 1048, 1060).
        assertGe(count, 5, "snapshot array must grow under sustained sub-gap updates");
        assertLe(count, 7, "snapshot growth bounded by MIN_SNAPSHOT_GAP cadence");

        // The latest anchor should be a multiple of 12 from 1000.
        uint256 anchor = harness.getLastAppendTime(address(oracle));
        assertGe(anchor, 1048, "latest anchor should be near end of update window");
    }

    function test_anchor_preservesHistoricalSnapshotsAcrossActivity() public {
        // Even with constant activity, snapshots from the past should remain queryable.
        // Pre-fix: a single rolling snapshot would lose all history beyond the init snapshot.

        // First batch: 4 updates 2s apart starting at 1002 (all within 12s of anchor=1000).
        for (uint256 i = 1; i <= 4; i++) {
            vm.warp(1000 + i * 2);
            harness.update(address(oracle));
        }
        // Anchor still 1000, snap[0] rolled to 1008.
        assertEq(harness.getSnapshotCount(address(oracle)), 1);

        // Cross the 12s boundary: update at 1012 forces an append.
        vm.warp(1012);
        harness.update(address(oracle));
        assertEq(harness.getSnapshotCount(address(oracle)), 2);
        (uint48 ts0,) = harness.getSnapshot(address(oracle), 0);
        // snap[0] timestamp was rolled to 1008 by the prior overwrite, and that "historical"
        // entry is now preserved when we append the next one.
        assertEq(ts0, 1008, "the formerly-rolling snapshot is now frozen");
    }

    // ============ hasSnapshotAtOrAfter =================================================

    function test_hasSnapshotAtOrAfter_targetBeforeOnlySnapshot() public {
        // Move past the init snapshot's dedup window so snap[0] is stable
        // (next update() would APPEND, not overwrite).
        vm.warp(1012);
        // snap[0].ts = 1000 >= target 999, dedup not pending → true.
        assertTrue(harness.hasSnapshotAtOrAfter(address(oracle), 999));
    }

    function test_hasSnapshotAtOrAfter_targetAfterOnlySnapshot() public {
        vm.warp(1012); // exit dedup window
        assertFalse(harness.hasSnapshotAtOrAfter(address(oracle), 1001));
    }

    function test_hasSnapshotAtOrAfter_targetEqualsLatest() public {
        vm.warp(1100);
        harness.update(address(oracle));
        // Move past snap[1]'s dedup window — otherwise snap[1] is at risk of
        // being overwritten by the next update() and the predicate intentionally
        // returns false. Outside the window, the latest snapshot is stable.
        vm.warp(1112);
        assertTrue(harness.hasSnapshotAtOrAfter(address(oracle), 1100), "exact match counts");
    }

    function test_hasSnapshotAtOrAfter_uninitializedOracle() public view {
        address bogus = address(0xbeef);
        assertFalse(harness.hasSnapshotAtOrAfter(bogus, 0));
    }

    /// @notice Regression: when settle's next `update()` would overwrite
    ///         snaps[len-1] (dedup window active), the latest snapshot is at risk
    ///         and `hasSnapshotAtOrAfter` must NOT return true based on it. Otherwise
    ///         a caller would take the bare-getIndexAt path, while settle resolves
    ///         against a different bracket — reopening the H-01 view-vs-settle gap.
    function test_hasSnapshotAtOrAfter_dedupWindow_excludesAtRiskLatest() public {
        // init at t=1000 (anchor=1000, snap[0] at 1000).
        // Advance well past the gap and append a new snapshot at t=1100.
        vm.warp(1100);
        harness.update(address(oracle));
        assertEq(harness.getSnapshotCount(address(oracle)), 2);
        assertEq(harness.getLastAppendTime(address(oracle)), 1100);

        // Move into the dedup window: 1105 - 1100 = 5 < 12. Settle's next update()
        // would OVERWRITE snap[1].
        vm.warp(1105);

        // Target sits between snap[0] and snap[1], strictly *after* snap[0].
        // Pre-fix: hasSnapshotAtOrAfter returns true (snap[1].ts=1100 >= 1050).
        // Post-fix: returns false because snap[1] is at risk and snap[len-2]=snap[0]
        // at ts=1000 does NOT cover target=1050.
        assertFalse(
            harness.hasSnapshotAtOrAfter(address(oracle), 1050),
            "at-risk latest snapshot must NOT satisfy hasSnapshotAtOrAfter in dedup window"
        );
    }

    /// @notice Sanity: target covered by an older (definitely-surviving) snapshot
    ///         should still return true even when dedup is pending.
    function test_hasSnapshotAtOrAfter_dedupWindow_survivingEarlierSnapshotPasses() public {
        // Append snap[1] far in the future so we have snap[0] at 1000 and snap[1] at 5000.
        vm.warp(5000);
        harness.update(address(oracle));

        // Append snap[2] very close to snap[1] — but that puts us OUT of the dedup
        // window of snap[1]'s anchor (5000-1000=4000>=12). Advance to enter snap[2]'s
        // dedup window:
        vm.warp(5012); // 12s after snap[1], so snap[1] APPEND, anchor=5012.
        harness.update(address(oracle));
        assertEq(harness.getLastAppendTime(address(oracle)), 5012);

        // Now move into snap[2]'s dedup window.
        vm.warp(5017);
        // snap[2] is at risk. But target=2000 is covered by snap[1] (ts=5000, len-2 entry).
        assertTrue(
            harness.hasSnapshotAtOrAfter(address(oracle), 2000),
            "surviving earlier snapshot must still satisfy hasSnapshotAtOrAfter"
        );
    }

    /// @notice Sanity: outside the dedup window, the behavior is the standard
    ///         "latest snapshot covers target" check.
    function test_hasSnapshotAtOrAfter_outsideDedupWindow_usesLatest() public {
        vm.warp(1100);
        harness.update(address(oracle));
        // Move 12+ seconds past the last append.
        vm.warp(1115);
        // Target 1050 is covered by snap[1] at 1100 — and we're outside the
        // dedup window (15>=12), so the latest snapshot is stable.
        assertTrue(harness.hasSnapshotAtOrAfter(address(oracle), 1050));
    }

    // ============ getIndexAtVirtual — view-layer interpolation mirror ==================

    function test_getIndexAtVirtual_noSnapshots_returnsVirtual() public view {
        address bogus = address(0xbeef);
        uint256 result = harness.getIndexAtVirtual(bogus, 500, 1000, 5e26);
        assertEq(result, 5e26, "no snapshots -> return virtual value");
    }

    function test_getIndexAtVirtual_singleSnapshot_normalMode_interpolatesBetweenSnapAndVirtual() public {
        // anchor at 1000, snap[0]=(1000, INITIAL_INDEX). No dedup window (we use virtualTs=1100,
        // 100s after anchor). Interpolate target=1050 between (1000, init) and (1100, 2*init).
        uint256 virtualTs = 1100;
        uint256 virtualIdx = INITIAL_INDEX * 2;
        uint256 target = 1050;
        uint256 result = harness.getIndexAtVirtual(address(oracle), target, virtualTs, virtualIdx);
        // expected: init + (virtualIdx - init) * (1050 - 1000) / (1100 - 1000) = init + init/2 = 1.5*init
        uint256 expected = INITIAL_INDEX + INITIAL_INDEX / 2;
        assertEq(result, expected, "linear interpolation between snap and virtual");
    }

    function test_getIndexAtVirtual_singleSnapshot_dedupWindow_returnsVirtual() public view {
        // anchor at 1000. virtualTs at 1005 (5 < 12 -> dedup window). len=1 -> settle would
        // overwrite the only snapshot, post-update getIndexAt(any target <= virtualTs) returns
        // the virtual value.
        uint256 result = harness.getIndexAtVirtual(address(oracle), 1003, 1005, 7e26);
        assertEq(result, 7e26, "dedup window + len==1 -> return virtual");
    }

    function test_getIndexAtVirtual_twoSnapshots_normalMode_usesLastAsAnchor() public {
        // Build: snap[0]=(1000, init), snap[1] at 1100.
        vm.warp(1100);
        harness.update(address(oracle));
        uint256 snap1Val = harness.getIndex(address(oracle));
        // anchor now at 1100. virtualTs at 1200 (100s after anchor, not dedup).
        // Interpolate target=1150 between (1100, snap1Val) and (1200, virtualIdx).
        uint256 virtualIdx = snap1Val + 5e26;
        uint256 result = harness.getIndexAtVirtual(address(oracle), 1150, 1200, virtualIdx);
        uint256 expected = snap1Val + (virtualIdx - snap1Val) / 2;
        assertEq(result, expected, "interpolate using snaps[last]");
    }

    function test_getIndexAtVirtual_twoSnapshots_dedupWindow_usesPrevToLast() public {
        // Build snap[0] at 1000 (init), snap[1] at 1100 by warping past the gap.
        vm.warp(1100);
        harness.update(address(oracle));
        uint256 snap1Val = harness.getIndex(address(oracle));
        // anchor at 1100. virtualTs at 1105 (5 < 12 -> dedup window). Settle would overwrite
        // snap[1]. Post-settle bracket is (snap[0]=1000:init, snap[1]=1105:virtualIdx).
        // Interpolate target=1050 between (1000, init) and (1105, virtualIdx).
        uint256 virtualIdx = snap1Val * 2;
        uint256 result = harness.getIndexAtVirtual(address(oracle), 1050, 1105, virtualIdx);
        uint256 expected = INITIAL_INDEX + (virtualIdx - INITIAL_INDEX) * 50 / 105;
        assertEq(result, expected, "dedup window + len>=2 -> bracket uses snaps[last-1]");

        // Sanity: snap1Val should NOT appear as an anchor — confirm by checking the
        // non-dedup path produces a different result.
        uint256 nonDedupResult = harness.getIndexAtVirtual(address(oracle), 1050, 1500, virtualIdx);
        assertTrue(nonDedupResult != result, "non-dedup uses different bracket -> different interpolation");
    }

    function test_getIndexAtVirtual_targetAtOrAfterVirtualTs_returnsVirtual() public {
        vm.warp(1100);
        harness.update(address(oracle));
        // target == virtualTs: should return virtualIdx.
        uint256 result = harness.getIndexAtVirtual(address(oracle), 1200, 1200, 9e26);
        assertEq(result, 9e26, "target == virtualTs -> return virtualIdx");
    }

    function test_getIndexAtVirtual_targetBeforeAnchor_fallsBackToGetIndexAt() public {
        // Build snap[0] at 1000, snap[1] at 1100.
        vm.warp(1100);
        harness.update(address(oracle));
        // target=1000 == anchor (snap[1].ts=1100 in non-dedup, but snap[0].ts=1000 is the only
        // pre-target anchor). With virtualTs at 1500 (non-dedup, anchor=snap[1]=1100),
        // target=1000 <= anchor -> fallback to getIndexAt(1000) = snap[0].value = init.
        uint256 result = harness.getIndexAtVirtual(address(oracle), 1000, 1500, 9e26);
        assertEq(result, INITIAL_INDEX, "target at/before anchor -> existing getIndexAt path");
    }
}

// ============================================================================
//  L-05: Cumulative oracle re-read on every update() call
// ============================================================================
//
//  Verifies the fix moves the convention check before the elapsed==0 short-circuit
//  so a Cumulative oracle that moves intra-block is captured by a subsequent
//  update(), instead of returning a stale cached value that would then be written
//  into a fresh swap's entryFloatingIndex.
//

contract RateIndexCumulativeRereadTest is Test {
    RateIndexHarness public harness;
    MockOracle public oracle;

    uint256 constant INITIAL_INDEX = 1e27;

    function setUp() public {
        harness = new RateIndexHarness();
        oracle = new MockOracle();

        vm.warp(1000);
        oracle.setCumulativeIndex(1e27);
        harness.initialize(address(oracle), Types.RateConvention.Cumulative);
    }

    function test_update_cumulative_rereadsLiveOracleInSameBlock() public {
        // Init wrote snapshot at (1000, 1e27). Now move the oracle within the same block.
        oracle.setCumulativeIndex(1.001e27);

        // Second update() call in the same block must observe the moved oracle,
        // not short-circuit on elapsed==0 and return the cached 1e27.
        uint256 idx = harness.update(address(oracle));
        assertEq(idx, 1.001e27, "update() must re-read Cumulative oracle in same block");
        assertEq(harness.getIndex(address(oracle)), 1.001e27, "cached index reflects live read");
    }

    function test_update_cumulative_sameBlockOverwritesSnapshot() public {
        // The intra-block re-read should overwrite (not append) the init snapshot
        // since virtualTs - lastAppendTime = 0 < 12. Snapshot count stays at 1.
        assertEq(harness.getSnapshotCount(address(oracle)), 1);

        oracle.setCumulativeIndex(1.001e27);
        harness.update(address(oracle));

        assertEq(harness.getSnapshotCount(address(oracle)), 1, "same-block update overwrites init snap");
        (uint48 ts, uint208 val) = harness.getSnapshot(address(oracle), 0);
        assertEq(ts, 1000, "snap timestamp unchanged");
        assertEq(uint256(val), 1.001e27, "snap value updated to live oracle reading");
    }

    function test_update_cumulative_sameBlockNoMove_doesNotWrite() public {
        // If neither valueChanged nor timeAdvanced, update() is a true no-op.
        // (Same block, same value.) No additional snapshot writes.
        assertEq(harness.getSnapshotCount(address(oracle)), 1);
        harness.update(address(oracle));
        assertEq(harness.getSnapshotCount(address(oracle)), 1, "no-op when nothing changed");
    }

    function test_update_cumulative_acrossBlocks_writesEvenIfValueUnchanged() public {
        // timeAdvanced branch: if a new block arrives but the oracle hasn't moved,
        // we still write a snapshot to keep historical resolution dense (within
        // the MIN_SNAPSHOT_GAP cap enforced by the dedup anchor).
        vm.warp(2000); // ~1000s later, well past dedup window
        harness.update(address(oracle));

        assertEq(harness.getSnapshotCount(address(oracle)), 2, "appends snapshot on time-advance even when value unchanged");
    }

    function test_update_cumulative_intraBlockMoveCapturedByNextUpdate() public {
        // The L-05 attack scenario:
        //   1. Earlier in block N: someone calls update() -> snapshot (N, idx_A)
        //   2. External protocol advances its cumulative index -> idx_B
        //   3. Attacker calls buySwap() in same block N -> rateIndex.update() fires
        // Without the fix, step 3 returned the cached idx_A and the swap was opened
        // with a stale entry index. With the fix, step 3 reads idx_B live.
        oracle.setCumulativeIndex(1e27);
        harness.update(address(oracle)); // baseline, no-op (already at 1e27 from init)

        // External index moves intra-block
        oracle.setCumulativeIndex(1.05e27);

        // Subsequent update() must reflect this
        uint256 fresh = harness.update(address(oracle));
        assertEq(fresh, 1.05e27, "intra-block oracle move must be captured");
    }

    function test_update_cumulative_revertsOnInvalidOracle() public {
        // Set the oracle to return isValid=false. update() must revert with E606
        // even though the cached value is non-zero.
        oracle.setShouldRevert(true);
        vm.warp(2000);
        vm.expectRevert(); // E606
        harness.update(address(oracle));
    }

    /// @notice Regression: the view path and the settle path must agree on an oracle value above
    ///         the uint208 snapshot bound. They previously agreed by truncating to the same
    ///         value; they now agree by REFUSING — settle rejects at the producer
    ///         (`readCumulativeIndex`) and `getIndexAtVirtual` rejects at its packing backstop.
    ///         The invariant under test is unchanged: a view can never resolve an index the
    ///         state-changing path would not produce.
    function test_getIndexAtVirtual_aboveSnapshotBound_matchesSettle() public {
        // Build a normal history first.
        vm.warp(1100);
        oracle.setCumulativeIndex(2e27);
        harness.update(address(oracle));

        // Move to the next block and set the oracle above the uint208 bound.
        vm.warp(1200);
        uint256 hugeIdx = uint256(type(uint208).max) + 0xdeadbeef;
        oracle.setCumulativeIndex(hugeIdx);

        // Path A — settle refuses the reading.
        vm.expectRevert(Errors.E731.selector);
        harness.update(address(oracle));

        // Path B — the view refuses the same value.
        vm.expectRevert(Errors.E731.selector);
        harness.getIndexAtVirtual(address(oracle), 1150, 1200, hugeIdx);

        // POSITIVE CONTROL: the parity above is a bound, not a dead path. An in-range value
        // still resolves on both, and to the same answer.
        uint256 okIdx = 3e27;
        oracle.setCumulativeIndex(okIdx);
        uint256 stateSnap = vm.snapshotState();
        harness.update(address(oracle));
        uint256 expected = harness.getIndexAt(address(oracle), 1150);
        vm.revertToState(stateSnap);
        assertEq(
            harness.getIndexAtVirtual(address(oracle), 1150, 1200, okIdx),
            expected,
            "view still matches settle for an in-range virtualIdx"
        );
    }
}

// ============================================================================
//  L-05: SpotRate / SpotCompoundRate retain elapsed==0 short-circuit
// ============================================================================
//
//  Same-block re-evaluation of SpotRate-style oracles is a true no-op (CRT
//  depends on elapsed time). The fix must not break that path.
//

contract RateIndexSpotSameBlockNoopTest is Test {
    RateIndexHarness public harness;
    MockOracle public oracle;

    uint256 constant INITIAL_INDEX = 1e27;

    function setUp() public {
        harness = new RateIndexHarness();
        oracle = new MockOracle();
        oracle.setValue(0.05e18); // 5%

        vm.warp(1000);
        harness.initialize(address(oracle), Types.RateConvention.SpotRate);
    }

    function test_update_spotRate_sameBlock_isNoop() public {
        // Same-block update with no time elapsed: CRT shouldn't accumulate.
        int256 crtBefore = harness.getCumulativeRateTime(address(oracle));
        uint256 idx = harness.update(address(oracle));
        int256 crtAfter = harness.getCumulativeRateTime(address(oracle));

        assertEq(idx, INITIAL_INDEX, "spot same-block update returns cached index");
        assertEq(crtAfter, crtBefore, "spot same-block update does not accumulate CRT");
        assertEq(harness.getSnapshotCount(address(oracle)), 1, "no extra snapshot");
    }

    function test_update_spotRate_oracleMovedSameBlock_stillNoop() public {
        // Even if the spot rate changes, elapsed==0 means no time-weighted contribution,
        // so the CRT accumulation correctly skips. This preserves frequency independence.
        oracle.setValue(0.10e18); // doubled rate
        int256 crtBefore = harness.getCumulativeRateTime(address(oracle));
        harness.update(address(oracle));
        int256 crtAfter = harness.getCumulativeRateTime(address(oracle));
        assertEq(crtAfter, crtBefore, "spot same-block update is noop regardless of rate move");
    }
}
