// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../../base/BaseTest.sol";
import "../../../contracts/v1.1/adapters/KairosBuyerAdapter.sol";
import "../../../contracts/lib/Errors.sol";
import "../../mocks/v1.1/MockVaultV2.sol";

/// @title M21BuyerAdapterStateMachine
/// @notice Port of the Guardian audit PoC `HYP005BuyerAdapterStateMachine.t.sol`, carried over as
///         proof that finding **M-21 — "Direct settlement blocks adapter recovery"** is resolved.
///
///         The original PoC asserted, in three places, that a permissionless `forceDeallocate`
///         carrying `ACTION_MAKE_PAYMENT` for an already-settled swap reverts
///         `RemoveSettledNotAllowedViaForceDeallocate` **without moving the payout**. That was the
///         finding: `SwapCore.makePayment()` is permissionless by design, so any account could
///         settle an adapter-owned swap out of band and thereby delete the depositor's own
///         permissionless recovery route, stranding the proceeds in the adapter until an allocator
///         or sentinel acted.
///
///         Those three assertions are now **inverted**: the force caller forwards the recorded
///         payout to the vault, and the accompanying `_assertNoStateChange` calls become explicit
///         "value moved into the vault, tracking untouched" checks. Every other assertion in the
///         PoC — value conservation, exactly-once replay protection, the sweep footgun being
///         allocator-only, ghost handling, the swap-and-pop machinery — is preserved verbatim,
///         so the port also proves the fix broke none of the properties the PoC established.
///         The allocation assertions alone were re-pinned, to the cost-basis allocation the
///         adapter now reports instead of its anchored mark.
///
///         Only the Vault wrapper is mocked; SwapCore, pricing, settlement, liquidation, token
///         transfers and the buyer adapter are real.
interface IM21CanonicalVaultV2 {
    function firstTotalAssets() external view returns (uint256);
    function allocation(bytes32 id) external view returns (uint256);
    function totalAssets() external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function previewDeposit(uint256 assets) external view returns (uint256);
    function previewRedeem(uint256 shares) external view returns (uint256);

    function setCurator(address newCurator) external;
    function submit(bytes calldata data) external;
    function setIsAllocator(address account, bool newIsAllocator) external;
    function addAdapter(address adapter) external;
    function increaseAbsoluteCap(bytes calldata idData, uint256 newAbsoluteCap) external;
    function increaseRelativeCap(bytes calldata idData, uint256 newRelativeCap) external;

    function deposit(uint256 assets, address onBehalf) external returns (uint256 shares);
    function redeem(uint256 shares, address receiver, address onBehalf) external returns (uint256 assets);
    function allocate(address adapter, bytes calldata data, uint256 assets) external;
    function deallocate(address adapter, bytes calldata data, uint256 assets) external;
    function forceDeallocate(address adapter, bytes calldata data, uint256 assets, address onBehalf) external;
}

