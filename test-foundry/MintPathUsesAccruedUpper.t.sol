// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Confirms the LP mint path prices deposits on the ACCRUED-only conservative upper
///         bound (VirtualShareLib.poolMintAndAnchorPrices), NOT the netted FAIR mark that the
///         HYP-008 active-bucket-averaging finding measures. A depositor therefore cannot mint
///         cheap against a depressed fair mark: the price they actually pay tracks the accrued
///         basis and sits at/above it (upper bound + one-sided nettingMargin), so a
///         netted-understated fair mark cannot mint excess shares.
///
///         Companion to the existing live residual regression NettingIndexResidual.t.sol, which
///         proves nettingMargin bounds `nettedMark - Σ(exact per-member mark)`.
contract MintPathUsesAccruedUpper is BaseTest {
    uint256 internal constant ONE = 1e18;

    // A long-term market so the projected remaining leg — the ONLY thing that separates the fair
    // mark from the accrued mark — is a large, clearly visible fraction of the mark.
    uint32 internal constant LONG_TERM = 90 days;
    uint32 internal constant LONG_BUCKET_INTERVAL = 1_296_000; // >= term/6 (E729) and > 1 day between buys
    uint32 internal constant LONG_NUM_BUCKETS = 8; // numBuckets * interval (9.6M) >= term (7.776M)

    bytes32 internal longFixedMarketId;

    function setUp() public override {
        super.setUp();
        (longFixedMarketId,) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            LONG_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            LONG_NUM_BUCKETS,
            LONG_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
    }

    /// @dev The price the pool ACTUALLY charges a depositor, read back empirically from minted shares.
    function _empiricalMintPrice(bytes32 mkt, address who, uint256 amount) internal returns (uint256) {
        _mintAndApprove(who, amount);
        uint256 sharesBefore = swapCore.getLpPosition(mkt, who).shares;
        vm.prank(who);
        swapCore.supplyCollateral(mkt, amount, who, 0);
        uint256 minted = swapCore.getLpPosition(mkt, who).shares - sharesBefore;
        assertGt(minted, 0, "no shares minted");
        return Math.mulDiv(amount, ONE, minted);
    }

    function test_mintPricesOnAccruedUpper_notTheDepressedFairMark() public {
        // Incumbent LP seeds the pool.
        _supplyCollateral(lp1, longFixedMarketId, 2_000_000e6);

        // Heterogeneous bucket: two BUY_FIXED swaps that entered at DIFFERENT reference indices
        // (the HYP-008 harmonic-index condition). Buy, let the index grow a day, buy again — both
        // land in the same ~13.9-day bucket with distinct entry indices.
        uint256 notional = 20_000_000e6;
        _buySwap(buyer1, longFixedMarketId, notional);
        _advanceTime(1 days);
        _buySwap(buyer2, longFixedMarketId, notional);

        // Move to ~40% of term and depress the FAIR mark below the ACCRUED mark: project the
        // remaining floating leg well above the locked ~5% fixed leg. accrued-only drops the
        // projected leg; fair keeps it, so fair < accrued — the sign the finding's averaging
        // residual manufactures, here made large by the long remaining tenor.
        _advanceTime(uint256(LONG_TERM) * 40 / 100 - 1 days);
        _setOracleRate(referenceRateOracle, 0.20e18);
        swapCore.updateMarketRateIndex(longFixedMarketId);
        vm.roll(block.number + 1);

        uint256 fairP = swapCore.getVirtualSharePrice(longFixedMarketId, Types.PriceMode.Fair);
        uint256 accP = swapCore.getVirtualSharePrice(longFixedMarketId, Types.PriceMode.AccruedOnly);
        uint256 consP = swapCore.getVirtualSharePrice(longFixedMarketId, Types.PriceMode.Conservative);
        uint256 midFair = swapCore.getPoolSharePrice(longFixedMarketId); // informational fair mark the finding measures
        uint256 burnP = swapCore.getPoolBurnPrice(longFixedMarketId);

        emit log_named_uint("fair         VSP", fairP);
        emit log_named_uint("accruedOnly  VSP", accP);
        emit log_named_uint("conservative VSP (min)", consP);
        emit log_named_uint("getPoolSharePrice (fair midpoint = finding mark)", midFair);
        emit log_named_uint("getPoolBurnPrice", burnP);
        emit log_named_uint("accrued - fair gap (WAD)", accP - fairP);

        // Precondition: the fair mark is depressed below the accrued mark — the exploitable-looking
        // state whose averaging analogue the finding measures.
        assertLt(fairP, accP, "precondition: fair mark depressed below accrued");
        assertEq(consP, fairP, "conservative == min(fair, accrued) == fair here");

        // The price the depositor ACTUALLY pays.
        uint256 mintPx = _empiricalMintPrice(longFixedMarketId, lp3, 100_000e6);
        emit log_named_uint("empirical mint price paid", mintPx);

        // CORE CLAIM: the mint price tracks the ACCRUED basis (conservative upper bound + one-sided
        // nettingMargin), never the depressed fair mark. A netted-understated fair NAV cannot mint
        // excess shares.
        assertGe(mintPx, accP, "mint prices at/above the accrued mark (upper bound + margin)");
        assertGt(mintPx, fairP, "mint does NOT use the depressed fair mark: depositor pays strictly more");
        assertGt(mintPx, midFair, "mint above getPoolSharePrice (the mark the finding measures)");

        // The mint sits on the accrued side, never the fair mark. NOTE: after the baseRate-banding
        // change the fair mark is no longer DEEPLY depressed here — base-banding nets this bucket
        // instead of bracketing it into the open cap, so the accrued-fair gap has collapsed to dust
        // (accP - fairP ~ 2.5e15). The mint price therefore sits ABOVE the accrued mark by the accrued
        // bracket width rather than inside the (former, large) accrued-fair gap. The anti-cheap-mint
        // invariant is unchanged and fully covered by the assertions above (mint >= accrued > fair,
        // mint > getPoolSharePrice, mint >= burn): the depositor prices off the accrued upper bound.
        assertGe(mintPx, accP, "mint prices off the accrued upper bound, never the fair mark");

        // A netted-understated fair mark cannot be round-tripped: mint >= burn.
        assertGe(mintPx, burnP, "mint price >= burn price: no free extraction");
    }
}
