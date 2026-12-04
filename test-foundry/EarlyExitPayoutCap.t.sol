// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import { SwapEvents } from "../contracts/lib/SwapEvents.sol";

/// @title EarlyExitPayoutCap
/// @notice On an earlyExitGainCapped market, an early exit pays the buyer at most their own
///         collateral + liquidation bounty: a buyer-favorable net (accrued gain, net of any
///         pool-favorable remaining leg) is retained by the pool in full, so early exit can only cut
///         losses, never take profit. Losing exits settle as on an uncapped market. The retained gain
///         is a NAV jump for LPs, diverted into the vesting reserve. The switch is fixed per pair at
///         createMarket and off by default.
contract EarlyExitPayoutCapTest is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt; // BUY_FIXED, capped
    bytes32 internal fmkt; // BUY_FLOATING, capped
    bytes32 internal umkt; // BUY_FIXED, uncapped control

    uint64 internal constant LEV = 1e18;
    uint32 internal constant TERM = 90 days;
    uint256 internal constant LP_AMT = 1_000_000e6;
    uint256 internal constant NOTIONAL = 2_000_000e6;
    int256 internal constant START_RATE = 0.05e18;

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

        (mkt, fmkt) = _createPair(true);
        (umkt,) = _createPair(false);
        _supplyCollateral(lp1, mkt, LP_AMT);
        _supplyCollateral(lp1, fmkt, LP_AMT);
        _supplyCollateral(lp1, umkt, LP_AMT);
        vm.warp(vm.getBlockTimestamp() + 2 hours); // season the util-fee EMA
        vm.roll(vm.getBlockNumber() + 1);
    }

    // ── Helpers ────────────────────────────────────────────────────────────

    function _createPair(bool capped) internal returns (bytes32 fixedId, bytes32 floatingId) {
        return swapCore.createMarket(
            address(refO),
            address(baseO),
            address(floatBaseO),
            address(token),
            LEV,
            TERM,
            0.01e18,
            0.7e18,
            0.05e18,
            true, // earlyExitAllowed
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            11,
            15 days,
            address(rpO),
            address(rpO),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            capped, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
    }

    function _posted(bytes32 swapId) internal view returns (uint256) {
        (,,,, uint256 collateral,,,,,,,,, uint256 bounty) = swapCore.swapPositions(swapId);
        return collateral + bounty;
    }

    function _exit(bytes32 swapId) internal returns (uint256 payout) {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);
        return swapCore.settlementPayouts(swapId);
    }

    function _warp(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(vm.getBlockNumber() + 1);
    }

    /// @dev Positive control: the accrued mark says the pool owes the buyer a real gain.
    function _assertBuyerInTheMoney(bytes32 swapId) internal view {
        (uint256 net, uint8 recipient) = swapCore.getSwapNetAmount(swapId);
        assertEq(recipient, 1, "control: buyer must be owed on the accrued mark");
        assertGt(net, 0, "control: accrued gain must be nonzero");
    }

    // ── The switch ─────────────────────────────────────────────────────────

    /// @notice createMarket sets the switch on both sides of the pair and emits it once per side;
    ///         an uncapped pair writes and emits nothing.
    function test_switch_setOnBothSidesAndEmitted() public {
        assertTrue(swapCore.earlyExitGainCapped(mkt));
        assertTrue(swapCore.earlyExitGainCapped(fmkt));
        assertFalse(swapCore.earlyExitGainCapped(umkt));

        vm.recordLogs();
        (bytes32 a, bytes32 b) = _createPair(true);
        (bytes32 c, bytes32 d) = _createPair(false);
        bytes32[] memory emitted = new bytes32[](4);
        uint256 n;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == SwapEvents.EarlyExitGainCapped.selector) emitted[n++] = logs[i].topics[1];
        }
        assertEq(n, 2, "one event per capped side, none for the uncapped pair");
        assertEq(emitted[0], a);
        assertEq(emitted[1], b);
        assertFalse(swapCore.earlyExitGainCapped(c));
        assertFalse(swapCore.earlyExitGainCapped(d));
    }

    /// @notice The market ID commits to the switch: identical params differing only in it hash apart.
    function test_switch_committedInMarketId() public pure {
        Types.CreateMarketParams memory p;
        bytes32 off = Utils.generateMarketId(p, 1, address(1), 1);
        p.earlyExitGainCapped = true;
        assertTrue(Utils.generateMarketId(p, 1, address(1), 1) != off);
    }

    /// @notice Control: on an uncapped market the same in-the-money exit pays the gain less the fee,
    ///         and the vault valuation is that payout before the fee (expiry settlement charges none).
    function test_uncapped_accruedGain_paysGainLessFee() public {
        bytes32 swapId = _buySwap(buyer1, umkt, NOTIONAL);
        uint256 posted = _posted(swapId);

        refO.setValue(0.10e18);
        _warp(20 days);
        _assertBuyerInTheMoney(swapId);

        uint256 value = swapCore.getBuyerSettlementValue(swapId);
        uint256 payout = _exit(swapId);
        assertGt(payout, posted, "uncapped exit pays out the gain");
        assertEq(payout, value - (value - posted) * DEFAULT_EARLY_EXIT_FEE / 1e18, "valuation is the exit before the fee");
    }

    // ── Gains are capped ───────────────────────────────────────────────────

    /// @notice BUY_FIXED, floating rises after entry: the buyer has accrued a real gain (kept under
    ///         the LP backing, so the swap is not pool-side liquidatable), and an early exit returns
    ///         exactly what they posted.
    function test_accruedGain_payoutCappedAtPosted() public {
        bytes32 swapId = _buySwap(buyer1, mkt, NOTIONAL);
        uint256 posted = _posted(swapId);

        refO.setValue(0.10e18);
        _warp(20 days);
        _assertBuyerInTheMoney(swapId);

        // Vault valuation counts the gain (holding to expiry realizes it) even though an early
        // exit would not pay it.
        (uint256 accruedNet,) = swapCore.getSwapNetAmount(swapId);
        uint256 value = swapCore.getBuyerSettlementValue(swapId);
        assertGt(value, posted, "valuation must include the accrued gain");
        assertLe(value, posted + accruedNet, "valuation never exceeds the accrued mark");

        assertEq(_exit(swapId), posted, "in-the-money exit pays collateral + bounty, no gain");
    }

    /// @notice Same cap when the base quote ALSO spikes (remaining leg buyer-favorable, already
    ///         forfeited before this change) — the accrued gain is now forfeited too.
    function test_accruedGainAndFavorableRemaining_capped() public {
        bytes32 swapId = _buySwap(buyer1, mkt, NOTIONAL);
        uint256 posted = _posted(swapId);

        refO.setValue(0.30e18);
        baseO.setValue(0.30e18);
        _warp(20 days);
        _assertBuyerInTheMoney(swapId);

        assertEq(_exit(swapId), posted);
    }

    /// @notice BUY_FLOATING side: the buyer receives fixed, so a floating DROP puts them in the money.
    function test_buyFloating_accruedGain_capped() public {
        bytes32 swapId = _buySwap(buyer1, fmkt, NOTIONAL);
        uint256 posted = _posted(swapId);

        refO.setValue(0);
        _warp(20 days);
        _assertBuyerInTheMoney(swapId);

        assertEq(_exit(swapId), posted);
    }

    // ── Losses settle as before ────────────────────────────────────────────

    /// @notice A losing exit still pays the loss plus the early-exit fee out of collateral.
    function test_loss_settlesBelowPosted() public {
        bytes32 swapId = _buySwap(buyer1, mkt, NOTIONAL);
        uint256 posted = _posted(swapId);

        refO.setValue(0);
        _warp(20 days);

        uint256 payout = _exit(swapId);
        assertLt(payout, posted, "losing exit must pay the loss");
        assertGt(payout, 0);
    }

    // ── LP side ────────────────────────────────────────────────────────────

    /// @notice The forfeited gain stays in the pool and is withheld in the vesting reserve rather
    ///         than stepping the LP burn price up at the exit.
    function test_forfeitedGain_isVested() public {
        bytes32 swapId = _buySwap(buyer1, mkt, NOTIONAL);
        refO.setValue(0.30e18);
        _warp(20 days);

        uint256 burnBefore = swapCore.getPoolBurnPrice(mkt);
        vm.recordLogs();
        _exit(swapId);

        bool vested;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == SwapEvents.EarlyExitValueVested.selector) vested = true;
        }
        assertTrue(vested, "forfeited gain must be booked into the vesting reserve");
        assertGt(swapCore.vestingOutstanding(mkt), 0);
        assertApproxEqRel(swapCore.getPoolBurnPrice(mkt), burnBefore, 1e14, "burn price continuous (1bp)");
    }

    // ── Vault valuation has no step to time a deposit around ───────────────

    /// @notice An in-the-money position's valuation is continuous through expiry: the gain is
    ///         already in the value before maturity rather than stepping in at the expiry second.
    function test_valuation_continuousThroughExpiry() public {
        bytes32 swapId = _buySwap(buyer1, mkt, NOTIONAL);
        uint256 posted = _posted(swapId);
        (,, uint256 backing,) = _getSwapState(swapId);
        // 7% vs 5%: a full-term gain of ~40% of the backing, so the position stays clear of the
        // pool-side liquidation threshold (valued at the liquidation payout instead).
        refO.setValue(0.07e18);

        _warp(TERM - 1);
        _assertBuyerInTheMoney(swapId);
        (uint256 net,) = swapCore.getSwapNetAmount(swapId);
        assertLt(net, backing - (backing * DEFAULT_LIQ_INCENTIVE) / 1e18, "control: not pool-liquidatable");
        uint256 before = swapCore.getBuyerSettlementValue(swapId);
        assertGt(before - posted, 1_000e6, "control: a material gain is already counted pre-expiry");

        _warp(2); // now expired
        swapCore.updateMarketRateIndex(mkt); // expired valuation reads the snapshot at/after expiry
        uint256 afterExpiry = swapCore.getBuyerSettlementValue(swapId);

        // Two seconds of accrual on 2M notional at ~7% is well under 1 token.
        assertApproxEqAbs(afterExpiry, before, 1e6, "no step in value at expiry");
    }

    /// @notice Valuation is continuous as the gain crosses the pool-side liquidation threshold,
    ///         where the value switches from the closeout to the liquidation payout.
    function test_valuation_continuousAcrossPoolLiquidationThreshold() public {
        bytes32 swapId = _buySwap(buyer1, mkt, NOTIONAL);
        uint256 posted = _posted(swapId);
        (,, uint256 backing,) = _getSwapState(swapId);
        uint256 threshold = backing - (backing * DEFAULT_LIQ_INCENTIVE) / 1e18;

        refO.setValue(0.60e18);
        uint256 prev = swapCore.getBuyerSettlementValue(swapId);
        bool crossed;
        for (uint256 h; h < 60 days / 1 hours; h++) {
            _warp(1 hours);
            (uint256 net, uint8 recipient) = swapCore.getSwapNetAmount(swapId);
            uint256 value = swapCore.getBuyerSettlementValue(swapId);
            if (recipient == 1 && net >= threshold) {
                assertGt(prev, posted + threshold / 2, "control: the gain was counted before crossing");
                // One hour of accrual (~125 tokens here) plus the small adverse remaining leg; a
                // cost-basis valuation would instead jump by roughly the whole backing.
                assertApproxEqAbs(value, prev, backing / 20, "no step at the liquidation threshold");
                crossed = true;
                break;
            }
            prev = value;
        }
        assertTrue(crossed, "control: the threshold must be reached");
    }

    // ── Invariant ──────────────────────────────────────────────────────────

    /// @notice Whatever the floating path, base-rate move and exit time, an early exit never pays
    ///         the buyer more than they posted.
    function testFuzz_payoutNeverExceedsPosted(uint256 refRate, uint256 baseRate, uint256 elapsed, bool floating)
        public
    {
        refRate = bound(refRate, 0, 0.5e18);
        baseRate = bound(baseRate, 0.001e18, 0.5e18);
        elapsed = bound(elapsed, 1 hours, TERM - 1 days);

        bytes32 m = floating ? fmkt : mkt;
        bytes32 swapId = _buySwap(buyer1, m, NOTIONAL / 4);
        uint256 posted = _posted(swapId);

        refO.setValue(int256(refRate));
        baseO.setValue(int256(baseRate));
        floatBaseO.setValue(int256(baseRate));
        _warp(elapsed);

        assertLe(_exit(swapId), posted);
    }
}
