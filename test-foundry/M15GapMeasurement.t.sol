// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";
import { Utils } from "../contracts/lib/Utils.sol";

/// @notice Measures the fair vs accrued-only (conservative) share-price gap that drives the deposit
///         dilution, on both a single-swap bucket (M-15 inactive: memberCount==1) and a heterogeneous
///         multi-swap bucket (M-15 active). Run once with M-15 in the tree, then with M-15 stashed,
///         and diff the logged numbers to see how much the convexity correction moves the mark.
contract M15GapMeasurementTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_900_000_000;
    uint32 internal constant LONG_TERM = 30 days;
    uint32 internal constant LONG_BUCKET_INTERVAL = 5 days; // >= term/MAX_ACTIVE_WINDOWS (E729 DoS floor)
    uint32 internal constant LONG_NUM_BUCKETS = 35;
    uint256 internal constant ALLOC = 2_000_000e6;
    uint256 internal constant NOTIONAL = 50_000_000e6;

    bytes32 internal mkt;

    function setUp() public override {
        // Anchor setup one seasoning window early so the seed deposit prices as seasoned at
        // SETUP_TIME; tests keep their original absolute timestamps (and bucket alignment).
        vm.warp(SETUP_TIME - (1 hours + 1));
        super.setUp();
        (mkt, ) = swapCore.createMarket(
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
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
        _supplyCollateral(lp1, mkt, ALLOC);
        vm.warp(SETUP_TIME);
        vm.roll(block.number + 1);
    }

    function _logGap(string memory tag) internal {
        uint256 fair = swapCore.getVirtualSharePrice(mkt, Types.PriceMode.Fair);
        uint256 accrued = swapCore.getVirtualSharePrice(mkt, Types.PriceMode.AccruedOnly);
        uint256 conservative = swapCore.getVirtualSharePrice(mkt, Types.PriceMode.Conservative);
        emit log_string(tag);
        emit log_named_uint("  fair        ", fair);
        emit log_named_uint("  accruedOnly ", accrued);
        emit log_named_uint("  conservative", conservative);
        emit log_named_uint("  gap (fair-conservative)", fair > conservative ? fair - conservative : 0);
    }

    /// Single swap: bucket memberCount == 1, so the M-15 convexity correction is skipped by design.
    function test_measure_singleSwap_gap() public {
        _buySwap(buyer1, mkt, NOTIONAL);
        _advanceTimeAndIndex(2 days);
        swapCore.updateMarketRateIndex(mkt);
        baseSwapRateOracle.setTenorRate(LONG_TERM - 2 days, 0.03e18); // positive projection
        _logGap("SINGLE-SWAP (M-15 inactive, memberCount==1)");
    }

    /// Heterogeneous bucket: two swaps whose baseRate (the banding key — see Utils.lpRateOf) lands in
    /// ONE geometric rate band, staggered entry times inside one bucket window — so they share one
    /// sub-bucket (memberCount == 2) with nonzero (baseRate, entryTime) variance/covariance, and M-15's
    /// correction fires. With the geometric band scheme the two base rates must sit within the SAME band
    /// (9%/11% here, comfortably inside one (8%,12.15%] band); a much wider spread would split into two
    /// single-member sub-buckets and the correction never runs.
    function test_measure_heterogeneousBucket_gap() public {
        // Swap 1: earliest entry (accrues longest).
        baseSwapRateOracle.setTenorRate(LONG_TERM, 0.09e18);
        _buySwap(buyer1, mkt, NOTIONAL);

        // Advance within the same 5-day bucket window; second buyer enters at a nearby base rate that
        // stays in the same (8%,12.15%] band.
        _advanceTime(6 hours);
        baseSwapRateOracle.setTenorRate(LONG_TERM, 0.11e18);
        _buySwap(buyer2, mkt, NOTIONAL);

        // Move into the term (0 < elapsed < term) and refresh the index.
        _advanceTimeAndIndex(2 days);
        swapCore.updateMarketRateIndex(mkt);
        baseSwapRateOracle.setTenorRate(LONG_TERM - 2 days - 6 hours, 0.03e18); // positive projection

        // Assert the premise the tag claims — one occupied sub-bucket holding both swaps — so a future
        // band/rate change can't silently revert this to two single-member buckets (correction inert).
        (uint256 occupied, uint32 members) = _singleOccupiedBucket();
        assertEq(occupied, 1, "both swaps must share one sub-bucket");
        assertEq(members, 2, "sub-bucket must hold two members for M-15 to fire");

        _logGap("HETEROGENEOUS-BUCKET (M-15 active, memberCount==2)");
    }

    /// Scan the market's sub-buckets; return (# occupied, memberCount of the last occupied one).
    function _singleOccupiedBucket() internal view returns (uint256 occupied, uint32 members) {
        for (uint256 id = 0; id < uint256(LONG_NUM_BUCKETS) * Utils.NUM_RATE_BANDS; id++) {
            Types.Bucket memory b = _bucketAt(mkt, id);
            if (b.lpNotional > 0) {
                occupied++;
                members = b.memberCount;
            }
        }
    }
}
