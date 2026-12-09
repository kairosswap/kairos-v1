// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @notice Verifies KairosMarketAdapter refuses to allocate into a "wiped" pool — one whose
///         collateral has been drained to the dead-share floor while LP shares remain
///         outstanding. SwapCore deliberately leaves floor-priced deposits open when no swaps
///         are active (for manual recovery), so the adapter must gate the automated path itself
///         (see KairosMarketAdapter.allocate).
///
///         The guard is a collateral/shares RATIO check, not `poolCollateral == 0`. That matters
///         because 1 wei of seeded collateral makes collateral nonzero yet mints ~1e6
///         floor-priced shares, leaving the pool at the floor — so a `== 0` check is trivially
///         bypassable. The dust-seed test below pins that down.
///
/// @dev The at-floor pool state is injected via vm.mockCall on getPoolMetrics rather than driven
///      through real settlement. Reaching the floor naturally in the default market is
///      impractical: with a 1-day term the max single-swap backing is ~baseRate·term/YEAR ≈
///      0.014% of collateral, so a near-total wipe would take thousands of settlements. Whether
///      a wipe *reaches* the floor is a SwapCore property; what this suite verifies is the
///      adapter's guard logic given pool metrics at the floor.
contract MarketAdapterWipedPoolGuardTest is BaseTest {
    MockVaultV2Factory public vaultFactory;
    MockVaultV2 public vault;
    KairosMarketAdapterFactory public adapterFactory;
    KairosMarketAdapter public adapter;

    address public vaultOwner;
    address public allocator;

    // Must match Utils.MIN_SHARE_PRICE / the constant mirrored in KairosMarketAdapter.
    uint256 internal constant MIN_SHARE_PRICE = 1e12;
    // WAD (1e18) is inherited from BaseTest.
    // A realistic dead-share count: 1,000,000e6 collateral first-supplied at WAD ⇒ ~1e12 shares.
    uint256 internal constant DEAD_SHARES = 1_000_000e6;

    function setUp() public override {
        super.setUp();

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");

        vaultFactory = new MockVaultV2Factory();
        vault = MockVaultV2(vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt1")));

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();

        adapterFactory = new KairosMarketAdapterFactory(address(swapCore));
        vm.prank(vaultOwner);
        adapter = KairosMarketAdapter(adapterFactory.createAdapter(address(vault), address(token), fixedMarketId));

        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));

        token.mint(address(vault), 100_000_000e6);
    }

    // ── Helpers ──────────────────────────────────────────────────────────────

    /// @notice Force getPoolMetrics(fixedMarketId) to report a given (shares, collateral) state.
    function _mockPoolMetrics(uint256 shares, uint256 collateral) internal {
        vm.mockCall(
            address(swapCore),
            abi.encodeWithSelector(swapCore.getPoolMetrics.selector, fixedMarketId),
            abi.encode(shares, collateral, uint256(0)) // lockedCollateral == 0 (idle)
        );
    }

    /// @dev Mirrors the adapter guard: SwapCore mints at the floor iff its truncated integer
    ///      price floor(collateral*WAD/shares) <= MIN_SHARE_PRICE, i.e. collateral*WAD <
    ///      shares*(MIN_SHARE_PRICE+1).
    function _atFloor(uint256 shares, uint256 collateral) internal pure returns (bool) {
        return shares > 0 && collateral * WAD < shares * (MIN_SHARE_PRICE + 1);
    }

    function _expectAllocateReverts() internal {
        vm.prank(allocator);
        vm.expectPartialRevert(KairosMarketAdapter.WipedPoolWithDeadShares.selector);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), 100_000e6);
    }

    // ── Tests ────────────────────────────────────────────────────────────────

    /// @notice Sanity: a healthy pool (share price well above the floor) accepts allocation.
    ///         Uses real state — proves the guard does not fire on normal pools.
    function test_allocate_succeedsOnHealthyPool() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);

        (uint256 shares, uint256 collateral, ) = _getPoolMetrics(fixedMarketId);
        assertFalse(_atFloor(shares, collateral), "precondition: healthy pool must not be at floor");

        uint256 sharesBefore = swapCore.getLpShares(fixedMarketId, address(adapter));
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), 100_000e6);
        assertGt(
            swapCore.getLpShares(fixedMarketId, address(adapter)),
            sharesBefore,
            "adapter should receive shares on a healthy pool"
        );
    }

    /// @notice A fully-wiped pool (zero collateral, shares outstanding) is refused.
    function test_allocate_revertsOnWipedPool() public {
        assertTrue(_atFloor(DEAD_SHARES, 0), "precondition: zero-collateral pool is at the floor");
        _mockPoolMetrics(DEAD_SHARES, 0);
        _expectAllocateReverts();
    }

    /// @notice The guard cannot be bypassed by seeding dust collateral. With collateral nonzero
    ///         but still at the floor, a `poolCollateral == 0` check would pass — the ratio guard
    ///         must still fire. Tests both a 1-wei seed and the exact floor boundary.
    function test_allocate_revertsWithDustCollateral() public {
        // 1-wei seed: also mints ~1e6 floor-priced shares, so the pool stays far below the floor.
        uint256 dustCollateral = 1;
        uint256 sharesAfterSeed = DEAD_SHARES + (dustCollateral * WAD) / MIN_SHARE_PRICE;
        assertGt(dustCollateral, 0, "dust makes collateral nonzero (a == 0 guard would pass here)");
        assertTrue(_atFloor(sharesAfterSeed, dustCollateral), "pool must still be at the floor after a dust seed");
        _mockPoolMetrics(sharesAfterSeed, dustCollateral);
        _expectAllocateReverts();

        // Exact floor boundary: collateral * WAD == shares * MIN_SHARE_PRICE (price == floor).
        uint256 boundaryCollateral = (DEAD_SHARES * MIN_SHARE_PRICE) / WAD; // = DEAD_SHARES / 1e6
        assertGt(boundaryCollateral, 0, "boundary collateral is nonzero");
        assertTrue(_atFloor(DEAD_SHARES, boundaryCollateral), "boundary: price exactly at floor");
        _mockPoolMetrics(DEAD_SHARES, boundaryCollateral);
        _expectAllocateReverts();
    }

    /// @notice The guard must catch the truncation band just above the rational boundary, where
    ///         `collateral*WAD > shares*MIN` (a naive `<=` guard would allow) yet SwapCore's
    ///         truncated integer price floor(collateral*WAD/shares) is still MIN_SHARE_PRICE, so
    ///         a deposit would mint at the floor. Regression for the truncation off-by-one.
    function test_allocate_revertsInTruncationBand() public {
        // shares = 2e18, collateral = 2e12 + 1:
        //   collateral*WAD            = 2e30 + 1e18
        //   shares*MIN_SHARE_PRICE    = 2e30                       (naive `<=` guard: NOT flagged)
        //   floor(collateral*WAD/shares) = floor(1e12 + 0.5) = 1e12 = MIN  (SwapCore mints at floor)
        uint256 shares = 2e18;
        uint256 collateral = 2e12 + 1;

        // A naive `collateral*WAD <= shares*MIN` check would let this through...
        assertGt(collateral * WAD, shares * MIN_SHARE_PRICE, "in the band above the rational boundary");
        // ...but SwapCore's truncated price is exactly the floor, so it must be refused.
        assertEq((collateral * WAD) / shares, MIN_SHARE_PRICE, "on-chain integer price is at the floor");
        assertTrue(_atFloor(shares, collateral), "corrected guard must flag the truncation band");

        _mockPoolMetrics(shares, collateral);
        _expectAllocateReverts();
    }

    /// @notice One unit of collateral above the floor boundary lifts the price off the floor and
    ///         the guard must NOT fire (no false positives). Verified at the metrics level.
    function test_guardBoundary_justAboveFloorIsNotFlagged() public pure {
        uint256 boundaryCollateral = (DEAD_SHARES * MIN_SHARE_PRICE) / WAD;
        // At the boundary it's flagged; one unit above it is not.
        assertTrue(_atFloor(DEAD_SHARES, boundaryCollateral), "at boundary: flagged");
        assertFalse(_atFloor(DEAD_SHARES, boundaryCollateral + 1), "just above boundary: not flagged");
    }
}
