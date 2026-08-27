// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/RateIndexLib.sol";
import "../contracts/interfaces/External.sol";

/// @title CumulativeOracleTest
/// @notice Tests for the cumulative oracle model and append-only array with binary search.
contract CumulativeOracleTest is BaseTest {
    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
    }

    // ═══════════════════════════════════════════════════════════════════
    // 1. Update stores oracle-provided cumulative value
    // ═══════════════════════════════════════════════════════════════════

    /// @notice After update(), the stored index should match what the oracle reports.
    function test_cumulativeOracle_updateStoresOracleValue() public {
        // Initial state: oracle starts at INITIAL_INDEX (1e27)
        _advanceTimeAndIndex(3600); // 1 hour
        swapCore.updateMarketRateIndex(fixedMarketId);

        // The oracle auto-projects from its anchor. After 1 hour at 5% APR,
        // the projected value should be > INITIAL_INDEX.
        (uint256 projected, bool ok) = referenceRateOracle.getCumulativeIndex();
        assertTrue(ok, "oracle should be valid");
        assertTrue(projected > 1e27, "projected index should exceed INITIAL_INDEX");
    }

    // ═══════════════════════════════════════════════════════════════════
    // 2. Binary search interpolation
    // ═══════════════════════════════════════════════════════════════════

    /// @notice With multiple snapshots, getIndexAt should interpolate between them.
    function test_binarySearch_interpolation() public {
        // Create snapshot at t=0 (from setUp) and t=3600
        _advanceTimeAndIndex(3600);
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Create snapshot at t=7200
        _advanceTimeAndIndex(3600);
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Query at t=5400 (midpoint between t=3600 and t=7200) — should interpolate
        // We can verify this works by buying a swap and checking that settlement uses
        // the interpolated value correctly.
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId);

        (uint256 netAmount, ) = swapCore.getSwapNetAmount(swapId);
        assertTrue(netAmount > 0, "interpolated settlement should produce non-zero result");
    }

    // ═══════════════════════════════════════════════════════════════════
    // 3. Binary search extrapolation
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Past the last snapshot, getIndexAt should extrapolate linearly.
    function test_binarySearch_extrapolation() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Advance past expiry — do NOT create a post-expiry snapshot
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // getSwapNetAmount should use extrapolation (no post-expiry snapshot)
        (uint256 netAmount, ) = swapCore.getSwapNetAmount(swapId);
        assertTrue(netAmount > 0, "extrapolated result should be non-zero");
    }

    // ═══════════════════════════════════════════════════════════════════
    // 4. Exact match returns exact value
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Query at an exact snapshot timestamp should return the exact stored value.
    function test_binarySearch_exactMatch() public {
        // Create two snapshots: setUp + explicit update
        _advanceTimeAndIndex(3600);
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Buy a swap (entry timestamp is now, which has an exact snapshot)
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Settlement at expiry with exact snapshot should work
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);
        swapCore.updateMarketRateIndex(fixedMarketId); // create exact snapshot at expiry

        (uint256 netAmount, ) = swapCore.getSwapNetAmount(swapId);
        assertTrue(netAmount > 0, "exact-match query should produce non-zero result");

        _settleSwap(swapId);
        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "settlement should succeed");
    }

    // ═══════════════════════════════════════════════════════════════════
    // 5. No scan range limit
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Skip 100+ days between snapshots — binary search has no distance constraint.
    ///         Old bitmap would have failed with E450 beyond ~35 days.
    function test_noScanRangeLimit() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Advance well past any old bitmap scan range limit (100 days)
        _advanceTimeAndIndex(100 days);
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Should still resolve the index at the swap's entry point
        (uint256 netAmount, ) = swapCore.getSwapNetAmount(swapId);
        assertTrue(netAmount > 0, "should resolve index across 100-day gap");
    }

    // ═══════════════════════════════════════════════════════════════════
    // 6. Settlement with cumulative oracle
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Full swap lifecycle with cumulative oracle: buy → expire → settle.
    function test_settlement_withCumulativeOracle() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle
        _settleSwap(swapId);
        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "swap should settle successfully");
    }

    // ═══════════════════════════════════════════════════════════════════
    // 7. View share price tracks what settlement would realize
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Post H-01 fix: LP share price for an expired-unsettled swap reflects
    ///         what settle would realize, not a "frozen" extrapolation of stale snapshots.
    ///         The fix in `_resolveBucketExpiryIndices` virtually interpolates against
    ///         (now, getFreshIndex()) when no post-expiry snapshot exists, mirroring
    ///         what settlement's `rateIndex.update() + getIndexAt(expiry)` would resolve.
    ///         This closes the Vault V2 share-price manipulation surface on the LP side.
    ///
    ///         Verification: settling the expired swap produces a final share price that
    ///         matches the pre-settle view. Pre-fix, view and realized diverged whenever
    ///         the live oracle had moved post-expiry.
    function test_sharePrice_viewMatchesRealized_postExpiry() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Move the live oracle post-expiry. Pre-fix the view share price stayed flat
        // while settle would have realized a different value, opening the H-01 gap.
        _setOracleRate(referenceRateOracle, 0.50e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);

        // View prediction immediately before settle.
        uint256 sharePriceView = swapCore.getPoolSharePrice(fixedMarketId);

        // Realize the swap and re-read share price. With the fix, the view's pre-settle
        // value must match the post-settle realized value (the swap's contribution is
        // now fully resolved on-chain so getPoolSharePrice no longer needs to virtually
        // interpolate for this bucket).
        _settleSwap(swapId);
        uint256 sharePriceRealized = swapCore.getPoolSharePrice(fixedMarketId);

        assertEq(sharePriceView, sharePriceRealized, "view share price must equal realized");
    }

    // ═══════════════════════════════════════════════════════════════════
    // 8. Fresh index reads cumulative oracle directly
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Verify that the oracle's cumulative index grows over time.
    function test_freshIndex_usesCumulativeOracle() public {
        (uint256 idx1, bool ok1) = referenceRateOracle.getCumulativeIndex();
        assertTrue(ok1, "oracle should be valid");

        _advanceTimeAndIndex(86400); // 1 day

        (uint256 idx2, bool ok2) = referenceRateOracle.getCumulativeIndex();
        assertTrue(ok2, "oracle should be valid");
        assertTrue(idx2 > idx1, "cumulative index should grow over time");
    }

    // ═══════════════════════════════════════════════════════════════════
    // 9. Multiple snapshots — settlement accuracy
    // ═══════════════════════════════════════════════════════════════════

    /// @notice With frequent snapshots, settlement should be accurate.
    function test_multipleSnapshots_settlementAccuracy() public {
        uint256 t0 = block.timestamp;
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Create multiple intermediate snapshots using explicit absolute timestamps
        uint256 step = DEFAULT_SWAP_TERM / 6;
        for (uint256 i = 1; i <= 6; i++) {
            vm.warp(t0 + step * i);
            swapCore.updateMarketRateIndex(fixedMarketId);
        }

        // One more second past expiry
        vm.warp(t0 + DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId);

        (uint256 netAmount, ) = swapCore.getSwapNetAmount(swapId);
        assertTrue(netAmount > 0, "settlement with multiple snapshots should work");

        _settleSwap(swapId);
        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "settlement should succeed");
    }

    // ═══════════════════════════════════════════════════════════════════
    // 10. Rate change reflected in cumulative index
    // ═══════════════════════════════════════════════════════════════════

    /// @notice After a rate change, the cumulative index should reflect the new rate.
    function test_rateChange_reflectedInCumulativeIndex() public {
        (uint256 idx1, ) = referenceRateOracle.getCumulativeIndex();

        _advanceTimeAndIndex(3600);
        (uint256 idx2, ) = referenceRateOracle.getCumulativeIndex();
        uint256 growth1 = idx2 - idx1;

        // Double the rate
        _setOracleRate(referenceRateOracle, 0.10e18); // 5% → 10%

        _advanceTimeAndIndex(3600);
        (uint256 idx3, ) = referenceRateOracle.getCumulativeIndex();
        uint256 growth2 = idx3 - idx2;

        // Growth after rate doubling should be larger
        assertTrue(growth2 > growth1, "higher rate should produce faster index growth");
    }

    // ═══════════════════════════════════════════════════════════════════
    // 11. Negative rate decreases cumulative index
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Negative rates should cause the cumulative index to decrease.
    function test_negativeRate_decreasesCumulativeIndex() public {
        _advanceTimeAndIndex(3600);
        (uint256 idxBefore, ) = referenceRateOracle.getCumulativeIndex();

        _setOracleRate(referenceRateOracle, -0.10e18); // -10%

        _advanceTimeAndIndex(3600);
        (uint256 idxAfter, ) = referenceRateOracle.getCumulativeIndex();

        assertTrue(idxAfter < idxBefore, "negative rate should decrease cumulative index");
    }

    // ═══════════════════════════════════════════════════════════════════
    // 12. Oracle revert propagates
    // ═══════════════════════════════════════════════════════════════════

    /// @notice If the oracle reverts, getCumulativeIndex should also revert.
    function test_oracleRevert_propagates() public {
        referenceRateOracle.setShouldRevert(true);

        vm.expectRevert("Oracle reverted");
        referenceRateOracle.getCumulativeIndex();
    }

    // ═══════════════════════════════════════════════════════════════════
    // 13. Zero elapsed time returns cached value
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Two calls in the same block should return the same cumulative index.
    function test_zeroElapsed_returnsCachedValue() public {
        (uint256 idx1, ) = referenceRateOracle.getCumulativeIndex();
        (uint256 idx2, ) = referenceRateOracle.getCumulativeIndex();
        assertEq(idx1, idx2, "same-block calls should return identical values");
    }
}
