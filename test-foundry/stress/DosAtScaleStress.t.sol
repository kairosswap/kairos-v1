// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { console } from "forge-std/console.sol";
import { Errors } from "../../contracts/lib/Errors.sol";

/// @title DosAtScaleStress
/// @notice Stress the expired-unsettled LP gate (E415) and the append-only expiry queue. While
///         any expired-unsettled swap sits at the queue head, ALL LP supply/withdraw is blocked;
///         once the swaps settle and the pointer advances, LP ops resume. Run:
///         forge test --match-contract DosAtScaleStress -vvv
contract DosAtScaleStress is BaseTest {
    uint256 constant POOL = 100_000_000e6;
    uint256 constant NOTIONAL = 1_000e6;

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, POOL);
    }

    function _openSwaps(uint256 n) internal returns (bytes32[] memory ids) {
        ids = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) {
            address buyer = address(uint160(0xE000 + i));
            _mintAndApprove(buyer, NOTIONAL);
            vm.prank(buyer);
            ids[i] = swapCore.buySwap(fixedMarketId, NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
        }
    }

    /// @notice Expired-unsettled swaps at the queue head block both LP supply and LP withdraw (E415).
    function test_e415_blocksLpOps_whileExpiredUnsettled() public {
        _openSwaps(51);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1); // all 51 now expired and unsettled

        // A fresh LP cannot deposit.
        _mintAndApprove(lp2, NOTIONAL);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(fixedMarketId, NOTIONAL, lp2, 0);

        // The existing LP cannot withdraw (E415 is checked before the same-block E413 lock).
        vm.prank(lp1);
        vm.expectRevert(Errors.E415.selector);
        swapCore.withdrawCollateral(fixedMarketId, 1_000e6, lp1, lp1, 0, 0);
    }

    /// @notice Settling the expired swaps clears the gate; LP operations resume.
    function test_e415_recoversAfterSettlement() public {
        bytes32[] memory ids = _openSwaps(51);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.makePayment(ids);

        // Gate cleared: a fresh LP can now deposit.
        _mintAndApprove(lp2, NOTIONAL);
        vm.prank(lp2);
        swapCore.supplyCollateral(fixedMarketId, NOTIONAL, lp2, 0);
        assertGt(swapCore.getLpShares(fixedMarketId, lp2), 0, "LP deposit must succeed once expired swaps are settled");
    }

    /// @notice The expiry-queue pointer advances past settled entries, and the queue is fully
    ///         drained after settling every swap.
    function test_expiryPointer_advancesOnSettlement() public {
        bytes32[] memory ids = _openSwaps(51);

        (uint256 lenBefore, uint256 ptrBefore) = swapCore.getExpiryQueueState(fixedMarketId);
        assertEq(lenBefore, 51, "queue holds all opens");
        assertEq(ptrBefore, 0, "pointer starts at the head");

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.makePayment(ids);

        (uint256 lenAfter, uint256 ptrAfter) = swapCore.getExpiryQueueState(fixedMarketId);
        assertEq(lenAfter, 51, "append-only queue length is unchanged by settlement");
        assertGt(ptrAfter, ptrBefore, "pointer must advance past settled entries");
    }
}

/// @notice Local-only twin (excluded from CI by the `Dbg` name filter) reproducing the
///         MAX_POINTER_ADVANCE = 50 scan-exhaustion wedge: when more than 50 settled entries sit
///         beyond the pointer, `hasExpiredUnsettledAtHead` exhausts its 50-iteration budget and
///         conservatively blocks LP ops until `advanceExpiryPointer` is called enough times to
///         drain the queue. Hard-asserts the (robust) recovery end-state.
contract DbgDosAtScaleStress is DosAtScaleStress {
    function test_Dbg_pointerScanExhaustion_recoversViaAdvance() public {
        uint256 n = 102;
        bytes32[] memory ids = _openSwaps(n);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle the tail [1..n-1] first: entry[0] stays unsettled at the head, so the pointer
        // cannot advance. Then settle entry[0], which advances the pointer only 50 slots, leaving
        // >50 settled entries stranded beyond it.
        bytes32[] memory tail = new bytes32[](n - 1);
        for (uint256 i = 1; i < n; i++) tail[i - 1] = ids[i];
        swapCore.makePayment(tail);

        bytes32[] memory head = new bytes32[](1);
        head[0] = ids[0];
        swapCore.makePayment(head);

        // Observe (informationally) whether the gate is wedged at this point.
        _mintAndApprove(lp2, NOTIONAL);
        vm.prank(lp2);
        try swapCore.supplyCollateral(fixedMarketId, NOTIONAL, lp2, 0) {
            console.log("gate NOT wedged after out-of-order settlement");
        } catch {
            console.log("gate wedged (E415) after out-of-order settlement, as expected");
        }

        // Recovery: advance the pointer until the queue is fully drained.
        (uint256 len, uint256 ptr) = swapCore.getExpiryQueueState(fixedMarketId);
        uint256 guard;
        while (ptr < len && guard < 20) {
            swapCore.advanceExpiryPointer(fixedMarketId);
            (len, ptr) = swapCore.getExpiryQueueState(fixedMarketId);
            guard++;
        }
        assertEq(ptr, len, "queue must fully drain after enough advanceExpiryPointer calls");

        // With the queue drained, LP ops must work.
        address lp4 = makeAddr("lp4");
        _mintAndApprove(lp4, NOTIONAL);
        vm.prank(lp4);
        swapCore.supplyCollateral(fixedMarketId, NOTIONAL, lp4, 0);
        assertGt(swapCore.getLpShares(fixedMarketId, lp4), 0, "LP op resumes after the queue drains");
    }
}
