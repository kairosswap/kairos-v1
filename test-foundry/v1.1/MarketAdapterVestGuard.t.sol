// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/lib/Errors.sol";
import "../../contracts/interfaces/Types.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title MarketAdapterVestGuardTest
/// @notice Tests the guard that blocks permissionless forceDeallocate() from crystallizing
///         the KairosMarketAdapter's LP position while its profit-vest cap is binding.
///
///         The vulnerability: forceDeallocate() is permissionless and lets the caller pick
///         both the action data (fullAmount flag) and the `assets` amount. The pre-existing
///         guard only blocked fullAmount=true (the zero-penalty exit). A caller could instead
///         pass fullAmount=false with assets sized to the cap-capped full value (or anything
///         below it), forcing SwapCore.withdrawCollateral to burn the adapter's shares at the
///         vest-capped price. The un-vested surplus (live - capped) is left in the pool and
///         leaks to the market's OTHER LPs, at the expense of every vault depositor.
///
///         Fix: block ANY forceDeallocate withdrawal (full or partial) while the cap binds.
///         Allocator-driven deallocate() is exempt (trusted role). The block self-resolves at
///         vest expiry. Exits while the cap is NOT binding (underwater / at-par) stay allowed.
contract MarketAdapterVestGuardTest is BaseTest {
    // Stable anchor time so vest-window math is predictable (per project memory: don't rely
    // on an inlined `block.timestamp` origin).
    uint256 internal constant SETUP_TIME = 1_900_000_000;
    uint256 internal constant VEST = 12 hours; // admin.lpProfitVestSeconds default
    uint256 internal constant ALLOC = 1_000_000e6;
    uint256 internal constant NOTIONAL = 100_000e6;

    MockVaultV2Factory internal vaultFactory;
    MockVaultV2 internal vault;
    KairosMarketAdapterFactory internal adapterFactory;
    KairosMarketAdapter internal adapter;

    address internal vaultOwner;
    address internal allocator;
    address internal rando;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();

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
            adapterFactory.createAdapter(address(vault), address(token), fixedMarketId)
        );
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));

        token.mint(address(vault), 10_000_000e6);
    }

    // ── helpers ─────────────────────────────────────────────────────────────

    function _allocateAdapter(uint256 amount) internal {
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);
    }

    /// @dev abi.encode for ACTION_WITHDRAW (actionType 0). full=false ⇒ partial.
    function _withdraw(uint256 minOut, bool full) internal view returns (bytes memory) {
        return abi.encode(uint8(0), fixedMarketId, minOut, full);
    }

    /// @dev Mirrors Views.getLpVestState's `capActive` predicate (the burn cap withdrawCollateral applies).
    ///      (Views isn't imported here — it redeclares ISwapCore and would collide.)
    function _capActive(address lp) internal view returns (bool) {
        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, lp);
        if (pos.shares == 0) return false;
        return block.timestamp < pos.vestEndTimestamp
            && swapCore.getPoolSharePrice(fixedMarketId) > pos.entryPrice;
    }

    /// @dev Builds the cap-binding state:
    ///      - adapter is first LP (entryPrice = WAD), so its cap can bind as price rises
    ///      - lp1 is a co-LP, so the adapter is NOT the last LP (avoids E417 / retain-1-share)
    ///        AND is the party the surplus would leak to
    ///      - an active swap keeps lockedCollateral > 0 (the realistic case)
    ///      - lowering the BUY_FIXED reference rate lifts the MtM share price above entryPrice
    ///      - only 1h elapses, so the 12h vest window is still active
    function _enterCapBindingState() internal {
        _allocateAdapter(ALLOC); // adapter entryPrice = WAD (first deposit into empty pool)
        _supplyCollateral(lp1, fixedMarketId, ALLOC); // co-LP
        _buySwap(buyer1, fixedMarketId, NOTIONAL); // active swap → lockedCollateral > 0
        _setOracleRate(referenceRateOracle, 0.001e18); // BUY_FIXED: share price UP
        _advanceTime(1 hours);
        vm.roll(block.number + 1); // clear 1-block deposit lock for the adapter
    }

    /// @dev Mirrors the E420 gate in VirtualShareLib.withdraw: blocks the permissionless exit only when the
    ///      surplus clears the 0.01-ppm dust band. Distinct from `_capActive` (strict), which mirrors
    ///      the burn cap `withdrawCollateral` still applies within the band.
    function _capGateBlocks(address lp) internal view returns (bool) {
        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, lp);
        if (pos.shares == 0) return false;
        if (block.timestamp >= pos.vestEndTimestamp) return false;
        uint256 threshold = pos.entryPrice + Math.max(pos.entryPrice / 1e8, 1);
        return swapCore.getPoolSharePrice(fixedMarketId) > threshold;
    }

    /// @dev Onboards the adapter into a pool at a NON-round price so its floor-mint nudges the
    ///      post-mint price a dust amount above entryPrice (in-band). Leaves the adapter vesting,
    ///      one block past deposit, with co-LP lp1 present to receive any forfeited surplus.
    function _onboardAtNonRoundPrice() internal {
        _supplyCollateral(lp1, fixedMarketId, ALLOC);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _advanceTime(uint256(DEFAULT_SWAP_TERM) + 1);
        _advanceTimeAndIndex(0);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);
        _allocateAdapter(ALLOC);
        vm.roll(block.number + 1);
    }

    /// @dev Runs a permissionless partial forceDeallocate and returns the (sharePrice, capApplied)
    ///      SwapCore reports in CollateralTokenWithdrawn — ground truth on whether the burn was
    ///      capped at entryPrice.
    function _forceDeallocateCapturingCap(bytes memory data, uint256 assets, address caller)
        internal
        returns (uint256 sharePrice, bool capApplied)
    {
        vm.recordLogs();
        vm.prank(caller);
        vault.forceDeallocate(address(adapter), data, assets, caller);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig =
            keccak256("CollateralTokenWithdrawn(bytes32,address,address,address,uint256,uint256,uint256,bool)");
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == sig) {
                (, , , , sharePrice, capApplied) =
                    abi.decode(logs[i].data, (address, address, uint256, uint256, uint256, bool));
                return (sharePrice, capApplied);
            }
        }
        revert("CollateralTokenWithdrawn not emitted");
    }

    // ── sanity: the setup actually binds the cap ─────────────────────────────

    function test_setup_capIsBindingForAdapter() public {
        _enterCapBindingState();

        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, address(adapter));
        assertGt(sharePrice, pos.entryPrice, "live share price must exceed entryPrice");

        bool capActive = _capActive(address(adapter));
        assertTrue(capActive, "adapter cap must be binding in this setup");

        // The capped realizable value is strictly below the uncapped MtM — that gap is the
        // surplus a forced exit would leak.
        uint256 capped = swapCore.getLpValue(fixedMarketId, address(adapter));
        uint256 uncapped = Math.mulDiv(pos.shares, sharePrice, WAD);
        assertLt(capped, uncapped, "there must be un-vested surplus at risk");
    }

    // ── core fix: permissionless forceDeallocate blocked while cap binds ──────

    /// Exact-amount partial sized to the capped full value → SwapCore would treat it as a full
    /// burn. This is the precise bypass of the old fullAmount-only guard. Now blocked.
    function test_forceDeallocate_blocked_partialAtCappedFullValue() public {
        _enterCapBindingState();
        uint256 cappedFull = swapCore.getLpValue(fixedMarketId, address(adapter));

        vm.prank(rando);
        vm.expectRevert(Errors.E420.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), cappedFull, rando);
    }

    /// The dust-residual variant that defeats a "reject full-balance redemption" fix: leave a
    /// sliver of shares behind. The cap-binding guard blocks it too, because it gates the whole
    /// path rather than inspecting the post-withdrawal share balance.
    function test_forceDeallocate_blocked_partialLeavingDust() public {
        _enterCapBindingState();
        uint256 cappedFull = swapCore.getLpValue(fixedMarketId, address(adapter));

        vm.prank(rando);
        vm.expectRevert(Errors.E420.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), cappedFull - 1e6, rando);
    }

    /// Even a small partial forced withdrawal crystallizes the cap on that slice → blocked.
    function test_forceDeallocate_blocked_smallPartial() public {
        _enterCapBindingState();

        vm.prank(rando);
        vm.expectRevert(Errors.E420.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
    }

    /// fullAmount=true via forceDeallocate is still rejected (by the pre-existing guard, which
    /// runs first) while the cap binds — confirms the two guards compose.
    function test_forceDeallocate_blocked_fullAmountStillRejected() public {
        _enterCapBindingState();

        vm.prank(rando);
        vm.expectRevert(KairosMarketAdapter.FullAmountNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, true), 0, rando);
    }

    // ── trusted allocator path is exempt ─────────────────────────────────────

    /// The allocator may still deallocate during the vest window — it is a trusted vault role
    /// choosing to exit (and forfeit the vault's OWN upside). The guard must not block it.
    function test_deallocate_allocatorExemptWhileCapBinding() public {
        _enterCapBindingState();

        uint256 vaultBalBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), _withdraw(0, false), 50_000e6);

        assertEq(
            token.balanceOf(address(vault)) - vaultBalBefore,
            50_000e6,
            "allocator deallocate must still pull funds during vest"
        );
    }

    // ── the leak is real: demonstrated through the exempt allocator path ──────

    /// Proves the guard is not vacuous: a full exit at the capped price genuinely leaks the
    /// un-vested surplus to the market's other LPs. We drive it through the allocator (exempt)
    /// path so the guard doesn't intercept — the SAME crystallization a permissionless caller
    /// would have achieved before the fix.
    function test_leak_isReal_viaExemptAllocatorFullExit() public {
        _enterCapBindingState();

        uint256 sharePriceBefore = swapCore.getPoolSharePrice(fixedMarketId);
        Types.LpPosition memory lp1Before = swapCore.getLpPosition(fixedMarketId, lp1);
        uint256 lp1FairBefore = Math.mulDiv(lp1Before.shares, sharePriceBefore, WAD);

        // Allocator performs a full exit; SwapCore burns all adapter shares at the capped price.
        vm.prank(allocator);
        vault.deallocate(address(adapter), _withdraw(0, true), 0);

        assertEq(swapCore.getLpShares(fixedMarketId, address(adapter)), 0, "adapter fully exited");

        // Remaining share price jumped: the surplus the adapter forfeited stayed in the pool.
        uint256 sharePriceAfter = swapCore.getPoolSharePrice(fixedMarketId);
        assertGt(sharePriceAfter, sharePriceBefore, "surplus leaked into remaining shares");

        // The co-LP's fair value rose by capturing it — value transferred away from the vault.
        uint256 lp1FairAfter = Math.mulDiv(lp1Before.shares, sharePriceAfter, WAD);
        assertGt(lp1FairAfter, lp1FairBefore, "co-LP captured the forfeited surplus");
    }

    // ── escape hatch preserved when the cap is NOT binding ────────────────────

    /// Underwater (live share price below entryPrice): no surplus to protect, so the
    /// permissionless exit is allowed.
    function test_forceDeallocate_allowed_whenUnderwater() public {
        _allocateAdapter(ALLOC);
        _supplyCollateral(lp1, fixedMarketId, ALLOC);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        // BUY_FIXED: RAISING the reference rate pushes the share price DOWN (LP pays more).
        _setOracleRate(referenceRateOracle, 0.20e18);
        _advanceTime(1 hours);
        vm.roll(block.number + 1);

        bool capActive = _capActive(address(adapter));
        assertFalse(capActive, "cap must not bind when underwater");

        vm.prank(rando);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
    }

    /// At-par idle pool (no swaps, no price move): cap not binding, exit allowed. Exercises the
    /// `getPoolSharePrice == entryPrice` (not strictly greater) boundary of the E420 gate.
    function test_forceDeallocate_allowed_atParIdle() public {
        _allocateAdapter(ALLOC);
        _supplyCollateral(lp1, fixedMarketId, ALLOC);
        vm.roll(block.number + 1);

        bool capActive = _capActive(address(adapter));
        assertFalse(capActive, "cap must not bind at par");

        vm.prank(rando);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
    }

    /// After the vest window expires the cap no longer binds, so the (previously surplus-laden)
    /// position can be force-deallocated — the block is bounded in time, not permanent.
    function test_forceDeallocate_allowed_afterVestExpiry() public {
        _enterCapBindingState();

        // Advance past the adapter's vest window. The active swap (term 24h) is still open, so
        // the pool is not in an expired-unsettled state.
        _advanceTime(VEST); // total elapsed now > 12h since the adapter's deposit
        vm.roll(block.number + 1);

        bool capActive = _capActive(address(adapter));
        assertFalse(capActive, "cap must lift after vest expiry");

        vm.prank(rando);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
    }

    // ── dust tolerance: at-par onboarding keeps the escape hatch OPEN (the fix) ──

    /// @notice The fix. Onboarding at a NON-round price floor-mints shares and nudges the pool
    ///         price a dust amount above entryPrice. That surplus is within the 0.01-ppm tolerance
    ///         band, so the permissionless escape hatch STAYS OPEN. (Before the tolerance this dust
    ///         flipped the guard shut until vest expiry.) The strict `_capActive` predicate is still
    ///         true — the divergence is intentional: the burn IS capped, but the whole exit is not
    ///         forbidden over dust.
    function test_dustBand_escapeHatchStaysOpen_atNonRoundOnboardPrice() public {
        uint256 priceBefore;
        {
            _supplyCollateral(lp1, fixedMarketId, ALLOC);
            bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
            _advanceTime(uint256(DEFAULT_SWAP_TERM) + 1);
            _advanceTimeAndIndex(0);
            bytes32[] memory ids = new bytes32[](1);
            ids[0] = swapId;
            swapCore.makePayment(ids);
            priceBefore = swapCore.getPoolSharePrice(fixedMarketId);
            assertGt(priceBefore, WAD, "precondition: non-round price > WAD");
            _allocateAdapter(ALLOC);
            vm.roll(block.number + 1);
        }

        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, address(adapter));
        uint256 priceAfter = swapCore.getPoolSharePrice(fixedMarketId);
        assertEq(pos.entryPrice, priceBefore, "entryPrice anchors to the pre-mint price");
        assertGt(priceAfter, pos.entryPrice, "floor-mint nudges price strictly above entryPrice");
        assertLt(priceAfter - pos.entryPrice, pos.entryPrice / 1e8, "nudge is within the 0.01-ppm dust band");

        // Intentional divergence: strict cap predicate true, tolerance gate NOT blocking.
        assertTrue(_capActive(address(adapter)), "strict cap predicate true (burn would be capped)");
        assertFalse(_capGateBlocks(address(adapter)), "tolerance gate does NOT block in-band");

        // The permissionless hatch is OPEN — this reverted before the tolerance. Succeeding also
        // proves the E422 backstop passes (leak <= 1 ppm of assets).
        vm.prank(rando);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
    }

    /// @notice Safety linchpin: allowing the in-band exit does NOT surrender the surplus. SwapCore
    ///         still caps the burn at entryPrice (capApplied == true), so the exit crystallizes at
    ///         most the dust band — the tolerance only lifts the *block*, never the cap.
    function test_dustBand_burnStillCappedAtEntry() public {
        _onboardAtNonRoundPrice();
        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, address(adapter));
        assertGt(swapCore.getPoolSharePrice(fixedMarketId), pos.entryPrice, "precondition: cap would bind");

        (uint256 burnPrice, bool capApplied) = _forceDeallocateCapturingCap(_withdraw(0, false), 50_000e6, rando);

        assertTrue(capApplied, "in-band forced exit is still capped by SwapCore");
        assertEq(burnPrice, pos.entryPrice, "burn priced at the capped entryPrice, not the live price");
    }

    /// @notice Forfeiture is bounded: the co-LP surplus a within-band exit can crystallize is at
    ///         most the band. Asserting the live price sits inside `entryPrice + 0.01ppm` bounds it
    ///         analytically (forfeiture <= surplus <= band), and the exit passing the leak guard
    ///         confirms the independent 1 ppm backstop is not tripped.
    function test_dustBand_forfeitureBoundedByBand() public {
        _onboardAtNonRoundPrice();
        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, address(adapter));
        uint256 price = swapCore.getPoolSharePrice(fixedMarketId);

        assertGt(price, pos.entryPrice, "surplus exists (strict cap active)");
        assertLe(price - pos.entryPrice, pos.entryPrice / 1e8, "surplus within the 0.01-ppm band");

        vm.prank(rando);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando); // no E422
    }

    // ── a REAL vested surplus (beyond the band) is still blocked ──────────────

    /// @notice The guard is not defeated: an oracle-driven surplus orders of magnitude past the
    ///         band still binds the block. This is the NAV-sandwich the vest cap defends against.
    function test_realSurplus_permissionlessBlocked_beyondBand() public {
        _enterCapBindingState();
        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, address(adapter));
        uint256 price = swapCore.getPoolSharePrice(fixedMarketId);
        assertGt(price - pos.entryPrice, pos.entryPrice / 1e8, "surplus is well beyond the 0.01-ppm band");
        assertTrue(_capGateBlocks(address(adapter)), "tolerance gate blocks a real vested surplus");

        vm.prank(rando);
        vm.expectRevert(Errors.E420.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
    }

    // ── the block, where it still applies, remains bounded and allocator-exempt ──

    /// @notice Even where the block applies (real surplus), the trusted allocator always exits and
    ///         the block self-resolves at vest expiry — unchanged by the tolerance.
    function test_realSurplus_allocatorExitsAndSelfResolves() public {
        _enterCapBindingState();

        uint256 vaultBalBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), _withdraw(0, false), 50_000e6);
        assertEq(token.balanceOf(address(vault)) - vaultBalBefore, 50_000e6, "allocator exit works while blocked");

        _advanceTime(VEST);
        vm.roll(block.number + 1);
        assertFalse(_capGateBlocks(address(adapter)), "gate lifts at vest expiry");
        vm.prank(rando);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
    }
}
