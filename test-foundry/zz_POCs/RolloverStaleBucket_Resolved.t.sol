// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { Utils } from "../../contracts/lib/Utils.sol";

/// @notice RESOLVED audit PoC (stale-low minMemberNotional in certifiedBoxTighten, rollover
///         variant — the auditor's `RolloverStaleBucketImpact`). A $1 swap enters at a band-edge
///         rate (7.9%), expires, and sits unsettled until the bucket ring wraps a full cycle;
///         two whale swaps then join the SAME still-occupied bucket at 6.1/6.5%. Settling the
///         dust removes its notional and moments, but pre-fix the stored minMemberNotional stayed
///         at the $1 dust, the Samuelson ratio √((N−nMin)/nMin) stayed astronomical, and the
///         certifier no-opped — the 7.9% ghost corner priced the new cohort for its entire term
///         (measured: stale burn 1.000172603687 vs clean 1.001208220126, ~10bps exit tax, and the
///         stale burn price frozen — it stopped tracking pool accrual entirely).
///
///         The fix derives a fresh survivor-min bound from sumNotionalSq (which subtracts exactly
///         on removal), so the certifier collapses the ghost like any other departed extreme.
///         This regression keeps the auditor's staging verbatim and asserts the resolution: the
///         certified box lifts off the ghost corner and the stale book prices within 0.1bp of the
///         clean control (vs the ~10bp defect signal), on both the burn and mint side.
contract RolloverStaleBucketResolved is BaseTest {
    uint256 internal constant OLD_NOTIONAL = 1e6; // $1 dust
    uint256 internal constant SURVIVOR_NOTIONAL = 1_000_000e6;
    uint256 internal constant LP_SEED = 5_000_000e6;
    uint32 internal constant TERM = 90 days;
    uint32 internal constant NB = 25;
    uint32 internal constant BI = (TERM + 5) / 6;
    uint256 internal constant CYCLE = uint256(NB) * uint256(BI);
    uint64 internal constant LEV = 4e18;
    int256 internal constant R_LO = 0.061e18;
    int256 internal constant R_MID = 0.065e18;
    int256 internal constant R_HI = 0.079e18;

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
        e.baseO.setValue(DEFAULT_BASE_RATE);
        if (conv == Types.RateConvention.Cumulative) e.baseO.setCompoundedQuote(true);
        e.floatO.setValue(DEFAULT_BASE_RATE);
        e.riskO.setValue(0);
        (e.marketId,) = swapCore.createMarket(
            address(e.refO),
            address(e.baseO),
            address(e.floatO),
            address(token),
            LEV,
            TERM,
            0,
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

    function _buyAt(Env memory e, address buyer, uint256 notional, int256 rate) internal returns (bytes32 id) {
        e.baseO.setValue(rate);
        e.floatO.setValue(rate);
        id = _buySwap(buyer, e.marketId, notional);
    }

    function _exitBps(bytes32 marketId) internal view returns (uint256) {
        uint256 fair = swapCore.getPoolSharePrice(marketId);
        uint256 burn = swapCore.getPoolBurnPrice(marketId);
        if (fair == 0 || burn >= fair) return 0;
        return ((fair - burn) * 10000) / fair;
    }

    /// Runs the full stale-vs-clean staging under one rate convention. The certifier reads only
    /// entry parameters (convention-independent), but each convention maintains different index
    /// moments on the add/remove path, so the tax assertion is pinned under all three.
    function _runVariant(Types.RateConvention conv) internal {
        Env memory stale = _newEnv(conv);
        Env memory clean = _newEnv(conv);

        bytes32 oldId = _buyAt(stale, buyer1, OLD_NOTIONAL, R_HI);
        bytes32 cleanOldId = _buyAt(clean, buyer1, OLD_NOTIONAL, R_HI);
        uint256 oldBucket = Utils.getBucketId(block.timestamp, R_HI, BI, NB, conv);

        _advanceTime(CYCLE);

        // Stale arm: the new cohort joins the still-occupied bucket BEFORE the expired dust
        // settles out — the exact ordering that left the ghost corner pre-fix.
        _buyAt(stale, buyer2, SURVIVOR_NOTIONAL, R_LO);
        _buyAt(stale, buyer3, SURVIVOR_NOTIONAL, R_MID);
        uint256 newBucket = Utils.getBucketId(block.timestamp, R_LO, BI, NB, conv);
        assertEq(newBucket, oldBucket, "ring rollover must reuse the bucket");

        _settleSwap(oldId);
        // Clean control: dust settles while alone (bucket empties and resets), THEN the cohort enters.
        _settleSwap(cleanOldId);
        _buyAt(clean, buyer2, SURVIVOR_NOTIONAL, R_LO);
        _buyAt(clean, buyer3, SURVIVOR_NOTIONAL, R_MID);

        // The certifier must have collapsed the cross-generation ghost at the dust's settlement:
        // the stale box max lifts off 7.9% down to the survivors' certified range.
        Types.Bucket memory staleBucket = _bucketAt(stale.marketId, newBucket);
        Types.Bucket memory cleanBucket = _bucketAt(clean.marketId, newBucket);
        assertEq(uint256(staleBucket.memberCount), 2, "two new swaps remain");
        assertEq(uint256(cleanBucket.memberCount), 2, "two clean swaps remain");
        assertLt(int256(staleBucket.maxLpRate), R_HI, "ghost corner must be certified away");
        assertGe(int256(staleBucket.maxLpRate), R_MID, "certified max still contains the top survivor");
        assertEq(int256(cleanBucket.maxLpRate), R_MID, "clean bucket records live max");

        _advanceTime(uint256(TERM) - 1 days);
        stale.refO.setValue(0.05e18);
        clean.refO.setValue(0.05e18);
        stale.baseO.setValue(R_MID);
        clean.baseO.setValue(R_MID);
        swapCore.updateMarketRateIndex(stale.marketId);
        swapCore.updateMarketRateIndex(clean.marketId);

        (uint256 staleMint, uint256 staleBurn) = swapCore.getPoolMintAndBurnPrice(stale.marketId);
        (uint256 cleanMint, uint256 cleanBurn) = swapCore.getPoolMintAndBurnPrice(clean.marketId);

        // Resolution: the stale book prices within 0.1bp of the clean control on BOTH transactable
        // sides (the defect signal was ~10bp on burn, with the stale burn frozen mid-life), and the
        // exit tax matches the clean baseline.
        assertApproxEqRel(staleBurn, cleanBurn, 1e13, "burn price must match the clean control");
        assertApproxEqRel(staleMint, cleanMint, 1e13, "mint price must match the clean control");
        assertLe(_exitBps(stale.marketId), _exitBps(clean.marketId) + 1, "no residual stale-box exit tax");
    }

    function test_rolloverReusedBucket_certifierCollapsesGhost_taxGone() public {
        _runVariant(Types.RateConvention.Cumulative);
    }

    function test_rolloverGhostTaxGone_spotRate() public {
        _runVariant(Types.RateConvention.SpotRate);
    }

    function test_rolloverGhostTaxGone_spotCompound() public {
        _runVariant(Types.RateConvention.SpotCompoundRate);
    }
}
