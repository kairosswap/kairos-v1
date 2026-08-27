// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title WithdrawShareCapTest
/// @notice Coverage for `maxSharesToRedeem`, the share-burn slippage cap on withdrawCollateral.
///         On an exact-amount partial withdrawal the token amount out is pinned to `amount`, so
///         `minCollateralOut` cannot protect against an adverse share-price move that forces more
///         shares to burn for the same payout. `maxSharesToRedeem` is the missing dual: it bounds
///         the shares burned and reverts E418 when exceeded. A cap of 0 disables the check.
contract WithdrawShareCapTest is BaseTest {
    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        // Roll past the same-block deposit lock so withdrawals are allowed (E413).
        vm.roll(block.number + 1);
    }

    /// @dev Idle pool (no swaps) prices shares as totalCollateral / totalShares — no oracle needed.
    ///      Mirrors SwapCore's idle-pool branch so the test's share math matches the contract's.
    function _idleSharePrice() internal view returns (uint256) {
        (uint256 totalShares, uint256 totalCollateral, uint256 locked) = _getPoolMetrics(fixedMarketId);
        assertEq(locked, 0, "setup: pool must be idle");
        return Math.mulDiv(totalCollateral, WAD, totalShares);
    }

    /// @dev Shares SwapCore must burn to satisfy `amount`: ceil(amount * WAD / sharePrice).
    function _requiredShares(uint256 amount) internal view returns (uint256) {
        return Math.mulDiv(amount, WAD, _idleSharePrice(), Math.Rounding.Ceil);
    }

    // ── Partial withdrawal ──────────────────────────────────────────────

    function test_partial_capExactlyMet_succeeds() public {
        uint256 amount = 100_000e6;
        uint256 cap = _requiredShares(amount);

        uint256 balBefore = token.balanceOf(lp1);
        vm.prank(lp1);
        uint256 withdrawn = swapCore.withdrawCollateral(fixedMarketId, amount, lp1, lp1, 0, cap);

        assertEq(withdrawn, amount, "exact-amount partial returns the requested amount");
        assertEq(token.balanceOf(lp1) - balBefore, amount, "receiver credited the requested amount");
    }

    function test_partial_capOneBelowRequired_revertsE418() public {
        uint256 amount = 100_000e6;
        uint256 cap = _requiredShares(amount) - 1;

        vm.prank(lp1);
        vm.expectRevert(Errors.E418.selector);
        swapCore.withdrawCollateral(fixedMarketId, amount, lp1, lp1, 0, cap);
    }

    function test_partial_capZero_disablesCheck() public {
        uint256 amount = 100_000e6;

        vm.prank(lp1);
        uint256 withdrawn = swapCore.withdrawCollateral(fixedMarketId, amount, lp1, lp1, 0, 0);

        assertEq(withdrawn, amount, "cap of 0 disables the share-burn check");
    }

    // ── Full withdrawal ─────────────────────────────────────────────────
    // The cap also bounds a full exit, which must burn the LP's entire share balance.

    function test_full_capBelowShareBalance_revertsE418() public {
        uint256 lpShares = swapCore.getLpPosition(fixedMarketId, lp1).shares;

        vm.prank(lp1);
        vm.expectRevert(Errors.E418.selector);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, lpShares - 1);
    }

    function test_full_capAtShareBalance_succeeds() public {
        uint256 lpShares = swapCore.getLpPosition(fixedMarketId, lp1).shares;

        vm.prank(lp1);
        uint256 withdrawn = swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, lpShares);

        assertGt(withdrawn, 0, "full withdrawal with cap == share balance succeeds");
    }
}
