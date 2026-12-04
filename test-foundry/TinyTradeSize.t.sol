// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";

/// @title TinyTradeSizeTest
/// @notice Verify that trades with very small notional amounts are handled gracefully. Collateral is
///         rounded UP (single full-precision ceiling), so a sub-unit requirement no longer floors to
///         zero — it ceils to one atomic unit and the position is over-collateralized rather than
///         silently uncollateralized. With minCollateral=1 these tiny trades are therefore accepted;
///         dust rejection is the job of a minCollateral set above one atomic unit (see MinCollateral.t.sol),
///         which is the finding's recommended safety floor.
contract TinyTradeSizeTest is BaseTest {
    // 18-decimal token and its market pair
    TestERC20 public token18;
    bytes32 public fixedMarketId18;
    bytes32 public floatingMarketId18;

    function setUp() public override {
        super.setUp(); // deploys 6-decimal token market

        // Deploy an 18-decimal token and create a second market pair
        token18 = new TestERC20("Test DAI", "tDAI", 18);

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

        // Seed both markets with ample liquidity
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _supplyCollateral18(lp1, fixedMarketId18, 1_000_000e18);
    }

    // ── Helpers for the 18-decimal market ────────────────────────────────

    function _mintAndApprove18(address user, uint256 amount) internal {
        token18.mint(user, amount);
        vm.prank(user);
        token18.approve(address(swapCore), amount);
    }

    function _supplyCollateral18(address lp, bytes32 marketId, uint256 amount) internal {
        _mintAndApprove18(lp, amount);
        vm.prank(lp);
        swapCore.supplyCollateral(marketId, amount, lp, 0);
    }

    function _buySwap18(address buyer, bytes32 marketId, uint256 notional) internal returns (bytes32) {
        _mintAndApprove18(buyer, notional);
        vm.prank(buyer);
        return swapCore.buySwap(marketId, notional, buyer, type(int256).max, 0, type(uint256).max);
    }

    // ── Tiny-notional acceptance tests (6-decimal) ─────────────────────

    /// @notice Notional = 1 on 6-dec token ceils to 1 unit of collateral on both legs and is accepted.
    function test_buySwap_notional1_6dec_ceilsAndSucceeds() public {
        _mintAndApprove(buyer1, 1);
        vm.prank(buyer1);
        bytes32 swapId = swapCore.buySwap(fixedMarketId, 1, buyer1, type(int256).max, 0, type(uint256).max);
        (uint256 collBal, , uint256 lpBacking, ) = _getSwapState(swapId);
        assertEq(collBal, 1, "buyer collateral ceils to 1 (6 dec, notional=1)");
        assertEq(lpBacking, 1, "LP backing ceils to 1 (6 dec, notional=1)");
    }

    /// @notice Notional = 10 on 6-dec token still ceils to 1 unit of collateral and is accepted.
    function test_buySwap_notional10_6dec_ceilsAndSucceeds() public {
        _mintAndApprove(buyer1, 10);
        vm.prank(buyer1);
        bytes32 swapId = swapCore.buySwap(fixedMarketId, 10, buyer1, type(int256).max, 0, type(uint256).max);
        (uint256 collBal, , , ) = _getSwapState(swapId);
        assertEq(collBal, 1, "buyer collateral ceils to 1 (6 dec, notional=10)");
    }

    // ── Tiny-notional acceptance tests (18-decimal) ────────────────────

    /// @notice Notional = 1 on 18-dec token ceils to 1 unit of collateral and is accepted.
    function test_buySwap_notional1_18dec_ceilsAndSucceeds() public {
        _mintAndApprove18(buyer1, 1);
        vm.prank(buyer1);
        bytes32 swapId = swapCore.buySwap(fixedMarketId18, 1, buyer1, type(int256).max, 0, type(uint256).max);
        (uint256 collBal, , uint256 lpBacking, ) = _getSwapState(swapId);
        assertEq(collBal, 1, "buyer collateral ceils to 1 (18 dec, notional=1)");
        assertEq(lpBacking, 1, "LP backing ceils to 1 (18 dec, notional=1)");
    }

    /// @notice Notional = 1000 on 18-dec token (still sub-penny) ceils to 1 unit of collateral and is accepted.
    function test_buySwap_notional1000_18dec_ceilsAndSucceeds() public {
        _mintAndApprove18(buyer1, 1000);
        vm.prank(buyer1);
        bytes32 swapId = swapCore.buySwap(fixedMarketId18, 1000, buyer1, type(int256).max, 0, type(uint256).max);
        (uint256 collBal, , , ) = _getSwapState(swapId);
        assertEq(collBal, 1, "buyer collateral ceils to 1 (18 dec, notional=1000)");
    }

    // ── Rounding formula tests (no buySwap call) ───────────────────────

    /// @notice Buyer collateral ceils to 1 (not 0) for notional = 1 on 6-dec token; no overflow.
    function test_buyerCollateral_ceilsToOne_6dec() public pure {
        uint256 buyerCollateral = SwapFormulas.calculateBuyerCollateral(
            1, // notional
            DEFAULT_BASE_RATE,
            0, // util fee (no utilization on first trade)
            uint256(DEFAULT_RISK_PREMIUM),
            DEFAULT_SWAP_TERM,
            DEFAULT_LIQ_THRESHOLD
        );
        assertEq(buyerCollateral, 1, "Buyer collateral should ceil to 1 for notional=1");
    }

    /// @notice LP collateral ceils to 1 (not 0) for notional = 1 on 6-dec token; no overflow.
    function test_lpCollateral_ceilsToOne_6dec() public pure {
        uint256 lpCollateral = SwapFormulas.calculateLPCollateral(
            1, // notional
            DEFAULT_BASE_RATE,
            DEFAULT_SWAP_TERM,
            DEFAULT_LIQ_THRESHOLD
        );
        assertEq(lpCollateral, 1, "LP collateral should ceil to 1 for notional=1");
    }
}
