// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { ITenorRateOracle } from "../contracts/interfaces/External.sol";

/// @notice A base-rate oracle whose reading, validity, decimals, and revert behaviour are all
///         configurable — so a test can drive tryBaseRateOracle down every branch, including the
///         extreme/malformed readings that must fail OPEN rather than brick a liquidation.
contract ConfigurableTenorOracle is ITenorRateOracle {
    int256 public rate;
    bool public valid = true;
    uint8 public dec = 18;
    bool public revertRate;
    bool public revertDecimals;

    function set(int256 _rate, bool _valid, uint8 _dec) external {
        rate = _rate;
        valid = _valid;
        dec = _dec;
    }

    function setReverts(bool _rate, bool _decimals) external {
        revertRate = _rate;
        revertDecimals = _decimals;
    }

    function getRateByTenor(uint256) external view returns (int256, bool) {
        require(!revertRate, "rate revert");
        return (rate, valid);
    }

    function getRates(uint256[] calldata tenors) external view returns (int256[] memory rates, bool isValid) {
        rates = new int256[](tenors.length);
        for (uint256 i = 0; i < tenors.length; i++) rates[i] = rate;
        isValid = valid;
    }

    function decimals() external view returns (uint8) {
        require(!revertDecimals, "decimals revert");
        return dec;
    }

    function description() external pure returns (string memory) {
        return "configurable";
    }
}

/// @title TryBaseRateOracleFailOpen
/// @notice Guards the fail-OPEN contract of Utils.tryBaseRateOracle: it marks the fair leg of the
///         permissionless liquidation vesting jump, so it must ALWAYS return (fallback on anything
///         out of range) and NEVER revert. The prior bug: normalizeToWadSigned's scale-up multiply
///         reverts on an extreme reading, and — raised in the try's success block — that revert is not
///         trapped by either catch, bricking liquidateSwap. These cases pin every branch to a value.
contract TryBaseRateOracleFailOpen is Test {
    ConfigurableTenorOracle internal oracle;

    int256 internal constant FALLBACK = 0.03e18; // the swap's entry rate, passed by the liq path
    uint256 internal constant TENOR = 30 days;

    function setUp() public {
        oracle = new ConfigurableTenorOracle();
    }

    function _call(Types.RateConvention convention) internal view returns (int256 rate, bool isLive) {
        return Utils.tryBaseRateOracle(address(oracle), TENOR, FALLBACK, convention);
    }

    /// @dev Every fail-open branch must return (FALLBACK, isLive=false) — the false flag is what tells
    ///      the liquidation vesting hook to fail closed on gain recognition rather than mark the jump off
    ///      the stale entry rate (H-04). A returned FALLBACK with isLive=true would silently reintroduce
    ///      the bypass, so both halves are asserted together.
    function _assertFailsOpen(Types.RateConvention convention) internal view {
        (int256 rate, bool isLive) = _call(convention);
        assertEq(rate, FALLBACK, "must fall back");
        assertFalse(isLive, "fallback must report isLive=false");
    }

    // ── The fix: extreme readings fail OPEN instead of reverting ────────────────

    /// @notice type(int256).max at 0 decimals: pre-fix, normalizeToWadSigned did max * 1e18 and
    ///         reverted (Panic 0x11) inside the try success block → uncaught → liquidation bricked.
    function test_extremeRate_lowDecimals_failsOpen() public {
        oracle.set(type(int256).max, true, 0);
        _assertFailsOpen(Types.RateConvention.Cumulative);
    }

    /// @notice decimals above MAX_RATE_ORACLE_DECIMALS: rejected before the 10**(dec-18) factor in
    ///         normalizeToWadSigned could overflow.
    function test_hugeDecimals_failsOpen() public {
        oracle.set(1e6, true, SwapFormulas.MAX_RATE_ORACLE_DECIMALS + 1);
        _assertFailsOpen(Types.RateConvention.SpotRate);
    }

    /// @notice In-band decimals but the reading scales past MAX_RATE_WAD → fallback (bounded).
    function test_outOfRangeRate_failsOpen() public {
        // 6 decimals ⇒ maxRaw = MAX_RATE_WAD / 1e12 = 1e15; one above it is out of range.
        oracle.set(int256(SwapFormulas.MAX_RATE_WAD / 1e12) + 1, true, 6);
        _assertFailsOpen(Types.RateConvention.SpotRate);
    }

    /// @notice Negative reading past the (negated) bound also fails open.
    function test_extremeNegativeRate_failsOpen() public {
        oracle.set(type(int256).min, true, 0);
        _assertFailsOpen(Types.RateConvention.SpotRate);
    }

    // ── Pre-existing fail-open branches (regression) ────────────────────────────

    function test_rateOracleReverts_failsOpen() public {
        oracle.set(0.05e18, true, 18);
        oracle.setReverts(true, false);
        _assertFailsOpen(Types.RateConvention.Cumulative);
    }

    function test_decimalsReverts_failsOpen() public {
        oracle.set(0.05e18, true, 18);
        oracle.setReverts(false, true);
        _assertFailsOpen(Types.RateConvention.Cumulative);
    }

    function test_invalidReading_failsOpen() public {
        oracle.set(0.05e18, false, 18);
        _assertFailsOpen(Types.RateConvention.Cumulative);
    }

    function test_negativeOnCumulative_failsOpen() public {
        oracle.set(-0.01e18, true, 18);
        _assertFailsOpen(Types.RateConvention.Cumulative);
    }

    // ── Valid readings still normalize (fail-open must not swallow good data) ────

    function test_validRate_18decimals_normalizes() public {
        oracle.set(0.05e18, true, 18);
        (int256 rate, bool isLive) = _call(Types.RateConvention.Cumulative);
        assertEq(rate, 0.05e18);
        assertTrue(isLive, "a healthy quote must report isLive=true");
    }

    function test_validRate_6decimals_normalizes() public {
        oracle.set(50_000, true, 6); // 0.05 at 6 decimals
        (int256 rate, bool isLive) = _call(Types.RateConvention.Cumulative);
        assertEq(rate, 0.05e18);
        assertTrue(isLive, "a healthy quote must report isLive=true");
    }

    /// @notice Negative reading is legitimate on a non-Cumulative convention — passed through, live.
    function test_negativeOnSpot_passesThrough() public {
        oracle.set(-0.01e18, true, 18);
        (int256 rate, bool isLive) = _call(Types.RateConvention.SpotRate);
        assertEq(rate, -0.01e18);
        assertTrue(isLive, "a valid negative Spot quote is live");
    }

    /// @notice Exactly at MAX_RATE_WAD is in bounds (inclusive); one above fails open.
    function test_boundaryRate() public {
        oracle.set(int256(SwapFormulas.MAX_RATE_WAD), true, 18);
        (int256 rate, bool isLive) = _call(Types.RateConvention.SpotRate);
        assertEq(rate, int256(SwapFormulas.MAX_RATE_WAD));
        assertTrue(isLive, "in-bounds boundary quote is live");
        oracle.set(int256(SwapFormulas.MAX_RATE_WAD) + 1, true, 18);
        _assertFailsOpen(Types.RateConvention.SpotRate);
    }
}
