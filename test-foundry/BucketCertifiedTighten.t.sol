// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { PoolInternalsLib } from "../contracts/lib/PoolInternalsLib.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Safety + payoff coverage for the post-removal certified box tightening
///         (PoolInternalsLib.certifiedBoxTighten, wired through Utils.removeSwapFromBucket).
///
///         SAFETY (the load-bearing invariant): after ANY removal, the re-certified value boxes
///         must still CONTAIN every surviving member's (lpRate, entryIndex, entryTime) — the one
///         property the whole bounds stack rests on. Driven end-to-end through the real
///         buy/settle/early-exit wiring so it exercises all maintenance sites, over fuzzed cohorts
///         including whale+minnow weightings (where the equal-weight Samuelson form would be
///         UNSOUND and only the notional-weighted √((N−nMin)/nMin) envelope is correct).
///
///         PAYOFF: the DbgStaleBox 75bp scenario, replayed through the live pricing path, now
///         prices the survivors at (near-)zero exit tax because the liquidated/exited extreme's
///         ghost corner is certified away.
contract BucketCertifiedTighten is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;

    uint32 internal constant TERM = 90 days;
    uint32 internal constant NB = 25;
    uint32 internal constant BI = (uint32(TERM) + 5) / 6;

    function _freshMarket(uint64 lev) internal returns (bytes32 mkt) {
        return _freshMarket(lev, Types.RateConvention.Cumulative, 0, 0);
    }

    /// @dev Build a market under any convention and utilFee curve. Cumulative attests the
    ///      compounded base quote; Spot conventions forbid it (E613/E614), so the base oracle
    ///      stays plain.
    function _freshMarket(
        uint64 lev, Types.RateConvention conv, uint256 utilSlope, uint256 maxKinkFee
    ) internal returns (bytes32 mkt) {
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        rpO.setValue(0);
        if (conv == Types.RateConvention.Cumulative) baseO.setCompoundedQuote(true);
        refO.setValue(0.05e18);
        baseO.setValue(0.05e18);
        floatBaseO.setValue(0.05e18);
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            lev, TERM, utilSlope, 0.9e18, maxKinkFee, true, DEFAULT_EARLY_EXIT_FEE, 0.02e18, NB, BI,
            address(rpO), address(rpO), false, 1, conv, 0, false, address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, mkt, 5_000_000e6);
        _supplyCollateral(lp2, mkt, 5_000_000e6);
    }

    /// @dev Buy at a chosen base rate. The index is refreshed lazily by the caller (once, up front,
    ///      matching the DbgStaleBox staging) — thrashing it per buy confuses the cumulative mock.
    function _buyAt(bytes32 mkt, address who, int256 rate, uint256 notional) internal returns (bytes32 id) {
        baseO.setValue(rate);
        floatBaseO.setValue(rate);
        id = _buySwap(who, mkt, notional);
    }

    struct Prof {
        int256 lpRate;
        uint256 idx;
        uint256 t;
        uint256 n;
        uint256 fee; // merged utilFee + riskPremium — the ONE fee coordinate the boxes carry
        bool live;
    }

    function _prof(bytes32 id) internal view returns (Prof memory p) {
        (, , bool settled, , , uint256 notional, int256 baseRate, , uint256 ts, uint256 eidx, , uint256 utilFee, uint256 riskPremium, ) = swapCore.swapPositions(id);
        p.lpRate = baseRate; // banding key is baseRate (fees are carried on their own box axis)
        p.idx = eidx;
        p.t = ts;
        p.n = notional;
        p.fee = utilFee + riskPremium;
        p.live = !settled;
    }

    /// @dev Asserts every LIVE member sits inside ITS OWN bucket's certified boxes (members can
    ///      span rate bands / time windows, so each is checked against the bucket it actually maps
    ///      to — the containment invariant is per-bucket).
    function _assertContains(bytes32 mkt, bytes32[] memory ids) internal view {
        for (uint256 i = 0; i < ids.length; i++) {
            Prof memory pi = _prof(ids[i]);
            if (!pi.live) continue;
            Types.Bucket memory b = _bucketAt(mkt, Utils.getBucketId(pi.t, pi.lpRate, BI, NB, Types.RateConvention.Cumulative));
            assertGe(pi.lpRate, int256(b.minLpRate), "member rate below box");
            assertLe(pi.lpRate, int256(b.maxLpRate), "member rate above box");
            assertGe(pi.idx, uint256(b.minEntryIndex), "member index below box");
            assertLe(pi.idx, uint256(b.maxEntryIndex), "member index above box");
            assertGe(pi.fee, uint256(b.minFeeSum), "member feeSum below box");
            assertLe(pi.fee, uint256(b.maxFeeSum), "member feeSum above box");
            assertGe(pi.t, uint256(b.minEntryTime), "member time below box");
            assertLe(pi.t, uint256(b.maxEntryTime), "member time above box");
        }
    }

    // ── SAFETY: differential containment fuzz ────────────────────────────────

    /// Build a fuzzed cohort (size K ∈ [2,24], varied rate / notional / entry gap incl.
    /// whale+minnow, fuzzed utilFee curve + heterogeneous per-member riskPremium — live fee
    /// dispersion, so the certified fee box must tighten around real members, never past one),
    /// then remove a fuzzed subset via settlement-eligible early exits; after EACH removal, every
    /// surviving member must remain inside the re-certified box (fee axis included). This is the
    /// certifier's soundness contract. Run under
    /// all three conventions — the certifier reads only entry parameters (convention-independent),
    /// but the removal path maintains the moments differently per convention, so each is exercised
    /// end-to-end.
    function testFuzz_certifiedBox_containsSurvivors_cumulative(
        uint256 rSeed, uint256 nSeed, uint256 gapSeed, uint256 killSeed, uint256 kSeed, uint256 feeSeed
    ) public {
        _containmentBody(Types.RateConvention.Cumulative, [rSeed, nSeed, gapSeed, killSeed, kSeed, feeSeed]);
    }

    function testFuzz_certifiedBox_containsSurvivors_spotRate(
        uint256 rSeed, uint256 nSeed, uint256 gapSeed, uint256 killSeed, uint256 kSeed, uint256 feeSeed
    ) public {
        _containmentBody(Types.RateConvention.SpotRate, [rSeed, nSeed, gapSeed, killSeed, kSeed, feeSeed]);
    }

    function testFuzz_certifiedBox_containsSurvivors_spotCompound(
        uint256 rSeed, uint256 nSeed, uint256 gapSeed, uint256 killSeed, uint256 kSeed, uint256 feeSeed
    ) public {
        _containmentBody(Types.RateConvention.SpotCompoundRate, [rSeed, nSeed, gapSeed, killSeed, kSeed, feeSeed]);
    }

    /// @dev seeds = [rate, notional, gap, kill, k, fee] — packed to keep the frame stack-safe.
    function _containmentBody(Types.RateConvention conv, uint256[6] memory seeds) internal {
        bytes32 mkt = _freshMarket(
            4e18, conv,
            bound(uint256(keccak256(abi.encode(seeds[5], "slope"))), 0, 0.05e18),
            bound(uint256(keccak256(abi.encode(seeds[5], "kink"))), 0, 0.3e18) // launch markets run 20-30%
        );
        uint256 K = bound(seeds[4], 2, 24);
        bytes32[] memory ids = new bytes32[](K);
        address[] memory who = new address[](K);
        // Per member: rate within ONE band (6,8]% so the cohort co-locates and removals leave
        // survivors to certify; whale+minnow notionals spanning ~2.5 orders of magnitude so
        // nMin ≪ N (the regime where the equal-weight bound is unsound and only the weighted
        // envelope contains all members); per-member riskPremium so fee dispersion inside the
        // cohort is live (which the box must ignore); entry gaps so index/time drift.
        for (uint256 i = 0; i < K; i++) {
            who[i] = makeAddr(string.concat("cohort", vm.toString(i)));
            rpO.setValue(int256(bound(uint256(keccak256(abi.encode(seeds[5], i))), 0, 0.02e18)));
            _advanceTime(bound(uint256(keccak256(abi.encode(seeds[2], i))), 1 hours, uint256(BI) / (K + 1)));
            swapCore.updateMarketRateIndex(mkt); // let the entry index drift so members differ in idx
            ids[i] = _buyAt(
                mkt,
                who[i],
                int256(bound(uint256(keccak256(abi.encode(seeds[0], i))), 0.061e18, 0.079e18)),
                bound(uint256(keccak256(abi.encode(seeds[1], i))), 10_000e6, 3_000_000e6)
            );
        }
        _assertContains(mkt, ids); // pre-removal (widen-only) box trivially contains

        // Remove a fuzzed subset (early exit shares removeSwapFromBucket with liquidation).
        _advanceTime(10 days);
        swapCore.updateMarketRateIndex(mkt);
        for (uint256 i = 0; i < K; i++) {
            if (uint256(keccak256(abi.encode(seeds[3], i))) % 2 == 0) continue;
            baseO.setValue(0.05e18);
            Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
            reqs[0] = Types.ExitRequest({ swapId: ids[i], minExitAmount: 0 });
            vm.prank(who[i]);
            swapCore.exitSwapEarly(reqs, who[i]);
            _assertContains(mkt, ids); // survivors still contained after each certify
        }
    }

    // ── PAYOFF: the 75bp scenario, now through the live path ─────────────────

    function _exitBps(bytes32 mkt) internal view returns (uint256) {
        uint256 fair = swapCore.getPoolSharePrice(mkt);
        uint256 burn = swapCore.getPoolBurnPrice(mkt);
        if (fair == 0 || burn >= fair) return 0;
        return ((fair - burn) * 10000) / fair;
    }

    /// Two benign survivors (6.1/6.5%) plus a cap-binding extreme (7.9%) that early-exits at day 60.
    /// Pre-fix this taxed the survivors 65–75bp at 3.5–4× (DbgStaleBoxBracketTax); the certifier
    /// removes the ghost corner, so the exit tax collapses toward the fresh-cohort baseline.
    function test_staleBoxTax_removedByCertifier() public {
        assertLt(_run(3.5e18), 15, "3.5x: certifier must collapse the stale-box survivor tax to ~0");
        assertLt(_run(4e18), 15, "4x: certifier must collapse the stale-box survivor tax to ~0");
    }

    /// Stages the DbgStaleBoxBracketTax scenario (two benign survivors 6.1/6.5% + a cap-binding
    /// 7.9% extreme that early-exits at day 60) and returns the survivors' exit tax in bps. Index
    /// refreshed once up front, base oracle varied per buy — the proven staging pattern.
    function _run(uint64 lev) internal returns (uint256) {
        bytes32 mkt = _freshMarket(lev);
        baseO.setValue(0.061e18);
        floatBaseO.setValue(0.061e18);
        swapCore.updateMarketRateIndex(mkt);
        _buySwap(buyer1, mkt, 1_000_000e6);
        _buyAt(mkt, buyer2, 0.065e18, 1_000_000e6);
        bytes32 hi = _buyAt(mkt, buyer3, 0.079e18, 1_000_000e6);
        refO.setValue(0.05e18);

        _advanceTime(60 days);
        swapCore.updateMarketRateIndex(mkt);
        baseO.setValue(0.065e18); // fresh remaining-tenor quote for the early-exit settlement
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: hi, minExitAmount: 0 });
        vm.prank(buyer3);
        swapCore.exitSwapEarly(reqs, buyer3);
        _advanceTime(TERM - 1 days - 60 days);
        swapCore.updateMarketRateIndex(mkt);
        return _exitBps(mkt);
    }

    // ── Epoch-anchored entry-time axis ───────────────────────────────────────

    /// The entry-time axis certifies from raw second moments. At a production timestamp the split
    /// E[t²] − ⌊t̄⌋² form fabricates ~1e9 s² of variance (a ~12 h half-width × √ratio), so a departed
    /// member's stale time corner survived certification by more than a day; the fused form
    /// certifies it down to the survivors' true spread. Two survivors (6.1% / 7.9%, the latter
    /// cap-binding so the bucket brackets) 73 minutes apart with non-round notionals — a fractional
    /// weighted mean is what arms the split form's floor — plus a 6.5% member entering 5 days later
    /// (inside the survivors' rate box, so only the time axis goes stale) and early-exiting at day
    /// 60. Pins: the survivors' maxEntryTime lands within the outward-rounded σ·√ratio of the true
    /// latest entry (not the split form's ~28 h), and the burn spread equals the never-had-the-ghost
    /// baseline.
    function test_epochAnchor_departedTimeCornerCertifiedAway() public {
        uint256 base = (1_788_183_949 / uint256(BI)) * BI; // entry-window aligned, epoch-scale
        uint256 hiDt = 1 hours + 13 minutes + 7 seconds;
        uint256 clean = vm.snapshotState();

        vm.warp(base);
        bytes32 mkt = _freshMarket(4e18);
        baseO.setValue(0.061e18);
        floatBaseO.setValue(0.061e18);
        swapCore.updateMarketRateIndex(mkt);
        _buySwap(buyer1, mkt, 1_000_000e6);
        vm.warp(base + hiDt);
        _buyAt(mkt, buyer3, 0.079e18, 1_234_567e6);
        vm.warp(base + 5 days);
        bytes32 ghost = _buyAt(mkt, buyer2, 0.065e18, 1_000_000e6);
        refO.setValue(0.05e18);
        vm.warp(base + 60 days);
        swapCore.updateMarketRateIndex(mkt);
        baseO.setValue(0.065e18);
        _exit(ghost, buyer2);
        vm.warp(base + TERM - 1 days);
        swapCore.updateMarketRateIndex(mkt);
        uint256 staleBps = _exitBps(mkt);
        Types.Bucket memory b = _bucketAt(
            mkt,
            Utils.getBucketId(base, 0.061e18, BI, NB, Types.RateConvention.Cumulative)
        );
        assertEq(b.memberCount, 2, "two survivors expected");
        assertGe(uint256(b.maxEntryTime), base + hiDt, "certified box excluded the latest survivor");
        assertLe(uint256(b.maxEntryTime), base + hiDt + 1 hours, "departed time corner survived certification");

        vm.revertToState(clean);
        vm.warp(base);
        bytes32 fresh = _freshMarket(4e18);
        baseO.setValue(0.061e18);
        floatBaseO.setValue(0.061e18);
        swapCore.updateMarketRateIndex(fresh);
        _buySwap(buyer1, fresh, 1_000_000e6);
        vm.warp(base + hiDt);
        _buyAt(fresh, buyer3, 0.079e18, 1_234_567e6);
        refO.setValue(0.05e18);
        vm.warp(base + TERM - 1 days);
        swapCore.updateMarketRateIndex(fresh);
        assertApproxEqAbs(staleBps, _exitBps(fresh), 1, "departed time corner still taxes the survivors");
    }

    // ── The actual liquidation path (the headline scenario) ──────────────────

    /// The finding's real trigger: the LIQUIDATED member is by construction the cap-binding box
    /// extreme. Stage three co-located members, spike the reference so the pool goes underwater on
    /// the lowest-fixed-rate swap (largest pool obligation, smallest backing → liquidatable first),
    /// then liquidate that min-rate extreme. The certifier must (a) keep both survivors inside the
    /// re-certified box and (b) lift minLpRate off the liquidated member's ghost corner.
    function test_liquidation_certifiesSurvivorsAndRemovesGhost() public {
        bytes32 mkt = _freshMarket(4e18);
        baseO.setValue(0.061e18);
        floatBaseO.setValue(0.061e18);
        swapCore.updateMarketRateIndex(mkt);
        bytes32 lo = _buySwap(buyer1, mkt, 1_000_000e6); // 6.1% — the min-rate extreme
        bytes32[] memory survivors = new bytes32[](2);
        survivors[0] = _buyAt(mkt, buyer2, 0.065e18, 1_000_000e6);
        survivors[1] = _buyAt(mkt, buyer3, 0.079e18, 1_000_000e6);

        // Spike the reference: floating ≫ fixed puts the pool underwater on the low-rate swap.
        _advanceTime(20 days);
        refO.setValue(3e18); // 300% — a hard cumulative-index jump
        swapCore.updateMarketRateIndex(mkt);

        vm.prank(liquidator);
        swapCore.liquidateSwap(lo); // must succeed (pool-underwater on the 6.1% member)

        // Both survivors still inside the re-certified box, and the min corner lifted off 6.1%.
        _assertContains(mkt, survivors);
        uint256 bid = Utils.getBucketId(_prof(survivors[0]).t, _prof(survivors[0]).lpRate, BI, NB, Types.RateConvention.Cumulative);
        Types.Bucket memory b = _bucketAt(mkt, bid);
        assertGt(int256(b.minLpRate), int256(0.061e18), "certified box lifted off the liquidated ghost corner");
        assertEq(uint256(b.memberCount), 2, "two survivors remain");
    }

    /// Fee-axis analog of the liquidation pin: the liquidated member is the pool-side cap-binding
    /// rate extreme AND the fee extreme (entered under a 3.5% premium regime; the survivors
    /// entered at 2%). Liquidation shares removeSwapFromBucket with settlement/early exit, but it
    /// is the finding's headline trigger, so the fee box lift is pinned through the real
    /// liquidateSwap flow.
    function test_liquidation_removesFeeGhost() public {
        bytes32 mkt = _freshMarket(4e18);
        rpO.setValue(0.035e18);
        baseO.setValue(0.061e18);
        floatBaseO.setValue(0.061e18);
        swapCore.updateMarketRateIndex(mkt);
        bytes32 lo = _buySwap(buyer1, mkt, 1_000_000e6); // 6.1% + 3.5% premium: rate AND fee extreme
        rpO.setValue(0.02e18);
        bytes32[] memory survivors = new bytes32[](2);
        survivors[0] = _buyAt(mkt, buyer2, 0.065e18, 1_000_000e6);
        survivors[1] = _buyAt(mkt, buyer3, 0.079e18, 1_000_000e6);

        // Spike the reference: floating >> fixed puts the pool underwater on the low-rate swap
        // (premium is buyer-paid and cannot save the pool side).
        _advanceTime(20 days);
        refO.setValue(3e18);
        swapCore.updateMarketRateIndex(mkt);

        vm.prank(liquidator);
        swapCore.liquidateSwap(lo);

        _assertContains(mkt, survivors);
        uint256 bid = Utils.getBucketId(_prof(survivors[0]).t, _prof(survivors[0]).lpRate, BI, NB, Types.RateConvention.Cumulative);
        Types.Bucket memory b = _bucketAt(mkt, bid);
        assertEq(uint256(b.memberCount), 2, "two survivors remain");
        assertLt(uint256(b.maxFeeSum), 0.035e18, "liquidated fee corner certified away");
        assertGe(uint256(b.maxFeeSum), 0.02e18, "box still contains the survivors' premium");
    }

    // ── The stale-minimum defect: a dust extreme departs (audit finding) ─────

    /// A DUST member at the box extreme departs. The STORED min stays at the dust size, so the
    /// pre-fix √((N−nMin)/nMin) envelope stayed wide open and the certifier no-opped — the ghost
    /// corner kept pricing the whale survivors (the stale-minMemberNotional audit finding). The
    /// moment-derived survivor-min bound must collapse it like any other ghost: the certified max
    /// lifts off the dust corner and the survivors' exit tax stays at the fresh-cohort baseline.
    function test_dustExtremeDeparts_certifierStillTightens() public {
        bytes32 mkt = _freshMarket(4e18);
        baseO.setValue(0.061e18);
        floatBaseO.setValue(0.061e18);
        swapCore.updateMarketRateIndex(mkt);
        bytes32[] memory survivors = new bytes32[](2);
        survivors[0] = _buySwap(buyer1, mkt, 1_000_000e6);
        survivors[1] = _buyAt(mkt, buyer2, 0.065e18, 1_000_000e6);
        bytes32 dust = _buyAt(mkt, buyer3, 0.079e18, 1_000e6); // the minnow AND the rate extreme
        refO.setValue(0.05e18);

        _advanceTime(60 days);
        swapCore.updateMarketRateIndex(mkt);
        baseO.setValue(0.065e18); // fresh remaining-tenor quote for the early-exit settlement
        _exit(dust, buyer3);

        _assertContains(mkt, survivors);
        Prof memory ps = _prof(survivors[0]);
        Types.Bucket memory b =
            _bucketAt(mkt, Utils.getBucketId(ps.t, ps.lpRate, BI, NB, Types.RateConvention.Cumulative));
        assertEq(uint256(b.memberCount), 2, "two survivors remain");
        assertLt(int256(b.maxLpRate), int256(0.079e18), "certified max lifted off the dust ghost corner");
        assertGe(int256(b.maxLpRate), int256(0.065e18), "certified max still contains the top survivor");

        _advanceTime(TERM - 1 days - 60 days);
        swapCore.updateMarketRateIndex(mkt);
        assertLt(_exitBps(mkt), 15, "dust ghost must not tax the surviving whales");
    }

    // ── The fee-axis ghost: a premium extreme departs (the unbanded axis) ────

    /// FEE-axis ghosts on BOTH polarities: every member shares one base rate (so the rate box is
    /// degenerate and only the fee axis is in play), two dust members enter at premium extremes
    /// (0% and 3%) around premium-2% whale survivors, then both exit early. The fee box must be
    /// re-certified off both ghost corners — pre-fix it was never recertified at all, so a $1
    /// departed premium extreme repriced the whole surviving cohort (measured 20–45% burn tax at
    /// the deployed 3x once the danger gate trips late-life).
    function test_feeGhostsDepart_feeBoxRecertifiedBothPolarities() public {
        bytes32 mkt = _freshMarket(3e18);
        baseO.setValue(0.065e18);
        floatBaseO.setValue(0.065e18);
        swapCore.updateMarketRateIndex(mkt);
        bytes32 loGhost = _buySwap(buyer1, mkt, 1_000e6); // premium 0 — pins minFeeSum pre-fix
        rpO.setValue(0.03e18);
        bytes32 hiGhost = _buyAt(mkt, buyer2, 0.065e18, 1_000e6); // premium 3% — pins maxFeeSum
        rpO.setValue(0.02e18);
        bytes32[] memory survivors = new bytes32[](2);
        survivors[0] = _buyAt(mkt, buyer3, 0.065e18, 1_000_000e6);
        survivors[1] = _buyAt(mkt, makeAddr("survivor2"), 0.065e18, 1_000_000e6);
        refO.setValue(0.05e18);

        _advanceTime(30 days);
        swapCore.updateMarketRateIndex(mkt);
        baseO.setValue(0.065e18); // fresh remaining-tenor quote for the early-exit settlements
        _exit(loGhost, buyer1);
        _exit(hiGhost, buyer2);

        _assertContains(mkt, survivors);
        Prof memory ps = _prof(survivors[0]);
        Types.Bucket memory b =
            _bucketAt(mkt, Utils.getBucketId(ps.t, ps.lpRate, BI, NB, Types.RateConvention.Cumulative));
        assertEq(uint256(b.memberCount), 2, "two survivors remain");
        // Equal-notional, equal-fee survivors: the certified fee box collapses to (within rounding
        // pad of) their exact 2% point — both ghost corners must be gone.
        assertGt(uint256(b.minFeeSum), 0.019e18, "min lifted off the zero-premium ghost corner");
        assertLt(uint256(b.maxFeeSum), 0.021e18, "max dropped off the 3% ghost corner");
    }

    /// The smaller of two members departs: the survivor-min bound reaches the whole remaining
    /// notional (k = 1 ⇒ σ-term 0 ⇒ nMin = N ⇒ ratio = 0), so the lone survivor's box collapses
    /// to its exact point — pre-fix the stale dust min kept every dimension wide open.
    function test_singleSurvivor_boxCollapsesToPoint() public {
        bytes32 mkt = _freshMarket(4e18);
        baseO.setValue(0.079e18);
        floatBaseO.setValue(0.079e18);
        swapCore.updateMarketRateIndex(mkt);
        bytes32 dust = _buySwap(buyer1, mkt, 1_000e6); // minnow at the hi corner
        bytes32 whale = _buyAt(mkt, buyer2, 0.065e18, 1_000_000e6);
        refO.setValue(0.05e18);

        _advanceTime(30 days);
        swapCore.updateMarketRateIndex(mkt);
        baseO.setValue(0.065e18);
        _exit(dust, buyer1);

        Prof memory pw = _prof(whale);
        Types.Bucket memory b =
            _bucketAt(mkt, Utils.getBucketId(pw.t, pw.lpRate, BI, NB, Types.RateConvention.Cumulative));
        assertEq(uint256(b.memberCount), 1, "one survivor");
        assertEq(int256(b.minLpRate), pw.lpRate, "box collapsed to the survivor's rate (lo)");
        assertEq(int256(b.maxLpRate), pw.lpRate, "box collapsed to the survivor's rate (hi)");
    }

    // ── Sq-moment lifecycle: drain flushes, refill starts exact ──────────────

    /// The Sq subtraction lives in certifiedBoxTighten (survivor branch only), so the EMPTY branch
    /// of removeSwapFromBucket must flush the last member's squares explicitly — otherwise they
    /// leak into the next occupancy cycle and permanently inflate the certified variance. Pins the
    /// flush, the exact-fresh restart, and minMemberNotional reseeding through the live path
    /// (mirrors the weightedEntryIndex lifecycle test in SpotRateConvention).
    function test_sqMoments_drainThenRefill_exactLifecycle() public {
        bytes32 mkt = _freshMarket(4e18);
        rpO.setValue(0.02e18); // fee-bearing cohort so the weightedFeeSq lifecycle is non-trivial
        baseO.setValue(0.061e18);
        floatBaseO.setValue(0.061e18);
        swapCore.updateMarketRateIndex(mkt);
        bytes32 a = _buySwap(buyer1, mkt, 1_000_000e6);
        bytes32 b = _buyAt(mkt, buyer2, 0.065e18, 2_000_000e6);
        Prof memory pa = _prof(a);
        Prof memory pb = _prof(b);
        uint256 bid = Utils.getBucketId(pa.t, pa.lpRate, BI, NB, Types.RateConvention.Cumulative);
        assertEq(Utils.getBucketId(pb.t, pb.lpRate, BI, NB, Types.RateConvention.Cumulative), bid, "cohort co-located");

        Types.Bucket memory bk = _bucketAt(mkt, bid);
        assertEq(bk.weightedLpRateSq, _rateSqTerm(pa) + _rateSqTerm(pb), "occupied: exact rate squares");
        assertEq(bk.weightedIndexSq, _idxSqTerm(pa) + _idxSqTerm(pb), "occupied: exact index squares");
        assertEq(bk.minMemberNotional, pa.n, "occupied: min member notional");
        assertEq(bk.sumNotionalSq, pa.n * pa.n + pb.n * pb.n, "occupied: exact notional squares");
        assertGt(pa.fee, 0, "cohort must carry live fees");
        assertEq(bk.weightedFeeSq, _feeSqTerm(pa) + _feeSqTerm(pb), "occupied: exact fee squares");

        // Drain: the first exit certifies (survivor branch), the second empties (flush branch).
        _advanceTime(1 days);
        swapCore.updateMarketRateIndex(mkt);
        baseO.setValue(0.05e18);
        _exit(a, buyer1);
        _exit(b, buyer2);
        bk = _bucketAt(mkt, bid);
        assertEq(bk.lpNotional, 0, "drained");
        assertEq(bk.weightedLpRateSq, 0, "drain flushes weightedLpRateSq");
        assertEq(bk.weightedIndexSq, 0, "drain flushes weightedIndexSq");
        assertEq(bk.minMemberNotional, 0, "drain resets minMemberNotional");
        assertEq(bk.sumNotionalSq, 0, "drain flushes sumNotionalSq");
        assertEq(bk.weightedFeeSq, 0, "drain flushes weightedFeeSq");

        // Refill the SAME bucket (1 day < BI keeps the window; 6.3% keeps the band) with a BIGGER
        // notional than the old minimum — proves minMemberNotional reseeds rather than carrying
        // the stale pre-drain min, and that the squares restart from exactly zero residue.
        bytes32 c = _buyAt(mkt, buyer3, 0.063e18, 3_000_000e6);
        Prof memory pc = _prof(c);
        assertEq(Utils.getBucketId(pc.t, pc.lpRate, BI, NB, Types.RateConvention.Cumulative), bid, "refill lands in the same bucket");
        bk = _bucketAt(mkt, bid);
        assertEq(bk.weightedLpRateSq, _rateSqTerm(pc), "refill: exact fresh rate square (no residue)");
        assertEq(bk.weightedIndexSq, _idxSqTerm(pc), "refill: exact fresh index square (no residue)");
        assertEq(bk.minMemberNotional, pc.n, "refill: minMemberNotional reseeded");
        assertEq(bk.sumNotionalSq, pc.n * pc.n, "refill: exact fresh notional square (no residue)");
        assertEq(bk.weightedFeeSq, _feeSqTerm(pc), "refill: exact fresh fee square (no residue)");
    }

    /// @dev Exact per-member contributions, mirroring BucketBoundsLib.certifiedMomentsOnAdd.
    function _rateSqTerm(Prof memory p) internal pure returns (uint256) {
        uint256 r = p.lpRate < 0 ? uint256(-p.lpRate) : uint256(p.lpRate);
        return Math.mulDiv(p.n, r * r, 1e18);
    }

    function _idxSqTerm(Prof memory p) internal pure returns (uint256) {
        return Math.mulDiv(p.n * p.idx, p.idx, SwapFormulas.INITIAL_INDEX);
    }

    function _feeSqTerm(Prof memory p) internal pure returns (uint256) {
        return Math.mulDiv(p.n, p.fee * p.fee, 1e18);
    }

    function _exit(bytes32 id, address who) internal {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: id, minExitAmount: 0 });
        vm.prank(who);
        swapCore.exitSwapEarly(reqs, who);
    }
}

