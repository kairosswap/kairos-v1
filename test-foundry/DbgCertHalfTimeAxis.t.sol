// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { PoolInternalsLib } from "../contracts/lib/PoolInternalsLib.sol";
import { console } from "forge-std/console.sol";

/// @notice PROBE (CI-excluded): what the fused Var(t) in certifiedBoxTighten's entry-time axis
///         (PoolInternalsLib._certHalfRaw) buys at PRODUCTION timestamps over the split form it
///         replaced. The axis certifies at scale 1, so the split E[t²] − ⌊t̄⌋² carried the same
///         ~2·t̄·δ phantom the netting margin carried (fixed in SwapFormulas on the same branch):
///         at t̄ ≈ 1.79e9 that is ~1e9 s² — a ~12 h half-width × √ratio on any cohort, regardless of
///         its true entry spread. Three readings, all at EPOCH-scale anchors:
///           (1) the certified half-width itself, split vs fused, on the live kUSD cohort and on
///               synthetic whale cohorts (pure mirror of both forms; validated bit-for-bit against
///               the contract's post-removal box in (2a));
///           (2a) the vest gate's departed-oldest false-arm WINDOW (seconds before the exiting swap's
///               own maturity during which `minEntryTime + swapTerm <= now` is a false positive) and
///               the per-event over-reserve it books, via early exit and via liquidation;
///           (2b) the bracket-path mint/burn tax from the entry-time corner a departed member leaves
///               behind, with every other axis fresh.
///         The mirror's positive control accepts either form, so the probe runs unchanged before
///         and after the fix. The fused mirror tracks the shipped certificate: one ceiled root of
///         var·(N−nMin)/nMin, on the time axis and in the survivor-min notional bound. MEASURED (split → fused): 3-whale fixture false-arm window 12.2 h → 0,
///         early-exit over-reserve 40,213 → 0.07 USDC, liquidation over-reserve 46,279 → 0 USDC;
///         bracket burn tax 5 bp → 0; live kUSD cohort unchanged (its 118 USDC minnow puts √ratio
///         near 90, so the notional ratio — not the phantom — is what keeps that box loose).
contract DbgCertHalfTimeAxis is BaseTest {
    uint256 internal constant EPOCH = 1_788_183_949; // live Base entry timestamp (kUSD 1d bucket)

    // ── Fixture (2a): 90d / 15d market pair, 1x leverage, flat 5% ────────────────────────────────
    uint64 internal constant LEV = 1e18;
    uint32 internal constant TERM = 90 days;
    uint32 internal constant INTERVAL = 15 days;
    uint8 internal constant NBUCKETS = 11;
    uint256 internal constant LP_AMT = 20_000_000e6;
    int256 internal constant RATE = 0.05e18;
    /// Entry-window aligned (getBucketId keys on entryTimestamp / bucketInterval), epoch-scale.
    uint256 internal constant BASE = (EPOCH / INTERVAL) * INTERVAL;
    // Non-round notionals: a fractional weighted mean is what arms the split-division phantom.
    uint256 internal constant G_N = 2_000_000e6; // ghost (departs first)
    uint256 internal constant W_N = 1_876_543e6; // exit / liquidation target
    uint256 internal constant W2_N = 2_123_456e6; // survivor
    uint256 internal constant W3_N = 1_998_877e6; // survivor
    uint256 internal constant W_DT = 2 days + 17 minutes;
    uint256 internal constant W2_DT = 2 days + 41 minutes;
    uint256 internal constant W3_DT = 2 days + 64 minutes;
    uint256 internal constant G_EXIT_DT = 10 days; // ghost's own reserve drips out by BASE+90d
    uint256 internal constant PRE_EXPIRY = 4 hours; // W departs this long before its own maturity
    uint256 internal constant SPIKE_LEAD = 3 days; // reference-rate spike before the liquidation
    int256 internal constant SPIKE_RATE = 2.5e18; // 250%: floating payer underwater at 1x within days

    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mktFixed;
    bytes32 internal mktFloat;
    address internal buyer4;

    function setUp() public override {
        super.setUp();
        buyer4 = makeAddr("buyer4");
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        refO.setValue(RATE);
        baseO.setValue(RATE);
        baseO.setCompoundedQuote(true);
        floatBaseO.setValue(RATE);
        rpO.setValue(0);
        (mktFixed, mktFloat) = swapCore.createMarket(
            address(refO),
            address(baseO),
            address(floatBaseO),
            address(token),
            LEV,
            TERM,
            0.01e18,
            0.7e18,
            0.05e18,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            NBUCKETS,
            INTERVAL,
            address(rpO),
            address(rpO),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
        vm.warp(BASE);
        swapCore.updateMarketRateIndex(mktFixed);
        swapCore.updateMarketRateIndex(mktFloat);
        _supplyCollateral(lp1, mktFixed, LP_AMT);
        _supplyCollateral(lp1, mktFloat, LP_AMT);
    }

    // ═══════════════════════════════════════════════════════════════════════════════════════════
    //  Scale-1 certificate mirrors: the split form (pre-fix) and the shipped fused one-root form
    //  (_certHalfRaw on the entry-time axis, _certHalf's single root in the notional bound)
    // ═══════════════════════════════════════════════════════════════════════════════════════════

    function _halfSplit(
        uint256 wSecond,
        uint256 absMu,
        uint256 n,
        uint256 sqrtRatio
    ) internal pure returns (uint256) {
        uint256 e2 = Math.ceilDiv(wSecond, n);
        uint256 muSq = absMu * absMu;
        if (e2 <= muSq) return 0;
        return Math.sqrt(e2 - muSq, Math.Rounding.Ceil) * sqrtRatio;
    }

    function _halfFused(uint256 wSecond, uint256 wFirst, uint256 n, uint256 nMin) internal pure returns (uint256) {
        uint256 sqOverN = Math.mulDiv(wFirst, wFirst, n);
        if (wSecond <= sqOverN) return 0;
        return PoolInternalsLib._rootScaledUp(Math.ceilDiv(wSecond - sqOverN, n), n - nMin, nMin);
    }

    /// certifiedBoxTighten's effective nMin: stored min-over-ever-added, lifted by the survivors'
    /// equal-weight Samuelson notional bound.
    function _effectiveNMin(
        uint256 n,
        uint256 k,
        uint256 sumNotionalSq,
        uint256 storedMin,
        bool oneRoot
    ) internal pure returns (uint256 nMin) {
        nMin = storedMin;
        if (k > 0 && sumNotionalSq != 0 && (n >> 128) == 0 && sumNotionalSq >= (n * n) / k) {
            uint256 muN = n / k;
            uint256 samHalf;
            if (oneRoot) {
                uint256 e2 = Math.ceilDiv(sumNotionalSq, k);
                samHalf = e2 <= muN * muN ? 0 : PoolInternalsLib._rootScaledUp(e2 - muN * muN, k - 1, 1);
            } else {
                samHalf = _halfSplit(sumNotionalSq, muN, k, Math.sqrt(k - 1, Math.Rounding.Ceil));
            }
            uint256 samMin = muN > samHalf ? muN - samHalf : 0;
            if (samMin > nMin) nMin = samMin;
        }
    }

    function _sqrtRatio(uint256 n, uint256 nMin) internal pure returns (uint256) {
        if (n == 0 || nMin == 0 || nMin > n) return type(uint256).max; // certifier skips
        uint256 ratio = n > nMin ? Math.ceilDiv(n - nMin, nMin) : 0;
        return Math.sqrt(ratio, Math.Rounding.Ceil);
    }

    /// Time-axis lo/hi the contract would certify from a survivor bucket, split and fused.
    function _certTimeBounds(
        Types.Bucket memory b
    ) internal pure returns (uint256 loC, uint256 hiC, uint256 loF, uint256 hiF) {
        uint256 n = b.lpNotional;
        uint256 sr = _sqrtRatio(n, _effectiveNMin(n, b.memberCount, b.sumNotionalSq, b.minMemberNotional, false));
        uint256 nMinF = _effectiveNMin(n, b.memberCount, b.sumNotionalSq, b.minMemberNotional, true);
        if (sr == type(uint256).max || _sqrtRatio(n, nMinF) == type(uint256).max) {
            return (0, type(uint256).max, 0, type(uint256).max);
        }
        uint256 mu = b.weightedEntryTime / n;
        uint256 hC = _halfSplit(b.weightedTimeSq, mu, n, sr);
        uint256 hF = _halfFused(b.weightedTimeSq, b.weightedEntryTime, n, nMinF);
        loC = mu > hC ? mu - hC : 0;
        hiC = mu + hC;
        loF = mu > hF ? mu - hF : 0;
        hiF = mu + hF;
    }

    /// Tighten-only application onto a stale box (mirrors the two guards in certifiedBoxTighten).
    function _tighten(
        uint256 staleLo,
        uint256 staleHi,
        uint256 lo,
        uint256 hi
    ) internal pure returns (uint256, uint256) {
        return (lo > staleLo ? lo : staleLo, hi < staleHi ? hi : staleHi);
    }

    // ═══════════════════════════════════════════════════════════════════════════════════════════
    //  (1) Certified half-width, split vs fused, on cohorts anchored at EPOCH
    // ═══════════════════════════════════════════════════════════════════════════════════════════

    /// Cohort accumulators for `_certReport`, kept in memory so the report stays under the via-IR
    /// stack limit (this probe is compiled by every plain `forge build`, halmos included).
    struct Cohort {
        uint256 N;
        uint256 wFirst;
        uint256 wSecond;
        uint256 sumSq;
        uint256 k;
        uint256 storedMin;
        uint256 staleLo;
        uint256 staleHi;
        uint256 trueLo;
        uint256 trueHi;
    }

    /// Survivors = every member except `departed`; the stale box spans ALL members (widen-only).
    function _accumulate(
        uint256[] memory n,
        uint256[] memory dt,
        uint256 departed
    ) internal pure returns (Cohort memory c) {
        c.storedMin = type(uint256).max;
        c.staleLo = type(uint256).max;
        c.trueLo = type(uint256).max;
        for (uint256 i = 0; i < n.length; i++) {
            uint256 t = EPOCH + dt[i];
            if (n[i] < c.storedMin) c.storedMin = n[i];
            if (t < c.staleLo) c.staleLo = t;
            if (t > c.staleHi) c.staleHi = t;
            if (i == departed) continue;
            c.N += n[i];
            c.wFirst += n[i] * t;
            c.wSecond += n[i] * t * t;
            c.sumSq += n[i] * n[i];
            c.k++;
            if (t < c.trueLo) c.trueLo = t;
            if (t > c.trueHi) c.trueHi = t;
        }
    }

    function _certReport(string memory label, uint256[] memory n, uint256[] memory dt, uint256 departed) internal pure {
        Cohort memory c = _accumulate(n, dt, departed);
        uint256 sr = _sqrtRatio(c.N, _effectiveNMin(c.N, c.k, c.sumSq, c.storedMin, false));
        uint256 mu = c.wFirst / c.N;
        uint256 hC = _halfSplit(c.wSecond, mu, c.N, sr);
        uint256 hF = _halfFused(c.wSecond, c.wFirst, c.N, _effectiveNMin(c.N, c.k, c.sumSq, c.storedMin, true));
        console.log(label);
        console.log(
            "  sqrtRatio / Var(t) split / Var(t) fused (s^2):",
            sr,
            Math.ceilDiv(c.wSecond, c.N) - mu * mu,
            Math.ceilDiv(c.wSecond - Math.mulDiv(c.wFirst, c.wFirst, c.N), c.N)
        );
        console.log("  half split / half fused / true survivor half-spread (s):", hC, hF, (c.trueHi - c.trueLo) / 2);
        (uint256 loC, uint256 hiC) = _tighten(c.staleLo, c.staleHi, mu > hC ? mu - hC : 0, mu + hC);
        (uint256 loF, uint256 hiF) = _tighten(c.staleLo, c.staleHi, mu > hF ? mu - hF : 0, mu + hF);
        console.log("  box width stale / split / fused (s):", c.staleHi - c.staleLo, hiC - loC, hiF - loF);
        console.log(
            "  true survivor box width (s) / min lifted by split / by fused:",
            c.trueHi - c.trueLo,
            loC > c.staleLo ? 1 : 0,
            loF > c.staleLo ? 1 : 0
        );
    }

    function test_1_certWidth_cohorts() public pure {
        // Live kUSD bucket (NettingMarginEpochVariance cohort): 1d market, 4h entry window.
        uint256[] memory n = new uint256[](6);
        uint256[] memory dt = new uint256[](6);
        n[0] = 192_360_810e6;
        n[1] = 77_819_219e6;
        n[2] = 236_571_396e6;
        n[3] = 118_285e6;
        n[4] = 447_072_700e6;
        n[5] = 55_634_401e6;
        dt[0] = 0;
        dt[1] = 236;
        dt[2] = 570;
        dt[3] = 596;
        dt[4] = 638;
        dt[5] = 1348;
        _certReport("[live kUSD] earliest (192M) departs", n, dt, 0);
        _certReport("[live kUSD] latest (55.6M) departs", n, dt, 5);
        _certReport("[live kUSD] minnow (118k) departs", n, dt, 3);

        // Whale-only shapes: ghost at 0, two survivors ~2 days later, entry gap swept.
        uint256[] memory n3 = new uint256[](3);
        n3[0] = G_N;
        n3[1] = W_N;
        n3[2] = W2_N;
        uint256[4] memory gaps = [uint256(5 minutes), 1 hours, 6 hours, 1 days];
        string[4] memory names = [
            "[2 whales] survivors 5 min apart, ghost 2d earlier",
            "[2 whales] survivors 1 h apart, ghost 2d earlier",
            "[2 whales] survivors 6 h apart, ghost 2d earlier",
            "[2 whales] survivors 1 d apart, ghost 2d earlier"
        ];
        for (uint256 i = 0; i < 4; i++) {
            uint256[] memory d3 = new uint256[](3);
            d3[0] = 0;
            d3[1] = W_DT;
            d3[2] = W_DT + gaps[i];
            _certReport(names[i], n3, d3, 0);
        }
        // Three survivors (the (2a) fixture after the ghost departs).
        uint256[] memory n4 = new uint256[](4);
        uint256[] memory d4 = new uint256[](4);
        n4[0] = G_N;
        n4[1] = W_N;
        n4[2] = W2_N;
        n4[3] = W3_N;
        d4[0] = 0;
        d4[1] = W_DT;
        d4[2] = W2_DT;
        d4[3] = W3_DT;
        _certReport("[3 whales] (2a) fixture, ghost departs", n4, d4, 0);
        // Whale + minnow (VestArmedBucketCostBound shape): the ratio, not the phantom, dominates.
        uint256[] memory nm = new uint256[](3);
        uint256[] memory dm = new uint256[](3);
        nm[0] = 2_000_000e6;
        nm[1] = 2_000_000e6;
        nm[2] = 1_000e6;
        dm[0] = 0;
        dm[1] = 2 days;
        dm[2] = 4 days;
        _certReport("[whale+minnow] VestArmed probe shape {W +2d, M +4d}, ghost at 0 departs", nm, dm, 0);
        // VestArmedBucketCostBound._armBook at W's exit: survivors {W2 +4d, M +6d}, ghost at 0.
        dm[1] = 4 days;
        dm[2] = 6 days;
        _certReport("[whale+minnow] VestArmed _armBook survivors {W2 +4d, M +6d}, ghost at 0", nm, dm, 0);
        // Same survivors, ghost only 1 day ahead of W2: inside the true sigma*sqrtRatio.
        dm[0] = 3 days;
        _certReport("[whale+minnow] survivors {W2 +4d, M +6d}, ghost at +3d", nm, dm, 0);
    }

    // ═══════════════════════════════════════════════════════════════════════════════════════════
    //  (2a) Vest gate: false-arm window and over-reserve, early exit and liquidation
    // ═══════════════════════════════════════════════════════════════════════════════════════════

    function _exitEarly(bytes32 swapId, address buyer) internal {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer);
        swapCore.exitSwapEarly(reqs, buyer);
    }

    function _theBucket(bytes32 marketId) internal view returns (Types.Bucket memory b) {
        uint256 occupied;
        for (uint256 i = 0; i < uint256(NBUCKETS) * 9; i++) {
            Types.Bucket memory cand = _bucketAt(marketId, i);
            if (cand.lpNotional > 0) {
                occupied++;
                b = cand;
            }
        }
        assertEq(occupied, 1, "expected exactly one occupied bucket");
    }

    /// Ghost G at BASE, then W / W2 / W3 two days later minutes apart; G exits at BASE+10d.
    /// Validates the mirror against the contract's post-removal minEntryTime and logs the windows.
    function _build(bytes32 mkt, bool withGhost) internal returns (bytes32 w) {
        bytes32 g;
        vm.warp(BASE);
        if (withGhost) g = _buySwap(buyer1, mkt, G_N);
        vm.warp(BASE + W_DT);
        w = _buySwap(buyer2, mkt, W_N);
        vm.warp(BASE + W2_DT);
        _buySwap(buyer3, mkt, W2_N);
        vm.warp(BASE + W3_DT);
        _buySwap(buyer4, mkt, W3_N);
        if (!withGhost) return w;

        Types.Bucket memory pre = _theBucket(mkt);
        assertEq(uint256(pre.minEntryTime), BASE, "ghost should pin minEntryTime at BASE");
        vm.warp(BASE + G_EXIT_DT);
        swapCore.updateMarketRateIndex(mkt);
        _exitEarly(g, buyer1);
        Types.Bucket memory post = _theBucket(mkt);
        (uint256 loC, , uint256 loF, ) = _certTimeBounds(post);
        (uint256 expectC, ) = _tighten(uint256(pre.minEntryTime), uint256(pre.maxEntryTime), loC, type(uint256).max);
        (uint256 expectF, ) = _tighten(uint256(pre.minEntryTime), uint256(pre.maxEntryTime), loF, type(uint256).max);
        uint256 got = uint256(post.minEntryTime);
        // Positive control: the contract's certified minEntryTime is reproduced bit-for-bit by one
        // of the two mirror forms — the split form on pre-fix code, the fused form on the shipped
        // code. Either way the mirror is validated against the real removal path.
        assertTrue(got == expectC || got == expectF, "mirror != contract minEntryTime after ghost exit");
        console.log(
            "after ghost exit: contract runs the fused form (1) or the split form (0):",
            got == expectF && got != expectC ? 1 : 0
        );
        console.log("after ghost exit: minEntryTime contract / split-form / fused-form:", got, expectC, expectF);
        console.log("  true survivor min (W entry):", BASE + W_DT);
    }

    /// The gate reads the POST-removal survivor bucket {W2, W3}; report its certified minEntryTime
    /// under both forms and whether the gate was (would be) armed at `now`.
    function _reportGate(bytes32 mkt, uint256 preMin, uint256 preMax) internal view {
        Types.Bucket memory s = _theBucket(mkt);
        (, , uint256 loF, ) = _certTimeBounds(s);
        (uint256 fusedMin, ) = _tighten(preMin, preMax, loF, type(uint256).max);
        uint256 curMin = uint256(s.minEntryTime);
        console.log("  survivor minEntryTime contract / fused-form mirror / W entry:", curMin, fusedMin, BASE + W_DT);
        console.log(
            "  false-arm window contract / fused-form (s before W's maturity):",
            curMin + TERM < BASE + W_DT + TERM ? BASE + W_DT - curMin : 0,
            fusedMin + TERM < BASE + W_DT + TERM ? BASE + W_DT - fusedMin : 0
        );
        console.log(
            "  gate armed now: contract / fused-form:",
            curMin + TERM <= block.timestamp ? 1 : 0,
            fusedMin + TERM <= block.timestamp ? 1 : 0
        );
    }

    function test_2a_vestGate_earlyExit() public {
        uint256 clean = vm.snapshotState();
        uint256 exitAt = BASE + W_DT + TERM - PRE_EXPIRY;

        bytes32 w = _build(mktFixed, true);
        vm.warp(exitAt);
        swapCore.updateMarketRateIndex(mktFixed);
        assertEq(swapCore.vestingOutstanding(mktFixed), 0, "ghost's reserve should have dripped");
        Types.Bucket memory pre = _theBucket(mktFixed);
        (, , uint256 wBacking, ) = _getSwapState(w);
        _exitEarly(w, buyer2);
        uint256 reserveArmed = swapCore.vestingOutstanding(mktFixed);
        console.log("[2a early exit] armed arm");
        _reportGate(mktFixed, uint256(pre.minEntryTime), uint256(pre.maxEntryTime));

        vm.revertToState(clean);
        bytes32 wc = _build(mktFixed, false);
        vm.warp(exitAt);
        swapCore.updateMarketRateIndex(mktFixed);
        _exitEarly(wc, buyer2);
        uint256 reserveControl = swapCore.vestingOutstanding(mktFixed);

        console.log(
            "[2a early exit] reserve armed / control / W pool backing:",
            reserveArmed,
            reserveControl,
            wBacking
        );
        console.log("[2a early exit] over-reserve:", reserveArmed > reserveControl ? reserveArmed - reserveControl : 0);
    }

    function test_2a_vestGate_liquidation() public {
        uint256 clean = vm.snapshotState();
        uint256 liqAt = BASE + W_DT + TERM - PRE_EXPIRY;

        bytes32 w = _build(mktFloat, true);
        vm.warp(liqAt - SPIKE_LEAD);
        refO.setValue(SPIKE_RATE); // floating payers go underwater
        swapCore.updateMarketRateIndex(mktFloat);
        vm.warp(liqAt);
        swapCore.updateMarketRateIndex(mktFloat);
        assertEq(swapCore.vestingOutstanding(mktFloat), 0, "ghost's reserve should have dripped");
        Types.Bucket memory pre = _theBucket(mktFloat);
        (, , uint256 wBacking, ) = _getSwapState(w);
        vm.prank(liquidator);
        swapCore.liquidateSwap(w);
        uint256 reserveArmed = swapCore.vestingOutstanding(mktFloat);
        console.log("[2a liquidation] armed arm");
        _reportGate(mktFloat, uint256(pre.minEntryTime), uint256(pre.maxEntryTime));

        vm.revertToState(clean);
        bytes32 wc = _build(mktFloat, false);
        vm.warp(liqAt - SPIKE_LEAD);
        refO.setValue(SPIKE_RATE);
        swapCore.updateMarketRateIndex(mktFloat);
        vm.warp(liqAt);
        swapCore.updateMarketRateIndex(mktFloat);
        vm.prank(liquidator);
        swapCore.liquidateSwap(wc);
        uint256 reserveControl = swapCore.vestingOutstanding(mktFloat);

        console.log(
            "[2a liquidation] reserve armed / control / W pool backing:",
            reserveArmed,
            reserveControl,
            wBacking
        );
        console.log(
            "[2a liquidation] over-reserve:",
            reserveArmed > reserveControl ? reserveArmed - reserveControl : 0
        );
    }

    // ═══════════════════════════════════════════════════════════════════════════════════════════
    //  (2b) Bracket path: the departed member's entry-time corner, every other axis fresh
    // ═══════════════════════════════════════════════════════════════════════════════════════════
    //  DbgStaleBoxBracketTax shape (4x, 6.1% / 7.9% survivors, floating flat at 5% — the 7.9%
    //  member's buyer-side loss exceeds its collateral near expiry, so the bucket brackets) with
    //  the departing member moved INSIDE the survivors' rate box (6.5%) and 5 days LATER in entry
    //  time. Its departure leaves only the entry-time (and, exactly certified, index/fee) axes
    //  stale; the LP-worst burn corner is the LATEST entry (least fixed accrual), so the stale
    //  maxEntryTime is what taxes burns. Arms valued at BASE + 89d:
    //    A: all three stay   B: 6.5% exits at day 60 (stale time box)   C: 6.5% never bought

    uint32 internal constant B_NB = 25;
    uint32 internal constant B_BI = (uint32(TERM) + 5) / 6;
    uint64 internal constant B_LEV = 4e18;
    int256 internal constant R_LO = 0.061e18;
    int256 internal constant R_MID = 0.065e18;
    int256 internal constant R_HI = 0.079e18;
    uint256 internal constant GHOST_DT = 5 days;
    // Non-round survivor notional and offset: equal notionals at even offsets give an INTEGER
    // weighted mean, and the split form is exact there (no phantom) — an unrepresentative case.
    uint256 internal constant HI_N = 1_234_567e6;
    uint256 internal constant HI_DT = 1 hours + 13 minutes + 7 seconds;
    uint256 internal constant B_EXIT_AT = 60 days;
    uint256 internal constant B_BASE = (EPOCH / B_BI) * B_BI;

    MockOracle internal bRef;
    MockOracle internal bBase;
    MockOracle internal bFloat;
    MockOracle internal bRp;

    function _bps(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? ((a - b) * 10000) / a : 0;
    }

    function _stageBracket(bool withGhost, bool exitGhost) internal returns (bytes32 mkt) {
        bRef = new MockOracle();
        bBase = new MockOracle();
        bFloat = new MockOracle();
        bRp = new MockOracle();
        bRp.setValue(0);
        bBase.setCompoundedQuote(true);
        bRef.setValue(0.05e18);
        bBase.setValue(0.05e18);
        bFloat.setValue(0.05e18);
        vm.warp(B_BASE);
        (mkt, ) = swapCore.createMarket(
            address(bRef),
            address(bBase),
            address(bFloat),
            address(token),
            B_LEV,
            TERM,
            0,
            0.9e18,
            0,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            0,
            B_NB,
            B_BI,
            address(bRp),
            address(bRp),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
        _supplyCollateral(lp1, mkt, 500_000e6);
        _supplyCollateral(lp2, mkt, 500_000e6);
        bBase.setValue(R_LO);
        bFloat.setValue(R_LO);
        swapCore.updateMarketRateIndex(mkt);
        _buySwap(buyer1, mkt, 1_000_000e6); // LO survivor at B_BASE
        vm.warp(B_BASE + HI_DT);
        bBase.setValue(R_HI);
        bFloat.setValue(R_HI);
        _buySwap(buyer3, mkt, HI_N); // HI survivor (cap-binding) at B_BASE + HI_DT
        bytes32 ghostId;
        if (withGhost) {
            vm.warp(B_BASE + GHOST_DT);
            bBase.setValue(R_MID);
            bFloat.setValue(R_MID);
            ghostId = _buySwap(buyer2, mkt, 1_000_000e6); // MID ghost, 5 days later
        }
        bRef.setValue(0.05e18);
        if (exitGhost) {
            vm.warp(B_BASE + B_EXIT_AT);
            swapCore.updateMarketRateIndex(mkt);
            bBase.setValue(0.065e18);
            Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
            reqs[0] = Types.ExitRequest({ swapId: ghostId, minExitAmount: 0 });
            vm.prank(buyer2);
            swapCore.exitSwapEarly(reqs, buyer2);
        }
        vm.warp(B_BASE + TERM - 1 days);
        swapCore.updateMarketRateIndex(mkt);
    }

    function _spreads(bytes32 mkt) internal view returns (uint256 burnBps, uint256 mintBps) {
        uint256 fair = swapCore.getPoolSharePrice(mkt);
        (uint256 mint, uint256 burn) = swapCore.getPoolMintAndBurnPrice(mkt);
        burnBps = _bps(fair, burn);
        mintBps = _bps(mint, fair);
    }

    function test_2b_bracketTax_staleTimeCorner() public {
        uint256 clean = vm.snapshotState();
        (uint256 bA, uint256 mA) = _spreads(_stageBracket(true, false));
        vm.revertToState(clean);
        bytes32 mktB = _stageBracket(true, true);
        (uint256 bB, uint256 mB) = _spreads(mktB);
        {
            // Box the survivors carry after the ghost's departure, and what fused would certify.
            uint256 occupied;
            Types.Bucket memory s;
            for (uint256 i = 0; i < uint256(B_NB) * 9; i++) {
                Types.Bucket memory cand = _bucketAt(mktB, i);
                if (cand.lpNotional > 0) {
                    occupied++;
                    s = cand;
                }
            }
            assertEq(occupied, 1, "bracket fixture should occupy one bucket");
            (, uint256 hiC, , uint256 hiF) = _certTimeBounds(s);
            console.log(
                "[2b] survivor box maxEntryTime contract / fused-form mirror / true (HI entry):",
                uint256(s.maxEntryTime),
                hiF < uint256(s.maxEntryTime) ? hiF : uint256(s.maxEntryTime),
                B_BASE + HI_DT
            );
            console.log("[2b] certified hi split / fused:", hiC, hiF);
            console.log(
                "[2b] survivor box rate lo/hi (1e18):",
                uint256(int256(s.minLpRate)),
                uint256(int256(s.maxLpRate))
            );
        }
        vm.revertToState(clean);
        (uint256 bC, uint256 mC) = _spreads(_stageBracket(false, false));

        console.log("[2b] burn bps A(all) / B(stale time) / C(fresh):", bA, bB, bC);
        console.log("[2b] mint bps A(all) / B(stale time) / C(fresh):", mA, mB, mC);
        console.log("[2b] stale-time tax burn (B-C) / mint (B-C):", bB > bC ? bB - bC : 0, mB > mC ? mB - mC : 0);
    }
}
