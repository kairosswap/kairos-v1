// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @notice Share-price timeline characterization + the calm-run REGRESSION PINS for the
///         maturity-kink fix (steady-state exit tax ~0, mint-burn spread bracket-free — see the
///         assertions at the end of _run). Un-prefixed deliberately: CI excludes Dbg* contracts
///         and these pins must run there. Scenario: mint/burn/fair timeline for a
///         normal Cumulative market — 90d-term swaps, Aave-USDC-like floating rate path (4.5% base,
///         a 7% spike mid-life, then normalization), swaps bought continuously (2 per 5d step),
///         utilFee (1% slope) + riskPremium (0.5%) accruing, expiries settled as they come due.
///         Every 5 days it logs the TRANSACTABLE mint and burn prices (measured by probe
///         deposit/withdraw under snapshot/revert — so vesting caps, margins, and bracket effects
///         are all included exactly as an LP would experience them) plus the informational fair
///         mid. 180 days total: days 0-90 are the ramp (book fills, no expiries), days 90-180 are
///         steady state (buys + settlements rolling).
///         What to read off the output: burn-price growth = realized LP economics (fees + premium
///         + rate margin accruing); mint-burn spread = the round-trip tax at that instant;
///         fair-burn gap = income recognized but not yet realizable (deferral, paid at settlement).
contract SharePriceTimeline90d is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 365 days;
    uint32 internal constant TERM = 90 days;
    uint32 internal constant BI = (TERM + 5) / 6; // E729 floor: 7 active windows
    uint32 internal constant NBUCK = 12;
    uint256 internal constant SIM_DAYS = 180;
    uint256 internal constant STEP = 5 days;
    uint256 internal constant POOL = 10_000_000e6; // 10M USDC incumbent
    uint256 internal constant PROBE = 10_000e6; //   10k probe deposits
    uint256 internal constant NOTIONAL = 27_000_000e6; // ~65% util at 36 live swaps (2x lev)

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
    uint256 internal cumIdx; // running reference index (RAY)
    uint256 internal lastPoke;
    uint256 internal probeShares;

    bytes32[] internal openIds;
    uint256[] internal openExpiries;

    bool internal calmPath;

    /// @dev Aave-USDC-ish borrow rate path (WAD). Calm variant: gentle +1bp/day drift (4.5% -> 6.3%
    ///      over 180d). Episodic variant: a 15-day 7% utilization-spike, then normalization —
    ///      floating runs 220bp above the pre-spike fixed entries, loading aged cohorts with MTM.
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

    /// @dev Warp to t, accrue the reference index at the piecewise borrow rate, snapshot, and
    ///      settle everything due — keeps E415 closed so LP probes and buys never block.
    function _sync(uint256 t) internal {
        if (t > lastPoke) {
            // Piecewise-linear accrual: integrate the borrow rate over (lastPoke, t] in 1-day slices
            // so the index path bends with the schedule rather than jumping at pokes.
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
        // Settle due swaps (swap-and-pop; batch per sync).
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
        int256 r = int256(_borrowRate(t)) + 0.003e18 + wiggle; // fixed leg = floating + 30bp tenor spread
        fixedO.setValue(r);
        floatO.setValue(r);
        _fund(swapBuyer, NOTIONAL / 20);
        vm.prank(swapBuyer);
        bytes32 id = swapCore.buySwap(mkt, NOTIONAL, swapBuyer, type(int256).max, type(uint256).max, type(uint256).max);
        openIds.push(id);
        openExpiries.push(t + TERM);
    }

    /// @dev Transactable prices via probe ops under snapshot/revert — the timeline is untouched.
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

    function test_timeline_90dCumulative_calmMarket() public {
        calmPath = true;
        _run("== CALM: +1bp/day drift, no episodes (the organic baseline) ==");
    }

    function test_timeline_90dCumulative_rateEpisode() public {
        calmPath = false;
        _run("== EPISODIC: 15-day 7% spike at day 45, then normalization ==");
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
        rpO.setValue(0.005e18); // 0.5% risk premium accruing to the pool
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
        (uint256 shBefore,,) = swapCore.getPoolMetrics(mkt);
        vm.prank(probeLp);
        swapCore.supplyCollateral(mkt, PROBE, probeLp, 0);
        (uint256 shAfter,,) = swapCore.getPoolMetrics(mkt);
        probeShares = shAfter - shBefore;

        console.log("day | util% | live | mint / burn / fair (1e6 = 1.0) | mint-burn bps | fair-burn bps");
        uint256 maxFbSteady; // max fair-burn gap (the exit tax) over the steady state, calm run
        uint256 maxMbSteady; // max mint-burn spread over the steady state, calm run
        for (uint256 day = 0; day <= SIM_DAYS; day += 5) {
            uint256 t = T0 + day * 1 days;
            if (day > 0) {
                // Two staggered buys inside the elapsed step, +-5bp rate wiggle around the curve.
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
                _pad(day), " | ", _pad(lc * 100 / tc), " | ", _pad(openIds.length), " | ",
                _pad(mintP / 1e12), " / ", _pad(burnP / 1e12), " / ", _pad(fairP / 1e12),
                " | ", _pad(mbBps), " | ", _pad(fbBps)
            ));
            if (day >= 90) {
                if (fbBps > maxFbSteady) maxFbSteady = fbBps;
                if (mbBps > maxMbSteady) maxMbSteady = mbBps;
            }
        }
        // REGRESSION PIN (calm run): the dying-cohort straddle spikes are structurally gone.
        // Pre-kink-corner, the stale-box straddle guard bracket produced steady-state fair-burn
        // gaps of 186-602bp and mint-burn oscillations up to 1163bp; post-fix, burn tracks fair
        // exactly (exit tax 0) and mint-burn is only the smooth accrued-vs-fair drift divergence.
        if (calmPath) {
            assertLe(maxFbSteady, 10, "calm steady-state exit tax (fair-burn) must stay ~0");
            // Post-fix measured max is 272bp (pure accrued-vs-fair drift); the historical straddle
            // spikes started at ~300bp, so the pin must sit BELOW that band's low end.
            assertLe(maxMbSteady, 295, "calm steady-state mint-burn spread must stay bracket-free");
        }
    }

    function _pad(uint256 v) internal pure returns (string memory) {
        return vm.toString(v);
    }
}
