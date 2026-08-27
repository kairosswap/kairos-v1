// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "@pythnetwork/pyth-sdk-solidity/PythStructs.sol";
import "../contracts/oracles/adapters/PythAdapter.sol";

/// @notice Minimal Pyth stand-in. Only `getPriceNoOlderThan` is exercised by PythAdapter;
///         it can be configured to return an arbitrary price or to revert, mimicking a
///         missing or stale feed (real Pyth reverts in those cases).
contract MockPyth {
    PythStructs.Price internal _price;
    bool internal _shouldRevert;

    function setPrice(int64 price, uint64 conf, int32 expo, uint256 publishTime) external {
        _price = PythStructs.Price({ price: price, conf: conf, expo: expo, publishTime: publishTime });
        _shouldRevert = false;
    }

    function setShouldRevert(bool v) external {
        _shouldRevert = v;
    }

    function getPriceNoOlderThan(bytes32, uint256) external view returns (PythStructs.Price memory) {
        if (_shouldRevert) revert("PYTH: stale or missing price");
        return _price;
    }
}

/// @title PythAdapter — invalid-state handling (L-19)
/// @notice getRate() must report unusable oracle states as (0, false) per the IRateOracle
///         contract, never as a hard revert. Covers missing/stale feeds, malformed,
///         future-dated, stale and unscalable prices, plus the confidence gate
///         (pure-relative above the configured confDenominatorFloorWad — one percentage
///         point in these tests — and a fixed absolute tolerance at or below it, so
///         zero/low-rate regimes stay usable with normal-confidence prints).
///         Negative AND zero prices are valid signed rates and are passed through (saturated
///         at the configured `minRateWad`, never rejected) — freshness (publishTime) is what
///         distinguishes a real 0% print from Pyth's uninitialized zero-struct (see
///         ZeroReferenceRateTest for the end-to-end protocol behavior at 0%).
contract PythAdapterRevertTest is Test {
    MockPyth internal pyth;
    PythAdapter internal adapter;
    PythAdapter internal confAdapter;

    bytes32 internal constant PRICE_ID = bytes32(uint256(0xABCD));
    uint256 internal constant MAX_AGE = 3600;
    uint256 internal constant NOW = 1_700_000_000;
    /// @dev Recommended confidence-gate denominator floor: one percentage point.
    uint256 internal constant ONE_PCT_WAD = 1e16;
    /// @dev Negative-rate floor set to its widest legal value — the clamp can never bind, so the
    ///      pre-existing cases below keep exercising raw pass-through behavior.
    int256 internal constant NO_FLOOR = -1e27;
    /// @dev A binding floor for the clamp cases: -10%/yr in percentage-wad.
    int256 internal constant TEN_PCT_FLOOR = -0.1e18;

    function setUp() public {
        vm.warp(NOW);
        pyth = new MockPyth();
        adapter = new PythAdapter(address(pyth), PRICE_ID, MAX_AGE, "Pyth Rate Oracle", 0, ONE_PCT_WAD, NO_FLOOR);
        // Second adapter with a 5% confidence cap to exercise the confidence gate.
        confAdapter = new PythAdapter(address(pyth), PRICE_ID, MAX_AGE, "Pyth Rate Oracle", 500, ONE_PCT_WAD, NO_FLOOR);
    }

    // ── Constructor: confidence-ratio bound ──────────────────────────────

    function test_constructor_rejectsConfRatioAboveMax() public {
        // A ratio above 100% makes the confidence gate meaningless.
        vm.expectRevert("Invalid conf ratio");
        new PythAdapter(address(pyth), PRICE_ID, MAX_AGE, "Pyth Rate Oracle", 10_001, ONE_PCT_WAD, NO_FLOOR);
    }

    function test_constructor_acceptsConfRatioAtMax() public {
        PythAdapter a = new PythAdapter(address(pyth), PRICE_ID, MAX_AGE, "Pyth Rate Oracle", 10_000, ONE_PCT_WAD, NO_FLOOR);
        assertEq(a.maxConfRatioBps(), 10_000);
    }

    function test_constructor_acceptsZeroConfRatio() public {
        // 0 = confidence gate disabled; must remain valid.
        PythAdapter a = new PythAdapter(address(pyth), PRICE_ID, MAX_AGE, "Pyth Rate Oracle", 0, ONE_PCT_WAD, NO_FLOOR);
        assertEq(a.maxConfRatioBps(), 0);
    }

    // ── Constructor: confidence-floor bound ──────────────────────────────

    function test_constructor_rejectsTinyFloorWhenGateEnabled() public {
        // A floor below MIN_CONF_DENOMINATOR_FLOOR_WAD (10_000) would let the
        // integer-divided threshold truncate to zero, recreating the degenerate
        // reject-every-print-at-0% gate this floor exists to prevent.
        vm.expectRevert("Invalid conf floor");
        new PythAdapter(address(pyth), PRICE_ID, MAX_AGE, "Pyth Rate Oracle", 500, 9_999, NO_FLOOR);
        vm.expectRevert("Invalid conf floor");
        new PythAdapter(address(pyth), PRICE_ID, MAX_AGE, "Pyth Rate Oracle", 500, 0, NO_FLOOR);
    }

    function test_constructor_acceptsFloorAtMinWhenGateEnabled() public {
        PythAdapter a = new PythAdapter(address(pyth), PRICE_ID, MAX_AGE, "Pyth Rate Oracle", 500, 10_000, NO_FLOOR);
        assertEq(a.confDenominatorFloorWad(), 10_000);
    }

    function test_constructor_ignoresFloorWhenGateDisabled() public {
        // With the gate disabled the floor is inert, so even zero is accepted.
        PythAdapter a = new PythAdapter(address(pyth), PRICE_ID, MAX_AGE, "Pyth Rate Oracle", 0, 0, NO_FLOOR);
        assertEq(a.confDenominatorFloorWad(), 0);
    }

    // ── Constructor + behavior: negative-rate floor (L-14) ───────────────

    function test_constructor_rejectsPositiveMinRate() public {
        // A positive floor would clamp legitimate low positive rates upward.
        vm.expectRevert("Invalid min rate");
        new PythAdapter(address(pyth), PRICE_ID, MAX_AGE, "Pyth Rate Oracle", 0, ONE_PCT_WAD, 1);
    }

    function test_constructor_rejectsMinRateBelowBound() public {
        // Below -MAX_RATE_WAD the floor could never bind before Utils' E725 magnitude gate.
        vm.expectRevert("Invalid min rate");
        new PythAdapter(address(pyth), PRICE_ID, MAX_AGE, "Pyth Rate Oracle", 0, ONE_PCT_WAD, NO_FLOOR - 1);
    }

    function test_constructor_acceptsZeroMinRate() public {
        PythAdapter a = new PythAdapter(address(pyth), PRICE_ID, MAX_AGE, "Pyth Rate Oracle", 0, ONE_PCT_WAD, 0);
        assertEq(a.minRateWad(), 0);
    }

    function test_negativePriceBelowFloor_saturatesAndStaysValid() public {
        PythAdapter floored = new PythAdapter(
            address(pyth),
            PRICE_ID,
            MAX_AGE,
            "Pyth Rate Oracle",
            0,
            ONE_PCT_WAD,
            TEN_PCT_FLOOR
        );
        // scaleExponent = 16 + (-8) = 8, so the wad rate is price * 1e8.
        pyth.setPrice(-50_000_000_000, 0, -8, NOW); // -5e18 wad = -500%/yr, far below the floor
        (int256 rate, bool isValid) = floored.getRate();
        assertTrue(isValid, "a below-floor print must clamp, never invalidate; E606 would brick updates");
        assertEq(rate, TEN_PCT_FLOOR, "reading saturates at the configured floor");
    }

    function test_negativePriceAboveFloor_passesThroughUnchanged() public {
        PythAdapter floored = new PythAdapter(
            address(pyth),
            PRICE_ID,
            MAX_AGE,
            "Pyth Rate Oracle",
            0,
            ONE_PCT_WAD,
            TEN_PCT_FLOOR
        );
        // -1_000_000 * 1e8 = -1e14 wad = -0.01%/yr — well inside the floor.
        pyth.setPrice(-1_000_000, 0, -8, NOW);
        (int256 rate, bool isValid) = floored.getRate();
        assertTrue(isValid, "in-range negative print stays valid");
        assertEq(rate, -1_000_000 * 1e8, "the floor does not disturb readings above it");
    }

    // ── Healthy path ──────────────────────────────────────────────────────

    function test_validPrice_returnsRateAndValid() public {
        pyth.setPrice(5_000_000, 0, -8, NOW);
        (int256 rate, bool isValid) = adapter.getRate();
        assertTrue(isValid, "fresh in-range price should be valid");
        // scaleExponent = 16 + (-8) = 8 -> 5_000_000 * 1e8
        assertEq(rate, 5_000_000 * 1e8, "rate scaled to 16-decimal percentage wad");
    }

    // ── Missing / stale feed: getPriceNoOlderThan itself reverts ──────────

    function test_missingOrStaleFeed_returnsInvalid() public {
        pyth.setShouldRevert(true);
        (int256 rate, bool isValid) = adapter.getRate();
        assertEq(rate, 0, "reverting feed yields zero rate");
        assertFalse(isValid, "reverting feed reported as invalid");
    }

    // ── Zero price: a fresh 0% print is a VALID rate ──────────────────────
    // Rejecting it would brick RateIndexLib.update (E606) and stall buys, LP
    // deposits and settlement for as long as the external feed reports 0%.

    function test_zeroPrice_fresh_returnsValidZero() public {
        pyth.setPrice(0, 0, -8, NOW);
        (int256 rate, bool isValid) = adapter.getRate();
        assertTrue(isValid, "fresh 0% print must be valid");
        assertEq(rate, 0, "0% scales to a zero rate");
    }

    function test_zeroPrice_nonzeroConf_gateDisabled_returnsValidZero() public {
        // Real Pyth prints carry conf > 0; with the confidence gate disabled a fresh
        // zero print must still be accepted.
        pyth.setPrice(0, 300_000, -8, NOW);
        (int256 rate, bool isValid) = adapter.getRate();
        assertTrue(isValid, "fresh 0% print with gate disabled must be valid");
        assertEq(rate, 0, "0% scales to a zero rate");
    }

    function test_zeroPrice_confidenceGate_usesOnePercentFloor() public {
        // The gate denominator is floored at one percentage point, so the 5%-ratio
        // adapter tolerates conf up to 0.05pp at 0%. A live-feed 0% print with ordinary
        // small-but-nonzero confidence must pass — a pure conf/|rate| ratio would reject
        // every conf > 0 print and stall the market through a zero-rate regime.
        pyth.setPrice(0, 5_000, -8, NOW); // 0% ± 0.00005pp
        (int256 rate, bool isValid) = confAdapter.getRate();
        assertTrue(isValid, "0% with ordinary confidence must pass the floored gate");
        assertEq(rate, 0, "0% scales to a zero rate");

        // Exactly at the threshold passes (rejection is strict-greater)...
        pyth.setPrice(0, 5_000_000, -8, NOW); // 0% ± 0.05pp == 500bps of the 1pp floor
        (, isValid) = confAdapter.getRate();
        assertTrue(isValid, "0% print exactly at the confidence cap must pass");

        // ...while a genuinely wide 0% print is still rejected.
        pyth.setPrice(0, 6_000_000, -8, NOW); // 0% ± 0.06pp
        _assertInvalid(confAdapter);
    }

    function test_nearZeroRate_confidenceGate_usesOnePercentFloor() public {
        // ZIRP-style print: 0.05% ± 0.003pp. The pure conf/|rate| ratio is 6% > 5%, so a
        // purely relative gate would reject good data and brick markets for as long as a
        // low-rate regime lasts; the floored denominator accepts it.
        pyth.setPrice(5_000_000, 300_000, -8, NOW);
        (int256 rate, bool isValid) = confAdapter.getRate();
        assertTrue(isValid, "near-zero rate with ordinary confidence must pass the floored gate");
        assertEq(rate, 5_000_000 * 1e8, "rate scaled to 16-decimal percentage wad");

        // A wide print at a near-zero rate is still rejected (0.06pp > 0.05pp cap).
        pyth.setPrice(5_000_000, 6_000_000, -8, NOW);
        _assertInvalid(confAdapter);
    }

    function test_confFloor_isConfigurable() public {
        // Same 0% ± 0.06pp print: rejected under the 1pp floor (cap 0.05pp), accepted
        // once the floor is doubled (cap 0.1pp).
        pyth.setPrice(0, 6_000_000, -8, NOW);
        _assertInvalid(confAdapter);
        PythAdapter wider = new PythAdapter(address(pyth), PRICE_ID, MAX_AGE, "Pyth Rate Oracle", 500, 2 * ONE_PCT_WAD, NO_FLOOR);
        (int256 rate, bool isValid) = wider.getRate();
        assertTrue(isValid, "doubling the floor doubles the absolute tolerance near 0%");
        assertEq(rate, 0, "0% scales to a zero rate");
    }

    function test_zeroPrice_staleOrUninitialized_returnsInvalid() public {
        // Pyth's uninitialized zero-struct (publishTime == 0) — the case the old
        // unconditional price == 0 rejection was guarding against — stays invalid
        // via the freshness checks, as does a stale 0% print.
        pyth.setPrice(0, 0, 0, 0);
        _assertInvalid(adapter);
        pyth.setPrice(0, 0, -8, NOW - MAX_AGE - 1);
        _assertInvalid(adapter);
    }

    function test_zeroPrice_unscalableExponent_returnsInvalid() public {
        // A malformed exponent is rejected regardless of the price value.
        pyth.setPrice(0, 0, 60, NOW);
        _assertInvalid(adapter);
    }

    // ── Sub-precision price truncated to zero is a valid zero rate ─────────

    function test_tinyPriceTruncatedToZero_returnsValidZero() public {
        // scaleExponent = 16 + (-20) = -4 -> 5 / 10**4 truncates to 0. Ordinary
        // scaling truncation already loses sub-precision digits; landing exactly on
        // zero is no different, and rejecting it would re-open the 0%-stall gap for
        // rates in (0, 1e-16).
        pyth.setPrice(5, 0, -20, NOW);
        (int256 rate, bool isValid) = adapter.getRate();
        assertTrue(isValid, "sub-precision price truncated to zero must be valid");
        assertEq(rate, 0, "truncates to a zero rate");
    }

    // ── Negative prices are valid signed rates ────────────────────────────

    function test_negativePrice_returnsSignedRate() public {
        // Rate feeds can legitimately go negative; the adapter preserves the sign
        // rather than rejecting (matching ChainlinkAdapter and the signed IRateOracle domain).
        pyth.setPrice(-5_000_000, 0, -8, NOW);
        (int256 rate, bool isValid) = adapter.getRate();
        assertTrue(isValid, "fresh in-range negative price should be valid");
        // scaleExponent = 16 + (-8) = 8 -> -5_000_000 * 1e8
        assertEq(rate, -5_000_000 * 1e8, "negative rate scaled to 16-decimal percentage wad");
    }

    function test_negativePrice_confidenceGateUsesAbsValue() public {
        // Gate compares conf against |rate|, so sign must not change the verdict.
        // -5% rate (above the 1pp floor): cap = 5% of 5pp = 0.25pp.
        // Reject: 0.3pp > 0.25pp.
        pyth.setPrice(-5_000_000, 300_000, -6, NOW);
        _assertInvalid(confAdapter);
        // Accept: 0.1pp < 0.25pp, negative price within the confidence cap.
        pyth.setPrice(-5_000_000, 100_000, -6, NOW);
        (, bool isValid) = confAdapter.getRate();
        assertTrue(isValid, "negative price within the confidence cap should be valid");
    }

    // ── Malformed / future / stale publish time ───────────────────────────

    function test_zeroPublishTime_returnsInvalid() public {
        pyth.setPrice(5_000_000, 0, -8, 0);
        _assertInvalid(adapter);
    }

    function test_futureTimestamp_returnsInvalid() public {
        pyth.setPrice(5_000_000, 0, -8, NOW + 100);
        _assertInvalid(adapter);
    }

    function test_stalePrice_returnsInvalid() public {
        // MockPyth ignores the age argument, so the adapter's own age > maxAge check fires.
        pyth.setPrice(5_000_000, 0, -8, NOW - MAX_AGE - 1);
        _assertInvalid(adapter);
    }

    // ── Confidence gate ───────────────────────────────────────────────────

    function test_lowConfidence_returnsInvalid() public {
        // 5% rate (above the 1pp floor, so the gate is pure-relative):
        // cap = 5% of 5pp = 0.25pp; conf 0.3pp exceeds it.
        pyth.setPrice(5_000_000, 300_000, -6, NOW);
        _assertInvalid(confAdapter);
    }

    function test_acceptableConfidence_returnsValid() public {
        // 5% rate: conf 0.1pp is within the 0.25pp cap.
        pyth.setPrice(5_000_000, 100_000, -6, NOW);
        (, bool isValid) = confAdapter.getRate();
        assertTrue(isValid, "price within the confidence cap should be valid");
    }

    // ── Boundary: most-negative price at the largest in-range scale exponent ──

    function test_largeNegativePrice_atScaleCap_doesNotRevert() public {
        // scaleExponent = 16 + 41 = 57 (the cap). |int64.min| * 10**57 ≈ 9.2e75 stays
        // within int256 (max ≈ 5.8e76), so the signed multiply neither overflows nor
        // underflows — the magnitude cap is symmetric across sign, no extra guard needed.
        // Reaching the return at all is the assertion: a failed scale would have reverted here.
        // `adapter` carries the widest legal floor, so the scaled value saturates there (L-14).
        pyth.setPrice(type(int64).min, 0, 41, NOW);
        (int256 rate, bool isValid) = adapter.getRate();
        assertTrue(isValid, "most-negative price at the scale cap must stay valid, not revert");
        assertEq(rate, NO_FLOOR, "sign-preserving scale at the cap, saturated at minRateWad");
    }

    // ── Unscalable prices (must not overflow-revert) ──────────────────────

    function test_unscalablePositiveExponent_returnsInvalid() public {
        // scaleExponent = 16 + 60 = 76; price * 10**76 would overflow int256 before the fix.
        pyth.setPrice(5_000_000, 0, 60, NOW);
        _assertInvalid(adapter);
    }

    function test_unscalableNegativeExponent_returnsInvalid() public {
        // scaleExponent = 16 + (-100) = -84; 10**84 would overflow uint256 before the fix.
        pyth.setPrice(5_000_000, 0, -100, NOW);
        _assertInvalid(adapter);
    }

    // ── Helper ────────────────────────────────────────────────────────────

    function _assertInvalid(PythAdapter a) internal {
        (int256 rate, bool isValid) = a.getRate();
        assertEq(rate, 0, "invalid state must return zero rate");
        assertFalse(isValid, "invalid state must return isValid = false");
    }
}
