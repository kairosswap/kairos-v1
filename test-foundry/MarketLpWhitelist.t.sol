// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";
import "../contracts/lib/Errors.sol";

/// @title MarketLpWhitelistTest
/// @notice Foundry port of test/contract/MarketLpWhitelist.test.ts.
///         Covers per-market LP whitelist: creation-time flag + creator auto-whitelist,
///         owner-only management (E202/E205), supplyCollateral gating (E201),
///         withdraw semantics (whitelist is supply-only), and cross-market isolation.
contract MarketLpWhitelistTest is BaseTest {
    // Re-declare event for vm.expectEmit (see contracts/lib/SwapEvents.sol)
    event MarketLpWhitelistUpdated(bytes32 indexed marketId, address indexed lp, bool isWhitelisted);

    uint256 internal constant SUPPLY_AMOUNT = 1_000e6; // 1000 USDC (6 decimals)

    // Whitelist-enabled market pair (default BaseTest pair has lpWhitelistEnabled = false)
    bytes32 public wlFixedId;
    bytes32 public wlFloatingId;

    function setUp() public override {
        super.setUp(); // creates default market pair with lpWhitelistEnabled = false

        // Second market pair, identical to BaseTest's default except lpWhitelistEnabled = true.
        // Market IDs stay unique because generateMarketId mixes in a global nonce.
        (wlFixedId, wlFloatingId) = _createMarketPair(true);
    }

    // ── Helpers ────────────────────────────────────────────────────────

    /// @notice Create a market pair with the BaseTest default params and the given whitelist flag
    function _createMarketPair(bool lpWhitelistEnabled) internal returns (bytes32 fixedId, bytes32 floatingId) {
        (fixedId, floatingId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true, // earlyExitAllowed
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle), // fixed risk premium oracle
            address(riskPremiumOracle), // floating risk premium oracle
            lpWhitelistEnabled,
            1, // minCollateral
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    /// @notice Read lpWhitelistEnabled from the auto-generated markets getter
    /// @dev Market struct has 22 fields (including the nested Pool at index 9);
    ///      lpWhitelistEnabled is field index 20, followed only by minCollateral.
    function _lpWhitelistEnabled(bytes32 marketId) internal view returns (bool enabled) {
        (, , , , , , , , , , , , , , , , , , , , enabled, ) = swapCore.markets(marketId);
    }

    /// @notice Expect an E201 revert when `lp` supplies to `marketId`
    function _expectSupplyRevertsE201(address lp, bytes32 marketId) internal {
        _mintAndApprove(lp, SUPPLY_AMOUNT);
        vm.expectRevert(Errors.E201.selector);
        vm.prank(lp);
        swapCore.supplyCollateral(marketId, SUPPLY_AMOUNT, lp, 0);
    }

    // ── Market creation ────────────────────────────────────────────────

    /// @notice lpWhitelistEnabled flag is stored per market pair
    function test_createMarket_storesLpWhitelistFlag() public view {
        assertTrue(_lpWhitelistEnabled(wlFixedId), "wl fixed market should have flag set");
        assertTrue(_lpWhitelistEnabled(wlFloatingId), "wl floating market should have flag set");
        assertFalse(_lpWhitelistEnabled(fixedMarketId), "default fixed market should not have flag set");
        assertFalse(_lpWhitelistEnabled(floatingMarketId), "default floating market should not have flag set");
    }

    /// @notice Creating with lpWhitelistEnabled = true auto-whitelists the creator
    function test_createMarket_whitelistEnabled_autoWhitelistsCreator() public view {
        assertTrue(swapCore.marketLpWhitelist(wlFixedId, address(this)), "creator should be whitelisted (fixed)");
        assertTrue(swapCore.marketLpWhitelist(wlFloatingId, address(this)), "creator should be whitelisted (floating)");
    }

    /// @notice Creating with lpWhitelistEnabled = false does NOT auto-whitelist the creator
    function test_createMarket_whitelistDisabled_doesNotWhitelistCreator() public view {
        assertFalse(swapCore.marketLpWhitelist(fixedMarketId, address(this)), "creator should not be whitelisted");
        assertFalse(swapCore.marketLpWhitelist(floatingMarketId, address(this)), "creator should not be whitelisted");
    }

    // ── Whitelist management ───────────────────────────────────────────

    /// @notice Market owner can add an LP; MarketLpWhitelistUpdated(marketId, lp, true) is emitted
    function test_setMarketLpWhitelist_ownerAdds_emitsEvent() public {
        vm.expectEmit(true, true, false, true, address(swapCore));
        emit MarketLpWhitelistUpdated(wlFixedId, lp1, true);
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, true);

        assertTrue(swapCore.marketLpWhitelist(wlFixedId, lp1), "lp1 should be whitelisted");
    }

    /// @notice Market owner can remove an LP; MarketLpWhitelistUpdated(marketId, lp, false) is emitted
    function test_setMarketLpWhitelist_ownerRemoves_emitsEvent() public {
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, true);

        vm.expectEmit(true, true, false, true, address(swapCore));
        emit MarketLpWhitelistUpdated(wlFixedId, lp1, false);
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, false);

        assertFalse(swapCore.marketLpWhitelist(wlFixedId, lp1), "lp1 should no longer be whitelisted");
    }

    /// @notice Non-owner cannot add to the whitelist (E202)
    function test_setMarketLpWhitelist_nonOwnerAdd_reverts() public {
        vm.expectRevert(Errors.E202.selector);
        vm.prank(lp1);
        swapCore.setMarketLpWhitelist(wlFixedId, lp2, true);
    }

    /// @notice Non-owner cannot remove from the whitelist (E202)
    function test_setMarketLpWhitelist_nonOwnerRemove_reverts() public {
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, true);

        vm.expectRevert(Errors.E202.selector);
        vm.prank(lp1);
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, false);
    }

    /// @notice Add/remove on a market with lpWhitelistEnabled = false reverts (E205)
    function test_setMarketLpWhitelist_disabledMarket_reverts() public {
        vm.expectRevert(Errors.E205.selector);
        swapCore.setMarketLpWhitelist(fixedMarketId, lp1, true);

        vm.expectRevert(Errors.E205.selector);
        swapCore.setMarketLpWhitelist(fixedMarketId, lp1, false);
    }

    // ── supplyCollateral gating ────────────────────────────────────────

    /// @notice Whitelisted LP can supply collateral on a whitelist-enabled market
    function test_supplyCollateral_whitelistedLp_succeeds() public {
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, true);

        _supplyCollateral(lp1, wlFixedId, SUPPLY_AMOUNT);

        assertGt(swapCore.getLpShares(wlFixedId, lp1), 0, "lp1 should have LP shares");
    }

    /// @notice The auto-whitelisted market creator can supply collateral
    function test_supplyCollateral_autoWhitelistedCreator_succeeds() public {
        token.mint(address(this), SUPPLY_AMOUNT);
        token.approve(address(swapCore), SUPPLY_AMOUNT);

        swapCore.supplyCollateral(wlFixedId, SUPPLY_AMOUNT, address(this), 0);

        assertGt(swapCore.getLpShares(wlFixedId, address(this)), 0, "creator should have LP shares");
    }

    /// @notice Non-whitelisted LP cannot supply collateral (E201)
    function test_supplyCollateral_nonWhitelistedLp_reverts() public {
        _expectSupplyRevertsE201(lp1, wlFixedId);
    }

    /// @notice Anyone can supply on a market with lpWhitelistEnabled = false
    function test_supplyCollateral_disabledMarket_anyLpSucceeds() public {
        // lp1 was never whitelisted anywhere
        _supplyCollateral(lp1, fixedMarketId, SUPPLY_AMOUNT);

        assertGt(swapCore.getLpShares(fixedMarketId, lp1), 0, "lp1 should have LP shares on default market");
    }

    /// @notice An LP removed from the whitelist can no longer supply (E201)
    function test_supplyCollateral_removedLp_reverts() public {
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, true);
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, false);

        _expectSupplyRevertsE201(lp1, wlFixedId);
    }

    // ── Withdraw semantics ─────────────────────────────────────────────

    /// @notice Whitelisted LP who supplied can withdraw their full position
    function test_withdrawCollateral_whitelistedLp_succeeds() public {
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, true);
        _supplyCollateral(lp1, wlFixedId, SUPPLY_AMOUNT);

        // Advance one block past the same-block deposit/withdraw lock (E413)
        vm.roll(block.number + 1);

        vm.prank(lp1);
        swapCore.withdrawCollateral(wlFixedId, type(uint256).max, lp1, lp1, 0, 0);

        assertEq(swapCore.getLpShares(wlFixedId, lp1), 0, "all shares should be redeemed");
        assertEq(token.balanceOf(lp1), SUPPLY_AMOUNT, "full collateral should be returned");
    }

    /// @notice The whitelist gates supply only: an LP removed AFTER supplying can still withdraw
    function test_withdrawCollateral_afterWhitelistRemoval_succeeds() public {
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, true);
        _supplyCollateral(lp1, wlFixedId, SUPPLY_AMOUNT);

        // Remove lp1 from the per-market whitelist after they supplied
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, false);

        vm.roll(block.number + 1);

        vm.prank(lp1);
        swapCore.withdrawCollateral(wlFixedId, type(uint256).max, lp1, lp1, 0, 0);

        assertEq(swapCore.getLpShares(wlFixedId, lp1), 0, "all shares should be redeemed");
        assertEq(token.balanceOf(lp1), SUPPLY_AMOUNT, "full collateral should be returned");
    }

    // ── Isolation & multiple LPs ───────────────────────────────────────

    /// @notice Multiple whitelisted LPs can supply on the same market
    function test_supplyCollateral_multipleWhitelistedLps_succeed() public {
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, true);
        swapCore.setMarketLpWhitelist(wlFixedId, lp2, true);

        _supplyCollateral(lp1, wlFixedId, SUPPLY_AMOUNT);
        _supplyCollateral(lp2, wlFixedId, SUPPLY_AMOUNT);

        assertGt(swapCore.getLpShares(wlFixedId, lp1), 0, "lp1 should have LP shares");
        assertGt(swapCore.getLpShares(wlFixedId, lp2), 0, "lp2 should have LP shares");
    }

    /// @notice Per-market whitelists are isolated between whitelist-enabled markets
    function test_whitelist_isolatedBetweenMarkets() public {
        // Second whitelist-enabled market pair (unique IDs via global nonce)
        (bytes32 wl2FixedId, ) = _createMarketPair(true);

        // lp1 whitelisted only on the first market, lp2 only on the second
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, true);
        swapCore.setMarketLpWhitelist(wl2FixedId, lp2, true);

        // lp1 can supply to market 1 but not market 2
        _supplyCollateral(lp1, wlFixedId, SUPPLY_AMOUNT);
        assertGt(swapCore.getLpShares(wlFixedId, lp1), 0, "lp1 should have shares on market 1");
        _expectSupplyRevertsE201(lp1, wl2FixedId);

        // lp2 can supply to market 2 but not market 1
        _supplyCollateral(lp2, wl2FixedId, SUPPLY_AMOUNT);
        assertGt(swapCore.getLpShares(wl2FixedId, lp2), 0, "lp2 should have shares on market 2");
        _expectSupplyRevertsE201(lp2, wlFixedId);
    }

    /// @notice Whitelisting on the enabled market does not restrict or affect the default market
    function test_whitelist_doesNotAffectDefaultMarket() public {
        // lp1 whitelisted on the whitelist-enabled market only
        swapCore.setMarketLpWhitelist(wlFixedId, lp1, true);

        // lp2 (whitelisted nowhere) can still supply freely on the default market
        _supplyCollateral(lp2, fixedMarketId, SUPPLY_AMOUNT);
        assertGt(swapCore.getLpShares(fixedMarketId, lp2), 0, "lp2 should have shares on default market");

        // and the whitelist-enabled market still rejects lp2
        _expectSupplyRevertsE201(lp2, wlFixedId);
    }
}
