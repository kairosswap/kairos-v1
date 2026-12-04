// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "./mocks/MockCumulativeOnlyOracle.sol";

/// @title CumulativeOnlyOracleTest
/// @notice Regression test: real cumulative adapters (Aave, Compound, Morpho) only implement
///         getCumulativeIndex(), not getRate(). Before the fix, buySwap() unconditionally
///         called Utils.getOracleRate() which requires getRate(), reverting all cumulative markets.
///         This test uses MockCumulativeOnlyOracle (no getRate) to verify the fix.
contract CumulativeOnlyOracleTest is BaseTest {
    MockCumulativeOnlyOracle public cumulativeOracle;
    bytes32 public cumFixedMarketId;
    bytes32 public cumFloatingMarketId;

    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 10_000e6;

    function setUp() public override {
        // Deploy base infrastructure (admin, swapCore, token, actors) but skip default market
        lp1 = makeAddr("lp1");
        buyer1 = makeAddr("buyer1");

        admin = new Admin(address(0), 0, address(0), 0);
        swapCore = deployCore(address(admin));
        token = new TestERC20("Test USDC", "tUSDC", 6);

        // Deploy cumulative-only oracle (no getRate — mirrors real adapters)
        cumulativeOracle = new MockCumulativeOnlyOracle();

        // Deploy standard oracles for baseSwapRate and riskPremium (these are spot-rate oracles)
        baseSwapRateOracle = new MockOracle();
        floatingBaseSwapRateOracle = new MockOracle();
        riskPremiumOracle = new MockOracle();
        baseSwapRateOracle.setValue(DEFAULT_BASE_RATE);
        baseSwapRateOracle.setCompoundedQuote(true); // fixed slot: compounded-equivalent (E613)
        floatingBaseSwapRateOracle.setValue(DEFAULT_BASE_RATE);
        riskPremiumOracle.setValue(DEFAULT_RISK_PREMIUM);

        // Create market pair using the cumulative-only oracle as reference rate
        (cumFixedMarketId, cumFloatingMarketId) = swapCore.createMarket(
            address(cumulativeOracle),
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
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Supply LP collateral to both markets
        _supplyCollateral(lp1, cumFixedMarketId, LP_AMOUNT);
        _supplyCollateral(lp1, cumFloatingMarketId, LP_AMOUNT);
    }

    /// @notice BUY_FIXED cumulative market: buySwap should succeed without calling getRate()
    function test_buySwap_fixedMarket_cumulativeOnlyOracle() public {
        bytes32 swapId = _buySwap(buyer1, cumFixedMarketId, NOTIONAL);

        (uint256 collBal, uint256 notional, , bool settled) = _getSwapState(swapId);
        assertEq(notional, NOTIONAL, "notional should match");
        assertGt(collBal, 0, "collateral should be non-zero");
        assertFalse(settled, "swap should not be settled yet");

        // BUY_FIXED: swapRate should be computed from baseRate + fees
        (, , , , , , , int256 swapRate, , , , , ,) = swapCore.swapPositions(swapId);
        assertTrue(swapRate != 0, "BUY_FIXED swapRate should be non-zero");
    }

    /// @notice BUY_FLOATING cumulative market: buySwap should succeed without calling getRate()
    function test_buySwap_floatingMarket_cumulativeOnlyOracle() public {
        bytes32 swapId = _buySwap(buyer1, cumFloatingMarketId, NOTIONAL);

        (uint256 collBal, uint256 notional, , bool settled) = _getSwapState(swapId);
        assertEq(notional, NOTIONAL, "notional should match");
        assertGt(collBal, 0, "collateral should be non-zero");
        assertFalse(settled, "swap should not be settled yet");

        // BUY_FLOATING: swapRate is unused on-chain, defaults to 0
        (, , , , , , , int256 swapRate, , , , , ,) = swapCore.swapPositions(swapId);
        assertEq(swapRate, 0, "BUY_FLOATING swapRate should be zero");
    }

    /// @notice Full lifecycle: buy → expire → settle on cumulative-only BUY_FIXED market
    function test_settlement_fixedMarket_cumulativeOnlyOracle() public {
        bytes32 swapId = _buySwap(buyer1, cumFixedMarketId, NOTIONAL);

        _advanceTime(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "BUY_FIXED swap should settle");
    }

    /// @notice Full lifecycle: buy → expire → settle on cumulative-only BUY_FLOATING market
    function test_settlement_floatingMarket_cumulativeOnlyOracle() public {
        bytes32 swapId = _buySwap(buyer1, cumFloatingMarketId, NOTIONAL);

        _advanceTime(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "BUY_FLOATING swap should settle");
    }
}
