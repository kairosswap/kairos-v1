// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Types } from "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { BucketFuzzBase } from "./base/BucketFuzzBase.sol";
import { BucketBoundsRef } from "./base/BucketBoundsRef.sol";

/// @title DirectLpRoundTripBoundTest
/// @notice A direct LP who mints just before a forced exit and burns just after it cannot gain, for
///         any realized amount R. The burn after carries R less the vesting reserve
///         max(0, R − m), with m = min(ΔA, ΔF) the netted marginal vestSettlementJump books against,
///         so R adds at most m. On the bracketed route the property is
///             m + min(accruedLower_without, fairLower_without) <= mintUpper_with   (+ dust).
///         It holds even where the netted marginal over-credits the exiting swap (an under-reserve):
///         that only happens when the survivors' netted value is pinned at their collateral cap, and
///         the mint price already carries it. The netted route holds by construction (mint is the
///         netted mark plus the margin, burn the netted mark minus it).
///
///         Books are band-confined; member 0 exits. Three generators: random books, books pushed to
///         cap-binding, and books built to under-reserve (survivors past their caps, the exiting
///         swap under its own), with a positive control that the last one under-reserves.
contract DirectLpRoundTripBoundTest is BucketFuzzBase {
    int256 internal constant DUST = int256(16 * BucketBoundsLib.DUST_PER_MEMBER);

    struct Outcome {
        int256 slack; // mintUpper_with − (m + min lowers without); a round trip gains if < −DUST
        bool underReserve; // m above the exiting swap's own clamped accrued value
    }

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

    function _netted(Types.Bucket memory b, Scenario memory s, bool accruedOnly) internal pure returns (int256) {
        bool compound = accruedOnly && Utils.compoundedAccrualBasis(s.convention, s.rateType);
        return SwapFormulas.calculateBucketUnrealizedPnL(
            b, TERM, s.rateType, accruedOnly ? int256(0) : s.projectedRate, s.oracleIndex, 0, s.convention,
            accruedOnly, compound, s.currentTime
        );
    }

    function _evaluate(Member[] memory all, Member[] memory rest, Scenario memory s)
        internal
        pure
        returns (Outcome memory o)
    {
        Scenario memory sa = s;
        sa.accruedOnly = true;
        Scenario memory sf = s;
        sf.accruedOnly = false;
        (Types.Bucket memory withB, BucketBoundsLib.Ctx memory ca) = _build(all, sa);
        (Types.Bucket memory woB, BucketBoundsLib.Ctx memory caW) = _build(rest, sa);
        (, BucketBoundsLib.Ctx memory cfW) = _build(rest, sf);

        int256 dA = _netted(withB, sa, true) - _netted(woB, sa, true);
        int256 dF = _netted(withB, sf, false) - _netted(woB, sf, false);
        int256 m = dA < dF ? dA : dF;

        (int256 accLoWo,) = BucketBoundsRef.bucketPnLBounds(woB, caW);
        (int256 fairLoWo,) = BucketBoundsRef.bucketPnLBounds(woB, cfW);
        (, int256 mintUpWith) = BucketBoundsRef.bucketPnLBounds(withB, ca);

        o.slack = mintUpWith - (m + (accLoWo < fairLoWo ? accLoWo : fairLoWo));
        o.underReserve = m > _clampedMemberValue(all[0], sa, ca);
    }

    /// Random band-confined book; `capBound` forces max leverage, late in the term, open bands.
    function _random(uint256 seed, bool capBound) internal pure returns (Outcome memory) {
        Scenario memory s = _scenario(seed);
        if (s.currentTime >= T0 + TERM) s.currentTime = T0 + TERM - 1;
        uint256 band = seed % Utils.NUM_RATE_BANDS;
        if (capBound) {
            s.leverage = 12e18;
            s.currentTime = T0 + TERM - 1 - (seed >> 32) % (TERM / 4);
            band = (seed >> 8) & 1 == 0 ? 0 : 8;
        }
        (int256 lo, int256 hi) = _bandRange(band, s.convention == Types.RateConvention.Cumulative);
        uint256 count = 2 + (seed % 4);
        Member[] memory all = new Member[](count);
        Member[] memory rest = new Member[](count - 1);
        for (uint256 m = 0; m < count; m++) {
            uint256 h = uint256(keccak256(abi.encode(seed, m)));
            all[m] = _member(h, s);
            all[m].baseRate = lo + int256((h >> 70) % uint256(hi - lo + 1));
            if (m > 0) rest[m - 1] = all[m];
        }
        return _evaluate(all, rest, s);
    }

    /// Built to under-reserve: survivors carry no floating leg, so their fixed gain runs past their
    /// caps and pins the bucket's top clamp; the exiting swap's floating offsets all but a random
    /// fraction of its own cap.
    function _underReserveBook(uint256 seed) internal pure returns (Outcome memory) {
        Scenario memory s;
        s.rateType = Types.RateType.BUY_FIXED;
        s.convention = Types.RateConvention.Cumulative;
        s.leverage = 12e18;
        s.currentTime = T0 + 20 days;
        s.oracleIndex = RAY * 12 / 10;
        s.projectedRate = int256(seed % 0.5e18);
        s.liqIncentive = (seed >> 64) % 0.05e18;
        uint256 count = 3 + (seed % 3);
        Member[] memory all = new Member[](count);
        Member[] memory rest = new Member[](count - 1);
        for (uint256 m = 0; m < count; m++) {
            uint256 h = uint256(keccak256(abi.encode(seed, m)));
            all[m].notional = 1e6 + (h % 1e13);
            all[m].baseRate = 0.28e18 + 1 + int256((h >> 64) % 0.32e18);
            all[m].utilFee = (h >> 128) % 0.01e18;
            all[m].entryTime = T0 + (h >> 160) % INTERVAL;
            all[m].entryIndex = s.oracleIndex;
            if (m > 0) rest[m - 1] = all[m];
        }
        Member memory d = all[0];
        uint256 elapsed = s.currentTime - d.entryTime;
        uint256 fixedFrac = (uint256(d.baseRate) + d.utilFee) * elapsed / YEAR;
        uint256 capFrac = (uint256(d.baseRate) + d.utilFee) * TERM / YEAR * WAD / s.leverage;
        uint256 gain = capFrac * ((seed >> 96) % WAD) / WAD;
        uint256 floating = fixedFrac > gain ? fixedFrac - gain : 0;
        all[0].entryIndex = s.oracleIndex * WAD / (WAD + floating);
        return _evaluate(all, rest, s);
    }

    /// forge-config: default.fuzz.runs = 3000
    function testFuzz_randomBooks(uint256 seed) public pure {
        assertGe(_random(seed, false).slack, -DUST, "direct round trip gains");
    }

    /// forge-config: default.fuzz.runs = 3000
    function testFuzz_capBoundBooks(uint256 seed) public pure {
        assertGe(_random(seed, true).slack, -DUST, "direct round trip gains");
    }

    /// forge-config: default.fuzz.runs = 5000
    function testFuzz_underReserveBooks(uint256 seed) public pure {
        assertGe(_underReserveBook(seed).slack, -DUST, "direct round trip gains");
    }

    /// Positive control: the targeted generator genuinely under-reserves, so the fuzz above tests the
    /// case it is named for.
    function test_underReserveBooksUnderReserve() public pure {
        uint256 hits;
        for (uint256 i = 0; i < 200; i++) {
            if (_underReserveBook(uint256(keccak256(abi.encode("ctl", i)))).underReserve) hits++;
        }
        assertGt(hits, 25, "fewer than 25 of 200 targeted books under-reserve");
    }
}
