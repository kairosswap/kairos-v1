// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title MinCollateralTest
/// @notice Verify per-market minCollateral: storage, hash influence, buySwap enforcement, and validation.
contract MinCollateralTest is BaseTest {
    // Collateral floor for the custom market.
    // At 5% rate, 1-day term, 0.95 leverage: 1_000e6 notional → ~144_196 raw collateral units.
    // 10_000e6 notional → ~1_441_963 raw collateral units (above CUSTOM_MIN).
    //     10e6 notional → ~     1_441 raw collateral units (below CUSTOM_MIN).
    uint88 constant CUSTOM_MIN = 10_000; // raw collateral units (6-decimal token)

    // Second market pair with a higher minCollateral
    bytes32 public customFixedId;
    bytes32 public customFloatingId;

    function setUp() public override {
        super.setUp(); // creates default market pair with minCollateral = 1

        // Create a second market pair with CUSTOM_MIN
        (customFixedId, customFloatingId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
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
            CUSTOM_MIN,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Seed both market pairs with liquidity
        _supplyCollateral(lp1, fixedMarketId, 10_000_000e6);
        _supplyCollateral(lp1, customFixedId, 10_000_000e6);
    }

    // ── Helper ─────────────────────────────────────────────────────────

    /// @notice Read minCollateral from the auto-generated markets getter
    function _getMinCollateral(bytes32 marketId) internal view returns (uint88 minColl) {
        // Market struct has 22 fields; getter returns all including Pool.
        // minCollateral is the last (22nd) return value.
        (,,,,,,,,,,,,,,,,,,,,, minColl) = swapCore.markets(marketId);
    }

    // ── Storage tests ──────────────────────────────────────────────────

    /// @notice Default market stores minCollateral = 1
    function test_defaultMarket_minCollateral_isOne() public view {
        assertEq(_getMinCollateral(fixedMarketId), 1);
        assertEq(_getMinCollateral(floatingMarketId), 1);
    }

    /// @notice Custom market stores the configured CUSTOM_MIN
    function test_customMarket_minCollateral_stored() public view {
        assertEq(_getMinCollateral(customFixedId), CUSTOM_MIN);
        assertEq(_getMinCollateral(customFloatingId), CUSTOM_MIN);
    }

    // ── Hash tests ─────────────────────────────────────────────────────

    /// @notice Markets with different minCollateral produce different IDs
    function test_differentMinCollateral_differentMarketIds() public view {
        assertTrue(fixedMarketId != customFixedId, "Fixed IDs should differ");
        assertTrue(floatingMarketId != customFloatingId, "Floating IDs should differ");
    }

    // ── Enforcement tests ──────────────────────────────────────────────

    /// @notice Trade whose collateral exceeds CUSTOM_MIN succeeds
    /// 1_000e6 notional at 5%/yr, 1-day term → ~144_196 raw collateral > CUSTOM_MIN
    function test_buySwap_aboveMinimum_succeeds() public {
        _buySwap(buyer1, customFixedId, 1_000e6);
    }

    /// @notice Trade whose collateral falls below CUSTOM_MIN reverts with E503
    /// 10e6 notional at 5%/yr, 1-day term → ~1_441 raw collateral < CUSTOM_MIN
    function test_buySwap_belowMinimum_reverts() public {
        _mintAndApprove(buyer1, 10e6);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E503.selector);
        swapCore.buySwap(customFixedId, 10e6, buyer1, type(int256).max, 0, type(uint256).max);
    }

    /// @notice Trade of 1 wei on custom market reverts (well below CUSTOM_MIN)
    function test_buySwap_oneWei_reverts() public {
        _mintAndApprove(buyer1, 1);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E503.selector);
        swapCore.buySwap(customFixedId, 1, buyer1, type(int256).max, 0, type(uint256).max);
    }

    /// @notice Default market (minCollateral = 1) allows small trades that produce valid collateral
    function test_defaultMarket_allowsSmallTrades() public {
        // 100e6 is $100 — small but well above collateral rounding thresholds
        _buySwap(buyer1, fixedMarketId, 100e6);
    }

    // ── Validation tests ───────────────────────────────────────────────

    /// @notice Creating a market with minCollateral = 0 reverts
    function test_createMarket_zeroMinCollateral_reverts() public {
        vm.expectRevert(Errors.E721.selector);
        swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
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
            0, // minCollateral = 0 should revert
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    // ── Full lifecycle test ────────────────────────────────────────────

    /// @notice Buy, advance time, settle — full lifecycle with per-market minCollateral
    function test_fullLifecycle_withMinCollateral() public {
        bytes32 swapId = _buySwap(buyer1, customFixedId, 1_000e6);

        // Advance past swap term
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle
        _settleSwap(swapId);

        // Verify settled
        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "Swap should be settled");
    }
}