/// @notice Shared real-KAIRO fixture for the M-21 port.
abstract contract M21BuyerAdapterFixture is BaseTest {
    MockVaultV2 internal vault;
    KairosBuyerAdapter internal adapter;

    address internal vaultOwner;
    address internal allocator;
    address internal stranger;

    bytes32[] internal knownAdapterOwnedIds;
    uint256 internal ghostNonce;

    uint256 internal constant NOTIONAL = 100_000e6;
    uint256 internal constant ASSETS_TO_SEND = NOTIONAL / 5;

    struct Components {
        uint256 vaultTokens;
        uint256 adapterTokens;
        uint256 trackedLiveClaims;
        uint256 ghostLiveClaims;
        uint256 coreEscrowClaims;
    }

    function setUp() public virtual override {
        super.setUp();

        vaultOwner = makeAddr("m21VaultOwner");
        allocator = makeAddr("m21Allocator");
        stranger = makeAddr("m21Stranger");

        vault = new MockVaultV2(vaultOwner, address(token));
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vault.setTrackAllocations(true);
        vm.stopPrank();

        adapter = new KairosBuyerAdapter(address(vault), address(swapCore), address(token), 50, fixedMarketId);
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));

        token.mint(address(vault), 10_000_000e6);
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);
        _supplyCollateral(lp1, floatingMarketId, 5_000_000e6);
    }

    function _buyTracked() internal returns (bytes32 swapId) {
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, NOTIONAL, ASSETS_TO_SEND);
        bytes32[] memory ids = adapter.getSwapIds();
        swapId = ids[ids.length - 1];
        knownAdapterOwnedIds.push(swapId);
        _assertTrackingInvariants();
        _assertReportedAllocationCurrent();
    }

    function _buyGhost() internal returns (bytes32 swapId) {
        address donor = address(uint160(uint256(keccak256(abi.encode("m21Donor", ++ghostNonce)))));
        token.mint(donor, NOTIONAL);
        vm.startPrank(donor);
        token.approve(address(swapCore), type(uint256).max);
        swapId = swapCore.buySwap(fixedMarketId, NOTIONAL, address(adapter), type(int256).max, 0, type(uint256).max);
        vm.stopPrank();
        knownAdapterOwnedIds.push(swapId);
        _assertTrackingInvariants();
    }

    function _settleDirectly(bytes32 swapId) internal {
        bytes32[] memory one = new bytes32[](1);
        one[0] = swapId;
        vm.prank(stranger);
        swapCore.makePayment(one);
    }

    function _isTracked(bytes32 swapId) internal view returns (bool) {
        bytes32[] memory ids = adapter.getSwapIds();
        for (uint256 i; i < ids.length; ++i) {
            if (ids[i] == swapId) return true;
        }
        return false;
    }

    /// @dev Ghost-aware ownership decomposition. Permanent settlementPayouts records are
    ///      deliberately excluded: after success the token is already in adapter/vault balance;
    ///      after failure settlementPayouts is zero and the live claim is core escrow.
    function _components() internal view returns (Components memory c) {
        c.vaultTokens = token.balanceOf(address(vault));
        c.adapterTokens = token.balanceOf(address(adapter));

        for (uint256 i; i < knownAdapterOwnedIds.length; ++i) {
            bytes32 swapId = knownAdapterOwnedIds[i];
            (, address owner, bool settled,,,,,,,,,,,) = swapCore.swapPositions(swapId);
            if (owner != address(adapter)) continue;

            if (!settled) {
                uint256 claim = swapCore.getBuyerSettlementValue(swapId);
                if (_isTracked(swapId)) c.trackedLiveClaims += claim;
                else c.ghostLiveClaims += claim;
            }
            c.coreEscrowClaims += swapCore.escrowedCollateral(swapId);
        }
    }

    function _economicTotal() internal view returns (uint256) {
        Components memory c = _components();
        return c.vaultTokens + c.adapterTokens + c.trackedLiveClaims + c.ghostLiveClaims + c.coreEscrowClaims;
    }

    function _assertTrackingInvariants() internal view {
        bytes32[] memory ids = adapter.getSwapIds();
        assertEq(ids.length, adapter.totalTrackedSwaps(), "array/count invariant");
        for (uint256 i; i < ids.length; ++i) {
            assertTrue(ids[i] != bytes32(0), "tracked id cannot be zero");
            for (uint256 j = i + 1; j < ids.length; ++j) {
                assertTrue(ids[i] != ids[j], "tracked ids must be unique");
            }
        }
    }

    /// @dev The adapter mirror and Vault cap must always match after a supported adapter action,
    ///      and equal the outstanding cost basis of the tracked swaps (floored at one unit while
    ///      anything is tracked). At zero mirror + empty tracking, empty ids deliberately leave
    ///      donated/ghost value outside cap allocation while totalAssets still sees it live.
    function _assertReportedAllocationCurrent() internal view {
        uint256 mirror = adapter.lastReportedAllocation();
        assertEq(vault.allocation(adapter.adapterId()), mirror, "Vault cap/mirror invariant");

        uint256 tracked = adapter.getSwapIds().length;
        if (mirror == 0 && tracked == 0) return;
        uint256 expected = adapter.totalCostBasis();
        if (expected == 0 && tracked > 0) expected = 1;
        assertEq(mirror, expected, "reported allocation must equal the outstanding cost basis");
    }

    function _assertNoStateChange(uint256 totalBefore, uint256 vaultBefore, uint256 adapterBefore) internal view {
        assertEq(_economicTotal(), totalBefore, "economic total changed across reverted/replay action");
        assertEq(token.balanceOf(address(vault)), vaultBefore, "vault balance changed unexpectedly");
        assertEq(token.balanceOf(address(adapter)), adapterBefore, "adapter balance changed unexpectedly");
        _assertTrackingInvariants();
    }

    /// @dev M-21: the permissionless recovery the original PoC proved impossible. Forwards the
    ///      recorded payout into the vault and asserts tracking is left exactly as it was.
    function _assertForceRecovers(bytes32 swapId, uint256 expectedForwarded) internal {
        uint256 totalBefore = _economicTotal();
        uint256 vaultBefore = token.balanceOf(address(vault));
        uint256 adapterBefore = token.balanceOf(address(adapter));
        uint256 trackedBefore = adapter.getSwapIds().length;
        bool wasTracked = _isTracked(swapId);

        vm.prank(stranger);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), swapId), 0, stranger);

        assertEq(_economicTotal(), totalBefore, "permissionless recovery must conserve value");
        assertEq(token.balanceOf(address(vault)) - vaultBefore, expectedForwarded, "payout forwarded to vault");
        assertEq(adapterBefore - token.balanceOf(address(adapter)), expectedForwarded, "payout left the adapter");
        assertEq(adapter.getSwapIds().length, trackedBefore, "force caller must not prune tracking");
        assertEq(_isTracked(swapId), wasTracked, "tracking membership unchanged by the force path");
        _assertTrackingInvariants();
        _assertReportedAllocationCurrent();
    }
}

