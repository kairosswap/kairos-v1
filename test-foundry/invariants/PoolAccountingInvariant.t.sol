// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../handlers/SwapHandler.sol";

/// @title PoolAccountingInvariant
/// @notice Invariant tests for pool collateral accounting.
///         These properties must hold after any random sequence of protocol operations.
contract PoolAccountingInvariant is BaseTest {
    SwapHandler public handler;

    uint256 constant MIN_SHARE_PRICE = 1e12;

    function setUp() public override {
        super.setUp();

        // Build actor arrays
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

        // Seed both markets with initial LP collateral so swaps can happen
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);
        _supplyCollateral(lp1, floatingMarketId, 5_000_000e6);

        // Only target the handler (fuzzer will call its handler_ functions)
        targetContract(address(handler));
    }

    // ── Invariant 1: Locked collateral <= Total collateral ────────────

    function invariant_lockedLeTotalCollateral() external view {
        _checkLockedLeTotalForMarket(fixedMarketId);
        _checkLockedLeTotalForMarket(floatingMarketId);
    }

    function _checkLockedLeTotalForMarket(bytes32 marketId) internal view {
        (, uint256 totalCollateral, uint256 lockedCollateral) = swapCore.getPoolMetrics(marketId);
        assertLe(lockedCollateral, totalCollateral, "INVARIANT VIOLATED: locked collateral > total collateral");
    }

    // ── Invariant 2: Token balance solvency ───────────────────────────

    function invariant_tokenBalanceSolvency() external view {
        uint256 contractBalance = token.balanceOf(address(swapCore));

        (, uint256 fixedTotal, ) = swapCore.getPoolMetrics(fixedMarketId);
        (, uint256 floatingTotal, ) = swapCore.getPoolMetrics(floatingMarketId);

        // The contract must hold at least as much as the pool collateral totals.
        // Active swap buyer collateral is also held by the contract but released on settlement.
        // We check a conservative lower bound: pool collateral must be covered.
        assertGe(
            contractBalance,
            fixedTotal + floatingTotal,
            "INVARIANT VIOLATED: contract token balance < pool collateral totals"
        );
    }

    // ── Invariant 3: Share price floor ────────────────────────────────

    function invariant_sharePriceFloor() external view {
        _checkSharePriceFloor(fixedMarketId);
        _checkSharePriceFloor(floatingMarketId);
    }

    function _checkSharePriceFloor(bytes32 marketId) internal view {
        (uint256 totalShares, , ) = swapCore.getPoolMetrics(marketId);
        if (totalShares == 0) return; // No shares = no share price to check

        uint256 sharePrice = swapCore.getPoolSharePrice(marketId);
        assertGe(sharePrice, MIN_SHARE_PRICE, "INVARIANT VIOLATED: share price < MIN_SHARE_PRICE");
    }

    // ── Invariant 4: Available collateral non-negative ────────────────

    function invariant_availableCollateralNonNegative() external view {
        _checkAvailableNonNegative(fixedMarketId);
        _checkAvailableNonNegative(floatingMarketId);
    }

    function _checkAvailableNonNegative(bytes32 marketId) internal view {
        (, uint256 totalCollateral, uint256 lockedCollateral) = swapCore.getPoolMetrics(marketId);
        // totalLPAvailableCollateral = totalCollateral - lockedCollateral
        // Since both are uint256, if locked > total it would underflow.
        // The locked <= total invariant covers this, but we verify explicitly.
        assertGe(totalCollateral, lockedCollateral, "INVARIANT VIOLATED: available collateral would underflow");
    }
}
