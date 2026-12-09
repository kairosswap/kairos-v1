// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title H-01 invariant on the LP-adapter side
/// @notice Mirror of `H01AdapterNavInvariant.t.sol` for the LP route:
///         `KairosMarketAdapter._realAssets()` → `swapCore.getVirtualSharePrice(id, Fair)`
///                                          → `VirtualShareLib.computeVirtualSharePrice()`
///         Two distinct H-01 fix sites live in `computeVirtualSharePrice`
///         (the expired-swap loop and the no-expired-swaps path). This contract
///         exercises both end-to-end and asserts
///         the literal H-01 invariant: LP adapter NAV is unchanged across a
///         permissionless `makePayment` on a swap that backs the LP pool.
contract H01LpAdapterNavInvariantTest is BaseTest {
    MockVaultV2Factory public vaultFactory;
    MockVaultV2 public vault;
    KairosMarketAdapterFactory public adapterFactory;
    KairosMarketAdapter public adapter;

    address public vaultOwner;
    address public allocator;
    address public attacker;

    uint256 internal constant SUPPLY_AMOUNT = 5_000_000e6;
    uint256 internal constant BUYER_NOTIONAL = 100_000e6;

    function setUp() public override {
        super.setUp();

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");
        attacker = makeAddr("attacker");

        vaultFactory = new MockVaultV2Factory();
        address vaultAddr = vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("h01-lp-nav"));
        vault = MockVaultV2(vaultAddr);

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();

        adapterFactory = new KairosMarketAdapterFactory(address(swapCore));

        vm.prank(vaultOwner);
        address adapterAddr = adapterFactory.createAdapter(
            address(vault), address(token), fixedMarketId
        );
        adapter = KairosMarketAdapter(adapterAddr);

        vm.prank(vaultOwner);
        vault.addAdapter(adapterAddr);

        // Seed the vault with assets so it can allocate into the LP adapter.
        token.mint(address(vault), 10_000_000e6);
    }

    // ── Helpers ────────────────────────────────────────────────────────────

    /// @dev Vault supplies `assets` of LP collateral via the market adapter.
    function _supplyViaAdapter(uint256 assets) internal {
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), assets);
    }

    /// @dev Open a buyer swap against the LP pool so the adapter's NAV becomes
    ///      sensitive to swap settlement (otherwise `getPoolSharePriceVirtual`
    ///      just reports the unencumbered pool value and the H-01 surface is moot).
    function _buyerOpensSwap(uint256 notional) internal returns (bytes32 swapId) {
        return _buySwap(buyer1, fixedMarketId, notional);
    }

    function _settleByAttacker(bytes32 swapId) internal {
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        vm.prank(attacker);
        swapCore.makePayment(ids);
    }

    // ── Invariants ─────────────────────────────────────────────────────────

    /// @dev Standard H-01 trigger: expired-unsettled swap, no post-expiry snapshot.
    ///      Exercises `computeVirtualSharePrice`'s expired-swap loop branch
    ///      (Utils.sol:1612 — virtual interpolation when bucket expiry has no
    ///      post-snapshot bracket).
    function test_lpAdapterNav_unchangedAcrossPermissionlessMakePayment() public {
        _supplyViaAdapter(SUPPLY_AMOUNT);
        bytes32 swapId = _buyerOpensSwap(BUYER_NOTIONAL);

        _advanceTime(DEFAULT_SWAP_TERM + 7_200);

        uint256 navBefore = adapter.realAssets();
        _settleByAttacker(swapId);
        uint256 navAfter = adapter.realAssets();

        assertEq(navAfter, navBefore, "LP adapter NAV must be unchanged by permissionless settle");
    }

    /// @dev Long post-expiry delay — pre-fix this was where the linear
    ///      extrapolation in `getIndexAt` diverged furthest from settle's
    ///      `update() + getIndexAt(expiry)`.
    function test_lpAdapterNav_unchangedAcrossPermissionlessMakePayment_longDelay() public {
        _supplyViaAdapter(SUPPLY_AMOUNT);
        bytes32 swapId = _buyerOpensSwap(BUYER_NOTIONAL);

        _advanceTime(DEFAULT_SWAP_TERM + 7 days);

        uint256 navBefore = adapter.realAssets();
        _settleByAttacker(swapId);
        uint256 navAfter = adapter.realAssets();

        assertEq(navAfter, navBefore, "long-delay: LP adapter NAV stable across settle");
    }

    /// @dev Same-block read-then-settle — the actual Vault V2 cache attack
    ///      timing. The mock vault doesn't cache totalAssets, but at the adapter
    ///      NAV layer the load-bearing invariant is whether `_realAssets()` shifts
    ///      between adjacent reads — and it must not.
    function test_lpAdapterNav_unchanged_sameBlockMakePayment() public {
        _supplyViaAdapter(SUPPLY_AMOUNT);
        bytes32 swapId = _buyerOpensSwap(BUYER_NOTIONAL);
        _advanceTime(DEFAULT_SWAP_TERM + 1);

        uint256 navBefore = adapter.realAssets();
        _settleByAttacker(swapId);
        uint256 navAfter = adapter.realAssets();

        assertEq(navAfter, navBefore, "same-block: LP adapter NAV unchanged across settle");
    }

    /// @dev Stored post-expiry snapshot path — uses the `hasSnapshotAtOrAfter == true`
    ///      branch in `computeVirtualSharePrice`. Must hold here too.
    function test_lpAdapterNav_unchanged_withPostExpirySnapshot() public {
        _supplyViaAdapter(SUPPLY_AMOUNT);
        bytes32 swapId = _buyerOpensSwap(BUYER_NOTIONAL);

        _advanceTime(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId); // write post-expiry snapshot
        _advanceTime(60);

        uint256 navBefore = adapter.realAssets();
        _settleByAttacker(swapId);
        uint256 navAfter = adapter.realAssets();

        assertEq(navAfter, navBefore, "stored-snapshot path: LP NAV unchanged");
    }

    /// @dev Multiple expired swaps in the LP pool. Exercises the loop in
    ///      `computeVirtualSharePrice` where `getIndexAtVirtual` is called once
    ///      per expired swap.
    function test_lpAdapterNav_unchanged_multipleExpiredSwaps() public {
        _supplyViaAdapter(SUPPLY_AMOUNT);
        bytes32 swapA = _buyerOpensSwap(BUYER_NOTIONAL);
        // Spread the two buys across separate timestamps so they occupy distinct
        // buckets and exercise per-swap virtual interpolation independently.
        _advanceTime(DEFAULT_BUCKET_INTERVAL);
        bytes32 swapB = _buyerOpensSwap(BUYER_NOTIONAL);

        _advanceTime(DEFAULT_SWAP_TERM + 7_200);

        uint256 navBefore = adapter.realAssets();
        _settleByAttacker(swapA);
        uint256 navMid = adapter.realAssets();
        _settleByAttacker(swapB);
        uint256 navAfter = adapter.realAssets();

        // The invariant must hold at every step — settling A must not move NAV,
        // and settling B (with A already settled) must not move NAV either.
        assertEq(navMid, navBefore, "settling first expired swap must not move NAV");
        assertEq(navAfter, navMid, "settling second expired swap must not move NAV");
    }

    /// @dev Past the settlement grace window, with the only post-expiry snapshot still inside its
    ///      dedup window, the realized value must not depend on whether a permissionless
    ///      `updateMarketRateIndex` (which overwrites that snapshot) runs before `makePayment`. A
    ///      reference-rate transition at the snapshot separates the stored and refreshed brackets;
    ///      the control settles with the oracle down, on the stored snapshot, to show it.
    function test_lpAdapterNav_unchanged_postGraceDedupWindowSnapshot() public {
        _supplyViaAdapter(SUPPLY_AMOUNT);
        bytes32 swapId = _buyerOpensSwap(BUYER_NOTIONAL);

        _advanceTime(DEFAULT_SWAP_TERM + admin.settlementGracePeriodSec() + 1);
        (uint256 ci, ) = referenceRateOracle.getCumulativeIndex();
        referenceRateOracle.setCumulativeIndex(ci);
        referenceRateOracle.setValue(DEFAULT_REF_RATE * 10);
        swapCore.updateMarketRateIndex(fixedMarketId); // only post-expiry snapshot
        _advanceTime(11); // still inside its dedup window

        uint256 navBefore = adapter.realAssets();

        uint256 snap = vm.snapshotState();
        referenceRateOracle.setShouldRevert(true);
        _settleByAttacker(swapId);
        assertNotEq(adapter.realAssets(), navBefore, "control: stored bracket settles differently");
        vm.revertToState(snap);

        snap = vm.snapshotState();
        swapCore.updateMarketRateIndex(fixedMarketId);
        assertEq(adapter.realAssets(), navBefore, "index update must not move LP adapter NAV");
        _settleByAttacker(swapId);
        assertEq(adapter.realAssets(), navBefore, "update-then-settle must not move LP adapter NAV");
        vm.revertToState(snap);

        _settleByAttacker(swapId);
        assertEq(adapter.realAssets(), navBefore, "post-grace: LP adapter NAV unchanged across settle");
    }
}
