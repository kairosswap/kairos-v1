// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import "../contracts/lib/SwapFormulas.sol";

/// @title BuySwapCollateralCap
/// @notice Exercises the maxTotalIn (E513) slippage protection added to SwapCore.buySwap.
///         The vulnerability it closes: rateBound / maxMarkup do not bound the tokens
///         pulled from the buyer, because calculateBuyerCollateral uses abs(baseRate).
///         A favorable rate-bound check (BUY_FLOATING with baseRate above its floor,
///         BUY_FIXED with baseRate negative below the swapRate ceiling) can still
///         inflate the posted collateral — and therefore total tokens pulled.
contract BuySwapCollateralCapTest is BaseTest {
    uint256 internal constant LP_DEPOSIT = 1_000_000e6;
    uint256 internal constant NOTIONAL = 10_000e6;

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, LP_DEPOSIT);
        _supplyCollateral(lp1, floatingMarketId, LP_DEPOSIT);
    }

    // ── Snapshot-based probe ───────────────────────────────────────────────
    //
    // We can't compute totalBuyerRequired exactly from outside the contract
    // because the utilization fee depends on an integral over [uPre, uPost] and
    // the protocol fee depends on Admin config that may have moved. Easiest
    // robust pattern: snapshot, execute the buy with the sentinel to learn the
    // actual total pulled, revert, then re-execute with the cap we want to test.

    function _probeTotalIn(address buyer, bytes32 marketId, uint256 notional) internal returns (uint256 totalIn) {
        uint256 snap = vm.snapshotState();

        _mintAndApprove(buyer, notional);
        uint256 balBefore = token.balanceOf(buyer);
        vm.prank(buyer);
        swapCore.buySwap(marketId, notional, buyer, type(int256).max, 0, type(uint256).max);
        uint256 balAfter = token.balanceOf(buyer);
        totalIn = balBefore - balAfter;

        vm.revertToState(snap);
    }

    // ── Backward-compat regression guard ───────────────────────────────────

    function test_sentinel_disablesCap() public {
        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        bytes32 swapId = swapCore.buySwap(
            fixedMarketId,
            NOTIONAL,
            buyer1,
            type(int256).max,
            0,
            type(uint256).max
        );
        assertTrue(swapId != bytes32(0), "buy should succeed with sentinel");
    }

    // ── maxTotalIn (E513) ──────────────────────────────────────────────────

    function test_maxTotalIn_exactEquality_passes() public {
        uint256 expectedTotal = _probeTotalIn(buyer1, fixedMarketId, NOTIONAL);

        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        bytes32 swapId = swapCore.buySwap(
            fixedMarketId,
            NOTIONAL,
            buyer1,
            type(int256).max,
            0,
            expectedTotal // exact == max → passes (`>` is strict)
        );
        assertTrue(swapId != bytes32(0), "equality should pass");
    }

    function test_maxTotalIn_oneWeiUnder_reverts() public {
        uint256 expectedTotal = _probeTotalIn(buyer1, fixedMarketId, NOTIONAL);

        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E513.selector);
        swapCore.buySwap(fixedMarketId, NOTIONAL, buyer1, type(int256).max, 0, expectedTotal - 1);
    }

    function test_maxTotalIn_zero_reverts() public {
        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E513.selector);
        swapCore.buySwap(fixedMarketId, NOTIONAL, buyer1, type(int256).max, 0, 0);
    }

    // ── Canonical finding scenario: BUY_FLOATING ───────────────────────────

    /// @notice Buyer simulates at baseRate = 5%, sets a 4% floor for rateBound, and a
    ///         maxTotalIn within ~1% of the simulated total. Oracle then moves baseRate
    ///         to 10% — passes the floor (favorable for the fixed leg the buyer receives)
    ///         but inflates collateral by ~2x. E513 must fire.
    function test_floating_rateFloorPasses_butMaxTotalInFires() public {
        uint256 expectedTotal = _probeTotalIn(buyer1, floatingMarketId, NOTIONAL);
        uint256 capWithBuffer = expectedTotal + expectedTotal / 100; // 1% slippage

        // Oracle moves: baseRate jumps from 5% to 10%. Buyer's 4% floor (rateBound)
        // still passes. Collateral roughly doubles because |baseRate| doubles.
        _setOracleRate(floatingBaseSwapRateOracle, 0.10e18);

        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E513.selector);
        swapCore.buySwap(
            floatingMarketId,
            NOTIONAL,
            buyer1,
            int256(0.04e18), // floor at 4%, current 10% passes
            0,
            capWithBuffer
        );
    }

    /// @notice Same setup, but with the sentinel cap. Pre-patch code would have silently
    ///         pulled the inflated total. We confirm the buy now succeeds *and* that the
    ///         actual tokens pulled exceeds the simulated cap, demonstrating the
    ///         attack surface was real.
    function test_floating_unbounded_pullsInflatedTotal() public {
        uint256 expectedTotal = _probeTotalIn(buyer1, floatingMarketId, NOTIONAL);

        _setOracleRate(floatingBaseSwapRateOracle, 0.10e18);

        _mintAndApprove(buyer1, NOTIONAL);
        uint256 balBefore = token.balanceOf(buyer1);
        vm.prank(buyer1);
        swapCore.buySwap(floatingMarketId, NOTIONAL, buyer1, int256(0.04e18), 0, type(uint256).max);
        uint256 spent = balBefore - token.balanceOf(buyer1);
        assertGt(
            spent,
            expectedTotal,
            "post-move total must exceed pre-move (demonstrates the unbounded exposure)"
        );
    }

    // ── BUY_FIXED with negative baseRate ────────────────────────────────────

    /// @notice With BUY_FIXED and a negative baseRate, swapRate = baseRate + utilFee +
    ///         riskPremium (signed) can satisfy the rate-ceiling check while
    ///         |baseRate| inflates collateral and therefore totalIn. E513 must fire.
    /// @dev    Runs on a SpotCompound market: a negative baseRate is only legitimate where the
    ///         floating leg can also go negative. On a Cumulative reference it is rejected up
    ///         front by E512 (see NegativeBaseRateGate.t.sol), so the maxTotalIn path can only
    ///         be reached — and therefore only needs guarding — on a signed-rate convention.
    function test_fixed_negativeBaseRate_maxTotalInFires() public {
        MockOracle spotRef = new MockOracle();
        spotRef.setValue(DEFAULT_REF_RATE);
        (bytes32 spotFixedMarketId, ) = swapCore.createMarket(
            address(spotRef),
            address(floatingBaseSwapRateOracle), // fixedBaseSwapRateOracle (un-attested: Spot slots forbid the compounded attestation)
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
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
            Types.RateConvention.SpotCompoundRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
        _supplyCollateral(lp1, spotFixedMarketId, LP_DEPOSIT);

        _setOracleRate(floatingBaseSwapRateOracle, -0.05e18);

        uint256 expectedTotal = _probeTotalIn(buyer1, spotFixedMarketId, NOTIONAL);

        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E513.selector);
        swapCore.buySwap(
            spotFixedMarketId,
            NOTIONAL,
            buyer1,
            int256(0.01e18), // ceiling > signed swapRate, so passes
            0,
            expectedTotal - 1 // cap one wei under actual
        );
    }

    // ── Ordering: E513 fires only after pre-existing checks pass ───────────

    /// @notice E510 (rate bound) must still take precedence over the new cap —
    ///         preserves error-code semantics integrators use for UI messaging.
    function test_rateBound_takesPrecedence_overMaxTotalIn() public {
        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        // BUY_FIXED with ceiling = 0: swapRate > 0 → E510.
        vm.expectRevert(Errors.E510.selector);
        swapCore.buySwap(
            fixedMarketId,
            NOTIONAL,
            buyer1,
            int256(0), // ceiling at 0 — definitely exceeded
            0,
            0 // tight cap that would also revert E513 — but E510 fires first
        );
    }

    /// @notice E511 (maxMarkup) also takes precedence over the new cap.
    function test_maxMarkup_takesPrecedence_overMaxTotalIn() public {
        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E511.selector);
        swapCore.buySwap(
            fixedMarketId,
            NOTIONAL,
            buyer1,
            type(int256).max,
            1, // markup ceiling of 1 wei — definitely exceeded
            0 // tight cap (would also revert E513) — but E511 fires first
        );
    }
}
