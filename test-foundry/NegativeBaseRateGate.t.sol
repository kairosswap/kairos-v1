// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title NegativeBaseRateGateTest
/// @notice Verifies the direction-symmetric negative-base-rate gate at buySwap entry (E512).
///
///         A `Cumulative` reference oracle yields a monotone index, so the realized floating
///         leg is always >= 0 and its fair forward (`baseRate`) can never legitimately be
///         negative. On BUY_FIXED, a negative `baseRate` paired with a non-negative floating
///         leg makes the position one-sided: the buyer can never owe and is guaranteed a
///         payout capped at the LP backing, draining honest LPs. On BUY_FLOATING, it opens a
///         position that every remaining-tenor consumer (MtM share price, early exit, NAV
///         views) immediately rejects with the same E512 — unpriceable and un-exitable until
///         maturity. The gate rejects both at entry, before the rate-type branch (audit L-08).
///
///         Spot / SpotCompound references (e.g. perp funding) can legitimately go negative,
///         so the gate is conditioned on the reference oracle's convention and must NOT block
///         negative rates there.
contract NegativeBaseRateGateTest is BaseTest {
    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;

    int256 constant NEG_RATE = -0.02e18; // -2%
    int256 constant SMALL_NEG_RATE = -0.0001e18; // -0.01% (fees would lift swapRate back above zero)

    /// @dev Mint + approve a buyer and attempt a no-slippage-bound BUY_FIXED.
    function _attemptBuy(address buyer, bytes32 marketId, uint256 notional) internal returns (bytes32) {
        token.mint(buyer, notional);
        vm.prank(buyer);
        token.approve(address(swapCore), notional);
        vm.prank(buyer);
        return swapCore.buySwap(marketId, notional, buyer, type(int256).max, 0, type(uint256).max);
    }

    /// @notice Cumulative market + negative baseRate (drain config) → reverts E512.
    function test_buyFixed_negativeBaseRate_cumulative_reverts() public {
        // Default `fixedMarketId` is created in BaseTest with the Cumulative convention.
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        // Flip the (independent) base-swap-rate oracle negative after creation/supply.
        baseSwapRateOracle.setValue(NEG_RATE);

        token.mint(buyer1, NOTIONAL);
        vm.prank(buyer1);
        token.approve(address(swapCore), NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E512.selector);
        swapCore.buySwap(fixedMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
    }

    /// @notice The gate is on `baseRate`, not `swapRate`: a small negative baseRate that fees
    ///         would otherwise lift back above zero is STILL rejected on a Cumulative market.
    ///         Documents the deliberately-stricter choice (a negative forward on a non-negative
    ///         floating index is never legitimate, regardless of fees).
    function test_buyFixed_smallNegativeBaseRate_cumulative_revertsEvenIfSwapRatePositive() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        baseSwapRateOracle.setValue(SMALL_NEG_RATE);

        token.mint(buyer1, NOTIONAL);
        vm.prank(buyer1);
        token.approve(address(swapCore), NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E512.selector);
        swapCore.buySwap(fixedMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
    }

    /// @notice Positive baseRate on a Cumulative market is unaffected by the gate.
    function test_buyFixed_positiveBaseRate_cumulative_succeeds() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        // baseSwapRateOracle keeps the default positive rate from BaseTest.
        bytes32 swapId = _attemptBuy(buyer1, fixedMarketId, NOTIONAL);
        (, uint256 notionalAmount, , bool settled) = _getSwapState(swapId);
        assertEq(notionalAmount, NOTIONAL, "swap should be opened");
        assertEq(settled, false, "freshly opened swap is unsettled");
    }

    /// @notice Spot/SpotCompound reference (funding-style) + negative baseRate is LEGITIMATE
    ///         and must NOT be blocked — the floating leg can also go negative, so the position
    ///         is genuinely two-sided. Proves the gate does not regress negative-rate markets.
    function test_buyFixed_negativeBaseRate_spotCompound_succeeds() public {
        // Dedicated oracles: a fresh reference (so it initialises as SpotCompound) and a fresh
        // base-rate oracle we can drive negative without touching the default market.
        MockOracle refS = new MockOracle();
        refS.setValue(DEFAULT_REF_RATE); // +5%
        MockOracle baseS = new MockOracle();
        baseS.setValue(DEFAULT_BASE_RATE); // +5% at creation so the oracle probe passes

        (bytes32 spotFixedMarketId, ) = swapCore.createMarket(
            address(refS),
            address(baseS), // fixedBaseSwapRateOracle
            address(baseS), // floatingBaseSwapRateOracle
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
            Types.RateConvention.SpotCompoundRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Third-party LP supplies real liquidity.
        _supplyCollateral(lp1, spotFixedMarketId, LP_AMOUNT);

        // Forward rate turns negative — sound here because the floating leg can also go negative.
        baseS.setValue(NEG_RATE);

        bytes32 swapId = _attemptBuy(buyer1, spotFixedMarketId, NOTIONAL);
        (, uint256 notionalAmount, , bool settled) = _getSwapState(swapId);
        assertEq(notionalAmount, NOTIONAL, "negative-fixed swap should open on SpotCompound market");
        assertEq(settled, false, "freshly opened swap is unsettled");
    }

    // ============ BUY_FLOATING direction (L-08) ============

    /// @notice Cumulative market + negative baseRate must ALSO be rejected on the BUY_FLOATING
    ///         direction. Pre-fix, the gate lived inside the BUY_FIXED branch, so a direct
    ///         BUY_FLOATING could open at a negative rate, reserve LP backing, and immediately
    ///         become unpriceable (every projected view / early exit reverts E512) until
    ///         liquidation or maturity released it.
    function test_buyFloating_negativeBaseRate_cumulative_reverts() public {
        _supplyCollateral(lp1, floatingMarketId, LP_AMOUNT);

        floatingBaseSwapRateOracle.setValue(NEG_RATE);

        token.mint(buyer1, NOTIONAL);
        vm.prank(buyer1);
        token.approve(address(swapCore), NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E512.selector);
        swapCore.buySwap(floatingMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
    }

    /// @notice Same stricter-than-necessary contract as the BUY_FIXED twin: even a tiny
    ///         negative baseRate is rejected on a Cumulative market, regardless of fees.
    function test_buyFloating_smallNegativeBaseRate_cumulative_reverts() public {
        _supplyCollateral(lp1, floatingMarketId, LP_AMOUNT);
        floatingBaseSwapRateOracle.setValue(SMALL_NEG_RATE);

        token.mint(buyer1, NOTIONAL);
        vm.prank(buyer1);
        token.approve(address(swapCore), NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E512.selector);
        swapCore.buySwap(floatingMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
    }

    /// @notice Positive baseRate on the Cumulative BUY_FLOATING market is unaffected.
    function test_buyFloating_positiveBaseRate_cumulative_succeeds() public {
        _supplyCollateral(lp1, floatingMarketId, LP_AMOUNT);
        bytes32 swapId = _attemptBuy(buyer1, floatingMarketId, NOTIONAL);
        (, uint256 notionalAmount, , bool settled) = _getSwapState(swapId);
        assertEq(notionalAmount, NOTIONAL, "swap should be opened");
        assertEq(settled, false, "freshly opened swap is unsettled");
    }

    /// @notice SpotCompound BUY_FLOATING with a negative baseRate stays legitimate — proves
    ///         hoisting the gate above the rate-type branch did not widen it beyond Cumulative.
    function test_buyFloating_negativeBaseRate_spotCompound_succeeds() public {
        MockOracle refS = new MockOracle();
        refS.setValue(DEFAULT_REF_RATE);
        MockOracle baseS = new MockOracle();
        baseS.setValue(DEFAULT_BASE_RATE);

        (, bytes32 spotFloatingMarketId) = swapCore.createMarket(
            address(refS),
            address(baseS), // fixedBaseSwapRateOracle
            address(baseS), // floatingBaseSwapRateOracle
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
            Types.RateConvention.SpotCompoundRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        _supplyCollateral(lp1, spotFloatingMarketId, LP_AMOUNT);
        baseS.setValue(NEG_RATE);

        bytes32 swapId = _attemptBuy(buyer1, spotFloatingMarketId, NOTIONAL);
        (, uint256 notionalAmount, , bool settled) = _getSwapState(swapId);
        assertEq(notionalAmount, NOTIONAL, "negative-rate BUY_FLOATING should open on SpotCompound market");
        assertEq(settled, false, "freshly opened swap is unsettled");
    }
}
