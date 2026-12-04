// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";

/// @title OpenBandBurnPriceTest
/// @notice A dispersed pair in the open low band (0.1% and 1.5%, 2x, one-year term, 10B notional
///         against a 100M pool): composeBounds alone pinned the burn price at the free-collateral
///         floor (~57% of the Conservative mark a vault adapter reports), so a vault holder could
///         redeem from idle cash at a mark the pool could not realize. With the clamp envelope the
///         burn price holds near the mark while no member cap binds. A same-rate pair is the control.
contract OpenBandBurnPriceTest is BaseTest {
    MockOracle internal ref;
    MockOracle internal fixedBase;
    MockOracle internal floatingBase;
    bytes32 internal marketId;

    uint32 internal constant TERM = 365 days;
    uint32 internal constant INTERVAL = uint32((uint256(TERM) + 5) / 6);
    uint256 internal constant POOL = 100_000_000e6;
    uint256 internal constant NOTIONAL = 5_000_000_000e6;

    function setUp() public override {
        super.setUp();
        ref = new MockOracle();
        fixedBase = new MockOracle();
        floatingBase = new MockOracle();
        ref.setValue(0.001e18);
        fixedBase.setValue(0.001e18);
        fixedBase.setCompoundedQuote(true);
        floatingBase.setValue(0.001e18);
        (marketId,) = swapCore.createMarket(
            address(ref), address(fixedBase), address(floatingBase), address(token), uint64(2e18), TERM, 0,
            uint64(0.7e18), 0, true, 0, uint64(0.05e18), 12, INTERVAL, address(0), address(0), false, 1,
            Types.RateConvention.Cumulative, 0, false, address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, marketId, POOL);
    }

    function _buyAt(address buyer, int256 rate) internal {
        fixedBase.setValue(rate);
        _mintAndApprove(buyer, NOTIONAL);
        vm.prank(buyer);
        swapCore.buySwap(marketId, NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
    }

    function _burnOverMarkBps(int256 secondRate, uint256 afterDays) internal returns (uint256) {
        _buyAt(buyer1, 0.001e18);
        _buyAt(buyer2, secondRate);
        fixedBase.setValue(0.001e18);
        vm.warp(block.timestamp + afterDays * 1 days);
        swapCore.updateMarketRateIndex(marketId);
        assertFalse(swapCore.anyBucketCapBinds(marketId), "no buyer cap binds");
        uint256 mark = swapCore.getVirtualSharePrice(marketId, Types.PriceMode.Conservative);
        return swapCore.getPoolBurnPrice(marketId) * 10_000 / mark;
    }

    function test_dispersedOpenLowBandPair_burnHoldsNearTheMark() public {
        uint256 bps = _burnOverMarkBps(0.015e18, 1);
        emit log_named_uint("day 1 burn/mark bps", bps);
        assertGe(bps, 9_950, "burn within 0.5% of the mark on day 1");
    }

    function test_dispersedOpenLowBandPair_dayThirty() public {
        uint256 bps = _burnOverMarkBps(0.015e18, 30);
        emit log_named_uint("day 30 burn/mark bps", bps);
        // The remaining gap is the 1.5% member's accrued payments: the fair bracket cannot tell how
        // the notional splits between the two rates, so it values the pair at the low corner.
        assertGe(bps, 9_400, "burn within 6% of the mark on day 30");
    }

    function test_control_sameRatePair() public {
        uint256 bps = _burnOverMarkBps(0.001e18, 30);
        assertGe(bps, 9_990, "a same-rate pair prices at the mark");
    }
}
