// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title RequireMarketSweepTest
/// @notice Every SwapCore entry point that guards on market existence reverts E300 for an unknown id.
///         The guard is one shared body (SwapCore._requireMarket) reached from thirteen sites; this
///         sweep pins each site so a refactor cannot drop one silently. Calls are shaped so every
///         check ahead of the guard passes (sender == onBehalfOf, non-zero receiver / onBehalfOf).
contract RequireMarketSweepTest is BaseTest {
    bytes32 internal constant NO_MARKET = keccak256("RequireMarketSweep.no-such-market");

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, 1_000e6); // the positive control prices a funded pool
    }

    function _expectE300() internal {
        vm.expectRevert(Errors.E300.selector);
    }

    /// The marketOwner modifier runs the guard before the ownership check.
    function test_marketOwnerModifier() public {
        _expectE300();
        swapCore.transferMarketOwnership(NO_MARKET, lp1);
        _expectE300();
        swapCore.terminateMarket(NO_MARKET);
        _expectE300();
        swapCore.setMarketLpWhitelist(NO_MARKET, lp1, true);
    }

    function test_lpEntryPoints() public {
        _expectE300();
        swapCore.getLpPosition(NO_MARKET, lp1);
        _expectE300();
        swapCore.getLpValue(NO_MARKET, lp1);

        vm.prank(lp1);
        _expectE300();
        swapCore.supplyCollateral(NO_MARKET, 1, lp1, 0);

        vm.prank(lp1);
        _expectE300();
        swapCore.withdrawCollateral(NO_MARKET, 1, lp1, lp1, 0, 0);
    }

    function test_buySwap() public {
        vm.prank(buyer1);
        _expectE300();
        swapCore.buySwap(NO_MARKET, 1_000e6, buyer1, 0, 0, type(uint256).max);
    }

    function test_ownershipAndIndex() public {
        _expectE300();
        swapCore.acceptMarketOwnership(NO_MARKET);
        _expectE300();
        swapCore.updateMarketRateIndex(NO_MARKET);
    }

    function test_priceViews() public {
        _expectE300();
        swapCore.getPoolSharePrice(NO_MARKET);
        _expectE300();
        swapCore.getPoolBurnPrice(NO_MARKET);
        _expectE300();
        swapCore.getPoolMintAndBurnPrice(NO_MARKET);
        _expectE300();
        swapCore.vestingOutstanding(NO_MARKET);
        _expectE300();
        swapCore.anyBucketCapBinds(NO_MARKET);
    }

    /// Positive control: the read-only sites answer for a real market, so the E300s above come from
    /// the existence guard and not from some earlier revert the bogus id happened to trip.
    function test_realMarket_passesTheGuard() public view {
        swapCore.getPoolSharePrice(fixedMarketId);
        swapCore.getPoolBurnPrice(fixedMarketId);
        swapCore.getPoolMintAndBurnPrice(fixedMarketId);
        swapCore.vestingOutstanding(fixedMarketId);
        swapCore.anyBucketCapBinds(fixedMarketId);
        swapCore.getLpPosition(fixedMarketId, lp1);
        swapCore.getLpValue(fixedMarketId, lp1);
    }
}
