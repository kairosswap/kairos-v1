// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../../contracts/oracles/BaseTimelockedOracle.sol";

/// @dev Minimal storage child that exercises BaseTimelockedOracle's production
///      constructor validation and interpolation with no other moving parts.
contract TenorGapHarness is BaseTimelockedOracle {
    struct Observation {
        int256 rate;
        uint256 updatedAt;
    }

    mapping(uint256 => Observation) private observations;

    constructor(uint256[] memory buckets)
        BaseTimelockedOracle(
            "tenor-gap-harness",
            1 days,
            1e18,
            1e18,
            -1e18,
            2e18,
            -2e18,
            1,
            buckets,
            _oneSigner(),
            1,
            true,
            "TenorGapHarness",
            "1"
        )
    {}

    function seed(int256[] calldata rates) external {
        require(rates.length == tenorBuckets.length, "length");
        for (uint256 i; i < rates.length; ++i) {
            observations[tenorBuckets[i]] = Observation(rates[i], block.timestamp);
        }
        lastPostTimestamp = block.timestamp;
        lastObservedAt = block.timestamp;
    }

    function _getStoredRate(uint256 tenorSeconds) internal view override returns (int256 rate, uint256 updatedAt) {
        Observation memory observation = observations[tenorSeconds];
        return (observation.rate, observation.updatedAt);
    }

    function _resetStoredRates() internal override {
        for (uint256 i; i < tenorBuckets.length; ++i) {
            delete observations[tenorBuckets[i]];
        }
    }

    function _oneSigner() private pure returns (address[] memory signers) {
        signers = new address[](1);
        signers[0] = address(1);
    }
}

contract L11TenorGapSignedOverflowTest is Test {
    function _buckets(uint256 a, uint256 b) internal pure returns (uint256[] memory buckets) {
        buckets = new uint256[](2);
        buckets[0] = a;
        buckets[1] = b;
    }

    function _rates(int256 a, int256 b) internal pure returns (int256[] memory rates) {
        rates = new int256[](2);
        rates[0] = a;
        rates[1] = b;
    }

    /// L-11 (pre-fix behaviour): a bucket gap wider than `type(int256).max` cast negative,
    /// so an in-range query divided a positive offset by a negative range and returned
    /// -14,399.5e18 — far outside the immutable [-1e18, 1e18] envelope — with isValid=true.
    /// The deploy path now refuses the geometry outright.
    function test_L11_constructorRejectsExtremeTenorGap() public {
        uint256[] memory buckets = _buckets(1, type(uint256).max);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseTimelockedOracle.TenorBucketTooLarge.selector,
                type(uint256).max,
                uint256(type(int256).max)
            )
        );
        new TenorGapHarness(buckets);
    }

    /// The timelocked governance path is gated at the same shape check, so the geometry
    /// can never be queued and therefore never activated.
    function test_L11_setTenorBucketsRejectsExtremeTenorGap() public {
        TenorGapHarness oracle = new TenorGapHarness(_buckets(1, 2));
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseTimelockedOracle.TenorBucketTooLarge.selector,
                type(uint256).max,
                uint256(type(int256).max)
            )
        );
        oracle.setTenorBuckets(_buckets(1, type(uint256).max));
    }

    /// Defense in depth: even at the largest geometry validation still admits, the
    /// unsigned interpolation stays pinned between its two anchors.
    function test_L11_maximalAllowedGapStaysBetweenAnchors() public {
        uint256 maxTenor = uint256(type(int256).max);
        TenorGapHarness oracle = new TenorGapHarness(_buckets(1, maxTenor));
        oracle.seed(_rates(0, 1e18));

        (int256 interpolated, bool valid) = oracle.getRateByTenor(28_800);
        assertTrue(valid, "maximal legal geometry still quotes");
        assertGe(interpolated, oracle.minRateBoundWad(), "inside the lower bound");
        assertLe(interpolated, oracle.maxRateBoundWad(), "inside the upper bound");
        assertEq(interpolated, 0, "an 8h offset over a 2^255s span rounds to the lower anchor");

        // The midpoint of the same span still interpolates correctly rather than overflowing.
        (int256 mid, bool midValid) = oracle.getRateByTenor(maxTenor / 2);
        assertTrue(midValid);
        assertApproxEqAbs(mid, 0.5e18, 1, "midpoint of the widest legal span");
    }

    /// The sign branch must reproduce the old truncate-toward-zero rounding on a
    /// descending leg, so valid curves quote bit-identically to before the fix.
    function test_L11_descendingLegRoundingUnchanged() public {
        TenorGapHarness oracle = new TenorGapHarness(_buckets(1000, 1003));
        oracle.seed(_rates(1e18, 0));

        (int256 quoted,) = oracle.getRateByTenor(1001);
        assertEq(quoted, int256(1e18) + (int256(0 - 1e18) * 1) / 3, "matches pre-fix truncation");
    }

    /// Ordinary geometry must keep interpolating linearly between its anchors.
    function testFuzz_L11_normalGeometryStaysBetweenAnchors(uint32 gap, uint32 offset, int64 lo, int64 hi) public {
        gap = uint32(bound(gap, 2, 10 * 365 days));
        offset = uint32(bound(offset, 1, gap - 1));
        int256 loRate = bound(int256(lo), -1e18, 1e18);
        int256 hiRate = bound(int256(hi), -1e18, 1e18);

        TenorGapHarness oracle = new TenorGapHarness(_buckets(3600, 3600 + gap));
        oracle.seed(_rates(loRate, hiRate));

        (int256 interpolated, bool valid) = oracle.getRateByTenor(3600 + offset);
        assertTrue(valid);
        assertLe(interpolated, loRate > hiRate ? loRate : hiRate, "above both anchors");
        assertGe(interpolated, loRate < hiRate ? loRate : hiRate, "below both anchors");
    }
}
