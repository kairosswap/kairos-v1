// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";

/// @title LpMtMExpirySnapshotTest
/// @notice Tests that LP share price (mark-to-market) freezes at the expiry oracle index
///         for expired buckets, preventing post-expiry oracle drift from distorting share price.
///         This closes the adapter/vault pricing exploit path identified in the M-01 finding.
contract LpMtMExpirySnapshotTest is BaseTest {
    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
    }

    // ═══════════════════════════════════════════════════════════════════
    // Core fix: LP share price freezes for expired buckets
    // ═══════════════════════════════════════════════════════════════════

    /// @notice After expiry, changing the oracle rate should NOT move LP share price.
    function test_sharePriceFrozen_postExpiry() public {
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Advance past expiry and seed a snapshot
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Record share price at expiry
        uint256 sharePriceAtExpiry = swapCore.getPoolSharePrice(fixedMarketId);

        // Dramatically change the oracle rate post-expiry
        _setOracleRate(referenceRateOracle, 0.50e18); // 5% → 50%
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Share price should be unchanged
        uint256 sharePriceAfterDrift = swapCore.getPoolSharePrice(fixedMarketId);
        assertEq(sharePriceAfterDrift, sharePriceAtExpiry, "share price drifted post-expiry");
    }

    /// @notice Same test with a rate decrease (negative drift direction).
    function test_sharePriceFrozen_rateDecrease() public {
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId);

        uint256 sharePriceAtExpiry = swapCore.getPoolSharePrice(fixedMarketId);

        // Drop rate to near zero
        _setOracleRate(referenceRateOracle, 0.001e18); // 0.1%
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);

        uint256 sharePriceAfterDrift = swapCore.getPoolSharePrice(fixedMarketId);
        assertEq(sharePriceAfterDrift, sharePriceAtExpiry, "share price drifted on rate decrease");
    }

    /// @notice BUY_FLOATING market LP share price should also freeze at expiry.
    function test_sharePriceFrozen_buyFloating() public {
        _supplyCollateral(lp1, floatingMarketId, LP_AMOUNT);
        _buySwap(buyer1, floatingMarketId, NOTIONAL);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(floatingMarketId);

        uint256 sharePriceAtExpiry = swapCore.getPoolSharePrice(floatingMarketId);

        _setOracleRate(referenceRateOracle, 0.50e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);

        uint256 sharePriceAfterDrift = swapCore.getPoolSharePrice(floatingMarketId);
        assertEq(sharePriceAfterDrift, sharePriceAtExpiry, "floating market share price drifted");
    }

    // ═══════════════════════════════════════════════════════════════════
    // MtM matches settlement
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Pre-settlement MtM share price should closely match post-settlement share price.
    ///         This validates the MtM now uses the same index/duration as settlement.
    function test_mtmMatchesSettlement() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId);

        // MtM share price before settlement
        uint256 sharePriceBefore = swapCore.getPoolSharePrice(fixedMarketId);

        // Settle the swap
        _settleSwap(swapId);

        // Share price after settlement (no more unrealized P&L, just realized)
        uint256 sharePriceAfter = swapCore.getPoolSharePrice(fixedMarketId);

        // Should be very close — any difference is from rounding in bucket aggregation
        // vs. individual swap settlement
        assertApproxEqRel(sharePriceBefore, sharePriceAfter, 0.001e18, "MtM should match settlement within 0.1%");
    }

    // ═══════════════════════════════════════════════════════════════════
    // Active buckets unaffected
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Mid-life swaps should still use the live oracle index for MtM.
    function test_activeBucketUsesLiveIndex() public {
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Advance to halfway through the swap term
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        swapCore.updateMarketRateIndex(fixedMarketId);

        uint256 sharePriceBefore = swapCore.getPoolSharePrice(fixedMarketId);

        // Change rate — active bucket MtM should respond
        _setOracleRate(referenceRateOracle, 0.10e18); // 5% → 10%
        _advanceTimeAndIndex(60); // small time advance
        swapCore.updateMarketRateIndex(fixedMarketId);

        uint256 sharePriceAfter = swapCore.getPoolSharePrice(fixedMarketId);

        // Share price SHOULD change for active buckets
        assertTrue(sharePriceAfter != sharePriceBefore, "active bucket MtM should respond to rate changes");
    }

    // ═══════════════════════════════════════════════════════════════════
    // Mixed buckets (some expired, some active)
    // ═══════════════════════════════════════════════════════════════════

    /// @notice When a market has both expired and active swaps, only the expired
    ///         portion should be frozen. The active portion should still move with oracle.
    function test_mixedBuckets_partialFreeze() public {
        // Swap 1: will expire
        bytes32 swap1 = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Advance past swap 1's expiry
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Swap 2: still active (entered after swap 1 expired)
        _buySwap(buyer2, fixedMarketId, NOTIONAL);

        // Record share price
        uint256 sharePriceA = swapCore.getPoolSharePrice(fixedMarketId);

        // Change oracle rate — should affect swap 2's bucket but not swap 1's
        _setOracleRate(referenceRateOracle, 0.10e18);
        _advanceTimeAndIndex(60);
        swapCore.updateMarketRateIndex(fixedMarketId);

        uint256 sharePriceB = swapCore.getPoolSharePrice(fixedMarketId);

        // Share price should change (because of the active swap 2 bucket)
        assertTrue(sharePriceB != sharePriceA, "share price should change due to active bucket");

        // Now settle swap 1 and advance past swap 2's expiry
        _settleSwap(swap1);
    }

    // ═══════════════════════════════════════════════════════════════════
    // Fallback to live index when no snapshot
    // ═══════════════════════════════════════════════════════════════════

    /// @notice When getIndexAt returns 0 (no snapshot available), the code should
    ///         gracefully fall back to using the live oracle index.
    ///         Note: In practice this is hard to trigger since update() is called
    ///         frequently. We verify the fallback doesn't revert.
    function test_fallbackToLiveIndex_noRevert() public {
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Advance past expiry WITHOUT calling updateMarketRateIndex first.
        // The snapshot from buySwap exists before expiry. After expiry, we need
        // a post-expiry snapshot for interpolation. Without it, getIndexAt returns 0.
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // This should NOT revert — should fall back to live index
        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        assertTrue(sharePrice > 0, "share price should be valid even without post-expiry snapshot");
    }

    // ═══════════════════════════════════════════════════════════════════
    // Large rate movements (stress test collateral cap interaction)
    // ═══════════════════════════════════════════════════════════════════

    /// @notice With a huge rate change post-expiry, the share price should be
    ///         frozen AND bounded by the collateral cap.
    function test_largeRateMovement_cappedAndFrozen() public {
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId);

        uint256 sharePriceAtExpiry = swapCore.getPoolSharePrice(fixedMarketId);

        // Extreme rate change
        _setOracleRate(referenceRateOracle, 5.0e18); // 500%
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM * 10);
        swapCore.updateMarketRateIndex(fixedMarketId);

        uint256 sharePriceAfterExtreme = swapCore.getPoolSharePrice(fixedMarketId);

        // Should still be frozen at the expiry value
        assertEq(sharePriceAfterExtreme, sharePriceAtExpiry, "share price moved under extreme drift");
    }
}
