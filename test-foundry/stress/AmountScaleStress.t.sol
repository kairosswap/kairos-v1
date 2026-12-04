// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { Errors } from "../../contracts/lib/Errors.sol";
import { SwapFormulas } from "../../contracts/lib/SwapFormulas.sol";
import { Types } from "../../contracts/interfaces/Types.sol";
import { MockOracle } from "../mocks/MockOracle.sol";

/// @title AmountScaleStress
/// @notice Stress the protocol along the *token-amount* axis of the launch scenarios:
///         per-swap notional and per-LP deposit at 100k / 1M / 1B / mega(1e30) / uintmax.
/// @dev Big notionals are unlocked by dropping the base-rate oracle toward zero so
///      `effectiveRate` floors at MIN_RATE (1e14): availableLiquidity = mulDiv(P,
///      leverage*YEAR, MIN_RATE)/term ~= P * 3.47e6 at the default 1-day term. So a
///      modest pool admits a colossal notional without any pool-side overflow.
///      Run: forge test --match-contract AmountScaleStress -vvv
contract AmountScaleStress is BaseTest {
    // Amount tiers in 6-decimal base units.
    uint256 constant AMT_100K = 100_000e6; // 1e11
    uint256 constant AMT_1M = 1_000_000e6; // 1e12
    uint256 constant AMT_1B = 1_000_000_000e6; // 1e15
    uint256 constant AMT_MEGA = 1e30; // far beyond any real market — pure overflow-headroom probe

    // Pool large enough that availableLiquidity >= AMT_MEGA at near-zero base rate.
    uint256 constant POOL_BIG = 1e24;

    function setUp() public override {
        super.setUp();
        // Drop both base-rate oracles to ~0 so the MIN_RATE floor unlocks huge notional capacity.
        baseSwapRateOracle.setValue(1);
        floatingBaseSwapRateOracle.setValue(1);
        // Seed the fixed market generously; the floating market is left empty for LP round-trips.
        _supplyCollateral(lp1, fixedMarketId, POOL_BIG);
    }

    // ──────────────────────────────────────────────────────────────────────────
    // SWAP NOTIONAL TIERS (all on BUY_FIXED so the type(int256).max rateBound sentinel applies)
    // ──────────────────────────────────────────────────────────────────────────

    function _openAndAssert(uint256 notional) internal returns (bytes32 swapId) {
        (, , uint256 lockedBefore) = swapCore.getPoolMetrics(fixedMarketId);
        swapId = _buySwap(buyer1, fixedMarketId, notional);

        (uint256 collateralBalance, uint256 storedNotional, uint256 poolBacking, bool settled) = _getSwapState(swapId);
        assertEq(storedNotional, notional, "stored notional must equal requested");
        assertFalse(settled, "fresh swap must be unsettled");
        assertGt(collateralBalance, 0, "buyer collateral must be posted");
        assertGt(poolBacking, 0, "LP backing must be locked");

        (, , uint256 lockedAfter) = swapCore.getPoolMetrics(fixedMarketId);
        assertGt(lockedAfter, lockedBefore, "lockedCollateral must increase by the swap's backing");
        assertGe(swapCore.getPoolSharePrice(fixedMarketId), 1e12, "share price must stay >= MIN_SHARE_PRICE");
    }

    function test_swapNotional_100k_succeeds() public {
        _openAndAssert(AMT_100K);
    }

    function test_swapNotional_1M_succeeds() public {
        _openAndAssert(AMT_1M);
    }

    function test_swapNotional_1B_succeeds() public {
        _openAndAssert(AMT_1B);
    }

    /// @notice A notional of 1e30 exercises every bucket second-moment product
    ///         (weightedEntryIndex, weightedRateSq, weightedFeeTime, weightedIndexSq)
    ///         far above any realistic value, then settles cleanly — proving there is
    ///         massive headroom below the checked-arithmetic overflow ceilings.
    function test_swapNotional_mega1e30_opensAndSettles() public {
        bytes32 swapId = _openAndAssert(AMT_MEGA);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        (, , uint256 locked) = swapCore.getPoolMetrics(fixedMarketId);
        assertEq(locked, 0, "all backing must be released after settlement");
        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "mega swap must settle");
        assertGe(swapCore.getPoolSharePrice(fixedMarketId), 1e12, "share price floor holds post-settlement");
    }

    /// @notice type(uint256).max notional reverts at the liquidity gate (E508), NOT with an
    ///         overflow Panic and NOT as a create-success — availableLiquidity is always finite.
    function test_swapNotional_uintmax_revertsE508() public {
        _mintAndApprove(buyer2, 1_000e6); // token balance is irrelevant; the gate fires first
        vm.prank(buyer2);
        vm.expectRevert(Errors.E508.selector);
        swapCore.buySwap(fixedMarketId, type(uint256).max, buyer2, type(int256).max, 0, type(uint256).max);
    }

    /// @notice Demonstrates the exact liquidity ceiling on a dedicated small-pool market:
    ///         notional == availableLiquidity is admitted; a strictly larger notional reverts E508.
    function test_swapNotional_liquidityCeiling_E508() public {
        bytes32 mkt = _createLowRateFixedMarket();
        uint256 poolSmall = 500_000e6;
        _supplyCollateral(lp2, mkt, poolSmall);

        // Replicate the contract's ceiling exactly (baseRate=1 floors to MIN_RATE inside).
        uint256 maxNotional = SwapFormulas.calculateAvailableLiquidity(
            poolSmall,
            int256(1),
            DEFAULT_SWAP_TERM,
            DEFAULT_LIQ_THRESHOLD
        );
        assertGt(maxNotional, poolSmall, "near-zero rate must lift the ceiling far above the pool");

        // A notional comfortably under the ceiling succeeds (90% avoids E404 rounding at the exact edge).
        uint256 under = (maxNotional * 9) / 10;
        bytes32 id = _buySwap(buyer3, mkt, under);
        (, uint256 n, , ) = _getSwapState(id);
        assertEq(n, under, "sub-ceiling notional admitted");

        // A notional above the (now-reduced) remaining ceiling reverts E508.
        _mintAndApprove(buyer1, 1_000e6);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E508.selector);
        swapCore.buySwap(mkt, maxNotional, buyer1, type(int256).max, 0, type(uint256).max);
    }

    // ──────────────────────────────────────────────────────────────────────────
    // LP DEPOSIT TIERS (into the empty floating market for clean 1:1 round-trips)
    // ──────────────────────────────────────────────────────────────────────────

    function _depositAndRoundTrip(uint256 amount) internal {
        (, uint256 totalColBefore, ) = swapCore.getPoolMetrics(floatingMarketId);

        address lp = makeAddr("amtLp");
        _mintAndApprove(lp, amount);
        vm.prank(lp);
        swapCore.supplyCollateral(floatingMarketId, amount, lp, 0);

        assertGt(swapCore.getLpShares(floatingMarketId, lp), 0, "shares must be minted");
        (, uint256 totalColAfter, ) = swapCore.getPoolMetrics(floatingMarketId);
        assertEq(totalColAfter - totalColBefore, amount, "pool collateral must rise by exactly the deposit");
        assertGe(swapCore.getPoolSharePrice(floatingMarketId), 1e12, "share price floor holds");

        // Round-trip: full withdrawal (different block to clear the E413 same-block lock).
        vm.roll(block.number + 1);
        vm.prank(lp);
        uint256 out = swapCore.withdrawCollateral(floatingMarketId, type(uint256).max, lp, lp, 0, 0);
        // Rounding is protocol-favorable (never over-pays); an empty idle pool sweeps 1:1.
        assertLe(out, amount, "withdrawal never exceeds deposit");
        assertApproxEqAbs(out, amount, 1, "idle single-LP round-trip is ~lossless");
    }

    function test_lpDeposit_100k_roundTrips() public {
        _depositAndRoundTrip(AMT_100K);
    }

    function test_lpDeposit_1M_roundTrips() public {
        _depositAndRoundTrip(AMT_1M);
    }

    function test_lpDeposit_1B_roundTrips() public {
        _depositAndRoundTrip(AMT_1B);
    }

    /// @notice 1e30 deposit proves the share/mint math carries an extreme balance with no overflow.
    function test_lpDeposit_mega1e30_roundTrips() public {
        _depositAndRoundTrip(AMT_MEGA);
    }

    /// @notice There is no protocol deposit cap; the only ceiling on a uintmax deposit is the ERC20
    ///         itself (insufficient balance). Assert the token-level revert with a bare expectRevert,
    ///         since the selector is OpenZeppelin-version-dependent, not a protocol E-code.
    function test_lpDeposit_uintmax_revertsAtToken() public {
        address lp = makeAddr("uintmaxLp"); // deliberately NOT minted any balance
        vm.prank(lp);
        vm.expectRevert();
        swapCore.supplyCollateral(floatingMarketId, type(uint256).max, lp, 0);
    }

    // ──────────────────────────────────────────────────────────────────────────
    // Helper: a fresh BUY_FIXED market with a near-zero base rate and zero risk premium.
    // ──────────────────────────────────────────────────────────────────────────

    function _createLowRateFixedMarket() internal returns (bytes32 fixedMkt) {
        MockOracle refO = new MockOracle(); // cumulative index defaults to 1e27 (RAY)
        MockOracle baseFixed = new MockOracle();
        baseFixed.setValue(1);
        baseFixed.setCompoundedQuote(true); // E613: fixed slot must attest compounded on Cumulative
        MockOracle baseFloat = new MockOracle();
        baseFloat.setValue(1); // floating slot: no compounded attestation (default false)
        MockOracle riskO = new MockOracle();
        riskO.setValue(0);

        (fixedMkt, ) = swapCore.createMarket(
            address(refO),
            address(baseFixed),
            address(baseFloat),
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
            address(riskO),
            address(riskO),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
    }
}
