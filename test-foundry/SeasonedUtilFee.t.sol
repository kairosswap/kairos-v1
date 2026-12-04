// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/SwapFormulas.sol";

/// @title SeasonedUtilFee
/// @notice Tests for the M-03 fix: utilization fees are priced against a seasoned (EMA)
///         view of pool liquidity, not the instantaneous balance, so a just-in-time LP
///         deposit cannot suppress the fee and then be withdrawn past the 1-block lock.
///
///         Market defaults (BaseTest): util slope 1%, kink 70%, maxKinkFee 5%, baseRate 5%,
///         term 1 day, leverage 0.95x. Notionals are sized off the *seasoned* available
///         liquidity so utilization (and therefore the fee) is meaningfully nonzero.
contract SeasonedUtilFeeTest is BaseTest {
    uint256 internal constant BASE_DEPOSIT = 1_000_000e6; // incumbent liquidity (C)
    uint256 internal constant WINDOW = 3600; // mirrors SwapCore.UTIL_AVG_WINDOW (1 hours)

    // ── Helpers ────────────────────────────────────────────────────────────

    /// @dev Notional capacity a given collateral amount can back at the default rate/term/leverage.
    function _liq(uint256 collateral) internal pure returns (uint256) {
        return
            SwapFormulas.calculateAvailableLiquidity(
                collateral,
                DEFAULT_BASE_RATE,
                DEFAULT_SWAP_TERM,
                DEFAULT_LIQ_THRESHOLD // leverageMultiplier
            );
    }

    /// @dev Reads the stored utilization fee (SwapPosition field 11) for a swap.
    function _readUtilFee(bytes32 swapId) internal view returns (uint256 utilFee) {
        (
            , // 0  marketId
            , // 1  userAddress
            , // 2  settled
            , // 3  isEarlyExit
            , // 4  collateralBalance
            , // 5  notionalAmount
            , // 6  baseRate
            , // 7  swapRate
            , // 8  entryTimestamp
            , // 9  entryFloatingIndex
            , // 10 poolCollateralBacking
            utilFee, // 11
            , // 12 riskPremium
            // 13 liquidationBounty
        ) = swapCore.swapPositions(swapId);
    }

    /// @dev Buys a swap, reads its util fee, then reverts state — a non-committing fee probe.
    function _probeUtilFee(address buyer, bytes32 marketId, uint256 notional) internal returns (uint256 utilFee) {
        uint256 snap = vm.snapshotState();
        bytes32 swapId = _buySwap(buyer, marketId, notional);
        utilFee = _readUtilFee(swapId);
        vm.revertToState(snap);
    }

    /// @dev Supplies collateral and ages it a full window, so it prices as seasoned incumbent
    ///      liquidity (seasoning starts at market creation; no deposit skips the ramp).
    function _seedSeasoned(address lp, bytes32 marketId, uint256 amount) internal {
        _supplyCollateral(lp, marketId, amount);
        _advanceTime(WINDOW + 1);
        vm.roll(block.number + 1);
    }

    // ── 1. Core security proof: JIT deposit does not lower the fee ───────────

    /// @notice A JIT LP deposit injected just before the buy is unseasoned, so it earns
    ///         ~zero weight: the buyer pays the same utilization fee as if the deposit
    ///         were not there. This is the fix for M-03.
    function test_jitDeposit_doesNotLowerFee() public {
        _seedSeasoned(lp1, fixedMarketId, BASE_DEPOSIT); // seasoned incumbent: EMA = C
        uint256 notional = _liq(BASE_DEPOSIT) / 2; // uPost ~ 50% against the C pool

        uint256 feeBaseline = _probeUtilFee(buyer1, fixedMarketId, notional);

        // Attacker injects 9C of fresh liquidity (spot = 10C), then buys in the same block.
        _supplyCollateral(lp2, fixedMarketId, 9 * BASE_DEPOSIT);
        uint256 feeJit = _probeUtilFee(buyer1, fixedMarketId, notional);

        assertEq(feeJit, feeBaseline, "JIT deposit must not lower the utilization fee");
        assertGt(feeBaseline, 0, "fee should be nonzero at ~50% utilization");
    }

    // ── 2. Seasoning credits liquidity over time ────────────────────────────

    /// @notice The same 9C deposit, once it has sat for the full window, *does* lower the
    ///         fee — proving the mechanism is a delay, not a permanent penalty.
    function test_seasonedDeposit_lowersFee() public {
        _seedSeasoned(lp1, fixedMarketId, BASE_DEPOSIT); // seasoned incumbent: EMA = C
        uint256 notional = _liq(BASE_DEPOSIT) / 2;

        uint256 feeBaseline = _probeUtilFee(buyer1, fixedMarketId, notional); // priced on C

        _supplyCollateral(lp2, fixedMarketId, 9 * BASE_DEPOSIT);
        _advanceTime(WINDOW + 1); // fully season → EMA decays to 10C
        vm.roll(block.number + 1);

        uint256 feeSeasoned = _probeUtilFee(buyer1, fixedMarketId, notional); // priced on ~10C

        assertLt(feeSeasoned, feeBaseline, "seasoned liquidity must lower the fee");
    }

    // ── 3. Cold start: the first deposit re-seasons through the full window ──

    /// @notice A market's first deposit is unseasoned like any other deposit: a buy in the
    ///         same block prices the whole trade at the top-of-curve rate f(100%), and only
    ///         after a full window does it pay the seasoned single-deposit fee. Seasoning
    ///         starts at market creation, so no deposit skips the ramp.
    function test_coldStart_firstDepositReSeasonsThroughWindow() public {
        _supplyCollateral(lp1, fixedMarketId, BASE_DEPOSIT);
        uint256 notional = _liq(BASE_DEPOSIT) / 2;

        uint256 feeImmediate = _probeUtilFee(buyer1, fixedMarketId, notional);
        uint256 maxRate = (DEFAULT_UTIL_SLOPE * DEFAULT_KINK_UTIL) / 1e18 + DEFAULT_MAX_KINK_FEE; // f(100%)
        assertEq(feeImmediate, maxRate, "unseasoned first deposit must price at f(100%)");

        _advanceTime(WINDOW + 1);
        vm.roll(block.number + 1);
        uint256 feeSeasoned = _probeUtilFee(buyer1, fixedMarketId, notional);

        assertLt(feeSeasoned, feeImmediate, "seasoned first deposit must price below the cold-start rate");
        assertGt(feeSeasoned, 0, "fee should be nonzero at ~50% utilization");
    }

    // ── 4. Mirror case: withdrawal prices on spot, not the lagging-high EMA ──

    /// @notice After a real withdrawal the EMA lags above spot. min(EMA, spot) picks spot,
    ///         so the fee reflects the real reduced backing rather than the stale-high
    ///         average — closing the "buy cheap right after liquidity leaves" variant.
    function test_withdrawal_pricesOnSpotNotLaggingAverage() public {
        _seedSeasoned(lp1, fixedMarketId, BASE_DEPOSIT); // seasoned incumbent: EMA = C
        uint256 notional = _liq(BASE_DEPOSIT) / 2;
        uint256 feeBaseline = _probeUtilFee(buyer1, fixedMarketId, notional); // on C

        _supplyCollateral(lp2, fixedMarketId, 9 * BASE_DEPOSIT);
        _advanceTime(WINDOW + 1); // season to 10C
        vm.roll(block.number + 1);
        uint256 feeSeasoned10C = _probeUtilFee(buyer1, fixedMarketId, notional); // low fee

        // lp2 pulls its 9C: spot drops to ~C, but the EMA still lags at 10C.
        vm.prank(lp2);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp2, lp2, 0, 0);

        uint256 feeAfterWithdraw = _probeUtilFee(buyer1, fixedMarketId, notional);

        assertGt(feeAfterWithdraw, feeSeasoned10C, "post-withdraw fee must reflect reduced backing");
        assertApproxEqRel(feeAfterWithdraw, feeBaseline, 0.02e18, "post-withdraw fee should ~match the C-pool baseline");
    }

    // ── 5. Over seasoned capacity: honest uPre, excess priced at top of curve ─

    /// @notice A trade larger than *seasoned* capacity but within *spot* capacity must not revert
    ///         and must not undercharge. uPre stays honest; the in-capacity slice pays the band
    ///         average over [uPre, 100%] and the excess pays the top-of-curve rate f(100%). So the
    ///         blended fee sits strictly ABOVE the band average a capacity-filling trade pays (the
    ///         key difference from charging the band average on the whole trade) and strictly BELOW
    ///         f(100%) (a fit slice remains).
    function test_overSeasonedCapacity_blendsExcessAtTopRate() public {
        _seedSeasoned(lp1, fixedMarketId, BASE_DEPOSIT); // seasoned EMA = C
        _supplyCollateral(lp2, fixedMarketId, 100 * BASE_DEPOSIT); // spot = 101C, EMA ~ C

        uint256 cap = _liq(BASE_DEPOSIT); // == seasoned available capacity

        // Reference fee for a trade that comfortably fits seasoned capacity.
        uint256 feeModerate = _probeUtilFee(buyer1, fixedMarketId, cap / 2);
        // A trade that exactly fills seasoned capacity: pure band average over [uPre, 100%].
        uint256 feeFillsCapacity = _probeUtilFee(buyer1, fixedMarketId, cap);

        // Trade exceeds seasoned available (C) but fits spot available (101C).
        uint256 overNotional = cap + cap / 2; // 1.5x seasoned cap

        bytes32 swapId = _buySwap(buyer1, fixedMarketId, overNotional);
        uint256 feeSaturated = _readUtilFee(swapId);

        uint256 maxRate = (DEFAULT_UTIL_SLOPE * DEFAULT_KINK_UTIL) / 1e18 + DEFAULT_MAX_KINK_FEE; // f(100%)

        assertTrue(swapId != bytes32(0), "over-capacity buy must not revert");
        assertGt(feeSaturated, feeModerate, "over-capacity trade should price above a comfortably-fitting one");
        // The blend: the excess lifts the rate above the capacity-filling band average. Charging the
        // band average on the whole trade (the old behavior) would make these equal.
        assertGt(feeSaturated, feeFillsCapacity, "excess must price above the in-capacity band average");
        assertLt(feeSaturated, maxRate, "blend stays below the f(100%) ceiling while a fit slice remains");
    }

    /// @notice The excess of an over-capacity trade is priced at f(100%), so a larger over-capacity
    ///         trade pays a strictly higher effective rate (no cheaper average on unbounded excess),
    ///         bounded above by f(100%) and approaching it as the excess dominates. This is the
    ///         "supply a bunch, buy the max notional" defense.
    function test_overSeasonedCapacity_excessMonotoneAndBounded() public {
        _seedSeasoned(lp1, fixedMarketId, BASE_DEPOSIT); // seasoned EMA = C
        _supplyCollateral(lp2, fixedMarketId, 100 * BASE_DEPOSIT); // spot = 101C, EMA ~ C

        uint256 cap = _liq(BASE_DEPOSIT); // == seasoned available capacity
        uint256 maxRate = (DEFAULT_UTIL_SLOPE * DEFAULT_KINK_UTIL) / 1e18 + DEFAULT_MAX_KINK_FEE; // f(100%)

        uint256 feeFill = _probeUtilFee(buyer1, fixedMarketId, cap); // band average, no excess
        uint256 fee1_5x = _probeUtilFee(buyer1, fixedMarketId, cap + cap / 2); // 50% excess
        uint256 fee3x = _probeUtilFee(buyer1, fixedMarketId, 3 * cap); // 200% excess
        uint256 fee50x = _probeUtilFee(buyer1, fixedMarketId, 50 * cap); // excess dominates

        // More excess => strictly higher effective rate.
        assertGt(fee1_5x, feeFill, "any excess must price above the band average");
        assertGt(fee3x, fee1_5x, "more excess must cost more");
        assertGt(fee50x, fee3x, "still more excess must cost more");

        // Always bounded by f(100%); a heavy-excess trade sits just under it.
        assertLt(fee50x, maxRate, "blend never exceeds f(100%)");
        assertGt(fee50x, (maxRate * 95) / 100, "excess-dominated trade should sit near f(100%)");
    }

    // ── 6. Re-seasoning evasion: withdraw + redeposit must re-season ─────────

    /// @notice After genuinely seasoning 9C, withdrawing it and immediately redepositing
    ///         must NOT keep the fee suppressed. The withdrawal ratchets the EMA down to the
    ///         reduced pool, so the redeposited liquidity re-seasons from the C baseline. Without
    ///         the withdrawal clamp, the stale-high EMA would let this cycle hold the fee cheap.
    function test_reSeasonEvasion_withdrawRedepositResets() public {
        _seedSeasoned(lp1, fixedMarketId, BASE_DEPOSIT); // seasoned incumbent: EMA = C
        uint256 notional = _liq(BASE_DEPOSIT) / 2;
        uint256 feeBaseline = _probeUtilFee(buyer1, fixedMarketId, notional); // priced on C (high)

        // Attacker genuinely seasons 9C for a full window.
        _supplyCollateral(lp2, fixedMarketId, 9 * BASE_DEPOSIT);
        _advanceTime(WINDOW + 1);
        vm.roll(block.number + 1);
        uint256 feeSeasoned = _probeUtilFee(buyer1, fixedMarketId, notional); // priced on 10C (low)
        assertLt(feeSeasoned, feeBaseline, "sanity: seasoned 9C lowers the fee");

        // Evasion: pull the 9C, then immediately redeposit it.
        vm.prank(lp2);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp2, lp2, 0, 0);
        _supplyCollateral(lp2, fixedMarketId, 9 * BASE_DEPOSIT); // redeposit "instantly"

        uint256 feeAfterRedeposit = _probeUtilFee(buyer1, fixedMarketId, notional);

        // Redeposited liquidity must not count as seasoned — the fee snaps back to the C baseline.
        assertGt(feeAfterRedeposit, feeSeasoned, "redeposit must not stay seasoned");
        assertApproxEqRel(feeAfterRedeposit, feeBaseline, 0.02e18, "redeposit must re-season from the C baseline");
    }

    /// @notice Full-empty sibling of test 6: draining the pool to zero shares and refilling
    ///         must not price the refill as seasoned. The refill is fresh liquidity like any
    ///         other and re-seasons through the EMA window.
    function test_reSeasonEvasion_fullEmptyRefillResets() public {
        _seedSeasoned(lp1, fixedMarketId, BASE_DEPOSIT); // seasoned incumbent: EMA = C
        uint256 notional = _liq(BASE_DEPOSIT) / 2;
        uint256 feeBaseline = _probeUtilFee(buyer1, fixedMarketId, notional); // priced on C

        // Season a 10C pool for reference.
        _supplyCollateral(lp2, fixedMarketId, 9 * BASE_DEPOSIT);
        _advanceTime(WINDOW + 1);
        vm.roll(block.number + 1);
        uint256 feeSeasoned10C = _probeUtilFee(buyer1, fixedMarketId, notional);
        assertLt(feeSeasoned10C, feeBaseline, "sanity: seasoned 10C pool prices low");

        // Drain the pool completely (past both vest windows so the last-LP exit is allowed).
        _advanceTime(13 hours);
        vm.roll(block.number + 1);
        vm.prank(lp2);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp2, lp2, 0, 0);
        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);
        (uint256 sharesLeft, uint256 collLeft, ) = _getPoolMetrics(fixedMarketId);
        assertEq(sharesLeft, 0, "pool fully drained");
        assertEq(collLeft, 0, "no collateral left");

        // Refill the empty pool with 10C and buy immediately.
        _supplyCollateral(lp2, fixedMarketId, 10 * BASE_DEPOSIT);
        uint256 feeRefillImmediate = _probeUtilFee(buyer1, fixedMarketId, notional);

        // The refill must be unseasoned: cold-start pricing, not the seasoned-10C fee.
        assertGt(feeRefillImmediate, feeBaseline, "refill must price as unseasoned, above the C baseline");

        // After a full window the refill is genuinely seasoned and prices like the 10C pool.
        _advanceTime(WINDOW + 1);
        vm.roll(block.number + 1);
        uint256 feeRefillSeasoned = _probeUtilFee(buyer1, fixedMarketId, notional);
        assertApproxEqRel(feeRefillSeasoned, feeSeasoned10C, 0.02e18, "refill seasons back to the 10C fee");
    }

    // ── 6b. The withdraw leg's gotcha-15 ordering, pinned directly ───────────

    /// @notice The burn folds the EMA on the PRE-withdrawal total and only then ratchets down to the
    ///         post-withdrawal pool (contracts/CLAUDE.md gotcha 15). That body now lives in
    ///         `VirtualShareLib.withdraw`, not SwapCore, and the discipline is by-convention with no
    ///         compile-time enforcement — so this reads `utilAcc` straight after a burn and pins which
    ///         total was folded.
    ///
    ///         Tests 6 and 7 do NOT cover this. Both advance a full window first, where
    ///         `projectUtilAvg` returns spot verbatim and the ratchet clamps to the same value under
    ///         either ordering — an accrual moved below the mutation would still pass them. The
    ///         discriminating state is: EMA below spot (unseasoned), a PARTIAL window elapsed, and a
    ///         burn small enough that the ratchet does not bind and mask the difference. The positive
    ///         control asserts exactly that the two orderings disagree here before pinning which one
    ///         shipped.
    function test_withdraw_accruesOnPreMutationTotal() public {
        vm.warp(1_700_000_000);
        _seedSeasoned(lp1, fixedMarketId, BASE_DEPOSIT); // EMA = C, total = C

        // Lift spot above the EMA without aging it: the supply hook folds on the pre-deposit total.
        _supplyCollateral(lp2, fixedMarketId, BASE_DEPOSIT); // EMA = C, total = 2C

        // A PARTIAL window — the full-window branch is what makes tests 6/7 blind here.
        _advanceTime(WINDOW / 2);
        vm.roll(block.number + 1);

        (uint256 emaBefore, uint64 lastBefore) = swapCore.utilAcc(fixedMarketId);
        (, uint256 totalBefore, ) = _getPoolMetrics(fixedMarketId);
        assertLt(emaBefore, totalBefore, "positive control: EMA must lag spot, or both orderings agree");

        // Small relative to the deposit, so the post-burn total stays above the projected EMA.
        uint256 burnAmount = BASE_DEPOSIT / 5;
        vm.prank(lp2);
        swapCore.withdrawCollateral(fixedMarketId, burnAmount, lp2, lp2, 0, 0);

        (uint256 emaAfter, uint64 lastAfter) = swapCore.utilAcc(fixedMarketId);
        (, uint256 totalAfter, ) = _getPoolMetrics(fixedMarketId);

        uint256 onPre = SwapFormulas.projectUtilAvg(emaBefore, lastBefore, totalBefore, WINDOW, block.timestamp);
        uint256 onPost = SwapFormulas.projectUtilAvg(emaBefore, lastBefore, totalAfter, WINDOW, block.timestamp);
        uint256 expected = onPre < totalAfter ? onPre : totalAfter;
        uint256 wrongOrder = onPost < totalAfter ? onPost : totalAfter;

        // Without this the assertion below is vacuous: in the regimes tests 6/7 exercise, the two
        // orderings land on the same number and a reordered accrual would go unnoticed.
        assertTrue(expected != wrongOrder, "positive control: the two orderings must disagree here");

        assertEq(emaAfter, expected, "EMA folded the PRE-withdrawal total, then ratcheted to post");
        assertEq(uint256(lastAfter), block.timestamp, "accrual re-anchored to now");
        assertLe(emaAfter, totalAfter, "the ratchet never leaves the EMA above the post-burn pool");
    }

    // ── 7. Settlement-loss re-seasoning: a deposit after a pool loss must ────
    //      re-season from the reduced pool, not the stale-high EMA ────────────

    /// @notice A pool-side loss (here an early exit that pays the buyer) reduces totalCollateral. The
    ///         settlement hook ages the EMA on the PRE-loss total (M-19), so the EMA is left above the
    ///         reduced spot. A fresh deposit that restores spot must re-season from the real, reduced
    ///         pool rather than be treated as already seasoned against that high average. The
    ///         supply-path clamp closes this; it is the settlement-loss sibling of the
    ///         withdraw->redeposit evasion in test 6.
    function test_settlementLoss_depositMustReSeason() public {
        vm.warp(1_700_000_000); // fixed anchor for the within-window timing below

        _seedSeasoned(lp1, fixedMarketId, BASE_DEPOSIT); // seasoned incumbent: EMA = C, total = C
        uint256 probeNotional = _liq(BASE_DEPOSIT) / 10; // small: fits both pre- and post-loss capacity

        uint256 feePreLoss = _probeUtilFee(buyer1, fixedMarketId, probeNotional); // priced on C

        // Open a large BUY_FIXED swap (locks ~half the pool as backing), drive the floating leg far
        // above fixed, and exit early so the pool pays out — a mid-term loss well inside the seasoning
        // window that leaves the EMA stale-high.
        bytes32 lossSwap = _buySwap(buyer2, fixedMarketId, _liq(BASE_DEPOSIT) / 2);
        _setOracleRate(referenceRateOracle, 10e18); // floating >> fixed => buyer owed, pool pays
        _advanceTime(600); // 10 min << WINDOW, so the EMA does not decay to spot
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({swapId: lossSwap, minExitAmount: 0});
        vm.prank(buyer2);
        swapCore.exitSwapEarly(reqs, buyer2);

        (, uint256 totalAfterLoss, ) = _getPoolMetrics(fixedMarketId);
        assertLt(totalAfterLoss, BASE_DEPOSIT, "pool should have paid out (totalCollateral dropped)");

        // Priced on the real reduced pool: min(stale EMA, reduced spot) = reduced spot. Higher than
        // pre-loss because the same notional is now a larger share of a smaller pool.
        uint256 feeAfterLoss = _probeUtilFee(buyer1, fixedMarketId, probeNotional);
        assertGt(feeAfterLoss, feePreLoss, "loss should raise utilization for the same notional");

        // Restore spot back up past the stale EMA with a fresh deposit.
        _supplyCollateral(lp2, fixedMarketId, BASE_DEPOSIT);

        uint256 feeAfterRedeposit = _probeUtilFee(buyer1, fixedMarketId, probeNotional);

        // The clamp ratcheted the EMA down to the post-loss pool on deposit, so the fresh liquidity is
        // unseasoned and the fee holds at the post-loss level. Without the clamp it would fall back
        // toward the cheaper pre-loss fee.
        assertApproxEqRel(feeAfterRedeposit, feeAfterLoss, 0.02e18, "deposit must re-season from the reduced pool");
    }

    // ── 8. M-19: realized settlement/liquidation P&L is accrued pre-mutation ──
    //      A gain must not be credited with residence time it never had ────────

    /// @notice A buyer-owes close pays collateral into the pool. `Utils.accrueUtilAvg` must run on the
    ///         PRE-gain total, so the gain starts seasoning from now rather than being projected back
    ///         across the whole stale window. Before the fix the accumulator was untouched by
    ///         settlement, so `projectUtilAvg`'s full-window branch handed the next buy in the same
    ///         block the POST-gain spot verbatim — the M-19 undercharge.
    function test_settlementGain_isNotRetroactivelySeasoned() public {
        vm.warp(1_700_000_000);
        _seedSeasoned(lp1, fixedMarketId, BASE_DEPOSIT); // seasoned incumbent: EMA = C, total = C

        // A BUY_FIXED position that will owe on close: hold the floating leg far below fixed.
        bytes32 gainSwap = _buySwap(buyer2, fixedMarketId, _liq(BASE_DEPOSIT) / 2);
        _setOracleRate(referenceRateOracle, 0.001e18); // floating << fixed => buyer owes, pool gains

        // Go quiet for a full window — this is what arms projectUtilAvg's full-window branch.
        _advanceTime(WINDOW + 1);
        vm.roll(block.number + 1);

        (, uint256 totalBeforeGain, ) = _getPoolMetrics(fixedMarketId);
        _exitEarly(gainSwap, buyer2);
        (, uint256 totalAfterGain, ) = _getPoolMetrics(fixedMarketId);
        assertGt(totalAfterGain, totalBeforeGain, "close must pay into the pool");

        // The invariant itself: the accumulator was aged on the pre-mutation total and re-anchored to
        // now, so the realized gain holds zero residence weight at this instant.
        (uint256 ema, uint64 lastUpdate) = swapCore.utilAcc(fixedMarketId);
        assertEq(ema, totalBeforeGain, "EMA accrued on the PRE-gain total");
        assertEq(uint256(lastUpdate), block.timestamp, "accrual re-anchored to now");

        // Consequence: a buy in this same block still prices against the pre-gain pool...
        uint256 probeNotional = _liq(totalBeforeGain) / 2;
        uint256 feeSameBlock = _probeUtilFee(buyer1, fixedMarketId, probeNotional);

        // ...and the gain does season in over a full window. The credit is delayed, not destroyed.
        _advanceTime(WINDOW + 1);
        vm.roll(block.number + 1);
        uint256 feeSeasoned = _probeUtilFee(buyer1, fixedMarketId, probeNotional);
        assertLt(feeSeasoned, feeSameBlock, "the gain seasons in over one full window");
    }

    /// @notice Liquidation sibling. A buyer-side liquidation moves the whole buyer collateral into the
    ///         pool, and `liquidateSwap` is permissionless — so this is the ordering an attacker can
    ///         backrun without owning either position. Same invariant: accrue on the pre-gain total.
    function test_liquidationGain_isNotRetroactivelySeasoned() public {
        vm.warp(1_700_000_000);
        _seedSeasoned(lp2, floatingMarketId, BASE_DEPOSIT);

        // BUY_FLOATING buyer pays floating: a reference-rate spike puts them underwater.
        bytes32 swapId = _buySwap(buyer2, floatingMarketId, _liq(BASE_DEPOSIT) / 2);
        _advanceTimeAndIndex((uint256(DEFAULT_SWAP_TERM) * 3) / 4); // >> WINDOW: accumulator goes stale
        _setOracleRate(referenceRateOracle, 2.5e18);
        swapCore.updateMarketRateIndex(floatingMarketId); // moves the index, not the accumulator

        (, uint256 totalBeforeGain, ) = _getPoolMetrics(floatingMarketId);
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
        (, uint256 totalAfterGain, ) = _getPoolMetrics(floatingMarketId);
        assertGt(totalAfterGain, totalBeforeGain, "buyer-side liquidation must pay into the pool");

        (uint256 ema, uint64 lastUpdate) = swapCore.utilAcc(floatingMarketId);
        assertEq(ema, totalBeforeGain, "EMA accrued on the PRE-liquidation total");
        assertEq(uint256(lastUpdate), block.timestamp, "accrual re-anchored to now");
    }

    /// @notice The loss direction must stay conservative. Accruing pre-mutation leaves the EMA above
    ///         the reduced spot, and `accrueUtilAvg`'s read-time `min(EMA, spot)` then prices on the
    ///         real, lower backing — the same outcome the unhooked path used to reach lazily. This
    ///         pins that the new hook did not weaken the loss side into a cheaper fee.
    function test_settlementLoss_staysConservative() public {
        vm.warp(1_700_000_000);
        _seedSeasoned(lp1, fixedMarketId, BASE_DEPOSIT);
        uint256 probeNotional = _liq(BASE_DEPOSIT) / 10; // fits both pre- and post-loss capacity
        uint256 feePreLoss = _probeUtilFee(buyer1, fixedMarketId, probeNotional);

        bytes32 lossSwap = _buySwap(buyer2, fixedMarketId, _liq(BASE_DEPOSIT) / 2);
        _setOracleRate(referenceRateOracle, 10e18); // floating >> fixed => pool pays
        _advanceTime(WINDOW + 1);
        vm.roll(block.number + 1);

        (, uint256 totalBeforeLoss, ) = _getPoolMetrics(fixedMarketId);
        _exitEarly(lossSwap, buyer2);
        (, uint256 totalAfterLoss, ) = _getPoolMetrics(fixedMarketId);
        assertLt(totalAfterLoss, totalBeforeLoss, "pool should have paid out");

        (uint256 ema, uint64 lastUpdate) = swapCore.utilAcc(fixedMarketId);
        assertEq(ema, totalBeforeLoss, "EMA accrued on the PRE-loss total");
        assertGt(ema, totalAfterLoss, "EMA lags high, so min(EMA, spot) picks the reduced backing");
        // The re-anchor is what discriminates the hooked path: unhooked, `lastUpdate` would still sit
        // at the buy an hour ago. The EMA level alone cannot tell the two apart here, because a
        // full-window projection of an unchanged pool lands on the same number.
        assertEq(uint256(lastUpdate), block.timestamp, "loss side re-anchors the accrual to now");

        // Pricing therefore follows the reduced pool, not the lagging average.
        uint256 feeAfterLoss = _probeUtilFee(buyer1, fixedMarketId, probeNotional);
        assertGt(feeAfterLoss, feePreLoss, "loss must raise utilization for the same notional");
    }

    /// @dev Buyer closes their own position mid-term.
    function _exitEarly(bytes32 swapId, address buyer) internal {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});
        vm.prank(buyer);
        swapCore.exitSwapEarly(reqs, buyer);
    }

    // ── Scenario table (logging only) ───────────────────────────────────────

    /// @notice Emits real util fees for the same trade across liquidity states and three
    ///         trade sizes. Run: forge test --match-test test_logUtilFeeTable -vv
    function test_logUtilFeeTable() public {
        uint256[3] memory uPct = [uint256(20), 50, 90]; // target utilization (%) against the C pool
        uint256 alC = _liq(BASE_DEPOSIT);

        _seedSeasoned(lp1, fixedMarketId, BASE_DEPOSIT); // seasoned incumbent: EMA = C

        uint256[3] memory baseline; // incumbent C only (seasoned)
        for (uint256 i; i < 3; i++) baseline[i] = _probeUtilFee(buyer1, fixedMarketId, (alC * uPct[i]) / 100);

        _supplyCollateral(lp2, fixedMarketId, 9 * BASE_DEPOSIT); // +9C, just deposited (spot 10C, EMA ~ C)
        uint256[3] memory jit;
        for (uint256 i; i < 3; i++) jit[i] = _probeUtilFee(buyer1, fixedMarketId, (alC * uPct[i]) / 100);

        _advanceTime(WINDOW + 1); // age the +9C a full window (EMA -> 10C)
        vm.roll(block.number + 1);
        uint256[3] memory seasoned;
        for (uint256 i; i < 3; i++) seasoned[i] = _probeUtilFee(buyer1, fixedMarketId, (alC * uPct[i]) / 100);

        // WAD fees; divide by 1e14 for basis points (1e18 = 100%).
        for (uint256 i; i < 3; i++) {
            emit log_named_uint("== utilization on C pool (%)", uPct[i]);
            emit log_named_uint("  baseline / honest (bps x100)", baseline[i] / 1e12);
            emit log_named_uint("  JIT deposit, UNseasoned (bps x100)", jit[i] / 1e12);
            emit log_named_uint("  +9C seasoned full window (bps x100)", seasoned[i] / 1e12);
        }
    }

    /// @notice How fast the fee on a fixed (90%-of-C) trade falls as a fresh +9C deposit
    ///         seasons, in a QUIET market (one accrual at buy time = single-step EMA).
    ///         Run: forge test --match-test test_logSeasoningRamp -vv
    function test_logSeasoningRamp() public {
        _seedSeasoned(lp1, fixedMarketId, BASE_DEPOSIT); // seasoned incumbent: EMA = C
        uint256 notional = (_liq(BASE_DEPOSIT) * 90) / 100; // the dramatic above-kink trade
        _supplyCollateral(lp2, fixedMarketId, 9 * BASE_DEPOSIT); // +9C at t0 (spot 10C, EMA C)

        uint256 t0 = block.timestamp;
        uint256[6] memory mins = [uint256(0), 15, 30, 45, 60, 120];
        for (uint256 i; i < 6; i++) {
            uint256 snap = vm.snapshotState();
            vm.warp(t0 + mins[i] * 60); // no intervening accrual -> quiet-market single step
            uint256 fee = _probeUtilFee(buyer1, fixedMarketId, notional);
            emit log_named_uint("minutes since +9C deposit", mins[i]);
            emit log_named_uint("  util fee (bps x100)", fee / 1e12);
            vm.revertToState(snap);
        }
    }
}
