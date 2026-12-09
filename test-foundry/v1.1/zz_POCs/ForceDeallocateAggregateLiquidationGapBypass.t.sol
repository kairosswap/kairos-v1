// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../MarketAdapterLiquidationForceDeallocate.t.sol";

/// @notice Regression probe for the aggregate accrued-only/fair guard added for H-06.
///         One buyer-liquidatable swap has an immediately realizable recovery which is hidden by
///         the opposite projected leg of a second, solvent swap. Liquidation remains per-swap, so
///         the aggregate comparison can be closed even though liquidating only the first swap still
///         raises the fair LP price.
contract ForceDeallocateAggregateLiquidationGapBypassTest is MarketAdapterLiquidationForceDeallocateTest {
    uint256 internal constant MASK_NOTIONAL = 2_000_000_000e6;
    int256 internal constant MASK_ENTRY_RATE = 0.0001e18;
    int256 internal constant MASK_MARK_RATE = 0.01e18;

    function _enterMaskedLiquidationState() internal returns (bytes32 victimSwap, bytes32 maskSwap) {
        victimSwap = _enterLiquidatableState();

        // The first swap was entered at 5%. The helper has since lowered the live base quote to
        // MASK_ENTRY_RATE, allowing a second BUY_FLOATING swap to lock a near-zero fixed leg.
        maskSwap = _buySwap(buyer2, marketId, MASK_NOTIONAL);

        // At 1%, the first swap still has a pool-negative remaining leg (1% projected floating vs
        // its 5% locked fixed leg), while the second has the opposite, pool-positive remaining leg
        // (1% vs ~0%). The second leg masks the aggregate accrued-only/fair signal.
        _setOracleRate(floatingBaseSwapRateOracle, MASK_MARK_RATE);
        vm.roll(block.number + 1);
    }

    /// Can the mask sit in the SAME sub-bucket as the victim? If yes, a per-bucket guard is fooled
    /// exactly like the market-wide one; if the victim then isn't liquidatable, per-bucket suffices.
    /// Victim 5.5% and mask 4.5% both fall in band 3 ((4,6]); projFloat 5% straddles them.
    function _countOccupiedBuckets() internal view returns (uint256 occ, uint256 lastId) {
        uint256 n = uint256(LONG_NUM_BUCKETS) * 9;
        for (uint256 i = 0; i < n; i++) {
            if (SwapCoreHarness(address(swapCore)).bucketAt(marketId, i).lpNotional > 0) {
                occ++; lastId = i;
            }
        }
    }

    function test_sameBandMask_perBucketSufficiency() public {
        _allocateAdapter(ALLOC);
        _supplyCollateral(lp1, marketId, ALLOC);
        _advanceTime(1 hours + 1); vm.roll(block.number + 1);

        // victim: locked fixed 5.5% (band 3), then reference spike -> buyer-liquidatable.
        _setOracleRate(floatingBaseSwapRateOracle, 0.055e18);
        bytes32 victim = _buySwap(buyer1, marketId, NOTIONAL);
        _advanceTimeAndIndex(ELAPSED);
        _setOracleRate(referenceRateOracle, REF_SPIKE);
        swapCore.updateMarketRateIndex(marketId);

        // mask: locked fixed 4.5% (band 3 too), opposite side of projFloat. Fixed ~4.5% needs real
        // backing (unlike the band-0 ~0% mask), so it must fit the pool — cap at 300M notional.
        _setOracleRate(floatingBaseSwapRateOracle, 0.045e18);
        _buySwap(buyer2, marketId, 300_000_000e6);

        // valuation projected floating = 5% (between 4.5% and 5.5%).
        _setOracleRate(floatingBaseSwapRateOracle, 0.05e18);
        vm.roll(block.number + 1);

        (uint256 occ, ) = _countOccupiedBuckets();
        (uint256 acc, uint256 fair) = _gap();
        uint256 ls = vm.snapshotState();
        (bool okV, ) = address(swapCore).call(abi.encodeWithSignature("liquidateSwap(bytes32)", victim));
        vm.revertToState(ls);

        emit log_named_uint("occupied sub-buckets (1 => victim+mask co-located)", occ);
        emit log_named_uint("market accrued", acc);
        emit log_named_uint("market fair", fair);
        emit log_named_string("guard cancelled (acc<=fair+tol)?", acc <= fair + LIQ_GAP_TOL ? "YES" : "no");
        emit log_named_string("victim independently liquidatable?", okV ? "YES" : "no");
    }

    function test_permissionlessForceDeallocateBypassesAggregateLiquidationGapGuard() public {
        (bytes32 victimSwap,) = _enterMaskedLiquidationState();

        // The targeted first swap is still independently buyer-liquidatable.
        uint256 liqSnap = vm.snapshotState();
        vm.prank(liquidator);
        swapCore.liquidateSwap(victimSwap);
        vm.revertToState(liqSnap);

        // But the book-level signal used by KairosMarketAdapter is now closed, so the guard admits
        // permissionless forceDeallocate even though liquidating victimSwap alone realizes a gain.
        (uint256 accruedOnly, uint256 fair) = _gap();
        emit log_named_uint("accrued-only price", accruedOnly);
        emit log_named_uint("fair price", fair);
        // The mask DOES still close the aggregate accrued-vs-fair signal...
        assertLe(accruedOnly, fair + LIQ_GAP_TOL, "mask closes the aggregate liquidation gap");
        // ...but the non-maskable per-bucket cap-bind guard now fires, so the forced exit reverts.
        assertTrue(swapCore.anyBucketCapBinds(marketId), "cap-bind signal fires despite the masked gap");
        uint256 withdrawal = 50_000e6;
        vm.prank(rando);
        vm.expectRevert(Errors.E421.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), withdrawal, rando);
    }

    /// FIXED: the value-transferring forced exit is now blocked at the guard, so it can never reach
    /// the withdrawal. (Pre-fix this measured a ~4,809 USDC vault→co-LP transfer, > the 2% penalty.)
    function test_maskedForceExit_nowBlocked() public {
        _enterMaskedLiquidationState();
        assertTrue(swapCore.anyBucketCapBinds(marketId), "cap-bind fires in the masked state");
        vm.prank(rando);
        vm.expectRevert(Errors.E421.selector);
        vault.forceDeallocate(address(adapter), _withdraw(0, false), 50_000e6, rando);
    }

}
