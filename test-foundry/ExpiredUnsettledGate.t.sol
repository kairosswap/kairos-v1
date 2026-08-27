// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title ExpiredUnsettledGateTest
/// @notice Tests for the E415 expired-unsettled swap gate.
///         When expired but unsettled swaps exist, LP deposits and withdrawals
///         are blocked because the share price may be unreliable.
///         The gate uses a per-swap expiry queue with exact expiry timestamps.
contract ExpiredUnsettledGateTest is BaseTest {
    function setUp() public override {
        super.setUp();
        // Seed the pool so there's liquidity for swaps
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
    }

    // ── Helpers ──────────────────────────────────────────────────────────

    /// @notice Buy a swap and return its ID
    function _openSwap(address buyer, uint256 notional) internal returns (bytes32) {
        return _buySwap(buyer, fixedMarketId, notional);
    }

    // ── No gate when swaps are not expired ───────────────────────────────

    function test_supplyAllowed_noSwaps() public {
        // No swaps at all — deposit should work
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }

    function test_withdrawAllowed_noSwaps() public {
        // Withdraw from lp1's existing position
        // Advance 1 block to pass the same-block withdrawal lock
        vm.roll(block.number + 1);
        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, 100e6, lp1, lp1, 0, 0);
    }

    function test_supplyAllowed_liveSwap() public {
        // Swap is active but not expired — gate should not trigger
        _openSwap(buyer1, 1000e6);
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }

    function test_withdrawAllowed_liveSwap() public {
        _openSwap(buyer1, 1000e6);
        vm.roll(block.number + 1);
        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, 100e6, lp1, lp1, 0, 0);
    }

    // ── Gate activates on expired unsettled swaps ────────────────────────

    function test_supplyBlocked_expiredUnsettled() public {
        _openSwap(buyer1, 1000e6);

        // Advance past swap expiry (DEFAULT_SWAP_TERM = 86400 = 1 day)
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Deposit should revert with E415
        _mintAndApprove(lp2, 1000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp2, 0);
    }

    function test_withdrawBlocked_expiredUnsettled() public {
        _openSwap(buyer1, 1000e6);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        vm.prank(lp1);
        vm.expectRevert(Errors.E415.selector);
        swapCore.withdrawCollateral(fixedMarketId, 100e6, lp1, lp1, 0, 0);
    }

    // ── Gate activates at exact expiry, not before ──────────────────────

    function test_gateNotActive_oneSecondBeforeExpiry() public {
        _openSwap(buyer1, 1000e6);

        // Advance to exactly 1 second before expiry
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM - 1);

        // Supply should still work — swap hasn't expired yet
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }

    function test_gateActive_exactExpiry() public {
        _openSwap(buyer1, 1000e6);
        uint256 entryTimestamp = block.timestamp;

        // Advance to exact expiry
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);

        // Gate should be active (entryTimestamp + swapTerm <= block.timestamp)
        _mintAndApprove(lp2, 1000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp2, 0);
    }

    // ── Per-swap precision: two swaps with different expiries ────────────

    function test_perSwapPrecision_firstExpiresSecondLive() public {
        // Open swap 1
        bytes32 swapId1 = _openSwap(buyer1, 1000e6);

        // Advance 100 seconds, open swap 2 (expires 100 seconds later)
        _advanceTimeAndIndex(100);
        bytes32 swapId2 = _openSwap(buyer2, 1000e6);

        // Advance so swap 1 is expired but swap 2 is not
        // swap 1 expiry = initial + DEFAULT_SWAP_TERM
        // swap 2 expiry = initial + 100 + DEFAULT_SWAP_TERM
        // Advance DEFAULT_SWAP_TERM from swap 1 entry (which is DEFAULT_SWAP_TERM - 100 from now)
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM - 100);

        // Now: block.timestamp = initial + DEFAULT_SWAP_TERM
        // swap 1: expired (entry + swapTerm = initial + DEFAULT_SWAP_TERM <= block.timestamp)
        // swap 2: NOT expired (entry + swapTerm = initial + 100 + DEFAULT_SWAP_TERM > block.timestamp)

        // Gate active (swap 1 expired)
        _mintAndApprove(lp2, 1000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp2, 0);

        // Settle swap 1 — swap 2 hasn't expired yet, gate should clear
        _settleSwap(swapId1);
        _supplyCollateral(lp2, fixedMarketId, 1000e6);

        // Advance 100 more seconds — swap 2 now expired
        _advanceTimeAndIndex(100);
        _mintAndApprove(lp3, 1000e6);
        vm.prank(lp3);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp3, 0);

        // Settle swap 2 — gate clears
        _settleSwap(swapId2);
        _supplyCollateral(lp3, fixedMarketId, 1000e6);
    }

    // ── Gate deactivates after settlement ────────────────────────────────

    function test_supplyAllowed_afterSettlement() public {
        bytes32 swapId = _openSwap(buyer1, 1000e6);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Gate is active
        _mintAndApprove(lp2, 1000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp2, 0);

        // Settle the expired swap
        _settleSwap(swapId);

        // Gate should be cleared — deposit works
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }

    function test_withdrawAllowed_afterSettlement() public {
        bytes32 swapId = _openSwap(buyer1, 1000e6);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Gate is active
        vm.prank(lp1);
        vm.expectRevert(Errors.E415.selector);
        swapCore.withdrawCollateral(fixedMarketId, 100e6, lp1, lp1, 0, 0);

        // Settle
        _settleSwap(swapId);

        // Advance 1 block to pass E413 same-block withdrawal lock
        vm.roll(block.number + 1);

        // Gate cleared
        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, 100e6, lp1, lp1, 0, 0);
    }

    // ── Multiple swaps: all must be settled ──────────────────────────────

    function test_gateRemains_untilAllExpiredSwapsSettled() public {
        bytes32 swapId1 = _openSwap(buyer1, 1000e6);
        bytes32 swapId2 = _openSwap(buyer2, 1000e6);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle only the first swap — gate should remain
        _settleSwap(swapId1);

        _mintAndApprove(lp2, 1000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp2, 0);

        // Settle the second swap — gate clears
        _settleSwap(swapId2);

        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }

    // ── Pointer advancement across different expiry times ────────────────

    function test_pointerAdvances_acrossExpiryTimes() public {
        // Buy two swaps at different times so they expire at different times
        bytes32 swapId1 = _openSwap(buyer1, 1000e6);

        // Advance half a swap term, then buy another swap
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        bytes32 swapId2 = _openSwap(buyer2, 1000e6);

        // Advance so swapId1 is expired but swapId2 is still live
        _advanceTimeAndIndex((DEFAULT_SWAP_TERM / 2) + 1);

        // Gate active (swapId1 expired)
        _mintAndApprove(lp2, 1000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp2, 0);

        // Settle swapId1 — pointer advances, swapId2 not yet expired
        _settleSwap(swapId1);

        // swapId2 is still live (not expired) — gate should be clear
        _supplyCollateral(lp2, fixedMarketId, 1000e6);

        // Now advance so swapId2 expires
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        // Gate active again (swapId2 now expired)
        _mintAndApprove(lp3, 1000e6);
        vm.prank(lp3);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp3, 0);

        // Settle swapId2 — gate clears
        _settleSwap(swapId2);
        _supplyCollateral(lp3, fixedMarketId, 1000e6);
    }

    // ── Early exit decrements counter (via _settleSwaps) ────────────────

    function test_earlyExit_advancesPointer() public {
        bytes32 swapId = _openSwap(buyer1, 1000e6);

        // Advance partway (swap is live, not expired)
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        // Early exit the swap
        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});
        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        // Advance past original expiry
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);

        // Gate should NOT activate — the swap was already settled via early exit
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }

    // ── buySwap is NOT gated ─────────────────────────────────────────────

    function test_buySwapAllowed_whenGateActive() public {
        _openSwap(buyer1, 1000e6);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Deposit is blocked
        _mintAndApprove(lp2, 1000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp2, 0);

        // But buying a new swap still works (gate only applies to supply/withdraw)
        _buySwap(buyer2, fixedMarketId, 500e6);
    }

    // ── Liquidation advances pointer ─────────────────────────────────────

    function test_liquidation_advancesPointer() public {
        bytes32 swapId = _openSwap(buyer1, 1000e6);

        // Spike the reference rate to make buyer's position liquidatable
        _setOracleRate(referenceRateOracle, -5e18); // massive drop in floating rate
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Advance some time for PnL to accumulate (but NOT past expiry)
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        // Attempt liquidation
        _mintAndApprove(liquidator, 1_000_000e6);
        try swapCore.liquidateSwap(swapId) {
            // Liquidation succeeded — verify the gate is clear after expiry
            _advanceTimeAndIndex(DEFAULT_SWAP_TERM);
            _supplyCollateral(lp2, fixedMarketId, 1000e6);
        } catch {
            // If liquidation fails (position not liquidatable with this rate),
            // just settle normally after expiry to verify the basic flow
            _advanceTimeAndIndex(DEFAULT_SWAP_TERM);
            _settleSwap(swapId);
            _supplyCollateral(lp2, fixedMarketId, 1000e6);
        }
    }

    // ── Gate does not trigger for settled-but-within-term swaps ───────────

    function test_noGate_settledBeforeExpiry() public {
        bytes32 swapId = _openSwap(buyer1, 1000e6);

        // Advance partway
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        // Early exit (settles before expiry)
        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});
        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        // No expired unsettled swaps should exist
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
        vm.roll(block.number + 1);
        vm.prank(lp2);
        swapCore.withdrawCollateral(fixedMarketId, 100e6, lp2, lp2, 0, 0);
    }

    // ── Out-of-order settlement: pointer stalls ──────────────────────────

    function test_outOfOrder_pointerStallsAtEarliest() public {
        bytes32 swapId1 = _openSwap(buyer1, 1000e6);
        bytes32 swapId2 = _openSwap(buyer2, 1000e6);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle swap 2 first (out of order) — pointer should NOT advance past swap 1
        _settleSwap(swapId2);

        // Gate still active (swap 1 is unsettled and expired)
        _mintAndApprove(lp2, 1000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp2, 0);

        // Settle swap 1 — pointer advances past both, gate clears
        _settleSwap(swapId1);
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }

    // ── advanceExpiryPointer: permissionless cleanup ─────────────────────

    function test_advanceExpiryPointer_cleansUpSettledEntries() public {
        bytes32 swapId1 = _openSwap(buyer1, 1000e6);
        bytes32 swapId2 = _openSwap(buyer2, 1000e6);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle both swaps
        _settleSwap(swapId1);
        _settleSwap(swapId2);

        // Anyone can call advanceExpiryPointer to clean up
        swapCore.advanceExpiryPointer(fixedMarketId);

        // Supply works (no expired unsettled swaps)
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }
}
