// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Utils } from "../contracts/lib/Utils.sol";

/// @title MarketAdapterCovarianceNavEndToEndTest
/// @notice End-to-end proof, through the real market and the adapter's NAV path
///         (getVirtualSharePrice AccruedOnly, the value KairosMarketAdapter.realAssets consumes), that a
///         heterogeneous same-bucket pair no longer understates the conservative mark — the finding's
///         root cause. Two BUY_FIXED swaps with different base rates AND different entry times share one
///         legal sub-bucket, giving a nonzero base-rate/entry-time covariance. The unit tests
///         (BucketFixedLegConvexity) pin the pure-math fix; this test pins that the pool's reported
///         accrued NAV tracks the exact per-swap sum, not the biased aggregate the finding exploited.
contract MarketAdapterCovarianceNavEndToEndTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_900_000_000;
    uint32 internal constant TERM = uint32(365 days);
    uint32 internal constant INTERVAL = uint32(61 days); // >= TERM/6 max-active-windows floor (E729)
    uint32 internal constant NUM_BUCKETS = 12; // 12*INTERVAL >= TERM + INTERVAL (E705)
    uint256 internal constant N1 = 60_000_000e6;
    uint256 internal constant N2 = 140_000_000e6;

    bytes32 internal mkt;
    bytes32 internal s1;
    bytes32 internal s2;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();
        (mkt, ) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            NUM_BUCKETS,
            INTERVAL,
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
        _supplyCollateral(lp1, mkt, 400_000_000e6);

        // Two swaps into ONE sub-bucket at different rates and near the maximum legal entry-time
        // spread (one bucketInterval) ⇒ a nonzero base-rate/entry-time covariance. Under the geometric
        // band scheme both swaps' baseRate (the banding key, see Utils.lpRateOf) must fall in ONE
        // band; base rates 6.8%/6.0% put both banding rates in (5.26%,8%] → band 4, spanning ~0.8pp for a
        // material covariance (a wide cross-band spread would split into two single-member sub-buckets).
        // Higher rate enters EARLIER (accrues longer) and lower rate later — the finding's correlation,
        // which makes the uncorrected aggregate UNDERSTATE the pool's accrued NAV (its false loss).
        uint256 bucketStart = (block.timestamp / INTERVAL + 1) * INTERVAL;
        vm.warp(bucketStart + 1 hours);
        baseSwapRateOracle.setValue(0.068e18);
        s1 = _buySwap(buyer1, mkt, N1);
        vm.warp(bucketStart + INTERVAL - 1 hours);
        baseSwapRateOracle.setValue(0.06e18);
        s2 = _buySwap(buyer2, mkt, N2);

        _advanceTime(150 days);
        swapCore.updateMarketRateIndex(mkt);
    }

    /// exact per-swap accrued LP PnL (fixed − floating), mirroring settlement's per-swap math.
    function _exactAccruedPnL(bytes32 swapId, uint256 currentIndex) internal view returns (int256) {
        (
            ,,,,,
            uint256 notional,
            int256 baseRate,,
            uint256 entryTimestamp,
            uint256 entryIndex,,
            uint256 utilFee,
            uint256 riskPremium,
        ) = swapCore.swapPositions(swapId);
        uint256 elapsed = block.timestamp - entryTimestamp;
        int256 fixedPayment = SwapFormulas.accruedFixedLeg(notional, baseRate, utilFee, riskPremium, elapsed, TERM, true);
        int256 floatingRate = SwapFormulas.deriveRateFromIndex(entryIndex, currentIndex, elapsed, Types.RateConvention.Cumulative);
        int256 floatingPayment = SwapFormulas.calculateSwapPayment(notional, floatingRate, elapsed, 0, 0);
        return fixedPayment - floatingPayment;
    }

    /// The UNCORRECTED aggregate mark (the pre-fix bug): one bucket-average rate accrued over one
    /// bucket-average elapsed, with the harmonic-mean floating leg — exactly what
    /// calculateBucketUnrealizedPnL computed before the convexity correction. Built manually (fees 0)
    /// so it is independent of the correction under test.
    function _naiveAggregate(Types.Bucket memory bk, uint256 currentIndex) internal view returns (int256) {
        uint256 n = bk.lpNotional;
        int256 avgRate = bk.weightedLpRate / int256(n);
        uint256 avgEntryTime = bk.weightedEntryTime / n;
        uint256 elapsed = block.timestamp - avgEntryTime;
        uint256 avgEntryIndex = Math.mulDiv(n, 1e27, bk.weightedInverseIndex); // harmonic mean (RAY)
        int256 fixedPayment = SwapFormulas.accruedFixedLeg(n, avgRate, 0, 0, elapsed, TERM, true);
        int256 floatingRate = SwapFormulas.deriveRateFromIndex(avgEntryIndex, currentIndex, elapsed, Types.RateConvention.Cumulative);
        int256 floatingPayment = SwapFormulas.calculateSwapPayment(n, floatingRate, elapsed, 0, 0);
        return fixedPayment - floatingPayment;
    }

    function _occupiedBucket() internal view returns (Types.Bucket memory bk, uint256 occupied) {
        for (uint256 id = 0; id < NUM_BUCKETS * Utils.NUM_RATE_BANDS; id++) {
            Types.Bucket memory b = _bucketAt(mkt, id);
            if (b.lpNotional > 0) {
                occupied++;
                bk = b;
            }
        }
    }

    function test_reportedAccruedNav_tracksExactPerSwapSum_notNaiveAggregate() public {
        (Types.Bucket memory bk, uint256 occupied) = _occupiedBucket();
        assertEq(occupied, 1, "premise: both swaps in one sub-bucket");
        assertEq(bk.lpNotional, N1 + N2, "premise: both notionals in that bucket");
        assertEq(uint256(bk.memberCount), 2, "premise: two members");

        (uint256 idx, ) = referenceRateOracle.getCumulativeIndex();
        int256 exact = _exactAccruedPnL(s1, idx) + _exactAccruedPnL(s2, idx);
        int256 naive = _naiveAggregate(bk, idx);

        // End-to-end: the pool's reported accrued NAV — the value KairosMarketAdapter.realAssets reads.
        uint256 accPrice = swapCore.getVirtualSharePrice(mkt, Types.PriceMode.AccruedOnly);
        (uint256 shares, uint256 collateral, ) = swapCore.getPoolMetrics(mkt);
        int256 reportedPnL = int256(Math.mulDiv(accPrice, shares, WAD)) - int256(collateral);

        emit log_named_int("exact per-swap sum", exact);
        emit log_named_int("naive aggregate error (the bug)", naive - exact);
        emit log_named_int("reported NAV error (post-fix)", reportedPnL - exact);

        uint256 naiveErr = _abs(naive - exact);
        uint256 reportedErr = _abs(reportedPnL - exact);

        // The scenario exercises a material bias: the uncorrected aggregate mispricing the finding
        // exploited is large. (The 1pp band scheme caps the in-band base-rate spread at ~1pp, vs the
        // old 6pp cross-band spread, so the achievable bias here is ~$18k rather than the former
        // six-figure gap — still materially above the ~$34 post-fix residual the correction leaves.)
        assertGt(naiveErr, 15_000e6, "premise: uncorrected aggregation bias is material (>$15k)");
        // ...but the pool's REPORTED accrued NAV (the adapter path) now tracks the exact per-swap sum,
        // closing >95% of that gap end-to-end.
        assertLt(reportedErr, naiveErr / 20, "reported NAV tracks the exact per-swap sum, not the naive aggregate");
        // And the fix removed the finding's UNDERSTATEMENT: the reported NAV is not below exact by more
        // than the tiny post-fix residual (the naive aggregate was materially below).
        assertGt(reportedPnL, naive + int256(naiveErr / 2), "reported NAV recovered the naive understatement");
    }

    function _abs(int256 v) internal pure returns (uint256) {
        return v >= 0 ? uint256(v) : uint256(-v);
    }
}
