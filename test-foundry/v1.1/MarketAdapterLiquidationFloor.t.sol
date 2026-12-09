// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/interfaces/Types.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title MarketAdapterLiquidationFloorTest
/// @notice `realAssets()` prices the LP position at getPoolSharePriceVirtualConservative —
///         min(fair, accrued-only) — so the reported NAV can never exceed the value an
///         immediately-executable pool-side liquidation leaves in the pool, beyond the
///         liquidator-reward carve-out (the documented slack of the floor).
///
///         The fair mark alone does NOT have this property: liquidatability is decided on
///         accrued payments only, while the fair mark's remaining leg is projected from the
///         base tenor oracle. When the reference rate has spiked (accrued loss past the
///         trigger) but the base oracle projects low forward rates, the fair mark credits a
///         projected recovery that `liquidateSwap` — which removes the entire pool backing —
///         will never let the pool collect. A vault pricing redemptions from that mark pays
///         fast redeemers out of idle cash against value the pending liquidation is about to
///         destroy, socializing the loss onto remaining shareholders.
contract MarketAdapterLiquidationFloorTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_900_000_000;
    uint256 internal constant ALLOC = 1_000_000e6;
    uint256 internal constant NOTIONAL = 10_000e6;
    // A quarter of the term elapses, then the reference rate is spiked 6x. The retroactive
    // cumulative-index projection puts the accrued floating obligation past the pool-side
    // trigger (accrued >= backing - reward), while three quarters of the term remain for the
    // projection leg to "recover" — the fair-mark inflation this suite pins.
    uint256 internal constant TIME_ELAPSED = uint256(DEFAULT_SWAP_TERM) / 4;
    uint256 internal constant RATE_MULTIPLIER = 6;

    MockVaultV2Factory internal vaultFactory;
    MockVaultV2 internal vault;
    KairosMarketAdapterFactory internal adapterFactory;
    KairosMarketAdapter internal adapter;

    address internal vaultOwner;
    address internal allocator;

    function setUp() public override {
        vm.warp(SETUP_TIME);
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

    function _poolBacking(bytes32 swapId) internal view returns (uint256 poolCollateralBacking) {
        (, , , , , , , , , , poolCollateralBacking, , , ) = swapCore.swapPositions(swapId);
    }

    function _swapMeta(bytes32 swapId) internal view returns (bool settled, uint256 entryTimestamp) {
        (, , settled, , , , , , entryTimestamp, , , , , ) = swapCore.swapPositions(swapId);
    }

    /// Pool-side-liquidatable state with an inflated fair mark: adapter is sole LP; the
    /// reference-rate spike drives the accrued floating obligation past the liquidation
    /// trigger (liquidation reads accrued payments only), and the crashed base tenor oracle
    /// makes the fair mark project a near-zero floating leg — a recovery the executable
    /// liquidation will never let the pool realize.
    function _enterPoolLiquidatableState() internal returns (bytes32 swapId, uint256 backing) {
        _allocateAdapter(ALLOC);
        // Season the seeded liquidity past the util-fee EMA window so the buy
        // prices at the seasoned utilization fee.
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
        swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        backing = _poolBacking(swapId);

        _advanceTimeAndIndex(TIME_ELAPSED);
        _setOracleRate(referenceRateOracle, DEFAULT_REF_RATE * int256(RATE_MULTIPLIER));
        swapCore.updateMarketRateIndex(fixedMarketId);
        _setOracleRate(baseSwapRateOracle, 0.0001e18);
    }

    // ── the floor property, end-to-end through the adapter ───────────────────

    function test_conservativeNav_respectsLiquidationFloor_fairMarkDoesNot() public {
        (bytes32 swapId, uint256 backing) = _enterPoolLiquidatableState();

        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, address(adapter));
        uint256 fairNav = Math.mulDiv(pos.shares, swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair), WAD);
        uint256 conservativeNav = adapter.realAssets();

        // The adapter's NAV is the conservative share price, end-to-end.
        assertEq(
            conservativeNav,
            Math.mulDiv(pos.shares, swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Conservative), WAD),
            "realAssets = shares x conservative price"
        );

        // Precondition for the whole exercise: the optimistic projection inflates the fair
        // mark above the accrued-only floor while the swap sits liquidatable. Require a
        // material gap (0.1 USDC) so this can't degenerate into a rounding-dust pass.
        assertGt(fairNav, conservativeNav + 0.1e6, "fair mark must materially exceed conservative NAV");

        uint256 reward = (backing * DEFAULT_LIQ_INCENTIVE) / WAD;
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId); // reverts E507 if the scenario failed to arm
        uint256 postNav = adapter.realAssets();

        // The exploit gap the conservative mark closes: pricing redemptions from the fair
        // mark pays out more than the pool is worth once the pending liquidation lands,
        // even crediting the redeemer the full liquidator reward.
        assertGt(fairNav, postNav + reward + 0.1e6, "fair mark overdraws the post-liquidation pool");

        // The floor: conservative NAV never exceeds the post-liquidation value plus the
        // liquidator-reward carve-out (plus share-price rounding dust).
        assertLe(conservativeNav, postNav + reward + 10, "conservative NAV bounded by liquidation floor");
    }

    // ── the memory (virtual-settlement) pricing path ──────────────────────────
    //
    // With an expired-unsettled swap at the queue head, computeVirtualSharePrice takes the
    // virtual-settlement walk and prices from memory buckets — a structurally distinct tail
    // from the storage path the test above exercises. PriceMode.AccruedOnly is not externally
    // exposed, so the min over two DISTINCT legs is pinned from both directions: a favorable
    // forward must bind conservative strictly below fair (accrued-only leg wins), and an
    // adverse forward must leave conservative exactly equal to fair (fair leg wins — this is
    // the direction that catches a min accidentally taken over two accrued-only legs, and it
    // proves projected losses still count).

    /// Path B state: one swap left expired-unsettled at the queue head (engages the walk), one
    /// active swap at half-life whose projection the base tenor oracle controls.
    function _enterPathBState() internal returns (bytes32 expiredId) {
        _allocateAdapter(ALLOC);
        expiredId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _advanceTimeAndIndex((uint256(DEFAULT_SWAP_TERM) * 3) / 4);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _advanceTimeAndIndex(uint256(DEFAULT_SWAP_TERM) / 2);

        // Guard the test's own validity: the head swap must actually be expired-unsettled,
        // otherwise the walk never engages and these tests silently degrade to the storage path.
        (bool settled, uint256 entryTs) = _swapMeta(expiredId);
        assertFalse(settled, "head swap must be unsettled");
        assertLe(entryTs + DEFAULT_SWAP_TERM, block.timestamp, "head swap must be expired");
    }

    function test_memoryPath_conservativeBindsBelowFair_onFavorableForward() public {
        _enterPathBState();

        // Near-zero forward floating: the active swap's remaining leg is a projected LP gain,
        // so the accrued-only leg must bind the min strictly (and materially) below fair.
        _setOracleRate(baseSwapRateOracle, 0.0001e18);
        uint256 fair = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);
        uint256 conservative = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Conservative);
        assertLt(conservative + 1e11, fair, "accrued-only leg must bind on the memory path");
    }

    function test_memoryPath_conservativeEqualsFair_onAdverseForward() public {
        _enterPathBState();

        // High forward floating: the active swap's remaining leg is a projected LP loss, so
        // the fair leg must bind — conservative and fair identical to the wei.
        _setOracleRate(baseSwapRateOracle, 0.5e18);
        assertEq(
            swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Conservative),
            swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair),
            "projected losses must remain in the conservative mark"
        );
    }
}
