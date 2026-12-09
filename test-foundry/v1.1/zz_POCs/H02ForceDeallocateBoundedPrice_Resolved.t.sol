// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "../../base/BaseTest.sol";
import "../../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../mocks/v1.1/MockVaultV2.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title H-02: Force-deallocation transfers value to co-LPs — RESOLVED
/// @notice The submitted PoC, preserved at its original ten-year configuration. A withdrawal
///         transacts at getPoolBurnPrice — each bucket's conservative LOWER bound — while the
///         adapter reports the exact netted mark. Two members at wide rate dispersion inside the
///         open low band leave that bound with no informative constraint on the member split, so it
///         falls back toward the trivial floor: burn price 0.6 against an exact mark of
///         1.13169988598843. As submitted, a co-LP forced the adapter out for 53,999,999.999999
///         against a reported 101,852,989.738958 and kept the difference, realized as a
///         69,749,999.999993 cash transfer at maturity.
///
///         Resolution: the value-conservation guard measures the destroyed claim on the reported
///         basis instead of pricing the burned shares at the same bound it pays out at.
///
///         Two facts worth keeping with this PoC: the term is NOT the driver (a 1-year market at 10x
///         notional reproduces the same numbers — see MarketAdapterBoundedPriceForceDeallocate), and
///         the guard does not repair the bound itself. BucketBoundsLib.clampEnvelope lifts it to
///         0.9998 against the 1.1317 mark on this book; the remaining 12% is the fair bracket's
///         uncertainty over the member split, and direct-LP withdrawals still transact at it.
contract H02ForceDeallocateBoundedPriceResolved is BaseTest {
    uint32 internal constant TERM = 10 * 365 days; // == Utils.MAX_SWAP_TERM, as submitted
    uint32 internal constant INTERVAL = uint32((uint256(TERM) + 5) / 6);
    uint256 internal constant CO_LP_DEPOSIT = 10_000_000e6;
    uint256 internal constant VAULT_ALLOCATION = 90_000_000e6;
    uint256 internal constant NOTIONAL = 500_000_000e6;

    address internal coLp = makeAddr("force-gap-co-lp");
    address internal allocator = makeAddr("force-gap-allocator");
    address internal vaultOwner = makeAddr("force-gap-vault-owner");
    address internal buyerA = makeAddr("force-gap-buyer-a");
    address internal buyerB = makeAddr("force-gap-buyer-b");

    MockOracle internal ref;
    MockOracle internal fixedBase;
    MockOracle internal floatingBase;
    MockVaultV2 internal vault;
    KairosMarketAdapter internal adapter;
    bytes32 internal marketId;

    function setUp() public override {
        super.setUp();

        ref = new MockOracle();
        fixedBase = new MockOracle();
        floatingBase = new MockOracle();
        ref.setValue(0.001e18);
        fixedBase.setValue(0.001e18);
        fixedBase.setCompoundedQuote(true);
        floatingBase.setValue(0.001e18);

        (marketId,) = swapCore.createMarket(
            address(ref),
            address(fixedBase),
            address(floatingBase),
            address(token),
            uint64(2e18),
            TERM,
            0,
            uint64(0.7e18),
            0,
            true,
            0,
            uint64(0.05e18),
            12,
            INTERVAL,
            address(0),
            address(0),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );

        _supplyCollateral(coLp, marketId, CO_LP_DEPOSIT);

        vault = new MockVaultV2(vaultOwner, address(token));
        adapter = new KairosMarketAdapter(address(vault), address(swapCore), address(token), marketId);
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vault.setTrackAllocations(true);
        vault.addAdapter(address(adapter));
        vm.stopPrank();

        token.mint(address(vault), VAULT_ALLOCATION);
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(marketId, uint256(0)), VAULT_ALLOCATION);

        // Same time window, same open low band (<=1.5%), rates far apart.
        _buyAt(buyerA, 0.001e18);
        _buyAt(buyerB, 0.015e18);
        fixedBase.setValue(0.001e18);

        vm.warp(block.timestamp + 2 * 365 days);
        vm.roll(block.number + 1);
    }

    function _buyAt(address buyer, int256 rate) internal returns (bytes32 swapId) {
        fixedBase.setValue(rate);
        _mintAndApprove(buyer, NOTIONAL);
        vm.prank(buyer);
        swapId = swapCore.buySwap(marketId, NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
    }

    function test_SubmittedAttack_NowReverts() public {
        // The submitted PoC's premise: every pre-existing guard is open.
        assertFalse(swapCore.anyBucketCapBinds(marketId), "no buyer is liquidatable");
        uint256 accrued = swapCore.getVirtualSharePrice(marketId, Types.PriceMode.AccruedOnly);
        assertLe(accrued, swapCore.getVirtualSharePrice(marketId, Types.PriceMode.Fair), "gap guard open");
        assertEq(swapCore.vestingOutstanding(marketId), 0, "no settlement reserve in this scenario");

        uint256 shares = swapCore.getLpShares(marketId, address(adapter));
        uint256 reported = adapter.realAssets();
        uint256 bound = swapCore.getPoolBurnPrice(marketId);
        // Half the unlocked balance, so the exit clears E405 and reaches the value-leak check.
        uint256 assets = swapCore.totalLPAvailableCollateral(marketId) / 2;

        emit log_named_uint("exact-netted share price", accrued);
        emit log_named_uint("conservative burn price", bound);
        emit log_named_uint("adapter reported NAV", reported);
        emit log_named_uint("forced request", assets);
        assertLt(Math.mulDiv(bound, 10_000, accrued), 9_000, "bound must sit far below the exact mark");

        vm.prank(coLp);
        vm.expectRevert(Errors.E422.selector);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), marketId, uint256(0), false), assets, coLp);

        assertEq(swapCore.getLpShares(marketId, address(adapter)), shares, "position must be intact");
    }

    /// The conservative bound is a real constraint on what the pool can pay right now, so choosing to
    /// realize it stays a trusted decision.
    function test_AllocatorUnwindStillPermitted() public {
        uint256 shares = swapCore.getLpShares(marketId, address(adapter));
        uint256 assets = Math.mulDiv(shares, swapCore.getPoolBurnPrice(marketId), WAD) / 2;

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), marketId, uint256(0), false), assets);
        assertLt(swapCore.getLpShares(marketId, address(adapter)), shares, "allocator exit must go through");
    }
}
