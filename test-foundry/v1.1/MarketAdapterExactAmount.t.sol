// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @notice Tests for KairosMarketAdapter's partial-withdrawal exact-amount invariant.
///
/// The adapter assumes SwapCore returns exactly `assets` on partial withdraws so the
/// vault's subsequent safeTransferFrom pulls the same amount. Two SwapCore last-LP
/// branches violate that when the adapter is the sole LP and `assets` is within one
/// share's worth of fullValue (Ceil rounds sharesToRedeem up to totalShares):
///   - lockedCollateral > 0  → retain-1-share path returns < assets
///   - lockedCollateral == 0 → no-lock sweep returns pool.totalCollateral, possibly > assets
/// The adapter reverts both with UnexpectedWithdrawalAmount.
///
/// Note: the locked-branch trigger is not reachable via natural lifecycle here — its
/// withdrawalAmount ≈ fullValue exceeds availableCollateral = totalCollateral - locked,
/// so SwapCore reverts with E405 before the adapter's check runs. The unlocked-branch
/// trigger exercises the same fix code path.
contract MarketAdapterExactAmountTest is BaseTest {
    MockVaultV2Factory public vaultFactory;
    MockVaultV2 public vault;
    KairosMarketAdapterFactory public adapterFactory;
    KairosMarketAdapter public adapter;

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

        adapterFactory = new KairosMarketAdapterFactory(address(swapCore));

        vm.prank(vaultOwner);
        address adapterAddr = adapterFactory.createAdapter(address(vault), address(token), fixedMarketId);
        adapter = KairosMarketAdapter(adapterAddr);

        vm.prank(vaultOwner);
        vault.addAdapter(adapterAddr);

        token.mint(address(vault), 10_000_000e6);
    }

    /// @notice Sets up sole-LP state with sharePrice perturbed away from WAD via a settled swap.
    function _setupSoleLpWithPerturbedSharePrice(uint256 supplyAmount, uint256 notional) internal {
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), supplyAmount);

        bytes32 swapId = _buySwap(buyer1, fixedMarketId, notional);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        // Clear the 1-block deposit vesting lock from the allocate
        vm.roll(block.number + 1);
    }

    function test_partialOverWithdraw_revertsWhenSoleLpUnlocked() public {
        _setupSoleLpWithPerturbedSharePrice(500_000e6, 100_000e6);

        // Preconditions
        (uint256 totalShares,, uint256 locked) = _getPoolMetrics(fixedMarketId);
        assertEq(locked, 0, "preconditions: lockedCollateral must be 0");
        uint256 adapterShares = swapCore.getLpShares(fixedMarketId, address(adapter));
        assertEq(adapterShares, totalShares, "preconditions: adapter must be sole LP");
        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        assertTrue(sharePrice != 1e18, "preconditions: sharePrice perturbed");

        // Edge-of-rounding amount: just below fullValue. Ceil rounds sharesToRedeem up to
        // all shares, SwapCore enters the no-lock sweep branch, returns pool.totalCollateral.
        uint256 fullValue = (adapterShares * sharePrice) / 1e18;
        uint256 triggerAmount = fullValue - 1;

        vm.prank(allocator);
        vm.expectPartialRevert(KairosMarketAdapter.UnexpectedWithdrawalAmount.selector);
        vault.deallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, uint256(0), false),
            triggerAmount
        );
    }

    function test_partialSafe_succeedsWithHeadroom() public {
        _setupSoleLpWithPerturbedSharePrice(500_000e6, 100_000e6);

        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        uint256 adapterShares = swapCore.getLpShares(fixedMarketId, address(adapter));
        uint256 fullValue = (adapterShares * sharePrice) / 1e18;

        // Two shares' worth of headroom keeps Ceil rounding strictly below totalShares,
        // so the last-LP override never fires.
        uint256 oneShareWorth = (sharePrice + 1e18 - 1) / 1e18;
        uint256 safeAmount = fullValue - 2 * oneShareWorth;

        uint256 vaultBalanceBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, uint256(0), false),
            safeAmount
        );
        uint256 vaultBalanceAfter = token.balanceOf(address(vault));

        assertEq(vaultBalanceAfter - vaultBalanceBefore, safeAmount, "vault must receive exactly safeAmount");
        assertEq(token.balanceOf(address(adapter)), 0, "no surplus stranded on adapter");
    }

    /// @notice Allocates `allocateAmount` as sole LP, then compounds the realized share price up to
    ///         `targetPriceWad`. Each round a buyer's fixed leg is booked into the pool as LP profit
    ///         (reference rate driven to ~0 so the floating leg pays nothing); the notional is sized
    ///         to lock most of the current pool at 1x leverage, so the pool ~doubles per round. Each
    ///         round's 24h settle advances past the 12h vest, so the adapter's cap has lifted by the
    ///         end and forceDeallocate is gated only by the value-conservation guard.
    function _allocateAndPumpTo(uint256 allocateAmount, uint256 targetPriceWad) internal {
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), allocateAmount);

        for (uint256 i = 0; i < 15; i++) {
            if (swapCore.getPoolSharePrice(fixedMarketId) >= targetPriceWad) break;
            (, uint256 poolColl, ) = _getPoolMetrics(fixedMarketId);
            // notional ≈ poolColl * YEAR / (baseRate * term) locks ~100% of the pool; scale by ~0.7
            // to stay under available liquidity. baseRate is WAD-scaled, so divide it back out.
            uint256 notional = Math.mulDiv(
                poolColl * SECONDS_IN_YEAR,
                7 * WAD,
                10 * uint256(DEFAULT_BASE_RATE) * (DEFAULT_SWAP_TERM + 1)
            );
            bytes32 swapId = _buySwap(buyer1, fixedMarketId, notional);
            _setOracleRate(referenceRateOracle, 0.0001e18); // floating leg ~0 → buyer's fixed leg accrues to LP
            _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
            _settleSwap(swapId);
            _setOracleRate(referenceRateOracle, DEFAULT_REF_RATE); // restore for the next round's entry
        }
        vm.roll(block.number + 1);
    }

    /// @notice Finding-1 guard: with a co-LP present, a permissionless dust forceDeallocate() makes
    ///         SwapCore ceil-burn a vault-owned share worth far more than the dust returned, leaking
    ///         the excess to the co-LP. The value-conservation guard rejects it. This is the case
    ///         that actually matters for low-decimal, high-value collateral (e.g. cbBTC).
    function test_forceDeallocate_dustLeak_withCoLp_reverts() public {
        _allocateAndPumpTo(50_000e6, 5 * WAD);
        uint256 price = swapCore.getPoolSharePrice(fixedMarketId);
        assertGe(price, 5 * WAD, "precondition: high share price so a share >> 1 unit");

        // Add a co-LP that ends up owning the majority of the pool, so the rounding excess leaks
        // OUT of the vault rather than being recaptured by the adapter's own shares.
        uint256 adapterShares = swapCore.getLpShares(fixedMarketId, address(adapter));
        uint256 coLpSupply = Math.mulDiv(adapterShares, price, WAD) * 3; // ~3x the adapter's shares
        _supplyCollateral(lp1, fixedMarketId, coLpSupply);
        vm.roll(block.number + 1);

        uint256 lp1Shares = swapCore.getLpShares(fixedMarketId, lp1);
        assertGt(lp1Shares, adapterShares, "co-LP is the dominant LP");

        // Allocator path (deallocate) is exempt — the same dust withdrawal succeeds for the trusted
        // role, proving the guard is scoped to the permissionless path only.
        uint256 snap = vm.snapshotState();
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), false), 1);
        vm.revertToState(snap);

        // Permissionless path (forceDeallocate) with a dust amount is blocked by the guard.
        vm.prank(buyer1);
        vm.expectRevert(Errors.E422.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), false), 1, buyer1);
    }

    /// @notice The refined guard does NOT revert a dust forceDeallocate when the adapter is the sole
    ///         LP: the rounding excess is recaptured by the adapter's own remaining shares, so no
    ///         value leaves the vault. Guards against the over-revert of the naive gross-excess check.
    function test_forceDeallocate_soleLpDust_succeeds() public {
        _allocateAndPumpTo(50_000e6, 5 * WAD);
        assertGe(swapCore.getPoolSharePrice(fixedMarketId), 5 * WAD, "precondition: high share price");

        // Sole LP (no co-LP): othersShares == 0, so the guard must not fire even on a dust amount.
        uint256 vaultBefore = token.balanceOf(address(vault));
        vm.prank(buyer1);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), fixedMarketId, uint256(0), false), 1, buyer1);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, 1, "vault receives the dust; no revert");
    }

    /// @notice The guard does not false-reject a normally-sized permissionless partial, even with a
    ///         co-LP present at a high share price: the ceil rounding is a negligible fraction of a
    ///         large `assets`.
    function test_forceDeallocate_sizedPartial_withCoLp_succeeds() public {
        _allocateAndPumpTo(50_000e6, 5 * WAD);
        uint256 price = swapCore.getPoolSharePrice(fixedMarketId);

        uint256 adapterShares = swapCore.getLpShares(fixedMarketId, address(adapter));
        _supplyCollateral(lp1, fixedMarketId, Math.mulDiv(adapterShares, price, WAD) * 3);
        vm.roll(block.number + 1);

        // Half the adapter's position — far above dust, so the rounding leak is << 0.1% of it.
        uint256 sizedAmount = Math.mulDiv(adapterShares, price, WAD) / 2;

        uint256 vaultBefore = token.balanceOf(address(vault));
        vm.prank(buyer1);
        vault.forceDeallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, uint256(0), false),
            sizedAmount,
            buyer1
        );
        assertEq(token.balanceOf(address(vault)) - vaultBefore, sizedAmount, "vault receives exactly the sized amount");
    }

    function test_fullAmountTrue_unaffectedByFix() public {
        // Regression: fullAmount=true path bypasses the partial revert check entirely.
        _setupSoleLpWithPerturbedSharePrice(500_000e6, 100_000e6);

        vm.prank(allocator);
        vault.deallocate(
            address(adapter),
            abi.encode(uint8(0), fixedMarketId, uint256(0), true),
            0
        );

        assertEq(swapCore.getLpShares(fixedMarketId, address(adapter)), 0, "all shares redeemed");
        assertEq(adapter.realAssets(), 0, "position fully unwound");
        assertEq(token.balanceOf(address(adapter)), 0, "no surplus stranded on adapter");
    }
}
