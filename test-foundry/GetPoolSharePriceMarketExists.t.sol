// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title GetPoolSharePriceMarketExistsTest
/// @notice Verifies getPoolSharePrice rejects nonexistent markets instead of
///         returning the WAD empty-pool default.
///
/// A never-created marketId has a zero-initialized Market struct: exists == false
/// and pool.totalShares == 0. Without the exists check, getPoolSharePrice would
/// hit the `totalShares == 0` branch and report a valid-looking 1e18 — misleading
/// off-chain consumers that treat a successful response as proof the market exists.
contract GetPoolSharePriceMarketExistsTest is BaseTest {
    /// @notice getPoolSharePrice reverts E300 for a market that was never created
    function test_getPoolSharePrice_revertsForNonexistentMarket() public {
        bytes32 fakeMarketId = keccak256("does-not-exist");

        vm.expectRevert(Errors.E300.selector);
        swapCore.getPoolSharePrice(fakeMarketId);
    }

    /// @notice getPoolSharePrice still returns the WAD default for a real market with an empty pool
    function test_getPoolSharePrice_existingEmptyPoolReturnsWad() public view {
        // fixedMarketId is created in setUp but has no LP collateral supplied yet.
        assertEq(swapCore.getPoolSharePrice(fixedMarketId), 1e18, "empty real market should price 1:1");
    }
}
