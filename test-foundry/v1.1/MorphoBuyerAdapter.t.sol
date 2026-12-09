// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapter.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapterFactory.sol";
import "../../contracts/lib/Errors.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

contract MorphoBuyerAdapterTest is BaseTest {
    using stdStorage for StdStorage;

    MockVaultV2Factory public vaultFactory;
    MockVaultV2 public vault;
    KairosBuyerAdapterFactory public adapterFactory;
    KairosBuyerAdapter public adapter; // scoped to fixedMarketId

    // High-leverage Cumulative market pair for the pool-liquidation tests.
    // The monotonic clamp bars a negative floating rate, so the pool is
    // squeezed the realistic way: high leverage thins its per-swap backing
    // until the buyer's accruing fixed leg overruns it.
    bytes32 public hlFixedMarketId;
    bytes32 public hlFloatingMarketId;

    address public vaultOwner;
    address public allocator;

    event AdapterCreated(address indexed vault, address indexed adapter, address indexed asset, bytes32 marketId);
    event SwapBought(bytes32 indexed marketId, bytes32 indexed swapId, uint256 notionalAmount, uint256 tokensConsumed, uint256 collateralAllocated);
    event PaymentMade(bytes32 indexed swapId, uint256 collateralReleased);
    event SwapRemoved(bytes32 indexed marketId, bytes32 indexed swapId);

    function setUp() public override {
        super.setUp();

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");

        // Deploy vault factory and create a vault
        vaultFactory = new MockVaultV2Factory();
        address vaultAddr = vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt1"));
        vault = MockVaultV2(vaultAddr);

        // Set up vault roles
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();

        // Deploy adapter factory
        adapterFactory = new KairosBuyerAdapterFactory(address(swapCore));

        // Create adapter via factory scoped to fixedMarketId
        vm.prank(vaultOwner);
        address adapterAddr = adapterFactory.createAdapter(address(vault), address(token), 50, fixedMarketId);
        adapter = KairosBuyerAdapter(adapterAddr);

        // Add adapter to vault
        vm.prank(vaultOwner);
        vault.addAdapter(adapterAddr);

        // Fund vault with tokens
        token.mint(address(vault), 10_000_000e6);

        // Supply LP liquidity to markets so swaps can be bought
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);
        _supplyCollateral(lp1, floatingMarketId, 5_000_000e6);

        // High-leverage market pair for the pool-liquidation tests. Shares the
        // Cumulative reference oracle, so it exercises the same path Morpho uses.
        (hlFixedMarketId, hlFloatingMarketId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(token),
            10e18, // leverageMultiplier: 10x
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
        _supplyCollateral(lp1, hlFloatingMarketId, 5_000_000e6);

        // Season the seeded liquidity past the util-fee EMA window so swaps
        // price at the seasoned utilization fee.
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
    }

    // ============ Factory Constructor Tests ============

    function test_factory_constructor_setsSwapCore() public view {
        assertEq(adapterFactory.swapCore(), address(swapCore));
    }

    function test_factory_constructor_revertsOnZeroAddress() public {
        vm.expectRevert(KairosBuyerAdapterFactory.ZeroAddress.selector);
        new KairosBuyerAdapterFactory(address(0));
    }

    // ============ Factory createAdapter Tests ============

    function test_factory_createAdapter_deploysAdapter() public {
        address vault2Addr = vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt2"));
        MockVaultV2 vault2 = MockVaultV2(vault2Addr);
        vm.prank(vaultOwner);
        vault2.setCurator(vaultOwner);

        vm.prank(vaultOwner);
        address adapter2Addr = adapterFactory.createAdapter(address(vault2), address(token), 50, fixedMarketId);

        assertEq(adapterFactory.vaultMarketToAdapter(address(vault2), fixedMarketId), adapter2Addr);
        assertTrue(adapterFactory.hasAdapter(address(vault2), fixedMarketId));
        assertEq(adapterFactory.adapterCount(), 2);
    }

    function test_factory_createAdapter_revertsOnDuplicateMarket() public {
        vm.prank(vaultOwner);
        vm.expectRevert(KairosBuyerAdapterFactory.AdapterAlreadyExistsForMarket.selector);
        adapterFactory.createAdapter(address(vault), address(token), 50, fixedMarketId);
    }

    function test_factory_createAdapter_revertsOnNonAuthority() public {
        address vault2Addr = vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt3"));
        MockVaultV2 vault2 = MockVaultV2(vault2Addr);
        vm.prank(vaultOwner);
        vault2.setCurator(vaultOwner);

        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(KairosBuyerAdapterFactory.NotVaultAuthority.selector);
        adapterFactory.createAdapter(address(vault2), address(token), 50, fixedMarketId);
    }

    function test_factory_createAdapter_validatesMarketExists() public {
        address vault2Addr = vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt4"));
        MockVaultV2 vault2 = MockVaultV2(vault2Addr);
        vm.prank(vaultOwner);
        vault2.setCurator(vaultOwner);

        vm.prank(vaultOwner);
        vm.expectRevert(KairosBuyerAdapterFactory.MarketDoesNotExist.selector);
        adapterFactory.createAdapter(address(vault2), address(token), 50, bytes32("bogus"));
    }

    function test_factory_createAdapter_validatesMarketAsset() public {
        TestERC20 otherToken = new TestERC20("Other", "OTH", 6);
        (bytes32 otherFixedId, ) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(otherToken),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        vm.prank(vaultOwner);
        vm.expectRevert(KairosBuyerAdapterFactory.MarketAssetMismatch.selector);
        adapterFactory.createAdapter(address(vault), address(token), 50, otherFixedId);
    }

    function test_factory_allowsMultipleAdaptersPerVault() public {
        assertTrue(adapterFactory.hasAdapter(address(vault), fixedMarketId));

        vm.prank(vaultOwner);
        address adapter2Addr = adapterFactory.createAdapter(address(vault), address(token), 50, floatingMarketId);

        assertTrue(adapterFactory.hasAdapter(address(vault), floatingMarketId));
        assertEq(adapterFactory.getAdapter(address(vault), floatingMarketId), adapter2Addr);
        assertEq(adapterFactory.adapterCount(), 2);
    }

    function test_factory_viewFunctions() public view {
        assertEq(adapterFactory.adapterCount(), 1);
        address[] memory all = adapterFactory.getAllAdapters();
        assertEq(all.length, 1);
        assertEq(all[0], address(adapter));
        assertTrue(adapterFactory.hasAdapter(address(vault), fixedMarketId));
        assertFalse(adapterFactory.hasAdapter(address(vault), floatingMarketId));
    }

    // ============ Adapter Constructor Tests ============

    function test_constructor_setsImmutables() public view {
        assertEq(adapter.parentVault(), address(vault));
        assertEq(address(adapter.swapCore()), address(swapCore));
        assertEq(address(adapter.asset()), address(token));
        assertEq(adapter.marketId(), fixedMarketId);
        assertEq(
            adapter.adapterId(),
            keccak256(abi.encode("this", address(adapter)))
        );
        assertEq(
            keccak256(bytes(adapter.ADAPTER_TYPE())),
            keccak256(bytes("BUYER"))
        );
    }

    function test_constructor_approvesVaultAndSwapCore() public view {
        uint256 vaultAllowance = token.allowance(address(adapter), address(vault));
        assertEq(vaultAllowance, type(uint256).max);

        uint256 swapCoreAllowance = token.allowance(address(adapter), address(swapCore));
        assertEq(swapCoreAllowance, type(uint256).max);
    }

    function test_constants() public view {
        assertEq(adapter.ACTION_BUY_SWAP(), 1);
        assertEq(adapter.ACTION_MAKE_PAYMENT(), 0);
        assertEq(adapter.ACTION_EARLY_EXIT(), 2);
    }

    function test_uniqueAdapterIdsPerMarket() public {
        vm.prank(vaultOwner);
        address adapter2Addr = adapterFactory.createAdapter(address(vault), address(token), 50, floatingMarketId);
        KairosBuyerAdapter adapter2 = KairosBuyerAdapter(adapter2Addr);

        assertNotEq(adapter.adapterId(), adapter2.adapterId());
    }

    // ============ Allocate (Buy Swap) Tests ============

    function test_allocate_buysSwap() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        assertEq(swapIds.length, 1);

        (, address swapOwner, , , , , , , , , , , ,) = swapCore.swapPositions(swapIds[0]);
        assertEq(swapOwner, address(adapter));
    }

    function test_allocate_tracksSwap() public {
        uint256 notional = 50_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        assertEq(swapIds.length, 2);
    }

    function test_allocate_revertsOnWrongMarketId() public {
        uint256 notional = 50_000e6;

        // Try to buy swap in floatingMarketId through adapter scoped to fixedMarketId
        // MockVaultV2.buySwap encodes 6 fields: (actionType, marketId, notional,
        //   rateBound, maxMarkup, maxTotalIn). Length must equal 192.
        bytes memory data = abi.encode(
            uint8(1),
            floatingMarketId,
            notional,
            type(int256).max,
            uint256(0),
            type(uint256).max
        );

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.MarketIdMismatch.selector);
        vault.allocate(address(adapter), data, notional / 5);
    }

    function test_allocate_returnsExcessToVault() public {
        uint256 notional = 100_000e6;

        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        uint256 vaultBalanceAfter = token.balanceOf(address(vault));
        uint256 spent = vaultBalanceBefore - vaultBalanceAfter;

        assertLt(spent, notional / 10, "Vault should spend only collateral+fee, not notional");
        assertGt(spent, 0, "Vault should spend something");
    }

    function test_allocate_revertsOnZeroAssets() public {
        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.ZeroAmount.selector);
        vault.buySwap(address(adapter), fixedMarketId, 0, 0);
    }

    function test_allocate_revertsOnZeroNotional() public {
        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.ZeroAmount.selector);
        vault.buySwap(address(adapter), fixedMarketId, 0, 1_000e6);
    }

    function test_allocate_revertsOnNonVault() public {
        address rando = makeAddr("rando");
        bytes memory data = abi.encode(uint8(1), fixedMarketId, uint256(100e6), type(int256).max, uint256(0));
        vm.prank(rando);
        vm.expectRevert(KairosBuyerAdapter.OnlyParentVault.selector);
        adapter.allocate(data, 100e6, bytes4(0), rando);
    }

    function test_allocate_revertsOnInvalidActionType() public {
        bytes memory data = abi.encode(
            uint8(0),
            fixedMarketId,
            uint256(100_000e6),
            type(int256).max,
            uint256(0),
            type(uint256).max
        );
        token.mint(address(vault), 100_000e6);
        vm.prank(allocator);
        vm.expectRevert(abi.encodeWithSelector(KairosBuyerAdapter.InvalidActionType.selector, uint8(0)));
        vault.allocate(address(adapter), data, 100_000e6);
    }

    // ============ Deallocate (Make Payment) Tests ============

    function test_deallocate_makePayment() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId);

        uint256 vaultBalanceAfter = token.balanceOf(address(vault));

        assertGt(vaultBalanceAfter, vaultBalanceBefore, "Vault should receive settlement proceeds");

        bytes32[] memory remainingSwaps = adapter.getSwapIds();
        assertEq(remainingSwaps.length, 0, "Swap should be removed after settlement");
    }

    function test_deallocate_earlyExit() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.exitSwapEarly(address(adapter), swapId, 0);

        uint256 vaultBalanceAfter = token.balanceOf(address(vault));

        assertGt(vaultBalanceAfter, vaultBalanceBefore, "Vault should receive exit proceeds");

        bytes32[] memory remainingSwaps = adapter.getSwapIds();
        assertEq(remainingSwaps.length, 0);
    }

    function test_deallocate_revertsOnInvalidActionType() public {
        bytes memory data = abi.encode(uint8(99), bytes32(0));

        vm.prank(allocator);
        vm.expectRevert(abi.encodeWithSelector(KairosBuyerAdapter.InvalidActionType.selector, uint8(99)));
        vault.deallocate(address(adapter), data, 0);
    }

    function test_deallocate_earlyExit_honoursMinExitAmount() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        // Demand a payout the swap cannot possibly deliver — SwapCore enforces E552.
        vm.prank(allocator);
        vm.expectRevert(Errors.E552.selector);
        vault.exitSwapEarly(address(adapter), swapId, type(uint256).max);

        // Swap remains live after the revert; allocator can retry without a bound.
        assertEq(adapter.getSwapIds().length, 1);
    }

    function test_deallocate_earlyExit_revertsOnLegacyPayload() public {
        // Legacy 64-byte payload (uint8 + bytes32) is no longer accepted for ACTION_EARLY_EXIT —
        // allocators must supply the slippage bound.
        bytes memory legacyData = abi.encode(uint8(2), bytes32("swap"));

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.InvalidData.selector);
        vault.deallocate(address(adapter), legacyData, 0);
    }

    function test_deallocate_revertsOnNonVault() public {
        address rando = makeAddr("rando");
        bytes memory data = abi.encode(uint8(0), bytes32("swap"));
        vm.prank(rando);
        vm.expectRevert(KairosBuyerAdapter.OnlyParentVault.selector);
        adapter.deallocate(data, 0, bytes4(0), rando);
    }

    function test_deallocate_handlesAlreadySettledSwap() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle externally (permissionless makePayment)
        bytes32[] memory idsToSettle = new bytes32[](1);
        idsToSettle[0] = swapId;
        swapCore.makePayment(idsToSettle);

        (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        assertTrue(settled, "Swap should be settled");

        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        // Now call makePayment through vault — should handle gracefully
        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId);

        uint256 vaultBalanceAfter = token.balanceOf(address(vault));
        assertGe(vaultBalanceAfter, vaultBalanceBefore, "Vault should receive payout from already-settled swap");

        assertEq(adapter.getSwapIds().length, 0);
    }

    // ============ View Function Tests ============

    function test_realAssets_withActiveSwap() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        uint256 realAssets = adapter.realAssets();
        assertGt(realAssets, 0, "realAssets should be positive with active swap");
    }

    function test_realAssets_zeroWhenEmpty() public view {
        assertEq(adapter.realAssets(), 0);
    }

    function test_getSwapIds() public {
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, 50_000e6, 10_000e6);

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, 30_000e6, 6_000e6);

        bytes32[] memory swapIds = adapter.getSwapIds();
        assertEq(swapIds.length, 2);
    }

    function test_getSwapIdsInMarket_backwardCompat() public {
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, 50_000e6, 10_000e6);

        // getSwapIdsInMarket validates marketId and returns swap IDs
        bytes32[] memory swapIds = adapter.getSwapIdsInMarket(fixedMarketId);
        assertEq(swapIds.length, 1);
    }

    function test_collateralInMarket() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        uint256 collateral = adapter.collateralInMarket(fixedMarketId);
        assertGt(collateral, 0, "Should have collateral in market");
    }

    function test_getSwapIdsInMarket_revertsOnWrongMarket() public {
        vm.expectRevert(KairosBuyerAdapter.MarketIdMismatch.selector);
        adapter.getSwapIdsInMarket(bytes32("nonexistent"));
    }

    function test_collateralInMarket_revertsOnWrongMarket() public {
        vm.expectRevert(KairosBuyerAdapter.MarketIdMismatch.selector);
        adapter.collateralInMarket(bytes32("nonexistent"));
    }

    // ============ Utility Tests ============

    function test_sweep_transfersBalanceToVault() public {
        token.mint(address(adapter), 1_000e6);

        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(4)), 0);

        assertEq(token.balanceOf(address(adapter)), 0);
        assertEq(token.balanceOf(address(vault)), vaultBalanceBefore + 1_000e6);
    }

    function test_sweep_revertsViaForceDeallocate() public {
        token.mint(address(adapter), 1_000e6);

        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(KairosBuyerAdapter.SweepNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(4)), 0, rando);
    }

    function test_sweep_revertsWhenSettledSwapTracked() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);
        bytes32 swapId = adapter.getSwapIds()[0];

        // Settle out-of-band (a third party calls SwapCore directly): proceeds land in the
        // adapter as idle balance while the swap id stays tracked.
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        bytes32[] memory idsToSettle = new bytes32[](1);
        idsToSettle[0] = swapId;
        swapCore.makePayment(idsToSettle);
        assertEq(adapter.getSwapIds().length, 1);

        // Sweep must refuse rather than zero the vault allocation while the stale id remains —
        // doing so would brick the slot (VaultV2 reverts ZeroAllocation on later cleanup).
        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.SweepWithSettledSwapsTracked.selector);
        vault.deallocate(address(adapter), abi.encode(uint8(4)), 0);
    }

    function test_sweep_succeedsAfterSettledSwapPruned() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);
        bytes32 swapId = adapter.getSwapIds()[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        bytes32[] memory idsToSettle = new bytes32[](1);
        idsToSettle[0] = swapId;
        swapCore.makePayment(idsToSettle);

        // Prune the settled swap via the dedicated action; sweep is then unblocked and
        // moves any genuinely-leftover balance to the vault.
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), swapId), 0);
        assertEq(adapter.getSwapIds().length, 0);

        uint256 vaultBalanceBefore = token.balanceOf(address(vault));
        uint256 adapterBalance = token.balanceOf(address(adapter));

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(4)), 0);

        assertEq(token.balanceOf(address(adapter)), 0);
        assertEq(token.balanceOf(address(vault)), vaultBalanceBefore + adapterBalance);
    }

    function test_earlyExit_revertsViaForceDeallocate() public {
        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(KairosBuyerAdapter.EarlyExitNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(2), bytes32("swap")), 0, rando);
    }

    function test_removeSettledSwap_prunesTracking() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        bytes32[] memory idsToSettle = new bytes32[](1);
        idsToSettle[0] = swapId;
        swapCore.makePayment(idsToSettle);

        // Verify still tracked
        assertEq(adapter.getSwapIds().length, 1);

        // Remove settled swap via deallocate
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), swapId), 0);

        assertEq(adapter.getSwapIds().length, 0);
    }

    function test_removeSettledSwap_revertsViaForceDeallocate() public {
        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(KairosBuyerAdapter.RemoveSettledNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(5), bytes32("swap")), 0, rando);
    }

    // ============ Swap Cap Tests ============

    function test_allocate_revertsOnSwapCapExceeded() public {
        // Create a new adapter with maxTrackedSwaps = 1
        vm.prank(vaultOwner);
        address cappedAddr = adapterFactory.createAdapter(address(vault), address(token), 1, floatingMarketId);
        KairosBuyerAdapter cappedAdapter = KairosBuyerAdapter(cappedAddr);
        vm.prank(vaultOwner);
        vault.addAdapter(cappedAddr);

        // Supply LP liquidity to floating market
        _supplyCollateral(lp1, floatingMarketId, 5_000_000e6);

        // First swap should succeed
        vm.prank(allocator);
        vault.buySwap(cappedAddr, floatingMarketId, 50_000e6, 10_000e6);
        assertEq(cappedAdapter.totalTrackedSwaps(), 1);

        // Second swap should revert with SwapCapExceeded
        vm.prank(allocator);
        vm.expectRevert(abi.encodeWithSelector(KairosBuyerAdapter.SwapCapExceeded.selector, uint256(1), uint256(1)));
        vault.buySwap(cappedAddr, floatingMarketId, 50_000e6, 10_000e6);
    }

    // ============ Data Validation Tests ============

    function test_allocate_revertsOnInvalidDataLength() public {
        // Pass 64-byte data instead of expected 160 bytes
        bytes memory badData = abi.encode(uint8(1), fixedMarketId);

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.InvalidData.selector);
        vault.allocate(address(adapter), badData, 100_000e6);
    }

    function test_deallocate_revertsOnNonZeroAssets() public {
        // Buyer deallocate requires assets=0
        bytes memory data = abi.encode(uint8(0), bytes32("swap"));

        vm.prank(allocator);
        vm.expectRevert("Assets must be zero for buyer deallocate");
        vault.deallocate(address(adapter), data, 1_000e6);
    }

    function test_deallocate_revertsOnTooShortData() public {
        // data.length < 32 should revert with InvalidData
        bytes memory shortData = new bytes(16);

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.InvalidData.selector);
        vault.deallocate(address(adapter), shortData, 0);
    }

    function test_deallocate_makePayment_revertsOnIncompleteData() public {
        // Non-sweep actions need 64 bytes, pass only 32 (missing swapId field)
        bytes memory shortData = abi.encode(uint8(0));

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.InvalidData.selector);
        vault.deallocate(address(adapter), shortData, 0);
    }

    function test_deallocate_sweep_revertsOnExtraData() public {
        token.mint(address(adapter), 1_000e6);

        // ACTION_SWEEP (4) needs exactly 32 bytes, pass 64 (extra field)
        bytes memory extraData = abi.encode(uint8(4), bytes32(0));

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.InvalidData.selector);
        vault.deallocate(address(adapter), extraData, 0);
    }

    // ============ Already-Settled Handler Tests ============

    function test_deallocate_earlyExitOnSettledSwap_reverts() public {
        // ACTION_EARLY_EXIT on a swap that was settled out-of-band must revert. The realized
        // settlement payout is computed under different math than early exit, so silently
        // forwarding it would violate the caller's bound semantics. Callers retrieve proceeds
        // by re-submitting as ACTION_MAKE_PAYMENT (see recovery test below).
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        bytes32[] memory idsToSettle = new bytes32[](1);
        idsToSettle[0] = swapId;
        swapCore.makePayment(idsToSettle);

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.EarlyExitOnSettledSwap.selector);
        vault.exitSwapEarly(address(adapter), swapId, 0);

        // Swap stays tracked after the revert; allocator can recover via ACTION_MAKE_PAYMENT.
        assertEq(adapter.getSwapIds().length, 1);
    }

    function test_deallocate_earlyExitOnSettledSwap_recoverableViaMakePayment() public {
        // After the strict revert, the allocator submits ACTION_MAKE_PAYMENT for the same
        // swapId and the lenient fast-path forwards the realized settlement proceeds to the
        // vault and prunes tracking — same end state as the previous lenient behavior, but
        // reached via an explicit caller decision.
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        bytes32[] memory idsToSettle = new bytes32[](1);
        idsToSettle[0] = swapId;
        swapCore.makePayment(idsToSettle);

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.EarlyExitOnSettledSwap.selector);
        vault.exitSwapEarly(address(adapter), swapId, 0);

        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId);

        uint256 vaultBalanceAfter = token.balanceOf(address(vault));
        assertGt(vaultBalanceAfter, vaultBalanceBefore, "Vault should receive payout via makePayment");
        assertEq(adapter.getSwapIds().length, 0);
    }

    function test_deallocate_alreadySettledWithEscrowKeepsTracking() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle externally
        bytes32[] memory idsToSettle = new bytes32[](1);
        idsToSettle[0] = swapId;
        swapCore.makePayment(idsToSettle);

        // Mock escrowedCollateral > 0 to simulate failed transfer
        vm.mockCall(
            address(swapCore),
            abi.encodeWithSelector(bytes4(keccak256("escrowedCollateral(bytes32)")), swapId),
            abi.encode(uint256(1_000e6))
        );

        // Call makePayment through vault — should NOT prune because escrow is pending
        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId);

        assertEq(adapter.getSwapIds().length, 1, "Swap should NOT be pruned when escrow is pending");

        vm.clearMockedCalls();
    }

    // ============ removeSettledSwap Revert Tests ============

    function test_removeSettledSwap_revertsIfNotSettled() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        // Try to remove active (unsettled) swap
        vm.prank(allocator);
        vm.expectRevert("swap not settled");
        vault.deallocate(address(adapter), abi.encode(uint8(5), swapId), 0);
    }

    function test_removeSettledSwap_revertsIfEscrowPending() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle externally
        bytes32[] memory idsToSettle = new bytes32[](1);
        idsToSettle[0] = swapId;
        swapCore.makePayment(idsToSettle);

        // Mock escrowedCollateral > 0
        vm.mockCall(
            address(swapCore),
            abi.encodeWithSelector(bytes4(keccak256("escrowedCollateral(bytes32)")), swapId),
            abi.encode(uint256(500e6))
        );

        // Try to remove — should fail because escrow is pending
        vm.prank(allocator);
        vm.expectRevert("escrow pending");
        vault.deallocate(address(adapter), abi.encode(uint8(5), swapId), 0);

        vm.clearMockedCalls();
    }

    // ============ claimEscrow Tests ============

    /// @dev A tracked swap whose settlement transfer to the adapter failed, leaving its payout in
    ///      real SwapCore escrow.
    function _trackedSwapWithEscrow() internal returns (bytes32 swapId, uint256 escrowAmount) {
        uint256 notional = 100_000e6;
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);
        swapId = adapter.getSwapIds()[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        vm.mockCall(
            address(token),
            abi.encodeWithSelector(token.transfer.selector, address(adapter)),
            abi.encode(false)
        );
        _settleSwap(swapId);
        vm.clearMockedCalls();

        escrowAmount = swapCore.escrowedCollateral(swapId);
        assertGt(escrowAmount, 0, "settlement should have escrowed the payout");
    }

    function test_claimEscrow_forwardsToVaultAndPrunes() public {
        (bytes32 swapId, uint256 escrowAmount) = _trackedSwapWithEscrow();
        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(3), swapId), 0);

        assertEq(token.balanceOf(address(vault)) - vaultBalanceBefore, escrowAmount, "vault receives the escrow");
        assertEq(swapCore.escrowedCollateral(swapId), 0, "escrow cleared");
        assertEq(adapter.getSwapIds().length, 0, "Swap should be pruned after escrow claim");
    }

    function test_claimEscrow_worksViaForceDeallocate() public {
        (bytes32 swapId, uint256 escrowAmount) = _trackedSwapWithEscrow();
        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        // claimEscrow should work via forceDeallocate (no guard blocks it)
        address rando = makeAddr("rando");
        vm.prank(rando);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(3), swapId), 0, rando);

        assertEq(token.balanceOf(address(vault)) - vaultBalanceBefore, escrowAmount, "vault receives the escrow");
        assertEq(adapter.getSwapIds().length, 0, "Swap should be pruned after forceDeallocate escrow claim");
    }

    /// The claim forwards what arrived, not what claimEscrow reports: a claim that delivers nothing
    /// cannot spend a tracked swap's settled payout sitting in the adapter, which the vault then
    /// recovers in full.
    function test_claimEscrow_forwardsOnlyWhatArrives() public {
        uint256 notional = 100_000e6;
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);
        bytes32 trackedId = adapter.getSwapIds()[0];

        // A ghost (same market, never tracked) whose settlement transfer failed into escrow.
        address donor = makeAddr("donor");
        _mintAndApprove(donor, notional);
        vm.prank(donor);
        bytes32 ghostId =
            swapCore.buySwap(fixedMarketId, notional, address(adapter), type(int256).max, 0, type(uint256).max);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        vm.mockCall(
            address(token),
            abi.encodeWithSelector(token.transfer.selector, address(adapter)),
            abi.encode(false)
        );
        _settleSwap(ghostId);
        vm.clearMockedCalls();
        uint256 escrowAmount = swapCore.escrowedCollateral(ghostId);
        assertGt(escrowAmount, 0, "ghost settlement escrowed");

        _settleSwap(trackedId);
        uint256 trackedPayout = swapCore.settlementPayouts(trackedId);
        assertGe(trackedPayout, escrowAmount, "tracked payout could fund the claimed amount");
        assertEq(token.balanceOf(address(adapter)), trackedPayout, "tracked payout sits in the adapter");

        // The claim reports the escrow but moves no tokens.
        vm.mockCall(
            address(swapCore),
            abi.encodeWithSelector(bytes4(keccak256("claimEscrow(bytes32)")), ghostId),
            abi.encode(escrowAmount)
        );
        uint256 vaultBefore = token.balanceOf(address(vault));
        address rando = makeAddr("rando");
        vm.prank(rando);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(3), ghostId), 0, rando);
        vm.clearMockedCalls();

        assertEq(token.balanceOf(address(vault)), vaultBefore, "nothing arrived, nothing forwarded");
        assertEq(token.balanceOf(address(adapter)), trackedPayout, "tracked payout intact");

        vm.prank(rando);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), trackedId), 0, rando);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, trackedPayout, "tracked payout recovered in full");
        assertEq(token.balanceOf(address(adapter)), 0, "nothing stranded");
    }

    // ============ Ghost Swap Escrow Tests ============

    /// @dev Creates a ghost swap (owned by the adapter via onBehalfOf but never tracked in
    ///      _swapIds) whose settlement transfer to the adapter fails, leaving the payout in
    ///      real SwapCore escrow. ACTION_CLAIM_ESCROW is the adapter's only recovery path.
    function _createGhostSwapWithEscrow() internal returns (bytes32 swapId, uint256 escrowAmount) {
        address donor = makeAddr("donor");
        uint256 notional = 100_000e6;
        _mintAndApprove(donor, notional);
        vm.prank(donor);
        swapId = swapCore.buySwap(fixedMarketId, notional, address(adapter), type(int256).max, 0, type(uint256).max);
        assertEq(adapter.getSwapIds().length, 0, "ghost swap must not be tracked");

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Fail the settlement transfer to the adapter so the payout falls back to escrow
        vm.mockCall(
            address(token),
            abi.encodeWithSelector(token.transfer.selector, address(adapter)),
            abi.encode(false)
        );
        _settleSwap(swapId);
        vm.clearMockedCalls();

        escrowAmount = swapCore.escrowedCollateral(swapId);
        assertGt(escrowAmount, 0, "settlement should have escrowed the payout");
        assertEq(swapCore.settlementPayouts(swapId), 0, "payout must be zero when escrowed");
    }

    function test_claimEscrow_ghostSwap_forwardsToVault() public {
        (bytes32 swapId, uint256 escrowAmount) = _createGhostSwapWithEscrow();

        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(3), swapId), 0);

        assertEq(
            token.balanceOf(address(vault)) - vaultBalanceBefore,
            escrowAmount,
            "vault should receive the full escrowed amount"
        );
        assertEq(swapCore.escrowedCollateral(swapId), 0, "escrow should be cleared");
        assertEq(token.balanceOf(address(adapter)), 0, "no funds should remain in the adapter");
        assertEq(adapter.getSwapIds().length, 0, "tracking must remain empty");
    }

    function test_claimEscrow_ghostSwap_worksViaForceDeallocate() public {
        (bytes32 swapId, uint256 escrowAmount) = _createGhostSwapWithEscrow();

        address rando = makeAddr("rando");
        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(rando);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(3), swapId), 0, rando);

        assertEq(
            token.balanceOf(address(vault)) - vaultBalanceBefore,
            escrowAmount,
            "vault should receive the full escrowed amount"
        );
        assertEq(swapCore.escrowedCollateral(swapId), 0, "escrow should be cleared");
    }

    // ============ Foreign Market Swap Tests ============

    /// @dev A swap owned by the adapter (buySwap's onBehalfOf) in a market other than its marketId.
    function _createForeignMarketSwap() internal returns (bytes32 swapId) {
        address donor = makeAddr("foreignDonor");
        uint256 notional = 100_000e6;
        _mintAndApprove(donor, notional);
        vm.prank(donor);
        swapId = swapCore.buySwap(floatingMarketId, notional, address(adapter), type(int256).max, 0, type(uint256).max);
        (bytes32 swapMarketId, address owner_, , , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        assertEq(owner_, address(adapter), "adapter owns the foreign swap");
        assertTrue(swapMarketId != adapter.marketId(), "swap is outside the adapter's market");
    }

    function test_makePayment_foreignMarketSwap_reverts() public {
        bytes32 swapId = _createForeignMarketSwap();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.MarketIdMismatch.selector);
        vault.deallocate(address(adapter), abi.encode(uint8(0), swapId), 0);

        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(KairosBuyerAdapter.MarketIdMismatch.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), swapId), 0, rando);

        (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        assertFalse(settled, "the adapter never settled the foreign swap");
    }

    function test_makePayment_settledForeignMarketSwap_reverts() public {
        bytes32 swapId = _createForeignMarketSwap();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(KairosBuyerAdapter.MarketIdMismatch.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), swapId), 0, rando);
    }

    function test_earlyExit_foreignMarketSwap_reverts() public {
        bytes32 swapId = _createForeignMarketSwap();
        _advanceTimeAndIndex(1 days);

        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.MarketIdMismatch.selector);
        vault.deallocate(address(adapter), abi.encode(uint8(2), swapId, uint256(0)), 0);
    }

    function test_claimEscrow_foreignMarketSwap_reverts() public {
        bytes32 swapId = _createForeignMarketSwap();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        vm.mockCall(
            address(token),
            abi.encodeWithSelector(token.transfer.selector, address(adapter)),
            abi.encode(false)
        );
        _settleSwap(swapId);
        vm.clearMockedCalls();
        uint256 escrow = swapCore.escrowedCollateral(swapId);
        assertGt(escrow, 0, "foreign settlement escrowed");

        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(KairosBuyerAdapter.MarketIdMismatch.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(3), swapId), 0, rando);
        assertEq(swapCore.escrowedCollateral(swapId), escrow, "foreign escrow untouched");
    }

    // ============ Ghost Swap Settlement / Payout Replay Tests ============

    /// @dev Creates a ghost swap: owned by the adapter via onBehalfOf (buySwap has no auth
    ///      check on the recipient) but never entered in _swapIds.
    function _createGhostSwap() internal returns (bytes32 swapId) {
        address donor = makeAddr("donor");
        uint256 notional = 100_000e6;
        _mintAndApprove(donor, notional);
        vm.prank(donor);
        swapId = swapCore.buySwap(fixedMarketId, notional, address(adapter), type(int256).max, 0, type(uint256).max);
        assertEq(adapter.getSwapIds().length, 0, "ghost swap must not be tracked");
    }

    /// A ghost settled directly on SwapCore leaves its payout in the adapter's balance.
    /// ACTION_MAKE_PAYMENT commits but forwards nothing for the untracked id (a sweep may already
    /// have moved those proceeds); the payout reaches the vault through the allocator's sweep.
    function test_makePayment_settledGhost_forwardsNothingAndSweepRecovers() public {
        bytes32 swapId = _createGhostSwap();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        uint256 payout = swapCore.settlementPayouts(swapId);
        assertGt(payout, 0, "external settlement should record a payout");
        uint256 adapterBal = token.balanceOf(address(adapter));
        uint256 vaultBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId);
        assertEq(token.balanceOf(address(vault)), vaultBefore, "untracked id forwards nothing");
        assertEq(token.balanceOf(address(adapter)), adapterBal, "payout stays in the adapter");

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(4)), 0);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, adapterBal, "sweep recovers the payout");
    }

    /// Settling a live expired ghost through the adapter commits (previously the post-settle
    /// prune reverted, rolling back the settlement) and the balance-delta forward marks the
    /// payout so the settled-swap handler can't re-forward it later.
    function test_makePayment_liveGhost_settlesAndCommits() public {
        bytes32 swapId = _createGhostSwap();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256 vaultBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId);

        uint256 payout = swapCore.settlementPayouts(swapId);
        assertGt(payout, 0, "settlement should record a payout");
        assertEq(token.balanceOf(address(vault)) - vaultBefore, payout, "settlement proceeds forwarded");

        token.mint(address(adapter), 42e6);
        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId);
        assertEq(token.balanceOf(address(adapter)), 42e6, "settled-branch replay forwarded nothing");
    }

    /// Early exit on a live ghost commits (previously the prune reverted, freezing the ghost's
    /// exit option until expiry) and marks the payout against settled-branch re-forwarding.
    function test_earlyExit_liveGhost_commitsAndForwards() public {
        bytes32 swapId = _createGhostSwap();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        uint256 vaultBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.exitSwapEarly(address(adapter), swapId, 0);

        uint256 payout = swapCore.settlementPayouts(swapId);
        assertGt(payout, 0, "early exit should record a payout");
        assertEq(token.balanceOf(address(vault)) - vaultBefore, payout, "exit proceeds forwarded");

        token.mint(address(adapter), 42e6);
        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId);
        assertEq(token.balanceOf(address(adapter)), 42e6, "settled-branch replay forwarded nothing");
    }

    /// Tracked twin of the ghost case: REMOVE_SETTLED on an out-of-band settled swap forwards its
    /// payout before pruning, and a later ACTION_MAKE_PAYMENT on the pruned id forwards nothing.
    function test_removeSettled_forwardsPayoutExactlyOnce() public {
        uint256 notional = 100_000e6;
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);
        bytes32 swapId = adapter.getSwapIds()[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId); // external settlement — proceeds in adapter balance, swap still tracked

        uint256 payout = swapCore.settlementPayouts(swapId);
        uint256 vaultBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), swapId), 0); // REMOVE_SETTLED first
        assertEq(adapter.getSwapIds().length, 0, "cleanup pruned the swap before recovery");
        assertEq(token.balanceOf(address(vault)) - vaultBefore, payout, "prune forwarded the payout");
        assertEq(token.balanceOf(address(adapter)), 0, "nothing left in the adapter");

        token.mint(address(adapter), 42e6); // stand-in for other swaps' unrecovered proceeds
        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, payout, "replay forwarded nothing");
        assertEq(token.balanceOf(address(adapter)), 42e6, "unrelated balance untouched");
    }

    /// The normal settle path (forward received + prune) must also block a later settled-branch
    /// re-forward of the same recorded payout out of unrelated adapter balance.
    function test_makePayment_trackedSwap_noDoubleForwardAfterNormalSettle() public {
        uint256 notional = 100_000e6;
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);
        bytes32 swapId = adapter.getSwapIds()[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId); // normal path: settles, forwards, prunes
        assertEq(adapter.getSwapIds().length, 0);
        assertGt(swapCore.settlementPayouts(swapId), 0, "payout record persists after recovery");

        token.mint(address(adapter), 42e6);
        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId); // settled branch on the pruned id
        assertEq(token.balanceOf(address(adapter)), 42e6, "no re-forward of the recorded payout");
    }

    /// The permissionless surface matches tracked swaps: settling a live expired ghost via
    /// forceDeallocate commits (ACTION_MAKE_PAYMENT is not in the forceDeallocate blocklist,
    /// and the proceeds can only go to the vault).
    function test_makePayment_liveGhost_commitsViaForceDeallocate() public {
        bytes32 swapId = _createGhostSwap();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        address rando = makeAddr("rando");
        uint256 vaultBefore = token.balanceOf(address(vault));
        vm.prank(rando);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), swapId), 0, rando);

        uint256 payout = swapCore.settlementPayouts(swapId);
        assertGt(payout, 0);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, payout, "proceeds forwarded to vault");
    }

    /// A ghost is untracked, so a permissionless settled-branch call commits but forwards nothing:
    /// its proceeds are a donation, counted in realAssets() and moved by the allocator's sweep.
    function test_makePayment_settledGhost_forceDeallocateForwardsNothing() public {
        bytes32 swapId = _createGhostSwap();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId); // third party settles directly in SwapCore

        uint256 payout = swapCore.settlementPayouts(swapId);
        assertGt(payout, 0, "settlement paid the adapter");
        assertEq(token.balanceOf(address(adapter)), payout, "proceeds in the adapter");

        address rando = makeAddr("rando");
        uint256 vaultBefore = token.balanceOf(address(vault));
        vm.prank(rando);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), swapId), 0, rando);

        assertEq(token.balanceOf(address(vault)), vaultBefore, "untracked id forwards nothing");
        assertEq(token.balanceOf(address(adapter)), payout, "proceeds stay for the sweep");
        assertEq(adapter.realAssets(), payout, "proceeds still counted in NAV");
    }

    /// REMOVE_SETTLED keeps its loud failure for untracked ids — an explicit prune request on
    /// a ghost has nothing to prune and should say so, unchanged by the recovery fix.
    function test_removeSettled_ghost_stillReverts() public {
        bytes32 swapId = _createGhostSwap();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        vm.prank(allocator);
        vm.expectRevert("swap not tracked");
        vault.deallocate(address(adapter), abi.encode(uint8(5), swapId), 0);
    }

    // ============ realAssets Branch Tests ============

    function test_realAssets_buyerOwesScenario() public {
        // Buy a swap on floating market
        vm.prank(vaultOwner);
        address floatAdapterAddr = adapterFactory.createAdapter(address(vault), address(token), 50, floatingMarketId);
        KairosBuyerAdapter floatAdapter = KairosBuyerAdapter(floatAdapterAddr);
        vm.prank(vaultOwner);
        vault.addAdapter(floatAdapterAddr);

        uint256 notional = 100_000e6;
        vm.prank(allocator);
        vault.buySwap(floatAdapterAddr, floatingMarketId, notional, notional / 5);

        uint256 realAssetsAtStart = floatAdapter.realAssets();
        assertGt(realAssetsAtStart, 0);

        // Advance time and spike reference rate to create negative PnL for buyer
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        referenceRateOracle.setValue(0.95e18); // 95% — massive rate spike
        swapCore.updateMarketRateIndex(floatingMarketId);

        uint256 realAssetsAfterSpike = floatAdapter.realAssets();
        assertLt(realAssetsAfterSpike, realAssetsAtStart, "realAssets should decrease when buyer owes");
    }

    function test_realAssets_includesEscrowedForSettledSwap() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle externally
        bytes32[] memory idsToSettle = new bytes32[](1);
        idsToSettle[0] = swapId;
        swapCore.makePayment(idsToSettle);

        // Write real escrowedCollateral storage to simulate funds stuck in escrow.
        // realAssets() now values settled swaps via SwapCore.getBuyerSettlementValue,
        // which reads escrow internally — so the value must live in storage, not a
        // mocked external call.
        uint256 escrowAmount = 2_000e6;
        stdstore
            .target(address(swapCore))
            .sig("escrowedCollateral(bytes32)")
            .with_key(swapId)
            .checked_write(escrowAmount);

        uint256 realAssets = adapter.realAssets();
        assertGe(realAssets, escrowAmount, "realAssets should include escrowed amount for settled swap");
    }

    function test_collateralInMarket_excludesSettledSwaps() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        uint256 collateralBefore = adapter.collateralInMarket(fixedMarketId);
        assertGt(collateralBefore, 0, "Should have collateral before settlement");

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle externally — swap is marked settled but stays tracked in _swapIds
        bytes32[] memory idsToSettle = new bytes32[](1);
        idsToSettle[0] = swapId;
        swapCore.makePayment(idsToSettle);

        // Swap is still tracked (not pruned yet)
        assertEq(adapter.getSwapIds().length, 1, "Swap should still be tracked");

        // But collateralInMarket should exclude it (settled = true)
        uint256 collateralAfter = adapter.collateralInMarket(fixedMarketId);
        assertEq(collateralAfter, 0, "Settled swaps should be excluded from collateralInMarket");
    }

    // ============ lastReportedAllocation Tests ============

    function test_lastReportedAllocation_startsAtZero() public view {
        assertEq(adapter.lastReportedAllocation(), 0);
    }

    /// @dev Buys through the vault and returns the vault's balance delta: the swap's tokensConsumed.
    function _vaultBuyCost(uint256 notional, uint256 assets) internal returns (uint256 cost) {
        uint256 before = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, assets);
        cost = before - token.balanceOf(address(vault));
    }

    /// The allocation is what the buy spent (collateral + protocol fee + bounty), not its mark.
    function test_lastReportedAllocation_isTokensConsumedAfterBuySwap() public {
        uint256 cost = _vaultBuyCost(100_000e6, 20_000e6);

        assertGt(cost, 0);
        assertEq(adapter.lastReportedAllocation(), cost);
        assertEq(adapter.totalCostBasis(), cost);
    }

    function test_lastReportedAllocation_zeroAfterSettlement() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId);

        assertEq(adapter.lastReportedAllocation(), 0);
        assertEq(adapter.realAssets(), 0);
    }

    function test_lastReportedAllocation_zeroAfterEarlyExit() public {
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        vm.prank(allocator);
        vault.exitSwapEarly(address(adapter), swapId, 0);

        assertEq(adapter.lastReportedAllocation(), 0);
        assertEq(adapter.realAssets(), 0);
    }

    /// Accrued PnL moves the mark but not the cost basis, so a later buy adds only its own cost.
    function test_lastReportedAllocation_ignoresMarkDrift() public {
        uint256 cost1 = _vaultBuyCost(100_000e6, 20_000e6);
        uint256 markAfterBuy = adapter.realAssets();

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        assertTrue(adapter.realAssets() != markAfterBuy, "test precondition: the mark moved");

        uint256 cost2 = _vaultBuyCost(100_000e6, 20_000e6);
        assertEq(adapter.lastReportedAllocation(), cost1 + cost2);
    }

    function test_lastReportedAllocation_alreadySettledPathUpdates() public {
        uint256 notional = 100_000e6;

        // Buy a swap
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle externally (permissionless)
        bytes32[] memory idsToSettle = new bytes32[](1);
        idsToSettle[0] = swapId;
        swapCore.makePayment(idsToSettle);

        // Now call makePayment through vault — hits the already-settled path
        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId);

        // The cleanup path does a full _realAssets() revaluation, so the tab tracks
        // remaining real value exactly. With no swaps left and zero balance, both go to 0.
        assertEq(adapter.realAssets(), 0);
        assertEq(adapter.lastReportedAllocation(), 0);
    }

    function test_lastReportedAllocation_multipleSwapsTrackCorrectly() public {
        uint256 cost1 = _vaultBuyCost(50_000e6, 10_000e6);
        assertEq(adapter.lastReportedAllocation(), cost1);

        uint256 cost2 = _vaultBuyCost(30_000e6, 6_000e6);
        assertEq(adapter.lastReportedAllocation(), cost1 + cost2);

        uint256 cost3 = _vaultBuyCost(20_000e6, 4_000e6);
        assertEq(adapter.lastReportedAllocation(), cost1 + cost2 + cost3);

        // Settling the first swap releases exactly its cost.
        bytes32[] memory swapIds = adapter.getSwapIds();
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        vm.prank(allocator);
        vault.makePayment(address(adapter), swapIds[0]);

        assertEq(adapter.lastReportedAllocation(), cost2 + cost3);
        assertEq(adapter.totalCostBasis(), cost2 + cost3);
    }

    // ============ NotManualAllocation Tests ============

    function test_allocate_revertsOnLiquidityAdapterPath() public {
        // Simulate VaultV2's auto-allocate during deposit (liquidity adapter path)
        bytes memory data = abi.encode(uint8(1), fixedMarketId, uint256(100_000e6), type(int256).max, uint256(0));

        vm.expectRevert(KairosBuyerAdapter.NotManualAllocation.selector);
        vault.depositWithAutoAllocate(address(adapter), data, 100_000e6);
    }

    function test_deallocate_revertsOnLiquidityAdapterPath() public {
        // Simulate VaultV2's auto-deallocate during withdraw (liquidity adapter path)
        bytes memory data = abi.encode(uint8(0), bytes32("swap"));

        vm.expectRevert(KairosBuyerAdapter.NotManualAllocation.selector);
        vault.withdrawWithAutoDeallocate(address(adapter), data, 0);
    }

    function test_allocate_succeedsViaManualPath() public {
        // Manual vault.allocate() should work (verified by buying a swap)
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        assertEq(swapIds.length, 1, "Swap should be tracked after manual allocate");
    }

    function test_deallocate_succeedsViaManualPath() public {
        // Buy a swap, settle it, verify manual deallocate works
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        vm.prank(allocator);
        vault.makePayment(address(adapter), swapId);

        assertEq(adapter.getSwapIds().length, 0, "Swap should be removed after manual deallocate");
    }

    function test_deallocate_succeedsViaForceDeallocatePath() public {
        // forceDeallocate should also work (permissionless makePayment)
        uint256 notional = 100_000e6;

        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        bytes32[] memory swapIds = adapter.getSwapIds();
        bytes32 swapId = swapIds[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // forceDeallocate with makePayment action type
        address rando = makeAddr("rando");
        bytes memory data = abi.encode(uint8(0), swapId);
        vm.prank(rando);
        vault.forceDeallocate(address(adapter), data, 0, rando);

        assertEq(adapter.getSwapIds().length, 0, "Swap should be removed after forceDeallocate");
    }

    // ============ Full Lifecycle Test ============

    function test_fullLifecycle_buySettleMultipleSwaps() public {
        uint256 notional = 50_000e6;

        // 1. Buy swap in fixed market via its adapter
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);

        // 2. Create and use a second adapter for floating market
        vm.prank(vaultOwner);
        address adapter2Addr = adapterFactory.createAdapter(address(vault), address(token), 50, floatingMarketId);
        KairosBuyerAdapter adapter2 = KairosBuyerAdapter(adapter2Addr);
        vm.prank(vaultOwner);
        vault.addAdapter(adapter2Addr);

        vm.prank(allocator);
        vault.buySwap(adapter2Addr, floatingMarketId, notional, notional / 5);

        assertEq(adapter.getSwapIds().length, 1);
        assertEq(adapter2.getSwapIds().length, 1);
        assertGt(adapter.realAssets(), 0);
        assertGt(adapter2.realAssets(), 0);

        bytes32[] memory fixedSwaps = adapter.getSwapIds();
        bytes32[] memory floatingSwaps = adapter2.getSwapIds();

        // 3. Advance time past swap term
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // 4. Settle fixed market swap
        vm.prank(allocator);
        vault.makePayment(address(adapter), fixedSwaps[0]);
        assertEq(adapter.getSwapIds().length, 0);

        // 5. Settle floating market swap
        vm.prank(allocator);
        vault.makePayment(adapter2Addr, floatingSwaps[0]);
        assertEq(adapter2.getSwapIds().length, 0);
        assertEq(adapter2.realAssets(), 0);
    }

    // ============ realAssets Liquidation NAV Tests ============
    //
    // These tests cover the fix that neutralizes NAV when a tracked swap is
    // liquidatable, so vault depositors cannot extract value via redemption
    // before liquidation actually fires.
    //
    //   - Buyer-liquidatable: bounty earmarked for liquidator, contributes 0.
    //   - Pool-liquidatable:  liquidator's pool-side reward deducted from
    //                         buyer's pool-side recovery (per Utils.liquidateSwap).

    /// @dev Floating market: buyer pays floating, receives fixed. A massive rate
    ///      spike drives the buyer's floating obligation past their collateral,
    ///      flipping the swap into the buyer-liquidatable state.
    function _makeBuyerLiquidatable(KairosBuyerAdapter floatAdapter, bytes32 swapId) internal {
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        referenceRateOracle.setValue(DEFAULT_REF_RATE * 30);
        swapCore.updateMarketRateIndex(floatingMarketId);

        (uint256 netAmount, uint8 netRecipient) = swapCore.getSwapNetAmount(swapId);
        (, , , , uint256 collateralBalance, , , , , , , , ,) = swapCore.swapPositions(swapId);
        require(netRecipient == 0, "expected buyer-owes");
        require(netAmount >= collateralBalance, "expected cap binding");
        floatAdapter; // silence unused-var
    }

    /// @dev Zeroing the reference rate flattens the buyer's floating obligation
    ///      while the fixed leg the pool owes keeps accruing. On the
    ///      high-leverage market the pool's per-swap backing is thin enough
    ///      that the accrued fixed payout overruns it well before expiry — no
    ///      negative rate needed, so the monotonic-index clamp on Cumulative
    ///      oracles does not interfere.
    function _makePoolLiquidatable(KairosBuyerAdapter floatAdapter, bytes32 swapId, bytes32 marketId) internal {
        referenceRateOracle.setValue(0);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        swapCore.updateMarketRateIndex(marketId);

        (uint256 netAmount, uint8 netRecipient) = swapCore.getSwapNetAmount(swapId);
        require(netRecipient == 1, "expected buyer-wins");
        (, , , , , , , , , , uint256 poolBacking, , ,) = swapCore.swapPositions(swapId);
        uint256 trigger = poolBacking - (poolBacking * DEFAULT_LIQ_INCENTIVE) / 1e18;
        require(netAmount >= trigger, "expected past pool trigger");
        floatAdapter; // silence unused-var
    }

    function _deployFloatingAdapter() internal returns (KairosBuyerAdapter) {
        return _deployFloatingAdapterFor(floatingMarketId);
    }

    function _deployFloatingAdapterFor(bytes32 marketId) internal returns (KairosBuyerAdapter) {
        vm.prank(vaultOwner);
        address addr = adapterFactory.createAdapter(address(vault), address(token), 50, marketId);
        vm.prank(vaultOwner);
        vault.addAdapter(addr);
        return KairosBuyerAdapter(addr);
    }

    function test_realAssets_excludesBountyWhenBuyerLiquidatable() public {
        KairosBuyerAdapter floatAdapter = _deployFloatingAdapter();

        uint256 notional = 100_000e6;
        vm.prank(allocator);
        vault.buySwap(address(floatAdapter), floatingMarketId, notional, notional / 5);
        bytes32 swapId = floatAdapter.getSwapIds()[0];

        (, , , , , , , , , , , , , uint256 liquidationBounty) = swapCore.swapPositions(swapId);
        assertGt(liquidationBounty, 0, "test precondition: bounty must be non-zero");

        _makeBuyerLiquidatable(floatAdapter, swapId);

        // NAV must be exactly the adapter's own token balance — the cap-binding
        // swap contributes 0 (collateral consumed, bounty earmarked for liquidator).
        uint256 expected = token.balanceOf(address(floatAdapter));
        assertEq(floatAdapter.realAssets(), expected, "liquidatable swap must contribute 0 to NAV");
    }

    function test_realAssets_deductsLiquidatorRewardWhenPoolLiquidatable() public {
        KairosBuyerAdapter floatAdapter = _deployFloatingAdapterFor(hlFloatingMarketId);

        uint256 notional = 100_000e6;
        vm.prank(allocator);
        vault.buySwap(address(floatAdapter), hlFloatingMarketId, notional, notional / 5);
        bytes32 swapId = floatAdapter.getSwapIds()[0];

        _makePoolLiquidatable(floatAdapter, swapId, hlFloatingMarketId);

        (, , , , uint256 collateralBalance, , , , , , uint256 poolBacking, , , uint256 liquidationBounty) =
            swapCore.swapPositions(swapId);
        uint256 liqReward = (poolBacking * DEFAULT_LIQ_INCENTIVE) / 1e18;
        uint256 maxPoolRecovery = poolBacking - liqReward;

        // Buyer-side cap doesn't bind here, but pool-side trigger does. Adapter
        // must report (collateral + bounty + maxPoolRecovery), not the uncapped netAmount.
        uint256 expectedPosition = collateralBalance + liquidationBounty + maxPoolRecovery;
        uint256 expected = expectedPosition + token.balanceOf(address(floatAdapter));
        assertEq(floatAdapter.realAssets(), expected, "pool-side liq reward must be deducted from NAV");
    }

    function test_realAssets_belowCap_marksToCloseout() public {
        // With neither liquidation trigger past its threshold, the accrued/liquidation-cap
        // formula (collateral + bounty +/- netAmount) is the UPPER leg of the NAV min;
        // the immediate early-exit closeout is the other. For a live, early-exitable swap
        // NAV is the lower of the two — so it never exceeds the accrued/liq-cap value and
        // equals what an immediate early exit realizes plus the early-exit fee, which the
        // closeout excludes (maturity settlement charges none).
        uint256 notional = 100_000e6;
        vm.prank(allocator);
        vault.buySwap(address(adapter), fixedMarketId, notional, notional / 5);
        bytes32 swapId = adapter.getSwapIds()[0];

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        (uint256 netAmount, uint8 netRecipient) = swapCore.getSwapNetAmount(swapId);
        (, , , , uint256 collateralBalance, , , , , , uint256 poolBacking, , , uint256 liquidationBounty) =
            swapCore.swapPositions(swapId);

        uint256 totalBuyerValue = collateralBalance + liquidationBounty;
        uint256 accruedCapped;
        if (netRecipient == 1) {
            uint256 maxRecovery = poolBacking - (poolBacking * DEFAULT_LIQ_INCENTIVE) / 1e18;
            require(netAmount <= maxRecovery, "test precondition: pool not past trigger");
            accruedCapped = totalBuyerValue + netAmount;
        } else {
            require(netAmount < collateralBalance, "test precondition: buyer not past cap");
            accruedCapped = totalBuyerValue - netAmount;
        }
        accruedCapped += token.balanceOf(address(adapter));

        uint256 navBefore = adapter.realAssets();
        uint256 adapterBalBefore = token.balanceOf(address(adapter));

        // Min property: closeout-aware NAV never exceeds the accrued/liquidation-cap value.
        assertLe(navBefore, accruedCapped, "NAV must not exceed the accrued/liq-cap value");

        // Exactness: the exit delivers the NAV less the fee on its net.
        uint256 vaultBalBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.exitSwapEarly(address(adapter), swapId, 0);
        uint256 proceeds = token.balanceOf(address(vault)) - vaultBalBefore;
        uint256 positionNav = navBefore - adapterBalBefore;
        uint256 net = positionNav > totalBuyerValue ? positionNav - totalBuyerValue : totalBuyerValue - positionNav;
        assertGt(proceeds, 0, "control: exit not collateral-capped");
        assertEq(proceeds, positionNav - net * DEFAULT_EARLY_EXIT_FEE / 1e18, "exit pays the fee-free NAV less the fee");
    }

    function test_realAssets_matchesActualBuyerLiquidationRecovery() public {
        // End-to-end: adapter NAV before liquidation must equal what the adapter
        // actually receives after liquidateSwap fires.
        KairosBuyerAdapter floatAdapter = _deployFloatingAdapter();

        uint256 notional = 100_000e6;
        vm.prank(allocator);
        vault.buySwap(address(floatAdapter), floatingMarketId, notional, notional / 5);
        bytes32 swapId = floatAdapter.getSwapIds()[0];

        _makeBuyerLiquidatable(floatAdapter, swapId);

        uint256 navBefore = floatAdapter.realAssets();
        uint256 adapterBalBefore = token.balanceOf(address(floatAdapter));

        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        // Buyer side was liquidated — adapter receives nothing. NAV pre-liquidation
        // must equal post-liquidation receipt (which is just the prior balance).
        uint256 adapterBalAfter = token.balanceOf(address(floatAdapter));
        assertEq(adapterBalAfter, adapterBalBefore, "adapter must receive 0 from buyer liquidation");
        assertEq(navBefore, adapterBalBefore, "pre-liquidation NAV must match adapter's recovered value");
    }

    function test_realAssets_matchesActualPoolLiquidationRecovery() public {
        KairosBuyerAdapter floatAdapter = _deployFloatingAdapterFor(hlFloatingMarketId);

        uint256 notional = 100_000e6;
        vm.prank(allocator);
        vault.buySwap(address(floatAdapter), hlFloatingMarketId, notional, notional / 5);
        bytes32 swapId = floatAdapter.getSwapIds()[0];

        _makePoolLiquidatable(floatAdapter, swapId, hlFloatingMarketId);

        uint256 navBefore = floatAdapter.realAssets();

        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        uint256 adapterBalAfter = token.balanceOf(address(floatAdapter));
        // After liquidation: adapter holds the buyer's recovered value (collateral +
        // bounty + (poolBacking - liquidatorReward)). NAV before should equal it exactly.
        assertEq(navBefore, adapterBalAfter, "pre-liquidation NAV must match adapter's recovered value");
    }

    /// @notice The L-02 fix: an expired, unsettled pool-owes swap must be valued
    ///         at the full settlement payout — no post-expiry liquidation haircut,
    ///         since no liquidator can fire after expiry. Pre-fix this swap was
    ///         undercounted by the liquidator reward, leaking value to vault
    ///         depositors who entered before settlement.
    function test_realAssets_expiredPoolOwes_matchesSettlement() public {
        KairosBuyerAdapter floatAdapter = _deployFloatingAdapterFor(hlFloatingMarketId);

        uint256 notional = 100_000e6;
        vm.prank(allocator);
        vault.buySwap(address(floatAdapter), hlFloatingMarketId, notional, notional / 5);
        bytes32 swapId = floatAdapter.getSwapIds()[0];

        // Push past the pool-liquidation trigger, then let the swap expire unsettled.
        _makePoolLiquidatable(floatAdapter, swapId, hlFloatingMarketId);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2 + 1); // now past expiry

        (, , , , uint256 collateralBalance, , , , , , uint256 poolBacking, , , uint256 liquidationBounty) =
            swapCore.swapPositions(swapId);
        (uint256 netAmount, uint8 netRecipient) = swapCore.getSwapNetAmount(swapId);
        require(netRecipient == 1, "test precondition: pool owes buyer at expiry");

        uint256 liqReward = (poolBacking * DEFAULT_LIQ_INCENTIVE) / 1e18;
        uint256 maxPoolRecovery = poolBacking - liqReward;
        require(netAmount > maxPoolRecovery, "test scenario: live pool-side cap would bind");

        uint256 balBefore = token.balanceOf(address(floatAdapter));
        uint256 navBefore = floatAdapter.realAssets();

        // Pre-fix: the live liquidation haircut was applied even though the swap
        // has expired and can no longer be liquidated. The fix removes it.
        uint256 preFixValue = balBefore + collateralBalance + liquidationBounty + maxPoolRecovery;
        assertGt(navBefore, preFixValue, "expired pool-owes NAV must not be haircut by the liquidator reward");
        assertEq(
            navBefore,
            balBefore + collateralBalance + liquidationBounty + netAmount,
            "expired NAV must equal full settlement value"
        );

        // End-to-end: realized payout after settlement equals the pre-settlement NAV.
        _settleSwap(swapId);
        assertEq(navBefore, token.balanceOf(address(floatAdapter)), "NAV must equal realized payout after settlement");
    }

    /// @notice The L-02 fix: an expired, unsettled swap whose buyer collateral is
    ///         fully consumed must still be worth its prefunded liquidation bounty.
    ///         Post-expiry the bounty is returned to the buyer at settlement, never
    ///         to a liquidator. Pre-fix this swap was valued at 0, dropping the
    ///         bounty and undercounting NAV.
    function test_realAssets_expiredBuyerWiped_returnsBounty() public {
        KairosBuyerAdapter floatAdapter = _deployFloatingAdapter();

        uint256 notional = 100_000e6;
        vm.prank(allocator);
        vault.buySwap(address(floatAdapter), floatingMarketId, notional, notional / 5);
        bytes32 swapId = floatAdapter.getSwapIds()[0];

        // Drive the buyer underwater, then let the swap expire unsettled.
        _makeBuyerLiquidatable(floatAdapter, swapId);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2 + 1); // now past expiry

        (, , , , uint256 collateralBalance, , , , , , , , , uint256 liquidationBounty) =
            swapCore.swapPositions(swapId);
        (uint256 netAmount, uint8 netRecipient) = swapCore.getSwapNetAmount(swapId);
        require(netRecipient == 0, "test precondition: buyer owes at expiry");
        require(netAmount == collateralBalance, "test scenario: buyer fully wiped (cap binds)");
        assertGt(liquidationBounty, 0, "test precondition: bounty must be non-zero");

        uint256 balBefore = token.balanceOf(address(floatAdapter));
        uint256 navBefore = floatAdapter.realAssets();

        // Collateral is wiped, so the swap's sole remaining value is the returned bounty.
        assertEq(navBefore - balBefore, liquidationBounty, "wiped buyer must still be worth its returned bounty");

        // End-to-end: settlement returns exactly the bounty to the adapter.
        _settleSwap(swapId);
        assertEq(navBefore, token.balanceOf(address(floatAdapter)), "NAV must equal realized bounty after settlement");
    }
}
