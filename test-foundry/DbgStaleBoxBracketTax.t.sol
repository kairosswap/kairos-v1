// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @notice PROBE (CI-excluded): the stale-box tax ON THE BRACKET PATH — the regime
///         DbgExitChurnStaleBox could not see (its organic books pass the danger gate, and
///         netting ignores box width). Here the bucket genuinely FAILS the gate: three co-located
///         Cumulative BUY_FIXED swaps at 6.1% / 6.5% / 7.9% (one band, one window, 4x leverage,
///         floating flat at 5%) — the 7.9% member's buyer-side loss exceeds its collateral near
///         expiry, so the bucket brackets (the LpWithdrawTaxRegimes 147bp regime). The 7.9%
///         extreme then EARLY-EXITS at day 60 (liquidation shares the same removeSwapFromBucket
///         path). Value boxes are widen-only, so the bucket keeps the 7.9% corner while only the
///         benign 6.1%/6.5% members remain.
///         Arms, all valued at TERM - 1 day:
///           A: all three members stay                 -> the bracket-tax reference
///           B: 7.9% exits at day 60 (STALE box)       -> survivors priced against the ghost corner
///           C: only 6.1%/6.5% ever bought (FRESH box) -> what B would price at if boxes shrank
///         Stale-box tax = exitBps(B) - exitBps(C). Same survivor cohort, same timestamps; the
///         arms differ only in the box (plus B's realized exit economics, which move price LEVEL,
///         not the fair-burn SPREAD).
///
///         FINDING (2026-07-30): pre-fix A / B / C = 144 / 75 / 0 bps — the stale box cost the
///         benign survivors 75bp until the bucket drained. The member that gets LIQUIDATED is by
///         definition the cap-binding box extreme, so in the liquidation flow this staleness was
///         the NORM. FIXED the same day by certified box tightening (PoolInternalsLib.
///         certifiedBoxTighten, wired into Utils.removeSwapFromBucket): the survivors' second
///         moments re-derive the box via the weighted Samuelson bound, so the ghost corner is gone
///         and B now equals C — this probe now measures stale-box tax == 0. See
///         BucketCertifiedTighten.t.sol (containment proof + tax regression) and
///         lp-withdraw-tax-findings.md §8.6.
contract DbgStaleBoxBracketTax is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;

    uint32 internal constant TERM = 90 days;
    uint32 internal constant NB = 25;
    uint32 internal constant BI = (uint32(TERM) + 5) / 6;
    uint64 internal constant LEV = 4e18;
    int256 internal constant R_LO = 0.061e18;
    int256 internal constant R_MID = 0.065e18;
    int256 internal constant R_HI = 0.079e18; // the cap-binding extreme
    uint256 internal constant EXIT_AT = 60 days;

    function _freshOracles() internal {
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        rpO.setValue(0);
        baseO.setCompoundedQuote(true);
        refO.setValue(0.05e18);
        baseO.setValue(0.05e18);
        floatBaseO.setValue(0.05e18);
    }

    function _exitBps(bytes32 mkt) internal view returns (uint256) {
        uint256 fair = swapCore.getPoolSharePrice(mkt);
        uint256 burn = swapCore.getPoolBurnPrice(mkt);
        if (fair == 0 || burn >= fair) return 0;
        return ((fair - burn) * 10000) / fair;
    }

    /// @dev Stages the market and the chosen members; optionally exits the R_HI member at day 60.
    ///      Always valued at TERM - 1 day with floating flat at 5%.
    function _stage(bool withHi, bool exitHi) internal returns (bytes32 mkt) {
        _freshOracles();
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            LEV, TERM, 0, 0.9e18, 0, true, DEFAULT_EARLY_EXIT_FEE, 0, NB, BI,
            address(rpO), address(rpO), false, 1, Types.RateConvention.Cumulative, 0, false, address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, mkt, 500_000e6);
        _supplyCollateral(lp2, mkt, 500_000e6);
        baseO.setValue(R_LO); floatBaseO.setValue(R_LO); swapCore.updateMarketRateIndex(mkt);
        _buySwap(buyer1, mkt, 1_000_000e6);
        baseO.setValue(R_MID); floatBaseO.setValue(R_MID);
        _buySwap(buyer2, mkt, 1_000_000e6);
        bytes32 hiId;
        if (withHi) {
            baseO.setValue(R_HI); floatBaseO.setValue(R_HI);
            hiId = _buySwap(buyer3, mkt, 1_000_000e6);
        }
        refO.setValue(0.05e18);
        if (exitHi) {
            _advanceTime(EXIT_AT);
            swapCore.updateMarketRateIndex(mkt);
            baseO.setValue(0.065e18); // fresh remaining-tenor quote for the early-exit settlement
            Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
            reqs[0] = Types.ExitRequest({ swapId: hiId, minExitAmount: 0 });
            vm.prank(buyer3);
            swapCore.exitSwapEarly(reqs, buyer3);
            _advanceTime(TERM - 1 days - EXIT_AT);
        } else {
            _advanceTime(TERM - 1 days);
        }
        swapCore.updateMarketRateIndex(mkt);
    }

    function test_staleBoxBracketTax() public {
        uint256 gAll = _exitBps(_stage(true, false)); // A: 3 members, bracket reference
        uint256 gStale = _exitBps(_stage(true, true)); // B: extreme exited, box stale
        uint256 gFresh = _exitBps(_stage(false, false)); // C: extreme never existed, box fresh
        console.log("bracket-path exit bps  all-3 / stale-box survivors / fresh-box survivors:");
        console.log("  ", gAll, gStale, gFresh);
        console.log("  stale-box tax (B - C):", gStale > gFresh ? gStale - gFresh : 0);
    }
}
