// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/SwapFormulas.sol";

/// @title ZeroRateAllTest
/// @notice Drives the full swap lifecycle with the reference rate, base swap rate, and risk
///         premium rate all set to EXACTLY 0, on both the BUY_FIXED and BUY_FLOATING markets.
///         Asserts nothing reverts (no div-by-zero, no underflow) and positions settle cleanly.
contract ZeroRateAllTest is BaseTest {
    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;

    function setUp() public override {
        super.setUp();
        // All three rates to exactly 0 AFTER market creation (the creation-time oracle probe
        // already ran against the +5% defaults). baseRate == 0 does NOT trip the E512 gate.
        referenceRateOracle.setValue(0);
        baseSwapRateOracle.setValue(0);
        riskPremiumOracle.setValue(0);
    }

    /// @notice Full lifecycle on the BUY_FIXED market at 0% across the board.
    function test_zeroRates_buyFixed_fullLifecycle() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        (, uint256 notionalAmount, , bool settledAfterBuy) = _getSwapState(swapId);
        assertEq(notionalAmount, NOTIONAL, "BUY_FIXED swap should open at 0% rates");
        assertEq(settledAfterBuy, false, "fresh swap is unsettled");

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId); // post-expiry snapshot (avoids E450)

        _settleSwap(swapId);
        (, , , bool settled) = _getSwapState(swapId);
        assertEq(settled, true, "BUY_FIXED swap should settle at 0% rates");
    }

    /// @notice Full lifecycle on the BUY_FLOATING market at 0% across the board.
    function test_zeroRates_buyFloating_fullLifecycle() public {
        _supplyCollateral(lp1, floatingMarketId, LP_AMOUNT);

        bytes32 swapId = _buySwap(buyer1, floatingMarketId, NOTIONAL);
        (, uint256 notionalAmount, , bool settledAfterBuy) = _getSwapState(swapId);
        assertEq(notionalAmount, NOTIONAL, "BUY_FLOATING swap should open at 0% rates");
        assertEq(settledAfterBuy, false, "fresh swap is unsettled");

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(floatingMarketId);

        _settleSwap(swapId);
        (, , , bool settled) = _getSwapState(swapId);
        assertEq(settled, true, "BUY_FLOATING swap should settle at 0% rates");
    }

    /// @notice Pure-math checks at the 0% boundary.
    function test_zeroRates_formulaBoundaries() public pure {
        // A 0% rate is floored to MIN_RATE in every rate-in-denominator calc → no div-by-zero.
        assertEq(SwapFormulas.effectiveRate(0), SwapFormulas.MIN_RATE, "effectiveRate(0) floors to MIN_RATE");

        // A 0% rate with no fees produces a zero payment — no revert, just zero.
        int256 payment = SwapFormulas.calculateSwapPayment(NOTIONAL, 0, DEFAULT_SWAP_TERM, 0, 0);
        assertEq(payment, int256(0), "calculateSwapPayment at 0% with no fees is 0");

        // Index accrual at 0% leaves the index unchanged (multiplier == WAD).
        uint256 idx = SwapFormulas.calculateNewRateIndex(1e27, 0, DEFAULT_SWAP_TERM);
        assertEq(idx, 1e27, "calculateNewRateIndex at 0% is flat");

        // Deriving a rate from an unchanged index returns exactly 0.
        int256 derived = SwapFormulas.deriveRateFromIndex(1e27, 1e27, DEFAULT_SWAP_TERM, Types.RateConvention.Cumulative);
        assertEq(derived, int256(0), "deriveRateFromIndex over a flat index is 0");
    }
}
