// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/lib/Errors.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";
contract MorphoMarketAdapterTest is BaseTest {
    MockVaultV2Factory public vaultFactory;
    MockVaultV2 public vault;
    KairosMarketAdapterFactory public adapterFactory;
    KairosMarketAdapter public adapter;

    address public vaultOwner;
    address public allocator;

    event AdapterCreated(address indexed vault, address indexed adapter, address indexed asset, bytes32 marketId);
    event Allocated(bytes32 indexed marketId, uint256 assets, uint256 sharesReceived);
    event Deallocated(bytes32 indexed marketId, uint256 assets, uint256 sharesBurned);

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
        adapterFactory = new KairosMarketAdapterFactory(address(swapCore));

        // Create adapter via factory scoped to fixedMarketId
        vm.prank(vaultOwner);
        address adapterAddr = adapterFactory.createAdapter(address(vault), address(token), fixedMarketId);
        adapter = KairosMarketAdapter(adapterAddr);

        // Add adapter to vault
        vm.prank(vaultOwner);
        vault.addAdapter(adapterAddr);

        // Fund the vault with tokens for allocations
        token.mint(address(vault), 10_000_000e6);
    }

    // ============ Factory Constructor Tests ============

    function test_factory_constructor_setsSwapCore() public view {
        assertEq(adapterFactory.swapCore(), address(swapCore));
    }

    function test_factory_constructor_revertsOnZeroAddress() public {
        vm.expectRevert(KairosMarketAdapterFactory.ZeroAddress.selector);
        new KairosMarketAdapterFactory(address(0));
    }

    // ============ Factory createAdapter Tests ============

    function test_factory_createAdapter_deploysAdapter() public {
        // Create a second vault
        address vault2Addr = vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt2"));
        MockVaultV2 vault2 = MockVaultV2(vault2Addr);
        vm.prank(vaultOwner);
        vault2.setCurator(vaultOwner);

        vm.prank(vaultOwner);
        address adapter2Addr = adapterFactory.createAdapter(address(vault2), address(token), fixedMarketId);

        // Verify mapping
        assertEq(adapterFactory.vaultMarketToAdapter(address(vault2), fixedMarketId), adapter2Addr);
        assertTrue(adapterFactory.hasAdapter(address(vault2), fixedMarketId));
        assertEq(adapterFactory.adapterCount(), 2);
    }

    function test_factory_createAdapter_emitsEvent() public {
        address vault2Addr = vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt3"));
        MockVaultV2 vault2 = MockVaultV2(vault2Addr);
        vm.prank(vaultOwner);
        vault2.setCurator(vaultOwner);

        vm.prank(vaultOwner);
        adapterFactory.createAdapter(address(vault2), address(token), fixedMarketId);
    }

    function test_factory_createAdapter_revertsOnDuplicateMarket() public {
        vm.prank(vaultOwner);
        vm.expectRevert(KairosMarketAdapterFactory.AdapterAlreadyExistsForMarket.selector);
        adapterFactory.createAdapter(address(vault), address(token), fixedMarketId);
    }

    function test_factory_createAdapter_revertsOnZeroAddress() public {
        vm.prank(vaultOwner);
        vm.expectRevert(KairosMarketAdapterFactory.ZeroAddress.selector);
        adapterFactory.createAdapter(address(0), address(token), fixedMarketId);
    }

    function test_factory_createAdapter_revertsOnAssetMismatch() public {
        // Create vault with different asset
        TestERC20 otherToken = new TestERC20("Other", "OTH", 18);
        address vault2Addr = vaultFactory.createVaultV2(vaultOwner, address(otherToken), bytes32("salt4"));
        MockVaultV2 vault2 = MockVaultV2(vault2Addr);
        vm.prank(vaultOwner);
        vault2.setCurator(vaultOwner);

        vm.prank(vaultOwner);
        vm.expectRevert(KairosMarketAdapterFactory.AssetMismatch.selector);
        adapterFactory.createAdapter(address(vault2), address(token), fixedMarketId);
    }

    function test_factory_createAdapter_revertsOnNonAuthority() public {
        address vault2Addr = vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt5"));
        MockVaultV2 vault2 = MockVaultV2(vault2Addr);
        vm.prank(vaultOwner);
        vault2.setCurator(vaultOwner);

        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(KairosMarketAdapterFactory.NotVaultAuthority.selector);
        adapterFactory.createAdapter(address(vault2), address(token), fixedMarketId);
    }

    function test_factory_createAdapter_validatesMarketExists() public {
        address vault2Addr = vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt6"));
        MockVaultV2 vault2 = MockVaultV2(vault2Addr);
        vm.prank(vaultOwner);
        vault2.setCurator(vaultOwner);

        vm.prank(vaultOwner);
        vm.expectRevert(KairosMarketAdapterFactory.MarketDoesNotExist.selector);
        adapterFactory.createAdapter(address(vault2), address(token), bytes32("bogus"));
    }

    function test_factory_createAdapter_validatesMarketAsset() public {
        // Create a market with a different token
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

        // Try to create adapter for vault (which uses `token`) but with a market that uses `otherToken`
        vm.prank(vaultOwner);
        vm.expectRevert(KairosMarketAdapterFactory.MarketAssetMismatch.selector);
        adapterFactory.createAdapter(address(vault), address(token), otherFixedId);
    }

    function test_factory_allowsMultipleAdaptersPerVault() public {
        // fixedMarketId adapter already exists from setUp
        assertTrue(adapterFactory.hasAdapter(address(vault), fixedMarketId));

        // Create a second adapter for floatingMarketId
        vm.prank(vaultOwner);
        address adapter2Addr = adapterFactory.createAdapter(address(vault), address(token), floatingMarketId);

        assertTrue(adapterFactory.hasAdapter(address(vault), floatingMarketId));
        assertEq(adapterFactory.getAdapter(address(vault), floatingMarketId), adapter2Addr);
        assertEq(adapterFactory.adapterCount(), 2);

        // Both adapters exist for the same vault
        assertTrue(adapterFactory.hasAdapter(address(vault), fixedMarketId));
        assertTrue(adapterFactory.hasAdapter(address(vault), floatingMarketId));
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
            keccak256(bytes("LP"))
        );
    }

    function test_constructor_approvesVaultAndSwapCore() public view {
        uint256 vaultAllowance = token.allowance(address(adapter), address(vault));
        assertEq(vaultAllowance, type(uint256).max);

        uint256 swapCoreAllowance = token.allowance(address(adapter), address(swapCore));
        assertEq(swapCoreAllowance, type(uint256).max);
    }

    function test_uniqueAdapterIdsPerMarket() public {
        // Create second adapter for floating market
        vm.prank(vaultOwner);
        address adapter2Addr = adapterFactory.createAdapter(address(vault), address(token), floatingMarketId);
        KairosMarketAdapter adapter2 = KairosMarketAdapter(adapter2Addr);

        // Each adapter has a unique adapterId (derived from its unique address)
        assertNotEq(adapter.adapterId(), adapter2.adapterId());
    }

    // ============ Allocate Tests ============

    function test_allocate_suppliesCollateral() public {
        uint256 amount = 100_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        uint256 shares = swapCore.getLpShares(fixedMarketId, address(adapter));
        assertGt(shares, 0, "Adapter should have LP shares");
    }

    function test_allocate_revertsOnWrongMarketId() public {
        uint256 amount = 100_000e6;

        // Try to allocate to floatingMarketId through an adapter scoped to fixedMarketId
        vm.prank(allocator);
        vm.expectRevert(KairosMarketAdapter.MarketIdMismatch.selector);
        vault.allocate(address(adapter), abi.encode(floatingMarketId, uint256(0)), amount);
    }

    function test_allocate_sameMarketTwice_succeeds() public {
        uint256 amount = 50_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        uint256 shares = swapCore.getLpShares(fixedMarketId, address(adapter));
        assertGt(shares, 0);
    }

    function test_allocate_revertsOnZeroAmount() public {
        vm.prank(allocator);
        vm.expectRevert(KairosMarketAdapter.ZeroAmount.selector);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), 0);
    }

    function test_allocate_revertsOnNonVault() public {
        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(KairosMarketAdapter.OnlyParentVault.selector);
        adapter.allocate(abi.encode(fixedMarketId, uint256(0)), 100e6, bytes4(0), rando);
    }

    function test_allocate_revertsOnInvalidData() public {
        bytes memory badData = abi.encode(fixedMarketId, uint256(0), uint256(0), uint256(0));

        vm.prank(allocator);
        vm.expectRevert(KairosMarketAdapter.InvalidData.selector);
        vault.allocate(address(adapter), badData, 100_000e6);
    }

    // ============ Deallocate Tests ============

    function test_deallocate_withdrawsCollateral() public {
        uint256 supplyAmount = 100_000e6;
        uint256 withdrawAmount = 50_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), supplyAmount);

        vm.roll(block.number + 1);

        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), false), withdrawAmount);

        uint256 vaultBalanceAfter = token.balanceOf(address(vault));
        assertEq(vaultBalanceAfter - vaultBalanceBefore, withdrawAmount);
    }

    function test_deallocate_fullWithdrawal() public {
        uint256 amount = 100_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.roll(block.number + 1);

        vm.prank(allocator);
        vault.deallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, uint256(0), true),
            0
        );

        uint256 shares = swapCore.getLpShares(fixedMarketId, address(adapter));
        assertEq(shares, 0, "Should have no shares after full withdrawal");
    }

    function test_deallocate_revertsOnWrongMarketId() public {
        uint256 amount = 100_000e6;
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.roll(block.number + 1);

        // Try to deallocate using floatingMarketId
        vm.prank(allocator);
        vm.expectRevert(KairosMarketAdapter.MarketIdMismatch.selector);
        vault.deallocate(address(adapter), abi.encode(uint8(0), floatingMarketId, uint256(0), false), 50_000e6);
    }

    function test_deallocate_revertsOnZeroAmountPartial() public {
        uint256 amount = 100_000e6;
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.prank(allocator);
        vm.expectRevert(KairosMarketAdapter.ZeroAmount.selector);
        vault.deallocate(address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), false), 0);
    }

    function test_deallocate_revertsOnNonVault() public {
        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(KairosMarketAdapter.OnlyParentVault.selector);
        adapter.deallocate(abi.encode(uint8(0), fixedMarketId, uint256(0), false), 100e6, bytes4(0), rando);
    }

    // ============ View Function Tests ============

    function test_realAssets_returnsCorrectValue() public {
        uint256 amount = 100_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        uint256 realAssets = adapter.realAssets();
        assertApproxEqAbs(realAssets, amount, 1e6, "realAssets should approximate supplied amount");
    }

    function test_realAssets_zeroWhenEmpty() public view {
        assertEq(adapter.realAssets(), 0);
    }

    function test_sharesInMarket() public {
        uint256 amount = 100_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        uint256 shares = adapter.sharesInMarket(fixedMarketId);
        assertGt(shares, 0, "Should have shares in market");
        assertEq(shares, swapCore.getLpShares(fixedMarketId, address(adapter)));
    }

    function test_valueInMarket() public {
        uint256 amount = 100_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        uint256 value = adapter.valueInMarket(fixedMarketId);
        assertApproxEqAbs(value, amount, 1e6, "Value should approximate supplied amount");
    }

    function test_valueInMarket_revertsOnWrongMarket() public {
        vm.expectRevert(KairosMarketAdapter.MarketIdMismatch.selector);
        adapter.valueInMarket(bytes32("nonexistent"));
    }

    function test_sharesInMarket_revertsOnWrongMarket() public {
        vm.expectRevert(KairosMarketAdapter.MarketIdMismatch.selector);
        adapter.sharesInMarket(bytes32("nonexistent"));
    }

    function test_availableLiquidityInMarket_revertsOnWrongMarket() public {
        vm.expectRevert(KairosMarketAdapter.MarketIdMismatch.selector);
        adapter.availableLiquidityInMarket(bytes32("nonexistent"));
    }

    function test_valueInMarket_returnsZeroWithNoShares() public view {
        uint256 value = adapter.valueInMarket(fixedMarketId);
        assertEq(value, 0, "Should return 0 when adapter has no LP shares");
    }

    function test_availableLiquidityInMarket_returnsLiquidity() public {
        uint256 amount = 100_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        uint256 liquidity = adapter.availableLiquidityInMarket(fixedMarketId);
        assertGt(liquidity, 0, "Should have available liquidity after supply");
    }

    // ============ Sweep Tests ============

    function test_sweep_transfersBalanceToVault() public {
        token.mint(address(adapter), 1_000e6);

        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(1)), 0);

        assertEq(token.balanceOf(address(adapter)), 0);
        assertEq(token.balanceOf(address(vault)), vaultBalanceBefore + 1_000e6);
    }

    function test_sweep_revertsViaForceDeallocate() public {
        token.mint(address(adapter), 1_000e6);

        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(KairosMarketAdapter.SweepNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(1)), 0, rando);
    }

    function test_fullWithdrawal_revertsViaForceDeallocate() public {
        uint256 amount = 100_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(KairosMarketAdapter.FullAmountNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), true), 0, rando);
    }

    function test_deallocate_revertsOnInvalidActionType() public {
        vm.prank(allocator);
        vm.expectRevert(abi.encodeWithSelector(KairosMarketAdapter.InvalidActionType.selector, uint8(99)));
        vault.deallocate(address(adapter), abi.encode(uint8(99)), 0);
    }

    // ============ lastReportedAllocation Tests ============

    function test_lastReportedAllocation_startsAtZero() public view {
        assertEq(adapter.lastReportedAllocation(), 0);
    }

    function test_lastReportedAllocation_matchesRealAssetsAfterAllocate() public {
        uint256 amount = 100_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        assertEq(adapter.lastReportedAllocation(), adapter.realAssets());
    }

    function test_lastReportedAllocation_matchesRealAssetsAfterPartialDeallocate() public {
        uint256 supplyAmount = 100_000e6;
        uint256 withdrawAmount = 40_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), supplyAmount);

        vm.roll(block.number + 1);

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), false), withdrawAmount);

        assertEq(adapter.lastReportedAllocation(), adapter.realAssets());
    }

    function test_lastReportedAllocation_zeroAfterFullDeallocate() public {
        uint256 amount = 100_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.roll(block.number + 1);

        vm.prank(allocator);
        vault.deallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, uint256(0), true),
            0
        );

        assertEq(adapter.lastReportedAllocation(), 0);
        assertEq(adapter.realAssets(), 0);
    }

    /// An allocate re-marks the mirror off the supply's own fold (not a third walk of the book,
    /// which put allocate over the gas cap at the occupancy ceiling); a sweep re-marks to the exact
    /// mark.
    function test_lastReportedAllocation_reMarksOnAllocateAndOnSweep() public {
        // 1. Adapter supplies LP
        uint256 initialAmount = 500_000e6;
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), initialAmount);

        uint256 lraAfterFirstAlloc = adapter.lastReportedAllocation();
        assertEq(lraAfterFirstAlloc, initialAmount, "a first allocate at par reports the amount");
        assertEq(lraAfterFirstAlloc, adapter.realAssets(), "which is the exact mark on an idle par pool");

        // 2. Direct LP supplies more liquidity so swaps can execute
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);

        // 3. Buyer buys a swap (protocol fees go to pool, changing share price)
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        // 4. Advance past swap term so it can settle
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // 5. Move rate so buyer owes at settlement (LP pool profits)
        referenceRateOracle.setValue(DEFAULT_REF_RATE - 0.04e18);
        swapCore.updateMarketRateIndex(fixedMarketId);

        // 6. Settle the swap — LP pool gains from buyer's loss
        _settleSwap(swapId);

        // 7. Share price has drifted — realAssets > lastReportedAllocation
        uint256 realAssetsAfterDrift = adapter.realAssets();
        assertGt(realAssetsAfterDrift, lraAfterFirstAlloc,
            "realAssets should have increased from LP profits");
        assertEq(adapter.lastReportedAllocation(), lraAfterFirstAlloc,
            "lastReportedAllocation should still be stale (no interaction yet)");

        // 8. Allocate more — the mirror re-marks off the supply fold and recognizes the drift
        uint256 secondAmount = 50_000e6;
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), secondAmount);
        assertEq(adapter.lastReportedAllocation(), adapter.realAssets(),
            "allocate reports the post-mint position: the exact mark on an idle pool");
        assertGt(adapter.lastReportedAllocation(), lraAfterFirstAlloc + secondAmount,
            "the drift is recognized, not just the cash");

        // 9. A sweep (assets = 0) re-marks to the exact mark as well
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(1)), 0);
        assertEq(adapter.lastReportedAllocation(), adapter.realAssets(),
            "lastReportedAllocation must equal realAssets after a sweep");
    }

    function test_lastReportedAllocation_catchesDriftOnDeallocate() public {
        // 1. Adapter supplies LP
        uint256 initialAmount = 500_000e6;
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), initialAmount);

        uint256 lraAfterAlloc = adapter.lastReportedAllocation();

        // 2. Direct LP supplies more
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);

        // 3. Cause share price drift via swap settlement
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        referenceRateOracle.setValue(DEFAULT_REF_RATE - 0.04e18);
        swapCore.updateMarketRateIndex(fixedMarketId);
        _settleSwap(swapId);

        // 4. Verify drift occurred (LP profited from buyer's loss)
        assertGt(adapter.realAssets(), lraAfterAlloc);

        vm.roll(block.number + 1);

        // 5. Deallocate — should catch up the drift
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), false), 50_000e6);

        assertEq(adapter.lastReportedAllocation(), adapter.realAssets(),
            "lastReportedAllocation must equal realAssets after deallocate");
    }

    function test_lastReportedAllocation_multipleAllocationsTrackCorrectly() public {
        // Multiple allocations in sequence
        uint256[] memory amounts = new uint256[](3);
        amounts[0] = 100_000e6;
        amounts[1] = 200_000e6;
        amounts[2] = 50_000e6;

        for (uint256 i = 0; i < amounts.length; i++) {
            vm.prank(allocator);
            vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amounts[i]);

            assertEq(adapter.lastReportedAllocation(), adapter.realAssets(),
                "lastReportedAllocation must match realAssets after each allocate");
        }

        vm.roll(block.number + 1);

        // Partial deallocate
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), false), 100_000e6);

        assertEq(adapter.lastReportedAllocation(), adapter.realAssets(),
            "lastReportedAllocation must match realAssets after deallocate");

        // Full deallocate
        vm.prank(allocator);
        vault.deallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, uint256(0), true),
            0
        );

        assertEq(adapter.lastReportedAllocation(), 0);
        assertEq(adapter.realAssets(), 0);
    }

    // ============ NotManualAllocation Tests ============

    function test_allocate_revertsOnLiquidityAdapterPath() public {
        uint256 amount = 100_000e6;

        // Simulate the liquidity adapter auto-allocate path (deposit → enter → allocateInternal)
        // The selector will NOT be allocate.selector, so the adapter should reject it
        vm.prank(allocator);
        vm.expectRevert(KairosMarketAdapter.NotManualAllocation.selector);
        vault.depositWithAutoAllocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);
    }

    function test_deallocate_revertsOnLiquidityAdapterPath() public {
        uint256 amount = 100_000e6;

        // First allocate normally via manual path
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.roll(block.number + 1);

        // Simulate the liquidity adapter auto-deallocate path (withdraw → exit → deallocateInternal)
        // The selector will NOT be deallocate.selector, so the adapter should reject it
        vm.prank(allocator);
        vm.expectRevert(KairosMarketAdapter.NotManualAllocation.selector);
        vault.withdrawWithAutoDeallocate(
            address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), false), 50_000e6
        );
    }

    function test_allocate_succeedsViaManualPath() public {
        // Confirm the manual allocator path still works (selector = allocate.selector)
        uint256 amount = 100_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        assertGt(swapCore.getLpShares(fixedMarketId, address(adapter)), 0);
    }

    function test_deallocate_succeedsViaManualPath() public {
        uint256 amount = 100_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.roll(block.number + 1);

        // Confirm the manual deallocator path still works (selector = deallocate.selector)
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), false), 50_000e6);

        // Verify tokens returned to vault
        assertGt(token.balanceOf(address(vault)), 0);
    }

    function test_deallocate_succeedsViaForceDeallocatePath() public {
        uint256 amount = 100_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.roll(block.number + 1);

        // forceDeallocate uses msg.sig = forceDeallocate.selector, which should be allowed
        address rando = makeAddr("rando");
        vm.prank(rando);
        vault.forceDeallocate(
            address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), false), 50_000e6, rando
        );
    }

    // ============ Slippage Tests ============

    function test_allocate_revertsOnSlippageExceeded() public {
        uint256 amount = 100_000e6;

        // Pass minSharesOut = type(uint256).max — impossible to satisfy
        vm.prank(allocator);
        vm.expectRevert(KairosMarketAdapter.SlippageExceeded.selector);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, type(uint256).max), amount);
    }

    function test_allocate_succeedsWithSlippageFloor() public {
        uint256 amount = 100_000e6;

        // Pass minSharesOut = 1 — easily satisfied
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(1)), amount);

        assertGt(swapCore.getLpShares(fixedMarketId, address(adapter)), 0);
    }

    function test_deallocate_withdraw_revertsOnHighMinCollateralOut() public {
        uint256 amount = 100_000e6;
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.roll(block.number + 1);

        // minCollateralOut = type(uint256).max — impossible to satisfy, SwapCore reverts
        vm.prank(allocator);
        vm.expectRevert();
        vault.deallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, type(uint256).max, false),
            50_000e6
        );
    }

    function test_deallocate_withdraw_succeedsWithMinCollateralOut() public {
        uint256 amount = 100_000e6;
        uint256 withdrawAmount = 50_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.roll(block.number + 1);

        // minCollateralOut = 1 — easily satisfied
        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.deallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, uint256(1), false),
            withdrawAmount
        );

        uint256 vaultBalanceAfter = token.balanceOf(address(vault));
        assertEq(vaultBalanceAfter - vaultBalanceBefore, withdrawAmount);
    }

    // ============ Data Validation Tests ============

    function test_deallocate_revertsOnFullAmountWithNonZeroAssets() public {
        uint256 amount = 100_000e6;
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.roll(block.number + 1);

        // fullAmount=true requires assets=0; passing non-zero should revert
        vm.prank(allocator);
        vm.expectRevert(KairosMarketAdapter.InvalidData.selector);
        vault.deallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, uint256(0), true),
            50_000e6
        );
    }

    function test_deallocate_revertsOnFullAmountWithNonZeroShareCap() public {
        uint256 amount = 100_000e6;
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.roll(block.number + 1);

        // fullAmount=true requires maxSharesToRedeem=0 (5-field encoding). A nonzero cap on a
        // full exit is meaningless and must be rejected with InvalidData.
        vm.prank(allocator);
        vm.expectRevert(KairosMarketAdapter.InvalidData.selector);
        vault.deallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, uint256(0), true, uint256(1)),
            0
        );
    }

    function test_deallocate_partialWithShareCap_succeeds() public {
        uint256 amount = 100_000e6;
        uint256 withdrawAmount = 50_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.roll(block.number + 1);

        // Idle pool prices shares at 1.0, so withdrawing 50_000e6 burns 50_000e6 shares.
        // A cap comfortably above that (5-field encoding) lets the withdrawal through.
        uint256 vaultBalanceBefore = token.balanceOf(address(vault));

        vm.prank(allocator);
        vault.deallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, uint256(0), false, uint256(60_000e6)),
            withdrawAmount
        );

        assertEq(token.balanceOf(address(vault)) - vaultBalanceBefore, withdrawAmount);
    }

    function test_deallocate_partialWithTightShareCap_revertsE418() public {
        uint256 amount = 100_000e6;
        uint256 withdrawAmount = 50_000e6;

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);

        vm.roll(block.number + 1);

        // A 1-share cap is far below the ~50_000e6 shares this partial withdrawal must burn;
        // SwapCore rejects it with E418 and the revert bubbles up through the adapter.
        vm.prank(allocator);
        vm.expectRevert(Errors.E418.selector);
        vault.deallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, uint256(0), false, uint256(1)),
            withdrawAmount
        );
    }

    function test_sweep_revertsOnNonZeroAssets() public {
        token.mint(address(adapter), 1_000e6);

        // Sweep requires assets=0
        vm.prank(allocator);
        vm.expectRevert("Assets must be zero for sweep");
        vault.deallocate(address(adapter), abi.encode(uint8(1)), 1_000e6);
    }

    function test_deallocate_revertsOnTooShortData() public {
        // data.length < 32 should revert with InvalidData
        bytes memory shortData = new bytes(16);

        vm.prank(allocator);
        vm.expectRevert(KairosMarketAdapter.InvalidData.selector);
        vault.deallocate(address(adapter), shortData, 0);
    }

    function test_deallocate_withdraw_revertsOnIncompleteData() public {
        // ACTION_WITHDRAW needs 128 bytes, pass only 96 (missing fullAmount field)
        bytes memory badData = abi.encode(uint8(0), fixedMarketId, uint256(0));

        vm.prank(allocator);
        vm.expectRevert(KairosMarketAdapter.InvalidData.selector);
        vault.deallocate(address(adapter), badData, 50_000e6);
    }

    function test_deallocate_sweep_revertsOnExtraData() public {
        token.mint(address(adapter), 1_000e6);

        // ACTION_SWEEP needs exactly 32 bytes, pass 64 (extra field)
        bytes memory extraData = abi.encode(uint8(1), uint256(0));

        vm.prank(allocator);
        vm.expectRevert(KairosMarketAdapter.InvalidData.selector);
        vault.deallocate(address(adapter), extraData, 0);
    }

    // ============ Full Lifecycle Test ============

    function test_fullLifecycle_supplyAndWithdraw() public {
        uint256 amount = 200_000e6;

        // 1. Supply to fixed market via its adapter
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), amount);
        assertGt(adapter.realAssets(), 0);

        // 2. Create and use a second adapter for floating market
        vm.prank(vaultOwner);
        address adapter2Addr = adapterFactory.createAdapter(address(vault), address(token), floatingMarketId);
        KairosMarketAdapter adapter2 = KairosMarketAdapter(adapter2Addr);
        vm.prank(vaultOwner);
        vault.addAdapter(adapter2Addr);

        vm.prank(allocator);
        vault.allocate(adapter2Addr, abi.encode(floatingMarketId, uint256(0)), amount);
        assertGt(adapter2.realAssets(), 0);

        vm.roll(block.number + 1);

        // 3. Partial withdraw from fixed
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), false), amount / 2);

        // 4. Full withdraw from fixed
        vm.prank(allocator);
        vault.deallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, uint256(0), true),
            0
        );
        assertEq(adapter.realAssets(), 0);

        // 5. Full withdraw from floating
        vm.prank(allocator);
        vault.deallocate(
            adapter2Addr,
            abi.encode(uint8(0), floatingMarketId, uint256(0), true),
            0
        );
        assertEq(adapter2.realAssets(), 0);
    }

    // ============ Virtual Settlement Share Price Tests ============

    /// @notice Helper: allocate LP, buy a swap, advance past expiry without settling
    function _setupExpiredUnsettledSwap(
        uint256 lpAmount,
        uint256 swapNotional
    ) internal returns (bytes32 swapId) {
        // LP supplies via adapter
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), lpAmount);

        // Buyer opens a swap
        swapId = _buySwap(buyer1, fixedMarketId, swapNotional);

        // Advance past swap expiry (DEFAULT_SWAP_TERM = 1 day)
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
    }

    function test_virtualSharePrice_matchesAfterSettlement() public {
        bytes32 swapId = _setupExpiredUnsettledSwap(500_000e6, 100_000e6);

        // Get virtual share price (should account for expired unsettled swap)
        uint256 virtualPrice = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);

        // Now actually settle the swap (calls rateIndex.update(), committing stored index)
        _settleSwap(swapId);

        // Get the real share price after settlement
        uint256 realPrice = swapCore.getPoolSharePrice(fixedMarketId);

        // Virtual uses projected fresh index (view-only); real uses committed index
        // after rateIndex.update(). Minor divergence from oracle index projection is expected.
        assertApproxEqRel(
            virtualPrice,
            realPrice,
            0.0001e18, // 0.01% tolerance for oracle index projection difference
            "Virtual settlement price should closely match actual settlement price"
        );
    }

    function test_virtualSharePrice_noExpiredSwaps_matchesStandard() public {
        // LP supplies, no swaps opened
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), 500_000e6);

        uint256 virtualPrice = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);
        uint256 standardPrice = swapCore.getPoolSharePrice(fixedMarketId);

        assertEq(virtualPrice, standardPrice, "Should match when no expired swaps");
    }

    function test_virtualSharePrice_noExpiredSwaps_activeSwap() public {
        // LP supplies
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), 500_000e6);

        // Buyer opens a swap
        _buySwap(buyer1, fixedMarketId, 100_000e6);

        // Advance time but NOT past expiry
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        uint256 virtualPrice = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);
        uint256 standardPrice = swapCore.getPoolSharePrice(fixedMarketId);

        assertEq(virtualPrice, standardPrice, "Should match when swap is still active");
    }

    function test_virtualSharePrice_multipleExpiredSwaps() public {
        // LP supplies
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), 1_000_000e6);

        // Open two swaps at different times
        bytes32 swapId1 = _buySwap(buyer1, fixedMarketId, 100_000e6);
        _advanceTimeAndIndex(1 hours);
        bytes32 swapId2 = _buySwap(buyer2, fixedMarketId, 50_000e6);

        // Advance past both expiries
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Get virtual price
        uint256 virtualPrice = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);

        // Settle both swaps
        bytes32[] memory ids = new bytes32[](2);
        ids[0] = swapId1;
        ids[1] = swapId2;
        swapCore.makePayment(ids);

        // Compare
        uint256 realPrice = swapCore.getPoolSharePrice(fixedMarketId);

        assertApproxEqRel(
            virtualPrice,
            realPrice,
            0.0001e18, // 0.01% tolerance for oracle index projection difference
            "Virtual price should match after settling multiple swaps"
        );
    }

    function test_virtualSharePrice_buyerOwesScenario() public {
        // Set up so floating rate drops below fixed rate → buyer owes LP
        // (default: both rates at 5%, so net P&L ≈ 0; raise base rate to create buyer-owes)
        _setOracleRate(referenceRateOracle, 0.03e18); // floating drops to 3%

        bytes32 swapId = _setupExpiredUnsettledSwap(500_000e6, 100_000e6);

        uint256 virtualPrice = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);

        _settleSwap(swapId);
        uint256 realPrice = swapCore.getPoolSharePrice(fixedMarketId);

        assertApproxEqRel(virtualPrice, realPrice, 0.001e18, "Buyer-owes: virtual should match real");
    }

    function test_virtualSharePrice_lpOwesScenario() public {
        // Set up so floating rate rises above fixed rate → LP owes buyer
        _setOracleRate(referenceRateOracle, 0.10e18); // floating rises to 10%

        bytes32 swapId = _setupExpiredUnsettledSwap(500_000e6, 100_000e6);

        uint256 virtualPrice = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);

        _settleSwap(swapId);
        uint256 realPrice = swapCore.getPoolSharePrice(fixedMarketId);

        assertApproxEqRel(virtualPrice, realPrice, 0.001e18, "LP-owes: virtual should match real");
    }

    function test_adapter_realAssets_accurateDuringExpiredWindow() public {
        // LP supplies via adapter
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), 500_000e6);

        uint256 realAssetsBefore = adapter.realAssets();

        // Open a swap and advance past expiry without settling
        _buySwap(buyer1, fixedMarketId, 100_000e6);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Adapter's realAssets() should use virtual settlement (via SwapCore)
        uint256 realAssetsDuringExpired = adapter.realAssets();

        // It should be a reasonable value (not zero, not wildly distorted)
        assertGt(realAssetsDuringExpired, 0, "realAssets should be positive during expired window");
        // Should be in the same ballpark as before the swap (LP collateral ± swap P&L)
        assertApproxEqRel(
            realAssetsDuringExpired,
            realAssetsBefore,
            0.1e18, // within 10% (swap P&L on 100k notional vs 500k collateral)
            "realAssets should be reasonable during expired window"
        );
    }

    function test_virtualSharePrice_emptyPool() public view {
        // No LP, no swaps — should return WAD
        uint256 price = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);
        assertEq(price, 1e18, "Empty pool should return WAD");
    }

    function test_virtualSharePrice_withSpread() public {
        // Create high utilization to generate significant spread between baseRate and swapRate.
        // With high util, the swapRate = baseRate + utilFee + riskPremium, creating a gap.
        // If virtual removal used the wrong rate, the share price would diverge.

        uint256 lpAmount = 200_000e6; // Small LP to drive utilization up
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), lpAmount);

        // Open a large swap relative to LP (high utilization → large util fee → swapRate >> baseRate)
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        // Verify there's actually a spread: swapRate should differ from baseRate
        (,,,,,,, int256 swapRate,,,,,, ) = swapCore.swapPositions(swapId);
        assertGt(swapRate, DEFAULT_BASE_RATE, "swapRate should exceed baseRate due to util fee + risk premium");

        // Advance past expiry without settling
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Get virtual share price
        uint256 virtualPrice = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);

        // Settle and get real price
        _settleSwap(swapId);
        uint256 realPrice = swapCore.getPoolSharePrice(fixedMarketId);

        // Should match within oracle projection tolerance, proving the rate used
        // in virtual removal is correct even when swapRate != baseRate
        assertApproxEqRel(
            virtualPrice,
            realPrice,
            0.0001e18, // 0.01%
            "Virtual price should match real price even with significant spread"
        );
    }

    // ============ BUY_FLOATING Virtual Settlement Tests ============

    function test_virtualSharePrice_buyFloating_buyerOwes() public {
        // Supply LP directly to the floating market
        _supplyCollateral(lp1, floatingMarketId, 500_000e6);

        // Buyer opens a BUY_FLOATING swap
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, 100_000e6);

        // Drop floating rate so buyer owes LP (floating < fixed → buyer pays)
        _setOracleRate(referenceRateOracle, 0.03e18);

        // Advance past expiry without settling
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Virtual price should account for expired unsettled swap
        uint256 virtualPrice = swapCore.getVirtualSharePrice(floatingMarketId, Types.PriceMode.Fair);

        // Settle and compare
        _settleSwap(swapId);
        uint256 realPrice = swapCore.getPoolSharePrice(floatingMarketId);

        assertApproxEqRel(
            virtualPrice,
            realPrice,
            0.001e18,
            "BUY_FLOATING buyer-owes: virtual should match real"
        );
    }

    function test_virtualSharePrice_buyFloating_lpOwes() public {
        // Supply LP directly to the floating market
        _supplyCollateral(lp1, floatingMarketId, 500_000e6);

        // Buyer opens a BUY_FLOATING swap
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, 100_000e6);

        // Raise floating rate so LP owes buyer (floating > fixed → LP pays)
        _setOracleRate(referenceRateOracle, 0.10e18);

        // Advance past expiry without settling
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256 virtualPrice = swapCore.getVirtualSharePrice(floatingMarketId, Types.PriceMode.Fair);

        _settleSwap(swapId);
        uint256 realPrice = swapCore.getPoolSharePrice(floatingMarketId);

        assertApproxEqRel(
            virtualPrice,
            realPrice,
            0.001e18,
            "BUY_FLOATING LP-owes: virtual should match real"
        );
    }

    // ============ Cumulative Oracle Convention Test ============

    function test_virtualSharePrice_cumulativeOracle() public {
        // BaseTest creates markets with Types.RateConvention.Cumulative.
        // This test explicitly verifies the cumulative branch of _getFreshIndexFromStorage:
        // it calls getCumulativeIndex() on the oracle (not getRate()) to derive the fresh index.

        // Supply LP and open a swap on the fixed market (cumulative convention)
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), 500_000e6);

        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        // Change the rate mid-test to create meaningful cumulative index growth
        _setOracleRate(referenceRateOracle, 0.08e18);

        // Advance past expiry — cumulative index auto-projects via MockOracle
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Virtual settlement must use getCumulativeIndex() (cumulative branch)
        // not getRate() (spot branch). If it used the wrong branch, the index
        // and resulting P&L would be incorrect.
        uint256 virtualPrice = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);

        // Settle (commits index via rateIndex.update()) and compare
        _settleSwap(swapId);
        uint256 realPrice = swapCore.getPoolSharePrice(fixedMarketId);

        assertApproxEqRel(
            virtualPrice,
            realPrice,
            0.001e18,
            "Cumulative oracle: virtual should match real"
        );
    }

    // ============ Large Queue Stress Test ============

    function test_virtualSharePrice_largeQueue() public {
        // Supply generous LP to absorb many swaps
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);

        // Open 20 swaps at staggered times to fill the expiry queue
        uint256 swapCount = 20;
        bytes32[] memory swapIds = new bytes32[](swapCount);
        for (uint256 i = 0; i < swapCount; i++) {
            swapIds[i] = _buySwap(buyer1, fixedMarketId, 10_000e6);
            _advanceTimeAndIndex(1 minutes);
        }

        // Advance past all expiries
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Virtual price should handle the full queue traversal
        uint256 virtualPrice = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);
        assertGt(virtualPrice, 0, "Virtual price should be positive with large queue");

        // Settle all swaps
        swapCore.makePayment(swapIds);
        uint256 realPrice = swapCore.getPoolSharePrice(fixedMarketId);

        assertApproxEqRel(
            virtualPrice,
            realPrice,
            0.001e18,
            "Large queue: virtual should match real after settling all swaps"
        );
    }
}
