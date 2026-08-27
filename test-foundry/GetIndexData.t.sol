// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/lib/RateIndexLib.sol";
import "../contracts/lib/SwapFormulas.sol";
import "../contracts/interfaces/Types.sol";
import "./mocks/MockOracle.sol";
import "./base/BaseTest.sol";

/// @notice Harness that exposes RateIndexLib.getIndexData for direct testing
contract GetIndexDataHarness {
    using RateIndexLib for RateIndexLib.RateIndex;

    RateIndexLib.RateIndex internal rateIndex;

    function initialize(address oracle, Types.RateConvention convention) external {
        rateIndex.initialize(oracle, convention);
    }

    function update(address oracle) external returns (uint256) {
        return rateIndex.update(oracle);
    }

    function getIndexData(
        address oracle
    ) external view returns (uint256 currentIndex, uint256 lastUpdate, Types.RateConvention convention, int256 crt) {
        return rateIndex.getIndexData(oracle);
    }

    function getIndex(address oracle) external view returns (uint256) {
        return rateIndex.getIndex(oracle);
    }
}

// ═══════════════════════════════════════════════════════════════════════════
//  Unit tests — library-level via harness
// ═══════════════════════════════════════════════════════════════════════════

/// @title GetIndexDataLibTest
/// @notice Tests RateIndexLib.getIndexData across all three conventions
contract GetIndexDataLibTest is Test {
    GetIndexDataHarness public harness;
    MockOracle public oracle;

    uint256 constant INITIAL_INDEX = 1e27;
    uint256 constant WAD = 1e18;
    uint256 constant SECONDS_IN_YEAR = 31536000;

    function setUp() public {
        harness = new GetIndexDataHarness();
        oracle = new MockOracle();
        oracle.setValue(0.05e18); // 5% rate
        vm.warp(1000);
    }

    // ── Uninitialized oracle ────────────────────────────────────────────

    function test_uninitializedOracle_returnsAllZeros() public view {
        (uint256 currentIndex, uint256 lastUpdate, Types.RateConvention convention, int256 crt) =
            harness.getIndexData(address(oracle));

        assertEq(currentIndex, 0, "index should be 0");
        assertEq(lastUpdate, 0, "lastUpdate should be 0");
        assertEq(uint8(convention), uint8(Types.RateConvention.Cumulative), "default enum is 0 (Cumulative)");
        assertEq(crt, 0, "crt should be 0");
    }

    // ── After initialize: Cumulative ────────────────────────────────────

    function test_afterInit_cumulative() public {
        harness.initialize(address(oracle), Types.RateConvention.Cumulative);

        (uint256 currentIndex, uint256 lastUpdate, Types.RateConvention convention, int256 crt) =
            harness.getIndexData(address(oracle));

        // MockOracle.getCumulativeIndex() auto-projects from anchor (1e27 at deploy time)
        assertTrue(currentIndex > 0, "index should be non-zero");
        assertEq(lastUpdate, 1000, "lastUpdate should be block.timestamp");
        assertEq(uint8(convention), uint8(Types.RateConvention.Cumulative), "convention should be Cumulative");
        assertEq(crt, 0, "crt should be 0 for Cumulative");
    }

    // ── After initialize: SpotRate ──────────────────────────────────────

    function test_afterInit_spotRate() public {
        harness.initialize(address(oracle), Types.RateConvention.SpotRate);

        (uint256 currentIndex, uint256 lastUpdate, Types.RateConvention convention, int256 crt) =
            harness.getIndexData(address(oracle));

        assertEq(currentIndex, INITIAL_INDEX, "index should be INITIAL_INDEX");
        assertEq(lastUpdate, 1000, "lastUpdate should be block.timestamp");
        assertEq(uint8(convention), uint8(Types.RateConvention.SpotRate), "convention should be SpotRate");
        assertEq(crt, 0, "crt should be 0 at initialization");
    }

    // ── After initialize: SpotCompoundRate ──────────────────────────────

    function test_afterInit_spotCompoundRate() public {
        harness.initialize(address(oracle), Types.RateConvention.SpotCompoundRate);

        (uint256 currentIndex, uint256 lastUpdate, Types.RateConvention convention, int256 crt) =
            harness.getIndexData(address(oracle));

        assertEq(currentIndex, INITIAL_INDEX, "index should be INITIAL_INDEX");
        assertEq(lastUpdate, 1000, "lastUpdate should be block.timestamp");
        assertEq(uint8(convention), uint8(Types.RateConvention.SpotCompoundRate), "convention should be SpotCompoundRate");
        assertEq(crt, 0, "crt should be 0 at initialization");
    }

    // ── After one update: SpotRate ──────────────────────────────────────

    function test_afterOneUpdate_spotRate() public {
        harness.initialize(address(oracle), Types.RateConvention.SpotRate);

        vm.warp(1000 + SECONDS_IN_YEAR); // advance 1 year
        harness.update(address(oracle));

        (uint256 currentIndex, uint256 lastUpdate, Types.RateConvention convention, int256 crt) =
            harness.getIndexData(address(oracle));

        // 5% for 1 year via simple interest: index = 1e27 * (1 + 0.05) = 1.05e27
        assertEq(currentIndex, 1.05e27, "index should reflect 5% simple interest for 1 year");
        assertEq(lastUpdate, 1000 + SECONDS_IN_YEAR, "lastUpdate should be current timestamp");
        assertEq(uint8(convention), uint8(Types.RateConvention.SpotRate), "convention unchanged");
        // CRT = rate * elapsed = 0.05e18 * SECONDS_IN_YEAR
        int256 expectedCrt = 0.05e18 * int256(SECONDS_IN_YEAR);
        assertEq(crt, expectedCrt, "crt should equal rate * elapsed");
    }

    // ── After one update: SpotCompoundRate ──────────────────────────────

    function test_afterOneUpdate_spotCompoundRate() public {
        harness.initialize(address(oracle), Types.RateConvention.SpotCompoundRate);

        vm.warp(1000 + SECONDS_IN_YEAR);
        harness.update(address(oracle));

        (uint256 currentIndex, uint256 lastUpdate, Types.RateConvention convention, int256 crt) =
            harness.getIndexData(address(oracle));

        // exp(0.05) ~= 1.051271096376024 → index ~= 1.051271096376024e27
        assertApproxEqAbs(currentIndex, 1_051271096376024000e9, 1e18, "compound index for 5% 1yr");
        assertTrue(currentIndex > 1.05e27, "compound should exceed simple interest");
        assertEq(lastUpdate, 1000 + SECONDS_IN_YEAR, "lastUpdate should be current timestamp");
        assertEq(uint8(convention), uint8(Types.RateConvention.SpotCompoundRate), "convention unchanged");
        // CRT is identical to SpotRate (only derivation differs)
        int256 expectedCrt = 0.05e18 * int256(SECONDS_IN_YEAR);
        assertEq(crt, expectedCrt, "crt should match SpotRate accumulation");
    }

    // ── After one update: Cumulative ────────────────────────────────────

    function test_afterOneUpdate_cumulative_crtStaysZero() public {
        harness.initialize(address(oracle), Types.RateConvention.Cumulative);

        vm.warp(1000 + SECONDS_IN_YEAR);
        harness.update(address(oracle));

        (, , , int256 crt) = harness.getIndexData(address(oracle));

        assertEq(crt, 0, "crt must stay 0 for Cumulative convention");
    }

    // ── Multiple updates: CRT accumulates additively ────────────────────

    function test_multipleUpdates_crtAccumulates() public {
        harness.initialize(address(oracle), Types.RateConvention.SpotRate);

        // Update 1: advance 100s at 5%
        vm.warp(1100);
        harness.update(address(oracle));

        // Update 2: change rate to 10%, advance another 200s
        oracle.setValue(0.10e18);
        vm.warp(1300);
        harness.update(address(oracle));

        (uint256 currentIndex, uint256 lastUpdate, , int256 crt) = harness.getIndexData(address(oracle));

        // CRT = 0.05e18 * 100 + 0.10e18 * 200
        int256 expectedCrt = 0.05e18 * 100 + 0.10e18 * 200;
        assertEq(crt, expectedCrt, "crt should accumulate across updates with different rates");
        assertEq(lastUpdate, 1300, "lastUpdate should be latest timestamp");
        assertTrue(currentIndex > INITIAL_INDEX, "index should have grown");
    }

    // ── getIndexData matches individual getters ─────────────────────────

    function test_matchesIndividualGetters() public {
        harness.initialize(address(oracle), Types.RateConvention.SpotRate);

        vm.warp(1500);
        harness.update(address(oracle));

        (uint256 currentIndex, , , ) = harness.getIndexData(address(oracle));
        uint256 indexDirect = harness.getIndex(address(oracle));

        assertEq(currentIndex, indexDirect, "getIndexData index should match getIndex");
    }
}

