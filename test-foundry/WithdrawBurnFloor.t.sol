// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title WithdrawBurnFloorTest
/// @notice Regression tests for the accrued-only burn floor on LP withdrawals. A pool-side
///         liquidation realizes the full poolCollateralBacking, but the fair mark can price a much
///         smaller loss when the projected remaining leg reverses the accrued one — so a withdrawal
///         ordered just before the (permissionless, observable) liquidation used to escape the
///         crystallized loss and push it onto the remaining LPs. withdrawCollateral now burns at
///         getPoolBurnPrice = min(fair, accrued-only) — the accrued basis is what the liquidation
///         trigger reads and what the liquidation transfer realizes. These tests pin: (1) the floor
///         engages materially in the armed state, (2) withdrawing before vs after the liquidation
///         pays the same (the ordering gap is closed) and the staying LP is indifferent to the
///         ordering, (3) one-directionality — a seizable buyer (accrued above fair) leaves burns on
///         the fair mark, (4) idle pools are unpriced by the floor, and (5) getLpValue mirrors the
///         realized withdrawal exactly.
contract WithdrawBurnFloorTest is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal fmkt; // BUY_FLOATING (buyer-side liquidation on a reference spike)
    bytes32 internal xmkt; // BUY_FIXED  (pool-side liquidation on a reference spike)

    uint64 internal constant LEV = 1e18;
    uint32 internal constant TERM = 90 days;
    uint256 internal constant LP_AMT = 500_000e6; // per LP; two LPs so exits are never last-LP
    uint256 internal constant NOTIONAL = 2_000_000e6;
    int256 internal constant START_RATE = 0.05e18; // 5%
    // Buyer-side arming (fmkt) needs a deep spike so the accrued floating leg exhausts the buyer's
    // collateral; mirrors LiquidationVesting.t.sol.
    int256 internal constant SPIKE_RATE = 2.5e18; // 250%
    // Pool-side arming (xmkt) needs a CALIBRATED spike: accrued floating must put the pool's net
    // obligation just past the liquidation threshold (backing − reward) WITHOUT driving the fair
    // mark into the bucket's totalPoolBacking cap once the projected remaining leg reverses at
    // LOW_BASE. Backing = N·5%·90/365 ≈ 24,657e6; at 21% the ~30-day accrued obligation lands
    // ≈ 25.5k — over the ≈ 23.4k threshold, while the fair mark (accrued + ~16k projected
    // reversal) stays ≈ −9k, far inside the cap. That accrued ≥ trigger > fair gap is exactly the
    // ordering hole the burn floor must close.
    int256 internal constant MILD_SPIKE = 0.21e18; // 21%
    int256 internal constant LOW_BASE = 0.001e18; // 0.1%, strictly positive (E512 guard)

    function setUp() public override {
        super.setUp();

        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();

        refO.setValue(START_RATE);
        baseO.setValue(START_RATE);
        baseO.setCompoundedQuote(true); // BUY_FIXED slot attests compounded (E613)
        floatBaseO.setValue(START_RATE);
        rpO.setValue(0); // isolate the mechanism: no risk premium

        (xmkt, fmkt) = swapCore.createMarket(
            address(refO),
            address(baseO),
            address(floatBaseO),
            address(token),
            LEV,
            TERM,
            0.01e18, // utilFeeSlope
            0.7e18, // kink
            0.05e18, // maxKinkFee
            true, // earlyExitAllowed
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            32, // numBuckets (>= TERM/interval + 1 = 90/9 + 1 = 11, E705)
            15 days, // bucketInterval — E729: interval >= TERM/6 = 15 days
            address(rpO),
            address(rpO),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    // ── Local helpers ───────────────────────────────────────────────────

    function _withdrawAll(bytes32 mkt, address lp) internal returns (uint256) {
        vm.roll(block.number + 1); // clear the 1-block deposit lock
        vm.prank(lp);
        return swapCore.withdrawCollateral(mkt, type(uint256).max, lp, lp, 0, 0);
    }

    function _liquidate(bytes32 swapId) internal {
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
    }

    /// @dev Ages the seed liquidity a full util-fee EMA window so subsequent buys price as
    ///      seasoned (near-zero utilization fee) rather than top-of-curve.
    function _seasonSeed() internal {
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
    }

    /// @dev Arms a pool-side-liquidatable BUY_FIXED swap with a REVERSING fair mark: two LPs + one
    ///      swap, advanced to mid-life; the reference spikes just past the liquidation threshold
    ///      while both base-oracle slots drop to LOW_BASE so the projected remaining leg pulls the
    ///      fair mark well inside the collateral cap. Leaves accrued ≥ trigger > fair.
    function _armPoolLiquidatableReversing() internal returns (bytes32 swapId) {
        _supplyCollateral(lp1, xmkt, LP_AMT); // incumbent
        _supplyCollateral(lp2, xmkt, LP_AMT); // exiter
        _seasonSeed();
        swapId = _buySwap(buyer1, xmkt, NOTIONAL);
        _advanceTime(30 days);
        refO.setValue(MILD_SPIKE);
        baseO.setValue(LOW_BASE);
        floatBaseO.setValue(LOW_BASE);
        swapCore.updateMarketRateIndex(xmkt);
    }

    /// @dev Arms a buyer-side-liquidatable BUY_FLOATING swap (accrued mark ABOVE fair); mirrors
    ///      LiquidationVesting.t.sol's _armBuyerLiquidatable.
    function _armBuyerLiquidatable() internal returns (bytes32 swapId) {
        _supplyCollateral(lp1, fmkt, LP_AMT);
        swapId = _buySwap(buyer1, fmkt, NOTIONAL);
        _advanceTime(30 days);
        refO.setValue(SPIKE_RATE);
        baseO.setValue(LOW_BASE);
        floatBaseO.setValue(LOW_BASE);
        swapCore.updateMarketRateIndex(fmkt);
    }

    // ── Tests ───────────────────────────────────────────────────────────

    /// (1) In the armed state the floor must actually engage: the burn price sits materially below
    ///     the fair mark (the pre-fix escape margin), pricing the executable liquidation into exits.
    function test_BurnFloorEngagesWhenPoolSideLiquidatable() public {
        _armPoolLiquidatableReversing();

        uint256 fair = swapCore.getPoolSharePrice(xmkt);
        uint256 burn = swapCore.getPoolBurnPrice(xmkt);

        // Gap ≈ (backing − fair loss) / pool ≈ 16k / 1M ≈ 1.6%. Require at least 1% so the test
        // fails loudly if the floor stops engaging (burn == fair was the pre-fix behavior).
        assertLt(burn, fair, "burn floor did not engage");
        assertGe(fair - burn, fair / 100, "burn floor gap immaterial - scenario no longer armed");
    }

    /// (2) The ordering gap is closed: an LP that exits one transaction before the pool-side
    ///     liquidation receives the same as one that exits just after it (the calibrated accrued
    ///     obligation exceeds the backing, so the accrued mark caps at exactly the post-liquidation
    ///     loss), and the LP that stays is indifferent to the ordering.
    function test_WithdrawBeforePoolLiquidationMatchesAfter() public {
        bytes32 s = _armPoolLiquidatableReversing();
        uint256 snap = vm.snapshotState();

        // Ordering A: lp2 exits BEFORE the liquidation, which must still be executable after it.
        uint256 exiterBefore = _withdrawAll(xmkt, lp2);
        _liquidate(s);
        uint256 stayerA = _withdrawAll(xmkt, lp1);

        vm.revertToState(snap);

        // Ordering B: the liquidation lands first, then lp2 exits from the crystallized state.
        _liquidate(s);
        uint256 exiterAfter = _withdrawAll(xmkt, lp2);
        uint256 stayerB = _withdrawAll(xmkt, lp1);

        // Pre-fix, exiterBefore exceeded exiterAfter by ~½ of the ~16k fair-vs-realized gap.
        assertApproxEqRel(exiterBefore, exiterAfter, 5e15, "exit ordering still moves the exiter's payout");
        assertApproxEqRel(stayerA, stayerB, 5e15, "exit ordering still moves the staying LP's payout");
    }

    /// (3) One-directional: a seizable buyer puts the accrued mark ABOVE fair, so the burn stays on
    ///     the FAIR basis (not dropped to accrued) — exiting early forgoes the coming (drip-vested)
    ///     gain, never captures it. Under conservative bounds the burn uses the fair LOWER bound,
    ///     which can sit marginally below the informational netted-fair mark (getPoolSharePrice)
    ///     when the seizable buyer's gain is capped at its own collateral — a conservative,
    ///     incumbent-favored correction, never an upward lift. Pin: burn <= netted fair, and within
    ///     the bound's per-share slack of it (NOT dropped toward the much-lower accrued mark).
    function test_BurnPriceStaysFairWhenBuyerSideLiquidatable() public {
        _armBuyerLiquidatable();
        uint256 burn = swapCore.getPoolBurnPrice(fmkt);
        uint256 fair = swapCore.getPoolSharePrice(fmkt);
        assertLe(burn, fair, "burn price lifted above fair by a buyer-side recovery");
        // Stays on the fair basis: within 0.1% of netted fair, not collapsed to accrued.
        assertApproxEqRel(burn, fair, 1e15, "burn dropped materially below the fair basis");
    }

    /// (4) Idle pools (no active swaps) skip the accrued pass entirely: burn == fair == idle price,
    ///     and a full round-trip returns the deposit unchanged.
    function test_IdlePoolUnaffectedByBurnFloor() public {
        _supplyCollateral(lp1, xmkt, LP_AMT);
        assertEq(swapCore.getPoolBurnPrice(xmkt), swapCore.getPoolSharePrice(xmkt), "idle burn != fair");
        assertEq(_withdrawAll(xmkt, lp1), LP_AMT, "idle round-trip not value-preserving");
    }

    /// (5) getLpValue mirrors the realized withdrawal exactly while the floor binds, so off-chain
    ///     valuation and the burn path cannot diverge.
    function test_GetLpValueMatchesRealizedWithdrawal() public {
        _armPoolLiquidatableReversing();
        uint256 quoted = swapCore.getLpValue(xmkt, lp2);
        uint256 realized = _withdrawAll(xmkt, lp2);
        assertEq(quoted, realized, "getLpValue diverged from the realized burn");
    }

    /// (6) Intentional step at the liquidation trigger: a pool-side liquidation removes the FULL
    ///     poolCollateralBacking (reward to the liquidator + remainder to the buyer), so the pool's
    ///     realizable value genuinely drops by the reward slice (liquidationIncentive × backing) the
    ///     instant the swap becomes seizable — below the trigger no one can execute the seizure, at
    ///     the trigger a rational liquidator will. The burn lower bound prices that step in
    ///     (BucketBoundsLib liqExt), so an exit ordered just before the (now-executable) liquidation
    ///     cannot dodge the reward and shift it onto the remaining LPs. This CLOSES finding 2's
    ///     incentive-slice residual; the pre-fix continuous burn understated the loss by exactly the
    ///     reward in the armed window. Pins: (a) the step appears at the trigger, is DOWNWARD, and is
    ///     bounded by the reward slice, and (b) the floor binds (burn < fair) at the trigger.
    function test_BurnPriceStepsDownAtLiquidationThreshold() public {
        uint256 entryTs = block.timestamp; // read before any warp in this frame (via_ir CSE hazard)
        _supplyCollateral(lp1, xmkt, LP_AMT);
        _supplyCollateral(lp2, xmkt, LP_AMT);
        _seasonSeed();
        bytes32 s = _buySwap(buyer1, xmkt, NOTIONAL);
        refO.setValue(MILD_SPIKE);
        baseO.setValue(LOW_BASE);
        floatBaseO.setValue(LOW_BASE);

        // Walk in ABSOLUTE 2h warps (relative warps are loop-invariant-hoisted under via_ir) from
        // 20 days — below the ~30-day MILD_SPIKE trigger — until the first liquidatable step.
        uint256 burnPrev;
        for (uint256 i = 0; i < 200; i++) {
            vm.warp(entryTs + 20 days + i * 2 hours);
            swapCore.updateMarketRateIndex(xmkt);
            uint256 burnNow = swapCore.getPoolBurnPrice(xmkt);
            uint256 snap = vm.snapshotState();
            vm.prank(liquidator);
            bool liquidatable;
            try swapCore.liquidateSwap(s) { liquidatable = true; } catch {}
            vm.revertToState(snap);
            if (liquidatable) {
                assertGt(burnPrev, 0, "already liquidatable at arming - walk never sampled below the trigger");
                // The step is DOWNWARD (realizable value drops) — never a jump up an exiter profits from.
                assertLe(burnNow, burnPrev, "burn price must not rise across the trigger");
                // ...and bounded by the reward slice per share. reward = incentive × backing;
                // per-share bound = reward × WAD / totalShares, with generous headroom for accrual
                // over the 2h step and the aggregate-vs-single valuation dust.
                (uint256 shares, , ) = _getPoolMetrics(xmkt);
                uint256 backing = NOTIONAL * uint256(START_RATE) / WAD * TERM / 365 days;
                uint256 rewardPerShare = Math.mulDiv(backing * DEFAULT_LIQ_INCENTIVE / WAD, WAD, shares);
                assertLe(burnPrev - burnNow, rewardPerShare + 5e14, "step exceeds the reward slice");
                assertLt(burnNow, swapCore.getPoolSharePrice(xmkt), "floor not binding at the trigger");
                return;
            }
            burnPrev = burnNow;
        }
        revert("swap never became liquidatable");
    }
}
