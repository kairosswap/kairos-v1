// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/SwapEvents.sol";
import "../contracts/lib/SwapFormulas.sol";

/// @title SettleSwapRateDurationI16Test
/// @notice Regression pin for I-16: `Utils.settleSwap()` must derive the floating settlement
///         rate over `swapDuration` — `market.swapTerm` for normal expiry, elapsed time for
///         early exit (the redundant `rateDuration` local duplicated this in both branches and
///         was removed). Both tests are duration-sensitive by construction:
///           - the maturity swap is settled 12h AFTER expiry, so passing wall-clock elapsed
///             time instead of `swapTerm` would dilute the rate by term/(term+12h) (~33%);
///           - the early exit happens at half term, so passing `swapTerm` instead of elapsed
///             time would dilute the rate by 2x.
///         Each test pins the emitted `SwapClosed.floatingRate` against an independent
///         `SwapFormulas.deriveRateFromIndex` reference computed from oracle indices captured
///         at the exact anchor timestamps, plus a nominal ~5% sanity band.
contract SettleSwapRateDurationI16Test is BaseTest {
    uint256 internal constant SETUP_TIME = 1_700_000_000;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
    }

    /// @dev Extract `floatingRate` (and closureType) from the recorded SwapClosed event.
    function _captureFloatingRate() internal returns (uint8 closureType, int256 floatingRate, bool found) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != SwapEvents.SwapClosed.selector) continue;
            (
                , // caller
                uint8 ct,
                , // buyerCollateralReleased
                , // lpCollateralReleased
                , // amountSettled
                , // totalPaymentsMade
                , // netRecipient
                , // floatingPayment
                , // fixedPayment
                , // earlyExitFee
                int256 fr, // floatingRate
                  // netSettlement
            ) = abi.decode(
                    logs[i].data,
                    (address, uint8, uint256, uint256, uint256, uint256, uint8, uint256, uint256, uint256, int256, int256)
                );
            return (ct, fr, true);
        }
    }

    function _oracleIndex() internal view returns (uint256 idx) {
        (idx, ) = referenceRateOracle.getCumulativeIndex();
    }

    /// @notice Normal expiry settled LATE: the floating leg must be annualized over
    ///         `market.swapTerm` against the index resolved AT expiry — not over the
    ///         longer wall-clock elapsed time at settlement.
    function test_maturitySettlement_ratePinnedToSwapTermAtExpiryIndex() public {
        uint256 entryIdx = _oracleIndex();
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 1000e6);
        uint256 entryTs = block.timestamp;

        // Capture the reference index exactly at maturity.
        vm.warp(entryTs + DEFAULT_SWAP_TERM);
        uint256 expiryIdx = _oracleIndex();

        // Settle 12h past maturity: elapsed (36h) != swapTerm (24h).
        _advanceTimeAndIndex(12 hours);

        vm.recordLogs();
        _settleSwap(swapId);
        (uint8 closureType, int256 floatingRate, bool found) = _captureFloatingRate();

        assertTrue(found, "SwapClosed not emitted");
        assertEq(closureType, 0, "expected normal-expiry closure");

        int256 expected = SwapFormulas.deriveRateFromIndex(
            entryIdx,
            expiryIdx,
            DEFAULT_SWAP_TERM,
            Types.RateConvention.Cumulative
        );
        // Exact-shape pin (tolerance covers ring interpolation rounding only; a duration or
        // index mixup shifts the rate by ~1.7e16, seven orders of magnitude larger).
        assertApproxEqAbs(floatingRate, expected, 1e11, "floatingRate != rate over swapTerm at expiry index");
        // Nominal sanity: constant 5% oracle => ~5% realized floating rate.
        assertApproxEqRel(uint256(floatingRate), uint256(DEFAULT_REF_RATE), 1e15, "floatingRate not ~5%");
    }

    /// @notice Early exit at half term: the floating leg must be annualized over the actual
    ///         elapsed time against the CURRENT index — not over the full `swapTerm`.
    function test_earlyExit_ratePinnedToElapsedTimeAtCurrentIndex() public {
        uint256 entryIdx = _oracleIndex();
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 1000e6);

        uint256 elapsed = DEFAULT_SWAP_TERM / 2; // 12h of a 24h term
        _advanceTimeAndIndex(elapsed);
        uint256 exitIdx = _oracleIndex();

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });

        vm.recordLogs();
        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);
        (uint8 closureType, int256 floatingRate, bool found) = _captureFloatingRate();

        assertTrue(found, "SwapClosed not emitted");
        assertEq(closureType, 1, "expected early-exit closure");

        int256 expected = SwapFormulas.deriveRateFromIndex(
            entryIdx,
            exitIdx,
            elapsed,
            Types.RateConvention.Cumulative
        );
        assertApproxEqAbs(floatingRate, expected, 1e11, "floatingRate != rate over elapsed time at current index");
        assertApproxEqRel(uint256(floatingRate), uint256(DEFAULT_REF_RATE), 1e15, "floatingRate not ~5%");
    }
}
