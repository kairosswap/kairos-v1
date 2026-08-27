// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";

/// @title H-01 view-layer invariant: getSwapNetAmount agrees with realized settlement
/// @notice
///   The H-01 finding showed that for an expired-unsettled swap with no post-expiry
///   snapshot, `getSwapNetAmount` (the view-path MtM) and `_settleSwaps` (the realized
///   settlement) resolved different oracle indices: the view extrapolated from stale
///   snapshots while settle first wrote a fresh snapshot via `rateIndex.update()`.
///   Vault V2-style first-read totalAssets caches let an attacker extract that gap.
///
///   The fix in Utils.getSwapNetAmount virtually interpolates `(now, getFreshIndex())`
///   into the bracket when no post-expiry snapshot exists — mirroring exactly what
///   settle would resolve. This contract verifies the resulting invariant:
///
///     For any expired-unsettled swap, the buyer payout *predicted* by `getSwapNetAmount`
///     equals the buyer payout *realized* by a permissionless `makePayment`.
///
///   That equality means a 3rd-party `makePayment` between a vault's cached totalAssets
///   read and a subsequent share burn/mint cannot move adapter NAV — closing the
///   H-01 share-price-manipulation surface at the protocol level.
contract H01ViewLayerInvariantTest is BaseTest {
    address public attacker;

    function setUp() public override {
        super.setUp();
        attacker = makeAddr("attacker");
        // Seed LP pool so buyer swaps can be filled
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);
        _supplyCollateral(lp1, floatingMarketId, 5_000_000e6);
    }

    // ── Helpers ────────────────────────────────────────────────────────────

    /// @dev Reads the buyer's predicted payout-on-settle from current view state.
    ///      Mirrors the formula used by `KairosBuyerAdapter._realAssets()` exactly.
    function _predictedPayout(bytes32 swapId) internal view returns (uint256) {
        (uint256 netAmount, uint8 netRecipient) = swapCore.getSwapNetAmount(swapId);
        (
            , , , ,
            uint256 collateralBalance,
            , , , , , , , ,
            uint256 liquidationBounty
        ) = swapCore.swapPositions(swapId);

        uint256 totalBuyerValue = collateralBalance + liquidationBounty;
        if (netRecipient == 1) {
            // LP pays buyer
            return totalBuyerValue + netAmount;
        }
        // Buyer pays LP, floored at 0
        return netAmount >= totalBuyerValue ? 0 : totalBuyerValue - netAmount;
    }

    function _settleByAttacker(bytes32 swapId) internal {
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        vm.prank(attacker);
        swapCore.makePayment(ids);
    }

    // ── Core invariant: pre-settle MtM == post-settle realized ─────────────

    /// @dev BUY_FIXED, no post-expiry snapshot. This is the H-01 trigger condition:
    ///      `update()` was last called at buy time, so the latest snapshot is pre-expiry.
    ///      Pre-fix, `getSwapNetAmount` extrapolated stale snapshots; settle realized a
    ///      different value via its own `update() + getIndexAt(expiry)`. Post-fix, the
    ///      view virtually appends `(now, getFreshIndex())` and matches settle exactly.
    function test_h01_invariant_fixedBuy_noPostExpirySnapshot() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        // Move past expiry WITHOUT any oracle update — leaves no post-expiry snapshot.
        // MockOracle's getCumulativeIndex auto-projects from elapsed time, so the live
        // oracle has moved meaningfully even though no snapshot was written.
        _advanceTime(DEFAULT_SWAP_TERM + 7_200); // 2h past expiry

        // Snapshot the view-path prediction BEFORE settle
        uint256 predicted = _predictedPayout(swapId);
        uint256 balanceBefore = token.balanceOf(buyer1);

        // Permissionless settle by an unrelated third party
        _settleByAttacker(swapId);

        // Realized payout: what the buyer's wallet actually received
        uint256 realized = token.balanceOf(buyer1) - balanceBefore;

        assertEq(realized, predicted, "view-path MtM must equal realized settlement");
    }

    /// @dev BUY_FLOATING side of the pair — exercises the other rate-type branch
    ///      where `buyerOwes` is flipped and the floating leg includes fees.
    function test_h01_invariant_floatingBuy_noPostExpirySnapshot() public {
        bytes32 swapId = _buySwap(buyer2, floatingMarketId, 100_000e6);
        _advanceTime(DEFAULT_SWAP_TERM + 7_200);

        uint256 predicted = _predictedPayout(swapId);
        uint256 balanceBefore = token.balanceOf(buyer2);

        _settleByAttacker(swapId);

        uint256 realized = token.balanceOf(buyer2) - balanceBefore;
        assertEq(realized, predicted, "BUY_FLOATING: view MtM must equal realized");
    }

    /// @dev Long-delay variant: settle far past expiry. Pre-fix this was where the
    ///      extrapolation error was largest; post-fix the invariant must still hold.
    function test_h01_invariant_longDelayPostExpiry() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        // Days past expiry, no updates in between
        _advanceTime(DEFAULT_SWAP_TERM + 7 days);

        uint256 predicted = _predictedPayout(swapId);
        uint256 balanceBefore = token.balanceOf(buyer1);

        _settleByAttacker(swapId);

        uint256 realized = token.balanceOf(buyer1) - balanceBefore;
        assertEq(realized, predicted, "long-delay settle: invariant holds");
    }

    /// @dev Invariant must also hold when a post-expiry snapshot DOES exist — i.e.
    ///      the `hasSnapshotAtOrAfter == true` branch. This is the existing safe path
    ///      that the fix preserves.
    function test_h01_invariant_postExpirySnapshotExists() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        // Cross expiry, then call updateMarketRateIndex to write a post-expiry snapshot.
        _advanceTime(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Then wait further — the view should now use the existing post-expiry snapshot
        // (and `getIndexAt` interpolation), not the virtual path.
        _advanceTime(3_600);

        uint256 predicted = _predictedPayout(swapId);
        uint256 balanceBefore = token.balanceOf(buyer1);

        _settleByAttacker(swapId);

        uint256 realized = token.balanceOf(buyer1) - balanceBefore;
        assertEq(realized, predicted, "stored-snapshot path: invariant still holds");
    }

    /// @dev Same-block invariant: `getSwapNetAmount` must equal `settle` realization
    ///      even when a `makePayment` happens immediately. This is the timing the
    ///      Vault V2 cache attack actually requires — read NAV, settle, redeem all
    ///      in one transaction.
    function test_h01_invariant_settleInSameBlock() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        _advanceTime(DEFAULT_SWAP_TERM + 1);

        // All three steps in the same block — no warp between read and settle.
        uint256 predicted = _predictedPayout(swapId);
        uint256 balanceBefore = token.balanceOf(buyer1);
        _settleByAttacker(swapId);
        uint256 realized = token.balanceOf(buyer1) - balanceBefore;

        assertEq(realized, predicted, "same-block read-then-settle: invariant holds");
    }
}