// ═══════════════════════════════════════════════════════════════════════════
//  Integration tests — SwapCore.getOracleIndexData
// ═══════════════════════════════════════════════════════════════════════════

/// @title GetOracleIndexDataIntegrationTest
/// @notice Tests the external getOracleIndexData wrapper on SwapCore
contract GetOracleIndexDataIntegrationTest is BaseTest {

    // ── After market creation ───────────────────────────────────────────

    function test_afterMarketCreation_returnsCumulativeData() public view {
        (uint256 currentIndex, uint256 lastUpdate, Types.RateConvention convention, int256 crt) =
            swapCore.getOracleIndexData(address(referenceRateOracle));

        assertTrue(currentIndex > 0, "index should be non-zero after market creation");
        assertEq(lastUpdate, block.timestamp, "lastUpdate should be deployment timestamp");
        assertEq(uint8(convention), uint8(Types.RateConvention.Cumulative), "should be Cumulative (BaseTest default)");
        assertEq(crt, 0, "crt should be 0 for Cumulative convention");
    }

    // ── Unregistered oracle returns zeros ────────────────────────────────

    function test_unregisteredOracle_returnsZeros() public {
        address fakeOracle = makeAddr("fakeOracle");

        (uint256 currentIndex, uint256 lastUpdate, Types.RateConvention convention, int256 crt) =
            swapCore.getOracleIndexData(fakeOracle);

        assertEq(currentIndex, 0, "index should be 0");
        assertEq(lastUpdate, 0, "lastUpdate should be 0");
        assertEq(uint8(convention), uint8(Types.RateConvention.Cumulative), "default enum is 0");
        assertEq(crt, 0, "crt should be 0");
    }

    // ── After updateMarketRateIndex ─────────────────────────────────────

    function test_afterUpdateMarketRateIndex_indexAdvances() public {
        // Capture initial state
        (uint256 indexBefore, uint256 lastUpdateBefore, , ) =
            swapCore.getOracleIndexData(address(referenceRateOracle));

        // Advance time
        _advanceTime(3600); // 1 hour

        // Update via the public function
        swapCore.updateMarketRateIndex(fixedMarketId);

        (uint256 indexAfter, uint256 lastUpdateAfter, Types.RateConvention convention, int256 crt) =
            swapCore.getOracleIndexData(address(referenceRateOracle));

        assertTrue(indexAfter > indexBefore, "index should increase with positive rate");
        assertEq(lastUpdateAfter, lastUpdateBefore + 3600, "lastUpdate should advance by 1 hour");
        assertEq(uint8(convention), uint8(Types.RateConvention.Cumulative), "convention unchanged");
        assertEq(crt, 0, "crt stays 0 for Cumulative");
    }

    // ── Rate change reflected in subsequent update ──────────────────────

    function test_rateChange_reflectedInIndex() public {
        // First update at 5% (default rate)
        _advanceTime(3600);
        swapCore.updateMarketRateIndex(fixedMarketId);
        (uint256 indexAt5pct, , , ) = swapCore.getOracleIndexData(address(referenceRateOracle));

        // Change rate to 20% and update again
        _setOracleRate(referenceRateOracle, 0.20e18);
        _advanceTime(3600);
        swapCore.updateMarketRateIndex(fixedMarketId);
        (uint256 indexAt20pct, , , ) = swapCore.getOracleIndexData(address(referenceRateOracle));

        // Growth at 20% should be larger than growth at 5% over the same interval
        // indexAt5pct already includes initial → 5% growth for 1hr
        // indexAt20pct includes initial → 5% for 1hr → 20% for 1hr
        assertTrue(indexAt20pct > indexAt5pct, "higher rate should produce higher index");
    }
}
