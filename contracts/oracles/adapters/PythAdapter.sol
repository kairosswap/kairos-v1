// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import "@pythnetwork/pyth-sdk-solidity/IPyth.sol";
import "@pythnetwork/pyth-sdk-solidity/PythStructs.sol";
import "../../interfaces/External.sol";

contract PythAdapter is IRateOracle {
    IPyth public immutable pyth;
    bytes32 public immutable priceId;
    uint256 public immutable maxAge;
    /// @notice Hard upper bound for `maxConfRatioBps`, in basis points (100%). A ratio
    ///         above 100% would mean the confidence interval is wider than the price
    ///         itself, making the gate meaningless. Because the ratio never exceeds the
    ///         10000 divisor, the gate's threshold in `getRate()` is at most the
    ///         denominator itself, so the threshold multiplication can never overflow —
    ///         for any `confDenominatorFloorWad`.
    uint256 public constant MAX_CONF_RATIO_BPS = 10_000;
    /// @notice Smallest value accepted for `confDenominatorFloorWad` when the confidence
    ///         gate is enabled. 1e4 wad is one trillionth of a percentage point — far below
    ///         any sensible floor — but guarantees the gate's integer-divided threshold,
    ///         `(floor / 10000) * maxConfRatioBps`, is nonzero, so no configuration can
    ///         recreate the degenerate reject-every-print-at-0% gate.
    uint256 public constant MIN_CONF_DENOMINATOR_FLOOR_WAD = 10_000;
    /// @notice Maximum allowed confidence-to-rate ratio, in basis points, measured against
    ///         max(|rate|, `confDenominatorFloorWad`).
    ///         e.g. 500 = reject when conf > 5% of that denominator. 0 = disabled.
    /// @dev Validated to be <= `MAX_CONF_RATIO_BPS` at construction.
    uint256 public immutable maxConfRatioBps;
    /// @notice Denominator floor for the confidence gate, in percentage-wad units
    ///         (1e16 = one percentage point, 1e14 = one basis point).
    ///
    ///         Plain-English: every Pyth print is "the rate is X, give or take conf". The
    ///         gate trusts a print only when the give-or-take is small *compared to the
    ///         rate itself* (at most `maxConfRatioBps` of it). But when the rate sits near
    ///         0%, "compared to the rate itself" stops making sense — next to zero even a
    ///         tiny give-or-take looks infinitely large, and every print would be rejected
    ///         for as long as the low/zero-rate regime lasts. This parameter answers
    ///         "compared to what, then?": whenever |rate| is below this level, the gate
    ///         compares the give-or-take against this fixed level instead of the rate.
    ///
    ///         How to choose it: pick the rate level below which "uncertainty in
    ///         proportion to the rate" should give way to a fixed absolute tolerance.
    ///         The absolute give-or-take tolerated near 0% is
    ///         `maxConfRatioBps / 10000 * floor` — make sure that comfortably exceeds the
    ///         feed's everyday conf. For rate feeds, 1e16 (one percentage point) is the
    ///         recommended default: with `maxConfRatioBps = 500` it tolerates ±0.05
    ///         percentage points near 0%, well above a healthy feed's sub-basis-point
    ///         conf. Raising the floor loosens the gate at low rates; lowering it
    ///         tightens the gate and, if set below the feed's everyday conf, re-creates
    ///         the 0% stall this floor exists to prevent. Above the floor the gate is
    ///         unaffected and stays purely relative.
    /// @dev Ignored when `maxConfRatioBps == 0`; must be >= `MIN_CONF_DENOMINATOR_FLOOR_WAD`
    ///      otherwise.
    uint256 public immutable confDenominatorFloorWad;
    /// @notice Most negative value accepted for `minRateWad`. Mirrors `SwapFormulas.MAX_RATE_WAD`
    ///         (1e27 WAD = 1e9x notional/yr), the magnitude beyond which `Utils.normalizeRateInBounds`
    ///         rejects a reading outright (E725) — a floor below it could never bind before that gate.
    ///         Not imported from SwapFormulas so the adapter stays free of a library link.
    int256 public constant MIN_RATE_FLOOR_BOUND = -1e27;
    /// @notice Saturating floor (percentage-wad, non-positive) applied to the scaled Pyth price.
    ///
    ///         Required by the `IRateOracle.getRate` precondition for adapters backing a
    ///         `RateConvention.SpotRate` or `.SpotCompoundRate` market: RateIndexLib integrates
    ///         rate·time into an index floored at `MIN_INDEX`, so unbounded negative readings pin
    ///         the index to that floor and settlement silently drops the accrual below it. A floor
    ///         here bounds how fast the index can decay and keeps the pinned regime unreachable in
    ///         practice. Clamping (not rejecting) is deliberate — returning `isValid = false`
    ///         would brick index updates (E606) for as long as the feed stays below the floor.
    ///
    ///         Applied AFTER the confidence gate, so the gate keeps measuring conf against the
    ///         price the feed actually published rather than against the clamped value.
    ///
    ///         How to choose it: the most negative annualized rate the feed could legitimately
    ///         print, with headroom. e.g. -0.1e18 (-10%/yr) for a policy-rate feed. Set to
    ///         `MIN_RATE_FLOOR_BOUND` to disable the clamp — acceptable only for a feed that
    ///         backs no spot-convention market.
    int256 public immutable minRateWad;
    string public description = "Pyth Rate Oracle";

    /// @param _confDenominatorFloorWad Confidence-gate denominator floor in percentage-wad
    ///        units — see `confDenominatorFloorWad` for how to choose it (1e16 = one
    ///        percentage point is the recommended default for rate feeds).
    /// @param _minRateWad Saturating negative floor in percentage-wad — see `minRateWad` for how to
    ///        choose it. Must be non-positive (a positive floor would clamp legitimate low rates
    ///        upward) and at or above `MIN_RATE_FLOOR_BOUND`.
    constructor(
        address _pyth,
        bytes32 _priceId,
        uint256 _maxAge,
        string memory _description,
        uint256 _maxConfRatioBps,
        uint256 _confDenominatorFloorWad,
        int256 _minRateWad
    ) {
        require(_pyth != address(0), "Invalid Pyth address");
        require(_maxAge > 0, "Invalid staleness");
        require(_maxConfRatioBps <= MAX_CONF_RATIO_BPS, "Invalid conf ratio");
        require(
            _maxConfRatioBps == 0 || _confDenominatorFloorWad >= MIN_CONF_DENOMINATOR_FLOOR_WAD,
            "Invalid conf floor"
        );
        require(_minRateWad <= 0 && _minRateWad >= MIN_RATE_FLOOR_BOUND, "Invalid min rate");
        pyth = IPyth(_pyth);
        priceId = _priceId;
        maxAge = _maxAge;
        maxConfRatioBps = _maxConfRatioBps;
        confDenominatorFloorWad = _confDenominatorFloorWad;
        minRateWad = _minRateWad;
        description = _description;
    }

    /// @notice Returns the latest Pyth rate, scaled to the percentage-wad format.
    /// @dev Per the IRateOracle contract, an unusable oracle state is reported as
    ///      (0, false) rather than a revert. The Pyth read is wrapped in try/catch so a
    ///      missing or stale feed (getPriceNoOlderThan reverts) surfaces as invalid, and
    ///      malformed, future-dated, stale, low-confidence or unscalable prices likewise
    ///      return (0, false). _scalePythToWad never reverts.
    ///
    ///      Negative prices are VALID: rate feeds can legitimately go negative, the whole
    ///      protocol treats rates as signed (int256), and the sibling ChainlinkAdapter
    ///      floors negatives the same way. The sign is preserved end-to-end, saturated at
    ///      `minRateWad` — a bound, not a rejection, so the deep negative tail can never
    ///      brick index updates. See `minRateWad`.
    ///
    ///      Zero is likewise a VALID rate: 0% sits between the negative and positive
    ///      rates the protocol already accepts, and RateIndexLib handles a flat 0% index
    ///      under every RateConvention (see ZeroReferenceRateTest). Rejecting a fresh 0%
    ///      print would brick index updates (E606) and block buys/deposits/settlement for
    ///      as long as the feed reports 0. Freshness — not the price value — is what
    ///      separates a real 0% print from Pyth's uninitialized zero-struct: an unset
    ///      feed carries publishTime == 0 and is rejected by the timestamp checks below.
    ///      The confidence gate stays fully usable at and near 0% because its denominator
    ///      is floored at confDenominatorFloorWad — a sustained zero/low-rate regime keeps
    ///      passing normal-confidence prints.
    function getRate() external view returns (int256 rate, bool isValid) {
        try pyth.getPriceNoOlderThan(priceId, maxAge) returns (PythStructs.Price memory pythPrice) {
            // Freshness. publishTime == 0 is the uninitialized-feed sentinel (this also
            // rejects the all-zero empty struct); future or stale timestamps are unusable.
            // The price value itself is never gated on — negatives and zero are
            // legitimate signed rates.
            if (pythPrice.publishTime == 0) return (0, false);
            if (pythPrice.publishTime > block.timestamp) return (0, false);

            uint256 age = block.timestamp - pythPrice.publishTime;
            if (age > maxAge) return (0, false);

            // Scale to the percentage-wad format, preserving sign. Only an out-of-range
            // exponent is invalid; a scaled result of zero — an exact 0% print, or a
            // sub-precision price truncated to zero by the division — is a valid zero
            // rate, distinguished from the unscalable case by the explicit flag.
            (int256 scaledPrice, uint256 scaledConf, bool scalable) = _scalePythToWad(pythPrice);
            if (!scalable) return (0, false);

            // Confidence interval check, in percentage-wad units:
            //   reject if conf > maxConfRatioBps/10000 * max(|rate|, confDenominatorFloorWad)
            // The floor keeps the gate usable through a zero/low-rate regime (a pure
            // conf/|rate| ratio would reject every conf > 0 print at 0%). Dividing the
            // denominator by 10000 before multiplying keeps the threshold within uint256
            // for any denominator (the ratio never exceeds the divisor, so threshold <=
            // denominator); the division truncates the threshold downward, i.e.
            // conservatively, and the constructor-enforced floor minimum guarantees it
            // never truncates all the way to zero.
            if (maxConfRatioBps > 0) {
                // |scaledPrice| — negation is safe, magnitude is far below int256.min.
                uint256 absRate = uint256(scaledPrice < 0 ? -scaledPrice : scaledPrice);
                uint256 gateDenominator = absRate > confDenominatorFloorWad ? absRate : confDenominatorFloorWad;
                if (scaledConf > (gateDenominator / 10000) * maxConfRatioBps) {
                    return (0, false);
                }
            }

            // Saturate, never reject — see `minRateWad`. Applied after the confidence gate so the
            // gate stays measured against the published price.
            return (scaledPrice < minRateWad ? minRateWad : scaledPrice, true);
        } catch {
            return (0, false);
        }
    }

    /// @dev Scales a Pyth price and its confidence interval (which share the same
    ///      exponent) to the 16-decimal percentage-wad format, preserving the price's
    ///      sign. Never reverts. `ok` is false only when the scale exponent falls outside
    ///      the representable range (a malformed/unscalable feed); every in-range result —
    ///      including a zero from an exact 0% print or from division truncating a
    ///      sub-precision price — is reported as scalable so getRate() can accept it.
    function _scalePythToWad(
        PythStructs.Price memory pythPrice
    ) internal pure returns (int256 scaledPrice, uint256 scaledConf, bool ok) {
        int64 price = pythPrice.price;
        int32 expo = pythPrice.expo;

        int256 targetDecimals = 16; // 16 decimals for percentage wad format
        int256 scaleExponent = targetDecimals + int256(expo);

        if (scaleExponent >= 0) {
            // Cap so 10**scaleExponent overflows neither the price (int64, magnitude at
            // most ~9.2e18) nor the conf (uint64, at most ~1.8e19) multiplication.
            // Reporting ok = false marks the price as unscalable so getRate() returns
            // (0, false) instead of reverting.
            if (scaleExponent > 57) return (0, 0, false);
            uint256 multiplier = 10 ** uint256(scaleExponent);
            return (int256(price) * int256(multiplier), uint256(pythPrice.conf) * multiplier, true);
        } else {
            // A divisor of 10**78 or more would overflow uint256; an exponent that far
            // out of range is treated as malformed rather than as a valid zero.
            if (scaleExponent < -57) return (0, 0, false);
            uint256 divisor = 10 ** uint256(-scaleExponent);
            return (int256(price) / int256(divisor), uint256(pythPrice.conf) / divisor, true);
        }
    }

    function decimals() external pure returns (uint8) {
        return 18;
    }

    /// @notice No-op retained for legacy `IKairosOracleBeta`-shaped tooling.
    /// @dev Not part of `IRateOracle` (which adds only `getRate` on top of `IOracleMetadata`), so
    ///      nothing on the SwapCore path calls it. Pyth adapters read from the external feed and
    ///      have no settable rate.
    function setReferenceRate(int256 newRate) external {}

    // function latestRoundData()
    //     external
    //     view
    //     returns (
    //         uint80 roundId,
    //         int256 answer,
    //         uint256 startedAt,
    //         uint256 updatedAt,
    //         uint80 answeredInRound
    //     )
    // {
    //     (int256 rate, ) = this.getRate();  // Will revert if invalid

    //     PythStructs.Price memory pythPrice = pyth.getPriceUnsafe(priceId);

    //     return (
    //         uint80(pythPrice.publishTime),
    //         rate,
    //         pythPrice.publishTime,
    //         pythPrice.publishTime,
    //         uint80(pythPrice.publishTime)
    //     );
    // }
}
