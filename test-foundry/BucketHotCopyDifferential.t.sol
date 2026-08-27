// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { BucketBoundsRef } from "./base/BucketBoundsRef.sol";
import { PoolInternalsLib } from "../contracts/lib/PoolInternalsLib.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Locks the Utils.copyBucketHot invariant the hot/cold bucket split rests on. The
///         O(occupied) mint/burn scan copies each bucket into memory via copyBucketHot, which SKIPS
///         cold SLOADs the scan valuation never reads at the E729 occupancy ceiling:
///           - ALWAYS: the removal-only certified moments (weightedLpRateSq / weightedIndexSq /
///             minMemberNotional / sumNotionalSq / weightedFeeSq / weightedCapSurplus /
///             weightedCapSurplusSq).
///           - CONVENTION-SCOPED (valuationOnly path): weightedEntryIndex except on SpotRate,
///             weightedLnIndex except on SpotCompound, weightedRateSq except when the base leg
///             compounds (Cumulative BUY_FIXED). Each is read on exactly one convention/compound
///             regime, so the others leave it at its memory-zero default.
///
///         This suite proves soundness DIFFERENTIALLY per (convention, rateType) regime — all six.
///         It builds a real multi-member bucket through Utils.addSwapToBucket (so every moment is
///         genuinely nonzero), then asserts
///         (a) the hot copy zeros EXACTLY the skip set for that convention and copies every other field
///         verbatim, and (b) the netted mark is byte-identical whether valued from the full copy
///         (moments present) or the hot copy (skip set zeroed), and (c) the BOUNDS path — the
///         corner-range + composeBounds bracket the scan takes when the netting gate misses
///         (BucketBoundsRef, composing the same production primitives as _activeBucketBounds) — is
///         byte-identical too, so a hot field consumed by EITHER valuation route is covered.
///         The valuationOnly=false copy (VirtualShareLib's virtual-settlement scan, where
///         _virtuallyRemoveSwap decrements moments in memory before the mark) is pinned separately:
///         it must skip ONLY the removal trio — every netting moment survives — and the post-remove
///         marks must match a full storage copy put through the same removal. A hot field later added
///         to Types.Bucket but forgotten in copyBucketHot, or a valuation that starts reading a
///         skipped moment, fails HERE — not by mispricing shares on-chain.
contract BucketHotCopyDifferentialTest is Test {
    // add is a linked public lib call, remove inlines — both mutate this contract's storage.
    mapping(uint256 => Types.Bucket) internal buckets;
    Types.Market internal market;

    bytes32 internal constant MID = bytes32(uint256(1));
    uint256 internal constant RAY = 1e27;
    uint256 internal constant INTERVAL = 108_000;
    uint32 internal constant NUM_BUCKETS = 24;
    uint256 internal constant T0 = 1_800_036_000; // window-aligned (T0 % INTERVAL == 0)
    uint32 internal constant TERM = 30 days;

    function _mk(
        int256 baseRate,
        uint256 entryTime,
        uint256 entryIndex,
        uint256 utilFee,
        uint256 riskPremium,
        uint256 notional
    ) internal pure returns (Types.SwapPosition memory s) {
        s.marketId = MID;
        s.baseRate = baseRate;
        s.swapRate = 0; // BUY_FLOATING sentinel (BUY_FIXED overwrites below)
        s.entryTimestamp = entryTime;
        s.entryFloatingIndex = entryIndex;
        s.utilFee = utilFee;
        s.riskPremium = riskPremium;
        s.notionalAmount = notional;
        s.collateralBalance = notional / 10;
        s.poolCollateralBacking = notional / 5;
    }

    function testFuzz_hotCopyMatchesFullCopy(
        int256 rateA,
        int256 rateB,
        uint256 idxA,
        uint256 idxB,
        uint256 feeA,
        uint256 feeB,
        uint256 premA,
        uint256 premB,
        uint256 notA,
        uint256 notB,
        uint256 dt,
        uint256 oracleIdx
    ) public {
        rateA = bound(rateA, 0.03e18 + 1, 0.04e18);
        rateB = bound(rateB, 0.03e18 + 1, 0.04e18);
        idxA = bound(idxA, RAY, 5 * RAY);
        idxB = bound(idxB, RAY, 5 * RAY);
        feeA = bound(feeA, 0, 0.05e18);
        feeB = bound(feeB, 0, 0.05e18);
        premA = bound(premA, 0, 0.05e18);
        premB = bound(premB, 0, 0.05e18);
        notA = bound(notA, 1e6, 1e12);
        notB = bound(notB, 1e6, 1e12);
        oracleIdx = bound(oracleIdx, 5 * RAY, 50 * RAY);
        dt = bound(dt, 1, uint256(TERM) - 1);

        // Every (convention, rateType) regime: BUY_FIXED+Cumulative is the one compound path (keeps
        // weightedRateSq); the Spot conventions each own one index moment; BUY_FLOATING is fee-on-float.
        // Spot×BUY_FIXED (fees on the fixed leg, straight-line accrual) closes the last regime pair.
        _check(Types.RateConvention.Cumulative, Types.RateType.BUY_FIXED, rateA, rateB, idxA, idxB, feeA, feeB, premA, premB, notA, notB, dt, oracleIdx);
        _check(Types.RateConvention.Cumulative, Types.RateType.BUY_FLOATING, rateA, rateB, idxA, idxB, feeA, feeB, premA, premB, notA, notB, dt, oracleIdx);
        _check(Types.RateConvention.SpotRate, Types.RateType.BUY_FIXED, rateA, rateB, idxA, idxB, feeA, feeB, premA, premB, notA, notB, dt, oracleIdx);
        _check(Types.RateConvention.SpotRate, Types.RateType.BUY_FLOATING, rateA, rateB, idxA, idxB, feeA, feeB, premA, premB, notA, notB, dt, oracleIdx);
        _check(Types.RateConvention.SpotCompoundRate, Types.RateType.BUY_FIXED, rateA, rateB, idxA, idxB, feeA, feeB, premA, premB, notA, notB, dt, oracleIdx);
        _check(Types.RateConvention.SpotCompoundRate, Types.RateType.BUY_FLOATING, rateA, rateB, idxA, idxB, feeA, feeB, premA, premB, notA, notB, dt, oracleIdx);
    }

    struct P {
        int256 rateA;
        int256 rateB;
        uint256 idxA;
        uint256 idxB;
        uint256 feeA;
        uint256 feeB;
        uint256 premA;
        uint256 premB;
        uint256 notA;
        uint256 notB;
        uint256 dt;
        uint256 oracleIdx;
    }

    function _check(
        Types.RateConvention convention,
        Types.RateType rateType,
        int256 rateA,
        int256 rateB,
        uint256 idxA,
        uint256 idxB,
        uint256 feeA,
        uint256 feeB,
        uint256 premA,
        uint256 premB,
        uint256 notA,
        uint256 notB,
        uint256 dt,
        uint256 oracleIdx
    ) internal {
        P memory p = P(rateA, rateB, idxA, idxB, feeA, feeB, premA, premB, notA, notB, dt, oracleIdx);
        market.rateType = rateType;
        market.bucketInterval = uint32(INTERVAL);
        market.numBuckets = NUM_BUCKETS;
        // Nonzero term/leverage so the cap-surplus derivation (capSurplusOf) is live: with
        // collateralBalance = notional/10 the members carry a large, rate/fee-dependent surplus.
        market.swapTerm = TERM;
        market.leverageMultiplier = LEV;

        // Fresh bucket per regime (band 4, window 0) — two heterogeneous members, every moment nonzero.
        uint256 id = Utils.getBucketId(T0 + 10, p.rateA, INTERVAL, NUM_BUCKETS, convention);
        delete buckets[id];
        Types.SwapPosition memory sA = _mk(p.rateA, T0 + 10, p.idxA, p.feeA, p.premA, p.notA);
        Types.SwapPosition memory sB = _mk(p.rateB, T0 + 20, p.idxB, p.feeB, p.premB, p.notB);
        if (rateType == Types.RateType.BUY_FIXED) {
            sA.swapRate = p.rateA; // non-sentinel for BUY_FIXED
            sB.swapRate = p.rateB;
        }
        Utils.addSwapToBucket(buckets, sA, market, convention);
        Utils.addSwapToBucket(buckets, sB, market, convention);

        bool compound = Utils.compoundedAccrualBasis(convention, rateType);
        Types.Bucket memory full = buckets[id];
        Types.Bucket memory hot = Utils.copyBucketHot(buckets[id], convention, compound, true);

        // (a) removal-only moments are always nonzero in storage and always zeroed in the hot copy.
        assertTrue(
            full.weightedLpRateSq != 0 && full.weightedIndexSq != 0 && full.minMemberNotional != 0
                && full.sumNotionalSq != 0,
            "removal-only moments should be set by a 2-member add"
        );
        // Fee square can be legitimately zero (all-zero-fee cohort) — pin the exact stored value.
        // Member B joins the sum only when it co-locates (the fuzzed rates may straddle a band edge).
        {
            uint256 expectedFeeSq = Math.mulDiv(p.notA, (p.feeA + p.premA) * (p.feeA + p.premA), 1e18);
            if (Utils.getBucketId(T0 + 20, p.rateB, INTERVAL, NUM_BUCKETS, convention) == id) {
                expectedFeeSq += Math.mulDiv(p.notB, (p.feeB + p.premB) * (p.feeB + p.premB), 1e18);
            }
            assertEq(full.weightedFeeSq, expectedFeeSq, "storage weightedFeeSq should hold the exact member fee squares");
        }
        // Cap-surplus moments: pin the exact stored value like the fee square (same co-location
        // conditional), against the same derivation the add path used.
        {
            uint256 sur = PoolInternalsLib.capSurplusOf(p.notA / 10, p.notA, p.rateA, p.feeA + p.premA, TERM, LEV);
            uint256 expectedSur = sur * p.notA;
            if (Utils.getBucketId(T0 + 20, p.rateB, INTERVAL, NUM_BUCKETS, convention) == id) {
                expectedSur +=
                    PoolInternalsLib.capSurplusOf(p.notB / 10, p.notB, p.rateB, p.feeB + p.premB, TERM, LEV) * p.notB;
            }
            assertEq(full.weightedCapSurplus, expectedSur, "storage weightedCapSurplus should hold the exact members");
        }
        assertEq(hot.weightedLpRateSq, 0, "hot weightedLpRateSq must be 0");
        assertEq(hot.weightedIndexSq, 0, "hot weightedIndexSq must be 0");
        assertEq(hot.minMemberNotional, 0, "hot minMemberNotional must be 0");
        assertEq(hot.sumNotionalSq, 0, "hot sumNotionalSq must be 0");
        assertEq(hot.weightedFeeSq, 0, "hot weightedFeeSq must be 0");
        assertEq(hot.weightedCapSurplus, 0, "hot weightedCapSurplus must be 0");
        assertEq(hot.weightedCapSurplusSq, 0, "hot weightedCapSurplusSq must be 0");

        // (b) convention-scoped skip set is zeroed exactly, and every other field is byte-identical.
        bool keepEntryIndex = convention == Types.RateConvention.SpotRate;
        bool keepLnIndex = convention == Types.RateConvention.SpotCompoundRate;
        bool keepInverseIndex = convention != Types.RateConvention.SpotRate;
        _assertHotFieldsEqual(full, hot, keepEntryIndex, keepLnIndex, keepInverseIndex, compound);

        // (c) THE soundness property: the netted mark is identical whether valued from full (moments
        //     present) or hot (skip set zeroed), for both the accrued and the fair leg.
        uint256 nowT = T0 + INTERVAL + p.dt;
        assertEq(
            _mark(full, convention, rateType, compound, p.oracleIdx, nowT, true),
            _mark(hot, convention, rateType, compound, p.oracleIdx, nowT, true),
            "accrued mark diverged"
        );
        assertEq(
            _mark(full, convention, rateType, compound, p.oracleIdx, nowT, false),
            _mark(hot, convention, rateType, compound, p.oracleIdx, nowT, false),
            "fair mark diverged"
        );

        // (d) BOUNDS path: the corner-range + composeBounds bracket (the scan's valuation when the
        //     netting gate misses) is identical from either copy — covers the box fields, memberCount
        //     and the collateral totals the netted mark never touches.
        _checkBoundsPath(full, hot, convention, rateType, compound, p.oracleIdx, nowT);

        // (e) valuationOnly=false (the virtual-settlement copy): skips ONLY the removal trio — every
        //     netting moment survives — and marks match a full copy through the same virtual remove.
        _checkVirtualPath(id, sB, convention, rateType, compound, p.oracleIdx, nowT);
    }

    uint64 internal constant LEV = 2e18;
    uint256 internal constant LIQ_INC = 0.05e18;

    function _ctx(Types.RateType rateType, Types.RateConvention convention, bool compound, uint256 oracleIdx, uint256 nowT, bool accruedOnly)
        internal
        pure
        returns (BucketBoundsLib.Ctx memory c)
    {
        c.swapTerm = TERM;
        c.rateType = rateType;
        c.projectedRate = accruedOnly ? int256(0) : int256(0.03e18);
        c.oracleIndex = oracleIdx;
        c.convention = convention;
        c.accruedOnly = accruedOnly;
        c.compoundAccruedBase = accruedOnly && compound;
        c.currentTime = nowT;
        c.leverageMultiplier = LEV;
        c.liquidationIncentive = LIQ_INC;
    }

    function _checkBoundsPath(
        Types.Bucket memory full,
        Types.Bucket memory hot,
        Types.RateConvention convention,
        Types.RateType rateType,
        bool compound,
        uint256 oracleIdx,
        uint256 nowT
    ) internal pure {
        // The bracket's Chebyshev mass cap consumes weightedRateSq/weightedFeeSq, but production
        // lazy-loads them from STORAGE on its bracketed route — never from this hot copy — so the
        // copy-invariance claim here deliberately equalizes the two squares before comparing
        // (BucketBoundsRef reads them off the memory bucket it is given). The storage-read
        // equivalence is pinned by BucketBoxLifecycle's routing differentials instead.
        full.weightedRateSq = hot.weightedRateSq;
        full.weightedFeeSq = hot.weightedFeeSq;
        (int256 accLoF, int256 accHiF) = BucketBoundsRef.bucketPnLBounds(full, _ctx(rateType, convention, compound, oracleIdx, nowT, true));
        (int256 accLoH, int256 accHiH) = BucketBoundsRef.bucketPnLBounds(hot, _ctx(rateType, convention, compound, oracleIdx, nowT, true));
        assertEq(accLoF, accLoH, "bounds path: accrued lower diverged");
        assertEq(accHiF, accHiH, "bounds path: accrued upper diverged");
        (int256 fairLoF, int256 fairHiF) = BucketBoundsRef.bucketPnLBounds(full, _ctx(rateType, convention, compound, oracleIdx, nowT, false));
        (int256 fairLoH, int256 fairHiH) = BucketBoundsRef.bucketPnLBounds(hot, _ctx(rateType, convention, compound, oracleIdx, nowT, false));
        assertEq(fairLoF, fairLoH, "bounds path: fair lower diverged");
        assertEq(fairHiF, fairHiH, "bounds path: fair upper diverged");
    }

    function _checkVirtualPath(
        uint256 id,
        Types.SwapPosition memory sB,
        Types.RateConvention convention,
        Types.RateType rateType,
        bool compound,
        uint256 oracleIdx,
        uint256 nowT
    ) internal view {
        Types.Bucket memory full2 = buckets[id]; // independent full storage copy to mutate
        Types.Bucket memory hotV = Utils.copyBucketHot(buckets[id], convention, compound, false);

        // Removal-only moments still zeroed (unread on the virtual mark; _virtuallyRemoveSwap's
        // clamped Sq decrements tolerate the zero), everything else — including every convention-scoped
        // moment the valuationOnly path may skip — copied verbatim: the remove path decrements
        // ALL of them, so none may be dropped here.
        assertEq(hotV.weightedLpRateSq, 0, "virtual: weightedLpRateSq must be 0");
        assertEq(hotV.weightedIndexSq, 0, "virtual: weightedIndexSq must be 0");
        assertEq(hotV.minMemberNotional, 0, "virtual: minMemberNotional must be 0");
        assertEq(hotV.sumNotionalSq, 0, "virtual: sumNotionalSq must be 0");
        assertEq(hotV.weightedFeeSq, 0, "virtual: weightedFeeSq must be 0");
        assertEq(hotV.weightedCapSurplus, 0, "virtual: weightedCapSurplus must be 0");
        assertEq(hotV.weightedCapSurplusSq, 0, "virtual: weightedCapSurplusSq must be 0");
        _assertHotFieldsEqual(full2, hotV, true, true, true, true);

        // Virtually remove member B from both copies (mirrors _virtuallyRemoveSwap's decrements)
        // and require identical marks — the virtual-settlement scan's actual read pattern.
        _removeVirtually(full2, sB, convention);
        _removeVirtually(hotV, sB, convention);
        assertEq(
            _mark(full2, convention, rateType, compound, oracleIdx, nowT, true),
            _mark(hotV, convention, rateType, compound, oracleIdx, nowT, true),
            "virtual: accrued mark diverged after remove"
        );
        assertEq(
            _mark(full2, convention, rateType, compound, oracleIdx, nowT, false),
            _mark(hotV, convention, rateType, compound, oracleIdx, nowT, false),
            "virtual: fair mark diverged after remove"
        );
    }

    /// @dev Mirrors VirtualShareLib._virtuallyRemoveSwap's moment decrements (same clamp-to-zero
    ///      guards) so the differential exercises the exact mutation the virtual scan applies.
    function _removeVirtually(Types.Bucket memory b, Types.SwapPosition memory s, Types.RateConvention convention) internal pure {
        uint256 n = s.notionalAmount;
        b.lpNotional = n <= b.lpNotional ? b.lpNotional - n : 0;
        b.weightedLpRate -= s.baseRate * SwapFormulas.safeCast(n);
        uint256 wt = s.entryTimestamp * n;
        b.weightedEntryTime = wt <= b.weightedEntryTime ? b.weightedEntryTime - wt : 0;
        uint256 inv = Math.mulDiv(n, SwapFormulas.INITIAL_INDEX, s.entryFloatingIndex);
        b.weightedInverseIndex = inv <= b.weightedInverseIndex ? b.weightedInverseIndex - inv : 0;
        uint256 arith = n * s.entryFloatingIndex;
        b.weightedEntryIndex = arith <= b.weightedEntryIndex ? b.weightedEntryIndex - arith : 0;
        if (convention == Types.RateConvention.SpotCompoundRate) {
            b.weightedLnIndex -= SwapFormulas.lnIndexMoment(n, s.entryFloatingIndex);
        }
        uint256 wf = s.utilFee * n;
        b.weightedUtilFee = wf <= b.weightedUtilFee ? b.weightedUtilFee - wf : 0;
        uint256 wp = s.riskPremium * n;
        b.weightedRiskPremium = wp <= b.weightedRiskPremium ? b.weightedRiskPremium - wp : 0;
        uint256 wft = (s.utilFee + s.riskPremium) * n * s.entryTimestamp;
        b.weightedFeeTime = wft <= b.weightedFeeTime ? b.weightedFeeTime - wft : 0;
        uint256 absRate = SwapFormulas.abs(s.baseRate);
        uint256 wrsq = Math.mulDiv(n, absRate * absRate, 1e18);
        b.weightedRateSq = wrsq <= b.weightedRateSq ? b.weightedRateSq - wrsq : 0;
        b.weightedRateTime -= s.baseRate * SwapFormulas.safeCast(n * s.entryTimestamp);
        uint256 wtsq = n * (s.entryTimestamp * s.entryTimestamp);
        b.weightedTimeSq = wtsq <= b.weightedTimeSq ? b.weightedTimeSq - wtsq : 0;
        b.totalBuyerCollateral = s.collateralBalance <= b.totalBuyerCollateral ? b.totalBuyerCollateral - s.collateralBalance : 0;
        b.totalPoolBacking = s.poolCollateralBacking <= b.totalPoolBacking ? b.totalPoolBacking - s.poolCollateralBacking : 0;
        if (b.memberCount > 0) b.memberCount -= 1;
    }

    function _mark(
        Types.Bucket memory b,
        Types.RateConvention convention,
        Types.RateType rateType,
        bool compound,
        uint256 oracleIdx,
        uint256 nowT,
        bool accruedOnly
    ) internal pure returns (int256) {
        return SwapFormulas.calculateBucketUnrealizedPnL(
            b, TERM, rateType, 0, oracleIdx, 0, convention, accruedOnly, accruedOnly && compound, nowT
        );
    }

    function _assertHotFieldsEqual(
        Types.Bucket memory f,
        Types.Bucket memory h,
        bool keepEntryIndex,
        bool keepLnIndex,
        bool keepInverseIndex,
        bool compound
    ) internal pure {
        assertEq(f.lpNotional, h.lpNotional, "lpNotional");
        assertEq(f.weightedLpRate, h.weightedLpRate, "weightedLpRate");
        assertEq(f.weightedEntryTime, h.weightedEntryTime, "weightedEntryTime");
        assertEq(keepInverseIndex ? f.weightedInverseIndex : uint256(0), h.weightedInverseIndex, "weightedInverseIndex");
        assertEq(keepEntryIndex ? f.weightedEntryIndex : uint256(0), h.weightedEntryIndex, "weightedEntryIndex");
        assertEq(keepLnIndex ? f.weightedLnIndex : int256(0), h.weightedLnIndex, "weightedLnIndex");
        assertEq(f.weightedUtilFee, h.weightedUtilFee, "weightedUtilFee");
        assertEq(f.weightedRiskPremium, h.weightedRiskPremium, "weightedRiskPremium");
        assertEq(f.totalBuyerCollateral, h.totalBuyerCollateral, "totalBuyerCollateral");
        assertEq(f.totalPoolBacking, h.totalPoolBacking, "totalPoolBacking");
        assertEq(f.weightedFeeTime, h.weightedFeeTime, "weightedFeeTime");
        assertEq(compound ? f.weightedRateSq : uint256(0), h.weightedRateSq, "weightedRateSq");
        assertEq(f.weightedRateTime, h.weightedRateTime, "weightedRateTime");
        assertEq(f.weightedTimeSq, h.weightedTimeSq, "weightedTimeSq");
        assertEq(int256(f.minLpRate), int256(h.minLpRate), "minLpRate");
        assertEq(int256(f.maxLpRate), int256(h.maxLpRate), "maxLpRate");
        assertEq(uint256(f.minEntryIndex), uint256(h.minEntryIndex), "minEntryIndex");
        assertEq(uint256(f.maxEntryIndex), uint256(h.maxEntryIndex), "maxEntryIndex");
        assertEq(uint256(f.memberCount), uint256(h.memberCount), "memberCount");
        assertEq(uint256(f.minFeeSum), uint256(h.minFeeSum), "minFeeSum");
        assertEq(uint256(f.maxFeeSum), uint256(h.maxFeeSum), "maxFeeSum");
        assertEq(uint256(f.minEntryTime), uint256(h.minEntryTime), "minEntryTime");
        assertEq(uint256(f.maxEntryTime), uint256(h.maxEntryTime), "maxEntryTime");
        assertEq(uint256(f.minCapSurplus), uint256(h.minCapSurplus), "minCapSurplus");
        assertEq(uint256(f.maxCapSurplus), uint256(h.maxCapSurplus), "maxCapSurplus");
    }
}