contract M21BuyerAdapterStateMachineTest is M21BuyerAdapterFixture {
    /// @notice Direct and escrow settlement are exact representation changes: live claim -> adapter
    ///         token or core escrow -> vault token. Repeat recovery cannot replay a payout.
    ///
    ///         M-21 delta: the permissionless caller now recovers the direct payout instead of
    ///         reverting RemoveSettledNotAllowedViaForceDeallocate.
    function test_trackedDirectAndEscrowTransitionsConserveValueAndCannotReplay() public {
        // --- Tracked live claim -> third-party direct settlement -> adapter balance.
        bytes32 directId = _buyTracked();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256 directTotalBefore = _economicTotal();
        uint256 directClaimBefore = swapCore.getBuyerSettlementValue(directId);
        _settleDirectly(directId);

        uint256 directPayout = swapCore.settlementPayouts(directId);
        assertEq(directPayout, directClaimBefore, "expiry view and settlement payout must match");
        assertEq(_economicTotal(), directTotalBefore, "direct settlement must only change representation");
        assertEq(token.balanceOf(address(adapter)), directPayout, "payout must land in adapter balance");
        assertEq(adapter.realAssets(), directPayout, "settled payout counted once through balance");

        // M-21 (was: expectRevert RemoveSettledNotAllowedViaForceDeallocate + _assertNoStateChange).
        // The depositor's permissionless escape hatch recovers the payout; tracking stays put.
        _assertForceRecovers(directId, directPayout);
        assertTrue(_isTracked(directId), "prune is still allocator-only");
        assertEq(token.balanceOf(address(adapter)), 0, "direct payout fully forwarded");

        // A repeat permissionless call must forward nothing more.
        uint256 totalAfterRecovery = _economicTotal();
        uint256 vaultAfterRecovery = token.balanceOf(address(vault));
        _assertForceRecovers(directId, 0);
        _assertNoStateChange(totalAfterRecovery, vaultAfterRecovery, 0);

        // Trusted cleanup completes the job: nothing left to forward, tracking released.
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), directId), 0);
        assertEq(_economicTotal(), directTotalBefore, "forwarding must conserve value");
        assertEq(token.balanceOf(address(adapter)), 0, "no residue after allocator cleanup");
        assertFalse(_isTracked(directId), "direct-settled id pruned");
        _assertTrackingInvariants();
        _assertReportedAllocationCurrent();

        // A permanent settlementPayouts record cannot drain unrelated balance after normal recovery.
        token.mint(address(adapter), directPayout);
        uint256 totalWithDonation = _economicTotal();
        uint256 vaultBeforeReplay = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), directId), 0);
        _assertNoStateChange(totalWithDonation, vaultBeforeReplay, directPayout);

        // ...and neither can the permissionless path.
        _assertForceRecovers(directId, 0);
        _assertNoStateChange(totalWithDonation, vaultBeforeReplay, directPayout);

        // Move the unrelated donation out so the escrow half starts from an empty adapter.
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(4)), 0);
        assertEq(token.balanceOf(address(adapter)), 0);
        _assertReportedAllocationCurrent();

        // --- Tracked live claim -> failed direct transfer -> core escrow -> permissionless claim.
        bytes32 escrowId = _buyTracked();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        uint256 escrowTotalBefore = _economicTotal();
        uint256 escrowClaimBefore = swapCore.getBuyerSettlementValue(escrowId);

        vm.mockCall(
            address(token), abi.encodeWithSelector(token.transfer.selector, address(adapter)), abi.encode(false)
        );
        _settleDirectly(escrowId);
        vm.clearMockedCalls();

        uint256 escrowed = swapCore.escrowedCollateral(escrowId);
        assertEq(escrowed, escrowClaimBefore, "failed direct transfer must preserve full claim in escrow");
        assertEq(swapCore.settlementPayouts(escrowId), 0, "escrow and payout record are exclusive");
        assertEq(_economicTotal(), escrowTotalBefore, "escrow transition must conserve value");
        assertEq(adapter.realAssets(), escrowed, "tracked escrow counted once in NAV");

        // M-21: the force MAKE_PAYMENT path commits with nothing to forward while value is escrowed,
        // and must not prune — realAssets() has to keep counting the receivable.
        _assertForceRecovers(escrowId, 0);
        assertTrue(_isTracked(escrowId), "escrowed swap stays tracked");
        assertEq(adapter.realAssets(), escrowed, "escrow still in NAV after the force call");

        vm.prank(stranger);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(3), escrowId), 0, stranger);
        assertEq(_economicTotal(), escrowTotalBefore, "escrow claim/forward must conserve value");
        assertEq(swapCore.escrowedCollateral(escrowId), 0, "escrow cleared after claim");
        assertFalse(_isTracked(escrowId), "fully recovered escrow id pruned");
        assertEq(token.balanceOf(address(adapter)), 0, "claimed tokens immediately forwarded");
        _assertTrackingInvariants();
        _assertReportedAllocationCurrent();

        uint256 totalBeforeRepeatClaim = _economicTotal();
        uint256 vaultBeforeRepeatClaim = token.balanceOf(address(vault));
        vm.prank(stranger);
        vm.expectRevert(Errors.E400.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(3), escrowId), 0, stranger);
        _assertNoStateChange(totalBeforeRepeatClaim, vaultBeforeRepeatClaim, 0);
    }

    /// @notice Pruning a settled swap before its payout is recovered forwards the payout and sets
    ///         the marker, so neither the permissionless nor the allocator recovery path can later
    ///         re-forward it out of unrelated balance.
    function test_pruneSweepThenRecoveryCannotDoubleForward() public {
        bytes32 swapId = _buyTracked();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleDirectly(swapId);

        uint256 payout = swapCore.settlementPayouts(swapId);
        assertGt(payout, 0);

        // Pruning before recovery forwards the payout and sets the marker in the same call.
        uint256 totalBeforePrune = _economicTotal();
        uint256 vaultBeforePrune = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), swapId), 0);
        assertFalse(_isTracked(swapId));
        assertEq(_economicTotal(), totalBeforePrune, "prune forward must conserve value");
        assertEq(token.balanceOf(address(vault)) - vaultBeforePrune, payout, "prune forwarded the payout");
        assertEq(token.balanceOf(address(adapter)), 0);
        _assertReportedAllocationCurrent();

        // Permissionless sweep is blocked.
        uint256 totalBeforeBlockedSweep = _economicTotal();
        uint256 vaultBeforeBlockedSweep = token.balanceOf(address(vault));
        vm.prank(stranger);
        vm.expectRevert(KairosBuyerAdapter.SweepNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(4)), 0, stranger);
        _assertNoStateChange(totalBeforeBlockedSweep, vaultBeforeBlockedSweep, 0);

        // Trusted sweep has nothing to move.
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(4)), 0);
        assertEq(token.balanceOf(address(adapter)), 0);
        _assertReportedAllocationCurrent();

        // Seed unrelated balance. Neither path can drain it — the id is untracked and marked.
        token.mint(address(adapter), payout);
        uint256 totalWithUnrelated = _economicTotal();
        uint256 vaultBeforeBlockedRecovery = token.balanceOf(address(vault));

        _assertForceRecovers(swapId, 0);
        _assertNoStateChange(totalWithUnrelated, vaultBeforeBlockedRecovery, payout);

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), swapId), 0);
        _assertNoStateChange(totalWithUnrelated, vaultBeforeBlockedRecovery, payout);
        assertEq(token.balanceOf(address(adapter)), payout, "unrelated balance untouched by either path");
    }

    /// @notice Ghost positions are externally funded donations. They are omitted while live but
    ///         permissionless live settlement/escrow recovery only increases vault-owned tokens.
    ///
    ///         M-21 delta: the post-settlement permissionless path is open, and recovering a
    ///         settled ghost still cannot reduce vault principal.
    function test_ghostStateMachineNeverReducesVaultPrincipalOrEnablesPermissionlessReplay() public {
        uint256 vaultPrincipal = token.balanceOf(address(vault));

        // Live ghost is absent from adapter NAV but present in the ghost-aware economic model.
        bytes32 liveGhost = _buyGhost();
        assertEq(adapter.realAssets(), 0, "live ghost intentionally omitted from reported NAV");
        assertEq(token.balanceOf(address(vault)), vaultPrincipal, "ghost purchase cannot spend vault principal");
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        uint256 totalBeforeLiveRecovery = _economicTotal();

        vm.prank(stranger);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), liveGhost), 0, stranger);
        uint256 livePayout = swapCore.settlementPayouts(liveGhost);
        assertGt(livePayout, 0);
        assertEq(_economicTotal(), totalBeforeLiveRecovery, "live ghost settlement must conserve value");
        assertEq(token.balanceOf(address(vault)), vaultPrincipal + livePayout, "ghost can only donate to vault");
        assertEq(vault.allocation(adapter.adapterId()), 0, "zero-mirror ghost recovery uses empty ids");
        assertEq(adapter.lastReportedAllocation(), 0, "mirror remains synchronized at zero");

        // M-21 (was: expectRevert RemoveSettledNotAllowedViaForceDeallocate). The settled path is
        // open, and the exactly-once marker still blocks a replay from unrelated balance.
        token.mint(address(adapter), livePayout);
        uint256 totalWithDonation = _economicTotal();
        uint256 vaultBeforeReplay = token.balanceOf(address(vault));

        _assertForceRecovers(liveGhost, 0);
        _assertNoStateChange(totalWithDonation, vaultBeforeReplay, livePayout);

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), liveGhost), 0);
        assertEq(token.balanceOf(address(vault)), vaultBeforeReplay, "live recovery marker blocks replay");
        assertEq(token.balanceOf(address(adapter)), livePayout, "unrelated balance remains");

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(4)), 0);

        // A second ghost settles out of band into escrow. Permissionless claim is exact and final.
        bytes32 escrowGhost = _buyGhost();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        uint256 totalBeforeEscrow = _economicTotal();
        vm.mockCall(
            address(token), abi.encodeWithSelector(token.transfer.selector, address(adapter)), abi.encode(false)
        );
        _settleDirectly(escrowGhost);
        vm.clearMockedCalls();
        uint256 escrowed = swapCore.escrowedCollateral(escrowGhost);
        assertGt(escrowed, 0);
        assertEq(_economicTotal(), totalBeforeEscrow, "ghost escrow transition must conserve value");
        assertEq(adapter.realAssets(), 0, "untracked escrow remains an omitted donation until claim");

        vm.prank(stranger);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(3), escrowGhost), 0, stranger);
        assertEq(_economicTotal(), totalBeforeEscrow, "ghost escrow claim must conserve value");
        assertEq(swapCore.escrowedCollateral(escrowGhost), 0);
        assertEq(token.balanceOf(address(adapter)), 0);
        assertGe(token.balanceOf(address(vault)), vaultPrincipal, "ghost actions cannot reduce principal");
        _assertTrackingInvariants();
        _assertReportedAllocationCurrent();
    }
}

