// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Types } from "../contracts/interfaces/Types.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { BucketFuzzBase } from "./base/BucketFuzzBase.sol";
import { BucketBoundsRef } from "./base/BucketBoundsRef.sol";

/// @title BucketClampEnvelopeTest
/// @notice BucketBoundsLib.clampEnvelope intersects the composed bracket with
///         [min(pnlLo, capBuyerMin), max(pnlHi, −capPoolMin)]. Containment is pinned against
///         per-member ground truth (each member valued alone with its own caps) on books confined to
///         one rate band, as production banding enforces, with a positive control that the envelope
///         tightens a material share of them. The open-band pair of the vault-capture finding (0.1%
///         and 1.5% in band 0) is pinned directly: composeBounds alone drives its lower bound to the
///         backing floor, the envelope holds it at the true value.
contract BucketClampEnvelopeTest is BucketFuzzBase {
    function _bandRange(uint256 band, bool cumulative) internal pure returns (int256 lo, int256 hi) {
        int256[10] memory e = [
            cumulative ? int256(0.001e18) : int256(-0.2e18),
            int256(0.015e18),
            0.0228e18,
            0.0346e18,
            0.0526e18,
            0.08e18,
            0.1215e18,
            0.185e18,
            0.28e18,
            0.6e18
        ];
        lo = band == 0 ? e[0] : e[band] + 1;
        hi = e[band + 1];
    }

    /// composeBounds alone on the same full-box range (no mass-cap route) — the bracket before the
    /// envelope.
    function _composedLower(Types.Bucket memory b, BucketBoundsLib.Ctx memory ctx) internal pure returns (int256 lo) {
        BucketBoundsLib.Boxes memory bx = BucketBoundsLib.decodeBoxes(b, ctx);
        (, uint256 capPoolMin, uint256 capPoolMax) = BucketBoundsLib._boxMinCaps(b, bx, ctx);
        (int256 pnlLo, int256 pnlHi, uint256 over) = BucketBoundsRef.memberPnlRange(b, bx, ctx);
        (lo,) = BucketBoundsLib.composeBounds(
            pnlLo, pnlHi, over, capPoolMin, capPoolMax, b.memberCount, ctx.liquidationIncentive, ctx.accruedOnly,
            b.totalBuyerCollateral, b.totalPoolBacking
        );
    }

    /// One band-confined book: asserts containment, returns whether the envelope tightened it.
    function _book(uint256 band, uint256 seed) internal pure returns (bool tightened) {
        Scenario memory s = _scenario(seed);
        (int256 lo, int256 hi) = _bandRange(band, s.convention == Types.RateConvention.Cumulative);
        uint256 count = 2 + (seed % 4);
        Member[] memory members = new Member[](count);
        for (uint256 m = 0; m < count; m++) {
            uint256 h = uint256(keccak256(abi.encode(seed, m)));
            members[m] = _member(h, s);
            members[m].baseRate = lo + int256((h >> 70) % uint256(hi - lo + 1));
        }
        (Types.Bucket memory b, BucketBoundsLib.Ctx memory ctx) = _build(members, s);
        int256 truth;
        for (uint256 m = 0; m < count; m++) {
            truth += _clampedMemberValue(members[m], s, ctx);
        }
        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(b, ctx);
        assertLe(lower, truth, "lower above the per-member clamped sum");
        assertGe(upper, truth, "upper below the per-member clamped sum");
        tightened = lower > _composedLower(b, ctx);
    }

    /// forge-config: default.fuzz.runs = 3000
    function testFuzz_containment_openLowBand(uint256 seed) public pure {
        _book(0, seed);
    }

    /// forge-config: default.fuzz.runs = 3000
    function testFuzz_containment_openHighBand(uint256 seed) public pure {
        _book(8, seed);
    }

    /// forge-config: default.fuzz.runs = 3000
    function testFuzz_containment_narrowBands(uint256 seed) public pure {
        _book(1 + seed % 7, seed);
    }

    /// Positive control: the envelope must tighten a material share of open-band books, so the
    /// containment fuzzes above exercise it rather than pass on an untouched bracket.
    function test_envelopeTightensOpenBandBooks() public pure {
        uint256 low;
        uint256 high;
        for (uint256 i = 0; i < 100; i++) {
            if (_book(0, uint256(keccak256(abi.encode("low", i))))) low++;
            if (_book(8, uint256(keccak256(abi.encode("high", i))))) high++;
        }
        assertGt(low, 30, "envelope tightens under 30% of open low-band books");
        assertGt(high, 30, "envelope tightens under 30% of open high-band books");
    }

    /// The vault-capture finding's band-0 pair on the fair mark, one month in, quote at the low edge.
    function test_openLowBandPair_envelopeHoldsTheTrueValue() public pure {
        Scenario memory s;
        s.rateType = Types.RateType.BUY_FIXED;
        s.convention = Types.RateConvention.Cumulative;
        s.accruedOnly = false;
        s.currentTime = T0 + TERM / 12;
        s.leverage = 2e18;
        s.liqIncentive = 0.05e18;
        s.projectedRate = 0.001e18;
        s.oracleIndex = RAY + RAY / 1000 * (TERM / 12) / YEAR;
        Member[] memory members = new Member[](2);
        members[0] = Member(5_000_000_000e6, 0.001e18, 0, 0, T0, RAY);
        members[1] = Member(5_000_000_000e6, 0.015e18, 0, 0, T0, RAY);
        (Types.Bucket memory b, BucketBoundsLib.Ctx memory ctx) = _build(members, s);
        int256 truth = _clampedMemberValue(members[0], s, ctx) + _clampedMemberValue(members[1], s, ctx);

        (int256 lower,) = BucketBoundsRef.bucketPnLBounds(b, ctx);
        int256 composed = _composedLower(b, ctx);

        assertLe(lower, truth, "lower above the true value");
        assertEq(composed, -int256(b.totalPoolBacking), "composeBounds alone hits the backing floor");
        assertGt(lower, -int256(b.totalPoolBacking) / 1000, "envelope holds the lower near zero");
    }
}
