// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/lib/Utils.sol";
import "../mocks/MockOracle.sol";
import { console } from "forge-std/console.sol";

/// @notice PROBE (CI-excluded via --no-match-contract "Dbg"): measures the LP mint/burn round-trip tax
///         that the FEE-BANDING change would remove — banding BUY_FIXED by `baseRate` instead of the
///         fee-inclusive `swapRate` (= base + utilFee + riskPremium). Both market sides then band on
///         baseRate, moving fee/premium dispersion OUT of the convex directional bounds.
///
///         WHY THIS IS THE RIGHT SIGNAL (and where it is NOT). ProdBucketNettingTax already proves that
///         a 1%-fee-slope heterogeneous BUY_FIXED bucket NETS to <=2 bps today: the 32-corner netting
///         path + nettingMargin absorb the fee-widened rate box. So the change buys ~nothing for a book
///         whose fee-inflated swapRate stays inside its narrow band. The real, prod-relevant cost the
///         change removes is the OPEN-CAP CROSSING: when the risk premium inflates swapRate past the 18.5%
///         Cumulative open cap (band 7 = BRACKET) even though baseRate is band-interior (band 6 = NET).
///         Today those swaps take the aggregate-collateral bracket (~2x bucket util, thousands of bps);
///         banded by baseRate they would net.
///
///         DESIGN. baseRate is held CONSTANT at 15% (band 6, nets) across every scenario; only the risk
///         premium is dispersed, so the sole variable is where swapRate lands. Because the base is
///         identical everywhere, the within-band control (scenario 1) IS the post-change regime for
///         scenarios 2-3 (banded by baseRate == 15% == band 6) — an in-harness before/after with no
///         recompile. Per-swap the log prints `swapRate -> band (regime)  vs  baseRate -> band (regime)`,
///         making the rescued swaps explicit. Sizing mirrors BucketBandWidenTaxTradeoff (LEV 2, ~60%
///         util) so the bracket tax is visible; absolute bps are inflated by concentration — the SIGN
///         and the current-vs-control DELTA are what transfer.
///
///         FINDINGS (LEV 2, ~60% util, 40d mid-life, Cumulative, base 15% held constant; rt = mint-burn
///         bps, "lower" = fair-burn = the banding tax, "upper" = convexity floor present everywhere.
///         Bands per the 9-band geometric ladder: 15% base = band 6 (12.15,18.5] NET, >18.5% = band 7
///         Cumulative open cap BRACKET. rt figures for 2/3 are the CURRENT post-change measurements; the
///         ~2503/931 are the historical pre-change baseline the change removed):
///           1 CONTROL within-band (swapRate 15.2-17.1%, all band 6) : rt   34 (lower 0) — already nets
///           2 HEADLINE premium>cap (swapRate 19.0-22.1%, all band 7): rt   31 (lower 0) — base-banded NET
///           3 STRADDLE (swapRate 17.0-20.1%, 4 band6 / 4 band7)     : rt   32 (lower 0) — base-banded NET
///           4 REFERENCE base-banded (rp 0, swapRate ~15%, band 6)   : rt   35 (lower 0) — nets
///         Base is 15% (band 6) in EVERY scenario, so all four band identically to 1/4 (~34 bps). The
///         change removed ~2469 bps (scenario 2) and ~897 bps (scenario 3) of round-trip tax vs the
///         pre-change baseline, driven PURELY by the risk premium crossing the 18.5% open cap — and buys
///         ~nothing within-band (1/4 already net, lower=0), confirming the effect is open-cap avoidance,
///         not a universal haircut. Absolute bps inflated by concentration (~60% util, one bucket); at a
///         realistic ~10% bucket share divide by ~6 (still hundreds of bps on the over-cap book). Net
///         positive wherever a market's risk premium can push swapRate over the cap; the only regression
///         is negative-base Spot markets (baseRate<=0 -> band 0), not exercised here (documented cost).
///
///         POST-CHANGE (the fee-banding change is now applied): scenarios 2 and 3 measure ~31 bps (both
///         band by baseRate 15% == band 6, netting exactly like the controls) — the ~2503/931 bps above
///         are the historical pre-change baseline. tests 2/3 now assert netting (rt <= 100) as permanent
///         open-cap-avoidance regression guards.
///
///         RIGOROUS CONFIRMATION (optional second step). The true after-state keeps the premium (charged,
///         but banded out and accrued linearly via weightedFeeTime) — a fortiori it nets, since fee
///         dispersion IN the box already nets (ProdBucketNettingTax). To measure the real after directly:
///         apply the fee-banding change to production (lpRateOf/PoolInternalsLib:148/VirtualShareLib:323
///         -> swap.baseRate; drop BucketBoundsLib._baseBox reconstruction; re-route SwapFormulas:918 fee
///         terms), recompile, and rerun scenarios 2-3 — they should collapse onto scenario 1's number.
contract DbgFeeBandingTaxTradeoff is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt;

    uint64 internal constant LEV = 2e18;
    uint32 internal constant TERM = 90 days;
    uint32 internal constant BI = 15 days; // 15*6 = 90d >= 90d (E729)
    uint32 internal constant NBUCK = 11; // 11*13 = 143d >= 90d+13d (E705)
    uint256 internal constant LP_SUPPLY = 120_000e6; // ~60% util at the notional below (mirrors band-widen)
    uint256 internal constant BUY_NOTIONAL = 300_000e6;
    uint256 internal constant K = 8; // staggered buys per cohort (entry-time + index heterogeneity)
    uint256 internal constant STAGGER = 6 days; // span < 1 bucket so all share a time bucket
    uint256 internal constant MIDLIFE = 40 days;
    uint256 internal constant PROBE = 10_000e6;
    int256 internal constant BASE = 0.15e18; // band 6 (12.15,18.5], NETTING — constant across every scenario
    uint256 internal constant SLOPE = 0.01e18; // prod 1% utilization-fee slope

    address internal prober = makeAddr("feeBandProber");
    bytes32[] internal ids; // the last-seeded cohort, for per-swap regime printing

    function _mkMarket() internal {
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        refO.setValue(BASE);
        baseO.setValue(BASE);
        baseO.setCompoundedQuote(true); // Cumulative BUY_FIXED reads the compounded-equivalent quote (E613/E614)
        floatBaseO.setValue(BASE);
        rpO.setValue(0);
        (mkt,) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            LEV, TERM, SLOPE, 0.7e18, 0, false, DEFAULT_EARLY_EXIT_FEE, DEFAULT_LIQ_INCENTIVE,
            NBUCK, BI, address(rpO), address(rpO), false, 1,
            Types.RateConvention.Cumulative, 0, false, address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, mkt, LP_SUPPLY);
        _advanceAndPoke(1 hours + 1); // season the seed (near-zero utilization fee on subsequent buys)
    }

    function _advanceAndPoke(uint256 secs) internal {
        _advanceTime(secs);
        vm.roll(block.number + 1);
        swapCore.updateMarketRateIndex(mkt);
    }

    /// @dev K staggered buys at CONSTANT base (BASE), with the risk premium ramped across `rps` so the
    ///      fee-inclusive swapRate disperses while the base rate stays a single point. Spread over
    ///      STAGGER (< 1 bucket) so the cohort cohabits one time bucket with heterogeneous entry indices.
    function _seedCohort(int256[K] memory rps) internal {
        delete ids;
        for (uint256 i = 0; i < K; i++) {
            rpO.setValue(rps[i]);
            ids.push(_buySwap(buyer1, mkt, BUY_NOTIONAL));
            if (i + 1 < K) _advanceAndPoke(STAGGER / (K - 1));
        }
    }

    function _regime(int256 rate) internal pure returns (string memory) {
        uint256 band = Utils.rateBandIndex(rate, Types.RateConvention.Cumulative);
        bool nets = Utils.isNarrowBand(band, Types.RateConvention.Cumulative);
        return string.concat("band ", vm.toString(band), nets ? " NET" : " BRACKET");
    }

    /// @dev Print, per swap: the CURRENT banding key (swapRate) vs the PROPOSED key (baseRate), so the
    ///      rescued swaps (swapRate -> BRACKET but baseRate -> NET) are explicit.
    function _printRegimes() internal view {
        for (uint256 i = 0; i < ids.length; i++) {
            (,,,,,, int256 br, int256 sr,,,,,,) = swapCore.swapPositions(ids[i]);
            console.log(string.concat(
                "   swap ", vm.toString(i),
                " | swapRate ", vm.toString(uint256(sr) / 1e14), "bps -> ", _regime(sr),
                "  vs  baseRate ", vm.toString(uint256(br) / 1e14), "bps -> ", _regime(br)
            ));
        }
    }

    function _impliedMint() internal returns (uint256 mint) {
        uint256 snap = vm.snapshotState();
        token.mint(prober, PROBE);
        vm.roll(block.number + 1);
        vm.startPrank(prober);
        token.approve(address(swapCore), PROBE);
        uint256 before = swapCore.getLpShares(mkt, prober);
        swapCore.supplyCollateral(mkt, PROBE, prober, 0);
        uint256 shares = swapCore.getLpShares(mkt, prober) - before;
        mint = shares == 0 ? 0 : (PROBE * WAD) / shares;
        vm.stopPrank();
        require(vm.revertToState(snap), "revert");
    }

    /// @dev Round-trip tax (bps of fair) at mid-life, decomposed: upper = mint-fair, lower = fair-burn,
    ///      rt = mint-burn. The open-cap bracket inflates BOTH halves (composition envelope), so rt is
    ///      the headline; a netted bucket leaves only the sub-bp nettingMargin dust.
    function _measure(string memory label) internal returns (uint256 rtBps) {
        _advanceAndPoke(MIDLIFE);
        uint256 fair = swapCore.getPoolSharePrice(mkt);
        uint256 burn = swapCore.getPoolBurnPrice(mkt);
        uint256 mint = _impliedMint();
        uint256 upBps = (mint > fair ? mint - fair : 0) * 10_000 / fair;
        uint256 loBps = (fair > burn ? fair - burn : 0) * 10_000 / fair;
        rtBps = (mint > burn ? mint - burn : 0) * 10_000 / fair;
        console.log(string.concat(
            label, " | rt ", vm.toString(rtBps), " bps = upper ", vm.toString(upBps),
            " + lower ", vm.toString(loBps)
        ));
    }

    // Risk-premium ramps (K=8). base ~15% + utilFee(~0.6%) + rp => swapRate target below.
    function _rpsControl() internal pure returns (int256[K] memory r) {
        r = [int256(0.002e18), 0.005e18, 0.008e18, 0.010e18, 0.012e18, 0.014e18, 0.016e18, 0.018e18];
    } // swapRate ~ 15.8-17.4% -> all band 6 NET (within-band control == post-change regime)

    function _rpsOverCap() internal pure returns (int256[K] memory r) {
        r = [int256(0.040e18), 0.044e18, 0.048e18, 0.052e18, 0.056e18, 0.060e18, 0.064e18, 0.068e18];
    } // swapRate ~ 19.6-22.4% -> all band 7 BRACKET by swapRate; baseRate 15% -> band 6 NET

    function _rpsStraddle() internal pure returns (int256[K] memory r) {
        r = [int256(0.020e18), 0.024e18, 0.028e18, 0.032e18, 0.036e18, 0.040e18, 0.044e18, 0.048e18];
    } // swapRate ~ 17.6-20.4% -> straddles the 18.5% cap by swapRate (some band 6, some band 7)

    // ── Scenario 1 — CONTROL: premium dispersed but swapRate stays in band 6. Already nets today, and
    //    IS the post-change regime for scenarios 2-3 (same 15% base -> band 6). ──────────────────────
    function test_1_control_withinBand_nets() public {
        _mkMarket();
        _seedCohort(_rpsControl());
        _printRegimes();
        uint256 rt = _measure("[1 CONTROL within-band]");
        assertLe(rt, 50, "within-band fee dispersion should net (post-change target regime)");
    }

    // ── Scenario 2 — HEADLINE: premium pushes EVERY swap over the 18.5% open cap. Pre-change this
    //    bracketed (~2503 bps); baseRate-banded they land in band 6 and net (compare to scenario 1). ──
    function test_2_headline_premiumOverCap_brackets() public {
        _mkMarket();
        _seedCohort(_rpsOverCap());
        _printRegimes();
        uint256 rt = _measure("[2 HEADLINE premium>cap]");
        // Post-change regression guard: base-banding pulls this over-cap book into band 6, so the
        // ~2503 bps pre-change bracketing collapses to scenario 1's ~netting rt (open-cap avoidance).
        assertLe(rt, 100, "premium-over-cap book nets post-change (was ~2503 bps pre-change)");
    }

    // ── Scenario 3 — STRADDLE: premium pushes SOME swaps over the cap. Pre-change partial bracket
    //    (~931 bps); baseRate-banded the whole cohort shares band 6 and nets. ─────────────────────────
    function test_3_straddle_premiumStraddlesCap() public {
        _mkMarket();
        _seedCohort(_rpsStraddle());
        _printRegimes();
        uint256 rt = _measure("[3 STRADDLE premium~cap]");
        assertLe(rt, 100, "straddle book nets post-change (was ~931 bps pre-change)");
    }

    // ── Scenario 4 — REFERENCE: zero premium, base-banded by construction. Isolates that base-banding
    //    (not scenario 1's specific premium) is what nets. Direct post-change proxy for the tax metric
    //    (caveat: drops fee income, which shifts the price LEVEL, not the mint/burn SPREAD). ──────────
    function test_4_reference_baseBanded_nets() public {
        _mkMarket();
        int256[K] memory zero;
        _seedCohort(zero);
        _printRegimes();
        uint256 rt = _measure("[4 REFERENCE base-banded]");
        assertLe(rt, 50, "base-banded book nets (post-change proxy)");
    }
}
