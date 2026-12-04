// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title SpotCompoundRateConventionTest
/// @notice Integration tests for the SpotCompoundRate convention (continuous compounding via additive CRT)
contract SpotCompoundRateConventionTest is BaseTest {
    // Separate oracle for SpotCompoundRate (can't reuse referenceRateOracle — already initialized as Cumulative)
    MockOracle public compoundRefOracle;
    // Separate oracle for SpotRate comparison tests
    MockOracle public spotRefOracle;

    bytes32 public compoundFixedMarketId;
    bytes32 public compoundFloatingMarketId;
    bytes32 public spotFixedMarketId;
    bytes32 public spotFloatingMarketId;

    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;
    uint256 constant INITIAL_INDEX = 1e27;
    uint256 constant MIN_INDEX = 1e6;

    function setUp() public override {
        super.setUp();

        // Deploy separate oracles
        compoundRefOracle = new MockOracle();
        compoundRefOracle.setValue(DEFAULT_REF_RATE); // 5%

        spotRefOracle = new MockOracle();
        spotRefOracle.setValue(DEFAULT_REF_RATE); // 5%

        // Create SpotCompoundRate market pair
        (compoundFixedMarketId, compoundFloatingMarketId) = swapCore.createMarket(
            address(compoundRefOracle),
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
            false, // lpWhitelistEnabled
            1, // minCollateral
            Types.RateConvention.SpotCompoundRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Create SpotRate market pair (for comparison tests)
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

        // Fund LPs
        _supplyCollateral(lp1, compoundFixedMarketId, LP_AMOUNT);
        _supplyCollateral(lp1, compoundFloatingMarketId, LP_AMOUNT);
        _supplyCollateral(lp1, spotFixedMarketId, LP_AMOUNT);
        _supplyCollateral(lp1, spotFloatingMarketId, LP_AMOUNT);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
    }

    // ── Initialization ───────────────────────────────────────────────

    function test_spotCompound_initialization() public {
        bytes32 swapId = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);

        (,,,,,,,,, uint256 entryFloatingIndex,,,,) = swapCore.swapPositions(swapId);
        assertEq(entryFloatingIndex, INITIAL_INDEX, "SpotCompoundRate should start at INITIAL_INDEX (1e27)");

        uint256 sharePrice = swapCore.getPoolSharePrice(compoundFixedMarketId);
        assertTrue(sharePrice > 0, "share price should be positive");
    }

    // ── Exponential accumulation ─────────────────────────────────────

    function test_spotCompound_exponentialAccumulation() public {
        // 5% rate for 1 year should produce index ≈ INITIAL_INDEX * exp(0.05) ≈ 1.05127e27
        // NOT 1.05e27 like SpotRate (simple interest)
        vm.warp(block.timestamp + SECONDS_IN_YEAR);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        bytes32 swapId = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 entryFloatingIndex,,,,) = swapCore.swapPositions(swapId);

        // exp(0.05) ≈ 1.051271096376024
        uint256 expectedIndex = 1_051271096376024000e9;
        assertApproxEqAbs(entryFloatingIndex, expectedIndex, 1e18, "5% compound for 1 year");

        // Must NOT equal simple interest result
        assertTrue(entryFloatingIndex != 1.05e27, "compound should differ from simple interest");
    }

    function test_spotCompound_higherThanSimpleInterest() public {
        // Same rate, same period — compound should produce higher index for positive rates
        vm.warp(block.timestamp + SECONDS_IN_YEAR);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);
        swapCore.updateMarketRateIndex(spotFixedMarketId);

        bytes32 compoundSwap = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);
        bytes32 spotSwap = _buySwap(buyer2, spotFixedMarketId, NOTIONAL);

        (,,,,,,,,, uint256 compoundIndex,,,,) = swapCore.swapPositions(compoundSwap);
        (,,,,,,,,, uint256 spotIndex,,,,) = swapCore.swapPositions(spotSwap);

        assertTrue(compoundIndex > spotIndex, "compound > simple for positive rates");
    }

    // ── Frequency independence ───────────────────────────────────────

    function test_spotCompound_frequencyIndependence() public {
        // Scenario A: single update after 1 year
        uint256 snap = vm.snapshotState();

        vm.warp(block.timestamp + SECONDS_IN_YEAR);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);
        bytes32 swapA = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 indexA,,,,) = swapCore.swapPositions(swapA);

        // Scenario B: 365 daily updates
        vm.revertToState(snap);

        for (uint256 i = 0; i < 365; i++) {
            vm.warp(vm.getBlockTimestamp() + 86400);
            swapCore.updateMarketRateIndex(compoundFixedMarketId);
        }
        bytes32 swapB = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 indexB,,,,) = swapCore.swapPositions(swapB);

        assertEq(indexA, indexB, "compound must be frequency-independent (additive CRT)");
    }

    // ── Negative rates ───────────────────────────────────────────────

    function test_spotCompound_negativeRate() public {
        // -10% for 1 year → index = I₀ * exp(-0.1) ≈ 0.9048e27
        compoundRefOracle.setValue(-0.10e18);

        vm.warp(block.timestamp + SECONDS_IN_YEAR);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        bytes32 swapId = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 index1,,,,) = swapCore.swapPositions(swapId);

        uint256 expectedIndex = 904837418035959500e9; // exp(-0.1) * 1e27
        assertApproxEqAbs(index1, expectedIndex, 1e18, "-10% compound for 1 year");
    }

    function test_spotCompound_extremeNegativeRate_stillAboveMinIndex() public {
        // -200% for 1 year: exp(-2) ≈ 0.1353 → index ≈ 0.1353e27
        // Unlike SpotRate which clamps at MIN_INDEX for -200%, compound gives positive result
        compoundRefOracle.setValue(-2.0e18);

        vm.warp(block.timestamp + SECONDS_IN_YEAR);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        bytes32 swapId = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 entryFloatingIndex,,,,) = swapCore.swapPositions(swapId);

        // exp(-2) ≈ 0.135335283e18
        uint256 expectedIndex = 135335283236612691e9;
        assertApproxEqAbs(entryFloatingIndex, expectedIndex, 1e18, "-200% compound still above MIN_INDEX");
        assertTrue(entryFloatingIndex > MIN_INDEX, "should be well above MIN_INDEX");
    }

    function test_spotCompound_veryExtremeNegativeRate_clampsAtMinIndex() public {
        // Rate so extreme that exp() → 0 → MIN_INDEX
        // -4200% for 1 year → exponent = -42 → below expWad lower bound → 0
        compoundRefOracle.setValue(-42.0e18);

        vm.warp(block.timestamp + SECONDS_IN_YEAR);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        // Verify the index did floor at MIN_INDEX
        (uint256 storedIndex, , , ) = swapCore.getOracleIndexData(address(compoundRefOracle));
        assertEq(storedIndex, MIN_INDEX, "extreme negative should clamp oracle index at MIN_INDEX");

        // Buy swap must now revert with E728 — the floor gate refuses entry to prevent the
        // recovery-amplification exploit (see MinIndexFloorGate.t.sol for full coverage).
        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E728.selector);
        swapCore.buySwap(compoundFixedMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
    }

    // ── Rate change mid-period ───────────────────────────────────────

    function test_spotCompound_rateChangeMidPeriod() public {
        // 5% for 6 months, then 10% for 6 months
        // CRT = 0.05e18 * halfYear + 0.10e18 * halfYear = 0.075e18 * year
        // index = I₀ * exp(0.075) ≈ 1.07789e27
        uint256 halfYear = SECONDS_IN_YEAR / 2;

        vm.warp(block.timestamp + halfYear);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        compoundRefOracle.setValue(0.10e18);

        vm.warp(block.timestamp + halfYear);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        bytes32 swapId = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 entryFloatingIndex,,,,) = swapCore.swapPositions(swapId);

        // exp(0.075) ≈ 1.077884150
        uint256 expectedIndex = 1_077884150382924000e9;
        assertApproxEqAbs(entryFloatingIndex, expectedIndex, 1e18, "5%+10% compound mid-period");
    }

    // ── Convention guards ────────────────────────────────────────────

    function test_spotCompound_conventionMismatchReverts() public {
        // referenceRateOracle is already initialized as Cumulative by BaseTest
        vm.expectRevert(Errors.E607.selector);
        swapCore.createMarket(
            address(referenceRateOracle),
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
            Types.RateConvention.SpotCompoundRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function test_spotCompound_conventionMismatchWithSpotRate() public {
        // spotRefOracle is already initialized as SpotRate
        vm.expectRevert(Errors.E607.selector);
        swapCore.createMarket(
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
            Types.RateConvention.SpotCompoundRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    // ── Full swap lifecycle ──────────────────────────────────────────

    function test_spotCompound_fullSwapLifecycle() public {
        bytes32 swapId = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);

        // Advance past expiry and create snapshots
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM / 2);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        vm.warp(block.timestamp + DEFAULT_SWAP_TERM / 2 + 1);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        // Settle
        _settleSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "swap should settle successfully");

        uint256 payout = swapCore.settlementPayouts(swapId);
        assertTrue(payout > 0, "settlement payout should be non-zero");
    }

    // ── Fresh index projection ───────────────────────────────────────

    function test_spotCompound_freshIndexProjection() public {
        bytes32 swapId = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);

        // Advance time but do NOT call updateMarketRateIndex
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM + 1);

        // getSwapNetAmount uses _getFreshIndex internally
        (uint256 netAmount,) = swapCore.getSwapNetAmount(swapId);
        assertTrue(netAmount > 0, "fresh index projection should produce non-zero net amount");
    }

    // ── Coexistence ──────────────────────────────────────────────────

    function test_spotCompound_coexistenceWithCumulativeAndSpotRate() public {
        // Buy swaps on all three convention types
        bytes32 cumulativeSwap = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        bytes32 spotSwap = _buySwap(buyer2, spotFixedMarketId, NOTIONAL);
        bytes32 compoundSwap = _buySwap(buyer3, compoundFixedMarketId, NOTIONAL);

        // Advance past expiry
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM + 1);

        // Update all market indices
        swapCore.updateMarketRateIndex(fixedMarketId);
        swapCore.updateMarketRateIndex(spotFixedMarketId);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        // Settle all
        _settleSwap(cumulativeSwap);
        _settleSwap(spotSwap);
        _settleSwap(compoundSwap);

        (, , , bool settled1) = _getSwapState(cumulativeSwap);
        (, , , bool settled2) = _getSwapState(spotSwap);
        (, , , bool settled3) = _getSwapState(compoundSwap);
        assertTrue(settled1, "Cumulative swap should settle");
        assertTrue(settled2, "SpotRate swap should settle");
        assertTrue(settled3, "SpotCompoundRate swap should settle");
    }

    // ── Zero elapsed ─────────────────────────────────────────────────

    function test_spotCompound_zeroElapsed() public {
        vm.warp(block.timestamp + 3600);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        bytes32 swap1 = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 index1,,,,) = swapCore.swapPositions(swap1);

        // Update again in same block
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        bytes32 swap2 = _buySwap(buyer2, compoundFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 index2,,,,) = swapCore.swapPositions(swap2);

        assertEq(index1, index2, "zero elapsed should return cached index");
    }

    // ── Expired swap view ────────────────────────────────────────────

    function test_spotCompound_getSwapNetAmount_expiredSwap_noRevert() public {
        bytes32 swapId = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);

        vm.warp(block.timestamp + DEFAULT_SWAP_TERM + 1);

        (uint256 netAmount,) = swapCore.getSwapNetAmount(swapId);
        assertTrue(netAmount > 0, "expired swap should return non-zero net");
    }

    function test_spotCompound_getSwapNetAmount_expiredSwap_withUpdate() public {
        bytes32 swapId = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);

        // Create mid-term snapshot
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM / 2);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        // Advance past expiry and update
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM / 2 + 1);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        (uint256 netAmount,) = swapCore.getSwapNetAmount(swapId);
        assertTrue(netAmount > 0, "should use interpolated expiry index");
    }

    // ── High rate stress ─────────────────────────────────────────────

    function test_spotCompound_highRate() public {
        // 100% rate for 1 year → exp(1.0) ≈ 2.718
        compoundRefOracle.setValue(1.0e18);

        vm.warp(block.timestamp + SECONDS_IN_YEAR);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);

        bytes32 swapId = _buySwap(buyer1, compoundFixedMarketId, NOTIONAL);
        (,,,,,,,,, uint256 entryFloatingIndex,,,,) = swapCore.swapPositions(swapId);

        // exp(1) ≈ 2.718281828
        uint256 expectedIndex = 2_718281828459045235e9;
        assertApproxEqAbs(entryFloatingIndex, expectedIndex, 1e18, "100% compound for 1 year");
    }
}
