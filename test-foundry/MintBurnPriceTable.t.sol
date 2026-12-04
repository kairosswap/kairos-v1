// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";

/// @title MintBurnPriceTable
/// @notice A readable snapshot of the LP pricing surface — mint / fair / burn — across normal and
///         abnormal scenarios. Doubles as a regression snapshot: if a change moves these prices, the
///         diff is visible here.
///
///           fair = getPoolSharePrice  (netted mark, informational)
///           burn = getPoolBurnPrice   (conservative LOWER bound; what a withdrawal realizes)
///           mint = accrued-only UPPER bound (what a deposit pays), derived from a snapshot-reverted
///                  supply — kept as the ground truth the getPoolMintAndBurnPrice view is pinned
///                  against in every row. mint == 0 in a row means a deposit REVERTS in that state
///                  (E414 underwater / E415 expired-unsettled) — itself a meaningful data point
///                  (the view still returns prices there; callers gate on those states separately).
///
///         Invariants across every row: burn <= fair and burn <= mint (burn is the conservative floor
///         both other marks sit at or above). NOTE mint and fair are NOT ordered: mint is the
///         ACCRUED-ONLY upper bound while fair includes the PROJECTED remaining leg, so when the
///         projected leg is LP-favorable (a profit scenario) mint < fair by design — a depositor does
///         not pay for gains that have not accrued (the profit-vest anchor covers that ramp), so it
///         can't be sandwiched out on the next NAV move. Run with:
///         forge test --match-contract MintBurnPriceTable -vv
contract MintBurnPriceTableTest is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal xmkt; // BUY_FIXED
    bytes32 internal fmkt; // BUY_FLOATING

    uint64 internal constant LEV = 1e18;
    uint32 internal constant TERM = 90 days;
    uint256 internal constant LP_AMT = 500_000e6;
    uint256 internal constant NOTIONAL = 2_000_000e6;
    int256 internal constant START_RATE = 0.05e18;
    int256 internal constant SPIKE_RATE = 2.5e18; // buyer-side arming
    int256 internal constant MILD_SPIKE = 0.21e18; // pool-side arming
    int256 internal constant LOW_BASE = 0.001e18;

    function setUp() public override {
        super.setUp();
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        refO.setValue(START_RATE);
        baseO.setValue(START_RATE);
        baseO.setCompoundedQuote(true);
        floatBaseO.setValue(START_RATE);
        rpO.setValue(0);
        (xmkt, fmkt) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            LEV, TERM, 0.01e18, 0.7e18, 0.05e18, true, DEFAULT_EARLY_EXIT_FEE, DEFAULT_LIQ_INCENTIVE,
            // E729: interval >= TERM/MAX_ACTIVE_WINDOWS = 90d/6 = 15 days; 32 buckets >= 90/15 + 1 = 7 (E705).
            32, 15 days, address(rpO), address(rpO), false, 1, Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), 0, type(uint256).max
        );
    }

    // ── price readers ───────────────────────────────────────────────────

    /// @dev Implied mint price = deposit / shares minted, on a snapshot the read then discards.
    function _impliedMint(bytes32 mkt) internal returns (uint256 mint) {
        uint256 snap = vm.snapshotState();
        address prober = makeAddr("mintProber");
        uint256 amt = 1_000_000e6;
        token.mint(prober, amt);
        vm.roll(block.number + 1); // clear same-block deposit lock
        vm.startPrank(prober);
        token.approve(address(swapCore), amt);
        uint256 before = swapCore.getLpShares(mkt, prober);
        try swapCore.supplyCollateral(mkt, amt, prober, 0) {
            uint256 shares = swapCore.getLpShares(mkt, prober) - before;
            mint = shares == 0 ? 0 : (amt * WAD) / shares;
        } catch {
            mint = 0; // deposit blocked in this state
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    /// @dev bps of `x` relative to `ref` (signed, rounded toward zero). ref is a share price ~1e18.
    function _bps(int256 x, uint256 ref) internal pure returns (int256) {
        return ref == 0 ? int256(0) : (x * 10000) / int256(ref);
    }

    function _row(string memory label, bytes32 mkt) internal {
        uint256 fair = swapCore.getPoolSharePrice(mkt);
        uint256 burn = swapCore.getPoolBurnPrice(mkt);
        uint256 mint = _impliedMint(mkt);
        console.log("----------------------------------------");
        console.log(label);
        console.log("  mint (upper) :", mint);
        console.log("  fair (netted):", fair);
        console.log("  burn (lower) :", burn);
        // Deltas in basis points. Round-trip is the deposit->withdraw cost; entry/exit split it vs the
        // fair mark. In these single-cohort rows the round-trip is the accrued-vs-fair BASIS, not the
        // bounds-conservatism tax (which stays sub-bp until a bucket is heterogeneous — see the
        // heterogeneous row). NOTE mint can be < fair (accrued excludes the projected leg), so
        // entry/exit bps are signed.
        if (mint != 0) {
            console.log("  round-trip (mint-burn) bps:", _bps(int256(mint) - int256(burn), mint));
            console.log("  entry vs fair (mint-fair) bps:", _bps(int256(mint) - int256(fair), fair));
        } else {
            console.log("  (deposit blocked in this state; mint/round-trip n/a)");
        }
        console.log("  exit vs fair (fair-burn) bps:", _bps(int256(fair) - int256(burn), fair));
        // burn is the conservative floor: fair and mint both sit at or above it. mint vs fair is NOT
        // ordered (mint is accrued-only; fair carries the projected leg) — see the header note.
        assertGe(fair, burn, "fair must be >= burn");
        if (mint != 0) {
            assertGe(mint, burn, "mint must be >= burn");
        }
        // The display view must agree with the transactable prices: burn exactly, mint up to the
        // share-flooring in the implied read (floor(amt*WAD/floor(amt*WAD/p)) >= p, ~1e-12 rel).
        (uint256 viewMint, uint256 viewBurn) = swapCore.getPoolMintAndBurnPrice(mkt);
        assertEq(viewBurn, burn, "view burn == getPoolBurnPrice");
        if (mint != 0) {
            assertApproxEqRel(viewMint, mint, 1e8, "view mint == implied supply mint");
            assertLe(viewMint, mint, "implied mint flooring can only round up");
        } else {
            // Deposit-blocked rows (E414/E415) are exactly the states the view still returns
            // prices in — the implied-supply cross-check is unavailable, so pin sanity instead:
            // a real price, ordered above the burn mark.
            assertGt(viewMint, 0, "view mint must stay a real price when deposits are blocked");
            assertGe(viewMint, viewBurn, "view mint >= view burn even in deposit-blocked states");
        }
    }

    // ── arming helpers (mirror WithdrawBurnFloor.t.sol) ─────────────────

    function _armPoolLiquidatableReversing() internal {
        _supplyCollateral(lp1, xmkt, LP_AMT);
        _supplyCollateral(lp2, xmkt, LP_AMT);
        _buySwap(buyer1, xmkt, NOTIONAL);
        _advanceTime(30 days);
        refO.setValue(MILD_SPIKE);
        baseO.setValue(LOW_BASE);
        floatBaseO.setValue(LOW_BASE);
        swapCore.updateMarketRateIndex(xmkt);
    }

    function _armBuyerLiquidatable() internal {
        _supplyCollateral(lp1, fmkt, LP_AMT);
        _buySwap(buyer1, fmkt, NOTIONAL);
        _advanceTime(30 days);
        refO.setValue(SPIKE_RATE);
        baseO.setValue(LOW_BASE);
        floatBaseO.setValue(LOW_BASE);
        swapCore.updateMarketRateIndex(fmkt);
    }

    // ── scenario rows ───────────────────────────────────────────────────

    /// @notice NORMAL: calm market, one swap, modest elapsed time, rate unchanged. Bounds collapse →
    ///         mint ~= fair ~= burn (a few wei apart), all near WAD.
    function test_row_calm() public {
        _supplyCollateral(lp1, xmkt, LP_AMT);
        _buySwap(buyer1, xmkt, NOTIONAL);
        _advanceTime(10 days);
        swapCore.updateMarketRateIndex(xmkt);
        _row("[calm] BUY_FIXED, rate flat, 10d elapsed", xmkt);
    }

    /// @notice NORMAL: LP in profit — floating drops below the fixed leg the LP receives.
    function test_row_lpProfit() public {
        _supplyCollateral(lp1, xmkt, LP_AMT);
        _buySwap(buyer1, xmkt, NOTIONAL);
        refO.setValue(0.01e18); // floating falls to 1% vs 5% fixed → LP gains
        baseO.setValue(0.01e18);
        floatBaseO.setValue(0.01e18);
        _advanceTime(30 days);
        swapCore.updateMarketRateIndex(xmkt);
        _row("[LP profit] floating 1% vs fixed 5%, 30d", xmkt);
    }

    /// @notice NORMAL: LP underwater but not liquidatable — floating rises above the fixed leg.
    function test_row_lpLoss() public {
        _supplyCollateral(lp1, xmkt, LP_AMT);
        _buySwap(buyer1, xmkt, NOTIONAL);
        refO.setValue(0.10e18); // floating 10% vs fixed 5% → LP loss (still solvent)
        baseO.setValue(0.10e18);
        floatBaseO.setValue(0.10e18);
        _advanceTime(30 days);
        swapCore.updateMarketRateIndex(xmkt);
        _row("[LP loss] floating 10% vs fixed 5%, 30d", xmkt);
    }

    /// @notice ABNORMAL: pool-side liquidatable with a reversing fair mark — burn drops materially
    ///         below fair (the floor prices the executable liquidation into exits).
    function test_row_poolLiquidationArmed() public {
        _armPoolLiquidatableReversing();
        _row("[pool-liq armed] accrued >= trigger > fair", xmkt);
    }

    /// @notice ABNORMAL: buyer-side liquidatable (accrued ABOVE fair) — burn stays on the fair basis,
    ///         one-directional (the coming gain is drip-vested, not captured by an early exit).
    function test_row_buyerLiquidatable() public {
        _armBuyerLiquidatable();
        _row("[buyer-liq armed] accrued > fair", fmkt);
    }

    /// @notice ABNORMAL: after a liquidation, the crystallized gain drips through a vesting reserve —
    ///         burn is reduced by the outstanding vested amount vs fair.
    function test_row_vestingActive() public {
        _armBuyerLiquidatable();
        bytes32 swapId = swapCore.getExpiryQueueEntry(fmkt, 0);
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
        _row("[vesting active] post-liquidation drip", fmkt);
    }

    // NOTE: the pure BOUNDS-conservatism tax (the fair→burn gap from heterogeneous-bucket bracketing)
    // is NOT shown as a row here — these single-cohort rows are homogeneous, so that gap is 0 and the
    // rows are dominated by the accrued-vs-fair BASIS, a different effect. The bounds tax is pinned at
    // the LP-facing SHARE-PRICE level in LpWithdrawTaxRegimes.t.sol (~75–165 bps at 1–4x with no cap,
    // up to ~500+ bps when a cap binds, at 100% concentration; linear in the bucket's pool share; 0 for
    // homogeneous/calm). The bucket-level bps-OF-NOTIONAL width is in BucketBandTax.t.sol — a different
    // unit, not comparable to these share-price bps.
}
