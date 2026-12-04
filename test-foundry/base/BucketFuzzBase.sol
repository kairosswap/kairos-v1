// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../../contracts/lib/SwapFormulas.sol";
import { BucketBoundsLib } from "../../contracts/lib/BucketBoundsLib.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title BucketFuzzBase
/// @notice The heterogeneous-bucket generator behind the containment fuzzes (BucketBounds,
///         BucketBoundsSpreadContainment): random members in one aligned window, the scenario they
///         are valued in, the bucket aggregate built the way Utils.addSwapToBucket builds it, and
///         each member's exact individually-clamped value.
///
///         Ground truth per member: a single-member bucket valued through the SAME audited
///         aggregate body (`SwapFormulas.calculateBucketUnrealizedPnL`) with the member's OWN
///         collateral caps — for a homogeneous (single-member) cohort the aggregate clamp IS the
///         individual clamp, so this is exactly clamp(pnl_i, −backing_i, +collateral_i).
abstract contract BucketFuzzBase is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 31536000;
    uint32 internal constant TERM = 30 days;
    uint256 internal constant INTERVAL = TERM / 24;
    // Window start, ALIGNED to INTERVAL (1_800_036_000 = 16667 × 108000): production windows are
    // absolute floor(entryTime / interval) cohorts, so same-bucket members share an aligned window.
    uint256 internal constant T0 = 1_800_036_000;

    struct Member {
        uint256 notional;
        int256 baseRate; // WAD
        uint256 utilFee; // WAD
        uint256 riskPremium; // WAD
        uint256 entryTime;
        uint256 entryIndex; // RAY
    }

    struct Scenario {
        Types.RateType rateType;
        Types.RateConvention convention;
        bool accruedOnly;
        uint256 oracleIndex;
        int256 projectedRate;
        uint256 currentTime;
        uint256 leverage; // WAD
        uint256 liqIncentive; // WAD
    }

    // ─────────────────────────────────────────────────────────────────────
    //  Member values
    // ─────────────────────────────────────────────────────────────────────

    /// Member value with clamps disabled (raw) — used to detect whether a cap binds.
    function _unclampedMemberValue(
        Member memory m,
        Scenario memory s,
        BucketBoundsLib.Ctx memory ctx
    ) internal pure returns (int256) {
        Types.Bucket memory b = _singleBucket(m, s);
        b.totalBuyerCollateral = uint256(type(int256).max);
        b.totalPoolBacking = uint256(type(int256).max);
        return SwapFormulas.calculateBucketUnrealizedPnL(
            b, TERM, s.rateType, ctx.projectedRate, s.oracleIndex, 0, s.convention, s.accruedOnly, ctx.compoundAccruedBase, s.currentTime
        );
    }

    /// Exact individually-clamped value of one member: single-member bucket through the audited
    /// aggregate body with the member's own caps.
    function _clampedMemberValue(
        Member memory m,
        Scenario memory s,
        BucketBoundsLib.Ctx memory ctx
    ) internal pure returns (int256) {
        Types.Bucket memory b = _singleBucket(m, s);
        b.totalBuyerCollateral = _buyerCap(m, s);
        b.totalPoolBacking = _poolCap(m, s);
        return SwapFormulas.calculateBucketUnrealizedPnL(
            b,
            TERM,
            s.rateType,
            ctx.projectedRate,
            s.oracleIndex,
            0,
            s.convention,
            s.accruedOnly,
            ctx.compoundAccruedBase,
            s.currentTime
        );
    }

    // ─────────────────────────────────────────────────────────────────────
    //  Construction — mirrors Utils.addSwapToBucket exactly
    // ─────────────────────────────────────────────────────────────────────

    function _lpRate(Member memory m, Scenario memory) internal pure returns (int256) {
        // Banding key is baseRate for both sides now (fees carried as separate weighted moments) —
        // mirrors Utils.lpRateOf.
        return m.baseRate;
    }

    function _buyerCap(Member memory m, Scenario memory s) internal pure returns (uint256) {
        return SwapFormulas.calculateBuyerCollateral(m.notional, m.baseRate, m.utilFee, m.riskPremium, TERM, s.leverage);
    }

    function _poolCap(Member memory m, Scenario memory s) internal pure returns (uint256) {
        return SwapFormulas.calculateLPCollateral(m.notional, m.baseRate, TERM, s.leverage);
    }

    function _singleBucket(Member memory m, Scenario memory s) internal pure returns (Types.Bucket memory b) {
        int256 r = _lpRate(m, s);
        b.lpNotional = m.notional;
        b.weightedLpRate = r * SwapFormulas.safeCast(m.notional);
        b.weightedEntryTime = m.entryTime * m.notional;
        b.weightedInverseIndex = Math.mulDiv(m.notional, RAY, m.entryIndex);
        if (s.convention == Types.RateConvention.SpotRate) b.weightedEntryIndex = m.notional * m.entryIndex;
        if (s.convention == Types.RateConvention.SpotCompoundRate) {
            b.weightedLnIndex = SwapFormulas.lnIndexMoment(m.notional, m.entryIndex);
        }
        b.weightedUtilFee = m.utilFee * m.notional;
        b.weightedRiskPremium = m.riskPremium * m.notional;
        b.weightedFeeTime = (m.utilFee + m.riskPremium) * m.notional * m.entryTime;
        b.totalBuyerCollateral = _buyerCap(m, s);
        b.totalPoolBacking = _poolCap(m, s);
        b.minLpRate = int128(r);
        b.maxLpRate = int128(r);
        b.minEntryIndex = uint112(m.entryIndex);
        b.maxEntryIndex = uint112(m.entryIndex);
        b.minFeeSum = uint128(m.utilFee + m.riskPremium);
        b.maxFeeSum = uint128(m.utilFee + m.riskPremium);
        b.minEntryTime = uint40(m.entryTime);
        b.maxEntryTime = uint40(m.entryTime);
        b.memberCount = 1;
    }

    function _build(
        Member[] memory members,
        Scenario memory s
    ) internal pure returns (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) {
        for (uint256 m = 0; m < members.length; m++) {
            Types.Bucket memory one = _singleBucket(members[m], s);
            bucket.lpNotional += one.lpNotional;
            bucket.weightedLpRate += one.weightedLpRate;
            bucket.weightedEntryTime += one.weightedEntryTime;
            bucket.weightedInverseIndex += one.weightedInverseIndex;
            bucket.weightedEntryIndex += one.weightedEntryIndex;
            bucket.weightedLnIndex += one.weightedLnIndex;
            bucket.weightedUtilFee += one.weightedUtilFee;
            bucket.weightedRiskPremium += one.weightedRiskPremium;
            bucket.weightedFeeTime += one.weightedFeeTime;
            bucket.totalBuyerCollateral += one.totalBuyerCollateral;
            bucket.totalPoolBacking += one.totalPoolBacking;
            if (m == 0) {
                bucket.minLpRate = one.minLpRate;
                bucket.maxLpRate = one.maxLpRate;
                bucket.minEntryIndex = one.minEntryIndex;
                bucket.maxEntryIndex = one.maxEntryIndex;
                bucket.minFeeSum = one.minFeeSum;
                bucket.maxFeeSum = one.maxFeeSum;
                bucket.minEntryTime = one.minEntryTime;
                bucket.maxEntryTime = one.maxEntryTime;
            } else {
                if (one.minLpRate < bucket.minLpRate) bucket.minLpRate = one.minLpRate;
                if (one.maxLpRate > bucket.maxLpRate) bucket.maxLpRate = one.maxLpRate;
                if (one.minEntryIndex < bucket.minEntryIndex) bucket.minEntryIndex = one.minEntryIndex;
                if (one.maxEntryIndex > bucket.maxEntryIndex) bucket.maxEntryIndex = one.maxEntryIndex;
                if (one.minFeeSum < bucket.minFeeSum) bucket.minFeeSum = one.minFeeSum;
                if (one.maxFeeSum > bucket.maxFeeSum) bucket.maxFeeSum = one.maxFeeSum;
                if (one.minEntryTime < bucket.minEntryTime) bucket.minEntryTime = one.minEntryTime;
                if (one.maxEntryTime > bucket.maxEntryTime) bucket.maxEntryTime = one.maxEntryTime;
            }
        }
        bucket.memberCount = uint32(members.length);

        bool compound = s.accruedOnly && s.convention == Types.RateConvention.Cumulative
            && s.rateType == Types.RateType.BUY_FIXED;
        ctx = BucketBoundsLib.Ctx({
            swapTerm: TERM,
            rateType: s.rateType,
            projectedRate: s.accruedOnly ? int256(0) : s.projectedRate,
            oracleIndex: s.oracleIndex,
            convention: s.convention,
            accruedOnly: s.accruedOnly,
            compoundAccruedBase: compound,
            currentTime: s.currentTime,
            leverageMultiplier: s.leverage,
            liquidationIncentive: s.liqIncentive
        });
    }

    // ─────────────────────────────────────────────────────────────────────
    //  Generators
    // ─────────────────────────────────────────────────────────────────────

    function _scenario(uint256 seed) internal pure returns (Scenario memory s) {
        uint256 h = uint256(keccak256(abi.encode(seed, "scenario")));
        s.rateType = (h & 1) == 0 ? Types.RateType.BUY_FIXED : Types.RateType.BUY_FLOATING;
        uint256 conv = (h >> 1) % 3;
        s.convention = conv == 0
            ? Types.RateConvention.Cumulative
            : (conv == 1 ? Types.RateConvention.SpotRate : Types.RateConvention.SpotCompoundRate);
        s.accruedOnly = (h >> 3) & 1 == 0;
        s.currentTime = T0 + 1 + ((h >> 4) % (TERM + INTERVAL - 2)); // 1s in .. just past expiry
        s.leverage = 1e18 + ((h >> 40) % 11e18); // 1x .. 12x
        s.liqIncentive = (h >> 80) % 0.1e18; // 0 .. 10%

        if (s.convention == Types.RateConvention.Cumulative) {
            // Monotone index: oracle >= every entry index (entries generated in [RAY, 1.1×RAY]).
            s.oracleIndex = (RAY * 110) / 100 + ((h >> 120) % (RAY / 2)); // 1.10×..1.60×
            s.projectedRate = int256((h >> 180) % 0.5e18); // gated non-negative
        } else {
            s.oracleIndex = (RAY * 80) / 100 + ((h >> 120) % ((RAY * 8) / 10)); // 0.8×..1.6×
            s.projectedRate = int256((h >> 180) % 0.7e18) - 0.2e18; // −20%..+50%
        }
    }

    function _member(uint256 h, Scenario memory s) internal pure returns (Member memory m) {
        m.notional = 1e6 + (h % 1e13); // 1 .. 10M USDC
        bool cumulative = s.convention == Types.RateConvention.Cumulative;
        // Cumulative gates negative fixed-leg base rates (E512); Spot conventions allow them.
        int256 lo = cumulative ? int256(0.001e18) : int256(-0.2e18);
        int256 hi = 0.6e18;
        m.baseRate = lo + int256((h >> 64) % uint256(hi - lo));
        m.utilFee = (h >> 128) % 0.05e18;
        m.riskPremium = (h >> 160) % 0.03e18;
        // All members share the aligned window AND entered strictly before the valuation time
        // (production invariant: entryTimestamp <= block.timestamp).
        uint256 span = s.currentTime - T0;
        if (span > INTERVAL) span = INTERVAL;
        m.entryTime = T0 + ((h >> 192) % span);
        // Entry indices within a plausible in-window range; Cumulative stays <= oracle.
        m.entryIndex = RAY + ((h >> 224) % (RAY / 10)); // 1.00× .. 1.10×
    }
}
