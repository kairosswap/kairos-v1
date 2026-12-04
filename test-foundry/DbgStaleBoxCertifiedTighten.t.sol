// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { console } from "forge-std/console.sol";

/// @notice PROBE (CI-excluded): the design harness behind the SHIPPED moment-certified box
///         tightening (PoolInternalsLib.certifiedBoxTighten, fed by Types.Bucket's
///         weightedLpRateSq / weightedIndexSq / minMemberNotional). Measures what the
///         post-liquidation stale-box survivor tax (DbgStaleBoxBracketTax: 75bp) becomes under
///         the "Samuelson repack": on removal, every surviving member lies within σ_w·√(n−1) of
///         the notional-weighted mean per box dimension (Samuelson's inequality, equal-weight
///         form), with mean/variance from maintained first/second moments. The certified box
///         intersects the stale box (two supersets → still a superset), so it can only tighten,
///         never break containment.
///
///         The harness pre-dates the production moments and still SIMULATES its second moments
///         from the survivors' swap structs (exact Σ nᵢ·dᵢ², including a fee moment production
///         does not maintain), applying certified boxes to a MEMORY copy priced through the
///         production chain (decodeBoxes → DualCornerParams → priceBucketForPool). The live-path
///         regression with real storage moments is BucketCertifiedTighten.t.sol (CI-enforced);
///         keep this probe for exploring moment variants the shipped set doesn't carry.
///
///         Arms (per variant): B-stale (survivors, ghost corner kept — the pre-certifier
///         baseline), B-cert (survivors, Samuelson∩stale box), C-fresh (extreme never existed —
///         the target).
contract DbgStaleBoxCertifiedTighten is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;

    uint32 internal constant TERM = 90 days;
    uint32 internal constant NB = 25;
    uint32 internal constant BI = (uint32(TERM) + 5) / 6;
    uint64 internal lev = 4e18; // parameterized: base finding at 4x, 2x variant per test
    int256 internal floatRate = 0.05e18; // reference (floating) rate over the bucket's life
    int256 internal constant R_HI = 0.079e18; // the cap-binding extreme that gets removed
    uint256 internal constant EXIT_AT = 60 days;
    int256 internal constant FAIR_RATE = 0.065e18; // fixed across arms — isolates the box effect

    function _freshOracles() internal {
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        rpO.setValue(0);
        baseO.setCompoundedQuote(true);
        refO.setValue(floatRate);
        baseO.setValue(0.05e18);
        floatBaseO.setValue(0.05e18);
    }

    /// @dev Stages survivors at `survRates` (one band, one window), optionally the R_HI extreme,
    ///      which optionally early-exits at day 60 (shares removeSwapFromBucket with liquidation).
    ///      Valued at TERM - 1 day, floating flat at 5%.
    function _stage(int256[] memory survRates, bool withHi, bool exitHi)
        internal
        returns (bytes32 mkt, bytes32[] memory survIds)
    {
        _freshOracles();
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            lev, TERM, 0, 0.9e18, 0, true, DEFAULT_EARLY_EXIT_FEE, 0, NB, BI,
            address(rpO), address(rpO), false, 1, Types.RateConvention.Cumulative, 0, false, address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, mkt, 500_000e6);
        _supplyCollateral(lp2, mkt, 500_000e6);
        survIds = new bytes32[](survRates.length);
        for (uint256 i = 0; i < survRates.length; i++) {
            baseO.setValue(survRates[i]);
            floatBaseO.setValue(survRates[i]);
            if (i == 0) swapCore.updateMarketRateIndex(mkt);
            survIds[i] = _buySwap(buyer1, mkt, 1_000_000e6);
        }
        bytes32 hiId;
        if (withHi) {
            baseO.setValue(R_HI);
            floatBaseO.setValue(R_HI);
            hiId = _buySwap(buyer2, mkt, 1_000_000e6);
        }
        refO.setValue(floatRate);
        if (exitHi) {
            _advanceTime(EXIT_AT);
            swapCore.updateMarketRateIndex(mkt);
            baseO.setValue(0.065e18);
            Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
            reqs[0] = Types.ExitRequest({ swapId: hiId, minExitAmount: 0 });
            vm.prank(buyer2);
            swapCore.exitSwapEarly(reqs, buyer2);
            _advanceTime(TERM - 1 days - EXIT_AT);
        } else {
            _advanceTime(TERM - 1 days);
        }
        swapCore.updateMarketRateIndex(mkt);
    }

    // ── Samuelson certification (simulated maintained moments) ───────────────

    struct SwapProfile {
        uint256 notional;
        int256 lpRate; // BUY_FIXED: swapRate
        uint256 entryTime;
        uint256 entryIndex;
        uint256 utilFee;
        uint256 riskPremium;
    }

    function _profile(bytes32 swapId) internal view returns (SwapProfile memory p) {
        (, , , , , uint256 notional, , int256 swapRate, uint256 entryTs, uint256 entryIdx, , uint256 utilFee, uint256 riskPremium, ) =
            swapCore.swapPositions(swapId);
        p.notional = notional;
        p.lpRate = swapRate; // BUY_FIXED market: lpRate == swapRate
        p.entryTime = entryTs;
        p.entryIndex = entryIdx;
        p.utilFee = utilFee;
        p.riskPremium = riskPremium;
    }

    /// @dev Certified [lo, hi] for one unsigned dimension from simulated moments: notional-weighted
    ///      mean ± σ_w·√(n−1) (+1 outward for integer rounding), intersected by the caller.
    function _certDim(uint256[] memory vals, uint256[] memory nots, uint256 n)
        internal
        pure
        returns (uint256 lo, uint256 hi)
    {
        uint256 N;
        uint256 s1;
        for (uint256 i = 0; i < vals.length; i++) {
            N += nots[i];
            s1 += nots[i] * vals[i];
        }
        uint256 mu = s1 / N;
        uint256 ss; // Σ nᵢ·(dᵢ − μ)² — what E[d²]−μ² recovers from a maintained Σ nᵢ·dᵢ² moment
        for (uint256 i = 0; i < vals.length; i++) {
            uint256 d = vals[i] > mu ? vals[i] - mu : mu - vals[i];
            ss += nots[i] * d * d;
        }
        uint256 varW = ss / N;
        uint256 half = Math.sqrt(varW * (n - 1)) + 1;
        lo = mu > half ? mu - half : 0;
        hi = mu + half;
    }

    /// @dev Overwrites bucket box fields with (Samuelson ∩ stale). Also sanity-asserts every
    ///      survivor's true value stays inside the certified box (containment self-check).
    function _certifyBoxes(Types.Bucket memory b, bytes32[] memory survIds) internal view {
        uint256 n = survIds.length;
        SwapProfile[] memory ps = new SwapProfile[](n);
        uint256[] memory nots = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            ps[i] = _profile(survIds[i]);
            nots[i] = ps[i].notional;
        }
        uint256[] memory vals = new uint256[](n);
        uint256 lo;
        uint256 hi;

        // lpRate (signed in general; positive throughout this probe)
        for (uint256 i = 0; i < n; i++) vals[i] = uint256(ps[i].lpRate);
        (lo, hi) = _certDim(vals, nots, n);
        for (uint256 i = 0; i < n; i++) require(uint256(ps[i].lpRate) >= lo && uint256(ps[i].lpRate) <= hi, "rate esc");
        if (int128(int256(lo)) > b.minLpRate) b.minLpRate = int128(int256(lo));
        if (int128(int256(hi)) < b.maxLpRate) b.maxLpRate = int128(int256(hi));

        // entryTime
        for (uint256 i = 0; i < n; i++) vals[i] = ps[i].entryTime;
        (lo, hi) = _certDim(vals, nots, n);
        for (uint256 i = 0; i < n; i++) require(ps[i].entryTime >= lo && ps[i].entryTime <= hi, "time esc");
        if (uint40(lo) > b.minEntryTime) b.minEntryTime = uint40(lo);
        if (uint40(hi) < b.maxEntryTime) b.maxEntryTime = uint40(hi);

        // entryIndex (simulated maintained Σ n·idx² moment)
        for (uint256 i = 0; i < n; i++) vals[i] = ps[i].entryIndex;
        (lo, hi) = _certDim(vals, nots, n);
        for (uint256 i = 0; i < n; i++) require(ps[i].entryIndex >= lo && ps[i].entryIndex <= hi, "idx esc");
        if (uint112(lo) > b.minEntryIndex) b.minEntryIndex = uint112(lo);
        if (uint112(hi) < b.maxEntryIndex) b.maxEntryIndex = uint112(hi);

        // feeSum = utilFee + riskPremium (simulated; premium is zero throughout this probe)
        for (uint256 i = 0; i < n; i++) vals[i] = ps[i].utilFee + ps[i].riskPremium;
        (lo, hi) = _certDim(vals, nots, n);
        for (uint256 i = 0; i < n; i++) {
            require(ps[i].utilFee + ps[i].riskPremium >= lo && ps[i].utilFee + ps[i].riskPremium <= hi, "fee esc");
        }
        if (uint128(lo) > b.minFeeSum) b.minFeeSum = uint128(lo);
        if (uint128(hi) < b.maxFeeSum) b.maxFeeSum = uint128(hi);
    }

    // ── Production pricing chain on a (possibly modified) memory bucket ──────

    function _price(Types.Bucket memory b, uint256 bucketId, uint256 oracleIdx, uint256 nowT)
        internal
        view
        returns (SwapFormulas.BucketPriceResult memory pr)
    {
        BucketBoundsLib.Ctx memory ctx = BucketBoundsLib.Ctx({
            swapTerm: TERM,
            rateType: Types.RateType.BUY_FIXED,
            projectedRate: FAIR_RATE,
            oracleIndex: oracleIdx,
            convention: Types.RateConvention.Cumulative,
            accruedOnly: true,
            compoundAccruedBase: true,
            currentTime: nowT,
            leverageMultiplier: lev,
            liquidationIncentive: 0
        });
        BucketBoundsLib.Boxes memory bx = BucketBoundsLib.decodeBoxes(b, ctx);
        SwapFormulas.DualCornerParams memory dp;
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
        dp.rateType = Types.RateType.BUY_FIXED;
        dp.oracleIndex = oracleIdx;
        dp.convention = Types.RateConvention.Cumulative;
        dp.currentTime = nowT;
        dp.leverageMultiplier = lev;
        dp.liquidationIncentive = 0;
        dp.accruedCompound = true;
        dp.fairProjectedRate = FAIR_RATE;
        bool narrow = Utils.isNarrowBand(bucketId % Utils.NUM_RATE_BANDS, Types.RateConvention.Cumulative);
        pr = SwapFormulas.priceBucketForPool(dp, b, narrow);
        // Bracket path PER MARK: priceBucketForPool leaves an unflagged mark's trio outputs unset;
        // compose them exactly as _activeBucketBounds does.
        SwapFormulas.DualResult memory r = pr.dual;
        if (pr.nettedFlags & SwapFormulas.NETTED_ACCRUED == 0) {
            (int256 accLo, int256 aHi) = BucketBoundsLib.composeBounds(
                r.accruedLo, r.accruedHi, r.accGainOvershoot, r.capPoolMin, r.capPoolMax, b.memberCount,
                0, true, b.totalBuyerCollateral, b.totalPoolBacking
            );
            pr.mintUpper = aHi;
            pr.accruedLower = accLo;
        }
        if (pr.nettedFlags & SwapFormulas.NETTED_FAIR == 0) {
            (int256 fairLo, ) = BucketBoundsLib.composeBounds(
                r.fairLo, r.fairHi, r.fairGainOvershoot, r.capPoolMin, r.capPoolMax, b.memberCount,
                0, false, b.totalBuyerCollateral, b.totalPoolBacking
            );
            pr.fairLower = fairLo;
        }
    }


    function _debugBox(string memory tag, Types.Bucket memory b) internal pure {
        console.log(tag);
        console.log("  rate lo/hi:");
        console.logInt(int256(b.minLpRate));
        console.logInt(int256(b.maxLpRate));
        console.log("  feeSum lo/hi:", uint256(b.minFeeSum), uint256(b.maxFeeSum));
        console.log("  idx lo/hi:", uint256(b.minEntryIndex), uint256(b.maxEntryIndex));
        console.log("  time lo/hi:", uint256(b.minEntryTime), uint256(b.maxEntryTime));
        console.log("  backing buyer/pool:", b.totalBuyerCollateral, b.totalPoolBacking);
    }

    // ── The measurement ──────────────────────────────────────────────────────

    function _measure(string memory label, int256[] memory survRates) internal {
        // Arm B: extreme joined then exited (stale box). Priced at ITS OWN valuation instant
        // (TERM - 1 day on its own clock) before arm C's staging advances time.
        (bytes32 mktB, bytes32[] memory survB) = _stage(survRates, true, true);
        SwapProfile memory anchor = _profile(survB[0]);
        uint256 bucketId = Utils.getBucketId(anchor.entryTime, anchor.lpRate, BI, NB, Types.RateConvention.Cumulative);
        Types.Bucket memory bStale = _bucketAt(mktB, bucketId);
        Types.Bucket memory bCert = _bucketAt(mktB, bucketId);
        _certifyBoxes(bCert, survB);
        (uint256 idxB, , , ) = swapCore.getOracleIndexData(address(refO));
        uint256 nowB = block.timestamp;
        uint256 fairPx = swapCore.getPoolSharePrice(mktB);
        uint256 burnPx = swapCore.getPoolBurnPrice(mktB);
        (uint256 shares, , ) = _getPoolMetrics(mktB);
        SwapFormulas.BucketPriceResult memory prS = _price(bStale, bucketId, idxB, nowB);
        SwapFormulas.BucketPriceResult memory prX = _price(bCert, bucketId, idxB, nowB);

        // Arm C: extreme never existed (fresh box), priced at its own instant.
        (bytes32 mktC, bytes32[] memory survC) = _stage(survRates, false, false);
        SwapProfile memory anchorC = _profile(survC[0]);
        Types.Bucket memory bFresh = _bucketAt(mktC, Utils.getBucketId(anchorC.entryTime, anchorC.lpRate, BI, NB, Types.RateConvention.Cumulative));
        (uint256 idxC, , , ) = swapCore.getOracleIndexData(address(refO));
        SwapFormulas.BucketPriceResult memory prF = _price(bFresh, Utils.getBucketId(anchorC.entryTime, anchorC.lpRate, BI, NB, Types.RateConvention.Cumulative), idxC, block.timestamp);

        console.log(label);
        console.log(
            "  nettedFlags (1=acc,2=fair)  stale / cert / fresh:",
            uint256(prS.nettedFlags), uint256(prX.nettedFlags), uint256(prF.nettedFlags)
        );
        console.log("  mintUpper    stale:", uint256(prS.mintUpper >= 0 ? prS.mintUpper : -prS.mintUpper));
        console.log("  fairLower    stale / cert / fresh:");
        console.logInt(prS.fairLower);
        console.logInt(prX.fairLower);
        console.logInt(prF.fairLower);
        console.log("  accruedLower stale / cert / fresh:");
        console.logInt(prS.accruedLower);
        console.logInt(prX.accruedLower);
        console.logInt(prF.accruedLower);

        // Gap recovery: how much of the stale→fresh lower-bound gap the certified box closes.
        int256 gapFair = prF.fairLower - prS.fairLower;
        int256 gotFair = prX.fairLower - prS.fairLower;
        int256 gapAcc = prF.accruedLower - prS.accruedLower;
        int256 gotAcc = prX.accruedLower - prS.accruedLower;
        if (gapFair > 0) console.log("  fair-leg gap recovered (%):", uint256(gotFair * 100 / gapFair));
        if (gapAcc > 0) console.log("  accrued-leg gap recovered (%):", uint256(gotAcc * 100 / gapAcc));

        // Share-price conversion on arm B: counterfactual burn with the certified deltas applied.
        uint256 dBurn = uint256(gotFair < gotAcc ? gotFair : gotAcc); // burn floor rides min(fair, accrued)
        uint256 burnCert = burnPx + Math.mulDiv(dBurn, 1e18, shares);
        uint256 bpsStale = fairPx > burnPx ? ((fairPx - burnPx) * 10000) / fairPx : 0;
        uint256 bpsCert = fairPx > burnCert ? ((fairPx - burnCert) * 10000) / fairPx : 0;
        console.log("  exit tax bps  stale -> certified:", bpsStale, bpsCert);
    }

    function test_certifiedTighten_baseScenario() public {
        int256[] memory r = new int256[](2);
        r[0] = 0.061e18;
        r[1] = 0.065e18;
        _measure("== BASE 4x (survivors 6.1/6.5, extreme 7.9 removed; the 75bp scenario) ==", r);
        lev = 3.5e18;
        _measure("== BASE 3.5x (launch leverage) ==", r);
        lev = 2.5e18;
        _measure("== BASE 2.5x ==", r);
        lev = 2e18;
        _measure("== BASE 2x ==", r);
    }

    function test_certifiedTighten_tightCohort() public {
        int256[] memory r = new int256[](2);
        r[0] = 0.064e18;
        r[1] = 0.065e18;
        _measure("== TIGHT COHORT 4x (survivors 6.4/6.5) ==", r);
        lev = 2e18;
        _measure("== TIGHT COHORT 2x ==", r);
    }

    function test_certifiedTighten_fourSurvivors() public {
        int256[] memory r = new int256[](4);
        r[0] = 0.061e18;
        r[1] = 0.063e18;
        r[2] = 0.065e18;
        r[3] = 0.067e18;
        _measure("== FOUR SURVIVORS 4x (6.1/6.3/6.5/6.7) ==", r);
        lev = 3.5e18;
        _measure("== FOUR SURVIVORS 3.5x (launch leverage) ==", r);
        lev = 2.5e18;
        _measure("== FOUR SURVIVORS 2.5x ==", r);
        lev = 2e18;
        _measure("== FOUR SURVIVORS 2x ==", r);
    }

    /// Survivor-COUNT axis at 2x: six survivors, mild divergence (floating 5%). If "moot at 2x"
    /// holds against count alone, everything still nets.
    function test_certifiedTighten_sixSurvivors_2x() public {
        lev = 2e18;
        int256[] memory r = new int256[](6);
        r[0] = 0.061e18;
        r[1] = 0.063e18;
        r[2] = 0.065e18;
        r[3] = 0.067e18;
        r[4] = 0.069e18;
        r[5] = 0.071e18;
        _measure("== SIX SURVIVORS 2x, float 5% ==", r);
    }

    /// DIVERGENCE axis at 2x: same base cohort, floating drifts to 4% instead of 5% — the ghost
    /// 7.9% corner's loss (3.9%) crosses the 2x cap threshold (~minRate/2 = 3.05%) while the
    /// survivors (2.1-2.5%) stay well under: the pure artifact returns at 2x.
    function test_certifiedTighten_base_2x_float4() public {
        lev = 2e18;
        floatRate = 0.04e18;
        int256[] memory r = new int256[](2);
        r[0] = 0.061e18;
        r[1] = 0.065e18;
        _measure("== BASE 2x, float 4% (divergence axis) ==", r);
    }
}
