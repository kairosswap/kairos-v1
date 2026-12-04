// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import "../contracts/lib/Utils.sol";
import "../contracts/lib/VirtualShareLib.sol";

/// @title EarlyExitVestingTest
/// @notice Regression tests for the early-exit NAV-crystallization guard. An early exit can realize
///         value beyond a swap's fair mark — a forfeited buyer-favorable remaining leg, or the
///         unaccrued remaining-term fee. Crediting that jump straight to NAV lets a share minted an
///         instant before the exit skim it after the profit-vest window. The fix records the excess
///         in a per-market vesting reserve that is SUBTRACTED from the share price and decays
///         linearly to zero over the swap's canceled remaining term, keeping share price continuous
///         across the exit. These tests pin: (1) that continuity, (2) that a JIT depositor captures
///         ~nothing after only the vest, (3) that the value still reaches long-term LPs by the
///         original expiry, (4) that normal expiry is unaffected, (5) the last-LP orphan guard, and
///         (6) that multiple concurrent exits blend and fully drip in.
contract EarlyExitVestingTest is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt; // BUY_FIXED, long-term, oracle-controllable
    bytes32 internal fmkt; // paired BUY_FLOATING side (liquidation-route tests)

    uint64 internal constant LEV = 1e18;
    uint32 internal constant TERM = 90 days;
    uint256 internal constant LP_AMT = 1_000_000e6;
    uint256 internal constant NOTIONAL = 2_000_000e6;
    int256 internal constant START_RATE = 0.05e18; // 5%
    int256 internal constant SPIKE_RATE = 0.30e18; // 30% — makes the remaining leg buyer-favorable

    function setUp() public override {
        super.setUp();

        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();

        refO.setValue(START_RATE);
        baseO.setValue(START_RATE);
        baseO.setCompoundedQuote(true); // BUY_FIXED slot attests compounded (E613)
        floatBaseO.setValue(START_RATE);
        rpO.setValue(0); // isolate the mechanism: no risk premium

        (mkt, fmkt) = swapCore.createMarket(
            address(refO),
            address(baseO),
            address(floatBaseO),
            address(token),
            LEV,
            TERM,
            0.01e18, // utilFeeSlope
            0.7e18, // kink
            0.05e18, // maxKinkFee
            true, // earlyExitAllowed
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            11, // numBuckets
            15 days, // bucketInterval: 15*6=90d >= 90d (E729); 11*15=165d >= 90d+15d (E705)
            address(rpO),
            address(rpO),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    // ── Local helpers ───────────────────────────────────────────────────

    function _exitEarly(bytes32 swapId, address buyer) internal {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer);
        swapCore.exitSwapEarly(reqs, buyer);
    }

    function _withdrawAll(address lp) internal returns (uint256) {
        vm.roll(block.number + 1); // clear the 1-block deposit lock
        vm.prank(lp);
        return swapCore.withdrawCollateral(mkt, type(uint256).max, lp, lp, 0, 0);
    }

    function _rawIdlePrice() internal view returns (uint256) {
        (uint256 ts, uint256 tc, ) = swapCore.getPoolMetrics(mkt);
        return (tc * WAD) / ts;
    }

    /// @dev Ages the seed liquidity a full util-fee EMA window so subsequent buys price as
    ///      seasoned (near-zero utilization fee) rather than top-of-curve.
    function _seasonSeed() internal {
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
    }

    /// @dev Standard setup: incumbent LP + one BUY_FIXED swap, advanced to mid-life with the base
    ///      rate spiked so the projected remaining leg favors the buyer (forfeit branch on exit).
    function _armForfeit() internal returns (bytes32 swapId) {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();
        swapId = _buySwap(buyer1, mkt, NOTIONAL);
        _advanceTime(30 days);
        baseO.setValue(SPIKE_RATE);
    }

    // ── Tests ───────────────────────────────────────────────────────────

    /// (1) Share price must not jump across the early exit — the whole point of the fix.
    function test_SharePriceContinuousAcrossEarlyExit() public {
        bytes32 s = _armForfeit();

        uint256 pBefore = swapCore.getPoolSharePrice(mkt);
        _exitEarly(s, buyer1);
        uint256 pAfter = swapCore.getPoolSharePrice(mkt);

        // Continuous to within rounding: NAV_after == NAV_before by construction of the diverted
        // amount (realizedNavChange − fairMtmPnL held back in the reserve).
        assertApproxEqRel(pAfter, pBefore, 1e15, "share price jumped across early exit"); // <=0.1%
    }

    /// (1b) Confirm the mechanism actually engaged: right after the exit the raw idle price
    ///      (totalCollateral/shares) is strictly above the reported (vesting-adjusted) price —
    ///      i.e. real value is being withheld, not a no-op.
    function test_ExitActuallyWithholdsValue() public {
        bytes32 s = _armForfeit();
        _exitEarly(s, buyer1);

        uint256 reported = swapCore.getPoolSharePrice(mkt);
        uint256 rawIdle = _rawIdlePrice();
        assertLt(reported, rawIdle, "expected withheld vesting (no jump captured)");
    }

    /// (1c) Continuity for a FEE-BEARING swap, at a tolerance far below the fee's moment shift —
    ///      pins the rate key of `PoolInternalsLib._swapMarginalMtmPnL`'s bucket reconstruction to
    ///      `baseRate` (the inverse of Utils.addSwapToBucket). Every other test here runs near
    ///      fee-free (rp = 0, seasoned utilFee), where baseRate == swapRate and the key is
    ///      indistinguishable; with a 3% premium on a single-member bucket, a regression to the
    ///      fee-inclusive swapRate shifts the reconstructed fixed-leg moment by the full premium and
    ///      mis-sizes the vest by ~1% of NAV. The spike is kept MILD (8%) so the buyer leg stays
    ///      inside its collateral cap — at SPIKE_RATE the clamp saturates both reconstructions to
    ///      the same capped value and hides the moment entirely. Continuity here is exact to the wei
    ///      (the marginal and the share-price mark are the same function on the same inputs); the
    ///      1e-6 band allows wei-scale rounding in other configs while failing BOTH known regression
    ///      shapes: a swapRate moment key (~1.004%) and a compounded accrued base in the fair-mode
    ///      marginal (~0.0034% — the _markActiveBucket flag must stay straight-line).
    function test_FeeBearingExitContinuity_pinsMarginalBaseRateMoment() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();
        rpO.setValue(0.03e18); // swapRate = baseRate + ~0 utilFee + 3% premium
        bytes32 s = _buySwap(buyer1, mkt, NOTIONAL);
        _advanceTime(30 days);
        baseO.setValue(0.08e18); // buyer-favorable but interior: gain ~9.9k < ~39.5k collateral

        uint256 pBefore = swapCore.getPoolSharePrice(mkt);
        _exitEarly(s, buyer1);
        uint256 pAfter = swapCore.getPoolSharePrice(mkt);
        assertApproxEqRel(pAfter, pBefore, 1e12, "fee-bearing exit broke continuity (marginal moment key)");
    }

    /// (2) A JIT depositor that front-runs the exit and withdraws after only the vest window
    ///     captures ~nothing — the finding is closed.
    function test_JitDepositorCapturesNothingAfterVest() public {
        _supplyCollateral(lp1, mkt, LP_AMT); // incumbent
        bytes32 s = _buySwap(buyer1, mkt, NOTIONAL);
        _advanceTime(30 days);
        baseO.setValue(SPIKE_RATE); // remaining leg now favors buyer

        // Attacker front-runs the public exit with a large deposit.
        uint256 attackerIn = 500_000e6;
        _supplyCollateral(lp2, mkt, attackerIn);

        // Buyer forfeits the projected gain; the jump is withheld into the reserve.
        _exitEarly(s, buyer1);

        // Advance PAST the profit-vest window but far short of the 60-day drip horizon.
        _advanceTime(admin.lpProfitVestSeconds() + 1);

        uint256 out = _withdrawAll(lp2);

        // Attacker gets essentially its deposit back — no skim. Allow a tiny margin for the sliver
        // of drip that legitimately accrued during the 12h it was actually exposed.
        assertLe(out, (attackerIn * 1005) / 1000, "JIT depositor skimmed the early-exit jump");
    }

    /// (2b) Incumbent is not diluted: after the attacker leaves at vest-end and the reserve fully
    ///      drips, the incumbent recovers more than it supplied — the value routed to the LP that
    ///      bore the exposure, not the JIT depositor.
    function test_IncumbentKeepsValueDespiteJitDeposit() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();
        bytes32 s = _buySwap(buyer1, mkt, NOTIONAL);
        _advanceTime(30 days);
        baseO.setValue(SPIKE_RATE);

        uint256 attackerIn = 500_000e6;
        _supplyCollateral(lp2, mkt, attackerIn);
        _exitEarly(s, buyer1);

        _advanceTime(admin.lpProfitVestSeconds() + 1);
        _withdrawAll(lp2); // attacker exits with ~its deposit

        _advanceTime(TERM); // well past the drip horizon
        uint256 incumbentOut = _withdrawAll(lp1);

        // The forfeit is an avoided loss, so the incumbent recovers AT LEAST its principal — never
        // diluted by the JIT depositor. (Without the fix the attacker would have skimmed the
        // recovery, leaving the incumbent materially below principal.) Under accrued-upper mint
        // pricing the JIT depositor pays a conservative price and is credited slightly fewer shares,
        // so the incumbent can recover marginally ABOVE principal — the safe (incumbent-favored)
        // direction. Assert the floor (>= principal) plus a loose ceiling to catch a real regression.
        assertGe(incumbentOut, LP_AMT - 1e6, "incumbent diluted below principal by the JIT deposit");
        assertLe(incumbentOut, LP_AMT * 101 / 100, "incumbent over-credited beyond conservative slack");
    }

    /// (3) Value is preserved, not destroyed: by the original expiry the reserve has fully dripped
    ///     and the share price returns to the raw idle price (no permanent withholding).
    function test_WithheldValueFullyDripsInByExpiry() public {
        bytes32 s = _armForfeit();
        _exitEarly(s, buyer1);

        uint256 rawIdle = _rawIdlePrice(); // constant: no tokens move in Model B
        uint256 pMid = swapCore.getPoolSharePrice(mkt);
        assertLt(pMid, rawIdle, "value should be withheld immediately after exit");

        _advanceTime(TERM); // past dripEnd (exit + 60d remaining)
        uint256 pEnd = swapCore.getPoolSharePrice(mkt);
        assertApproxEqRel(pEnd, rawIdle, 1e12, "reserve did not fully drip in by expiry"); // ~1e-6
    }

    /// The `vestingOutstanding` view must equal the deduction the share price actually applied, so an
    ///     integrator can add a held position's pro-rata claim back to a deducted mark and recover the
    ///     undeducted value. Pins both legs of that identity, and that it reaches zero by dripEnd.
    function test_VestingOutstandingViewMatchesTheAppliedDeduction() public {
        bytes32 s = _armForfeit();
        _exitEarly(s, buyer1);

        (uint256 totalShares, , ) = swapCore.getPoolMetrics(mkt);
        uint256 outstanding = swapCore.vestingOutstanding(mkt);
        assertGt(outstanding, 0, "reserve must be live immediately after the exit");

        // price + outstanding/shares == the undeducted book value the pool actually holds.
        uint256 deducted = swapCore.getPoolSharePrice(mkt);
        assertApproxEqAbs(
            deducted + Math.mulDiv(outstanding, WAD, totalShares), _rawIdlePrice(), 1, "view != applied deduction"
        );

        _advanceTime(TERM);
        assertEq(swapCore.vestingOutstanding(mkt), 0, "reserve must read zero past dripEnd");
    }

    /// (4) Normal expiry (held to term, settled via makePayment) books NO vesting — the share price
    ///     equals the raw idle price with no withholding. Guards against a regression on the main path.
    function test_NormalExpiryBooksNoVesting() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        bytes32 s = _buySwap(buyer1, mkt, NOTIONAL);

        _advanceTime(uint256(TERM) + 1);
        _advanceTimeAndIndex(0);
        _settleSwap(s); // normal expiry path — isEarlyExit == false, diverted == 0

        uint256 reported = swapCore.getPoolSharePrice(mkt);
        assertApproxEqRel(reported, _rawIdlePrice(), 1e12, "normal expiry unexpectedly withheld value");
    }

    /// (5) A full last-LP exit of an idle pool is refused while the reserve is still draining
    ///     (would orphan the un-dripped value), then allowed once it has fully dripped.
    function test_LastLpFullExitBlockedWhileVestingThenAllowed() public {
        bytes32 s = _armForfeit();
        _exitEarly(s, buyer1); // lp1 is the only LP; pool becomes idle with a live reserve

        _advanceTime(admin.lpProfitVestSeconds() + 1); // past vest, reserve still draining
        vm.roll(block.number + 1);
        vm.prank(lp1);
        vm.expectRevert(Errors.E419.selector);
        swapCore.withdrawCollateral(mkt, type(uint256).max, lp1, lp1, 0, 0);

        _advanceTime(TERM); // reserve fully dripped
        uint256 got = _withdrawAll(lp1);
        // Recovers ~principal (forfeit == avoided loss) once the reserve has drained.
        assertApproxEqRel(got, LP_AMT, 2e15, "last LP could not exit after the reserve drained"); // <=0.2%
    }

    /// (6) Two concurrent early exits blend into one reserve, stay continuous, and fully drip to
    ///     zero — the share price returns to the raw idle price with no over/under-withholding.
    function test_MultipleEarlyExitsBlendAndDripToZero() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        bytes32 s1 = _buySwap(buyer1, mkt, NOTIONAL);
        bytes32 s2 = _buySwap(buyer2, mkt, NOTIONAL);

        _advanceTime(20 days);
        baseO.setValue(SPIKE_RATE);
        uint256 p0 = swapCore.getPoolSharePrice(mkt);
        _exitEarly(s1, buyer1);
        uint256 p1 = swapCore.getPoolSharePrice(mkt);
        assertApproxEqRel(p1, p0, 1e15, "first exit jumped");

        _advanceTime(10 days); // second exit while the first reserve is still draining
        uint256 p2 = swapCore.getPoolSharePrice(mkt);
        _exitEarly(s2, buyer2);
        uint256 p3 = swapCore.getPoolSharePrice(mkt);
        assertApproxEqRel(p3, p2, 1e15, "second exit jumped");

        uint256 rawIdle = _rawIdlePrice();
        assertLt(swapCore.getPoolSharePrice(mkt), rawIdle, "expected blended withholding");

        _advanceTime(TERM); // past the later horizon
        assertApproxEqRel(swapCore.getPoolSharePrice(mkt), rawIdle, 1e12, "blended reserve did not fully drip");
    }

    /// (7) HETEROGENEOUS bucket: the exiting swap shares its SUB-bucket with a much larger,
    ///     differently-rated co-tenant. The fair mark the vesting withholds must be this swap's TRUE
    ///     marginal contribution to the aggregated (harmonic-index, weighted-rate, summed-cap) share
    ///     price — NOT a standalone single-swap mark, which diverges once rates disperse near a
    ///     collateral cap and would leave a residual share-price jump for a JIT LP to skim. Both
    ///     swaps enter in the SAME block (identical entry index) at 11.2% vs 11.8% — different
    ///     rates chosen INSIDE one rate band ((8%, 12.15%], see Utils.rateBandIndex) so the banding
    ///     cannot separate them; the occupancy scan below asserts they really share one sub-bucket, which
    ///     also pins the within-band heterogeneous-rate regime the banding intentionally leaves to
    ///     the marginal-delta mark. The before/after bucket-delta must keep the share price
    ///     continuous across the exit even here.
    function test_HeterogeneousBucketContinuity() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed(); // near-zero util fee (banding keys baseRate, so fees cannot split the pair anyway)

        // Same-timestamp entries + same rate band ((8%, 12.15%]) ⇒ one sub-bucket; 60bps rate
        // dispersion within it. Collateral heterogeneity (low-cap exiter vs high-cap co-tenant) comes
        // mainly from the 1M/5M notional split. (Legacy 12%/18% spanned the old wide band; under the
        // geometric ladder they'd split across bands 5/6.)
        baseO.setValue(0.112e18); // 11.2%: the low-collateral exiter
        bytes32 sExit = _buySwap(buyer1, mkt, 1_000_000e6);
        baseO.setValue(0.118e18); // 11.8%: large high-collateral co-tenant, entered in the same block
        bytes32 sStay = _buySwap(buyer2, mkt, 5_000_000e6);
        assertTrue(sStay != bytes32(0), "co-tenant not created");

        // Premise guard: exactly ONE occupied sub-bucket, holding both notionals. Without this the
        // test silently degenerates to plain continuity when a rate drifts across a band edge.
        uint256 occupied;
        for (uint256 id = 0; id < 11 * Utils.NUM_RATE_BANDS; id++) {
            if (_bucketAt(mkt, id).lpNotional > 0) {
                occupied++;
                assertEq(_bucketAt(mkt, id).lpNotional, 6_000_000e6, "swaps split across sub-buckets");
            }
        }
        assertEq(occupied, 1, "expected exactly one occupied sub-bucket");

        _advanceTime(30 days);
        baseO.setValue(0.30e18); // projected leg favors the buyer ⇒ forfeit ⇒ a jump to vest

        uint256 pBefore = swapCore.getPoolSharePrice(mkt);
        _exitEarly(sExit, buyer1);
        uint256 pAfter = swapCore.getPoolSharePrice(mkt);

        // Under a standalone mark the residual here would be large (the exiter is pinned at its own
        // small cap while the aggregate has the co-tenant's headroom). The with/without bucket delta
        // closes it — the leftover is the E729-bounded smooth-tenor term, not a jump.
        assertApproxEqRel(pAfter, pBefore, 1e14, "residual jump in heterogeneous bucket"); // <=0.01%

        // Mechanism actually engaged: value is withheld against the still-present co-tenant's bucket.
        assertLt(swapCore.getPoolSharePrice(mkt), _rawIdlePrice(), "expected withheld vesting");
    }

    /// (9) Constrained-pool clamp. `_bookVesting` must withhold the FULL jump, capped only at the
    ///     physically-present, not-already-withheld collateral (totalCollateral − live). The earlier
    ///     cap also subtracted `lockedCollateral`, which under-withheld whenever a live reserve coexists
    ///     with high utilization — leaking the shortfall into NAV as a skimmable reversal. Reproduced by
    ///     the RE-LOCK sequence: a big exit builds a reserve and frees its backing, a fresh swap re-locks
    ///     that freed collateral, then a second exit books its jump against (high locked + live). Under
    ///     the old cap this left a ~5% upward jump across the second exit; the bound-to-tokens cap keeps
    ///     it continuous. (Realized backing is released before the vesting step, so a single exit into an
    ///     un-utilized pool never binds either cap — the leak needs this reserve + re-lock combination.)
    function test_ConstrainedPoolWithholdsFullJump() public {
        _supplyCollateral(lp1, mkt, LP_AMT); // 1M
        bytes32 e1 = _buySwap(buyer1, mkt, 40_000_000e6); // big exiter → builds a large reserve
        bytes32 e2 = _buySwap(buyer2, mkt, 4_000_000e6); // second exiter

        _advanceTime(20 days);
        baseO.setValue(SPIKE_RATE); // forfeit branch on exit

        _exitEarly(e1, buyer1); // book the reserve; frees e1's large backing
        _buySwap(buyer3, mkt, 10_000_000e6); // RE-LOCK the freed collateral at the spiked rate

        uint256 pBefore = swapCore.getPoolSharePrice(mkt);
        _exitEarly(e2, buyer2); // second exit — high locked (buyer3) + live (e1) would squeeze the old cap
        uint256 pAfter = swapCore.getPoolSharePrice(mkt);

        // Old cap: ~5% upward jump (under-withheld). Bound-to-tokens cap: continuous to rounding.
        assertApproxEqRel(pAfter, pBefore, 1e14, "constrained pool under-withheld - skimmable residual"); // <=0.01%
    }

    /// (8) Post-exit JIT dilution guard. A depositor that arrives AFTER an early exit has crystallized
    ///     value into the reserve must not skim the drip from the incumbents that bore the pre-exit risk.
    ///     Deposits mint against RAW NAV (undoing the vesting discount), so a latecomer pays full freight
    ///     for the pending drip and nets ~zero on it — even in an idle pool over the full drip horizon,
    ///     the worst case. Withdrawals stay on the discounted price, so the before-exit protection above is
    ///     untouched. Without the raw-mint, the latecomer would mint cheap and capture a pro-rata slice.
    function test_PostExitDepositCannotSkimDrip() public {
        bytes32 s = _armForfeit(); // incumbent lp1 + one swap, base spiked
        _exitEarly(s, buyer1); // only swap gone ⇒ pool idle with a live reserve

        // Latecomer deposits AFTER the crystallization, into the idle pool, at the reported (discounted)
        // price — but mints at raw NAV.
        uint256 lateIn = 1_000_000e6;
        _supplyCollateral(lp2, mkt, lateIn);

        _advanceTime(TERM); // reserve fully drips — the most the latecomer could ever capture

        uint256 lateOut = _withdrawAll(lp2); // withdraws first (not last LP ⇒ no E419)
        // Latecomer recovers ~its deposit and no slice of the drip.
        assertApproxEqRel(lateOut, lateIn, 1e15, "post-exit depositor skimmed the drip"); // <=0.1%

        uint256 incumbentOut = _withdrawAll(lp1);
        // Incumbent keeps the crystallized value (forfeit == avoided loss ⇒ ~principal), undiluted.
        assertApproxEqRel(incumbentOut, LP_AMT, 2e15, "incumbent diluted by post-exit deposit"); // <=0.2%
    }

    // ── Pool-favorable forced settlements (min accrued/fair vest basis) ─────────
    //
    // Mirror image of the forfeit tests above: the base quote DROPS below the locked fixed rate,
    // so the projected remaining leg favors the POOL and the swap's fair mark carries value the
    // accrued-basis mint/burn bounds do not price. The vest must size against min(accrued, fair):
    // sizing against fair alone reserves only the fee here (realized ≈ fair), letting a JIT
    // deposit at the accrued-basis mint price skim the crystallized remaining leg after the
    // profit-vest window — the accrued-vs-fair vesting-basis finding.

    int256 internal constant DROP_RATE = 0.005e18; // 0.5%: remaining leg turns pool-favorable
    uint256 internal constant PF_NOTIONAL = 10_000_000e6; // gap ~10M x 4.5% x 60/365 ≈ 74k, interior of the ~123k collateral cap

    /// @dev Incumbent LP + one swap, advanced to mid-life with the base quote dropped so the
    ///      projected remaining leg favors the pool (fair > accrued on the swap's marginal mark).
    function _armPoolFavorable() internal returns (bytes32 swapId) {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();
        swapId = _buySwap(buyer1, mkt, PF_NOTIONAL);
        _advanceTime(30 days);
        baseO.setValue(DROP_RATE);
    }

    /// (10) A JIT depositor that front-runs a POOL-favorable early exit captures ~nothing after
    ///      the profit vest. The exit realizes the buyer's remaining-leg loss (~fair), which the
    ///      attacker's accrued-basis mint price never paid for; the min-basis vest withholds it.
    ///      Under fair-only sizing the reserve is ~fee-sized here and the attacker skims its
    ///      pro-rata share of the whole crystallized leg (~4.9% of its deposit in this setup).
    function test_PoolFavorableExit_JitDepositorCapturesNothing() public {
        bytes32 s = _armPoolFavorable();

        uint256 attackerIn = 500_000e6;
        _supplyCollateral(lp2, mkt, attackerIn);

        _exitEarly(s, buyer1);

        // Mechanism engaged: the reserve holds ~the crystallized remaining leg (~74k), far above
        // any fee-only sizing.
        assertGt(swapCore.vestingOutstanding(mkt), 30_000e6, "min-basis vest did not book the pool-favorable leg");

        _advanceTime(admin.lpProfitVestSeconds() + 1);
        uint256 out = _withdrawAll(lp2);
        // Deposit back plus at most the sliver of drip legitimately earned while exposed.
        assertLe(out, (attackerIn * 1005) / 1000, "JIT depositor skimmed the pool-favorable exit");
    }

    /// (10b) The withheld crystallization lands with the incumbent that bore the exposure, not
    ///       the JIT depositor: after the attacker leaves at vest-end and the reserve fully
    ///       drips, the incumbent recovers principal plus ~the booked reserve.
    function test_PoolFavorableExit_IncumbentKeepsRealizedValue() public {
        bytes32 s = _armPoolFavorable();

        uint256 attackerIn = 500_000e6;
        _supplyCollateral(lp2, mkt, attackerIn);
        _exitEarly(s, buyer1);
        uint256 booked = swapCore.vestingOutstanding(mkt);

        _advanceTime(admin.lpProfitVestSeconds() + 1);
        _withdrawAll(lp2); // attacker exits with ~its deposit

        _advanceTime(TERM); // past the drip horizon
        uint256 incumbentOut = _withdrawAll(lp1);
        assertGe(incumbentOut, LP_AMT + (booked * 8) / 10, "incumbent lost the withheld crystallization");
    }

    /// (10c) Price-basis pins across a pool-favorable exit: the burn basis (what a withdrawal
    ///       actually transacts at) stays continuous, and the fair midpoint never RISES — it dips
    ///       by the withheld (fair − accrued) gap and drips back (conservation pinned by 10d).
    function test_PoolFavorableExit_BurnContinuousFairNeverRises() public {
        bytes32 s = _armPoolFavorable();

        (, uint256 burnBefore) = swapCore.getPoolMintAndBurnPrice(mkt);
        uint256 fairBefore = swapCore.getPoolSharePrice(mkt);
        _exitEarly(s, buyer1);
        (, uint256 burnAfter) = swapCore.getPoolMintAndBurnPrice(mkt);
        uint256 fairAfter = swapCore.getPoolSharePrice(mkt);

        assertApproxEqRel(burnAfter, burnBefore, 1e15, "burn basis jumped across pool-favorable exit"); // <=0.1%
        assertLe(fairAfter, fairBefore, "fair midpoint rose across pool-favorable exit");
    }

    /// (10d) Value conservation in the pool-favorable direction: withheld immediately, fully
    ///       dripped back in by the original expiry — the min basis over-withholds relative to
    ///       fair only transiently, never destroys value.
    function test_PoolFavorableExit_WithheldValueFullyDripsIn() public {
        bytes32 s = _armPoolFavorable();
        _exitEarly(s, buyer1);

        uint256 rawIdle = _rawIdlePrice();
        assertLt(swapCore.getPoolSharePrice(mkt), rawIdle, "value should be withheld immediately after exit");

        _advanceTime(TERM);
        assertApproxEqRel(swapCore.getPoolSharePrice(mkt), rawIdle, 1e12, "reserve did not fully drip in");
    }

    /// (10e) Calm-state guard: with no rate move the two bases nearly coincide (the remaining net
    ///       leg is ~0 and both marks carry the same accrued fees), so the min adds ~nothing over
    ///       the original fair sizing — no value LPs already earned gets withheld.
    function test_CalmExitVestStaysFeeSized() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();
        bytes32 s = _buySwap(buyer1, mkt, NOTIONAL);
        _advanceTime(30 days);

        _exitEarly(s, buyer1);
        // Fee-sized: early-exit fee + unaccrued-fee remainder on the 2M notional — orders of
        // magnitude below the remaining-leg scale a basis mismatch would phantom-withhold.
        assertLt(swapCore.vestingOutstanding(mkt), 15_000e6, "calm exit over-withheld (phantom min-basis reserve)");
    }

    /// (10f) HETEROGENEOUS bucket, pool-favorable exit: the ACCRUED marginal mark (the min in
    ///       this regime) must be the true bucket delta including the memberCount-gated covariance
    ///       corrections — the exiter's second moments AND memberCount are restored on the with_
    ///       leg (inverse of removeSwapFromBucket), or a 2-member bucket's with_ mark skips the
    ///       correction the live pre-exit accrued price applied and the vest mis-sizes by the
    ///       (rate, entryTime) covariance. Dispersed entries (14d apart, same 15d window) and
    ///       rates (8.1% vs 12.1%, same band) make that covariance material here.
    function test_PoolFavorableExit_HeterogeneousBucketBurnContinuity() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();

        // Align to a bucket-window boundary so both entries share one time bucket despite the
        // 14-day offset.
        vm.warp(((block.timestamp / 15 days) + 1) * 15 days);
        baseO.setValue(0.081e18);
        bytes32 sExit = _buySwap(buyer1, mkt, 1_000_000e6);
        _advanceTime(14 days);
        baseO.setValue(0.121e18);
        bytes32 sStay = _buySwap(buyer2, mkt, 5_000_000e6);
        assertTrue(sStay != bytes32(0), "co-tenant not created");

        _advanceTime(20 days);
        baseO.setValue(DROP_RATE); // both remaining legs turn pool-favorable

        (, uint256 burnBefore) = swapCore.getPoolMintAndBurnPrice(mkt);
        _exitEarly(sExit, buyer1);
        (, uint256 burnAfter) = swapCore.getPoolMintAndBurnPrice(mkt);

        assertGt(swapCore.vestingOutstanding(mkt), 0, "expected a pool-favorable vest");
        assertApproxEqRel(burnAfter, burnBefore, 1e14, "burn basis discontinuous in heterogeneous bucket"); // <=0.01%
    }

    /// (10f-fuzz) HETEROGENEOUS early-exit extractability bound. With a co-tenant remaining in the
    ///     exiting swap's sub-bucket, removal shifts the transactable BOUNDS (certifiedBoxTighten
    ///     reclaims the departed corner; nettingMargin changes) — the residual the vest's netted
    ///     sizing does not neutralize. This fuzz bounds the EXTRACTABLE value
    ///     of that residual directly: across any in-band rate pair, entry-time dispersion, notional
    ///     split, exit direction, and which member exits, a JIT LP depositing an instant before the
    ///     exit and withdrawing after the profit vest captures at most a dust residual (<=0.5% of its
    ///     deposit — the sliver of drip legitimately earned while exposed, the same bound the fixed
    ///     JIT tests use). Burn-continuity is intentionally NOT asserted: survivor box-tightening can
    ///     legitimately RAISE the burn price (recovered value for the LPs who stay), which is not a
    ///     skimmable step.
    /// forge-config: default.fuzz.runs = 256
    function testFuzz_HeterogeneousEarlyExit_JitCapturesNothing(
        uint256 rate1,
        uint256 rate2,
        uint256 entryGap,
        uint256 notional1,
        uint256 notional2,
        int256 exitRate,
        bool exitFirst
    ) public {
        // Both rates inside the (8%, 12.15%] band ⇒ one sub-bucket; entries dispersed within one
        // 15-day window; modest notionals well inside the 1M pool's 1x capacity.
        rate1 = bound(rate1, 0.082e18, 0.120e18);
        rate2 = bound(rate2, 0.082e18, 0.120e18);
        entryGap = bound(entryGap, 1 days, 14 days);
        notional1 = bound(notional1, 200_000e6, 2_000_000e6);
        notional2 = bound(notional2, 200_000e6, 2_000_000e6);
        exitRate = bound(exitRate, 0.001e18, 0.30e18); // both directions around the locked band

        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();

        // Align entry1 to a bucket-window boundary so entry2 (< 15d later) shares the window.
        vm.warp(((block.timestamp / 15 days) + 1) * 15 days);
        baseO.setValue(int256(rate1));
        bytes32 s1 = _buySwap(buyer1, mkt, notional1);
        _advanceTime(entryGap);
        baseO.setValue(int256(rate2));
        bytes32 s2 = _buySwap(buyer2, mkt, notional2);

        // Premise: exactly one occupied sub-bucket holding both notionals (the heterogeneous regime
        // the residual lives in). Guarantees the fuzz never degenerates to a single-swap exit.
        uint256 occupied;
        for (uint256 id = 0; id < 11 * Utils.NUM_RATE_BANDS; id++) {
            if (_bucketAt(mkt, id).lpNotional > 0) {
                occupied++;
                assertEq(_bucketAt(mkt, id).lpNotional, notional1 + notional2, "members split across sub-buckets");
            }
        }
        assertEq(occupied, 1, "expected one heterogeneous sub-bucket");

        _advanceTime(20 days);
        baseO.setValue(exitRate);

        // JIT: attacker deposits an instant before the public early-exit call, into the still-open
        // heterogeneous bucket.
        uint256 attackerIn = 500_000e6;
        _supplyCollateral(lp3, mkt, attackerIn);

        _exitEarly(exitFirst ? s1 : s2, exitFirst ? buyer1 : buyer2);

        _advanceTime(admin.lpProfitVestSeconds() + 1);
        uint256 out = _withdrawAll(lp3); // rolls past the 1-block deposit lock; co-tenant keeps the pool non-idle (no E419)

        assertLe(out, (attackerIn * 1005) / 1000, "JIT LP extracted more than dust from the heterogeneous exit");
    }

    /// (10g) BUY_FLOATING mirror: on the floating market the pool RECEIVES floating, so the
    ///       pool-favorable direction is a projected-rate RISE. Same invariant as test 10 —
    ///       the min-basis vest books the crystallized leg and the JIT depositor nets ~nothing
    ///       (pins the direction symmetry of the min through the rateType branch, with
    ///       compoundAccrued = false on this side).
    function test_PoolFavorableFloatingExit_JitDepositorCapturesNothing() public {
        _supplyCollateral(lp1, fmkt, LP_AMT);
        _seasonSeed();
        bytes32 s = _buySwap(buyer1, fmkt, NOTIONAL);
        _advanceTime(30 days);
        floatBaseO.setValue(0.10e18); // projected floating 10% vs 5% fixed: remaining leg favors the pool

        uint256 attackerIn = 500_000e6;
        _supplyCollateral(lp2, fmkt, attackerIn);

        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: s, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);

        // ~2M x 5% x 60/365 ≈ 16k crystallized; far above fee-only sizing.
        assertGt(swapCore.vestingOutstanding(fmkt), 8_000e6, "min-basis vest did not book the floating-side leg");

        _advanceTime(admin.lpProfitVestSeconds() + 1);
        vm.roll(block.number + 1);
        vm.prank(lp2);
        uint256 out = swapCore.withdrawCollateral(fmkt, type(uint256).max, lp2, lp2, 0, 0);
        assertLe(out, (attackerIn * 1005) / 1000, "JIT depositor skimmed the floating-side exit");
    }

    /// (11) Liquidation route of the same exploit class: a JIT depositor around a buyer-side
    ///      liquidation captures ~nothing. The liquidation trigger is accrued-only, so the
    ///      realized collateral is already pinned into the accrued-basis mint price the attacker
    ///      pays (both marginal marks sit at the collateral cap, jump ≈ 0 and ~no vest books) —
    ///      the guard here is the mint basis itself; this pins that end-to-end. Floating market:
    ///      the buyer pays floating, so a reference spike (retroactive through the mock's
    ///      projection anchor) makes it liquidatable even at 1x leverage.
    function test_BuyerLiquidation_JitDepositorCapturesNothing() public {
        _supplyCollateral(lp1, fmkt, LP_AMT);
        bytes32 s = _buySwap(buyer1, fmkt, NOTIONAL);

        _advanceTime(30 days);
        refO.setValue(2.5e18); // accrued floating obligation >> buyer collateral ⇒ liquidatable
        floatBaseO.setValue(2.5e18); // projected leg rides the same spike
        swapCore.updateMarketRateIndex(fmkt);

        uint256 attackerIn = 500_000e6;
        _supplyCollateral(lp2, fmkt, attackerIn);

        (, uint256 poolBefore, ) = _getPoolMetrics(fmkt);
        vm.prank(lp2);
        swapCore.liquidateSwap(s);
        (, uint256 poolAfter, ) = _getPoolMetrics(fmkt);
        assertGt(poolAfter, poolBefore, "expected a buyer-side liquidation gain");

        _advanceTime(admin.lpProfitVestSeconds() + 1);
        vm.roll(block.number + 1);
        vm.prank(lp2);
        uint256 out = swapCore.withdrawCollateral(fmkt, type(uint256).max, lp2, lp2, 0, 0);
        assertLe(out, (attackerIn * 1005) / 1000, "JIT depositor skimmed the liquidation gain");
    }
}

