// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";

/// @title ExtrapolationTest
/// @notice Tests that getIndexAt extrapolates forward from prior snapshots when no
///         post-target snapshot exists, eliminating the expiryIndex == 0 fallback.
contract ExtrapolationTest is BaseTest {
    uint256 constant LP_AMOUNT = 1_000_000e6;
    uint256 constant NOTIONAL = 100_000e6;

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        // Season the seeded liquidity so the utilization-fee EMA reflects it
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
    }

    // ═══════════════════════════════════════════════════════════════════
    // Extrapolation matches interpolation at constant rate
    // ═══════════════════════════════════════════════════════════════════

    /// @notice With a constant rate, extrapolation (no post-target snapshot) should
    ///         produce the same settlement result as interpolation (with post-target snapshot).
    function test_extrapolation_matchesInterpolation_constantRate() public {
        // Scenario A: with post-expiry snapshot (interpolation path)
        bytes32 swapA = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId); // creates post-expiry snapshot
        (uint256 netA, uint8 recA) = swapCore.getSwapNetAmount(swapA);

        // Settle swap A so it's out of the way
        _settleSwap(swapA);

        // Scenario B: without post-expiry snapshot (extrapolation path)
        // Use a separate vm.warp to ensure timestamp is well past swapB's expiry
        bytes32 swapB = _buySwap(buyer2, fixedMarketId, NOTIONAL);

        // Advance past swapB's expiry. Use explicit warp to avoid any optimizer issues.
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM + 1);

        // Don't call updateMarketRateIndex — force the extrapolation path
        (uint256 netB, uint8 recB) = swapCore.getSwapNetAmount(swapB);

        assertEq(recA, recB, "recipients should match");
        // Allow small tolerance for different entry timestamps
        assertApproxEqRel(netA, netB, 0.01e18, "extrapolation should match interpolation within 1%");
    }

    // ═══════════════════════════════════════════════════════════════════
    // Settlement uses extrapolated index (no post-expiry snapshot needed)
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Settlement should work even without a post-expiry snapshot.
    ///         The extrapolated index should produce a reasonable settlement.
    function test_settlement_usesExtrapolation() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Advance past expiry — do NOT seed a post-expiry snapshot
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settlement calls rateIndex.update() internally which creates a snapshot,
        // but getSwapNetAmount (view) cannot create snapshots.
        // Verify the view returns a non-zero result (extrapolation, not fallback)
        (uint256 netAmount, ) = swapCore.getSwapNetAmount(swapId);

        // With a 5% rate over 1 day, there should be some net amount
        // The key is that this doesn't fall back to the live index path
        assertTrue(netAmount > 0, "extrapolated result should be non-zero");

        // Now settle — should also succeed
        _settleSwap(swapId);
        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "settlement should succeed with extrapolation");
    }

    // ═══════════════════════════════════════════════════════════════════
    // LP share price uses extrapolated index
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Post H-01 fix: LP share price for an expired bucket reflects what
    ///         settlement would realize, which itself depends on the live oracle via
    ///         `rateIndex.update() + getIndexAt(bucketExpiry)`. The view virtually
    ///         interpolates against (now, getFreshIndex()) when no post-expiry snapshot
    ///         exists — the same bracket settle would use. This closes the Vault V2
    ///         LP-share-price manipulation surface.
    ///
    ///         Invariant: view share price equals realized share price after settle.
    ///         (Pre-fix: view was frozen via stale-snapshot extrapolation while settle
    ///          drifted with the live oracle — the H-01 gap.)
    function test_sharePrice_viewMatchesRealized_viaVirtualInterp() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Advance past expiry. Do NOT call updateMarketRateIndex so the view path
        // exercises `getIndexAtVirtual` (no post-expiry snapshot exists).
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Move the live oracle to magnify any divergence the H-01 bug would have.
        _setOracleRate(referenceRateOracle, 0.50e18); // 5% → 50%
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM);

        // Pre-settle view share price (uses virtual interpolation).
        uint256 sharePriceView = swapCore.getPoolSharePrice(fixedMarketId);

        // Realize the swap. Post-fix the view's pre-settle value must equal the
        // realized share price — no gap for a vault cache to extract.
        _settleSwap(swapId);
        uint256 sharePriceRealized = swapCore.getPoolSharePrice(fixedMarketId);

        assertEq(sharePriceView, sharePriceRealized, "view must equal realized share price");
    }

    // ═══════════════════════════════════════════════════════════════════
    // Extrapolation stability over time
    // ═══════════════════════════════════════════════════════════════════

    /// @notice The extrapolated value should remain stable regardless of how much
    ///         time passes after the target, since it's derived from pre-target data only.
    function test_extrapolation_stableOverTime() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Query immediately after expiry
        (uint256 net1, uint8 rec1) = swapCore.getSwapNetAmount(swapId);

        // Wait a long time (10x swap term)
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM * 10);

        // Query again — should be identical
        (uint256 net2, uint8 rec2) = swapCore.getSwapNetAmount(swapId);

        assertEq(rec1, rec2, "recipient should be stable");
        assertEq(net1, net2, "net amount should be stable over time");
    }

    /// @notice Same stability test but for share price.
    function test_sharePriceExtrapolation_stableOverTime() public {
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256 sp1 = swapCore.getPoolSharePrice(fixedMarketId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM * 10);

        uint256 sp2 = swapCore.getPoolSharePrice(fixedMarketId);
        assertEq(sp1, sp2, "share price should be stable over time via extrapolation");
    }

    // ═══════════════════════════════════════════════════════════════════
    // Rate change before expiry is captured correctly
    // ═══════════════════════════════════════════════════════════════════

    /// @notice If the rate changes before expiry, the extrapolation should use the
    ///         most recent pre-expiry rate (from the last two snapshots before expiry).
    function test_extrapolation_capturesPreExpiryRateChange() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Advance halfway, change rate, create snapshot
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        _setOracleRate(referenceRateOracle, 0.10e18); // 5% → 10%
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Advance past expiry (no post-expiry snapshot)
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2 + 1);

        // The extrapolation should use the 10% rate (from the last pre-expiry snapshot)
        // not the original 5% rate. Verify the result is non-zero and settlement works.
        (uint256 netAmount, ) = swapCore.getSwapNetAmount(swapId);
        assertTrue(netAmount > 0, "should produce valid result with rate change");

        _settleSwap(swapId);
        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled);
    }
}
