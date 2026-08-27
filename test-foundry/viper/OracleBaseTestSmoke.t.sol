// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import { OracleBaseTest } from "./OracleBaseTest.sol";
import { ITenorRateOracle } from "../../contracts/interfaces/External.sol";

/// @title OracleBaseTestSmoke
/// @notice Proves {OracleBaseTest} deploys USABLE real oracles: the Cumulative BUY_FIXED +
///         BUY_FLOATING market pair is created against real IndexBaseRateV1 /
///         RawIndexBaseRateV1 / RiskRateOracle logic (the creation-time probe of every
///         oracle slot passed, which a MockOracle fallback would not exercise), the pool
///         accepts LP collateral and a real buy, and the base-rate oracle's
///         `getRateByTenor` genuinely responds to the {_moveBaseRate} manipulation helper.
contract OracleBaseTestSmoke is OracleBaseTest {
    function test_realOracleMarketWorks() public {
        // (a) Both markets were created against the real oracles. createMarket ran
        //     Utils.probeOraclesForMarketCreation against every real oracle slot
        //     (reference cumulative index, real base-rate curve incl. the E613/E614
        //     compounded-quote gate, and the wrapper-fronted risk premium getRate) — so
        //     non-zero ids here mean the real oracle logic passed the creation gate.
        assertTrue(fixedMarketId != bytes32(0), "fixed market created");
        assertTrue(floatingMarketId != bytes32(0), "floating market created");
        assertTrue(fixedMarketId != floatingMarketId, "distinct paired markets");

        // The real base oracle reads valid & non-zero at creation time.
        (int256 rateBefore, bool okBefore) =
            ITenorRateOracle(address(fixedBaseOracle)).getRateByTenor(DEFAULT_SWAP_TERM);
        assertTrue(okBefore, "real base oracle valid pre-move");
        assertGt(rateBefore, 0, "real base oracle non-zero pre-move");

        // Real risk-premium wrapper attests a valid up-side rate (what SwapCore read at creation).
        (int256 premiumBefore, bool premiumOk) = fixedPremiumOracle.getRate();
        assertTrue(premiumOk, "real risk premium wrapper valid");
        assertEq(premiumBefore, INITIAL_UP_PREMIUM, "wrapper routes the up-side premium");

        // (b) Real usage: LP supplies collateral and a buyer opens a swap against the pool.
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);

        (, uint256 totalCollateral, ) = _getPoolMetrics(fixedMarketId);
        assertEq(totalCollateral, 1_000_000e6, "LP collateral in pool");

        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        (, uint256 notionalAmount,, bool settled) = _getSwapState(swapId);
        assertEq(notionalAmount, 100_000e6, "swap opened with expected notional");
        assertFalse(settled, "fresh swap not settled");

        // (c) Manipulation actually reaches real oracle logic: doubling the encoded realized
        //     TWAR roughly doubles the tenor rate the oracle reports.
        _moveBaseRate(DEFAULT_BASE_RATE * 2); // 5% -> 10%
        (int256 rateAfter, bool okAfter) =
            ITenorRateOracle(address(fixedBaseOracle)).getRateByTenor(DEFAULT_SWAP_TERM);
        assertTrue(okAfter, "real base oracle valid post-move");
        assertGt(rateAfter, rateBefore, "getRateByTenor moved after manipulation");
        // ~2x within tenor-bump tolerance.
        assertApproxEqRel(rateAfter, rateBefore * 2, 0.02e18, "rate roughly doubled");

        // The BUY_FLOATING raw oracle moved too (un-bumped realized TWAR reads ~the rate itself).
        (int256 rawAfter, bool rawOk) =
            ITenorRateOracle(address(floatingBaseOracle)).getRateByTenor(DEFAULT_SWAP_TERM);
        assertTrue(rawOk, "raw oracle valid post-move");
        assertApproxEqRel(rawAfter, DEFAULT_BASE_RATE * 2, 0.01e18, "raw oracle reads doubled realized rate");
    }
}
