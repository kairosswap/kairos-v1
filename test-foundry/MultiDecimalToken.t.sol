// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";

/// @title MultiDecimalTokenTest
/// @notice Comprehensive tests for protocol behaviour with 18-decimal (kETH) and
///         8-decimal (kBTC) tokens alongside the default 6-decimal (kUSD) market.
///         Validates that swap payments, LP share accounting, liquidation, early
///         exit, and settlement work correctly regardless of token decimals.
contract MultiDecimalTokenTest is BaseTest {
    // ── Additional tokens ──────────────────────────────────────────────
    TestERC20 public token18; // kETH (18 decimals)
    TestERC20 public token8; // kBTC (8 decimals)

    // ── Market IDs (fixed + floating for each token) ───────────────────
    bytes32 public fixedMarketId18;
    bytes32 public floatingMarketId18;
    bytes32 public fixedMarketId8;
    bytes32 public floatingMarketId8;

    // ── Setup ──────────────────────────────────────────────────────────

    function setUp() public override {
        super.setUp(); // 6-decimal token + default markets

        // Deploy 18-decimal token and create markets
        token18 = new TestERC20("Test kETH", "kETH", 18);
        (fixedMarketId18, floatingMarketId18) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(token18),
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
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Deploy 8-decimal token and create markets
        token8 = new TestERC20("Test kBTC", "kBTC", 8);
        (fixedMarketId8, floatingMarketId8) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(token8),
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
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    // ── Token-aware helpers ────────────────────────────────────────────

    function _mintAndApproveToken(TestERC20 tkn, address user, uint256 amount) internal {
        tkn.mint(user, amount);
        vm.prank(user);
        tkn.approve(address(swapCore), amount);
    }

    function _supplyCollateralToken(TestERC20 tkn, address lp, bytes32 marketId, uint256 amount) internal {
        _mintAndApproveToken(tkn, lp, amount);
        vm.prank(lp);
        swapCore.supplyCollateral(marketId, amount, lp, 0);
    }

    function _buySwapToken(
        TestERC20 tkn,
        address buyer,
        bytes32 marketId,
        uint256 notional
    ) internal returns (bytes32 swapId) {
        _mintAndApproveToken(tkn, buyer, notional);
        vm.prank(buyer);
        swapId = swapCore.buySwap(marketId, notional, buyer, type(int256).max, 0, type(uint256).max);
    }

    /// @dev Standard LP supply: 500,000 tokens in the right decimals
    function _standardLPSupply(uint8 dec) internal pure returns (uint256) {
        return 500_000 * 10 ** uint256(dec);
    }

    /// @dev Standard notional: 10,000 tokens in the right decimals
    function _standardNotional(uint8 dec) internal pure returns (uint256) {
        return 10_000 * 10 ** uint256(dec);
    }

    // ═══════════════════════════════════════════════════════════════════
    //                   A. MARKET LIFECYCLE TESTS
    // ═══════════════════════════════════════════════════════════════════

    // ── Create Market ──────────────────────────────────────────────────

    function test_createMarket_18dec() public view {
        // Markets were created in setUp; verify they exist
        (uint256 totalShares, , ) = swapCore.getPoolMetrics(fixedMarketId18);
        assertEq(totalShares, 0, "New market should have zero shares");
    }

    function test_createMarket_8dec() public view {
        (uint256 totalShares, , ) = swapCore.getPoolMetrics(fixedMarketId8);
        assertEq(totalShares, 0, "New market should have zero shares");
    }

    // ── Supply Collateral ──────────────────────────────────────────────

    function test_supplyCollateral_18dec() public {
        uint256 amount = 100_000e18;
        _supplyCollateralToken(token18, lp1, fixedMarketId18, amount);

        (uint256 totalShares, uint256 totalColl, ) = swapCore.getPoolMetrics(fixedMarketId18);
        assertEq(totalShares, amount, "First deposit: shares must equal amount (18 dec)");
        assertEq(totalColl, amount, "First deposit: collateral must equal amount (18 dec)");
    }

    function test_supplyCollateral_8dec() public {
        uint256 amount = 100_000e8;
        _supplyCollateralToken(token8, lp1, fixedMarketId8, amount);

        (uint256 totalShares, uint256 totalColl, ) = swapCore.getPoolMetrics(fixedMarketId8);
        assertEq(totalShares, amount, "First deposit: shares must equal amount (8 dec)");
        assertEq(totalColl, amount, "First deposit: collateral must equal amount (8 dec)");
    }

    // ── Buy Swap (Fixed) ──────────────────────────────────────────────

    function test_buySwap_fixed_18dec() public {
        _supplyCollateralToken(token18, lp1, fixedMarketId18, _standardLPSupply(18));

        bytes32 swapId = _buySwapToken(token18, buyer1, fixedMarketId18, _standardNotional(18));
        (uint256 collBal, uint256 notional, uint256 poolBacking, bool settled) = _getSwapState(swapId);

        assertGt(collBal, 0, "Buyer collateral must be positive (18 dec)");
        assertEq(notional, _standardNotional(18), "Notional must match (18 dec)");
        assertGt(poolBacking, 0, "LP pool backing must be positive (18 dec)");
        assertFalse(settled, "Swap must not be settled yet");
    }

    function test_buySwap_fixed_8dec() public {
        _supplyCollateralToken(token8, lp1, fixedMarketId8, _standardLPSupply(8));

        bytes32 swapId = _buySwapToken(token8, buyer1, fixedMarketId8, _standardNotional(8));
        (uint256 collBal, uint256 notional, uint256 poolBacking, bool settled) = _getSwapState(swapId);

        assertGt(collBal, 0, "Buyer collateral must be positive (8 dec)");
        assertEq(notional, _standardNotional(8), "Notional must match (8 dec)");
        assertGt(poolBacking, 0, "LP pool backing must be positive (8 dec)");
        assertFalse(settled, "Swap must not be settled yet");
    }

    // ── Buy Swap (Floating) ───────────────────────────────────────────

    function test_buySwap_floating_18dec() public {
        _supplyCollateralToken(token18, lp1, floatingMarketId18, _standardLPSupply(18));

        bytes32 swapId = _buySwapToken(token18, buyer1, floatingMarketId18, _standardNotional(18));
        (uint256 collBal, , , bool settled) = _getSwapState(swapId);

        assertGt(collBal, 0, "Buyer collateral must be positive (floating 18 dec)");
        assertFalse(settled, "Swap must not be settled yet");
    }

    function test_buySwap_floating_8dec() public {
        _supplyCollateralToken(token8, lp1, floatingMarketId8, _standardLPSupply(8));

        bytes32 swapId = _buySwapToken(token8, buyer1, floatingMarketId8, _standardNotional(8));
        (uint256 collBal, , , bool settled) = _getSwapState(swapId);

        assertGt(collBal, 0, "Buyer collateral must be positive (floating 8 dec)");
        assertFalse(settled, "Swap must not be settled yet");
    }

    // ── Make Payment (Settlement) ─────────────────────────────────────

    function test_makePayment_18dec() public {
        _supplyCollateralToken(token18, lp1, fixedMarketId18, _standardLPSupply(18));
        bytes32 swapId = _buySwapToken(token18, buyer1, fixedMarketId18, _standardNotional(18));

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "Swap must be settled after makePayment (18 dec)");

        (, , uint256 lockedColl) = swapCore.getPoolMetrics(fixedMarketId18);
        assertEq(lockedColl, 0, "Locked collateral must be zero after settlement (18 dec)");
    }

    function test_makePayment_8dec() public {
        _supplyCollateralToken(token8, lp1, fixedMarketId8, _standardLPSupply(8));
        bytes32 swapId = _buySwapToken(token8, buyer1, fixedMarketId8, _standardNotional(8));

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "Swap must be settled after makePayment (8 dec)");

        (, , uint256 lockedColl) = swapCore.getPoolMetrics(fixedMarketId8);
        assertEq(lockedColl, 0, "Locked collateral must be zero after settlement (8 dec)");
    }

    // ── Liquidate Swap ────────────────────────────────────────────────

    function test_liquidateSwap_18dec() public {
        _supplyCollateralToken(token18, lp1, floatingMarketId18, _standardLPSupply(18));
        bytes32 swapId = _buySwapToken(token18, buyer1, floatingMarketId18, _standardNotional(18));

        // Spike reference rate to make buyer's floating obligation huge
        _advanceTimeAndIndex((DEFAULT_SWAP_TERM * 3) / 4);
        _setOracleRate(referenceRateOracle, DEFAULT_REF_RATE * 30);
        swapCore.updateMarketRateIndex(floatingMarketId18);

        uint256 liquidatorBalBefore = token18.balanceOf(liquidator);
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "Swap must be settled after liquidation (18 dec)");

        uint256 liquidatorReward = token18.balanceOf(liquidator) - liquidatorBalBefore;
        assertGt(liquidatorReward, 0, "Liquidator must receive reward (18 dec)");
    }

    function test_liquidateSwap_8dec() public {
        _supplyCollateralToken(token8, lp1, floatingMarketId8, _standardLPSupply(8));
        bytes32 swapId = _buySwapToken(token8, buyer1, floatingMarketId8, _standardNotional(8));

        _advanceTimeAndIndex((DEFAULT_SWAP_TERM * 3) / 4);
        _setOracleRate(referenceRateOracle, DEFAULT_REF_RATE * 30);
        swapCore.updateMarketRateIndex(floatingMarketId8);

        uint256 liquidatorBalBefore = token8.balanceOf(liquidator);
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "Swap must be settled after liquidation (8 dec)");

        uint256 liquidatorReward = token8.balanceOf(liquidator) - liquidatorBalBefore;
        assertGt(liquidatorReward, 0, "Liquidator must receive reward (8 dec)");
    }

    // ── Exit Swap Early ───────────────────────────────────────────────

    function test_exitSwapEarly_18dec() public {
        _supplyCollateralToken(token18, lp1, fixedMarketId18, _standardLPSupply(18));
        bytes32 swapId = _buySwapToken(token18, buyer1, fixedMarketId18, _standardNotional(18));

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest(swapId, 0);

        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "Swap must be settled after early exit (18 dec)");
    }

    function test_exitSwapEarly_8dec() public {
        _supplyCollateralToken(token8, lp1, fixedMarketId8, _standardLPSupply(8));
        bytes32 swapId = _buySwapToken(token8, buyer1, fixedMarketId8, _standardNotional(8));

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest(swapId, 0);

        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "Swap must be settled after early exit (8 dec)");
    }

    // ═══════════════════════════════════════════════════════════════════
    //                   B. PAYMENT ACCURACY TESTS
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Verify payment accuracy for 18-decimal token
    function test_paymentAccuracy_18dec() public {
        _runPaymentAccuracyTest(token18, fixedMarketId18, 18);
    }

    /// @notice Verify payment accuracy for 8-decimal token
    function test_paymentAccuracy_8dec() public {
        _runPaymentAccuracyTest(token8, fixedMarketId8, 8);
    }

    /// @notice Verify payment accuracy for 6-decimal token (baseline)
    function test_paymentAccuracy_6dec() public {
        _runPaymentAccuracyTest(token, fixedMarketId, 6);
    }

    function _runPaymentAccuracyTest(TestERC20 tkn, bytes32 fmId, uint8 dec) internal {
        uint256 lpSupply = _standardLPSupply(dec);
        uint256 notional = _standardNotional(dec);

        _supplyCollateralToken(tkn, lp1, fmId, lpSupply);
        // Age the seeded liquidity a full util-fee EMA window (1h) so the buy prices
        // against seasoned liquidity — near-zero util fee at this utilization.
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
        bytes32 swapId = _buySwapToken(tkn, buyer1, fmId, notional);

        (uint256 collateralAfterOpen, , , ) = _getSwapState(swapId);

        // Advance to full expiry and settle
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256 buyerBalBefore = tkn.balanceOf(buyer1);
        _settleSwap(swapId);
        uint256 buyerBalAfter = tkn.balanceOf(buyer1);
        uint256 buyerPayout = buyerBalAfter - buyerBalBefore;

        // With DEFAULT_BASE_RATE = 5% and DEFAULT_REF_RATE = 5%, net should be close to zero
        // Buyer pays fixed rate (base + util fee + risk premium), LP pays floating (ref rate).
        // Since base ≈ ref, the net is driven by utilization fee + risk premium.
        // Buyer should get back most of their collateral.
        // Tolerance: 5% of collateral to account for util fee + risk premium
        uint256 tolerance = collateralAfterOpen / 20;
        assertApproxEqAbs(
            buyerPayout,
            collateralAfterOpen,
            tolerance,
            "Buyer payout should approximately return collateral when rates are similar"
        );
    }

    /// @notice Cross-decimal consistency: same "notional value" across 6/8/18-dec
    ///         tokens should produce proportionally equivalent collateral requirements
    function test_paymentAccuracy_crossDecimalCollateral() public pure {
        // 10,000 tokens in each decimal representation
        uint256 notional6 = 10_000 * 1e6;
        uint256 notional8 = 10_000 * 1e8;
        uint256 notional18 = 10_000 * 1e18;

        uint256 coll6 = SwapFormulas.calculateBuyerCollateral(
            notional6, DEFAULT_BASE_RATE, 0, uint256(DEFAULT_RISK_PREMIUM), DEFAULT_SWAP_TERM, DEFAULT_LIQ_THRESHOLD
        );
        uint256 coll8 = SwapFormulas.calculateBuyerCollateral(
            notional8, DEFAULT_BASE_RATE, 0, uint256(DEFAULT_RISK_PREMIUM), DEFAULT_SWAP_TERM, DEFAULT_LIQ_THRESHOLD
        );
        uint256 coll18 = SwapFormulas.calculateBuyerCollateral(
            notional18, DEFAULT_BASE_RATE, 0, uint256(DEFAULT_RISK_PREMIUM), DEFAULT_SWAP_TERM, DEFAULT_LIQ_THRESHOLD
        );

        // Normalize all to 18 decimals for comparison
        uint256 coll6Wad = coll6 * 1e12;
        uint256 coll8Wad = coll8 * 1e10;

        // Should be within rounding tolerance (scaling artifacts)
        assertApproxEqAbs(coll6Wad, coll18, 1e12, "6-dec and 18-dec collateral must be proportionally equal");
        assertApproxEqAbs(coll8Wad, coll18, 1e10, "8-dec and 18-dec collateral must be proportionally equal");
    }

    /// @notice Cross-decimal payment consistency
    function test_paymentAccuracy_crossDecimalPayment() public pure {
        uint256 notional6 = 10_000 * 1e6;
        uint256 notional8 = 10_000 * 1e8;
        uint256 notional18 = 10_000 * 1e18;
        int256 rate = 0.05e18; // 5% in WAD
        uint256 timeElapsed = 86400; // 1 day

        int256 payment6 = SwapFormulas.calculateSwapPayment(notional6, rate, timeElapsed, 0, 0);
        int256 payment8 = SwapFormulas.calculateSwapPayment(notional8, rate, timeElapsed, 0, 0);
        int256 payment18 = SwapFormulas.calculateSwapPayment(notional18, rate, timeElapsed, 0, 0);

        // Normalize to 18 decimals
        int256 payment6Wad = payment6 * 1e12;
        int256 payment8Wad = payment8 * 1e10;

        assertApproxEqAbs(
            uint256(payment6Wad), uint256(payment18), 1e12, "6-dec and 18-dec payments must be proportionally equal"
        );
        assertApproxEqAbs(
            uint256(payment8Wad), uint256(payment18), 1e10, "8-dec and 18-dec payments must be proportionally equal"
        );
    }

    // ═══════════════════════════════════════════════════════════════════
    //                   C. LP SHARE ACCOUNTING TESTS
    // ═══════════════════════════════════════════════════════════════════

    function test_lpShares_firstDeposit_18dec() public {
        uint256 deposit = 100_000e18;
        _supplyCollateralToken(token18, lp1, fixedMarketId18, deposit);

        (uint256 totalShares, uint256 totalColl, ) = swapCore.getPoolMetrics(fixedMarketId18);
        assertEq(totalShares, deposit, "First deposit: shares == amount (18 dec)");
        assertEq(totalColl, deposit, "First deposit: collateral == amount (18 dec)");

        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId18);
        assertEq(sharePrice, WAD, "Share price must be WAD before any swaps (18 dec)");
    }

    function test_lpShares_firstDeposit_8dec() public {
        uint256 deposit = 100_000e8;
        _supplyCollateralToken(token8, lp1, fixedMarketId8, deposit);

        (uint256 totalShares, uint256 totalColl, ) = swapCore.getPoolMetrics(fixedMarketId8);
        assertEq(totalShares, deposit, "First deposit: shares == amount (8 dec)");
        assertEq(totalColl, deposit, "First deposit: collateral == amount (8 dec)");

        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId8);
        assertEq(sharePrice, WAD, "Share price must be WAD before any swaps (8 dec)");
    }

    function test_lpShares_subsequentDeposit_18dec() public {
        uint256 deposit1 = 100_000e18;
        uint256 deposit2 = 50_000e18;

        _supplyCollateralToken(token18, lp1, fixedMarketId18, deposit1);
        _supplyCollateralToken(token18, lp2, fixedMarketId18, deposit2);

        (uint256 totalShares, uint256 totalColl, ) = swapCore.getPoolMetrics(fixedMarketId18);
        assertEq(totalShares, deposit1 + deposit2, "Total shares after two deposits (18 dec)");
        assertEq(totalColl, deposit1 + deposit2, "Total collateral after two deposits (18 dec)");

        uint256 value1 = swapCore.getLpValue(fixedMarketId18, lp1);
        uint256 value2 = swapCore.getLpValue(fixedMarketId18, lp2);
        assertEq(value1, deposit1, "LP1 value must equal deposit (18 dec)");
        assertEq(value2, deposit2, "LP2 value must equal deposit (18 dec)");
    }

    function test_lpShares_subsequentDeposit_8dec() public {
        uint256 deposit1 = 100_000e8;
        uint256 deposit2 = 50_000e8;

        _supplyCollateralToken(token8, lp1, fixedMarketId8, deposit1);
        _supplyCollateralToken(token8, lp2, fixedMarketId8, deposit2);

        (uint256 totalShares, uint256 totalColl, ) = swapCore.getPoolMetrics(fixedMarketId8);
        assertEq(totalShares, deposit1 + deposit2, "Total shares after two deposits (8 dec)");
        assertEq(totalColl, deposit1 + deposit2, "Total collateral after two deposits (8 dec)");

        uint256 value1 = swapCore.getLpValue(fixedMarketId8, lp1);
        uint256 value2 = swapCore.getLpValue(fixedMarketId8, lp2);
        assertEq(value1, deposit1, "LP1 value must equal deposit (8 dec)");
        assertEq(value2, deposit2, "LP2 value must equal deposit (8 dec)");
    }

    function test_lpShares_withdrawRoundTrip_18dec() public {
        uint256 deposit = _standardLPSupply(18);
        _supplyCollateralToken(token18, lp1, fixedMarketId18, deposit);

        // Advance block for same-block withdrawal protection
        vm.roll(block.number + 1);

        vm.prank(lp1);
        uint256 withdrawn = swapCore.withdrawCollateral(fixedMarketId18, type(uint256).max, lp1, lp1, 0, 0);

        assertEq(withdrawn, deposit, "Full withdrawal must return full deposit (18 dec)");

        (uint256 sharesAfter, uint256 collAfter, ) = swapCore.getPoolMetrics(fixedMarketId18);
        assertEq(sharesAfter, 0, "Shares must be zero after full withdrawal (18 dec)");
        assertEq(collAfter, 0, "Collateral must be zero after full withdrawal (18 dec)");
    }

    function test_lpShares_withdrawRoundTrip_8dec() public {
        uint256 deposit = _standardLPSupply(8);
        _supplyCollateralToken(token8, lp1, fixedMarketId8, deposit);

        vm.roll(block.number + 1);

        vm.prank(lp1);
        uint256 withdrawn = swapCore.withdrawCollateral(fixedMarketId8, type(uint256).max, lp1, lp1, 0, 0);

        assertEq(withdrawn, deposit, "Full withdrawal must return full deposit (8 dec)");

        (uint256 sharesAfter, uint256 collAfter, ) = swapCore.getPoolMetrics(fixedMarketId8);
        assertEq(sharesAfter, 0, "Shares must be zero after full withdrawal (8 dec)");
        assertEq(collAfter, 0, "Collateral must be zero after full withdrawal (8 dec)");
    }

    /// @notice Share price increases after LP profits from swap settlement
    function test_lpSharePrice_afterProfit_18dec() public {
        _supplyCollateralToken(token18, lp1, fixedMarketId18, _standardLPSupply(18));
        uint256 sharePriceBefore = swapCore.getPoolSharePrice(fixedMarketId18);

        bytes32 swapId = _buySwapToken(token18, buyer1, fixedMarketId18, _standardNotional(18));

        // Drop reference rate: LP profits on fixed market (buyer pays fixed, LP pays lower floating)
        _setOracleRate(referenceRateOracle, 0.01e18); // 5% -> 1%

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        uint256 sharePriceAfter = swapCore.getPoolSharePrice(fixedMarketId18);
        assertGe(sharePriceAfter, sharePriceBefore, "Share price must increase when LP profits (18 dec)");
    }

    function test_lpSharePrice_afterProfit_8dec() public {
        _supplyCollateralToken(token8, lp1, fixedMarketId8, _standardLPSupply(8));
        uint256 sharePriceBefore = swapCore.getPoolSharePrice(fixedMarketId8);

        bytes32 swapId = _buySwapToken(token8, buyer1, fixedMarketId8, _standardNotional(8));

        _setOracleRate(referenceRateOracle, 0.01e18);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        uint256 sharePriceAfter = swapCore.getPoolSharePrice(fixedMarketId8);
        assertGe(sharePriceAfter, sharePriceBefore, "Share price must increase when LP profits (8 dec)");
    }

    // ═══════════════════════════════════════════════════════════════════
    //                   D. EDGE CASES AND ROUNDING
    // ═══════════════════════════════════════════════════════════════════

    /// @notice A 1-unit notional is accepted and fully collateralized. Collateral rounds UP to 1
    ///         (ceiling) instead of flooring to 0, so the sub-unit requirement is over-collateralized
    ///         and meets the minCollateral=1 floor. Dust rejection now comes solely from a minCollateral
    ///         set above one atomic unit — see MinCollateral.t.sol — which is the finding's safety floor.
    function test_dustAmount_18dec_ceilsToOneAndSucceeds() public {
        _supplyCollateralToken(token18, lp1, fixedMarketId18, _standardLPSupply(18));
        bytes32 swapId = _buySwapToken(token18, buyer1, fixedMarketId18, 1);
        (uint256 collBal, , , ) = _getSwapState(swapId);
        assertEq(collBal, 1, "1-unit notional ceils to 1 unit buyer collateral (18 dec)");
    }

    /// @notice 8-decimal counterpart of test_dustAmount_18dec_ceilsToOneAndSucceeds.
    function test_dustAmount_8dec_ceilsToOneAndSucceeds() public {
        _supplyCollateralToken(token8, lp1, fixedMarketId8, _standardLPSupply(8));
        bytes32 swapId = _buySwapToken(token8, buyer1, fixedMarketId8, 1);
        (uint256 collBal, , , ) = _getSwapState(swapId);
        assertEq(collBal, 1, "1-unit notional ceils to 1 unit buyer collateral (8 dec)");
    }

    /// @notice Large notional (1M tokens) on 18-decimal token — no overflow
    function test_largeNotional_18dec() public {
        uint256 lpSupply = 10_000_000 * 1e18;
        uint256 notional = 1_000_000 * 1e18;

        _supplyCollateralToken(token18, lp1, fixedMarketId18, lpSupply);
        bytes32 swapId = _buySwapToken(token18, buyer1, fixedMarketId18, notional);

        (uint256 collBal, , , ) = _getSwapState(swapId);
        assertGt(collBal, 0, "Collateral must be positive for large notional (18 dec)");

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "Must settle large notional swap (18 dec)");
    }

    /// @notice Large notional (1M tokens) on 8-decimal token — no overflow
    function test_largeNotional_8dec() public {
        uint256 lpSupply = 10_000_000 * 1e8;
        uint256 notional = 1_000_000 * 1e8;

        _supplyCollateralToken(token8, lp1, fixedMarketId8, lpSupply);
        bytes32 swapId = _buySwapToken(token8, buyer1, fixedMarketId8, notional);

        (uint256 collBal, , , ) = _getSwapState(swapId);
        assertGt(collBal, 0, "Collateral must be positive for large notional (8 dec)");

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "Must settle large notional swap (8 dec)");
    }

    /// @notice Share price never drops below MIN_SHARE_PRICE after LP loss (18 dec)
    function test_sharePrice_neverZero_18dec() public {
        _supplyCollateralToken(token18, lp1, fixedMarketId18, _standardLPSupply(18));
        _buySwapToken(token18, buyer1, fixedMarketId18, _standardNotional(18));

        // Spike reference rate so LP side loses heavily on fixed market
        _setOracleRate(referenceRateOracle, 2e18); // 200% rate

        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId18);
        assertGe(sharePrice, 1e12, "Share price must be >= MIN_SHARE_PRICE (18 dec)");
    }

    /// @notice Multiple concurrent swaps — pool accounting stays consistent (18 dec)
    function test_multipleSwaps_poolAccounting_18dec() public {
        _supplyCollateralToken(token18, lp1, fixedMarketId18, _standardLPSupply(18));

        uint256 perSwapNotional = _standardNotional(18) / 5;
        bytes32[] memory swapIds = new bytes32[](3);
        swapIds[0] = _buySwapToken(token18, buyer1, fixedMarketId18, perSwapNotional);
        swapIds[1] = _buySwapToken(token18, buyer2, fixedMarketId18, perSwapNotional);
        swapIds[2] = _buySwapToken(token18, buyer3, fixedMarketId18, perSwapNotional);

        // Mid-swap invariants
        (, uint256 totalColl, uint256 lockedColl) = swapCore.getPoolMetrics(fixedMarketId18);
        assertLe(lockedColl, totalColl, "Locked <= total mid-swap (18 dec)");
        assertGe(
            token18.balanceOf(address(swapCore)), totalColl, "Contract balance >= pool total collateral (18 dec)"
        );

        // Settle first two
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        bytes32[] memory batch = new bytes32[](2);
        batch[0] = swapIds[0];
        batch[1] = swapIds[1];
        swapCore.makePayment(batch);

        (, , uint256 lockedAfterPartial) = swapCore.getPoolMetrics(fixedMarketId18);
        assertGt(lockedAfterPartial, 0, "Locked > 0 with one swap still active (18 dec)");

        // Settle last
        _settleSwap(swapIds[2]);

        (, , uint256 lockedAfterAll) = swapCore.getPoolMetrics(fixedMarketId18);
        assertEq(lockedAfterAll, 0, "All locked collateral released (18 dec)");
    }

    /// @notice Batch settlement of multiple swaps (8 dec)
    function test_batchSettlement_8dec() public {
        _supplyCollateralToken(token8, lp1, fixedMarketId8, _standardLPSupply(8));

        uint256 numSwaps = 5;
        uint256 perSwapNotional = _standardNotional(8) / 5;
        bytes32[] memory swapIds = new bytes32[](numSwaps);

        for (uint256 i = 0; i < numSwaps; i++) {
            address buyer = address(uint160(0xB000 + i));
            swapIds[i] = _buySwapToken(token8, buyer, fixedMarketId8, perSwapNotional);
        }

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.makePayment(swapIds);

        for (uint256 i = 0; i < numSwaps; i++) {
            (, , , bool settled) = _getSwapState(swapIds[i]);
            assertTrue(settled, "Each swap must be settled in batch (8 dec)");
        }

        (, , uint256 lockedColl) = swapCore.getPoolMetrics(fixedMarketId8);
        assertEq(lockedColl, 0, "All locked collateral must be released (8 dec)");
    }

    // ═══════════════════════════════════════════════════════════════════
    //                   E. POST-LIFECYCLE INVARIANTS
    // ═══════════════════════════════════════════════════════════════════

    function test_invariants_postLifecycle_18dec() public {
        _runInvariantCheck(token18, fixedMarketId18, 18);
    }

    function test_invariants_postLifecycle_8dec() public {
        _runInvariantCheck(token8, fixedMarketId8, 8);
    }

    function _runInvariantCheck(TestERC20 tkn, bytes32 fmId, uint8 dec) internal {
        uint256 lpSupply = _standardLPSupply(dec);
        uint256 notional = _standardNotional(dec);

        _supplyCollateralToken(tkn, lp1, fmId, lpSupply);
        bytes32 swapId = _buySwapToken(tkn, buyer1, fmId, notional);

        // Mid-swap invariants
        (, uint256 totalColl, uint256 lockedColl) = swapCore.getPoolMetrics(fmId);
        assertLe(lockedColl, totalColl, "Locked <= total (mid-swap)");
        assertGe(swapCore.getPoolSharePrice(fmId), 1e12, "Share price >= MIN_SHARE_PRICE");
        assertGe(tkn.balanceOf(address(swapCore)), totalColl, "Contract balance >= pool total collateral");

        // Settle
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        // Post-settlement invariants
        (, totalColl, lockedColl) = swapCore.getPoolMetrics(fmId);
        assertEq(lockedColl, 0, "Locked must be zero after settlement");
        assertGe(tkn.balanceOf(address(swapCore)), totalColl, "Solvency: contract balance >= collateral post-settle");
    }

    // ═══════════════════════════════════════════════════════════════════
    //                   F. FUZZ TESTS
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Fuzz test: full lifecycle with parameterized decimals, notional, and rates
    function testFuzz_lifecycleAnyDecimal(
        uint8 decimalSeed,
        uint256 notionalRaw,
        int256 rateRaw
    ) public {
        // Pick one of the three decimal configurations
        uint8 dec;
        TestERC20 tkn;
        bytes32 fmId;

        uint8 pick = decimalSeed % 3;
        if (pick == 0) {
            dec = 6;
            tkn = token;
            fmId = fixedMarketId;
        } else if (pick == 1) {
            dec = 8;
            tkn = token8;
            fmId = fixedMarketId8;
        } else {
            dec = 18;
            tkn = token18;
            fmId = fixedMarketId18;
        }

        // Bound notional: large enough to produce non-zero collateral, small enough to avoid overflow
        uint256 minNotional = 100_000 * 10 ** uint256(dec); // 100k tokens
        uint256 maxNotional = 1_000_000 * 10 ** uint256(dec); // 1M tokens
        uint256 notional = bound(notionalRaw, minNotional, maxNotional);

        // Bound rate to sensible range
        int256 rate = bound(rateRaw, 0.01e18, 0.5e18);
        _setOracleRate(baseSwapRateOracle, rate);
        _setOracleRate(referenceRateOracle, rate);

        // LP deposits 10x the notional
        uint256 lpSupply = notional * 10;
        _supplyCollateralToken(tkn, lp1, fmId, lpSupply);

        // Buy swap
        bytes32 swapId = _buySwapToken(tkn, buyer1, fmId, notional);
        (uint256 collBal, , uint256 poolBacking, ) = _getSwapState(swapId);
        assertGt(collBal, 0, "Buyer collateral must be positive");
        assertGt(poolBacking, 0, "Pool backing must be positive");

        // Mid-swap invariant
        (, uint256 totalColl, uint256 lockedColl) = swapCore.getPoolMetrics(fmId);
        assertLe(lockedColl, totalColl, "Locked <= total");

        // Settle at expiry
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "Swap must be settled");

        // Post-settlement invariant
        (, totalColl, lockedColl) = swapCore.getPoolMetrics(fmId);
        assertEq(lockedColl, 0, "Locked must be zero after settlement");
        assertGe(tkn.balanceOf(address(swapCore)), totalColl, "Solvency after settlement");
    }
}