/// @notice Property fuzz for the min-basis vest: across ANY single-swap early exit — either rate
///         direction, any size, any timing — the burn price (what a withdrawal actually transacts
///         at) never RISES. A rise is exactly a JIT-skimmable step; a dip is over-withholding that
///         drips back (conservation pinned deterministically above). Single-swap so the bucket
///         empties at exit: with survivors, certifiedBoxTighten may legitimately RAISE the burn
///         price by reclaiming a departed ghost corner — recovered value for the incumbents, not a
///         mintable step (the heterogeneous case is pinned by test 10f).
contract VestBurnBasisFuzzTest is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt;

    uint32 internal constant TERM = 90 days;
    uint256 internal constant LP_AMT = 1_000_000e6;

    function setUp() public override {
        super.setUp();
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        refO.setValue(0.05e18);
        baseO.setValue(0.05e18);
        baseO.setCompoundedQuote(true);
        floatBaseO.setValue(0.05e18);
        rpO.setValue(0);
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            1e18, TERM, 0.01e18, 0.7e18, 0.05e18, true, DEFAULT_EARLY_EXIT_FEE, DEFAULT_LIQ_INCENTIVE,
            11, 15 days, address(rpO), address(rpO), false, 1, Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, mkt, LP_AMT);
        _advanceTime(1 hours + 1); // season the seed (near-zero util fee)
        vm.roll(block.number + 1);
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_BurnBasisNeverRisesAcrossEarlyExit(
        uint256 notional,
        uint256 elapsed,
        int256 exitRate
    ) public {
        notional = bound(notional, 100_000e6, 20_000_000e6);
        elapsed = bound(elapsed, 1 days, uint256(TERM) - 1 days);
        exitRate = bound(exitRate, 0.0005e18, 0.60e18); // both directions around the 5% entry quote

        bytes32 s = _buySwap(buyer1, mkt, notional);
        _advanceTime(elapsed);
        baseO.setValue(exitRate);

        (, uint256 burnBefore) = swapCore.getPoolMintAndBurnPrice(mkt);
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: s, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);
        (, uint256 burnAfter) = swapCore.getPoolMintAndBurnPrice(mkt);

        assertLe(
            burnAfter,
            burnBefore + burnBefore / 1_000_000,
            "burn basis rose across early exit (JIT-skimmable step)"
        );
    }
}

