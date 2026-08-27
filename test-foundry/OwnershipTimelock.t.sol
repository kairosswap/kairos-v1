// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/Admin.sol";

contract OwnershipTimelockTest is Test {
    Admin public admin;

    address public owner;
    address public newOwner = address(0x2);
    address public nonOwner = address(0x3);

    event OwnershipTransferQueued(address indexed newOwner, uint256 activationTime);
    event OwnershipTransferCancelled();
    event OwnershipRenounceQueued(uint256 activationTime);
    event OwnershipRenounceCancelled();
    event OwnershipRenounced();

    function setUp() public {
        owner = address(this);
        admin = new Admin(address(0), 0, address(0), 0);
    }

    // ============ Default State ============

    function test_DefaultOwnershipState() public {
        assertEq(admin.owner(), owner);
        assertEq(admin.pendingOwner(), address(0));
        assertEq(admin.pendingOwnerActivationTime(), 0);
        assertEq(admin.OWNERSHIP_TIMELOCK(), 7 days);
    }

    // ============ Transfer Tests ============

    function test_TransferOwnership() public {
        vm.expectEmit(true, true, false, true);
        emit OwnershipTransferQueued(newOwner, block.timestamp + 7 days);

        admin.transferOwnership(newOwner);

        assertEq(admin.pendingOwner(), newOwner);
        assertEq(admin.pendingOwnerActivationTime(), block.timestamp + 7 days);
        // Owner unchanged until accepted
        assertEq(admin.owner(), owner);
    }

    function test_RevertWhen_NonOwnerTransfers() public {
        vm.prank(nonOwner);
        vm.expectRevert();
        admin.transferOwnership(newOwner);
    }

    function test_TransferOverwritesPending() public {
        address otherOwner = address(0x4);

        admin.transferOwnership(newOwner);
        assertEq(admin.pendingOwner(), newOwner);

        admin.transferOwnership(otherOwner);
        assertEq(admin.pendingOwner(), otherOwner);
    }

    // ============ Accept Tests ============

    function test_AcceptAfterTimelock() public {
        admin.transferOwnership(newOwner);

        vm.warp(block.timestamp + 7 days);

        vm.prank(newOwner);
        admin.acceptOwnership();

        assertEq(admin.owner(), newOwner);
        assertEq(admin.pendingOwnerActivationTime(), 0);
    }

    function test_RevertWhen_AcceptBeforeTimelock() public {
        admin.transferOwnership(newOwner);

        vm.warp(block.timestamp + 7 days - 1);

        vm.prank(newOwner);
        vm.expectRevert("Timelock not elapsed");
        admin.acceptOwnership();
    }

    function test_AcceptExactlyAtTimelock() public {
        admin.transferOwnership(newOwner);
        uint256 activationTime = admin.pendingOwnerActivationTime();

        vm.warp(activationTime);

        vm.prank(newOwner);
        admin.acceptOwnership();

        assertEq(admin.owner(), newOwner);
    }

    function test_RevertWhen_AcceptWithNoPending() public {
        vm.prank(newOwner);
        vm.expectRevert("No pending transfer");
        admin.acceptOwnership();
    }

    function test_RevertWhen_NonPendingOwnerAccepts() public {
        admin.transferOwnership(newOwner);
        vm.warp(block.timestamp + 7 days);

        vm.prank(nonOwner);
        vm.expectRevert();
        admin.acceptOwnership();
    }

    // ============ Cancel Tests ============

    function test_CancelOwnershipTransfer() public {
        admin.transferOwnership(newOwner);

        vm.expectEmit(true, true, false, true);
        emit OwnershipTransferCancelled();

        admin.cancelOwnershipTransfer();

        assertEq(admin.pendingOwner(), address(0));
        assertEq(admin.pendingOwnerActivationTime(), 0);
        // Owner unchanged
        assertEq(admin.owner(), owner);
    }

    function test_RevertWhen_CancelWithNoPending() public {
        vm.expectRevert("No pending transfer");
        admin.cancelOwnershipTransfer();
    }

    function test_RevertWhen_NonOwnerCancels() public {
        admin.transferOwnership(newOwner);

        vm.prank(nonOwner);
        vm.expectRevert();
        admin.cancelOwnershipTransfer();
    }

    function test_CannotAcceptAfterCancel() public {
        admin.transferOwnership(newOwner);
        admin.cancelOwnershipTransfer();

        vm.warp(block.timestamp + 7 days);

        vm.prank(newOwner);
        vm.expectRevert();
        admin.acceptOwnership();
    }

    // ============ Full Lifecycle ============

    function test_FullLifecycle_TransferAccept() public {
        admin.transferOwnership(newOwner);
        uint256 activationTime = admin.pendingOwnerActivationTime();
        vm.warp(activationTime);

        vm.prank(newOwner);
        admin.acceptOwnership();

        assertEq(admin.owner(), newOwner);
        assertEq(admin.pendingOwnerActivationTime(), 0);
    }

    function test_FullLifecycle_TransferCancelRetransfer() public {
        // First attempt — cancelled
        admin.transferOwnership(newOwner);
        admin.cancelOwnershipTransfer();

        // Second attempt — completed
        address otherOwner = address(0x5);
        admin.transferOwnership(otherOwner);
        uint256 activationTime = admin.pendingOwnerActivationTime();
        vm.warp(activationTime);

        vm.prank(otherOwner);
        admin.acceptOwnership();

        assertEq(admin.owner(), otherOwner);
    }

    function test_OwnerUnchangedDuringTimelock() public {
        admin.transferOwnership(newOwner);

        // During timelock, owner should still be original
        vm.warp(block.timestamp + 3 days);
        assertEq(admin.owner(), owner);
    }

    // ============ Renounce Tests ============

    function test_RenounceTimelockIsDoubleOwnershipTimelock() public {
        assertEq(admin.RENOUNCE_TIMELOCK(), 2 * admin.OWNERSHIP_TIMELOCK());
        assertEq(admin.RENOUNCE_TIMELOCK(), 14 days);
    }

    function test_QueueRenounceOwnership() public {
        vm.expectEmit(true, true, false, true);
        emit OwnershipRenounceQueued(block.timestamp + 14 days);

        admin.queueRenounceOwnership();

        assertEq(admin.pendingRenounceActivationTime(), block.timestamp + 14 days);
        // Owner unchanged until activated
        assertEq(admin.owner(), owner);
    }

    function test_RevertWhen_NonOwnerQueuesRenounce() public {
        vm.prank(nonOwner);
        vm.expectRevert();
        admin.queueRenounceOwnership();
    }

    function test_RevertWhen_RenounceWithNoPending() public {
        vm.expectRevert("No pending renounce");
        admin.renounceOwnership();
    }

    function test_RevertWhen_RenounceBeforeTimelock() public {
        admin.queueRenounceOwnership();

        vm.warp(block.timestamp + 14 days - 1);

        vm.expectRevert("Timelock not elapsed");
        admin.renounceOwnership();
    }

    function test_RenounceAfterTimelock() public {
        admin.queueRenounceOwnership();

        vm.warp(block.timestamp + 14 days);

        vm.expectEmit(true, true, false, true);
        emit OwnershipRenounced();

        admin.renounceOwnership();

        assertEq(admin.owner(), address(0));
        assertEq(admin.pendingRenounceActivationTime(), 0);
    }

    function test_RevertWhen_NonOwnerRenounces() public {
        admin.queueRenounceOwnership();
        vm.warp(block.timestamp + 14 days);

        vm.prank(nonOwner);
        vm.expectRevert();
        admin.renounceOwnership();
    }

    function test_CancelRenounceOwnership() public {
        admin.queueRenounceOwnership();

        vm.expectEmit(true, true, false, true);
        emit OwnershipRenounceCancelled();

        admin.cancelRenounceOwnership();

        assertEq(admin.pendingRenounceActivationTime(), 0);
        assertEq(admin.owner(), owner);
    }

    function test_RevertWhen_CancelRenounceWithNoPending() public {
        vm.expectRevert("No pending renounce");
        admin.cancelRenounceOwnership();
    }

    function test_RevertWhen_NonOwnerCancelsRenounce() public {
        admin.queueRenounceOwnership();

        vm.prank(nonOwner);
        vm.expectRevert();
        admin.cancelRenounceOwnership();
    }

    function test_CannotRenounceAfterCancel() public {
        admin.queueRenounceOwnership();
        admin.cancelRenounceOwnership();

        vm.warp(block.timestamp + 14 days);

        vm.expectRevert("No pending renounce");
        admin.renounceOwnership();
    }

    function test_RequeueRenounceResetsTimelock() public {
        admin.queueRenounceOwnership();

        vm.warp(block.timestamp + 10 days);
        admin.queueRenounceOwnership();
        assertEq(admin.pendingRenounceActivationTime(), block.timestamp + 14 days);

        // Original activation time (4 days from now) no longer suffices
        vm.warp(block.timestamp + 4 days);
        vm.expectRevert("Timelock not elapsed");
        admin.renounceOwnership();
    }

    function test_RenounceClearsPendingOwnershipTransfer() public {
        admin.transferOwnership(newOwner);
        admin.queueRenounceOwnership();

        vm.warp(block.timestamp + 14 days);
        admin.renounceOwnership();

        assertEq(admin.owner(), address(0));
        assertEq(admin.pendingOwner(), address(0));
        assertEq(admin.pendingOwnerActivationTime(), 0);

        // Former pending owner cannot accept after renounce
        vm.prank(newOwner);
        vm.expectRevert();
        admin.acceptOwnership();
    }

    function test_NoOwnerActionsAfterRenounce() public {
        admin.queueRenounceOwnership();
        vm.warp(block.timestamp + 14 days);
        admin.renounceOwnership();

        vm.expectRevert();
        admin.transferOwnership(newOwner);

        vm.expectRevert();
        admin.queueRenounceOwnership();
    }

    function test_NewOwnerCanTransferAgain() public {
        // Transfer to newOwner
        admin.transferOwnership(newOwner);
        vm.warp(block.timestamp + 7 days);
        vm.prank(newOwner);
        admin.acceptOwnership();

        // newOwner transfers to another address
        address thirdOwner = address(0x6);
        vm.prank(newOwner);
        admin.transferOwnership(thirdOwner);
        uint256 activationTime = admin.pendingOwnerActivationTime();
        vm.warp(activationTime);

        vm.prank(thirdOwner);
        admin.acceptOwnership();

        assertEq(admin.owner(), thirdOwner);
    }
}
