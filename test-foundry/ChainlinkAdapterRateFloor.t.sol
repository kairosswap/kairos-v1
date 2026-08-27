// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/oracles/adapters/ChainlinkAdapter.sol";

/// @notice Minimal Chainlink aggregator stand-in. Only `latestRoundData` and `decimals` are
///         exercised by ChainlinkAdapter.
contract MockAggregator {
    uint80 internal _roundId = 1;
    int256 internal _answer;
    uint256 internal _updatedAt;
    uint8 internal _decimals;

    constructor(uint8 dec) {
        _decimals = dec;
    }

    function setAnswer(int256 answer, uint256 updatedAt) external {
        _answer = answer;
        _updatedAt = updatedAt;
    }

    function decimals() external view returns (uint8) {
        return _decimals;
    }

    function description() external pure returns (string memory) {
        return "Mock Feed";
    }

    function version() external pure returns (uint256) {
        return 4;
    }

    function getRoundData(uint80) external view returns (uint80, int256, uint256, uint256, uint80) {
        return (_roundId, _answer, _updatedAt, _updatedAt, _roundId);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (_roundId, _answer, _updatedAt, _updatedAt, _roundId);
    }
}

/// @title ChainlinkAdapter — negative-rate floor (L-14)
/// @notice The `IRateOracle.getRate` precondition requires adapters backing a SpotRate or
///         SpotCompoundRate market to SATURATE readings below a feed-specific negative floor:
///         unbounded negative accrual pins the rate index at MIN_INDEX, where accrual below the
///         floor is silently dropped from the floating leg. The clamp must never reject — an
///         `isValid = false` would brick index updates (E606) for the whole low-rate regime.
contract ChainlinkAdapterRateFloorTest is Test {
    MockAggregator internal feed;

    uint256 internal constant MAX_AGE = 3600;
    uint256 internal constant NOW = 1_700_000_000;
    int256 internal constant NO_FLOOR = -1e27;
    int256 internal constant TEN_PCT_FLOOR = -0.1e18;

    function setUp() public {
        vm.warp(NOW);
        feed = new MockAggregator(8);
    }

    function _adapter(int256 minRateWad) internal returns (ChainlinkAdapter) {
        return new ChainlinkAdapter(address(feed), MAX_AGE, address(0), 0, minRateWad);
    }

    // ── Constructor bounds ────────────────────────────────────────────────

    function test_constructor_rejectsPositiveMinRate() public {
        // A positive floor would clamp legitimate low positive rates upward.
        vm.expectRevert("Invalid min rate");
        new ChainlinkAdapter(address(feed), MAX_AGE, address(0), 0, 1);
    }

    function test_constructor_rejectsMinRateBelowBound() public {
        // Below -MAX_RATE_WAD the floor could never bind before Utils' E725 magnitude gate.
        vm.expectRevert("Invalid min rate");
        new ChainlinkAdapter(address(feed), MAX_AGE, address(0), 0, NO_FLOOR - 1);
    }

    function test_constructor_acceptsZeroAndWidestFloors() public {
        assertEq(_adapter(0).minRateWad(), 0, "a 0 floor rejects all negative rates outright");
        assertEq(_adapter(NO_FLOOR).minRateWad(), NO_FLOOR, "the widest legal floor disables the clamp");
    }

    // ── Clamp behavior ────────────────────────────────────────────────────

    function test_belowFloorAnswer_saturatesAndStaysValid() public {
        ChainlinkAdapter adapter = _adapter(TEN_PCT_FLOOR);
        // 8-decimal feed: -500e8 raw scales to -500e18 wad = -50000%/yr.
        feed.setAnswer(-500e8, NOW);

        (int256 rate, bool isValid) = adapter.getRate();
        assertTrue(isValid, "a below-floor print must clamp, never invalidate; E606 would brick updates");
        assertEq(rate, TEN_PCT_FLOOR, "reading saturates at the configured floor");
    }

    function test_aboveFloorAnswer_passesThroughUnchanged() public {
        ChainlinkAdapter adapter = _adapter(TEN_PCT_FLOOR);
        // -0.01e8 raw -> -0.01e18 wad = -1%/yr, comfortably inside the floor.
        feed.setAnswer(-1e6, NOW);

        (int256 rate, bool isValid) = adapter.getRate();
        assertTrue(isValid, "in-range negative print stays valid");
        assertEq(rate, -1e16, "the floor does not disturb readings above it");
    }

    function test_positiveAnswer_isNeverTouchedByTheFloor() public {
        ChainlinkAdapter adapter = _adapter(TEN_PCT_FLOOR);
        feed.setAnswer(5e8, NOW); // 5e18 wad = 500%/yr

        (int256 rate, bool isValid) = adapter.getRate();
        assertTrue(isValid);
        assertEq(rate, 5e18, "positive readings are unaffected");
    }

    function test_widestFloor_preservesRawPassThrough() public {
        ChainlinkAdapter adapter = _adapter(NO_FLOOR);
        feed.setAnswer(-500e8, NOW);

        (int256 rate, ) = adapter.getRate();
        assertEq(rate, -500e18, "an unclamped adapter keeps the pre-L-14 pass-through behavior");
    }

    /// @dev The floor is applied to the SCALED reading, so it means the same thing regardless of
    ///      the feed's native decimals.
    function test_floorIsDecimalsIndependent() public {
        MockAggregator wideFeed = new MockAggregator(18);
        ChainlinkAdapter adapter = new ChainlinkAdapter(address(wideFeed), MAX_AGE, address(0), 0, TEN_PCT_FLOOR);
        wideFeed.setAnswer(-500e18, NOW);

        (int256 rate, bool isValid) = adapter.getRate();
        assertTrue(isValid);
        assertEq(rate, TEN_PCT_FLOOR, "same clamp on an 18-decimal feed");
    }

    // ── The clamp does not resurrect invalid states ───────────────────────

    function test_staleAnswer_stillInvalidDespiteFloor() public {
        ChainlinkAdapter adapter = _adapter(TEN_PCT_FLOOR);
        feed.setAnswer(-500e8, NOW - MAX_AGE - 1);

        (, bool isValid) = adapter.getRate();
        assertFalse(isValid, "the floor never rescues a stale round");
    }
}
