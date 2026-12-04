// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @notice ORGANIC-case LP-op gas for a 90d market at ~70% utilization with every
///         time window active. bucketInterval at the E729 floor (~12.9d) => 8 active windows. Organic
///         rates sit in 1-2 rate bands (base ~4.5% => band 3), so occupancy = 8 or 16 sub-buckets,
///         each multi-member heterogeneous (staggered entries, fee slope, rate wiggle => 16-corner
///         netting path — the realistic worst per-bucket path).
contract DbgRealistic90dGas is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 365 days;
    uint32 internal constant NBUCK = 12;
    uint256 internal constant POOL = 100_000_000e6;

    // Per-scenario (set by _cfg): term with bucketInterval at the E729 floor (term/10 ⇒ 11 active
    // windows for ANY tenor — occupancy is tenor-independent at the floor).
    uint32 internal TERM;
    uint32 internal BI;
    uint256 internal SETUP;

    function _cfg(uint32 term) internal {
        TERM = term;
        BI = (term + 5) / 6;
        SETUP = (1_900_000_000 / uint256(BI)) * uint256(BI);
    }

    MockOracle internal refO;
    MockOracle internal fixedO;
    MockOracle internal floatO;
    bytes32 internal mkt;

    address internal incumbent = makeAddr("incumbent");
    address internal lp = makeAddr("lp");
    address internal buyer = makeAddr("buyer");

    function _fund(address a, uint256 amt) internal {
        token.mint(a, amt);
        vm.prank(a);
        token.approve(address(swapCore), type(uint256).max);
    }

    function _seed() internal {
        vm.warp(SETUP);
        refO = new MockOracle();
        fixedO = new MockOracle();
        floatO = new MockOracle();
        refO.setValue(0);
        refO.setCumulativeIndex(RAY);
        fixedO.setValue(0.045e18);
        fixedO.setCompoundedQuote(true);
        floatO.setValue(0.045e18);
        (mkt,) = swapCore.createMarket(
            address(refO), address(fixedO), address(floatO), address(token),
            2e18, TERM, 0.01e18, 0.9e18, 0, true, 0, 0.05e18, NBUCK, BI,
            address(0), address(0), false, 1,
            Types.RateConvention.Cumulative, 0, false, address(0), type(uint256).max, type(uint256).max
        );
        _fund(incumbent, POOL);
        vm.prank(incumbent);
        swapCore.supplyCollateral(mkt, POOL, incumbent, 0);
        _fund(buyer, 500_000_000e6);
    }

    function _warpAndPoke(uint256 t) internal {
        vm.warp(t);
        refO.setCumulativeIndex(RAY + uint256(0.04e18) * 1e9 * (t - SETUP) / YEAR);
        swapCore.updateMarketRateIndex(mkt);
    }

    function _buyAt(uint256 t, int256 r, uint256 notional) internal {
        _warpAndPoke(t);
        fixedO.setValue(r);
        floatO.setValue(r);
        vm.prank(buyer);
        swapCore.buySwap(mkt, notional, buyer, type(int256).max, type(uint256).max, type(uint256).max);
    }

    /// @dev Band-center base rates: bands 3..6 (4.5%, 6.5%, 9.5%, 12.5% — the last two sit in the
    ///      3pp bands (8,11] and (11,14]). Centers leave headroom so the ~0.7% folded util fee and
    ///      the ±2bp wiggle stay inside the band during the fill.
    function _bandR(uint256 b) internal pure returns (int256) {
        if (b <= 1) return int256(0.045e18) + int256(b) * 0.02e18;
        return b == 2 ? int256(0.095e18) : int256(0.125e18);
    }

    /// @dev Fill 8 windows x `bands` (1..4). Per (window, band): 2 staggered rate-wiggled buys.
    ///      Notional sized so total locked ~= util target. locked/notional = base*term/(lev*YEAR).
    function _fill(uint256 bands, uint256 notionalPerSwap) internal {
        for (uint256 k = 0; k < 7; k++) {
            uint256 base = SETUP + k * BI;
            (uint256 o1, uint256 o2) = k == 0 ? (uint256(BI) * 85 / 100, uint256(BI) * 95 / 100) : (uint256(BI) / 10, uint256(BI) * 6 / 10);
            for (uint256 b = 0; b < bands; b++) {
                _buyAt(base + o1 + b * 60, _bandR(b) + 0.0002e18, notionalPerSwap);
            }
            for (uint256 b = 0; b < bands; b++) {
                _buyAt(base + o2 + b * 60, _bandR(b) - 0.0002e18, notionalPerSwap);
            }
        }
        uint256 bBase = SETUP + 7 * BI;
        for (uint256 b = 0; b < bands; b++) {
            _buyAt(bBase + 60 + b * 60, _bandR(b) + 0.0002e18, notionalPerSwap);
        }
        for (uint256 b = 0; b < bands; b++) {
            _buyAt(bBase + 1300 + b * 60, _bandR(b) - 0.0002e18, notionalPerSwap);
        }
    }

    function _measure(uint256 bands, uint256 notionalPerSwap, string memory label) internal {
        uint256 snap = vm.snapshotState();
        _seed();
        _fund(lp, 1_000_000e6);
        vm.prank(lp);
        swapCore.supplyCollateral(mkt, 1_000_000e6, lp, 0);
        _fill(bands, notionalPerSwap);
        (, uint256 totalCollateral, uint256 lockedCollateral) = swapCore.getPoolMetrics(mkt);
        vm.roll(block.number + 10);
        _fund(lp, 1_000e6);
        vm.prank(lp);
        uint256 g0 = gasleft();
        swapCore.supplyCollateral(mkt, 1_000e6, lp, 0);
        uint256 gSupply = g0 - gasleft();
        vm.roll(block.number + 1);
        vm.prank(lp);
        g0 = gasleft();
        swapCore.withdrawCollateral(mkt, type(uint256).max, lp, lp, 0, 0);
        uint256 gWithdraw = g0 - gasleft();
        console.log(label);
        console.log("  utilization (%):", lockedCollateral * 100 / totalCollateral);
        console.log("  occupied sub-buckets:", 11 * bands);
        console.log("  supply gas:", gSupply);
        console.log("  withdraw gas:", gWithdraw);
        require(vm.revertToState(snap), "revert");
    }

    function test_gas_realistic90d_oneBand() public {
        // 22 swaps, 70% of ~101M pool locked => ~3.21M locked/swap => notional ~= 3.21M/0.00555 ~= 578M
        _cfg(7776000);
        _measure(1, 578_000_000e6, "== 90d, ~70% util, 8 windows x 1 band (16 swaps) ==");
    }

    function test_gas_realistic90d_twoBands() public {
        // 44 swaps across 2 bands; higher bands lock more per notional: scale down to hold ~70%
        _cfg(7776000);
        _measure(2, 236_000_000e6, "== 90d, ~70% util, 8 windows x 2 bands (32 swaps) ==");
    }

    function test_gas_realistic90d_threeBands() public {
        // 66 swaps, sum(rates)=0.195: n = 71M / (22 * 0.1233 * 0.195) ~= 134M
        _cfg(7776000);
        _measure(3, 134_000_000e6, "== 90d, ~70% util, 8 windows x 3 bands (48 swaps) ==");
    }

    function test_gas_realistic90d_fourBands() public {
        // 88 swaps, sum(rates)=0.30: n = 71M / (22 * 0.1233 * 0.30) ~= 87M
        _cfg(7776000);
        _measure(4, 87_000_000e6, "== 90d, ~70% util, 8 windows x 4 bands (64 swaps) ==");
    }

    /// Tenor invariance at the E729 floor: bucketInterval = ceil(term/6) keeps 7 active windows for ANY
    /// term, so occupancy (and hence LP-op gas) should be ~flat across tenors at equal utilization.
    function test_gas_realistic30d_oneBand() public {
        // locked/swap = n*0.045*(30/365)/2 => n = 71M / (22 * 0.045 * 0.0411) ~= 1745M
        _cfg(2592000);
        _measure(1, 1_745_000_000e6, "== 30d, ~70% util, 8 windows x 1 band (16 swaps) ==");
    }

    function test_gas_realistic180d_oneBand() public {
        // locked/swap = n*0.045*(180/365)/2 => n = 71M / (22 * 0.045 * 0.2466) ~= 291M
        _cfg(15552000);
        _measure(1, 291_000_000e6, "== 180d, ~70% util, 8 windows x 1 band (16 swaps) ==");
    }
}