/// @notice Spot-convention pin for the min-basis vest: same pool-favorable JIT scenario as
///         test 10, on a SpotRate market (compoundAccrued = false, arithmetic index mean). The
///         mechanism is convention-generic through the shared netted tail; this pins that no
///         convention-gated branch reintroduces the step.
contract SpotVestBasisTest is BaseTest {
    MockOracle internal spotRef;
    MockOracle internal spotBase;
    MockOracle internal spotFloatBase;
    MockOracle internal spotRP;
    bytes32 internal mkt;

    uint32 internal constant TERM = 90 days;
    uint256 internal constant LP_AMT = 1_000_000e6;

    function setUp() public override {
        super.setUp();
        spotRef = new MockOracle();
        spotBase = new MockOracle();
        spotFloatBase = new MockOracle();
        spotRP = new MockOracle();
        spotRef.setValue(0.05e18);
        // Spot conventions forbid a compounded fixed-side quote (E613); leave it raw.
        spotBase.setValue(0.05e18);
        spotFloatBase.setValue(0.05e18);
        spotRP.setValue(0);
        (mkt, ) = swapCore.createMarket(
            address(spotRef), address(spotBase), address(spotFloatBase), address(token),
            1e18, TERM, 0.01e18, 0.7e18, 0.05e18, true, DEFAULT_EARLY_EXIT_FEE, DEFAULT_LIQ_INCENTIVE,
            11, 15 days, address(spotRP), address(spotRP), false, 1, Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), 0, type(uint256).max
        );
    }

    function test_SpotRate_PoolFavorableExit_JitDepositorCapturesNothing() public {
        vm.roll(10);
        _supplyCollateral(lp1, mkt, LP_AMT);
        _advanceTime(1 hours + 1);
        vm.roll(20);
        bytes32 s = _buySwap(buyer1, mkt, 10_000_000e6);
        _advanceTime(30 days);
        spotBase.setValue(0.005e18); // remaining leg turns pool-favorable

        uint256 attackerIn = 500_000e6;
        vm.roll(30);
        _supplyCollateral(lp2, mkt, attackerIn); // attacker deposit at block 30

        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: s, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);

        assertGt(swapCore.vestingOutstanding(mkt), 30_000e6, "min-basis vest did not book on SpotRate");

        _advanceTime(admin.lpProfitVestSeconds() + 1);
        vm.roll(40); // past the attacker's 1-block deposit lock
        vm.prank(lp2);
        uint256 out = swapCore.withdrawCollateral(mkt, type(uint256).max, lp2, lp2, 0, 0);
        assertLe(out, (attackerIn * 1005) / 1000, "JIT depositor skimmed the SpotRate pool-favorable exit");
    }
}

