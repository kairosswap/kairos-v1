// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title BucketMassCapPremise
/// @notice Ground-truth carrier for the Chebyshev mass cap's two-region composite (premise P1″ —
///         what the BucketMassCapRange transcription differential does NOT establish): against K
///         real members whose aggregates are built exactly as the add path builds them, the
///         production composition (massCapAxes → clamped dual enumeration → massCapTight*)
///         satisfies
///           (i)   the near-mass bound dominates the notional actually outside the clamped box
///                 (the integer weighted-Chebyshev step),
///           (ii)  the tightened range still contains the true member-value sum on both marks,
///           (iii) the tightened overshoots still dominate the summed per-member cap escapes
///                 (P2′ carried through the composite), and
///           (iv)  tightening is one-directional (tightened ⊆ full).
///         Members are valued individually through the same audited single-profile body the
///         bracket's corners use (BucketCapCouplingPremise._val's shape), so the only slack is
///         per-member integer wobble — budgeted at the same 256/member scale the corner premises
///         carry. The cohort+extreme fixture keeps the applied regime populated; the pinned dust
///         witnesses assert the live dust-extreme shape actually fires, tightens, and cannot mask
///         a genuinely cap-bound member.
contract BucketMassCapPremise is Test {
    uint256 internal constant RAY = 1e27;
    uint32 internal constant TERM = 30 days;
    uint256 internal constant T0 = 1_800_036_000;
    int256 internal constant DUST_PER_MEMBER = 256;

    struct Member {
        uint256 n;
        int256 rate;
        uint256 feeSum;
        uint256 idx;
        uint256 t;
    }

    struct Fix {
        Types.Bucket b;
        Member[] members;
        uint256 lev;
        int256 proj;
        uint256 oracle;
        uint256 nowT;
        uint256 dLo;
        Types.RateType rt;
        Types.RateConvention conv;
    }

    /// The production-analog fold outputs for one fixture (the same internal helpers
    /// BucketBoundsLib._massCapFold inlines).
    struct Fold {
        bool applied;
        SwapFormulas.MassAxes a;
        int256 accLoT;
        int256 accHiT;
        int256 fairLoT;
        uint256 accOverT;
        uint256 fairOverT;
        SwapFormulas.DualResult full;
    }

    function _mkFix(uint256 seed) internal pure returns (Fix memory fx) {
        uint256 h = uint256(keccak256(abi.encode(seed)));
        uint256 k = 2 + (h % 5);
        fx.members = new Member[](k);
        // Signed center spanning negative books: massCapAxes' truncated integer mean understates
        // |μ| (the conservatism the variance pad relies on), and that truncation only bites when
        // μ < 0 or straddles zero — draws must reach both.
        int256 rC = -0.04e18 + int256((h >> 8) % uint256(0.12e18));
        uint256 fC = (h >> 32) % 0.01e18;
        for (uint256 i = 0; i < k; i++) {
            uint256 hi = uint256(keccak256(abi.encode(seed, i)));
            Member memory m;
            if (i == 0) {
                m.n = ((hi >> 200) & 3) == 0 ? 1e6 + (hi % 1e9) : 1e6 + (hi % 1e13);
                m.rate = rC + int256((hi >> 16) % uint256(0.06e18));
                m.feeSum = fC + ((hi >> 48) % 0.05e18);
            } else {
                m.n = 1e10 + (hi % 1e13);
                m.rate = rC + int256((hi >> 16) % uint256(0.002e18));
                m.feeSum = fC + ((hi >> 48) % 0.001e18);
            }
            m.idx = RAY + ((hi >> 80) % (RAY / 10));
            m.t = T0 + ((hi >> 112) % (uint256(TERM) / 3));
            fx.members[i] = m;
        }
        _aggregate(fx, h);
    }

    function _aggregate(Fix memory fx, uint256 h) internal pure {
        Types.Bucket memory b;
        b.minLpRate = type(int128).max;
        b.maxLpRate = type(int128).min;
        b.minFeeSum = type(uint128).max;
        b.minEntryIndex = type(uint112).max;
        b.minEntryTime = type(uint40).max;
        for (uint256 i = 0; i < fx.members.length; i++) {
            Member memory m = fx.members[i];
            b.lpNotional += m.n;
            b.weightedLpRate += m.rate * SwapFormulas.safeCast(m.n);
            b.weightedEntryTime += m.t * m.n;
            b.weightedInverseIndex += Math.mulDiv(m.n, RAY, m.idx);
            b.weightedEntryIndex += m.n * m.idx;
            b.weightedUtilFee += m.feeSum * m.n;
            b.weightedFeeTime += m.feeSum * m.n * m.t;
            uint256 absR = SwapFormulas.abs(m.rate);
            b.weightedRateSq += Math.mulDiv(m.n, absR * absR, 1e18);
            b.weightedRateTime += m.rate * SwapFormulas.safeCast(m.n * m.t);
            b.weightedTimeSq += m.n * (m.t * m.t);
            b.weightedFeeSq += Math.mulDiv(m.n, m.feeSum * m.feeSum, 1e18);
            b.memberCount += 1;
            int128 r128 = int128(m.rate);
            uint128 f128 = uint128(m.feeSum);
            uint112 i112 = uint112(m.idx);
            uint40 t40 = uint40(m.t);
            if (r128 < b.minLpRate) b.minLpRate = r128;
            if (r128 > b.maxLpRate) b.maxLpRate = r128;
            if (f128 < b.minFeeSum) b.minFeeSum = f128;
            if (f128 > b.maxFeeSum) b.maxFeeSum = f128;
            if (i112 < b.minEntryIndex) b.minEntryIndex = i112;
            if (i112 > b.maxEntryIndex) b.maxEntryIndex = i112;
            if (t40 < b.minEntryTime) b.minEntryTime = t40;
            if (t40 > b.maxEntryTime) b.maxEntryTime = t40;
        }
        b.totalBuyerCollateral = uint256(uint128(type(int128).max));
        b.totalPoolBacking = uint256(uint128(type(int128).max));
        fx.dLo = ((h >> 128) & 3) == 0 ? 0 : (h >> 130) % 0.02e18;
        b.minCapSurplus = uint128(fx.dLo);
        fx.b = b;
        fx.rt = ((h >> 2) & 1) == 0 ? Types.RateType.BUY_FIXED : Types.RateType.BUY_FLOATING;
        // The cap's math is convention-free (it clamps only the rate/fee axes; the float leg rides
        // the untouched index axis), so the carrier draws all three conventions to pin that.
        fx.conv = Types.RateConvention((h >> 4) % 3);
        fx.oracle = uint256(b.maxEntryIndex) + ((h >> 160) % (RAY / 2));
        fx.nowT = T0 + TERM - ((h >> 180) % (uint256(TERM) / 6)) - 1;
        fx.lev = 1e18 + ((h >> 200) % 11e18);
        fx.proj = int256((h >> 220) % uint256(0.2e18));
    }

    function _dual(Fix memory fx, int256 rLo, int256 rHi, uint256 fLo, uint256 fHi)
        internal
        pure
        returns (SwapFormulas.DualResult memory)
    {
        SwapFormulas.DualCornerParams memory dp;
        dp.notional = fx.b.lpNotional;
        dp.rLo = rLo;
        dp.rHi = rHi;
        dp.iLo = uint256(fx.b.minEntryIndex);
        dp.iHi = uint256(fx.b.maxEntryIndex);
        dp.fLo = fLo;
        dp.fHi = fHi;
        dp.dLo = fx.dLo;
        dp.tLo = uint256(fx.b.minEntryTime);
        dp.tHi = uint256(fx.b.maxEntryTime);
        dp.swapTerm = TERM;
        dp.rateType = fx.rt;
        dp.oracleIndex = fx.oracle;
        dp.convention = fx.conv;
        dp.currentTime = fx.nowT;
        dp.leverageMultiplier = fx.lev;
        dp.liquidationIncentive = 0.05e18;
        dp.accruedCompound = Utils.compoundedAccrualBasis(fx.conv, fx.rt);
        dp.fairProjectedRate = fx.proj;
        return SwapFormulas.calculateBucketPnLDualRange(dp);
    }

    /// The production composition, via the same internal helpers _massCapFold inlines.
    function _fold(Fix memory fx) internal pure returns (Fold memory o) {
        o.a = SwapFormulas.massCapAxes(
            fx.b.lpNotional,
            fx.b.memberCount,
            fx.b.weightedLpRate,
            fx.b.weightedRateSq,
            fx.b.weightedUtilFee + fx.b.weightedRiskPremium,
            fx.b.weightedFeeSq,
            int256(fx.b.minLpRate),
            int256(fx.b.maxLpRate),
            uint256(fx.b.minFeeSum),
            uint256(fx.b.maxFeeSum)
        );
        o.full = _dual(fx, int256(fx.b.minLpRate), int256(fx.b.maxLpRate), uint256(fx.b.minFeeSum), uint256(fx.b.maxFeeSum));
        if (!o.a.any || o.a.m >= fx.b.lpNotional) return o;
        SwapFormulas.DualResult memory far = _dual(fx, o.a.rcLo, o.a.rcHi, o.a.fcLo, o.a.fcHi);
        uint256 n = fx.b.lpNotional;
        o.applied = true;
        o.accLoT = SwapFormulas.massCapTightLo(o.full.accruedLo, far.accruedLo, o.a.m, n);
        o.accHiT = SwapFormulas.massCapTightHi(o.full.accruedHi, far.accruedHi, o.a.m, n);
        o.fairLoT = SwapFormulas.massCapTightLo(o.full.fairLo, far.fairLo, o.a.m, n);
        o.accOverT = SwapFormulas.massCapTightOver(o.full.accGainOvershoot, far.accGainOvershoot, o.a.m, n);
        o.fairOverT = SwapFormulas.massCapTightOver(o.full.fairGainOvershoot, far.fairGainOvershoot, o.a.m, n);
    }

    /// Single-profile (uncapped) member valuation — BucketCapCouplingPremise._val with the merged
    /// fee coordinate on the util leg (valuation and caps read only the sum, per the pinned
    /// buyerCapSumSymmetry).
    function _val(Fix memory fx, Member memory m, bool accrued) internal pure returns (int256) {
        bool compound = accrued && Utils.compoundedAccrualBasis(fx.conv, fx.rt);
        Types.Bucket memory b;
        b.lpNotional = m.n;
        b.weightedLpRate = m.rate * SwapFormulas.safeCast(m.n);
        b.weightedEntryTime = m.t * m.n;
        b.weightedInverseIndex = Math.mulDiv(m.n, RAY, m.idx);
        b.weightedEntryIndex = m.n * m.idx;
        b.weightedLnIndex = SwapFormulas.lnIndexMoment(m.n, m.idx);
        b.weightedUtilFee = m.n * m.feeSum;
        b.weightedFeeTime = m.n * m.feeSum * m.t;
        b.totalBuyerCollateral = uint256(type(int256).max);
        b.totalPoolBacking = uint256(type(int256).max);
        return SwapFormulas.calculateBucketUnrealizedPnL(
            b,
            TERM,
            fx.rt,
            accrued ? int256(0) : fx.proj,
            fx.oracle,
            0,
            fx.conv,
            accrued,
            compound,
            fx.nowT
        );
    }

    function _pos(int256 x) internal pure returns (uint256) {
        return x > 0 ? uint256(x) : 0;
    }

    /// Member's own buyer cap at the WORST admissible surplus (exactly the box min — a larger own
    /// surplus only raises the cap and shrinks the escape).
    function _ownCap(Fix memory fx, Member memory m) internal pure returns (int256) {
        return SwapFormulas.safeCast(
            SwapFormulas.calculateBuyerCollateral(
                m.n,
                SwapFormulas.safeCast(SwapFormulas.abs(m.rate)),
                m.feeSum + fx.dLo,
                0,
                TERM,
                fx.lev
            )
        );
    }

    /// forge-config: default.fuzz.runs = 20000
    function testFuzz_compositeSoundAgainstMembers(uint256 seed) public pure {
        Fix memory fx = _mkFix(seed);
        Fold memory o = _fold(fx);
        if (!o.applied) return; // full-bracket regime — covered by the existing containment suites

        // (i) Integer Chebyshev: the notional actually outside the clamped box is within the bound.
        uint256 outsideMass;
        for (uint256 i = 0; i < fx.members.length; i++) {
            Member memory m = fx.members[i];
            if (m.rate < o.a.rcLo || m.rate > o.a.rcHi || m.feeSum < o.a.fcLo || m.feeSum > o.a.fcHi) {
                outsideMass += m.n;
            }
        }
        assertLe(outsideMass, o.a.m, "Chebyshev: real outside mass exceeds the near-mass bound");

        // Ground truth: per-member values and cap escapes.
        int256 sumAcc;
        int256 sumFair;
        uint256 escAcc;
        uint256 escFair;
        for (uint256 i = 0; i < fx.members.length; i++) {
            int256 va = _val(fx, fx.members[i], true);
            int256 vf = _val(fx, fx.members[i], false);
            sumAcc += va;
            sumFair += vf;
            int256 cap = _ownCap(fx, fx.members[i]);
            escAcc += _pos(va - cap);
            escFair += _pos(vf - cap);
        }
        int256 tol = DUST_PER_MEMBER * int256(fx.members.length);

        // (ii) Containment of the true sums by the tightened range.
        assertLe(o.accLoT, sumAcc + tol, "accrued: tightened lower above the true member sum");
        assertGe(o.accHiT + tol, sumAcc, "accrued: tightened upper below the true member sum");
        assertLe(o.fairLoT, sumFair + tol, "fair: tightened lower above the true member sum");

        // (iii) P2' through the composite: tightened overshoots dominate the summed escapes.
        assertLe(int256(escAcc), int256(o.accOverT) + tol, "accrued: escape sum above tightened overshoot");
        assertLe(int256(escFair), int256(o.fairOverT) + tol, "fair: escape sum above tightened overshoot");

        // (iv) One-directional tightening.
        assertGe(o.accLoT, o.full.accruedLo, "tightened lower widened past the full bracket");
        assertLe(o.accHiT, o.full.accruedHi, "tightened upper widened past the full bracket");
        assertGe(o.fairLoT, o.full.fairLo, "tightened fair lower widened past the full bracket");
        assertLe(o.accOverT, o.full.accGainOvershoot, "tightened overshoot widened");
        assertLe(o.fairOverT, o.full.fairGainOvershoot, "tightened overshoot widened");
    }

    function _dustFix(bytes32 salt) internal pure returns (Fix memory fx) {
        fx.members = new Member[](3);
        fx.members[0] = Member({ n: 1e6, rate: 0.079e18, feeSum: 0.03e18, idx: RAY, t: T0 + 100 });
        fx.members[1] = Member({ n: 150_000_000e6, rate: 0.065e18, feeSum: 0.0002e18, idx: RAY, t: T0 + 50 });
        fx.members[2] = Member({ n: 150_000_000e6, rate: 0.0652e18, feeSum: 0.0002e18, idx: RAY, t: T0 + 60 });
        _aggregate(fx, uint256(salt));
        fx.rt = Types.RateType.BUY_FIXED;
        fx.conv = Types.RateConvention.Cumulative; // pinned witnesses stay on the prod convention
        fx.lev = 3e18;
        fx.dLo = 0;
        fx.b.minCapSurplus = 0;
    }

    /// The live dust-extreme shape, pinned: a $1 dust member at a rate+fee extreme beside a concentrated
    /// 300M cohort. The composition must APPLY, keep the near mass a strict minority, and strictly
    /// tighten the bracket (the whole point of the fix).
    function test_dustExtreme_appliesAndTightens() public pure {
        Fix memory fx = _dustFix(keccak256("dust-extreme"));
        Fold memory o = _fold(fx);
        assertTrue(o.applied, "dust-extreme shape must engage the mass cap");
        assertLt(o.a.m, fx.b.lpNotional / 4, "near mass must be a strict minority of the bucket");
        uint256 fullWidth = uint256(o.full.accruedHi - o.full.accruedLo);
        uint256 tightWidth = uint256(o.accHiT - o.accLoT);
        assertLt(tightWidth, fullWidth, "dust-extreme shape must strictly tighten the bracket");
    }

    /// Non-maskability: a bucket with a genuinely cap-bound member must keep BOTH overshoot arms
    /// positive — the full fold (which `anyBucketCapBinds` reads) by premise P2′, and the tightened
    /// composite by construction (the Ceil'd near slice is ≥ 1 atom whenever the full fold is
    /// positive). Staged so every member's accrued LP gain exceeds its own buyer cap: near-flat
    /// floating (oracle ≈ entry index) with elapsed ≈ term makes the accrued gain ≈ n·(r+f)·t/Y
    /// while the cap is the same quantity ÷ leverage.
    function test_boundMember_keepsBothOvershootArmsPositive() public pure {
        Fix memory fx = _dustFix(keccak256("bound-member"));
        fx.oracle = RAY + RAY / 1000; // near-flat floating: LP keeps ~the whole fixed leg
        fx.nowT = T0 + TERM - 1;

        uint256 escAcc;
        for (uint256 i = 0; i < fx.members.length; i++) {
            escAcc += _pos(_val(fx, fx.members[i], true) - _ownCap(fx, fx.members[i]));
        }
        assertGt(escAcc, 0, "staging failed: no member is genuinely cap-bound");

        Fold memory o = _fold(fx);
        assertGt(o.full.accGainOvershoot, 0, "full fold masked a genuinely bound member");
        assertTrue(o.applied, "bound-member shape must engage the mass cap");
        assertGt(o.accOverT, 0, "tightened overshoot masked a genuinely bound member");
    }

    uint256 internal constant LIQ_INC = 0.05e18; // must match _dual's dp.liquidationIncentive

    /// Finite-backing fixture for the near-slice liquidation correction: BUY_FLOATING with a flat
    /// floating leg (oracle at the entry index) accrues pool-side loss on every member; the dust
    /// sits at BOTH box extremes (rate high, fee zero) so its own pool-side trigger crosses while
    /// the clamped cohort box stays under the aggregate trigger floor. Two-sided totals are the
    /// real per-member collaterals (the fuzz uses unbounded totals on purpose; this witness needs
    /// the liquidation geometry).
    function _liqFix() internal pure returns (Fix memory fx) {
        fx.members = new Member[](3);
        fx.members[0] = Member({ n: 1_000e6, rate: 0.20e18, feeSum: 0, idx: RAY, t: T0 + 100 });
        fx.members[1] = Member({ n: 150_000_000e6, rate: 0.065e18, feeSum: 0.03e18, idx: RAY, t: T0 + 50 });
        fx.members[2] = Member({ n: 150_000_000e6, rate: 0.0652e18, feeSum: 0.03e18, idx: RAY, t: T0 + 60 });
        _aggregate(fx, uint256(keccak256("near-liq-ext")));
        fx.rt = Types.RateType.BUY_FLOATING; // LP pays the fixed leg: flat floating -> pool-side loss
        fx.conv = Types.RateConvention.Cumulative;
        fx.lev = 3e18;
        fx.dLo = 0;
        fx.b.minCapSurplus = 0;
        fx.proj = 0;
        fx.oracle = RAY;
        fx.nowT = T0 + (uint256(TERM) * 35) / 100;
        uint256 backing;
        uint256 col;
        for (uint256 i = 0; i < 3; i++) {
            Member memory m = fx.members[i];
            backing += SwapFormulas.calculateLPCollateral(m.n, m.rate, TERM, fx.lev);
            col += SwapFormulas.calculateBuyerCollateral(m.n, m.rate, m.feeSum, 0, TERM, fx.lev);
        }
        fx.b.totalPoolBacking = backing;
        fx.b.totalBuyerCollateral = col;
    }

    function _memberBacking(Fix memory fx, Member memory m) internal pure returns (uint256) {
        return SwapFormulas.calculateLPCollateral(m.n, m.rate, TERM, fx.lev);
    }

    /// The one case where massCapNearLiqExt is load-bearing in the soundness proof: a near
    /// (mass-charged) member genuinely past its own pool-side trigger while the tightened box
    /// stays under the aggregate trigger floor — so the tightened compose charges no liqExt of
    /// its own and the near-slice correction is the only reward-slice charge on that arm. Pins,
    /// against the realizable post-liquidation outcome (liquidated member surrenders FULL backing
    /// plus the reward slice — poolBurnPrice's cannot-dodge-the-reward-slice invariant):
    ///   (a) the staging is real (member past trigger, case split firing, correction nonzero);
    ///   (b) the composed lower covers the post-liquidation sum;
    ///   (c) the physical floor survives the correction.
    /// Scope note: the Chebyshev bound's sum-level slack (~sqrt of the near share) always
    /// dominates the reward slice (~linear in it), so no concrete book makes the correction
    /// STRICTLY binding against member ground truth — necessity is carried at the proof layer
    /// (the near mass is charged at the RAW full-box corner, which understates a liquidation
    /// transfer by up to twice the reward). What this witness catches is the correction going
    /// wrong-direction or unfloored: its magnitude (m/N · capPoolMax · liqInc) dwarfs the slack,
    /// so a sign flip or a dropped floor breaches (b)/(c) by orders of magnitude.
    function test_nearLiqExt_coversLiquidatableNearMember() public pure {
        Fix memory fx = _liqFix();
        Fold memory o = _fold(fx);
        assertTrue(o.applied, "witness must engage the mass cap");

        // (a) The dust member alone is past its own pool-side trigger (loss >= backing - reward).
        {
            uint256 bk = _memberBacking(fx, fx.members[0]);
            int256 v = _val(fx, fx.members[0], true);
            assertLt(v, 0, "dust must be a pool-side loss");
            assertGe(uint256(-v), bk - Math.mulDiv(bk, LIQ_INC, 1e18), "dust must be past its own trigger");
            for (uint256 i = 1; i < 3; i++) {
                uint256 wb = _memberBacking(fx, fx.members[i]);
                int256 wv = _val(fx, fx.members[i], true);
                assertTrue(
                    wv >= 0 || uint256(-wv) < wb - Math.mulDiv(wb, LIQ_INC, 1e18),
                    "whales must be under their triggers"
                );
            }
        }
        // (a) Case split: full-box loss past the aggregate trigger floor, tightened loss under it.
        uint256 nle;
        {
            uint256 trigFloor = o.full.capPoolMin - Math.mulDiv(o.full.capPoolMin, LIQ_INC, 1e18);
            assertTrue(
                o.full.accruedLo < 0 && uint256(-o.full.accruedLo) >= trigFloor, "full-box trigger must fire"
            );
            assertTrue(o.accLoT >= 0 || uint256(-o.accLoT) < trigFloor, "tightened trigger must NOT fire");
            nle = SwapFormulas.massCapNearLiqExt(
                o.full.accruedLo, o.accLoT, o.full.capPoolMin, o.full.capPoolMax, LIQ_INC, o.a.m, fx.b.lpNotional
            );
            assertGt(nle, 0, "near-slice correction must engage");
        }
        // Production combine on the real two-sided totals.
        (int256 lower,) = BucketBoundsLib.composeMassCapBounds(
            o.full.accruedLo, o.full.accruedHi, o.full.accGainOvershoot, o.accLoT, o.accHiT, o.accOverT,
            nle, o.full.capPoolMin, o.full.capPoolMax, fx.b.memberCount, LIQ_INC, true,
            fx.b.totalBuyerCollateral, fx.b.totalPoolBacking
        );
        // (b) Realizable post-liquidation outcome: whales at their own-clamped values, the
        // liquidated dust at -(full backing + reward slice).
        int256 truthLiq;
        for (uint256 i = 1; i < 3; i++) {
            int256 wv = _val(fx, fx.members[i], true);
            int256 wb = SwapFormulas.safeCast(_memberBacking(fx, fx.members[i]));
            int256 wc = _ownCap(fx, fx.members[i]);
            if (wv < -wb) wv = -wb;
            if (wv > wc) wv = wc;
            truthLiq += wv;
        }
        {
            uint256 bk = _memberBacking(fx, fx.members[0]);
            truthLiq -= SwapFormulas.safeCast(bk + Math.mulDiv(bk, LIQ_INC, 1e18));
        }
        assertLe(lower, truthLiq + DUST_PER_MEMBER * 3, "composed lower must cover the post-liquidation outcome");
        // (c) The physical floor survives the correction.
        assertGe(lower, -SwapFormulas.safeCast(fx.b.totalPoolBacking), "lower breached the backing floor");
    }
}

