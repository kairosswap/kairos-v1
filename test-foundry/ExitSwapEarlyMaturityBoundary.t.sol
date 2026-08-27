// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title ExitSwapEarlyMaturityBoundaryTest
/// @notice Verifies the boundary between exitSwapEarly and makePayment at exact maturity.
///
/// At block.timestamp == swap.entryTimestamp + market.swapTerm the swap has reached
/// maturity. exitSwapEarly must reject (E502) so settlement routes through makePayment
/// as a normal expiry — otherwise the buyer would pay the early-exit fee and the
/// closure event would mis-label closureType as 1 (earlyExit) instead of 0 (expired).
///
/// One second before maturity, exitSwapEarly must still succeed — the boundary is
/// strictly exclusive on the early-exit side and inclusive on the makePayment side.
contract ExitSwapEarlyMaturityBoundaryTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_700_000_000;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
    }

    /// @notice exitSwapEarly reverts E502 at exact maturity
    function test_exitSwapEarly_revertsAtExactMaturity() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 1000e6);

        // Warp to exact maturity (entry was at SETUP_TIME, term is DEFAULT_SWAP_TERM)
        vm.warp(SETUP_TIME + DEFAULT_SWAP_TERM);

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});

        vm.prank(buyer1);
        vm.expectRevert(Errors.E502.selector);
        swapCore.exitSwapEarly(requests, buyer1);
    }

    /// @notice makePayment succeeds at exact maturity and records a normal expiry settlement
    function test_makePayment_succeedsAtExactMaturity() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 1000e6);

        vm.warp(SETUP_TIME + DEFAULT_SWAP_TERM);

        _settleSwap(swapId);

        // Confirm normal expiry: settled=true, isEarlyExit=false
        (, , bool settled, bool isEarlyExit, , , , , , , , , , ) = swapCore.swapPositions(swapId);
        assertTrue(settled, "swap should be settled");
        assertFalse(isEarlyExit, "swap should not be flagged as early exit at exact maturity");
    }

    /// @notice exitSwapEarly still works one second before maturity
    function test_exitSwapEarly_succeedsOneSecondBeforeMaturity() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 1000e6);

        vm.warp(SETUP_TIME + DEFAULT_SWAP_TERM - 1);

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});

        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        (, , bool settled, bool isEarlyExit, , , , , , , , , , ) = swapCore.swapPositions(swapId);
        assertTrue(settled, "swap should be settled");
        assertTrue(isEarlyExit, "swap should be flagged as early exit one second before maturity");
    }
}