contract M21BuyerAdapterAnchorTest is BaseTest {
    MockVaultV2 internal vault;
    KairosBuyerAdapter internal adapter;
    address internal vaultOwner;
    address internal allocator;
    address internal stranger;

    uint256 internal constant NOTIONAL = 100_000e6;

    function setUp() public override {
        super.setUp();
        vaultOwner = makeAddr("m21AnchorOwner");
        allocator = makeAddr("m21AnchorAllocator");
        stranger = makeAddr("m21AnchorStranger");
        vault = new MockVaultV2(vaultOwner, address(token));
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vault.setTrackAllocations(true);
        vm.stopPrank();
        adapter = new KairosBuyerAdapter(address(vault), address(swapCore), address(token), 50, floatingMarketId);
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));
        token.mint(address(vault), 10_000_000e6);
        _supplyCollateral(lp1, floatingMarketId, 5_000_000e6);
    }

    function test_costAndSwapAndPopIndicesSurviveSingleThenBatchPruning() public {
        uint256[4] memory cost;
        uint256 totalCost;
        for (uint256 i; i < 4; ++i) {
            uint256 before = token.balanceOf(address(vault));
            vm.prank(allocator);
            vault.buySwap(address(adapter), floatingMarketId, NOTIONAL, NOTIONAL / 5);
            cost[i] = before - token.balanceOf(address(vault));
            totalCost += cost[i];
        }
        bytes32[] memory ids = adapter.getSwapIds();
        assertEq(ids.length, 4);
        assertEq(adapter.totalTrackedSwaps(), 4);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        referenceRateOracle.setValue(DEFAULT_REF_RATE * 30);
        swapCore.updateMarketRateIndex(floatingMarketId);
        for (uint256 i; i < ids.length; ++i) {
            vm.prank(liquidator);
            swapCore.liquidateSwap(ids[i]);
            assertEq(swapCore.getBuyerSettlementValue(ids[i]), 0, "liquidated buyer claim is zero");
        }

        // M-21: a permissionless settled MAKE_PAYMENT commits but cannot shrink tracking, so the
        // swap's cost stays allocated until the allocator's cleanup.
        vm.prank(stranger);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), ids[0]), 0, stranger);
        assertEq(adapter.getSwapIds().length, 4, "force caller cannot prune a zero-value settled swap");
        assertEq(adapter.totalTrackedSwaps(), 4, "tracked counter untouched");
        assertEq(vault.allocation(adapter.adapterId()), totalCost, "every cost still allocated");

        // Removing a middle element exercises swap-and-pop index repair and releases only its cost.
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), ids[1]), 0);
        assertEq(adapter.getSwapIds().length, 3);
        assertEq(adapter.totalTrackedSwaps(), 3);
        assertEq(vault.allocation(adapter.adapterId()), totalCost - cost[1], "only the pruned cost released");
        assertEq(adapter.lastReportedAllocation(), totalCost - cost[1], "mirror matches the vault");

        // Back-to-front batch removal clears all swapped indices without skipping and releases the rest.
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(6)), 0);
        assertEq(adapter.getSwapIds().length, 0);
        assertEq(adapter.totalTrackedSwaps(), 0);
        assertEq(vault.allocation(adapter.adapterId()), 0);
        assertEq(adapter.lastReportedAllocation(), 0);
    }
}

