// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";

/// @title SharePriceCharacterization
/// @notice Wei-exact characterization of every share-price endpoint across a full market
///         lifecycle: multi-bucket entries on both market sides, rate moves in both directions,
///         an expired-unsettled swap, and real settlement. Each checkpoint pins all four pricing
///         modes (fair, virtual, virtual-conservative, virtual-accruedOnly), so any change that
///         shifts either pricing pipeline — storage-bucket MTM (getPoolSharePrice) or virtual
///         settlement (getPoolSharePriceVirtual*, the adapter NAV path) — by a single wei fails
///         here.
///
///         The pinned values were captured on the pre-refactor baseline (16a3c0d9, before the
///         bucket-MTM kernel unification into Utils.calculateBucketUnrealizedPnL) and verified
///         byte-identical after it. If a deliberate pricing change lands, re-derive the pins on
///         the commit before the change and update both sides consciously. The accruedOnly (and
///         dependent conservative) pins were re-derived when the accrued-only fixed leg moved to
///         the compounded per-swap basis (see calculateBucketUnrealizedPnL compoundAccruedBase);
///         fair/virtual pins are unchanged from the baseline.
///
///         cp4 pins a real property, not noise: while an expired swap sits unsettled, the fair
///         path (bucket aggregate at the resolved expiry index) and the virtual path (per-swap
///         settlement) legitimately diverge by the documented aggregate-approximation error
///         (~3e-9 here); cp5 pins that they re-converge the moment the swap actually settles.
contract SharePriceCharacterizationTest is BaseTest {
    // Absolute warp anchor: via-IR CSEs identical `block.timestamp + N` expressions across
    // warps (see tasks/lessons), so every warp below is an absolute, distinct constant.
    uint256 internal constant T0 = 1_000_000;

    function _assertPrices(
        string memory tag,
        uint256 fixedFair,
        uint256 fixedVirtual,
        uint256 fixedConservative,
        uint256 fixedAccruedOnly,
        uint256 floatFair,
        uint256 floatVirtual,
        uint256 floatConservative,
        uint256 floatAccruedOnly
    ) internal view {
        assertEq(swapCore.getPoolSharePrice(fixedMarketId), fixedFair, string.concat(tag, " fixed.fair"));
        assertEq(swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair), fixedVirtual, string.concat(tag, " fixed.virtual"));
        assertEq(
            swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Conservative),
            fixedConservative,
            string.concat(tag, " fixed.conservative")
        );
        assertEq(
            swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.AccruedOnly),
            fixedAccruedOnly,
            string.concat(tag, " fixed.accruedOnly")
        );
        assertEq(swapCore.getPoolSharePrice(floatingMarketId), floatFair, string.concat(tag, " float.fair"));
        assertEq(swapCore.getVirtualSharePrice(floatingMarketId, Types.PriceMode.Fair), floatVirtual, string.concat(tag, " float.virtual"));
        assertEq(
            swapCore.getVirtualSharePrice(floatingMarketId, Types.PriceMode.Conservative),
            floatConservative,
            string.concat(tag, " float.conservative")
        );
        assertEq(
            swapCore.getVirtualSharePrice(floatingMarketId, Types.PriceMode.AccruedOnly),
            floatAccruedOnly,
            string.concat(tag, " float.accruedOnly")
        );
    }

    function test_sharePriceLifecycleCharacterization() public {
        // Seed one full seasoning window before T0 so the pools price as seasoned at the
        // first buy; every checkpoint below stays anchored on T0.
        vm.warp(T0 - (1 hours + 1));
        _supplyCollateral(lp1, fixedMarketId, 300_000e6);
        _supplyCollateral(lp1, floatingMarketId, 200_000e6);
        vm.warp(T0);

        // Swap A: fixed side, bucket at T0.
        bytes32 swapA = _buySwap(buyer1, fixedMarketId, 20_000e6);

        // Swaps B/C four hours later — crosses the 3.5h window boundary, so a different
        // bucket from swap A; both market sides.
        vm.warp(T0 + 4 hours);
        bytes32 swapB = _buySwap(buyer2, fixedMarketId, 40_000e6);
        _buySwap(buyer3, floatingMarketId, 30_000e6);

        vm.warp(T0 + 5 hours);
        _assertPrices(
            "cp1.midlife",
            1000000057216666666,
            1000000057216666666,
            1000000057216666666,
            1000000057363333333,
            1000000015860000000,
            1000000015860000000,
            1000000015750000000,
            1000000015750000000
        );

        // Rates up: reference and both base-quote tenor curves move.
        _setOracleRate(referenceRateOracle, 0.09e18);
        _setOracleRate(baseSwapRateOracle, 0.07e18);
        _setOracleRate(floatingBaseSwapRateOracle, 0.07e18);
        vm.warp(T0 + 9 hours);
        _assertPrices(
            "cp2.ratesUp",
            999971160773333333,
            999971160773333333,
            999971160773333333,
            999971160773333333,
            1000022062055000000,
            1000022062055000000,
            1000022062055000000,
            1000022062055000000
        );

        // Rates down.
        _setOracleRate(referenceRateOracle, 0.02e18);
        _setOracleRate(baseSwapRateOracle, 0.015e18);
        _setOracleRate(floatingBaseSwapRateOracle, 0.015e18);
        vm.warp(T0 + 15 hours);
        _assertPrices(
            "cp3.ratesDown",
            1000022163760000000,
            1000022163760000000,
            1000012840646666666,
            1000012840646666666,
            999982979480000000,
            999982979480000000,
            999982979480000000,
            999990770570000000
        );

        // Past swap A's expiry (25h elapsed for A, term 24h) — A is expired-unsettled.
        // Snapshot the post-expiry index so both the fair and virtual paths can resolve it.
        // fair (…920000000) vs virtual (…916666666): the documented aggregate-approximation
        // divergence while an expired swap sits unsettled — see the contract-level notice.
        vm.warp(T0 + 25 hours);
        swapCore.updateMarketRateIndex(fixedMarketId);
        swapCore.updateMarketRateIndex(floatingMarketId);
        _assertPrices(
            "cp4.expiredUnsettled",
            1000025695023333333,
            1000025695020000000,
            1000024096706666666,
            1000024096706666666,
            999980582235000000,
            999980582235000000,
            999980582235000000,
            999982380175000000
        );

        // Settling A writes the bucket back to per-swap truth: fair == virtual again.
        _settleSwap(swapA);
        _assertPrices(
            "cp5.settledA",
            1000025695020000000,
            1000025695020000000,
            1000024096706666666,
            1000024096706666666,
            999980582235000000,
            999980582235000000,
            999980582235000000,
            999982380175000000
        );

        // Past B's expiry too (entered T0+4h, term 24h); settle and land on a quiet pool —
        // all modes converge per side.
        vm.warp(T0 + 29 hours);
        swapCore.updateMarketRateIndex(fixedMarketId);
        _settleSwap(swapB);
        _assertPrices(
            "cp6.settledB",
            1000026425623333333,
            1000026425623333333,
            1000026425623333333,
            1000026425623333333,
            999979863055000000,
            999979863055000000,
            999979863055000000,
            999979863055000000
        );
    }
}
