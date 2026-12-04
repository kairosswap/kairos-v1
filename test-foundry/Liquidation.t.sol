// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import "../contracts/lib/SwapEvents.sol";

/**
 * @title LiquidationTest
 * @notice Deterministic Foundry port of test/contract/Liquidation.test.ts.
 *
 *         Covers the liquidateSwap lifecycle end-to-end:
 *           - buyer-side liquidation (BUY_FLOATING market, floating rate spikes)
 *           - pool-side liquidation (BUY_FIXED market, floating rate spikes)
 *           - solvent / settled / expired swaps are not liquidatable (all E507)
 *           - bucket aggregates are cleaned up on liquidation
 *           - liquidator reward is exactly the prefunded bounty, bounded by collateral
 *
 *         NOTE ON BUY_FIXED BUYER LIQUIDATION: the Hardhat suite (and this port's
 *         spec) nominally includes a buyer-side liquidation on the BUY_FIXED market.
 *         At this fixture's leverage (DEFAULT_LIQ_THRESHOLD = 0.95, i.e. L <= 1)
 *         that scenario is unreachable under the Cumulative rate convention:
 *           - the BUY_FIXED buyer prefunds the full-term fixed leg at 1/leverage,
 *             which at L <= 1 covers the whole term, so the accrued fixed
 *             obligation stays below collateral, and
 *           - RateIndexLib clamps a Cumulative oracle reading up to the monotonic
 *             floor, so the derived floating leg can never go negative and add to
 *             the buyer's obligation.
 *         At L > 1 (all live mainnet markets) the prefund covers only T/L of the
 *         fixed leg and buyer-side liquidation IS reachable — see
 *         test-foundry/fixedrate/FixedRateLoanBandFloor.t.sol.
 *         The Hardhat test silently this.skip()s in that configuration; here the
 *         L <= 1 behaviour is pinned explicitly by
 *         test_liquidateSwap_fixedMarketBuyer_notLiquidatableOnRateCrash.
 */
