// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Types } from "../contracts/interfaces/Types.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { BucketBoundsRef } from "./base/BucketBoundsRef.sol";
import { BucketFuzzBase } from "./base/BucketFuzzBase.sol";

/// @title BucketBoundsTest
/// @notice THE containment guarantee for conservative NAV bounds (cap-after-netting finding):
///         for arbitrary heterogeneous buckets, the exact sum of the members' INDIVIDUALLY
///         collateral-clamped PnLs always lies inside [lower, upper] from
///         BucketBoundsLib.bucketPnLBounds — across rate types, conventions, both marks
///         (accrued-only and fair), and every cap regime (none / one-sided / both). Plus the
///         collapse property: for a homogeneous bucket the spread is rounding dust only.
///         Generator and ground truth: BucketFuzzBase.
contract BucketBoundsTest is BucketFuzzBase {
    // ─────────────────────────────────────────────────────────────────────
    //  Fuzz: containment across heterogeneous members
    // ─────────────────────────────────────────────────────────────────────

    /// forge-config: default.fuzz.runs = 4000
    function testFuzz_containment(uint256 seed) public pure {
        Scenario memory s = _scenario(seed);
        uint256 count = 1 + (seed % 5);
        Member[] memory members = new Member[](count);
        for (uint256 m = 0; m < count; m++) {
            members[m] = _member(uint256(keccak256(abi.encode(seed, m))), s);
        }
        _checkContainment(members, s);
    }

    /// Same-parameter members: bounds must collapse to dust (the calm-state zero-cost property).
    /// forge-config: default.fuzz.runs = 512
    function testFuzz_collapseHomogeneous(uint256 seed) public pure {
        Scenario memory s = _scenario(seed);
        uint256 count = 1 + (seed % 4);
        Member memory proto = _member(uint256(keccak256(abi.encode(seed, "proto"))), s);
        Member[] memory members = new Member[](count);
        for (uint256 m = 0; m < count; m++) {
            members[m] = proto;
        }

        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) = _build(members, s);
        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(bucket, ctx);

        // Collapse applies only when the bucket is "quiet": no individual clamp binds AND (in
        // accrued mode) no member has crossed the pool-side liquidation trigger. A clamp bind opens
        // the overshoot spread; a trigger crossing opens the liqExt step (the intentional
        // incentive-slice step — see poolBurnPrice). Both are CORRECT conservative behavior even for
        // a homogeneous bucket; containment (the other fuzz) pins them. Only when neither fires are
        // the boxes degenerate, overshoots/liqExt zero, and the spread pure rounding dust.
        bool quiet = true;
        for (uint256 m = 0; m < count; m++) {
            int256 raw = _unclampedMemberValue(members[m], s, ctx);
            if (raw != _clampedMemberValue(members[m], s, ctx)) {
                quiet = false;
                break;
            }
            // Pool-side liquidation trigger (accrued basis): backing − incentive×backing.
            if (s.accruedOnly && raw < 0) {
                uint256 backing = _poolCap(members[m], s);
                uint256 reward = backing * s.liqIncentive / WAD;
                uint256 trigger = backing > reward ? backing - reward : 0;
                if (uint256(-raw) >= trigger) {
                    quiet = false;
                    break;
                }
            }
        }
        if (quiet) {
            uint256 dust = 2 * count * BucketBoundsLib.DUST_PER_MEMBER;
            assertLe(uint256(upper - lower), dust, "quiet homogeneous bucket must collapse to dust spread");
        }
    }

    /// Deterministic shape of the cap-after-netting finding: a deeply-capped loser netted against
    /// a winner. The bounds must contain the true (much higher) sum the netted mark hides.
    function test_findingShape_cappedLoserNettedAgainstWinner() public pure {
        Scenario memory s;
        s.rateType = Types.RateType.BUY_FIXED;
        s.convention = Types.RateConvention.Cumulative;
        s.accruedOnly = true;
        s.currentTime = T0 + TERM - 1; // one second before expiry — the finding's regime
        s.leverage = 12e18;
        s.liqIncentive = 0.05e18;
        s.projectedRate = 0;
        // Floating realized ~30% annualized over the term.
        s.oracleIndex = RAY + (RAY * 30 / 100) * TERM / YEAR;

        Member[] memory members = new Member[](2);
        // Loser: LP receives 2% fixed, pays ~30% floating — loss far past its 2%/12 backing.
        members[0] = Member(1_000_000e6, 0.02e18, 0, 0, T0, RAY);
        // Winner: LP receives 60% fixed — gain, below its buyer-collateral cap.
        members[1] = Member(1_000_000e6, 0.60e18, 0, 0, T0, RAY);

        _checkContainment(members, s);
    }

    // ─────────────────────────────────────────────────────────────────────
    //  Core check
    // ─────────────────────────────────────────────────────────────────────

    function _checkContainment(Member[] memory members, Scenario memory s) internal pure {
        (Types.Bucket memory bucket, BucketBoundsLib.Ctx memory ctx) = _build(members, s);

        int256 truth = 0;
        for (uint256 m = 0; m < members.length; m++) {
            truth += _clampedMemberValue(members[m], s, ctx);
        }

        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(bucket, ctx);

        assertLe(lower, truth, "lower bound must not exceed exact per-swap-clamped sum");
        assertGe(upper, truth, "upper bound must not fall below exact per-swap-clamped sum");
    }
}
