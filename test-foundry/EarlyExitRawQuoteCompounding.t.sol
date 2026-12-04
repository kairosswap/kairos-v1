// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/// @title EarlyExitRawQuoteCompoundingTest
/// @notice Pins the raw-quote compounding correction in `calculateEarlyExitSettlement` on the
///         side where the raw (un-bumped) quote lives: Cumulative BUY_FLOATING. The buyer pays
///         the floating leg; pricing the projected remaining leg linearly from the raw
///         continuously compounded quote r projects a closing index of currentIdx·(1 + r·Δt/YEAR)
///         while the reference index compounds to currentIdx·exp(r·Δt/YEAR) — letting an exiting
///         buyer escape the compounding margin the raw quote deliberately reserves for the pool.
///         Uses r = 100% over a 180d term for a large, unambiguous convexity signal, and exits
///         one day in so the signal is almost entirely the projected remaining leg.
contract EarlyExitRawQuoteCompoundingTest is BaseTest {
    int256 constant WAD_INT = 1e18;

    MockOracle internal refOracle;
    MockOracle internal fixedBaseOracle;
    MockOracle internal floatBaseOracle;
    MockOracle internal rpOracle;

    bytes32 internal floatMarketId;

    uint64 internal constant LEVERAGE = 2e18;
    uint32 internal constant TERM = 180 days;
    uint256 internal constant NOTIONAL = 10_000e6;
    uint256 internal constant LP_AMOUNT = 10_000_000e6;
    int256 internal constant R = 1e18; // raw continuously compounded quote

    function setUp() public override {
        buyer1 = makeAddr("buyer1");
        lp1 = makeAddr("lp1");

        admin = new Admin(address(0), 0, address(0), 0);
        swapCore = deployCore(address(admin));
        token = new TestERC20("Test USDC", "tUSDC", 6);

        refOracle = new MockOracle();
        fixedBaseOracle = new MockOracle();
        floatBaseOracle = new MockOracle();
        rpOracle = new MockOracle();
        rpOracle.setValue(0);

        // Fixed slot needs a compounded-attested quote (E613); the floating slot under test
        // quotes the raw rate with no attestation (E614).
        fixedBaseOracle.setValue(_bumpedRate(R, TERM));
        fixedBaseOracle.setCompoundedQuote(true);
        floatBaseOracle.setValue(R);

        (, floatMarketId) = swapCore.createMarket(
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
            0, // earlyExitFee = 0 (isolate the compounding signal)
            DEFAULT_LIQ_INCENTIVE,
            11, // numBuckets; numBuckets*bucketInterval >= swapTerm+bucketInterval (E705)
            30 days, // bucketInterval: 30*6=180d >= 180d (E729); 11*30=330d >= 180d+30d (E705)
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

        _supplyCollateral(lp1, floatMarketId, LP_AMOUNT);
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

    /// One day into a Cumulative BUY_FLOATING swap the accrued legs are near-flat, so the exit
    /// settles almost purely on the projected remaining legs. The buyer's obligation must match
    /// the compounded projection — raw quote compounded over the remaining tenor atop realized
    /// growth — and exceed what linear pricing would have charged by ~the convexity margin.
    function test_earlyExit_rawQuote_chargesCompoundedRemainingLeg() public {
        refOracle.setCumulativeIndex(SwapFormulas.INITIAL_INDEX);
        token.mint(buyer1, 1_000_000e6);
        vm.prank(buyer1);
        token.approve(address(swapCore), type(uint256).max);
        vm.prank(buyer1);
        bytes32 swapId = swapCore.buySwap(floatMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);

        (
            , , , ,
            uint256 collateral,
            uint256 notional,
            int256 baseRate,
            , , , ,
            uint256 utilFee,
            uint256 riskPremium,
            uint256 bounty
        ) = swapCore.swapPositions(swapId);

        uint256 elapsed = 1 days;
        uint256 remaining = TERM - elapsed;
        _advanceTime(elapsed);
        uint256 entryIdx = SwapFormulas.INITIAL_INDEX;
        uint256 curIdx = _expIndex(elapsed);
        refOracle.setCumulativeIndex(curIdx);

        // Reconstruct the settlement legs from the same public formulas the contract routes
        // through — this pins the WIRING of exitSwapEarly, not the formula algebra (covered in
        // EarlyExitCrossTermConvention.t.sol).
        int256 accruedRate = SwapFormulas.deriveRateFromIndex(
            entryIdx, curIdx, elapsed, Types.RateConvention.Cumulative
        );
        int256 accruedFloating = SwapFormulas.calculateSwapPayment(notional, accruedRate, elapsed, utilFee, riskPremium);
        int256 accruedFixed = SwapFormulas.calculateSwapPayment(notional, baseRate, elapsed, 0, 0);
        int256 remainingFloating = SwapFormulas.calculateSwapPayment(notional, R, remaining, utilFee, riskPremium)
            + SwapFormulas.cumulativeRemainingCorrection(
                notional, R, remaining, entryIdx, curIdx,
                Types.RateConvention.Cumulative, Types.RateType.BUY_FLOATING
            );
        int256 remainingFixed = SwapFormulas.calculateSwapPayment(notional, baseRate, remaining, 0, 0);

        // Compounded floating leg exceeds the fixed leg => remaining does NOT favor the buyer,
        // so the buyer owes the full projected difference.
        assertGt(remainingFloating, remainingFixed, "compounded remaining leg must exceed the fixed leg");
        int256 expectedObligation = (accruedFloating + remainingFloating) - (accruedFixed + remainingFixed);
        assertGt(expectedObligation, int256(0), "buyer must owe");
        assertLt(uint256(expectedObligation), collateral, "obligation must stay under the collateral cap");

        uint256 balBefore = token.balanceOf(buyer1);
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);
        uint256 payout = token.balanceOf(buyer1) - balBefore;

        // Payout = posted margin minus the compounded obligation (early-exit fee is 0 here).
        assertApproxEqAbs(
            payout,
            collateral + bounty - uint256(expectedObligation),
            NOTIONAL / 1000,
            "exit must settle at the compounded projection"
        );

        // And the compounding is what got charged: linear pricing of the same remaining leg
        // (legacy cross-term only) would let the buyer keep ~the whole convexity margin.
        int256 linearBase = SwapFormulas.calculateSwapPayment(notional, R, remaining, 0, 0);
        int256 remainingFloatingLinear = SwapFormulas.calculateSwapPayment(notional, R, remaining, utilFee, riskPremium)
            + SwapFormulas.cumulativeRemainingCrossTerm(
                linearBase, entryIdx, curIdx, Types.RateConvention.Cumulative
            );
        int256 convexity = remainingFloating - remainingFloatingLinear;
        assertGt(convexity, int256(NOTIONAL / 10), "convexity signal must be material (>10% of notional)");
        assertLe(
            payout + uint256(convexity),
            collateral + bounty + NOTIONAL / 1000,
            "the convexity margin must have been charged, not forfeited"
        );
    }
}
