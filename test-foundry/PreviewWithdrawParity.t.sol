// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/ViewsParityBase.sol";

/// @title PreviewWithdrawParityTest
/// @notice Pins Views.previewWithdraw to what SwapCore.withdrawCollateral actually does:
///         sharesBurned / amountOut / capApplied / effectivePrice are compared bit-for-bit against
///         the live call's return value, share and balance deltas, and the
///         CollateralTokenWithdrawn payload. Every replicated guard reverts with the same error on
///         both paths (E300/E400/E405/E407/E413/E415/E416/E417/E419), including the E419 boundary
///         at dripEnd that pins the `vestingOutstanding > 0` ⇔ `amount > 0 && now < dripEnd`
///         equivalence the preview relies on.
contract PreviewWithdrawParityTest is ViewsParityBase {
    uint256 internal constant VEST = 12 hours; // admin.lpProfitVestSeconds default

    /// @dev lp1 + lp2 seeded, one swap open, mark moved off WAD, lp1's vest expired.
    function _armActivePostVest() internal {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _supplyCollateral(lp2, fixedMarketId, 500_000e6);
        _buySwap(buyer1, fixedMarketId, 100_000e6);
        _setOracleRate(referenceRateOracle, 0.02e18);
        _advanceTime(VEST + 1);
        vm.roll(block.number + 1);
    }

    /// @dev lp1 mid-vest with the cap binding (burn price above the WAD anchor), lp2 co-LP so
    ///      lp1 isn't the last LP. LpProfitVest's cap recipe.
    function _armCapActive() internal {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _buySwap(buyer1, fixedMarketId, 100_000e6);
        _setOracleRate(referenceRateOracle, 0.001e18); // strong LP-favorable accrual
        _advanceTime(1 hours);
        vm.roll(block.number + 1);
        _supplyCollateral(lp2, fixedMarketId, 1_000_000e6);
        vm.roll(block.number + 1);

        (, , bool capActive) = views.getLpVestState(fixedMarketId, lp1);
        assertTrue(capActive, "positive control: cap must be active for lp1");
    }

    // ── Success parity ──────────────────────────────────────────────────

    /// @notice Full exit via the max sentinel (not the last LP).
    function test_parity_fullExit_maxSentinel() public {
        _armActivePostVest();
        _assertWithdrawParity(fixedMarketId, lp1, type(uint256).max, "full exit via max");
    }

    /// @notice The full/partial branch boundary: amount == fullValue takes the full branch,
    ///         fullValue - 1 takes the partial (ceil) branch. Pinned via sharesBurned.
    function test_parity_fullValueBoundary() public {
        _armActivePostVest();
        (uint256 allShares, uint256 fullValue, , ) = views.previewWithdraw(
            fixedMarketId,
            lp1,
            type(uint256).max
        );
        assertEq(allShares, swapCore.getLpShares(fixedMarketId, lp1), "sentinel burns the whole position");

        (uint256 sAt, , , ) = views.previewWithdraw(fixedMarketId, lp1, fullValue);
        assertEq(sAt, allShares, "amount == fullValue is a full exit");
        (uint256 sBelow, , , ) = views.previewWithdraw(fixedMarketId, lp1, fullValue - 1);
        assertLt(sBelow, allShares, "fullValue - 1 is a partial exit");

        _assertWithdrawParity(fixedMarketId, lp1, fullValue, "at fullValue");
        _assertWithdrawParity(fixedMarketId, lp1, fullValue - 1, "at fullValue - 1");
    }

    /// @notice Partial withdrawal at a non-divisible amount — the ceil on sharesBurned is real.
    function test_parity_partial_ceilPinned() public {
        _armActivePostVest();
        uint256 amount = 123_456_789; // odd vs the moved share price
        (uint256 pShares, uint256 pOut, , uint256 pPrice) = views.previewWithdraw(fixedMarketId, lp1, amount);

        assertEq(pOut, amount, "partial pays the requested amount");
        // Positive control: the ceil actually rounded (one fewer share would underpay).
        assertGe(Math.mulDiv(pShares, pPrice, WAD), amount, "burned shares cover the amount");
        assertLt(Math.mulDiv(pShares - 1, pPrice, WAD), amount, "ceil was binding");

        _assertWithdrawParity(fixedMarketId, lp1, amount, "partial ceil");
    }

    /// @notice Profit-vest cap binding: partial and full previews price at the entry anchor.
    function test_parity_capActive() public {
        _armCapActive();

        uint256 entryPrice = swapCore.getLpPosition(fixedMarketId, lp1).entryPrice;
        (, , bool pCap, uint256 pPrice) = views.previewWithdraw(fixedMarketId, lp1, 50_000e6);
        assertTrue(pCap, "preview reports the cap");
        assertEq(pPrice, entryPrice, "effective price is the entry anchor");

        _assertWithdrawParity(fixedMarketId, lp1, 50_000e6, "cap-active partial");
        _assertWithdrawParity(fixedMarketId, lp1, type(uint256).max, "cap-active full exit");
    }

    /// @notice Last-LP retain-1: sole LP exits over a deeply clamped book — one share is retained
    ///         and amountOut recomputed, identically on both paths.
    function test_parity_lastLp_retainOneShare() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();
        _buySwap(buyer1, mkt, NOTIONAL);
        refO.setValue(3e18); // 300% floating vs 5% fixed: pool-side obligation clamps at backing
        _advanceTime(30 days);
        vm.roll(block.number + 1);

        (, , uint256 locked) = swapCore.getPoolMetrics(mkt);
        assertGt(locked, 0, "positive control: pool must still be active");

        (uint256 pShares, , , ) = views.previewWithdraw(mkt, lp1, type(uint256).max);
        assertEq(pShares, swapCore.getLpShares(mkt, lp1) - 1, "one share retained");
        _assertWithdrawParity(mkt, lp1, type(uint256).max, "last-LP retain-1");
    }

    /// @notice Last-LP dust sweep: clean idle full exit pays pool.totalCollateral, not the floored
    ///         share value.
    function test_parity_lastLp_dustSweep() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_003e6); // odd seed so flooring leaves dust
        bytes32 s = _buySwap(buyer1, fixedMarketId, 100_000e6);
        _advanceTime(uint256(DEFAULT_SWAP_TERM) + 1);
        _settleSwap(s); // realizes fees into the pool; queue cleared, vest window long expired
        vm.roll(block.number + 1);

        assertEq(swapCore.vestingOutstanding(fixedMarketId), 0, "positive control: normal expiry books no vest");
        (, uint256 totalCollateral, uint256 locked) = swapCore.getPoolMetrics(fixedMarketId);
        assertEq(locked, 0, "positive control: pool idle after settlement");

        (, uint256 pOut, , ) = views.previewWithdraw(fixedMarketId, lp1, type(uint256).max);
        assertEq(pOut, totalCollateral, "sweep pays the whole pool");
        _assertWithdrawParity(fixedMarketId, lp1, type(uint256).max, "last-LP dust sweep");
    }

    // ── Revert parity ───────────────────────────────────────────────────

    function test_revertParity_unknownMarket_E300() public {
        _assertWithdrawRevertParity(bytes32(uint256(0xdead)), lp1, 1_000e6, Errors.E300.selector);
    }

    function test_revertParity_zeroAmount_E400() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        vm.roll(block.number + 1);
        _assertWithdrawRevertParity(fixedMarketId, lp1, 0, Errors.E400.selector);
    }

    function test_revertParity_emptyPool_E407() public {
        _assertWithdrawRevertParity(fixedMarketId, lp1, 1_000e6, Errors.E407.selector);
    }

    function test_revertParity_sameBlockDeposit_E413() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        // No roll: same block as the deposit.
        _assertWithdrawRevertParity(fixedMarketId, lp1, 1_000e6, Errors.E413.selector);
    }

    function test_revertParity_expiredUnsettled_E415() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _buySwap(buyer1, fixedMarketId, 100_000e6);
        _advanceTime(uint256(DEFAULT_SWAP_TERM) + 1);
        _assertWithdrawRevertParity(fixedMarketId, lp1, 1_000e6, Errors.E415.selector);
    }

    /// @notice Healthy sole LP with an open swap locking a material slice of the pool: the
    ///         retain-1 amount still exceeds the unlocked collateral, so both paths refuse E405.
    function test_revertParity_insufficientAvailable_E405() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _seasonSeed();
        _buySwap(buyer1, fixedMarketId, 5_000_000e6); // locks well above any pricing-margin dip
        _advanceTime(VEST + 1);
        vm.roll(block.number + 1);

        // Positive control computed from raw reads (the preview itself reverts E405 here): even
        // the retain-1-reduced payout exceeds the unlocked collateral.
        (uint256 totalShares, uint256 totalCollateral, uint256 locked) = swapCore.getPoolMetrics(fixedMarketId);
        uint256 retainOnePayout = Math.mulDiv(totalShares - 1, swapCore.getPoolBurnPrice(fixedMarketId), WAD);
        assertGt(retainOnePayout, totalCollateral - locked, "positive control: payout must exceed available");
        _assertWithdrawRevertParity(fixedMarketId, lp1, type(uint256).max, Errors.E405.selector);
    }

    /// @notice Sole LP holding exactly one share with an open swap: E416 on both paths.
    function test_revertParity_lastShareLocked_E416() public {
        _supplyCollateral(lp1, fixedMarketId, 1); // 1 atom -> exactly 1 share
        _seasonSeed();
        _buySwap(buyer1, fixedMarketId, 3_000); // tiny notional the 1-atom pool can back
        vm.roll(block.number + 1);

        (, , uint256 locked) = swapCore.getPoolMetrics(fixedMarketId);
        assertGt(locked, 0, "positive control: the tiny swap must lock collateral");
        assertEq(swapCore.getLpShares(fixedMarketId, lp1), 1, "positive control: exactly one share");
        _assertWithdrawRevertParity(fixedMarketId, lp1, type(uint256).max, Errors.E416.selector);
    }

    /// @notice Cap-active idle-pool full last-LP exit: E417 on both paths (LpProfitVest recipe).
    function test_revertParity_cappedLastLpIdleExit_E417() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        bytes32 s = _buySwap(buyer1, fixedMarketId, 100_000e6);
        _setOracleRate(referenceRateOracle, 0.001e18);
        _advanceTime(1 hours);
        vm.roll(block.number + 1);
        _exitEarly(s, buyer1); // pool idle, LP-favorable value realized, lp1 vest still active

        (, , bool capActive) = views.getLpVestState(fixedMarketId, lp1);
        assertTrue(capActive, "positive control: cap must bind");
        _assertWithdrawRevertParity(fixedMarketId, lp1, type(uint256).max, Errors.E417.selector);
    }

    /// @notice Undripped vesting reserve on a full last-LP exit: E419 until dripEnd, allowed at
    ///         dripEnd — on BOTH paths. Pins the `vestingOutstanding > 0` equivalence (its ceil
    ///         rounding keeps >= 1 atom withheld until dripEnd) at the exact boundary.
    function test_revertParity_undrippedVesting_E419_boundary() public {
        bytes32 s = _armForfeit(); // lp1's vest expired 30 days ago; no cap in play
        (uint256 booked, uint64 dripEnd) = _exitEarlyCapturingVest(s, buyer1);
        assertGt(booked, 0, "positive control: reserve must be booked");
        vm.roll(block.number + 1);

        _assertWithdrawRevertParity(mkt, lp1, type(uint256).max, Errors.E419.selector);

        vm.warp(uint256(dripEnd) - 1);
        assertGt(swapCore.vestingOutstanding(mkt), 0, "ceil keeps >= 1 atom until dripEnd");
        _assertWithdrawRevertParity(mkt, lp1, type(uint256).max, Errors.E419.selector);

        vm.warp(dripEnd);
        assertEq(swapCore.vestingOutstanding(mkt), 0, "outstanding reads zero at dripEnd");
        _assertWithdrawParity(mkt, lp1, type(uint256).max, "full exit at dripEnd (sweep)");
    }

    // ── Fuzz ────────────────────────────────────────────────────────────

    /// @notice Parity for any partial amount in the guard-free region of a mid-vest position.
    function testFuzz_parity_partial(uint256 amount) public {
        _armCapActive();

        (, uint256 fullValue, , ) = views.previewWithdraw(fixedMarketId, lp1, type(uint256).max);
        uint256 available = swapCore.totalLPAvailableCollateral(fixedMarketId);
        uint256 hi = fullValue - 1 < available ? fullValue - 1 : available;
        amount = bound(amount, 1, hi);

        _assertWithdrawParity(fixedMarketId, lp1, amount, "fuzz partial");
    }
}
