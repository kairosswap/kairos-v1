// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import "../contracts/lib/SwapFormulas.sol";
import "../contracts/lib/Utils.sol";

/// @title SpotRateMagnitudeBoundTest
/// @notice An out-of-range spot oracle reading must revert with the named Errors.E725 before
///         the checked `rate * elapsed` accumulation, rather than an opaque Panic(0x11) on
///         int256 overflow. Covers both the settlement-side RateIndexLib.update path and the
///         view-side Utils.getFreshIndex path, and both SpotRate and SpotCompoundRate
///         conventions (the guard precedes the branch).
contract SpotRateMagnitudeBoundTest is BaseTest {
    MockOracle public spotRefOracle;        // SpotRate convention
    MockOracle public compoundRefOracle;    // SpotCompoundRate convention

    bytes32 public spotFixedMarketId;
    bytes32 public compoundFixedMarketId;

    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;

    function setUp() public override {
        super.setUp();

        spotRefOracle = new MockOracle();
        spotRefOracle.setValue(DEFAULT_REF_RATE); // 5%
        (spotFixedMarketId, ) = _createSpotMarket(address(spotRefOracle), Types.RateConvention.SpotRate);

        compoundRefOracle = new MockOracle();
        compoundRefOracle.setValue(DEFAULT_REF_RATE);
        (compoundFixedMarketId, ) = _createSpotMarket(address(compoundRefOracle), Types.RateConvention.SpotCompoundRate);

        _supplyCollateral(lp1, spotFixedMarketId, LP_AMOUNT);
        _supplyCollateral(lp1, compoundFixedMarketId, LP_AMOUNT);
    }

    function _createSpotMarket(address refOracle, Types.RateConvention convention)
        internal
        returns (bytes32 fixedId, bytes32 floatingId)
    {
        return swapCore.createMarket(
            refOracle,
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
            convention,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    // ── Settlement path: RateIndexLib.update ─────────────────────────

    function test_update_revertsE725_whenRateExceedsBound() public {
        // One wei above MAX_RATE_WAD — far below the int256 overflow point, so the named
        // error must fire here instead of letting the value flow toward a future Panic.
        spotRefOracle.setValue(int256(SwapFormulas.MAX_RATE_WAD) + 1);
        vm.warp(block.timestamp + 1);

        vm.expectRevert(Errors.E725.selector);
        swapCore.updateMarketRateIndex(spotFixedMarketId);
    }

    function test_update_revertsE725_whenNegativeRateBeyondBound() public {
        // The bound is two-sided; a large negative reading is equally out of range.
        spotRefOracle.setValue(-int256(SwapFormulas.MAX_RATE_WAD) - 1);
        vm.warp(block.timestamp + 1);

        vm.expectRevert(Errors.E725.selector);
        swapCore.updateMarketRateIndex(spotFixedMarketId);
    }

    function test_update_compoundConvention_revertsE725() public {
        // Guard precedes the SpotRate/SpotCompoundRate branch, so it applies equally and
        // fires before the compound E726 exponent guard for an extreme reading.
        compoundRefOracle.setValue(int256(SwapFormulas.MAX_RATE_WAD) + 1);
        vm.warp(block.timestamp + 1);

        vm.expectRevert(Errors.E725.selector);
        swapCore.updateMarketRateIndex(compoundFixedMarketId);
    }

    function test_update_atBound_succeeds() public {
        // Exactly MAX_RATE_WAD is in range (strict `>` bound) — no false positive.
        spotRefOracle.setValue(int256(SwapFormulas.MAX_RATE_WAD));
        vm.warp(block.timestamp + 1);

        swapCore.updateMarketRateIndex(spotFixedMarketId);

        (uint256 storedIndex, , , ) = swapCore.getOracleIndexData(address(spotRefOracle));
        assertGt(storedIndex, SwapFormulas.INITIAL_INDEX, "in-bound reading must accumulate normally");
    }

    // ── View path: Utils.getFreshIndex ───────────────────────────────

    function test_getFreshIndex_revertsE725_viaView() public {
        // Buy at a sane rate, then have the oracle report an out-of-range value. The active
        // swap's MtM projection routes through getFreshIndex, which must surface E725 (not
        // Panic). Kept mid-term (not expired) so the live-projection branch is exercised.
        bytes32 swapId = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);

        vm.warp(block.timestamp + DEFAULT_SWAP_TERM / 2);
        spotRefOracle.setValue(int256(SwapFormulas.MAX_RATE_WAD) + 1);

        vm.expectRevert(Errors.E725.selector);
        swapCore.getSwapNetAmount(swapId);
    }

    /// @notice Expired-swap counterpart: an out-of-range live reading does NOT surface E725.
    ///         The expired view resolves the expiry index from stored snapshots and only
    ///         best-effort-reads the live oracle, exactly as settlement does — `_settleSwaps`
    ///         catches the failed `update()` and reverts E450 (not E725) when no
    ///         maturity-bracketing snapshot exists. The view mirrors that, keeping view and
    ///         settle liveness identical. Magnitude-bound (anti-Panic) safety is unaffected:
    ///         the named E725 still fires inside getFreshIndex before any unchecked multiply.
    function test_getFreshIndex_expired_outOfRange_mirrorsSettleE450() public {
        bytes32 swapId = _buySwap(buyer1, spotFixedMarketId, NOTIONAL);

        vm.warp(block.timestamp + DEFAULT_SWAP_TERM + 1);
        spotRefOracle.setValue(int256(SwapFormulas.MAX_RATE_WAD) + 1);

        // View refuses with E450 — the same code settle returns for this state.
        vm.expectRevert(Errors.E450.selector);
        swapCore.getSwapNetAmount(swapId);

        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        vm.expectRevert(Errors.E450.selector);
        swapCore.makePayment(ids);
    }

    // ── Sub-18-decimal oracle (normalization scale-up) ───────────────

    /// @dev A reading large enough that the `* 10**(18-decimals)` scale-up inside
    ///      normalizeToWadSigned would itself overflow int256. The bound must reject the
    ///      raw value BEFORE that multiply, so the result is E725 — not Panic(0x11).
    function test_subDecimalOracle_extremeRaw_revertsE725_notPanic() public {
        bytes32 mId = _createSixDecimalSpotMarket();

        sixDecOracle.setValue(type(int256).max); // would overflow the *1e12 scale-up pre-fix
        vm.warp(block.timestamp + 1);

        vm.expectRevert(Errors.E725.selector);
        swapCore.updateMarketRateIndex(mId);
    }

    /// @dev A reading just past MAX_RATE_WAD that does NOT overflow normalization — caught by the
    ///      raw pre-scale bound all the same (6-decimal raw ceiling = MAX_RATE_WAD / 1e12 = 1e15).
    function test_subDecimalOracle_justOverBound_revertsE725() public {
        bytes32 mId = _createSixDecimalSpotMarket();

        sixDecOracle.setValue(int256(SwapFormulas.MAX_RATE_WAD / 1e12) + 1); // 1e15 + 1 in 6 decimals
        vm.warp(block.timestamp + 1);

        vm.expectRevert(Errors.E725.selector);
        swapCore.updateMarketRateIndex(mId);
    }

    /// @dev A sane sub-decimal reading (5% in 6 decimals) must accumulate normally — no false positive.
    function test_subDecimalOracle_saneRate_succeeds() public {
        bytes32 mId = _createSixDecimalSpotMarket();

        vm.warp(block.timestamp + 1);
        swapCore.updateMarketRateIndex(mId);

        (uint256 storedIndex, , , ) = swapCore.getOracleIndexData(address(sixDecOracle));
        assertGt(storedIndex, SwapFormulas.INITIAL_INDEX, "in-bound sub-decimal reading must accumulate");
    }

    // ── Out-of-band decimals (normalizer self-defends) ───────────────

    /// @dev decimals so large that the 10**(decimals-18) scale factor would overflow uint256
    ///      (~95+) must revert E725 up front, not Panic. Exercised directly: market creation's
    ///      probe blocks such an oracle, so the normalizer's guard is unreachable end-to-end —
    ///      but it must hold on its own and not depend on that external cap.
    function test_normalizeRateInBounds_overflowDecimals_revertsE725() public {
        vm.expectRevert(Errors.E725.selector);
        this.callNormalizeRateInBounds(int256(0.05e18), 96);
    }

    /// @dev One decimal past the band — rejected even though normalizeToWadSigned wouldn't overflow here.
    function test_normalizeRateInBounds_justAboveBand_revertsE725() public {
        vm.expectRevert(Errors.E725.selector);
        this.callNormalizeRateInBounds(int256(0.05e18), uint8(SwapFormulas.MAX_RATE_ORACLE_DECIMALS) + 1);
    }

    /// @dev External frame around the internal library fn so vm.expectRevert observes its revert
    ///      at a lower call depth (normalizeRateInBounds is inlined since it went internal).
    function callNormalizeRateInBounds(int256 rate, uint8 decimals) external pure returns (int256) {
        return Utils.normalizeRateInBounds(rate, decimals);
    }

    /// @dev At the band ceiling a sane reading normalizes without reverting (no false positive).
    function test_normalizeRateInBounds_atBandCeiling_succeeds() public {
        // 5% expressed in 27 decimals → 0.05e27, normalized back to 0.05e18 WAD.
        int256 wad = Utils.normalizeRateInBounds(int256(0.05e27), SwapFormulas.MAX_RATE_ORACLE_DECIMALS);
        assertEq(wad, int256(0.05e18), "27-decimal reading normalizes to WAD");
    }

    /// @dev End-to-end: market creation rejects a reference oracle whose decimals exceed the band.
    function test_createMarket_oracleDecimalsAboveBand_revertsE606() public {
        MockOracle wideOracle = new MockOracle();
        wideOracle.setDecimals(uint8(SwapFormulas.MAX_RATE_ORACLE_DECIMALS) + 1);
        wideOracle.setValue(DEFAULT_REF_RATE);

        vm.expectRevert(Errors.E606.selector);
        _createSpotMarket(address(wideOracle), Types.RateConvention.SpotRate);
    }

    MockOracle public sixDecOracle;

    function _createSixDecimalSpotMarket() internal returns (bytes32 fixedId) {
        sixDecOracle = new MockOracle();
        sixDecOracle.setDecimals(6);
        sixDecOracle.setValue(0.05e6); // 5% expressed in 6 decimals → 0.05e18 WAD after normalization
        (fixedId, ) = _createSpotMarket(address(sixDecOracle), Types.RateConvention.SpotRate);
        _supplyCollateral(lp1, fixedId, LP_AMOUNT);
    }
}
