// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapter.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";
import "../../contracts/interfaces/Types.sol";

/// @title KairosBuyerAdapter — Closeout-aware NAV regression
/// @notice The accrued-only `getSwapNetAmount` basis is blind to the still-locked
///         remaining term: right after entry it reports ~full collateral even if the
///         remaining-tenor base rate has moved hard against the buyer, while an
///         immediate `exitSwapEarly` would return far less. A redeemer could exit the
///         Vault V2 at that inflated NAV and dump the closeout loss on the remaining
///         depositors (Morpho V2 realizes losses immediately via `min(realAssets, cap)`,
///         so it only protects depositors if `realAssets()` reports the loss).
///
///         These tests pin the fix: for a live, early-exitable, past-entry swap,
///         `_realAssets()` is the more conservative of the accrued/liquidation-capped
///         value and the immediate early-exit closeout before the early-exit fee — so it exceeds
///         what `exitSwapEarly` returns this block by exactly the fee. Exact magnitudes depend on market
///         config (the original PoC used a 30-day market: 4,402.256488 → 209.631262 USDC);
///         the asserted relationships are config-independent.
contract BuyerAdapterCloseoutNavTest is BaseTest {
    MockVaultV2Factory public vaultFactory;
    MockVaultV2 public vault;
    KairosBuyerAdapterFactory public adapterFactory;
    KairosBuyerAdapter public adapter;

    address public vaultOwner;
    address public allocator;
    address public redeemer;

    uint256 internal constant NOTIONAL = 100_000e6;

    function setUp() public override {
        super.setUp();

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");
        redeemer = makeAddr("redeemer");

        vaultFactory = new MockVaultV2Factory();
        vault = MockVaultV2(vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("closeout-nav")));

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();

        adapterFactory = new KairosBuyerAdapterFactory(address(swapCore));

        vm.prank(vaultOwner);
        adapter = KairosBuyerAdapter(adapterFactory.createAdapter(address(vault), address(token), 50, fixedMarketId));

        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));

        token.mint(address(vault), 10_000_000e6);
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);
        // Age the seed a full seasoning window so buys price at the seasoned utilization fee
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
    }

    // ── Helpers ───────────────────────────────────────────────────────────

    function _buyViaAdapter(KairosBuyerAdapter a, bytes32 marketId, uint256 notional) internal returns (bytes32) {
        vm.prank(allocator);
        vault.buySwap(address(a), marketId, notional, notional);
        bytes32[] memory ids = a.getSwapIdsInMarket(marketId);
        return ids[ids.length - 1];
    }

    /// @dev What an immediate exit pays for a position marked at `nav`: the fee-free closeout less
    ///      the early-exit fee on its net. Exact while neither collateral nor backing caps the exit.
    function _exitPayoutAt(bytes32 swapId, uint256 nav) internal view returns (uint256) {
        uint256 posted = _collateralAndBounty(swapId);
        uint256 net = nav > posted ? nav - posted : posted - nav;
        return nav - net * DEFAULT_EARLY_EXIT_FEE / 1e18;
    }

    /// @dev Posted buyer value: remaining collateral margin plus the prefunded liquidation bounty
    ///      (collateralBalance is field 4, liquidationBounty is the last field of SwapPosition).
    function _collateralAndBounty(bytes32 swapId) internal view returns (uint256 posted) {
        (, , , , uint256 collateralBalance, , , , , , , , , uint256 liquidationBounty) =
            swapCore.swapPositions(swapId);
        return collateralBalance + liquidationBounty;
    }

    // ── Core: NAV reflects an adverse remaining-term base-rate move ─────────

    /// @notice The bug-and-fix in one test: the accrued MtM (`getSwapNetAmount`, the old
    ///         NAV basis) does not budge when the base rate moves, while the closeout-aware
    ///         `realAssets()` marks down. A same-direction move that never touched NAV
    ///         before now does.
    function test_realAssets_marksDownOnAdverseBaseMove_whileAccruedIsBlind() public {
        bytes32 swapId = _buyViaAdapter(adapter, fixedMarketId, NOTIONAL);
        _advanceTime(1); // elapse 1s so the closeout leg engages (no same-block short-circuit)

        (uint256 accruedBefore, ) = swapCore.getSwapNetAmount(swapId);
        uint256 navBefore = adapter.realAssets();

        // Sharp adverse move for a BUY_FIXED buyer (pays fixed, receives floating): crater the
        // projected remaining-tenor floating rate from the 5% entry to 0.1%. On a Cumulative market
        // the monotone index floors the projection at zero — a negative base quote is rejected (E512),
        // so the sharpest valid adverse move is toward that floor.
        baseSwapRateOracle.setValue(0.001e18);

        (uint256 accruedAfter, ) = swapCore.getSwapNetAmount(swapId);
        uint256 navAfter = adapter.realAssets();

        assertEq(accruedAfter, accruedBefore, "accrued MtM is blind to the base-rate move (old NAV basis)");
        assertLt(navAfter, navBefore, "closeout-aware NAV reflects the adverse base-rate move (the fix)");
    }

    /// @notice A live swap's reported NAV is exactly what an immediate `exitSwapEarly` pays this
    ///         block plus the early-exit fee. Excluding the fee keeps NAV continuous into expiry,
    ///         where settlement charges none; the remaining-leg markdown is still included.
    function test_realAssets_isEarlyExitProceedsBeforeFee() public {
        bytes32 swapId = _buyViaAdapter(adapter, fixedMarketId, NOTIONAL);
        _advanceTime(1);

        // Move the base rate so the closeout is a non-trivial markdown (not just the fee). A
        // negative base quote is rejected on Cumulative markets (E512), so drop toward the zero
        // floor instead.
        baseSwapRateOracle.setValue(0.001e18);

        uint256 navPreExit = adapter.realAssets();
        assertLt(navPreExit, _collateralAndBounty(swapId), "control: buyer owes on the closeout");
        uint256 expected = _exitPayoutAt(swapId, navPreExit);

        uint256 vaultBalBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.exitSwapEarly(address(adapter), swapId, 0);
        uint256 proceeds = token.balanceOf(address(vault)) - vaultBalBefore;

        assertGt(proceeds, 0, "control: exit not collateral-capped");
        assertEq(proceeds, expected, "exit pays the fee-free NAV less the fee");
        assertGt(navPreExit, proceeds, "NAV excludes the fee the exit charges");
    }

    // ── Same-block positions: closeout markdown applies from the entry block ─

    /// @notice The entry-block fix. A just-opened swap is marked down to its closeout value in
    ///         the SAME block it is bought — not left at full collateral+bounty for one block.
    ///         The accrued MtM is zero at entry (no elapsed time), so the old behavior reported
    ///         the full posted value; an immediate closeout already owes the whole remaining-term
    ///         fee/rate obligation. Leaving the markdown off for one block would let a vault
    ///         pricing shares on realAssets() quote an entry-block redemption above the value
    ///         every later block reports, and the redeemer would skim that gap from the depositors
    ///         who stay. NAV must be marked below posted from t=0, and continuous into t=1.
    function test_sameBlockBuy_appliesCloseoutMarkdown() public {
        bytes32 swapId = _buyViaAdapter(adapter, fixedMarketId, NOTIONAL);
        // No time advance: block.timestamp == entryTimestamp.

        uint256 posted = _collateralAndBounty(swapId);
        uint256 navSameBlock = adapter.realAssets();

        assertGt(navSameBlock, 0, "same-block NAV is positive");
        assertLt(
            navSameBlock,
            posted,
            "entry-block NAV is marked below posted collateral+bounty (remaining-term fee/rate)"
        );

        // No entry-block premium: the value one second later is essentially identical, so the
        // downward jump a same-block redeemer used to capture is gone.
        _advanceTime(1);
        uint256 navNextSecond = adapter.realAssets();
        assertApproxEqRel(navSameBlock, navNextSecond, 1e15, "NAV is continuous across t=0 -> t=1 (no entry-block premium)");
    }

    /// @notice Consequence of marking at entry: same-block NAV now reads the base-rate oracle
    ///         (the closeout needs the remaining-tenor rate), so a stale oracle reverts in the
    ///         entry block too — consistent with every later block, fail-closed rather than
    ///         silently overstating a fresh position.
    function test_sameBlockBuy_dependsOnBaseOracle() public {
        _buyViaAdapter(adapter, fixedMarketId, NOTIONAL);
        // No time advance.

        baseSwapRateOracle.setShouldRevert(true);
        vm.expectRevert();
        adapter.realAssets();
    }

    /// @notice The entry-block markdown applies to BUY_FLOATING buyers too, where fees ride the
    ///         floating leg (not the fixed leg as in BUY_FIXED). A freshly-opened floating position
    ///         is marked below posted collateral+bounty in its own block and stays continuous into
    ///         t+1 — exercising the swapDuration == 0 path for the other market type. The default
    ///         market pair (fixedMarketId / floatingMarketId) shares the same tenor, oracles and
    ///         Cumulative convention, so only the leg routing differs.
    function test_sameBlockBuy_appliesCloseoutMarkdown_buyFloating() public {
        _supplyCollateral(lp2, floatingMarketId, 5_000_000e6);
        vm.prank(vaultOwner);
        KairosBuyerAdapter floatingAdapter =
            KairosBuyerAdapter(adapterFactory.createAdapter(address(vault), address(token), 50, floatingMarketId));
        vm.prank(vaultOwner);
        vault.addAdapter(address(floatingAdapter));

        bytes32 swapId = _buyViaAdapter(floatingAdapter, floatingMarketId, NOTIONAL);
        // No time advance: block.timestamp == entryTimestamp.

        uint256 posted = _collateralAndBounty(swapId);
        uint256 navSameBlock = floatingAdapter.realAssets();

        assertGt(navSameBlock, 0, "same-block BUY_FLOATING NAV is positive");
        assertLt(navSameBlock, posted, "entry-block BUY_FLOATING NAV is marked below posted collateral+bounty");

        _advanceTime(1);
        assertApproxEqRel(
            navSameBlock,
            floatingAdapter.realAssets(),
            1e15,
            "BUY_FLOATING NAV is continuous across t=0 -> t=1 (no entry-block premium)"
        );
    }

    // ── Pool liquidatable: NAV reports the liquidation payout, not the lower closeout ─

    /// @notice The pool-liquidatable regression. Once the accrued pool-side obligation crosses the
    ///         liquidation threshold, ANYONE can call `liquidateSwap` this block and the buyer
    ///         realizes collateral + bounty + (poolBacking - liquidatorReward). A voluntary early
    ///         exit also prices the remaining term, which — after an adverse remaining-tenor move —
    ///         quotes strictly below that. The old unconditional min took the lower closeout, so a
    ///         vault pricing deposit shares on realAssets() understated NAV against value already
    ///         claimable, letting a new depositor mint against collateral owed to incumbents. The
    ///         fix reports the executable liquidation payout while the pool is liquidatable.
    function test_realAssets_reportsLiquidationPayout_notLowerCloseout_whenPoolLiquidatable() public {
        bytes32 swapId = _buyViaAdapter(adapter, fixedMarketId, NOTIONAL);

        // Realized reference-rate increase over most of the term drives the accrued pool-side
        // obligation above the pool liquidation threshold (same recipe as the pool-side case in
        // Liquidation.t.sol): the pool now owes the buyer more than poolBacking - liquidatorReward.
        // Elapse a tenth of the term (small realized index growth, so its compounding cross-term
        // stays small and the large remaining term dominates the closeout), then spike the realized
        // reference rate just enough to push the accrued pool-side obligation over the liquidation
        // threshold. A far larger spike would saturate the closeout at the pool-backing cap too and
        // hide the divergence — this regime is the one the finding describes.
        _advanceTimeAndIndex(uint256(DEFAULT_SWAP_TERM) / 10);
        _setOracleRate(referenceRateOracle, DEFAULT_REF_RATE * 12);
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Adverse remaining-tenor quote: crater the projected floating rate the BUY_FIXED buyer
        // still receives over the remaining term (5% -> 0.1%; a negative quote is rejected on
        // Cumulative markets, E512, so drop toward the zero floor). The remaining leg now favors the
        // pool, so a voluntary early exit forfeits/owes it and pays less than the accrued-only
        // liquidation payout — the divergence the finding requires.
        baseSwapRateOracle.setValue(0.001e18);

        // Reported per-swap NAV (adapter holds no idle balance, so realAssets == this single value).
        uint256 reportedNav = swapCore.getBuyerSettlementValue(swapId);
        assertEq(reportedNav, adapter.realAssets(), "realAssets sums to the single tracked swap value");

        // Actual liquidation payout to the adapter (the buyer). A successful call also proves the
        // precondition: liquidateSwap reverts E507 if the swap is not liquidatable.
        uint256 liqSnap = vm.snapshotState();
        uint256 adapterBalBeforeLiq = token.balanceOf(address(adapter));
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
        uint256 liquidationPayout = token.balanceOf(address(adapter)) - adapterBalBeforeLiq;
        vm.revertToState(liqSnap);

        // Voluntary early-exit closeout from the identical state (the old NAV basis under the min).
        uint256 exitSnap = vm.snapshotState();
        uint256 vaultBalBeforeExit = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.exitSwapEarly(address(adapter), swapId, 0);
        uint256 closeoutProceeds = token.balanceOf(address(vault)) - vaultBalBeforeExit;
        vm.revertToState(exitSnap);

        // The two realizable values diverge and liquidation pays strictly more — the bug's premise.
        assertLt(closeoutProceeds, liquidationPayout, "early-exit closeout is below the liquidation payout");

        // The fix: NAV reports the executable liquidation payout, NOT the lower closeout the old
        // unconditional min would have taken. This is exactly the buyer payout liquidateSwap realizes.
        assertEq(reportedNav, liquidationPayout, "NAV equals the realizable liquidation payout");
        assertGt(reportedNav, closeoutProceeds, "NAV is not marked down to the lower early-exit closeout");
    }

    // ── minExitAmount slippage behavior is unchanged ───────────────────────

    /// @notice The fix does not touch `exitSwapEarly`'s slippage check. A bound above the
    ///         realizable payout still reverts; a bound at the payout still passes. The payout is
    ///         NAV less the early-exit fee, so NAV itself is not a valid bound.
    function test_minExitAmount_behaviorUnchanged() public {
        bytes32 swapId = _buyViaAdapter(adapter, fixedMarketId, NOTIONAL);
        _advanceTime(1);
        // Cumulative floor: a negative base quote is rejected (E512); drop toward zero instead.
        baseSwapRateOracle.setValue(0.001e18);

        uint256 nav = adapter.realAssets();
        uint256 predicted = _exitPayoutAt(swapId, nav);

        // NAV excludes the fee, so bounding at NAV reverts.
        vm.prank(allocator);
        vm.expectRevert();
        vault.exitSwapEarly(address(adapter), swapId, nav);

        // Bound above the payout reverts (state rolls back, swap stays live).
        vm.prank(allocator);
        vm.expectRevert();
        vault.exitSwapEarly(address(adapter), swapId, predicted + 1);

        // Bound at the payout succeeds.
        uint256 vaultBalBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.exitSwapEarly(address(adapter), swapId, predicted);
        assertEq(token.balanceOf(address(vault)) - vaultBalBefore, predicted, "payout met the bound exactly");
    }

    // ── Stale base oracle: revert, never silently overstate ────────────────

    /// @notice A live early-exitable swap makes NAV depend on the base oracle. If it is
    ///         stale, `realAssets()` reverts rather than falling back to the overstated
    ///         accrued value (the accepted liveness-vs-solvency trade-off).
    function test_staleBaseOracle_realAssetsReverts() public {
        _buyViaAdapter(adapter, fixedMarketId, NOTIONAL);
        _advanceTime(1);

        baseSwapRateOracle.setShouldRevert(true);

        vm.expectRevert();
        adapter.realAssets();
    }

    /// @notice The mirror case: a live position the accrued path already values at 0
    ///         (buyer-liquidatable) must NOT let a stale base oracle brick realAssets().
    ///         min(0, closeout) can't drop below 0, so the closeout leg — and its reverting
    ///         oracle read — is skipped. Without the `buyerValue > 0` guard, one wiped position
    ///         with a stale oracle would revert the whole adapter's NAV (it sums every swap).
    function test_zeroValuePosition_staleOracle_doesNotBrickNav() public {
        // 10x-leverage BUY_FIXED Cumulative market: a small adverse move wipes the margin.
        (bytes32 hlFixedMarketId, bytes32 hlFloatingMarketId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(token),
            10e18, // leverageMultiplier: 10x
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
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
        _supplyCollateral(lp1, hlFixedMarketId, 5_000_000e6);
        _supplyCollateral(lp1, hlFloatingMarketId, 5_000_000e6);

        vm.prank(vaultOwner);
        KairosBuyerAdapter hlAdapter =
            KairosBuyerAdapter(adapterFactory.createAdapter(address(vault), address(token), 50, hlFixedMarketId));
        vm.prank(vaultOwner);
        vault.addAdapter(address(hlAdapter));

        bytes32 swapId = _buyViaAdapter(hlAdapter, hlFixedMarketId, NOTIONAL);

        // Floating leg stalls (Cumulative clamps the index flat) while the buyer keeps paying
        // fixed, so the 10x margin is wiped well before expiry.
        referenceRateOracle.setValue(0);
        _advanceTime(DEFAULT_SWAP_TERM - 1);

        // Precondition: the accrued path already values this live position at 0.
        assertEq(swapCore.getBuyerSettlementValue(swapId), 0, "precondition: buyerValue == 0 (liquidatable)");

        uint256 navHealthy = hlAdapter.realAssets();

        // A stale base oracle must not change NAV for an already-zero position (no brick, no revert).
        baseSwapRateOracle.setShouldRevert(true);
        uint256 navStale = hlAdapter.realAssets();

        assertEq(navStale, navHealthy, "stale oracle leaves zero-valued-position NAV unchanged");
    }

    // ── earlyExitAllowed == false: no closeout route, no dependency ─────────

    /// @notice When the market forbids early exit there is no closeout route to mark to,
    ///         so the closeout leg is skipped: NAV stays on the accrued basis, is
    ///         insensitive to the base rate, and does not depend on the base oracle.
    function test_earlyExitDisabled_noCloseoutLeg() public {
        // A sibling market identical to the default except earlyExitAllowed = false.
        (bytes32 noExitMarketId, ) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            false, // earlyExitAllowed
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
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

        vm.prank(vaultOwner);
        KairosBuyerAdapter noExitAdapter =
            KairosBuyerAdapter(adapterFactory.createAdapter(address(vault), address(token), 50, noExitMarketId));
        vm.prank(vaultOwner);
        vault.addAdapter(address(noExitAdapter));
        _supplyCollateral(lp2, noExitMarketId, 5_000_000e6);

        _buyViaAdapter(noExitAdapter, noExitMarketId, NOTIONAL);
        _advanceTime(1);

        uint256 navBefore = noExitAdapter.realAssets();

        // Adverse base move: NAV must not react (no closeout leg).
        baseSwapRateOracle.setValue(-1e18);
        assertEq(noExitAdapter.realAssets(), navBefore, "earlyExit-disabled NAV is insensitive to the base rate");

        // Broken base oracle: NAV must not revert (accrued basis only needs the ref oracle).
        baseSwapRateOracle.setShouldRevert(true);
        assertEq(noExitAdapter.realAssets(), navBefore, "earlyExit-disabled NAV is independent of the base oracle");
    }
}