/// @dev Storage host for a VestingReserve so VirtualShareLib.deductVesting can be unit-tested at
///      the exact boundaries the integration tests never reach (deduction >= price, the
///      MIN_SHARE_PRICE re-floor, the fully-dripped passthrough).
contract DeductVestingHarness {
    Types.VestingReserve internal v;

    function set(uint256 amount, uint64 dripStart, uint64 dripEnd) external {
        v.amount = amount;
        v.dripStart = dripStart;
        v.dripEnd = dripEnd;
    }

    function deduct(uint256 price, uint256 totalShares) external view returns (uint256) {
        return VirtualShareLib.deductVesting(price, v, totalShares);
    }
}

/// @notice Boundary pins for VirtualShareLib.deductVesting — unit-level twins of the integration
///         tests above, which all operate far from the price floor.
contract DeductVestingUnitTest is BaseTest {
    DeductVestingHarness internal h;

    function setUp() public override {
        super.setUp();
        h = new DeductVestingHarness();
        vm.warp(1_700_000_000); // room below now for backdated dripStart/dripEnd fixtures
    }

    /// Outstanding >= price: the adjusted price clamps to zero, then re-floors at MIN_SHARE_PRICE —
    /// never zero, never reverting.
    function test_FloorsAtMinSharePrice() public {
        h.set(5e18, uint64(block.timestamp), uint64(block.timestamp + 30 days));
        assertEq(h.deduct(2e18, 1e18), Utils.MIN_SHARE_PRICE, "expected MIN_SHARE_PRICE floor");
    }

    /// Deduction lands between the floor and the price: exact subtraction, floored at neither end.
    function test_ExactDeductionInInterior() public {
        uint64 start = uint64(block.timestamp);
        h.set(1e18, start, start + 20 days);
        _advanceTime(10 days); // linear midpoint: outstanding = 0.5e18
        assertEq(h.deduct(2e18, 1e18), 1.5e18, "midpoint deduction not linear");
    }

    /// Fully dripped (now >= dripEnd): the price passes through untouched even though v.amount is
    /// never zeroed in storage.
    function test_NoDeductionAfterDripEnd() public {
        h.set(1e18, uint64(block.timestamp - 30 days), uint64(block.timestamp));
        assertEq(h.deduct(3e18, 1e18), 3e18, "fully-dripped reserve still deducted");
    }

    /// totalShares == 0: passthrough (callers hit this only on empty pools, where no deduction
    /// is meaningful and the division must not run).
    function test_ZeroSharesPassthrough() public {
        h.set(1e18, uint64(block.timestamp), uint64(block.timestamp + 1 days));
        assertEq(h.deduct(5e17, 0), 5e17, "zero-shares should be a passthrough");
    }

    /// Ceil rounding keeps >= 1 atom withheld until dripEnd, even for a 1-atom reserve deep into
    /// its window — the invariant that makes SwapCore's E419 condition
    /// (`amount > 0 && now < dripEnd`) exactly equivalent to `vestingOutstanding > 0`.
    function test_DustReserveWithheldUntilDripEnd() public {
        uint64 start = uint64(block.timestamp);
        h.set(1, start, start + 60 days); // 1-atom reserve; floor rounding would zero it instantly
        vm.warp(start + 60 days - 1);
        // outstanding = ceil(1 * 1 / 60d) = 1 atom -> deduction = 1*WAD/1e18 shares = 1 wei of price
        assertEq(h.deduct(2e18, 1e18), 2e18 - 1, "dust reserve released before dripEnd");
        vm.warp(start + 60 days);
        assertEq(h.deduct(2e18, 1e18), 2e18, "reserve not fully released at dripEnd");
    }
}
