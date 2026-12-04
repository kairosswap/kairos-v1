// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title LiquidationVestingTest
/// @notice Regression tests for extending the NAV-crystallization guard to liquidations. A buyer-side
///         liquidation force-settles at the collateral boundary: the full buyer collateral moves into
///         the pool, beyond the swap's fair mark (which projects the remaining floating leg at the mild
///         base rate, not the spiked reference). Crediting that jump straight to NAV would let a share
///         minted an instant before the (permissionless, observable) liquidation skim it. The fix routes
///         the excess through the same per-market vesting reserve the early-exit path uses: it is held
///         out of the share price and drips linearly to zero over the swap's canceled remaining term.
///         These tests pin: (1) share-price continuity across a buyer-side liquidation, (2) that the
///         reserve actually engages, (3) that a JIT depositor captures ~nothing after only the vest,
///         (4) that the incumbent is not diluted, and (5) that a pool-side liquidation (a NAV *loss*,
///         jump <= 0) books nothing — the loss-side ordering gap is closed on the withdrawal path by
///         the accrued-only burn floor (getPoolBurnPrice; see WithdrawBurnFloor.t.sol).
contract LiquidationVestingTest is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal fmkt; // BUY_FLOATING (buyer-side liquidation on a reference spike)
    bytes32 internal xmkt; // BUY_FIXED  (pool-side liquidation on a reference spike)

    uint64 internal constant LEV = 1e18;
    uint32 internal constant TERM = 90 days;
    uint256 internal constant LP_AMT = 1_000_000e6;
    uint256 internal constant NOTIONAL = 2_000_000e6;
    int256 internal constant START_RATE = 0.05e18; // 5%
    int256 internal constant SPIKE_RATE = 2.5e18; // 250% reference spike → buyer/pool underwater
    // Low positive base rate applied at liquidation time: the accrued reference spike exhausts the
    // buyer's collateral (liquidatable), but the fair mark projects the *remaining* floating leg at this
    // low base rate — below the swap's fixed rate — so the full-term mark reverses below the seized
    // collateral. That gap (accrued >= collateral > fair mark) is what the drip must withhold. Kept
    // strictly positive so the Cumulative projected-leg guard (E512) does not trip in getPoolSharePrice.
    int256 internal constant LOW_BASE = 0.001e18; // 0.1%
    // Grazing spike for the nonzero-jump tests: low enough that the swap is NOT yet liquidatable at
    // the 30-day mark, so the walk can stop at the FIRST liquidatable step. The accrued overshoot
    // beyond the trigger is then at most one step's accrual, while LOW_BASE reverses the projected
    // remaining leg — leaving fair mark well below the seized collateral: a real positive jump.
    int256 internal constant GRAZE_RATE = 0.18e18; // 18%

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

        (xmkt, fmkt) = swapCore.createMarket(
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

    function _withdrawAll(bytes32 mkt, address lp) internal returns (uint256) {
        vm.roll(block.number + 1); // clear the 1-block deposit lock
        vm.prank(lp);
        return swapCore.withdrawCollateral(mkt, type(uint256).max, lp, lp, 0, 0);
    }

    function _rawIdlePrice(bytes32 mkt) internal view returns (uint256) {
        (uint256 ts, uint256 tc, ) = swapCore.getPoolMetrics(mkt);
        return (tc * WAD) / ts;
    }

    function _liquidate(bytes32 swapId) internal {
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
    }

    /// @dev Arms a buyer-side-liquidatable BUY_FLOATING swap: incumbent LP + one swap, advanced to
    ///      mid-life with the reference rate spiked so the accrued floating leg exhausts the buyer's
    ///      collateral. Returns after the index snapshot so liquidateSwap sees the underwater state.
    function _armBuyerLiquidatable() internal returns (bytes32 swapId) {
        _supplyCollateral(lp1, fmkt, LP_AMT);
        swapId = _buySwap(buyer1, fmkt, NOTIONAL);
        _advanceTime(30 days);
        refO.setValue(SPIKE_RATE);
        baseO.setValue(LOW_BASE); // reverses the projected remaining leg → fair mark < seized collateral
        swapCore.updateMarketRateIndex(fmkt);
    }

    /// @dev Advances in 6h steps until `swapId` first becomes liquidatable, probing via
    ///      snapshot/revert so the state is left armed (index freshly snapped, swap un-liquidated).
    ///      Warps are ABSOLUTE (`armTs + steps·6h`): with via_ir, `block.timestamp + secs` is
    ///      loop-invariant-hoisted and a relative warp would freeze time (see the warp-anchor rule).
    ///      Returns the first-liquidatable timestamp; callers assert steps > 0 via `armTs` so the
    ///      graze calibration can't silently degenerate into the deep-overshoot (jump == 0) regime.
    function _walkToFirstLiquidatable(bytes32 swapId, uint256 armTs) internal returns (uint256 liqTs) {
        for (uint256 steps = 0; steps < 240; steps++) {
            liqTs = armTs + steps * 6 hours;
            vm.warp(liqTs);
            swapCore.updateMarketRateIndex(fmkt);
            uint256 snap = vm.snapshotState();
            vm.prank(liquidator);
            bool liquidatable;
            try swapCore.liquidateSwap(swapId) { liquidatable = true; } catch {}
            vm.revertToState(snap);
            if (liquidatable) {
                assertGt(steps, 0, "graze arming was already liquidatable - recalibrate GRAZE_RATE");
                return liqTs;
            }
        }
        revert("swap never became liquidatable");
    }

    /// @dev Arms a buyer-side liquidation with a NONZERO jump: the grazing spike walks the accrued
    ///      obligation just past the buyer's collateral while LOW_BASE reverses the projected
    ///      remaining leg, so fair mark < seized collateral and the difference must be withheld.
    ///      Returns the swap and the (first-liquidatable) timestamp the walk parked at.
    function _armNonzeroJump() internal returns (bytes32 swapId, uint256 liqTs) {
        uint256 entryTs = block.timestamp; // read before any warp in this frame (via_ir CSE hazard)
        _supplyCollateral(lp1, fmkt, LP_AMT);
        swapId = _buySwap(buyer1, fmkt, NOTIONAL);
        refO.setValue(GRAZE_RATE);
        baseO.setValue(LOW_BASE);
        floatBaseO.setValue(LOW_BASE);
        liqTs = _walkToFirstLiquidatable(swapId, entryTs + 30 days);
    }

    // ── Tests ───────────────────────────────────────────────────────────

    /// (1) Share price must not jump across a buyer-side liquidation — the point of the fix.
    function test_SharePriceContinuousAcrossBuyerLiquidation() public {
        bytes32 s = _armBuyerLiquidatable();

        uint256 pBefore = swapCore.getPoolSharePrice(fmkt);
        _liquidate(s);
        uint256 pAfter = swapCore.getPoolSharePrice(fmkt);

        assertApproxEqRel(pAfter, pBefore, 2e15, "share price jumped across liquidation"); // <=0.2%
    }

    /// (2) A single-swap buyer-side liquidation books NOTHING: the liquidation trigger is
    ///     accrued-only, so BOTH marginal marks (fair and accrued — the vest sizes against their min)
    ///     are already pinned at the swap's realized collateral (the Cumulative cross-term keeps
    ///     active-bucket MtM consistent with what settlement/liquidation realizes), so there is no
    ///     jump to withhold. The positive-jump case the drip exists for is an AGGREGATION effect — a
    ///     bucket of heterogeneous-rate swaps near the summed collateral cap, where one swap's
    ///     marginal contribution diverges from its own seized collateral (see
    ///     PoolInternalsLib._swapMarginalMtmPnL's contract). That is not reproducible with one swap
    ///     and is intentionally not asserted here; this test instead pins the single-swap no-op so the
    ///     mechanism can't silently start over-withholding on the common path.
    function test_SingleBuyerLiquidationBooksNothing() public {
        bytes32 s = _armBuyerLiquidatable();
        _liquidate(s);
        assertApproxEqRel(swapCore.getPoolSharePrice(fmkt), _rawIdlePrice(fmkt), 1e12, "single-swap liquidation withheld value");
    }

    /// (3) A JIT depositor that front-runs a buyer-side liquidation and withdraws after the vest window
    ///     captures ~nothing. In this single-swap setup that holds because the mark is already consistent
    ///     with the realized value (jump == 0, nothing to skim); the test guards that the added
    ///     liquidation hook does not open a new skim on the multi-LP path.
    function test_JitDepositorCapturesNothingAfterVest() public {
        _supplyCollateral(lp1, fmkt, LP_AMT); // incumbent
        bytes32 s = _buySwap(buyer1, fmkt, NOTIONAL);
        _advanceTime(30 days);
        refO.setValue(SPIKE_RATE);
        baseO.setValue(LOW_BASE); // reverses the projected remaining leg → fair mark < seized collateral
        swapCore.updateMarketRateIndex(fmkt);

        // Attacker front-runs the public liquidation with a large deposit.
        uint256 attackerIn = 500_000e6;
        _supplyCollateral(lp2, fmkt, attackerIn);

        _liquidate(s);

        // Advance PAST the profit-vest window but far short of the ~60-day drip horizon.
        _advanceTime(admin.lpProfitVestSeconds() + 1);

        uint256 out = _withdrawAll(fmkt, lp2);

        // Attacker gets ~its deposit back — no skim. Small margin for the drip sliver it legitimately
        // earned during the 12h it was actually exposed.
        assertLe(out, (attackerIn * 1005) / 1000, "JIT depositor skimmed the liquidation jump");
    }

    /// (4) Incumbent is not diluted by a concurrent JIT deposit around a buyer-side liquidation: after
    ///     the attacker exits, the incumbent still recovers at least its principal (the seized buyer
    ///     collateral is a real pool gain and stays with the LP that bore the exposure).
    function test_IncumbentNotDilutedByJit() public {
        _supplyCollateral(lp1, fmkt, LP_AMT);
        bytes32 s = _buySwap(buyer1, fmkt, NOTIONAL);
        _advanceTime(30 days);
        refO.setValue(SPIKE_RATE);
        baseO.setValue(LOW_BASE); // reverses the projected remaining leg → fair mark < seized collateral
        swapCore.updateMarketRateIndex(fmkt);

        uint256 attackerIn = 500_000e6;
        _supplyCollateral(lp2, fmkt, attackerIn);
        _liquidate(s);

        _advanceTime(admin.lpProfitVestSeconds() + 1);
        _withdrawAll(fmkt, lp2); // attacker exits with ~its deposit

        _advanceTime(TERM); // well past the drip horizon
        uint256 incumbentOut = _withdrawAll(fmkt, lp1);

        // The seized buyer collateral is a real gain to the pool; routed to the incumbent, not skimmed.
        assertGe(incumbentOut, LP_AMT, "incumbent recovered less than principal - diluted by the JIT deposit");
    }

    /// (5) A pool-side liquidation is a NAV *loss* (jump <= 0), so it books nothing: the reported price
    ///     equals the raw idle price with no withholding. Guards the jump <= 0 no-op; the loss-side
    ///     ordering gap is closed by the accrued-only burn floor on the withdrawal path instead
    ///     (WithdrawBurnFloor.t.sol).
    function test_PoolLiquidationBooksNothing() public {
        _supplyCollateral(lp1, xmkt, LP_AMT);
        bytes32 s = _buySwap(buyer1, xmkt, NOTIONAL);
        _advanceTime(30 days);
        refO.setValue(SPIKE_RATE); // fixed-payer buyer receives floating → POOL underwater
        swapCore.updateMarketRateIndex(xmkt);

        _liquidate(s);

        // No reserve booked on the loss side → reported price is the plain idle price.
        assertApproxEqRel(swapCore.getPoolSharePrice(xmkt), _rawIdlePrice(xmkt), 1e12, "pool-side liquidation withheld value");
    }

    /// (6) The gain-side hook actually BOOKS in the graze regime: liquidating at the first
    ///     liquidatable step leaves accrued ≈ collateral while the fair mark (reversed remaining
    ///     leg) sits well below it. The jump must be withheld (share price continuous), be
    ///     materially nonzero, and fully drip in by the swap's original expiry. Complements the
    ///     jump == 0 no-op pins above — without this the drip wiring is only exercised as a no-op.
    function test_BuyerLiquidationBooksNonzeroJumpAndDrips() public {
        (bytes32 s, uint256 liqTs) = _armNonzeroJump();

        uint256 pBefore = swapCore.getPoolSharePrice(fmkt);
        _liquidate(s);
        uint256 pAfter = swapCore.getPoolSharePrice(fmkt);
        uint256 rawIdle = _rawIdlePrice(fmkt);

        assertApproxEqRel(pAfter, pBefore, 2e15, "share price jumped across liquidation"); // <=0.2%
        // Nonzero booking: the raw idle price sits materially above the reported price.
        assertGe(rawIdle - pAfter, rawIdle / 500, "no value withheld - jump regime lost its arming");

        vm.warp(liqTs + TERM); // absolute warp past dripEnd (liquidation + canceled remaining term)
        assertApproxEqRel(swapCore.getPoolSharePrice(fmkt), rawIdle, 1e12, "reserve did not fully drip by expiry");
    }

    /// (6b) JIT deposit against the NONZERO jump: front-running the liquidation and leaving after
    ///      only the profit-vest window captures ~nothing of the withheld gain.
    function test_JitDepositorCapturesNothingFromNonzeroJump() public {
        (bytes32 s, uint256 liqTs) = _armNonzeroJump();

        uint256 attackerIn = 500_000e6;
        _supplyCollateral(lp2, fmkt, attackerIn);
        _liquidate(s);

        vm.warp(liqTs + admin.lpProfitVestSeconds() + 1); // absolute warp just past the vest window
        uint256 out = _withdrawAll(fmkt, lp2);
        // ~Deposit back plus at most the drip sliver earned while actually exposed.
        assertLe(out, (attackerIn * 1005) / 1000, "JIT depositor skimmed the liquidation jump");
    }
}