/// @notice Adversarial NO-REVERT + containment stress for the certifier at PATHOLOGICAL aggregates
///         the real buy path cannot reach (1-wei minnow beside a max whale, near-MAX_RATE, near-uint112
///         index, decade-wide entry times). A revert on the removal path would brick settlement /
///         liquidation, so this pins that certifiedBoxTighten stays revert-free AND containing across
///         the full legal parameter envelope. Drives the REAL PoolInternalsLib entry points
///         (certifiedMomentsOnAdd / certifiedBoxTighten) against a storage bucket, mirroring exactly
///         the moment maintenance Utils.add/removeSwapFromBucket perform around them.
contract BucketCertifiedTightenAdversarial is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27;
    // Fixed market context for the cap-surplus axis (capSurplusOf inverts against these).
    uint32 internal constant TERM = 90 days;
    uint256 internal constant LEV = 2e18;

    Types.Bucket internal bucket;

    struct M {
        int256 lpRate;
        uint256 notional;
        uint256 index;
        uint256 time;
        uint256 fee; // merged utilFee + riskPremium
        uint256 col; // posted buyer collateral (pair-basis sized: fee + surplus)
        bool live;
    }

    M[] internal members;

    /// Mirror of Utils.addSwapToBucket's certifier-relevant maintenance (box widen + the first
    /// moments certifiedBoxTighten reads + the real certifiedMomentsOnAdd). The member's whole
    /// feeSum rides weightedUtilFee — the certifier only ever reads the utilFee+riskPremium SUM.
    /// Zero-surplus convenience: collateral sized exactly off (lpRate, fee) — the member's cap
    /// surplus is then just the double-ceil quantization slack.
    function _add(int256 lpRate, uint256 notional, uint256 index, uint256 time, uint256 fee) internal {
        _addWithSurplus(lpRate, notional, index, time, fee, 0);
    }

    /// Pair-basis analog: collateral sized off (lpRate, fee + surplus) — the inflated basis a
    /// paired larger-magnitude quote produces at buySwap.
    function _addWithSurplus(
        int256 lpRate, uint256 notional, uint256 index, uint256 time, uint256 fee, uint256 surplus
    ) internal {
        bool opening = bucket.lpNotional == 0;
        int128 r = int128(lpRate);
        uint112 ix = uint112(index);
        uint40 t = uint40(time);
        uint128 f = uint128(fee);
        if (opening) {
            bucket.minLpRate = r; bucket.maxLpRate = r;
            bucket.minEntryIndex = ix; bucket.maxEntryIndex = ix;
            bucket.minFeeSum = f; bucket.maxFeeSum = f;
            bucket.minEntryTime = t; bucket.maxEntryTime = t;
            bucket.memberCount = 1;
        } else {
            if (r < bucket.minLpRate) bucket.minLpRate = r;
            if (r > bucket.maxLpRate) bucket.maxLpRate = r;
            if (ix < bucket.minEntryIndex) bucket.minEntryIndex = ix;
            if (ix > bucket.maxEntryIndex) bucket.maxEntryIndex = ix;
            if (f < bucket.minFeeSum) bucket.minFeeSum = f;
            if (f > bucket.maxFeeSum) bucket.maxFeeSum = f;
            if (t < bucket.minEntryTime) bucket.minEntryTime = t;
            if (t > bucket.maxEntryTime) bucket.maxEntryTime = t;
            bucket.memberCount += 1;
        }
        bucket.lpNotional += notional;
        bucket.weightedLpRate += lpRate * int256(notional);
        bucket.weightedEntryTime += time * notional;
        bucket.weightedEntryIndex += notional * index;
        bucket.weightedTimeSq += notional * (time * time);
        bucket.weightedUtilFee += fee * notional;
        uint256 col = SwapFormulas.calculateBuyerCollateral(notional, lpRate, fee + surplus, 0, TERM, LEV);
        PoolInternalsLib.certifiedMomentsOnAdd(bucket, lpRate, notional, index, fee, opening, col, TERM, LEV);
        members.push(M(lpRate, notional, index, time, fee, col, true));
    }

    /// Mirror of Utils.removeSwapFromBucket: subtract the first moments, then the real certifier
    /// (subtracts the squares + re-certifies). Never expected to revert.
    function _remove(uint256 i) internal {
        M storage m = members[i];
        require(m.live, "already removed");
        m.live = false;
        bucket.lpNotional -= m.notional;
        bucket.weightedLpRate -= m.lpRate * int256(m.notional);
        bucket.weightedEntryTime -= m.time * m.notional;
        uint256 wIdx = m.notional * m.index;
        bucket.weightedEntryIndex = wIdx <= bucket.weightedEntryIndex ? bucket.weightedEntryIndex - wIdx : 0;
        uint256 wt2 = m.notional * (m.time * m.time);
        bucket.weightedTimeSq = wt2 <= bucket.weightedTimeSq ? bucket.weightedTimeSq - wt2 : 0;
        uint256 wf = m.fee * m.notional;
        bucket.weightedUtilFee = wf <= bucket.weightedUtilFee ? bucket.weightedUtilFee - wf : 0;
        if (bucket.memberCount > 0) bucket.memberCount -= 1;
        // The call under test — must not revert on any legal aggregate.
        PoolInternalsLib.certifiedBoxTighten(bucket, m.lpRate, m.notional, m.index, m.fee, m.col, TERM, LEV);
    }

    function _assertContainsLive() internal view {
        for (uint256 i = 0; i < members.length; i++) {
            if (!members[i].live) continue;
            assertGe(members[i].lpRate, int256(bucket.minLpRate), "adv: rate below box");
            assertLe(members[i].lpRate, int256(bucket.maxLpRate), "adv: rate above box");
            assertGe(members[i].index, uint256(bucket.minEntryIndex), "adv: index below box");
            assertLe(members[i].index, uint256(bucket.maxEntryIndex), "adv: index above box");
            assertGe(members[i].fee, uint256(bucket.minFeeSum), "adv: feeSum below box");
            assertLe(members[i].fee, uint256(bucket.maxFeeSum), "adv: feeSum above box");
            assertGe(members[i].time, uint256(bucket.minEntryTime), "adv: time below box");
            assertLe(members[i].time, uint256(bucket.maxEntryTime), "adv: time above box");
            // The surplus coordinate is DERIVED (capSurplusOf) — containment must hold for the
            // same derivation the production add/remove paths use.
            uint256 d = PoolInternalsLib.capSurplusOf(
                members[i].col, members[i].notional, members[i].lpRate, members[i].fee, TERM, LEV
            );
            assertGe(d, uint256(bucket.minCapSurplus), "adv: capSurplus below box");
            assertLe(d, uint256(bucket.maxCapSurplus), "adv: capSurplus above box");
        }
    }

    /// Fuzz an extreme cohort (2–200 members, huge whale + 1-wei minnows, near-MAX_RATE,
    /// near-uint112 index, decade-wide times), remove a subset, and assert the certifier neither
    /// reverts nor drops a survivor out of the box — across the full legal envelope, well past what
    /// real buys produce. Large K exercises the √(k−1) / ceilDiv(S,k) regime the small staged
    /// cohorts cannot.
    function testFuzz_certifier_neverRevertsAndContains(
        uint256 rSeed, uint256 nSeed, uint256 iSeed, uint256 tSeed, uint256 killSeed, uint256 kSeed
    ) public {
        uint256 K = bound(kSeed, 2, 200);
        // Per member: rates across the full SIGNED envelope ±1e26 (< MAX_RATE_WAD, inside int128) —
        // cohorts routinely straddle zero, exercising the toward-zero μ truncation; member 0 is the
        // whale (1e30–1e33), the rest minnows incl. 1 wei; feeSums span 0 to 1e27 (far past any
        // real curve) so the fee-axis certification is stressed at the same pathological envelope,
        // and pair-basis cap surpluses span 0 to 1e26 for the same reason.
        for (uint256 i = 0; i < K; i++) {
            _addWithSurplus(
                bound(int256(uint256(keccak256(abi.encode(rSeed, i)))), -1e26, 1e26),
                i == 0
                    ? bound(uint256(keccak256(abi.encode(nSeed))), 1e30, 1e33)
                    : bound(uint256(keccak256(abi.encode(nSeed, i))), 1, 1e12),
                bound(uint256(keccak256(abi.encode(iSeed, i))), 1, uint256(type(uint112).max)),
                bound(uint256(keccak256(abi.encode(tSeed, i))), 1, uint256(type(uint40).max)),
                bound(uint256(keccak256(abi.encode(rSeed, tSeed, i))), 0, 1e27),
                bound(uint256(keccak256(abi.encode(nSeed, rSeed, i))), 0, 1e26)
            );
        }
        _assertContainsLive();
        for (uint256 i = 0; i < K; i++) {
            if (bucket.memberCount <= 1) break; // keep ≥1 member (empty is a separate, zeroing path)
            if (uint256(keccak256(abi.encode(killSeed, i))) % 2 == 0) continue;
            _remove(i);            // must not revert
            _assertContainsLive(); // survivors still contained after certification
        }
    }

    /// PRECONDITION pin: a bucket whose members predate the sumNotionalSq moment (a logic upgrade
    /// onto live storage) carries sumNotionalSq == 0 with live members. The survivor-min bound must
    /// stay OFF (the != 0 gate) so the certifier falls back to the stored min — stale-but-safe
    /// behavior, never an over-tight box derived from a moment that misses members.
    function test_legacyBucket_zeroNotionalSq_fallsBackToStoredMin() public {
        _add(0.061e18, 1e12, RAY, 1_000_000, 0); // two spread whales: genuine survivor variance,
        _add(0.065e18, 1e12, RAY + 7, 1_000_500, 0); // so only the nMin choice decides tightening
        _add(0.079e18, 1, RAY + 3, 1_001_000, 0); // 1-wei minnow at the hi corner
        bucket.sumNotionalSq = 0; // simulate legacy adds that never wrote the moment
        _remove(2);
        _assertContainsLive();
        // Gate held: with the stored 1-wei min the ratio is astronomical and the survivor spread
        // real, so no tightening — the ghost corner survives (stale-but-safe). A broken gate would
        // derive nMin = μ from the empty moment and certify the box down to ~[6.1, 6.5].
        assertEq(int256(bucket.maxLpRate), int256(0.079e18), "legacy bucket must keep the stale box");
    }

    /// PRECONDITION pin (fee axis): members predating weightedFeeSq carry a zero moment beside
    /// nonzero linear fee moments — a logic upgrade onto occupied buckets. The gate must SKIP the
    /// fee certification (stale-but-safe, never a box derived from a moment that misses members)
    /// while the covered axes still tighten off the same removal.
    function test_legacyBucket_zeroFeeSq_keepsStaleFeeBox() public {
        _add(0.061e18, 1e12, RAY, 1_000_000, 0.02e18);
        _add(0.065e18, 1e12, RAY + 7, 1_000_500, 0.02e18);
        _add(0.079e18, 1e12, RAY + 3, 1_001_000, 0.05e18); // the fee extreme (equal notional)
        bucket.weightedFeeSq = 0; // simulate legacy adds that never wrote the fee moment
        _remove(2);
        _assertContainsLive();
        assertEq(uint256(bucket.maxFeeSum), uint256(0.05e18), "legacy bucket must keep the stale fee box");
        // The covered axes are unaffected by the fee gate: the rate ghost still certifies away.
        assertLt(int256(bucket.maxLpRate), int256(0.079e18), "rate axis still certifies");
    }

    /// PRECONDITION pin (cap-surplus axis): members predating the weightedCapSurplusSq moment
    /// carry a zero square moment beside a nonzero linear moment — the same upgrade-onto-occupied
    /// shape as the fee pin above. The gate must SKIP the surplus certification (stale-but-safe)
    /// while the covered axes still tighten off the same removal.
    function test_legacyBucket_zeroCapSurplusSq_keepsStaleSurplusBox() public {
        _addWithSurplus(0.061e18, 1e12, RAY, 1_000_000, 0, 0.02e18);
        _addWithSurplus(0.065e18, 1e12, RAY + 7, 1_000_500, 0, 0.02e18);
        _addWithSurplus(0.079e18, 1e12, RAY + 3, 1_001_000, 0, 0.05e18); // the surplus extreme
        bucket.weightedCapSurplusSq = 0; // simulate legacy adds that never wrote the moment
        _remove(2);
        // NOT _assertContainsLive: the erased moment leaves the box legitimately stale-wide, and
        // the survivors' derived surpluses (~0.02e18 + slack) still sit inside it.
        assertGe(uint256(bucket.maxCapSurplus), uint256(0.05e18), "legacy bucket must keep the stale surplus box");
        // The covered axes are unaffected by the surplus gate: the rate ghost still certifies away.
        assertLt(int256(bucket.maxLpRate), int256(0.079e18), "rate axis still certifies");
    }

    /// The M-07 repair direction: a departed ZERO-surplus ghost (a member whose own quote was the
    /// pair's larger one) pins minCapSurplus stale-LOW, understating every buyer cap the bucket
    /// reconstructs — certification must raise the min back toward the surviving cohort's common
    /// surplus once the ghost departs.
    function test_departedZeroSurplusGhost_certifiesMinUp() public {
        _addWithSurplus(0.065e18, 1e12, RAY, 1_000_000, 0, 0.03e18);
        _addWithSurplus(0.065e18, 1e12, RAY + 7, 1_000_500, 0, 0.03e18);
        _addWithSurplus(0.065e18, 1e12, RAY + 3, 1_001_000, 0, 0); // the zero-surplus ghost
        // While live, the ghost pins the min at ~its quantization slack — far below the cohort.
        assertLt(uint256(bucket.minCapSurplus), 0.001e18, "ghost pins the min low while live");
        _remove(2);
        _assertContainsLive();
        // Survivors share ~0.03e18 (+ per-member slack): the certified min must recover most of it.
        assertGt(uint256(bucket.minCapSurplus), uint256(0.029e18), "departed ghost must certify the min up");
    }

    /// PRECONDITION pin (cap-surplus axis, removal guard): a removal whose DERIVED surplus
    /// exceeds uint128 is only reachable for members that predate the axis (every add-path member
    /// passed the checked uint128 cast) — the mixed-coverage upgrade shape the checklist bars.
    /// The guard must SKIP the surplus subtraction, never revert (a revert on this path bricks
    /// settlement/liquidation), and leave the moments exactly as they stand.
    function test_overUint128RemovalSurplus_skipsSubtractionNotRevert() public {
        _addWithSurplus(0.061e18, 1e12, RAY, 1_000_000, 0.01e18, 0.02e18);
        _addWithSurplus(0.065e18, 1e12, RAY + 7, 1_000_500, 0.01e18, 0.02e18);
        uint256 linBefore = bucket.weightedCapSurplus;
        uint256 sqBefore = bucket.weightedCapSurplusSq;
        // Direct certifier call standing in for the pre-axis member's removal: a collateral large
        // enough that the derived surplus exceeds uint128 (its value was never added to the
        // moments, so subtracting it would corrupt them even if it fit).
        PoolInternalsLib.certifiedBoxTighten(bucket, 0.065e18, 1e12, RAY + 7, 1_000_500, 1e60, TERM, LEV);
        assertEq(bucket.weightedCapSurplus, linBefore, "skip: linear moment untouched");
        assertEq(bucket.weightedCapSurplusSq, sqBefore, "skip: square moment untouched");
    }

    /// TRIPWIRE pin: a square sum that Cauchy–Schwarz proves cannot cover every survivor (the
    /// whale's square was never written — the mixed-coverage upgrade shape, or a maintenance
    /// desync — yet the moment is NONZERO, so the != 0 gate alone would certify) must SKIP the
    /// fresh survivor-min bound. Without the tripwire this exact state derives samMin ≈ μ ≈ 0.5e18
    /// from the one covered square (degenerate branch), overstates nMin by ~5e11×, shrinks the
    /// ratio to 2, and squeezes maxLpRate below the 0.065 survivor — a live containment break.
    /// Skip-only: the stale box (incl. the departed dust's ghost corner) survives instead.
    function test_tripwire_partialSquareSum_skipsFreshMin() public {
        _add(0.061e18, 1e18, RAY, 1_000_000, 0); // legacy whale — its square is erased below
        _add(0.065e18, 1e12, RAY + 7, 1_000_500, 0); // covered survivor
        _add(0.079e18, 1e6, RAY + 3, 1_001_000, 0); // covered dust at the hi corner
        bucket.sumNotionalSq = uint256(1e12) * 1e12 + uint256(1e6) * 1e6; // whale never wrote its square
        _remove(2); // dust departs: the moment stays nonzero (1e24) — only C–S can tell it's partial
        _assertContainsLive();
        assertEq(int256(bucket.maxLpRate), int256(0.079e18), "uncoverable moment must keep the stale box");
    }

    /// The feeLinear == 0 disjunct of the fee gate doing real work: zero-fee survivors beside a
    /// departed fee ghost leave BOTH the fee square and the linear fee moments at zero, so the
    /// gate must still certify (this is not the legacy shape — a zero moment beside NONZERO linear
    /// sums) and the ghost corner must collapse to the rounding pad above the survivors' exact 0.
    function test_zeroFeeSurvivors_departedFeeGhost_certifiesViaZeroLinearBranch() public {
        _add(0.065e18, 1e12, RAY, 1_000_000, 0);
        _add(0.065e18, 1e12, RAY, 1_000_500, 0);
        _add(0.065e18, 1e12, RAY, 1_001_000, 0.03e18); // the fee ghost
        _remove(2);
        _assertContainsLive();
        assertEq(uint256(bucket.minFeeSum), 0, "zero-fee survivors stay contained at 0");
        assertLt(uint256(bucket.maxFeeSum), 0.001e18, "3% fee ghost corner must collapse to the pad");
    }

    // ── Deterministic signed-μ pins ──────────────────────────────────────────

    /// Survivors straddle zero with Σ n·r = −n/2 (μ_true = −0.5, truncated toward zero to 0) —
    /// the exact case where the floored-μ outward-rounding argument flips sign. Containment must
    /// hold through the truncation after the positive extreme is certified away.
    function test_straddleZero_signedMeanTruncation_contains() public {
        _add(-0.05e18 - 1, 1e12, RAY, 1_000_000, 0);
        _add(0.05e18, 1e12, RAY + 7, 1_000_500, 0);
        _add(9e25, 1e12, RAY, 1_001_000, 0); // the removed extreme
        _remove(2);
        _assertContainsLive();
    }

    /// All-negative survivor cohort (negative μ, truncation toward zero from below): containment
    /// holds AND the certified box actually tightens — maxLpRate lifts off the removed positive
    /// ghost corner, pinning that the signed path does real work, not just no-harm.
    function test_negativeMean_containsAndRemovesGhost() public {
        _add(-0.061e18, 2e12, RAY, 1_000_000, 0);
        _add(-0.079e18 - 3, 1e12, RAY, 1_000_500, 0);
        _add(0.05e18, 1e12, RAY, 1_001_000, 0); // positive extreme → ghost corner after removal
        _remove(2);
        _assertContainsLive();
        assertLt(int256(bucket.maxLpRate), int256(0.05e18), "certified max lifted off the ghost corner");
        assertLt(int256(bucket.maxLpRate), 0, "certified max is negative like the survivors");
    }

    /// Regression pin for the 512-bit index-moment form: with n·(idx² mod RAY) ≥ RAY, the
    /// floor-before-multiply form n·⌊idx²/RAY⌋ understates the stored moment (here by exactly
    /// 1000), which undercuts _certHalf's +memberCount pad and can collapse the certified box
    /// onto a point that excludes a survivor. Both the add and the removal mirror must carry the
    /// exact ⌊n·idx²/RAY⌋ value.
    function test_indexSqMoment_exact512BitForm() public {
        uint256 idx = RAY + 1e9; // idx² mod RAY = 1e18; at n = 1e12 the two forms differ by 1000
        _add(0.05e18, 1e12, idx, 1_000_000, 0);
        assertEq(
            bucket.weightedIndexSq,
            Math.mulDiv(uint256(1e12) * idx, idx, RAY),
            "add: exact 512-bit term"
        );
        _add(0.06e18, 5e11, RAY, 1_000_500, 0); // RAY² mod RAY = 0 — this term is exact either way
        _remove(1);
        assertEq(
            bucket.weightedIndexSq,
            Math.mulDiv(uint256(1e12) * idx, idx, RAY),
            "remove mirror: survivor term stays exact"
        );
    }
}

