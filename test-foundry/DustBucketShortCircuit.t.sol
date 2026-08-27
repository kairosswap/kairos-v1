// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { MockOracle } from "./mocks/MockOracle.sol";
import { BucketOps } from "./BucketBoxLifecycle.t.sol";

/// @title DustBucketShortCircuit
/// @notice Pins the dust-bucket short-circuit in poolBounds (BucketBoundsLib.DUST_BUCKET_DIVISOR):
///         a bucket whose totalBuyerCollateral AND totalPoolBacking are both ≤
///         pool.totalCollateral / 1e6 is priced at its unconditional aggregate-collateral bracket
///         (mint +buyerCol, burns −poolBacking) and skips the tight valuation entirely — so spam
///         occupancy costs ~2 SLOADs per bucket, and the price widening is bounded by the dust
///         bucket's own posted collateral (≤ dustCap per side, by the threshold's definition).
///         Buckets above the threshold must keep the exact tight pricing.
contract DustBucketShortCircuit is Test {
    uint256 internal constant RAY = 1e27;
    uint32 internal constant TERM = 30 days;
    uint32 internal constant INTERVAL = uint32(TERM / 24);
    uint32 internal constant NUM = 24;
    uint64 internal constant LEV = 10e18;
    uint256 internal constant T0 = 1_800_036_000; // interval-aligned
    uint256 internal constant DIVISOR = 1e6; // must mirror BucketBoundsLib.DUST_BUCKET_DIVISOR

    BucketOps internal ops;
    uint256 internal id;
    uint256 internal bucketBuyerCol;
    uint256 internal bucketPoolBack;
    uint256 internal maxSide;

    function setUp() public {
        ops = new BucketOps();
        ops.config(Types.RateType.BUY_FLOATING, INTERVAL, NUM, TERM, LEV);
        ops.setLiquidationIncentive(0.05e18);
        MockOracle baseO = new MockOracle();
        baseO.setValue(0.05e18);
        ops.setBaseOracle(address(baseO));

        // Heterogeneous co-located pair (narrow band, staggered entries) — the shape that would
        // normally take the tight/netting path, so dust-vs-tight routing is observable.
        Types.SwapPosition memory a = _swap(1_000e6, 0.105e18, 0, 0, T0 + 10, RAY);
        Types.SwapPosition memory b = _swap(500e6, 0.11e18, 0, 0, T0 + 20, RAY + RAY / 1000);
        id = ops.bucketOf(a);
        require(ops.bucketOf(b) == id, "pair not co-located");
        ops.add(a);
        ops.add(b);
        Types.Bucket memory bk = ops.get(id);
        bucketBuyerCol = bk.totalBuyerCollateral;
        bucketPoolBack = bk.totalPoolBacking;
        maxSide = bucketBuyerCol > bucketPoolBack ? bucketBuyerCol : bucketPoolBack;

        vm.warp(T0 + INTERVAL + 5 days); // active, mid-life
    }

    /// Pool large enough that the bucket is dust (dustCap ≥ both sides): the trio must be EXACTLY the
    /// aggregate-collateral bracket — and this holds with NO base-rate oracle read (bracket pricing
    /// does not consume the fair rate).
    function test_dust_takesCollateralBracket() public {
        ops.setBaseOracle(address(0)); // would revert if the fair leg were fetched — proves the skip
        uint256 poolTotal = maxSide * DIVISOR; // dustCap == maxSide ⇒ ≤ on both sides
        (int256 mintUpper, int256 accruedLower, int256 fairLower) =
            ops.poolTotal(RAY + RAY / 20, Types.RateConvention.Cumulative, poolTotal);
        assertEq(mintUpper, SwapFormulas.safeCast(bucketBuyerCol), "dust mint == +totalBuyerCollateral");
        assertEq(accruedLower, -SwapFormulas.safeCast(bucketPoolBack), "dust accrued burn == -totalPoolBacking");
        assertEq(fairLower, -SwapFormulas.safeCast(bucketPoolBack), "dust fair burn == -totalPoolBacking");
        // The widening-bound invariant the divisor promises: each dust bucket moves each side by at
        // most dustCap (its posted collateral is under the threshold by definition).
        uint256 dustCap = poolTotal / DIVISOR;
        assertLe(uint256(mintUpper), dustCap, "per-bucket mint widening bounded by dustCap");
        assertLe(uint256(-accruedLower), dustCap, "per-bucket burn widening bounded by dustCap");
    }

    /// One atom below the threshold boundary on the larger side: the bucket must take the TIGHT path
    /// (strictly inside the collateral bracket on at least one side).
    function test_aboveThreshold_pricesTight() public {
        uint256 poolTotal = (maxSide - 1) * DIVISOR; // dustCap == maxSide - 1 < larger side
        (int256 mintUpper, int256 accruedLower,) =
            ops.poolTotal(RAY + RAY / 20, Types.RateConvention.Cumulative, poolTotal);
        assertTrue(
            mintUpper < SwapFormulas.safeCast(bucketBuyerCol)
                || accruedLower > -SwapFormulas.safeCast(bucketPoolBack),
            "above-threshold bucket must price tighter than the collateral bracket"
        );
    }

    /// Zero pool total (the disable sentinel the unit harnesses use): dustCap == 0, nothing skips.
    function test_zeroPoolTotal_disablesSkip() public {
        (int256 mintUpper, int256 accruedLower,) =
            ops.poolTotal(RAY + RAY / 20, Types.RateConvention.Cumulative, 0);
        assertTrue(
            mintUpper < SwapFormulas.safeCast(bucketBuyerCol)
                || accruedLower > -SwapFormulas.safeCast(bucketPoolBack),
            "poolTotal 0 must disable the dust skip"
        );
    }

    /// The skip applies identically to EXPIRED dust buckets (it runs before the active/expired
    /// classification): same bracket trio, no expiry-index resolution, no revert.
    function test_dust_expiredAlsoBracket() public {
        vm.warp(T0 + TERM + INTERVAL + 1);
        ops.setBaseOracle(address(0));
        uint256 poolTotal = maxSide * DIVISOR;
        (int256 mintUpper, int256 accruedLower, int256 fairLower) =
            ops.poolTotal(RAY + RAY / 20, Types.RateConvention.Cumulative, poolTotal);
        assertEq(mintUpper, SwapFormulas.safeCast(bucketBuyerCol), "expired dust mint == +buyerCol");
        assertEq(accruedLower, -SwapFormulas.safeCast(bucketPoolBack), "expired dust burn == -poolBacking");
        assertEq(fairLower, accruedLower, "expired dust fair == accrued bracket leg");
    }

    function _swap(uint256 notional, int256 baseRate, uint256 util, uint256 prem, uint256 entryTime, uint256 idx)
        internal
        pure
        returns (Types.SwapPosition memory s)
    {
        s.notionalAmount = notional;
        s.baseRate = baseRate;
        s.swapRate = 0; // BUY_FLOATING sentinel
        s.utilFee = util;
        s.riskPremium = prem;
        s.entryTimestamp = entryTime;
        s.entryFloatingIndex = idx;
        s.collateralBalance = SwapFormulas.calculateBuyerCollateral(notional, baseRate, util, prem, TERM, LEV);
        s.poolCollateralBacking = SwapFormulas.calculateLPCollateral(notional, baseRate, TERM, LEV);
    }
}
