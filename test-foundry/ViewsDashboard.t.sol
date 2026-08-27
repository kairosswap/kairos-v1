// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/ViewsParityBase.sol";

/// @title ViewsDashboardTest
/// @notice Coherence tests for the two composite Views payloads: every field of
///         Views.viewLPDashboard and Views.viewMarketPoolState must equal the individually
///         fetched component it aggregates, in a state where each component is nontrivial
///         (mid-vest cap, mid-drip reserve, active buckets). Also pins the filtering contract
///         (skip unknown markets and share-less positions) and the lpOpsBlocked flag flip.
contract ViewsDashboardTest is ViewsParityBase {
    /// @dev Rich state on the long market: reserve draining from an early exit, one swap still
    ///      open, and lp2 mid-vest with the cap binding after an LP-favorable rate move.
    function _armRichState() internal {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();
        bytes32 s1 = _buySwap(buyer1, mkt, NOTIONAL / 2);
        _buySwap(buyer2, mkt, NOTIONAL / 2); // stays open: pool remains active
        _advanceTime(30 days);
        baseO.setValue(SPIKE_RATE);
        _exitEarly(s1, buyer1); // books the vesting reserve
        vm.roll(block.number + 1);
        _supplyCollateral(lp2, mkt, LP_AMT / 2); // fresh vest window for lp2

        refO.setValue(0.01e18); // LP-favorable drift lifts the burn price above lp2's anchor
        _advanceTime(2 hours);
        vm.roll(block.number + 1);
    }

    // ── viewLPDashboard ─────────────────────────────────────────────────

    function test_dashboard_coherence_midVestMidDrip() public {
        _armRichState();

        // Positive controls: the aggregated components are all nontrivial here.
        assertGt(swapCore.vestingOutstanding(mkt), 0, "reserve must be draining");
        (, , bool capActive) = views.getLpVestState(mkt, lp2);
        assertTrue(capActive, "lp2 cap must be active");

        bytes32[] memory ids = new bytes32[](3);
        ids[0] = fixedMarketId; // lp2 holds no shares here — must be filtered out
        ids[1] = mkt;
        ids[2] = bytes32(uint256(0xdead)); // unknown — must be filtered out

        Views.LpDashboardEntry[] memory entries = views.viewLPDashboard(lp2, ids);
        assertEq(entries.length, 1, "only the market with shares survives the filter");
        Views.LpDashboardEntry memory e = entries[0];

        Types.LpPosition memory pos = swapCore.getLpPosition(mkt, lp2);
        (uint256 mintP, uint256 burnP) = swapCore.getPoolMintAndBurnPrice(mkt);
        uint256 fairP = swapCore.getPoolSharePrice(mkt);

        assertEq(e.marketId, mkt, "marketId");
        assertEq(e.position.shares, pos.shares, "position.shares");
        assertEq(e.position.entryPrice, pos.entryPrice, "position.entryPrice");
        assertEq(e.position.vestEndTimestamp, pos.vestEndTimestamp, "position.vestEndTimestamp");
        assertEq(e.burnValue, swapCore.getLpValue(mkt, lp2), "burnValue == getLpValue");
        assertEq(e.mintPrice, mintP, "mintPrice");
        assertEq(e.burnPrice, burnP, "burnPrice");
        assertEq(e.fairPrice, fairP, "fairPrice");
        assertEq(e.fairValue, Math.mulDiv(pos.shares, fairP, WAD), "fairValue arithmetic");
        assertTrue(e.capActive, "capActive mirrors getLpVestState");
        assertEq(e.vestingOutstanding, swapCore.vestingOutstanding(mkt), "vestingOutstanding");
        assertEq(e.vestingClaim, views.lpVestingClaim(mkt, lp2), "vestingClaim == lpVestingClaim");
        assertTrue(e.market.exists, "market struct populated");
        assertEq(uint256(uint32(e.market.swapTerm)), uint256(TERM), "market.swapTerm");
    }

    /// @notice Expired vest reads capActive == false in the same rich state.
    function test_dashboard_capInactiveForExpiredVest() public {
        _armRichState();

        // lp1's vest (set at the initial supply) expired long ago.
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = mkt;
        Views.LpDashboardEntry[] memory entries = views.viewLPDashboard(lp1, ids);
        assertEq(entries.length, 1, "lp1 present");
        assertFalse(entries[0].capActive, "expired vest must not report an active cap");
        assertGt(entries[0].vestingClaim, 0, "positive control: lp1 still owns reserve pro-rata");
    }

    function test_dashboard_emptyForShareLessLp() public {
        _armRichState();
        bytes32[] memory ids = new bytes32[](2);
        ids[0] = mkt;
        ids[1] = fixedMarketId;
        Views.LpDashboardEntry[] memory entries = views.viewLPDashboard(lp3, ids);
        assertEq(entries.length, 0, "no positions, no entries");
    }

    // ── viewMarketPoolState ─────────────────────────────────────────────

    function test_marketPoolState_coherence() public {
        _armRichState();

        Views.MarketPoolState memory s = views.viewMarketPoolState(mkt);

        (uint256 mintP, uint256 burnP) = swapCore.getPoolMintAndBurnPrice(mkt);
        (uint256 totalShares, uint256 totalCollateral, uint256 locked) = swapCore.getPoolMetrics(mkt);

        assertEq(s.mintPrice, mintP, "mintPrice");
        assertEq(s.burnPrice, burnP, "burnPrice");
        assertEq(s.fairPrice, swapCore.getPoolSharePrice(mkt), "fairPrice");
        assertEq(s.vestingOutstanding, swapCore.vestingOutstanding(mkt), "vestingOutstanding");
        assertGt(s.vestingOutstanding, 0, "positive control: reserve nonzero");
        assertEq(s.totalShares, totalShares, "totalShares");
        assertEq(s.totalCollateral, totalCollateral, "totalCollateral");
        assertEq(s.lockedCollateral, locked, "lockedCollateral");
        assertGt(locked, 0, "positive control: pool active");
        assertEq(s.availableCollateral, swapCore.totalLPAvailableCollateral(mkt), "availableCollateral");
        assertEq(s.utilizationWad, Math.mulDiv(locked, WAD, totalCollateral), "utilizationWad");
        assertEq(s.capBinds, swapCore.anyBucketCapBinds(mkt), "capBinds");
        assertFalse(s.lpOpsBlocked, "LP ops open in this state");
    }

    /// @notice Empty market: WAD prices, zero aggregates, nothing blocked.
    function test_marketPoolState_emptyMarket() public view {
        Views.MarketPoolState memory s = views.viewMarketPoolState(fixedMarketId);
        assertEq(s.mintPrice, WAD, "empty pool mint price is WAD");
        assertEq(s.burnPrice, WAD, "empty pool burn price is WAD");
        assertEq(s.totalShares, 0, "no shares");
        assertEq(s.utilizationWad, 0, "no utilization");
        assertFalse(s.capBinds, "no caps");
        assertFalse(s.lpOpsBlocked, "nothing blocked");
    }

    /// @notice lpOpsBlocked flips when a swap expires unsettled, exactly when the previews and
    ///         live LP calls start reverting E415 — while prices remain readable (documented).
    function test_marketPoolState_lpOpsBlockedFlips() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _buySwap(buyer1, fixedMarketId, 100_000e6);

        assertFalse(views.viewMarketPoolState(fixedMarketId).lpOpsBlocked, "open before expiry");

        _advanceTime(uint256(DEFAULT_SWAP_TERM) + 1); // expiry passes unsettled
        Views.MarketPoolState memory s = views.viewMarketPoolState(fixedMarketId);
        assertTrue(s.lpOpsBlocked, "blocked after unsettled expiry");
        assertGt(s.burnPrice, 0, "prices still readable in the blocked state");

        vm.expectRevert(Errors.E415.selector);
        views.previewSupply(fixedMarketId, 1_000e6);
    }

    function test_marketPoolState_unknownMarketReverts() public {
        vm.expectRevert(Errors.E300.selector);
        views.viewMarketPoolState(bytes32(uint256(0xdead)));
    }
}
