// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";
import "../contracts/lib/SwapEvents.sol";

/// @title MakePaymentIdempotent
/// @notice L-06: makePayment is permissionless, so a third party can settle one swap ID
///         that is also queued in a keeper's batch. Settlement must be idempotent on
///         already-settled IDs (skip, not revert) so a single pre-settled ID cannot poison
///         the whole batch and revert the unrelated settlements in it. These tests pin that
///         behavior; previously the second settle of an ID reverted with Errors.E501.
contract MakePaymentIdempotent is BaseTest {
    address internal griefer = address(0xBEEF);

    function setUp() public override {
        super.setUp();
        // Plenty of LP so the batch never runs out of pool collateral.
        _supplyCollateral(lp1, fixedMarketId, 100_000_000e6);
    }

    /// @notice Re-settling an already-settled swap is a no-op, not a revert, and leaves the
    ///         recorded payout untouched. The result slot for the skipped swap is zeroed.
    function test_makePayment_alreadySettledSingleIsNoOp() public {
        bytes32 id = _buySwap(buyer1, fixedMarketId, 100_000e6);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(id);

        (, , , bool settled) = _getSwapState(id);
        assertTrue(settled, "swap should be settled after first makePayment");
        uint256 payoutBefore = swapCore.settlementPayouts(id);

        // Second call must not revert (was previously Errors.E501).
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = id;
        Types.SettlementResult[] memory results = swapCore.makePayment(ids);

        assertEq(swapCore.settlementPayouts(id), payoutBefore, "payout must be unchanged");
        // A skipped entry leaves a zero-initialized result slot — callers read
        // settlementPayouts, not this slot, for the actual payout.
        assertEq(results[0].settlementAmount, 0, "skipped result amount should be zero");
        assertEq(results[0].netRecipient, 0, "skipped result recipient should be zero");
    }

    /// @notice A third party pre-settling one ID in a keeper's batch must not poison the
    ///         batch: every other swap still settles in the same makePayment call.
    function test_makePayment_poisonedBatchStillSettlesOthers() public {
        uint256 n = 5;
        bytes32[] memory ids = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) {
            ids[i] = _buySwap(buyer1, fixedMarketId, 100_000e6);
        }
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Griefer front-runs the keeper and settles the LAST id in the batch — the worst
        // case, since the old revert fired only after all earlier settlement work was done.
        bytes32 poisoned = ids[n - 1];
        bytes32[] memory one = new bytes32[](1);
        one[0] = poisoned;
        vm.prank(griefer);
        swapCore.makePayment(one);
        (, , , bool poisonedSettled) = _getSwapState(poisoned);
        assertTrue(poisonedSettled, "griefer should have settled the poisoned id");
        uint256 poisonedPayout = swapCore.settlementPayouts(poisoned);

        // Keeper now settles the full batch (still includes the pre-settled id). No revert.
        swapCore.makePayment(ids);

        // Every swap is settled and the pre-settled one is untouched.
        for (uint256 i = 0; i < n; i++) {
            (, , , bool settled) = _getSwapState(ids[i]);
            assertTrue(settled, "all swaps in the batch should be settled");
        }
        assertEq(swapCore.settlementPayouts(poisoned), poisonedPayout, "poisoned payout must be unchanged");
    }

    /// @notice A skipped (already-settled) entry must be event-silent: SwapClosed fires
    ///         exactly once per swap over its lifetime — at the single real settlement —
    ///         and not again when that ID is re-submitted inside a later batch.
    function test_makePayment_skippedEntryEmitsNoSecondSwapClosed() public {
        uint256 n = 3;
        bytes32[] memory ids = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) {
            ids[i] = _buySwap(buyer1, fixedMarketId, 100_000e6);
        }
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Griefer pre-settles the last id (emits its one-and-only SwapClosed here).
        bytes32 poisoned = ids[n - 1];
        bytes32[] memory one = new bytes32[](1);
        one[0] = poisoned;
        vm.prank(griefer);
        swapCore.makePayment(one);

        // Record only the keeper's batch call. The pre-settled id is skipped, the rest settle.
        vm.recordLogs();
        swapCore.makePayment(ids);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // Skipped id: zero SwapClosed in this call. Each freshly-settled id: exactly one.
        assertEq(_countSwapClosed(logs, poisoned), 0, "skipped id must not re-emit SwapClosed");
        for (uint256 i = 0; i < n - 1; i++) {
            assertEq(_countSwapClosed(logs, ids[i]), 1, "freshly-settled id should emit exactly one SwapClosed");
        }
    }

    /// @notice Count SwapClosed logs whose indexed swapId (topic2) matches `swapId`.
    function _countSwapClosed(Vm.Log[] memory logs, bytes32 swapId) internal pure returns (uint256 count) {
        // Selector, not a hand-typed signature string, so the count tracks event-shape changes.
        bytes32 topic0 = SwapEvents.SwapClosed.selector;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length >= 3 && logs[i].topics[0] == topic0 && logs[i].topics[2] == swapId) {
                count++;
            }
        }
    }
}
