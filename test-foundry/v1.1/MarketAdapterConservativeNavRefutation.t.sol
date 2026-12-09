// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/interfaces/Types.sol";
import "../../contracts/lib/Errors.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title MarketAdapterConservativeNavRefutationTest
/// @notice Refutes the claim that a forced withdrawal realizes the FAIR mark while `_realAssets()`
///         reports the accrued-only floor, letting a depositor extract the gap.
///
///         In the actual code both `_realAssets()` (getVirtualSharePrice Conservative) and the
///         withdrawal price (getPoolBurnPrice) are min(fair, accrued-only). A permissionless
///         forceDeallocate() in partial mode returns EXACTLY the requested `assets` regardless of
///         price — so "cashReceived == withdrawal" is trivially true and is not evidence the fair
///         mark was realized. Burning at the conservative price removes exactly that much collateral,
///         so cash + remaining NAV == prior NAV: the forced exit conserves value and reveals no
///         uplift, in a healthy, non-liquidatable positive-projection BUY_FIXED book (the finding's
///         exact scenario).
contract MarketAdapterConservativeNavRefutationTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_900_000_000;
    uint32 internal constant LONG_TERM = 30 days;
    uint32 internal constant LONG_BUCKET_INTERVAL = 5 days; // >= LONG_TERM/7 (E729)
    uint32 internal constant LONG_NUM_BUCKETS = 12; // 12*3d >= term + interval (E705)
    uint256 internal constant ELAPSED = 2 days;
    uint256 internal constant ALLOC = 1_000_000e6;
    uint256 internal constant NOTIONAL = 100_000_000e6;
    uint256 internal constant WITHDRAWAL = 800_000e6;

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

        (fixedMarketId, floatingMarketId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            LONG_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            LONG_NUM_BUCKETS,
            LONG_BUCKET_INTERVAL,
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

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");
        rando = makeAddr("rando");

        vaultFactory = new MockVaultV2Factory();
        vault = MockVaultV2(vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("nav-refute")));

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();

        adapterFactory = new KairosMarketAdapterFactory(address(swapCore));
        vm.prank(vaultOwner);
        adapter = KairosMarketAdapter(adapterFactory.createAdapter(address(vault), address(token), fixedMarketId));
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));

        token.mint(address(vault), 10_000_000e6);
    }

    function _withdraw(uint256 minOut, bool full) internal view returns (bytes memory) {
        return abi.encode(uint8(0), fixedMarketId, minOut, full);
    }

    /// Healthy BUY_FIXED book with a positive LP projection: the swap is solvent (not liquidatable),
    /// but the projected forward floating leg is dropped so the LP pays less floating over the
    /// remaining term — lifting the fair mark above the accrued-only floor.
    function _healthyPositiveProjection() internal returns (bytes32 swapId) {
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), ALLOC);
        _supplyCollateral(lp1, fixedMarketId, ALLOC); // co-LP so the adapter is not the last LP
        swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _advanceTimeAndIndex(ELAPSED);
        swapCore.updateMarketRateIndex(fixedMarketId);
        // Drop the projected forward rate for the remaining tenor (5% -> 3%): the fair mark now
        // projects an LP gain the accrued-only floor omits. Liquidation reads accrued only, so the
        // buyer stays solvent.
        baseSwapRateOracle.setTenorRate(LONG_TERM - ELAPSED, 0.03e18);
        vm.roll(block.number + 1);
    }

    /// NOTE: this test shows only that there is no INSTANT transfer measured at the conservative mark
    /// at the moment of entry — it does NOT show absence of dilution. The dilution the finding
    /// describes emerges over the HOLDING PERIOD as the conservative→fair gap crystallizes and is
    /// shared pro-rata; it is confirmed (zero-sum, entrant gain == incumbent loss) by the end-to-end
    /// vault cycle in MarketAdapterVaultDilutionEndToEnd.t.sol. Here, at the instant of entry, both
    /// positions are marked at the same conservative burn price, so no transfer is yet visible — which
    /// is exactly why the instantaneous view is misleading and the settlement-cycle view is required.
    function test_newcomerEntry_noInstantTransferAtConservativeMark() public {
        _healthyPositiveProjection();

        uint256 accrued = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.AccruedOnly);
        uint256 fair = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);
        assertLt(accrued, fair, "precondition: favorable move opened a positive projection");

        // Incumbent LP value (conservative burn basis) the instant before the newcomer arrives.
        uint256 incumbentBefore = swapCore.getLpValue(fixedMarketId, lp1);

        // Newcomer deposits fresh capital AFTER the favorable move — the finding's entrant.
        _supplyCollateral(lp2, fixedMarketId, ALLOC);

        uint256 incumbentAfter = swapCore.getLpValue(fixedMarketId, lp1);
        uint256 newcomerValue = swapCore.getLpValue(fixedMarketId, lp2);

        emit log_named_uint("incumbent value before newcomer entry", incumbentBefore);
        emit log_named_uint("incumbent value after newcomer entry", incumbentAfter);
        emit log_named_uint("newcomer redeemable value vs 1,000,000 paid", newcomerValue);

        // No dilution: the incumbent is NOT robbed by the entry — value is conserved or improves.
        assertGe(incumbentAfter + 1, incumbentBefore, "incumbent value is not reduced by newcomer entry");
        // The newcomer captures NO pre-existing value: marked at/below what they paid (mint >= burn).
        assertLe(newcomerValue, ALLOC, "newcomer mints no free claim on incumbent value");
    }

    function test_forcedWithdrawal_conservesValue_noFairUplift() public {
        bytes32 swapId = _healthyPositiveProjection();

        // Healthy: the live swap is NOT liquidatable.
        vm.prank(liquidator);
        vm.expectRevert(Errors.E507.selector);
        swapCore.liquidateSwap(swapId);

        // Positive projection: fair exceeds the accrued-only floor, and _realAssets() reports the floor.
        uint256 accrued = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.AccruedOnly);
        uint256 fair = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);
        assertLt(accrued, fair, "precondition: positive projection (accrued < fair)");

        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, address(adapter));
        uint256 realABefore = adapter.realAssets();
        assertApproxEqAbs(realABefore, pos.shares * accrued / WAD, 2, "realAssets reports the accrued-only floor");

        uint256 fairValueBefore = pos.shares * fair / WAD;
        uint256 hiddenGap = fairValueBefore - realABefore; // what the finding claims is extractable

        // The PoC's exact path — a permissionless partial forceDeallocate against the live book.
        // If the burn realized FAIR (the finding's claim), cash + remaining NAV would exceed prior
        // NAV by the fair/accrued gap. It does not: the burn is at the conservative floor
        // (getPoolBurnPrice == min(fair, accrued-only), the same basis as _realAssets), so value
        // is conserved and there is no uplift to extract.
        uint256 cashBefore = token.balanceOf(address(vault));
        vm.prank(rando);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), WITHDRAWAL, rando);
        uint256 cashReceived = token.balanceOf(address(vault)) - cashBefore;
        uint256 realAAfter = adapter.realAssets();

        // Partial mode returns exactly the requested amount — this equality is NOT evidence of a
        // fair-mark realization (the PoC's mislabeled assertion).
        assertEq(cashReceived, WITHDRAWAL, "partial withdrawal returns exactly the requested amount");

        // The refutation: no uplift. cash + remaining conservative NAV == prior conservative NAV.
        uint256 reportedAfter = cashReceived + realAAfter;
        uint256 maxPenalty = (WITHDRAWAL * 0.02e18) / WAD;
        emit log_named_uint("fair/conservative hidden gap (claimed extractable)", hiddenGap);
        emit log_named_uint("actual uplift (reportedAfter - realABefore)", reportedAfter > realABefore ? reportedAfter - realABefore : 0);
        emit log_named_uint("max Morpho penalty", maxPenalty);

        assertApproxEqAbs(reportedAfter, realABefore, 1e6, "forced withdrawal conserves value: no fair uplift");
        assertLt(reportedAfter, realABefore + maxPenalty, "uplift cannot clear the max penalty (it is ~0)");
        assertGt(hiddenGap, maxPenalty, "sanity: the CLAIMED gap exceeds the penalty, yet none of it is realizable");
    }
}
