// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Utils.sol";

/// @notice End-to-end pin of the BUY_FIXED banding key: sub-buckets cohort on `baseRate`, NOT the
///         fee-inclusive `swapRate` (Utils.lpRateOf). This is the branch's economic headline —
///         open-cap avoidance: a base rate inside the top narrow band whose fee-inclusive rate
///         crosses the 18.5% Cumulative open-cap edge must still land (and net) with its base-rate
///         cohort, instead of paying the unconditional composition bracket in the open cap.
///
///         The fixture deliberately makes the two keys DIVERGE: baseRate 18.3% is band 6
///         ((12.15, 18.5], narrow), while swapRate = baseRate + utilFee + riskPremium crosses
///         18.5% into band 7 (the Cumulative open cap). Every assertion below fails if the
///         add/remove banding key regresses to swapRate:
///           - the swap occupies the baseRate bucket and the swapRate bucket stays empty;
///           - a second swap at the same baseRate but different fees CO-LOCATES (fee dispersion
///             cannot split a base cohort across bands);
///           - early exit removes from the baseRate bucket (add/remove keys stay symmetric).
contract FeeBandingBaseRateRegression is BaseTest {
    int256 internal constant BASE = 0.183e18; // band 6 (12.15, 18.5] — top Cumulative narrow band
    uint256 internal constant N1 = 1_000_000e6;
    uint256 internal constant N2 = 600_000e6;

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, 10_000_000e6);
        // Season the seed so subsequent buys price as seasoned.
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
    }

    function _rates(bytes32 id) internal view returns (int256 baseRate, int256 swapRate, uint256 entryTs) {
        (,,,,,, baseRate, swapRate, entryTs,,,,,) = swapCore.swapPositions(id);
    }

    function _exitEarly(bytes32 swapId, address buyer) internal {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});
        vm.prank(buyer);
        swapCore.exitSwapEarly(reqs, buyer);
    }

    function test_buyFixed_bandsByBaseRate_notFeeInclusiveSwapRate() public {
        _setOracleRate(baseSwapRateOracle, BASE);
        _setOracleRate(riskPremiumOracle, 0.005e18); // pushes swapRate across the 18.5% cap edge

        bytes32 s1 = _buySwap(buyer1, fixedMarketId, N1);
        (int256 base1, int256 swapRate1, uint256 entryTs) = _rates(s1);

        // Preconditions: the two candidate keys genuinely diverge — base stays in narrow band 6,
        // the fee-inclusive rate crosses into the Cumulative open cap (band 7).
        assertEq(base1, BASE, "precondition: stored baseRate");
        assertGt(swapRate1, 0.185e18, "precondition: fee-inclusive swapRate crossed the 18.5% cap edge");
        assertEq(Utils.rateBandIndex(base1, Types.RateConvention.Cumulative), 6, "baseRate band");
        assertEq(Utils.rateBandIndex(swapRate1, Types.RateConvention.Cumulative), 7, "swapRate band (open cap)");

        uint256 baseKey = Utils.getBucketId(
            entryTs, base1, DEFAULT_BUCKET_INTERVAL, DEFAULT_NUM_BUCKETS, Types.RateConvention.Cumulative
        );
        uint256 swapKey = Utils.getBucketId(
            entryTs, swapRate1, DEFAULT_BUCKET_INTERVAL, DEFAULT_NUM_BUCKETS, Types.RateConvention.Cumulative
        );
        assertTrue(baseKey != swapKey, "precondition: the two keys map to different sub-buckets");

        // Add path keys on baseRate: the base-band bucket holds the swap, the open cap stays empty.
        assertEq(_bucketAt(fixedMarketId, baseKey).lpNotional, N1, "swap must occupy its baseRate band");
        assertEq(_bucketAt(fixedMarketId, swapKey).lpNotional, 0, "open-cap band must stay empty");

        // Fee dispersion cannot split the base cohort: same base, different riskPremium → same bucket.
        _setOracleRate(riskPremiumOracle, 0.02e18);
        bytes32 s2 = _buySwap(buyer2, fixedMarketId, N2);
        (int256 base2, int256 swapRate2,) = _rates(s2);
        assertEq(base2, BASE, "precondition: same baseRate cohort");
        assertGt(swapRate2, 0.185e18, "precondition: second swapRate also past the cap edge");
        assertEq(
            _bucketAt(fixedMarketId, baseKey).lpNotional, N1 + N2, "fee-dispersed pair must co-locate on baseRate"
        );
        assertEq(_bucketAt(fixedMarketId, swapKey).lpNotional, 0, "open-cap band still empty");

        // Remove path keys on baseRate too (symmetric with add — a mixed-key regression would
        // corrupt the surviving bucket's aggregates).
        _advanceTime(2 hours);
        _exitEarly(s1, buyer1);
        assertEq(_bucketAt(fixedMarketId, baseKey).lpNotional, N2, "exit must remove from the baseRate band");
        assertEq(_bucketAt(fixedMarketId, swapKey).lpNotional, 0, "open-cap band untouched by the exit");
    }
}
