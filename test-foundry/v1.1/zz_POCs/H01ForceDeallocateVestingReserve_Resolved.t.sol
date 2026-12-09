// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "../../EarlyExitVesting.t.sol";
import "../../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../../mocks/v1.1/MockVaultV2.sol";
import "../../mocks/v1.1/MockVaultV2Factory.sol";

/// @title H-01: Force-deallocation forfeits settlement reserves — RESOLVED
/// @notice The submitted PoC, preserved. A permissionless forceDeallocate while the market-wide
///         settlement reserve is draining burned the adapter's LP shares at the reserve-DEDUCTED
///         price; the position's pro-rata claim on the pending drip stayed in the pool and accrued
///         to the co-LP. As submitted: adapter paid 537,671.232876 against a post-drip value of
///         1,078,741.033408, transferring 541,069.800532 to the co-LP — ~50x the maximum 2%
///         force-deallocation penalty.
///
///         Resolution: deallocate()'s value-conservation guard measures the destroyed claim on the
///         held-value basis (deducted mark + pro-rata reserve claim) rather than pricing the burned
///         shares at the same discounted price it pays out at. Both sizings the attacker can choose
///         — the reported NAV and the price SwapCore will actually pay — now revert. The block is
///         bounded by the drip and self-clears; allocator-driven deallocate() stays exempt.
contract H01ForceDeallocateVestingReserveResolved is EarlyExitVestingTest {
    MockVaultV2Factory internal vaultFactory;
    MockVaultV2 internal vault;
    KairosMarketAdapterFactory internal adapterFactory;
    KairosMarketAdapter internal adapter;

    address internal vaultOwner;
    address internal allocator;
    address internal attacker;

    uint256 internal constant ATTACK_NOTIONAL = 900_000_000e6;

    function _setupVaultAdapter() internal {
        // Production maximum leverage, so the withheld remaining-leg value is material against the
        // LP capital backing it. Everything else matches the inherited early-exit regression.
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

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");
        attacker = lp1;

        vaultFactory = new MockVaultV2Factory();
        vault = MockVaultV2(vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("reserve-bypass")));

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();

        adapterFactory = new KairosMarketAdapterFactory(address(swapCore));
        vm.prank(vaultOwner);
        adapter = KairosMarketAdapter(adapterFactory.createAdapter(address(vault), address(token), mkt));
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));
    }

    function _allocateAdapter(uint256 amount) internal {
        token.mint(address(vault), amount);
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(mkt, uint256(0)), amount);
    }

    function _forceWithdrawData() internal view returns (bytes memory) {
        return abi.encode(uint8(0), mkt, uint256(0), false);
    }

    function _armReserveWithVaultAndCoLp() internal returns (bytes32 swapId) {
        _allocateAdapter(LP_AMT);
        _supplyCollateral(attacker, mkt, LP_AMT);
        _seasonSeed();

        swapId = _buySwap(buyer1, mkt, ATTACK_NOTIONAL);
        _advanceTime(30 days);
        baseO.setValue(SPIKE_RATE);
        _exitEarly(swapId, buyer1);

        // The submitted PoC's premise, re-asserted: every PRE-EXISTING guard is open here. The
        // adapter's own deposit vest expired long ago, the swap is gone and the pool is idle, so
        // neither liquidation signal can explain or stop the withdrawal.
        Types.LpPosition memory pos = swapCore.getLpPosition(mkt, address(adapter));
        assertGe(block.timestamp, pos.vestEndTimestamp, "adapter deposit vest must be expired");
        assertLt(swapCore.getPoolSharePrice(mkt), _rawIdlePrice(), "early-exit reserve must be live");
        assertFalse(swapCore.anyBucketCapBinds(mkt), "no liquidation cap signal after early exit");
        assertEq(
            swapCore.getVirtualSharePrice(mkt, Types.PriceMode.AccruedOnly),
            swapCore.getVirtualSharePrice(mkt, Types.PriceMode.Fair),
            "no accrued-versus-fair liquidation gap after early exit"
        );
    }

    /// The submitted attack: request the adapter's reported value, which burns the whole position at
    /// the reserve-deducted price. Now refused.
    function test_SubmittedAttack_NowReverts() public {
        _setupVaultAdapter();
        _armReserveWithVaultAndCoLp();

        uint256 discountedAdapterValue = adapter.realAssets();

        // The value the submitted PoC measured as transferred, still present as the motive.
        uint256 snapshot = vm.snapshotState();
        _advanceTime(TERM);
        uint256 postDripValue = adapter.realAssets();
        vm.revertToState(snapshot);
        emit log_named_uint("forced-exit proceeds", discountedAdapterValue);
        emit log_named_uint("value if the position is held", postDripValue);
        emit log_named_uint("claim at stake", postDripValue - discountedAdapterValue);
        assertGt(postDripValue - discountedAdapterValue, discountedAdapterValue * 2 / 100, "> max 2% penalty");

        vm.prank(attacker);
        vm.expectRevert(Errors.E422.selector);
        vault.forceDeallocate(address(adapter), _forceWithdrawData(), discountedAdapterValue, attacker);

        assertGt(swapCore.getLpShares(mkt, address(adapter)), 0, "position must be intact");
    }

    /// The sharper variant: size the request at the price SwapCore will actually pay, rather than at
    /// the reported NAV. Also refused — the guard keys on the destroyed claim, not on the request.
    function test_BurnPriceSizedVariant_NowReverts() public {
        _setupVaultAdapter();
        _armReserveWithVaultAndCoLp();

        uint256 shares = swapCore.getLpShares(mkt, address(adapter));
        uint256 payable_ = Math.mulDiv(shares, swapCore.getPoolBurnPrice(mkt), WAD);

        vm.prank(attacker);
        vm.expectRevert(Errors.E422.selector);
        vault.forceDeallocate(address(adapter), _forceWithdrawData(), payable_, attacker);
    }

    /// The block is bounded by the reserve it protects: once the drip completes the permissionless
    /// escape hatch reopens.
    function test_HatchReopensOnceTheReserveDrains() public {
        _setupVaultAdapter();
        _armReserveWithVaultAndCoLp();
        _advanceTime(TERM);
        assertEq(swapCore.vestingOutstanding(mkt), 0, "reserve must have fully dripped");

        uint256 shares = swapCore.getLpShares(mkt, address(adapter));
        uint256 payable_ = Math.mulDiv(shares, swapCore.getPoolBurnPrice(mkt), WAD) / 2;

        vm.prank(attacker);
        vault.forceDeallocate(address(adapter), _forceWithdrawData(), payable_, attacker);
        assertLt(swapCore.getLpShares(mkt, address(adapter)), shares, "forced exit should have gone through");
    }
}
