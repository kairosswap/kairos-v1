// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title LpOpsIdlePoolStaleOracleTest
/// @notice Coverage for the LP-withdraw oracle-bypass when the pool has no active swaps.
///         withdrawCollateral now gates `rateIndex.update` (and the oracle-touching
///         getPoolSharePrice) on `pool.lockedCollateral > 0`. Idle pools price shares
///         directly from `totalCollateral / totalShares`, so LP withdrawals stay available
///         even if the reference oracle is reverting.
///
///         The companion supplyCollateral fix is deliberately NOT done here — its oracle
///         call also implements the E728 MIN_INDEX dilution-defense guard (see
///         MinIndexFloorGateTest), which a state-dependent bypass would weaken. Supply
///         can be revisited as a separate change if the dilution-defense scope is reduced.
contract LpOpsIdlePoolStaleOracleTest is BaseTest {
    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
    }

    function _pool()
        internal
        view
        returns (uint256 totalShares, uint256 totalCollateral, uint256 lockedCollateral)
    {
        return _getPoolMetrics(fixedMarketId);
    }

    function _lpShares(address lp) internal view returns (uint256) {
        return swapCore.getLpPosition(fixedMarketId, lp).shares;
    }

    // ── Withdraw ───────────────────────────────────────────────────────

    function test_withdraw_idlePool_oracleReverts_succeeds() public {
        // Roll past the same-block deposit lock.
        vm.roll(block.number + 1);

        // Pool is idle (no swaps opened). Oracle reverts.
        (, , uint256 locked) = _pool();
        assertEq(locked, 0, "setup: pool should be idle");
        referenceRateOracle.setShouldRevert(true);

        // Withdraw still works — share price is computed from pool state alone.
        uint256 balBefore = token.balanceOf(lp1);
        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, 100_000e6, lp1, lp1, 0, 0);
        assertEq(token.balanceOf(lp1) - balBefore, 100_000e6, "should receive requested amount");
    }

    function test_withdraw_idlePool_sharePrice_matchesSimpleRatio() public {
        vm.roll(block.number + 1);
        referenceRateOracle.setShouldRevert(true);

        // Full withdrawal of lp1's position. With no swaps, share price = totalCollateral / totalShares = 1.0.
        (uint256 totalShares, uint256 totalCollateral, ) = _pool();
        uint256 lp1Shares = _lpShares(lp1);
        uint256 expectedPayout = Math.mulDiv(lp1Shares, totalCollateral, totalShares);

        uint256 balBefore = token.balanceOf(lp1);
        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);
        assertEq(token.balanceOf(lp1) - balBefore, expectedPayout, "payout should match simple ratio");
    }

    function test_withdraw_activePool_oracleReverts_stillReverts() public {
        // Open a swap so the pool has locked collateral.
        _buySwap(buyer1, fixedMarketId, 100_000e6);
        vm.roll(block.number + 1);

        (, , uint256 locked) = _pool();
        assertGt(locked, 0, "setup: pool should have active swap");
        referenceRateOracle.setShouldRevert(true);

        // With active swaps, the oracle update still runs and propagates the revert.
        vm.prank(lp1);
        vm.expectRevert("Oracle reverted");
        swapCore.withdrawCollateral(fixedMarketId, 100_000e6, lp1, lp1, 0, 0);
    }

    // ── getLpValue (L-08) ──────────────────────────────────────────────
    // getLpValue must price an idle pool the same oracle-free way withdrawCollateral does,
    // so an LP can read its realizable value even while the reference oracle is reverting.
    // Previously getLpValue always called getPoolSharePrice and reverted on an oracle outage.

    function test_getLpValue_idlePool_oracleReverts_returnsRatioValue() public {
        referenceRateOracle.setShouldRevert(true);

        (uint256 totalShares, uint256 totalCollateral, uint256 locked) = _pool();
        assertEq(locked, 0, "setup: pool should be idle");

        // Idle share price = totalCollateral/totalShares. No profit over the deposit, so the
        // vest cap cannot bind (sharePrice == entryPrice), giving the plain ratio value.
        uint256 sharePrice = Math.mulDiv(totalCollateral, WAD, totalShares);
        uint256 expected = Math.mulDiv(_lpShares(lp1), sharePrice, WAD);

        // Before the fix this reverted (getPoolSharePrice -> getFreshIndex -> oracle revert).
        assertEq(
            swapCore.getLpValue(fixedMarketId, lp1),
            expected,
            "getLpValue must price an idle pool without the oracle"
        );
    }

    function test_getLpValue_idlePool_matchesWithdrawPayout() public {
        vm.roll(block.number + 1);
        referenceRateOracle.setShouldRevert(true);

        uint256 quoted = swapCore.getLpValue(fixedMarketId, lp1);

        uint256 balBefore = token.balanceOf(lp1);
        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);
        uint256 payout = token.balanceOf(lp1) - balBefore;

        assertEq(quoted, payout, "getLpValue must equal the realized full-withdraw payout");
    }

    function test_getLpValue_activePool_oracleReverts_stillReverts() public {
        // With active swaps the share price needs the oracle, so getLpValue still reverts —
        // the bypass is scoped to idle pools only.
        _buySwap(buyer1, fixedMarketId, 100_000e6);
        vm.roll(block.number + 1);

        (, , uint256 locked) = _pool();
        assertGt(locked, 0, "setup: pool should have active swap");
        referenceRateOracle.setShouldRevert(true);

        vm.expectRevert("Oracle reverted");
        swapCore.getLpValue(fixedMarketId, lp1);
    }
}
