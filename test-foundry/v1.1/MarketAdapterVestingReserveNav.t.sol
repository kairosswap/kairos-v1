// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "../EarlyExitVesting.t.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";

/// @title MarketAdapterVestingReserveNavTest
/// @notice A forced exit while the market's settlement reserve is draining burns the adapter's
///         shares at the reserve-DEDUCTED price and hands the position's pro-rata claim on the
///         pending drip to the LPs who stay. The value-conservation guard measures the destroyed
///         claim including that reserve entitlement, so the permissionless path is refused until the
///         reserve drains. Reported NAV deliberately stays deducted — surfacing the claim there
///         would turn the windfall into an instant jump for a vault depositor to sandwich.
contract MarketAdapterVestingReserveNavTest is EarlyExitVestingTest {
    MockVaultV2 internal vault;
    KairosMarketAdapter internal adapter;

    address internal vaultOwner = makeAddr("reserveNavVaultOwner");
    address internal allocator = makeAddr("reserveNavAllocator");
    address internal incumbent = makeAddr("reserveNavIncumbent");
    address internal latecomer = makeAddr("reserveNavLatecomer");

    uint256 internal constant BIG_NOTIONAL = 900_000_000e6;

    function _deployVaultAdapter() internal {
        (mkt,) = swapCore.createMarket(
            address(refO),
            address(baseO),
            address(floatBaseO),
            address(token),
            uint64(12e18),
            TERM,
            0.01e18,
            0.7e18,
            0.05e18,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            11,
            15 days,
            address(rpO),
            address(rpO),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );

        vault = new MockVaultV2(vaultOwner, address(token));
        adapter = new KairosMarketAdapter(address(vault), address(swapCore), address(token), mkt);
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vault.setNavInclusive(true);
        vault.addAdapter(address(adapter));
        vm.stopPrank();
    }

    /// @dev Incumbent funds the vault and the allocator puts the whole deposit into Kairos.
    function _fundAndAllocate() internal {
        _deployVaultAdapter();

        token.mint(incumbent, LP_AMT);
        vm.startPrank(incumbent);
        token.approve(address(vault), type(uint256).max);
        vault.deposit(LP_AMT, incumbent);
        vm.stopPrank();

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(mkt, uint256(0)), LP_AMT);
    }

    /// @dev Incumbent funds the vault, the vault allocates to Kairos, then a buyer-favourable early
    ///      exit books a reserve that drips over the swap's cancelled 60-day remainder.
    function _armLiveReserve() internal {
        _fundAndAllocate();

        _supplyCollateral(lp1, mkt, LP_AMT); // surviving direct LP; keeps the pool non-degenerate
        _seasonSeed();

        bytes32 swapId = _buySwap(buyer1, mkt, BIG_NOTIONAL);
        _advanceTime(30 days);
        baseO.setValue(SPIKE_RATE);
        _exitEarly(swapId, buyer1);

        assertGt(swapCore.vestingOutstanding(mkt), 0, "reserve must be live");
    }

    /// A permissionless forced exit sized at the price SwapCore will actually pay must be refused
    /// while the reserve is live: the burn realizes the deducted price and hands the vault's claim
    /// on the pending drip to the LPs who stay. Blocking self-resolves once the reserve drains, and
    /// the allocator stays exempt throughout.
    function test_ForceDeallocateRefusedWhileTheReserveIsOutstanding() public {
        _armLiveReserve();

        uint256 shares = swapCore.getLpShares(mkt, address(adapter));
        uint256 payable_ = Math.mulDiv(shares, swapCore.getPoolBurnPrice(mkt), WAD);
        bytes memory data = abi.encode(uint8(0), mkt, uint256(0), false);

        vm.prank(lp1); // the co-LP that would absorb the forfeited claim
        vm.expectRevert(Errors.E422.selector);
        vault.forceDeallocate(address(adapter), data, payable_, lp1);

        // Allocator-driven deallocate is trusted and stays open — it books the forfeiture as a loss.
        uint256 navBefore = adapter.realAssets();
        vm.prank(allocator);
        vault.deallocate(address(adapter), data, payable_);
        assertLt(adapter.realAssets(), navBefore, "allocator exit must realize the forfeiture");
    }

    /// The block is bounded by the drip, not indefinite: once the reserve reaches zero the
    /// permissionless path works again.
    function test_ForceDeallocateWorksAgainOnceTheReserveHasDripped() public {
        _armLiveReserve();
        _advanceTime(TERM);
        assertEq(swapCore.vestingOutstanding(mkt), 0, "reserve must have fully dripped");

        uint256 shares = swapCore.getLpShares(mkt, address(adapter));
        uint256 payable_ = Math.mulDiv(shares, swapCore.getPoolBurnPrice(mkt), WAD) / 2;

        vm.prank(lp1);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), mkt, uint256(0), false), payable_, lp1);
        assertLt(swapCore.getLpShares(mkt, address(adapter)), shares, "forced exit should have gone through");
    }

    // ============ Share-price floor ============

    /// @dev Slot of `mapping(bytes32 => Types.VestingReserve) vestingReserve` in SwapCore's layout
    ///      (`forge inspect SwapCore storage-layout`). The layout is append-only live proxy storage,
    ///      so this is stable; the read-back assertions in _installSaturatedReserve fail loudly if
    ///      it ever moves.
    uint256 internal constant VESTING_RESERVE_SLOT = 23;

    /// @dev Parks the pool's ENTIRE collateral in the settlement reserve — the `_bookVesting` clamp
    ///      regime VestingClamp.t.sol pins — so the reserve-deducted price clamps to MIN_SHARE_PRICE
    ///      while every token stays in pool.totalCollateral. Written directly: reaching it through
    ///      settlement needs the liquidated backing to sum to the pool's whole pre-event collateral,
    ///      and the adapter sees SwapCore only through views, so the state is what matters.
    function _installSaturatedReserve() internal returns (uint256 total) {
        (, total,) = swapCore.getPoolMetrics(mkt);
        bytes32 base = keccak256(abi.encode(mkt, VESTING_RESERVE_SLOT));
        vm.store(address(swapCore), base, bytes32(total)); // amount
        uint256 packed = uint256(uint64(block.timestamp)) | (uint256(uint64(block.timestamp + 30 days)) << 64);
        vm.store(address(swapCore), bytes32(uint256(base) + 1), bytes32(packed)); // dripStart | dripEnd

        assertEq(swapCore.vestingOutstanding(mkt), total, "reserve must saturate totalCollateral");
        assertEq(
            swapCore.getVirtualSharePrice(mkt, Types.PriceMode.Conservative),
            Utils.MIN_SHARE_PRICE,
            "deducted virtual price must sit at the floor"
        );
        assertEq(swapCore.getPoolBurnPrice(mkt), Utils.MIN_SHARE_PRICE, "burn price must sit at the floor");
    }

    /// At the floor the deducted price says the adapter's shares are worth dust, but the reserve
    /// claim IS the position's value: every token is still in the pool and drips back to whoever
    /// holds shares. A forced exit sized to the floor-priced dust burns every adapter share and
    /// hands the whole pending drip to the co-LP, so the guard must count the claim there too.
    function test_ForceDeallocateRefusedAtTheFloorWhileTheReserveIsOutstanding() public {
        _fundAndAllocate();
        _supplyCollateral(lp1, mkt, LP_AMT); // the co-LP that would absorb the forfeited claim

        uint256 total = _installSaturatedReserve();
        vm.roll(block.number + 1); // clear the 1-block deposit lock

        uint256 shares = swapCore.getLpShares(mkt, address(adapter));
        uint256 dust = Math.mulDiv(shares, Utils.MIN_SHARE_PRICE, WAD); // what SwapCore pays for ALL of them
        assertLt(dust * 1_000, total, "floor-priced exit must be dust next to the parked value");
        bytes memory data = abi.encode(uint8(0), mkt, uint256(0), false);

        vm.prank(lp1);
        vm.expectRevert(Errors.E422.selector);
        vault.forceDeallocate(address(adapter), data, dust, lp1);
        assertEq(swapCore.getLpShares(mkt, address(adapter)), shares, "adapter must keep its shares");

        // The trusted allocator path stays open in the same state.
        vm.prank(allocator);
        vault.deallocate(address(adapter), data, dust / 2);
        assertLt(swapCore.getLpShares(mkt, address(adapter)), shares, "allocator exit must go through");

        // Bounded by the drip: once it finishes the permissionless path works again.
        _advanceTime(30 days + 1);
        assertEq(swapCore.vestingOutstanding(mkt), 0, "reserve must have fully dripped");
        uint256 remaining = swapCore.getLpShares(mkt, address(adapter));
        uint256 payable_ = Math.mulDiv(remaining, swapCore.getPoolBurnPrice(mkt), WAD) / 2;
        vm.prank(lp1);
        vault.forceDeallocate(address(adapter), data, payable_, lp1);
        assertLt(swapCore.getLpShares(mkt, address(adapter)), remaining, "forced exit should have gone through");
    }

    /// Mid-drip the reserve has decayed below totalCollateral, so the pool holds a sliver of
    /// undeducted value and a PARTIAL burn no longer redeems everything — but the deducted price is
    /// still pinned at the floor and the burned fraction of the claim still leaves the vault.
    /// The drip lifts a pool this size off the floor within seconds, so warp a single second.
    function test_ForceDeallocateRefusedAtTheFloorMidDripOnAPartialBurn() public {
        _fundAndAllocate();
        _supplyCollateral(lp1, mkt, LP_AMT);

        uint256 total = _installSaturatedReserve();
        vm.roll(block.number + 1);
        _advanceTime(1);
        uint256 outstanding = swapCore.vestingOutstanding(mkt);
        assertLt(outstanding, total, "reserve must have started dripping");
        assertEq(swapCore.getPoolBurnPrice(mkt), Utils.MIN_SHARE_PRICE, "burn price must still sit at the floor");

        uint256 shares = swapCore.getLpShares(mkt, address(adapter));
        uint256 dust = Math.mulDiv(shares, Utils.MIN_SHARE_PRICE, WAD);

        vm.prank(lp1);
        vm.expectRevert(Errors.E422.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), mkt, uint256(0), false), dust / 2, lp1);
        assertEq(swapCore.getLpShares(mkt, address(adapter)), shares, "adapter must keep its shares");
    }

    /// Same refusal on a NON-idle pool: an open swap keeps collateral locked and routes pricing
    /// through the oracle path, but the floor, the reserve, and the guard behave identically.
    function test_ForceDeallocateRefusedAtTheFloorWithAnOpenSwap() public {
        _fundAndAllocate();
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();
        _buySwap(buyer1, mkt, BIG_NOTIONAL);
        (, , uint256 locked) = swapCore.getPoolMetrics(mkt);
        assertGt(locked, 0, "pool must be non-idle");

        _installSaturatedReserve();
        vm.roll(block.number + 1);

        uint256 shares = swapCore.getLpShares(mkt, address(adapter));
        uint256 dust = Math.mulDiv(shares, Utils.MIN_SHARE_PRICE, WAD);

        vm.prank(lp1);
        vm.expectRevert(Errors.E422.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), mkt, uint256(0), false), dust, lp1);
        assertEq(swapCore.getLpShares(mkt, address(adapter)), shares, "adapter must keep its shares");
    }

    /// Sole-LP pools stay exempt: a forced partial exit at the floor forfeits nothing, because the
    /// claim the burn destroys lands back on the adapter's own surviving shares.
    function test_ForceDeallocateAtTheFloorStillPassesForASoleLp() public {
        _fundAndAllocate();

        _installSaturatedReserve();
        vm.roll(block.number + 1);

        uint256 shares = swapCore.getLpShares(mkt, address(adapter));
        uint256 dust = Math.mulDiv(shares, Utils.MIN_SHARE_PRICE, WAD);

        vm.prank(lp1);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), mkt, uint256(0), false), dust / 2, lp1);
        uint256 after_ = swapCore.getLpShares(mkt, address(adapter));
        assertLt(after_, shares, "partial exit must burn shares");
        assertGt(after_, 0, "partial exit must leave shares");
    }
}