contract LiquidationTest is BaseTest {
    // ── Deterministic scenario constants ─────────────────────────────
    uint256 internal constant LP_SUPPLY = 1_000_000e6; // 1M USDC per market
    uint256 internal constant NOTIONAL = 10_000e6; // 10K USDC notional
    uint256 internal constant RATE_MULTIPLIER = 50; // 50x ref-rate spike (5% -> 250%)
    uint256 internal constant TIME_ELAPSED = (uint256(DEFAULT_SWAP_TERM) * 3) / 4; // 64800s

    // Mirror of SwapEvents.SwapLiquidated for vm.expectEmit
    event SwapLiquidated(
        bytes32 indexed marketId,
        bytes32 indexed swapId,
        address indexed liquidatedParty,
        bool buyerLiquidated,
        bool poolLiquidated,
        uint256 collateralTransferred,
        address liquidator
    );

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, LP_SUPPLY);
        _supplyCollateral(lp1, floatingMarketId, LP_SUPPLY);
    }

    // ── Helpers ───────────────────────────────────────────────────────

    /// @dev Full swap-position read (BaseTest._getSwapState omits bounty/entry time)
    function _getFullSwap(
        bytes32 swapId
    )
        internal
        view
        returns (
            uint256 collateralBalance,
            uint256 poolCollateralBacking,
            uint256 liquidationBounty,
            uint256 entryTimestamp,
            bool settled
        )
    {
        (
            ,
            ,
            // marketId
            // userAddress
            settled,
            ,
            // isEarlyExit
            collateralBalance,
            ,
            ,
            ,
            // notionalAmount
            // baseRate
            // swapRate
            entryTimestamp,
            ,
            // entryFloatingIndex
            poolCollateralBacking,
            ,
            ,
            // utilFee
            // riskPremium
            liquidationBounty
        ) = swapCore.swapPositions(swapId);
    }

    /// @dev Bucket aggregate read, same accessor pattern as EpochPointerReset/SurgicalTimeDiscount
    function _getBucketAggregates(
        bytes32 marketId,
        uint256 bucketId
    ) internal view returns (uint256 lpNotional, uint256 totalBuyerCollateral, uint256 totalPoolBacking) {
        Types.Bucket memory bucket = _bucketAt(marketId, bucketId);
        return (bucket.lpNotional, bucket.totalBuyerCollateral, bucket.totalPoolBacking);
    }

    /// @dev Reuses the LiquidationFuzz recipe: advance time, spike the reference
    ///      rate (MockOracle auto-projects the cumulative index), snapshot index.
    function _pushSwapUnderwater(bytes32 marketId) internal {
        _advanceTimeAndIndex(TIME_ELAPSED);
        _setOracleRate(referenceRateOracle, DEFAULT_REF_RATE * int256(RATE_MULTIPLIER));
        swapCore.updateMarketRateIndex(marketId);
    }

    // ── 1. Buyer-side liquidation (floating market: buyer pays floating) ──

    function test_liquidateSwap_buyerUnderwaterFloatingMarket_liquidatesAndPaysBounty() public {
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, NOTIONAL);

        (uint256 collateral, uint256 poolBacking, uint256 bounty, , ) = _getFullSwap(swapId);
        assertGt(collateral, 0, "swap must post buyer collateral");
        assertGt(poolBacking, 0, "swap must lock pool backing");
        // Bounty is prefunded at buySwap: collateral * liquidationIncentive / WAD
        assertEq(bounty, (collateral * DEFAULT_LIQ_INCENTIVE) / WAD, "prefunded bounty formula");

        // Floating-payer buyer goes underwater when the reference rate spikes
        _pushSwapUnderwater(floatingMarketId);

        (, uint256 poolCollateralBefore, uint256 lockedBefore) = _getPoolMetrics(floatingMarketId);
        uint256 liquidatorBalBefore = token.balanceOf(liquidator);
        uint256 buyerBalBefore = token.balanceOf(buyer1);

        // Event: buyer is the liquidated party, collateralTransferred = full buyer collateral
        vm.expectEmit(true, true, true, true, address(swapCore));
        emit SwapLiquidated(floatingMarketId, swapId, buyer1, true, false, collateral, liquidator);

        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        // Liquidator receives exactly the prefunded bounty, nothing else
        assertEq(token.balanceOf(liquidator) - liquidatorBalBefore, bounty, "liquidator gets prefunded bounty");
        // Liquidated buyer receives nothing
        assertEq(token.balanceOf(buyer1), buyerBalBefore, "liquidated buyer gets nothing");

        // Swap is settled and its collateral fields are zeroed
        (uint256 collateralAfter, uint256 backingAfter, uint256 bountyAfter, , bool settled) = _getFullSwap(swapId);
        assertTrue(settled, "swap marked settled");
        assertEq(collateralAfter, 0, "buyer collateral zeroed");
        assertEq(backingAfter, 0, "pool backing zeroed");
        assertEq(bountyAfter, 0, "bounty zeroed");

        // Locked collateral released; buyer collateral absorbed into the pool
        (, uint256 poolCollateralAfter, uint256 lockedAfter) = _getPoolMetrics(floatingMarketId);
        assertEq(lockedAfter, lockedBefore - poolBacking, "locked collateral released");
        assertEq(poolCollateralAfter, poolCollateralBefore + collateral, "pool receives buyer collateral");
    }

    // ── 2. BUY_FIXED side: rate moves the other way ───────────────────

    /// @notice Deterministic pin of the BUY_FIXED buyer-side behaviour at L <= 1 (this
    ///         fixture's 0.95): even under a maximal adverse floating move (rate crash
    ///         to a deeply negative value), the buyer cannot be liquidated. The
    ///         Cumulative convention clamps the index at its monotonic floor (floating
    ///         leg >= 0) and at L <= 1 the 1/leverage prefund covers the full-term
    ///         fixed obligation, so liquidateSwap reverts with E507 for the entire
    ///         term. At L > 1 this does not hold (FixedRateLoanBandFloor.t.sol). (See contract-level note; the Hardhat
    ///         suite skipped rather than asserted this.)
    function test_liquidateSwap_fixedMarketBuyer_notLiquidatableOnRateCrash() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Nearly the whole term elapses, then the floating rate crashes hard
        _advanceTimeAndIndex(uint256(DEFAULT_SWAP_TERM) - 100);
        _setOracleRate(referenceRateOracle, -1e18); // -100% — maximally against the fixed payer
        swapCore.updateMarketRateIndex(fixedMarketId); // clamped up to the monotonic floor

        vm.prank(liquidator);
        vm.expectRevert(Errors.E507.selector);
        swapCore.liquidateSwap(swapId);
    }

    // ── 3. Not liquidatable before threshold ──────────────────────────

    function test_liquidateSwap_solventSwap_revertsE507() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // One bucket interval elapses with normal rates — position stays healthy
        _advanceTimeAndIndex(uint256(DEFAULT_BUCKET_INTERVAL));
        swapCore.updateMarketRateIndex(fixedMarketId);

        vm.prank(liquidator);
        vm.expectRevert(Errors.E507.selector);
        swapCore.liquidateSwap(swapId);
    }

    // ── 4. Pool-side liquidation (fixed market: pool pays floating) ───

    function test_liquidateSwap_poolUnderwaterFixedMarket_paysBuyerAndLiquidator() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        (uint256 collateral, uint256 poolBacking, uint256 bounty, , ) = _getFullSwap(swapId);

        // Fixed-payer buyer receives floating: a rate spike puts the POOL underwater
        _pushSwapUnderwater(fixedMarketId);

        (, uint256 poolCollateralBefore, uint256 lockedBefore) = _getPoolMetrics(fixedMarketId);
        uint256 liquidatorBalBefore = token.balanceOf(liquidator);
        uint256 buyerBalBefore = token.balanceOf(buyer1);

        // Pool-side reward comes out of the pool backing: backing * incentive / WAD
        uint256 liquidatorReward = (poolBacking * DEFAULT_LIQ_INCENTIVE) / WAD;

        // Event: liquidatedParty = address(0), collateralTransferred = pool backing
        vm.expectEmit(true, true, true, true, address(swapCore));
        emit SwapLiquidated(fixedMarketId, swapId, address(0), false, true, poolBacking, liquidator);

        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        // Liquidator receives incentive carved from the pool backing
        assertEq(token.balanceOf(liquidator) - liquidatorBalBefore, liquidatorReward, "liquidator reward");

        // Buyer (not liquidated) receives: remaining pool backing + own collateral + prefunded bounty
        uint256 expectedBuyerPayout = (poolBacking - liquidatorReward) + collateral + bounty;
        assertEq(token.balanceOf(buyer1) - buyerBalBefore, expectedBuyerPayout, "buyer payout");

        // Swap settled, backing consumed
        (uint256 collateralAfter, uint256 backingAfter, uint256 bountyAfter, , bool settled) = _getFullSwap(swapId);
        assertTrue(settled, "swap marked settled");
        assertEq(collateralAfter, 0, "buyer collateral zeroed");
        assertEq(backingAfter, 0, "pool backing zeroed");
        assertEq(bountyAfter, 0, "bounty zeroed");

        // Pool paid out its backing: totalCollateral and lockedCollateral both drop by backing
        (, uint256 poolCollateralAfter, uint256 lockedAfter) = _getPoolMetrics(fixedMarketId);
        assertEq(lockedAfter, lockedBefore - poolBacking, "locked collateral released");
        assertEq(poolCollateralAfter, poolCollateralBefore - poolBacking, "pool pays out its backing");
    }

    // ── 5. Bucket cleanup ─────────────────────────────────────────────

    function test_liquidateSwap_removesSwapFromBucketAggregates() public {
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, NOTIONAL);

        (uint256 collateral, uint256 poolBacking, , , ) = _getFullSwap(swapId);
        // Sub-bucket id: time window + entry-rate band of the LP leg (baseRate on a floating market).
        uint256 bucketId;
        {
            (, , , , , , int256 baseRate, , uint256 entryTs, , , , , ) = swapCore.swapPositions(swapId);
            bucketId = Utils.getBucketId(
                entryTs, baseRate, uint256(DEFAULT_BUCKET_INTERVAL), uint256(DEFAULT_NUM_BUCKETS), Types.RateConvention.Cumulative
            );
        }

        // Bucket holds exactly this swap's terms after buySwap
        (uint256 lpNotional, uint256 bucketCollateral, uint256 bucketBacking) = _getBucketAggregates(
            floatingMarketId,
            bucketId
        );
        assertEq(lpNotional, NOTIONAL, "bucket notional after buySwap");
        assertEq(bucketCollateral, collateral, "bucket buyer collateral after buySwap (bounty excluded)");
        assertEq(bucketBacking, poolBacking, "bucket pool backing after buySwap");

        _pushSwapUnderwater(floatingMarketId);

        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        // All aggregate terms removed on liquidation
        (lpNotional, bucketCollateral, bucketBacking) = _getBucketAggregates(floatingMarketId, bucketId);
        assertEq(lpNotional, 0, "bucket notional cleared after liquidation");
        assertEq(bucketCollateral, 0, "bucket buyer collateral cleared after liquidation");
        assertEq(bucketBacking, 0, "bucket pool backing cleared after liquidation");
    }

    // ── 6. Cannot liquidate a settled swap ────────────────────────────

    /// @dev Observed revert is E507 (not E501): isSwapLiquidatable short-circuits
    ///      to "not liquidatable" for settled swaps, and Utils.liquidateSwap maps
    ///      that to Errors.E507. E501 is only thrown by the settlement path.
    function test_liquidateSwap_settledSwap_revertsE507() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Expire and settle normally
        _advanceTimeAndIndex(uint256(DEFAULT_SWAP_TERM) + 1);
        _settleSwap(swapId);

        (, , , , bool settled) = _getFullSwap(swapId);
        assertTrue(settled, "precondition: swap settled via makePayment");

        vm.prank(liquidator);
        vm.expectRevert(Errors.E507.selector);
        swapCore.liquidateSwap(swapId);
    }

    // ── 7. Cannot liquidate an expired (unsettled) swap ───────────────

    /// @dev Guard that fires: the expiry check in isSwapLiquidatable
    ///      (block.timestamp >= entryTimestamp + swapTerm => not liquidatable),
    ///      surfaced as E507 by Utils.liquidateSwap. Expired swaps must be
    ///      settled via makePayment, never liquidated.
    function test_liquidateSwap_expiredSwap_revertsE507() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Warp past maturity WITHOUT settling
        _advanceTimeAndIndex(uint256(DEFAULT_SWAP_TERM) + 100);
        swapCore.updateMarketRateIndex(fixedMarketId);

        vm.prank(liquidator);
        vm.expectRevert(Errors.E507.selector);
        swapCore.liquidateSwap(swapId);
    }

    // ── 8. I-18 regression: market lookup keyed by the swap's marketId ─

    /// @notice Behavior pin for the I-18 gas refactor (liquidateSwap loads the
    ///         market via the cached local `marketId` instead of re-reading
    ///         `swap.marketId` from storage). Asserts a full successful
    ///         buyer-side liquidation keyed to the swap's stored marketId:
    ///         correct market referenced in the SwapLiquidated event, swap
    ///         settled, bounty paid, and the market's own pool (not any other
    ///         market's) absorbing the buyer collateral. Must pass identically
    ///         before and after the refactor.
    function test_liquidateSwap_marketLookupKeyedBySwapMarketId() public {
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, NOTIONAL);

        // The marketId stored on the swap position is the one the function caches
        (bytes32 storedMarketId, , , , , , , , , , , , , ) = swapCore.swapPositions(swapId);
        assertEq(storedMarketId, floatingMarketId, "swap stores its marketId");

        _pushSwapUnderwater(floatingMarketId);

        (uint256 collateral, , uint256 bounty, , ) = _getFullSwap(swapId);
        (, uint256 poolCollateralBefore, ) = _getPoolMetrics(floatingMarketId);
        (, uint256 otherPoolBefore, ) = _getPoolMetrics(fixedMarketId);
        uint256 liquidatorBalBefore = token.balanceOf(liquidator);

        // Event is keyed by the same marketId the market was loaded with
        vm.expectEmit(true, true, true, true, address(swapCore));
        emit SwapLiquidated(storedMarketId, swapId, buyer1, true, false, collateral, liquidator);

        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        (, , , , bool settled) = _getFullSwap(swapId);
        assertTrue(settled, "swap settled by liquidation");
        assertEq(token.balanceOf(liquidator) - liquidatorBalBefore, bounty, "liquidator paid the prefunded bounty");

        // The correct market's pool absorbed the collateral; the other market untouched
        (, uint256 poolCollateralAfter, ) = _getPoolMetrics(floatingMarketId);
        assertEq(poolCollateralAfter, poolCollateralBefore + collateral, "swap's market pool absorbs collateral");
        (, uint256 otherPoolAfter, ) = _getPoolMetrics(fixedMarketId);
        assertEq(otherPoolAfter, otherPoolBefore, "unrelated market pool untouched");
    }

    // ── 9. Liquidator payout bounded by collateral ────────────────────

    /// @notice Deterministic mirror of testFuzz_liquidatorRewardNeverExceedsCollateral:
    ///         even when the buyer position is blown far past its collateral (50x rate
    ///         spike — the pool-facing obligation vastly exceeds what the buyer posted),
    ///         the liquidator payout is exactly the prefunded bounty and never dips
    ///         into anything beyond it; pool never pays more than the swap's backing.
    function test_liquidateSwap_liquidatorRewardBoundedByCollateral() public {
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, NOTIONAL);

        _pushSwapUnderwater(floatingMarketId);

        (uint256 collateral, , uint256 bounty, , ) = _getFullSwap(swapId);
        uint256 expectedReward = (collateral * DEFAULT_LIQ_INCENTIVE) / WAD;

        uint256 liquidatorBalBefore = token.balanceOf(liquidator);
        uint256 contractBalBefore = token.balanceOf(address(swapCore));

        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        uint256 actualReward = token.balanceOf(liquidator) - liquidatorBalBefore;
        assertEq(actualReward, expectedReward, "reward == collateral * incentive / WAD");
        assertEq(actualReward, bounty, "reward is exactly the prefunded bounty");
        assertLe(actualReward, collateral, "reward never exceeds buyer collateral");

        // Only the bounty leaves the contract: buyer collateral stays in the pool,
        // so available (pool) collateral is never drained by the liquidation payout.
        assertEq(
            contractBalBefore - token.balanceOf(address(swapCore)),
            actualReward,
            "only the prefunded bounty leaves the contract"
        );
    }

    // ── 10. SwapClosed exposes the liquidator reward (Helix I-66) ─────

    /// @dev Non-indexed data payload of SwapClosed, for decoding recorded logs.
    struct SwapClosedData {
        address caller;
        uint8 closureType;
        uint256 buyerCollateralReleased;
        uint256 lpCollateralReleased;
        uint256 amountSettled;
        uint256 totalPaymentsMade;
        uint8 netRecipient;
        uint256 floatingPayment;
        uint256 fixedPayment;
        uint256 earlyExitFee;
        int256 floatingRate;
        int256 netSettlement;
        uint256 liquidatorReward;
    }

    /// @dev Liquidates `swapId` under vm.recordLogs and returns the decoded SwapClosed payload.
    function _liquidateAndDecodeSwapClosed(bytes32 swapId) internal returns (SwapClosedData memory data) {
        vm.recordLogs();
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(swapCore) && logs[i].topics[0] == SwapEvents.SwapClosed.selector) {
                return abi.decode(logs[i].data, (SwapClosedData));
            }
        }
        revert("SwapClosed not emitted");
    }

    /// @notice Buyer-side liquidation: liquidatorReward is the prefunded bounty, and the
    ///         buyer↔pool settlement fields are unchanged by its addition (the bounty was
    ///         never part of amountSettled).
    function test_swapClosed_buyerLiquidation_emitsLiquidatorReward() public {
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, NOTIONAL);
        (uint256 collateral, uint256 poolBacking, uint256 bounty, , ) = _getFullSwap(swapId);

        _pushSwapUnderwater(floatingMarketId);
        SwapClosedData memory data = _liquidateAndDecodeSwapClosed(swapId);

        assertEq(data.closureType, 2, "closureType: liquidated");
        assertEq(data.liquidatorReward, bounty, "reward is the prefunded bounty");
        assertEq(data.buyerCollateralReleased, 0, "liquidated buyer gets nothing");
        assertEq(data.lpCollateralReleased, poolBacking, "gross backing unlock unchanged");
        assertEq(data.amountSettled, collateral, "settlement excludes the bounty");
        assertEq(data.netRecipient, 0, "LP side receives");
        assertEq(data.netSettlement, -int256(collateral), "signed settlement matches");
    }

    /// @notice Pool-side liquidation: liquidatorReward is the incentive carved from the gross
    ///         LP backing, so lpCollateralReleased == amountSettled + liquidatorReward — the
    ///         gross pool outflow is now reconstructable from the event directly.
    function test_swapClosed_poolLiquidation_emitsLiquidatorReward() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        (uint256 collateral, uint256 poolBacking, uint256 bounty, , ) = _getFullSwap(swapId);
        uint256 expectedReward = (poolBacking * DEFAULT_LIQ_INCENTIVE) / WAD;

        _pushSwapUnderwater(fixedMarketId);
        uint256 liquidatorBalBefore = token.balanceOf(liquidator);
        SwapClosedData memory data = _liquidateAndDecodeSwapClosed(swapId);

        assertEq(data.closureType, 2, "closureType: liquidated");
        assertEq(data.liquidatorReward, expectedReward, "reward carved from pool backing");
        assertEq(
            token.balanceOf(liquidator) - liquidatorBalBefore,
            data.liquidatorReward,
            "emitted reward matches tokens actually transferred"
        );
        assertEq(data.amountSettled, poolBacking - expectedReward, "net pool-to-buyer settlement");
        assertEq(data.lpCollateralReleased, poolBacking, "gross backing unlock");
        assertEq(
            data.lpCollateralReleased,
            data.amountSettled + data.liquidatorReward,
            "gross outflow = settlement + reward"
        );
        assertEq(
            data.buyerCollateralReleased,
            (poolBacking - expectedReward) + collateral + bounty,
            "buyer payout: remaining backing + own collateral + returned bounty"
        );
        assertEq(data.netRecipient, 1, "buyer receives");
        assertEq(data.netSettlement, int256(poolBacking - expectedReward), "signed settlement matches");
    }

    /// @notice Non-liquidation closure control: normal expiry emits liquidatorReward == 0
    ///         (the prefunded bounty is returned to the buyer, not paid out).
    function test_swapClosed_normalExpiry_zeroLiquidatorReward() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        vm.recordLogs();
        _advanceTimeAndIndex(uint256(DEFAULT_SWAP_TERM) + 1);
        _settleSwap(swapId);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found = false;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(swapCore) && logs[i].topics[0] == SwapEvents.SwapClosed.selector) {
                SwapClosedData memory data = abi.decode(logs[i].data, (SwapClosedData));
                assertEq(data.closureType, 0, "closureType: expired");
                assertEq(data.liquidatorReward, 0, "no liquidator on settlement");
                found = true;
            }
        }
        assertTrue(found, "SwapClosed emitted on settlement");
    }
}
