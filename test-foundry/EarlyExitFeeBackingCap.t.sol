// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/SwapEvents.sol";

/// @title EarlyExitFeeBackingCapTest
/// @notice Verifies the SwapClosed event reports the early-exit fee ACTUALLY retained by the
///         pool, rather than the nominal fee computed on the pre-cap obligation.
///
/// For a buyer-favorable early exit the fee is computed in calculateEarlyExitSettlement on the
/// (pre-cap) net obligation and folded into it. settleSwap then caps the pool→buyer payment at
/// the swap's LP backing. When the buyer is deep enough in-the-money that the backing cap binds,
/// the configured fee is never actually retained — paying out the full backing is identical to a
/// zero-fee close. The emitted earlyExitFee must reflect that (0), and the buyer's payout must be
/// unaffected by the fee (it equals the full backing).
///
/// A contrasting case (small favorable move, cap does NOT bind) confirms the fee is still reported
/// and still reduces the payout when it is genuinely retained.
///
/// The symmetric buyer-OWES direction (L-33) is covered too: there the fee is folded INTO
/// netObligation and the buyer→pool payment is capped at the buyer's collateral. When the cap binds
/// the buyer's collateral is consumed by the pre-fee obligation before any fee is reached, so the
/// reported fee must be 0; when it does not bind the full nominal fee is retained. A 100%-earlyExitFee
/// market covers full-fee netting: the favorable payout is entirely consumed by the fee, settlement
/// moves nothing, and the event must report the netted payout as the retained fee — asserted
/// differentially against an identical 0%-fee market run through the same move.
contract EarlyExitFeeBackingCapTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_700_000_000;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _supplyCollateral(lp1, floatingMarketId, 1_000_000e6);
        // Age the seeded liquidity past the utilization-fee EMA window so swaps
        // price it as seasoned incumbent liquidity.
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
    }

    /// @dev Decoded subset of the SwapClosed non-indexed fields we assert on.
    struct Closed {
        uint8 closureType;
        uint256 buyerCollateralReleased;
        uint256 amountSettled;
        uint8 netRecipient;
        uint256 earlyExitFee;
        int256 netSettlement;
        bool found;
    }

    /// @notice Pull the SwapClosed event out of recorded logs and decode the fields we need.
    function _captureSwapClosed() internal returns (Closed memory c) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != SwapEvents.SwapClosed.selector) continue;
            (
                , // caller
                uint8 closureType,
                uint256 buyerCollateralReleased,
                , // lpCollateralReleased
                uint256 amountSettled,
                , // totalPaymentsMade
                uint8 netRecipient,
                , // floatingPayment
                , // fixedPayment
                uint256 earlyExitFee,
                , // floatingRate
                int256 netSettlement
            ) = abi.decode(
                    logs[i].data,
                    (address, uint8, uint256, uint256, uint256, uint256, uint8, uint256, uint256, uint256, int256, int256)
                );
            c = Closed(closureType, buyerCollateralReleased, amountSettled, netRecipient, earlyExitFee, netSettlement, true);
            return c;
        }
    }

    /// @notice Deep ITM buyer-favorable early exit: backing cap binds, so the reported fee is 0
    ///         and the buyer receives the full backing (the fee does not reduce the payout).
    function test_earlyExitFee_zeroWhenBackingCapBinds() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 1000e6);

        // Read the LP backing locked for this swap before settlement.
        (, , uint256 poolBacking, ) = _getSwapState(swapId);
        assertGt(poolBacking, 0, "backing should be locked");

        // Large favorable move for a BUY_FIXED buyer (receives floating, pays fixed): spike the
        // reference (floating) rate to 200% APR. Accrued floating over the elapsed period then
        // dwarfs both the fixed leg and the LP backing, forcing the pool payout to the cap.
        _setOracleRate(referenceRateOracle, 2e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});

        vm.recordLogs();
        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        Closed memory c = _captureSwapClosed();
        assertTrue(c.found, "SwapClosed not emitted");
        assertEq(c.closureType, 1, "should be an early-exit closure");
        assertEq(c.netRecipient, 1, "buyer should be the net recipient");

        // Cap binds: the pool pays out exactly the backing it reserved for this swap.
        assertEq(c.amountSettled, poolBacking, "payout should be capped at full backing");

        // netSettlement is the signed realized transfer: buyer receives, so +amountSettled.
        assertEq(c.netSettlement, int256(c.amountSettled), "netSettlement = +amountSettled when buyer receives");

        // The configured fee was erased by the cap, so the event must report 0 retained — not the
        // nominal fee that calculateEarlyExitSettlement computed on the (much larger) obligation.
        assertEq(c.earlyExitFee, 0, "reported fee must be 0 when the cap erases it");

        // Payout is unaffected by the fee: the buyer's released collateral includes the full backing.
        assertGe(c.buyerCollateralReleased, poolBacking, "buyer should receive at least the full backing");
    }

    /// @notice Small favorable move where the cap does NOT bind: the fee is genuinely retained, so
    ///         the event reports a nonzero fee and the payout is below the full backing.
    function test_earlyExitFee_retainedWhenCapDoesNotBind() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 1000e6);

        (, , uint256 poolBacking, ) = _getSwapState(swapId);

        // Mild favorable move (6% vs 5% base) so the net owed stays well under the backing cap.
        _setOracleRate(referenceRateOracle, 0.06e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});

        vm.recordLogs();
        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        Closed memory c = _captureSwapClosed();
        assertTrue(c.found, "SwapClosed not emitted");
        assertEq(c.netRecipient, 1, "buyer should be the net recipient");

        // Cap does not bind, so the fee is actually retained: reported nonzero, payout below backing.
        assertLt(c.amountSettled, poolBacking, "payout should be below backing (cap not binding)");
        assertGt(c.earlyExitFee, 0, "fee should be reported when actually retained");

        // netSettlement is the signed realized transfer: buyer receives, so +amountSettled.
        assertEq(c.netSettlement, int256(c.amountSettled), "netSettlement = +amountSettled when buyer receives");
    }

    // ── Buyer-OWES direction (L-33) ─────────────────────────────────────

    /// @notice Deep adverse buyer-OWES early exit: the collateral cap binds and the buyer's whole
    ///         balance is consumed by the pre-fee obligation, so the reported fee must be 0 — not the
    ///         nominal fee calculateEarlyExitSettlement folded into the (much larger) obligation.
    /// @dev Uses the BUY_FLOATING market (buyer pays floating, receives fixed) with a large POSITIVE
    ///      spike — the mirror of the pool-pays test. The buyer-owes cap cannot bind on the BUY_FIXED
    ///      side because the Cumulative index is monotonic: a negative reference move is clamped, so a
    ///      BUY_FIXED buyer's loss is capped at the fixed leg, which collateral always covers.
    function test_earlyExitFee_buyerOwes_zeroWhenCollateralCapBinds() public {
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, 1000e6);

        // Buyer's collateral before settlement; the buyer→pool payment caps here.
        (uint256 collateralBefore, , , ) = _getSwapState(swapId);
        assertGt(collateralBefore, 0, "collateral should be posted");

        // Large adverse move for a BUY_FLOATING buyer (pays floating, receives fixed): spike the
        // reference (floating) rate to 200% APR. The accrued floating the buyer owes then dwarfs both
        // the fixed leg and the buyer's collateral, forcing the buyer→pool payment to the cap.
        _setOracleRate(referenceRateOracle, 2e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});

        vm.recordLogs();
        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        Closed memory c = _captureSwapClosed();
        assertTrue(c.found, "SwapClosed not emitted");
        assertEq(c.closureType, 1, "should be an early-exit closure");
        assertEq(c.netRecipient, 0, "LP should be the net recipient (buyer owes)");

        // Cap binds: the buyer pays exactly their full collateral.
        assertEq(c.amountSettled, collateralBefore, "payment should be capped at full collateral");

        // netSettlement is the signed realized transfer: buyer pays, so -amountSettled.
        assertEq(c.netSettlement, -int256(c.amountSettled), "netSettlement = -amountSettled when buyer pays");

        // The pre-fee obligation alone exceeds the collateral, so no fee was actually reached. The
        // event must report 0 — not the nominal fee folded into the obligation.
        assertEq(c.earlyExitFee, 0, "reported fee must be 0 when collateral is exhausted by principal");
    }

    /// @notice Mild adverse buyer-OWES early exit where the cap does NOT bind: the buyer covers the
    ///         full obligation including the fee, so the event reports the nominal fee.
    function test_earlyExitFee_buyerOwes_retainedWhenCapDoesNotBind() public {
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, 1000e6);

        (uint256 collateralBefore, , , ) = _getSwapState(swapId);

        // Mild adverse move for a BUY_FLOATING buyer (6% floating vs 5% fixed) so the net owed stays
        // well under the collateral cap.
        _setOracleRate(referenceRateOracle, 0.06e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});

        vm.recordLogs();
        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        Closed memory c = _captureSwapClosed();
        assertTrue(c.found, "SwapClosed not emitted");
        assertEq(c.netRecipient, 0, "LP should be the net recipient (buyer owes)");

        // Cap does not bind, so the buyer pays the full obligation and the fee is genuinely retained.
        assertLt(c.amountSettled, collateralBefore, "payment should be below collateral (cap not binding)");
        assertGt(c.earlyExitFee, 0, "fee should be reported when actually retained");

        // netSettlement is the signed realized transfer: buyer pays, so -amountSettled.
        assertEq(c.netSettlement, -int256(c.amountSettled), "netSettlement = -amountSettled when buyer pays");
    }

    /// @notice 100%-earlyExitFee market: the fee exactly consumes a buyer-favorable payout, so
    ///         settlement moves nothing — the pool retains the whole payout by netting. The event
    ///         must report that netted amount as the retained fee, not 0. Asserted differentially:
    ///         an identical 0%-fee market run through the same move pays the buyer exactly what
    ///         the 100%-fee market reports as retained.
    function test_earlyExitFee_fullFeeReportsNettedPayout() public {
        (bytes32 zeroFeeMarketId, ) = _createMarketWithEarlyExitFee(0);
        (bytes32 fullFeeMarketId, ) = _createMarketWithEarlyExitFee(1e18);
        _supplyCollateral(lp2, zeroFeeMarketId, 1_000_000e6);
        _supplyCollateral(lp2, fullFeeMarketId, 1_000_000e6);
        // Season both fresh markets' liquidity past the EMA window so the pair
        // prices identically as seasoned incumbent liquidity.
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);

        // Same buyer, notional, timestamp, oracles and pool depth: identical closeout economics.
        bytes32 zeroFeeSwapId = _buySwap(buyer2, zeroFeeMarketId, 1000e6);
        bytes32 fullFeeSwapId = _buySwap(buyer2, fullFeeMarketId, 1000e6);

        // Mild favorable move: buyer is owed accrued gains, kept well below the backing cap.
        _setOracleRate(referenceRateOracle, 0.06e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        Closed memory c0 = _exitAndCapture(zeroFeeSwapId);
        Closed memory c100 = _exitAndCapture(fullFeeSwapId);
        assertTrue(c0.found && c100.found, "SwapClosed not emitted");

        // Control: the zero-fee market pays the gain out and retains nothing.
        assertEq(c0.netRecipient, 1, "0% fee: buyer receives the gain");
        assertGt(c0.amountSettled, 0, "0% fee: gain should be nonzero");
        assertEq(c0.earlyExitFee, 0, "0% fee: nothing retained");

        // 100% fee: nothing is settled — the payout is fully netted against the fee — and the
        // event reports the netted payout as the retained fee: exactly the amount the zero-fee
        // market paid out under identical conditions.
        assertEq(c100.closureType, 1, "should be an early-exit closure");
        assertEq(c100.amountSettled, 0, "full fee nets the payout to zero");
        assertEq(c100.netRecipient, 1, "full-fee netting stays on the pool-pays side");
        assertEq(c100.earlyExitFee, c0.amountSettled, "retained fee must equal the netted payout");

        // Buyer economics agree with the events: the full-fee buyer forfeits exactly the gain.
        assertEq(
            c0.buyerCollateralReleased - c100.buyerCollateralReleased,
            c0.amountSettled,
            "buyer forfeits exactly the reported netted fee"
        );
    }

    /// @dev Early-exit buyer2's swap and decode its SwapClosed event.
    function _exitAndCapture(bytes32 swapId) internal returns (Closed memory c) {
        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});
        vm.recordLogs();
        vm.prank(buyer2);
        swapCore.exitSwapEarly(requests, buyer2);
        c = _captureSwapClosed();
    }

    /// @dev Create a market pair identical to setUp's but with a custom early-exit fee.
    function _createMarketWithEarlyExitFee(uint256 fee) internal returns (bytes32 fixedId, bytes32 floatingId) {
        (fixedId, floatingId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            fee,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }
}
