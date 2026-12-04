// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";

/// @title FallbackSlopeWindowTest
/// @notice Covers the wide-slope anchor of the dead-oracle settlement fallback
///         (Utils.resolveExpiryIndex).
///
///         Threat model: adjacent snapshots can be MIN_SNAPSHOT_GAP (12s) apart, so an
///         adjacent-pair extrapolation slope is an instantaneous rate. A transient rate
///         spike captured by the final pre-outage snapshot pair — organic, or engineered
///         on a utilization-driven reference by anyone who can foresee the outage — would
///         be projected across the entire outage-to-maturity gap and can overrun the
///         swap's LP backing cap. The fallback therefore anchors its slope at least
///         Utils.FALLBACK_SLOPE_WINDOW (1 day) behind the final snapshot, settling the
///         gap at the trailing average rate instead.
///
///         Grace-period gating, adjudication, determinism, market termination and the
///         constant-rate fair-value property are covered by SettleOracleStale.t.sol and
///         the Hardhat suite test/contract/ValueLeakReview.test.ts ("H-2 remediation");
///         this file only covers the slope-anchor behavior.
contract FallbackSlopeWindowTest is BaseTest {
    uint256 internal constant LP_AMOUNT = 1_000_000e6;
    uint256 internal constant NOTIONAL = 100_000e6;
    uint256 internal constant SLOPE_WINDOW = 1 days; // mirrors Utils.FALLBACK_SLOPE_WINDOW

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
    }

    // ── Helpers ────────────────────────────────────────────────────────

    function _entryTimestamp(bytes32 swapId) internal view returns (uint256 entryTs) {
        (, , , , , , , , entryTs, , , , , ) = swapCore.swapPositions(swapId);
    }

    function _isSettled(bytes32 swapId) internal view returns (bool settled) {
        (, , settled, , , , , , , , , , , ) = swapCore.swapPositions(swapId);
    }

    function _isTerminated(bytes32 marketId) internal view returns (bool terminated) {
        (, , , , , , , , , , , , , , , , terminated, , , , , ) = swapCore.markets(marketId);
    }

    function _refIndexData() internal view returns (uint256 idx, uint256 lastUpdate) {
        return _indexDataOf(address(referenceRateOracle));
    }

    function _indexDataOf(address oracle) internal view returns (uint256 idx, uint256 lastUpdate) {
        (idx, lastUpdate, , ) = swapCore.getOracleIndexData(oracle);
    }

    /// @dev Simple-interest index growth over `gap` seconds at `rateWad`, on base `idx`.
    function _growth(uint256 idx, uint256 rateWad, uint256 gap) internal pure returns (uint256) {
        return (idx * rateWad * gap) / (WAD * SECONDS_IN_YEAR);
    }

    /// @dev Settles `swapId` and returns the expiryIndex from the ExpiryIndexExtrapolated
    ///      event — the value the fallback actually settled against.
    function _settleAndGetExtrapolatedIndex(bytes32 swapId) internal returns (uint256) {
        vm.recordLogs();
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);

        bytes32 sig = keccak256("ExpiryIndexExtrapolated(bytes32,address,uint256,uint256,uint256)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == sig && logs[i].topics[1] == swapId) {
                (, , uint256 expiryIndex) = abi.decode(logs[i].data, (uint256, uint256, uint256));
                return expiryIndex;
            }
        }
        revert("ExpiryIndexExtrapolated not emitted");
    }

    // ── Tests ──────────────────────────────────────────────────────────

    /// @notice Core spike-resistance property: a 500% rate spike captured only by the
    ///         final 13-second snapshot pair before oracle death must NOT set the
    ///         fallback's extrapolation slope. The settlement index must track the
    ///         trailing ~5% average, not the 500% instantaneous rate.
    /// @dev Spike scenario against `marketId`: >1 day of 5% baseline snapshot history,
    ///      swap entry, more baseline through half the term, then a 500%-annualized final
    ///      snapshot pair 13s apart, oracle death pre-maturity, fallback settlement after
    ///      grace. Returns the settled extrapolation, the index at death, and the
    ///      death-to-maturity gap the projection spans.
    function _runSpikeScenario(
        bytes32 marketId
    ) internal returns (uint256 extrapolated, uint256 idxDeath, uint256 gap) {
        // Over a day of 5% baseline snapshot history before entry, every 2h.
        for (uint256 i = 0; i < 13; i++) {
            _advanceTime(2 hours);
            swapCore.updateMarketRateIndex(marketId);
        }

        bytes32 swapId = _buySwap(buyer1, marketId, NOTIONAL);
        uint256 expiry = _entryTimestamp(swapId) + DEFAULT_SWAP_TERM;

        // More baseline history through the first half of the term.
        for (uint256 i = 0; i < 7; i++) {
            _advanceTime(2 hours);
            swapCore.updateMarketRateIndex(marketId);
        }

        // Manufacture the spike pair: re-anchor the mock at its current index, crank the
        // rate to 500%, and land one more snapshot MIN_SNAPSHOT_GAP+1 later. The last two
        // snapshots now encode a 500%-annualized slope over a 13s window.
        (uint256 idxPre, ) = _refIndexData();
        referenceRateOracle.setCumulativeIndex(idxPre);
        referenceRateOracle.setValue(5e18); // 500%
        _advanceTime(13);
        swapCore.updateMarketRateIndex(marketId);

        // Oracle dies before maturity; no post-maturity snapshot can ever exist.
        referenceRateOracle.setShouldRevert(true);
        uint256 deathTs;
        (idxDeath, deathTs) = _refIndexData();
        assertLt(deathTs, expiry, "setup: oracle must die pre-maturity");

        vm.warp(expiry + admin.settlementGracePeriodSec() + 1);
        extrapolated = _settleAndGetExtrapolatedIndex(swapId);
        assertTrue(_isSettled(swapId), "fallback settlement should complete");
        gap = expiry - deathTs;
    }

    function _assertSpikeDiluted(uint256 extrapolated, uint256 idxDeath, uint256 gap) internal pure {
        uint256 spikeProjection = idxDeath + _growth(idxDeath, 5e18, gap); // adjacent-pair slope
        uint256 upperBound = idxDeath + _growth(idxDeath, 0.10e18, gap); // 2x the baseline rate
        uint256 lowerBound = idxDeath + _growth(idxDeath, 0.04e18, gap); // still accruing, not frozen

        assertLt(upperBound, spikeProjection, "sanity: bounds must have teeth vs the spike slope");
        assertLe(extrapolated, upperBound, "spike pair must not set the fallback slope");
        assertGe(extrapolated, lowerBound, "fallback must still accrue the trailing average rate");
    }

    function test_fallback_spikePairDoesNotSetSlope() public {
        (uint256 extrapolated, uint256 idxDeath, uint256 gap) = _runSpikeScenario(fixedMarketId);
        _assertSpikeDiluted(extrapolated, idxDeath, gap);
    }

    /// @notice Mirror case on the BUY_FLOATING market, where the buyer PAYS the floating
    ///         leg — a spiked slope would overcharge the buyer in favor of LPs. The
    ///         resolved index is per-oracle so the same dilution bounds apply; what this
    ///         adds is coverage of the floating-side settlement math (swapRate == 0
    ///         sentinel, rate derived from the index ratio) consuming a fallback index.
    function test_fallback_floatingMarket_spikePairDoesNotSetSlope() public {
        _supplyCollateral(lp1, floatingMarketId, LP_AMOUNT);
        (uint256 extrapolated, uint256 idxDeath, uint256 gap) = _runSpikeScenario(floatingMarketId);
        _assertSpikeDiluted(extrapolated, idxDeath, gap);
    }

    /// @notice When the whole snapshot history is younger than the slope window, the
    ///         anchor clamps to the oldest snapshot — the slope is the observed growth
    ///         over its TRUE span (not diluted over the full window), so a young oracle
    ///         still settles at its trailing average rate.
    function test_fallback_historyShorterThanWindow_stillSettlesConservatively() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        uint256 expiry = _entryTimestamp(swapId) + DEFAULT_SWAP_TERM;

        // Only 6h of history — less than the 1-day slope window.
        _advanceTime(6 hours);
        swapCore.updateMarketRateIndex(fixedMarketId);
        referenceRateOracle.setShouldRevert(true);
        (uint256 idxDeath, uint256 deathTs) = _refIndexData();

        vm.warp(expiry + admin.settlementGracePeriodSec() + 1);
        uint256 extrapolated = _settleAndGetExtrapolatedIndex(swapId);
        assertTrue(_isSettled(swapId), "fallback settlement should complete on short history");

        // Constant 5% throughout, so the widest-window slope is still ~5%.
        uint256 gap = expiry - deathTs;
        assertLe(
            extrapolated,
            idxDeath + _growth(idxDeath, 0.06e18, gap),
            "short-history anchor should still price ~the baseline rate"
        );
        assertGe(
            extrapolated,
            idxDeath + _growth(idxDeath, 0.04e18, gap),
            "short-history fallback must still accrue"
        );
    }

    /// @notice Pins the anchor arithmetic exactly: with a rate change inside the trailing
    ///         window, the fallback index must equal the hand-computed projection through
    ///         (anchorTs, getIndexAt(anchorTs)) and (lastUpdate, currentIndex). The 1h
    ///         offset places the anchor BETWEEN the 2h-spaced snapshots, so this exercises
    ///         the interpolated-anchor branch, not the exact-timestamp match.
    function test_fallback_matchesHandComputedProjection() public {
        for (uint256 i = 0; i < 13; i++) {
            _advanceTime(2 hours);
            swapCore.updateMarketRateIndex(fixedMarketId);
        }
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        uint256 expiry = _entryTimestamp(swapId) + DEFAULT_SWAP_TERM;

        _advanceTime(1 hours);
        swapCore.updateMarketRateIndex(fixedMarketId);
        for (uint256 i = 0; i < 3; i++) {
            _advanceTime(2 hours);
            swapCore.updateMarketRateIndex(fixedMarketId);
        }

        // Rate change inside the trailing window: 5% -> 10% for the final 8h of history.
        (uint256 idxMid, ) = _refIndexData();
        referenceRateOracle.setCumulativeIndex(idxMid);
        referenceRateOracle.setValue(0.10e18);
        for (uint256 i = 0; i < 4; i++) {
            _advanceTime(2 hours);
            swapCore.updateMarketRateIndex(fixedMarketId);
        }

        referenceRateOracle.setShouldRevert(true);
        (uint256 lastIdx, uint256 lastUpd) = _refIndexData();

        uint256 anchorTs = lastUpd - SLOPE_WINDOW;
        uint256 anchorIdx = swapCore.getIndexAt(fixedMarketId, anchorTs);
        assertGt(lastIdx, anchorIdx, "setup: index must have grown over the window");
        uint256 expected = anchorIdx + ((lastIdx - anchorIdx) * (expiry - anchorTs)) / (lastUpd - anchorTs);

        vm.warp(expiry + admin.settlementGracePeriodSec() + 1);
        assertEq(
            _settleAndGetExtrapolatedIndex(swapId),
            expected,
            "fallback must equal the hand-computed wide-slope projection"
        );
    }

    /// @notice SpotRate + negative-rate coverage: exercises the extrapolate() down-branch
    ///         (declining index) through the fallback's window-anchored point pair. The
    ///         fallback must keep projecting the trailing decline — not freeze, not revert.
    function test_fallback_spotRate_decliningIndex() public {
        // Separate oracle: conventions are per-oracle and the default one is Cumulative.
        MockOracle spotRef = new MockOracle();
        spotRef.setValue(DEFAULT_REF_RATE); // positive at creation so the oracle probe passes
        // Plain (non-compounded) base quote: Spot conventions reject the suite's bumped
        // shared base oracle at the quote-semantics gate (E613/E614).
        MockOracle spotBase = new MockOracle();
        spotBase.setValue(DEFAULT_BASE_RATE);
        (bytes32 spotFixed, ) = swapCore.createMarket(
            address(spotRef),
            address(spotBase),
            address(spotBase),
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
        _supplyCollateral(lp1, spotFixed, LP_AMOUNT);
        bytes32 swapId = _buySwap(buyer1, spotFixed, NOTIONAL);
        uint256 expiry = _entryTimestamp(swapId) + DEFAULT_SWAP_TERM;

        // Brief positive accrual, then a negative rate dominates the trailing window.
        _advanceTime(2 hours);
        swapCore.updateMarketRateIndex(spotFixed);
        spotRef.setValue(-0.05e18);
        for (uint256 i = 0; i < 6; i++) {
            _advanceTime(2 hours);
            swapCore.updateMarketRateIndex(spotFixed);
        }

        spotRef.setShouldRevert(true);
        (uint256 idxDeath, uint256 deathTs) = _indexDataOf(address(spotRef));
        assertLt(deathTs, expiry, "setup: oracle must die pre-maturity");

        vm.warp(expiry + admin.settlementGracePeriodSec() + 1);
        uint256 extrapolated = _settleAndGetExtrapolatedIndex(swapId);
        assertTrue(_isSettled(swapId), "fallback settlement should complete on a declining index");
        assertLt(extrapolated, idxDeath, "declining trailing slope must keep declining, not freeze");
        assertGt(extrapolated, (idxDeath * 99) / 100, "decline magnitude sanity: tiny for 5%/yr over hours");
    }

    /// @notice The final snapshot can be a dedup OVERWRITE (two updates < MIN_SNAPSHOT_GAP
    ///         apart rewrite the slot in place). The fallback prices its last endpoint from
    ///         the cached current index rather than the snapshot array, so this pins the
    ///         `getIndex(oracle) == snaps[len-1]` invariant through the overwrite path:
    ///         the hand-computed projection must still match the settled value exactly.
    function test_fallback_dedupOverwrittenFinalSnapshot() public {
        for (uint256 i = 0; i < 13; i++) {
            _advanceTime(2 hours);
            swapCore.updateMarketRateIndex(fixedMarketId);
        }
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        uint256 expiry = _entryTimestamp(swapId) + DEFAULT_SWAP_TERM;

        for (uint256 i = 0; i < 3; i++) {
            _advanceTime(2 hours);
            swapCore.updateMarketRateIndex(fixedMarketId);
        }

        // Append, then overwrite the same snapshot slot 5s later (inside MIN_SNAPSHOT_GAP).
        _advanceTime(60);
        swapCore.updateMarketRateIndex(fixedMarketId);
        (, uint256 tsAppend) = _refIndexData();
        _advanceTime(5);
        swapCore.updateMarketRateIndex(fixedMarketId);

        referenceRateOracle.setShouldRevert(true);
        (uint256 lastIdx, uint256 lastUpd) = _refIndexData();
        assertEq(lastUpd, tsAppend + 5, "setup: overwrite must have advanced lastUpdate in place");

        uint256 anchorTs = lastUpd - SLOPE_WINDOW;
        uint256 anchorIdx = swapCore.getIndexAt(fixedMarketId, anchorTs);
        uint256 expected = anchorIdx + ((lastIdx - anchorIdx) * (expiry - anchorTs)) / (lastUpd - anchorTs);

        vm.warp(expiry + admin.settlementGracePeriodSec() + 1);
        assertEq(
            _settleAndGetExtrapolatedIndex(swapId),
            expected,
            "fallback endpoint must equal the overwritten snapshot (cache == snapshot invariant)"
        );
    }

    /// @notice The adjudication verdict is about the shared reference oracle, not one
    ///         market: engaging the fallback must terminate the settling market AND its
    ///         `correspondingMarketId` twin for new swaps. Already-terminated and
    ///         cross-half permutations are covered by the Hardhat suite
    ///         (ValueLeakReview); this pins the pair-wide flag in the fallback path.
    function test_fallback_terminatesBothMarketHalves() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        uint256 expiry = _entryTimestamp(swapId) + DEFAULT_SWAP_TERM;

        _advanceTime(2 hours);
        swapCore.updateMarketRateIndex(fixedMarketId);
        referenceRateOracle.setShouldRevert(true);

        vm.warp(expiry + admin.settlementGracePeriodSec() + 1);
        assertFalse(_isTerminated(fixedMarketId), "setup: settling half starts live");
        assertFalse(_isTerminated(floatingMarketId), "setup: twin starts live");

        _settleAndGetExtrapolatedIndex(swapId);
        assertTrue(_isSettled(swapId), "fallback settlement should complete");
        assertTrue(_isTerminated(fixedMarketId), "settling half must terminate on fallback");
        assertTrue(_isTerminated(floatingMarketId), "twin must terminate on the shared-oracle verdict");
    }

    /// @notice A declining trailing slope steep enough to project past 100% of the anchor
    ///         index over the anchor-to-maturity span must settle at extrapolate's
    ///         MIN_INDEX floor, not underflow or revert. 6h of -40,000%/yr decline (~27%
    ///         observed) with the anchor clamped to the creation snapshot projects ~110%
    ///         of the anchor index over the 4x-longer full-term span.
    function test_fallback_decliningProjection_floorsAtMinIndex() public {
        // Separate oracle: conventions are per-oracle and the default one is Cumulative.
        MockOracle spotRef = new MockOracle();
        spotRef.setValue(DEFAULT_REF_RATE); // positive at creation so the oracle probe passes
        // Plain (non-compounded) base quote: Spot conventions reject the suite's bumped
        // shared base oracle at the quote-semantics gate (E613/E614).
        MockOracle spotBase = new MockOracle();
        spotBase.setValue(DEFAULT_BASE_RATE);
        (bytes32 spotFixed, ) = swapCore.createMarket(
            address(spotRef),
            address(spotBase),
            address(spotBase),
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
        _supplyCollateral(lp1, spotFixed, LP_AMOUNT);
        bytes32 swapId = _buySwap(buyer1, spotFixed, NOTIONAL);
        uint256 expiry = _entryTimestamp(swapId) + DEFAULT_SWAP_TERM;

        spotRef.setValue(-400e18);
        for (uint256 i = 0; i < 3; i++) {
            _advanceTime(2 hours);
            swapCore.updateMarketRateIndex(spotFixed);
        }

        spotRef.setShouldRevert(true);
        (, uint256 deathTs) = _indexDataOf(address(spotRef));
        assertLt(deathTs, expiry, "setup: oracle must die pre-maturity");

        vm.warp(expiry + admin.settlementGracePeriodSec() + 1);
        uint256 extrapolated = _settleAndGetExtrapolatedIndex(swapId);
        assertTrue(_isSettled(swapId), "floor-clamped fallback settlement should complete");
        assertEq(extrapolated, SwapFormulas.MIN_INDEX, "sub-floor projection must clamp to MIN_INDEX");
    }

    /// @notice A reference oracle that dies with only its creation snapshot has no
    ///         observable growth to project: the anchor guard (anchorTs = lastUpdate - 1
    ///         against the pre-history index) must degrade the fallback to zero slope and
    ///         settle the whole entry-to-maturity span at the frozen initial index.
    function test_fallback_singleSnapshotHistory_zeroGrowth() public {
        // Fresh oracle: the suite's reference oracle already has post-creation snapshots.
        MockOracle freshRef = new MockOracle();
        freshRef.setValue(DEFAULT_REF_RATE);
        (bytes32 marketId, ) = swapCore.createMarket(
            address(freshRef),
            address(baseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
        // Supply and buy at the creation timestamp: every index update dedups into the
        // creation snapshot, so the oracle dies with a single-entry history.
        _supplyCollateral(lp1, marketId, LP_AMOUNT);
        bytes32 swapId = _buySwap(buyer1, marketId, NOTIONAL);
        uint256 expiry = _entryTimestamp(swapId) + DEFAULT_SWAP_TERM;

        freshRef.setShouldRevert(true);
        (uint256 idxDeath, uint256 deathTs) = _indexDataOf(address(freshRef));
        assertEq(deathTs, block.timestamp, "setup: history must be the creation snapshot only");

        vm.warp(expiry + admin.settlementGracePeriodSec() + 1);
        uint256 extrapolated = _settleAndGetExtrapolatedIndex(swapId);
        assertTrue(_isSettled(swapId), "single-snapshot fallback settlement should complete");
        assertEq(extrapolated, idxDeath, "single-snapshot history must degrade to zero growth");
    }
}
