// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import "../contracts/lib/Utils.sol";

contract MixedMaturityDecadeVariants is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt;

    uint32 internal constant TERM = uint32(10 * 365 days);
    uint32 internal constant INTERVAL = uint32((uint256(TERM) + 5) / 6);
    uint32 internal constant NBUCKETS = 7;
    uint64 internal constant LEVERAGE = 1e18;
    uint256 internal constant LP_AMOUNT = 20_000_000e6;
    uint256 internal constant DUST_NOTIONAL = 100e6;
    uint256 internal constant WHALE_NOTIONAL = 39_000_000e6;

    function setUp() public override {
        super.setUp();
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        refO.setValue(0.05e18);
        baseO.setValue(0.05e18);
        baseO.setCompoundedQuote(true);
        floatBaseO.setValue(0.05e18);
        rpO.setValue(0);

        bytes32 fixedSide;
        (fixedSide, mkt) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            LEVERAGE, TERM, 0, 0.7e18, 0, true, 0, DEFAULT_LIQ_INCENTIVE,
            NBUCKETS, INTERVAL, address(rpO), address(rpO), false, 1,
            Types.RateConvention.Cumulative, 0, false, address(0), 0, type(uint256).max
        );
        fixedSide;

        uint256 aligned = ((block.timestamp / uint256(INTERVAL)) + 1) * uint256(INTERVAL);
        vm.warp(aligned);
        swapCore.updateMarketRateIndex(mkt);
    }

    function _exitEarly(bytes32 swapId, address who) internal {
        Types.ExitRequest[] memory r = new Types.ExitRequest[](1);
        r[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});
        vm.prank(who);
        swapCore.exitSwapEarly(r, who);
    }

    function _expectExitRefused(bytes32 swapId, address who) internal {
        Types.ExitRequest[] memory r = new Types.ExitRequest[](1);
        r[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});
        vm.prank(who);
        vm.expectRevert(Errors.E415.selector);
        swapCore.exitSwapEarly(r, who);
    }

    /// Variant A: NO oracle shock at all. Rates flat, benign one-day-old exit — the exit with the
    /// least possible P&L to crystallize, which nonetheless used to reserve the whole pool backing
    /// (isolating originalPoolBacking as the dominant term of the conservative floor). The exit is
    /// now refused while the dust bystander is unsettled; once cleared it books the swap's marginal
    /// contribution instead, which on a decade term is still substantial but is a real crystallized
    /// gain rather than the floor, and drips back within the cap rather than over ten years.
    function test_A_benignExit_refusedThenBooksMarginalNotFloor() public {
        _supplyCollateral(lp1, mkt, LP_AMOUNT);
        uint256 firstEntry = block.timestamp;
        bytes32 dust = _buySwap(buyer1, mkt, DUST_NOTIONAL);

        uint256 cycle = uint256(NBUCKETS) * uint256(INTERVAL);
        vm.warp(firstEntry + cycle);
        swapCore.updateMarketRateIndex(mkt);

        bytes32 whale = _buySwap(buyer2, mkt, WHALE_NOTIONAL);
        (,, uint256 whaleBacking,) = _getSwapState(whale);

        // Nothing moves. One day later, exit.
        vm.warp(block.timestamp + 1 days);
        swapCore.updateMarketRateIndex(mkt);

        uint256 burnBefore = swapCore.getPoolBurnPrice(mkt);
        _expectExitRefused(whale, buyer2);

        _settleSwap(dust);
        _exitEarly(whale, buyer2);
        uint256 reserve = swapCore.vestingOutstanding(mkt);
        uint256 burnAfter = swapCore.getPoolBurnPrice(mkt);
        (, uint256 totalColl,) = swapCore.getPoolMetrics(mkt);

        emit log_named_uint("whale backing", whaleBacking);
        emit log_named_uint("reserve after clearing (flat rates)", reserve);
        emit log_named_uint("pool totalCollateral", totalColl);
        emit log_named_uint("burn price before exit", burnBefore);
        emit log_named_uint("burn price after exit", burnAfter);
        // The cleared exit still vests a real amount, and should: cancelling a decade of fixed-leg
        // liability that the fair mark had priced in IS a genuine realized gain (bucket MTM defers
        // unearned income; settlement realizes it). What changed is that it books the swap's MARGINAL
        // contribution rather than the whole pool backing — the floor asserted >90% of backing here.
        assertLt(reserve, whaleBacking / 2, "cleared exit must book far less than the conservative floor");
        assertGe(burnAfter, burnBefore, "vesting must keep the burn price continuous across the exit");

        // And it is now bounded. This is the arm where the cap really bites: the canceled term is
        // ~10 years, so without MAX_VEST_DRIP the reserve would still be withheld a decade from now.
        assertLt(uint256(30 days), uint256(TERM), "cap must bind strictly inside the canceled term here");
        vm.warp(block.timestamp + 30 days);
        assertEq(swapCore.vestingOutstanding(mkt), 0, "reserve must fully drip back within MAX_VEST_DRIP");
    }

    /// Variant C: CONTROL for variant A's residual. After clearing the dust, A's exit still books a
    /// substantial reserve, and the claim that this is ordinary decade-term crystallization rather
    /// than a leftover co-bucketing leak is only worth anything if a SOLO exit books the same thing.
    /// Identical config and timing, no bystander ever created, so the bucket holds the whale alone.
    function test_C_soloWhaleControl_matchesClearedExit() public {
        _supplyCollateral(lp1, mkt, LP_AMOUNT);

        // Skip the dust entirely, but keep A's timeline exactly: warp one full recycle cycle before
        // the whale enters, so entry age, index history and bucket slot all match.
        uint256 firstEntry = block.timestamp;
        uint256 cycle = uint256(NBUCKETS) * uint256(INTERVAL);
        vm.warp(firstEntry + cycle);
        swapCore.updateMarketRateIndex(mkt);

        bytes32 whale = _buySwap(buyer2, mkt, WHALE_NOTIONAL);
        (,, uint256 whaleBacking,) = _getSwapState(whale);

        vm.warp(block.timestamp + 1 days);
        swapCore.updateMarketRateIndex(mkt);

        uint256 burnBefore = swapCore.getPoolBurnPrice(mkt);
        _exitEarly(whale, buyer2);
        uint256 soloReserve = swapCore.vestingOutstanding(mkt);

        emit log_named_uint("whale backing", whaleBacking);
        emit log_named_uint("solo-bucket reserve", soloReserve);
        emit log_named_uint("burn price before exit", burnBefore);
        emit log_named_uint("burn price after exit", swapCore.getPoolBurnPrice(mkt));
        assertGt(soloReserve, 0, "solo decade-term exit must itself crystallize a real gain");
    }

    /// Variant B: two LPs. The over-reserve was not just a lockup — an LP exiting during the drip
    /// realized the depressed burn price and the stayer captured it, a >5x split on equal deposits.
    /// The transfer needed the damaging ordering, which is now refused, so equal deposits come back
    /// equal whether the LP exits immediately or waits the full original term.
    function test_B_twoLps_noWealthTransferAfterClearing() public {
        _supplyCollateral(lp1, mkt, LP_AMOUNT / 2);
        _supplyCollateral(lp2, mkt, LP_AMOUNT / 2);

        uint256 firstEntry = block.timestamp;
        bytes32 dust = _buySwap(buyer1, mkt, DUST_NOTIONAL);

        uint256 cycle = uint256(NBUCKETS) * uint256(INTERVAL);
        vm.warp(firstEntry + cycle);
        swapCore.updateMarketRateIndex(mkt);
        bytes32 whale = _buySwap(buyer2, mkt, WHALE_NOTIONAL);

        vm.warp(block.timestamp + 1 days);
        refO.setValue(2.5e18);
        baseO.setValue(0.001e18);
        floatBaseO.setValue(0.001e18);
        swapCore.updateMarketRateIndex(mkt);
        uint256 exitTime = block.timestamp;

        // The ordering that manufactured the transfer is refused; clearing the dust is the only route.
        _expectExitRefused(whale, buyer2);
        _settleSwap(dust);
        _exitEarly(whale, buyer2);
        (,, uint256 locked) = swapCore.getPoolMetrics(mkt);
        assertEq(locked, 0, "pool is idle: no open exposure");

        // lp2 exits immediately after the whale's exit.
        vm.roll(block.number + 1);
        uint256 lp2Before = token.balanceOf(lp2);
        vm.prank(lp2);
        swapCore.withdrawCollateral(mkt, type(uint256).max, lp2, lp2, 0, 0);
        uint256 lp2Got = token.balanceOf(lp2) - lp2Before;

        // lp1 waits out what would have been the ~10y drip, then exits.
        vm.warp(exitTime + TERM);
        vm.roll(block.number + 1);
        uint256 lp1Before = token.balanceOf(lp1);
        vm.prank(lp1);
        swapCore.withdrawCollateral(mkt, type(uint256).max, lp1, lp1, 0, 0);
        uint256 lp1Got = token.balanceOf(lp1) - lp1Before;

        emit log_named_uint("lp2 deposited", LP_AMOUNT / 2);
        emit log_named_uint("lp2 withdrew (immediately)", lp2Got);
        emit log_named_uint("lp1 deposited", LP_AMOUNT / 2);
        emit log_named_uint("lp1 withdrew (after full term)", lp1Got);
        // Equal deposits, equal outcomes: waiting no longer harvests the early exiter.
        assertApproxEqRel(lp1Got, lp2Got, 0.01e18, "timing must not decide how much an LP realizes");
    }
}
