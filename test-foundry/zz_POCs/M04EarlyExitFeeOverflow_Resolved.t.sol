// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { Types } from "../../contracts/interfaces/Types.sol";
import { Utils } from "../../contracts/lib/Utils.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @dev Minimal storage holder so the test can drive Utils.calculateEarlyExitSettlement —
///      which takes Market/SwapPosition storage refs — with exact field values and no other
///      protocol machinery. SpotRate convention keeps the whole path oracle-free: the
///      Cumulative-only correction terms and the negative-rate gate all no-op.
contract EarlyExitSettlementHarness {
    Types.Market internal market;
    Types.SwapPosition internal swap;
    mapping(bytes32 => bool) internal earlyExitGainCapped;

    function configure(
        Types.RateType rateType,
        uint32 swapTerm,
        uint256 earlyExitFeeWad,
        uint256 notionalAmount,
        int256 rate
    ) external {
        market.rateType = rateType;
        market.swapTerm = swapTerm;
        market.earlyExitFee = earlyExitFeeWad;
        swap.notionalAmount = notionalAmount;
        swap.swapRate = rate;
        swap.baseRate = rate;
        swap.entryFloatingIndex = 1e27;
    }

    function setGainCapped(bool capped) external {
        earlyExitGainCapped[swap.marketId] = capped;
    }

    function settle(
        uint256 swapDuration,
        int256 currentFloatingRate,
        int256 projectedRate
    ) external view returns (uint256 netObligation, bool buyerOwes, uint256 earlyExitFee) {
        return Utils.calculateEarlyExitSettlement(
            market,
            swap,
            swapDuration,
            currentFloatingRate,
            projectedRate,
            1e27,
            Types.RateConvention.SpotRate,
            earlyExitGainCapped
        );
    }
}

/// M-04 (resolved): `calculateEarlyExitSettlement` computed the early-exit fee as
/// `netObligation * market.earlyExitFee / WAD` with a checked multiply. The payment legs are
/// mulDiv'd, so netObligation can legitimately approach abs(int256) under high-but-valid
/// rates/notional/tenor — the plain product then overflows uint256 and reverts (panic 0x11)
/// even though the final payout is capped at collateral/backing and fully representable.
/// That bricked `exitSwapEarly` for the position AND every Vault accounting path reading the
/// BuyerAdapter, whose `realAssets()` routes through `getBuyerCloseoutValue` into the same
/// arithmetic. Fixed with `Math.mulDiv(netObligation, market.earlyExitFee, WAD)`: the
/// intermediate is 512-bit and, since earlyExitFee <= WAD (E717), the result is bounded by
/// netObligation, keeping all downstream sums in uint256 range.
contract M04EarlyExitFeeOverflowResolvedTest is Test {
    uint256 internal constant WAD = 1e18;
    uint32 internal constant YEAR = 31536000;
    uint256 internal constant FEE_1PCT = 1e16;

    EarlyExitSettlementHarness internal harness;

    function setUp() public {
        harness = new EarlyExitSettlementHarness();
    }

    /// Buyer-owes direction (fee added on top): huge fixed leg, zero floating leg. Pre-fix
    /// the fee multiply overflowed; post-fix the fee is the exact mulDiv of the pre-fee
    /// obligation and settlement stays computable.
    function test_M04_buyerOwesFeeSurvivesOverflowRegime() public {
        harness.configure(Types.RateType.BUY_FIXED, YEAR, FEE_1PCT, 1e50, 1e30);

        (uint256 netObligation, bool buyerOwes, uint256 earlyExitFee) = harness.settle(1 days, 0, 0);

        assertTrue(buyerOwes, "buyer should owe the fixed leg");
        uint256 preFeeObligation = netObligation - earlyExitFee;
        // Prove the test sits in the pre-fix overflow regime: the old checked multiply
        // `preFeeObligation * FEE_1PCT` would have exceeded uint256 and reverted.
        assertGt(preFeeObligation, type(uint256).max / FEE_1PCT, "not in overflow regime");
        assertEq(earlyExitFee, Math.mulDiv(preFeeObligation, FEE_1PCT, WAD), "fee mismatch");
    }

    /// Pool-pays direction (fee netted out of the buyer's receipt): huge accrued floating
    /// leg, zero fixed leg, projected remaining forfeited. Same pre-fix overflow, and this is
    /// the branch `getBuyerCloseoutValue` / adapter `realAssets()` exercises for a winning
    /// position.
    function test_M04_poolPaysFeeSurvivesOverflowRegime() public {
        harness.configure(Types.RateType.BUY_FIXED, YEAR, FEE_1PCT, 1e50, 0);

        (uint256 netObligation, bool buyerOwes, uint256 earlyExitFee) = harness.settle(YEAR / 2, 1e30, 1e30);

        assertFalse(buyerOwes, "pool should owe the floating leg");
        uint256 preFeeObligation = netObligation + earlyExitFee;
        assertGt(preFeeObligation, type(uint256).max / FEE_1PCT, "not in overflow regime");
        assertEq(earlyExitFee, Math.mulDiv(preFeeObligation, FEE_1PCT, WAD), "fee mismatch");
        assertEq(netObligation, preFeeObligation - earlyExitFee, "fee not netted from receipt");
    }

    /// A 100% fee at extreme scale: the fee equals the whole obligation, netObligation zeroes
    /// on the pool-pays side, and nothing overflows.
    function test_M04_fullFeeAtExtremeScaleZeroesObligation() public {
        harness.configure(Types.RateType.BUY_FIXED, YEAR, WAD, 1e50, 0);

        (uint256 netObligation, bool buyerOwes, uint256 earlyExitFee) = harness.settle(YEAR / 2, 1e30, 1e30);

        assertFalse(buyerOwes, "pool side should retain the netted fee");
        assertEq(netObligation, 0, "100% fee should net the receipt to zero");
        assertGt(earlyExitFee, type(uint256).max / WAD, "not in overflow regime");
    }

    /// Pool-pays on an earlyExitGainCapped market at extreme scale: the pool retains the whole net
    /// as the fee with no fee multiply on this branch, so it stays computable where the old checked
    /// multiply overflowed.
    function test_M04_gainCappedPoolPaysSurvivesOverflowRegime() public {
        harness.configure(Types.RateType.BUY_FIXED, YEAR, FEE_1PCT, 1e50, 0);
        harness.setGainCapped(true);

        (uint256 netObligation, bool buyerOwes, uint256 earlyExitFee) = harness.settle(YEAR / 2, 1e30, 1e30);

        assertFalse(buyerOwes, "pool should owe the floating leg");
        assertEq(netObligation, 0, "capped early-exit receipt: nothing paid out");
        assertGt(earlyExitFee, type(uint256).max / FEE_1PCT, "not in overflow regime");
    }

    /// Ordinary magnitudes are byte-identical to the old formula: mulDiv floors exactly like
    /// the plain product for non-overflowing inputs.
    function test_M04_ordinaryMagnitudesUnchanged() public {
        harness.configure(Types.RateType.BUY_FIXED, YEAR, FEE_1PCT, 1_000_000e6, 0.05e18);

        (uint256 netObligation, bool buyerOwes, uint256 earlyExitFee) = harness.settle(30 days, 0, 0);

        assertTrue(buyerOwes);
        uint256 preFeeObligation = netObligation - earlyExitFee;
        assertEq(earlyExitFee, (preFeeObligation * FEE_1PCT) / WAD, "must match legacy formula");
    }
}
