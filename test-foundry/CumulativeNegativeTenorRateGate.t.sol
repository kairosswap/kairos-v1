// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title CumulativeNegativeTenorRateGate
/// @notice A cumulative reference index is monotone, so buySwap rejects a negative BUY_FIXED base
///         rate at entry (E512). That check only covers the FULL swapTerm quote. These tests cover
///         the sibling gap: a base-rate oracle that quotes positive at the full term but negative at
///         a shorter REMAINING tenor. Such a curve passes swap entry yet, before the fix, marked
///         active LP buckets as if the monotone floating index could accrue negative future growth —
///         inflating (BUY_FIXED) or deflating (BUY_FLOATING) NAV so an LP could extract value at
///         settlement's expense. The fix rejects negative projected rates on Cumulative markets for
///         every remaining-tenor consumer: real MtM share price, virtual share price, and
///         early-exit / adapter-NAV settlement.
contract CumulativeNegativeTenorRateGateTest is BaseTest {
    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;

    // Full term is DEFAULT_SWAP_TERM (86400 = 1 day). Half term = 43200s remaining tenor.
    uint256 constant HALF_TERM = 43200;

    int256 constant POS_FULL_TERM = 0.05e18; // +5% at the full term (passes entry)
    int256 constant NEG_SHORT_TENOR = -0.5e18; // -50% at the shorter remaining tenor

    /// @dev Installs a base-rate curve on `oracle`: positive at the full term, negative at the
    ///      half-term remaining tenor. Exact-match tenor points, so the reads are deterministic.
    function _installCrossingCurve(MockOracle oracle) internal {
        oracle.setTenorRate(DEFAULT_SWAP_TERM, POS_FULL_TERM);
        oracle.setTenorRate(HALF_TERM, NEG_SHORT_TENOR);
    }

    // ── BUY_FIXED: the reported dilution variant ─────────────────────────

    /// Entry succeeds on the positive full-term quote even though the shorter tenor is already
    /// negative — demonstrating the asymmetry the finding describes.
    function test_buyFixed_entrySucceeds_despiteNegativeShorterTenor() public {
        _installCrossingCurve(baseSwapRateOracle);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        (, uint256 notionalAmount,,) = _getSwapState(swapId);
        assertEq(notionalAmount, NOTIONAL, "entry should succeed on the positive full-term quote");
    }

    /// After half the term the remaining-tenor quote is negative; real MtM share price must reject
    /// it rather than mark the bucket at an inflated NAV.
    function test_buyFixed_negativeRemainingTenor_revertsRealSharePrice() public {
        _installCrossingCurve(baseSwapRateOracle);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTime(HALF_TERM);

        vm.expectRevert(Errors.E512.selector);
        swapCore.getPoolSharePrice(fixedMarketId);

        vm.expectRevert(Errors.E512.selector);
        swapCore.getLpValue(fixedMarketId, lp1);
    }

    /// The virtual (post-settlement) share price twin in VirtualShareLib — the path that prices LP
    /// withdrawals — must reject the same negative quote.
    function test_buyFixed_negativeRemainingTenor_revertsVirtualSharePrice() public {
        _installCrossingCurve(baseSwapRateOracle);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTime(HALF_TERM);

        vm.expectRevert(Errors.E512.selector);
        swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);
    }

    /// Conservative mode (adapter NAV) fails closed via its fair leg — a compromised oracle must
    /// not silently reprice NAV to the accrued basis. AccruedOnly stays live: it drops the
    /// projected leg, so the rate is unused and reverting would add no protection.
    function test_buyFixed_negativeRemainingTenor_conservativeReverts_accruedOnlyLive() public {
        _installCrossingCurve(baseSwapRateOracle);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTime(HALF_TERM);

        vm.expectRevert(Errors.E512.selector);
        swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Conservative);

        uint256 sp = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.AccruedOnly);
        assertGt(sp, 0, "accrued-only endpoint must stay live");
    }

    /// Early-exit settlement reads the remaining-tenor base rate directly; it must reject too.
    function test_buyFixed_negativeRemainingTenor_revertsEarlyExit() public {
        _installCrossingCurve(baseSwapRateOracle);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTime(HALF_TERM);

        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });

        vm.prank(buyer1);
        vm.expectRevert(Errors.E512.selector);
        swapCore.exitSwapEarly(reqs, buyer1);
    }

    // ── BUY_FLOATING: the mirrored dilution variant ──────────────────────

    /// The paired BUY_FLOATING market shares the same cumulative reference index. A negative
    /// remaining-tenor quote deflates its NAV (LP PnL = floating − fixed), the mirror of the
    /// BUY_FIXED case. The gate is convention-keyed, not rate-type-keyed, so it fires here too.
    function test_buyFloating_negativeRemainingTenor_revertsRealSharePrice() public {
        _installCrossingCurve(floatingBaseSwapRateOracle);
        _supplyCollateral(lp1, floatingMarketId, LP_AMOUNT);
        _buySwap(buyer1, floatingMarketId, NOTIONAL);

        _advanceTime(HALF_TERM);

        vm.expectRevert(Errors.E512.selector);
        swapCore.getPoolSharePrice(floatingMarketId);
    }

    // ── Boundaries and non-regression ────────────────────────────────────

    /// A positive curve at every tenor prices normally — the gate does not disturb the healthy path.
    function test_positiveCurve_pricesNormally() public {
        baseSwapRateOracle.setTenorRate(DEFAULT_SWAP_TERM, POS_FULL_TERM);
        baseSwapRateOracle.setTenorRate(HALF_TERM, POS_FULL_TERM);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTime(HALF_TERM);

        // No revert; share price is a normal positive quantity.
        uint256 sp = swapCore.getPoolSharePrice(fixedMarketId);
        assertGt(sp, 0, "positive curve should price without reverting");
    }

    /// An expired bucket prices with projectedRate == 0 (not negative), so a negative live quote on
    /// an already-matured position does not spuriously revert the share price. After the term the
    /// bucket's remaining leg is gone; the gate only guards the priced (timeRemaining > 0) leg.
    function test_expiredBucket_negativeQuote_noRevert() public {
        _installCrossingCurve(baseSwapRateOracle);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Advance past the full term: the bucket is expired, remaining leg dropped.
        _advanceTime(DEFAULT_SWAP_TERM + 1);

        // Prices without reverting despite the negative shorter-tenor curve still installed.
        uint256 sp = swapCore.getPoolSharePrice(fixedMarketId);
        assertGt(sp, 0, "expired bucket must not read the projected leg");
    }
}

