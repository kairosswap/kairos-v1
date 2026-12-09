// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title MarketAdapterBoundedPriceForceDeallocateTest
/// @notice A withdrawal transacts at getPoolBurnPrice — each bucket's conservative LOWER bound —
///         while the adapter reports the exact netted mark. The two coincide whenever no member cap
///         can bind, but an OPEN rate band (band 0, `(-∞, 1.5%]`) holding two members at wide rate
///         dispersion has no informative constraint on the member split, so its bound falls back
///         toward its low-rate corner. Here that is a burn price of 1.000 against an exact mark of
///         1.139 — a 12% haircut with no liquidatable buyer and no outstanding reserve, so every
///         other force-deallocate guard is open.
///
///         The value-conservation guard must measure on the reported basis: pricing the destroyed
///         shares at the same depressed burn price it pays out at made the gap invisible, and a
///         co-LP could force the vault out at the bound and keep the difference.
contract MarketAdapterBoundedPriceForceDeallocateTest is BaseTest {
    uint32 internal constant TERM = 365 days;
    uint32 internal constant INTERVAL = uint32((uint256(TERM) + 5) / 6);
    uint256 internal constant CO_LP_DEPOSIT = 10_000_000e6;
    uint256 internal constant VAULT_ALLOCATION = 90_000_000e6;
    uint256 internal constant NOTIONAL = 5_000_000_000e6;

    address internal coLp = makeAddr("boundedPriceCoLp");
    address internal allocator = makeAddr("boundedPriceAllocator");
    address internal vaultOwner = makeAddr("boundedPriceVaultOwner");
    address internal buyerA = makeAddr("boundedPriceBuyerA");
    address internal buyerB = makeAddr("boundedPriceBuyerB");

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

        // Same time window, same open low band, maximum in-band dispersion.
        _buyAt(buyerA, 0.001e18);
        _buyAt(buyerB, 0.015e18);
        fixedBase.setValue(0.001e18);

        vm.warp(block.timestamp + uint256(TERM) / 5);
        vm.roll(block.number + 1);
    }

    function _buyAt(address buyer, int256 rate) internal returns (bytes32 swapId) {
        fixedBase.setValue(rate);
        _mintAndApprove(buyer, NOTIONAL);
        vm.prank(buyer);
        swapId = swapCore.buySwap(marketId, NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
    }

    function _withdrawData() internal view returns (bytes memory) {
        return abi.encode(uint8(0), marketId, uint256(0), false);
    }

    /// The allocation the vault checks its caps against must never sit below the mark: on this
    /// book the fold's lower bound is 12% under it, so both reports carry the fold's upper bound.
    function test_AllocateAndDeallocateReportAtOrAboveTheReportedMark() public {
        bytes32 id = adapter.adapterId();
        uint256 topUp = 1_000_000e6;
        token.mint(address(vault), topUp);
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(marketId, uint256(0)), topUp);
        uint256 exact = adapter.realAssets();
        uint256 shares = swapCore.getLpShares(marketId, address(adapter));
        assertLt(Math.mulDiv(shares, swapCore.getPoolBurnPrice(marketId), WAD), exact, "the lower bound would under-state it");
        assertGe(vault.allocation(id), exact, "allocate: the mirror never sits below the mark");
        assertGt(vault.allocation(id), exact, "bracketed book: the bound sits above the mark");
        assertEq(vault.allocation(id), adapter.lastReportedAllocation(), "vault and adapter agree");

        vm.roll(block.number + 1);
        vm.prank(allocator);
        vault.deallocate(address(adapter), _withdrawData(), topUp);
        assertGe(vault.allocation(id), adapter.realAssets(), "deallocate: the mirror never sits below the mark");
    }

    /// @notice Ceiling on how far the reported allocation may sit ABOVE the exact mark, as a WAD
    ///         multiple of it. Measured on this suite's book — the worst case available: an open
    ///         band-0 cohort at wide rate dispersion, where the fold's lower bound is 12% under the
    ///         mark and the upper bound lands 22.7% over it. Set at 1.5x, a little over double the
    ///         measured over-report, on the same reasoning as
    ///         MarketAdapterForceDeallocatePenaltyTolerance's MAX_BASIS_OVERCHARGE: loose enough not
    ///         to be a tripwire on book composition, tight enough that a basis regression (a
    ///         double-counted spread, a reverted reporting basis) cannot hide inside it.
    ///         If this starts failing, re-measure before widening it — the point is the ratio.
    uint256 internal constant MAX_ALLOCATION_OVER_REPORT_WAD = 1.5e18;

    /// The mirror is an UPPER bound, and every other assertion on it is one-sided (`>= exact`).
    /// Unbounded over-reporting is not a safety problem — the vault's caps bind EARLY, never late —
    /// but it is a liveness one: an inflated report blocks allocator top-ups that should fit, and
    /// nothing pinned how inflated it could get. This closes the open end on the worst book.
    function test_TheAllocationOverReportIsBounded() public {
        bytes32 id = adapter.adapterId();
        uint256 topUp = 1_000_000e6;
        token.mint(address(vault), topUp);
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(marketId, uint256(0)), topUp);

        uint256 exact = adapter.realAssets();
        uint256 reported = vault.allocation(id);
        // Positive control: on a point-bracketed book the two coincide and the ceiling is vacuous.
        assertGt(reported, exact, "positive control: this book must actually bracket");
        assertLe(reported, Math.mulDiv(exact, MAX_ALLOCATION_OVER_REPORT_WAD, WAD), "allocate: over-report bounded");

        vm.roll(block.number + 1);
        vm.prank(allocator);
        vault.deallocate(address(adapter), _withdrawData(), topUp);
        uint256 exactAfter = adapter.realAssets();
        assertLe(
            vault.allocation(id),
            Math.mulDiv(exactAfter, MAX_ALLOCATION_OVER_REPORT_WAD, WAD),
            "deallocate: over-report bounded"
        );
    }

    function test_ForceDeallocateRefusedWhileTheBoundSitsBelowTheReportedMark() public {
        // Every pre-existing guard is open in this state.
        assertFalse(swapCore.anyBucketCapBinds(marketId), "no buyer is liquidatable");
        assertLe(
            swapCore.getVirtualSharePrice(marketId, Types.PriceMode.AccruedOnly),
            swapCore.getVirtualSharePrice(marketId, Types.PriceMode.Fair),
            "liquidation-gap guard must be open"
        );
        assertEq(swapCore.vestingOutstanding(marketId), 0, "no settlement reserve in this scenario");

        uint256 exact = swapCore.getVirtualSharePrice(marketId, Types.PriceMode.Conservative);
        uint256 bound = swapCore.getPoolBurnPrice(marketId);
        assertLt(Math.mulDiv(bound, 10_000, exact), 9_000, "the open-band bound must sit far below the exact mark");

        uint256 shares = swapCore.getLpShares(marketId, address(adapter));
        // Half the unlocked balance, so the exit clears E405 and reaches the value-leak check.
        uint256 payable_ = swapCore.totalLPAvailableCollateral(marketId) / 2;

        vm.prank(coLp);
        vm.expectRevert(Errors.E422.selector);
        vault.forceDeallocate(address(adapter), _withdrawData(), payable_, coLp);

        assertEq(swapCore.getLpShares(marketId, address(adapter)), shares, "position must be intact");
    }

    /// The allocator keeps its unwind: the conservative bound is a real constraint on what the pool
    /// can pay right now, and choosing to realize it is a trusted decision.
    function test_AllocatorDeallocateStaysOpenAtTheBound() public {
        uint256 shares = swapCore.getLpShares(marketId, address(adapter));
        uint256 payable_ = Math.mulDiv(shares, swapCore.getPoolBurnPrice(marketId), WAD) / 2;

        vm.prank(allocator);
        vault.deallocate(address(adapter), _withdrawData(), payable_);
        assertLt(swapCore.getLpShares(marketId, address(adapter)), shares, "allocator exit must go through");
    }
}
