// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title AccruedOnlyBaseOracleIndependence
/// @notice The accrued-only mark drops the projected leg (timeRemaining forced to 0), so the
///         base-rate quotes never enter its math. These tests pin the resulting liveness
///         property: a dead base-rate oracle must not revert the accrued-only share price —
///         it is the one valuation designed to survive a base-oracle outage — and must not
///         change its value either (the rates are unused, so zeros are bit-identical).
///         Fair and Conservative marks price a real projected leg and keep failing closed.
///
///         Both pipelines are pinned: with no expired-unsettled swaps the virtual views fall
///         back to the storage path (Utils.calculateTotalUnrealizedPnL); with an expired
///         unsettled swap in the queue they run the memory twin (VirtualShareLib).
contract AccruedOnlyBaseOracleIndependenceTest is BaseTest {
    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;
    uint256 constant HALF_TERM = 43200;

    // ── Storage path (no expired swaps ⇒ Utils.calculateTotalUnrealizedPnL) ──

    function test_accruedOnly_survivesBaseOracleOutage_storagePath() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTime(HALF_TERM);

        uint256 live = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.AccruedOnly);

        baseSwapRateOracle.setShouldRevert(true);

        // Fair still needs the projected leg — fails closed on the dead oracle.
        vm.expectRevert("Oracle reverted");
        swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);

        // Accrued-only prices from stored state + reference index alone.
        uint256 dead = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.AccruedOnly);
        assertEq(dead, live, "base-rate quotes must not influence the accrued-only mark");
    }

    // ── Memory path (expired unsettled swap ⇒ VirtualShareLib twin) ──────────

    function test_accruedOnly_survivesBaseOracleOutage_virtualPath() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTime(HALF_TERM);
        _buySwap(buyer2, fixedMarketId, NOTIONAL);

        // Past swap1's expiry, inside swap2's term: one expired-unsettled (virtually
        // settled in memory), one active bucket that reaches the batch read.
        _advanceTime(HALF_TERM + 1);

        uint256 live = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.AccruedOnly);

        baseSwapRateOracle.setShouldRevert(true);

        vm.expectRevert("Oracle reverted");
        swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);

        uint256 dead = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.AccruedOnly);
        assertEq(dead, live, "base-rate quotes must not influence the accrued-only mark");
    }

    // ── BUY_FLOATING side (fees ride the floating leg; no compounded basis) ──

    /// The skip is rate-type-independent: on the floating half of the pair the fees route onto
    /// the floating leg and compoundAccruedBase is off, but the projected leg is dropped all the
    /// same, so a dead base oracle must not move or revert the accrued-only mark there either.
    function test_accruedOnly_survivesBaseOracleOutage_floatingSide() public {
        _supplyCollateral(lp1, floatingMarketId, LP_AMOUNT);
        _buySwap(buyer1, floatingMarketId, NOTIONAL);

        _advanceTime(HALF_TERM);

        uint256 live = swapCore.getVirtualSharePrice(floatingMarketId, Types.PriceMode.AccruedOnly);

        floatingBaseSwapRateOracle.setShouldRevert(true);

        vm.expectRevert("Oracle reverted");
        swapCore.getVirtualSharePrice(floatingMarketId, Types.PriceMode.Fair);

        uint256 dead = swapCore.getVirtualSharePrice(floatingMarketId, Types.PriceMode.AccruedOnly);
        assertEq(dead, live, "base-rate quotes must not influence the accrued-only mark");
    }

    // ── Conservative keeps its liveness check ────────────────────────────────

    /// Conservative = min(fair, accruedOnly); its fair leg still performs the batch read, so
    /// the adapter NAV / liquidation-gap guard stay fail-closed during a base-oracle outage.
    function test_conservative_failsClosed_duringBaseOracleOutage() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTime(HALF_TERM);

        baseSwapRateOracle.setShouldRevert(true);

        vm.expectRevert("Oracle reverted");
        swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Conservative);
    }
}
