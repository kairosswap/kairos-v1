// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapter.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapterFactory.sol";
import "../../contracts/lib/Errors.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title BuyerAdapterForceDeallocateSettledPayout
/// @notice Regression coverage for finding M-21: "Direct settlement blocks adapter recovery".
///
///         SwapCore.makePayment() is permissionless by design, so anyone can settle an expired
///         adapter-owned swap. The payout is then transferred to the adapter and the Core position
///         is marked settled. Previously, the adapter's already-settled ACTION_MAKE_PAYMENT handler
///         reverted RemoveSettledNotAllowedViaForceDeallocate for every forceDeallocate caller
///         BEFORE forwarding anything — so any account could permanently remove the depositor's own
///         permissionless recovery route the moment a swap became settleable, stranding the payout
///         in the adapter until an allocator or sentinel showed up.
///
///         The guard was scoped to the whole branch when only the tracking prune needed protecting.
///         It is now scoped to the mutation: a force caller may forward the recorded payout (into
///         the vault, exactly once) but may not prune tracking.
///
///         MockVaultV2 runs with `trackAllocations` ENABLED so the real VaultV2.deallocateInternal
///         accounting — including `require(_caps.allocation > 0)` — is modelled.
contract BuyerAdapterForceDeallocateSettledPayoutTest is BaseTest {
    MockVaultV2Factory public vaultFactory;
    MockVaultV2 public vault;
    KairosBuyerAdapterFactory public adapterFactory;
    KairosBuyerAdapter public adapter; // scoped to fixedMarketId

    address public vaultOwner;
    address public allocator;
    address public stranger; // unrelated account — never an allocator, never a depositor

    uint256 internal constant NOTIONAL = 100_000e6;

    function setUp() public override {
        super.setUp();

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");
        stranger = makeAddr("stranger");

        vaultFactory = new MockVaultV2Factory();
        vault = MockVaultV2(vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("m21")));

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vault.setTrackAllocations(true);
        vm.stopPrank();

        adapterFactory = new KairosBuyerAdapterFactory(address(swapCore));

        vm.prank(vaultOwner);
        adapter = KairosBuyerAdapter(
            adapterFactory.createAdapter(address(vault), address(token), 50, fixedMarketId)
        );
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));

        token.mint(address(vault), 10_000_000e6);
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);
    }

    // ============ Helpers ============

    /// @dev Allocator buys one tracked adapter-owned swap.
    /// @dev tokensConsumed of the latest _buyTracked: that swap's cost basis.
    uint256 internal lastBuyCost;

    function _buyTracked() internal returns (bytes32 swapId) {
        uint256 before = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, NOTIONAL, NOTIONAL / 5);
        lastBuyCost = before - token.balanceOf(address(vault));
        bytes32[] memory ids = adapter.getSwapIds();
        swapId = ids[ids.length - 1];
    }

    /// @dev The M-21 precondition: an account with no relationship to the vault settles an expired
    ///      adapter-owned swap straight through SwapCore's permissionless entry point.
    function _strangerSettlesDirectly(bytes32 swapId) internal {
        bytes32[] memory batch = new bytes32[](1);
        batch[0] = swapId;
        vm.prank(stranger);
        swapCore.makePayment(batch);
    }

    /// @dev Total value the vault can see: its own idle balance plus the adapter's live NAV.
    function _economicTotal() internal view returns (uint256) {
        return token.balanceOf(address(vault)) + adapter.realAssets();
    }

    function _forceMakePayment(bytes32 swapId) internal {
        vm.prank(stranger);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), swapId), 0, stranger);
    }

    // ============ 1. The M-21 scenario ============

    /// @notice A stranger settles an adapter-owned swap in SwapCore, stranding the payout in the
    ///         adapter. A depositor's permissionless forceDeallocate must be able to recover it.
    function test_m21_forceDeallocateRecoversPayoutStrandedByDirectSettlement() public {
        bytes32 swapId = _buyTracked();
        bytes32 adapterId = adapter.adapterId();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        _strangerSettlesDirectly(swapId);

        uint256 payout = swapCore.settlementPayouts(swapId);
        assertGt(payout, 0, "direct settlement paid the adapter");
        assertEq(token.balanceOf(address(adapter)), payout, "payout is stranded in the adapter");
        assertEq(adapter.getSwapIds().length, 1, "swap still tracked after out-of-band settlement");

        uint256 vaultBefore = token.balanceOf(address(vault));

        // This reverted RemoveSettledNotAllowedViaForceDeallocate before the M-21 fix.
        _forceMakePayment(swapId);

        assertEq(token.balanceOf(address(vault)) - vaultBefore, payout, "payout recovered to the vault");
        assertEq(token.balanceOf(address(adapter)), 0, "nothing stranded in the adapter");

        // Tracking is untouched: the force path forwards, it never prunes.
        assertEq(adapter.getSwapIds().length, 1, "force caller must not prune tracking");
        assertEq(adapter.totalTrackedSwaps(), 1, "tracked counter untouched");

        // The swap's cost stays allocated until the allocator prunes it, so the allocation is
        // nonzero and the vault's ZeroAllocation guard can never brick that later cleanup.
        assertEq(vault.allocation(adapterId), lastBuyCost, "cost allocated while tracked");
        assertEq(adapter.lastReportedAllocation(), lastBuyCost, "mirror in lockstep with the vault");
    }

    // ============ 2. Exactly-once forwarding ============

    /// @notice settlementPayouts is a permanent SwapCore record and the forward draws on the
    ///         adapter's general balance, so a repeat force call must move nothing — even with
    ///         unrelated tokens sitting in the adapter.
    function test_forceDeallocate_forwardsSettledPayoutExactlyOnce() public {
        bytes32 swapId = _buyTracked();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _strangerSettlesDirectly(swapId);

        uint256 payout = swapCore.settlementPayouts(swapId);
        uint256 vaultBefore = token.balanceOf(address(vault));

        _forceMakePayment(swapId);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, payout, "first call forwards the payout");

        // Donate an unrelated amount, then replay: the marker must block a second forward.
        token.mint(address(adapter), payout);
        _forceMakePayment(swapId);

        assertEq(token.balanceOf(address(vault)) - vaultBefore, payout, "replay forwarded nothing extra");
        assertEq(token.balanceOf(address(adapter)), payout, "unrelated balance untouched");
    }

    /// @notice The allocator path shares the same marker — a force forward must not enable a
    ///         second forward through the permissioned path either.
    function test_forceForwardThenAllocatorDeallocate_doesNotDoubleForward() public {
        bytes32 swapId = _buyTracked();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _strangerSettlesDirectly(swapId);

        uint256 payout = swapCore.settlementPayouts(swapId);
        _forceMakePayment(swapId);

        token.mint(address(adapter), payout);
        uint256 vaultBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), swapId), 0);

        assertEq(token.balanceOf(address(vault)), vaultBefore, "allocator re-run forwarded nothing");
        assertEq(token.balanceOf(address(adapter)), payout, "donation stays put");
        assertEq(adapter.getSwapIds().length, 0, "allocator still prunes");
    }

    // ============ 3. Pruning stays permissioned ============

    /// @notice Everything the force path was blocked from doing before is still blocked. Only the
    ///         payout forward opened up.
    function test_forceDeallocate_stillCannotPruneOrSweepOrExit() public {
        bytes32 swapId = _buyTracked();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _strangerSettlesDirectly(swapId);
        _forceMakePayment(swapId);

        vm.prank(stranger);
        vm.expectRevert(KairosBuyerAdapter.RemoveSettledNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(5), swapId), 0, stranger);

        vm.prank(stranger);
        vm.expectRevert(KairosBuyerAdapter.RemoveSettledNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(6)), 0, stranger);

        vm.prank(stranger);
        vm.expectRevert(KairosBuyerAdapter.SweepNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(4)), 0, stranger);

        vm.prank(stranger);
        vm.expectRevert(KairosBuyerAdapter.EarlyExitNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(2), swapId, uint256(0)), 0, stranger);

        assertEq(adapter.getSwapIds().length, 1, "tracking survived every blocked force call");
    }

    /// @notice The allocator finishes cleanup normally after a permissionless forward, and the
    ///         allocation is released cleanly once nothing is tracked.
    function test_allocatorPrunesAfterForceForward() public {
        bytes32 swapId = _buyTracked();
        bytes32 adapterId = adapter.adapterId();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _strangerSettlesDirectly(swapId);
        _forceMakePayment(swapId);

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), swapId), 0);

        assertEq(adapter.getSwapIds().length, 0, "settled swap pruned by the allocator");
        assertEq(adapter.totalTrackedSwaps(), 0, "tracked counter released");
        assertEq(vault.allocation(adapterId), 0, "allocation released");
        assertEq(adapter.lastReportedAllocation(), 0, "mirror in lockstep");
        assertEq(adapter.realAssets(), 0, "NAV back to zero");
    }

    // ============ 4. Escrowed settlement ============

    /// @notice settlementPayouts and escrowedCollateral are mutually exclusive. When the settlement
    ///         transfer to the adapter fails, the value sits in SwapCore escrow: the force
    ///         MAKE_PAYMENT call must forward nothing and prune nothing, and the already
    ///         permissionless ACTION_CLAIM_ESCROW remains the recovery route.
    function test_forceDeallocate_escrowedSettlement_forwardsNothingAndClaimEscrowStillWorks() public {
        bytes32 swapId = _buyTracked();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Fail the settlement transfer into the adapter so the payout falls back to escrow.
        vm.mockCall(
            address(token),
            abi.encodeWithSelector(token.transfer.selector, address(adapter)),
            abi.encode(false)
        );
        _strangerSettlesDirectly(swapId);
        vm.clearMockedCalls();

        uint256 escrowed = swapCore.escrowedCollateral(swapId);
        assertGt(escrowed, 0, "settlement escrowed the payout");
        assertEq(swapCore.settlementPayouts(swapId), 0, "payout is zero when escrowed");

        uint256 vaultBefore = token.balanceOf(address(vault));
        _forceMakePayment(swapId);

        assertEq(token.balanceOf(address(vault)), vaultBefore, "nothing to forward while escrowed");
        assertEq(adapter.getSwapIds().length, 1, "escrowed swap stays tracked for NAV");
        assertEq(adapter.realAssets(), escrowed, "escrow still counted in NAV");

        // ACTION_CLAIM_ESCROW was already permissionless and still resolves the position.
        vm.prank(stranger);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(3), swapId), 0, stranger);

        assertEq(token.balanceOf(address(vault)) - vaultBefore, escrowed, "escrow recovered to the vault");
        assertEq(swapCore.escrowedCollateral(swapId), 0, "escrow cleared");
        assertEq(adapter.getSwapIds().length, 0, "claim resolved and pruned the swap");
    }

    // ============ 5. Curator/allocator MIA — depositors can still get out ============

    /// @notice The scenario M-21 exists for: the allocator, curator and sentinel are all gone
    ///         forever. Depositors must still be able to walk the adapter's whole book back into
    ///         vault idle using nothing but the permissionless forceDeallocate hatch.
    ///
    ///         Covers both the live-expired branch (settle + forward + prune) and the
    ///         already-settled branch (forward only) — M-21 closed the latter, which is exactly the
    ///         state any third party could force by calling SwapCore.makePayment() directly.
    function test_allRolesMIA_depositorCanFullyUnwindTheAdapter() public {
        bytes32 idA = _buyTracked();
        bytes32 idB = _buyTracked();
        uint256 costB = lastBuyCost;
        bytes32 idC = _buyTracked();
        bytes32 adapterId = adapter.adapterId();
        assertEq(adapter.getSwapIds().length, 3, "three positions deployed");

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // A hostile third party pre-settles one position in SwapCore — the M-21 precondition.
        _strangerSettlesDirectly(idB);

        uint256 totalBefore = _economicTotal();

        // From here on NOBODY privileged ever acts again. Only `stranger` (a depositor) calls,
        // and only through the permissionless hatch.
        _forceMakePayment(idA); // live + expired -> settles, forwards, prunes
        _forceMakePayment(idB); // already settled -> forwards the stranded payout (M-21)
        _forceMakePayment(idC); // live + expired -> settles, forwards, prunes

        assertEq(_economicTotal(), totalBefore, "unwind conserves value");
        assertEq(token.balanceOf(address(adapter)), 0, "no assets left stranded in the adapter");
        assertEq(adapter.realAssets(), 0, "adapter NAV fully drained to the vault");

        // idA and idC pruned by the live branch; idB stays tracked because pruning a swap someone
        // else settled remains allocator-only. That residue holds no assets: a settled swap values
        // to escrowedCollateral (0 here), and maxTrackedSwaps is only enforced in allocate(). Its
        // cost stays allocated against the cap until the allocator prunes it.
        assertEq(adapter.getSwapIds().length, 1, "only the externally-settled id remains tracked");
        assertEq(adapter.getSwapIds()[0], idB, "and it is the one the stranger did not settle");
        assertEq(vault.allocation(adapterId), costB, "idB's cost, not a stuck balance");
        assertEq(adapter.lastReportedAllocation(), costB, "mirror in lockstep");

        // Every asset the vault ever had is back in vault idle and withdrawable.
        assertEq(token.balanceOf(address(vault)), totalBefore, "entire book recovered to vault idle");
    }

    /// @notice The honest limit of the above: recovery is only available at/after expiry. Before
    ///         maturity there is no permissionless exit — ACTION_EARLY_EXIT is force-blocked, and
    ///         settling early reverts in SwapCore. Buyer positions are hold-to-maturity by design,
    ///         so the worst-case wait for a MIA vault is the longest remaining swap term.
    function test_allRolesMIA_noPermissionlessExitBeforeExpiry() public {
        bytes32 swapId = _buyTracked();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2); // still live

        // Early exit: blocked at the adapter.
        vm.prank(stranger);
        vm.expectRevert(KairosBuyerAdapter.EarlyExitNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(2), swapId, uint256(0)), 0, stranger);

        // Settle: blocked at SwapCore (E506 — not yet expired).
        vm.prank(stranger);
        vm.expectRevert(Errors.E506.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), swapId), 0, stranger);

        // Sweep: blocked at the adapter.
        vm.prank(stranger);
        vm.expectRevert(KairosBuyerAdapter.SweepNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(4)), 0, stranger);

        assertEq(adapter.getSwapIds().length, 1, "position intact: no pre-maturity escape hatch");

        // ...but once it matures, the hatch opens with no privileged involvement.
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);
        uint256 vaultBefore = token.balanceOf(address(vault));
        _forceMakePayment(swapId);
        assertGt(token.balanceOf(address(vault)), vaultBefore, "recoverable at maturity");
        assertEq(adapter.realAssets(), 0, "adapter fully drained");
    }

    // ============ 6. Value conservation ============

    /// @notice The force forward relocates value from the adapter to the vault; it must not create
    ///         or destroy any.
    function test_forceDeallocate_conservesTotalValue() public {
        bytes32 swapId = _buyTracked();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _strangerSettlesDirectly(swapId);

        uint256 totalBefore = _economicTotal();
        _forceMakePayment(swapId);
        assertEq(_economicTotal(), totalBefore, "vault idle + adapter NAV conserved across the forward");

        // And across the allocator's subsequent prune.
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), swapId), 0);
        assertEq(_economicTotal(), totalBefore, "conserved across the prune too");
    }

    /// @notice The stranger who triggers recovery gains nothing directly — the payout lands in vault
    ///         idle, shared pro-rata by every shareholder. There is no per-LP portion to ration.
    function test_forceDeallocateCaller_receivesNothing() public {
        bytes32 swapId = _buyTracked();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _strangerSettlesDirectly(swapId);

        assertEq(token.balanceOf(stranger), 0, "stranger starts with nothing");
        _forceMakePayment(swapId);
        assertEq(token.balanceOf(stranger), 0, "stranger still holds nothing after recovery");
    }

    // ============ 7. Only adapter-owned swaps forward ============

    /// @notice The forward draws on the adapter's general balance, so a settled swap someone else
    ///         owns must not be accepted: its payout already went to that owner, and forwarding its
    ///         recorded amount would drain proceeds belonging to the adapter's own settled swap,
    ///         leaving that swap's recovery short.
    function test_forceDeallocate_foreignSettledSwap_reverts() public {
        bytes32 ownId = _buyTracked();
        bytes32 foreignId = _buySwap(buyer1, fixedMarketId, NOTIONAL / 2);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _strangerSettlesDirectly(ownId);
        _strangerSettlesDirectly(foreignId);

        uint256 ownPayout = swapCore.settlementPayouts(ownId);
        uint256 foreignPayout = swapCore.settlementPayouts(foreignId);
        assertGt(foreignPayout, 0, "foreign swap recorded a payout");
        assertLe(foreignPayout, token.balanceOf(address(adapter)), "adapter balance could cover the foreign payout");

        vm.prank(stranger);
        vm.expectRevert(KairosBuyerAdapter.NotAdapterSwap.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), foreignId), 0, stranger);

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.NotAdapterSwap.selector);
        vault.deallocate(address(adapter), abi.encode(uint8(0), foreignId), 0);

        assertEq(token.balanceOf(address(adapter)), ownPayout, "adapter's own proceeds intact");

        uint256 vaultBefore = token.balanceOf(address(vault));
        _forceMakePayment(ownId);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, ownPayout, "own payout still recoverable in full");
    }

    /// @notice The live settle and early-exit paths refuse a swap the adapter does not own: settling
    ///         it would pay its owner and emit PaymentMade for someone else's swap.
    function test_liveForeignSwap_reverts() public {
        _buyTracked();
        bytes32 foreignId = _buySwap(buyer1, fixedMarketId, NOTIONAL / 2);

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.NotAdapterSwap.selector);
        vault.deallocate(address(adapter), abi.encode(uint8(2), foreignId, uint256(0)), 0);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        vm.prank(stranger);
        vm.expectRevert(KairosBuyerAdapter.NotAdapterSwap.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), foreignId), 0, stranger);

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.NotAdapterSwap.selector);
        vault.deallocate(address(adapter), abi.encode(uint8(0), foreignId), 0);

        (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(foreignId);
        assertFalse(settled, "foreign swap left for its owner to settle");
    }

    // ============ 8. Prunes forward first; untracked ids never forward ============

    /// @dev Tracked swap at twice NOTIONAL, so its payout covers any NOTIONAL-sized replay.
    function _buyTrackedLarge() internal returns (bytes32 swapId) {
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, 2 * NOTIONAL, (2 * NOTIONAL) / 5);
        bytes32[] memory ids = adapter.getSwapIds();
        swapId = ids[ids.length - 1];
    }

    /// @dev `untrackedId` is settled, adapter-owned and untracked, its payout in the adapter. The
    ///      allocator sweeps that payout without setting the marker, then `trackedId` settles out
    ///      of band. A force forward of `untrackedId` must not draw on `trackedId`'s payout.
    function _assertSweptPayoutCannotBeReplayed(bytes32 untrackedId, bytes32 trackedId) internal {
        uint256 untrackedPayout = swapCore.settlementPayouts(untrackedId);
        assertGt(untrackedPayout, 0, "untracked swap paid the adapter");
        assertEq(token.balanceOf(address(adapter)), untrackedPayout, "untracked payout in the adapter");

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(4)), 0);
        assertEq(token.balanceOf(address(adapter)), 0, "sweep moved the untracked payout");

        _strangerSettlesDirectly(trackedId);
        uint256 trackedPayout = swapCore.settlementPayouts(trackedId);
        assertGe(trackedPayout, untrackedPayout, "tracked payout could fund a replay");

        uint256 vaultBefore = token.balanceOf(address(vault));
        _forceMakePayment(untrackedId);
        assertEq(token.balanceOf(address(vault)), vaultBefore, "replay forwarded nothing");
        assertEq(token.balanceOf(address(adapter)), trackedPayout, "tracked payout intact");

        _forceMakePayment(trackedId);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, trackedPayout, "tracked payout recovered in full");
        assertEq(token.balanceOf(address(adapter)), 0, "nothing stranded");
    }

    /// @notice ACTION_REMOVE_SETTLED forwards an out-of-band settled swap's payout before pruning,
    ///         so a later force forward of the pruned id cannot draw on another swap's payout.
    function test_removeSettled_forwardsPayoutBeforePruning() public {
        bytes32 prunedId = _buyTracked();
        bytes32 trackedId = _buyTrackedLarge();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _strangerSettlesDirectly(prunedId);
        uint256 payout = swapCore.settlementPayouts(prunedId);
        assertGt(payout, 0, "direct settlement paid the adapter");

        uint256 vaultBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), prunedId), 0);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, payout, "prune forwarded the payout");
        assertEq(token.balanceOf(address(adapter)), 0, "nothing left behind");
        assertEq(adapter.getSwapIds().length, 1, "pruned");

        _strangerSettlesDirectly(trackedId);
        uint256 trackedPayout = swapCore.settlementPayouts(trackedId);
        vaultBefore = token.balanceOf(address(vault));
        _forceMakePayment(prunedId);
        assertEq(token.balanceOf(address(vault)), vaultBefore, "pruned id forwards nothing");
        _forceMakePayment(trackedId);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, trackedPayout, "tracked payout recovered in full");
    }

    /// @notice ACTION_BATCH_REMOVE_SETTLED forwards every pruned swap's payout, and sets each
    ///         marker, before pruning.
    function test_batchRemoveSettled_forwardsPayoutsBeforePruning() public {
        bytes32 first = _buyTracked();
        bytes32 second = _buyTrackedLarge();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _strangerSettlesDirectly(first);
        _strangerSettlesDirectly(second);
        uint256 total = swapCore.settlementPayouts(first) + swapCore.settlementPayouts(second);

        uint256 vaultBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(6)), 0);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, total, "batch forwarded both payouts");
        assertEq(token.balanceOf(address(adapter)), 0, "nothing left behind");
        assertEq(adapter.getSwapIds().length, 0, "both pruned");

        token.mint(address(adapter), total); // stand-in for unrelated balance
        vaultBefore = token.balanceOf(address(vault));
        _forceMakePayment(first);
        _forceMakePayment(second);
        assertEq(token.balanceOf(address(vault)), vaultBefore, "no re-forward after the batch");
    }

    /// @notice A prune after a force forward has nothing left to forward.
    function test_removeSettled_afterForceForward_forwardsNothing() public {
        bytes32 swapId = _buyTracked();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _strangerSettlesDirectly(swapId);
        _forceMakePayment(swapId);

        token.mint(address(adapter), 42e6); // stand-in for unrelated balance
        uint256 vaultBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), swapId), 0);
        assertEq(token.balanceOf(address(vault)), vaultBefore, "prune forwarded nothing");
        assertEq(token.balanceOf(address(adapter)), 42e6, "unrelated balance untouched");
    }

    /// @notice A ghost (bought onBehalfOf the adapter by a third party) settled out of band is a
    ///         donation: sweep moves it, and a force forward of its id cannot replay it.
    function test_forceDeallocate_settledGhost_sweptPayoutCannotBeReplayed() public {
        address donor = makeAddr("donor");
        _mintAndApprove(donor, NOTIONAL);
        vm.prank(donor);
        bytes32 ghostId =
            swapCore.buySwap(fixedMarketId, NOTIONAL, address(adapter), type(int256).max, 0, type(uint256).max);
        bytes32 trackedId = _buyTrackedLarge();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _strangerSettlesDirectly(ghostId);

        _assertSweptPayoutCannotBeReplayed(ghostId, trackedId);
    }

    /// @notice A swap from another market transferred to the adapter is owned by it (its payout is
    ///         paid to the adapter), but every swap action refuses it as outside marketId, so it
    ///         cannot draw on a tracked payout. Its proceeds leave by sweep, like a donation.
    function test_forceDeallocate_transferredForeignMarketSwap_refused() public {
        _supplyCollateral(lp1, floatingMarketId, 5_000_000e6);
        bytes32 transferredId = _buySwap(buyer1, floatingMarketId, NOTIONAL);
        vm.prank(buyer1);
        swapCore.transferSwapPosition(transferredId, address(adapter), buyer1);
        bytes32 trackedId = _buyTrackedLarge();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _strangerSettlesDirectly(transferredId);

        uint256 foreignPayout = swapCore.settlementPayouts(transferredId);
        assertGt(foreignPayout, 0, "foreign swap paid the adapter");
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(4)), 0);
        assertEq(token.balanceOf(address(adapter)), 0, "sweep moved the foreign payout");

        _strangerSettlesDirectly(trackedId);
        uint256 trackedPayout = swapCore.settlementPayouts(trackedId);
        vm.prank(stranger);
        vm.expectRevert(KairosBuyerAdapter.MarketIdMismatch.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), transferredId), 0, stranger);
        assertEq(token.balanceOf(address(adapter)), trackedPayout, "tracked payout intact");

        uint256 vaultBefore = token.balanceOf(address(vault));
        _forceMakePayment(trackedId);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, trackedPayout, "tracked payout recovered in full");
    }
}
