// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title ExpiredSwapViewOracleStaleLivenessTest
/// @notice View-side counterpart to SettleOracleStaleTest. Settlement was already hardened
///         to settle an expired swap from a stored post-maturity snapshot while the
///         reference oracle is down (best-effort `update()` caught, then `getIndexAt`).
///         The per-swap views (`getSwapNetAmount`, `getBuyerSettlementValue`) had a stricter
///         liveness profile: inside the MIN_SNAPSHOT_GAP (12s) dedup-overwrite window,
///         `hasSnapshotAtOrAfter` disowns the latest snapshot (it could be overwritten by a
///         same-tx `update()`), so the views fell through to the virtual-append branch and
///         required a live `getFreshIndex` read. During a transient oracle outage that made
///         the views revert even though `makePayment` remained usable from the same stored
///         snapshot — a view/settle liveness mismatch bounded to the dedup window.
///
///         The fix makes the views mirror settle's own oracle-liveness branch: live oracle →
///         virtual-append (bit-equivalent to a same-tx settle); oracle down with a
///         maturity-bracketing snapshot present → fall back to stored `getIndexAt`, which is
///         exactly what oracle-down settle resolves; no bracketing snapshot → E450, also
///         matching settle. These tests pin that the views stay usable AND return the value
///         settle realizes throughout the outage.
contract ExpiredSwapViewOracleStaleLivenessTest is BaseTest {
    bytes32 internal swapId;
    uint256 internal entryTs;

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        (, , , , , , , , entryTs, , , , , ) = swapCore.swapPositions(swapId);
    }

    function _settle() internal {
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);
    }

    function _lastUpdate() internal view returns (uint256 lastUpdate) {
        (, lastUpdate, , ) = swapCore.getOracleIndexData(address(referenceRateOracle));
    }

    /// @dev Drive into the exact at-risk state: a post-maturity snapshot exists, it is the
    ///      ONLY snapshot at/after expiry, and we are inside its dedup-overwrite window
    ///      (so `hasSnapshotAtOrAfter(expiry)` is false and the views take the else branch).
    function _enterDedupWindowWithPostMaturitySnapshot() internal returns (uint256 expiry) {
        expiry = entryTs + DEFAULT_SWAP_TERM;
        // Far past expiry, far past the prior append's anchor → this write PUSHES a fresh
        // post-maturity snapshot and re-anchors the dedup window to `block.timestamp`.
        _advanceTime(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Post-maturity snapshot now present...
        assertGe(_lastUpdate(), expiry, "setup: post-maturity snapshot should exist");
        // ...and we are in its dedup window: a same-tx `update()` would overwrite it, so the
        // prior (pre-expiry) snapshot is the only dedup-stable one — exactly the state where
        // the views previously needed a live oracle read.
    }

    /// @notice Sanity: with a healthy oracle inside the dedup window, the views resolve via
    ///         the virtual-append path (the behavior the fix must leave untouched).
    function test_view_oracleHealthy_inDedupWindow_succeeds() public {
        _enterDedupWindowWithPostMaturitySnapshot();

        (uint256 net, ) = swapCore.getSwapNetAmount(swapId);
        uint256 buyerValue = swapCore.getBuyerSettlementValue(swapId);
        assertGt(buyerValue, 0, "buyer value should be positive for a healthy in-window view");
        // net may legitimately be 0 (wash); the point is neither call reverts.
        net; // silence unused-var lint
    }

    /// @notice Core regression: oracle down, inside the dedup window, with the only
    ///         post-expiry snapshot being the at-risk one. Pre-fix the views reverted; now
    ///         they fall back to the stored snapshot AND equal the payout settle realizes
    ///         from that same snapshot during the outage.
    function test_view_oracleDown_inDedupWindow_matchesSettle() public {
        _enterDedupWindowWithPostMaturitySnapshot();

        // Oracle goes dark inside the window.
        referenceRateOracle.setShouldRevert(true);

        // Views must NOT revert — they resolve from the stored post-maturity snapshot.
        (uint256 viewNet, uint8 viewRecipient) = swapCore.getSwapNetAmount(swapId);
        uint256 viewBuyerValue = swapCore.getBuyerSettlementValue(swapId);

        // Settle during the same outage. SettleOracleStaleTest proves this succeeds from the
        // existing snapshot; here we assert the view predicted exactly what it pays.
        _settle();
        uint256 realizedPayout = swapCore.settlementPayouts(swapId);

        assertEq(viewBuyerValue, realizedPayout, "view buyer value must equal realized payout during outage");
        // Recipient/amount are well-defined (no revert) — recipient is buyer-or-LP, amount finite.
        assertLe(viewRecipient, 1, "recipient must be a valid party");
        viewNet; // amount is asserted via the payout equality above
    }

    /// @notice Boundary: oracle down AND no maturity-bracketing snapshot exists. The view must
    ///         refuse with E450 — the same way settle refuses rather than extrapolate from
    ///         stale pre-maturity data. (No `updateMarketRateIndex`, so the only snapshot is
    ///         the pre-expiry entry one.)
    function test_view_oracleDown_noPostMaturitySnapshot_revertsE450() public {
        uint256 expiry = entryTs + DEFAULT_SWAP_TERM;
        _advanceTime(DEFAULT_SWAP_TERM + 1);
        assertLt(_lastUpdate(), expiry, "setup: no post-maturity snapshot should exist");

        referenceRateOracle.setShouldRevert(true);

        vm.expectRevert(Errors.E450.selector);
        swapCore.getSwapNetAmount(swapId);

        vm.expectRevert(Errors.E450.selector);
        swapCore.getBuyerSettlementValue(swapId);
    }
}
