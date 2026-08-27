// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Types } from "../contracts/interfaces/Types.sol";

/// @title BucketMtmCrossTerm
/// @notice Guards that active-bucket LP mark-to-market applies the Cumulative remaining
///         floating-leg cross-term that early-exit settlement realizes.
///
/// Background (Final3-M-01): `calculateEarlyExitSettlement` adds
/// `SwapFormulas.cumulativeRemainingCrossTerm` so that, under the Cumulative convention, the
/// accrued floating leg (multiplicative `oracleIndex/entryIndex`) plus the simple-interest
/// remaining leg equal the full-term floating leg. Active-bucket MTM previously composed the two
/// legs linearly, omitting the term and mispricing LP shares while buckets are active.
///
/// `SwapFormulas.calculateBucketUnrealizedPnL` is the single bucket-MTM kernel: it feeds both
/// getPoolSharePrice (storage buckets, copied to memory at the call site) and
/// getPoolSharePriceVirtual / KairosMarketAdapter NAV (VirtualShareLib's virtually-settled
/// bucket copies), so these tests pin the semantics for every share-price path at once.
///
/// The scenario reuses the validated numbers from EarlyExitCrossTermConvention: a 1y term marked
/// at half-term with the index grown from 1.0x to 1.149x and a 29.9% projected remaining rate, so
/// the cross-term is exactly 22_275_500_000 (~2.2275% of a 1e12 notional). BUY_FIXED with a zero
/// fixed rate and zero fees isolates the floating leg: lpPnL == -floatingLeg.
contract BucketMtmCrossTermTest is Test {
    Types.Bucket internal bucket;
    Types.Market internal market;

    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 31536000;
    uint256 internal constant HALF_YEAR = YEAR / 2;
    // Hardcoded anchor so multi-warp tests don't depend on an inlined block.timestamp.
    uint256 internal constant SETUP_TIME = 1_700_000_000;

    uint256 internal constant NOTIONAL = 1_000_000e6; // 1e12, 1M USDC at 6 decimals
    uint256 internal constant ENTRY_IDX = RAY; // entered at INITIAL_INDEX
    uint256 internal constant CURRENT_IDX = 1.149e27; // ~29.8% APR over half a year
    int256 internal constant PROJECTED_RATE = 0.299e18; // 29.9% projected remaining rate

    // accrued = N·(1.149-1) = 149_000_000_000; remainingBase = N·0.299·0.5 = 149_500_000_000.
    int256 internal constant EXPECTED_ACCRUED = 149_000_000_000;
    int256 internal constant EXPECTED_REMAINING_BASE = 149_500_000_000;
    int256 internal constant EXPECTED_CROSS_TERM = 22_275_500_000; // remainingBase·0.149
    // Full-term floating leg = accrued + remainingBase + crossTerm.
    int256 internal constant EXPECTED_FLOATING_LEG = 320_775_500_000;

    function setUp() public {
        _seedBucket();
        vm.warp(SETUP_TIME + HALF_YEAR); // half-term: timeElapsed == timeRemaining == HALF_YEAR
    }

    /// @dev Single-swap bucket: aggregates equal one BUY_FIXED swap with zero fixed rate and zero
    ///      fees. weightedEntryTime/lpNotional == SETUP_TIME; weightedInverseIndex == lpNotional so
    ///      the harmonic-mean avgEntryIndex == INITIAL_INDEX (RAY). Backing is set far above the leg
    ///      so the collateral cap never binds.
    function _seedBucket() internal {
        market.rateType = Types.RateType.BUY_FIXED;
        market.swapTerm = uint32(YEAR);

        bucket.lpNotional = NOTIONAL;
        bucket.weightedLpRate = 0; // avgFixedRate == 0 -> fixed legs are 0
        bucket.weightedEntryTime = SETUP_TIME * NOTIONAL;
        bucket.weightedInverseIndex = NOTIONAL; // avgEntryIndex == RAY
        bucket.weightedEntryIndex = NOTIONAL * RAY; // arithmetic twin (SpotRate marks) — same avg == RAY
        bucket.weightedUtilFee = 0;
        bucket.weightedRiskPremium = 0;
        bucket.weightedFeeTime = 0;
        bucket.totalBuyerCollateral = NOTIONAL;
        bucket.totalPoolBacking = NOTIONAL;
    }

    function _pnl(uint256 oracleIndex, Types.RateConvention convention) internal view returns (int256) {
        // expiryRateDuration == 0 -> active-bucket path.
        return SwapFormulas.calculateBucketUnrealizedPnL(
            bucket, market.swapTerm, market.rateType, PROJECTED_RATE, oracleIndex, 0, convention, false, false, block.timestamp
        );
    }

    function _pnlAccrued(
        uint256 oracleIndex,
        Types.RateConvention convention,
        int256 projectedRate
    ) internal view returns (int256) {
        return SwapFormulas.calculateBucketUnrealizedPnL(
            bucket, market.swapTerm, market.rateType, projectedRate, oracleIndex, 0, convention, true, false, block.timestamp
        );
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Cross-term is applied for Cumulative.
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice The Cumulative floating leg the LP pays now equals the full-term leg exactly, i.e.
    ///         lpPnL == -(accrued + remainingBase + crossTerm). Pins the regression anchor.
    function test_cumulative_includesCrossTerm() public view {
        int256 pnl = _pnl(CURRENT_IDX, Types.RateConvention.Cumulative);
        assertEq(pnl, -EXPECTED_FLOATING_LEG, "Cumulative MTM floating leg must include cross-term");
        // Without the fix it would have been the linear sum -298_500_000_000.
        assertEq(-pnl - (EXPECTED_ACCRUED + EXPECTED_REMAINING_BASE), EXPECTED_CROSS_TERM, "missing piece == cross-term");
    }

    /// @notice Independent ground truth: project the closing index multiplicatively and derive the
    ///         full-term floating leg over [entry, close]. This path never touches the cross-term
    ///         helper, so matching it proves the MTM composition is correct.
    function test_cumulative_matchesFullTermReconstruction() public view {
        uint256 closeIdx = SwapFormulas.calculateNewRateIndex(CURRENT_IDX, PROJECTED_RATE, HALF_YEAR);
        int256 fullRate = SwapFormulas.deriveRateFromIndex(ENTRY_IDX, closeIdx, YEAR, Types.RateConvention.Cumulative);
        int256 fullLeg = SwapFormulas.calculateSwapPayment(NOTIONAL, fullRate, YEAR, 0, 0);

        int256 pnl = _pnl(CURRENT_IDX, Types.RateConvention.Cumulative);
        assertApproxEqAbs(uint256(-pnl), uint256(fullLeg), 1e4, "MTM floating leg must equal full-term reconstruction");
    }

    /// @notice The difference between the additive and Cumulative MTM is *exactly* the cross-term:
    ///         proves (a) Cumulative gets the term, (b) SpotRate is a strict no-op. With
    ///         entryIndex == INITIAL_INDEX the accrued leg is identical across both conventions, so
    ///         only the cross-term separates them.
    function test_spotRate_isNoOp_diffEqualsCrossTerm() public view {
        int256 cumulative = _pnl(CURRENT_IDX, Types.RateConvention.Cumulative);
        int256 spot = _pnl(CURRENT_IDX, Types.RateConvention.SpotRate);
        assertEq(spot, -(EXPECTED_ACCRUED + EXPECTED_REMAINING_BASE), "SpotRate must omit the cross-term");
        assertEq(spot - cumulative, EXPECTED_CROSS_TERM, "Cumulative leg heavier than SpotRate by exactly the cross-term");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Boundaries: the cross-term vanishes where it should (no spurious correction).
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Flat index (no growth since entry) => zero cross-term => Cumulative == SpotRate.
    function test_boundary_flatIndex_noCrossTerm() public view {
        int256 cumulative = _pnl(ENTRY_IDX, Types.RateConvention.Cumulative);
        int256 spot = _pnl(ENTRY_IDX, Types.RateConvention.SpotRate);
        assertEq(cumulative, spot, "flat index: no cross-term");
        assertEq(cumulative, -EXPECTED_REMAINING_BASE, "flat index: floating leg is just the remaining base");
    }

    /// @notice At maturity timeRemaining == 0, so the remaining base and the cross-term are both 0;
    ///         Cumulative and SpotRate collapse to the accrued-only leg.
    function test_boundary_atMaturity_noRemainingLeg() public {
        vm.warp(SETUP_TIME + YEAR);
        int256 cumulative = _pnl(CURRENT_IDX, Types.RateConvention.Cumulative);
        int256 spot = _pnl(CURRENT_IDX, Types.RateConvention.SpotRate);
        assertEq(cumulative, spot, "maturity: no remaining leg, no cross-term");
        assertEq(cumulative, -EXPECTED_ACCRUED, "maturity: floating leg is the full accrued growth");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // accruedOnly = true (the conservative-NAV floor leaf): projection dropped.
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice accruedOnly must value the mid-life bucket at exactly the accrued leg — remaining
    ///         base AND cross-term dropped. With entryIndex == INITIAL_INDEX the accrued leg is
    ///         convention-identical, so both conventions pin to the same closed form.
    function test_accruedOnly_isAccruedLegOnly() public view {
        int256 anchor = _pnlAccrued(CURRENT_IDX, Types.RateConvention.Cumulative, PROJECTED_RATE);
        assertEq(anchor, -EXPECTED_ACCRUED, "accruedOnly == -(accrued leg): projection dropped");
        assertEq(
            _pnlAccrued(CURRENT_IDX, Types.RateConvention.SpotRate, PROJECTED_RATE),
            anchor,
            "conventions collapse to the same accrued leg"
        );
    }

    /// @notice accruedOnly must be invariant to the projected rate — the projection is dropped,
    ///         not merely damped.
    function test_accruedOnly_invariantToProjectedRate() public view {
        int256 anchor = _pnlAccrued(CURRENT_IDX, Types.RateConvention.Cumulative, PROJECTED_RATE);
        assertEq(
            _pnlAccrued(CURRENT_IDX, Types.RateConvention.Cumulative, 0),
            anchor,
            "zero projected rate must not change accruedOnly"
        );
        assertEq(
            _pnlAccrued(CURRENT_IDX, Types.RateConvention.Cumulative, PROJECTED_RATE * 10),
            anchor,
            "10x projected rate must not change accruedOnly"
        );
        assertEq(
            _pnlAccrued(CURRENT_IDX, Types.RateConvention.Cumulative, -PROJECTED_RATE),
            anchor,
            "negative projected rate must not change accruedOnly"
        );
    }

    /// @notice Semantic anchor: at maturity timeRemaining is naturally 0, so accruedOnly must be a
    ///         strict no-op versus the fair mark — "the exact behaviour of an already-expired
    ///         bucket" the implementation claims.
    function test_accruedOnly_isNoOp_atMaturity() public {
        vm.warp(SETUP_TIME + YEAR);
        assertEq(
            _pnlAccrued(CURRENT_IDX, Types.RateConvention.Cumulative, PROJECTED_RATE),
            _pnl(CURRENT_IDX, Types.RateConvention.Cumulative),
            "maturity: accruedOnly == fair"
        );
    }
}
