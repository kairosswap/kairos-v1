// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @title ProdBucketNettingTax
/// @notice Regression: PROD-REALISTIC heterogeneous buckets must reach the narrow-band netting path,
///         keeping the LP mint/burn round-trip at netting levels (~0 bps) instead of the aggregate-
///         collateral bracket (~2× bucket utilization; measured 2,268 bps at ~11% util when this
///         regressed).
///
///         Realistic prod buckets are heterogeneous in 3-4 box dimensions: entry time + entry index
///         (always, for staggered entries), utilFee (every prod market ships a 1% utilization-fee
///         slope, and BUY_FIXED folds the fee into the stored swapRate — so the rate box widens too),
///         and in-band base-rate drift. Under MAX_CORNERS == 4 those buckets tripped the corner-count
///         fallback in `_boundsFallback` BEFORE the netting gate and took the full collateral bracket.
///         With the full 32-corner enumeration (cheap via the (index, entryTime) exp/ln hoist — see
///         SwapFormulas.calculateBucketPnLDualRange), they stay on the tight path and net.
///
///         Setup mirrors WideBucketMintBurnSpread: 180d term, 18d buckets (exactly the E729 floor,
///         bucketInterval × MAX_ACTIVE_WINDOWS == swapTerm), 8 staggered buys over 6d in one bucket,
///         valued mid-life. Cumulative convention, 15% band-interior rate (band (14,16]).
contract ProdBucketNettingTax is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt;

    uint64 internal constant LEV = 1e18;
    uint32 internal constant TERM = 180 days;
    uint32 internal constant BI = 30 days;
    int256 internal constant RATE = 0.15e18;
    uint256 internal constant LP_AMT = 2_000_000e6;
    uint256 internal constant BUY_NOTIONAL = 400_000e6;
    uint256 internal constant K = 8;
    uint256 internal constant MIDLIFE = 80 days;

    /// @dev Netted regimes must round-trip at dust: the only spread left is the conservative
    ///      nettingMargin pair (O(bucketInterval²), sub-bp at W=6d). 2 bps leaves fuzz headroom while
    ///      still failing loudly if any regime falls back to the collateral bracket (thousands of bps).
    uint256 internal constant MAX_ROUND_TRIP_BPS = 2;

    function _mkMarket(uint256 slopeWad) internal {
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        refO.setValue(RATE);
        baseO.setValue(RATE);
        baseO.setCompoundedQuote(true);
        floatBaseO.setValue(RATE);
        rpO.setValue(0);
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            LEV, TERM, slopeWad, 0.7e18, 0, true, DEFAULT_EARLY_EXIT_FEE, DEFAULT_LIQ_INCENTIVE,
            27, BI, address(rpO), address(rpO), false, 1, Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), 0, type(uint256).max
        );
        vm.warp(BI * 1000);
        swapCore.updateMarketRateIndex(mkt);
    }

    /// @dev Implied mint price via a snapshot-reverted probe deposit (the transactable mint price,
    ///      including any vesting/anchor effects a raw view would miss).
    function _impliedMint() internal returns (uint256 mint) {
        uint256 snap = vm.snapshotState();
        address prober = makeAddr("mintProber");
        uint256 amt = 1_000_000e6;
        token.mint(prober, amt);
        vm.roll(block.number + 1);
        vm.startPrank(prober);
        token.approve(address(swapCore), amt);
        uint256 before = swapCore.getLpShares(mkt, prober);
        swapCore.supplyCollateral(mkt, amt, prober, 0);
        uint256 shares = swapCore.getLpShares(mkt, prober) - before;
        mint = shares == 0 ? 0 : (amt * WAD) / shares;
        vm.stopPrank();
        vm.revertToState(snap);
    }

    function _staggeredBuys(uint256 W, bool wiggleRate) internal {
        uint256 step = K < 2 ? 0 : W / (K - 1);
        for (uint256 i = 0; i < K; i++) {
            if (wiggleRate) {
                // +/- 5 bps around 15%, stays inside the (14,16] band
                int256 r = RATE + int256(i % 2 == 0 ? int256(0.0005e18) : -int256(0.0005e18));
                baseO.setValue(r);
                floatBaseO.setValue(r);
            }
            _buySwap(buyer1, mkt, BUY_NOTIONAL);
            if (step > 0 && i + 1 < K) {
                _advanceTime(step);
                swapCore.updateMarketRateIndex(mkt);
            }
        }
    }

    function _assertNets(string memory label) internal {
        _advanceTime(MIDLIFE);
        swapCore.updateMarketRateIndex(mkt);
        uint256 fair = swapCore.getPoolSharePrice(mkt);
        uint256 burn = swapCore.getPoolBurnPrice(mkt);
        uint256 mint = _impliedMint();
        uint256 rt = mint > burn ? mint - burn : 0;
        uint256 rtBps = fair == 0 ? 0 : rt * 10_000 / fair;
        console.log(label);
        console.log("  mint / burn / round-trip bps:", mint, burn, rtBps);

        assertGe(mint, burn, "mint price must not sit below burn (negative spread)");
        assertLe(rtBps, MAX_ROUND_TRIP_BPS, "heterogeneous bucket must net (~0 bps), not bracket");
    }

    /// 1% fee slope (prod value), flat base rate: fee + rate(=base+fee) + index + time het -> 16 corners
    function test_prodFeeSlope_hetero_nets() public {
        _mkMarket(0.01e18);
        _supplyCollateral(lp1, mkt, LP_AMT);
        _staggeredBuys(6 days, false);
        _assertNets("[1% fee slope, W=6d] realistic prod bucket");
    }

    /// slope 0, small in-band base-rate wiggle: rate + index + time het -> 8 corners
    function test_rateWiggle_hetero_nets() public {
        _mkMarket(0);
        _supplyCollateral(lp1, mkt, LP_AMT);
        _staggeredBuys(6 days, true);
        _assertNets("[slope 0, +/-5bp in-band wiggle, W=6d] rate+index+time het");
    }

    /// control: slope 0, flat rate -> index + time het only -> 4 corners (netted before the fix too)
    function test_control_flat_nets() public {
        _mkMarket(0);
        _supplyCollateral(lp1, mkt, LP_AMT);
        _staggeredBuys(6 days, false);
        _assertNets("[control slope 0 flat, W=6d] index+time het only");
    }

    /// 1% fee slope, ZERO stagger (all same timestamp): fee + rate het only -> 4 corners
    function test_prodFeeSlope_sameInstant_nets() public {
        _mkMarket(0.01e18);
        _supplyCollateral(lp1, mkt, LP_AMT);
        _staggeredBuys(0, false);
        _assertNets("[1% fee slope, W=0] fee+rate het, same instant");
    }
}
