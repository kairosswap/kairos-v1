// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @notice PROBE (CI-excluded): mint/burn tax for a calm HIGH-RATE market whose folded lpRates sit
///         in the 14-18% range — the cohort the proposed (14,18] narrow band would cover. On a
///         layout WITHOUT that band the whole book prices through the open high cap (unconditional
///         composition bracket, no netting gate); WITH it, the gate applies and a calm cohort nets.
///         Run before/after the band change and compare the steady-state columns.
///         Scenario mirrors SharePriceTimeline90d's calm run shifted up: 15.2% base +1bp/day drift,
///         2 staggered buys per 5d step (+-5bp wiggle), riskPremium 0.5%, utilFee ~1% slope,
///         expiries settled as due; transactable mint/burn measured by probe ops under
///         snapshot/revert.
contract DbgHighRateOpenCapTax is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 365 days;
    uint32 internal constant TERM = 90 days;
    uint32 internal constant BI = (TERM + 5) / 6;
    uint32 internal constant NBUCK = 12;
    uint256 internal constant SIM_DAYS = 150;
    uint256 internal constant STEP = 5 days;
    uint256 internal constant POOL = 10_000_000e6;
    uint256 internal constant PROBE = 10_000e6;
    uint256 internal constant NOTIONAL = 8_000_000e6; // ~65% util at 36 live swaps (2x lev, 15% base)

    MockOracle internal refO;
    MockOracle internal fixedO;
    MockOracle internal floatO;
    MockOracle internal rpO;
    bytes32 internal mkt;

    address internal incumbent = makeAddr("incumbent");
    address internal probeLp = makeAddr("probeLp");
    address internal minter = makeAddr("minter");
    address internal swapBuyer = makeAddr("swapBuyer");

    uint256 internal T0;
    uint256 internal cumIdx;
    uint256 internal lastPoke;

    bytes32[] internal openIds;
    uint256[] internal openExpiries;

    /// @dev Calm high-rate path: 15.2% +1bp/day (15.2% -> 16.7% over 150d). Folded lpRate =
    ///      base + ~30bp tenor spread + ~1% utilFee + 0.5% riskPremium ~ 16.9-18.4%... kept under
    ///      18% via the fee haircut below; all entries land in (14,18].
    function _borrowRate(uint256 t) internal view returns (uint256) {
        return 0.152e18 + ((t - T0) / 1 days) * 0.0001e18;
    }

    function _fund(address a, uint256 amt) internal {
        token.mint(a, amt);
        vm.prank(a);
        token.approve(address(swapCore), type(uint256).max);
    }

    function _sync(uint256 t) internal {
        if (t > lastPoke) {
            uint256 s = lastPoke;
            while (s < t) {
                uint256 e = s + 1 days > t ? t : s + 1 days;
                cumIdx += _borrowRate(s) * 1e9 * (e - s) / YEAR;
                s = e;
            }
            vm.warp(t);
            refO.setCumulativeIndex(cumIdx);
            swapCore.updateMarketRateIndex(mkt);
            lastPoke = t;
        }
        uint256 n = 0;
        bytes32[] memory due = new bytes32[](openIds.length);
        for (uint256 i = 0; i < openIds.length;) {
            if (openExpiries[i] < t) {
                due[n++] = openIds[i];
                openIds[i] = openIds[openIds.length - 1];
                openExpiries[i] = openExpiries[openExpiries.length - 1];
                openIds.pop();
                openExpiries.pop();
            } else {
                i++;
            }
        }
        if (n > 0) {
            assembly { mstore(due, n) }
            swapCore.makePayment(due);
        }
    }

    function _buyAt(uint256 t, int256 wiggle) internal {
        _sync(t);
        int256 r = int256(_borrowRate(t)) + 0.003e18 + wiggle;
        fixedO.setValue(r);
        floatO.setValue(r);
        _fund(swapBuyer, NOTIONAL / 10);
        vm.prank(swapBuyer);
        bytes32 id = swapCore.buySwap(mkt, NOTIONAL, swapBuyer, type(int256).max, type(uint256).max, type(uint256).max);
        openIds.push(id);
        openExpiries.push(t + TERM);
    }

    function _mintPrice() internal returns (uint256 p) {
        uint256 snap = vm.snapshotState();
        (uint256 sh0,,) = swapCore.getPoolMetrics(mkt);
        _fund(minter, PROBE);
        vm.prank(minter);
        swapCore.supplyCollateral(mkt, PROBE, minter, 0);
        (uint256 sh1,,) = swapCore.getPoolMetrics(mkt);
        p = PROBE * 1e18 / (sh1 - sh0);
        require(vm.revertToState(snap), "revert");
    }

    function _burnPrice() internal returns (uint256 p) {
        uint256 snap = vm.snapshotState();
        vm.roll(block.number + 1);
        (uint256 sh0,,) = swapCore.getPoolMetrics(mkt);
        uint256 bal0 = token.balanceOf(probeLp);
        vm.prank(probeLp);
        swapCore.withdrawCollateral(mkt, type(uint256).max, probeLp, probeLp, 0, 0);
        (uint256 sh1,,) = swapCore.getPoolMetrics(mkt);
        p = (token.balanceOf(probeLp) - bal0) * 1e18 / (sh0 - sh1);
        require(vm.revertToState(snap), "revert");
    }

    function test_timeline_calmHighRate_14to18() public {
        console.log("== CALM HIGH-RATE: 15.2% +1bp/day, folded lpRates in 14-18% ==");
        T0 = 1_900_000_000;
        lastPoke = T0;
        cumIdx = RAY;
        vm.warp(T0);
        refO = new MockOracle();
        fixedO = new MockOracle();
        floatO = new MockOracle();
        rpO = new MockOracle();
        refO.setValue(0);
        refO.setCumulativeIndex(RAY);
        fixedO.setValue(0.155e18);
        fixedO.setCompoundedQuote(true);
        floatO.setValue(0.155e18);
        rpO.setValue(0.005e18);
        // utilFeeSlope 0.5% (vs the 1% baseline) keeps the folded top of the drift under 18%.
        (mkt,) = swapCore.createMarket(
            address(refO), address(fixedO), address(floatO), address(token),
            2e18, TERM, 0.005e18, 0.9e18, 0, true, 0, 0.05e18, NBUCK, BI,
            address(rpO), address(rpO), false, 1,
            Types.RateConvention.Cumulative, 0, false, address(0), type(uint256).max, type(uint256).max
        );
        _fund(incumbent, POOL);
        vm.prank(incumbent);
        swapCore.supplyCollateral(mkt, POOL, incumbent, 0);
        _fund(probeLp, PROBE);
        vm.prank(probeLp);
        swapCore.supplyCollateral(mkt, PROBE, probeLp, 0);

        console.log("day | util% | live | mint / burn / fair (1e6 = 1.0) | mint-burn bps | fair-burn bps");
        uint256 maxFbSteady;
        uint256 maxMbSteady;
        uint256 sumMb;
        uint256 nSteady;
        for (uint256 day = 0; day <= SIM_DAYS; day += 5) {
            uint256 t = T0 + day * 1 days;
            if (day > 0) {
                _buyAt(t - STEP + 1 days, int256(0.0005e18));
                _buyAt(t - STEP + 3 days + 12 hours, -int256(0.0005e18));
            }
            _sync(t);
            (, uint256 tc, uint256 lc) = swapCore.getPoolMetrics(mkt);
            uint256 mintP = _mintPrice();
            uint256 burnP = _burnPrice();
            uint256 fairP = swapCore.getPoolSharePrice(mkt);
            uint256 mbBps = mintP > burnP ? (mintP - burnP) * 10000 / mintP : 0;
            uint256 fbBps = fairP > burnP ? (fairP - burnP) * 10000 / fairP : 0;
            console.log(string.concat(
                vm.toString(day), " | ", vm.toString(lc * 100 / tc), " | ", vm.toString(openIds.length), " | ",
                vm.toString(mintP / 1e12), " / ", vm.toString(burnP / 1e12), " / ", vm.toString(fairP / 1e12),
                " | ", vm.toString(mbBps), " | ", vm.toString(fbBps)
            ));
            if (day >= 90) {
                if (fbBps > maxFbSteady) maxFbSteady = fbBps;
                if (mbBps > maxMbSteady) maxMbSteady = mbBps;
                sumMb += mbBps;
                nSteady++;
            }
        }
        console.log("steady-state (day>=90): max mint-burn bps:", maxMbSteady);
        console.log("steady-state (day>=90): avg mint-burn bps:", sumMb / nSteady);
        console.log("steady-state (day>=90): max fair-burn bps:", maxFbSteady);
    }
}