/// @notice Conditional integration against unmodified official Morpho Vault V2 bytecode.
/// @dev Artifact used by the audit is commit f698b9ea78c528497d3d259cf7271ec25b60dca6. Set
///      MORPHO_VAULT_V2_ARTIFACT to the compiled VaultV2 artifact path to enable; skipped otherwise.
contract M21CanonicalVaultOrderingTest is BaseTest {
    IM21CanonicalVaultV2 internal canonicalVault;
    KairosBuyerAdapter internal canonicalAdapter;
    address internal vaultOwner;
    address internal allocator;
    address internal entrant;
    bytes32 internal trackedSwapId;
    uint256 internal incumbentShares;
    bool internal canonicalValidationEnabled;

    uint256 internal constant DEPOSIT = 1_000_000e6;
    uint256 internal constant ENTRANT_DEPOSIT = 100_000e6;
    uint256 internal constant NOTIONAL = 100_000e6;

    function setUp() public override {
        string memory artifact = vm.envOr("MORPHO_VAULT_V2_ARTIFACT", string(""));
        if (bytes(artifact).length == 0) return;
        canonicalValidationEnabled = true;

        super.setUp();
        vaultOwner = makeAddr("m21CanonicalOwner");
        allocator = makeAddr("m21CanonicalAllocator");
        entrant = makeAddr("m21CanonicalEntrant");

        canonicalVault = IM21CanonicalVaultV2(vm.deployCode(artifact, abi.encode(vaultOwner, address(token))));
        vm.prank(vaultOwner);
        canonicalVault.setCurator(vaultOwner);
        _timelocked(abi.encodeCall(IM21CanonicalVaultV2.setIsAllocator, (allocator, true)));

        canonicalAdapter =
            new KairosBuyerAdapter(address(canonicalVault), address(swapCore), address(token), 50, fixedMarketId);
        _timelocked(abi.encodeCall(IM21CanonicalVaultV2.addAdapter, (address(canonicalAdapter))));
        bytes memory idData = abi.encode("this", address(canonicalAdapter));
        _timelocked(abi.encodeCall(IM21CanonicalVaultV2.increaseAbsoluteCap, (idData, DEPOSIT)));
        _timelocked(abi.encodeCall(IM21CanonicalVaultV2.increaseRelativeCap, (idData, WAD)));

        token.mint(vaultOwner, DEPOSIT);
        vm.startPrank(vaultOwner);
        token.approve(address(canonicalVault), type(uint256).max);
        incumbentShares = canonicalVault.deposit(DEPOSIT, vaultOwner);
        vm.stopPrank();
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);

        bytes memory buyData =
            abi.encode(uint8(1), fixedMarketId, NOTIONAL, type(int256).max, uint256(0), type(uint256).max);
        vm.prank(allocator);
        canonicalVault.allocate(address(canonicalAdapter), buyData, NOTIONAL / 5);
        trackedSwapId = canonicalAdapter.getSwapIds()[0];
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
    }

    function test_trackedSettlementCreatesNoOutOfBandSharePriceEpoch() public {
        if (!canonicalValidationEnabled) {
            vm.skip(true, "set MORPHO_VAULT_V2_ARTIFACT to run canonical integration");
            return;
        }
        assertEq(canonicalVault.firstTotalAssets(), 0, "transient cache clears between setup and test");

        uint256 adapterValueBefore = canonicalAdapter.realAssets();
        uint256 vaultAssetsBefore = canonicalVault.totalAssets();
        uint256 incumbentRedeemBefore = canonicalVault.previewRedeem(incumbentShares);
        uint256 capBefore = canonicalVault.allocation(canonicalAdapter.adapterId());
        assertEq(capBefore, canonicalAdapter.lastReportedAllocation(), "cap and mirror start synchronized");

        // An entrant mints before the permissionless settlement. The live tracked claim is already
        // part of realAssets, so shares are priced against the claim rather than stale cap state.
        token.mint(entrant, ENTRANT_DEPOSIT);
        uint256 previewShares = canonicalVault.previewDeposit(ENTRANT_DEPOSIT);
        vm.startPrank(entrant);
        token.approve(address(canonicalVault), type(uint256).max);
        uint256 entrantShares = canonicalVault.deposit(ENTRANT_DEPOSIT, entrant);
        vm.stopPrank();
        assertEq(entrantShares, previewShares, "deposit uses the live pre-settlement NAV");
        uint256 entrantRedeemBefore = canonicalVault.previewRedeem(entrantShares);

        // Third-party settlement changes tracked claim -> adapter token balance at exactly the
        // same value. It does not touch cap/mirror, but those fields are not share-pricing inputs.
        bytes32[] memory one = new bytes32[](1);
        one[0] = trackedSwapId;
        vm.prank(makeAddr("m21CanonicalSettler"));
        swapCore.makePayment(one);

        uint256 payout = swapCore.settlementPayouts(trackedSwapId);
        assertEq(payout, adapterValueBefore, "expiry claim converts one-for-one to payout balance");
        assertEq(canonicalAdapter.realAssets(), adapterValueBefore, "adapter NAV unchanged by representation change");
        assertEq(canonicalVault.totalAssets(), vaultAssetsBefore + ENTRANT_DEPOSIT, "Vault NAV changes only by deposit");
        assertEq(
            canonicalVault.allocation(canonicalAdapter.adapterId()),
            capBefore,
            "out-of-band settlement leaves cap at last adapter interaction"
        );
        assertEq(canonicalAdapter.lastReportedAllocation(), capBefore, "mirror stays paired with stale cap");

        uint256 entrantRedeemAfter = canonicalVault.previewRedeem(entrantShares);
        uint256 incumbentRedeemAfter = canonicalVault.previewRedeem(incumbentShares);
        assertEq(entrantRedeemAfter, entrantRedeemBefore, "settlement epoch creates no entrant uplift");
        assertEq(incumbentRedeemAfter, incumbentRedeemBefore, "settlement epoch creates no incumbent loss");

        // Redeem in the same transaction, while Vault V2's transient firstTotalAssets cache is
        // still populated by the deposit. Settlement created no NAV delta to exploit.
        vm.prank(entrant);
        uint256 redeemed = canonicalVault.redeem(entrantShares, entrant, entrant);
        assertEq(redeemed, entrantRedeemBefore, "same-transaction settlement cannot increase redemption");
        assertLe(redeemed, ENTRANT_DEPOSIT, "entrant cannot profit from the settlement ordering");

        // M-21 against canonical bytecode: a depositor's own permissionless forceDeallocate recovers
        // the stranded payout. This is the exact call the finding showed reverting.
        uint256 vaultTokensBeforeRecovery = token.balanceOf(address(canonicalVault));
        vm.prank(entrant);
        canonicalVault.forceDeallocate(
            address(canonicalAdapter), abi.encode(uint8(0), trackedSwapId), 0, entrant
        );
        assertEq(
            token.balanceOf(address(canonicalVault)) - vaultTokensBeforeRecovery,
            payout,
            "permissionless recovery works against canonical VaultV2"
        );
        assertEq(canonicalAdapter.getSwapIds().length, 1, "canonical force path still cannot prune");

        // Supported cleanup releases tracking and applies the exact new cap value.
        vm.prank(allocator);
        canonicalVault.deallocate(address(canonicalAdapter), abi.encode(uint8(0), trackedSwapId), 0);
        assertEq(canonicalAdapter.realAssets(), 0);
        assertEq(canonicalAdapter.lastReportedAllocation(), 0);
        assertEq(canonicalVault.allocation(canonicalAdapter.adapterId()), 0);
        assertEq(
            canonicalVault.totalAssets(),
            vaultAssetsBefore + ENTRANT_DEPOSIT - redeemed,
            "redemption and cleanup account for exact custody changes"
        );
    }

    /// @notice Even the omitted-live-ghost case cannot reduce principal or produce a same-transaction
    ///         depositor gain. Settlement is a donor-funded NAV increase; Vault's transient cache
    ///         prevents immediate capture, and the donor is strictly worse than retaining the swap.
    function test_ghostSettlementBetweenShareActionsIsDonationNotExtraction() public {
        if (!canonicalValidationEnabled) {
            vm.skip(true, "set MORPHO_VAULT_V2_ARTIFACT to run canonical integration");
            return;
        }

        uint256 initialEntrantTokens = ENTRANT_DEPOSIT + NOTIONAL;
        token.mint(entrant, initialEntrantTokens);
        vm.startPrank(entrant);
        token.approve(address(swapCore), type(uint256).max);
        token.approve(address(canonicalVault), type(uint256).max);
        uint256 beforeGhostBuy = token.balanceOf(entrant);
        bytes32 ghostId = swapCore.buySwap(
            fixedMarketId, NOTIONAL, address(canonicalAdapter), type(int256).max, 0, type(uint256).max
        );
        vm.stopPrank();
        uint256 ghostCost = beforeGhostBuy - token.balanceOf(entrant);
        assertGt(ghostCost, 0);
        assertEq(canonicalAdapter.getSwapIds().length, 1, "ghost is not added beside the one tracked id");

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        uint256 vaultPhysicalBefore = token.balanceOf(address(canonicalVault)) + canonicalAdapter.realAssets();

        vm.prank(entrant);
        uint256 entrantShares = canonicalVault.deposit(ENTRANT_DEPOSIT, entrant);
        uint256 cachedRedeemBeforeSettlement = canonicalVault.previewRedeem(entrantShares);

        bytes32[] memory one = new bytes32[](1);
        one[0] = ghostId;
        vm.prank(makeAddr("m21GhostSettler"));
        swapCore.makePayment(one);
        uint256 ghostPayout = swapCore.settlementPayouts(ghostId);
        assertGt(ghostPayout, 0);
        assertEq(
            token.balanceOf(address(canonicalVault)) + canonicalAdapter.realAssets(),
            vaultPhysicalBefore + ENTRANT_DEPOSIT + ghostPayout,
            "ghost settlement adds only donor-funded value"
        );

        // firstTotalAssets is transaction-scoped and remains cached after deposit. The entrant
        // cannot redeem against the just-donated ghost uplift in this transaction.
        assertEq(
            canonicalVault.previewRedeem(entrantShares),
            cachedRedeemBeforeSettlement,
            "same-transaction preview excludes post-cache donation"
        );
        vm.prank(entrant);
        uint256 redeemed = canonicalVault.redeem(entrantShares, entrant, entrant);
        assertEq(redeemed, cachedRedeemBeforeSettlement);
        assertLe(redeemed, ENTRANT_DEPOSIT);
        assertLt(token.balanceOf(entrant), initialEntrantTokens, "ghost donor cannot profit versus retaining its funds");
        assertGe(initialEntrantTokens - token.balanceOf(entrant), ghostCost, "the ghost cost is not externalized");
    }

    function _timelocked(bytes memory data) internal {
        vm.startPrank(vaultOwner);
        canonicalVault.submit(data);
        (bool success, bytes memory returnData) = address(canonicalVault).call(data);
        vm.stopPrank();
        if (!success) {
            assembly ("memory-safe") {
                revert(add(returnData, 0x20), mload(returnData))
            }
        }
    }
}
