// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Differential proof that SwapFormulas.calculateBucketPnLCornerRange (the hoisted,
///         one-delegatecall corner enumeration wired into BucketBoundsLib.memberPnlRange) is
///         BYTE-IDENTICAL to the former per-corner loop: value each box corner through the audited
///         calculateBucketUnrealizedPnL on a synthetic single-profile bucket (the exact construction
///         the old _cornerPnL used) and take the extremes. Exact int256 equality, every regime.
contract BucketCornerRange is Test {
    uint256 constant INITIAL_INDEX = 1e27;
    uint256 constant RAY = 1e27;

    // ── Reference: the ORIGINAL per-corner enumeration (verbatim old _cornerPnL + memberPnlRange) ──

    function _refCorner(
        uint256 n,
        int256 rate,
        uint256 index,
        uint256 fee, // merged member (utilFee + riskPremium) sum
        uint256 entryTime,
        SwapFormulas.CornerRangeParams memory p
    ) internal pure returns (int256) {
        Types.Bucket memory syn;
        syn.lpNotional = n;
        syn.weightedLpRate = rate * int256(n);
        syn.weightedEntryTime = entryTime * n;
        syn.weightedInverseIndex = index == 0 ? 0 : Math.mulDiv(n, INITIAL_INDEX, index);
        // Mirror production: the arithmetic moment is maintained for SpotRate markets only, the
        // log moment for SpotCompound only (via the same shared helper production uses).
        if (p.convention == Types.RateConvention.SpotRate) syn.weightedEntryIndex = n * index;
        if (p.convention == Types.RateConvention.SpotCompoundRate && index > 0) {
            syn.weightedLnIndex = SwapFormulas.lnIndexMoment(n, index);
        }
        // Valuation consumes utilFee/riskPremium only through their sum, so the merged fee axis
        // loads entirely onto weightedUtilFee (weightedRiskPremium stays 0).
        syn.weightedUtilFee = fee * n;
        syn.weightedFeeTime = fee * n * entryTime;
        int256 baseRate = rate; // the box corner IS the base rate for both sides now (fees separate)
        uint256 absRate = baseRate < 0 ? uint256(-baseRate) : uint256(baseRate);
        syn.weightedRateSq = Math.mulDiv(n, absRate * absRate, 1e18);
        syn.weightedRateTime = baseRate * int256(n * entryTime);
        syn.weightedTimeSq = n * (entryTime * entryTime);
        syn.totalBuyerCollateral = uint256(type(int256).max);
        syn.totalPoolBacking = uint256(type(int256).max);
        return SwapFormulas.calculateBucketUnrealizedPnL(
            syn, p.swapTerm, p.rateType, p.projectedRate, p.oracleIndex, 0, p.convention, p.accruedOnly, p.compoundAccruedBase, p.currentTime
        );
    }

    function _refRange(SwapFormulas.CornerRangeParams memory p) internal pure returns (int256 lo, int256 hi) {
        lo = type(int256).max;
        hi = type(int256).min;
        int256[2] memory rs = [p.rLo, p.rHi];
        uint256[2] memory is_ = [p.iLo, p.iHi];
        uint256[2] memory fs = [p.fLo, p.fHi];
        // Entry-time corner set mirrors SwapFormulas._entryTimeCorners: {tLo, tHi} plus the
        // maturity-kink point when the box straddles it (the reference = the monolith evaluated
        // at each point of the same set).
        uint256[3] memory ts;
        ts[0] = p.tLo;
        uint256 nt = 1;
        if (p.tHi > p.tLo) {
            ts[1] = p.tHi;
            nt = 2;
            if (p.currentTime > p.swapTerm) {
                uint256 tK = p.currentTime - p.swapTerm;
                if (p.tLo < tK && tK < p.tHi) {
                    ts[2] = tK;
                    nt = 3;
                }
            }
        }
        // Corner counts as a memory quad, not four stack scalars — via-IR's stack allocator is at
        // its limit in this body (test-only reference; the extra MLOADs are irrelevant).
        uint256[4] memory nn = [p.rLo == p.rHi ? 1 : 2, p.iLo == p.iHi ? 1 : 2, p.fLo == p.fHi ? 1 : 2, nt];
        for (uint256 a = 0; a < nn[0]; a++) {
            for (uint256 b = 0; b < nn[1]; b++) {
                for (uint256 c = 0; c < nn[2]; c++) {
                    for (uint256 g = 0; g < nn[3]; g++) {
                        int256 v = _refCorner(p.notional, rs[a], is_[b], fs[c], ts[g], p);
                        if (v < lo) lo = v;
                        if (v > hi) hi = v;
                    }
                }
            }
        }
    }

    /// @dev Test-side mirror of SwapFormulas._negFoldEscapeCover — the differential pins the
    ///      production range to (raw corner extremes ± this exact cover): bit-identical (cover 0)
    ///      whenever the folded floor is non-negative, and widened by exactly the two-term
    ///      quadratic cover (span-keyed bump + floor-magnitude-keyed dip) below it.
    function _escapeCover(SwapFormulas.CornerRangeParams memory p) internal pure returns (int256) {
        if (!p.compoundAccruedBase) return 0;
        int256 foldLo = p.rLo; // base box directly now (no swapRate→base reconstruction)
        if (foldLo >= 0) return 0;
        int256 foldHi = p.rHi;
        uint256 ySpan = Math.mulDiv(uint256(foldHi - foldLo), p.swapTerm, 365 days, Math.Rounding.Ceil);
        uint256 yLo = Math.mulDiv(uint256(-foldLo), p.swapTerm, 365 days, Math.Rounding.Ceil);
        uint256 q = Math.mulDiv(ySpan, ySpan, 1e18, Math.Rounding.Ceil)
            + Math.mulDiv(yLo, yLo, 1e18, Math.Rounding.Ceil);
        return int256(Math.mulDiv(p.notional, q, 4e18, Math.Rounding.Ceil));
    }

    function _assertEquiv(SwapFormulas.CornerRangeParams memory p) internal {
        (int256 refLo, int256 refHi) = _refRange(p);
        (int256 newLo, int256 newHi,) = SwapFormulas.calculateBucketPnLCornerRange(p);
        int256 cover = _escapeCover(p);
        assertEq(newLo, refLo - cover, "pnlLo mismatch (incl escape cover)");
        assertEq(newHi, refHi + cover, "pnlHi mismatch (incl escape cover)");
    }

    // ── Fuzz: bounded to oracle-admissible ranges so neither path reverts on overflow ──

    function testFuzz_equiv(uint256 seed) public {
        // Derive well-bounded box extremes + context from the seed.
        uint256 n = 1e6 + (seed % 1_000_000_000e6); // 1 .. ~1e9 tokens (6-dec)

        int256 rBase = int256(seed % 1e18) - 0.4e18; // -40% .. +60%
        int256 rSpread = int256((seed >> 8) % 0.2e18); // up to +20%
        int256 rLo = rBase;
        int256 rHi = ((seed >> 3) & 1) == 0 ? rBase : rBase + rSpread;

        uint256 iBase = RAY + ((seed >> 16) % (2 * RAY)); // 1x .. 3x growth
        uint256 iSpread = (seed >> 24) % (RAY / 2);
        uint256 iLo = iBase;
        uint256 iHi = ((seed >> 4) & 1) == 0 ? iBase : iBase + iSpread;

        // Merged fee axis: fLo/fHi carry member (utilFee + riskPremium) SUMS — the former
        // independent fee and premium ranges folded, preserving the sum distribution.
        uint256 fBase = ((seed >> 32) % 0.05e18) + ((seed >> 48) % 0.03e18); // 0 .. 8%
        uint256 fLo = fBase;
        uint256 fHi = fBase + (((seed >> 5) & 1) == 0 ? 0 : (seed >> 40) % 0.02e18)
            + (((seed >> 6) & 1) == 0 ? 0 : (seed >> 56) % 0.01e18);

        uint32 swapTerm = uint32(3600 + (seed % (365 days)));
        uint256 currentTime = 2_000_000_000 + (seed % 400 days);
        // entry-time box within [currentTime - 2*term, currentTime) so elapsed is well-defined. Elapsed
        // stays > 0: a zero-elapsed corner prices its index growth over 1s, which the monolith skips
        // (a real bucket at elapsed 0 has no growth) — pinned in BucketCornerZeroElapsed.t.sol.
        uint256 span = uint256(swapTerm) * 2;
        uint256 tHi = currentTime - 1 - (seed % (span / 2));
        uint256 tLo = ((seed >> 7) & 1) == 0 ? tHi : (tHi > (seed % (span / 2 + 1)) ? tHi - (seed % (span / 2 + 1)) : 0);
        if (tLo > tHi) (tLo, tHi) = (tHi, tLo);

        Types.RateType rt = ((seed >> 1) & 1) == 0 ? Types.RateType.BUY_FIXED : Types.RateType.BUY_FLOATING;
        Types.RateConvention conv = Types.RateConvention(uint8((seed >> 9) % 3));
        bool accruedOnly = ((seed >> 2) & 1) == 0;
        bool compound = accruedOnly && ((seed >> 10) & 1) == 0;

        int256 projected = accruedOnly ? int256(0) : (int256((seed >> 11) % 0.3e18)); // 0..30% projected

        SwapFormulas.CornerRangeParams memory p = SwapFormulas.CornerRangeParams({
            notional: n,
            rLo: rLo < rHi ? rLo : rHi,
            rHi: rLo < rHi ? rHi : rLo,
            iLo: iLo,
            iHi: iHi,
            fLo: fLo,
            fHi: fHi,
            // Cap-surplus shift: the dual/single identity must hold with it — mostly small (keeps
            // the fold's cap-bind regime populated), 1-in-4 tail to 100% (large-magnitude twin).
            dLo: ((seed >> 200) & 3) == 0 ? (seed >> 160) % 1e18 : (seed >> 13) % 0.05e18,
            tLo: tLo,
            tHi: tHi,
            swapTerm: swapTerm,
            rateType: rt,
            projectedRate: projected,
            oracleIndex: iHi + ((seed >> 12) % (RAY / 4)), // oracle index >= entry indices
            convention: conv,
            accruedOnly: accruedOnly,
            compoundAccruedBase: compound,
            currentTime: currentTime,
            leverageMultiplier: 3e18
        });

        _assertEquiv(p);
    }

    // ── Targeted regimes (each spread dimension in isolation + the 2-dim combos on the tight path) ──

    function _base() internal pure returns (SwapFormulas.CornerRangeParams memory p) {
        p = SwapFormulas.CornerRangeParams({
            notional: 1_000_000e6,
            rLo: 0.05e18, rHi: 0.05e18,
            iLo: 12e26, iHi: 12e26, // 1.2x
            fLo: 0.012e18, fHi: 0.012e18, // merged (utilFee + riskPremium) sum: 1% fee + 0.2% premium
            dLo: 0,
            tLo: 2_000_000_000, tHi: 2_000_000_000,
            swapTerm: 90 days,
            rateType: Types.RateType.BUY_FIXED,
            projectedRate: 0.05e18,
            oracleIndex: 15e26,
            convention: Types.RateConvention.Cumulative,
            accruedOnly: false,
            compoundAccruedBase: false,
            currentTime: 2_000_000_000 + 30 days,
            leverageMultiplier: 3e18
        });
    }

    function test_homogeneous() public {
        _assertEquiv(_base());
    }

    function test_rateOnlySpread() public {
        SwapFormulas.CornerRangeParams memory p = _base();
        p.rHi = 0.09e18;
        _assertEquiv(p);
    }

    function test_indexOnlySpread() public {
        SwapFormulas.CornerRangeParams memory p = _base();
        p.iHi = 18e26;
        _assertEquiv(p);
    }

    function test_rateAndIndexSpread_fixed() public {
        SwapFormulas.CornerRangeParams memory p = _base();
        p.rHi = 0.09e18;
        p.iHi = 18e26;
        _assertEquiv(p);
    }

    function test_rateAndIndexSpread_floating() public {
        SwapFormulas.CornerRangeParams memory p = _base();
        p.rateType = Types.RateType.BUY_FLOATING;
        p.rHi = 0.09e18;
        p.iHi = 18e26;
        _assertEquiv(p);
    }

    function test_rateAndFeeSpread_floating() public {
        SwapFormulas.CornerRangeParams memory p = _base();
        p.rateType = Types.RateType.BUY_FLOATING;
        p.rHi = 0.09e18;
        p.fHi = 0.03e18;
        _assertEquiv(p);
    }

    function test_accruedOnly_compound() public {
        SwapFormulas.CornerRangeParams memory p = _base();
        p.accruedOnly = true;
        p.compoundAccruedBase = true;
        p.projectedRate = 0;
        p.rHi = 0.09e18;
        _assertEquiv(p);
    }

    function test_negativeRate_spotConvention() public {
        SwapFormulas.CornerRangeParams memory p = _base();
        p.convention = Types.RateConvention.SpotRate;
        p.rLo = -0.05e18;
        p.rHi = 0.05e18;
        _assertEquiv(p);
    }

    /// Maturity-straddling entry-time box: tLo < now − term < tHi, so the corner set gains the
    /// interior kink point (3 entry-time evaluations on both sides of the differential).
    function test_maturityStraddle_entryTimeSpread() public {
        SwapFormulas.CornerRangeParams memory p = _base();
        p.currentTime = 2_000_000_000 + 100 days; // 10 days past tLo's maturity (90d term)
        p.tLo = 2_000_000_000; // elapsed 100d > term (saturated side)
        p.tHi = 2_000_000_000 + 20 days; // elapsed 80d < term (active side)
        p.accruedOnly = true;
        p.projectedRate = 0;
        _assertEquiv(p);
        p.accruedOnly = false;
        p.projectedRate = 0.05e18;
        _assertEquiv(p);
    }

    /// A box whose index corner is the live index has no growth to carry, so its zero-elapsed
    /// corner matches the monolith's zero-elapsed skip exactly. Deriving it anyway would return
    /// the average-index reconstruction's rounding residual (negative growth, a few token atoms at
    /// this index and notional) instead of 0.
    function test_zeroElapsed_liveIndexCorner_matchesMonolith() public {
        uint256 liveIdx = 1_050_000_000_123_456_789_012_345_678;
        for (uint256 conv = 0; conv < 3; conv++) {
            for (uint256 rt = 0; rt < 2; rt++) {
                SwapFormulas.CornerRangeParams memory p = _base();
                p.convention = Types.RateConvention(uint8(conv));
                p.rateType = Types.RateType(uint8(rt));
                p.rHi = 0.09e18;
                p.iLo = liveIdx;
                p.iHi = liveIdx;
                p.oracleIndex = liveIdx;
                p.tHi = p.currentTime;
                // Whole box in the valuation block, then a box with an older member at the same index.
                p.tLo = p.currentTime;
                _assertEquiv(p);
                _assertDualEquiv(p, false, 0.05e18);
                p.tLo = p.currentTime - 10 days;
                _assertEquiv(p);
                _assertDualEquiv(p, true, 0.05e18);
            }
        }
    }

    // ── Dual-range equivalence: calculateBucketPnLDualRange == two single calls (accrued + fair) ──

    /// @dev Assert the one-pass dual range equals the accrued-context and fair-context single ranges it
    ///      fuses. `base` supplies the shared boxes/context; accruedCompound and fairProjectedRate are the
    ///      only per-mark differences.
    function _assertDualEquiv(
        SwapFormulas.CornerRangeParams memory base,
        bool accruedCompound,
        int256 fairProjectedRate
    ) internal {
        _assertDualEquiv(base, accruedCompound, fairProjectedRate, 3e18);
    }

    function _assertDualEquiv(
        SwapFormulas.CornerRangeParams memory base,
        bool accruedCompound,
        int256 fairProjectedRate,
        uint256 leverage
    ) internal {
        // Accrued single context.
        SwapFormulas.CornerRangeParams memory acc = base;
        acc.accruedOnly = true;
        acc.projectedRate = 0;
        acc.compoundAccruedBase = accruedCompound;
        acc.leverageMultiplier = leverage;
        (int256 refAccLo, int256 refAccHi, uint256 refAccOver) = SwapFormulas.calculateBucketPnLCornerRange(acc);

        // Fair single context.
        SwapFormulas.CornerRangeParams memory fair = base;
        fair.accruedOnly = false;
        fair.projectedRate = fairProjectedRate;
        fair.compoundAccruedBase = false;
        fair.leverageMultiplier = leverage;
        (int256 refFairLo, int256 refFairHi, uint256 refFairOver) = SwapFormulas.calculateBucketPnLCornerRange(fair);

        SwapFormulas.DualCornerParams memory dp = SwapFormulas.DualCornerParams({
            notional: base.notional,
            rLo: base.rLo, rHi: base.rHi,
            iLo: base.iLo, iHi: base.iHi,
            fLo: base.fLo, fHi: base.fHi,
            dLo: base.dLo,
            tLo: base.tLo, tHi: base.tHi,
            swapTerm: base.swapTerm,
            rateType: base.rateType,
            oracleIndex: base.oracleIndex,
            convention: base.convention,
            currentTime: base.currentTime,
            leverageMultiplier: leverage,
            liquidationIncentive: 0,
            accruedCompound: accruedCompound,
            fairProjectedRate: fairProjectedRate
        });
        SwapFormulas.DualResult memory r = SwapFormulas.calculateBucketPnLDualRange(dp);

        assertEq(r.accruedLo, refAccLo, "dual accruedLo mismatch");
        assertEq(r.accruedHi, refAccHi, "dual accruedHi mismatch");
        assertEq(r.fairLo, refFairLo, "dual fairLo mismatch");
        assertEq(r.fairHi, refFairHi, "dual fairHi mismatch");

        // Coupled gain overshoots == the single-mark enumeration's (same capAt/cover computation).
        assertEq(r.accGainOvershoot, refAccOver, "dual accGainOvershoot mismatch");
        assertEq(r.fairGainOvershoot, refFairOver, "dual fairGainOvershoot mismatch");

        // Folded caps == the standalone _boxMinCaps formula (via _baseBox / _absRange).
        (uint256 refBuyer, uint256 refPoolMin, uint256 refPoolMax) = _refCaps(base, leverage);
        assertEq(r.capBuyerMin, refBuyer, "dual capBuyerMin mismatch");
        assertEq(r.capPoolMin, refPoolMin, "dual capPoolMin mismatch");
        assertEq(r.capPoolMax, refPoolMax, "dual capPoolMax mismatch");
    }

    function _refCaps(
        SwapFormulas.CornerRangeParams memory base,
        uint256 leverage
    ) internal pure returns (uint256 refBuyer, uint256 refPoolMin, uint256 refPoolMax) {
        // Base box is read straight off rLo/rHi for both sides now (fees carried separately).
        int256 bLo = base.rLo;
        int256 bHi = base.rHi;
        uint256 aAbs = bLo < 0 ? uint256(-bLo) : uint256(bLo);
        uint256 bAbs = bHi < 0 ? uint256(-bHi) : uint256(bHi);
        uint256 bAbsHi = aAbs > bAbs ? aAbs : bAbs;
        uint256 bAbsLo = (bLo <= 0 && bHi >= 0) ? 0 : (aAbs < bAbs ? aAbs : bAbs);
        // base.fLo is the merged (utilFee + riskPremium) box min, shifted by the box-min cap
        // surplus (the pair-level collateral basis); the premium arg is 0.
        refBuyer = SwapFormulas.calculateBuyerCollateral(
            base.notional, int256(bAbsLo), base.fLo + base.dLo, 0, base.swapTerm, leverage
        );
        refPoolMin = SwapFormulas.calculateLPCollateral(base.notional, int256(bAbsLo), base.swapTerm, leverage);
        refPoolMax = SwapFormulas.calculateLPCollateral(base.notional, int256(bAbsHi), base.swapTerm, leverage);
    }

    function testFuzz_dualEquiv(uint256 seed) public {
        // Reuse the same well-bounded box/context derivation as testFuzz_equiv, then split into the two
        // marks the dual pass fuses.
        uint256 n = 1e6 + (seed % 1_000_000_000e6);

        int256 rBase = int256(seed % 1e18) - 0.4e18;
        int256 rLo = rBase;
        int256 rHi = ((seed >> 3) & 1) == 0 ? rBase : rBase + int256((seed >> 8) % 0.2e18);

        uint256 iBase = RAY + ((seed >> 16) % (2 * RAY));
        uint256 iLo = iBase;
        uint256 iHi = ((seed >> 4) & 1) == 0 ? iBase : iBase + ((seed >> 24) % (RAY / 2));

        // Merged fee axis: former fee and premium ranges folded into one (utilFee + riskPremium) sum box.
        uint256 fBase = ((seed >> 32) % 0.05e18) + ((seed >> 48) % 0.03e18);
        uint256 fLo = fBase;
        uint256 fHi = fBase + (((seed >> 5) & 1) == 0 ? 0 : (seed >> 40) % 0.02e18)
            + (((seed >> 6) & 1) == 0 ? 0 : (seed >> 56) % 0.01e18);

        uint32 swapTerm = uint32(3600 + (seed % (365 days)));
        uint256 currentTime = 2_000_000_000 + (seed % 400 days);
        uint256 span = uint256(swapTerm) * 2;
        uint256 tHi = currentTime - (seed % (span / 2 + 1));
        uint256 tLo = ((seed >> 7) & 1) == 0 ? tHi : (tHi > (seed % (span / 2 + 1)) ? tHi - (seed % (span / 2 + 1)) : 0);
        if (tLo > tHi) (tLo, tHi) = (tHi, tLo);

        Types.RateType rt = ((seed >> 1) & 1) == 0 ? Types.RateType.BUY_FIXED : Types.RateType.BUY_FLOATING;
        Types.RateConvention conv = Types.RateConvention(uint8((seed >> 9) % 3));
        bool accruedCompound = ((seed >> 10) & 1) == 0;
        int256 fairProjected = int256((seed >> 11) % 0.3e18);
        uint256 leverage = 1e18 + ((seed >> 13) % 9e18); // 1x .. 10x

        SwapFormulas.CornerRangeParams memory base = SwapFormulas.CornerRangeParams({
            notional: n,
            rLo: rLo < rHi ? rLo : rHi,
            rHi: rLo < rHi ? rHi : rLo,
            iLo: iLo, iHi: iHi,
            fLo: fLo, fHi: fHi,
            // Cap-surplus shift rides both marks' cap evaluations — same bimodal envelope as the
            // single-path fuzz (small keeps the bind regime populated; the tail covers a large twin).
            dLo: ((seed >> 202) & 3) == 0 ? (seed >> 162) % 1e18 : (seed >> 14) % 0.05e18,
            tLo: tLo, tHi: tHi,
            swapTerm: swapTerm,
            rateType: rt,
            projectedRate: 0, // overwritten per mark
            oracleIndex: iHi + ((seed >> 12) % (RAY / 4)),
            convention: conv,
            accruedOnly: false, // overwritten per mark
            compoundAccruedBase: false, // overwritten per mark
            currentTime: currentTime,
            leverageMultiplier: leverage
        });

        _assertDualEquiv(base, accruedCompound, fairProjected, leverage);
    }

    function test_dual_rateAndIndexSpread_fixed_compound() public {
        SwapFormulas.CornerRangeParams memory p = _base();
        p.rHi = 0.09e18;
        p.iHi = 18e26;
        _assertDualEquiv(p, true, 0.06e18);
    }

    function test_dual_floating_feeSpread() public {
        SwapFormulas.CornerRangeParams memory p = _base();
        p.rateType = Types.RateType.BUY_FLOATING;
        p.rHi = 0.09e18;
        p.fHi = 0.03e18;
        _assertDualEquiv(p, false, 0.05e18);
    }

    // ── The negative-synthetic-base boundary (compound accrued, Cumulative BUY_FIXED) ──

    uint256 internal constant TERM_NB = 90 days;
    uint256 internal constant T_NB = 2_000_000_000;
    int256 internal constant DUST_NB = 256;

    /// @notice Fuzzes the regime the corner-extremality lemma EXCLUDES analytically: a NEGATIVE
    ///         base floor on the compound accrued leg. Under base-banding the rate box holds
    ///         member base rates directly, so rLo < 0 means a negative member base — E512 bars
    ///         real Cumulative members from it; the box is sampled defensively. There the compound
    ///         accrued leg is convex in entry time (interior dip below the raw corner bracket) and
    ///         concave in the rate where it crosses zero (interior bump above it) — both
    ///         quadratically bounded, and the sampled floor stays far from the compound seam
    ///         (see _negFoldEscapeCover's LIMIT note). Production widens the accrued range by
    ///         _negFoldEscapeCover (notional*ySpan^2/4: ln(1+y)^2/8 per axis, doubled for the
    ///         multi-axis pad; 0 outside the crossing regime), so this asserts strict interior
    ///         CONTAINMENT to rounding dust — the cover must dominate every escape the grid can
    ///         realize. Derivation: scripts/verify_entry_time_monotonicity.py;
    ///         the raw (uncovered) dip witness: BucketCornerPremise.
    /// forge-config: default.fuzz.runs = 20000
    function testFuzz_negativeSyntheticBase_escapeBounded(uint256 seed) public pure {
        uint256 h = uint256(keccak256(abi.encode(seed)));
        uint256 n = 1e9 + (h % 1e13);

        // Box base floor forced NEGATIVE (rLo in [-3%, -1 wei]) so the cover is engaged on every
        // sample; the ceiling may cross zero (the concave-bump regime) or stay negative. The merged
        // fee box (member utilFee + riskPremium sums) rides its own axis and never folds into the rate.
        uint256 fLo = ((h >> 8) % 0.01e18) + ((h >> 16) % 0.005e18);
        int256 rLo = -int256(1 + ((h >> 24) % 0.03e18));
        uint256 fHi = fLo + ((h >> 32) % 0.03e18) + ((h >> 40) % 0.005e18);
        int256 rHi = rLo + int256((h >> 48) % 0.05e18); // span up to 5% — crosses zero on most draws

        // Active side only (elapsed in [1, term-1]) — the compound regime under test.
        uint256 e1 = 1 + ((h >> 64) % (TERM_NB - 1));
        uint256 e2 = 1 + ((h >> 96) % (TERM_NB - 1));
        (uint256 elLo, uint256 elHi) = e1 < e2 ? (e1, e2) : (e2, e1);

        SwapFormulas.CornerRangeParams memory p = SwapFormulas.CornerRangeParams({
            notional: n,
            rLo: rLo,
            rHi: rHi,
            iLo: RAY,
            iHi: RAY,
            fLo: fLo,
            fHi: fHi,
            dLo: 0,
            tLo: T_NB - elHi,
            tHi: T_NB - elLo,
            swapTerm: uint32(TERM_NB),
            rateType: Types.RateType.BUY_FIXED,
            projectedRate: 0,
            oracleIndex: RAY + ((h >> 128) % (RAY / 10)),
            convention: Types.RateConvention.Cumulative,
            accruedOnly: true,
            compoundAccruedBase: true,
            currentTime: T_NB,
            leverageMultiplier: 3e18
        });
        (int256 lo, int256 hi,) = SwapFormulas.calculateBucketPnLCornerRange(p);

        // Dense interior grid over (rate, merged fee sum, entry time). Includes the synthetic
        // combos (low rate x high fees) the per-member E512 gate never produces. The production
        // range already carries _negFoldEscapeCover, so containment is dust-strict here.
        for (uint256 gi = 0; gi <= 3; gi++) {
            for (uint256 gj = 0; gj <= 3; gj++) {
                for (uint256 gk = 0; gk <= 2; gk++) {
                    int256 v = _refCorner(
                        n,
                        rLo + (rHi - rLo) * int256(gi) / 3,
                        RAY,
                        fLo + (fHi - fLo) * gj / 3,
                        p.tLo + (p.tHi - p.tLo) * gk / 2,
                        p
                    );
                    assertLe(v, hi + DUST_NB, "interior above covered corner-max");
                    assertGe(v, lo - DUST_NB, "interior below covered corner-min");
                }
            }
        }
    }
}