/// @notice Unit-level lower-bound property for _certHalf's survivor-min instantiation (scale 1,
///         divisor k, sqrtRatio = ceilSqrt(k−1)) over ARBITRARY exact moments — not just states
///         reachable through staged buy/remove sequences. This is the one property the tighten
///         path's fallback design does NOT protect (an under-sized half over-tightens the box), so
///         it gets its own direct pin: any inward-flipped rounding inside _certHalf fails here.
contract CertHalfSurvivorMinProperty is Test {
    /// μ − half must never exceed the cohort's true minimum, for any cohort of k values spanning
    /// 1 wei to 1e33 (log-uniform, so dust-beside-whale mixes are common, k up to 60).
    function testFuzz_certHalf_lowerBoundsTrueMin(uint256 kSeed, uint256 xSeed, uint256 eSeed) public pure {
        uint256 k = bound(kSeed, 2, 60);
        uint256 sumSq;
        uint256 n;
        uint256 minX = type(uint256).max;
        for (uint256 i = 0; i < k; i++) {
            uint256 cap = 10 ** (uint256(keccak256(abi.encode(eSeed, i))) % 34);
            uint256 x = bound(uint256(keccak256(abi.encode(xSeed, i))), 1, cap);
            sumSq += x * x;
            n += x;
            if (x < minX) minX = x;
        }
        uint256 mu = n / k;
        uint256 half = PoolInternalsLib._certHalf(sumSq, mu, k, 0, 1, k - 1, 1);
        uint256 samMin = mu > half ? mu - half : 0;
        assertLe(samMin, minX, "survivor-min bound exceeded the true minimum");
    }

    /// Exactness at zero variance: a uniform cohort must collapse to half = 0 (so samMin = μ = the
    /// exact member value). Pins that the outward padding stays a rounding cover, not a fudge that
    /// would also mask a real containment defect behind slack.
    function testFuzz_certHalf_uniformCohortCollapsesExact(uint256 kSeed, uint256 vSeed) public pure {
        uint256 k = bound(kSeed, 2, 1000);
        uint256 v = bound(vSeed, 1, 1e33);
        uint256 half = PoolInternalsLib._certHalf(k * v * v, v, k, 0, 1, k - 1, 1);
        assertEq(half, 0, "zero-variance cohort must collapse to the mean");
    }
}

