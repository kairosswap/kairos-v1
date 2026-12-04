// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/SwapFormulas.sol";
import { SwapEvents } from "../contracts/lib/SwapEvents.sol";
import { Views } from "../contracts/lib/Views.sol";

/// @title BuyRateLimit
/// @notice Per-market cap on how fast buys can lock LP collateral (Types.BuyRateLimit): a token
///         bucket of maxWad × seasoned totalCollateral, refilling over BUY_RATE_WINDOW. Tightening is
///         immediate, loosening waits BUY_RATE_LOOSEN_DELAY. Budgets below are in LP collateral.
contract BuyRateLimitTest is BaseTest {
    uint256 internal constant BASE_DEPOSIT = 1_000_000e6;
    uint64 internal constant LIMIT = 0.2e18; // 20% of the pool per window → 200k budget
    uint256 internal constant BUDGET = 200_000e6;

    Views internal views;

    function setUp() public override {
        super.setUp();
        views = new Views(address(swapCore));
        _supplyCollateral(lp1, fixedMarketId, BASE_DEPOSIT);
        _supplyCollateral(lp1, floatingMarketId, BASE_DEPOSIT);
        _season();
    }

    // ── Helpers ────────────────────────────────────────────────────────────

    /// @dev Notional whose LP backing is at most `collateral` at the default rate/term/leverage.
    function _notionalFor(uint256 collateral) internal pure returns (uint256) {
        return SwapFormulas.calculateAvailableLiquidity(
            collateral, DEFAULT_BASE_RATE, DEFAULT_SWAP_TERM, DEFAULT_LIQ_THRESHOLD
        );
    }

    function _lpColl(uint256 notional) internal pure returns (uint256) {
        return SwapFormulas.calculateLPCollateral(notional, DEFAULT_BASE_RATE, DEFAULT_SWAP_TERM, DEFAULT_LIQ_THRESHOLD);
    }

    function _warp(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(vm.getBlockNumber() + 1);
    }

    /// @dev Ages the pool a full EMA window so every deposit so far prices as seasoned.
    function _season() internal {
        _warp(swapCore.UTIL_AVG_WINDOW() + 1);
    }

    function _expectBuyReverts(bytes32 marketId, uint256 collateral) internal {
        uint256 notional = _notionalFor(collateral);
        _mintAndApprove(buyer1, notional);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E423.selector);
        swapCore.buySwap(marketId, notional, buyer1, type(int256).max, 0, type(uint256).max);
    }

    /// @dev A second pair on the same oracles and token as BaseTest's default markets.
    function _createPair(uint64 buyRateLimitWad) internal returns (bytes32 fixedId, bytes32 floatingId) {
        return swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            buyRateLimitWad,
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
    }

    // ── Default and basic enforcement ─────────────────────────────────────

    /// @notice A market created with 0 starts disabled: one buy can take 90% of the pool.
    function test_zeroAtCreationIsDisabled() public {
        _buySwap(buyer1, fixedMarketId, _notionalFor((BASE_DEPOSIT * 9) / 10));
        (uint64 maxWad, uint256 remaining) = views.previewBuyRateLimit(fixedMarketId);
        assertEq(maxWad, 0);
        assertEq(remaining, type(uint256).max);
    }

    /// @notice createMarket's buyRateLimitWad seeds both sides of the pair and emits Set for each. A
    ///         fresh pool's seasoned total is zero, so the budget only ramps in as the first deposit
    ///         seasons. The seeded value is live, so loosening it is delayed like any other.
    function test_creationSeedsBothSides() public {
        vm.expectEmit(false, false, false, true, address(swapCore));
        emit SwapEvents.BuyRateLimitSet(bytes32(0), LIMIT);
        vm.expectEmit(false, false, false, true, address(swapCore));
        emit SwapEvents.BuyRateLimitSet(bytes32(0), LIMIT);
        (bytes32 newFixed, bytes32 newFloating) = _createPair(LIMIT);

        (uint64 maxWad,) = views.previewBuyRateLimit(newFixed);
        assertEq(maxWad, LIMIT);
        (maxWad,) = views.previewBuyRateLimit(newFloating);
        assertEq(maxWad, LIMIT);

        _supplyCollateral(lp1, newFixed, BASE_DEPOSIT);
        _expectBuyReverts(newFixed, 1_000e6); // unseasoned: the budget is still zero
        _season();
        (, uint256 remaining) = views.previewBuyRateLimit(newFixed);
        assertEq(remaining, BUDGET);
        _buySwap(buyer1, newFixed, _notionalFor(BUDGET - 1_000e6));

        swapCore.setBuyRateLimit(newFixed, 0); // queued, not immediate
        _expectBuyReverts(newFixed, 10_000e6);
    }

    function test_creationRejectsAboveOneHundredPercent() public {
        vm.expectRevert(Errors.E732.selector);
        _createPair(1e18 + 1);
        _createPair(1e18);
    }

    /// @notice Buys fit until the window's budget is used, then E423 — whether as one buy or many.
    function test_budgetBinds() public {
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);

        _expectBuyReverts(fixedMarketId, BUDGET + 1_000e6); // one buy over budget

        _buySwap(buyer1, fixedMarketId, _notionalFor(150_000e6));
        _buySwap(buyer2, fixedMarketId, _notionalFor(45_000e6));
        _expectBuyReverts(fixedMarketId, 10_000e6); // 205k > 200k
        _buySwap(buyer2, fixedMarketId, _notionalFor(4_000e6)); // 199k still fits
    }

    /// @notice The used budget drains linearly: half a window frees half the budget.
    function test_refillsLinearly() public {
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);
        _buySwap(buyer1, fixedMarketId, _notionalFor(199_000e6));
        _expectBuyReverts(fixedMarketId, 5_000e6);

        _warp(SwapFormulas.BUY_RATE_WINDOW / 2); // used ≈ 199k − 100k = 99k
        _expectBuyReverts(fixedMarketId, 110_000e6);
        _buySwap(buyer2, fixedMarketId, _notionalFor(100_000e6));

        _warp(SwapFormulas.BUY_RATE_WINDOW); // fully drained
        _buySwap(buyer3, fixedMarketId, _notionalFor(199_000e6));
    }

    /// @notice The budget is sized off seasoned liquidity: a deposit right before the buy doesn't
    ///         raise it. Positive control: once that deposit has seasoned, the same buy fits.
    function test_jitDepositDoesNotRaiseBudget() public {
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);
        _supplyCollateral(lp2, fixedMarketId, 9 * BASE_DEPOSIT); // spot 10M, seasoned still 1M

        _expectBuyReverts(fixedMarketId, 250_000e6);

        _season();
        _buySwap(buyer1, fixedMarketId, _notionalFor(250_000e6)); // budget now 2M
    }

    /// @notice Each market in a pair has its own budget.
    function test_perMarket() public {
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);
        _expectBuyReverts(fixedMarketId, 250_000e6);
        _buySwap(buyer1, floatingMarketId, _notionalFor(250_000e6));
    }

    // ── Budget accounting ─────────────────────────────────────────────────

    /// @notice `used` is never re-scaled when the budget shrinks. After the pool loses collateral,
    ///         every buy is refused while `used` exceeds the new budget, until a full window since the
    ///         last successful buy resets it — bounded at one window, in the conservative direction.
    function test_poolShrinkLocksOutUntilWindowResets() public {
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);
        _buySwap(buyer1, fixedMarketId, _notionalFor(199_000e6));

        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, 700_000e6, lp1, lp1, 0, 0); // EMA ratchets down with spot
        (, uint256 totalCollateral,) = swapCore.getPoolMetrics(fixedMarketId);
        uint256 budget = Math.mulDiv(totalCollateral, LIMIT, 1e18); // ≈ 60k, well under the 199k used

        (, uint256 remaining) = views.previewBuyRateLimit(fixedMarketId);
        assertEq(remaining, 0);
        _expectBuyReverts(fixedMarketId, 1_000e6);

        _warp(SwapFormulas.BUY_RATE_WINDOW - 1); // drained one budget, still over
        _expectBuyReverts(fixedMarketId, 1_000e6);

        _warp(1); // a full window since the last buy: used resets
        (, remaining) = views.previewBuyRateLimit(fixedMarketId);
        assertEq(remaining, budget);
        _buySwap(buyer2, fixedMarketId, _notionalFor(budget - 1_000e6));
    }

    /// @notice The same lockout follows an immediate tighten: the emergency lever refuses every buy,
    ///         not just those over the new budget, until the window since the last buy elapses.
    function test_tightenLocksOutUntilWindowResets() public {
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);
        _buySwap(buyer1, fixedMarketId, _notionalFor(199_000e6));
        swapCore.setBuyRateLimit(fixedMarketId, 0.05e18); // 50k budget, 199k used

        _expectBuyReverts(fixedMarketId, 1_000e6);
        _warp(SwapFormulas.BUY_RATE_WINDOW - 1);
        _expectBuyReverts(fixedMarketId, 1_000e6);
        _warp(1);
        _buySwap(buyer2, fixedMarketId, _notionalFor(49_000e6));
    }

    /// @notice Only buys move `used`: an early exit returns the LP backing to the pool but not the
    ///         budget. Compared at one timestamp so the linear refill cancels out.
    function test_earlyExitDoesNotRefundBudget() public {
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, _notionalFor(150_000e6));
        _warp(1); // early exit requires entryTimestamp < now

        (, uint256 before) = views.previewBuyRateLimit(fixedMarketId);
        (,,,, uint256 usedBefore) = swapCore.buyRateLimit(fixedMarketId);
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);

        (, uint256 after_) = views.previewBuyRateLimit(fixedMarketId);
        (,,,, uint256 usedAfter) = swapCore.buyRateLimit(fixedMarketId);
        assertEq(usedAfter, usedBefore, "exit must not touch used");
        assertEq(after_, before, "exit must not refund the budget");
        assertLt(after_, BUDGET, "the exited buy stays charged");
        _expectBuyReverts(fixedMarketId, after_ + 1_000e6);
    }

    // ── Governance ────────────────────────────────────────────────────────

    /// @notice Loosening waits the delay: the old limit stays enforced until the eta, then the new
    ///         one is live without any further call.
    function test_loosenIsDelayed() public {
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);

        uint64 eta = uint64(vm.getBlockTimestamp() + SwapFormulas.BUY_RATE_LOOSEN_DELAY);
        vm.expectEmit(true, false, false, true, address(swapCore));
        emit SwapEvents.BuyRateLimitQueued(fixedMarketId, 0.5e18, eta);
        swapCore.setBuyRateLimit(fixedMarketId, 0.5e18);

        (uint64 live,) = views.previewBuyRateLimit(fixedMarketId);
        assertEq(live, LIMIT, "loosening must not be live before its eta");
        _expectBuyReverts(fixedMarketId, 250_000e6);

        _warp(SwapFormulas.BUY_RATE_LOOSEN_DELAY - 1);
        _expectBuyReverts(fixedMarketId, 250_000e6);

        _warp(1);
        (live,) = views.previewBuyRateLimit(fixedMarketId);
        assertEq(live, 0.5e18);
        uint256 notional = _notionalFor(250_000e6);
        _mintAndApprove(buyer1, notional);
        vm.expectEmit(true, false, false, true, address(swapCore));
        emit SwapEvents.BuyRateLimitSet(fixedMarketId, 0.5e18); // the promoting buy announces it
        vm.prank(buyer1);
        swapCore.buySwap(fixedMarketId, notional, buyer1, type(int256).max, 0, type(uint256).max);
        (uint64 stored, uint64 pending, uint64 pendingEta,,) = swapCore.buyRateLimit(fixedMarketId);
        assertEq(stored, 0.5e18, "the buy promotes the matured loosening");
        assertEq(pending, 0);
        assertEq(pendingEta, 0);
    }

    /// @notice Disabling counts as loosening.
    function test_disableIsDelayed() public {
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);
        swapCore.setBuyRateLimit(fixedMarketId, 0);
        _expectBuyReverts(fixedMarketId, 250_000e6);

        _warp(SwapFormulas.BUY_RATE_LOOSEN_DELAY);
        _buySwap(buyer1, fixedMarketId, _notionalFor((BASE_DEPOSIT * 9) / 10));
    }

    /// @notice Enabling and tightening apply in the same block.
    function test_tightenIsImmediate() public {
        vm.expectEmit(true, false, false, true, address(swapCore));
        emit SwapEvents.BuyRateLimitSet(fixedMarketId, 0.5e18);
        swapCore.setBuyRateLimit(fixedMarketId, 0.5e18);
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);
        _expectBuyReverts(fixedMarketId, 250_000e6);
    }

    /// @notice Re-setting the live value cancels a queued loosening.
    function test_tightenCancelsQueuedLoosening() public {
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);
        swapCore.setBuyRateLimit(fixedMarketId, 0.5e18);
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);

        _warp(SwapFormulas.BUY_RATE_LOOSEN_DELAY);
        _expectBuyReverts(fixedMarketId, 250_000e6);
    }

    function test_onlyMarketOwner() public {
        vm.prank(lp1);
        vm.expectRevert(Errors.E202.selector);
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);
    }

    function test_rejectsAboveOneHundredPercent() public {
        vm.expectRevert(Errors.E732.selector);
        swapCore.setBuyRateLimit(fixedMarketId, 1e18 + 1);
        swapCore.setBuyRateLimit(fixedMarketId, 1e18);
    }

    // ── Views ─────────────────────────────────────────────────────────────

    /// @notice The preview matches what the buy path charges, before and after a buy and mid-refill.
    function test_previewMatchesBuyPath() public {
        swapCore.setBuyRateLimit(fixedMarketId, LIMIT);
        (, uint256 remaining) = views.previewBuyRateLimit(fixedMarketId);
        assertEq(remaining, BUDGET);

        uint256 notional = _notionalFor(150_000e6);
        _buySwap(buyer1, fixedMarketId, notional);
        (, remaining) = views.previewBuyRateLimit(fixedMarketId);
        assertEq(remaining, BUDGET - _lpColl(notional));

        _warp(SwapFormulas.BUY_RATE_WINDOW / 4);
        (, remaining) = views.previewBuyRateLimit(fixedMarketId);
        assertEq(remaining, BUDGET - _lpColl(notional) + BUDGET / 4);

        // The preview is exact: a buy whose backing fits it succeeds, one just past it reverts.
        // calculateLPCollateral rounds up, so step the round-tripped notional down until it fits.
        uint256 fits = _notionalFor(remaining);
        while (_lpColl(fits) > remaining) fits--;
        assertGt(_lpColl(fits), remaining - 10, "sized to within dust of the budget");
        _expectBuyReverts(fixedMarketId, remaining + 1_000e6);
        _buySwap(buyer2, fixedMarketId, fits);
    }
}
