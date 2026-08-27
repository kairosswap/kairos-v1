// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { BucketBoundsTest } from "./BucketBounds.t.sol";
import { console } from "forge-std/console.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { BucketBoundsRef } from "./base/BucketBoundsRef.sol";

/// @title BucketBandTaxTest
/// @notice Quantifies the cap-after-netting bound WIDTH in bps OF NOTIONAL — i.e. the raw hi−lo of a
///         single bucket's bounds — for a bucket confined to ONE rate band, and shows how banding
///         bounds it. Measured at 12x leverage, deep-profit accrued mark, members sharing one interval
///         and differing only in rate within the band:
///
///           intra-band (5.5% & 9.8%, band 6)      ~10 bps of notional
///           cross-band (5.5% & 30%)  [forbidden]  ~24 bps
///
///         Banding — which keeps far-apart-rate members in DIFFERENT sub-buckets — roughly halves the
///         width vs a bucket that spanned bands. The width also scales with the intra-band rate spread
///         (wider bands / the open-ended top band widen it) and INVERSELY with leverage in this unit.
///
///         IMPORTANT — units. This is bps OF NOTIONAL, NOT the LP-facing share-price cost. The
///         withdrawal cost an LP actually eats is larger by the notional/LP-capital amplification (and
///         by the pool burn taking a full bound span) and is measured through the real pool path in
///         LpWithdrawTaxRegimes.t.sol (e.g. the same band-6 heterogeneity is ~75–165 bps of SHARE PRICE
///         at 1–4x, up to ~500+ bps when a cap binds, at 100% concentration; linear in the bucket's
///         pool share). Do NOT read the ~10 here as a share-price number. Homogeneous buckets collapse
///         to the exact mark (0). Heterogeneity in accrued profit opens the width even with NO cap
///         binding — a binding cap only amplifies it (see LpWithdrawTaxRegimes).
contract BucketBandTaxTest is BucketBoundsTest {
    function _s() internal pure returns (Scenario memory s) {
        s.rateType = Types.RateType.BUY_FIXED;
        s.convention = Types.RateConvention.SpotRate;
        s.accruedOnly = true;
        s.oracleIndex = RAY / 100; // spot ~0 -> LP receives fixed, pays ~nothing -> large gain
        s.projectedRate = 0;
        s.currentTime = T0 + TERM; // full elapsed (accrued caps at swapTerm)
        s.leverage = 12e18; // high leverage -> small buyer collateral -> a cap binds
        s.liqIncentive = 0;
    }

    /// @dev Returns bound width in bps of notional, and verifies the bucket is a genuine heterogeneous
    ///      cohort with a binding cap (non-degenerate rate box, netted != truth) so the width is real.
    function _widthBps(string memory label, int256 rateA, int256 rateB) internal view returns (uint256 bps) {
        Scenario memory s = _s();
        Member[] memory m = new Member[](2);
        m[0] = Member(1_000_000e6, rateA, 0, 0, T0, RAY);
        m[1] = Member(1_000_000e6, rateB, 0, 0, T0, RAY); // same interval; differ only in rate
        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) = _build(m, s);

        BucketBoundsLib.Boxes memory bx = BucketBoundsLib.decodeBoxes(bucket, ctx);
        assertTrue(bx.rLo != bx.rHi, "rate box must be non-degenerate (heterogeneous)");

        int256 netted;
        int256 truth;
        for (uint256 i = 0; i < 2; i++) {
            netted += _unclampedMemberValue(m[i], s, ctx);
            truth += _clampedMemberValue(m[i], s, ctx);
        }
        assertTrue(netted != truth, "a member cap must bind (else the width is trivially 0)");

        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(bucket, ctx);
        assertLe(lower, truth, "containment: lower <= truth");
        assertGe(upper, truth, "containment: upper >= truth");

        bps = (uint256(upper - lower) * 10000) / bucket.lpNotional;
        console.log(label, bps);
    }

    /// @notice LP-FACING share-price cost of the cap-binding bracket tax vs band width, at 1/2/3/4pp.
    ///         The round-trip an honest LP eats crossing mint→burn across ONE cap-binding bucket is exactly
    ///         width/poolNAV (width = upper−lower, absolute). Since a pool of NAV backs bucketNotional at
    ///         `bucketNotional = NAV·leverage·U/baseRate`, that equals:
    ///             LP round-trip tax (bps of share price) = widthBps(of notional) × leverage × U / baseRate
    ///         where U is the utilization THIS bucket contributes. The leverage/baseRate factor (~36x at
    ///         5x/14%) is what turns the ~8–19 bps-of-notional bracket into a much larger share-price number
    ///         for a concentrated, cap-binding, high-util bucket — and ~nothing for a diffuse one. Calm
    ///         (netting) buckets pay ~0 at any width; this is the cap-binding minority only.
    function test_lpSharePriceTax_vsBandWidth() public {
        int256 c = 0.14e18; // narrow-band center; all swept legs stay in (12,16]%
        uint256 lev = 5; // realistic launch leverage
        int256[4] memory W = [int256(0.01e18), 0.02e18, 0.03e18, 0.04e18];
        // This bucket's utilization contribution (bps): diffuse, moderate, dominant.
        uint256[3] memory uBps = [uint256(500), 2500, 7500];
        emit log_string("== LP round-trip SHARE-PRICE tax (bps) vs band width, Cumulative 5x, ~14% ==");
        for (uint256 i = 0; i < 4; i++) {
            uint256 widthBps = _widthBpsCumulative(c - W[i] / 2, c + W[i] / 2, lev * 1e18);
            emit log_named_uint("band width (1e15=0.1pp)", uint256(W[i]) / 1e15);
            emit log_named_uint("   bracket width (bps of notional)", widthBps);
            for (uint256 j = 0; j < 3; j++) {
                // LP tax bps = widthBps × leverage × U / baseRate ; baseRate 0.14 => × 100 / 14. U in bps => /1e4.
                uint256 taxBps = widthBps * lev * uBps[j] * 100 / 14 / 10_000;
                emit log_named_uint(
                    string.concat("   LP share-price tax @ U=", vm.toString(uBps[j] / 100), "% (bps)"), taxBps
                );
            }
        }
    }

    /// @dev Transactable bracket width in bps of notional for a two-member Cumulative bucket (deep gain:
    ///      floating ~0 so LP receives fixed; the higher-rate winner caps at buyer collateral). Returns 0
    ///      when NO cap binds — there the danger gate NETS (mint==burn), so the LP pays ~0, not the bracket.
    function _widthBpsCumulative(int256 rateA, int256 rateB, uint256 levWad) internal returns (uint256 bps) {
        Scenario memory s;
        s.rateType = Types.RateType.BUY_FIXED;
        s.convention = Types.RateConvention.Cumulative;
        s.accruedOnly = true;
        s.oracleIndex = RAY; // no floating accrual => LP receives full fixed => max gain
        s.projectedRate = 0;
        s.currentTime = T0 + TERM;
        s.leverage = levWad;
        s.liqIncentive = 0;

        Member[] memory m = new Member[](2);
        m[0] = Member(1_000_000e6, rateA, 0, 0, T0, RAY);
        m[1] = Member(1_000_000e6, rateB, 0, 0, T0, RAY);
        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) = _build(m, s);

        int256 netted;
        int256 truth;
        for (uint256 i = 0; i < 2; i++) {
            netted += _unclampedMemberValue(m[i], s, ctx);
            truth += _clampedMemberValue(m[i], s, ctx);
        }
        if (netted == truth) return 0; // no cap binds -> gate nets -> LP pays ~0

        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(bucket, ctx);
        bps = (uint256(upper - lower) * 10000) / bucket.lpNotional;
    }

    /// @notice The SAME LP round-trip share-price tax, swept across LOW leverage (1x..2.5x) — the regime
    ///         where launch markets actually live. Both factors fall: the leverage/baseRate amplification
    ///         shrinks, AND the bracket width shrinks (bigger buyer collateral => the LP gain barely exceeds
    ///         it => weak or no cap => the gate nets => 0). So the cap-binding tax that is hundreds of bps at
    ///         5x collapses toward single digits / zero at 1-2.5x.
    function test_lpSharePriceTax_lowLeverage() public {
        int256 c = 0.14e18;
        int256[3] memory W = [int256(0.01e18), 0.02e18, 0.04e18]; // 1pp, 2pp, 4pp
        uint256[4] memory levs = [uint256(1e18), 1.5e18, 2e18, 2.5e18];
        emit log_string("== LP round-trip SHARE-PRICE tax (bps), LOW leverage, Cumulative ~14%, U=25% and U=75% ==");
        for (uint256 l = 0; l < levs.length; l++) {
            emit log_named_uint("leverage (1e17=0.1x)", levs[l] / 1e17);
            for (uint256 i = 0; i < W.length; i++) {
                uint256 widthBps = _widthBpsCumulative(c - W[i] / 2, c + W[i] / 2, levs[l]);
                // LP tax bps = widthBps × leverage × U / baseRate(0.14).
                uint256 tax25 = widthBps * 2500 * 100 / 14 * levs[l] / 1e18 / 10_000;
                uint256 tax75 = widthBps * 7500 * 100 / 14 * levs[l] / 1e18 / 10_000;
                emit log_named_uint(
                    string.concat("   ", vm.toString(uint256(W[i]) / 1e15), "(=0.1pp) widthBps"), widthBps
                );
                emit log_named_uint("      LP tax @25% util (bps)", tax25);
                emit log_named_uint("      LP tax @75% util (bps)", tax75);
            }
        }
    }

    /// @dev Same as _widthBpsCumulative but at a chosen seasoning (elapsed fraction of term). Fresh buckets
    ///      have small accrued gain that stays under buyer collateral, so NO cap binds -> width 0.
    function _widthBpsSeasoned(int256 rateA, int256 rateB, uint256 levWad, uint256 elapsedBps)
        internal
        returns (uint256 bps)
    {
        Scenario memory s;
        s.rateType = Types.RateType.BUY_FIXED;
        s.convention = Types.RateConvention.Cumulative;
        s.accruedOnly = true;
        s.oracleIndex = RAY; // max-adverse: floating ~0
        s.projectedRate = 0;
        s.currentTime = T0 + (uint256(TERM) * elapsedBps) / 10_000;
        s.leverage = levWad;
        s.liqIncentive = 0;

        Member[] memory m = new Member[](2);
        m[0] = Member(1_000_000e6, rateA, 0, 0, T0, RAY);
        m[1] = Member(1_000_000e6, rateB, 0, 0, T0, RAY);
        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) = _build(m, s);

        int256 netted;
        int256 truth;
        for (uint256 i = 0; i < 2; i++) {
            netted += _unclampedMemberValue(m[i], s, ctx);
            truth += _clampedMemberValue(m[i], s, ctx);
        }
        if (netted == truth) return 0; // no cap -> nets -> 0

        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(bucket, ctx);
        bps = (uint256(upper - lower) * 10000) / bucket.lpNotional;
    }

    /// @notice The per-bucket tax only turns on for SEASONED buckets. Even under the max-adverse move
    ///         (floating→0), a cap can only bind once the accrued gain exceeds buyer collateral, i.e. after
    ///         elapsed > term/leverage. Fresh buckets net (width 0). So at any instant only the seasoned,
    ///         adversely-moved, heterogeneous slice of the book pays the bracket tax — the aggregate is
    ///         diluted by that fraction, not the headline single-bucket number. (4pp band, U-agnostic width.)
    function test_capTax_onlyOnSeasonedBuckets() public {
        int256 c = 0.14e18;
        int256 rLo = c - 0.02e18;
        int256 rHi = c + 0.02e18; // 4pp band
        uint256[5] memory elapsed = [uint256(1000), 3000, 5000, 7000, 9000]; // 10..90% of term
        uint256[3] memory levs = [uint256(1.5e18), 2e18, 2.5e18];
        emit log_string("== bracket width (bps of notional) vs seasoning; 0 => fresh bucket nets, no tax ==");
        for (uint256 l = 0; l < levs.length; l++) {
            emit log_named_uint("leverage (1e17=0.1x); cap turns on past elapsed=term/lev", levs[l] / 1e17);
            for (uint256 e = 0; e < elapsed.length; e++) {
                uint256 w = _widthBpsSeasoned(rLo, rHi, levs[l], elapsed[e]);
                emit log_named_uint(string.concat("   elapsed ", vm.toString(elapsed[e] / 100), "% -> widthBps"), w);
            }
        }
    }

    /// @dev Bracket width from ENTRY-TIME heterogeneity alone: two members at the SAME rate, entry times
    ///      W_days apart (later entry = less accrued). Cap-binding (deep gain). This is the time-dimension
    ///      analogue of _widthBpsCumulative's rate-dimension sweep, on the same 30d term / 5x, so the two
    ///      slopes are directly comparable.
    function _widthBpsTimeSpread(uint256 levWad, uint256 wDays) internal returns (uint256 bps) {
        Scenario memory s;
        s.rateType = Types.RateType.BUY_FIXED;
        s.convention = Types.RateConvention.Cumulative;
        s.accruedOnly = true;
        s.oracleIndex = RAY; // floating ~0
        s.projectedRate = 0;
        s.currentTime = T0 + (uint256(TERM) * 9) / 10; // 90% elapsed for the earliest member (both seasoned)
        s.leverage = levWad;
        s.liqIncentive = 0;

        Member[] memory m = new Member[](2);
        m[0] = Member(1_000_000e6, 0.14e18, 0, 0, T0, RAY);
        m[1] = Member(1_000_000e6, 0.14e18, 0, 0, T0 + wDays * 1 days, RAY); // same rate, later entry
        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) = _build(m, s);

        int256 netted;
        int256 truth;
        for (uint256 i = 0; i < 2; i++) {
            netted += _unclampedMemberValue(m[i], s, ctx);
            truth += _clampedMemberValue(m[i], s, ctx);
        }
        if (netted == truth) return 0;
        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(bucket, ctx);
        bps = (uint256(upper - lower) * 10000) / bucket.lpNotional;
    }

    /// @notice DIRECT comparison of the two gas levers' tax impact (5x, 14%, 30d term): widening the RATE
    ///         band vs widening the bucket TIME interval. Rate heterogeneity accrues over the whole term;
    ///         time heterogeneity is only a difference-in-accrual — so per comparable step the time lever
    ///         adds far less bracket tax. (Widths in bps of notional; multiply by leverage/baseRate for the
    ///         share-price cost, identically for both.)
    function test_timeVsRate_bracketTax() public {
        uint256 lev = 5e18;
        int256 c = 0.14e18;
        emit log_string("== RATE-band widening: bracket width (bps of notional) per band width ==");
        int256[4] memory W = [int256(0.01e18), 0.02e18, 0.03e18, 0.04e18];
        for (uint256 i = 0; i < 4; i++) {
            emit log_named_uint(
                string.concat(vm.toString(uint256(W[i]) / 1e15), "(=0.1pp) band -> widthBps"),
                _widthBpsCumulative(c - W[i] / 2, c + W[i] / 2, lev)
            );
        }
        emit log_string("== TIME-bucket widening: bracket width (bps of notional) per entry-time spread ==");
        uint256[5] memory days_ = [uint256(1), 2, 3, 4, 6];
        for (uint256 i = 0; i < 5; i++) {
            emit log_named_uint(
                string.concat(vm.toString(days_[i]), "d spread -> widthBps"), _widthBpsTimeSpread(lev, days_[i])
            );
        }
    }

    /// @notice The tax is real (>0 when a cap binds) but banding bounds it: an intra-band bucket's
    ///         mint−burn width is materially TIGHTER than a cross-band bucket's.
    function test_bandingBoundsTheTax() public view {
        uint256 intraBps = _widthBps("intra-band (5.5% & 9.8%) width bps:", 0.055e18, 0.098e18);
        uint256 crossBps = _widthBps("cross-band (5.5% & 30%)  width bps:", 0.055e18, 0.30e18);

        assertGt(intraBps, 0, "intra-band tax must be real (cap binds), not zero");
        assertLt(intraBps, crossBps, "banding must keep the intra-band tax below the cross-band tax");
    }

    /// @notice BAND-WIDTH STUDY: when a cap binds (so the bucket brackets rather than nets), the mint-burn
    ///         bound width scales with the intra-band rate spread. Two members at the band edges (the worst
    ///         intra-band pair) at 1/1.5/2/3/4pp band width, center 14% (worst interior compounding). This is
    ///         the ONLY cost that grows if we widen the 1pp bands: the calm/netting leak does NOT (see
    ///         NettingIndexResidual.test_rateBandLeak_vsWidth — dust at every width). So widening bands trades
    ///         a wider cap-binding bracket tax for fewer sub-buckets (gas) + more co-location (fewer buckets).
    ///         Width here is bps OF NOTIONAL; multiply by the bucket's pool share and notional/LP amplification
    ///         for the LP-facing share-price cost (see LpWithdrawTaxRegimes).
    ///
    ///         FINDING (center 14%, 12x lev, deep profit): 1pp=8, 1.5pp=12, 2pp=17, 3pp=19, 4pp=19 bps.
    ///         The tax grows then SATURATES (~19 bps here) — the binding buyer-collateral cap clamps the
    ///         extreme member, so past a point widening the rate spread no longer widens the bound. So even
    ///         wide bands carry a BOUNDED cap-binding tax, and the calm/netting path pays none of it (leak is
    ///         dust at every width). The tax is only paid by the minority of buckets where a cap actually binds.
    function test_tax_vsBandWidth() public view {
        int256 c = 0.14e18;
        uint256 w1 = _widthBps("1.0pp band (13.5/14.5%) width bps:", c - 0.005e18, c + 0.005e18);
        uint256 w15 = _widthBps("1.5pp band (13.25/14.75%) width bps:", c - 0.0075e18, c + 0.0075e18);
        uint256 w2 = _widthBps("2.0pp band (13.0/15.0%) width bps:", c - 0.010e18, c + 0.010e18);
        uint256 w3 = _widthBps("3.0pp band (12.5/15.5%) width bps:", c - 0.015e18, c + 0.015e18);
        uint256 w4 = _widthBps("4.0pp band (12.0/16.0%) width bps:", c - 0.020e18, c + 0.020e18);
        // Monotone NON-decreasing then saturating: wider bands admit a wider worst-case intra-band pair ->
        // wider bracket, until the binding cap clamps the extreme member and the width plateaus.
        assertLt(w1, w15, "1.5pp tax > 1pp");
        assertLt(w15, w2, "2pp tax > 1.5pp");
        assertLt(w2, w3, "3pp tax > 2pp");
        assertLe(w3, w4, "4pp tax >= 3pp (saturates as the cap clamps the extreme member)");
        assertLt(w4, 40, "cap-binding intra-band tax stays bounded (< 40 bps of notional) even at 4pp");
    }
}