/// @notice Unit-level containment property for _certHalf's WEIGHTED instantiations — the shape the
///         fee (scale = WAD), lpRate (scale = WAD) and entryIndex (scale = INITIAL_INDEX) axes
///         consume: wSecond = Σ mulDiv(nᵢ, xᵢ², scale) (per-term floored, covered by the
///         +memberCount pad), μ = ⌊Σnᵢxᵢ / N⌋ from the exact linear moments, ratio =
///         (N−nₘᵢₙ)/nₘᵢₙ under the single root. Over ARBITRARY cohorts — not just staged-reachable states —
///         [μ − half, μ + half] must contain every member value on BOTH sides. Uses the true
///         minimum notional as nₘᵢₙ (the tightest ratio any caller may legitimately derive, so the
///         hardest case; real callers only ever use a smaller nₘᵢₙ → wider envelope). Unsigned
///         axes only: the signed rate μ's toward-zero truncation is pinned by the caller-level
///         straddle-zero / negative-mean tests.
contract CertHalfWeightedProperty is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27; // INITIAL_INDEX

    /// Both box bounds contain all members for any weighted cohort: notionals 1 wei to 1e30
    /// (log-uniform, dust-beside-whale), values 0 to 1e27 (log-uniform caps — spans the fee and
    /// index magnitude regimes, zero included), scale drawn from {WAD, INITIAL_INDEX}.
    function testFuzz_certHalf_weightedContainsBothBounds(
        uint256 kSeed, uint256 xSeed, uint256 nSeed, uint256 eSeed
    ) public pure {
        uint256 scale = uint256(keccak256(abi.encode(kSeed, "scale"))) % 2 == 0 ? WAD : RAY;
        uint256 k = bound(kSeed, 2, 40);
        uint256 wSecond;
        uint256 linear;
        uint256 n;
        uint256 nMin = type(uint256).max;
        uint256 minX = type(uint256).max;
        uint256 maxX;
        for (uint256 i = 0; i < k; i++) {
            uint256 x = bound(
                uint256(keccak256(abi.encode(xSeed, i))),
                0,
                10 ** (uint256(keccak256(abi.encode(eSeed, i))) % 28)
            );
            uint256 ni = bound(
                uint256(keccak256(abi.encode(nSeed, i))),
                1,
                10 ** (uint256(keccak256(abi.encode(nSeed, eSeed, i))) % 31)
            );
            wSecond += Math.mulDiv(ni, x * x, scale); // certifiedMomentsOnAdd's exact per-term form
            linear += ni * x; // the exact linear moment (weightedUtilFee / weightedEntryIndex shape)
            n += ni;
            if (ni < nMin) nMin = ni;
            if (x < minX) minX = x;
            if (x > maxX) maxX = x;
        }
        uint256 mu = linear / n;
        uint256 half = PoolInternalsLib._certHalf(wSecond, mu, n, k, scale, n - nMin, nMin);
        uint256 lo = mu > half ? mu - half : 0;
        assertLe(lo, minX, "weighted lo bound excluded the true minimum");
        assertGe(mu + half, maxX, "weighted hi bound excluded the true maximum");
    }

    /// Two members: the weighted Samuelson bound is attained by the lighter one, so the certified
    /// edge on its side must land on its value up to rounding — whichever side it sits. The slack
    /// is the variance overstatement (floored μ: ≤ 2μ+1; memberCount pad + ceil scale-back:
    /// ≤ ⌈4·WAD/N⌉+1) times the ratio, under the root, plus the two ceilings.
    function testFuzz_certHalf_twoMembers_lighterSideExact(
        uint256 nSeed, uint256 mSeed, uint256 xSeed, uint256 ySeed
    ) public pure {
        uint256 nL = bound(nSeed, 1e6, 1e21);
        uint256 nH = nL * bound(mSeed, 2, 1e6);
        uint256 xL = bound(xSeed, 0, 1e18);
        uint256 xH = bound(ySeed, 0, 1e18);
        uint256 n = nL + nH;
        uint256 wSecond = Math.mulDiv(nL, xL * xL, WAD) + Math.mulDiv(nH, xH * xH, WAD);
        uint256 mu = (nL * xL + nH * xH) / n;
        uint256 half = PoolInternalsLib._certHalf(wSecond, mu, n, 2, WAD, nH, nL);
        uint256 slack = Math.sqrt((2 * mu + 3 + Math.ceilDiv(4 * WAD, n)) * Math.ceilDiv(nH, nL), Math.Rounding.Ceil) + 3;
        if (xL <= xH) {
            uint256 lo = mu > half ? mu - half : 0;
            assertLe(lo, xL, "lo excluded the lighter member");
            assertLe(xL - lo, slack, "lo overshoots the lighter member beyond rounding");
        } else {
            assertGe(mu + half, xL, "hi excluded the lighter member");
            assertLe(mu + half - xL, slack, "hi overshoots the lighter member beyond rounding");
        }
    }

    /// 30M at 1.0069% beside 300M at 5.083%: the single root certifies the lighter member's fee
    /// as the floor. Positive control: two separately ceiled roots, ceilSqrt(var)·ceilSqrt(10),
    /// put it at ~0.025% — a quarter wider, since ceilSqrt(10) = 4.
    function test_certHalf_unequalPair_singleRootRecoversFloor() public pure {
        uint256 nS = 30_000_000e6;
        uint256 nL = 300_000_000e6;
        uint256 fS = 1.0069e16;
        uint256 fL = 5.083e16;
        uint256 n = nS + nL;
        uint256 wSecond = Math.mulDiv(nS, fS * fS, WAD) + Math.mulDiv(nL, fL * fL, WAD);
        uint256 mu = (nS * fS + nL * fL) / n;
        uint256 half = PoolInternalsLib._certHalf(wSecond, mu, n, 2, WAD, nL, nS);
        assertLe(mu - half, fS, "floor excluded the survivor");
        assertApproxEqAbs(mu - half, fS, 1e6, "single root lands on the survivor's fee");

        uint256 varUp = Math.mulDiv(wSecond + 2, WAD, n, Math.Rounding.Ceil) - mu * mu;
        uint256 split = Math.sqrt(varUp, Math.Rounding.Ceil) * Math.sqrt(Math.ceilDiv(nL, nS), Math.Rounding.Ceil);
        assertLt(mu - split, 0.0003e18, "split form floor sits near zero (positive control)");
    }
}

