// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";

/// @title SharePriceFuzz
/// @notice Fuzz tests for LP share pricing and deposit/withdrawal consistency
contract SharePriceFuzz is BaseTest {
    uint256 constant MIN_SHARE_PRICE = 1e12;

    // ── Initial Deposit ───────────────────────────────────────────────

    function testFuzz_initialDepositSharesEqualAmount(uint256 amount) public {
        amount = bound(amount, 1e6, 1e12);

        _supplyCollateral(lp1, fixedMarketId, amount);

        (uint256 totalShares, uint256 totalCollateral, ) = _getPoolMetrics(fixedMarketId);

        assertEq(totalShares, amount, "Initial shares must equal deposit amount");
        assertEq(totalCollateral, amount, "Initial collateral must equal deposit amount");
    }

    // ── Deposit-Withdraw Round Trip ───────────────────────────────────

    function testFuzz_depositWithdrawRoundTrip(uint256 depositAmount) public {
        depositAmount = bound(depositAmount, 1e6, 1e12);

        _supplyCollateral(lp1, fixedMarketId, depositAmount);

        // Advance 1 block to satisfy LP vesting period
        vm.roll(block.number + 1);

        // Withdraw full amount
        (uint256 shares, , ) = _getPoolMetrics(fixedMarketId);
        vm.prank(lp1);
        uint256 withdrawn = swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);

        // Should get back the full deposit (no swaps happened, share price = 1)
        assertEq(withdrawn, depositAmount, "Full withdrawal must return full deposit");

        (uint256 sharesAfter, uint256 collateralAfter, ) = _getPoolMetrics(fixedMarketId);
        assertEq(sharesAfter, 0, "Shares must be 0 after full withdrawal");
        assertEq(collateralAfter, 0, "Collateral must be 0 after full withdrawal");
    }

    // ── Share Price Floor ─────────────────────────────────────────────

    function testFuzz_sharePriceFloor(uint256 lpAmount) public {
        lpAmount = bound(lpAmount, 1e6, 1e12);

        _supplyCollateral(lp1, fixedMarketId, lpAmount);

        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        assertGe(sharePrice, MIN_SHARE_PRICE, "Share price must be >= MIN_SHARE_PRICE");
    }

    // ── Share Price After Profit ──────────────────────────────────────

    function testFuzz_sharePriceAfterProfit(uint256 lpAmount, uint256 notional) public {
        lpAmount = bound(lpAmount, 100_000e6, 1_000_000e6); // 100K - 1M USDC
        notional = bound(notional, 1_000e6, 50_000e6); // 1K - 50K notional

        // LP supplies
        _supplyCollateral(lp1, fixedMarketId, lpAmount);

        uint256 sharePriceBefore = swapCore.getPoolSharePrice(fixedMarketId);

        // Buyer buys fixed (pays fixed, receives floating)
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, notional);

        // Drop reference rate — LP profits on fixed side
        // (LP receives fixed payment, pays less floating)
        _setOracleRate(referenceRateOracle, 0.01e18); // Rate drops from 5% to 1%

        // Advance past swap term and settle
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        uint256 sharePriceAfter = swapCore.getPoolSharePrice(fixedMarketId);

        // LP should have profited: share price should increase
        assertGe(sharePriceAfter, sharePriceBefore, "Share price must increase when LP profits");
    }

    // ── Share Price After Loss (Floor Check) ──────────────────────────

    function testFuzz_sharePriceFloorAfterLoss(uint256 lpAmount, uint256 notional) public {
        lpAmount = bound(lpAmount, 100_000e6, 1_000_000e6);
        notional = bound(notional, 1_000e6, 50_000e6);

        _supplyCollateral(lp1, fixedMarketId, lpAmount);

        bytes32 swapId = _buySwap(buyer1, fixedMarketId, notional);

        // Spike reference rate — LP loses on fixed side
        // (LP receives fixed payment, pays more floating)
        _setOracleRate(referenceRateOracle, 0.50e18); // Rate jumps from 5% to 50%

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        uint256 sharePriceAfter = swapCore.getPoolSharePrice(fixedMarketId);
        assertGe(sharePriceAfter, MIN_SHARE_PRICE, "Share price must not drop below floor");
    }

    // ── Multi-LP Fairness ─────────────────────────────────────────────

    function testFuzz_multiLpFairness(uint256 amount) public {
        amount = bound(amount, 10_000e6, 500_000e6);

        // Both LPs deposit the same amount at the same time
        _supplyCollateral(lp1, fixedMarketId, amount);
        _supplyCollateral(lp2, fixedMarketId, amount);

        // Check both have equal value
        uint256 value1 = swapCore.getLpValue(fixedMarketId, lp1);
        uint256 value2 = swapCore.getLpValue(fixedMarketId, lp2);

        assertApproxEqAbs(value1, value2, 1, "Equal deposits at same time must have equal value");
    }

    // ── Second Deposit Gets Correct Shares ────────────────────────────

    function testFuzz_secondDepositSharePrice(uint256 amount1, uint256 amount2) public {
        amount1 = bound(amount1, 10_000e6, 500_000e6);
        amount2 = bound(amount2, 10_000e6, 500_000e6);

        // First LP deposits
        _supplyCollateral(lp1, fixedMarketId, amount1);

        // No swaps happened, share price should be WAD
        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        assertEq(sharePrice, WAD, "Share price must be WAD with no active swaps");

        // Second LP deposits
        _supplyCollateral(lp2, fixedMarketId, amount2);

        (uint256 totalShares, uint256 totalCollateral, ) = _getPoolMetrics(fixedMarketId);

        assertEq(totalCollateral, amount1 + amount2, "Total collateral must equal sum of deposits");
        assertEq(totalShares, amount1 + amount2, "Shares must equal deposits when price is WAD");
    }
}
