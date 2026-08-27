// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";

/// @title NavBoundsOrderingTest
/// @notice End-to-end ordering regressions for the two NAV findings, under conservative bound
///         pricing (mint at accrued-upper, burn at min-of-lower-bounds):
///         1. Cap-after-netting: a deposit while a bucket hides a capped-loser/winner claim must
///            not capture the hidden value — depositing before vs after the positions close must
///            not favor the early depositor.
///         2. Liquidation ordering: minting just before a buyer-side liquidation, or fully
///            exiting just before a pool-side liquidation, must never beat transacting after it
///            (including the incentive slice: the trigger nets the reward out, the transfer
///            does not).
///         Every assertion is directional: conservative pricing may penalize the transactor
///         (incumbent-favored) but must never advantage them.
contract NavBoundsOrderingTest is BaseTest {
    uint256 internal constant LP_AMT = 1_000_000e6;
    uint256 internal constant ENTRANT_AMT = 1_000_000e6;
    uint256 internal constant NOTIONAL = 2_000_000e6;

    /// Vest window (Admin default 12h) plus dust.
    uint256 internal constant VEST_WAIT = 12 hours + 1;

    /// @dev Tolerance for ordering comparisons: rounding dust across mint/burn/settle paths.
    uint256 internal constant TOL = 1e4; // 0.01 tokens at 6 decimals

    // ─────────────────────────────────────────────────────────────────────
    //  Finding 1: cap-after-netting — deposit must not capture a hidden claim
    // ─────────────────────────────────────────────────────────────────────

    /// The finding's shape on the production path: two same-window BUY_FIXED swaps whose raw PnLs
    /// offset while the loser is capped at its own backing (hidden positive claim). An entrant
    /// deposits either just before the positions close (attack ordering) or from the identical
    /// state after they close. The early deposit must not end up with more than the late one.
    function test_capAfterNetting_depositOrderingConverges() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMT);
        _seasonPool(); // seed prices as incumbent liquidity, so stored rates stay in-band

        // BOTH fixed rates in one rate band (band 8, 20–50%) so they share a sub-bucket and the
        // per-bucket netting is exercised (different bands would be separated by the banding
        // alone). Loser: LP receives 22% vs a ~35% realized floating leg → LP loss past its
        // backing. Winner: LP receives 48% > 35% → LP gain, within its buyer-collateral cap.
        _setOracleRate(baseSwapRateOracle, 0.22e18);
        bytes32 loser = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(baseSwapRateOracle, 0.48e18);
        bytes32 winner = _buySwap(buyer2, fixedMarketId, NOTIONAL);

        // Drive realized floating to ~35% annualized and go near expiry.
        _setOracleRate(referenceRateOracle, 0.35e18);
        _advanceTimeAndIndex(uint256(DEFAULT_SWAP_TERM) - 60);
        _setOracleRate(baseSwapRateOracle, DEFAULT_BASE_RATE);

        uint256 snap = vm.snapshotState();

        // ── Ordering A: entrant deposits BEFORE the positions close ──
        _supplyCollateral(lp2, fixedMarketId, ENTRANT_AMT);
        _advanceTimeAndIndex(61);
        _settleSwap(loser);
        _settleSwap(winner);
        uint256 outBefore = _fullExitAfterVest(lp2);

        // ── Ordering B: identical state, entrant deposits AFTER the positions close ──
        vm.revertToState(snap);
        _advanceTimeAndIndex(61);
        _settleSwap(loser);
        _settleSwap(winner);
        _supplyCollateral(lp2, fixedMarketId, ENTRANT_AMT);
        uint256 outAfter = _fullExitAfterVest(lp2);

        // The attack ordering must not beat the honest one.
        assertLe(outBefore, outAfter + TOL, "early deposit must not capture the hidden netted claim");
    }

    // ─────────────────────────────────────────────────────────────────────
    //  Finding 2, mint direction: deposit just before a buyer-side liquidation
    // ─────────────────────────────────────────────────────────────────────

    /// Buyer-side liquidation is reachable on the BUY_FLOATING market (buyer pays floating): a
    /// floating spike grows the buyer's accrued obligation past their collateral. A deposit
    /// landing just before that seizure must not capture it.
    function test_mintBeforeBuyerLiquidation_orderingConverges() public {
        _supplyCollateral(lp1, floatingMarketId, LP_AMT);
        _seasonPool(); // incumbent-fee collateral sizing keeps the term/8 trigger reachable

        bytes32 swapId = _buySwap(buyer1, floatingMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.80e18); // floating spike

        _marchToLiquidatable(1, 8, swapId); // buyer-side liquidatable by term/8

        uint256 snap = vm.snapshotState();

        // ── Ordering A: entrant deposits, THEN the liquidation lands ──
        _supplyCollateral(lp2, floatingMarketId, ENTRANT_AMT);
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
        uint256 outBefore = _fullExitAfterVestOn(floatingMarketId, lp2);

        // ── Ordering B: liquidation first, then the deposit ──
        vm.revertToState(snap);
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
        _supplyCollateral(lp2, floatingMarketId, ENTRANT_AMT);
        uint256 outAfter = _fullExitAfterVestOn(floatingMarketId, lp2);

        assertLe(outBefore, outAfter + TOL, "minting before a buyer liquidation must not capture the seizure");
    }

    // ─────────────────────────────────────────────────────────────────────
    //  Finding 2, burn direction: exit just before a pool-side liquidation
    // ─────────────────────────────────────────────────────────────────────

    /// Pool-side liquidation on the BUY_FIXED market: LP receives a small fixed leg while
    /// floating spikes, so accrued pool debt reaches the (backing − incentive) trigger. A vested
    /// LP fully exiting just before the liquidation must not receive more than exiting just
    /// after it — the incentive slice included.
    function test_burnBeforePoolLiquidation_orderingConverges() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMT);
        _supplyCollateral(lp2, fixedMarketId, LP_AMT);

        _setOracleRate(baseSwapRateOracle, 0.02e18);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.60e18); // floating spike against the pool
        _setOracleRate(baseSwapRateOracle, DEFAULT_BASE_RATE);

        _marchToLiquidatable(1, 2, swapId); // pool-side liquidatable by term/2

        // No vest wait: the pool is underwater (pool-side liquidatable ⇒ currentPrice < the
        // ~1.0 deposit anchor), so the upside-only profit-vest cap cannot bind — the exit is
        // priced purely by the pool marks. Rolling one block clears the 1-block deposit lock.
        vm.roll(block.number + 1);

        uint256 snap = vm.snapshotState();

        // ── Ordering A: lp2 fully exits BEFORE the liquidation ──
        vm.prank(lp2);
        uint256 outBefore = swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp2, lp2, 0, 0);
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        // ── Ordering B: liquidation first, then the identical exit ──
        vm.revertToState(snap);
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
        vm.roll(block.number + 1);
        vm.prank(lp2);
        uint256 outAfter = swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp2, lp2, 0, 0);

        assertLe(outBefore, outAfter + TOL, "exiting before a pool liquidation must not dodge the transfer");
    }

    // ─────────────────────────────────────────────────────────────────────
    //  Helpers
    // ─────────────────────────────────────────────────────────────────────

    /// @dev Ages seeded liquidity a full util-fee EMA window so subsequent buys price it as
    ///      seasoned incumbent liquidity rather than at the unseasoned top-of-curve fee.
    function _seasonPool() internal {
        _advanceTimeAndIndex(1 hours + 1);
        vm.roll(block.number + 1);
    }

    /// @dev Advance a fixed fraction of the term after which the configured swap is liquidatable.
    ///      Deterministic (no in-loop snapshot probing — repeated snapshot/revert corrupts the
    ///      auto-projecting MockOracle's time basis). A single snapshot/revert per test is safe.
    function _marchToLiquidatable(uint256 numer, uint256 denom, bytes32 swapId) internal {
        _advanceTimeAndIndex(uint256(DEFAULT_SWAP_TERM) * numer / denom);
        // Assert liquidatable via a one-shot snapshot probe (single revert — oracle-safe).
        uint256 s = vm.snapshotState();
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId); // reverts E507 if the setup did not reach the trigger
        vm.revertToState(s);
    }

    function _fullExitAfterVest(address lp) internal returns (uint256) {
        return _fullExitAfterVestOn(fixedMarketId, lp);
    }

    function _fullExitAfterVestOn(bytes32 marketId, address lp) internal returns (uint256) {
        vm.warp(block.timestamp + VEST_WAIT);
        vm.roll(block.number + 1);
        vm.prank(lp);
        return swapCore.withdrawCollateral(marketId, type(uint256).max, lp, lp, 0, 0);
    }
}
