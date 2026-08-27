// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/SwapEvents.sol";

/// @title LpCollateralReleasedEventTest
/// @notice Verifies SwapClosed.lpCollateralReleased — the GROSS locked LP backing cleared for the
///         swap. The invariant under test, for EVERY closure type:
///           lpCollateralReleased == pool.lockedCollateral reduction observed across the close
///         It is NOT the net collateral LPs retain: when the pool pays out (netRecipient == 1),
///         the payout is funded from this backing. Off-chain consumers that mirror
///         pool.lockedCollateral (e.g. the indexer's running counter) rely on the gross semantics.
contract LpCollateralReleasedEventTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_700_000_000;
    uint256 internal constant LP_SUPPLY = 1_000_000e6;
    uint256 internal constant NOTIONAL = 10_000e6;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, LP_SUPPLY);
        _supplyCollateral(lp1, floatingMarketId, LP_SUPPLY);
        // Age the seeded liquidity past the utilization-fee EMA window so swaps
        // price it as seasoned incumbent liquidity.
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
    }

    struct Closed {
        uint8 closureType;
        uint256 lpCollateralReleased;
        uint256 amountSettled;
        uint8 netRecipient;
        bool found;
    }

    /// @notice Decode the subset of SwapClosed fields needed to check the gross-unlock invariant.
    function _captureSwapClosed() internal returns (Closed memory c) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != SwapEvents.SwapClosed.selector) continue;
            (
                , // caller
                uint8 closureType,
                , // buyerCollateralReleased
                uint256 lpCollateralReleased,
                uint256 amountSettled,
                , // totalPaymentsMade
                uint8 netRecipient,
                , // floatingPayment
                , // fixedPayment
                , // earlyExitFee
                , // floatingRate

            ) = abi.decode(
                    logs[i].data,
                    (address, uint8, uint256, uint256, uint256, uint256, uint8, uint256, uint256, uint256, int256, int256)
                );
            c = Closed(closureType, lpCollateralReleased, amountSettled, netRecipient, true);
            return c;
        }
    }

    /// @dev The emitted value must equal the observed pool.lockedCollateral reduction.
    function _assertGrossUnlock(Closed memory c, uint8 expectedClosureType, uint256 lockedReduction) internal {
        assertTrue(c.found, "SwapClosed not emitted");
        assertEq(c.closureType, expectedClosureType, "unexpected closure type");
        assertEq(c.lpCollateralReleased, lockedReduction, "lpCollateralReleased != lockedCollateral reduction");
    }

    /// @notice Normal expiry, buyer-favorable: floating (10%) beats fixed (~5%), so the pool pays
    ///         the buyer out of the locked backing. The event still reports the gross unlock —
    ///         net LP retention is lpCollateralReleased - amountSettled.
    function test_lpCollateralReleased_normalExpiry_poolPays() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.10e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        (, , uint256 lockedBefore) = _getPoolMetrics(fixedMarketId);
        vm.recordLogs();
        _settleSwap(swapId);
        (, , uint256 lockedAfter) = _getPoolMetrics(fixedMarketId);

        Closed memory c = _captureSwapClosed();
        _assertGrossUnlock(c, 0, lockedBefore - lockedAfter); // closureType 0 = expired
        // Pin the gross-vs-net distinction: the pool paid the buyer from the backing, so the
        // gross unlock strictly exceeds what LPs retained.
        assertEq(c.netRecipient, 1, "expected a buyer-favorable settlement");
        assertGt(c.amountSettled, 0, "expected a non-zero payout");
        assertLe(c.amountSettled, c.lpCollateralReleased, "payout is funded from the unlocked backing");
    }

    /// @notice Early exit with a favorable move for the buyer.
    function test_lpCollateralReleased_earlyExit() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.10e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});

        (, , uint256 lockedBefore) = _getPoolMetrics(fixedMarketId);
        vm.recordLogs();
        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);
        (, , uint256 lockedAfter) = _getPoolMetrics(fixedMarketId);

        Closed memory c = _captureSwapClosed();
        _assertGrossUnlock(c, 1, lockedBefore - lockedAfter); // closureType 1 = earlyExit
    }

    /// @notice Pool-side liquidation: a large favorable move for the BUY_FIXED buyer makes the
    ///         pool side underwater. The backing is fully consumed by the buyer payout and the
    ///         liquidator reward, but the event still reports the gross unlock.
    function test_lpCollateralReleased_poolLiquidation() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 2e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        (, , uint256 lockedBefore) = _getPoolMetrics(fixedMarketId);
        vm.recordLogs();
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
        (, , uint256 lockedAfter) = _getPoolMetrics(fixedMarketId);

        Closed memory c = _captureSwapClosed();
        assertGt(lockedBefore - lockedAfter, 0, "liquidation must unlock the pool backing");
        _assertGrossUnlock(c, 2, lockedBefore - lockedAfter); // closureType 2 = liquidated
        assertEq(c.netRecipient, 1, "expected a pool-side liquidation");
    }

    /// @notice Buyer-side liquidation (floating market, reference rate spikes): the backing goes
    ///         back to LPs untouched and the buyer's collateral is absorbed by the pool.
    function test_lpCollateralReleased_buyerLiquidation() public {
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, NOTIONAL);
        _advanceTimeAndIndex((uint256(DEFAULT_SWAP_TERM) * 3) / 4);
        _setOracleRate(referenceRateOracle, 2.5e18);
        swapCore.updateMarketRateIndex(floatingMarketId);

        (, , uint256 lockedBefore) = _getPoolMetrics(floatingMarketId);
        vm.recordLogs();
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
        (, , uint256 lockedAfter) = _getPoolMetrics(floatingMarketId);

        Closed memory c = _captureSwapClosed();
        assertGt(lockedBefore - lockedAfter, 0, "liquidation must unlock the pool backing");
        _assertGrossUnlock(c, 2, lockedBefore - lockedAfter); // closureType 2 = liquidated
        assertEq(c.netRecipient, 0, "expected a buyer-side liquidation");
    }
}
