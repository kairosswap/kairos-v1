// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/// @title EarlyExitConvexityPhantomTest
/// @notice Confirms an accrued-only pool-owes mark cannot be extracted through `exitSwapEarly`.
///         Unlike the accrued-only liquidation gate, early exit settles the full contract value: it
///         either sums accrued + remaining (equal to the full-term totals on both legs), or, when
///         the projected remaining favors the buyer, makes the buyer FORFEIT it. Neither path pays
///         the buyer an interim mark.
///
///         Fixture: the floating slot attests un-bumped (E614) — so it accrues straight-line by
///         construction — while serving a bumped VALUE. Linear accrual of a bumped quote marks a
///         material pool-owes amount mid-life on a swap that is fair on the compounded curve. That
///         mark must stay a mark: the early-exit payout never exceeds posted margin. Uses
///         r·term/YEAR = 1.0 (x = 1) for a large, unambiguous convexity signal.
contract EarlyExitConvexityPhantomTest is BaseTest {
    int256 constant WAD_INT = 1e18;

    MockOracle internal refOracle;
    MockOracle internal baseOracle;
    MockOracle internal rpOracle;

    bytes32 internal floatMarketId;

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
        baseOracle = new MockOracle();
        rpOracle = new MockOracle();
        rpOracle.setValue(0);

        bumpedB = _bumpedRate(R, TERM);
        baseOracle.setValue(bumpedB); // bumped VALUE in the (un-attested, straight-line) floating slot
        // The floating slot must NOT attest a compounded quote (E614); the fixed slot
        // (unused here) needs a distinct attesting oracle (E613).
        MockOracle fixedBaseOracle = new MockOracle();
        fixedBaseOracle.setValue(bumpedB);
        fixedBaseOracle.setCompoundedQuote(true);

        (, floatMarketId) = swapCore.createMarket(
            address(refOracle),
            address(fixedBaseOracle),
            address(baseOracle),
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

    /// Mid-life, the straight-line accrual of the bumped quote marks a material pool-owes amount.
    /// Exiting early must not let the buyer extract it: the payout never exceeds posted margin.
    function test_MaterialAccruedMark_EarlyExit_NoExtraction() public {
        refOracle.setCumulativeIndex(SwapFormulas.INITIAL_INDEX);
        token.mint(buyer1, 1_000_000e6);
        vm.prank(buyer1);
        token.approve(address(swapCore), type(uint256).max);
        vm.prank(buyer1);
        bytes32 swapId = swapCore.buySwap(floatMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);

        (uint256 collateral, , , ) = _getSwapState(swapId);
        (, , , , , , , , , , , , , uint256 bounty) = swapCore.swapPositions(swapId);
        uint256 postedMargin = collateral + bounty;

        _advanceTime(TERM / 2);
        refOracle.setCumulativeIndex(_expIndex(TERM / 2)); // realized floating == exp(x/2)

        // The accrued (liquidation/NAV) mark says the pool owes the buyer materially.
        (uint256 accruedNet, uint8 accruedRecipient) = swapCore.getSwapNetAmount(swapId);
        assertEq(accruedRecipient, 1, "linear accrual of the bumped quote marks pool-owes");
        assertGt(accruedNet, NOTIONAL / 50, "the mark is material");

        uint256 balBefore = token.balanceOf(buyer1);
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);
        uint256 payout = token.balanceOf(buyer1) - balBefore;

        // Full-value settlement: the interim mark is not extractable. (Receiving less than posted
        // margin is the by-design settlement of the full contract, not a leak.)
        assertLe(payout, postedMargin, "early-exit payout must not exceed posted margin (no extraction)");
    }
}
