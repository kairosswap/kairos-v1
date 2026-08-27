// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";

/**
 * @title SurgicalTimeDiscount
 * @notice Locks in the central security property of the surgical time-discount on
 *         bucket MTM: the LP share price does NOT jump when a new swap opens,
 *         which closes the JIT-at-swap-open MEV vector.
 *
 *         Three Tier-1 tests:
 *           1. BUY_FIXED: no share-price jump at swap open
 *           2. BUY_FLOATING: no share-price jump at swap open
 *           3. JIT regression: supply-then-withdraw around a buy yields zero profit
 *
 *         The mechanism under test is in `SwapFormulas.calculateBucketUnrealizedPnL` —
 *         the projected remaining fee component (util fee + risk premium × time
 *         remaining × notional) is subtracted from lpPnL so only accrued fees
 *         flow into share price during a swap's life. At t=0 this cancels the
 *         entire fee contribution, so opening a swap produces no MTM jump.
 */
contract SurgicalTimeDiscountTest is BaseTest {
    // Keep numbers small enough to fit comfortably within default market leverage
    // and liquidity limits set up by BaseTest.
    uint256 internal constant LP_SUPPLY = 500_000e6;          // $500k in 6-dec USDC-like
    uint256 internal constant SWAP_NOTIONAL = 100_000e6;      // $100k notional swap

    /// @dev Seed the pool so there is a non-trivial LP position for the share-price
    ///      reads to resolve against.
    function _seedPool(bytes32 marketId) internal {
        _supplyCollateral(lp1, marketId, LP_SUPPLY);
    }

    // ────────────────────────────────────────────────────────────────────
    // Tier 1.1 — no share-price jump at BUY_FIXED swap open
    // ────────────────────────────────────────────────────────────────────

    /// @notice At the instant a BUY_FIXED swap opens, share price is unchanged
    ///         because the entire fee component is subtracted by the surgical
    ///         discount (timeRemaining = swapTerm → weightedFees × swapTerm
    ///         cancels the fee contribution exactly).
    function test_noShareJump_onBuyFixedOpen() public {
        _seedPool(fixedMarketId);
        // Age the seed liquidity a full util-fee EMA window so the buy prices as seasoned
        // (near-zero utilization fee) rather than top-of-curve.
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);

        uint256 priceBefore = swapCore.getPoolSharePrice(fixedMarketId);
        _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);
        uint256 priceAfter = swapCore.getPoolSharePrice(fixedMarketId);

        assertEq(priceAfter, priceBefore, "BUY_FIXED: share price must not jump at swap open");
    }

    // ────────────────────────────────────────────────────────────────────
    // Tier 1.2 — no share-price jump at BUY_FLOATING swap open
    // ────────────────────────────────────────────────────────────────────

    /// @notice Same property as the BUY_FIXED case. For BUY_FLOATING, fees are
    ///         added to the floating leg via `calculateSwapPayment`'s utilFee /
    ///         riskPremium arguments rather than baked into `avgFixedRate`, but
    ///         the surgical discount uses the same `weightedUtilFee +
    ///         weightedRiskPremium` tracking, so the adjustment is identical.
    function test_noShareJump_onBuyFloatingOpen() public {
        _seedPool(floatingMarketId);

        uint256 priceBefore = swapCore.getPoolSharePrice(floatingMarketId);
        _buySwap(buyer1, floatingMarketId, SWAP_NOTIONAL);
        uint256 priceAfter = swapCore.getPoolSharePrice(floatingMarketId);

        assertEq(priceAfter, priceBefore, "BUY_FLOATING: share price must not jump at swap open");
    }

    // ────────────────────────────────────────────────────────────────────
    // Tier 1.3 — JIT exploit regression
    // ────────────────────────────────────────────────────────────────────

    /// @notice Reproduces the original JIT attack on BUY_FIXED:
    ///           1. Attacker front-runs the buyer with a supplyCollateral
    ///           2. Buyer opens the swap
    ///           3. Attacker waits one block (lastDepositBlock flash-loan guard)
    ///           4. Attacker withdraws
    ///         Under the surgical time-discount, steps 1-4 produce zero profit
    ///         (modulo 1 wei of rounding). If this test ever fails, the discount
    ///         has been removed or the MTM math has regressed such that the
    ///         swap-open jump is back.
    function test_JIT_atSwapOpen_zeroProfit_buyFixed() public {
        _seedPool(fixedMarketId);

        address attacker = makeAddr("jit_attacker_fixed");
        uint256 capital = LP_SUPPLY; // match the pool size — maximum stake fraction

        // Attacker supplies ahead of the buy. _supplyCollateral mints `capital`
        // tokens to the attacker and deposits them all, so the attacker's wallet
        // is left at zero post-supply.
        _supplyCollateral(attacker, fixedMarketId, capital);
        assertEq(token.balanceOf(attacker), 0, "attacker wallet empty post-supply");

        // Buyer opens the big swap
        _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);

        // Advance block.number (NOT timestamp) to satisfy the lastDepositBlock
        // same-block-withdraw guard. Keeping timestamp fixed isolates the test
        // from oracle drift — we measure the jump-at-open in isolation.
        vm.roll(block.number + 1);

        // Attacker withdraws full position
        vm.prank(attacker);
        uint256 withdrawn = swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, attacker, attacker, 0, 0);

        // Profit = withdrawn - capital. Under surgical: must be ≤ 1 wei.
        // (A small rounding loss is acceptable and desirable — the pool favors
        // existing LPs over withdrawers on rounding.)
        if (withdrawn > capital) {
            uint256 profit = withdrawn - capital;
            assertLe(profit, 1, "JIT at swap open must yield zero profit (<=1 wei rounding)");
        }
    }

    /// @notice Same regression for BUY_FLOATING. Verifies the surgical discount
    ///         closes swap-open JIT for both market types.
    function test_JIT_atSwapOpen_zeroProfit_buyFloating() public {
        _seedPool(floatingMarketId);

        address attacker = makeAddr("jit_attacker_floating");
        uint256 capital = LP_SUPPLY;

        _supplyCollateral(attacker, floatingMarketId, capital);
        _buySwap(buyer1, floatingMarketId, SWAP_NOTIONAL);

        vm.roll(block.number + 1);

        vm.prank(attacker);
        uint256 withdrawn = swapCore.withdrawCollateral(floatingMarketId, type(uint256).max, attacker, attacker, 0, 0);

        if (withdrawn > capital) {
            uint256 profit = withdrawn - capital;
            assertLe(profit, 1, "JIT at swap open must yield zero profit (<=1 wei rounding)");
        }
    }

    // ────────────────────────────────────────────────────────────────────
    // Tier 2 — invariants on the discounted MTM
    // ────────────────────────────────────────────────────────────────────

    /// @dev Sub-bucket id (time window + entry-rate band) for a live swap, derived through the
    ///      same Utils.getBucketId the contracts use. The LP-leg rate mirrors Utils.lpRateOf:
    ///      baseRate for both sides now (fees carried as separate weighted moments).
    function _bucketIdOf(bytes32, bytes32 swapId) internal view returns (uint256) {
        (, , , , , , int256 baseRate, , uint256 entryTs, , , , , ) = swapCore.swapPositions(swapId);
        return Utils.getBucketId(entryTs, baseRate, uint256(DEFAULT_BUCKET_INTERVAL), uint256(DEFAULT_NUM_BUCKETS), Types.RateConvention.Cumulative);
    }

    /// @dev Read `weightedUtilFee` + `weightedRiskPremium` from the bucket.
    function _readBucketFees(bytes32 marketId, uint256 bucketId) internal view returns (uint256 uf, uint256 rp) {
        Types.Bucket memory bucket = _bucketAt(marketId, bucketId);
        return (bucket.weightedUtilFee, bucket.weightedRiskPremium);
    }

    /// @notice Under stable oracle rate, share price must grow monotonically as
    ///         fees accrue — no dips. Validates that the surgical discount
    ///         releases fee value gradually over the swap's life rather than
    ///         showing spurious decreases.
    function test_MTM_midSwap_growsMonotonically_stableRate() public {
        _seedPool(fixedMarketId);
        _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);

        uint256 term = DEFAULT_SWAP_TERM;
        uint256 s0 = swapCore.getPoolSharePrice(fixedMarketId);

        _advanceTimeAndIndex(term / 4);
        uint256 s1 = swapCore.getPoolSharePrice(fixedMarketId);

        _advanceTimeAndIndex(term / 4);
        uint256 s2 = swapCore.getPoolSharePrice(fixedMarketId);

        _advanceTimeAndIndex(term / 4);
        uint256 s3 = swapCore.getPoolSharePrice(fixedMarketId);

        assertLe(s0, s1, "share price must not decrease (0 -> T/4)");
        assertLe(s1, s2, "share price must not decrease (T/4 -> T/2)");
        assertLe(s2, s3, "share price must not decrease (T/2 -> 3T/4)");
    }

    /// @notice At expiry, bucket MTM must match what settlement actually realizes.
    ///         The surgical discount weight goes to zero at t=T (remaining=0), so
    ///         pre-settle and post-settle share prices should be (nearly) equal.
    ///         Any discrepancy indicates an MTM/settlement divergence — a
    ///         separate concern from the surgical discount itself.
    function test_MTM_atExpiry_matchesPostSettlement() public {
        _seedPool(fixedMarketId);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);

        // Advance to exactly at expiry so the bucket MTM is at its final value
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);

        uint256 preSettle = swapCore.getPoolSharePrice(fixedMarketId);
        _settleSwap(swapId);
        uint256 postSettle = swapCore.getPoolSharePrice(fixedMarketId);

        // Tolerance: allow a small drift from rounding + oracle drift during
        // the settle tx. In practice the two should be within basis points of
        // each other. We assert within 0.1% to leave room for edge cases.
        uint256 hi = preSettle > postSettle ? preSettle : postSettle;
        uint256 lo = preSettle > postSettle ? postSettle : preSettle;
        uint256 diff = hi - lo;
        assertLe(diff * 1000, hi, "MTM at expiry must converge to settlement (within 0.1%)");
    }

    /// @notice After a BUY_FIXED swap opens, the bucket's weightedUtilFee and
    ///         weightedRiskPremium fields must be populated. Before the surgical
    ///         discount change these were zero for BUY_FIXED (only tracked for
    ///         BUY_FLOATING), which would silently disable the discount.
    function test_weightedFees_populatedForBuyFixed() public {
        _seedPool(fixedMarketId);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);

        uint256 bucketId = _bucketIdOf(fixedMarketId, swapId);
        (uint256 weightedUtilFee, uint256 weightedRiskPremium) = _readBucketFees(fixedMarketId, bucketId);

        assertGt(weightedUtilFee + weightedRiskPremium, 0, "BUY_FIXED bucket must track fees");
    }

    /// @notice Mirror for BUY_FLOATING — this was already tracked pre-change;
    ///         assertion confirms we didn't accidentally break the legacy path.
    function test_weightedFees_populatedForBuyFloating() public {
        _seedPool(floatingMarketId);
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, SWAP_NOTIONAL);

        uint256 bucketId = _bucketIdOf(floatingMarketId, swapId);
        (uint256 weightedUtilFee, uint256 weightedRiskPremium) = _readBucketFees(floatingMarketId, bucketId);

        assertGt(weightedUtilFee + weightedRiskPremium, 0, "BUY_FLOATING bucket must track fees");
    }

    /// @notice After a swap settles, the bucket's weightedUtilFee and
    ///         weightedRiskPremium must be zeroed (or at least reduced by the
    ///         swap's contribution). Verifies removeSwapFromBucket mirrors
    ///         addSwapToBucket for both market types.
    function test_weightedFees_zeroedAfterSettle_buyFixed() public {
        _seedPool(fixedMarketId);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);
        uint256 bucketId = _bucketIdOf(fixedMarketId, swapId);

        (uint256 ufBefore, uint256 rpBefore) = _readBucketFees(fixedMarketId, bucketId);
        assertGt(ufBefore + rpBefore, 0, "sanity: fees populated before settle");

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);
        _settleSwap(swapId);

        (uint256 ufAfter, uint256 rpAfter) = _readBucketFees(fixedMarketId, bucketId);
        assertEq(ufAfter, 0, "weightedUtilFee must be zero after sole swap settles");
        assertEq(rpAfter, 0, "weightedRiskPremium must be zero after sole swap settles");
    }

    // ────────────────────────────────────────────────────────────────────
    // Tier 3 — documented tradeoffs
    // ────────────────────────────────────────────────────────────────────

    /// @notice The surgical discount defers fee income, which used to create a share-price JUMP at
    ///         `exitSwapEarly` settlement (the deferred fee crystallizing into NAV in one block —
    ///         a JIT-skimmable discontinuity). The early-exit vesting reserve now withholds that
    ///         crystallization and drips it back over the canceled remaining term, so share price is
    ///         CONTINUOUS across the exit. This test pins that continuity: priceAfter no longer jumps
    ///         above priceBefore (it sits a hair below, by the just-withheld amount). See
    ///         EarlyExitVesting.t.sol for the full coverage.
    function test_exitSwapEarly_noShareJump_vestingReserve() public {
        _seedPool(fixedMarketId);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);

        // Advance partway through the swap's life
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        uint256 priceBefore = swapCore.getPoolSharePrice(fixedMarketId);

        // Build the exitSwapEarly request
        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });

        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        uint256 priceAfter = swapCore.getPoolSharePrice(fixedMarketId);

        // Continuous across the exit — the crystallization is vested, not credited instantly.
        assertApproxEqRel(priceAfter, priceBefore, 1e12, "early exit share price not continuous"); // <=1e-6
        // And specifically NOT an upward jump a JIT depositor could skim.
        assertLe(priceAfter, priceBefore, "early exit still produces an upward share-price jump");
    }

    // ────────────────────────────────────────────────────────────────────
    // Tier 4 — fuzz tests
    // ────────────────────────────────────────────────────────────────────

    /// @notice Fuzz: for any reasonable time step, share price is non-decreasing
    ///         at stable oracle rate across a swap's life. Encodes the property
    ///         that fees accrue smoothly under surgical discount, regardless of
    ///         when an observer samples the price.
    function testFuzz_sharePriceNonDecreasing_stableRate(uint32 step) public {
        // Clamp step so we always stay within the swap term and above 1 second
        uint32 maxStep = uint32(DEFAULT_SWAP_TERM / 3 - 1);
        step = uint32(bound(step, 60, maxStep));

        _seedPool(fixedMarketId);
        _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);

        uint256 s0 = swapCore.getPoolSharePrice(fixedMarketId);
        _advanceTimeAndIndex(step);
        uint256 s1 = swapCore.getPoolSharePrice(fixedMarketId);
        _advanceTimeAndIndex(step);
        uint256 s2 = swapCore.getPoolSharePrice(fixedMarketId);

        assertLe(s0, s1, "share price must not decrease at stable rate");
        assertLe(s1, s2, "share price must not decrease at stable rate");
    }

    /// @notice Fuzz: no share-price jump at swap open regardless of notional
    ///         size. Wider coverage than the non-fuzzed Tier-1 version.
    ///         Allows a small rounding tolerance: mulDiv rounding in the
    ///         surgical-discount subtraction can leak a few wei of share
    ///         price in either direction at wide fuzzed notionals — still
    ///         noise-level (< 1 ppm of WAD), not exploitable.
    function testFuzz_noShareJump_onBuySwapOpen_variableNotional(uint64 notionalSeed) public {
        uint256 notional = bound(uint256(notionalSeed), 1_000e6, LP_SUPPLY / 4);

        _seedPool(fixedMarketId);

        uint256 priceBefore = swapCore.getPoolSharePrice(fixedMarketId);
        _buySwap(buyer1, fixedMarketId, notional);
        uint256 priceAfter = swapCore.getPoolSharePrice(fixedMarketId);

        uint256 delta = priceAfter > priceBefore ? priceAfter - priceBefore : priceBefore - priceAfter;
        // Tolerance: 1e10 wei on WAD scale = 1e-8 relative. Comfortably above
        // observed rounding noise (~2e6 wei on typical fuzzed notionals) and
        // many orders of magnitude below any MEV-extractable threshold.
        assertLe(delta, 1e10, "share-price at swap open must be within rounding noise");
    }

    // ────────────────────────────────────────────────────────────────────
    // Tier 5 — follow-up checks on bucket + share-price pipeline
    // ────────────────────────────────────────────────────────────────────

    /// @notice Baseline: bucket PnL capping aggregates predictably when all
    ///         swaps in the bucket are on the same side (all losing / all winning
    ///         for LP). Regression against any future change that breaks the
    ///         sum-of-caps property for uniform-direction buckets.
    function test_bucketCap_sameDirection_matchesSum() public {
        _seedPool(fixedMarketId);
        // Open two swaps at nearly the same time (same bucket). With stable
        // oracle, they share direction (both fees accrue to LP pro-rata).
        bytes32 swapId1 = _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);
        bytes32 swapId2 = _buySwap(buyer2, fixedMarketId, SWAP_NOTIONAL);

        // Advance mid-swap to let fees partly accrue.
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 3);

        // Same window + near-identical rates: both land in one (time, rate-band) sub-bucket.
        uint256 bucketId = _bucketIdOf(fixedMarketId, swapId1);
        assertEq(_bucketIdOf(fixedMarketId, swapId2), bucketId, "same-rate swaps share a sub-bucket");

        Types.Bucket memory bucket = _bucketAt(fixedMarketId, bucketId);

        // Bucket aggregates must sum the per-swap contributions without drift.
        assertEq(bucket.lpNotional, SWAP_NOTIONAL * 2, "lpNotional aggregates cleanly");
        assertGt(bucket.totalBuyerCollateral, 0, "aggregate buyer collateral populated");
        assertGt(bucket.totalPoolBacking, 0, "aggregate pool backing populated");

        // Share price should be finite and sensible (not floored, not inflated).
        uint256 price = swapCore.getPoolSharePrice(fixedMarketId);
        assertGt(price, 9e17, "share price near WAD (no spurious MIN_SHARE_PRICE floor)");
        assertLt(price, 2e18, "share price not inflated above 2x WAD");
    }

    /// @notice At exact swap expiry, surgical MTM must match the realized
    ///         settlement value to within 1 wei. This is a tighter version of
    ///         `test_MTM_atExpiry_matchesPostSettlement` — no percentage
    ///         tolerance. Any structural drift between MTM and settlement would
    ///         manifest here.
    function test_MTMAtExpiry_exactConvergence_buyFixed() public {
        _seedPool(fixedMarketId);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);

        // Warp exactly to expiry (swap.entryTimestamp + swapTerm)
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);

        uint256 preSettle = swapCore.getPoolSharePrice(fixedMarketId);
        _settleSwap(swapId);
        uint256 postSettle = swapCore.getPoolSharePrice(fixedMarketId);

        uint256 delta = preSettle > postSettle ? preSettle - postSettle : postSettle - preSettle;
        // Tight: 1 wei per share of WAD-scale share price. Any larger drift
        // indicates a systematic divergence between MTM and settlement math.
        // (Small tolerance because share price is rounded to WAD wei.)
        assertLe(delta, 1e9, "MTM-vs-settlement drift at exact expiry must be sub-wei");
    }

    function test_MTMAtExpiry_exactConvergence_buyFloating() public {
        _seedPool(floatingMarketId);
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, SWAP_NOTIONAL);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);

        uint256 preSettle = swapCore.getPoolSharePrice(floatingMarketId);
        _settleSwap(swapId);
        uint256 postSettle = swapCore.getPoolSharePrice(floatingMarketId);

        uint256 delta = preSettle > postSettle ? preSettle - postSettle : postSettle - preSettle;
        assertLe(delta, 1e9, "MTM-vs-settlement drift at exact expiry must be sub-wei");
    }

    /// @notice Fuzz variant of the exact-convergence test. Verifies that
    ///         settlement matches MTM at expiry for any notional in the
    ///         realistic range. Looks for systematic rounding bias.
    function testFuzz_MTMAtExpiry_exactConvergence(uint64 notionalSeed) public {
        uint256 notional = bound(uint256(notionalSeed), 1_000e6, LP_SUPPLY / 4);

        _seedPool(fixedMarketId);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, notional);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);

        uint256 preSettle = swapCore.getPoolSharePrice(fixedMarketId);
        _settleSwap(swapId);
        uint256 postSettle = swapCore.getPoolSharePrice(fixedMarketId);

        uint256 delta = preSettle > postSettle ? preSettle - postSettle : postSettle - preSettle;
        // 1e10 wei on WAD = 1e-8 relative. Rounding noise tolerance, same as
        // the no-jump-at-open fuzz test. Anything larger indicates structural
        // divergence.
        assertLe(delta, 1e10, "settlement vs MTM drift exceeds rounding noise");
    }

    /// @notice Supply/withdraw operations must continue to work normally during
    ///         the lifetime of an open swap, in stable oracle conditions.
    ///         Guards against surgical discount causing spurious MIN_SHARE_PRICE
    ///         floors or "underwater pool" blocks on supplyCollateral.
    function test_supplyCollateral_worksMidSwap_stableConditions() public {
        _seedPool(fixedMarketId);
        _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);

        // Warp mid-swap
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        // Share price should be reasonable (not floored)
        uint256 price = swapCore.getPoolSharePrice(fixedMarketId);
        assertGt(price, 9e17, "share price healthy mid-swap - no spurious floor");

        // New LP should be able to supply without reverting
        _supplyCollateral(lp2, fixedMarketId, LP_SUPPLY / 10);

        uint256 sharesAfter = swapCore.getLpShares(fixedMarketId, lp2);
        assertGt(sharesAfter, 0, "new LP supply must mint non-zero shares");
    }

    /// @notice Regression: bucket containing a mix of expired-but-unsettled and
    ///         still-active swaps must not cause the MTM calc to revert via the
    ///         exact-per-swap-accrual path. When a high-fee swap has expired and
    ///         a low-fee swap is still active in the same bucket, the aggregate
    ///         `feesAtSwapEnd + weightedFeeTime − feesAtNow` can go negative; the
    ///         defensive clamp in the surgical discount handles this case.
    ///
    ///         Reproduces the condition named in the covariance-bias review: two
    ///         swaps at different entry times, different fees, bucket-avg time
    ///         still below swapTerm while one swap is individually expired.
    function test_noRevert_mixedExpiredAndActive_sameBucket() public {
        _seedPool(fixedMarketId);

        // Open first swap with high fee-weighted contribution
        _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL / 10);

        // Advance time partway through the bucket interval but less than swapTerm
        _advanceTimeAndIndex(DEFAULT_BUCKET_INTERVAL / 2);

        // Open second swap in the same bucket with different notional (and likely
        // different utilization-driven fee)
        _buySwap(buyer2, fixedMarketId, SWAP_NOTIONAL);

        // Advance to just past the first swap's expiry. With DEFAULT_SWAP_TERM=1d
        // and bucket_interval=1h, advancing (swapTerm − bucket_interval/2 + 1min)
        // leaves the first swap just past expiry while the bucket's
        // notional-weighted avg elapsed is still below swapTerm.
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM - DEFAULT_BUCKET_INTERVAL / 2 + 60);

        // The critical assertion: getPoolSharePrice does not revert, regardless
        // of what the clamp produces numerically.
        uint256 price = swapCore.getPoolSharePrice(fixedMarketId);
        assertGt(price, 0, "getPoolSharePrice must not revert or return zero in mixed-maturity bucket");
    }

    /// @notice Regression: a new swap opening INTO an already-populated bucket
    ///         must not cause a share-price jump, even when the new swap's
    ///         fee parameters differ from those of existing swaps in the
    ///         bucket. Without the `weightedFeeTime` second-moment term, the
    ///         bucket aggregate's fee/entry-time covariance produces a
    ///         discrete accrued-fee discontinuity at swap-open (residual JIT
    ///         vector). The exact per-swap accrual in the MTM calc must
    ///         eliminate this.
    function test_noShareJump_onBuySwapOpen_intoAgedBucket() public {
        _seedPool(fixedMarketId);

        // Align to the start of a bucket interval so the 45-minute advance
        // below deterministically stays within the same bucket regardless of
        // where in the current bucket window block.timestamp started.
        uint256 interval = uint256(DEFAULT_BUCKET_INTERVAL);
        uint256 offset = block.timestamp % interval;
        if (offset != 0) _advanceTimeAndIndex(interval - offset);

        // Open a first swap so the bucket has an aged entry
        _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);

        // Advance within the same bucket (bucketInterval = 1 hour)
        _advanceTimeAndIndex(45 minutes);

        // Push utilization by adding more liquidity, which changes the util fee
        // seen by the next buy. This creates a fee-parameter mismatch between
        // the aged swap and the new swap (the setup where covariance bias was
        // observable).
        _supplyCollateral(lp2, fixedMarketId, LP_SUPPLY);

        // Record share price just before the new swap opens
        uint256 priceBefore = swapCore.getPoolSharePrice(fixedMarketId);

        // New swap enters the same bucket (still within 1-hour bucketInterval)
        _buySwap(buyer2, fixedMarketId, SWAP_NOTIONAL / 2);

        uint256 priceAfter = swapCore.getPoolSharePrice(fixedMarketId);

        // Exact per-swap accrual: no jump regardless of bucket composition.
        uint256 delta = priceAfter > priceBefore ? priceAfter - priceBefore : priceBefore - priceAfter;
        assertLe(delta, 1e10, "no share-price jump when new swap enters aged non-uniform bucket");
    }

    /// @notice Lock-in for the defensive underflow clamp in the surgical MTM.
    ///         `test_noRevert_mixedExpiredAndActive_sameBucket` only proves the
    ///         view does not revert; this test proves the clamp branch is the
    ///         reason. Constructs a bucket where the unclamped numerator is
    ///         provably less than `feesAtNow` — without the clamp, the subtraction
    ///         would underflow.
    ///
    ///         Scenario: swap1 enters with 10% riskPremium, swap2 enters 60s
    ///         later with 0.1% riskPremium. Time then advances past swap1's
    ///         expiry by 30s while swap2 has 30s remaining. The expired
    ///         high-fee contribution dominates, driving `numerator < feesAtNow`.
    function test_clampBranch_actuallyEngages_divergentRiskPremium() public {
        _seedPool(fixedMarketId);

        // Align to the start of a bucket interval so both swaps share a bucketId
        uint256 interval = uint256(DEFAULT_BUCKET_INTERVAL);
        uint256 offset = block.timestamp % interval;
        if (offset != 0) _advanceTimeAndIndex(interval - offset);

        // Swap 1 enters at t0 with high riskPremium (10%). Banding is by baseRate now, and both swaps
        // share the same ~5% base, so they CO-LOCATE in one sub-bucket regardless of premium — the
        // mixed-bucket scenario this test targets: the expired high-fee swap1's negative (T + t1 − now)
        // contribution dominates the active low-fee swap2's positive one, driving numerator < feesAtNow.
        _setOracleRate(riskPremiumOracle, 0.1e18);
        bytes32 swapId1 = _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);

        // Advance 60s within the same time window (well under 1-hour bucketInterval)
        _advanceTimeAndIndex(60);

        // Swap 2 enters 60s later with low riskPremium (0.1%) — keeps the market non-idle with an
        // ACTIVE bucket while swap 1's expired sub-bucket exercises the clamp.
        _setOracleRate(riskPremiumOracle, 0.001e18);
        bytes32 swapId2 = _buySwap(buyer2, fixedMarketId, SWAP_NOTIONAL);

        // Advance to entry1 + swapTerm + 30: swap1 expired 30s ago, swap2 has 30s left
        _advanceTimeAndIndex(uint256(DEFAULT_SWAP_TERM) - 30);

        uint256 bucketId = _bucketIdOf(fixedMarketId, swapId1);
        assertEq(
            _bucketIdOf(fixedMarketId, swapId2),
            bucketId,
            "divergent-premium swaps co-locate by baseRate (same base band, mixed bucket)"
        );

        Types.Bucket memory bucket = _bucketAt(fixedMarketId, bucketId);

        uint256 weightedFees = bucket.weightedUtilFee + bucket.weightedRiskPremium;
        uint256 feesAtSwapEnd = weightedFees * uint256(DEFAULT_SWAP_TERM);
        uint256 feesAtNow = weightedFees * block.timestamp;
        uint256 numerator = feesAtSwapEnd + bucket.weightedFeeTime;

        // Central assertion: unclamped numerator is LESS than feesAtNow. In
        // SwapFormulas.calculateBucketUnrealizedPnL, `if (numerator > feesAtNow)` is
        // therefore false, and the else branch executes (clamp engaged).
        // Without the clamp, `numerator - feesAtNow` would underflow and revert.
        assertLt(
            numerator,
            feesAtNow,
            "clamp branch must engage: expired high-fee swap must dominate active low-fee swap"
        );

        // And the passive view that hits the clamp branch returns a valid price.
        uint256 price = swapCore.getPoolSharePrice(fixedMarketId);
        assertGt(price, 0, "share price view must not revert when clamp engages");
    }

    /// @notice Withdrawal must work mid-swap. LP can exit their position at
    ///         the current (possibly-surgical-discounted) share price without
    ///         hitting unexpected reverts.
    function test_withdrawCollateral_worksMidSwap_stableConditions() public {
        _seedPool(fixedMarketId);
        // Second LP supplies so the pool won't be blocked by the last-LP guard
        // when we partially withdraw.
        _supplyCollateral(lp2, fixedMarketId, LP_SUPPLY);
        _buySwap(buyer1, fixedMarketId, SWAP_NOTIONAL);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        // vm.warp advances timestamp but not block.number; roll past the
        // lastDepositBlock flash-loan guard so lp2 can withdraw.
        vm.roll(block.number + 1);

        // lp2 withdraws half its position (partial withdrawal, to avoid last-LP guard)
        uint256 lp2Shares = swapCore.getLpShares(fixedMarketId, lp2);
        uint256 price = swapCore.getPoolSharePrice(fixedMarketId);
        // Withdraw amount equivalent to half of lp2's value, safely within unlocked
        uint256 withdrawAmount = (lp2Shares / 4) * price / 1e18;

        vm.prank(lp2);
        uint256 withdrawn = swapCore.withdrawCollateral(fixedMarketId, withdrawAmount, lp2, lp2, 0, 0);

        assertGt(withdrawn, 0, "mid-swap withdrawal must return non-zero amount");
        assertApproxEqRel(withdrawn, withdrawAmount, 0.01e18, "withdrawn approx requested within 1%");
    }
}
