// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import "../contracts/lib/SwapFormulas.sol";
import { Types } from "../contracts/interfaces/Types.sol";

/// @notice Pins the supported Cumulative reference-index scale against the netting dust floor.
/// @dev A Cumulative bucket stores Σ floor(nᵢ·RAY/Iᵢ) and reconstructs its harmonic entry index from
///      that floored sum, so the float leg is misvalued by < memberCount · I_now/RAY atoms. The flat
///      NETTING_DUST_PER_MEMBER floor absorbs it only while the live index stays small relative to
///      RAY. MAX_SUPPORTED_INDEX is the documented onboarding ceiling (SCOPE_ASSUMPTIONS.md §2,
///      docs/launch-checklist-and-audit-scope.md): at it the round trip consumes at most half the
///      dust, leaving the rest for the per-member division floors the dust was sized for.
contract CumulativeIndexScaleEnvelope is Test {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 31536000;
    uint256 internal constant T0 = 1_750_000_000;
    uint256 internal constant DUST = SwapFormulas.NETTING_DUST_PER_MEMBER;
    uint256 internal constant MAX_SUPPORTED_INDEX = 32 * RAY;
    uint256 internal constant MIN_SOURCE_INDEX = 1e21; // Morpho share ratio at inception

    /// @dev Bucket exactly as Utils.addSwapToBucket builds it for m identical members.
    function _bucket(uint256 m, uint256 n, uint256 idx, int256 rate, bool withInverse)
        internal
        pure
        returns (Types.Bucket memory b)
    {
        uint256 N = m * n;
        b.lpNotional = N;
        b.weightedLpRate = rate * int256(N);
        b.weightedEntryTime = T0 * N;
        b.weightedRateTime = rate * int256(N) * int256(T0);
        b.weightedInverseIndex = withInverse ? m * Math.mulDiv(n, RAY, idx) : 0;
        b.weightedEntryIndex = N * idx;
        b.totalBuyerCollateral = N; // no clamp
        b.totalPoolBacking = N;
        b.memberCount = uint32(m);
    }

    /// @dev Flat index: each swap's true floating payment is 0, i.e. the bucket valued with the inverse
    ///      moment dropped. The difference is the BUY_FIXED LP overvaluation from the round trip.
    function _flatOvervaluation(uint256 m, uint256 n, uint256 idx, uint256 elapsed) internal pure returns (int256) {
        int256 rate = 0.05e18;
        int256 marked = SwapFormulas.calculateBucketUnrealizedPnL(
            _bucket(m, n, idx, rate, true), uint32(365 days), Types.RateType.BUY_FIXED, rate, idx, 0,
            Types.RateConvention.Cumulative, true, false, T0 + elapsed
        );
        int256 truth = SwapFormulas.calculateBucketUnrealizedPnL(
            _bucket(m, n, idx, rate, false), uint32(365 days), Types.RateType.BUY_FIXED, rate, idx, 0,
            Types.RateConvention.Cumulative, true, false, T0 + elapsed
        );
        return marked - truth;
    }

    /// @dev Index at which every member floors away ~1 inverse unit: n·RAY/idx = w.9999.
    function _worstCaseIndex(uint256 n, uint256 w) internal pure returns (uint256) {
        return Math.mulDiv(n * 10_000, RAY, w * 10_000 + 9_999);
    }

    function _assertWithinEnvelope(uint256 over, uint256 m, uint256 oracleIndex) internal pure {
        assertLe(over, m * Math.ceilDiv(oracleIndex, RAY), "round trip exceeds analytic bound");
        if (m > 1) assertLe(over, m * DUST / 2, "round trip exceeds half the netting dust");
    }

    /// Positive control: above the ceiling the flat dust is breached, so the ceiling is load-bearing.
    function test_aboveCeiling_flatDustBreached() public {
        uint256 m = 32;
        uint256 n = 1_000_000e6;
        uint256 idx = _worstCaseIndex(n, 7_812_499_999); // ≈ 128 RAY
        assertEq(Math.mulDiv(n, RAY, idx), 7_812_499_999);
        int256 over = _flatOvervaluation(m, n, idx, 30 days);
        emit log_named_int("overvaluation at ~128 RAY (atoms)", over);
        assertGt(over, int256(m * DUST), "flat dust not breached: mechanism did not engage");
    }

    /// Worst-case rounding at exactly the ceiling stays inside half the dust.
    function test_atCeiling_worstCaseWithinHalfDust() public {
        uint256 m = 32;
        uint256 n = 1_000_000e6;
        uint256 idx = _worstCaseIndex(n, 31_250_000_000); // ≈ 32 RAY
        assertEq(Math.mulDiv(n, RAY, idx), 31_250_000_000);
        assertLe(idx, MAX_SUPPORTED_INDEX);
        int256 over = _flatOvervaluation(m, n, idx, 30 days);
        emit log_named_int("overvaluation at ~32 RAY (atoms)", over);
        assertGt(over, 0, "worst-case rounding did not engage");
        _assertWithinEnvelope(uint256(over), m, idx);
    }

    /// Flat index, worst-case rounding, any supported scale.
    function testFuzz_flatWorstCase_withinEnvelope(uint256 m, uint256 n, uint256 w, uint256 elapsed) public pure {
        m = bound(m, 1, 64);
        n = bound(n, 1e6, 1e15);
        // n·RAY/idx = w.9999 with idx ∈ [MIN_SOURCE_INDEX, MAX_SUPPORTED_INDEX].
        w = bound(w, Math.ceilDiv(n * RAY, MAX_SUPPORTED_INDEX), Math.mulDiv(n, RAY, MIN_SOURCE_INDEX) - 1);
        elapsed = bound(elapsed, 1 hours, 365 days);
        uint256 idx = _worstCaseIndex(n, w);
        vm.assume(Math.mulDiv(n, RAY, idx) == w);
        int256 over = _flatOvervaluation(m, n, idx, elapsed);
        if (over > 0) _assertWithinEnvelope(uint256(over), m, idx);
    }

    /// Growing index: the error scales with the LIVE index, so the ceiling applies to I_now.
    function testFuzz_growth_withinEnvelope(uint256 m, uint256 n, uint256 idx, uint256 growthBps, uint256 elapsed)
        public
        pure
    {
        m = bound(m, 1, 64);
        growthBps = bound(growthBps, 0, 10_000); // up to 2x over the swap's life
        idx = bound(idx, MIN_SOURCE_INDEX, Math.mulDiv(MAX_SUPPORTED_INDEX, 10_000, 10_000 + growthBps));
        n = bound(n, 1e6, 1e15);
        elapsed = bound(elapsed, 1 hours, 365 days);
        uint256 oracleIndex = idx + Math.mulDiv(idx, growthBps, 10_000);
        uint256 N = m * n;
        uint256 recon = Math.mulDiv(N, RAY, m * Math.mulDiv(n, RAY, idx));
        int256 rTrue = SwapFormulas.deriveRateFromIndex(idx, oracleIndex, elapsed, Types.RateConvention.Cumulative);
        int256 rRecon = SwapFormulas.deriveRateFromIndex(recon, oracleIndex, elapsed, Types.RateConvention.Cumulative);
        // LP pays float on BUY_FIXED: a lower derived rate overstates LP value.
        if (rTrue <= rRecon) return;
        uint256 over = Math.mulDiv(N, uint256(rTrue - rRecon) * elapsed, YEAR * 1e18, Math.Rounding.Ceil);
        _assertWithinEnvelope(over, m, oracleIndex);
    }
}
