// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import "../contracts/lib/Utils.sol";

/// @title ExpiryQueuePointerTest
/// @notice Tests for the expiry queue pointer advancement, bounded scanning,
///         and the advanceExpiryPointer permissionless cleanup function.
contract ExpiryQueuePointerTest is BaseTest {
    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, 10_000_000e6);
    }

    /// @notice When many swaps are settled out of order, the pointer stalls
    ///         at the earliest unsettled entry and advances past all settled
    ///         entries when the head is finally settled.
    function test_pointerAdvances_pastConsecutiveSettled() public {
        bytes32 swapId1 = _buySwap(buyer1, fixedMarketId, 1000e6);
        bytes32 swapId2 = _buySwap(buyer2, fixedMarketId, 1000e6);
        bytes32 swapId3 = _buySwap(buyer1, fixedMarketId, 1000e6);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle 2 and 3 first (out of order)
        _settleSwap(swapId2);
        _settleSwap(swapId3);

        // Gate still active — swap 1 is unsettled
        _mintAndApprove(lp2, 1000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp2, 0);

        // Settle swap 1 — pointer should advance past all three
        _settleSwap(swapId1);

        // Gate cleared
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }

    /// @notice The gate reverts conservatively when the scan bound is hit
    ///         (pointer lagging with many settled entries ahead).
    ///         advanceExpiryPointer resolves this.
    function test_scanBound_revertsConservatively() public {
        uint256 numSwaps = Utils.MAX_POINTER_ADVANCE + 10; // 60 swaps
        bytes32[] memory swapIds = new bytes32[](numSwaps);

        // Open many swaps
        for (uint256 i = 0; i < numSwaps; i++) {
            swapIds[i] = _buySwap(buyer1, fixedMarketId, 100e6);
        }

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle all except the last one, starting from index 1 (out of order)
        for (uint256 i = 1; i < numSwaps - 1; i++) {
            _settleSwap(swapIds[i]);
        }

        // Settle swap 0 (the head) — pointer advances up to MAX_POINTER_ADVANCE
        _settleSwap(swapIds[0]);

        // The pointer advanced 50 entries but there are still settled entries
        // ahead of it before the last unsettled swap. Gate scan also bounded.
        // Gate should revert conservatively.
        _mintAndApprove(lp2, 1000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp2, 0);

        // Call advanceExpiryPointer to clean up the remaining settled entries
        swapCore.advanceExpiryPointer(fixedMarketId);

        // Now the gate should find the last unsettled swap and still block
        // (it's expired and unsettled)
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp2, 0);

        // Settle the last swap — gate clears
        _settleSwap(swapIds[numSwaps - 1]);
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }

    /// @notice When all swaps are settled but the pointer hasn't caught up,
    ///         advanceExpiryPointer unblocks LP operations.
    function test_advanceExpiryPointer_unblocks_whenAllSettled() public {
        // We need > 2 * MAX_POINTER_ADVANCE settled entries between pointer and end
        // to ensure the combined advancement (50 on settle) + gate scan (50) can't reach the end.
        uint256 numSwaps = (Utils.MAX_POINTER_ADVANCE * 2) + 10; // 110 swaps
        bytes32[] memory swapIds = new bytes32[](numSwaps);

        for (uint256 i = 0; i < numSwaps; i++) {
            swapIds[i] = _buySwap(buyer1, fixedMarketId, 100e6);
        }

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle all out of order (last to first, except head)
        // Each settlement calls tryAdvanceExpiryPointer but pointer stays at 0
        // (swap 0 is unsettled)
        for (uint256 i = numSwaps - 1; i > 0; i--) {
            _settleSwap(swapIds[i]);
        }

        // Settle head — pointer advances up to MAX_POINTER_ADVANCE (50)
        _settleSwap(swapIds[0]);

        // Pointer is at ~50, entries 50-109 are settled but not cleaned up.
        // Gate scans another 50 (50-99) — all settled, hits bound at 100.
        // Can't reach end (110), so reverts conservatively.
        _mintAndApprove(lp2, 1000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, 1000e6, lp2, 0);

        // advanceExpiryPointer cleans up 50 more entries
        swapCore.advanceExpiryPointer(fixedMarketId);
        // Still not enough — need one more call
        swapCore.advanceExpiryPointer(fixedMarketId);

        // Gate clears — pointer past end of queue
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }

    /// @notice exitSwapEarly shares the bounded scan. With the pointer lagging behind more than
    ///         MAX_POINTER_ADVANCE settled entries, an early exit of a LIVE swap reverts E415
    ///         conservatively — no matured swap is involved, this is the fail-closed mode — and
    ///         advanceExpiryPointer lets it through.
    function test_scanBound_gatesEarlyExit_untilPointerAdvanced() public {
        uint256 numSettled = (Utils.MAX_POINTER_ADVANCE * 2) + 10; // 110 entries left behind the pointer
        bytes32[] memory swapIds = new bytes32[](numSettled);
        for (uint256 i = 0; i < numSettled; i++) {
            swapIds[i] = _buySwap(buyer1, fixedMarketId, 100e6);
        }

        // The live target enters a full term later, so the batch is expired while it is not.
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);
        bytes32 live = _buySwap(buyer2, fixedMarketId, 100e6);
        _advanceTimeAndIndex(1);

        // Settle the batch tail-first so the pointer stays at 0, then the head: it advances 50 and
        // leaves 60 settled entries between itself and the live swap.
        for (uint256 i = numSettled - 1; i > 0; i--) {
            _settleSwap(swapIds[i]);
        }
        _settleSwap(swapIds[0]);

        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: live, minExitAmount: 0 });

        // Scan from 50 hits the bound before reaching the live entry at 110 → fail-closed E415.
        vm.prank(buyer2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.exitSwapEarly(reqs, buyer2);

        // One cleanup call moves the pointer to 100; the scan now reaches the live, unmatured head.
        swapCore.advanceExpiryPointer(fixedMarketId);
        vm.prank(buyer2);
        swapCore.exitSwapEarly(reqs, buyer2);
        (, , , bool settled) = _getSwapState(live);
        assertTrue(settled, "early exit should go through once the pointer has caught up");
    }

    /// @notice advanceExpiryPointer can be called by anyone (permissionless).
    function test_advanceExpiryPointer_permissionless() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 1000e6);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        // Random address can call advanceExpiryPointer
        vm.prank(address(0xdead));
        swapCore.advanceExpiryPointer(fixedMarketId);
    }

    /// @notice advanceExpiryPointer is a no-op on an empty/caught-up queue.
    function test_advanceExpiryPointer_noOp_whenCaughtUp() public {
        // No swaps — calling should not revert
        swapCore.advanceExpiryPointer(fixedMarketId);

        // Open and settle a swap, then advance pointer
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 1000e6);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        // Call again — should be a no-op
        swapCore.advanceExpiryPointer(fixedMarketId);

        // Supply still works
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }

    /// @notice Settling swaps in insertion order keeps the pointer current —
    ///         gate clears immediately after the last settlement without manual cleanup.
    function test_pointerAdvances_orderedSettlement_neverStalls() public {
        bytes32 swapId1 = _buySwap(buyer1, fixedMarketId, 1000e6);
        bytes32 swapId2 = _buySwap(buyer2, fixedMarketId, 1000e6);
        bytes32 swapId3 = _buySwap(buyer1, fixedMarketId, 1000e6);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle in insertion order — pointer advances after each settlement
        _settleSwap(swapId1);
        _settleSwap(swapId2);
        _settleSwap(swapId3);

        // Gate clears immediately — no manual advanceExpiryPointer needed
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }

    /// @notice Fuzz: regardless of settlement order, the gate always clears once all
    ///         swaps are settled and the pointer has been advanced.
    function test_fuzz_tryAdvanceExpiryPointer_randomSettlementOrder(
        uint8 numSwaps,
        uint256 seed
    ) public {
        numSwaps = uint8(bound(numSwaps, 1, 40));

        bytes32[] memory swapIds = new bytes32[](numSwaps);
        for (uint256 i = 0; i < numSwaps; i++) {
            swapIds[i] = _buySwap(buyer1, fixedMarketId, 100e6);
        }

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Fisher-Yates shuffle using seed to randomise settlement order
        uint256[] memory order = new uint256[](numSwaps);
        for (uint256 i = 0; i < numSwaps; i++) order[i] = i;
        for (uint256 i = numSwaps - 1; i > 0; i--) {
            uint256 j = uint256(keccak256(abi.encode(seed, i))) % (i + 1);
            (order[i], order[j]) = (order[j], order[i]);
        }

        for (uint256 i = 0; i < numSwaps; i++) {
            _settleSwap(swapIds[order[i]]);
        }

        // Settlement of the queue head advances the pointer by up to MAX_POINTER_ADVANCE.
        // For numSwaps <= 40 < MAX_POINTER_ADVANCE, one cleanup call is always sufficient.
        swapCore.advanceExpiryPointer(fixedMarketId);

        // Gate must be clear regardless of the settlement order used
        _supplyCollateral(lp2, fixedMarketId, 1000e6);
    }
}
