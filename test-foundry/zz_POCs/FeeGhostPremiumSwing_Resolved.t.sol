// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { Utils } from "../../contracts/lib/Utils.sol";

/// @notice RESOLVED audit PoC (fee/premium extrema never removed from the bucket box). The fee
///         axis is UNBANDED — bucket key is baseRate only — so a swap entered under a different
///         premium regime co-buckets with everyone at its rate. Pre-fix, certifiedBoxTighten
///         never recertified minFeeSum/maxFeeSum: a $1 swap bought at premium 0, early-exited a
///         month later, pinned the surviving premium-3% whales' bucket to a zero-fee corner
///         forever. Once the accrued-side danger gate trips late in the cohort's life, the whole
///         bucket falls to bracket pricing against that ghost corner (measured ~43% burn tax at
///         the deployed 3x leverage, bucket 600M / NAV 5M, last ~20 days of term).
///
///         The fix certifies the fee box from the weightedFeeSq moment on every removal, exactly
///         like the rate/index/time axes. This regression stages the premium swing verbatim and
///         asserts the resolution: after the ghost departs, the fee box collapses to the
///         survivors' premium, and the stale book prices within 0.1bp of a clean control (ghost
///         never existed) at the very checkpoint where the pre-fix tax peaked.
contract FeeGhostPremiumSwingResolved is BaseTest {
    uint256 internal constant GHOST_NOTIONAL = 1e6; // $1
    uint256 internal constant SURVIVOR_NOTIONAL = 300_000_000e6;
    uint256 internal constant LP_SEED = 5_000_000e6;
    uint32 internal constant TERM = 90 days;
    uint32 internal constant NB = 25;
    uint32 internal constant BI = (TERM + 5) / 6;
    uint64 internal constant LEV = 3e18; // the deployed Aave-market leverage
    int256 internal constant RATE = 0.065e18; // one base rate everywhere — only the fee axis moves
    int256 internal constant PREM_SURV = 0.03e18;

    struct Env {
        bytes32 marketId;
        MockOracle refO;
        MockOracle baseO;
        MockOracle floatO;
        MockOracle riskO;
    }

    /// @dev Cumulative attests the compounded base quote; Spot conventions forbid it (E613/E614),
    ///      so their base oracle stays plain.
    function _newEnv(Types.RateConvention conv) internal returns (Env memory e) {
        e.refO = new MockOracle();
        e.baseO = new MockOracle();
        e.floatO = new MockOracle();
        e.riskO = new MockOracle();
        e.refO.setValue(DEFAULT_REF_RATE);
        e.baseO.setValue(RATE);
        if (conv == Types.RateConvention.Cumulative) e.baseO.setCompoundedQuote(true);
        e.floatO.setValue(RATE);
        e.riskO.setValue(0);
        (e.marketId,) = swapCore.createMarket(
            address(e.refO),
            address(e.baseO),
            address(e.floatO),
            address(token),
            LEV,
            TERM,
            0, // utilFeeSlopeWad 0 — feeSum is the risk premium alone
            DEFAULT_KINK_UTIL,
            0,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            NB,
            BI,
            address(e.riskO),
            address(e.riskO),
            false,
            1,
            conv,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
        _supplyCollateral(lp1, e.marketId, LP_SEED);
    }

    function _buyAt(Env memory e, address buyer, uint256 notional, int256 prem) internal returns (bytes32 id) {
        e.riskO.setValue(prem);
        id = _buySwap(buyer, e.marketId, notional);
    }

    /// Runs the early-exit staging under one rate convention. The certifier reads only entry
    /// parameters (convention-independent), but each convention maintains different index moments
    /// on the add/remove path, so the resolution is pinned under all three.
    function _runVariant(Types.RateConvention conv) internal {
        Env memory stale = _newEnv(conv);
        Env memory clean = _newEnv(conv);

        // Premium regime at 0 when the ghost enters; recalibrated to 3% before the whales enter —
        // same window, same rate, same bucket. Clean control: the ghost never existed.
        bytes32 ghost = _buyAt(stale, buyer1, GHOST_NOTIONAL, 0);
        _buyAt(stale, buyer2, SURVIVOR_NOTIONAL, PREM_SURV);
        _buyAt(stale, buyer3, SURVIVOR_NOTIONAL, PREM_SURV);
        _buyAt(clean, buyer2, SURVIVOR_NOTIONAL, PREM_SURV);
        _buyAt(clean, buyer3, SURVIVOR_NOTIONAL, PREM_SURV);
        uint256 bucketId = Utils.getBucketId(block.timestamp, RATE, BI, NB, conv);

        // The everyday departure: the fee-extreme member early-exits mid-life.
        _advanceTime(30 days);
        swapCore.updateMarketRateIndex(stale.marketId);
        swapCore.updateMarketRateIndex(clean.marketId);
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: ghost, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);

        // The certifier must collapse the fee box onto the (equal-fee, equal-notional) survivors:
        // the zero-premium ghost corner is gone, the box sits within rounding dust of 3%.
        Types.Bucket memory staleBucket = _bucketAt(stale.marketId, bucketId);
        assertEq(uint256(staleBucket.memberCount), 2, "two survivors remain");
        assertGt(uint256(staleBucket.minFeeSum), 0.029e18, "zero-premium ghost corner must be certified away");
        assertLe(uint256(staleBucket.minFeeSum), uint256(PREM_SURV), "box still contains the survivors");

        // Measure at 5 days remaining — inside the window where the pre-fix ghost tripped the
        // danger gate and taxed the burn ~43% (see the contract header). Post-fix: stale == clean.
        _advanceTime(55 days);
        stale.refO.setValue(0.05e18);
        clean.refO.setValue(0.05e18);
        swapCore.updateMarketRateIndex(stale.marketId);
        swapCore.updateMarketRateIndex(clean.marketId);
        (uint256 staleMint, uint256 staleBurn) = swapCore.getPoolMintAndBurnPrice(stale.marketId);
        (uint256 cleanMint, uint256 cleanBurn) = swapCore.getPoolMintAndBurnPrice(clean.marketId);

        assertApproxEqRel(staleBurn, cleanBurn, 1e13, "burn price must match the clean control");
        assertApproxEqRel(staleMint, cleanMint, 1e13, "mint price must match the clean control");
    }

    function test_premiumSwingFeeGhost_certifiedAway_taxGone() public {
        _runVariant(Types.RateConvention.Cumulative);
    }

    function test_premiumSwingFeeGhostTaxGone_spotRate() public {
        _runVariant(Types.RateConvention.SpotRate);
    }

    function test_premiumSwingFeeGhostTaxGone_spotCompound() public {
        _runVariant(Types.RateConvention.SpotCompoundRate);
    }

    /// The third departure path: cross-generation NORMAL SETTLEMENT. The zero-premium ghost
    /// expires unsettled and sits until the bucket ring wraps a full cycle; the premium-3% whales
    /// then join the SAME still-occupied bucket, and only then does the ghost settle out. Removal
    /// through settleSwap must certify the fee box exactly like the early-exit path (the auditor's
    /// rollover staging, on the fee axis).
    function test_rolloverFeeGhost_settlementPath_taxGone() public {
        Env memory stale = _newEnv(Types.RateConvention.Cumulative);
        Env memory clean = _newEnv(Types.RateConvention.Cumulative);

        bytes32 gS = _buyAt(stale, buyer1, GHOST_NOTIONAL, 0);
        bytes32 gC = _buyAt(clean, buyer1, GHOST_NOTIONAL, 0);
        uint256 oldBucket = Utils.getBucketId(block.timestamp, RATE, BI, NB, Types.RateConvention.Cumulative);

        _advanceTime(uint256(NB) * uint256(BI)); // full ring cycle: the window is reused

        // Stale arm: the new cohort joins the still-occupied bucket BEFORE the expired ghost
        // settles out. Clean control: the ghost settles alone (bucket empties and resets) first.
        _buyAt(stale, buyer2, SURVIVOR_NOTIONAL, PREM_SURV);
        _buyAt(stale, buyer3, SURVIVOR_NOTIONAL, PREM_SURV);
        uint256 newBucket = Utils.getBucketId(block.timestamp, RATE, BI, NB, Types.RateConvention.Cumulative);
        assertEq(newBucket, oldBucket, "ring rollover must reuse the bucket");
        _settleSwap(gS);
        _settleSwap(gC);
        _buyAt(clean, buyer2, SURVIVOR_NOTIONAL, PREM_SURV);
        _buyAt(clean, buyer3, SURVIVOR_NOTIONAL, PREM_SURV);

        Types.Bucket memory staleBucket = _bucketAt(stale.marketId, newBucket);
        assertEq(uint256(staleBucket.memberCount), 2, "two survivors remain");
        assertGt(uint256(staleBucket.minFeeSum), 0.029e18, "cross-generation fee ghost must be certified away");

        _advanceTime(uint256(TERM) - 5 days);
        stale.refO.setValue(0.05e18);
        clean.refO.setValue(0.05e18);
        swapCore.updateMarketRateIndex(stale.marketId);
        swapCore.updateMarketRateIndex(clean.marketId);
        (uint256 staleMint, uint256 staleBurn) = swapCore.getPoolMintAndBurnPrice(stale.marketId);
        (uint256 cleanMint, uint256 cleanBurn) = swapCore.getPoolMintAndBurnPrice(clean.marketId);

        assertApproxEqRel(staleBurn, cleanBurn, 1e13, "burn price must match the clean control");
        assertApproxEqRel(staleMint, cleanMint, 1e13, "mint price must match the clean control");
    }
}