/// @notice Unit-level properties of PoolInternalsLib._certHalfRaw — the entry-time axis's fused
///         half-width from RAW moments (wFirst = Σnᵢxᵢ, wSecond = Σnᵢxᵢ²). Containment on both
///         sides over arbitrary weighted cohorts (dust-beside-whale notionals, 40-bit values),
///         EXACT translation invariance (the reason the axis left _certHalf: the split form's ⌊μ⌋²
///         floor loss scales with μ), zero-variance collapse, and a production-cohort positive
///         control on the split form's phantom.
contract CertHalfRawProperty is Test {
    /// k members, values in [shift, shift + 2^40), notionals 1 wei to 1e30 (log-uniform).
    function _cohort(
        uint256 kSeed,
        uint256 xSeed,
        uint256 nSeed,
        uint256 shift
    )
        internal
        pure
        returns (uint256 wSecond, uint256 wFirst, uint256 n, uint256 nMin, uint256 minX, uint256 maxX)
    {
        uint256 k = bound(kSeed, 2, 40);
        nMin = type(uint256).max;
        minX = type(uint256).max;
        for (uint256 i = 0; i < k; i++) {
            uint256 x = bound(uint256(keccak256(abi.encode(xSeed, i))), 0, (1 << 40) - 1) + shift;
            uint256 ni = bound(
                uint256(keccak256(abi.encode(nSeed, i))),
                1,
                10 ** (uint256(keccak256(abi.encode(nSeed, xSeed, i))) % 31)
            );
            wSecond += ni * x * x;
            wFirst += ni * x;
            n += ni;
            if (ni < nMin) nMin = ni;
            if (x < minX) minX = x;
            if (x > maxX) maxX = x;
        }
    }

    function testFuzz_certHalfRaw_containsBothBounds(uint256 kSeed, uint256 xSeed, uint256 nSeed) public pure {
        (uint256 wSecond, uint256 wFirst, uint256 n, uint256 nMin, uint256 minX, uint256 maxX) = _cohort(
            kSeed,
            xSeed,
            nSeed,
            0
        );
        uint256 mu = wFirst / n;
        uint256 half = PoolInternalsLib._certHalfRaw(wSecond, wFirst, n, n - nMin, nMin);
        assertLe(mu > half ? mu - half : 0, minX, "raw lo bound excluded the true minimum");
        assertGe(mu + half, maxX, "raw hi bound excluded the true maximum");
    }

    /// Shifting every value by one constant leaves the half-width bit-identical: the shift adds
    /// only integer terms inside the fused form's single floor.
    function testFuzz_certHalfRaw_translationInvariant(
        uint256 kSeed,
        uint256 xSeed,
        uint256 nSeed,
        uint256 shiftSeed
    ) public pure {
        uint256 shift = bound(shiftSeed, 1, 1 << 40);
        (uint256 s0, uint256 f0, uint256 n, uint256 nMin, , ) = _cohort(kSeed, xSeed, nSeed, 0);
        (uint256 s1, uint256 f1, , , , ) = _cohort(kSeed, xSeed, nSeed, shift);
        assertEq(
            PoolInternalsLib._certHalfRaw(s1, f1, n, n - nMin, nMin),
            PoolInternalsLib._certHalfRaw(s0, f0, n, n - nMin, nMin),
            "half-width moved with the anchor"
        );
    }

    function testFuzz_certHalfRaw_uniformCohortCollapsesExact(uint256 kSeed, uint256 vSeed, uint256 nSeed) public pure {
        uint256 k = bound(kSeed, 2, 1000);
        uint256 v = bound(vSeed, 0, 1 << 40);
        uint256 n;
        uint256 wFirst;
        uint256 wSecond;
        for (uint256 i = 0; i < k; i++) {
            uint256 ni = bound(uint256(keccak256(abi.encode(nSeed, i))), 1, 1e30);
            n += ni;
            wFirst += ni * v;
            wSecond += ni * v * v;
        }
        uint256 half = PoolInternalsLib._certHalfRaw(wSecond, wFirst, n, k - 1, 1);
        assertEq(half, 0, "zero-variance cohort must collapse to the mean");
    }

    /// Production cohort (the live kUSD 1d bucket: six members spanning 22 minutes at their real
    /// entry timestamps). The split form certifies a half-width two orders of magnitude wider than
    /// the fused one — wider than the bucket's whole 4 h entry window, so it could never tighten.
    function test_certHalfRaw_liveCohort_splitFormPhantom() public pure {
        uint256[6] memory n = [uint256(192_360_810e6), 77_819_219e6, 236_571_396e6, 118_285e6, 447_072_700e6, 55_634_401e6];
        uint256[6] memory dt = [uint256(0), 236, 570, 596, 638, 1348];
        uint256 N;
        uint256 wFirst;
        uint256 wSecond;
        uint256 nMin = type(uint256).max;
        for (uint256 i = 0; i < 6; i++) {
            uint256 t = 1_788_183_949 + dt[i];
            N += n[i];
            wFirst += n[i] * t;
            wSecond += n[i] * t * t;
            if (n[i] < nMin) nMin = n[i];
        }
        uint256 sr = Math.sqrt(Math.ceilDiv(N - nMin, nMin), Math.Rounding.Ceil);
        uint256 split = PoolInternalsLib._certHalf(wSecond, wFirst / N, N, 6, 1, N - nMin, nMin);
        uint256 fused = PoolInternalsLib._certHalfRaw(wSecond, wFirst, N, N - nMin, nMin);
        assertLe(fused, 1348 * sr, "fused half must sit at the true-spread scale");
        assertGt(split, 100 * fused, "split form should carry the epoch phantom (positive control)");
    }
}