/// @title CumulativeNegativeTenorRateGate_SpotNotGated
/// @notice The gate is convention-keyed: Spot / SpotCompound references can legitimately go negative
///         (e.g. perp funding), so a negative remaining-tenor quote must NOT revert on those markets.
///         Guards against over-gating the fix into non-Cumulative conventions.
contract CumulativeNegativeTenorRateGate_SpotNotGated is BaseTest {
    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;
    uint256 constant HALF_TERM = 43200;

    MockOracle public spotRefOracle;
    bytes32 public spotFixedMarketId;
    bytes32 public spotFloatingMarketId;

    function setUp() public override {
        super.setUp();

        // SpotRate needs its own reference oracle (referenceRateOracle is already Cumulative).
        spotRefOracle = new MockOracle();
        spotRefOracle.setValue(DEFAULT_REF_RATE);

        (spotFixedMarketId, spotFloatingMarketId) = swapCore.createMarket(
            address(spotRefOracle),
            address(floatingBaseSwapRateOracle), // Spot slots forbid the compounded attestation
            address(floatingBaseSwapRateOracle),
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
    }

    /// A negative remaining-tenor base quote on a SpotRate market prices without reverting.
    function test_spotConvention_negativeRemainingTenor_notGated() public {
        floatingBaseSwapRateOracle.setTenorRate(DEFAULT_SWAP_TERM, 0.05e18);
        floatingBaseSwapRateOracle.setTenorRate(HALF_TERM, -0.5e18);

        _supplyCollateral(lp1, spotFixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, spotFixedMarketId, NOTIONAL);

        _advanceTime(HALF_TERM);

        // Must NOT revert — the gate is Cumulative-only.
        uint256 sp = swapCore.getPoolSharePrice(spotFixedMarketId);
        assertGt(sp, 0, "Spot convention must not be gated on negative rates");
    }
}
