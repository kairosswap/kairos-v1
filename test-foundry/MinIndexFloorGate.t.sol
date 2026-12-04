// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title MinIndexFloorGateTest
/// @notice Verifies the `if (oracleIndex <= MIN_INDEX) revert E728` gate in buySwap.
///         Without the gate, a swap entered during a deeply-negative-rate floor period would
///         store entryFloatingIndex at MIN_INDEX (1e6 vs INITIAL_INDEX 1e27). On recovery,
///         deriveRateFromIndex would compute a corrupted rate (closingIdx/entryIdx ≈ 1e21),
///         allowing an attacker to extract ~poolBacking per swap. The gate refuses entry.
contract MinIndexFloorGateTest is BaseTest {
    MockOracle public spotRefOracle;
    bytes32 public spotFixedMarketId;
    bytes32 public spotFloatingMarketId;

    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;

    function setUp() public override {
        super.setUp();

        // Separate oracle for SpotRate (the existing referenceRateOracle is initialized as Cumulative)
        spotRefOracle = new MockOracle();
        spotRefOracle.setValue(DEFAULT_REF_RATE); // start at +5%

        (spotFixedMarketId, spotFloatingMarketId) = swapCore.createMarket(
            address(spotRefOracle),
            address(floatingBaseSwapRateOracle), // fixedBaseSwapRateOracle (un-attested: Spot slots forbid the compounded attestation)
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
            false,
            1,
            Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        _supplyCollateral(lp1, spotFixedMarketId, LP_AMOUNT);
        _supplyCollateral(lp1, spotFloatingMarketId, LP_AMOUNT);
    }

    /// @notice Drive the SpotRate oracle index to MIN_INDEX via sustained -100% rate, then
    ///         verify buySwap reverts with E728 instead of opening a corrupted-entry swap.
    function test_buySwap_revertsWhenOracleIndexAtFloor() public {
        // Step 1: set rate deeply negative. -100%/yr means CRT decreases by wadYear per year.
        spotRefOracle.setValue(-int256(WAD)); // -100%

        // Step 2: warp ~1.5 years to drive CRT well past -wadYear (the floor threshold).
        // After this, indexFromCumulativeRateTime(crt) returns MIN_INDEX (the multiplier is ≤ 0).
        _advanceTime((SECONDS_IN_YEAR * 3) / 2);

        // Step 3: trigger an index update so storage reflects the floored value.
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        // Sanity: the stored index should now equal MIN_INDEX.
        (uint256 storedIndex, , , ) = swapCore.getOracleIndexData(address(spotRefOracle));
        assertEq(storedIndex, SwapFormulas.MIN_INDEX, "oracle index should have floored at MIN_INDEX");

        // Step 4: buySwap must revert. Without the gate, this would create a swap with
        // entryFloatingIndex = MIN_INDEX, setting up the recovery-amplification exploit.
        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E728.selector);
        swapCore.buySwap(spotFixedMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
    }

    /// @notice The same gate must also fire on the BUY_FLOATING side of the market pair.
    function test_buySwap_revertsOnFloatingMarketWhenFloored() public {
        spotRefOracle.setValue(-int256(WAD));
        _advanceTime((SECONDS_IN_YEAR * 3) / 2);
        swapCore.updateMarketRateIndex(spotFloatingMarketId);

        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E728.selector);
        swapCore.buySwap(spotFloatingMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
    }

    /// @notice Once the rate recovers and the index moves above MIN_INDEX, buySwap works again.
    ///         Confirms the gate is a temporary block, not a permanent freeze.
    function test_buySwap_succeedsAfterIndexRecoversAboveFloor() public {
        // Floor the index
        spotRefOracle.setValue(-int256(WAD));
        _advanceTime((SECONDS_IN_YEAR * 3) / 2);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        // Verify it is floored
        (uint256 floored, , , ) = swapCore.getOracleIndexData(address(spotRefOracle));
        assertEq(floored, SwapFormulas.MIN_INDEX, "precondition: index floored");

        // Recover: positive rate for a long enough period to push CRT back above -wadYear,
        // i.e. above the floor threshold. We need the *cumulative* CRT to recover.
        // Currently CRT ≈ -1.5 × wadYear. To get above 0 — i.e. above-floor index — we need
        // to add at least 1.5 × wadYear, e.g. 100% rate for 1.5 years.
        spotRefOracle.setValue(int256(WAD)); // +100%
        _advanceTime(SECONDS_IN_YEAR * 2); // 200% accrual gets CRT solidly positive
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        (uint256 recovered, , , ) = swapCore.getOracleIndexData(address(spotRefOracle));
        assertGt(recovered, SwapFormulas.MIN_INDEX, "index should have recovered above floor");

        // buySwap should now succeed.
        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        bytes32 swapId = swapCore.buySwap(spotFixedMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
        assertTrue(swapId != bytes32(0), "buySwap should succeed after recovery");
    }

    /// @notice Sanity: under healthy oracle conditions (index well above floor), buySwap is unaffected.
    function test_buySwap_unaffectedWhenIndexHealthy() public {
        // Healthy index: positive rate for 1 month (no flooring possible)
        _advanceTime(30 days);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        bytes32 swapId = swapCore.buySwap(spotFixedMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
        assertTrue(swapId != bytes32(0), "buySwap should succeed when index is healthy");
    }

    // ── supplyCollateral gate coverage ──────────────────────────────────

    /// @notice supplyCollateral must also revert with E728 when oracle is floored.
    ///         Closes the BUY_FLOATING dilution attack (depressed sharePrice → excess shares
    ///         minted → withdraw on recovery for profit at existing LPs' expense).
    function test_supplyCollateral_revertsWhenOracleIndexAtFloor() public {
        // Floor the oracle
        spotRefOracle.setValue(-int256(WAD));
        _advanceTime((SECONDS_IN_YEAR * 3) / 2);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        // Sanity: index is at floor
        (uint256 storedIndex, , , ) = swapCore.getOracleIndexData(address(spotRefOracle));
        assertEq(storedIndex, SwapFormulas.MIN_INDEX, "precondition: index floored");

        // Attempt to deposit on BUY_FLOATING side (the dilution-favorable direction) → expect revert
        _mintAndApprove(lp2, LP_AMOUNT);
        vm.prank(lp2);
        vm.expectRevert(Errors.E728.selector);
        swapCore.supplyCollateral(spotFloatingMarketId, LP_AMOUNT, lp2, 0);
    }

    /// @notice The BUY_FIXED side is gated identically — attacker can't supply at inflated
    ///         sharePrice either. Both sides of the market pair share the same oracle, so the
    ///         gate applies uniformly.
    function test_supplyCollateral_revertsOnFixedSideToo() public {
        spotRefOracle.setValue(-int256(WAD));
        _advanceTime((SECONDS_IN_YEAR * 3) / 2);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        _mintAndApprove(lp2, LP_AMOUNT);
        vm.prank(lp2);
        vm.expectRevert(Errors.E728.selector);
        swapCore.supplyCollateral(spotFixedMarketId, LP_AMOUNT, lp2, 0);
    }

    /// @notice After recovery above floor, supplyCollateral succeeds again. The gate is
    ///         a temporary block, not a permanent freeze on LP deposits.
    function test_supplyCollateral_succeedsAfterIndexRecoversAboveFloor() public {
        // Floor
        spotRefOracle.setValue(-int256(WAD));
        _advanceTime((SECONDS_IN_YEAR * 3) / 2);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        // Recover
        spotRefOracle.setValue(int256(WAD));
        _advanceTime(SECONDS_IN_YEAR * 2);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        (uint256 recovered, , , ) = swapCore.getOracleIndexData(address(spotRefOracle));
        assertGt(recovered, SwapFormulas.MIN_INDEX, "index should have recovered above floor");

        // Deposit should succeed
        uint256 sharesBefore = swapCore.getLpShares(spotFixedMarketId, lp2);
        _mintAndApprove(lp2, LP_AMOUNT);
        vm.prank(lp2);
        swapCore.supplyCollateral(spotFixedMarketId, LP_AMOUNT, lp2, 0);
        uint256 sharesAfter = swapCore.getLpShares(spotFixedMarketId, lp2);
        assertGt(sharesAfter, sharesBefore, "lp2 should have minted shares post-recovery");
    }

    /// @notice Sanity: under healthy oracle conditions, supplyCollateral is unaffected.
    function test_supplyCollateral_unaffectedWhenIndexHealthy() public {
        _advanceTime(30 days);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        _mintAndApprove(lp2, LP_AMOUNT);
        vm.prank(lp2);
        swapCore.supplyCollateral(spotFixedMarketId, LP_AMOUNT, lp2, 0);
        assertGt(swapCore.getLpShares(spotFixedMarketId, lp2), 0, "lp2 should have shares");
    }
}
