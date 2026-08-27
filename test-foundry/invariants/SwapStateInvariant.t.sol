// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../handlers/SwapHandler.sol";

/// @title SwapStateInvariant
/// @notice Invariant tests for swap lifecycle properties.
contract SwapStateInvariant is BaseTest {
    SwapHandler public handler;

    function setUp() public override {
        super.setUp();

        address[] memory lpArr = new address[](3);
        lpArr[0] = lp1;
        lpArr[1] = lp2;
        lpArr[2] = lp3;

        address[] memory buyerArr = new address[](3);
        buyerArr[0] = buyer1;
        buyerArr[1] = buyer2;
        buyerArr[2] = buyer3;

        handler = new SwapHandler(
            swapCore,
            token,
            referenceRateOracle,
            fixedMarketId,
            floatingMarketId,
            lpArr,
            buyerArr
        );

        // Seed with LP collateral
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);
        _supplyCollateral(lp1, floatingMarketId, 5_000_000e6);

        targetContract(address(handler));
    }

    // ── Invariant 1: Settled swaps remain settled ─────────────────────

    function invariant_settledSwapsImmutable() external view {
        uint256 total = handler.getAllSwapCount();
        for (uint256 i = 0; i < total; i++) {
            bytes32 swapId = handler.getAllSwapId(i);
            if (handler.ghost_swapSettled(swapId)) {
                (, , , bool settled) = _getSwapState(swapId);
                assertTrue(settled, "INVARIANT VIOLATED: settled swap reverted to unsettled");
            }
        }
    }

    // ── Invariant 2: Active swaps have non-zero pool backing ──────────

    function invariant_activeSwapsHaveBacking() external view {
        uint256 active = handler.getActiveSwapCount();
        for (uint256 i = 0; i < active; i++) {
            bytes32 swapId = handler.getActiveSwapId(i);
            (, , uint256 poolBacking, bool settled) = _getSwapState(swapId);
            if (!settled) {
                assertGt(poolBacking, 0, "INVARIANT VIOLATED: active unsettled swap has zero pool backing");
            }
        }
    }

    // ── Invariant 3: Locked collateral matches sum of active swap backings ─

    function invariant_lockedCollateralMatchesActiveSwaps() external view {
        _checkLockedMatchesSwaps(fixedMarketId);
        _checkLockedMatchesSwaps(floatingMarketId);
    }

    function _checkLockedMatchesSwaps(bytes32 marketId) internal view {
        (, , uint256 lockedCollateral) = swapCore.getPoolMetrics(marketId);

        // Sum pool backing of all active (non-settled) swaps in this market
        uint256 sumBacking = 0;
        uint256 active = handler.getActiveSwapCount();
        for (uint256 i = 0; i < active; i++) {
            bytes32 swapId = handler.getActiveSwapId(i);
            if (handler.ghost_swapMarketId(swapId) == marketId) {
                (, , uint256 poolBacking, bool settled) = _getSwapState(swapId);
                if (!settled) {
                    sumBacking += poolBacking;
                }
            }
        }

        assertEq(lockedCollateral, sumBacking, "INVARIANT VIOLATED: locked collateral != sum of active swap backings");
    }
}
