// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapter.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapterFactory.sol";
import "../../contracts/lib/Errors.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title BuyerAdapterBatchRemoveSettled
/// @notice Regression coverage for finding M-02: a tail of zero-value (e.g. liquidated) settled swaps
///         could not be cleared from adapter tracking once the vault allocation hit zero.
///
///         The MockVaultV2 used here runs with `trackAllocations` ENABLED, so it applies the adapter's
///         signed `change` to a per-id allocation and reverts `ZeroAllocation` on a deallocate against
///         an already-zeroed id — the behavior of real Morpho VaultV2.deallocateInternal() that the
///         pre-existing mock did not model (it discarded `change` entirely). The allocation is the
///         outstanding cost basis — nonzero while anything is tracked, released per prune, blind to
///         the mark — and with the empty-ids no-op once truly empty it keeps every cleanup path
///         clear of that guard.
contract BuyerAdapterBatchRemoveSettledTest is BaseTest {
    using stdStorage for StdStorage;

    MockVaultV2Factory public vaultFactory;
    MockVaultV2 public vault;
    KairosBuyerAdapterFactory public adapterFactory;
    KairosBuyerAdapter public adapter; // scoped to floatingMarketId (buyer-liquidation path)

    address public vaultOwner;
    address public allocator;

    uint256 internal constant NOTIONAL = 100_000e6;

    /// @dev tokensConsumed of every buy through the helpers below, in order.
    uint256[] internal buyCosts;

    function setUp() public override {
        super.setUp();

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");

        vaultFactory = new MockVaultV2Factory();
        vault = MockVaultV2(vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt1")));

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        // Model real VaultV2's cap accounting + ZeroAllocation revert for this suite.
        vault.setTrackAllocations(true);
        vm.stopPrank();

        adapterFactory = new KairosBuyerAdapterFactory(address(swapCore));

        vm.prank(vaultOwner);
        adapter = KairosBuyerAdapter(
            adapterFactory.createAdapter(address(vault), address(token), 50, floatingMarketId)
        );
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));

        token.mint(address(vault), 10_000_000e6);
        _supplyCollateral(lp1, floatingMarketId, 5_000_000e6);
    }

    // ============ Helpers ============

    /// @dev Buys `count` floating-market swaps through the adapter and returns their ids.
    function _buySwaps(uint256 count) internal returns (bytes32[] memory) {
        for (uint256 i; i < count; i++) {
            uint256 before = token.balanceOf(address(vault));
            vm.prank(allocator);
            vault.buySwap(address(adapter), floatingMarketId, NOTIONAL, NOTIONAL / 5);
            buyCosts.push(before - token.balanceOf(address(vault)));
        }
        return adapter.getSwapIds();
    }

    /// @dev Floating buyers pay floating, receive fixed. A large reference-rate spike pushes every
    ///      open floating buyer's obligation past their posted collateral, making them all
    ///      buyer-liquidatable in one shot.
    function _spikeBuyerLiquidatable() internal {
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        referenceRateOracle.setValue(DEFAULT_REF_RATE * 30);
        swapCore.updateMarketRateIndex(floatingMarketId);
    }

    /// @dev Liquidates each swap. Buyer-side liquidation force-settles the swap, pays the bounty to
    ///      the liquidator, and transfers nothing to the adapter — leaving a settled, zero-escrow,
    ///      zero-payout position that is still tracked in the adapter's _swapIds.
    function _liquidate(bytes32[] memory ids) internal {
        for (uint256 i; i < ids.length; i++) {
            vm.prank(liquidator);
            swapCore.liquidateSwap(ids[i]);
        }
    }

    function _settledZeroValue(bytes32 swapId) internal view returns (bool) {
        (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        return settled && swapCore.escrowedCollateral(swapId) == 0 && swapCore.getBuyerSettlementValue(swapId) == 0;
    }

    /// @dev Market whose entry-block closeout already consumes the whole buyer collateral: 2x
    ///      leverage, no liquidation bounty (the closeout never drops below the bounty) and a risk
    ///      premium above the base rate, so the remaining-term spread owed at entry,
    ///      utilFee + rp, is at least the posted (base + utilFee + rp) / 2. A freshly bought
    ///      BUY_FIXED swap on it values to zero through getBuyerSettlementValue's closeout min
    ///      (which excludes the early-exit fee). Returns a fresh adapter on the same
    ///      allocation-tracking vault.
    function _deployZeroEntryMarketAdapter() internal returns (bytes32 zeroMarketId, KairosBuyerAdapter zeroAdapter) {
        MockOracle fatPremiumOracle = new MockOracle();
        fatPremiumOracle.setValue(0.06e18);
        (zeroMarketId, ) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
            address(token),
            2e18, // 2x leverage
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true, // earlyExitAllowed
            1e18, // 100% early-exit fee
            0, // liquidationIncentive: no bounty
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(fatPremiumOracle),
            address(fatPremiumOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
        _supplyCollateral(lp2, zeroMarketId, 5_000_000e6);

        vm.prank(vaultOwner);
        zeroAdapter = KairosBuyerAdapter(
            adapterFactory.createAdapter(address(vault), address(token), 50, zeroMarketId)
        );
        vm.prank(vaultOwner);
        vault.addAdapter(address(zeroAdapter));
    }

    /// @dev Buys one swap on the zero-entry market and asserts the mechanism engaged: live, real
    ///      collateral posted, no bounty, valued at zero in its entry block.
    function _buyZeroEntry(bytes32 zeroMarketId, KairosBuyerAdapter zeroAdapter) internal returns (bytes32 swapId) {
        uint256 before = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.buySwap(address(zeroAdapter), zeroMarketId, NOTIONAL, NOTIONAL / 5);
        buyCosts.push(before - token.balanceOf(address(vault)));
        bytes32[] memory ids = zeroAdapter.getSwapIds();
        swapId = ids[ids.length - 1];
        (, , bool settled, , uint256 collateralBalance, , , , , , , , , uint256 bounty) =
            swapCore.swapPositions(swapId);
        assertFalse(settled, "live");
        assertGt(collateralBalance, 0, "real collateral posted");
        assertEq(bounty, 0, "no bounty floor");
        assertEq(swapCore.getBuyerSettlementValue(swapId), 0, "entry-block closeout consumes all collateral");
    }

    /// @dev Reference index rallies mid-term: the BUY_FIXED buyer (pays fixed, receives floating)
    ///      moves back into the money.
    function _rally(bytes32 marketId) internal {
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        referenceRateOracle.setValue(DEFAULT_REF_RATE * 30);
        swapCore.updateMarketRateIndex(marketId);
    }

    // ============ One-at-a-time cleanup never bricks ============

    /// @notice Removing zero-value settled swaps one per deallocate never bricks: each prune
    ///         releases exactly that swap's cost, so the allocation stays at the cost still tracked —
    ///         nonzero, passing the ZeroAllocation guard — and reaches zero with the last prune.
    ///         (Pre-M-02, the first prune zeroed the allocation and the second reverted.)
    function test_oneAtATimeRemoveSettled_releasesEachCost() public {
        bytes32[] memory ids = _buySwaps(3);
        bytes32 adapterId = adapter.adapterId();
        uint256 c0 = buyCosts[0];
        uint256 c1 = buyCosts[1];
        uint256 c2 = buyCosts[2];
        assertEq(vault.allocation(adapterId), c0 + c1 + c2, "allocation is the spend");

        _spikeBuyerLiquidatable();
        _liquidate(ids);

        // All three are settled, zero-escrow, zero-NAV — yet still tracked, so their cost is still
        // allocated (liquidation never touched the adapter/vault).
        for (uint256 i; i < ids.length; i++) assertTrue(_settledZeroValue(ids[i]));
        assertEq(adapter.getSwapIds().length, 3);
        assertEq(vault.allocation(adapterId), c0 + c1 + c2);

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), ids[0]), 0);
        assertEq(adapter.getSwapIds().length, 2);
        assertEq(vault.allocation(adapterId), c1 + c2, "first prune releases its cost");

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), ids[1]), 0);
        assertEq(adapter.getSwapIds().length, 1, "second swap pruned");
        assertEq(vault.allocation(adapterId), c2);

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), ids[2]), 0);
        assertEq(adapter.getSwapIds().length, 0, "third swap pruned; tracking empty");
        assertEq(adapter.totalTrackedSwaps(), 0);
        assertEq(vault.allocation(adapterId), 0, "allocation released with the last prune");
        assertEq(adapter.totalCostBasis(), 0);
    }

    // ============ The fix: batch-remove clears the whole tail in one call ============

    /// @notice batchRemoveSettled (actionType 6) prunes every settled zero-escrow swap in a single
    ///         deallocate, so the allocation is still nonzero for the one guard check the vault runs.
    function test_batchRemoveSettled_clearsAllZeroValueSwapsInOneCall() public {
        bytes32[] memory ids = _buySwaps(3);
        bytes32 adapterId = adapter.adapterId();

        _spikeBuyerLiquidatable();
        _liquidate(ids);

        assertEq(adapter.getSwapIds().length, 3);
        assertGt(vault.allocation(adapterId), 0);

        // One call clears all three.
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(6)), 0);

        assertEq(adapter.getSwapIds().length, 0, "all stale swaps pruned in one batch call");
        assertEq(adapter.totalTrackedSwaps(), 0);
        assertEq(vault.allocation(adapterId), 0);
        assertEq(adapter.lastReportedAllocation(), 0);
    }

    /// @notice After a one-at-a-time prune, a single batchRemoveSettled clears the remaining tail
    ///         directly — no fresh allocation required — and releases the rest of the cost.
    function test_batchRemoveSettled_clearsTailAfterOnePrune() public {
        bytes32[] memory ids = _buySwaps(3);
        bytes32 adapterId = adapter.adapterId();

        _spikeBuyerLiquidatable();
        _liquidate(ids);

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), ids[0]), 0);
        assertEq(vault.allocation(adapterId), buyCosts[1] + buyCosts[2]);
        assertEq(adapter.getSwapIds().length, 2);

        // A single batch-remove clears the tail — no fresh buySwap needed.
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(6)), 0);

        assertEq(adapter.getSwapIds().length, 0, "tail cleared");
        assertEq(adapter.totalTrackedSwaps(), 0);
        assertEq(vault.allocation(adapterId), 0, "allocation released with tracking empty");
    }

    // ============ Mark swings never move the allocation ============

    /// @notice A live buyer swap already worth zero keeps its full cost allocated: a cap that
    ///         counted the mark would free room to spend more on a losing position. batchRemoveSettled
    ///         skips the unsettled id; once it settles with no escrow, the prune releases its cost.
    function test_liveZeroValueSwap_keepsCost_thenSettledCleanupSucceeds() public {
        bytes32[] memory ids = _buySwaps(1);
        bytes32 adapterId = adapter.adapterId();
        uint256 cost = buyCosts[0];
        assertEq(vault.allocation(adapterId), cost);

        // Spike so the live buyer swap is underwater and marks to zero — but do NOT liquidate yet.
        _spikeBuyerLiquidatable();
        (, , bool settledBefore, , , , , , , , , , ,) = swapCore.swapPositions(ids[0]);
        assertFalse(settledBefore, "swap is still live");
        assertEq(swapCore.getBuyerSettlementValue(ids[0]), 0, "live swap already worth zero");

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(6)), 0);
        assertEq(adapter.getSwapIds().length, 1, "live swap remains tracked");
        assertEq(vault.allocation(adapterId), cost, "a zero mark does not free cap");

        _liquidate(ids);
        assertTrue(_settledZeroValue(ids[0]));

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), ids[0]), 0);
        assertEq(adapter.getSwapIds().length, 0, "settled zero-value swap pruned");
        assertEq(adapter.totalTrackedSwaps(), 0);
        assertEq(vault.allocation(adapterId), 0, "cost released with tracking empty");
    }

    /// @notice A live swap marks to zero and later recovers: the allocation stays at its cost the
    ///         whole way, and every deallocate commits (the allocation never reaches zero while the
    ///         swap is tracked, so VaultV2's ZeroAllocation guard never binds).
    function test_liveSwapMarkToZeroAndBack_allocationStaysAtCost() public {
        bytes32[] memory ids = _buySwaps(1);
        bytes32 adapterId = adapter.adapterId();
        uint256 cost = buyCosts[0];

        _spikeBuyerLiquidatable();
        assertEq(swapCore.getBuyerSettlementValue(ids[0]), 0, "live swap marked to zero");
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(6)), 0);
        assertEq(vault.allocation(adapterId), cost);
        assertEq(adapter.lastReportedAllocation(), cost, "mirror matches the vault");

        // The live swap is worth something again. Simulated via mock: a real reversal can't be
        // staged here because the spike was snapshotted into the monotone cumulative index.
        vm.mockCall(
            address(swapCore),
            abi.encodeWithSelector(bytes4(keccak256("getBuyerSettlementValue(bytes32)")), ids[0]),
            abi.encode(uint256(777e6))
        );

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(6)), 0);
        assertEq(vault.allocation(adapterId), cost, "recovery does not enter the allocation");
        assertEq(adapter.lastReportedAllocation(), cost, "mirror stays in lockstep");

        vm.clearMockedCalls();
    }

    // ============ Allocate channel: a zero entry-block mark still allocates its cost ============

    /// @notice The GA-90 shape: a swap whose entry-block closeout consumes its collateral marks to
    ///         zero the moment it is bought, yet the vault's cap still sees everything it spent. A
    ///         mark-based allocation would have recorded nothing and let the allocator keep buying.
    function test_allocate_zeroEntryValue_allocatesFullCost() public {
        (bytes32 zeroMarketId, KairosBuyerAdapter zeroAdapter) = _deployZeroEntryMarketAdapter();
        bytes32 adapterId = zeroAdapter.adapterId();

        _buyZeroEntry(zeroMarketId, zeroAdapter);
        uint256 cost = buyCosts[0];
        assertEq(zeroAdapter.realAssets(), 0, "adapter NAV is zero at entry");
        assertGt(cost, 0, "the buy spent real tokens");
        assertEq(vault.allocation(adapterId), cost, "the cap sees the spend");
        assertEq(zeroAdapter.lastReportedAllocation(), cost, "mirror in lockstep");

        _rally(zeroMarketId);
        assertGt(zeroAdapter.realAssets(), 0, "position recovered");
        vm.prank(allocator);
        vault.deallocate(address(zeroAdapter), abi.encode(uint8(6)), 0);
        assertEq(vault.allocation(adapterId), cost, "recovery does not enter the allocation");
    }

    /// @notice The cap binds on spend. With the vault's absolute cap enforced, buys of swaps that
    ///         mark to zero at entry stop once their cost reaches the cap. realAssets() stays at zero
    ///         throughout, so a mark-based allocation never reached the cap and the buys never stopped.
    function test_absoluteCap_stopsSpendingOnZeroMarkBuys() public {
        (bytes32 zeroMarketId, KairosBuyerAdapter zeroAdapter) = _deployZeroEntryMarketAdapter();
        bytes32 adapterId = zeroAdapter.adapterId();
        bytes memory idData = abi.encode("this", address(zeroAdapter));
        assertEq(keccak256(idData), adapterId, "cap id is the adapter id");
        vm.startPrank(vaultOwner);
        vault.increaseAbsoluteCap(idData, type(uint256).max);
        vault.setEnforceAbsoluteCaps(true);
        vm.stopPrank();

        _buyZeroEntry(zeroMarketId, zeroAdapter);
        uint256 cap = (buyCosts[0] * 5) / 2; // room for two buys, not three
        vm.prank(vaultOwner);
        vault.decreaseAbsoluteCap(idData, cap);

        _buyZeroEntry(zeroMarketId, zeroAdapter);
        assertEq(zeroAdapter.realAssets(), 0, "the mark sees none of the spend");
        assertEq(vault.allocation(adapterId), buyCosts[0] + buyCosts[1], "the cap sees all of it");

        vm.prank(allocator);
        vm.expectRevert(MockVaultV2.AbsoluteCapExceeded.selector);
        vault.buySwap(address(zeroAdapter), zeroMarketId, NOTIONAL, NOTIONAL / 5);
        assertLe(vault.allocation(adapterId), cap, "spend held under the cap");
    }

    /// @notice Two zero-entry swaps: each exit releases its own cost, so exiting one leaves the
    ///         other's cost allocated and the report commits; the last exit releases to zero.
    function test_allocate_zeroEntryValue_twoSwaps_individualExitsCommit() public {
        (bytes32 zeroMarketId, KairosBuyerAdapter zeroAdapter) = _deployZeroEntryMarketAdapter();
        bytes32 adapterId = zeroAdapter.adapterId();

        bytes32 a = _buyZeroEntry(zeroMarketId, zeroAdapter);
        bytes32 b = _buyZeroEntry(zeroMarketId, zeroAdapter);
        uint256 ca = buyCosts[0];
        uint256 cb = buyCosts[1];
        assertEq(vault.allocation(adapterId), ca + cb, "both costs allocated");

        _rally(zeroMarketId);

        vm.prank(allocator);
        vault.exitSwapEarly(address(zeroAdapter), a, 0);
        assertEq(zeroAdapter.getSwapIds().length, 1, "a pruned, b still tracked");
        assertEq(vault.allocation(adapterId), cb, "allocation is the survivor's cost");

        vm.prank(allocator);
        vault.exitSwapEarly(address(zeroAdapter), b, 0);
        assertEq(zeroAdapter.getSwapIds().length, 0);
        assertEq(vault.allocation(adapterId), 0, "released with the last exit");
        assertEq(zeroAdapter.lastReportedAllocation(), 0);
    }

    /// @notice A tracked swap's mark swings from zero to its full collateral and back while a second
    ///         buy lands: the allocation only ever moves by what each buy spent.
    function test_allocate_markSwingsDoNotMoveAllocation() public {
        (bytes32 zeroMarketId, KairosBuyerAdapter zeroAdapter) = _deployZeroEntryMarketAdapter();
        bytes32 adapterId = zeroAdapter.adapterId();

        bytes32 a = _buyZeroEntry(zeroMarketId, zeroAdapter);
        uint256 ca = buyCosts[0];
        assertEq(vault.allocation(adapterId), ca);

        // Projected remaining-tenor rate above the swap rate: the closeout forfeits the remaining
        // leg, so the swap marks at its full posted collateral.
        baseSwapRateOracle.setValue(0.2e18);
        (, , , , uint256 collateralBalance, , , , , , , , ,) = swapCore.swapPositions(a);
        assertEq(swapCore.getBuyerSettlementValue(a), collateralBalance, "marks at full collateral");
        vm.prank(allocator);
        vault.deallocate(address(zeroAdapter), abi.encode(uint8(6)), 0);
        assertEq(vault.allocation(adapterId), ca, "a higher mark does not raise the allocation");

        // Back at the entry quote the whole book is worth zero again; the next buy adds its cost.
        baseSwapRateOracle.setValue(DEFAULT_BASE_RATE);
        assertEq(swapCore.getBuyerSettlementValue(a), 0, "marks back to zero");
        _buyZeroEntry(zeroMarketId, zeroAdapter);
        uint256 cb = buyCosts[1];

        assertEq(zeroAdapter.getSwapIds().length, 2);
        assertEq(vault.allocation(adapterId), ca + cb, "allocation is the total spend");
        assertEq(zeroAdapter.lastReportedAllocation(), ca + cb, "mirror in lockstep");
    }

    /// @notice Settling the only tracked swap at expiry through the vault prunes it, forwards the
    ///         payout, and releases its cost so the allocation returns to zero with nothing tracked.
    function test_allocate_zeroEntryValue_expirySettleReleasesCost() public {
        (bytes32 zeroMarketId, KairosBuyerAdapter zeroAdapter) = _deployZeroEntryMarketAdapter();
        bytes32 adapterId = zeroAdapter.adapterId();

        bytes32 a = _buyZeroEntry(zeroMarketId, zeroAdapter);
        assertEq(vault.allocation(adapterId), buyCosts[0]);

        _rally(zeroMarketId);
        _advanceTime(DEFAULT_SWAP_TERM / 2 + 1);
        swapCore.updateMarketRateIndex(zeroMarketId);

        uint256 vaultBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.makePayment(address(zeroAdapter), a);
        uint256 proceeds = token.balanceOf(address(vault)) - vaultBefore;

        assertEq(proceeds, swapCore.settlementPayouts(a), "payout forwarded");
        assertGt(proceeds, 0, "control: the rally leaves a payout to forward");
        assertEq(zeroAdapter.getSwapIds().length, 0, "pruned");
        assertEq(token.balanceOf(address(zeroAdapter)), 0);
        assertEq(vault.allocation(adapterId), 0, "cost released with the last swap");
        assertEq(zeroAdapter.lastReportedAllocation(), 0);
    }

    // ============ Scoping: batch-remove only touches resolved swaps ============

    /// @notice batch-remove skips unsettled swaps — even buyer-liquidatable-but-live ones.
    function test_batchRemoveSettled_skipsUnsettledSwaps() public {
        bytes32[] memory ids = _buySwaps(2);

        _spikeBuyerLiquidatable();

        // Liquidate only the first; the second stays live (liquidatable, but not settled).
        bytes32[] memory toLiquidate = new bytes32[](1);
        toLiquidate[0] = ids[0];
        _liquidate(toLiquidate);

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(6)), 0);

        bytes32[] memory remaining = adapter.getSwapIds();
        assertEq(remaining.length, 1, "live swap must remain tracked");
        assertEq(remaining[0], ids[1], "the surviving id is the unsettled swap");
    }

    /// @notice batch-remove skips settled swaps that still hold escrow — realAssets must keep counting
    ///         their receivable until ACTION_CLAIM_ESCROW resolves them.
    function test_batchRemoveSettled_skipsEscrowedSwaps() public {
        bytes32[] memory ids = _buySwaps(2);

        _spikeBuyerLiquidatable();
        _liquidate(ids);

        // Simulate a stuck escrow on the first settled swap (e.g. blacklisted recipient).
        stdstore
            .target(address(swapCore))
            .sig("escrowedCollateral(bytes32)")
            .with_key(ids[0])
            .checked_write(uint256(2_000e6));

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(6)), 0);

        bytes32[] memory remaining = adapter.getSwapIds();
        assertEq(remaining.length, 1, "escrowed settled swap must remain tracked");
        assertEq(remaining[0], ids[0], "the surviving id is the escrowed swap");
    }

    // ============ Zero-mirror no-op: ghost escrow claim tolerates stray donations ============

    /// @dev Ghost swap: owned by the adapter via buySwap's onBehalfOf but never tracked in
    ///      _swapIds. The settlement transfer to the adapter is forced to fail so the payout
    ///      lands in real SwapCore escrow.
    function _createGhostSwapWithEscrow() internal returns (bytes32 swapId, uint256 escrowAmount) {
        address donor = makeAddr("donor");
        _mintAndApprove(donor, NOTIONAL);
        vm.prank(donor);
        swapId = swapCore.buySwap(floatingMarketId, NOTIONAL, address(adapter), type(int256).max, 0, type(uint256).max);
        assertEq(adapter.getSwapIds().length, 0, "ghost swap must not be tracked");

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

    /// @notice A stray donation in the adapter must not block a permissionless ghost-escrow claim.
    ///         At a zero mirror nothing is tracked (cost-basis invariant), so _reportAllocation reports
    ///         empty ids and the claim commits — instead of reporting the leftover donation against
    ///         a zero allocation and reverting ZeroAllocation. The donation stays behind for sweep.
    function test_ghostEscrowClaim_succeedsWithStrayDonation() public {
        (bytes32 swapId, uint256 escrowAmount) = _createGhostSwapWithEscrow();
        bytes32 adapterId = adapter.adapterId();
        assertEq(vault.allocation(adapterId), 0, "nothing was ever allocated to this adapter");

        token.mint(address(adapter), 1);

        address rando = makeAddr("rando");
        uint256 vaultBalanceBefore = token.balanceOf(address(vault));
        vm.prank(rando);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(3), swapId), 0, rando);

        assertEq(token.balanceOf(address(vault)) - vaultBalanceBefore, escrowAmount, "escrow forwarded to vault");
        assertEq(swapCore.escrowedCollateral(swapId), 0, "escrow cleared");
        assertEq(vault.allocation(adapterId), 0, "no report at zero mirror");
        assertEq(adapter.lastReportedAllocation(), 0, "mirror untouched, in lockstep with vault");
        assertEq(token.balanceOf(address(adapter)), 1, "donation left in place for sweep");
    }

    // ============ Tracked settled-with-escrow swap: values via the wrapper, not E501 ============

    /// @dev A TRACKED swap (bought through allocate, so it lives in _swapIds) that settled out-of-band
    ///      into escrow: its buyer-side transfer is forced to fail, so the payout lands in SwapCore
    ///      escrow and the swap stays settled-but-unpruned in tracking (the adapter never ran the
    ///      settlement, so it never pruned it).
    function _createTrackedSwapWithEscrow() internal returns (bytes32 swapId, uint256 escrowAmount) {
        bytes32[] memory ids = _buySwaps(1);
        swapId = ids[0];
        assertEq(adapter.getSwapIds().length, 1, "swap must be tracked");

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

    /// @notice A tracked settled-with-escrow swap must value through realAssets() without reverting.
    ///         The adapter reads the SwapCore getBuyerSettlementValue wrapper, whose settled branch
    ///         returns escrowedCollateral — it never delegates to the Utils view that reverts E501 on
    ///         a settled swap. Guards the invariant that a settled-but-tracked position (failed
    ///         transfer → escrow pending → not pruned) cannot brick NAV for the whole adapter.
    function test_trackedSettledWithEscrow_valuesThroughRealAssets() public {
        (bytes32 swapId, uint256 escrowAmount) = _createTrackedSwapWithEscrow();

        // Escrow pending → the swap is not pruned and stays tracked.
        assertEq(adapter.getSwapIds().length, 1, "settled-with-escrow swap stays tracked");

        // realAssets() must not revert and must count the escrow receivable. Adapter balance is 0
        // (settlement escrowed rather than transferred), so NAV is exactly the escrow.
        assertEq(adapter.realAssets(), escrowAmount, "NAV counts the escrowed payout for the tracked settled swap");

        // The per-swap wrapper returns escrow for the settled swap — not a revert, not zero.
        assertEq(swapCore.getBuyerSettlementValue(swapId), escrowAmount, "wrapper returns escrow for settled swap");
    }

    /// @notice Recovery: ACTION_CLAIM_ESCROW forwards the escrow to the vault and prunes the tracked
    ///         swap (payout == 0 because settlementPayouts/escrow are mutually exclusive, and the id is
    ///         tracked). NAV and tracking return to empty; the reporting channel closes cleanly.
    function test_trackedSettledWithEscrow_claimEscrowRecoversAndPrunes() public {
        (bytes32 swapId, uint256 escrowAmount) = _createTrackedSwapWithEscrow();
        bytes32 adapterId = adapter.adapterId();

        uint256 vaultBalanceBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(3), swapId), 0);

        assertEq(token.balanceOf(address(vault)) - vaultBalanceBefore, escrowAmount, "escrow forwarded to vault");
        assertEq(swapCore.escrowedCollateral(swapId), 0, "escrow cleared");
        assertEq(adapter.getSwapIds().length, 0, "swap pruned after full resolution");
        assertEq(adapter.totalTrackedSwaps(), 0);
        assertEq(adapter.realAssets(), 0, "NAV back to zero");
        assertEq(vault.allocation(adapterId), 0, "allocation released with tracking empty");
        assertEq(adapter.lastReportedAllocation(), 0, "mirror in lockstep with vault");
    }

    // ============ Access control / validation ============

    function test_batchRemoveSettled_revertsViaForceDeallocate() public {
        address rando = makeAddr("rando");
        vm.prank(rando);
        vm.expectRevert(KairosBuyerAdapter.RemoveSettledNotAllowedViaForceDeallocate.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(6)), 0, rando);
    }

    /// @notice M-21: the already-settled ACTION_MAKE_PAYMENT path commits via permissionless
    ///         forceDeallocate (the payout forward is safe — it only moves funds into the vault),
    ///         but its tracking PRUNE stays allocator-only. Otherwise a third party could prune one
    ///         settled zero-value swap, drive the vault allocation to zero, and force cleanup of the
    ///         rest onto the one-off paths.
    function test_settledMakePayment_forwardsButCannotPruneViaForceDeallocate() public {
        bytes32[] memory ids = _buySwaps(1);

        _spikeBuyerLiquidatable();
        _liquidate(ids);
        assertTrue(_settledZeroValue(ids[0]));

        bytes32 adapterId = adapter.adapterId();
        address rando = makeAddr("rando");
        vm.prank(rando);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), ids[0]), 0, rando);

        // The commit is allowed, but tracking is untouched — pruning stays with the allocator.
        assertEq(adapter.getSwapIds().length, 1, "settled swap must remain tracked after force call");
        assertEq(adapter.totalTrackedSwaps(), 1, "tracked counter untouched by the force path");
        assertEq(vault.allocation(adapterId), buyCosts[0], "cost stays allocated until the prune");
        assertEq(adapter.lastReportedAllocation(), buyCosts[0], "mirror in lockstep with vault");

        // The allocator can still finish the job.
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(5), ids[0]), 0);
        assertEq(adapter.getSwapIds().length, 0, "allocator prunes after the force forward");
        assertEq(vault.allocation(adapterId), 0, "allocation released with tracking empty");
    }

    /// @notice The allocator can still run the same settled ACTION_MAKE_PAYMENT cleanup via the normal
    ///         (non-force) deallocate path — the guard is scoped to forceDeallocate only.
    function test_settledMakePayment_allowedViaAllocatorDeallocate() public {
        bytes32[] memory ids = _buySwaps(1);

        _spikeBuyerLiquidatable();
        _liquidate(ids);
        assertTrue(_settledZeroValue(ids[0]));

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), ids[0]), 0);

        assertEq(adapter.getSwapIds().length, 0, "settled swap pruned via allocator deallocate");
    }

    function test_batchRemoveSettled_revertsOnExtraData() public {
        // actionType 6 must be exactly 32 bytes (only the actionType word).
        vm.prank(allocator);
        vm.expectRevert(KairosBuyerAdapter.InvalidData.selector);
        vault.deallocate(address(adapter), abi.encode(uint8(6), bytes32(0)), 0);
    }

    function test_batchRemoveSettled_noopWhenNothingResolved() public {
        // With only a live swap and a healthy allocation, batch-remove prunes nothing and leaves
        // tracking intact (the allocation stays positive so the vault guard is satisfied).
        bytes32[] memory ids = _buySwaps(1);

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(6)), 0);

        assertEq(adapter.getSwapIds().length, 1);
        assertEq(adapter.getSwapIds()[0], ids[0]);
    }
}
