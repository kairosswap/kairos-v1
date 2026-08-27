// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/Admin.sol";

contract ProtocolFeeTimelockTest is Test {
    Admin public admin;

    address public owner;
    address public nonOwner = address(0x2);
    address public multisig = address(0x999);

    event ProtocolFeeRateQueued(uint256 newRate, uint256 activationTime);
    event ProtocolFeeRateChanged(uint256 oldRate, uint256 newRate);
    event ProtocolMultisigQueued(address newMultisig, uint256 activationTime);
    event ProtocolMultisigChanged(address oldMultisig, address newMultisig);

    function setUp() public {
        owner = address(this);
        admin = new Admin(address(0), 0, address(0), 0);
        admin.setProtocolMultisig(multisig);
    }

    // ============ Default State ============

    function test_DefaultFeeRateState() public {
        assertEq(admin.PROTOCOL_FEE_RATE(), 0);
        assertEq(admin.pendingFeeRate(), 0);
        assertEq(admin.pendingFeeActivationTime(), 0);
        assertEq(admin.FEE_RATE_TIMELOCK(), 3 days);
    }

    // ============ Queue Tests ============

    function test_QueueProtocolFeeRate() public {
        uint256 newRate = 0.01e18; // 1%

        vm.expectEmit(true, true, false, true);
        emit ProtocolFeeRateQueued(newRate, block.timestamp + 3 days);

        admin.queueProtocolFeeRate(newRate);

        assertEq(admin.pendingFeeRate(), newRate);
        assertEq(admin.pendingFeeActivationTime(), block.timestamp + 3 days);
        // Active rate unchanged
        assertEq(admin.PROTOCOL_FEE_RATE(), 0);
    }

    function test_RevertWhen_QueueExceedsMax() public {
        vm.expectRevert("Rate exceeds max");
        admin.queueProtocolFeeRate(0.04e18); // 4% > 3% max
    }

    function test_RevertWhen_QueueZeroRate() public {
        vm.expectRevert("Use disableProtocolFee");
        admin.queueProtocolFeeRate(0);
    }

    function test_RevertWhen_QueueWithoutMultisig() public {
        Admin freshAdmin = new Admin(address(0), 0, address(0), 0);
        vm.expectRevert("Multisig not set");
        freshAdmin.queueProtocolFeeRate(0.01e18);
    }

    function test_QueueAtMaxRate() public {
        admin.queueProtocolFeeRate(0.03e18); // exactly 3%
        assertEq(admin.pendingFeeRate(), 0.03e18);
    }

    function test_RevertWhen_NonOwnerQueues() public {
        vm.prank(nonOwner);
        vm.expectRevert();
        admin.queueProtocolFeeRate(0.01e18);
    }

    function test_QueueOverwritesPending() public {
        admin.queueProtocolFeeRate(0.01e18);
        assertEq(admin.pendingFeeRate(), 0.01e18);

        admin.queueProtocolFeeRate(0.02e18);
        assertEq(admin.pendingFeeRate(), 0.02e18);
    }

    // ============ Activate Tests ============

    function test_ActivateAfterTimelock() public {
        uint256 newRate = 0.02e18;
        admin.queueProtocolFeeRate(newRate);

        // Warp past timelock
        vm.warp(block.timestamp + 3 days);

        vm.expectEmit(true, true, false, true);
        emit ProtocolFeeRateChanged(0, newRate);

        admin.activateProtocolFeeRate();

        assertEq(admin.PROTOCOL_FEE_RATE(), newRate);
        assertEq(admin.pendingFeeActivationTime(), 0);
    }

    function test_RevertWhen_ActivateBeforeTimelock() public {
        admin.queueProtocolFeeRate(0.01e18);

        // Warp to just before timelock expires
        vm.warp(block.timestamp + 3 days - 1);

        vm.expectRevert("Timelock not elapsed");
        admin.activateProtocolFeeRate();
    }

    function test_RevertWhen_ActivateWithNoPending() public {
        vm.expectRevert("No pending fee rate");
        admin.activateProtocolFeeRate();
    }

    function test_RevertWhen_NonOwnerActivates() public {
        admin.queueProtocolFeeRate(0.01e18);
        vm.warp(block.timestamp + 3 days);

        vm.prank(nonOwner);
        vm.expectRevert();
        admin.activateProtocolFeeRate();
    }

    function test_ActivateExactlyAtTimelock() public {
        admin.queueProtocolFeeRate(0.01e18);
        uint256 activationTime = admin.pendingFeeActivationTime();

        vm.warp(activationTime);
        admin.activateProtocolFeeRate();

        assertEq(admin.PROTOCOL_FEE_RATE(), 0.01e18);
    }

    function test_CannotActivateTwice() public {
        admin.queueProtocolFeeRate(0.01e18);
        vm.warp(block.timestamp + 3 days);
        admin.activateProtocolFeeRate();

        // Second activation should fail
        vm.expectRevert("No pending fee rate");
        admin.activateProtocolFeeRate();
    }

    // ============ Disable Tests ============

    function test_DisableProtocolFee_Immediate() public {
        // Set a rate first
        admin.queueProtocolFeeRate(0.02e18);
        vm.warp(block.timestamp + 3 days);
        admin.activateProtocolFeeRate();
        assertEq(admin.PROTOCOL_FEE_RATE(), 0.02e18);

        // Disable immediately (no timelock)
        vm.expectEmit(true, true, false, true);
        emit ProtocolFeeRateChanged(0.02e18, 0);

        admin.disableProtocolFee();

        assertEq(admin.PROTOCOL_FEE_RATE(), 0);
        assertEq(admin.pendingFeeRate(), 0);
        assertEq(admin.pendingFeeActivationTime(), 0);
    }

    function test_DisableProtocolFee_ClearsPending() public {
        // Queue a rate change
        admin.queueProtocolFeeRate(0.02e18);
        assertEq(admin.pendingFeeRate(), 0.02e18);

        // Disable clears pending too
        admin.disableProtocolFee();

        assertEq(admin.PROTOCOL_FEE_RATE(), 0);
        assertEq(admin.pendingFeeRate(), 0);
        assertEq(admin.pendingFeeActivationTime(), 0);
    }

    // ============ Full Lifecycle ============

    function test_FullLifecycle_QueueActivateQueueActivate() public {
        // First rate change: 0 -> 1%
        admin.queueProtocolFeeRate(0.01e18);
        uint256 activation1 = admin.pendingFeeActivationTime();
        vm.warp(activation1);
        admin.activateProtocolFeeRate();
        assertEq(admin.PROTOCOL_FEE_RATE(), 0.01e18);

        // Second rate change: 1% -> 2%
        admin.queueProtocolFeeRate(0.02e18);
        uint256 activation2 = admin.pendingFeeActivationTime();
        vm.warp(activation2);
        admin.activateProtocolFeeRate();
        assertEq(admin.PROTOCOL_FEE_RATE(), 0.02e18);
    }

    function test_DisableAndReEnable() public {
        // Set initial rate
        admin.queueProtocolFeeRate(0.02e18);
        uint256 activation1 = admin.pendingFeeActivationTime();
        vm.warp(activation1);
        admin.activateProtocolFeeRate();
        assertEq(admin.PROTOCOL_FEE_RATE(), 0.02e18);

        // Disable immediately
        admin.disableProtocolFee();
        assertEq(admin.PROTOCOL_FEE_RATE(), 0);

        // Re-enable requires timelock
        admin.queueProtocolFeeRate(0.01e18);
        uint256 activation2 = admin.pendingFeeActivationTime();
        vm.warp(activation2);
        admin.activateProtocolFeeRate();
        assertEq(admin.PROTOCOL_FEE_RATE(), 0.01e18);
    }

    function test_ActiveRateUnchangedDuringTimelock() public {
        // Set initial rate
        admin.queueProtocolFeeRate(0.01e18);
        vm.warp(block.timestamp + 3 days);
        admin.activateProtocolFeeRate();

        // Queue new rate
        admin.queueProtocolFeeRate(0.03e18);

        // During timelock, active rate should still be old value
        vm.warp(block.timestamp + 1 days);
        assertEq(admin.PROTOCOL_FEE_RATE(), 0.01e18);
        assertEq(admin.getProtocolFeeRate(), 0.01e18);
    }

    // ============ Fuzz Tests ============

    function testFuzz_QueueAndActivate(uint256 rate) public {
        rate = bound(rate, 1, 0.03e18);

        admin.queueProtocolFeeRate(rate);
        vm.warp(block.timestamp + 3 days);
        admin.activateProtocolFeeRate();

        assertEq(admin.PROTOCOL_FEE_RATE(), rate);
    }

    // ============ Protocol Multisig Timelock ============

    function test_SetProtocolMultisig_BootstrapOnly() public {
        // Fresh admin: direct set allowed
        Admin fresh = new Admin(address(0), 0, address(0), 0);
        vm.expectEmit(true, true, false, true);
        emit ProtocolMultisigChanged(address(0), multisig);
        fresh.setProtocolMultisig(multisig);
        assertEq(fresh.PROTOCOL_MULTISIG(), multisig);

        // Second direct set reverts
        vm.expectRevert("Already set, use queue");
        fresh.setProtocolMultisig(address(0x1234));
    }

    function test_SetProtocolMultisig_RevertsZeroAddress() public {
        Admin fresh = new Admin(address(0), 0, address(0), 0);
        vm.expectRevert("Invalid multisig address");
        fresh.setProtocolMultisig(address(0));
    }

    function test_QueueProtocolMultisig() public {
        address newMultisig = address(0xABCD);

        vm.expectEmit(true, true, false, true);
        emit ProtocolMultisigQueued(newMultisig, block.timestamp + 3 days);
        admin.queueProtocolMultisig(newMultisig);

        assertEq(admin.pendingProtocolMultisig(), newMultisig);
        assertEq(admin.pendingProtocolMultisigActivationTime(), block.timestamp + 3 days);
        // Active multisig unchanged during timelock
        assertEq(admin.PROTOCOL_MULTISIG(), multisig);
    }

    function test_RevertWhen_QueueProtocolMultisigZeroAddress() public {
        vm.expectRevert("Invalid multisig address");
        admin.queueProtocolMultisig(address(0));
    }

    function test_RevertWhen_QueueProtocolMultisigBeforeBootstrap() public {
        Admin fresh = new Admin(address(0), 0, address(0), 0);
        vm.expectRevert("Multisig not set");
        fresh.queueProtocolMultisig(address(0xABCD));
    }

    function test_RevertWhen_NonOwnerQueuesProtocolMultisig() public {
        vm.prank(nonOwner);
        vm.expectRevert();
        admin.queueProtocolMultisig(address(0xABCD));
    }

    function test_ActivateProtocolMultisig_AfterTimelock() public {
        address newMultisig = address(0xABCD);
        admin.queueProtocolMultisig(newMultisig);

        vm.warp(block.timestamp + 3 days);

        vm.expectEmit(true, true, false, true);
        emit ProtocolMultisigChanged(multisig, newMultisig);
        admin.activateProtocolMultisig();

        assertEq(admin.PROTOCOL_MULTISIG(), newMultisig);
        assertEq(admin.pendingProtocolMultisig(), address(0));
        assertEq(admin.pendingProtocolMultisigActivationTime(), 0);
    }

    function test_RevertWhen_ActivateProtocolMultisigBeforeTimelock() public {
        admin.queueProtocolMultisig(address(0xABCD));
        vm.warp(block.timestamp + 3 days - 1);
        vm.expectRevert("Timelock not elapsed");
        admin.activateProtocolMultisig();
    }

    function test_RevertWhen_ActivateProtocolMultisigNoPending() public {
        vm.expectRevert("No pending multisig");
        admin.activateProtocolMultisig();
    }

    function test_RevertWhen_NonOwnerActivatesProtocolMultisig() public {
        admin.queueProtocolMultisig(address(0xABCD));
        vm.warp(block.timestamp + 3 days);
        vm.prank(nonOwner);
        vm.expectRevert();
        admin.activateProtocolMultisig();
    }

    function test_QueueProtocolMultisig_OverwritesPending() public {
        admin.queueProtocolMultisig(address(0xAAAA));
        admin.queueProtocolMultisig(address(0xBBBB));
        assertEq(admin.pendingProtocolMultisig(), address(0xBBBB));
    }

    function test_CannotActivateProtocolMultisigTwice() public {
        admin.queueProtocolMultisig(address(0xABCD));
        vm.warp(block.timestamp + 3 days);
        admin.activateProtocolMultisig();

        vm.expectRevert("No pending multisig");
        admin.activateProtocolMultisig();
    }

    function test_ActiveMultisigUnchangedDuringTimelock() public {
        admin.queueProtocolMultisig(address(0xABCD));
        vm.warp(block.timestamp + 1 days);
        assertEq(admin.PROTOCOL_MULTISIG(), multisig);
        assertEq(admin.getProtocolMultisig(), multisig);
    }
}
