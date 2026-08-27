// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title BucketCapCouplingPremise
/// @notice Guards premise P2′ — the buyer half of the assumption BucketBoundsHalmos does NOT prove:
///         the rate/fee-coupled gain overshoot (SwapFormulas._foldOvershoot) bounds every real
///         member's escape past its OWN buyer-collateral cap,
///             enumOvershoot ≥ (v(profile) − calculateBuyerCollateral(n, r, f, p, ...))⁺,
///         for every profile inside the box. The soundness chain the fuzz carries:
///         (1) at fixed (i, t) corners, PnL and capAt are both linear in (f, p), so
///             (PnL − capAt) is convex in (f, p) → fee-corner-attained;
///         (2) across the rate axis, the straight-line legs are linear and capAt is
///             piecewise-linear with kinks only at ±MIN_RATE (injected as evaluation points), so
///             (PnL − capAt) is attained on the rate evaluation set — except the compound accrued
///             leg (Cumulative BUY_FIXED), which is CONCAVE in the folded rate: there the fold
///             adds the quadratic concavity pad (rLo ≥ 0) or bails to the box-min cap + escape
///             cover (rLo < 0, synthetic-only regime);
///         (3) the attainment argument is real-arithmetic — the integer-quantization pad (added
///             in both fold regimes) covers the cap's double-ceil (~notional/leverage atoms) and
///             the legs' floor wobble;
///         (4) at fixed (r, f, p) the valuation is within the (i, t) corner values (premise P1 —
///             BucketCornerPremise).
///         BucketCornerPremise holds fees at constants, so it does NOT carry legs (1)-(3) — this
///         file exists to cover the fee and rate dimensions of the cap coupling. It also pins the
///         one-directional regression: the coupled overshoot is never wider than the old
///         cross-paired (pnlHi − capBuyerMin)⁺ composition beyond the fold's pads, and a pinned
///         negative-fold witness shows the bail path's _negFoldEscapeCover dominating the compound
///         interior excursion.
contract BucketCapCouplingPremise is Test {
    uint256 internal constant RAY = 1e27;
    uint32 internal constant TERM = 30 days;
    uint256 internal constant T0 = 1_800_036_000;
    int256 internal constant DUST = 256; // integer-division rounding at interior samples + cap ceils

    /// Single-profile (uncapped) bucket valuation with the profile's OWN fee/premium — the
    /// generalization of BucketCornerPremise._val from constant to boxed fees.
    function _val(
        uint256 n,
        int256 rate,
        uint256 index,
        uint256 fee,
        uint256 prem,
        uint256 entryTime,
        Types.RateType rt,
        Types.RateConvention cv,
        bool accrued,
        int256 proj,
        uint256 oracle,
        uint256 nowTs
    ) internal pure returns (int256) {
        bool compound = accrued && cv == Types.RateConvention.Cumulative && rt == Types.RateType.BUY_FIXED;
        Types.Bucket memory b;
        b.lpNotional = n;
        b.weightedLpRate = rate * SwapFormulas.safeCast(n);
        b.weightedEntryTime = entryTime * n;
        b.weightedInverseIndex = index == 0 ? 0 : Math.mulDiv(n, RAY, index);
        b.weightedEntryIndex = n * index; // arithmetic moment (read for SpotRate only)
        b.weightedLnIndex = index == 0 ? int256(0) : SwapFormulas.lnIndexMoment(n, index);
        b.weightedUtilFee = n * fee;
        b.weightedRiskPremium = n * prem;
        b.weightedFeeTime = n * (fee + prem) * entryTime;
        b.totalBuyerCollateral = uint256(type(int256).max);
        b.totalPoolBacking = uint256(type(int256).max);
        return SwapFormulas.calculateBucketUnrealizedPnL(
            b, TERM, rt, accrued ? int256(0) : proj, oracle, 0, cv, accrued, compound, nowTs
        );
    }

    function _pos(int256 x) internal pure returns (uint256) {
        return x > 0 ? uint256(x) : 0;
    }

    /// Member's own buyer cap at its own profile coordinates — the right-hand side of P2′.
    function _ownCap(uint256 n, int256 rate, uint256 fee, uint256 prem, uint256 lev) internal pure returns (uint256) {
        uint256 absR = rate < 0 ? uint256(-rate) : uint256(rate);
        return SwapFormulas.calculateBuyerCollateral(n, SwapFormulas.safeCast(absR), fee, prem, TERM, lev);
    }

    /// @notice The cap's fee/premium SUM-SYMMETRY: calculateBuyerCollateral(f + p, 0) is bit-equal
    ///         to calculateBuyerCollateral(f, p) — it folds the pair into collateralRate before its
    ///         first division. Every box-level caller now passes (mergedSum, 0) on the fee arg
    ///         (Types.Bucket carries one fee-sum axis), so this is the property that makes the
    ///         merged coordinate equal the per-swap entry-time cap; carried explicitly since no
    ///         split parameterization remains in the box machinery to differential against.
    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_buyerCapSumSymmetry(uint256 n, int256 rate, uint256 f, uint256 p, uint256 term, uint256 lev)
        public
        pure
    {
        n = bound(n, 1, 1e30);
        rate = bound(rate, -1e27, 1e27); // MAX_RATE_WAD span
        f = bound(f, 0, 1e27);
        p = bound(p, 0, 1e27);
        term = bound(term, 1 hours, 730 days);
        lev = bound(lev, 1e18, 12e18); // Utils.MAX_LEVERAGE
        assertEq(
            SwapFormulas.calculateBuyerCollateral(n, rate, f + p, 0, term, lev),
            SwapFormulas.calculateBuyerCollateral(n, rate, f, p, term, lev),
            "merged-sum cap must equal the split-pair cap"
        );
    }

    struct Box {
        uint256 n;
        int256 rLo;
        int256 rHi;
        uint256 iLo;
        uint256 iHi;
        uint256 fLo;
        uint256 fHi;
        uint256 pLo;
        uint256 pHi;
        uint256 tLo;
        uint256 tHi;
        uint256 oracle;
        uint256 nowTs;
        uint256 lev;
        // Box-min cap surplus. Members' own surpluses are >= this, and a LARGER own surplus only
        // raises the member's cap (shrinks its escape) — so the premise is asserted at the worst
        // case: every grid member carries exactly the box min.
        uint256 dLo;
        int256 proj;
        Types.RateType rt;
        Types.RateConvention cv;
    }

    function _mkBox(uint256 seed) internal pure returns (Box memory bx) {
        uint256 h = uint256(keccak256(abi.encode(seed)));
        bx.rt = (h & 1) == 0 ? Types.RateType.BUY_FIXED : Types.RateType.BUY_FLOATING;
        uint256 c = (h >> 1) % 3;
        bx.cv = c == 0
            ? Types.RateConvention.Cumulative
            : (c == 1 ? Types.RateConvention.SpotRate : Types.RateConvention.SpotCompoundRate);
        bx.n = 1e6 + (h % 1e13);
        bx.lev = 1e18 + ((h >> 140) % 11e18); // 1x .. 12x

        // FEE/PREMIUM SPREAD IS MANDATORY — the dimension under test.
        bx.fLo = (h >> 8) % 0.02e18;
        bx.fHi = bx.fLo + 0.001e18 + ((h >> 24) % 0.03e18);
        bx.pLo = (h >> 40) % 0.01e18;
        bx.pHi = bx.pLo + ((h >> 56) % 0.01e18);

        // Cumulative floor: base ≥ fee-box max + 0.1% keeps the compound base non-negative — the
        // monotonicity lemma's precondition (the crossing regime is covered by the pinned
        // negative-fold witness below, where the escape cover is load-bearing). Spot conventions
        // never compound the accrued base, so their box may go negative / straddle zero.
        int256 rBase = bx.cv == Types.RateConvention.Cumulative
            ? int256(0.001e18 + bx.fHi + bx.pHi) + int256((h >> 64) % uint256(0.4e18))
            : -0.2e18 + int256((h >> 64) % uint256(0.6e18));
        bx.rLo = rBase;
        bx.rHi = rBase + int256((h >> 80) % uint256(0.1e18));

        // valuation near maturity half the time; past it (kink-straddle capable) the other half.
        bx.nowTs = ((h >> 4) & 1) == 0
            ? T0 + TERM - (uint256(keccak256(abi.encode(seed, "now"))) % (uint256(TERM) / 12))
            : T0 + TERM + (uint256(keccak256(abi.encode(seed, "now"))) % (uint256(TERM) / 3));
        bx.tLo = T0 + (uint256(keccak256(abi.encode(seed, "tlo"))) % (uint256(TERM) / 2));
        bx.tHi = bx.tLo + (uint256(keccak256(abi.encode(seed, "thi"))) % (uint256(TERM) / 2));
        if (bx.tHi >= bx.nowTs) bx.tHi = bx.nowTs - 1;
        if (bx.tLo > bx.tHi) bx.tLo = bx.tHi;

        bx.iLo = RAY + (uint256(keccak256(abi.encode(seed, "ilo"))) % (RAY / 5));
        bx.iHi = bx.iLo + (uint256(keccak256(abi.encode(seed, "ihi"))) % (RAY / 5));
        bx.oracle = bx.cv == Types.RateConvention.Cumulative
            ? bx.iHi + (uint256(keccak256(abi.encode(seed, "o"))) % RAY)
            : (RAY * 8 / 10 + (h >> 120) % (RAY * 8 / 10));
        bx.proj = int256((h >> 96) % uint256(0.3e18));
        // Paired-quote cap surplus: mostly 0..2% — a large shift un-binds every cap and would
        // trivialize the escape term, so the bind regime must keep the fuzz mass — with a 1-in-4
        // tail to 100% covering the surpluses a large-magnitude Spot twin can size in. The pinned
        // witnesses cover dLo == 0.
        bx.dLo = ((h >> 180) & 3) == 0 ? (h >> 160) % 1e18 : (h >> 160) % 0.02e18;
    }

    function _dual(Box memory bx) internal pure returns (SwapFormulas.DualResult memory) {
        SwapFormulas.DualCornerParams memory dp;
        dp.notional = bx.n;
        dp.rLo = bx.rLo;
        dp.rHi = bx.rHi;
        dp.iLo = bx.iLo;
        dp.iHi = bx.iHi;
        // The enumeration's fee axis carries the merged member-sum (utilFee + riskPremium). This
        // sum-of-extremes fold is a SUPERSET of any box production can store (extremes-of-sums,
        // Utils.addSwapToBucket) — deliberate: the premise proven on the wider box covers every
        // production box inside it.
        dp.fLo = bx.fLo + bx.pLo;
        dp.fHi = bx.fHi + bx.pHi;
        dp.dLo = bx.dLo;
        dp.tLo = bx.tLo;
        dp.tHi = bx.tHi;
        dp.swapTerm = TERM;
        dp.rateType = bx.rt;
        dp.oracleIndex = bx.oracle;
        dp.convention = bx.cv;
        dp.currentTime = bx.nowTs;
        dp.leverageMultiplier = bx.lev;
        dp.liquidationIncentive = 0;
        dp.accruedCompound = bx.cv == Types.RateConvention.Cumulative && bx.rt == Types.RateType.BUY_FIXED;
        dp.fairProjectedRate = bx.proj;
        return SwapFormulas.calculateBucketPnLDualRange(dp);
    }

    /// Rate-axis sample set: a 5-point interior grid plus, when the box straddles a ±MIN_RATE cap
    /// kink, near-kink samples on each side (the kink itself is IN the fold's evaluation set — the
    /// discriminating members sit a half-step off it, where a fold that skipped the injected
    /// points would interpolate across the kink).
    function _rateSamples(Box memory bx) internal pure returns (int256[9] memory rs, uint256 nS) {
        for (uint256 gr = 0; gr <= 4; gr++) {
            rs[nS++] = bx.rLo + (bx.rHi - bx.rLo) * int256(gr) / 4;
        }
        int256 mr = 1e14; // SwapFormulas.MIN_RATE
        for (uint256 k = 0; k < 2; k++) {
            int256 kink = k == 0 ? -mr : mr;
            if (bx.rLo < kink && kink < bx.rHi) {
                int256 lo = kink - mr / 2;
                int256 hi = kink + mr / 2;
                rs[nS++] = lo > bx.rLo ? lo : bx.rLo;
                rs[nS++] = hi < bx.rHi ? hi : bx.rHi;
            }
        }
    }

    /// Interior grid over (rate, fee axis, entry time) at the mid entry index — fee axis moves
    /// utilFee and riskPremium together (the coupling cares about their sum reaching the cap).
    function _assertMark(Box memory bx, bool accrued, uint256 enumOver) internal pure {
        uint256 iMid = (bx.iLo + bx.iHi) / 2;
        (int256[9] memory rsamp, uint256 nS) = _rateSamples(bx);
        for (uint256 gr = 0; gr < nS; gr++) {
            int256 r = rsamp[gr];
            for (uint256 gf = 0; gf <= 3; gf++) {
                uint256 f = bx.fLo + (bx.fHi - bx.fLo) * gf / 3;
                uint256 p = bx.pLo + (bx.pHi - bx.pLo) * gf / 3;
                for (uint256 gt = 0; gt <= 2; gt++) {
                    uint256 t = bx.tLo + (bx.tHi - bx.tLo) * gt / 2;
                    int256 v = _val(bx.n, r, iMid, f, p, t, bx.rt, bx.cv, accrued, bx.proj, bx.oracle, bx.nowTs);
                    // Own cap at the WORST admissible surplus (exactly the box min, see Box.dLo).
                    uint256 esc = _pos(v - SwapFormulas.safeCast(_ownCap(bx.n, r, f + bx.dLo, p, bx.lev)));
                    assertLe(
                        int256(esc),
                        int256(enumOver) + DUST,
                        accrued
                            ? "accrued: member escape above coupled overshoot - P2' unsound"
                            : "fair: member escape above coupled overshoot - P2' unsound"
                    );
                }
            }
        }
    }

    /// Mirror of the fold's uniform soundness pads (SwapFormulas._capQuantPad +
    /// _rateFoldConcavityPad) — the one-directional regression bound allows exactly these on top
    /// of the old cross-paired composition.
    function _foldPads(Box memory bx, bool compound) internal pure returns (int256 pads) {
        pads = int256(Math.mulDiv(bx.n, 1, bx.lev, Math.Rounding.Ceil) + 3);
        if (compound && bx.rLo >= 0 && bx.rHi > bx.rLo) {
            uint256 y = Math.mulDiv(uint256(bx.rHi - bx.rLo), TERM, 31536000, Math.Rounding.Ceil);
            uint256 ySq = Math.mulDiv(y, y, 1e18, Math.Rounding.Ceil);
            pads += int256(Math.mulDiv(bx.n, ySq, 32e18, Math.Rounding.Ceil));
        }
    }

    /// forge-config: default.fuzz.runs = 40000
    function testFuzz_memberEscapeWithinCoupledOvershoot(uint256 seed) public pure {
        Box memory bx = _mkBox(seed);
        SwapFormulas.DualResult memory r = _dual(bx);

        _assertMark(bx, true, r.accGainOvershoot);
        _assertMark(bx, false, r.fairGainOvershoot);

        // One-directional regression: beyond its uniform soundness pads (and wei-scale wobble
        // from the injected kink evaluation points), the coupled overshoot can only TIGHTEN the
        // old cross-paired composition (capAt each evaluation point ≥ capBuyerMin; the bail
        // path's cover enters both sides).
        bool compound = bx.cv == Types.RateConvention.Cumulative && bx.rt == Types.RateType.BUY_FIXED;
        assertLe(
            int256(r.accGainOvershoot),
            int256(_pos(r.accruedHi - SwapFormulas.safeCast(r.capBuyerMin))) + _foldPads(bx, compound) + DUST,
            "accrued: coupled wider than cross-paired + pads"
        );
        assertLe(
            int256(r.fairGainOvershoot),
            int256(_pos(r.fairHi - SwapFormulas.safeCast(r.capBuyerMin))) + _foldPads(bx, false) + DUST,
            "fair: coupled wider than cross-paired + pads"
        );
    }

    /// @notice The regime the fuzz's Cumulative rate floor excludes — negative compound base
    ///         (Cumulative BUY_FIXED accrued), where the valuation is NOT corner-extremal across
    ///         the fee axis (interior bump above the corner bracket, quadratically bounded). This
    ///         is _foldOvershoot's BAIL regime (compound && rLo < 0): the fold reverts to the
    ///         pre-coupling box-min-|base| cap and folds _negFoldEscapeCover into its signed max
    ///         PRE-clamp, so it must dominate every interior escape the grid can realize — the
    ///         analogue of BucketCornerRange.testFuzz_negativeSyntheticBase_escapeBounded at the
    ///         overshoot level. Unreachable member-level in production (E512 bars negative
    ///         Cumulative base); boxes are exercised defensively.
    function test_negFoldCover_dominatesInteriorEscape() public pure {
        Box memory bx;
        bx.n = 1e13;
        bx.rt = Types.RateType.BUY_FIXED;
        bx.cv = Types.RateConvention.Cumulative;
        bx.lev = 2e18;
        bx.fLo = 0.001e18;
        bx.fHi = 0.02e18;
        bx.pLo = 0;
        bx.pHi = 0.005e18;
        bx.rLo = -0.01e18; // negative base fed directly — the crossing regime
        bx.rHi = 0.015e18;
        bx.nowTs = T0 + TERM + 1 days;
        bx.tLo = bx.nowTs - TERM; // straddles the compound seam
        bx.tHi = bx.nowTs - 1;
        bx.iLo = RAY;
        bx.iHi = RAY;
        bx.oracle = RAY;
        bx.proj = 0;
        SwapFormulas.DualResult memory r = _dual(bx);

        // SHAPE: the screen must trip (a passed screen would report zero without ever reaching the
        // bail branch, hollowing everything below).
        int256 capMin = SwapFormulas.safeCast(r.capBuyerMin);
        assertGt(r.accruedHi, capMin, "shape: screen must trip (bail fold must actually run)");

        // Dense fee-axis × entry-time × rate grid (the escape mechanism rides the fee axis where
        // the folded base crosses zero).
        for (uint256 gr = 0; gr <= 4; gr++) {
            int256 rr = bx.rLo + (bx.rHi - bx.rLo) * int256(gr) / 4;
            for (uint256 gf = 0; gf <= 4; gf++) {
                uint256 f = bx.fLo + (bx.fHi - bx.fLo) * gf / 4;
                uint256 p = bx.pLo + (bx.pHi - bx.pLo) * gf / 4;
                for (uint256 gt = 0; gt <= 4; gt++) {
                    uint256 t = bx.tLo + (bx.tHi - bx.tLo) * gt / 4;
                    int256 v = _val(bx.n, rr, RAY, f, p, t, bx.rt, bx.cv, true, 0, RAY, bx.nowTs);
                    uint256 esc = _pos(v - SwapFormulas.safeCast(_ownCap(bx.n, rr, f, p, bx.lev)));
                    assertLe(int256(esc), int256(r.accGainOvershoot) + DUST, "cover-folded overshoot must dominate interior escape");
                }
            }
        }

        // EXACT RECONSTRUCTION: the reported overshoot must equal the bail formula to the atom —
        // max over the box corners of (corner value − that FEE corner's cap at the box-min |base|,
        // which is 0 for this zero-straddling box) plus the escape cover and the cap-quantization
        // pad. The bail keeps the FEE coupling and drops only the rate coupling. The corner set
        // here is exactly {rLo,rHi}×{merged fee-sum endpoints fLo+pLo, fHi+pHi}×{tLo,tHi} (i
        // degenerate; the maturity kink tK == tLo so no interior entry-time corner is injected),
        // and _val is byte-identical to the enumeration's corners. This fails deterministically if
        // the bail branch is removed (the coupled fold uses per-rate-point caps + pads instead — a
        // much smaller value), if the cover or quantization pad is dropped, or if the fee coupling
        // regresses to a single box-min cap.
        int256 maxCornerFold = type(int256).min;
        for (uint256 a = 0; a < 2; a++) {
            int256 rr = a == 0 ? bx.rLo : bx.rHi;
            for (uint256 c = 0; c < 2; c++) {
                uint256 f = c == 0 ? bx.fLo : bx.fHi;
                uint256 p = c == 0 ? bx.pLo : bx.pHi;
                int256 capCd = SwapFormulas.safeCast(_ownCap(bx.n, int256(0), f, p, bx.lev));
                for (uint256 g = 0; g < 2; g++) {
                    uint256 t = g == 0 ? bx.tLo : bx.tHi;
                    int256 v = _val(bx.n, rr, RAY, f, p, t, bx.rt, bx.cv, true, 0, RAY, bx.nowTs);
                    if (v - capCd > maxCornerFold) maxCornerFold = v - capCd;
                }
            }
        }
        // Independent transcription of _negFoldEscapeCover (ceil-composed n·(ySpan²+yLo²)/4) and
        // _capQuantPad (ceil(n/leverage) + 3, added in both fold regimes).
        uint256 yCov = Math.mulDiv(uint256(bx.rHi - bx.rLo), TERM, 31536000, Math.Rounding.Ceil);
        uint256 yCovLo = bx.rLo < 0 ? Math.mulDiv(uint256(-bx.rLo), TERM, 31536000, Math.Rounding.Ceil) : 0;
        uint256 qCov = Math.mulDiv(yCov, yCov, 1e18, Math.Rounding.Ceil)
            + Math.mulDiv(yCovLo, yCovLo, 1e18, Math.Rounding.Ceil);
        int256 cover = int256(Math.mulDiv(bx.n, qCov, 4e18, Math.Rounding.Ceil));
        int256 quantPad = int256(Math.mulDiv(bx.n, 1, bx.lev, Math.Rounding.Ceil) + 3);
        assertEq(
            r.accGainOvershoot,
            _pos(maxCornerFold + cover + quantPad),
            "bail overshoot must be exactly (box-min corner fold + escape cover + quant pad)"
        );
    }

    /// SpotRate BUY_FIXED valued at 45% of term with a flat floating leg: every fee corner's
    /// accrued gain is (0.45 x lev) of its own cap, so leverage and fee spread pick which side of
    /// the overshoot screen (accruedHi vs capBuyerMin) the box lands on.
    function _screenBox(uint256 lev) internal pure returns (Box memory bx) {
        bx.n = 1e12;
        bx.rt = Types.RateType.BUY_FIXED;
        bx.cv = Types.RateConvention.SpotRate; // straight-line accrual: cover-free
        bx.lev = lev;
        bx.rLo = 0.05e18;
        bx.rHi = 0.05e18;
        bx.fLo = 0.001e18;
        bx.fHi = 0.001e18;
        bx.pLo = 0;
        bx.pHi = 0;
        bx.nowTs = T0 + TERM - 1;
        uint256 elapsed = (uint256(TERM) * 45) / 100;
        bx.tLo = bx.nowTs - elapsed;
        bx.tHi = bx.nowTs - elapsed;
        bx.iLo = RAY;
        bx.iHi = RAY;
        bx.oracle = RAY;
        bx.proj = 0;
    }

    /// Deterministic ±MIN_RATE kink-straddle pin. The buyer cap is keyed to |rate| floored at
    /// MIN_RATE, so it is FLAT across [−m, m] and kinks at ±m; the fold covers this by injecting
    /// both kink points into its rate evaluation set (_rateEvalPoints). The fuzz reaches this
    /// regime only stochastically (whenever a drawn box happens to straddle ±1e14); this box
    /// crosses BOTH kinks on every run, with the floating leg (1% index decline) driving pool
    /// gains far above the near-zero-rate buyer caps — a fold that dropped the injected points would
    /// interpolate the cap across the flat segment and under-fold the members sitting a
    /// half-step off each kink (exactly where _rateSamples places them).
    function test_kinkStraddle_memberEscapeWithinCoupledOvershoot() public pure {
        Box memory bx;
        bx.n = 1e12;
        bx.rt = Types.RateType.BUY_FIXED;
        bx.cv = Types.RateConvention.SpotRate; // straight-line accrual: no compound bail on rLo < 0
        bx.lev = 2e18;
        bx.rLo = -3e14; // straddles both cap kinks at -1e14 and +1e14
        bx.rHi = 3e14;
        bx.fLo = 0.001e18;
        bx.fHi = 0.05e18;
        bx.pLo = 0;
        bx.pHi = 0;
        bx.nowTs = T0 + TERM - 1;
        uint256 elapsed = (uint256(TERM) * 45) / 100;
        bx.tLo = bx.nowTs - elapsed;
        bx.tHi = bx.nowTs - elapsed;
        bx.iLo = RAY;
        bx.iHi = RAY;
        bx.oracle = RAY - RAY / 100; // floating 1% BELOW entry: near-zero-rate buyers lose past their MIN_RATE-floored caps (pool-gain overshoot)
        bx.proj = 0;

        SwapFormulas.DualResult memory r = _dual(bx);
        assertGt(r.accGainOvershoot, 0, "premise: kink-straddle book must overshoot (screen trips, fold runs)");
        _assertMark(bx, true, r.accGainOvershoot);
        _assertMark(bx, false, r.fairGainOvershoot);
    }

    /// The overshoot screen's FOLD branch: at 2x leverage the (fHi, pHi) accrued gain clears the
    /// (fLo, pLo) box-min cap (the screen trips and the per-corner fold must run), yet every fee
    /// corner's gain sits at ~90% of its OWN cap — the coupled accrued overshoot is exactly zero.
    /// An implementation that fell back to the decoupled (accruedHi - capBuyerMin)+ composition
    /// here would report a large positive overshoot and fail.
    function test_screenTrips_foldStillYieldsCoupledZero() public pure {
        Box memory bx = _screenBox(2e18);
        bx.fHi = 0.05e18;
        bx.pHi = 0.01e18;
        SwapFormulas.DualResult memory r = _dual(bx);

        assertGt(
            r.accruedHi,
            SwapFormulas.safeCast(r.capBuyerMin),
            "premise: screen must trip (corner max above the box-min cap)"
        );
        assertEq(r.accGainOvershoot, 0, "coupled fold must yield zero (every corner under its own cap)");
    }

    /// The overshoot screen's SKIP branch: no fee spread at 1x leverage — both marks' corner
    /// maxima sit under the box-min cap, the per-corner fold never runs, and the reported
    /// overshoots are the exact zeros the fold would have produced.
    function test_screenPasses_overshootZeroWithoutFold() public pure {
        Box memory bx = _screenBox(1e18);
        SwapFormulas.DualResult memory r = _dual(bx);

        assertLe(
            r.accruedHi,
            SwapFormulas.safeCast(r.capBuyerMin),
            "premise: accrued corner max must sit under the box-min cap"
        );
        assertLe(
            r.fairHi,
            SwapFormulas.safeCast(r.capBuyerMin),
            "premise: fair corner max must sit under the box-min cap"
        );
        assertEq(r.accGainOvershoot, 0, "skipped fold must report a zero accrued overshoot");
        assertEq(r.fairGainOvershoot, 0, "skipped fold must report a zero fair overshoot");
    }

    /// P2′ at 1e18–1e24-scale notionals: the coupled fold's endpoint-attainment argument is
    /// real-arithmetic, and the cap's double-ceil quantization is NOTIONAL-PROPORTIONAL
    /// (~n/leverage atoms) — invisible at the base fuzz's 1e13 notional cap, load-bearing here.
    /// This run pins that _capQuantPad carries P2′ in atoms at scale.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_memberEscapeWithinCoupledOvershoot_largeNotional(uint256 seed) public pure {
        Box memory bx = _mkBox(seed);
        bx.n = 1e18 + (uint256(keccak256(abi.encode(seed, "bigN"))) % 1e24);
        SwapFormulas.DualResult memory r = _dual(bx);

        _assertMark(bx, true, r.accGainOvershoot);
        _assertMark(bx, false, r.fairGainOvershoot);
    }

    /// @notice The concavity-pad exerciser: Cumulative BUY_FIXED (compound accrued base) with
    ///         rLo ≥ 0, leverage and elapsed tuned so the cap's rate slope (1/leverage) sits
    ///         INSIDE the compound gain's slope range across the box — the member escape's argmax
    ///         is then strictly interior in rate (concave gain − linear cap), which the evaluation
    ///         set alone cannot attain. The fold's _rateFoldConcavityPad (ceil(n·Δy²/32)) must
    ///         dominate the interior excess. Tuning: s = elapsed/term = 0.6 → gain slope
    ///         ≈ 0.6·(1+y)^{−0.4} per unit of y; 1/leverage = 1/1.67 ≈ 0.599 crosses it at
    ///         y* ≈ 0.005, interior to the y box [0.001, 0.008].
    function test_compoundInteriorArgmax_concavityPadDominates() public pure {
        Box memory bx;
        bx.n = 1e15;
        bx.rt = Types.RateType.BUY_FIXED;
        bx.cv = Types.RateConvention.Cumulative;
        bx.lev = 1.67e18;
        bx.rLo = 0.0122e18; // y = r·term/YEAR ∈ [~0.001, ~0.008]
        bx.rHi = 0.0973e18;
        bx.fLo = 0.001e18;
        bx.fHi = 0.001e18;
        bx.pLo = 0;
        bx.pHi = 0;
        bx.nowTs = T0 + (uint256(TERM) * 6) / 10; // s = 0.6 (interim compound branch)
        bx.tLo = T0;
        bx.tHi = T0;
        bx.iLo = RAY; // flat float leg — the escape rides the compound fixed leg alone
        bx.iHi = RAY;
        bx.oracle = RAY;
        bx.proj = 0;
        SwapFormulas.DualResult memory r = _dual(bx);

        // The shape must reach the fold (screen trips) and sit in the coupled+pad regime.
        assertGt(r.accruedHi, SwapFormulas.safeCast(r.capBuyerMin), "shape: screen must trip");

        // Dense rate sweep: every escape (interior included) must sit under the padded overshoot,
        // and the argmax must be STRICTLY interior — corners alone would under-report it.
        uint256 maxCornerEsc;
        uint256 maxInteriorEsc;
        for (uint256 gr = 0; gr <= 32; gr++) {
            int256 rr = bx.rLo + (bx.rHi - bx.rLo) * int256(gr) / 32;
            int256 v = _val(bx.n, rr, RAY, bx.fLo, bx.pLo, bx.tLo, bx.rt, bx.cv, true, 0, RAY, bx.nowTs);
            uint256 esc = _pos(v - SwapFormulas.safeCast(_ownCap(bx.n, rr, bx.fLo, bx.pLo, bx.lev)));
            assertLe(int256(esc), int256(r.accGainOvershoot) + DUST, "padded overshoot must dominate interior escape");
            if (gr == 0 || gr == 32) {
                if (esc > maxCornerEsc) maxCornerEsc = esc;
            } else {
                if (esc > maxInteriorEsc) maxInteriorEsc = esc;
            }
        }
        assertGt(
            maxInteriorEsc,
            maxCornerEsc + uint256(DUST),
            "shape: escape argmax must be strictly interior (the concavity regime under test)"
        );
    }

    /// @notice Atom-exact pin of _capQuantPad (ceil(n/leverage) + 3). A fully degenerate
    ///         straight-line box (single rate/fee/index/entry-time point, SpotRate ⇒ no compound
    ///         leg, flat float) collapses the fold to ONE evaluation point whose value and own cap
    ///         are computable via the byte-identical _val/_ownCap helpers — so the reported
    ///         overshoot must equal (v − cap) + quantPad TO THE ATOM, no DUST. The two notionals
    ///         pin both halves of the pad: ceil(1e15/12e18) = 1 vs ceil(24e18/12e18) = 2, and the
    ///         +3 constant. (The fuzz's DUST=256 tolerance cannot see either.)
    function test_quantPad_exactAtomsOnDegenerateBox() public pure {
        _quantPadCase(1e15, 4); // ceil(1e15 / 12e18) = 1  → pad 4
        _quantPadCase(24e18, 5); // ceil(24e18 / 12e18) = 2 → pad 5
    }

    function _quantPadCase(uint256 n, uint256 pad) internal pure {
        Box memory bx;
        bx.n = n;
        bx.rt = Types.RateType.BUY_FIXED;
        bx.cv = Types.RateConvention.SpotRate; // straight-line accrual: quant pad only
        bx.lev = 12e18;
        bx.rLo = 0.05e18;
        bx.rHi = 0.05e18;
        bx.fLo = 0.001e18;
        bx.fHi = 0.001e18;
        bx.pLo = 0;
        bx.pHi = 0;
        bx.nowTs = T0 + (uint256(TERM) * 9) / 10; // 90% elapsed at 12x: gain far past the cap
        bx.tLo = T0;
        bx.tHi = T0;
        bx.iLo = RAY;
        bx.iHi = RAY;
        bx.oracle = RAY;
        bx.proj = 0;
        SwapFormulas.DualResult memory r = _dual(bx);

        int256 accV = _val(n, bx.rLo, RAY, bx.fLo, bx.pLo, T0, bx.rt, bx.cv, true, 0, RAY, bx.nowTs);
        int256 fairV = _val(n, bx.rLo, RAY, bx.fLo, bx.pLo, T0, bx.rt, bx.cv, false, 0, RAY, bx.nowTs);
        int256 cap = SwapFormulas.safeCast(_ownCap(n, bx.rLo, bx.fLo, bx.pLo, bx.lev));
        assertGt(accV, cap, "shape: accrued screen must trip");
        assertGt(fairV, cap, "shape: fair screen must trip");
        assertEq(r.accGainOvershoot, uint256(accV - cap) + pad, "accrued overshoot must be esc + quant pad, exactly");
        assertEq(r.fairGainOvershoot, uint256(fairV - cap) + pad, "fair overshoot must be esc + quant pad, exactly");
    }

    /// @notice Atom-exact pin of _rateFoldConcavityPad (ceil(n·Δy²/32)) and the pads' per-mark
    ///         routing. A two-rate-corner compound box (Cumulative BUY_FIXED accrued, rLo ≥ 0,
    ///         everything else degenerate) makes the accrued fold exactly
    ///         max over {rLo, rHi} of (v − ownCap) + quantPad + chordPad. Constants chosen so both
    ///         pads are exact integers:
    ///           y     = ceil(Δr·TERM/YEAR) = 3.65e15·2_592_000/31_536_000 = 3e14   (exact)
    ///           ySq   = ceil(y²/1e18)      = 9e10                                   (exact)
    ///           chord = ceil(n·ySq/32e18)  = 1e15·9e10/3.2e19 = 2_812_500           (exact)
    ///           quant = ceil(1e15/2e18)+3  = 4
    ///         A 32→33 divisor drift (2_812_500 → 2_727_273), a ceil→floor flip, or a lost pad
    ///         fails the exact equality. The fair mark shares the box but folds compound=false —
    ///         its overshoot must carry ONLY the quant pad, pinning the chord pad's routing.
    function test_chordPad_exactAtomsOnCompoundBox() public pure {
        Box memory bx;
        bx.n = 1e15;
        bx.rt = Types.RateType.BUY_FIXED;
        bx.cv = Types.RateConvention.Cumulative;
        bx.lev = 2e18;
        bx.rLo = 0.05e18;
        bx.rHi = 0.05365e18; // Δr = 3.65e15 → y exactly 3e14 at the 30d term
        bx.fLo = 0.001e18;
        bx.fHi = 0.001e18;
        bx.pLo = 0;
        bx.pHi = 0;
        bx.nowTs = T0 + (uint256(TERM) * 9) / 10; // 90% elapsed at 2x: gain past the cap
        bx.tLo = T0;
        bx.tHi = T0;
        bx.iLo = RAY;
        bx.iHi = RAY;
        bx.oracle = RAY;
        bx.proj = 0;
        SwapFormulas.DualResult memory r = _dual(bx);

        int256 capMin = SwapFormulas.safeCast(r.capBuyerMin);
        assertGt(r.accruedHi, capMin, "shape: accrued screen must trip");
        assertGt(r.fairHi, capMin, "shape: fair screen must trip");

        int256 escMax = type(int256).min;
        int256 fairEscMax = type(int256).min;
        for (uint256 a = 0; a < 2; a++) {
            int256 rr = a == 0 ? bx.rLo : bx.rHi;
            int256 cap = SwapFormulas.safeCast(_ownCap(bx.n, rr, bx.fLo, bx.pLo, bx.lev));
            int256 v = _val(bx.n, rr, RAY, bx.fLo, bx.pLo, T0, bx.rt, bx.cv, true, 0, RAY, bx.nowTs);
            if (v - cap > escMax) escMax = v - cap;
            int256 fv = _val(bx.n, rr, RAY, bx.fLo, bx.pLo, T0, bx.rt, bx.cv, false, 0, RAY, bx.nowTs);
            if (fv - cap > fairEscMax) fairEscMax = fv - cap;
        }
        assertEq(
            r.accGainOvershoot,
            _pos(escMax + 2_812_500 + 4),
            "accrued overshoot must be corner esc + chord pad + quant pad, exactly"
        );
        assertEq(
            r.fairGainOvershoot,
            _pos(fairEscMax + 4),
            "fair overshoot must carry the quant pad only (no chord pad on the straight-line mark)"
        );
    }
}
