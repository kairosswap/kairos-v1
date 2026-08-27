// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";

/// @title CreatorFeeShareTest
/// @notice Tests for the creator fee share feature in Admin.sol and SwapCore.sol
contract CreatorFeeShareTest is BaseTest {
    // Re-declare events for vm.expectEmit
    event CreatorFeeShareQueued(uint256 newShare, uint256 activationTime);
    event CreatorFeeShareChanged(uint256 oldShare, uint256 newShare);
    event CreatorFeeCollected(bytes32 indexed marketId, address indexed creator, uint256 feeAmount);
    event ProtocolFeeCollected(bytes32 indexed marketId, address indexed buyer, uint256 feeAmount);

    address public multisig;
    address public marketCreator;

    function setUp() public override {
        super.setUp();
        multisig = makeAddr("multisig");
        marketCreator = address(this); // BaseTest deploys as this contract, which is the market creator
    }

    // ── Helper ──────────────────────────────────────────────────────────

    function _setCreatorFeeShare(uint256 share) internal {
        admin.queueCreatorFeeShare(share);
        vm.warp(block.timestamp + 3 days);
        admin.activateCreatorFeeShare();
    }

    function _disableCreatorFeeShare() internal {
        admin.disableCreatorFeeShare();
        vm.warp(block.timestamp + 3 days);
        admin.activateCreatorFeeShare();
    }

    function _setProtocolFeeRate(uint256 rate) internal {
        admin.setProtocolMultisig(multisig);
        admin.queueProtocolFeeRate(rate);
        vm.warp(block.timestamp + 3 days);
        admin.activateProtocolFeeRate();
    }

    // ══════════════════════════════════════════════════════════════════════
    // Admin-only tests (queue / activate / disable lifecycle)
    // ══════════════════════════════════════════════════════════════════════

    function test_DefaultCreatorFeeShareState() public view {
        assertEq(admin.CREATOR_FEE_SHARE(), 0);
        assertEq(admin.pendingCreatorFeeShare(), 0);
        assertEq(admin.pendingCreatorFeeShareActivationTime(), 0);
        assertEq(admin.getCreatorFeeShare(), 0);
    }

    function test_QueueCreatorFeeShare() public {
        uint256 share = 0.10e18; // 10%
        admin.queueCreatorFeeShare(share);

        assertEq(admin.pendingCreatorFeeShare(), share);
        assertGt(admin.pendingCreatorFeeShareActivationTime(), block.timestamp);
        // Active share unchanged
        assertEq(admin.getCreatorFeeShare(), 0);
    }

    function test_QueueEmitsEvent() public {
        uint256 share = 0.10e18;
        vm.expectEmit(false, false, false, true);
        emit CreatorFeeShareQueued(share, block.timestamp + 3 days);
        admin.queueCreatorFeeShare(share);
    }

    function test_RevertWhen_QueueExceedsMax() public {
        vm.expectRevert("Share exceeds max");
        admin.queueCreatorFeeShare(0.26e18);
    }

    function test_QueueAtMaxShare() public {
        admin.queueCreatorFeeShare(0.25e18);
        assertEq(admin.pendingCreatorFeeShare(), 0.25e18);
    }

    function test_RevertWhen_QueueZeroShare() public {
        vm.expectRevert("Use disableCreatorFeeShare");
        admin.queueCreatorFeeShare(0);
    }

    function test_RevertWhen_NonOwnerQueues() public {
        vm.prank(buyer1);
        vm.expectRevert();
        admin.queueCreatorFeeShare(0.10e18);
    }

    function test_QueueOverwritesPending() public {
        admin.queueCreatorFeeShare(0.10e18);
        admin.queueCreatorFeeShare(0.20e18);
        assertEq(admin.pendingCreatorFeeShare(), 0.20e18);
    }

    function test_ActivateAfterTimelock() public {
        uint256 share = 0.15e18;
        _setCreatorFeeShare(share);

        assertEq(admin.getCreatorFeeShare(), share);
        assertEq(admin.pendingCreatorFeeShare(), 0);
        assertEq(admin.pendingCreatorFeeShareActivationTime(), 0);
    }

    function test_ActivateEmitsEvent() public {
        uint256 share = 0.15e18;
        admin.queueCreatorFeeShare(share);
        vm.warp(block.timestamp + 3 days);

        vm.expectEmit(false, false, false, true);
        emit CreatorFeeShareChanged(0, share);
        admin.activateCreatorFeeShare();
    }

    function test_RevertWhen_ActivateBeforeTimelock() public {
        admin.queueCreatorFeeShare(0.10e18);
        vm.warp(block.timestamp + 3 days - 1);
        vm.expectRevert("Timelock not elapsed");
        admin.activateCreatorFeeShare();
    }

    function test_RevertWhen_ActivateWithNoPending() public {
        vm.expectRevert("No pending creator fee share");
        admin.activateCreatorFeeShare();
    }

    function test_RevertWhen_NonOwnerActivates() public {
        admin.queueCreatorFeeShare(0.10e18);
        vm.warp(block.timestamp + 3 days);
        vm.prank(buyer1);
        vm.expectRevert();
        admin.activateCreatorFeeShare();
    }

    function test_ActivateExactlyAtTimelock() public {
        admin.queueCreatorFeeShare(0.10e18);
        uint256 activationTime = admin.pendingCreatorFeeShareActivationTime();
        vm.warp(activationTime); // exactly at boundary
        admin.activateCreatorFeeShare();
        assertEq(admin.getCreatorFeeShare(), 0.10e18);
    }

    function test_CannotActivateTwice() public {
        _setCreatorFeeShare(0.10e18);
        vm.expectRevert("No pending creator fee share");
        admin.activateCreatorFeeShare();
    }

    function test_DisableCreatorFeeShare_Timelocked() public {
        _setCreatorFeeShare(0.10e18);
        assertEq(admin.getCreatorFeeShare(), 0.10e18);

        // Disable queues but does not take effect immediately
        admin.disableCreatorFeeShare();
        assertEq(admin.getCreatorFeeShare(), 0.10e18); // still active
        assertEq(admin.pendingCreatorFeeShare(), 0);
        assertGt(admin.pendingCreatorFeeShareActivationTime(), block.timestamp);

        // After timelock, activate the disable
        vm.warp(block.timestamp + 3 days);
        admin.activateCreatorFeeShare();
        assertEq(admin.getCreatorFeeShare(), 0);
    }

    function test_DisableEmitsQueueEvent() public {
        _setCreatorFeeShare(0.10e18);

        vm.expectEmit(false, false, false, true);
        emit CreatorFeeShareQueued(0, block.timestamp + 3 days);
        admin.disableCreatorFeeShare();
    }

    function test_DisableActivationEmitsChangedEvent() public {
        _setCreatorFeeShare(0.10e18);

        admin.disableCreatorFeeShare();
        vm.warp(block.timestamp + 3 days);

        vm.expectEmit(false, false, false, true);
        emit CreatorFeeShareChanged(0.10e18, 0);
        admin.activateCreatorFeeShare();
    }

    function test_DisableOverwritesPendingShare() public {
        // Queue a share increase
        admin.queueCreatorFeeShare(0.10e18);
        assertEq(admin.pendingCreatorFeeShare(), 0.10e18);

        // Queue a disable -- overwrites the pending increase
        admin.disableCreatorFeeShare();
        assertEq(admin.pendingCreatorFeeShare(), 0);
        assertGt(admin.pendingCreatorFeeShareActivationTime(), block.timestamp);

        // Activating now disables (sets to 0), not enables at 10%
        vm.warp(block.timestamp + 3 days);
        admin.activateCreatorFeeShare();
        assertEq(admin.getCreatorFeeShare(), 0);
    }

    function test_RevertWhen_NonOwnerDisables() public {
        vm.prank(buyer1);
        vm.expectRevert();
        admin.disableCreatorFeeShare();
    }

    function test_FullLifecycle() public {
        // Queue and activate
        _setCreatorFeeShare(0.10e18);
        assertEq(admin.getCreatorFeeShare(), 0.10e18);

        // Disable (timelocked)
        _disableCreatorFeeShare();
        assertEq(admin.getCreatorFeeShare(), 0);

        // Re-enable with different share
        _setCreatorFeeShare(0.25e18);
        assertEq(admin.getCreatorFeeShare(), 0.25e18);
    }

    function test_DisableCannotActivateBeforeTimelock() public {
        _setCreatorFeeShare(0.10e18);

        admin.disableCreatorFeeShare();

        // Try to activate before timelock
        vm.warp(block.timestamp + 3 days - 1);
        vm.expectRevert("Timelock not elapsed");
        admin.activateCreatorFeeShare();
    }

    function test_QueueShareOverwritesPendingDisable() public {
        _setCreatorFeeShare(0.10e18);

        // Queue a disable
        admin.disableCreatorFeeShare();
        assertEq(admin.pendingCreatorFeeShare(), 0);

        // Queue a new share -- overwrites the pending disable
        admin.queueCreatorFeeShare(0.20e18);
        assertEq(admin.pendingCreatorFeeShare(), 0.20e18);

        // Activating sets to 20%, not 0
        vm.warp(block.timestamp + 3 days);
        admin.activateCreatorFeeShare();
        assertEq(admin.getCreatorFeeShare(), 0.20e18);
    }

    function test_DisableWhenAlreadyDisabled() public {
        // Creator fee share is 0 by default, disable should still queue
        admin.disableCreatorFeeShare();
        assertEq(admin.pendingCreatorFeeShare(), 0);
        assertGt(admin.pendingCreatorFeeShareActivationTime(), block.timestamp);

        // Can activate (no-op effectively, but shouldn't revert)
        vm.warp(block.timestamp + 3 days);
        admin.activateCreatorFeeShare();
        assertEq(admin.getCreatorFeeShare(), 0);
    }

    function test_DisableProtocolFeeClearsCreatorFeeShare() public {
        _setCreatorFeeShare(0.10e18);
        assertEq(admin.getCreatorFeeShare(), 0.10e18);

        // Also queue a pending creator share change
        admin.queueCreatorFeeShare(0.20e18);
        assertGt(admin.pendingCreatorFeeShareActivationTime(), 0);

        // Disabling protocol fee should clear creator fee share and pending state
        admin.disableProtocolFee();

        assertEq(admin.getCreatorFeeShare(), 0);
        assertEq(admin.pendingCreatorFeeShare(), 0);
        assertEq(admin.pendingCreatorFeeShareActivationTime(), 0);
    }

    function testFuzz_QueueAndActivate(uint256 share) public {
        share = bound(share, 1, 0.25e18);
        _setCreatorFeeShare(share);
        assertEq(admin.getCreatorFeeShare(), share);
    }

    // ══════════════════════════════════════════════════════════════════════
    // Fee split integration tests
    // ══════════════════════════════════════════════════════════════════════

    function test_FeeSplit_AllToMultisigWhenShareZero() public {
        uint256 feeRate = 0.01e18; // 1%
        _setProtocolFeeRate(feeRate);

        // Creator share is 0 (default)
        assertEq(admin.getCreatorFeeShare(), 0);

        uint256 notional = 1000e6;
        _supplyCollateral(lp1, fixedMarketId, 5000e6);

        uint256 multisigBefore = token.balanceOf(multisig);
        uint256 creatorBefore = token.balanceOf(marketCreator);

        _buySwap(buyer1, fixedMarketId, notional);

        uint256 expectedFee = (notional * feeRate * DEFAULT_SWAP_TERM) / (SECONDS_IN_YEAR * WAD);
        assertEq(token.balanceOf(multisig) - multisigBefore, expectedFee);
        assertEq(token.balanceOf(marketCreator), creatorBefore); // no change
    }

    function test_FeeSplit_CorrectSplit() public {
        uint256 feeRate = 0.01e18; // 1%
        uint256 creatorShare = 0.10e18; // 10%
        _setProtocolFeeRate(feeRate);
        _setCreatorFeeShare(creatorShare);

        uint256 notional = 1000e6;
        _supplyCollateral(lp1, fixedMarketId, 5000e6);

        uint256 multisigBefore = token.balanceOf(multisig);
        uint256 creatorBefore = token.balanceOf(marketCreator);

        _buySwap(buyer1, fixedMarketId, notional);

        uint256 expectedTotalFee = (notional * feeRate * DEFAULT_SWAP_TERM) / (SECONDS_IN_YEAR * WAD);
        uint256 expectedCreatorAmount = (expectedTotalFee * creatorShare) / WAD;
        uint256 expectedProtocolAmount = expectedTotalFee - expectedCreatorAmount;

        assertEq(token.balanceOf(multisig) - multisigBefore, expectedProtocolAmount);
        assertEq(token.balanceOf(marketCreator) - creatorBefore, expectedCreatorAmount);
    }

    function test_FeeSplit_MaxShare() public {
        uint256 feeRate = 0.01e18;
        uint256 maxShare = 0.25e18; // 25%
        _setProtocolFeeRate(feeRate);
        _setCreatorFeeShare(maxShare);

        uint256 notional = 1000e6;
        _supplyCollateral(lp1, fixedMarketId, 5000e6);

        uint256 multisigBefore = token.balanceOf(multisig);
        uint256 creatorBefore = token.balanceOf(marketCreator);

        _buySwap(buyer1, fixedMarketId, notional);

        uint256 expectedTotalFee = (notional * feeRate * DEFAULT_SWAP_TERM) / (SECONDS_IN_YEAR * WAD);
        uint256 expectedCreatorAmount = (expectedTotalFee * maxShare) / WAD;
        uint256 expectedProtocolAmount = expectedTotalFee - expectedCreatorAmount;

        assertEq(token.balanceOf(multisig) - multisigBefore, expectedProtocolAmount);
        assertEq(token.balanceOf(marketCreator) - creatorBefore, expectedCreatorAmount);
    }

    function test_FeeSplit_EmitsBothEvents() public {
        uint256 feeRate = 0.01e18;
        uint256 creatorShare = 0.10e18;
        _setProtocolFeeRate(feeRate);
        _setCreatorFeeShare(creatorShare);

        uint256 notional = 1000e6;
        _supplyCollateral(lp1, fixedMarketId, 5000e6);

        uint256 expectedTotalFee = (notional * feeRate * DEFAULT_SWAP_TERM) / (SECONDS_IN_YEAR * WAD);
        uint256 expectedCreatorAmount = (expectedTotalFee * creatorShare) / WAD;

        // Mint and approve before setting up event expectations
        _mintAndApprove(buyer1, notional);

        vm.expectEmit(true, true, false, true);
        emit CreatorFeeCollected(fixedMarketId, marketCreator, expectedCreatorAmount);

        // Net of the creator share — summing both events reconstructs the gross fee
        vm.expectEmit(true, true, false, true);
        emit ProtocolFeeCollected(fixedMarketId, buyer1, expectedTotalFee - expectedCreatorAmount);

        vm.prank(buyer1);
        swapCore.buySwap(fixedMarketId, notional, buyer1, type(int256).max, 0, type(uint256).max);
    }

    function test_FeeSplit_AfterOwnershipTransfer() public {
        uint256 feeRate = 0.01e18;
        uint256 creatorShare = 0.10e18;
        _setProtocolFeeRate(feeRate);
        _setCreatorFeeShare(creatorShare);

        // Transfer market ownership to a dedicated address (not an LP) for clean balance tracking
        address newOwner = makeAddr("newOwner");
        swapCore.transferMarketOwnership(fixedMarketId, newOwner);
        vm.prank(newOwner);
        swapCore.acceptMarketOwnership(fixedMarketId);

        uint256 notional = 1000e6;
        _supplyCollateral(lp1, fixedMarketId, 5000e6);

        uint256 newOwnerBefore = token.balanceOf(newOwner);
        uint256 creatorBefore = token.balanceOf(marketCreator);

        _buySwap(buyer1, fixedMarketId, notional);

        uint256 expectedTotalFee = (notional * feeRate * DEFAULT_SWAP_TERM) / (SECONDS_IN_YEAR * WAD);
        uint256 expectedCreatorAmount = (expectedTotalFee * creatorShare) / WAD;

        // New owner receives exactly the creator share
        assertEq(token.balanceOf(newOwner) - newOwnerBefore, expectedCreatorAmount);
        // Original creator gets nothing
        assertEq(token.balanceOf(marketCreator), creatorBefore);
    }

    function test_FeeSplit_FallbackToMultisigOnTransferFailure() public {
        uint256 feeRate = 0.01e18;
        uint256 creatorShare = 0.10e18;
        _setProtocolFeeRate(feeRate);
        _setCreatorFeeShare(creatorShare);

        // Transfer market ownership to an address that will have a blocked transfer
        address blockedOwner = makeAddr("blockedOwner");
        swapCore.transferMarketOwnership(fixedMarketId, blockedOwner);
        vm.prank(blockedOwner);
        swapCore.acceptMarketOwnership(fixedMarketId);

        uint256 notional = 1000e6;
        _supplyCollateral(lp1, fixedMarketId, 5000e6);

        // Mock the token.transfer call to blockedOwner to return false
        vm.mockCall(
            address(token),
            abi.encodeCall(IERC20.transfer, (blockedOwner, 0)), // will be overridden by wildcard below
            abi.encode(false)
        );
        // More specific mock: any transfer to blockedOwner returns false
        bytes memory transferSelector = abi.encodeWithSelector(IERC20.transfer.selector, blockedOwner);
        vm.mockCall(address(token), transferSelector, abi.encode(false));

        uint256 multisigBefore = token.balanceOf(multisig);

        uint256 expectedTotalFee = (notional * feeRate * DEFAULT_SWAP_TERM) / (SECONDS_IN_YEAR * WAD);

        // Creator transfer failed, so the event reports the full fee — it always
        // matches what the multisig actually received
        _mintAndApprove(buyer1, notional);
        vm.expectEmit(true, true, false, true);
        emit ProtocolFeeCollected(fixedMarketId, buyer1, expectedTotalFee);

        vm.prank(buyer1);
        swapCore.buySwap(fixedMarketId, notional, buyer1, type(int256).max, 0, type(uint256).max);

        // All fee should go to multisig since creator transfer "failed"
        assertEq(token.balanceOf(multisig) - multisigBefore, expectedTotalFee);

        vm.clearMockedCalls();
    }

    function test_FeeSplit_AllToMultisigWhenCreatorShareDisabled() public {
        uint256 feeRate = 0.01e18;
        uint256 creatorShare = 0.10e18;
        _setProtocolFeeRate(feeRate);
        _setCreatorFeeShare(creatorShare);

        // Disable creator fee share (queues zero, waits timelock, activates)
        admin.disableCreatorFeeShare();
        vm.warp(block.timestamp + 3 days);
        admin.activateCreatorFeeShare();

        uint256 notional = 1000e6;
        _supplyCollateral(lp1, fixedMarketId, 5000e6);

        uint256 multisigBefore = token.balanceOf(multisig);
        uint256 creatorBefore = token.balanceOf(marketCreator);

        _buySwap(buyer1, fixedMarketId, notional);

        uint256 expectedTotalFee = (notional * feeRate * DEFAULT_SWAP_TERM) / (SECONDS_IN_YEAR * WAD);

        // All fee goes to multisig since creator share is disabled
        assertEq(token.balanceOf(multisig) - multisigBefore, expectedTotalFee);
        // Creator gets nothing
        assertEq(token.balanceOf(marketCreator), creatorBefore);
    }

    function test_FeeSplit_TinyFeeRoundsCreatorToZero() public {
        uint256 feeRate = 0.01e18;
        uint256 creatorShare = 0.01e18; // 1% of protocol fee
        _setProtocolFeeRate(feeRate);
        _setCreatorFeeShare(creatorShare);

        // Use a small notional so protocolFee is tiny.
        // protocolFee = (notional * 0.01e18 * 86400) / (31536000 * 1e18)
        // With notional = 100e6: protocolFee = 2739 (2739 * 0.01e18 / 1e18 = 27 → not zero)
        // With notional = 1e6:   protocolFee = 27   (27 * 0.01e18 / 1e18 = 0 → rounds to zero!)
        uint256 notional = 1e6;
        _supplyCollateral(lp1, fixedMarketId, 5000e6);

        uint256 multisigBefore = token.balanceOf(multisig);
        uint256 creatorBefore = token.balanceOf(marketCreator);

        _buySwap(buyer1, fixedMarketId, notional);

        uint256 expectedTotalFee = (notional * feeRate * DEFAULT_SWAP_TERM) / (SECONDS_IN_YEAR * WAD);
        uint256 expectedCreatorAmount = (expectedTotalFee * creatorShare) / WAD;

        // Creator amount rounds to 0 — all goes to multisig
        assertEq(expectedCreatorAmount, 0, "Test setup: creator amount should round to 0");
        assertEq(token.balanceOf(multisig) - multisigBefore, expectedTotalFee);
        assertEq(token.balanceOf(marketCreator), creatorBefore); // no change
    }

    function testFuzz_FeeSplit_ArithmeticInvariant(uint256 share, uint256 notional) public {
        share = bound(share, 1, 0.25e18);
        notional = bound(notional, 100e6, 10_000e6);

        uint256 feeRate = 0.01e18;
        _setProtocolFeeRate(feeRate);
        _setCreatorFeeShare(share);

        _supplyCollateral(lp1, fixedMarketId, 50_000e6);

        uint256 multisigBefore = token.balanceOf(multisig);
        uint256 creatorBefore = token.balanceOf(marketCreator);

        _buySwap(buyer1, fixedMarketId, notional);

        uint256 expectedTotalFee = (notional * feeRate * DEFAULT_SWAP_TERM) / (SECONDS_IN_YEAR * WAD);

        uint256 multisigReceived = token.balanceOf(multisig) - multisigBefore;
        uint256 creatorReceived = token.balanceOf(marketCreator) - creatorBefore;

        // Invariant: creator + protocol == total fee (no tokens lost or created)
        assertEq(multisigReceived + creatorReceived, expectedTotalFee, "Fee split invariant violated");
    }
}