/// @notice Unit-level properties of PoolInternalsLib.capSurplusOf — the derivation the whole
///         cap-surplus axis (maintenance, certification, and every buyer-cap reconstruction)
///         rests on. Proven over ARBITRARY inputs, not just staged-reachable states:
///         the returned d' must (1) never overstate the posted cap when consumed
///         (calculateBuyerCollateral at feeSum + d' stays <= the collateral), (2) recover at
///         least the surplus the collateral was actually sized with (effectiveness — this is
///         what closes the paired-collateral burn haircut), and (3) be MAXIMAL (one more wei of
///         rate exceeds the collateral), pinning the inversion as exact rather than padded.
contract CapSurplusOfProperty is Test {
    /// Production shape: collateral sized off (rate, feeSum + s) for a genuine pair-basis
    /// surplus s >= 0 (s == 0 is the unpaired / own-quote-larger case).
    function testFuzz_capSurplusOf_soundTightMaximal(
        uint256 nSeed, int256 bSeed, uint256 fSeed, uint256 sSeed, uint256 tSeed, uint256 lSeed
    ) public pure {
        uint256 n = bound(nSeed, 1, 1e33);
        int256 b = bound(bSeed, -1e26, 1e26);
        uint256 f = bound(fSeed, 0, 1e27);
        uint256 s = bound(sSeed, 0, 1e26);
        // Full createMarket envelope: term in [bucketInterval floor, MAX_SWAP_TERM] (E704/E715),
        // leverage in [1, MAX_LEVERAGE] (E713 bars only zero — sub-WAD leverage is legal, and it
        // is the regime where the inversion's rtfMax exceeds the posted collateral).
        uint256 t = bound(tSeed, 1200, 10 * 365 days);
        uint256 lev = bound(lSeed, 1, 12e18);

        uint256 col = SwapFormulas.calculateBuyerCollateral(n, b, f + s, 0, t, lev);
        uint256 d = PoolInternalsLib.capSurplusOf(col, n, b, f, t, lev);

        // (1) SOUND: reconstructing the cap at feeSum + d never exceeds the posted collateral.
        assertLe(
            SwapFormulas.calculateBuyerCollateral(n, b, f + d, 0, t, lev),
            col,
            "capSurplusOf overstated the posted cap"
        );
        // (2) EFFECTIVE: at least the sized-in surplus is recovered (quantization can only add).
        assertGe(d, s, "capSurplusOf lost the sized-in surplus");
        // (3) MAXIMAL: one more wei of rate-sum exceeds the collateral — the inversion is exact.
        assertGt(
            SwapFormulas.calculateBuyerCollateral(n, b, f + d + 1, 0, t, lev),
            col,
            "capSurplusOf is not maximal"
        );
    }

    /// Degraded shape: collateral BELOW the own-basis requirement (unreachable through buySwap,
    /// which always sizes off the larger-magnitude quote) must clamp to a zero surplus — the
    /// axis never manufactures headroom from an under-collateralized input.
    function testFuzz_capSurplusOf_underCollateralizedClampsToZero(
        uint256 nSeed, int256 bSeed, uint256 fSeed, uint256 tSeed, uint256 lSeed, uint256 cutSeed
    ) public pure {
        uint256 n = bound(nSeed, 1, 1e33);
        int256 b = bound(bSeed, -1e26, 1e26);
        uint256 f = bound(fSeed, 0, 1e27);
        uint256 t = bound(tSeed, 1200, 10 * 365 days); // full createMarket envelope, see above
        uint256 lev = bound(lSeed, 1, 12e18);

        uint256 baseline = SwapFormulas.calculateBuyerCollateral(n, b, f, 0, t, lev);
        uint256 col = bound(cutSeed, 0, baseline > 0 ? baseline - 1 : 0);
        uint256 d = PoolInternalsLib.capSurplusOf(col, n, b, f, t, lev);
        // d > 0 would claim calc(f + d) <= col < baseline = calc(f) — impossible by monotonicity,
        // so the clamp must land exactly at zero.
        assertEq(d, 0, "under-collateralized input must clamp to zero surplus");
    }
}
