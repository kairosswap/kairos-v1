// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @title WideBucketMintBurnSpread
/// @notice Absolute LP mint / fair / burn share prices in a REAL active Cumulative market whose swaps
///         land in ONE wide, entry-time-heterogeneous sub-bucket — the regime the netting margin
///         (SwapFormulas.nettingMargin) governs. Shows the OBSERVABLE round-trip spread a wide withdraw
///         bucket produces, and how it grows with the bucket width.
///
///         Setup is chosen to ISOLATE the margin's contribution:
///           - calm, FLAT rates (ref == base, held flat) → the bucket stays calm (netting engages) and
///             the accrued-vs-fair basis stays ~0, so mint ≈ fair ≈ burn except for the margin;
///           - util fee slope 0, risk premium 0 → every buy carries the same lpRate, so all K buys share
///             ONE narrow rate band (netting-eligible) and the only heterogeneity is ENTRY TIME/INDEX;
///           - staggered buys over a window W < bucketInterval, index accruing between them.
///         The W=0 row (all buys at one instant) is the homogeneous control: margin == 0, mint == burn.
///
///         mint = deposit/shares on a snapshot-reverted supply (what a deposit pays);
///         fair = getPoolSharePrice (informational mid); burn = getPoolBurnPrice (what a withdraw realizes).
///         Run: forge test --match-contract WideBucketMintBurnSpread -vv
contract WideBucketMintBurnSpread is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt; // BUY_FIXED

    uint64 internal constant LEV = 1e18; // 1x — keep marks small so the bucket stays calm (netting engages)
    uint32 internal constant TERM = 180 days;
    uint32 internal constant BI = 30 days; // wide buckets — E729: interval >= TERM/6 = 30 days
    int256 internal constant RATE = 0.15e18; // 15% → narrow band 15 (base+0 fee stays in-band)
    uint256 internal constant LP_AMT = 2_000_000e6; // $2M pool
    uint256 internal constant BUY_NOTIONAL = 400_000e6; // $400k/buy
    uint256 internal constant K = 8; // 8 buys → $3.2M bucket notional
    uint256 internal constant MIDLIFE = 80 days;

    function setUp() public override {
        super.setUp();
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        refO.setValue(RATE);
        baseO.setValue(RATE);
        baseO.setCompoundedQuote(true);
        floatBaseO.setValue(RATE);
        rpO.setValue(0);
        // util fee slope 0, maxKinkFee 0 → no fee heterogeneity, one narrow band for all buys.
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            LEV, TERM, 0, 0.7e18, 0, true, DEFAULT_EARLY_EXIT_FEE, DEFAULT_LIQ_INCENTIVE,
            27, BI, address(rpO), address(rpO), false, 1, Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), 0, type(uint256).max
        );
        vm.warp(BI * 1000); // align to a bucket boundary so all buys share one time-bucket
        swapCore.updateMarketRateIndex(mkt);
    }

    /// @dev Implied mint price = deposit / shares minted, on a snapshot the read then discards.
    function _impliedMint() internal returns (uint256 mint) {
        uint256 snap = vm.snapshotState();
        address prober = makeAddr("mintProber");
        uint256 amt = 1_000_000e6;
        token.mint(prober, amt);
        vm.roll(block.number + 1);
        vm.startPrank(prober);
        token.approve(address(swapCore), amt);
        uint256 before = swapCore.getLpShares(mkt, prober);
        try swapCore.supplyCollateral(mkt, amt, prober, 0) {
            uint256 shares = swapCore.getLpShares(mkt, prober) - before;
            mint = shares == 0 ? 0 : (amt * WAD) / shares;
        } catch {
            mint = 0;
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    /// @dev K buys spread across a window W within ONE bucket; index accrues between them so entries get
    ///      distinct entry times/indices (the heterogeneity the margin covers).
    function _staggeredBuys(uint256 W) internal {
        uint256 step = K < 2 ? 0 : W / (K - 1);
        for (uint256 i = 0; i < K; i++) {
            _buySwap(buyer1, mkt, BUY_NOTIONAL);
            if (step > 0 && i + 1 < K) {
                _advanceTime(step);
                swapCore.updateMarketRateIndex(mkt);
            }
        }
    }

    /// @dev micro-bps = bps × 1000 (i.e. 1e-3 bps units) of `gap` relative to `ref`.
    function _ubps(uint256 gap, uint256 ref) internal pure returns (uint256) {
        return ref == 0 ? 0 : gap * 10_000 * 1_000 / ref;
    }

    function _row(string memory label) internal {
        _advanceTime(MIDLIFE);
        swapCore.updateMarketRateIndex(mkt);
        uint256 fair = swapCore.getPoolSharePrice(mkt);
        uint256 burn = swapCore.getPoolBurnPrice(mkt);
        uint256 mint = _impliedMint();
        uint256 rt = mint > burn ? mint - burn : 0; // margin-driven round-trip (deposit->withdraw) cost
        uint256 basis = fair > burn ? fair - burn : 0; // pre-existing accrued-vs-fair basis (design)
        console.log("----------------------------------------");
        console.log(label);
        console.log("  mint (deposit pays) :", mint);
        console.log("  fair (mid)          :", fair);
        console.log("  burn (withdraw gets):", burn);
        console.log("  round-trip mint-burn: wei / milli-bps:", rt, _ubps(rt, fair));
        console.log("  fair-vs-burn basis : wei / milli-bps:", basis, _ubps(basis, fair));
        assertGe(fair, burn, "fair >= burn");
        assertGe(mint, burn, "mint >= burn");
    }

    function test_homogeneous_W0() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _staggeredBuys(0); // all buys at one instant → homogeneous, margin 0
        _row("[W=0 homogeneous control] $3.2M in one instant");
    }

    function test_hetero_W1d() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _staggeredBuys(1 days);
        _row("[W=1d hetero] $3.2M spread over 1 day");
    }

    function test_hetero_W3d() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _staggeredBuys(3 days);
        _row("[W=3d hetero] $3.2M spread over 3 days");
    }

    function test_hetero_W6d() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _staggeredBuys(6 days);
        _row("[W=6d hetero] $3.2M spread over 6 days");
    }
}
