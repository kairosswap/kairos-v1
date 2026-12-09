// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapter.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title H-01: adapter NAV is unchanged across permissionless `makePayment`
/// @notice The literal H-01 invariant expressed at the layer the exploit actually
///         touches: `KairosBuyerAdapter._realAssets()` must return the same value
///         immediately before and immediately after a third party calls
///         `SwapCore.makePayment([adapterSwapId])`. If equality holds, a Vault V2
///         first-read totalAssets cache cannot be sandwiched against a permissionless
///         settle to extract value.
///
///         This is a stronger statement than the wallet-level invariant tested in
///         `H01ViewLayerInvariant.t.sol`: it integrates the buyer-side MtM, the
///         adapter's token balance, and the tracked-swap state into one observable
///         (the value Vault V2 reads), and asserts that observable is settle-invariant.
contract H01AdapterNavInvariantTest is BaseTest {
    MockVaultV2Factory public vaultFactory;
    MockVaultV2 public vault;
    KairosBuyerAdapterFactory public adapterFactory;
    KairosBuyerAdapter public adapter;

    address public vaultOwner;
    address public allocator;
    address public attacker;

    function setUp() public override {
        super.setUp();

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");
        attacker = makeAddr("attacker");

        vaultFactory = new MockVaultV2Factory();
        address vaultAddr = vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("h01-nav"));
        vault = MockVaultV2(vaultAddr);

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();

        adapterFactory = new KairosBuyerAdapterFactory(address(swapCore));

        vm.prank(vaultOwner);
        address adapterAddr = adapterFactory.createAdapter(
            address(vault), address(token), 50, fixedMarketId
        );
        adapter = KairosBuyerAdapter(adapterAddr);

        vm.prank(vaultOwner);
        vault.addAdapter(adapterAddr);

        // Seed the vault with assets and the underlying market with LP liquidity so
        // the buyer-side adapter can open a real swap.
        token.mint(address(vault), 10_000_000e6);
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);
    }

    // ── Helpers ────────────────────────────────────────────────────────────

    function _buySwapViaAdapter(uint256 notional) internal returns (bytes32) {
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional);
        bytes32[] memory ids = adapter.getSwapIdsInMarket(fixedMarketId);
        return ids[ids.length - 1];
    }

    function _settleExternally(bytes32 swapId) internal {
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        vm.prank(attacker);
        swapCore.makePayment(ids);
    }

    // ── Core invariant ─────────────────────────────────────────────────────

    /// @dev H-01 trigger: expired-unsettled swap with no post-expiry snapshot.
    ///      Pre-fix: `_realAssets()` would have used `getSwapNetAmount`'s extrapolation,
    ///      diverging from the realized value once a third party called `makePayment`
    ///      (which advances `rateIndex` via `update()` before computing the expiry index).
    ///      Post-fix: the adapter's NAV reading is bit-equivalent to the post-settle NAV.
    function test_adapterNav_unchangedAcrossPermissionlessMakePayment() public {
        bytes32 swapId = _buySwapViaAdapter(1_000e6);

        // Cross expiry without any oracle update — pure H-01 trigger.
        _advanceTime(DEFAULT_SWAP_TERM + 7_200);

        uint256 navBefore = adapter.realAssets();

        // Permissionless settle by a wallet with no relationship to the adapter or vault.
        _settleExternally(swapId);

        uint256 navAfter = adapter.realAssets();

        assertEq(navAfter, navBefore, "adapter NAV must be unchanged by permissionless settle");
    }

    /// @dev Same invariant under a long post-expiry delay — pre-fix this was the
    ///      worst case because the live oracle had drifted furthest from the stale
    ///      extrapolation.
    function test_adapterNav_unchangedAcrossPermissionlessMakePayment_longDelay() public {
        bytes32 swapId = _buySwapViaAdapter(1_000e6);

        _advanceTime(DEFAULT_SWAP_TERM + 7 days);

        uint256 navBefore = adapter.realAssets();
        _settleExternally(swapId);
        uint256 navAfter = adapter.realAssets();

        assertEq(navAfter, navBefore, "adapter NAV stable across long-delay settle");
    }

    /// @dev Mixed portfolio: one expired-unsettled swap (the settle target) and one
    ///      live swap. The invariant must hold for the aggregate NAV across both.
    function test_adapterNav_unchangedAcrossPermissionlessMakePayment_mixedPortfolio() public {
        // Open swap A (will be the settle target)
        bytes32 swapA = _buySwapViaAdapter(1_000e6);

        // Advance past A's expiry
        _advanceTime(DEFAULT_SWAP_TERM + 7_200);

        // Open swap B fresh (live, contributes via the active-swap MtM branch)
        bytes32 swapB = _buySwapViaAdapter(1_000e6);
        _advanceTime(1);
        // Reference swapB so it's not flagged as unused — swapB is held by the adapter
        // and contributes to realAssets() through the unsettled-swap MtM branch.
        swapB;

        uint256 navBefore = adapter.realAssets();
        _settleExternally(swapA);
        uint256 navAfter = adapter.realAssets();

        assertEq(navAfter, navBefore, "mixed portfolio: settling one swap must not move aggregate NAV");
    }

    /// @dev Settle-in-same-block is the actual Vault V2 attack sequence:
    ///        1. accrueInterest (cache totalAssets)
    ///        2. makePayment (would-be NAV mutation)
    ///        3. redeem at cached totalAssets
    ///      We don't have a vault accrueInterest cache in this mock setup, but we
    ///      can verify the load-bearing equality at the adapter NAV level.
    function test_adapterNav_unchanged_sameBlockMakePayment() public {
        bytes32 swapId = _buySwapViaAdapter(1_000e6);
        _advanceTime(DEFAULT_SWAP_TERM + 1);

        // All three observations in the same block: read NAV, settle, read NAV.
        uint256 navBefore = adapter.realAssets();
        _settleExternally(swapId);
        uint256 navAfter = adapter.realAssets();

        assertEq(navAfter, navBefore, "same-block: adapter NAV unchanged across settle");
    }

    /// @dev Invariant must also hold when a post-expiry snapshot already exists —
    ///      i.e. the `hasSnapshotAtOrAfter == true` branch of `getSwapNetAmount`,
    ///      which uses the existing snapshot bracket rather than the virtual one.
    function test_adapterNav_unchanged_withPostExpirySnapshot() public {
        bytes32 swapId = _buySwapViaAdapter(1_000e6);

        _advanceTime(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId); // write post-expiry snapshot
        _advanceTime(60);

        uint256 navBefore = adapter.realAssets();
        _settleExternally(swapId);
        uint256 navAfter = adapter.realAssets();

        assertEq(navAfter, navBefore, "stored-snapshot path: adapter NAV unchanged");
    }

    /// @dev Past the settlement grace window, with the only post-expiry snapshot still inside its
    ///      dedup window, the realized value must not depend on whether a permissionless
    ///      `updateMarketRateIndex` (which overwrites that snapshot) runs before `makePayment`. A
    ///      reference-rate transition at the snapshot separates the stored and refreshed brackets;
    ///      the control settles with the oracle down, on the stored snapshot, to show it.
    function test_adapterNav_unchanged_postGraceDedupWindowSnapshot() public {
        bytes32 swapId = _buySwapViaAdapter(100_000e6);

        _advanceTime(DEFAULT_SWAP_TERM + admin.settlementGracePeriodSec() + 1);
        (uint256 ci, ) = referenceRateOracle.getCumulativeIndex();
        referenceRateOracle.setCumulativeIndex(ci);
        referenceRateOracle.setValue(DEFAULT_REF_RATE * 10);
        swapCore.updateMarketRateIndex(fixedMarketId); // only post-expiry snapshot
        _advanceTime(11); // still inside its dedup window

        uint256 navBefore = adapter.realAssets();
        uint256 viewValue = swapCore.getBuyerSettlementValue(swapId);

        uint256 snap = vm.snapshotState();
        referenceRateOracle.setShouldRevert(true);
        _settleExternally(swapId);
        assertNotEq(swapCore.settlementPayouts(swapId), viewValue, "control: stored bracket pays differently");
        vm.revertToState(snap);

        snap = vm.snapshotState();
        swapCore.updateMarketRateIndex(fixedMarketId);
        assertEq(adapter.realAssets(), navBefore, "index update must not move adapter NAV");
        _settleExternally(swapId);
        assertEq(swapCore.settlementPayouts(swapId), viewValue, "update-then-settle must pay the view");
        vm.revertToState(snap);

        _settleExternally(swapId);
        assertEq(swapCore.settlementPayouts(swapId), viewValue, "settle must pay the view");
        assertEq(adapter.realAssets(), navBefore, "post-grace: adapter NAV unchanged across settle");
    }
}
