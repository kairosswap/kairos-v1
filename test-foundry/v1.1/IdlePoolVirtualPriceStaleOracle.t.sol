// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/lib/Errors.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title IdlePoolVirtualPriceStaleOracleTest
/// @notice getPoolSharePriceVirtual — and therefore the Morpho LP adapter's NAV/deallocate
///         paths that read through it — must price an idle pool the oracle-free way
///         (totalCollateral/totalShares, floored). An idle pool has no locked collateral, so
///         no unsettled swaps and no MtM exposure exist; the share price does not depend on the
///         reference oracle. Pricing it through the oracle needlessly coupled NAV reads and
///         allocator-driven exits to oracle liveness: during an outage the adapter's withdrawal
///         succeeded but the closing _realAssets() NAV read reverted, rolling back the exit.
///
///         Deposits stay deliberately fail-closed: supplyCollateral keeps its oracle read (and
///         the E728 MIN_INDEX dilution guard). A deposit can wait for the oracle; an exit and a
///         NAV read cannot. The companion withdraw/getLpValue bypass lives in
///         LpOpsIdlePoolStaleOracleTest.
contract IdlePoolVirtualPriceStaleOracleTest is BaseTest {
    MockVaultV2Factory internal vaultFactory;
    MockVaultV2 internal vault;
    KairosMarketAdapterFactory internal adapterFactory;
    KairosMarketAdapter internal adapter;

    address internal vaultOwner;
    address internal allocator;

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

        token.mint(address(vault), 10_000_000e6);
    }

    function _pool() internal view returns (uint256 totalShares, uint256 totalCollateral, uint256 locked) {
        return _getPoolMetrics(fixedMarketId);
    }

    /// @dev Oracle-free idle share price = totalCollateral/totalShares. The MIN_SHARE_PRICE floor
    ///      (1e12) is far below the ~1.0 prices these scenarios produce, so it never binds here.
    function _idleRatioPrice() internal view returns (uint256) {
        (uint256 totalShares, uint256 totalCollateral, ) = _pool();
        return Math.mulDiv(totalCollateral, WAD, totalShares);
    }

    /// @dev Allocate as sole LP, then open + settle one swap so the pool returns to idle
    ///      (lockedCollateral == 0) with a settled entry left in the expiry queue and a share
    ///      price perturbed away from WAD by accrued fees. Clears the deposit lock and lets the
    ///      profit-vest window (12h) expire so withdrawals are uncapped.
    function _setupSoleLpIdle(uint256 supplyAmount, uint256 notional) internal {
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), supplyAmount);

        bytes32 swapId = _buySwap(buyer1, fixedMarketId, notional);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1); // 24h > 12h vest window
        _settleSwap(swapId);

        vm.roll(block.number + 1); // clear the 1-block deposit lock
    }

    // ── getPoolSharePriceVirtual ────────────────────────────────────────

    function test_virtualPrice_idleNoSwaps_oracleReverts_returnsRatio() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);

        (, , uint256 locked) = _pool();
        assertEq(locked, 0, "setup: pool should be idle");
        uint256 expected = _idleRatioPrice(); // == WAD for a fresh deposit

        referenceRateOracle.setShouldRevert(true);

        // Before the fix this reverted (getFreshIndex -> oracle revert) before reaching the
        // empty-bucket fallback that would have returned this exact value.
        assertEq(
            swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair),
            expected,
            "virtual price must skip the oracle for an idle pool"
        );
    }

    function test_virtualPrice_idleAfterSettlement_oracleReverts_returnsRatio() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        (, , uint256 locked) = _pool();
        assertEq(locked, 0, "setup: pool should be idle after settlement");
        uint256 expected = _idleRatioPrice();
        assertGt(expected, WAD, "LP accrued fees, so price should be above 1.0");

        referenceRateOracle.setShouldRevert(true);

        // The short-circuit fires even with a (settled) entry still in the expiry queue.
        assertEq(
            swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair),
            expected,
            "virtual price stays oracle-free with a settled entry in the queue"
        );
    }

    function test_virtualPrice_idle_matchesOraclePath_whenHealthy() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        (, , uint256 locked) = _pool();
        assertEq(locked, 0, "setup: pool should be idle");

        // Behavior-preserving: with a healthy oracle, getPoolSharePrice still reads it, and the
        // idle bypass must return the identical value to the wei. This is the equivalence that
        // makes skipping the oracle safe — it removes a revert path, not a priced value.
        assertEq(
            swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair),
            swapCore.getPoolSharePrice(fixedMarketId),
            "idle bypass must equal the oracle-priced result"
        );
        assertEq(swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair), _idleRatioPrice(), "and the simple ratio");
    }

    function test_virtualPrice_activePool_oracleReverts_stillReverts() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _buySwap(buyer1, fixedMarketId, 100_000e6);

        (, , uint256 locked) = _pool();
        assertGt(locked, 0, "setup: pool should have an active swap");

        referenceRateOracle.setShouldRevert(true);

        // With locked collateral the share price genuinely needs the oracle, so the bypass is
        // correctly scoped to idle pools only.
        vm.expectRevert("Oracle reverted");
        swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);
    }

    // ── getPoolSharePrice (non-virtual) ─────────────────────────────────

    function test_sharePrice_idle_oracleReverts_returnsRatio() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        (, , uint256 locked) = _pool();
        assertEq(locked, 0, "setup: pool should be idle after settlement");
        uint256 expected = _idleRatioPrice();

        referenceRateOracle.setShouldRevert(true);

        assertEq(
            swapCore.getPoolSharePrice(fixedMarketId),
            expected,
            "non-virtual share price must skip the oracle for an idle pool"
        );
    }

    function test_sharePrice_activePool_oracleReverts_stillReverts() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _buySwap(buyer1, fixedMarketId, 100_000e6);

        (, , uint256 locked) = _pool();
        assertGt(locked, 0, "setup: pool should have an active swap");

        referenceRateOracle.setShouldRevert(true);

        vm.expectRevert("Oracle reverted");
        swapCore.getPoolSharePrice(fixedMarketId);
    }

    // ── Morpho LP adapter (KairosMarketAdapter) ─────────────────────────

    function test_adapterRealAssets_idle_oracleReverts_returnsRatio() public {
        _setupSoleLpIdle(500_000e6, 100_000e6);

        (, , uint256 locked) = _pool();
        assertEq(locked, 0, "setup: pool should be idle");
        uint256 adapterShares = swapCore.getLpShares(fixedMarketId, address(adapter));
        uint256 expected = Math.mulDiv(adapterShares, _idleRatioPrice(), WAD);

        referenceRateOracle.setShouldRevert(true);

        assertEq(adapter.realAssets(), expected, "adapter NAV must read through during an oracle outage");
    }

    function test_adapterDeallocate_idle_oracleReverts_succeeds() public {
        _setupSoleLpIdle(500_000e6, 100_000e6);

        // Idle share price is oracle-independent; read it from pool state (getPoolSharePrice
        // would itself revert during the outage we trigger below).
        uint256 sharePrice = _idleRatioPrice();
        uint256 adapterShares = swapCore.getLpShares(fixedMarketId, address(adapter));
        uint256 fullValue = Math.mulDiv(adapterShares, sharePrice, WAD);

        // Two shares' headroom keeps Ceil-rounded share burn strictly below totalShares, so the
        // sole-LP exact-amount override never fires (see MarketAdapterExactAmountTest).
        uint256 oneShareWorth = (sharePrice + WAD - 1) / WAD;
        uint256 amount = fullValue - 2 * oneShareWorth;

        referenceRateOracle.setShouldRevert(true);

        uint256 vaultBalBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        // Before the fix this rolled back at the closing _allocationDelta(_realAssets()) ->
        // getPoolSharePriceVirtual -> oracle revert, even though withdrawCollateral succeeds.
        vault.deallocate(address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), false), amount);
        uint256 received = token.balanceOf(address(vault)) - vaultBalBefore;

        assertEq(received, amount, "vault must receive the requested amount during an oracle outage");
        assertEq(token.balanceOf(address(adapter)), 0, "no surplus stranded on adapter");
    }

    // ── Deposits remain deliberately fail-closed ────────────────────────

    function test_supplyCollateral_idle_oracleReverts_stillReverts() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        vm.roll(block.number + 1);

        (, , uint256 locked) = _pool();
        assertEq(locked, 0, "setup: pool should be idle");

        referenceRateOracle.setShouldRevert(true);

        // supplyCollateral intentionally keeps its oracle read (E728 dilution guard); a deposit
        // can wait for the oracle, so we do not extend the idle bypass to it.
        _mintAndApprove(lp2, 100_000e6);
        vm.prank(lp2);
        vm.expectRevert("Oracle reverted");
        swapCore.supplyCollateral(fixedMarketId, 100_000e6, lp2, 0);
    }
}
