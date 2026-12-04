// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Utils.sol";
import "./mocks/MockOracle.sol";

/// @notice Guard for the banding of `getBucketId` at the top of the ladder, and for its UNIFORMITY
///         across conventions.
///
///         `getBucketId` composes as `timeIdx*NUM_RATE_BANDS + rateBand`, so at one entry time a
///         >28% swap owns bucket `T*9+8` (the open high cap) and any (18.5,28] swaps own `T*9+7`.
///         The ladder is convention-UNIFORM: every convention argument resolves the same
///         (time, rate) to the same bucket. That uniformity is load-bearing for the liquidation and
///         early-exit vest paths (PoolInternalsLib._swapMarginalMtmPnL reloads `buckets[ctx.bucketId]`
///         to reconstruct the swap's marginal fair mark): a caller handing `getBucketId` the wrong
///         convention is structurally harmless ONLY while the ladder stays uniform. If banding ever
///         becomes convention-dependent again, every `getBucketId` caller's convention argument
///         becomes load-bearing and must be re-audited — `test_bandingUniformAcrossConventions`
///         fails first and forces that audit.
///
///         The integration test exercises a full SpotRate >28% BUY_FLOATING liquidation, proving the
///         add/removal paths route through the ladder's top split (s1 alone in band 8, (18.5,28]
///         neighbors in band 7, both updated correctly across the liquidation) and the liquidation
///         vest hook runs without reverting. Note: the vest-jump's *numeric* output is consumed only
///         when the crystallization exceeds the swap's fair mark (`jump > 0`), which a buyer-side
///         liquidation structurally does not do — so there is no deterministic NAV signature to
///         assert on end-to-end; the pure-function pins below are the load-bearing guard.
contract LiquidationBandConventionRegression is BaseTest {
    MockOracle internal spotRef;
    MockOracle internal spotBase;
    MockOracle internal spotFloatBase;
    MockOracle internal spotRP;

    bytes32 internal spotFixedId;
    bytes32 internal spotFloatId;

    uint256 internal constant LP_SUPPLY = 2_000_000e6;
    uint256 internal constant OPENCAP_NOTIONAL = 10_000e6; // the liquidated >28% swap (Spot band 8)
    uint256 internal constant NARROW_NOTIONAL = 60_000e6; // (18.5,28] neighbors (Spot band 7) sharing the collided bucket

    function setUp() public override {
        super.setUp();
        // Fresh oracles: rate convention is fixed per-oracle on first use, so a SpotRate market
        // cannot reuse the base (Cumulative) reference oracle.
        spotRef = new MockOracle();
        spotBase = new MockOracle();
        spotFloatBase = new MockOracle();
        spotRP = new MockOracle();
        spotRef.setValue(0.05e18); // 5% floating reference to start
        spotBase.setValue(0.24e18); // fixed base (BUY_FIXED side)
        // Spot conventions forbid a compounded fixed-side quote (E613); leave it raw (default false).
        spotFloatBase.setValue(0.30e18); // BUY_FLOATING baseRate starts at 30% -> Spot band 8 (open cap)
        spotRP.setValue(0);

        (spotFixedId, spotFloatId) = swapCore.createMarket(
            address(spotRef),
            address(spotBase),
            address(spotFloatBase),
            address(token),
            2e18, // 2x leverage
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(spotRP),
            address(spotRP),
            false,
            1,
            Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
        _supplyCollateral(lp1, spotFloatId, LP_SUPPLY);
    }

    function _floatBaseRateAndEntry(bytes32 swapId) internal view returns (int256 baseRate, uint256 entryTs) {
        (,,,,,, baseRate,, entryTs,,,,,) = swapCore.swapPositions(swapId);
    }

    function _settled(bytes32 swapId) internal view returns (bool settled) {
        (,, settled,,,,,,,,,,,) = swapCore.swapPositions(swapId);
    }

    /// @notice Load-bearing guard: the ladder's top split (30% -> band 8, 24% -> band 7) AND its
    ///         uniformity across conventions. Uniformity is what makes a wrong convention argument
    ///         at any `getBucketId` call site structurally harmless — if this fails, banding has
    ///         become convention-dependent and every caller's convention argument must be re-audited
    ///         (the liquidation vest path historically passed a hardcoded Cumulative default).
    function test_bandingUniformAcrossConventions() public view {
        uint256 t = block.timestamp;
        uint256 spotHi =
            Utils.getBucketId(t, 0.30e18, DEFAULT_BUCKET_INTERVAL, DEFAULT_NUM_BUCKETS, Types.RateConvention.SpotRate);
        uint256 cumHi =
            Utils.getBucketId(t, 0.30e18, DEFAULT_BUCKET_INTERVAL, DEFAULT_NUM_BUCKETS, Types.RateConvention.Cumulative);
        uint256 spotNarrow =
            Utils.getBucketId(t, 0.24e18, DEFAULT_BUCKET_INTERVAL, DEFAULT_NUM_BUCKETS, Types.RateConvention.SpotRate);
        uint256 cumNarrow =
            Utils.getBucketId(t, 0.24e18, DEFAULT_BUCKET_INTERVAL, DEFAULT_NUM_BUCKETS, Types.RateConvention.Cumulative);

        assertEq(spotHi % Utils.NUM_RATE_BANDS, 8, "30% -> band 8 (open high cap)");
        assertEq(spotNarrow % Utils.NUM_RATE_BANDS, 7, "24% -> band 7 ((18.5,28] narrow)");
        assertEq(spotHi, cumHi, "banding must be convention-uniform (30%)");
        assertEq(spotNarrow, cumNarrow, "banding must be convention-uniform (24%)");
        assertEq(spotHi, spotNarrow + 1, "same window, adjacent top bands");
    }

    /// @notice End-to-end path exercise: a >28% BUY_FLOATING swap sharing an entry time with (18.5,28]
    ///         neighbors is liquidated on a floating-rate spike. Proves the add and removal paths
    ///         route through the ladder's top split (s1 alone in band 8, neighbors in band 7, both
    ///         updated correctly across the liquidation) and that the liquidation vest hook runs
    ///         without reverting.
    function test_liquidation_above28pct_topBandRouting() public {
        // Seed the band-7 (18.5,28] bucket with neighbors at 24% base.
        _setOracleRate(spotFloatBase, 0.24e18);
        bytes32 n1 = _buySwap(buyer1, spotFloatId, NARROW_NOTIONAL);
        bytes32 n2 = _buySwap(buyer2, spotFloatId, NARROW_NOTIONAL);

        // The swap under test: 30% base -> Spot band 8 (open cap), same entry time as the neighbors.
        _setOracleRate(spotFloatBase, 0.30e18);
        bytes32 s1 = _buySwap(buyer3, spotFloatId, OPENCAP_NOTIONAL);

        (int256 rate, uint256 entryTs) = _floatBaseRateAndEntry(s1);
        assertGt(rate, 0.28e18, "precondition: s1 base rate is above 28% (Spot band 8)");

        uint256 band8 =
            Utils.getBucketId(entryTs, rate, DEFAULT_BUCKET_INTERVAL, DEFAULT_NUM_BUCKETS, Types.RateConvention.SpotRate);
        uint256 band7 = band8 - 1; // same window, the (18.5,28] neighbor band

        // The add path routes through the top split: s1 alone in band 8, neighbors in band 7.
        assertEq(_bucketAt(spotFloatId, band8).lpNotional, OPENCAP_NOTIONAL, "s1 in the band-8 bucket");
        assertEq(_bucketAt(spotFloatId, band7).lpNotional, 2 * NARROW_NOTIONAL, "neighbors in the band-7 bucket");

        // Drive the floating payer (BUY_FLOATING buyer) underwater: floating spikes far above the
        // 30% fixed leg they receive, so their prefunded collateral can't cover the owed floating.
        _advanceTime((uint256(DEFAULT_SWAP_TERM) * 3) / 4);
        _setOracleRate(spotRef, 2.5e18); // 250% realized floating >> 24% fixed
        swapCore.updateMarketRateIndex(spotFloatId);
        vm.roll(block.number + 1);

        vm.prank(liquidator);
        swapCore.liquidateSwap(s1); // exercises the convention-threaded vest-jump bucketId derivation

        assertTrue(_settled(s1), "s1 liquidated and settled");
        assertFalse(_settled(n1), "neighbor n1 untouched");
        assertFalse(_settled(n2), "neighbor n2 untouched");

        // Removal routes through the same top split: the band-8 bucket is emptied, band-7 keeps the neighbors.
        assertEq(_bucketAt(spotFloatId, band8).lpNotional, 0, "band-8 bucket emptied by liquidation");
        assertEq(_bucketAt(spotFloatId, band7).lpNotional, 2 * NARROW_NOTIONAL, "band-7 neighbors intact");
    }
}
