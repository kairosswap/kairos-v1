// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapter.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title KairosBuyerAdapter — Cleanup Allocation Tests
/// @notice Cleanup actions (REMOVE_SETTLED, already-settled MAKE_PAYMENT / EARLY_EXIT,
///         CLAIM_ESCROW) report the outstanding cost basis: the vault's cap allocation is what
///         the allocator spent on swaps still tracked, untouched by mark drift and released only
///         when a swap is pruned. The adapter's report reads no oracle, which the broken-oracle
///         tests pin against the mock vault. Vault V2's deallocate() does not run accrueInterest(),
///         so allocator cleanup commits during a reference-oracle outage; forceDeallocate() reaches
///         accrueInterest() (every adapter's realAssets(), no try/catch) through its penalty
///         withdraw and waits for the oracle to recover.
contract BuyerAdapterStaleOracleTest is BaseTest {
    MockVaultV2Factory public vaultFactory;
    MockVaultV2 public vault;
    KairosBuyerAdapterFactory public adapterFactory;
    KairosBuyerAdapter public adapter;

    address public vaultOwner;
    address public allocator;

    function setUp() public override {
        super.setUp();

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");

        vaultFactory = new MockVaultV2Factory();
        address vaultAddr = vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt1"));
        vault = MockVaultV2(vaultAddr);

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();

        adapterFactory = new KairosBuyerAdapterFactory(address(swapCore));

        vm.prank(vaultOwner);
        address adapterAddr = adapterFactory.createAdapter(address(vault), address(token), 50, fixedMarketId);
        adapter = KairosBuyerAdapter(adapterAddr);

        vm.prank(vaultOwner);
        vault.addAdapter(adapterAddr);

        token.mint(address(vault), 10_000_000e6);
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);
    }

    // ── Helpers ───────────────────────────────────────────────────────────

    function _buySwapViaAdapter(uint256 notional) internal returns (bytes32) {
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional);
        bytes32[] memory ids = adapter.getSwapIdsInMarket(fixedMarketId);
        return ids[ids.length - 1];
    }

    /// @dev The vault's balance delta across the buy: the swap's tokensConsumed (cost basis).
    function _buyWithCost(uint256 notional) internal returns (bytes32 id, uint256 cost) {
        uint256 before = token.balanceOf(address(vault));
        id = _buySwapViaAdapter(notional);
        cost = before - token.balanceOf(address(vault));
    }

    function _settleExternally(bytes32 swapId) internal {
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);
    }

    /// @dev Creates the canonical two-swap scenario: swapA is settled, swapB is fresh
    ///      and unexpired. Unexpired swaps force _getFreshIndex() → oracle read in
    ///      getSwapNetAmount(), so breaking the oracle after this makes _realAssets() revert.
    function _setupSettledAndLiveSwaps() internal returns (bytes32 swapA, bytes32 swapB) {
        swapA = _buySwapViaAdapter(1000e6);

        // Mature and settle swapA
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleExternally(swapA);

        // Buy swapB fresh — it's unexpired, so getSwapNetAmount needs the oracle.
        // Advance 1s so getSwapNetAmount doesn't early-return on timeElapsed == 0.
        swapB = _buySwapViaAdapter(1000e6);
        _advanceTime(1);
    }

    // ── Sanity ────────────────────────────────────────────────────────────

    /// @notice Confirms _realAssets() reverts when an unexpired swap's oracle is broken.
    ///         Establishes the precondition for the broken-oracle cleanup tests below.
    function test_realAssets_revertsWithBrokenOracle() public {
        _setupSettledAndLiveSwaps();

        referenceRateOracle.setShouldRevert(true);

        vm.expectRevert();
        adapter.realAssets();
    }

    // ── The adapter's cleanup report needs no oracle (mock vault; see header) ──

    /// @notice REMOVE_SETTLED forwards and prunes with the reference oracle broken, as far as the
    ///         adapter is concerned: its report is the remaining cost basis, which needs no
    ///         valuation of the live swap. The mock vault does not accrue on deallocate.
    function test_removeSettled_adapterReportNeedsNoOracle() public {
        (bytes32 swapA, bytes32 swapB) = _setupSettledAndLiveSwaps();
        uint256 payout = swapCore.settlementPayouts(swapA);
        uint256 vaultBefore = token.balanceOf(address(vault));

        referenceRateOracle.setShouldRevert(true);

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), swapA), 0);

        assertEq(token.balanceOf(address(vault)) - vaultBefore, payout, "payout forwarded");
        bytes32[] memory remaining = adapter.getSwapIdsInMarket(fixedMarketId);
        assertEq(remaining.length, 1, "only swapB remains");
        assertEq(remaining[0], swapB, "swapB still tracked");
        assertEq(adapter.lastReportedAllocation(), adapter.totalCostBasis(), "allocation is the remaining cost");
    }

    /// @notice ACTION_MAKE_PAYMENT on an externally-settled swap: same adapter-level property.
    function test_alreadySettled_makePayment_adapterReportNeedsNoOracle() public {
        (bytes32 swapA, ) = _setupSettledAndLiveSwaps();
        uint256 payout = swapCore.settlementPayouts(swapA);
        uint256 vaultBefore = token.balanceOf(address(vault));

        referenceRateOracle.setShouldRevert(true);

        vm.prank(allocator);
        vault.makePayment(address(adapter), swapA);

        assertEq(token.balanceOf(address(vault)) - vaultBefore, payout, "payout forwarded");
        assertEq(adapter.getSwapIdsInMarket(fixedMarketId).length, 1, "swapA pruned");
    }

    /// @notice ACTION_EARLY_EXIT against an already-settled swap short-circuits with
    ///         EarlyExitOnSettledSwap before _realAssets() runs, so a broken oracle is
    ///         not what reverts here. Callers retrieve proceeds via ACTION_MAKE_PAYMENT —
    ///         the makePayment-side oracle-propagation property is covered by
    ///         test_alreadySettled_makePayment_revertsWithBrokenOracle above.
    function test_alreadySettled_earlyExit_revertsOnSettledSwap() public {
        (bytes32 swapA, ) = _setupSettledAndLiveSwaps();

        referenceRateOracle.setShouldRevert(true);

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.EarlyExitOnSettledSwap.selector);
        vault.exitSwapEarly(address(adapter), swapA, 0);
    }

    // ── Cap accounting stays correct when other swaps remain ─────────────

    /// @notice A profitable externally-settled swap pays out more than it cost while another
    ///         live swap is still tracked. Forwarding the payout releases swapA's cost and leaves
    ///         exactly swapB's cost allocated: the payout size does not touch the allocation.
    function test_alreadySettled_makePayment_keepsAllocationInSyncWhenOtherSwapsTracked() public {
        (bytes32 swapA, uint256 costA) = _buyWithCost(1000e6);
        assertEq(adapter.lastReportedAllocation(), costA, "allocation is swapA's cost");

        // Spike the reference rate so swapA's settlement payout exceeds its cost.
        referenceRateOracle.setValue(0.20e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        _settleExternally(swapA);
        uint256 payout = swapCore.settlementPayouts(swapA);
        assertGt(payout, costA, "test precondition: payout must exceed swapA's cost");

        (bytes32 swapB, uint256 costB) = _buyWithCost(1000e6);
        _advanceTime(1);
        assertEq(adapter.lastReportedAllocation(), costA + costB, "both swaps' cost allocated");

        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.makePayment(address(adapter), swapA);

        assertEq(token.balanceOf(address(vault)), vaultBalanceBefore + payout, "payout forwarded to vault");
        bytes32[] memory remaining = adapter.getSwapIdsInMarket(fixedMarketId);
        assertEq(remaining.length, 1, "only swapB remains");
        assertEq(remaining[0], swapB, "swapB still tracked");
        assertEq(adapter.lastReportedAllocation(), costB, "allocation is swapB's cost");
        assertEq(adapter.totalCostBasis(), costB, "cost basis mirrors the allocation");
    }

    /// @notice A rate move changes swapB's mark but not what it cost, so REMOVE_SETTLED leaves the
    ///         allocation at swapB's cost: caps limit spending, not a value that falls with losses.
    function test_removeSettled_allocationIgnoresMarkDrift() public {
        (bytes32 swapA, uint256 costA) = _buyWithCost(1000e6);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleExternally(swapA);
        (, uint256 costB) = _buyWithCost(1000e6);
        _advanceTime(1);
        assertEq(adapter.lastReportedAllocation(), costA + costB);
        uint256 markBefore = adapter.realAssets();

        referenceRateOracle.setValue(0.15e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 4);
        assertTrue(adapter.realAssets() != markBefore, "test precondition: the mark moved");

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), swapA), 0);

        assertEq(adapter.lastReportedAllocation(), costB, "allocation is swapB's cost, not its mark");
    }

    /// @notice Healthy-oracle path: forwarding an externally-settled swap's payout when
    ///         no other swaps remain leaves the adapter empty and the tab at zero.
    function test_alreadySettled_makePayment_zerosAllocationWhenLastSwap() public {
        bytes32 swapA = _buySwapViaAdapter(1000e6);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleExternally(swapA);

        uint256 payout = swapCore.settlementPayouts(swapA);
        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.makePayment(address(adapter), swapA);

        assertEq(token.balanceOf(address(vault)), vaultBalanceBefore + payout, "payout forwarded");
        assertEq(adapter.getSwapIdsInMarket(fixedMarketId).length, 0, "no swaps tracked");
        assertEq(adapter.lastReportedAllocation(), 0, "tab zero with no remaining exposure");
        assertEq(adapter.realAssets(), 0, "realAssets zero");
    }
}
