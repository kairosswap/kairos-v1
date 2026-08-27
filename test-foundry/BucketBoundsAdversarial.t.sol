// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { BucketBoundsTest } from "./BucketBounds.t.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";

/// @title BucketBoundsAdversarialTest
/// @notice Adversarial containment probes targeting the MATURITY-STRADDLE regime — a bucket whose
///         entry-time box spans `now − swapTerm`, so some members are already expired (elapsed ≥
///         swapTerm, no remaining leg) while others are active. The per-leg valuation has a KINK at
///         maturity: 2-corner evaluation over {tLo, tHi} used to miss the interior extreme, and
///         both directions of containment (lower ≤ truth, upper ≥ truth) broke here before the fix.
///
///         The enumeration now evaluates the interior kink point tK = now − swapTerm as a third
///         entry-time corner (SwapFormulas._entryTimeCorners) — v(entryTime) is monotone on each
///         side of the kink — so straddling buckets take the normal TIGHT path (the old
///         straddle→full-collateral-bracket guard is gone; boxes straddle routinely once expired
///         members settle out of a widen-only box). These probes are the primary whole-bound
///         containment evidence for that tight path, on both transactable and view states.
///         Reuses BucketBounds.t.sol's construction + ground-truth harness.
contract BucketBoundsAdversarialTest is BucketBoundsTest {
    /// Deterministic active-routed straddle: a tiny expired member + a huge active member whose
    /// notional keeps the bucket average active (so poolBounds routes to the tight bounds), while
    /// the earliest member is already expired. Pre-fix this breached both bounds.
    function test_activeRoutedStraddle() public pure {
        Scenario memory s;
        s.rateType = Types.RateType.BUY_FLOATING;
        s.convention = Types.RateConvention.Cumulative;
        s.accruedOnly = true;
        s.leverage = 8e18;
        s.liqIncentive = 0.05e18;
        s.projectedRate = 0;
        uint256 delta = 5000;
        s.currentTime = T0 + TERM + delta; // now − TERM = T0 + 5000, inside the window
        s.oracleIndex = RAY + (RAY * 45 / 100) * TERM / YEAR;

        Member[] memory members = new Member[](2);
        members[0] = Member(10_000e6, int256(0.02e18), 0, 0, T0 + 1000, RAY); // expired (elapsed > TERM)
        members[1] = Member(50_000_000e6, int256(0.55e18), 0.04e18, 0.02e18, T0 + INTERVAL - 1, RAY + RAY / 20); // active, dominates avg

        // Confirm the regime: bucket is active-routed but straddles maturity.
        (Types.Bucket memory bucket, ) = _build(members, s);
        uint256 avg = bucket.weightedEntryTime / bucket.lpNotional;
        assertGt(avg, s.currentTime - TERM, "setup: bucket must be active-routed");
        assertLt(uint256(bucket.minEntryTime), s.currentTime - TERM, "setup: earliest member expired");

        _checkContainment(members, s);
    }

    /// Fuzz the active-routed straddle across all rate types / conventions / marks: average kept just
    /// past now−TERM (bucket active) with a controllable fraction of expired notional. This is the
    /// regime poolBounds actually feeds to the tight bounds.
    /// forge-config: default.fuzz.runs = 30000
    function testFuzz_activeRoutedStraddle(uint256 seed) public pure {
        (Member[] memory members, Scenario memory s, bool active) = _straddleCase(seed);
        if (!active) return; // expired-routed ⇒ poolBounds uses the exact fallback, not bounds
        _checkContainment(members, s);
    }

    /// Fuzz entry-time boxes straddling maturity without the active-routing constraint (covers the
    /// expired-heavy side too, exercised via getLpValue-style direct bound reads).
    /// forge-config: default.fuzz.runs = 30000
    function testFuzz_entryTimeStraddleMaturity(uint256 seed) public pure {
        (Member[] memory members, Scenario memory s, ) = _straddleCase(seed);
        _checkContainment(members, s);
    }

    /// Pinned reproductions of the two original counterexamples (seeds from the pre-fix failures).
    function test_repro_activeRoutedBreach_seed16932() public pure {
        (Member[] memory members, Scenario memory s, ) = _straddleCase(16932);
        _checkContainment(members, s);
    }

    function test_repro_straddleBreach_bigSeed() public pure {
        (Member[] memory members, Scenario memory s, ) =
            _straddleCase(1110118520872764577963446093841136266444727255369968513421994828388757023413);
        _checkContainment(members, s);
    }

    // ── straddle scenario generator (mirrors the original adversarial construction) ──────────────
    function _straddleCase(uint256 seed)
        internal
        pure
        returns (Member[] memory members, Scenario memory s, bool activeRouted)
    {
        uint256 h = uint256(keccak256(abi.encode(seed, "ar")));
        s.rateType = (h & 1) == 0 ? Types.RateType.BUY_FIXED : Types.RateType.BUY_FLOATING;
        uint256 conv = (h >> 1) % 3;
        s.convention = conv == 0
            ? Types.RateConvention.Cumulative
            : (conv == 1 ? Types.RateConvention.SpotRate : Types.RateConvention.SpotCompoundRate);
        s.accruedOnly = (h >> 3) & 1 == 0;
        s.leverage = 1e18 + ((h >> 40) % 11e18);
        s.liqIncentive = (h >> 80) % 0.1e18;
        bool cumulative = s.convention == Types.RateConvention.Cumulative;
        if (cumulative) {
            s.oracleIndex = (RAY * 110) / 100 + ((h >> 120) % (RAY / 2));
            s.projectedRate = int256((h >> 180) % 0.5e18);
        } else {
            s.oracleIndex = (RAY * 80) / 100 + ((h >> 120) % ((RAY * 8) / 10));
            s.projectedRate = int256((h >> 180) % 0.7e18) - 0.2e18;
        }
        // now a small delta past maturity so only the earliest window members are expired.
        uint256 delta = 1 + (h >> 205) % (INTERVAL / 2);
        s.currentTime = T0 + TERM + delta;

        uint256 count = 2 + (seed % 4);
        members = new Member[](count);
        int256 lo = cumulative ? int256(0.001e18) : int256(-0.2e18);
        uint256 avgAcc = 0;
        uint256 notAcc = 0;
        for (uint256 m = 0; m < count; m++) {
            uint256 hm = uint256(keccak256(abi.encode(seed, m, "ar2")));
            uint256 entryTime = T0 + (hm % INTERVAL);
            if (entryTime >= s.currentTime) entryTime = s.currentTime - 1;
            int256 baseRate = lo + int256((hm >> 64) % uint256(int256(0.6e18) - lo));
            uint256 notional = 1e6 + (hm >> 224) % 1e13;
            members[m] = Member(
                notional, baseRate, (hm >> 96) % 0.05e18, (hm >> 112) % 0.03e18,
                entryTime, RAY + ((hm >> 160) % (RAY / 10))
            );
            avgAcc += entryTime * notional;
            notAcc += notional;
        }
        activeRouted = (avgAcc / notAcc) > (s.currentTime - TERM);
    }
}
