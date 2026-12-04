// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title ZeroReferenceRateTest
/// @notice End-to-end proof that a sustained 0% reference rate is a valid, fully-handled
///         state across every RateConvention. A genuine 0% is economically valid (it sits
///         between the negative and positive rates the protocol already accepts), so it must:
///           1. not revert index updates (E606),
///           2. keep the floating index flat (true 0% accumulation — no drift),
///           3. derive a zero floating leg, and
///           4. settle both BUY_FIXED and BUY_FLOATING without an E450 stall.
///
///         The reference oracle's value-agnostic acceptance is what makes this work — the
///         creation probe and RateIndexLib only gate on `isValid`, never on the rate value
///         (see Utils.probeOraclesForMarketCreation / RateIndexLib.update). PythAdapter now
///         matches this contract (a fresh 0% print is valid — see PythAdapterRevertTest);
///         these tests pin the protocol-side behavior that adapter fix relies on.
contract ZeroReferenceRateTest is BaseTest {
    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;
    uint256 constant INITIAL_INDEX = 1e27;

    /// @notice Create a fresh BUY_FIXED/BUY_FLOATING pair on a 0%-reporting reference oracle
    ///         under `convention`, and fund the LP pool on both sides.
    function _createZeroRefMarket(
        MockOracle refOracle,
        Types.RateConvention convention
    ) internal returns (bytes32 fixedId, bytes32 floatingId) {
        // The attested-true fixed mock is only valid on Cumulative; Spot conventions forbid
        // the compounded attestation, so those pairs take the un-attested mock in both slots.
        address fixedBase = convention == Types.RateConvention.Cumulative
            ? address(baseSwapRateOracle)
            : address(floatingBaseSwapRateOracle);
        (fixedId, floatingId) = swapCore.createMarket(
            address(refOracle),
            fixedBase, // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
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
            false, // lpWhitelistEnabled
            1, // minCollateral
            convention,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
        _supplyCollateral(lp1, fixedId, LP_AMOUNT);
        _supplyCollateral(lp1, floatingId, LP_AMOUNT);
    }

    /// @notice Drive a full buy → expire → settle lifecycle at a flat 0% reference rate and
    ///         assert the four properties above. Shared by every convention so the only
    ///         difference under test is the index encoding.
    function _runZeroRefLifecycle(MockOracle refOracle, Types.RateConvention convention) internal {
        (bytes32 fixedId, bytes32 floatingId) = _createZeroRefMarket(refOracle, convention);

        // Buy on both sides. BUY_FLOATING exercises the `swapRate == 0` sentinel whose floating
        // leg is derived purely from the index ratio at settlement — the path most sensitive to 0%.
        bytes32 fixedSwap = _buySwap(buyer1, fixedId, NOTIONAL);
        bytes32 floatingSwap = _buySwap(buyer2, floatingId, NOTIONAL);

        // No accumulation has occurred yet → entry index is INITIAL_INDEX.
        (,,,,,,,,, uint256 entryIdxFixed,,,,) = swapCore.swapPositions(fixedSwap);
        (,,,,,,,,, uint256 entryIdxFloating,,,,) = swapCore.swapPositions(floatingSwap);
        assertEq(entryIdxFixed, INITIAL_INDEX, "fixed: entry index should be INITIAL_INDEX at 0%");
        assertEq(entryIdxFloating, INITIAL_INDEX, "floating: entry index should be INITIAL_INDEX at 0%");

        // (1) Permissionless index updates across the term must NOT revert at 0% (E606).
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM / 2);
        swapCore.updateMarketRateIndex(fixedId);
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM / 2 + 1);
        swapCore.updateMarketRateIndex(fixedId); // post-maturity snapshot needed for settlement

        // (2) Index stayed flat: a true 0% rate accumulates nothing under every convention.
        //     SpotRate: I₀·(wadYear+0)/wadYear = I₀. SpotCompound: I₀·exp(0) = I₀. Cumulative: flat projection.
        (uint256 storedIndex,,,) = swapCore.getOracleIndexData(address(refOracle));
        assertEq(storedIndex, INITIAL_INDEX, "0% reference rate must keep the index flat at INITIAL_INDEX");

        // (3)+(4) Both sides settle with no E450 / no E606. A flat index ⇒ entry == expiry ⇒ zero
        //         floating leg; settlement reduces to the fixed leg and completes cleanly.
        _settleSwap(fixedSwap);
        _settleSwap(floatingSwap);

        (,,, bool settledFixed) = _getSwapState(fixedSwap);
        (,,, bool settledFloating) = _getSwapState(floatingSwap);
        assertTrue(settledFixed, "BUY_FIXED must settle under a 0% reference rate");
        assertTrue(settledFloating, "BUY_FLOATING must settle under a 0% reference rate");
    }

    // ── SpotRate: instantaneous 0% → simple-interest CRT accrues 0 ───────────────────
    function test_zeroReferenceRate_spotRate() public {
        MockOracle refOracle = new MockOracle();
        refOracle.setValue(0); // 0% instantaneous rate
        _runZeroRefLifecycle(refOracle, Types.RateConvention.SpotRate);
    }

    // ── SpotCompoundRate: 0% → exp(0) = 1 (the lnWad(WAD)=0 branch) ──────────────────
    function test_zeroReferenceRate_spotCompoundRate() public {
        MockOracle refOracle = new MockOracle();
        refOracle.setValue(0); // 0% instantaneous rate
        _runZeroRefLifecycle(refOracle, Types.RateConvention.SpotCompoundRate);
    }

    // ── Cumulative: a flat reported index (no growth between snapshots) ──────────────
    function test_zeroReferenceRate_cumulative() public {
        MockOracle refOracle = new MockOracle();
        refOracle.setValue(0); // 0% → getCumulativeIndex projects flat at INITIAL_INDEX
        _runZeroRefLifecycle(refOracle, Types.RateConvention.Cumulative);
    }
}
