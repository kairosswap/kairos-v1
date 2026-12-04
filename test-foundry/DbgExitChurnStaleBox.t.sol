// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @notice PROBE (CI-excluded): how much mint/burn tax do STALE VALUE BOXES from early exits
///         actually add? Value boxes are widen-only: removeSwapFromBucket subtracts the weighted
///         moments but leaves min/max entryTime/rate/index behind, so a bucket whose extreme
///         member early-exits keeps pricing against a box wider than its live membership until it
///         drains. This measures the effect A/B: the SharePriceTimeline90d scenario with a wider
///         (+-50bp) rate wiggle, run with and without churn — churn exits the FIRST swap of each
///         step's pair (the +50bp, earliest-entry member: the box extreme in both the rate and
///         entry-time dimensions) at age ~45d via exitSwapEarly. Liquidations share the same
///         removeSwapFromBucket path, so this stands in for both.
///         Compare the steady-state (day >= 90) mint-burn and fair-burn columns between arms:
///         any stale-box cost shows up as a corner-churn excess over interior-churn. Exit fee is
///         0 so the arms differ only by the removals themselves.
///
///         FINDING (2026-07-30, 2x leverage, 90d Cumulative, ~65% util): the stale-box cost is
///         ~ZERO. Corner churn vs interior churn steady-state avg mint-burn: 103 vs 111 bps
///         (calm), 110 vs 122 bps (episodic) — the stale-box arm is within noise of (marginally
///         below) the no-staleness arm. The ~110bps both churn arms carry over the no-churn
///         baseline is the economics of exiting (realized PnL, less deferred income, thinner
///         book), not bracket conservatism. Consistent with routing: organic books pass the
///         danger gate and net regardless of box width; stale boxes only matter on the bracket
///         path — WHICH THIS PROBE DOES NOT REACH. Scope this finding to gate-passing books:
///         DbgStaleBoxBracketTax measures the bracket-path regime directly and finds a REAL
///         75bp ghost-corner tax on the surviving cohort (vs 0 with a fresh box), so the
///         stale-box work item stays OPEN for gate-failing regimes.
contract DbgExitChurnStaleBox is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 365 days;
    uint32 internal constant TERM = 90 days;
    uint32 internal constant BI = (TERM + 5) / 6;
    uint32 internal constant NBUCK = 12;
    uint256 internal constant SIM_DAYS = 180;
    uint256 internal constant STEP = 5 days;
    uint256 internal constant POOL = 10_000_000e6;
    uint256 internal constant PROBE = 10_000e6;
    uint256 internal constant NOTIONAL = 18_000_000e6; // 3 buys/step (was 2x27M): same util
    uint256 internal constant EXIT_AGE = 45 days;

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
    uint256[] internal openEntries;
    uint8[] internal openKind; // 0 = +50bp earliest (box corner), 1 = 0bp middle (interior), 2 = -50bp latest

    bool internal calmPath;
    uint8 internal churnMode; // 0 = none, 1 = exit corner members, 2 = exit interior members

    function _borrowRate(uint256 t) internal view returns (uint256) {
        uint256 d = (t - T0) / 1 days;
        if (calmPath) return 0.045e18 + d * 0.0001e18;
        if (d < 45) return 0.045e18;
        if (d < 60) return 0.07e18;
        if (d < 120) return 0.055e18;
        return 0.048e18;
    }

    function _fund(address a, uint256 amt) internal {
        token.mint(a, amt);
        vm.prank(a);
        token.approve(address(swapCore), type(uint256).max);
    }

    function _drop(uint256 i) internal {
        openIds[i] = openIds[openIds.length - 1];
        openExpiries[i] = openExpiries[openExpiries.length - 1];
        openEntries[i] = openEntries[openEntries.length - 1];
        openKind[i] = openKind[openKind.length - 1];
        openIds.pop();
        openExpiries.pop();
        openEntries.pop();
        openKind.pop();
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
                _drop(i);
            } else {
                i++;
            }
        }
        if (n > 0) {
            assembly { mstore(due, n) }
            swapCore.makePayment(due);
        }
    }

    /// @dev Early-exit every live swap of the targeted kind aged >= EXIT_AGE. Mode 1 exits the
    ///      +50bp/earliest member (a box corner in rate AND entry time: removal leaves the box
    ///      stale); mode 2 exits the 0bp/middle member (interior in every box dimension: removal
    ///      leaves NO staleness). Same cadence and count — the mode delta isolates the stale-box
    ///      cost from the economics of exiting per se.
    function _churnExits(uint256 t) internal {
        uint8 target = churnMode == 1 ? 0 : 1;
        for (uint256 i = 0; i < openIds.length;) {
            if (openKind[i] == target && t - openEntries[i] >= EXIT_AGE && openExpiries[i] > t) {
                Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
                reqs[0] = Types.ExitRequest({ swapId: openIds[i], minExitAmount: 1 });
                vm.prank(swapBuyer);
                swapCore.exitSwapEarly(reqs, swapBuyer);
                _drop(i);
            } else {
                i++;
            }
        }
    }

    function _buyAt(uint256 t, int256 wiggle, uint8 kind) internal {
        _sync(t);
        int256 r = int256(_borrowRate(t)) + 0.003e18 + wiggle;
        fixedO.setValue(r);
        floatO.setValue(r);
        _fund(swapBuyer, NOTIONAL / 20);
        vm.prank(swapBuyer);
        bytes32 id = swapCore.buySwap(mkt, NOTIONAL, swapBuyer, type(int256).max, type(uint256).max, type(uint256).max);
        openIds.push(id);
        openExpiries.push(t + TERM);
        openEntries.push(t);
        openKind.push(kind);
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

    function test_calm_noChurn() public {
        calmPath = true;
        churnMode = 0;
        _run("== CALM, no churn (3-buy baseline) ==");
    }

    function test_calm_cornerChurn() public {
        calmPath = true;
        churnMode = 1;
        _run("== CALM, corner churn (box-extreme member exits at 45d -> stale boxes) ==");
    }

    function test_calm_interiorChurn() public {
        calmPath = true;
        churnMode = 2;
        _run("== CALM, interior churn (interior member exits at 45d -> no staleness) ==");
    }

    function test_episodic_noChurn() public {
        calmPath = false;
        churnMode = 0;
        _run("== EPISODIC, no churn (3-buy baseline) ==");
    }

    function test_episodic_cornerChurn() public {
        calmPath = false;
        churnMode = 1;
        _run("== EPISODIC, corner churn (stale boxes) ==");
    }

    function test_episodic_interiorChurn() public {
        calmPath = false;
        churnMode = 2;
        _run("== EPISODIC, interior churn (no staleness) ==");
    }

    function _run(string memory label) internal {
        console.log(label);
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
        fixedO.setValue(0.048e18);
        fixedO.setCompoundedQuote(true);
        floatO.setValue(0.048e18);
        rpO.setValue(0.005e18);
        (mkt,) = swapCore.createMarket(
            address(refO), address(fixedO), address(floatO), address(token),
            2e18, TERM, 0.01e18, 0.9e18, 0, true, 0, 0.05e18, NBUCK, BI,
            address(rpO), address(rpO), false, 1,
            Types.RateConvention.Cumulative, 0, false, address(0), type(uint256).max, type(uint256).max
        );
        _fund(incumbent, POOL);
        vm.prank(incumbent);
        swapCore.supplyCollateral(mkt, POOL, incumbent, 0);
        _fund(probeLp, PROBE);
        vm.prank(probeLp);
        swapCore.supplyCollateral(mkt, PROBE, probeLp, 0);

        console.log("day | util% | live | mint / burn / fair | mint-burn bps | fair-burn bps");
        uint256 maxFb;
        uint256 maxMb;
        uint256 sumMb;
        uint256 nS;
        for (uint256 day = 0; day <= SIM_DAYS; day += 5) {
            uint256 t = T0 + day * 1 days;
            if (day > 0) {
                _buyAt(t - STEP + 1 days, int256(0.005e18), 0);
                _buyAt(t - STEP + 2 days + 6 hours, int256(0), 1);
                _buyAt(t - STEP + 3 days + 12 hours, -int256(0.005e18), 2);
            }
            _sync(t);
            if (churnMode != 0) _churnExits(t);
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
                if (fbBps > maxFb) maxFb = fbBps;
                if (mbBps > maxMb) maxMb = mbBps;
                sumMb += mbBps;
                nS++;
            }
        }
        console.log("steady-state max mint-burn bps:", maxMb);
        console.log("steady-state avg mint-burn bps:", sumMb / nS);
        console.log("steady-state max fair-burn bps:", maxFb);
    }
}
