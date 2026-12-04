// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Utils } from "../contracts/lib/Utils.sol";

/// @title MarketAdapterFloatingCovarianceNavEndToEndTest
/// @notice BUY_FLOATING twin of MarketAdapterCovarianceNavEndToEnd: end-to-end proof through the real
///         market and the adapter's NAV path (getVirtualSharePrice AccruedOnly) that a heterogeneous
///         same-bucket pair no longer misprices the conservative mark. On this side the fixed leg the
///         LP PAYS is straight-line in each swap's stored baseRate (compoundedAccrualBasis is
///         Cumulative BUY_FIXED only), so the averaged aggregate drops the base-rate/entry-time
///         cross-moment Σ nᵢ·bᵢ·tᵢ — the LINEAR covariance, not the compounded one. With the higher
///         rate entering later, the averaged fixed leg overstates what the LP pays and reports a
///         synthetic loss no individual swap has. The unit tests (BucketBaseLegCovariance) pin the pure
///         math; this test pins that storage buckets built by real buys carry the weightedRateTime
///         moment the correction needs, and that the reported accrued NAV tracks the exact per-swap sum.
contract MarketAdapterFloatingCovarianceNavEndToEndTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_900_000_000;
    uint32 internal constant TERM = uint32(365 days);
    uint32 internal constant INTERVAL = uint32(61 days); // >= TERM/6 max-active-windows floor (E729)
    uint32 internal constant NUM_BUCKETS = 12; // 12*INTERVAL >= TERM + INTERVAL (E705)
    uint256 internal constant N1 = 60_000_000e6;
    uint256 internal constant N2 = 140_000_000e6;

    bytes32 internal mkt; // the BUY_FLOATING market
    bytes32 internal s1;
    bytes32 internal s2;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();
        (, mkt) = swapCore.createMarket(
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
    }

    /// Buys `rates.length` swaps into ONE sub-bucket (BUY_FLOATING bands key on baseRate — all rates
    /// must share one band), spread evenly across the maximum legal entry-time window. Returns the
    /// swap ids and the bucket window start; entry i sits at bucketStart + 1h + i·(INTERVAL − 2h)/(n−1).
    function _enterSwaps(int256[] memory rates, uint256[] memory notionals)
        internal
        returns (bytes32[] memory ids, uint256 bucketStart)
    {
        uint256 n = rates.length;
        ids = new bytes32[](n);
        bucketStart = (block.timestamp / INTERVAL + 1) * INTERVAL;
        for (uint256 i = 0; i < n; i++) {
            vm.warp(bucketStart + 1 hours + (i * (INTERVAL - 2 hours)) / (n - 1));
            floatingBaseSwapRateOracle.setValue(rates[i]);
            ids[i] = _buySwap(i % 2 == 0 ? buyer1 : buyer2, mkt, notionals[i]);
        }
    }

    /// exact per-swap accrued LP PnL (floating received − fixed paid), mirroring settlement's per-swap
    /// math: straight-line fixed at the swap's own baseRate, fees riding the floating leg.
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
        int256 fixedPayment = SwapFormulas.accruedFixedLeg(notional, baseRate, 0, 0, elapsed, TERM, false);
        int256 floatingRate = SwapFormulas.deriveRateFromIndex(entryIndex, currentIndex, elapsed, Types.RateConvention.Cumulative);
        int256 floatingPayment = SwapFormulas.calculateSwapPayment(notional, floatingRate, elapsed, utilFee, riskPremium);
        return floatingPayment - fixedPayment;
    }

    /// The UNCORRECTED aggregate mark (the pre-fix bug): averaged straight-line fixed leg, averaged fees
    /// on the harmonic-mean floating leg — what calculateBucketUnrealizedPnL computed before the linear
    /// base and fee corrections. Built manually so it is independent of the corrections under test.
    function _naiveAggregate(Types.Bucket memory bk, uint256 currentIndex) internal view returns (int256) {
        uint256 n = bk.lpNotional;
        int256 avgRate = bk.weightedLpRate / int256(n);
        uint256 avgEntryTime = bk.weightedEntryTime / n;
        uint256 elapsed = block.timestamp - avgEntryTime;
        uint256 avgEntryIndex = Math.mulDiv(n, 1e27, bk.weightedInverseIndex); // harmonic mean (RAY)
        int256 fixedPayment = SwapFormulas.accruedFixedLeg(n, avgRate, 0, 0, elapsed, TERM, false);
        int256 floatingRate = SwapFormulas.deriveRateFromIndex(avgEntryIndex, currentIndex, elapsed, Types.RateConvention.Cumulative);
        int256 floatingPayment = SwapFormulas.calculateSwapPayment(
            n, floatingRate, elapsed, bk.weightedUtilFee / n, bk.weightedRiskPremium / n
        );
        return floatingPayment - fixedPayment;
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
        // The HIGHER rate enters LATER — the correlation that makes the uncorrected averaged fixed
        // leg overstate what the LP pays (the synthetic loss). BUY_FLOATING bands key on baseRate
        // directly, so both rates must sit in ONE band; (5.26%,8%] → band 4 keeps them co-located
        // with a ~0.9pp spread (a wide cross-band spread would split into single-member sub-buckets).
        int256[] memory rates = new int256[](2);
        rates[0] = 0.06e18;
        rates[1] = 0.069e18;
        uint256[] memory notionals = new uint256[](2);
        notionals[0] = N1;
        notionals[1] = N2;
        (bytes32[] memory ids, ) = _enterSwaps(rates, notionals);
        s1 = ids[0];
        s2 = ids[1];
        _advanceTime(150 days);
        swapCore.updateMarketRateIndex(mkt);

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

        // The scenario exercises the finding's direction and a material bias. (The 1pp band scheme
        // caps the in-band rate spread at ~1pp vs the old 6pp cross-band spread, so the achievable
        // bias here is ~$15k rather than the former six-figure gap — still materially above the ~$0
        // post-fix residual.)
        assertLt(naive, exact, "premise: naive reports a synthetic loss (understates LP PnL)");
        assertGt(naiveErr, 12_000e6, "premise: uncorrected aggregation bias is material (>$12k)");
        // ...but the pool's REPORTED accrued NAV (the adapter path) tracks the exact per-swap sum.
        assertLt(reportedErr, naiveErr / 20, "reported NAV tracks the exact per-swap sum, not the naive aggregate");
        assertGt(reportedPnL, naive + int256(naiveErr / 2), "reported NAV recovered the naive understatement");
    }

    /// @notice Removal-path pin: with THREE swaps in one sub-bucket, expire and settle the earliest and
    ///         assert the accrued NAV still tracks the exact per-swap sum of the two survivors — with the
    ///         correction reading the DECREMENTED weightedRateTime. Valued twice at the same instant:
    ///         first through the virtual-settlement branch (pre-makePayment, pinning
    ///         VirtualShareLib._virtuallyRemoveSwap's moment subtraction), then through storage
    ///         (post-makePayment, pinning Utils.removeSwapFromBucket's).
    function test_reportedAccruedNav_staysExactAfterMemberRemoval() public {
        // Earliest entry carries the mid rate so the SURVIVORS keep the finding's correlation
        // (higher rate later) and a material covariance after removal. BUY_FLOATING bands on baseRate
        // directly, so all three rates sit in ONE band ((5.26%,8%] → band 4); survivors 6.0%/6.9%
        // keep a wide spread with the higher rate entering later.
        int256[] memory rates = new int256[](3);
        rates[0] = 0.065e18;
        rates[1] = 0.06e18;
        rates[2] = 0.069e18;
        uint256[] memory notionals = new uint256[](3);
        notionals[0] = 60_000_000e6;
        notionals[1] = 100_000_000e6;
        notionals[2] = 140_000_000e6;
        (bytes32[] memory ids, uint256 bucketStart) = _enterSwaps(rates, notionals);

        // Land exactly on the first swap's expiry: its elapsed == TERM and the current index IS its
        // expiry index, so the exact per-swap helper reproduces settlement bit-for-bit (no drift term).
        vm.warp(bucketStart + 1 hours + TERM);
        swapCore.updateMarketRateIndex(mkt);
        (uint256 idx, ) = referenceRateOracle.getCumulativeIndex();

        int256 exactSettled = _exactAccruedPnL(ids[0], idx); // full-term realized LP PnL of the expiring swap
        int256 exactSurvivors = _exactAccruedPnL(ids[1], idx) + _exactAccruedPnL(ids[2], idx);
        (uint256 shares, uint256 collateralBefore, ) = swapCore.getPoolMetrics(mkt);

        // Virtual branch: the expired head is settled in memory (collateralDelta carries its realized
        // PnL) and the survivor bucket's moments are virtually decremented before the accrued mark.
        uint256 accVirtual = swapCore.getVirtualSharePrice(mkt, Types.PriceMode.AccruedOnly);
        int256 virtualPnL = int256(Math.mulDiv(accVirtual, shares, WAD)) - int256(collateralBefore);
        assertApproxEqAbs(
            virtualPnL, exactSurvivors + exactSettled, 100e6,
            "virtual accrued NAV tracks survivors' exact sum + realized settlement"
        );

        // Storage branch: settle for real, then re-mark the two-member remainder.
        bytes32[] memory settleIds = new bytes32[](1);
        settleIds[0] = ids[0];
        swapCore.makePayment(settleIds);

        (Types.Bucket memory bk, uint256 occupied) = _occupiedBucket();
        assertEq(occupied, 1, "survivors still share one sub-bucket");
        assertEq(uint256(bk.memberCount), 2, "member count decremented to the two survivors");

        int256 naive = _naiveAggregate(bk, idx);
        uint256 accPrice = swapCore.getVirtualSharePrice(mkt, Types.PriceMode.AccruedOnly);
        (, uint256 collateralAfter, ) = swapCore.getPoolMetrics(mkt);
        int256 reportedPnL = int256(Math.mulDiv(accPrice, shares, WAD)) - int256(collateralAfter);

        emit log_named_int("survivors exact per-swap sum", exactSurvivors);
        emit log_named_int("survivors naive aggregate error", naive - exactSurvivors);
        emit log_named_int("survivors reported NAV error", reportedPnL - exactSurvivors);

        uint256 naiveErr = _abs(naive - exactSurvivors);
        // ~1pp in-band spread caps the survivors' covariance bias at ~$10k (vs the old six-figure
        // cross-band gap); still materially above the ~$0 post-fix residual.
        assertGt(naiveErr, 8_000e6, "premise: survivors' covariance bias is still material (>$8k)");
        assertLt(
            _abs(reportedPnL - exactSurvivors), naiveErr / 20,
            "post-removal reported NAV tracks the survivors' exact sum, not the naive aggregate"
        );
    }

    function _abs(int256 v) internal pure returns (uint256) {
        return v >= 0 ? uint256(v) : uint256(-v);
    }
}
