// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import "../contracts/lib/Utils.sol";

contract MixedMaturityDecadeVestingLockProver is BaseTest {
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

    struct Result {
        uint256 reserve;
        uint256 poolCollateral;
        uint256 burnPrice;
    }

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
            address(refO),
            address(baseO),
            address(floatBaseO),
            address(token),
            LEVERAGE,
            TERM,
            0,
            0.7e18,
            0,
            true,
            0,
            DEFAULT_LIQ_INCENTIVE,
            NBUCKETS,
            INTERVAL,
            address(rpO),
            address(rpO),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
        fixedSide;

        uint256 aligned = ((block.timestamp / uint256(INTERVAL)) + 1) * uint256(INTERVAL);
        vm.warp(aligned);
        swapCore.updateMarketRateIndex(mkt);
        _supplyCollateral(lp1, mkt, LP_AMOUNT);
    }

    function _bucketId(bytes32 id) internal view returns (uint256) {
        (,,,,,, int256 baseRate,, uint256 entryTs,,,,,) = swapCore.swapPositions(id);
        return
            Utils.getBucketId(entryTs, baseRate, uint256(INTERVAL), uint256(NBUCKETS), Types.RateConvention.Cumulative);
    }

    function _exitEarly(bytes32 swapId) internal {
        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});
        vm.prank(buyer2);
        swapCore.exitSwapEarly(requests, buyer2);
    }

    function _finishBranch(bytes32 whale) internal returns (Result memory result) {
        _exitEarly(whale);

        result.reserve = swapCore.vestingOutstanding(mkt);
        (, result.poolCollateral,) = swapCore.getPoolMetrics(mkt);
        result.burnPrice = swapCore.getPoolBurnPrice(mkt);

        (,, uint256 lockedCollateral) = swapCore.getPoolMetrics(mkt);
        assertEq(lockedCollateral, 0, "branch must finish economically idle");
    }

    /// @notice Regression for the finding this file was written to prove.
    ///
    ///         Setup: a $100 dust swap matures and is left unsettled; a 39M whale then recycles into
    ///         its sub-bucket on a 10-year-term market. Exiting the whale while the dust sat
    ///         expired-unsettled used to abandon the exact marginal mark and reserve
    ///         realizedNavChange + the whale's entire pool backing — over 90% of pool NAV — dripping
    ///         back only across the whale's canceled remaining term, i.e. for nearly ten years. The
    ///         sole LP was locked out (E419) that whole time and the burn price collapsed, while
    ///         settling the dust FIRST produced a near-zero reserve for an identical economic outcome
    ///         at an identical timestamp. Ordering alone decided it, and the damaging order was the
    ///         one a buyer reaches by default.
    ///
    ///         exitSwapEarly now carries the same E415 expired-unsettled gate as the LP paths, so the
    ///         damaging ordering is unreachable — the exit is refused until the dust is settled, which
    ///         IS the benign ordering. Pins that (a) the bad branch reverts, and (b) the forced branch
    ///         reserves nothing material and leaves the sole LP able to exit in the same block.
    function test_expiredSurvivorCannotOverreserveEarlyExit() public {
        uint256 firstEntry = block.timestamp;
        bytes32 expiredDust = _buySwap(buyer1, mkt, DUST_NOTIONAL);

        uint256 cycle = uint256(NBUCKETS) * uint256(INTERVAL);
        vm.warp(firstEntry + cycle);
        swapCore.updateMarketRateIndex(mkt);

        bytes32 whale = _buySwap(buyer2, mkt, WHALE_NOTIONAL);
        assertEq(_bucketId(expiredDust), _bucketId(whale), "expired dust and whale must recycle together");
        (,, uint256 whaleBacking,) = _getSwapState(whale);
        assertGt(whaleBacking, LP_AMOUNT * 97 / 100, "whale consumes almost all LP collateral");

        vm.warp(block.timestamp + 1 days);
        refO.setValue(2.5e18);
        baseO.setValue(0.001e18);
        floatBaseO.setValue(0.001e18);
        swapCore.updateMarketRateIndex(mkt);
        uint256 exitTime = block.timestamp;

        // (a) The damaging ordering is refused: the whale cannot exit while the dust sits
        //     expired-unsettled at the market's queue head.
        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({swapId: whale, minExitAmount: 0});
        vm.prank(buyer2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.exitSwapEarly(requests, buyer2);

        // Clearing it needs no oracle freshness beyond what the exit itself already demands: normal
        // expiry marks off the stored swap.baseRate, while early exit reverts on a stale base quote.
        _settleSwap(expiredDust);
        // Read once the dust is cleared: before that, LP operations are refused (E415) and the
        // bucket still prices the matured dust as live, so that price is not one an LP transacts at.
        uint256 burnPriceBefore = swapCore.getPoolBurnPrice(mkt);

        // (b) The forced ordering is the benign one. No material reserve, no depressed burn price.
        Result memory control = _finishBranch(whale);

        assertEq(block.timestamp, exitTime, "the whole sequence executes at the original exit timestamp");
        assertLt(
            control.reserve, control.poolCollateral / 100, "cleared exit must not reserve a material share of the pool"
        );
        assertGe(control.burnPrice, burnPriceBefore, "cleared exit must not depress the LP burn price");

        // The decade-long lockout is gone: the sole LP exits in the very next block, for everything.
        vm.roll(block.number + 1);
        vm.prank(lp1);
        uint256 withdrawal = swapCore.withdrawCollateral(mkt, type(uint256).max, lp1, lp1, 0, 0);
        assertEq(withdrawal, control.poolCollateral, "sole LP must be able to exit immediately");

        emit log_named_uint("cleared-exit reserve", control.reserve);
        emit log_named_uint("pool collateral", control.poolCollateral);
        emit log_named_uint("burn price before", burnPriceBefore);
        emit log_named_uint("burn price after", control.burnPrice);
    }
}
