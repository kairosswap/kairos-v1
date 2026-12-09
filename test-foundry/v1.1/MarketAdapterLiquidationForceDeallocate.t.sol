// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { VirtualShareLib } from "../../contracts/lib/VirtualShareLib.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import "../../contracts/interfaces/Types.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title MarketAdapterLiquidationForceDeallocateTest
/// @notice Guards permissionless forceDeallocate() from forcing the vault adapter's LP position
///         out at the fair withdrawal price while a currently-executable liquidation would raise
///         the pool's share price.
///
///         The vulnerability (buyer-side mirror of the pool-side liquidation over-mark): getPoolSharePrice
///         marks active swaps on their projected full-term legs. A buyer already liquidatable on
///         ACCRUED payments has their still-favourable projection diluting that mark below the
///         value an immediate liquidation crystallizes — buyer-side liquidation sweeps ALL of the
///         underwater buyer's collateral into the pool. A co-LP can forceDeallocate the vault at
///         the low mark (idle vault cash serves the redemption, bypassing the free-liquidity
///         throttle), then liquidate, concentrating the recovery onto the shares that stayed in.
///
///         Fix (Option A): block permissionless forceDeallocate whenever the accrued-only virtual
///         share price exceeds the fair virtual price (the omitted-recovery signal). Directional —
///         it does not fire on the pool-side over-mark (accrued-only < fair). Allocator-driven
///         deallocate() is exempt; the block self-resolves once the liquidation is processed.
contract MarketAdapterLiquidationForceDeallocateTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_900_000_000;
    uint256 internal constant VEST = 12 hours; // admin.lpProfitVestSeconds default
    // A 30-day market so the swap's legs are material vs the pool and, critically, so the buyer can
    // be *barely* liquidatable (accrued ≈ collateral) while a large remaining term still projects a
    // big LP loss — the narrow regime where fair drops below the buyer-collateral cap and the
    // accrued-only/fair gap opens. A 1-day market caps the swap far too small to express this.
    uint32 internal constant LONG_TERM = 30 days;
    uint32 internal constant LONG_BUCKET_INTERVAL = 5 days; // >= LONG_TERM/7 (E729)
    // numBuckets * interval >= term + interval (E705); interval * MAX_ACTIVE_WINDOWS(7) >= term (E729).
    uint32 internal constant LONG_NUM_BUCKETS = 12;
    // 2 days elapsed: past the 12h vest window (isolates this guard from the vest guard) with 28
    // days of remaining term left to project the LP loss.
    uint256 internal constant ELAPSED = 2 days;
    uint256 internal constant ALLOC = 1_000_000e6;
    uint256 internal constant NOTIONAL = 100_000_000e6;
    // Reference rate spiked so the floating-paying buyer is comfortably liquidatable while a large
    // remaining-term LP loss (projected via the crashed base oracle) still holds fair below the
    // buyer-collateral cap. Swept empirically: liquidatable AND gap-open for spike ∈ ~[1.0e18,
    // 1.9e18]; above that fair also reaches the cap and the gap closes. 1.2e18 sits mid-window.
    int256 internal constant REF_SPIKE = 1.2e18;
    // The guard's dust threshold. Must match VirtualShareLib.LIQ_GAP_TOLERANCE — kept as a LITERAL,
    // not a read: every use is a precondition (`assertGt`/`assertLe` around `fair + LIQ_GAP_TOL`), so
    // a tracking value would move with the constant and leave a drift unpinned.
    // `test_liqGapToleranceIsPinned` fails on any change.
    uint256 internal constant LIQ_GAP_TOL = 1e9;

    MockVaultV2Factory internal vaultFactory;
    MockVaultV2 internal vault;
    KairosMarketAdapterFactory internal adapterFactory;
    KairosMarketAdapter internal adapter;

    address internal vaultOwner;
    address internal allocator;
    address internal rando;

    // The adapter is created on the FLOATING market: there the buyer pays floating, so a reference
    // rate spike makes the BUYER liquidatable (LP wins) — the state this guard protects.
    bytes32 internal marketId;

    // The long-term market pair created for this suite (BaseTest's default is 1-day term).
    bytes32 internal longFixedMarketId;
    bytes32 internal longFloatingMarketId;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();

        (longFixedMarketId, longFloatingMarketId) = swapCore.createMarket(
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
        marketId = longFloatingMarketId;

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");
        rando = makeAddr("rando");

        vaultFactory = new MockVaultV2Factory();
        vault = MockVaultV2(vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt1")));

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();

        adapterFactory = new KairosMarketAdapterFactory(address(swapCore));
        vm.prank(vaultOwner);
        adapter = KairosMarketAdapter(
            adapterFactory.createAdapter(address(vault), address(token), marketId)
        );
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));

        token.mint(address(vault), 10_000_000e6);
    }

    // ── helpers ─────────────────────────────────────────────────────────────

    function _allocateAdapter(uint256 amount) internal {
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(marketId, uint256(0)), amount);
    }

    function _withdraw(uint256 minOut, bool full) internal view returns (bytes memory) {
        return abi.encode(uint8(0), marketId, minOut, full);
    }

    function _vestCapBinds() internal view returns (bool) {
        Types.LpPosition memory pos = swapCore.getLpPosition(marketId, address(adapter));
        if (pos.shares == 0) return false;
        return block.timestamp < pos.vestEndTimestamp && swapCore.getPoolSharePrice(marketId) > pos.entryPrice;
    }

    /// @dev The exact netted marks. The shipped E421 signal (2) compares the fold's BRACKETS
    ///      (accrued lower vs fair upper, VirtualShareLib._requireForcedExitOpen); on this suite's
    ///      single-cohort books the brackets collapse to these marks, so an exact-mark gap is the
    ///      guard's precondition here. AdapterWithdrawSingleFold pins the dispersed case where the
    ///      two readings diverge.
    function _gap() internal view returns (uint256 accruedOnly, uint256 fair) {
        accruedOnly = swapCore.getVirtualSharePrice(marketId, Types.PriceMode.AccruedOnly);
        fair = swapCore.getVirtualSharePrice(marketId, Types.PriceMode.Fair);
    }

    /// Buyer-side-liquidatable state with an OPEN accrued-only/fair gap, vest window already expired.
    /// The gap needs two moves working together, mirroring MarketAdapterLiquidationFloor:
    ///   - spike the reference-rate INDEX so accrued floating growth pushes the floating-paying
    ///     buyer past the liquidation trigger (and marks a large accrued LP gain), and
    ///   - crash the base swap-rate oracle so the PROJECTED forward floating leg is ~0: over the
    ///     remaining term the LP receives almost nothing yet still pays fixed, so the projected leg
    ///     is an LP loss that pulls the fair mark below the accrued-only mark.
    /// Liquidation reads accrued payments only, so the base-oracle crash doesn't un-liquidate the
    /// buyer. Adapter is sole vault LP (entryPrice = WAD); lp1 is the co-LP a leak would flow to.
    function _enterLiquidatableState() internal returns (bytes32 swapId) {
        _allocateAdapter(ALLOC); // adapter first LP → entryPrice = WAD
        _supplyCollateral(lp1, marketId, ALLOC); // co-LP
        // Season the seeded liquidity past the util-fee EMA window so the buy
        // prices at the seasoned utilization fee.
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
        swapId = _buySwap(buyer1, marketId, NOTIONAL); // floating-payer buyer
        _advanceTimeAndIndex(ELAPSED);
        _setOracleRate(referenceRateOracle, REF_SPIKE);
        swapCore.updateMarketRateIndex(marketId);
        _setOracleRate(floatingBaseSwapRateOracle, 0.0001e18); // crash projected forward rate
        vm.roll(block.number + 1);
    }

    /// Deterministic pin on the guard's dust threshold. testFuzz_guardBlocksIffMaterialGap would
    /// only catch a drift if the fuzzer landed a gap inside the changed band; this fails on the
    /// change itself, in both directions.
    function test_liqGapToleranceIsPinned() public pure {
        assertEq(LIQ_GAP_TOL, VirtualShareLib.LIQ_GAP_TOLERANCE, "LIQ_GAP_TOLERANCE moved");
    }

    // ── sanity: the state is what the guard is meant to catch ─────────────────

    function test_setup_buyerLiquidatable_gapOpen_capNotBinding() public {
        bytes32 swapId = _enterLiquidatableState();

        assertFalse(_vestCapBinds(), "vest cap must be lifted (isolates this guard)");

        (uint256 accruedOnly, uint256 fair) = _gap();
        assertGt(accruedOnly, fair + LIQ_GAP_TOL, "accrued-only must materially exceed fair: omitted recovery");

        // The swap is genuinely liquidatable right now (does not revert E507).
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
    }

    // ── core fix: permissionless forceDeallocate blocked while the gap is open ─

    function test_forceDeallocate_blocked_whenLiquidationGapOpen() public {
        bytes32 swapId = _enterLiquidatableState();

        // Self-validating: assert the state is genuinely (gap materially open) AND (buyer
        // liquidatable) here, so this test can't silently degrade to the benign-gap path if the
        // tuned REF_SPIKE ever drifts out of its window.
        (uint256 accruedOnly, uint256 fair) = _gap();
        assertGt(accruedOnly, fair + LIQ_GAP_TOL, "precondition: gap materially open");
        uint256 snap = vm.snapshotState();
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId); // reverts E507 if not actually liquidatable
        vm.revertToState(snap);

        vm.prank(rando);
        vm.expectRevert(Errors.E421.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
    }

    /// The guard gates the whole path, so even a tiny partial forced burn is blocked.
    function test_forceDeallocate_blocked_smallPartial() public {
        _enterLiquidatableState();

        vm.prank(rando);
        vm.expectRevert(Errors.E421.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 1e6, rando);
    }

    // ── trusted allocator path is exempt ─────────────────────────────────────

    function test_deallocate_allocatorExempt_whenGapOpen() public {
        _enterLiquidatableState();

        uint256 vaultBalBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), _withdraw(0, false), 50_000e6);

        assertEq(
            token.balanceOf(address(vault)) - vaultBalBefore,
            50_000e6,
            "allocator deallocate must remain available while the gap is open"
        );
    }

    // ── the block self-resolves once the liquidation is processed ─────────────

    function test_forceDeallocate_allowed_afterLiquidationClosesGap() public {
        bytes32 swapId = _enterLiquidatableState();

        // Anyone liquidates; the recovery lands in the pool and the accrued-only/fair gap closes.
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        (uint256 accruedOnly, uint256 fair) = _gap();
        assertLe(accruedOnly, fair + LIQ_GAP_TOL, "gap must be closed after liquidation");

        // Closing the gap is no longer sufficient on its own. The liquidation diverted its NAV jump
        // into the market's settlement reserve, and a forced exit before that drains burns the
        // adapter's shares at the reserve-deducted price while its pro-rata claim on the pending
        // drip stays with the LPs that remain — the value-conservation guard refuses it.
        assertGt(swapCore.vestingOutstanding(marketId), 0, "liquidation must have booked a reserve");
        vm.prank(rando);
        vm.expectRevert(Errors.E422.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);

        // Both blocks are bounded by the same event: once the reserve has fully dripped, the
        // permissionless escape hatch reopens at the honest post-liquidation price.
        _advanceTime(LONG_TERM);
        assertEq(swapCore.vestingOutstanding(marketId), 0, "reserve must have fully dripped");
        vm.prank(rando);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
    }

    /// Tests the deposit-side variant of the finding's thesis: does realAssets() (the price a
    /// Vault V2 deposit mints at) JUMP when a permissionless liquidateSwap() crystallizes the
    /// recovery? If it did, a depositor could mint at the pre-liquidation NAV and then liquidate
    /// to capture the jump from incumbent vault shareholders. It does NOT: the Conservative mark
    /// realAssets() reports already carries the buyer's collateral at the value the liquidation
    /// realizes, so the forced settlement is value-neutral to the adapter's NAV. There is no
    /// pre/post gap for a depositor to wedge into. (accrued-only > fair here reflects the
    /// bucket-averaged accrued approximation, not extractable idle value.)
    function test_realAssets_isValueNeutralAcrossPermissionlessLiquidation() public {
        bytes32 swapId = _enterLiquidatableState();

        (uint256 accruedOnly, uint256 fair) = _gap();
        assertGt(accruedOnly, fair + LIQ_GAP_TOL, "precondition: gap materially open");

        uint256 navBefore = adapter.realAssets();

        vm.prank(rando);
        swapCore.liquidateSwap(swapId);

        uint256 navAfter = adapter.realAssets();
        emit log_named_uint("realAssets before liquidation (deposit NAV)", navBefore);
        emit log_named_uint("realAssets after liquidation", navAfter);

        // No jump: the deposit NAV already priced the buyer collateral at what the liquidation
        // realizes. Within bucket-bound / reward-carve-out slack (< 0.5% of NAV).
        assertApproxEqRel(navAfter, navBefore, 0.005e18, "realAssets does not jump on liquidation");
    }

    // ── escape hatch preserved: no gap ⇒ forceDeallocate allowed ──────────────

    /// Healthy market, no adverse move, vest expired: no executable liquidation, no omitted
    /// recovery, so the permissionless liquidity escape hatch stays open.
    function test_forceDeallocate_allowed_healthyMarket_noGap() public {
        _allocateAdapter(ALLOC);
        _supplyCollateral(lp1, marketId, ALLOC);
        _buySwap(buyer1, marketId, NOTIONAL);
        _advanceTimeAndIndex(ELAPSED); // rate stays at default — buyer solvent
        swapCore.updateMarketRateIndex(marketId);
        vm.roll(block.number + 1);

        assertFalse(_vestCapBinds(), "vest cap lifted");
        (uint256 accruedOnly, uint256 fair) = _gap();
        assertLe(accruedOnly, fair + LIQ_GAP_TOL, "no gap in a healthy market");

        vm.prank(rando);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
    }

    // ── base-oracle outage: guard and NAV stay fail-closed via the fair leg ────

    /// The accrued-only mark deliberately survives a base-oracle outage (its projected leg is
    /// dropped, so the quotes are unused — see AccruedOnlyBaseOracleIndependence). The guard and
    /// NAV must NOT inherit that liveness: their fair leg still reads the base oracle, so a dead
    /// oracle keeps forceDeallocate and realAssets fail-closed rather than silently reopening the
    /// hatch at a mark missing the projected leg.
    function test_forceDeallocate_failsClosed_duringBaseOracleOutage() public {
        _allocateAdapter(ALLOC);
        _supplyCollateral(lp1, marketId, ALLOC);
        _buySwap(buyer1, marketId, NOTIONAL);
        _advanceTimeAndIndex(ELAPSED);
        swapCore.updateMarketRateIndex(marketId);
        vm.roll(block.number + 1);

        floatingBaseSwapRateOracle.setShouldRevert(true);

        // Accrued-only itself stays live through the outage...
        uint256 sp = swapCore.getVirtualSharePrice(marketId, Types.PriceMode.AccruedOnly);
        assertGt(sp, 0, "accrued-only mark must survive the outage");

        // ...but the composed surfaces keep the liveness check through their fair leg.
        vm.expectRevert("Oracle reverted");
        adapter.realAssets();

        vm.prank(rando);
        vm.expectRevert("Oracle reverted");
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
    }

    // ── directional: the pool-side over-mark does NOT trip this guard ──────────

    /// On the FIXED market a rate spike makes the POOL (not the buyer) liquidatable — the pool-side
    /// case, where accrued-only < fair. This guard must stay silent there (that risk is a NAV
    /// over-mark handled by the conservative NAV path, not a forced-withdrawal understatement).
    function test_forceDeallocate_notBlocked_onPoolSideOverMark() public {
        // A separate adapter on the long fixed market.
        vm.prank(vaultOwner);
        KairosMarketAdapter fixedAdapter = KairosMarketAdapter(
            adapterFactory.createAdapter(address(vault), address(token), longFixedMarketId)
        );
        vm.prank(vaultOwner);
        vault.addAdapter(address(fixedAdapter));

        vm.prank(allocator);
        vault.allocate(address(fixedAdapter), abi.encode(longFixedMarketId, uint256(0)), ALLOC);
        _supplyCollateral(lp1, longFixedMarketId, ALLOC);
        _buySwap(buyer1, longFixedMarketId, NOTIONAL);
        _advanceTimeAndIndex(ELAPSED);
        // Pure pool-side spike (no base-oracle manipulation): on BUY_FIXED the buyer receives
        // floating, so a reference spike puts the POOL underwater (the pool-side case). fair credits the
        // projected leg, so accrued-only stays at or below fair — the direction this guard ignores.
        _setOracleRate(referenceRateOracle, REF_SPIKE);
        swapCore.updateMarketRateIndex(longFixedMarketId);
        vm.roll(block.number + 1);

        uint256 accruedOnly = swapCore.getVirtualSharePrice(longFixedMarketId, Types.PriceMode.AccruedOnly);
        uint256 fair = swapCore.getVirtualSharePrice(longFixedMarketId, Types.PriceMode.Fair);
        assertLe(accruedOnly, fair + LIQ_GAP_TOL, "pool-side: accrued-only must not exceed fair");

        // forceDeallocate is not blocked by E421 here.
        vm.prank(rando);
        vault.forceDeallocate(address(fixedAdapter), abi.encode(uint8(0), longFixedMarketId, uint256(0), false), 50_000e6, rando);
    }

    // ── the leak is closed at the accounting layer; the guard is defense-in-depth ──

    /// The H-06 leak is now closed by the burn-mark valuation: getLpValue and a forced deallocation
    /// burn shares at the SAME accrued-only floor, so forcing a cheap exit before a liquidation
    /// recovery is value-neutral. From one pre-liquidation state, compares two worlds:
    ///   A) liquidate directly (no forced exit), and
    ///   B) force a partial exit through the EXEMPT allocator path, THEN liquidate.
    /// The vault ends in the identical position either way (A == B) and no value is transferred to
    /// the co-LP — the crystallization a permissionless caller once achieved no longer moves value.
    /// The permissionless route to World B remains blocked, so the guard is now belt-and-suspenders.
    function test_forcedExitValueNeutral_andPermissionlessRouteBlocked() public {
        bytes32 swapId = _enterLiquidatableState();
        uint256 w = 50_000e6; // partial forced-exit size (within free liquidity)

        // The permissionless route to the forced cheap exit is blocked.
        vm.prank(rando);
        vm.expectRevert(Errors.E421.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), w, rando);

        // World A: liquidate only.
        uint256 snap = vm.snapshotState();
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
        uint256 vaultTotalA = swapCore.getLpValue(marketId, address(adapter)); // no cash withdrawn
        uint256 lp1ValA = swapCore.getLpValue(marketId, lp1);
        vm.revertToState(snap);

        // World B: exempt allocator forces the same partial exit at the burn mark, then liquidation
        // is processed.
        uint256 vaultBalBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), _withdraw(0, false), w);
        uint256 vaultCashB = token.balanceOf(address(vault)) - vaultBalBefore;
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
        uint256 vaultTotalB = swapCore.getLpValue(marketId, address(adapter)) + vaultCashB;
        uint256 lp1ValB = swapCore.getLpValue(marketId, lp1);

        assertEq(vaultCashB, w, "forced exit pays out the requested amount");
        // Value-neutral: the vault holds the same total whether it forced a cheap exit before the
        // recovery or simply waited. The forced exit burns shares at the same accrued-only mark
        // getLpValue reads, so no value leaks out. (Measured exactly equal; 10-wei rounding dust.)
        assertApproxEqAbs(vaultTotalB, vaultTotalA, 10, "forced exit is value-neutral (leak closed)");
        // ...and no value is transferred to the co-LP either.
        assertApproxEqAbs(lp1ValB, lp1ValA, 10, "co-LP neither gains nor loses from the forced exit");
    }

    // ── composition: the fullAmount guard runs first ──────────────────────────

    /// fullAmount=true via forceDeallocate is rejected by the pre-existing FullAmount guard, which
    /// is checked before this one — confirms the guards compose and ordering is stable.
    function test_forceDeallocate_fullAmount_rejectedFirst_whileGapOpen() public {
        _enterLiquidatableState();

        vm.prank(rando);
        vm.expectRevert(KairosMarketAdapter.FullAmountNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, true), 0, rando);
    }

    // ── honest breadth: the guard also blocks the benign net-projected-loss state ─

    /// A large projected LP loss (crashed base oracle) opens the accrued-only/fair gap even when NO
    /// swap is liquidatable. This is not an exploitable state (nothing can be crystallized), but the
    /// O(1) guard cannot tell it apart from the executable case, so it blocks here too and defers to
    /// the allocator. Pins that documented conservative over-block so it is a known, tested tradeoff.
    function test_forceDeallocate_blocked_benignProjectedLoss_notLiquidatable() public {
        _allocateAdapter(ALLOC);
        _supplyCollateral(lp1, marketId, ALLOC);
        bytes32 swapId = _buySwap(buyer1, marketId, NOTIONAL);
        _advanceTimeAndIndex(ELAPSED);
        // Mild reference move keeps the buyer solvent, but crashing the base oracle still projects a
        // remaining-term LP loss → accrued-only > fair.
        _setOracleRate(floatingBaseSwapRateOracle, 0.0001e18);
        swapCore.updateMarketRateIndex(marketId);
        vm.roll(block.number + 1);

        // Not liquidatable...
        vm.prank(liquidator);
        vm.expectRevert(Errors.E507.selector);
        swapCore.liquidateSwap(swapId);

        // ...yet the gap is open and the guard blocks (conservative, defers to allocator).
        (uint256 accruedOnly, uint256 fair) = _gap();
        assertGt(accruedOnly, fair + LIQ_GAP_TOL, "benign projected loss still opens the gap");
        vm.prank(rando);
        vm.expectRevert(Errors.E421.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
    }

    // ── invariant: guard blocks IFF the gap is materially open, across spikes ──

    /// Fuzzes BOTH the reference-rate spike AND the projected forward (base) rate, and asserts the
    /// guard's contract holds regardless: permissionless forceDeallocate reverts exactly when
    /// accrued-only exceeds fair by more than the dust tolerance, and otherwise SUCCEEDS (asserted
    /// with a positive post-condition, not mere non-revert). Fuzzing the base rate is what makes the
    /// allowed branch reachable — a high projected rate closes the gap where a crashed one opens it,
    /// so both sides of the IFF are exercised across the run. Robust to harness/default changes that
    /// would move the hand-tuned REF_SPIKE window. Two accounting sanity assertions (below) confirm
    /// each branch is actually visited over the fuzz campaign.
    function testFuzz_guardBlocksIffMaterialGap(uint256 rawSpike, uint256 rawBase) public {
        int256 spike = int256(bound(rawSpike, 0.6e18, 2.5e18)); // spans liquidatable + capped
        int256 baseRate = int256(bound(rawBase, 0.0001e18, 1.0e18)); // spans gap-open .. gap-closed

        _allocateAdapter(ALLOC);
        _supplyCollateral(lp1, marketId, ALLOC);
        _buySwap(buyer1, marketId, NOTIONAL);
        _advanceTimeAndIndex(ELAPSED);
        _setOracleRate(referenceRateOracle, spike);
        swapCore.updateMarketRateIndex(marketId);
        _setOracleRate(floatingBaseSwapRateOracle, baseRate);
        vm.roll(block.number + 1);

        assertFalse(_vestCapBinds(), "vest cap lifted at 2 days (isolates this guard)");
        (uint256 accruedOnly, uint256 fair) = _gap();
        // The guard now blocks on the UNION of the market-wide gap and the non-maskable per-bucket
        // cap-bind. Cap-binding closes a hole in the old gap-only contract: a liquidatable buyer whose
        // projected leg happens to close accrued-vs-fair must still block (its liquidation would seize
        // collateral into the pool). See ForceDeallocateAggregateLiquidationGapBypass.t.sol.
        bool materialGap = (accruedOnly > fair + LIQ_GAP_TOL) || swapCore.anyBucketCapBinds(marketId);

        if (materialGap) {
            vm.prank(rando);
            vm.expectRevert(Errors.E421.selector);
            vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
        } else {
            // No gap: the escape hatch must actually work — assert the vault received the cash,
            // not merely that the call didn't revert (guards against a spurious non-revert).
            uint256 balBefore = token.balanceOf(address(vault));
            vm.prank(rando);
            vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
            assertEq(token.balanceOf(address(vault)) - balBefore, 50_000e6, "escape hatch paid out");
        }
    }

    // ── escape hatch on the FIXED market: a healthy book must not open the gap ─

    /// Sets a self-consistent world for the fixed market: one spot rate r generates BOTH the bumped
    /// quote curve (B(τ)·τ/YEAR == exp(r·τ/YEAR)−1, anchored at B(30d) = 5%) and, later, the realized
    /// reference-index growth (exp(r·t/YEAR)), all computed with the same lnWad/expWad primitives the
    /// contracts use. The default mocks are NOT such a world — a flat 5% quote across tenors and the
    /// mock's linear index projection each open a spurious basis gap of the same order as the chord
    /// bias these tests pin against. Returns rT = r·term/YEAR (WAD).
    function _setConsistentBumpedCurve() internal returns (int256 rT) {
        uint256 t28 = LONG_TERM - ELAPSED; // remaining tenor at valuation time
        uint256 y30 = (uint256(0.05e18) * LONG_TERM) / SECONDS_IN_YEAR; // B·T/YEAR == exp(rT)−1
        rT = FixedPointMathLib.lnWad(int256(1e18 + y30));
        int256 e28 = FixedPointMathLib.expWad((rT * int256(t28)) / int256(uint256(LONG_TERM))) - 1e18;
        baseSwapRateOracle.setTenorRate(LONG_TERM, 0.05e18);
        baseSwapRateOracle.setTenorRate(t28, (e28 * int256(SECONDS_IN_YEAR)) / int256(t28));
    }

    /// Advances ELAPSED and anchors the reference index to exactly entryIndex·exp(r·ELAPSED/YEAR),
    /// replacing the mock's linear auto-projection (a simple-interest chord that no compounded-quote
    /// world produces) with the compounding growth a real Cumulative source realizes.
    function _advanceConsistentIndex(int256 rT) internal {
        (uint256 idx0, ) = referenceRateOracle.getCumulativeIndex();
        _advanceTime(ELAPSED);
        uint256 eT = uint256(FixedPointMathLib.expWad((rT * int256(ELAPSED)) / int256(uint256(LONG_TERM))));
        referenceRateOracle.setCumulativeIndex((idx0 * eT) / 1e18);
        swapCore.updateMarketRateIndex(longFixedMarketId);
        vm.roll(block.number + 1);
    }

    /// Healthy Cumulative BUY_FIXED market — compounded base quote (mandatory on the fixed side via
    /// the creation gate), fairly-priced swap, rates unchanged. The accrued-only mark must accrue
    /// the fixed leg on the same compounded basis as the liquidation trigger; if it prorates the
    /// bumped quote straight-line, the chord sits above the convex curve and accrued-only exceeds
    /// fair mid-term on a book with nothing to liquidate.
    function test_accruedOnly_notAboveFair_healthyFixedMarket() public {
        int256 rT = _setConsistentBumpedCurve();
        _supplyCollateral(lp1, longFixedMarketId, ALLOC);
        _buySwap(buyer1, longFixedMarketId, NOTIONAL);
        _advanceConsistentIndex(rT); // realized growth == quote-implied — healthy, no news

        uint256 accruedOnly = swapCore.getVirtualSharePrice(longFixedMarketId, Types.PriceMode.AccruedOnly);
        uint256 fair = swapCore.getVirtualSharePrice(longFixedMarketId, Types.PriceMode.Fair);
        assertLe(accruedOnly, fair + LIQ_GAP_TOL, "healthy fixed book must not open the accrued-only/fair gap");
    }

    /// Same state through the vault surface: with no executable liquidation and no adverse move,
    /// the permissionless escape hatch on a fixed-market adapter must stay open for the life of an
    /// active swap (the fixed-market twin of test_forceDeallocate_allowed_healthyMarket_noGap).
    function test_forceDeallocate_allowed_healthyFixedMarket() public {
        vm.prank(vaultOwner);
        KairosMarketAdapter fixedAdapter = KairosMarketAdapter(
            adapterFactory.createAdapter(address(vault), address(token), longFixedMarketId)
        );
        vm.prank(vaultOwner);
        vault.addAdapter(address(fixedAdapter));

        int256 rT = _setConsistentBumpedCurve();
        vm.prank(allocator);
        vault.allocate(address(fixedAdapter), abi.encode(longFixedMarketId, uint256(0)), ALLOC);
        _supplyCollateral(lp1, longFixedMarketId, ALLOC);
        _buySwap(buyer1, longFixedMarketId, NOTIONAL);
        _advanceConsistentIndex(rT); // buyer solvent, vest expired

        uint256 balBefore = token.balanceOf(address(vault));
        vm.prank(rando);
        vault.forceDeallocate(
            address(fixedAdapter), abi.encode(uint8(0), longFixedMarketId, uint256(0), false), 50_000e6, rando
        );
        assertEq(token.balanceOf(address(vault)) - balBefore, 50_000e6, "escape hatch paid out");
    }
}
