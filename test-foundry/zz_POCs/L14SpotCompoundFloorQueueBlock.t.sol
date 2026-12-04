// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/lib/Errors.sol";
import "../../contracts/lib/SwapFormulas.sol";

/// @title L-14 — rounded index ratio can brick settlement (RESOLVED)
/// @notice Original report: on a `SpotCompoundRate` market, `deriveRateFromIndex` formed the WAD
///         ratio `closingIndex * 1e18 / entryIndex` and fed it to `lnWad`. A deep enough negative
///         accrual pins the closing index at `MIN_INDEX` (1e6) while entry sits near
///         `INITIAL_INDEX` (1e27); the ratio truncates to 0 and `lnWad(0)` reverts
///         (`LnWadUndefined`). The swap could never settle, so it stayed at the expiry-queue
///         cursor and the expired-unsettled gate (E415) froze all LP collateral movement in the
///         market — a permanent, market-wide DoS with LP funds locked.
///
///         Fix: take the SpotCompoundRate log as a DIFFERENCE OF LOGS on the raw RAY indices
///         (`lnWad(closing) - lnWad(entry)`). lnWad reads both operands against the same 1e18
///         denominator, which cancels in the subtraction, so the shared RAY scale is immaterial
///         and no ratio is ever rounded. Both operands are floored at `MIN_INDEX > 0`, so lnWad's
///         domain always holds.
contract L14SpotCompoundFloorQueueBlockTest is BaseTest {
    MockOracle internal spotRef;
    bytes32 internal spotFixedMarketId;

    function setUp() public override {
        super.setUp();

        spotRef = new MockOracle();
        spotRef.setValue(0);

        (spotFixedMarketId, ) = swapCore.createMarket(
            address(spotRef),
            address(floatingBaseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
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
            Types.RateConvention.SpotCompoundRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );

        _supplyCollateral(lp1, spotFixedMarketId, 1_000_000e6);
    }

    /// @notice The exact PoC scenario: a swap whose closing index reaches MIN_INDEX must still
    ///         settle, drain the expiry queue, and release the LP gate.
    function test_spotCompoundFloorSwapSettlesAndReleasesLpGate() public {
        bytes32 swapId = _buySwap(buyer1, spotFixedMarketId, 1_000e6);

        (uint256 lengthBefore, uint256 pointerBefore) = swapCore.getExpiryQueueState(spotFixedMarketId);
        assertEq(lengthBefore, 1, "swap is queued");
        assertEq(pointerBefore, 0, "cursor starts at first swap");

        // Drive the reference index all the way onto the MIN_INDEX floor over the swap term.
        spotRef.setValue(-20_000e18);
        _advanceTime(DEFAULT_SWAP_TERM);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        (uint256 flooredIndex, , , ) = swapCore.getOracleIndexData(address(spotRef));
        assertEq(flooredIndex, SwapFormulas.MIN_INDEX, "index is pinned at the floor: the PoC precondition");

        // Pre-fix this reverted with LnWadUndefined() and the swap was unsettleable forever.
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);

        (, , bool settled, , , , , , , , , , , ) = swapCore.swapPositions(swapId);
        assertTrue(settled, "floored-index swap settles");

        (uint256 lengthAfter, uint256 pointerAfter) = swapCore.getExpiryQueueState(spotFixedMarketId);
        assertEq(lengthAfter, 1, "queue is append-only");
        assertEq(pointerAfter, 1, "cursor advanced past the settled swap");

        // The E415 expired-unsettled gate is released, so LP capital is recoverable again.
        vm.roll(block.number + 1);
        vm.prank(lp1);
        swapCore.withdrawCollateral(spotFixedMarketId, 100e6, lp1, lp1, 0, 0);

        // New deposits stay refused, but by the pre-existing entry-side floor gate (E728), not by
        // the settlement brick: a market whose index sits on the floor cannot price a fresh entry.
        // Distinct failure, distinct consequence — funds are no longer trapped.
        _mintAndApprove(lp2, 1_000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E728.selector);
        swapCore.supplyCollateral(spotFixedMarketId, 1_000e6, lp2, 0);
    }

    /// @notice The formula-level root cause, isolated. The reported pair (entry 1e27, closing 1e6)
    ///         is the one that truncated to a zero ratio.
    function test_deriveRateFromIndex_atFloorDoesNotRevert() public pure {
        int256 rate = SwapFormulas.deriveRateFromIndex(
            SwapFormulas.INITIAL_INDEX,
            SwapFormulas.MIN_INDEX,
            uint256(SwapFormulas.SECONDS_IN_YEAR),
            Types.RateConvention.SpotCompoundRate
        );

        // ln(1e6 / 1e27) = -21*ln(10) = -48.354286952874959... over exactly one year.
        assertApproxEqAbs(rate, -48_354_286_952_874_959_365, 1e9, "rate is the true log return, not a revert");
    }

    /// @notice The log-difference form is scale-cancelling: it must agree with the ratio form
    ///         everywhere the ratio form was well defined.
    function testFuzz_logDifferenceMatchesRatioForm(uint256 entryIndex, uint256 closingIndex) public pure {
        // Keep the ratio comfortably above 1e-18 so the old ratio form was not truncating.
        entryIndex = bound(entryIndex, SwapFormulas.INITIAL_INDEX / 100, SwapFormulas.INITIAL_INDEX * 100);
        closingIndex = bound(closingIndex, entryIndex / 1e6, entryIndex * 1e6);

        int256 viaLogDiff = SwapFormulas.deriveRateFromIndex(
            entryIndex,
            closingIndex,
            uint256(SwapFormulas.SECONDS_IN_YEAR),
            Types.RateConvention.SpotCompoundRate
        );

        int256 ratioWad = int256(Math.mulDiv(closingIndex, SwapFormulas.WAD, entryIndex));
        int256 viaRatio = FixedPointMathLib.lnWad(ratioWad);

        // Both are ~1-wei-accurate logs; over a one-year window the annualization is the identity.
        assertApproxEqAbs(viaLogDiff, viaRatio, 1e9, "log difference agrees with the ratio form");
    }
}
