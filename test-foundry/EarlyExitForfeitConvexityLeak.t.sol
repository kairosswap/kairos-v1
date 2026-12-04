// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/// @title EarlyExitForfeitConvexityLeakTest
/// @notice Pins the compounded correction in `calculateEarlyExitSettlement` on the early-exit
///         FORFEIT path, on the side where compounded accrual lives: Cumulative BUY_FIXED. When the
///         projected remaining leg favors the buyer it is forfeited and ONLY the accrued legs
///         settle — so the accrued fixed leg must settle at its compounded value. Straight-line
///         proration of the bumped base quote would overstate what the buyer owes by more than the
///         entire posted margin, crushing a fair mid-life exit to ~nothing. Uses r·term/YEAR = 1.0
///         (x = 1) for a large, unambiguous convexity signal.
contract EarlyExitForfeitConvexityLeakTest is BaseTest {
    int256 constant WAD_INT = 1e18;

    MockOracle internal refOracle;
    MockOracle internal fixedBaseOracle;
    MockOracle internal rpOracle;

    bytes32 internal fixedMarketId2;

    uint64 internal constant LEVERAGE = 10e18;
    uint32 internal constant TERM = 365 days;
    uint256 internal constant NOTIONAL = 10_000e6;
    uint256 internal constant LP_AMOUNT = 10_000_000e6;
    int256 internal constant R = 1e18;
    int256 internal bumpedB;

    function setUp() public override {
        buyer1 = makeAddr("buyer1");
        lp1 = makeAddr("lp1");

        admin = new Admin(address(0), 0, address(0), 0);
        swapCore = deployCore(address(admin));
        token = new TestERC20("Test USDC", "tUSDC", 6);

        refOracle = new MockOracle();
        fixedBaseOracle = new MockOracle();
        rpOracle = new MockOracle();
        rpOracle.setValue(0);

        bumpedB = _bumpedRate(R, TERM);
        fixedBaseOracle.setValue(bumpedB);
        fixedBaseOracle.setCompoundedQuote(true); // fixed slot attests compounded (E613)
        // The floating slot (unused here) takes a plain un-attested twin (E614).
        MockOracle floatBaseOracle = new MockOracle();
        floatBaseOracle.setValue(bumpedB);

        (fixedMarketId2, ) = swapCore.createMarket(
            address(refOracle),
            address(fixedBaseOracle),
            address(floatBaseOracle),
            address(token),
            LEVERAGE,
            TERM,
            0.0001e18,
            0.7e18,
            0.001e18,
            true, // earlyExitAllowed
            0, // earlyExitFee = 0 (isolate the convexity signal)
            DEFAULT_LIQ_INCENTIVE,
            11, // numBuckets; numBuckets*bucketInterval >= swapTerm+bucketInterval (E705)
            61 days, // bucketInterval: 61*6=366d >= 365d (E729); 11*61=671d >= 365d+61d (E705)
            address(rpOracle),
            address(rpOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        _supplyCollateral(lp1, fixedMarketId2, LP_AMOUNT);
    }

    function _bumpedRate(int256 rWad, uint256 term) internal pure returns (int256) {
        int256 x = (rWad * int256(term)) / int256(SECONDS_IN_YEAR);
        int256 growth = FixedPointMathLib.expWad(x) - WAD_INT;
        return (growth * int256(SECONDS_IN_YEAR)) / int256(term);
    }

    function _expIndex(uint256 elapsed) internal pure returns (uint256) {
        int256 e = (R * int256(elapsed)) / int256(SECONDS_IN_YEAR);
        return (SwapFormulas.INITIAL_INDEX * uint256(FixedPointMathLib.expWad(e))) / uint256(WAD_INT);
    }

    /// A fairly-priced BUY_FIXED swap exited at mid-life: the projected remaining leg (floating the
    /// buyer would receive, priced off the bumped forward quote atop realized growth) exceeds the
    /// remaining fixed leg, favors the buyer, and is forfeited — so the accrued legs settle alone.
    /// With the compounded correction the accrued legs net to ~fees and the buyer gets ~all posted
    /// margin back; the straight-line accrued fixed leg would instead overstate the buyer's
    /// obligation past the entire margin and crush the payout.
    function test_FairFixedSwap_ForfeitPath_NoConvexityOvercharge() public {
        refOracle.setCumulativeIndex(SwapFormulas.INITIAL_INDEX);
        token.mint(buyer1, 1_000_000e6);
        vm.prank(buyer1);
        token.approve(address(swapCore), type(uint256).max);
        vm.prank(buyer1);
        bytes32 swapId = swapCore.buySwap(fixedMarketId2, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);

        (uint256 collateral, , , ) = _getSwapState(swapId);
        (, , , , , , , , , , , , , uint256 bounty) = swapCore.swapPositions(swapId);
        uint256 postedMargin = collateral + bounty;

        _advanceTime(TERM / 2);
        refOracle.setCumulativeIndex(_expIndex(TERM / 2)); // realized floating == exp(x/2): fair

        // Accrued (compounded) mark is ~0 — the swap is genuinely fair mid-life.
        (uint256 accruedNet, ) = swapCore.getSwapNetAmount(swapId);
        assertLt(accruedNet, NOTIONAL / 50, "accrued mark must be ~0 (fair)");

        uint256 balBefore = token.balanceOf(buyer1);
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);
        uint256 payout = token.balanceOf(buyer1) - balBefore;

        // Forfeit path: the buyer gives up the favorable remaining leg but must NOT be overcharged
        // on the accrued one. If the payout also exceeded posted margin the forfeit never fired —
        // either failure is loud.
        assertLe(payout, postedMargin, "forfeit-path payout must not exceed posted margin");
        assertGe(payout + NOTIONAL / 50, postedMargin, "fair swap must get ~all posted margin back");
    }
}
