// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { BucketBoundsLib } from "../../contracts/lib/BucketBoundsLib.sol";
import { VirtualShareLib } from "../../contracts/lib/VirtualShareLib.sol";
import { Utils } from "../../contracts/lib/Utils.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title MarketAdapterDustHatchTest
/// @notice Dust swaps cannot close the permissionless vault exit. A dust bucket (both sides under
///         totalCollateral / BucketBoundsLib.DUST_BUCKET_DIVISOR) is priced at its full collateral
///         bracket, so the exact mark the book is reported at can sit the whole width — a few token
///         units per swap — above the burn basis, against a leak allowance of 1 ppm of the exit.
///         The leak check leaves that width out: the exit forfeits at most its slice of the discount
///         every burn takes, and forceDeallocate stays open.
contract MarketAdapterDustHatchTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_800_000_000;
    uint256 internal constant EXIT = 100_000e6;

    MockVaultV2 internal vault;
    KairosMarketAdapter internal adapter;
    address internal vaultOwner = makeAddr("dustVaultOwner");
    address internal allocator = makeAddr("dustAllocator");
    address internal rando = makeAddr("dustRando");

    function setUp() public override {
        vm.warp(SETUP_TIME);
        vm.roll(1);
        super.setUp();
        MockVaultV2Factory vf = new MockVaultV2Factory();
        vault = MockVaultV2(vf.createVaultV2(vaultOwner, address(token), bytes32("dust")));
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();
        KairosMarketAdapterFactory af = new KairosMarketAdapterFactory(address(swapCore));
        token.mint(address(vault), 10_000_000e6);
        vm.prank(vaultOwner);
        adapter = KairosMarketAdapter(af.createAdapter(address(vault), address(token), fixedMarketId));
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));
    }

    /// Vault at half the pool, four dust swaps in four windows: twice what closed the exit when the
    /// dust width was charged as spread.
    function test_dustSwapsLeaveTheForcedExitOpenAtHalfThePool() public {
        _run(1_000_000e6, 1_000_000e6, 13_000e6, 4);
    }

    /// Vault at a quarter of the pool, where a single dust swap used to close it.
    function test_dustSwapsLeaveTheForcedExitOpenAtAQuarterOfThePool() public {
        _run(3_000_000e6, 1_000_000e6, 20_000e6, 3);
    }

    /// The fold's other consumer, the allocation the vault checks its caps against, must not
    /// under-state the reported mark, so the dust width the leak check leaves out is added back there.
    function test_allocateAndDeallocateOnADustBookReportAtOrAboveTheReportedMark() public {
        vm.prank(vaultOwner);
        vault.setTrackAllocations(true);
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), 1_000_000e6);
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(block.timestamp + 12 hours + 1); // seasons the deposit so the swaps price as dust
        for (uint256 i = 0; i < 4; i++) {
            if (i > 0) vm.warp(block.timestamp + DEFAULT_BUCKET_INTERVAL + 1);
            _buySwap(makeAddr(string(abi.encodePacked("dustAlloc", i))), fixedMarketId, 13_000e6);
        }
        (, uint256 totalCollateral,) = swapCore.getPoolMetrics(fixedMarketId);
        (, uint256 occupied) = _dustWidth(totalCollateral / BucketBoundsLib.DUST_BUCKET_DIVISOR);
        assertEq(occupied, 4, "a dust-only book");

        bytes32 id = adapter.adapterId();
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), 10_000e6);
        uint256 exact = adapter.realAssets();
        uint256 shares = swapCore.getLpShares(fixedMarketId, address(adapter));
        // Positive control: a dust-only book carries no spread, so the burn basis alone is the
        // spread-only bound, and it sits under the mark by the position's slice of the dust width.
        assertLt(Math.mulDiv(shares, swapCore.getPoolBurnPrice(fixedMarketId), WAD), exact, "spread-only bound under-states");
        assertGe(vault.allocation(id), exact, "allocate: never below the mark");
        assertEq(vault.allocation(id), adapter.lastReportedAllocation(), "vault and adapter agree");

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(allocator);
        vault.deallocate(address(adapter), _withdrawData(), 10_000e6);
        assertGe(vault.allocation(id), adapter.realAssets(), "deallocate: never below the mark");
    }

    function _run(uint256 coLp, uint256 vaultAmt, uint256 dustNotional, uint256 dustCount) internal {
        _supplyCollateral(lp1, fixedMarketId, coLp);
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), vaultAmt);
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 12 hours + 1); // past the profit-vest window

        for (uint256 i = 0; i < dustCount; i++) {
            if (i > 0) vm.warp(block.timestamp + DEFAULT_BUCKET_INTERVAL + 1); // one bucket per swap
            _buySwap(makeAddr(string(abi.encodePacked("dust", i))), fixedMarketId, dustNotional);
        }

        // Positive control: every swap landed on the dust route (both sides under the dust cap).
        (uint256 totalShares, uint256 totalCollateral,) = swapCore.getPoolMetrics(fixedMarketId);
        (uint256 width, uint256 occupied) = _dustWidth(totalCollateral / BucketBoundsLib.DUST_BUCKET_DIVISOR);
        assertEq(occupied, dustCount, "one dust bucket per swap");

        // Positive control: valued at the exact reported mark the exit forfeits more than the 1 ppm
        // allowance, so what the check now ignores is the dust width, not rounding...
        uint256 sharesBefore = swapCore.getLpShares(fixedMarketId, address(adapter));
        (uint256 leak, uint256 sharesBurned) = _reportedMarkLeak();
        assertGt(leak * VirtualShareLib.MAX_WITHDRAW_ROUNDING_LEAK_DENOM, EXIT, "reported-mark leak above 1 ppm");
        // ...and the forfeit is bounded by the burned slice of that width: the discount every burn takes.
        // + 4: one unit of floor rounding in each of the four quantities the leak is built from (the
        // two held values, the burned slice of the width, the exit itself).
        assertLe(leak, Math.mulDiv(width, sharesBurned, totalShares) + 4, "forfeit beyond the dust discount");

        // Mock fidelity: the completed forced exit reaches the penalty withdraw's interest accrual,
        // and a cold accrual (its own transaction, as under --isolate) walks the adapters.
        bool cold = !vault.accruedThisTx();
        uint256 accruals = vault.accrualCalls();
        uint256 walks = vault.accrualWalks();
        vm.prank(rando);
        vault.forceDeallocate(address(adapter), _withdrawData(), EXIT, rando);
        assertEq(
            swapCore.getLpShares(fixedMarketId, address(adapter)),
            sharesBefore - sharesBurned,
            "forced exit burns what the allocator exit burns"
        );
        assertEq(vault.accrualCalls(), accruals + 1, "forceDeallocate accrues through its penalty withdraw");
        if (cold) assertEq(vault.accrualWalks(), walks + 1, "a cold accrual walks the adapters");
    }

    /// Posted collateral summed over the occupied buckets, each asserted under the dust cap.
    function _dustWidth(uint256 dustCap) internal view returns (uint256 width, uint256 occupied) {
        uint256 total = uint256(DEFAULT_NUM_BUCKETS) * Utils.NUM_RATE_BANDS;
        for (uint256 id = 0; id < total; id++) {
            Types.Bucket memory b = _bucketAt(fixedMarketId, id);
            if (b.lpNotional == 0) continue;
            assertLe(b.totalBuyerCollateral, dustCap, "buyer collateral above the dust cap");
            assertLe(b.totalPoolBacking, dustCap, "pool backing above the dust cap");
            width += b.totalBuyerCollateral + b.totalPoolBacking;
            occupied++;
        }
    }

    /// The exit's forfeit valued at the exact reported mark (getVirtualSharePrice(Conservative)):
    /// the position's value before, less the amount paid and the value after, around an allocator
    /// exit that is rolled back.
    function _reportedMarkLeak() internal returns (uint256 leak, uint256 sharesBurned) {
        uint256 snap = vm.snapshotState();
        uint256 before = swapCore.getLpShares(fixedMarketId, address(adapter));
        uint256 heldBefore = before * _reportedPrice() / WAD;
        vm.prank(allocator);
        vault.deallocate(address(adapter), _withdrawData(), EXIT);
        uint256 remaining = swapCore.getLpShares(fixedMarketId, address(adapter));
        uint256 heldAfter = remaining * _reportedPrice() / WAD;
        sharesBurned = before - remaining;
        leak = heldBefore > EXIT + heldAfter ? heldBefore - EXIT - heldAfter : 0;
        require(vm.revertToState(snap), "revert");
    }

    function _reportedPrice() internal view returns (uint256) {
        return swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Conservative);
    }

    function _withdrawData() internal view returns (bytes memory) {
        return abi.encode(uint8(0), fixedMarketId, uint256(0), false);
    }
}