/// @notice PROBE (CI-excluded): how far the overshoot change (near share charged only the extra the
///         full box adds) raises the accrued lower bound on the premise suite's random honest
///         cohorts, in bps of bucket notional, and how much of the gap to the true member sum
///         that closes. The old formula is transcribed here for comparison.
contract DbgMassCapOvershootShift is BucketMassCapPremise {
    function _oldOver(uint256 oFull, uint256 oFar, uint256 m, uint256 n) internal pure returns (uint256) {
        uint256 t = Math.mulDiv(m, oFull, n, Math.Rounding.Ceil) + oFar;
        return t < oFull ? t : oFull;
    }

    function _lower(Fix memory fx, Fold memory o, uint256 overT) internal pure returns (int256 lo) {
        (lo,) = BucketBoundsLib.composeMassCapBounds(
            o.full.accruedLo, o.full.accruedHi, o.full.accGainOvershoot, o.accLoT, o.accHiT, overT, 0,
            o.full.capPoolMin, o.full.capPoolMax, fx.b.memberCount, 0.05e18, true, fx.b.totalBuyerCollateral,
            fx.b.totalPoolBacking
        );
    }

    function test_dbg_overshootShift() public {
        uint256 applied;
        uint256 changed;
        uint256 maxBpsX100;
        uint256 sumBpsX100;
        uint256 maxClosedPct;
        for (uint256 s = 0; s < 3000; s++) {
            Fix memory fx = _mkFix(s);
            Fold memory o = _fold(fx);
            if (!o.applied) continue;
            applied++;
            SwapFormulas.DualResult memory far = _dual(fx, o.a.rcLo, o.a.rcHi, o.a.fcLo, o.a.fcHi);
            uint256 oldT = _oldOver(o.full.accGainOvershoot, far.accGainOvershoot, o.a.m, fx.b.lpNotional);
            int256 loNew = _lower(fx, o, o.accOverT);
            int256 loOld = _lower(fx, o, oldT);
            if (loNew == loOld) continue;
            changed++;
            uint256 d = uint256(loNew - loOld);
            uint256 bps = d * 1_000_000 / fx.b.lpNotional;
            sumBpsX100 += bps;
            if (bps > maxBpsX100) maxBpsX100 = bps;
            int256 truth;
            for (uint256 i = 0; i < fx.members.length; i++) {
                truth += _val(fx, fx.members[i], true);
            }
            if (truth > loOld) {
                uint256 pct = d * 100 / uint256(truth - loOld);
                if (pct > maxClosedPct) maxClosedPct = pct;
            }
        }
        emit log_named_uint("cohorts with the mass cap applied", applied);
        emit log_named_uint("  of which the accrued lower moved", changed);
        emit log_named_decimal_uint("  mean rise, bps of bucket notional", changed == 0 ? 0 : sumBpsX100 / changed, 2);
        emit log_named_decimal_uint("  max rise, bps of bucket notional", maxBpsX100, 2);
        emit log_named_uint("  max share of the gap to the true sum closed, %", maxClosedPct);
    }
}
