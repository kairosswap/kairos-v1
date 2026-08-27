// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";

/// @title LpProfitVestSecondsTest
/// @notice Tests for the timelocked `lpProfitVestSeconds` parameter on Admin.sol
///         and its consumption by SwapCore.supplyCollateral.
///
///         Mirrors the structure of CreatorFeeShare.t.sol / ProtocolFeeTimelock.t.sol
///         for the Admin-side lifecycle, plus integration tests that prove the
///         "only affects new deposits" semantic: a position's vestEndTimestamp is
///         stamped at supply time using whatever lpProfitVestSeconds was at that
///         moment, and is never re-derived.
contract LpProfitVestSecondsTest is BaseTest {
    // Re-declare events for vm.expectEmit
    event LpProfitVestSecondsQueued(uint256 newValue, uint256 activationTime);
    event LpProfitVestSecondsChanged(uint256 oldValue, uint256 newValue);

    uint256 internal constant DEFAULT_VEST = 12 hours;
    uint256 internal constant TIMELOCK = 3 days;

    // ── Helper ──────────────────────────────────────────────────────────────

    function _setLpProfitVestSeconds(uint256 newValue) internal {
        admin.queueLpProfitVestSeconds(newValue);
        vm.warp(block.timestamp + TIMELOCK);
        admin.activateLpProfitVestSeconds();
    }

    // ════════════════════════════════════════════════════════════════════════
    // State & access
    // ════════════════════════════════════════════════════════════════════════

    function test_defaultState() public view {
        assertEq(admin.lpProfitVestSeconds(), DEFAULT_VEST, "default is 12h");
        assertEq(admin.pendingLpProfitVestSeconds(), 0, "no pending value");
        assertEq(admin.pendingLpProfitVestSecondsActivationTime(), 0, "no pending activation");
        assertEq(admin.MIN_LP_PROFIT_VEST_SECONDS(), 1 hours, "min floor exposed");
        assertEq(admin.MAX_LP_PROFIT_VEST_SECONDS(), 7 days, "max ceiling exposed");
    }

    function test_queueHappyPath() public {
        uint256 newValue = 1 days;
        admin.queueLpProfitVestSeconds(newValue);

        assertEq(admin.pendingLpProfitVestSeconds(), newValue, "pending value set");
        assertEq(
            admin.pendingLpProfitVestSecondsActivationTime(),
            block.timestamp + TIMELOCK,
            "activation time set to now + timelock"
        );
        // Active value unchanged until activate()
        assertEq(admin.lpProfitVestSeconds(), DEFAULT_VEST, "active value still default");
    }

    function test_RevertWhen_nonOwnerQueues() public {
        vm.prank(buyer1);
        vm.expectRevert();
        admin.queueLpProfitVestSeconds(1 days);
    }

    function test_RevertWhen_nonOwnerActivates() public {
        admin.queueLpProfitVestSeconds(1 days);
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(buyer1);
        vm.expectRevert();
        admin.activateLpProfitVestSeconds();
    }

    function test_RevertWhen_doubleActivate() public {
        _setLpProfitVestSeconds(1 days);
        vm.expectRevert("No pending vest");
        admin.activateLpProfitVestSeconds();
    }

    // ════════════════════════════════════════════════════════════════════════
    // Bounds
    // ════════════════════════════════════════════════════════════════════════

    function test_RevertWhen_queueBelowMin() public {
        vm.expectRevert("Below min vest");
        admin.queueLpProfitVestSeconds(1 hours - 1);
    }

    function test_RevertWhen_queueAboveMax() public {
        vm.expectRevert("Exceeds max vest");
        admin.queueLpProfitVestSeconds(7 days + 1);
    }

    function test_queueAtBoundsSucceeds() public {
        // Exactly at MIN
        admin.queueLpProfitVestSeconds(1 hours);
        assertEq(admin.pendingLpProfitVestSeconds(), 1 hours, "min accepted");

        // Overwrite with exactly MAX
        admin.queueLpProfitVestSeconds(7 days);
        assertEq(admin.pendingLpProfitVestSeconds(), 7 days, "max accepted");
    }

    // ════════════════════════════════════════════════════════════════════════
    // Timelock
    // ════════════════════════════════════════════════════════════════════════

    function test_RevertWhen_activateBeforeTimelock() public {
        admin.queueLpProfitVestSeconds(1 days);
        vm.warp(block.timestamp + TIMELOCK - 1);
        vm.expectRevert("Timelock not elapsed");
        admin.activateLpProfitVestSeconds();
    }

    function test_activateExactlyAtTimelock() public {
        admin.queueLpProfitVestSeconds(1 days);
        uint256 activationTime = admin.pendingLpProfitVestSecondsActivationTime();
        vm.warp(activationTime); // exactly at boundary
        admin.activateLpProfitVestSeconds();
        assertEq(admin.lpProfitVestSeconds(), 1 days, "activation succeeds at exact boundary");
    }

    function test_queueOverwritesPending() public {
        admin.queueLpProfitVestSeconds(1 days);
        admin.queueLpProfitVestSeconds(2 days);
        assertEq(admin.pendingLpProfitVestSeconds(), 2 days, "second queue overwrites first");
        // Activation time should also be reset to the latest queue's deadline
        assertEq(
            admin.pendingLpProfitVestSecondsActivationTime(),
            block.timestamp + TIMELOCK,
            "activation time reset on re-queue"
        );
    }

    function test_RevertWhen_activateWithNoPending() public {
        vm.expectRevert("No pending vest");
        admin.activateLpProfitVestSeconds();
    }

    // ════════════════════════════════════════════════════════════════════════
    // Events
    // ════════════════════════════════════════════════════════════════════════

    function test_queueEmitsEvent() public {
        uint256 newValue = 1 days;
        vm.expectEmit(false, false, false, true);
        emit LpProfitVestSecondsQueued(newValue, block.timestamp + TIMELOCK);
        admin.queueLpProfitVestSeconds(newValue);
    }

    function test_activateEmitsEvent() public {
        uint256 newValue = 1 days;
        admin.queueLpProfitVestSeconds(newValue);
        vm.warp(block.timestamp + TIMELOCK);

        vm.expectEmit(false, false, false, true);
        emit LpProfitVestSecondsChanged(DEFAULT_VEST, newValue);
        admin.activateLpProfitVestSeconds();
    }

    // ════════════════════════════════════════════════════════════════════════
    // SwapCore integration: "only affects new deposits"
    // ════════════════════════════════════════════════════════════════════════

    /// @notice An existing LP position's vestEndTimestamp is not re-derived when
    ///         lpProfitVestSeconds changes — it was stamped at supply time.
    function test_integration_existingPositionVestEndUnchanged() public {
        // Position supplied with the default 12h vest.
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        Types.LpPosition memory posBefore = swapCore.getLpPosition(fixedMarketId, lp1);
        uint64 originalVestEnd = posBefore.vestEndTimestamp;
        assertEq(originalVestEnd, block.timestamp + DEFAULT_VEST, "sanity: vestEnd at supply time");

        // Owner doubles the vest to 24h. The timelock warp pushes us past the
        // original vestEnd, but that's irrelevant — we're only asserting the
        // stored field doesn't move.
        _setLpProfitVestSeconds(1 days);
        assertEq(admin.lpProfitVestSeconds(), 1 days, "new value active");

        Types.LpPosition memory posAfter = swapCore.getLpPosition(fixedMarketId, lp1);
        assertEq(
            posAfter.vestEndTimestamp,
            originalVestEnd,
            "existing position's vestEnd must not be re-derived from current admin value"
        );
    }

    /// @notice A deposit made after activation uses the new lpProfitVestSeconds.
    function test_integration_newDepositUsesNewWindow() public {
        // Activate a non-default vest length so we can distinguish it from the 12h default.
        uint256 newVest = 1 days;
        _setLpProfitVestSeconds(newVest);

        // Fresh deposit by an LP with no prior position.
        vm.roll(block.number + 1); // detach from any same-block guards
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);

        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, lp1);
        assertEq(
            pos.vestEndTimestamp,
            block.timestamp + newVest,
            "new deposit uses the active admin value, not the prior default"
        );
        // Defensive: explicitly not the old 12h default.
        assertTrue(pos.vestEndTimestamp != block.timestamp + DEFAULT_VEST, "vestEnd != default-vest stamp");
    }
}
