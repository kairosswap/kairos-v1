// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/Admin.sol";

/// @notice I-05: disableProtocolFee() / disableMarketCreationFee() clear queued
///         fee updates. When the active fee is already disabled, the pre-fix
///         code emitted no event at all for the cleared queue, leaving
///         event-only monitors (e.g. the Ponder indexer) believing the queued
///         update is still pending. These tests assert an explicit
///         cancellation event is emitted whenever a pending update is cleared.
contract PendingFeeCancellationEventsTest is Test {
    Admin public admin;

    address public nonOwner = address(0x2);
    address public multisig = address(0x999);
    address public feeToken = address(0xFEE);

    event CreatorFeeShareQueued(uint256 newShare, uint256 activationTime);
    event CreatorFeeShareChanged(uint256 oldShare, uint256 newShare);
    event CreatorFeeShareCancelled();
    event MarketCreationFeeQueued(address newToken, uint256 newAmount, uint256 activationTime);
    event MarketCreationFeeCancelled();

    function setUp() public {
        admin = new Admin(address(0), 0, address(0), 0);
        admin.setProtocolMultisig(multisig);
    }

    // ============ disableProtocolFee: pending creator fee share ============

    /// @notice Core I-05 case: CREATOR_FEE_SHARE is 0 (disabled) but an update
    ///         is queued. disableProtocolFee() must announce the cancellation.
    function test_DisableProtocolFee_EmitsCancelled_WhenPendingShareAndActiveShareZero() public {
        assertEq(admin.CREATOR_FEE_SHARE(), 0);
        admin.queueCreatorFeeShare(0.1e18);
        assertEq(admin.pendingCreatorFeeShare(), 0.1e18);

        vm.expectEmit(true, true, true, true);
        emit CreatorFeeShareCancelled();
        admin.disableProtocolFee();

        assertEq(admin.pendingCreatorFeeShare(), 0);
        assertEq(admin.pendingCreatorFeeShareActivationTime(), 0);
    }

    /// @notice A queued disable (disableCreatorFeeShare) is also a pending
    ///         update; clearing it must be announced too.
    function test_DisableProtocolFee_EmitsCancelled_WhenQueuedDisablePending() public {
        admin.disableCreatorFeeShare();
        assertEq(admin.pendingCreatorFeeShare(), 0);
        assertGt(admin.pendingCreatorFeeShareActivationTime(), 0);

        vm.expectEmit(true, true, true, true);
        emit CreatorFeeShareCancelled();
        admin.disableProtocolFee();

        assertEq(admin.pendingCreatorFeeShareActivationTime(), 0);
    }

    /// @notice When the active share is nonzero AND an update is pending, both
    ///         the Changed event and the Cancelled event must fire.
    function test_DisableProtocolFee_EmitsChangedAndCancelled_WhenActiveShareNonzero() public {
        // Activate a creator fee share first.
        admin.queueCreatorFeeShare(0.05e18);
        vm.warp(block.timestamp + 3 days);
        admin.activateCreatorFeeShare();
        assertEq(admin.CREATOR_FEE_SHARE(), 0.05e18);

        // Queue another update, then disable.
        admin.queueCreatorFeeShare(0.2e18);

        vm.expectEmit(true, true, true, true);
        emit CreatorFeeShareChanged(0.05e18, 0);
        vm.expectEmit(true, true, true, true);
        emit CreatorFeeShareCancelled();
        admin.disableProtocolFee();

        assertEq(admin.CREATOR_FEE_SHARE(), 0);
        assertEq(admin.pendingCreatorFeeShare(), 0);
        assertEq(admin.pendingCreatorFeeShareActivationTime(), 0);
    }

    /// @notice No pending update: no cancellation event (avoid noise).
    function test_DisableProtocolFee_NoCancelledEvent_WhenNothingPending() public {
        vm.recordLogs();
        admin.disableProtocolFee();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != CreatorFeeShareCancelled.selector, "unexpected CreatorFeeShareCancelled");
        }
    }

    // ============ disableMarketCreationFee: pending market creation fee ============

    /// @notice Core I-05 case: market creation fee inactive but an update is
    ///         queued. disableMarketCreationFee() must announce the cancellation.
    function test_DisableMarketCreationFee_EmitsCancelled_WhenPendingFeeAndActiveFeeZero() public {
        assertEq(admin.CREATE_MARKET_FEE_TOKEN(), address(0));
        assertEq(admin.CREATE_MARKET_FEE_AMOUNT(), 0);
        admin.queueMarketCreationFee(feeToken, 100e18);
        assertEq(admin.pendingCreateMarketFeeAmount(), 100e18);

        vm.expectEmit(true, true, true, true);
        emit MarketCreationFeeCancelled();
        admin.disableMarketCreationFee();

        assertEq(admin.pendingCreateMarketFeeToken(), address(0));
        assertEq(admin.pendingCreateMarketFeeAmount(), 0);
        assertEq(admin.pendingCreateMarketFeeActivationTime(), 0);
    }

    /// @notice Active fee set AND an update pending: cancellation event fires
    ///         alongside the existing Changed events.
    function test_DisableMarketCreationFee_EmitsCancelled_WhenActiveFeeNonzero() public {
        // Activate a market creation fee first.
        admin.queueMarketCreationFee(feeToken, 100e18);
        vm.warp(block.timestamp + 3 days);
        admin.activateMarketCreationFee();
        assertEq(admin.CREATE_MARKET_FEE_AMOUNT(), 100e18);

        // Queue another update, then disable.
        admin.queueMarketCreationFee(feeToken, 200e18);

        vm.expectEmit(true, true, true, true);
        emit MarketCreationFeeCancelled();
        admin.disableMarketCreationFee();

        assertEq(admin.CREATE_MARKET_FEE_AMOUNT(), 0);
        assertEq(admin.pendingCreateMarketFeeAmount(), 0);
        assertEq(admin.pendingCreateMarketFeeActivationTime(), 0);
    }

    /// @notice No pending update: no cancellation event (avoid noise).
    function test_DisableMarketCreationFee_NoCancelledEvent_WhenNothingPending() public {
        vm.recordLogs();
        admin.disableMarketCreationFee();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(
                logs[i].topics[0] != MarketCreationFeeCancelled.selector,
                "unexpected MarketCreationFeeCancelled"
            );
        }
    }
}
