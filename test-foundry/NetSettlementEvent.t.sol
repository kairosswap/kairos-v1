// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/SwapEvents.sol";

/// @title NetSettlementEventTest
/// @notice Verifies SwapClosed.netSettlement — the signed realized net transfer (buyer perspective)
///         added so consumers can reconstruct the realized closeout without decomposing the unsigned
///         floatingPayment/fixedPayment legs. The invariant under test, for EVERY closure type:
///           netRecipient == 1 (buyer receives) ⇒ netSettlement == +int256(amountSettled)
///           netRecipient == 0 (LP receives)    ⇒ netSettlement == -int256(amountSettled)
contract NetSettlementEventTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_700_000_000;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
    }

    struct Closed {
        uint8 closureType;
        uint256 amountSettled;
        uint8 netRecipient;
        int256 netSettlement;
        bool found;
    }

    /// @notice Decode the subset of SwapClosed fields needed to check the netSettlement invariant.
    function _captureSwapClosed() internal returns (Closed memory c) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != SwapEvents.SwapClosed.selector) continue;
            (
                , // caller
                uint8 closureType,
                , // buyerCollateralReleased
                , // lpCollateralReleased
                uint256 amountSettled,
                , // totalPaymentsMade
                uint8 netRecipient,
                , // floatingPayment
                , // fixedPayment
                , // earlyExitFee
                , // floatingRate
                int256 netSettlement
            ) = abi.decode(
                    logs[i].data,
                    (address, uint8, uint256, uint256, uint256, uint256, uint8, uint256, uint256, uint256, int256, int256)
                );
            c = Closed(closureType, amountSettled, netRecipient, netSettlement, true);
            return c;
        }
    }

    /// @dev Magnitude equals amountSettled; sign tracks netRecipient. Holds for all closure types.
    function _assertInvariant(Closed memory c, uint8 expectedClosureType) internal {
        assertTrue(c.found, "SwapClosed not emitted");
        assertEq(c.closureType, expectedClosureType, "unexpected closure type");
        if (c.netRecipient == 1) {
            assertEq(c.netSettlement, int256(c.amountSettled), "buyer receives: netSettlement = +amountSettled");
        } else {
            assertEq(c.netSettlement, -int256(c.amountSettled), "LP receives: netSettlement = -amountSettled");
        }
    }

    /// @notice Normal expiry: floating (10%) beats fixed (~5%), so the BUY_FIXED buyer is owed and
    ///         receives the net (+).
    function test_netSettlement_normalExpiry() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 1000e6);
        _setOracleRate(referenceRateOracle, 0.10e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        vm.recordLogs();
        _settleSwap(swapId);

        Closed memory c = _captureSwapClosed();
        _assertInvariant(c, 0); // closureType 0 = expired
        assertGt(c.amountSettled, 0, "expected a non-zero settlement");
    }

    /// @notice Early exit with a favorable move for the buyer.
    function test_netSettlement_earlyExit() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 1000e6);
        _setOracleRate(referenceRateOracle, 0.10e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});

        vm.recordLogs();
        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        Closed memory c = _captureSwapClosed();
        _assertInvariant(c, 1); // closureType 1 = earlyExit
    }

    /// @notice Liquidation: a large favorable move makes the pool side underwater, so the pool is
    ///         liquidated and the buyer receives the residual backing (+).
    function test_netSettlement_liquidation() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 1000e6);
        _setOracleRate(referenceRateOracle, 2e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        vm.recordLogs();
        swapCore.liquidateSwap(swapId);

        Closed memory c = _captureSwapClosed();
        _assertInvariant(c, 2); // closureType 2 = liquidated
    }
}
