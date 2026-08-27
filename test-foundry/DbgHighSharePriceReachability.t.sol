// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice PROBE: how high can an LP pool's share price actually get?
///
///         DbgRoundingLeakDenomCalibration shows the rounding-leak guard only has teeth once one
///         RAW SHARE is worth real money, which needs the collateral-per-share ratio to climb far
///         above its 1:1 founding value. That probe asserted such a pool by construction. This one
///         asks whether the state is REACHABLE, because the answer decides whether the guard's
///         seasoned-pool behaviour is a live defect or a stress-test artifact.
///
///         Terminology warning: "seasoned" is overloaded in this repo. SwapFormulas /
///         Utils.seasonedUtilizationFee use it for the utilization-fee EMA (utilAcc), a completely
///         unrelated anti-JIT mechanism. Here, and in KairosMarketAdapter's NatSpec, it means a high
///         collateral-per-share ratio. The two share a word and nothing else.
///
///         Two routes are examined:
///           (A) The last-LP "retain 1 share" branch in SwapCore.withdrawCollateral, which would
///               leave a single share backing all the locked collateral — a thin pool with no tiny
///               deposit, sidestepping minCollateral entirely.
///           (B) Organic growth: a normal-rate market where buyers lose, repeatedly, forever.
contract DbgHighSharePriceReachabilityTest is BaseTest {
    address internal soleLp;
    address internal grinder;

    function setUp() public override {
        super.setUp();
        soleLp = makeAddr("sole-lp");
        grinder = makeAddr("grinder");
    }

    /// @notice ROUTE A: can the last-LP retain-1-share branch actually be reached?
    ///
    ///         If it could, it would be the cheap route to an extreme share price: one surviving
    ///         share backing the entire locked collateral, with no small deposit needed and
    ///         minCollateral irrelevant (it gates deposits, not withdrawals).
    ///
    ///         It cannot. The branch needs the LP to redeem every share while lockedCollateral > 0,
    ///         but that withdrawal's value is the whole position, and E405 caps any withdrawal at
    ///         totalLPAvailableCollateral == totalCollateral - lockedCollateral. The guard fires
    ///         first. The reachable end state is an LP drained down TO the locked collateral, which
    ///         burns shares proportionally and leaves the share price exactly where it was.
    function test_routeA_lastLpRetainOneShareIsUnreachable() public {
        _supplyCollateral(soleLp, fixedMarketId, 500_000e6);
        _buySwap(buyer1, fixedMarketId, 200_000e6);
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 12 hours + 1); // clear the profit-vest window

        (, uint256 collateralBefore, uint256 locked) = _getPoolMetrics(fixedMarketId);
        assertGt(locked, 0, "need an open swap to reach the branch at all");
        uint256 priceBefore = swapCore.getPoolBurnPrice(fixedMarketId);

        // Attempt the full exit that the retain-1-share branch would service.
        vm.prank(soleLp);
        vm.expectPartialRevert(Errors.E405.selector);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, soleLp, soleLp, 0, 0);

        // What IS permitted: drain down to the locked collateral. Shares burn pro-rata, so the
        // share price does not move and the pool never becomes thin.
        uint256 drainable = swapCore.totalLPAvailableCollateral(fixedMarketId);
        vm.prank(soleLp);
        swapCore.withdrawCollateral(fixedMarketId, drainable, soleLp, soleLp, 0, 0);

        (uint256 sharesAfter, uint256 collateralAfter,) = _getPoolMetrics(fixedMarketId);
        uint256 priceAfter = swapCore.getPoolBurnPrice(fixedMarketId);

        console.log("route A: collateral before/after (atoms):", collateralBefore, collateralAfter);
        console.log("route A: shares left / price before / price after:", sharesAfter, priceBefore);
        console.log("route A: price after:", priceAfter);

        assertGt(sharesAfter, 1, "pool never collapses to a single share");
        // Draining to the locked floor is value-neutral per share (allow one atom of dust).
        assertApproxEqAbs(priceAfter, priceBefore, 1e12, "share price is unmoved by a pro-rata drain");
    }

    /// @notice ROUTE B: how fast does a NORMAL market's share price actually grow?
    ///
    ///         The calibration probe reaches its high share price with an artificial market whose
    ///         fixed leg equals the notional (36,500% rate), so one settlement donates 100% of
    ///         notional to the pool. A real market runs at single-digit rates, so a buyer who loses
    ///         everything hands over only their collateral — a small fraction of notional — and the
    ///         notional itself is capped by the pool's own size.
    ///
    ///         This grinds the default 5% market with maximum LP-favourable settlement, repeatedly,
    ///         and reports the share-price multiple achieved. The leak guard only acquires teeth
    ///         around a 1e6x multiple.
    function test_routeB_organicGrowthMultiplePerTerm() public {
        // Start deliberately small so growth compounds off the lowest plausible base.
        _supplyCollateral(soleLp, fixedMarketId, 1e6); // 1 USDC
        uint256 startPrice = swapCore.getPoolBurnPrice(fixedMarketId);

        uint256 rounds;
        for (uint256 i = 0; i < 40; ++i) {
            (,, uint256 locked) = _getPoolMetrics(fixedMarketId);
            if (locked != 0) break;
            uint256 avail = swapCore.totalLPAvailableCollateral(fixedMarketId);
            if (avail == 0) break;

            // Largest notional this pool can back, settled maximally against the buyer.
            uint256 notional = avail;
            _mintAndApprove(grinder, notional * 2);
            vm.prank(grinder);
            try swapCore.buySwap(fixedMarketId, notional, grinder, type(int256).max, 0, type(uint256).max)
            returns (bytes32 swapId) {
                _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
                _settleSwap(swapId);
                vm.roll(block.number + 1);
                ++rounds;
            } catch {
                break;
            }
        }

        uint256 endPrice = swapCore.getPoolBurnPrice(fixedMarketId);
        uint256 multiple = Math.mulDiv(endPrice, 1000, startPrice); // x1000 fixed point

        console.log("route B: settlement rounds completed:", rounds);
        console.log("route B: share price start / end (WAD):", startPrice, endPrice);
        console.log("route B: growth multiple (x1000):", multiple);
        console.log("route B: multiple needed for the guard to bite (x1000): 1000000000");
    }
}
