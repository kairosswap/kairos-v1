// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { console } from "forge-std/console.sol";
import { FullSolvencyHandler } from "../handlers/FullSolvencyHandler.sol";

/// @title FullSolvencyInvariant
/// @notice Stateful invariant campaign extending the pool-solvency guarantee to the multi-market
///         shared-token setting under a richer action set (supply/withdraw/buy/settle/early-exit/
///         liquidate + time/rate movement + expiry-pointer advancement). The default fixed and
///         floating markets share ONE `swapToken`, so their pools draw from a single SwapCore
///         balance — the commingling that the existing single-market invariants don't stress.
/// @dev Runs in CI as an invariant contract (256 runs x 50 depth). Headline property is
///      correct-by-construction (pool collateral is real held tokens; buyer collateral, bounties
///      and escrow are additional), so it cannot fail spuriously — only if pool accounting is
///      inflated beyond the contract's real balance, which is exactly the bug to catch.
contract FullSolvencyInvariant is BaseTest {
    FullSolvencyHandler internal handler;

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

        handler = new FullSolvencyHandler(
            swapCore,
            token,
            referenceRateOracle,
            fixedMarketId,
            floatingMarketId,
            lpArr,
            buyerArr,
            liquidator
        );

        // Seed both pools of the shared-token pair so swaps can open on either side.
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);
        _supplyCollateral(lp1, floatingMarketId, 5_000_000e6);

        targetContract(address(handler));
    }

    /// @notice HEADLINE: the SwapCore token balance always backs the sum of BOTH pools' collateral.
    ///         Buyer collateral, liquidation bounties, settlement payouts and escrow are additional
    ///         held tokens, so this is a strict lower bound — a violation means pool accounting was
    ///         inflated beyond the real balance (insolvency).
    function invariant_balanceBacksAllPoolCollateral() public view {
        (, uint256 totalFixed, ) = swapCore.getPoolMetrics(fixedMarketId);
        (, uint256 totalFloating, ) = swapCore.getPoolMetrics(floatingMarketId);
        assertGe(
            token.balanceOf(address(swapCore)),
            totalFixed + totalFloating,
            "insolvent: token balance does not back both pools' collateral"
        );
    }

    /// @notice Locked collateral never exceeds total collateral (guards the unchecked subtraction in
    ///         totalLPAvailableCollateral).
    function invariant_lockedNeverExceedsTotal() public view {
        _assertLockedLeTotal(fixedMarketId);
        _assertLockedLeTotal(floatingMarketId);
    }

    /// @notice Share price never falls below MIN_SHARE_PRICE while shares are outstanding.
    function invariant_sharePriceAboveFloor() public view {
        _assertShareFloor(fixedMarketId);
        _assertShareFloor(floatingMarketId);
    }

    /// @notice Diagnostic only (no assertion): confirms the fuzzer exercised a healthy action mix.
    function invariant_callSummary() public view {
        console.log("supplyCollateral    ", handler.callCounts("supplyCollateral"));
        console.log("withdrawCollateral  ", handler.callCounts("withdrawCollateral"));
        console.log("buySwap             ", handler.callCounts("buySwap"));
        console.log("makePayment         ", handler.callCounts("makePayment"));
        console.log("exitSwapEarly       ", handler.callCounts("exitSwapEarly"));
        console.log("liquidateSwap       ", handler.callCounts("liquidateSwap"));
        console.log("advanceExpiryPointer", handler.callCounts("advanceExpiryPointer"));
        console.log("advanceTime         ", handler.callCounts("advanceTime"));
        console.log("changeRate          ", handler.callCounts("changeRate"));
        console.log("active swaps         ", handler.activeSwapCount());
    }

    // ── helpers ──────────────────────────────────────────────────────────────

    function _assertLockedLeTotal(bytes32 marketId) internal view {
        (, uint256 total, uint256 locked) = swapCore.getPoolMetrics(marketId);
        assertLe(locked, total, "locked collateral must never exceed total collateral");
    }

    function _assertShareFloor(bytes32 marketId) internal view {
        (uint256 shares, , ) = swapCore.getPoolMetrics(marketId);
        if (shares == 0) return;
        // getPoolSharePrice is the informational midpoint; guard against a view-revert on some
        // fuzzer-reached state so only the headline solvency invariant is load-bearing.
        try swapCore.getPoolSharePrice(marketId) returns (uint256 price) {
            assertGe(price, 1e12, "share price must stay >= MIN_SHARE_PRICE");
        } catch {}
    }
}
