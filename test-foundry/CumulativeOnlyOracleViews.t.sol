// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "./mocks/MockCumulativeOnlyOracle.sol";
import "../contracts/lib/Views.sol";

/// @title CumulativeOnlyOracleViewsTest
/// @notice Regression test for M-01 (Views.sol path): calculateSwapRate() must not revert
///         for cumulative-only reference oracles that do not implement getRate().
contract CumulativeOnlyOracleViewsTest is BaseTest {
    MockCumulativeOnlyOracle public cumulativeOracle;
    Views public views;
    bytes32 public cumFixedMarketId;
    bytes32 public cumFloatingMarketId;

    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 10_000e6;

    function setUp() public override {
        lp1 = makeAddr("lp1");
        buyer1 = makeAddr("buyer1");

        admin = new Admin(address(0), 0, address(0), 0);
        swapCore = deployCore(address(admin));
        token = new TestERC20("Test USDC", "tUSDC", 6);

        // Deploy cumulative-only oracle (no getRate — mirrors real adapters)
        cumulativeOracle = new MockCumulativeOnlyOracle();

        // Deploy standard oracles for baseSwapRate and riskPremium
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

        // Deploy Views contract pointing at SwapCore
        views = new Views(address(swapCore));
    }

    /// @notice calculateSwapRate must not revert for BUY_FIXED cumulative markets
    function test_calculateSwapRate_fixedMarket_cumulativeOracle() public view {
        int256 rate = views.calculateSwapRate(cumFixedMarketId, NOTIONAL);
        assertTrue(rate != 0, "BUY_FIXED swap rate should be non-zero");
    }

    /// @notice calculateSwapRate must not revert for BUY_FLOATING cumulative markets
    ///         (previously reverted because Utils.getOracleRate called getRate() on cumulative oracle).
    ///         Returns 0 matching buySwap() — floating leg settles via index ratios, not spot rate.
    function test_calculateSwapRate_floatingMarket_cumulativeOracle() public view {
        int256 rate = views.calculateSwapRate(cumFloatingMarketId, NOTIONAL);
        assertEq(rate, 0, "BUY_FLOATING cumulative swap rate should be zero (matches buySwap)");
    }

    /// @notice getOracleIndexData returns Cumulative convention for the cumulative oracle
    function test_getOracleIndexData_conventionIsCumulative() public view {
        (, , Types.RateConvention convention, ) = swapCore.getOracleIndexData(address(cumulativeOracle));
        assertEq(uint8(convention), uint8(Types.RateConvention.Cumulative));
    }
}

/// @title SpotRateOracleViewsTest
/// @notice Confirms calculateSwapRate() still calls getOracleRate() for BUY_FLOATING
///         markets that use a SpotRate reference oracle (the non-cumulative path).
contract SpotRateOracleViewsTest is BaseTest {
    Views public views;
    bytes32 public spotFixedMarketId;
    bytes32 public spotFloatingMarketId;

    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 10_000e6;

    function setUp() public override {
        lp1 = makeAddr("lp1");
        buyer1 = makeAddr("buyer1");

        admin = new Admin(address(0), 0, address(0), 0);
        swapCore = deployCore(address(admin));
        token = new TestERC20("Test USDC", "tUSDC", 6);

        // All spot-rate oracles
        referenceRateOracle = new MockOracle();
        baseSwapRateOracle = new MockOracle();
        riskPremiumOracle = new MockOracle();
        referenceRateOracle.setValue(DEFAULT_REF_RATE);
        baseSwapRateOracle.setValue(DEFAULT_BASE_RATE);
        riskPremiumOracle.setValue(DEFAULT_RISK_PREMIUM);

        // Create market pair with SpotRate convention
        (spotFixedMarketId, spotFloatingMarketId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(baseSwapRateOracle), // floatingBaseSwapRateOracle (SpotRate: gate not applicable)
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
            Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        _supplyCollateral(lp1, spotFixedMarketId, LP_AMOUNT);
        _supplyCollateral(lp1, spotFloatingMarketId, LP_AMOUNT);

        views = new Views(address(swapCore));
    }

    /// @notice BUY_FLOATING SpotRate market: calculateSwapRate uses getOracleRate() path
    function test_calculateSwapRate_floatingMarket_spotRateOracle() public view {
        int256 rate = views.calculateSwapRate(spotFloatingMarketId, NOTIONAL);
        assertTrue(rate != 0, "BUY_FLOATING spot-rate swap rate should be non-zero");
    }

    /// @notice BUY_FIXED SpotRate market still works as before
    function test_calculateSwapRate_fixedMarket_spotRateOracle() public view {
        int256 rate = views.calculateSwapRate(spotFixedMarketId, NOTIONAL);
        assertTrue(rate != 0, "BUY_FIXED spot-rate swap rate should be non-zero");
    }

    /// @notice getOracleIndexData returns SpotRate convention for the spot oracle
    function test_getOracleIndexData_conventionIsSpotRate() public view {
        (, , Types.RateConvention convention, ) = swapCore.getOracleIndexData(address(referenceRateOracle));
        assertEq(uint8(convention), uint8(Types.RateConvention.SpotRate));
    }
}
