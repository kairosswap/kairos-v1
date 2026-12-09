// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/lib/Errors.sol";
import "../../contracts/interfaces/Types.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title MarketAdapterUncappedNavTest
/// @notice `realAssets()` reports the UNCAPPED fair mark-to-market value (the adapter's NAV to
///         the parent vault), while the withdrawal path (`getLpValue` / `withdrawCollateral`)
///         stays profit-vest-capped. This removes the deposit-ordering dilution where a new
///         vault depositor minted against a temporarily capped NAV and captured pre-existing LP
///         profit at vest expiry.
///
///         The split is only safe because the forceDeallocate guard blocks a permissionless
///         exit while the cap binds — with NAV uncapped, a forced exit at the capped price
///         would book the un-vested surplus as a loss, and the guard stops an untrusted caller
///         from triggering it. These tests assert both halves.
contract MarketAdapterUncappedNavTest is BaseTest {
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

    function _withdraw(uint256 minOut, bool full) internal view returns (bytes memory) {
        return abi.encode(uint8(0), fixedMarketId, minOut, full);
    }

    /// Cap-binding state: adapter is first LP (entryPrice = WAD); co-LP present; an active swap
    /// keeps lockedCollateral > 0; lowering the BUY_FIXED reference rate lifts MtM above entry;
    /// only 1h elapses so the 12h vest window is still active.
    function _enterCapBindingState() internal {
        _allocateAdapter(ALLOC);
        _supplyCollateral(lp1, fixedMarketId, ALLOC);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.001e18);
        _advanceTime(1 hours);
        vm.roll(block.number + 1);
    }

    // ── core property: NAV is uncapped, withdrawal value is capped ────────────

    function test_realAssets_isUncappedFairMtm_whileVesting() public {
        _enterCapBindingState();

        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, address(adapter));
        uint256 virtualPrice = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Conservative);

        // realAssets == shares * conservative virtual share price (min of fair and accrued-only —
        // the adapter's NAV basis), with NO vest cap applied.
        assertEq(
            adapter.realAssets(),
            Math.mulDiv(pos.shares, virtualPrice, WAD),
            "realAssets must report uncapped virtual MTM"
        );

        // And it strictly exceeds the capped realizable value during a profitable vest.
        assertGt(
            adapter.realAssets(),
            adapter.valueInMarket(fixedMarketId),
            "NAV must exceed capped withdrawable while vesting"
        );
    }

    function test_withdrawalPath_staysCapped_whileVesting() public {
        _enterCapBindingState();

        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, address(adapter));
        // getLpValue (realizable / withdrawal value) is still floored at entryPrice.
        assertEq(
            adapter.valueInMarket(fixedMarketId),
            Math.mulDiv(pos.shares, pos.entryPrice, WAD),
            "withdrawal value must stay capped at entryPrice"
        );
    }

    function test_lastReportedAllocation_tracksUncapped_afterInteraction() public {
        _enterCapBindingState();

        // A re-marking interaction during the vest window (a sweep here; an allocate or deallocate
        // re-marks off its own fold) refreshes lastReportedAllocation to current NAV.
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(1)), 0);

        assertEq(adapter.lastReportedAllocation(), adapter.realAssets(), "allocation tracks uncapped NAV");
        assertGt(
            adapter.lastReportedAllocation(),
            adapter.valueInMarket(fixedMarketId),
            "reported allocation exceeds capped realizable while vesting"
        );
    }

    // ── the cap is on a clock: it lifts at vest expiry ────────────────────────

    function test_cap_liftsAfterVestExpiry() public {
        _enterCapBindingState();
        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, address(adapter));
        uint256 entryFlooredValue = Math.mulDiv(pos.shares, pos.entryPrice, WAD);

        _advanceTime(VEST); // total > 12h since the adapter's deposit; swap (24h term) still open
        vm.roll(block.number + 1);

        // Withdrawal value is no longer floored at entryPrice.
        assertGt(
            adapter.valueInMarket(fixedMarketId),
            entryFlooredValue,
            "cap lifts: realizable rises above the entry-floored value"
        );
        // realAssets stays uncapped (conservative virtual) MTM throughout.
        assertEq(
            adapter.realAssets(),
            Math.mulDiv(pos.shares, swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Conservative), WAD),
            "realAssets remains uncapped fair MTM"
        );
    }

    // ── safety coupling with the forceDeallocate guard ────────────────────────

    /// With NAV uncapped, the NAV-vs-realizable gap is only un-weaponizable because the
    /// forceDeallocate guard blocks the permissionless forced exit. Asserts the precondition
    /// (NAV > realizable) AND that an outsider cannot realize the gap. (This test cannot pass
    /// without the forceDeallocate cap-binding guard in the tree.)
    function test_uncappedNav_isSafe_becauseForceDeallocateBlocked() public {
        _enterCapBindingState();
        // Capture before arming expectRevert: an inlined view call as an argument would
        // otherwise be the call expectRevert watches.
        uint256 cappedRealizable = adapter.valueInMarket(fixedMarketId);
        assertGt(adapter.realAssets(), cappedRealizable, "precondition: NAV exceeds realizable");

        vm.prank(rando);
        vm.expectRevert(Errors.E420.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), cappedRealizable, rando);
    }

    /// A full allocator exit mid-vest realizes only the capped value — the un-vested surplus is
    /// forfeited and shows up as a loss versus the reported (uncapped) NAV. This is correct (an
    /// early exit genuinely forfeits it) and is why the allocator should not full-exit at a loss
    /// while the cap binds; the forceDeallocate guard prevents the untrusted version of this.
    function test_fullAllocatorExit_duringVest_realizesCappedBelowNav() public {
        _enterCapBindingState();
        uint256 reportedNav = adapter.realAssets(); // uncapped
        uint256 cappedRealizable = adapter.valueInMarket(fixedMarketId);
        assertGt(reportedNav, cappedRealizable, "precondition: NAV exceeds realizable");

        uint256 vaultBalBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), _withdraw(0, true), 0);
        uint256 received = token.balanceOf(address(vault)) - vaultBalBefore;

        assertApproxEqAbs(received, cappedRealizable, 2, "full exit realizes only the capped value");
        assertLt(received, reportedNav, "realized < reported NAV => forfeited surplus booked as loss");
        assertEq(adapter.realAssets(), 0, "position fully exited");
        assertEq(adapter.lastReportedAllocation(), 0, "allocation reset to 0");
    }
}
