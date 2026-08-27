// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { MockOracle } from "./mocks/MockOracle.sol";
import { BucketOps } from "./BucketBoxLifecycle.t.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/// @title CalmCertificate
/// @notice Pins the calm-certificate fast path in SwapFormulas.priceBucketForPool:
///         1. CONTAINMENT (the soundness relation): certDualRanges must over-approximate the
///            enumerated dual ranges for every box, both rate types — certificate-pass ⟹
///            enumerated-gate-pass, so certificate routing can never admit a netting the
///            enumeration would reject.
///         2. ROUTING IDENTITY: when the certificate nets, the trio must equal the netted formula
///            (same margins) and the enumerated gate must agree; when it does not net, the dual
///            ranges must be the exact enumeration.
///         3. FIRES ON CALM: an organic-shaped bucket (staggered heterogeneous narrow-band pair,
///            mid-life) must take the certificate path — guards against a silent regression where
///            a loosened bound sends the whole book down the slow path (the payoff, not just the
///            soundness; fire-rate across the full realistic book is probed in CalmCertificateProbe).
contract CalmCertificate is Test {
    uint8 internal constant NETTED_BOTH = SwapFormulas.NETTED_ACCRUED | SwapFormulas.NETTED_FAIR;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant WAD = 1e18;
    uint32 internal constant TERM = 7776000; // 90d
    uint256 internal constant NOW = 1_900_000_000;
    uint64 internal constant LEV = 2e18;
    uint256 internal constant LIQ_INC = 0.05e18;

    // ── 1. Containment fuzz ────────────────────────────────────────────

    struct Raw {
        uint256 notional;
        uint256 r;
        uint256 dr;
        uint256 f;
        uint256 df;
        uint256 pm;
        uint256 dpm;
        uint256 el;
        uint256 dt;
        uint256 di;
        uint256 ddi;
        uint256 growth;
        uint256 proj;
        uint256 compound;
    }

    /// @dev Plausible narrow-band Cumulative box: positive rates, entry window inside the active
    ///      life (the maturity-straddling regime is generated separately by _paramsStale), fresh
    ///      oracle index at or above every recorded entry index (the Cumulative monotone-floor
    ///      invariant).
    function _params(Raw memory w, Types.RateType rt) internal pure returns (SwapFormulas.DualCornerParams memory p) {
        // Upper bound reaches 18-decimal-token scale (1e26 = 100M tokens): the compound slack pad's
        // notional-scaled term is zero below WAD/COEFF, so 6-decimal-only bounds would never test it.
        p.notional = bound(w.notional, 1e6, 1e26);
        p.rLo = int256(bound(w.r, 0.002e18, 0.16e18));
        p.rHi = p.rLo + int256(bound(w.dr, 0, 0.02e18));
        // Merged fee axis: the same (utilFee + riskPremium) sum distribution the old split
        // (fee, premium) generator produced — fee 0..0.02 + premium 0..0.01, widths 0..0.015.
        p.fLo = bound(w.f, 0, 0.02e18) + bound(w.pm, 0, 0.01e18);
        p.fHi = p.fLo + bound(w.df, 0, 0.01e18) + bound(w.dpm, 0, 0.005e18);
        uint256 elapsed = bound(w.el, 600, TERM - 60);
        p.tLo = NOW - elapsed;
        // FULL-width window (E704 permits bucketInterval up to ~swapTerm — the wide-window regression
        // regime); tHi reaches NOW so the newest-entry elapsed (totElLo) reaches 0 (same-block member).
        p.tHi = p.tLo + bound(w.dt, 0, elapsed);
        // PATH-CONSISTENT indices: on a monotone Cumulative index, entry index is a function of entry
        // time, so the oldest entry (tLo) has the LOWEST index and the newest (tHi) the highest, with
        // spread proportional to the time gap. A box with a wide time window but a tiny index spread is
        // unreachable; deriving iLo/iHi/oracleIndex from one growth path keeps the fuzz on real boxes.
        uint256 ir = bound(w.di, 0, 0.2e18); // index growth rate (WAD)
        p.iLo = _pathIdx(ir, p.tLo);
        p.iHi = _pathIdx(ir, p.tHi);
        p.oracleIndex = _pathIdx(ir, NOW);
        p.fairProjectedRate = int256(bound(w.proj, 0, 0.2e18));
        p.swapTerm = TERM;
        p.rateType = rt;
        p.convention = Types.RateConvention.Cumulative;
        p.currentTime = NOW;
        p.leverageMultiplier = LEV;
        // Decoupled from rateType: the containment contract is any-box, and the certificate must
        // honor accruedCompound exactly as the enumeration does for BOTH rate types.
        p.accruedCompound = w.compound % 2 == 1;
    }

    uint256 internal constant PATH_SEED = NOW - uint256(TERM) - 1 days; // before every entry time

    /// @dev Cumulative index on a constant-rate path: idx(t) = RAY·exp(ir·(t−seed)/YEAR).
    function _pathIdx(uint256 ir, uint256 t) internal pure returns (uint256) {
        int256 x = int256(ir * (t - PATH_SEED) / (365 days));
        return uint256(FixedPointMathLib.expWad(x)) * (RAY / WAD);
    }

    function _assertContainment(SwapFormulas.DualCornerParams memory p) internal pure {
        (bool ok, int256 accLo, int256 accHi, int256 fairLo, int256 fairHi) = SwapFormulas.certDualRanges(p);
        vm.assume(ok); // branch-seam bail (unreachable in these bounds, kept for form)
        SwapFormulas.DualResult memory r = SwapFormulas.calculateBucketPnLDualRange(p);
        assertLe(accLo, r.accruedLo, "cert accLo must under-run the enumeration");
        assertGe(accHi, r.accruedHi, "cert accHi must over-run the enumeration");
        assertLe(fairLo, r.fairLo, "cert fairLo must under-run the enumeration");
        assertGe(fairHi, r.fairHi, "cert fairHi must over-run the enumeration");
    }

    /// @dev UNCONSTRAINED (stale-wide) box: value boxes are widen-only — removals leave corners from
    ///      departed members — so reachable boxes need NOT be path-consistent (iLo inherited from one
    ///      departed member, tLo from another) and can straddle or cross maturity while every live
    ///      member is younger. Containment must hold for ARBITRARY boxes: decouple the indices from
    ///      the entry times and let elapsed cross swapTerm (the timeElapsed clamp region).
    function _paramsStale(Raw memory w, Types.RateType rt)
        internal
        pure
        returns (SwapFormulas.DualCornerParams memory p)
    {
        p = _params(w, rt);
        uint256 elapsed = bound(w.el, 600, uint256(TERM) + uint256(TERM) / 2);
        p.tLo = NOW - elapsed;
        p.tHi = p.tLo + bound(w.dt, 0, elapsed);
        p.iLo = RAY + bound(w.di, 0, 0.05e27);
        p.iHi = p.iLo + bound(w.ddi, 0, 0.01e27);
        p.oracleIndex = p.iHi + bound(w.growth, 0, 0.05e27);
    }

    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_containment_buyFixed(Raw memory w) public pure {
        _assertContainment(_params(w, Types.RateType.BUY_FIXED));
    }

    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_containment_buyFloating(Raw memory w) public pure {
        _assertContainment(_params(w, Types.RateType.BUY_FLOATING));
    }

    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_containment_staleBox_buyFixed(Raw memory w) public pure {
        _assertContainment(_paramsStale(w, Types.RateType.BUY_FIXED));
    }

    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_containment_staleBox_buyFloating(Raw memory w) public pure {
        _assertContainment(_paramsStale(w, Types.RateType.BUY_FLOATING));
    }

    uint32 internal constant TERM_MAX = uint32(10 * 365 days); // Utils.MAX_SWAP_TERM — max legal tenor

    /// @dev MAX-TENOR, TOP-BAND box: the compound slack pad's worst legal regime. The exponent
    ///      x = fold·elapsed/YEAR reaches ~2 (band-9 rates over a 10y term), so exponent-chain
    ///      rounding is amplified by e^x ≈ 7×, and 18-decimal-scale notionals activate the pad's
    ///      scaled term. Indices decoupled (stale-box regime); elapsed crosses maturity (clamp).
    function _paramsLongTenor(Raw memory w, Types.RateType rt)
        internal
        pure
        returns (SwapFormulas.DualCornerParams memory p)
    {
        p = _params(w, rt);
        p.swapTerm = TERM_MAX;
        p.notional = bound(w.notional, 1e18, 1e26);
        p.rLo = int256(bound(w.r, 0.14e18, 0.18e18));
        p.rHi = p.rLo + int256(bound(w.dr, 0, 0.02e18));
        uint256 elapsed = bound(w.el, 600, uint256(TERM_MAX) + uint256(TERM_MAX) / 2);
        p.tLo = NOW - elapsed;
        p.tHi = p.tLo + bound(w.dt, 0, elapsed);
        p.iLo = RAY + bound(w.di, 0, 0.5e27);
        p.iHi = p.iLo + bound(w.ddi, 0, 0.1e27);
        p.oracleIndex = p.iHi + bound(w.growth, 0, 1e27);
    }

    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_containment_longTenor_buyFixed(Raw memory w) public pure {
        _assertContainment(_paramsLongTenor(w, Types.RateType.BUY_FIXED));
    }

    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_containment_longTenor_buyFloating(Raw memory w) public pure {
        _assertContainment(_paramsLongTenor(w, Types.RateType.BUY_FLOATING));
    }

    /// @dev SPOTRATE box: the second netting-eligible convention. Its index payment is linear in the
    ///      entry index (_reconAvgIdx passes corners through unchanged) and its indices need NOT be
    ///      monotone — negative reference rates make the oracle index FALL below every entry index —
    ///      so oracleIndex is decoupled and ranges BELOW iLo. accruedCompound is impossible for Spot
    ///      (E613: no compounded quotes) and stays false; elapsed crosses maturity (clamp region).
    function _paramsSpot(Raw memory w, Types.RateType rt)
        internal
        pure
        returns (SwapFormulas.DualCornerParams memory p)
    {
        p = _params(w, rt);
        p.convention = Types.RateConvention.SpotRate;
        p.accruedCompound = false;
        uint256 elapsed = bound(w.el, 600, uint256(TERM) + uint256(TERM) / 2);
        p.tLo = NOW - elapsed;
        p.tHi = p.tLo + bound(w.dt, 0, elapsed);
        p.iLo = RAY + bound(w.di, 0, 0.05e27);
        p.iHi = p.iLo + bound(w.ddi, 0, 0.01e27);
        p.oracleIndex = bound(w.growth, RAY / 2, p.iHi + 0.05e27); // falling-index regime included
    }

    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_containment_spotRate_buyFixed(Raw memory w) public pure {
        _assertContainment(_paramsSpot(w, Types.RateType.BUY_FIXED));
    }

    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_containment_spotRate_buyFloating(Raw memory w) public pure {
        _assertContainment(_paramsSpot(w, Types.RateType.BUY_FLOATING));
    }

    /// @dev SPOTCOMPOUND box: the third netting-eligible convention (log moment / geometric mean).
    ///      Same box semantics as SpotRate — falling indices legal, no compounded quotes (E613) —
    ///      but _reconAvgIdx round-trips corners through lnIndexMoment/expWad, so containment
    ///      exercises the geometric reconstruction on both the cert and enumeration sides.
    function _paramsSpotCompound(Raw memory w, Types.RateType rt)
        internal
        pure
        returns (SwapFormulas.DualCornerParams memory p)
    {
        p = _paramsSpot(w, rt);
        p.convention = Types.RateConvention.SpotCompoundRate;
    }

    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_containment_spotCompound_buyFixed(Raw memory w) public pure {
        _assertContainment(_paramsSpotCompound(w, Types.RateType.BUY_FIXED));
    }

    /// forge-config: default.fuzz.runs = 2048
    function testFuzz_containment_spotCompound_buyFloating(Raw memory w) public pure {
        _assertContainment(_paramsSpotCompound(w, Types.RateType.BUY_FLOATING));
    }

    /// Pinned maturity-straddling stale box: tLo < NOW − TERM < tHi, so the enumeration and the
    /// certificate families both evaluate the interior kink corner (SwapFormulas._entryTimeCorners;
    /// the accrued extreme sits AT the kink — elapsed caps at term for every older entry time).
    /// Certificate containment of the enumeration must survive the third corner on both sides, for
    /// both rate types, both netting conventions, and the compound accrued branch.
    function test_maturityStraddle_certContainsEnumeration() public pure {
        SwapFormulas.DualCornerParams memory p;
        p.notional = 5_000_000e6;
        p.rLo = 0.05e18;
        p.rHi = 0.06e18;
        p.fLo = 0.006e18; // merged fee axis: the old (0.004 fee + 0.002 premium) low corner
        p.fHi = 0.009e18; // and (0.006 + 0.003) high corner — same sum box
        p.tLo = NOW - uint256(TERM) - 20 days; // stale corner from a settled (expired) member
        p.tHi = NOW - uint256(TERM) + 20 days; // live members — box straddles NOW − TERM
        p.iLo = RAY + 0.01e27;
        p.iHi = RAY + 0.02e27;
        p.oracleIndex = RAY + 0.04e27;
        p.fairProjectedRate = 0.05e18;
        p.swapTerm = TERM;
        p.currentTime = NOW;
        p.leverageMultiplier = LEV;
        for (uint256 rt = 0; rt < 2; rt++) {
            for (uint256 cv = 0; cv < 3; cv++) {
                p.rateType = Types.RateType(rt);
                p.convention = Types.RateConvention(cv);
                p.accruedCompound = false;
                _assertContainmentStrict(p);
            }
        }
        p.rateType = Types.RateType.BUY_FIXED;
        p.convention = Types.RateConvention.Cumulative;
        p.accruedCompound = true;
        _assertContainmentStrict(p);
    }

    /// @dev Pinned-config variant: the certificate must NOT bail (ok=false) on this input — a bail
    ///      would make the shared _assertContainment's vm.assume a silent skip under fuzz semantics,
    ///      hollowing the pin. Asserts ok explicitly, then the containment.
    function _assertContainmentStrict(SwapFormulas.DualCornerParams memory p) internal pure {
        (bool ok,,,,) = SwapFormulas.certDualRanges(p);
        assertTrue(ok, "certificate must not bail on this pinned config");
        _assertContainment(p);
    }

    /// The compound branch-seam bail must fire WITH MARGIN: a folded rate within 2x of the seam
    /// (onePlusY < ~WAD/2) falls back to the exact enumeration instead of leaning on lnWad's
    /// unstated behavior at tiny arguments. |fold| here is ~half the 90d seam (~4.06e18) — the old
    /// exact-seam bail would NOT have fired.
    function test_seamBail_firesWithMargin() public pure {
        Raw memory w;
        SwapFormulas.DualCornerParams memory p = _params(w, Types.RateType.BUY_FIXED);
        p.accruedCompound = true;
        p.rLo = -2.1e18; // fold = rLo − fees ≈ −2.1e18; seam/2 ≈ 2.03e18 for the 90d term
        (bool ok,,,,) = SwapFormulas.certDualRanges(p);
        assertFalse(ok, "near-seam folded rate must bail to the enumeration");
    }

    // ── 2 + 3. Routing identity / fires-on-calm (real buckets via the production add path) ──

    BucketOps internal ops;
    MockOracle internal baseO;

    uint32 internal constant INTERVAL = uint32(TERM / 10);
    uint32 internal constant NUM = 12;
    uint256 internal constant T0 = (NOW / INTERVAL) * INTERVAL;

    function setUp() public {
        ops = new BucketOps();
        ops.config(Types.RateType.BUY_FLOATING, INTERVAL, NUM, TERM, LEV);
        ops.setLiquidationIncentive(LIQ_INC);
        baseO = new MockOracle();
        baseO.setValue(0.05e18);
        ops.setBaseOracle(address(baseO));
    }

    function _swap(uint256 notional, int256 baseRate, uint256 fee, uint256 entryTime, uint256 idx)
        internal
        pure
        returns (Types.SwapPosition memory s)
    {
        s.notionalAmount = notional;
        s.baseRate = baseRate;
        s.swapRate = 0; // BUY_FLOATING sentinel
        s.utilFee = fee;
        s.entryTimestamp = entryTime;
        s.entryFloatingIndex = idx;
        s.collateralBalance = SwapFormulas.calculateBuyerCollateral(notional, baseRate, fee, 0, TERM, LEV);
        s.poolCollateralBacking = SwapFormulas.calculateLPCollateral(notional, baseRate, TERM, LEV);
    }

    /// @dev Build the DualCornerParams poolBounds would build for this bucket (same Ctx/decodeBoxes).
    function _dpOf(Types.Bucket memory b, uint256 oracleIndex, uint256 currentTime)
        internal
        view
        returns (SwapFormulas.DualCornerParams memory dp)
    {
        return _dpOfConv(b, oracleIndex, currentTime, Types.RateConvention.Cumulative);
    }

    function _dpOfConv(Types.Bucket memory b, uint256 oracleIndex, uint256 currentTime, Types.RateConvention conv)
        internal
        view
        returns (SwapFormulas.DualCornerParams memory dp)
    {
        BucketBoundsLib.Ctx memory ctx = BucketBoundsLib.Ctx({
            swapTerm: TERM,
            rateType: Types.RateType.BUY_FLOATING,
            projectedRate: 0,
            oracleIndex: oracleIndex,
            convention: conv,
            accruedOnly: true,
            compoundAccruedBase: false,
            currentTime: currentTime,
            leverageMultiplier: LEV,
            liquidationIncentive: LIQ_INC
        });
        BucketBoundsLib.Boxes memory bx = BucketBoundsLib.decodeBoxes(b, ctx);
        dp.notional = b.lpNotional;
        dp.rLo = bx.rLo;
        dp.rHi = bx.rHi;
        dp.iLo = bx.iLo;
        dp.iHi = bx.iHi;
        dp.fLo = bx.fLo;
        dp.fHi = bx.fHi;
        dp.tLo = bx.tLo;
        dp.tHi = bx.tHi;
        dp.swapTerm = TERM;
        dp.rateType = Types.RateType.BUY_FLOATING;
        dp.oracleIndex = oracleIndex;
        dp.convention = conv;
        dp.currentTime = currentTime;
        dp.leverageMultiplier = LEV;
        dp.liquidationIncentive = LIQ_INC;
        dp.accruedCompound = false;
        dp.fairProjectedRate = int256(0.05e18);
    }

    /// Calm organic shape: staggered heterogeneous narrow-band pair, mid-life, mild index growth.
    /// The certificate must fire, the enumerated gate must agree, and the trio must be the exact
    /// margined netted formula.
    function test_certFires_onCalmBucket_andTrioMatchesNetted() public {
        Types.SwapPosition memory a = _swap(1_000_000e6, 0.045e18, 0.004e18, T0 + 100, RAY);
        Types.SwapPosition memory c = _swap(600_000e6, 0.047e18, 0.005e18, T0 + INTERVAL / 2, RAY + 0.0001e27);
        uint256 id = ops.bucketOf(a);
        require(ops.bucketOf(c) == id, "pair must co-locate");
        require(Utils.isNarrowBand(id % Utils.NUM_RATE_BANDS, Types.RateConvention.Cumulative), "must be a narrow band");
        ops.add(a);
        ops.add(c);
        Types.Bucket memory b = ops.get(id);

        uint256 currentTime = T0 + 5 * uint256(INTERVAL);
        uint256 oracleIndex = RAY + 0.005e27; // ~4.5%/yr drift over the elapsed window — calm
        SwapFormulas.DualCornerParams memory dp = _dpOf(b, oracleIndex, currentTime);

        // Certificate fires...
        (bool ok, int256 accLo, int256 accHi, int256 fairLo, int256 fairHi) = SwapFormulas.certDualRanges(dp);
        SwapFormulas.DualResult memory r = SwapFormulas.calculateBucketPnLDualRange(dp);
        int256 bc = SwapFormulas.safeCast(r.capBuyerMin);
        int256 pc = SwapFormulas.safeCast(r.capPoolMin);
        assertTrue(ok, "certificate must compute");
        assertTrue(
            accHi <= bc && accLo >= -pc && fairHi <= bc && fairLo >= -pc,
            "certificate gate must pass on the calm organic shape"
        );
        // ...the enumerated gate agrees (containment makes this implied; pin it anyway). Buyer side
        // is the coupled overshoot now (zero ⟺ no member cap can bind at any fee corner).
        assertTrue(
            r.accGainOvershoot == 0 && r.accruedLo >= -pc && r.fairGainOvershoot == 0 && r.fairLo >= -pc,
            "enumerated gate must agree"
        );

        // ...and the routed result is the exact margined netted trio.
        SwapFormulas.BucketPriceResult memory pr = SwapFormulas.priceBucketForPool(dp, b, true);
        assertEq(pr.nettedFlags, NETTED_BOTH, "must route to the netted trio on both marks");
        (int256 accNet, int256 fairNet) = SwapFormulas.calculateBucketNettedDual(
            b, TERM, Types.RateType.BUY_FLOATING, dp.fairProjectedRate, oracleIndex, 0,
            Types.RateConvention.Cumulative, false, currentTime
        );
        (uint256 fm, uint256 am) = SwapFormulas.nettingMargin(b, uint256(dp.fairProjectedRate), SwapFormulas.fairCrossTerm(dp));
        assertEq(pr.mintUpper, accNet + SwapFormulas.safeCast(am), "mint == accNet + accruedMargin");
        assertEq(pr.accruedLower, accNet - SwapFormulas.safeCast(am), "accrued burn == accNet - accruedMargin");
        assertEq(pr.fairLower, fairNet - SwapFormulas.safeCast(fm), "fair burn == fairNet - fairMargin");
    }

    /// COUPLED-GATE ADMISSION: a fee-dispersed bucket the OLD box-min gate (accruedHi ≤ capBuyerMin)
    /// would have bracketed, but the coupled gate nets — the branch's gate change pinned behaviorally.
    /// The high-fee member's corner gain exceeds capBuyerMin (the box minimum at fLo),
    /// yet no corner's gain exceeds ITS OWN evaluation point's cap, so both coupled
    /// overshoots are zero and the bucket routes to the margined netted trio. The certificate CANNOT be the
    /// admitting route here (its gate still compares against capBuyerMin and its ranges contain the
    /// enumeration, so it must fail) — the admission is the enumerated coupled gate's alone.
    function test_coupledGate_netsFeeDispersedBucket_oldBoxMinGateWouldBracket() public {
        // Same base rate, entry time and index — the box is heterogeneous ONLY in the fee dimension,
        // with a spread wide enough that the top fee corner's accrued gain clears capBuyerMin.
        Types.SwapPosition memory a = _swap(1_000_000e6, 0.045e18, 0.001e18, T0 + 100, RAY);
        Types.SwapPosition memory c = _swap(1_000_000e6, 0.045e18, 0.05e18, T0 + 100, RAY);
        uint256 id = ops.bucketOf(a);
        require(ops.bucketOf(c) == id, "pair must co-locate");
        require(Utils.isNarrowBand(id % Utils.NUM_RATE_BANDS, Types.RateConvention.Cumulative), "must be a narrow band");
        ops.add(a);
        ops.add(c);
        Types.Bucket memory b = ops.get(id);

        uint256 currentTime = T0 + 8 * uint256(INTERVAL); // deep into the term: fees mostly accrued
        uint256 oracleIndex = RAY + 0.009e27; // float leg tracks the base rate — gains ride the fees
        SwapFormulas.DualCornerParams memory dp = _dpOf(b, oracleIndex, currentTime);

        SwapFormulas.DualResult memory r = SwapFormulas.calculateBucketPnLDualRange(dp);
        int256 bc = SwapFormulas.safeCast(r.capBuyerMin);

        // The discriminating shape: the old cross-paired gate denies, the coupled gate admits.
        assertGt(r.accruedHi, bc, "shape: accruedHi must exceed capBuyerMin (old gate would bracket)");
        assertEq(r.accGainOvershoot, 0, "coupled: no corner exceeds its own fee corner's cap (accrued)");
        assertEq(r.fairGainOvershoot, 0, "coupled: no corner exceeds its own fee corner's cap (fair)");

        // The certificate must fail on it (cert ranges contain the enumeration, cert gate is box-min),
        // so the netted routing below is attributable to the enumerated coupled gate.
        (bool ok,, int256 cAccHi,,) = SwapFormulas.certDualRanges(dp);
        assertTrue(ok, "certificate must compute");
        assertGt(cAccHi, bc, "certificate gate must deny (box-min comparison)");

        // ...and the bucket still routes to the exact margined netted trio.
        SwapFormulas.BucketPriceResult memory pr = SwapFormulas.priceBucketForPool(dp, b, true);
        assertEq(pr.nettedFlags, NETTED_BOTH, "coupled gate must net the fee-dispersed bucket on both marks");
        (int256 accNet, int256 fairNet) = SwapFormulas.calculateBucketNettedDual(
            b, TERM, Types.RateType.BUY_FLOATING, dp.fairProjectedRate, oracleIndex, 0,
            Types.RateConvention.Cumulative, false, currentTime
        );
        (uint256 fm, uint256 am) = SwapFormulas.nettingMargin(b, uint256(dp.fairProjectedRate), SwapFormulas.fairCrossTerm(dp));
        assertEq(pr.mintUpper, accNet + SwapFormulas.safeCast(am), "mint == accNet + accruedMargin");
        assertEq(pr.accruedLower, accNet - SwapFormulas.safeCast(am), "accrued burn == accNet - accruedMargin");
        assertEq(pr.fairLower, fairNet - SwapFormulas.safeCast(fm), "fair burn == fairNet - fairMargin");
    }

    /// SpotRate twin of the calm-fire pin: with the arithmetic moment maintained by the production
    /// add path, the same organic calm shape nets on a SpotRate market — certificate fires and the
    /// trio is the margined netted formula under the SpotRate convention.
    function test_certFires_onCalmSpotRateBucket_andTrioMatchesNetted() public {
        ops = new BucketOps();
        ops.config(Types.RateType.BUY_FLOATING, INTERVAL, NUM, TERM, LEV);
        ops.setLiquidationIncentive(LIQ_INC);
        ops.setConvention(Types.RateConvention.SpotRate);
        ops.setBaseOracle(address(baseO));

        Types.SwapPosition memory a = _swap(1_000_000e6, 0.045e18, 0.004e18, T0 + 100, RAY);
        Types.SwapPosition memory c = _swap(600_000e6, 0.047e18, 0.005e18, T0 + INTERVAL / 2, RAY + 0.0001e27);
        uint256 id = ops.bucketOf(a);
        require(ops.bucketOf(c) == id, "pair must co-locate");
        require(Utils.isNarrowBand(id % Utils.NUM_RATE_BANDS, Types.RateConvention.SpotRate), "must be a narrow band");
        ops.add(a);
        ops.add(c);
        Types.Bucket memory b = ops.get(id);
        assertGt(b.weightedEntryIndex, 0, "SpotRate arithmetic moment must be maintained by the add path");

        uint256 currentTime = T0 + 5 * uint256(INTERVAL);
        uint256 oracleIndex = RAY + 0.005e27;
        SwapFormulas.DualCornerParams memory dp =
            _dpOfConv(b, oracleIndex, currentTime, Types.RateConvention.SpotRate);

        SwapFormulas.BucketPriceResult memory pr = SwapFormulas.priceBucketForPool(dp, b, true);
        assertEq(pr.nettedFlags, NETTED_BOTH, "calm SpotRate bucket must route to the netted trio on both marks");
        (int256 accNet, int256 fairNet) = SwapFormulas.calculateBucketNettedDual(
            b, TERM, Types.RateType.BUY_FLOATING, dp.fairProjectedRate, oracleIndex, 0,
            Types.RateConvention.SpotRate, false, currentTime
        );
        (uint256 fm, uint256 am) = SwapFormulas.nettingMargin(b, uint256(dp.fairProjectedRate), SwapFormulas.fairCrossTerm(dp));
        assertEq(pr.mintUpper, accNet + SwapFormulas.safeCast(am), "mint == accNet + accruedMargin");
        assertEq(pr.accruedLower, accNet - SwapFormulas.safeCast(am), "accrued burn == accNet - accruedMargin");
        assertEq(pr.fairLower, fairNet - SwapFormulas.safeCast(fm), "fair burn == fairNet - fairMargin");
    }

    /// SpotCompound twin of the calm-fire pin: with the log moment maintained by the production
    /// add path, the same organic calm shape nets on a SpotCompound market — certificate fires and
    /// the trio is the margined netted formula under the geometric-mean reconstruction.
    function test_certFires_onCalmSpotCompoundBucket_andTrioMatchesNetted() public {
        ops = new BucketOps();
        ops.config(Types.RateType.BUY_FLOATING, INTERVAL, NUM, TERM, LEV);
        ops.setLiquidationIncentive(LIQ_INC);
        ops.setConvention(Types.RateConvention.SpotCompoundRate);
        ops.setBaseOracle(address(baseO));

        Types.SwapPosition memory a = _swap(1_000_000e6, 0.045e18, 0.004e18, T0 + 100, RAY);
        Types.SwapPosition memory c = _swap(600_000e6, 0.047e18, 0.005e18, T0 + INTERVAL / 2, RAY + 0.0001e27);
        uint256 id = ops.bucketOf(a);
        require(ops.bucketOf(c) == id, "pair must co-locate");
        require(Utils.isNarrowBand(id % Utils.NUM_RATE_BANDS, Types.RateConvention.SpotCompoundRate), "must be a narrow band");
        ops.add(a);
        ops.add(c);
        Types.Bucket memory b = ops.get(id);
        assertGt(b.weightedLnIndex, 0, "SpotCompound log moment must be maintained by the add path");

        uint256 currentTime = T0 + 5 * uint256(INTERVAL);
        uint256 oracleIndex = RAY + 0.005e27;
        SwapFormulas.DualCornerParams memory dp =
            _dpOfConv(b, oracleIndex, currentTime, Types.RateConvention.SpotCompoundRate);

        SwapFormulas.BucketPriceResult memory pr = SwapFormulas.priceBucketForPool(dp, b, true);
        assertEq(pr.nettedFlags, NETTED_BOTH, "calm SpotCompound bucket must route to the netted trio on both marks");
        (int256 accNet, int256 fairNet) = SwapFormulas.calculateBucketNettedDual(
            b, TERM, Types.RateType.BUY_FLOATING, dp.fairProjectedRate, oracleIndex, 0,
            Types.RateConvention.SpotCompoundRate, false, currentTime
        );
        (uint256 fm, uint256 am) = SwapFormulas.nettingMargin(b, uint256(dp.fairProjectedRate), SwapFormulas.fairCrossTerm(dp));
        assertEq(pr.mintUpper, accNet + SwapFormulas.safeCast(am), "mint == accNet + accruedMargin");
        assertEq(pr.accruedLower, accNet - SwapFormulas.safeCast(am), "accrued burn == accNet - accruedMargin");
        assertEq(pr.fairLower, fairNet - SwapFormulas.safeCast(fm), "fair burn == fairNet - fairMargin");
    }

    /// The SpotCompound netting index floor: an otherwise-calm bucket whose index box dips below
    /// SPOT_COMPOUND_NETTING_INDEX_FLOOR (1000x decay from INITIAL) must keep the bracket — the
    /// geometric roundtrip returns an integer-RAY index, so its log quantization (~n/geoMean)
    /// outgrows nettingMargin's dust budget in deeply-decayed regimes — while the identical shape
    /// at the floor nets. Both sides of the boundary, same harness.
    function test_spotCompoundNetting_indexFloorGate() public {
        uint256 floorIdx = SwapFormulas.SPOT_COMPOUND_NETTING_INDEX_FLOOR;

        // Below the floor: iLo = floorIdx - 1 -> bracket.
        ops = new BucketOps();
        ops.config(Types.RateType.BUY_FLOATING, INTERVAL, NUM, TERM, LEV);
        ops.setLiquidationIncentive(LIQ_INC);
        ops.setConvention(Types.RateConvention.SpotCompoundRate);
        ops.setBaseOracle(address(baseO));
        // Calm organic proportions (the same relative spread as the calm-fire pin: ~0.01% index
        // heterogeneity, oracle +0.5%) so the ONLY thing separating the two halves is the floor.
        Types.SwapPosition memory a = _swap(1_000_000e6, 0.045e18, 0.004e18, T0 + 100, floorIdx - 1);
        Types.SwapPosition memory c =
            _swap(600_000e6, 0.047e18, 0.005e18, T0 + INTERVAL / 2, floorIdx + floorIdx / 10000);
        uint256 id = ops.bucketOf(a);
        require(ops.bucketOf(c) == id, "pair must co-locate");
        require(Utils.isNarrowBand(id % Utils.NUM_RATE_BANDS, Types.RateConvention.SpotCompoundRate), "must be a narrow band");
        ops.add(a);
        ops.add(c);
        Types.Bucket memory b = ops.get(id);
        uint256 currentTime = T0 + 5 * uint256(INTERVAL);
        uint256 oracleIndex = floorIdx + floorIdx / 200;
        SwapFormulas.DualCornerParams memory dp =
            _dpOfConv(b, oracleIndex, currentTime, Types.RateConvention.SpotCompoundRate);
        SwapFormulas.BucketPriceResult memory pr = SwapFormulas.priceBucketForPool(dp, b, true);
        assertEq(pr.nettedFlags, 0, "below the index floor the bucket must keep the bracket on both marks");

        // At the floor: identical shape with iLo == floorIdx -> nets.
        ops = new BucketOps();
        ops.config(Types.RateType.BUY_FLOATING, INTERVAL, NUM, TERM, LEV);
        ops.setLiquidationIncentive(LIQ_INC);
        ops.setConvention(Types.RateConvention.SpotCompoundRate);
        ops.setBaseOracle(address(baseO));
        a = _swap(1_000_000e6, 0.045e18, 0.004e18, T0 + 100, floorIdx);
        c = _swap(600_000e6, 0.047e18, 0.005e18, T0 + INTERVAL / 2, floorIdx + floorIdx / 10000);
        require(ops.bucketOf(a) == id && ops.bucketOf(c) == id, "same bucket shape");
        ops.add(a);
        ops.add(c);
        b = ops.get(id);
        dp = _dpOfConv(b, oracleIndex, currentTime, Types.RateConvention.SpotCompoundRate);
        pr = SwapFormulas.priceBucketForPool(dp, b, true);
        assertEq(pr.nettedFlags, NETTED_BOTH, "at the index floor the bucket nets on both marks");
    }

    /// ADVERSARIAL regression: a member enters in the SAME BLOCK as the LP op, so the newest entry
    /// pins totElLo == 0 (its derived rate zero-guards) while the oldest member carries real realized
    /// float growth. The certificate's float family must keep the (low-index, long-elapsed) corner —
    /// dropping it under-approximates the enumeration and could admit a netting it would reject.
    function test_sameBlockMember_certStillContainsEnumeration() public {
        uint256 oracleIndex = RAY + RAY / 100; // +1% since seed
        // Old member: entered early in the window at the seed index (low index, will be long-elapsed).
        Types.SwapPosition memory old = _swap(1_000_000e6, 0.05e18, 0.004e18, T0 + 100, RAY);
        // New member: enters at currentTime with the CURRENT index ⇒ totElLo == 0, iHi == oracleIndex.
        uint256 currentTime = T0 + INTERVAL - 1000;
        Types.SwapPosition memory fresh = _swap(600_000e6, 0.052e18, 0.005e18, currentTime, oracleIndex);
        uint256 id = ops.bucketOf(old);
        require(ops.bucketOf(fresh) == id, "pair must co-locate");
        require(Utils.isNarrowBand(id % Utils.NUM_RATE_BANDS, Types.RateConvention.Cumulative), "must be a narrow band");
        ops.add(old);
        ops.add(fresh);
        Types.Bucket memory b = ops.get(id);

        SwapFormulas.DualCornerParams memory dp = _dpOf(b, oracleIndex, currentTime);
        require(dp.currentTime == dp.tHi, "setup must pin totElLo == 0");
        require(dp.iLo != dp.iHi, "setup must be index-heterogeneous");

        (bool ok, int256 cAccLo, int256 cAccHi, int256 cFairLo, int256 cFairHi) = SwapFormulas.certDualRanges(dp);
        SwapFormulas.DualResult memory r = SwapFormulas.calculateBucketPnLDualRange(dp);
        assertTrue(ok, "certificate must compute (seam bail unreachable in this setup)");
        assertLe(cAccLo, r.accruedLo, "cert accLo must contain enum (same-block member)");
        assertGe(cAccHi, r.accruedHi, "cert accHi must contain enum (same-block member)");
        assertLe(cFairLo, r.fairLo, "cert fairLo must contain enum (same-block member)");
        assertGe(cFairHi, r.fairHi, "cert fairHi must contain enum (same-block member)");
    }

    /// Gate-failing shape (oracle drift far above the band): neither the certificate nor the
    /// enumerated gate may net, and the returned dual ranges must be the EXACT enumeration
    /// (the fallback path is byte-identical to the pre-certificate code).
    function test_gateFail_fallsBackToExactEnumeration() public {
        Types.SwapPosition memory a = _swap(1_000_000e6, 0.011e18, 0.004e18, T0 + 100, RAY);
        Types.SwapPosition memory c = _swap(600_000e6, 0.013e18, 0.005e18, T0 + INTERVAL / 2, RAY + 0.0001e27);
        uint256 id = ops.bucketOf(a);
        require(ops.bucketOf(c) == id, "pair must co-locate");
        ops.add(a);
        ops.add(c);
        Types.Bucket memory b = ops.get(id);

        uint256 currentTime = T0 + 9 * uint256(INTERVAL);
        uint256 oracleIndex = RAY + 0.02e27; // ~9%/yr drift vs a ~1.2% band: accrued PnL >> caps
        SwapFormulas.DualCornerParams memory dp = _dpOf(b, oracleIndex, currentTime);

        SwapFormulas.BucketPriceResult memory pr = SwapFormulas.priceBucketForPool(dp, b, true);
        SwapFormulas.DualResult memory r = SwapFormulas.calculateBucketPnLDualRange(dp);
        assertEq(pr.nettedFlags, 0, "hot bucket must not net on either mark");
        assertEq(pr.dual.accruedLo, r.accruedLo, "fallback accLo must be the exact enumeration");
        assertEq(pr.dual.accruedHi, r.accruedHi, "fallback accHi must be the exact enumeration");
        assertEq(pr.dual.fairLo, r.fairLo, "fallback fairLo must be the exact enumeration");
        assertEq(pr.dual.fairHi, r.fairHi, "fallback fairHi must be the exact enumeration");
        assertEq(pr.dual.capBuyerMin, r.capBuyerMin, "caps must match");
        assertEq(pr.dual.capPoolMin, r.capPoolMin, "caps must match");
        assertEq(pr.dual.capPoolMax, r.capPoolMax, "caps must match");
    }
}
