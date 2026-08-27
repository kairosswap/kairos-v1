// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../../contracts/lib/SwapFormulas.sol";
import { Types } from "../../contracts/interfaces/Types.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Halmos symbolic property tests for SwapFormulas.
///         Functions prefixed `check_` are symbolic — Halmos treats each parameter as an arbitrary
///         value and proves the assertion holds for every path, or returns a concrete counterexample.
///         Internal library calls are inlined at compile time, so these run against the real
///         production bytecode — no spec re-encoding, no drift.
///
///         Run with: `pnpm halmos` (from packages/hardhat/)
///         Or directly: `halmos --match-contract SwapFormulasHalmos`
contract SwapFormulasHalmos is Test {
    /// @notice effectiveRate is always floored at MIN_RATE.
    /// @dev Excludes type(int256).min because abs(int256.min) overflows under 0.8 checked arithmetic;
    ///      that's a precondition of the production function, not a bug.
    function check_effectiveRate_floor(int256 rate) external pure {
        vm.assume(rate != type(int256).min);

        uint256 r = SwapFormulas.effectiveRate(rate);

        assert(r >= SwapFormulas.MIN_RATE);
    }

    /// @notice effectiveRate preserves abs(rate) exactly when the input is already above the floor.
    /// @dev Complements the floor property: together they specify `effectiveRate` as
    ///      `max(abs(rate), MIN_RATE)`. Catches regressions where someone swaps the ternary
    ///      branches, flips the comparator, or accidentally applies the floor unconditionally.
    function check_effectiveRate_preservation(int256 rate) external pure {
        vm.assume(rate != type(int256).min);

        uint256 absRate = rate >= 0 ? uint256(rate) : uint256(-rate);
        vm.assume(absRate >= SwapFormulas.MIN_RATE);

        uint256 r = SwapFormulas.effectiveRate(rate);

        assert(r == absRate);
    }

    /// @notice calculateNetObligation: the `buyerOwes` flag is set iff net > 0, and
    ///         `netObligation` equals |net|. Together these encode the conservation of
    ///         payer-loss = receiver-gain (before fees).
    /// @dev Scope inputs well below int256 bounds so `net = fixed - floating` can't overflow
    ///      and `abs(net)` can't hit int256.min. The payments here are oracle-sourced token
    ///      amounts in practice; 1e60 is already absurd by ~40 orders of magnitude.
    function check_calculateNetObligation_direction_and_magnitude(
        int256 fixedPayment,
        int256 floatingPayment
    ) external pure {
        vm.assume(fixedPayment >= -1e60 && fixedPayment <= 1e60);
        vm.assume(floatingPayment >= -1e60 && floatingPayment <= 1e60);

        (uint256 netObligation, bool buyerOwes) = SwapFormulas.calculateNetObligation(
            fixedPayment,
            floatingPayment
        );

        int256 net = fixedPayment - floatingPayment;
        assert(buyerOwes == (net > 0));
        assert(netObligation == (net >= 0 ? uint256(net) : uint256(-net)));
    }

    // Deferred: `deriveRateFromIndex(entry, entry, t) == 0`. The property is true, but proving it
    // requires z3 to reason through `Math.mulDiv(x, WAD, x) == WAD` for symbolic x — symbolic-
    // divisor division is a known z3 weak spot and times out under BMC. Revisit with CHC or
    // concrete-witness testing if this invariant becomes load-bearing.

    /// @notice calculateSwapPayment returns exactly the fee component when rateWad == 0.
    /// @dev Independently recomputes the expected fee from the inputs using the same mulDiv
    ///      formula as the production code, then asserts equality. Catches a real bug where
    ///      the rate and fee paths get coupled, where rateWad == 0 doesn't actually zero the
    ///      base payment, or where the fee mulDiv formula drifts from the spec.
    function check_calculateSwapPayment_zeroRate_isFeesOnly(
        uint256 notional,
        uint256 timeElapsed,
        uint256 utilFee,
        uint256 riskPremium
    ) external pure {
        vm.assume(notional <= 1e30);
        vm.assume(timeElapsed <= type(uint64).max);
        vm.assume(utilFee <= 1e20);
        vm.assume(riskPremium <= 1e20);

        int256 payment = SwapFormulas.calculateSwapPayment(notional, 0, timeElapsed, utilFee, riskPremium);

        // Independently compute the expected fee from inputs, mirroring the production formula.
        uint256 expectedFee = Math.mulDiv(
            notional,
            (utilFee + riskPremium) * timeElapsed,
            SwapFormulas.WAD * SwapFormulas.SECONDS_IN_YEAR
        );

        assert(payment >= 0);
        assert(uint256(payment) == expectedFee);
    }

    /// @notice When fees are zero, calculateSwapPayment's sign tracks rateWad's sign.
    /// @dev Positive rate → non-negative payment; negative rate → non-positive payment.
    ///      Zero case (rateWad == 0) is covered by the preceding check. Catches sign-flip bugs in
    ///      the `sign * safeCast(basePayment)` multiplication and in `abs` + `safeCast` plumbing.
    function check_calculateSwapPayment_noFees_signTracksRate(
        uint256 notional,
        int256 rateWad,
        uint256 timeElapsed
    ) external pure {
        vm.assume(notional <= 1e30);
        vm.assume(rateWad != 0 && rateWad >= -1e20 && rateWad <= 1e20);
        vm.assume(timeElapsed <= type(uint64).max);

        int256 payment = SwapFormulas.calculateSwapPayment(notional, rateWad, timeElapsed, 0, 0);

        if (rateWad > 0) {
            assert(payment >= 0);
        } else {
            assert(payment <= 0);
        }
    }

    // Deferred: `calculateBuyerCollateral(...) >= calculateLPCollateral(...)` for identical base
    // inputs. Path explosion (226 paths, 484s, timeout) from four Math.mulDiv calls across the two
    // functions combined with effectiveRate's ternary. The invariant is economically sound and
    // worth proving — revisit with a fuzz-hybrid approach (forge Fuzz with broad coverage plus
    // halmos on narrowed positive-rate-only slice) or with CHC if it lands in halmos.

    // Deferred: 2-trace monotonicity of `calculateSwapPayment` in timeElapsed, and the
    // accrued+remaining elapsed-split re-summing to the full-term leg within 2 wei — the
    // integer layer of the entry-time monotonicity lemma behind `_entryTimeCorners`
    // (real-arithmetic derivation: scripts/verify_entry_time_monotonicity.py). Even with the
    // constant divisor YEAR*WAD, the comparative-mulDiv queries are solver-hard, not
    // path-heavy: 120-355s timeouts at 22-168 paths. Same class as the comparative-mulDiv
    // note above; the lemma's integer layer is guarded by the BucketCornerPremise
    // interior-containment fuzz (DUST tolerance) instead.

    /// @notice calculateNewRateIndex never returns below MIN_INDEX regardless of rate sign,
    ///         time elapsed, or current-index magnitude. This is the "recoverability floor"
    ///         that keeps downstream math well-defined even if the compounding multiplier collapses.
    /// @dev Inputs scoped to realistic protocol ranges. `currentFloatingIndex` starts at 1e27 (RAY)
    ///      and grows; bounding it to <1e45 covers >1000 years of 50% APR. `rateWad` bounded to
    ///      ±1e20 (±10,000%) — far past anything an oracle would emit. `secondsElapsed` bounded
    ///      to u128 per the production function's own contract.
    function check_calculateNewRateIndex_floor(
        uint256 currentFloatingIndex,
        int256 rateWad,
        uint256 secondsElapsed
    ) external pure {
        vm.assume(currentFloatingIndex > 0 && currentFloatingIndex <= 1e45);
        vm.assume(rateWad >= -1e20 && rateWad <= 1e20);
        vm.assume(secondsElapsed <= type(uint128).max);

        uint256 newIdx = SwapFormulas.calculateNewRateIndex(
            currentFloatingIndex,
            rateWad,
            secondsElapsed
        );

        assert(newIdx >= SwapFormulas.MIN_INDEX);
    }

    /// @notice abs(x) returns uint256(x) exactly when x is non-negative.
    function check_abs_nonNegative_branch(int256 x) external pure {
        vm.assume(x >= 0);
        assert(SwapFormulas.abs(x) == uint256(x));
    }

    /// @notice abs(x) returns uint256(-x) when x is strictly negative and not int256.min.
    /// @dev type(int256).min is excluded because `-x` overflows — a documented precondition.
    function check_abs_negative_branch(int256 x) external pure {
        vm.assume(x < 0 && x != type(int256).min);
        assert(SwapFormulas.abs(x) == uint256(-x));
    }

    /// @notice calculateSwapInterestRate is pure addition: rate + int256(fee).
    /// @dev Catches any accidental sign flip, scaling, or cast loss in what should be a
    ///      straight-line combiner of the base rate and the pool fee.
    function check_calculateSwapInterestRate_additivity(int256 baseRate, uint256 poolFee) external pure {
        vm.assume(baseRate >= -1e30 && baseRate <= 1e30);
        vm.assume(poolFee <= uint256(type(int256).max) - 1e30);

        int256 result = SwapFormulas.calculateSwapInterestRate(baseRate, poolFee);

        assert(result == baseRate + int256(poolFee));
    }

    // Deferred: `calculateNewRateIndex(current, 0, _) == max(current, MIN_INDEX)`. Property holds but
    // proving it requires z3 to resolve `mulDiv(current, WAD, WAD) == current` for symbolic current —
    // same class of symbolic-divisor / mulDiv-identity reasoning that times out in z3 under BMC.
    // Timed out at 60s/query on 15 paths. Revisit with concrete-witness testing or CHC.

    /// @notice indexFromCumulativeRateTime's output is never below MIN_INDEX.
    /// @dev Same "recoverability floor" guarantee as calculateNewRateIndex_floor but on the
    ///      additive-CRT simple-interest path. Different branch of the library's index math.
    function check_indexFromCumulativeRateTime_floor(int256 crt) external pure {
        vm.assume(crt >= -1e35 && crt <= 1e35);

        uint256 idx = SwapFormulas.indexFromCumulativeRateTime(crt);

        assert(idx >= SwapFormulas.MIN_INDEX);
    }

    /// @notice safeCast is an identity function on the non-reverting range.
    /// @dev For all `a <= int256.max`, `safeCast(a) == int256(a)`. The revert path for
    ///      `a > int256.max` is a precondition of callers and not checked here.
    function check_safeCast_identity(uint256 a) external pure {
        vm.assume(a <= uint256(type(int256).max));
        assert(SwapFormulas.safeCast(a) == int256(a));
    }

    /// @notice indexFromCumulativeRateTimeCompound floor — never below MIN_INDEX.
    /// @dev Sibling to indexFromCumulativeRateTime_floor, but goes through expWad which
    ///      contains inline assembly. Proves Halmos handles the assembly path at the
    ///      bytecode level (SMTChecker could not reason about this function at all).
    ///      Scope crt to the exp-range (must avoid the exponent-overflow revert guard).
    function check_indexFromCumulativeRateTimeCompound_floor(int256 crt) external pure {
        // calculateSwapPayment-style bounds; keeps exponent = crt / SECONDS_IN_YEAR safely
        // below the 135e18 overflow threshold in expWad.
        vm.assume(crt >= -1e35 && crt <= 1e35);

        uint256 idx = SwapFormulas.indexFromCumulativeRateTimeCompound(crt);

        assert(idx >= SwapFormulas.MIN_INDEX);
    }

    /// @notice calculateAvailableLiquidity returns 0 when poolCollateral is 0.
    /// @dev mulDiv(0, _, _) == 0, so the whole chain collapses. Catches any accidental
    ///      additive offset or default-value bug that would leak non-zero liquidity from nothing.
    function check_calculateAvailableLiquidity_zeroCollateral(
        int256 baseRate,
        uint256 term,
        uint256 leverageMultiplier
    ) external pure {
        vm.assume(baseRate != type(int256).min && baseRate >= -1e20 && baseRate <= 1e20);
        vm.assume(term > 0 && term <= type(uint64).max);
        vm.assume(leverageMultiplier > 0 && leverageMultiplier <= 1e22);

        uint256 liq = SwapFormulas.calculateAvailableLiquidity(0, baseRate, term, leverageMultiplier);

        assert(liq == 0);
    }

    /// @notice calculateBuyerCollateral returns 0 when notional is 0.
    function check_calculateBuyerCollateral_zeroNotional(
        int256 baseRateWad,
        uint256 utilFeeWad,
        uint256 riskPremiumWad,
        uint256 term,
        uint256 leverageMultiplierWad
    ) external pure {
        vm.assume(baseRateWad != type(int256).min && baseRateWad >= -1e20 && baseRateWad <= 1e20);
        vm.assume(utilFeeWad <= 1e20);
        vm.assume(riskPremiumWad <= 1e20);
        vm.assume(term <= type(uint64).max);
        vm.assume(leverageMultiplierWad > 0 && leverageMultiplierWad <= 1e22);

        uint256 c = SwapFormulas.calculateBuyerCollateral(
            0,
            baseRateWad,
            utilFeeWad,
            riskPremiumWad,
            term,
            leverageMultiplierWad
        );

        assert(c == 0);
    }

    /// @notice calculateLPCollateral returns 0 when notional is 0.
    function check_calculateLPCollateral_zeroNotional(
        int256 baseRateWad,
        uint256 term,
        uint256 leverageMultiplierWad
    ) external pure {
        vm.assume(baseRateWad != type(int256).min && baseRateWad >= -1e20 && baseRateWad <= 1e20);
        vm.assume(term <= type(uint64).max);
        vm.assume(leverageMultiplierWad > 0 && leverageMultiplierWad <= 1e22);

        uint256 c = SwapFormulas.calculateLPCollateral(0, baseRateWad, term, leverageMultiplierWad);

        assert(c == 0);
    }

    /// @notice abs(0) == 0. Complements the positive and negative branch checks.
    function check_abs_zero_identity() external pure {
        assert(SwapFormulas.abs(0) == 0);
    }

    /// @notice calculateMaxLeverage returns 0 when leverageMultiplierWad is 0.
    /// @dev mulDiv(0, _, _) == 0, so the first mulDiv collapses and the second does too.
    function check_calculateMaxLeverage_zeroLeverage(int256 swapRateWad, uint256 term) external pure {
        vm.assume(swapRateWad != type(int256).min && swapRateWad >= -1e20 && swapRateWad <= 1e20);
        vm.assume(term > 0 && term <= type(uint64).max);

        uint256 lev = SwapFormulas.calculateMaxLeverage(swapRateWad, term, 0);

        assert(lev == 0);
    }

    /// @notice calculateSwapPayment returns 0 when notional is 0.
    /// @dev basePayment mulDiv collapses to 0, feePayment mulDiv collapses to 0, their sum is 0.
    function check_calculateSwapPayment_zeroNotional(
        int256 rateWad,
        uint256 timeElapsed,
        uint256 utilFee,
        uint256 riskPremium
    ) external pure {
        vm.assume(rateWad != type(int256).min && rateWad >= -1e20 && rateWad <= 1e20);
        vm.assume(timeElapsed <= type(uint64).max);
        vm.assume(utilFee <= 1e20);
        vm.assume(riskPremium <= 1e20);

        int256 payment = SwapFormulas.calculateSwapPayment(0, rateWad, timeElapsed, utilFee, riskPremium);

        assert(payment == 0);
    }

    /// @notice calculateSwapInterestRate with zero poolFee is the identity on baseRate.
    /// @dev Complements the additivity property. Catches any accidental constant-fold or
    ///      default-value bug that would perturb the base rate when no fee is applied.
    function check_calculateSwapInterestRate_identity_noFee(int256 baseRate) external pure {
        vm.assume(baseRate >= -1e30 && baseRate <= 1e30);
        assert(SwapFormulas.calculateSwapInterestRate(baseRate, 0) == baseRate);
    }

    /// @notice calculateSwapPayment returns 0 when timeElapsed is 0.
    /// @dev Both mulDivs have timeElapsed in the numerator, so both collapse to 0.
    function check_calculateSwapPayment_zeroTime(
        uint256 notional,
        int256 rateWad,
        uint256 utilFee,
        uint256 riskPremium
    ) external pure {
        vm.assume(notional <= 1e30);
        vm.assume(rateWad != type(int256).min && rateWad >= -1e20 && rateWad <= 1e20);
        vm.assume(utilFee <= 1e20);
        vm.assume(riskPremium <= 1e20);

        int256 payment = SwapFormulas.calculateSwapPayment(notional, rateWad, 0, utilFee, riskPremium);

        assert(payment == 0);
    }

    /// @notice calculateAvailableLiquidity returns 0 when leverageMultiplier is 0.
    /// @dev First mulDiv has leverageMultiplier in the numerator → 0; chains through.
    function check_calculateAvailableLiquidity_zeroLeverage(
        uint256 poolCollateral,
        int256 baseRate,
        uint256 term
    ) external pure {
        vm.assume(poolCollateral <= 1e30);
        vm.assume(baseRate != type(int256).min && baseRate >= -1e20 && baseRate <= 1e20);
        vm.assume(term > 0 && term <= type(uint64).max);

        uint256 liq = SwapFormulas.calculateAvailableLiquidity(poolCollateral, baseRate, term, 0);

        assert(liq == 0);
    }

    // ========== cumulativeRemainingCrossTerm ==========

    /// @notice cumulativeRemainingCrossTerm returns 0 for any convention other than Cumulative.
    /// @dev The additive conventions (SpotRate, SpotCompoundRate) need no cross-term correction —
    ///      the function must short-circuit before touching the index math, so no input bounds
    ///      are required at all. Catches a regression where the convention guard is dropped or
    ///      inverted. (The enum is range-checked by calldata decoding, so `convention` ranges
    ///      over exactly {SpotRate, SpotCompoundRate} after the assume.)
    function check_cumulativeRemainingCrossTerm_zeroForNonCumulative(
        int256 remainingFloatingBase,
        uint256 entryIndex,
        uint256 currentIndex,
        Types.RateConvention convention
    ) external pure {
        vm.assume(convention != Types.RateConvention.Cumulative);

        int256 r = SwapFormulas.cumulativeRemainingCrossTerm(
            remainingFloatingBase,
            entryIndex,
            currentIndex,
            convention
        );

        assert(r == 0);
    }

    /// @notice cumulativeRemainingCrossTerm returns 0 under Cumulative when there is no growth
    ///         to correct for: entryIndex == 0 or currentIndex <= entryIndex (the source guard).
    /// @dev Mirrors the production guard exactly (`entryIndex == 0 || currentIndex <= entryIndex`).
    ///      The `<` case is documented as unreachable (Cumulative index is monotonic), but the
    ///      safe-default 0 is load-bearing: a negative correction would shrink the buyer's
    ///      obligation / inflate NAV. No magnitude bounds needed — the guard fires before mulDiv.
    function check_cumulativeRemainingCrossTerm_zeroWhenNoGrowth(
        int256 remainingFloatingBase,
        uint256 entryIndex,
        uint256 currentIndex
    ) external pure {
        vm.assume(entryIndex == 0 || currentIndex <= entryIndex);

        int256 r = SwapFormulas.cumulativeRemainingCrossTerm(
            remainingFloatingBase,
            entryIndex,
            currentIndex,
            Types.RateConvention.Cumulative
        );

        assert(r == 0);
    }

    /// @notice On the live Cumulative path (entryIndex > 0, currentIndex > entryIndex), the
    ///         cross-term's sign tracks the sign of remainingFloatingBase exactly.
    /// @dev The correction scales the remaining leg, so it must never flip the direction of the
    ///      obligation. Catches sign bugs in the `remainingFloatingBase < 0 ? -magnitudeInt : ...`
    ///      plumbing and in abs/safeCast — the sign-carrying input stays fully symbolic. The index
    ///      inputs are NOT the target of this property and are scoped for solver tractability:
    ///      entryIndex is pinned to RAY (INITIAL_INDEX, its production scale) so the mulDiv divisor
    ///      is concrete — a fully symbolic divisor is the documented-intractable class above (the
    ///      mulDiv-identity notes) — and currentIndex ∈ (RAY, 2·RAY] keeps abs(base)·growth ≤ 1e57
    ///      < 2^190, so z3 can discharge mulDiv's prod1 == 0 branch instead of dragging the 512-bit
    ///      inverse path into every query (18 paths / 120s+ timeout with both indices symbolic).
    function check_cumulativeRemainingCrossTerm_signTracksRemainingBase(
        int256 remainingFloatingBase,
        uint256 currentIndex
    ) external pure {
        uint256 entryIndex = 1e27; // RAY == INITIAL_INDEX
        vm.assume(remainingFloatingBase >= -1e30 && remainingFloatingBase <= 1e30);
        vm.assume(currentIndex > entryIndex && currentIndex <= 2e27);

        int256 r = SwapFormulas.cumulativeRemainingCrossTerm(
            remainingFloatingBase,
            entryIndex,
            currentIndex,
            Types.RateConvention.Cumulative
        );

        if (remainingFloatingBase > 0) {
            assert(r >= 0);
        } else if (remainingFloatingBase < 0) {
            assert(r <= 0);
        } else {
            assert(r == 0);
        }
    }

    // ========== cumulativeRemainingCorrection ==========

    /// @notice cumulativeRemainingCorrection returns 0 for any convention other than Cumulative.
    /// @dev Must short-circuit before pricing anything — no input bounds required. Catches a
    ///      dropped/inverted convention guard. Avoids the expWad path entirely (symbolic exp is
    ///      out of scope for these checks; the exp algebra is pinned by the concrete Foundry
    ///      tests in EarlyExitCrossTermConvention.t.sol).
    function check_cumulativeRemainingCorrection_zeroForNonCumulative(
        uint256 notional,
        int256 projectedRate,
        uint256 timeRemaining,
        uint256 entryIndex,
        uint256 currentIndex,
        Types.RateConvention convention,
        Types.RateType rateType
    ) external pure {
        vm.assume(convention != Types.RateConvention.Cumulative);

        int256 r = SwapFormulas.cumulativeRemainingCorrection(
            notional, projectedRate, timeRemaining, entryIndex, currentIndex, convention, rateType
        );

        assert(r == 0);
    }

    /// @notice On the Cumulative BUY_FIXED side the correction is exactly the legacy cross-term
    ///         on the linearly-priced base — no convexity term may ever attach to a
    ///         compounded-equivalent (bumped) quote, which would double-count its compounding.
    /// @dev The rateType guard short-circuits before expWad, so the check stays symbolic-friendly.
    ///      Bounds mirror the cross-term sign check plus calculateSwapPayment's u128 time domain.
    function check_cumulativeRemainingCorrection_buyFixedIsCrossTermOnly(
        uint256 notional,
        int256 projectedRate,
        uint256 timeRemaining,
        uint256 entryIndex,
        uint256 currentIndex
    ) external pure {
        vm.assume(notional <= 1e30);
        vm.assume(projectedRate >= -1e20 && projectedRate <= 1e20);
        vm.assume(timeRemaining <= 1e10);
        vm.assume(entryIndex > 0 && entryIndex <= 1e45);
        vm.assume(currentIndex > entryIndex && currentIndex <= 1e45);

        int256 corrected = SwapFormulas.cumulativeRemainingCorrection(
            notional, projectedRate, timeRemaining, entryIndex, currentIndex,
            Types.RateConvention.Cumulative, Types.RateType.BUY_FIXED
        );
        int256 crossTerm = SwapFormulas.cumulativeRemainingCrossTerm(
            SwapFormulas.calculateSwapPayment(notional, projectedRate, timeRemaining, 0, 0),
            entryIndex, currentIndex, Types.RateConvention.Cumulative
        );

        assert(corrected == crossTerm);
    }

    /// @notice On the Cumulative BUY_FLOATING side a non-positive projected rate contributes no
    ///         convexity: the correction collapses to the legacy cross-term on the linear base.
    /// @dev Pins the `projectedRate > 0` gate (the settlement path additionally rejects negative
    ///      Cumulative rates via requireNonNegativeCumulativeRate; this is the formula-level
    ///      safe default). Stays clear of expWad, so symbolic-friendly.
    function check_cumulativeRemainingCorrection_buyFloatingNonPositiveRateNoConvexity(
        uint256 notional,
        int256 projectedRate,
        uint256 timeRemaining,
        uint256 entryIndex,
        uint256 currentIndex
    ) external pure {
        vm.assume(notional <= 1e30);
        vm.assume(projectedRate >= -1e20 && projectedRate <= 0);
        vm.assume(timeRemaining <= 1e10);
        vm.assume(entryIndex > 0 && entryIndex <= 1e45);
        vm.assume(currentIndex > entryIndex && currentIndex <= 1e45);

        int256 corrected = SwapFormulas.cumulativeRemainingCorrection(
            notional, projectedRate, timeRemaining, entryIndex, currentIndex,
            Types.RateConvention.Cumulative, Types.RateType.BUY_FLOATING
        );
        int256 crossTerm = SwapFormulas.cumulativeRemainingCrossTerm(
            SwapFormulas.calculateSwapPayment(notional, projectedRate, timeRemaining, 0, 0),
            entryIndex, currentIndex, Types.RateConvention.Cumulative
        );

        assert(corrected == crossTerm);
    }

    // ========== projectUtilAvg ==========

    /// @notice projectUtilAvg cold start: last == 0 (uninitialized EMA) seeds to spot.
    /// @dev A fresh market must not ramp from zero. All other inputs are fully unconstrained —
    ///      the cold-start branch returns before any arithmetic.
    function check_projectUtilAvg_coldStart(
        uint256 avg,
        uint256 spotTotal,
        uint256 window,
        uint256 nowTs
    ) external pure {
        assert(SwapFormulas.projectUtilAvg(avg, 0, spotTotal, window, nowTs) == spotTotal);
    }

    /// @notice projectUtilAvg snaps fully to spot once elapsed >= window.
    /// @dev An untouched market fully decays to the value held across the whole window. Includes
    ///      the window == 0 degenerate case (elapsed >= 0 always). `nowTs >= last` mirrors the
    ///      caller contract (block timestamps are monotonic); without it `nowTs - last` reverts.
    function check_projectUtilAvg_fullWindow(
        uint256 avg,
        uint256 last,
        uint256 spotTotal,
        uint256 window,
        uint256 nowTs
    ) external pure {
        vm.assume(last != 0);
        vm.assume(nowTs >= last);
        vm.assume(nowTs - last >= window);

        assert(SwapFormulas.projectUtilAvg(avg, last, spotTotal, window, nowTs) == spotTotal);
    }

    /// @notice projectUtilAvg with zero elapsed time is the identity on the stored average.
    /// @dev window > 0 keeps us off the elapsed >= window branch (0 >= 0 would snap to spot).
    function check_projectUtilAvg_zeroElapsed(
        uint256 avg,
        uint256 last,
        uint256 spotTotal,
        uint256 window
    ) external pure {
        vm.assume(last != 0);
        vm.assume(window > 0);

        assert(SwapFormulas.projectUtilAvg(avg, last, spotTotal, window, last) == avg);
    }

    // Deferred: the full two-sided bracket `projectUtilAvg(...) ∈ [min(avg,spot), max(avg,spot)]`
    // mid-window. The overshoot side needs the solver to prove floor(gap·elapsed/window) <= gap —
    // a symbolic mul-then-div bound through Math.mulDiv's mulmod machinery, the same class of
    // query as the mulDiv-identity deferrals above. Solver OOM-killed (rc -9) at full widths,
    // timed out at 120s/query with u64 values + u32 window, and still timed out with window
    // concretized to {1h, 1d, 7d}. The provable half lives on as the direction check below.
    // Revisit with CHC or concrete-witness testing.

    /// @notice Mid-window, the re-anchored EMA moves from the stored average TOWARD spot,
    ///         never away from it: spot >= avg → result >= avg, spot < avg → result <= avg.
    /// @dev One-sided half of the full bracket property (see deferral above): the blend adds
    ///      a non-negative correction in the rising branch and subtracts one in the falling
    ///      branch, so a swapped +/- or inverted comparison is caught here. The far bound
    ///      (result never overshoots spot) is the deferred half. Covers elapsed == 0 too
    ///      (returns avg, which satisfies both directions). Bounds mirror the caller
    ///      contract: monotonic timestamps, token-amount-scale collateral, u64 window.
    function check_projectUtilAvg_movesTowardSpot(
        uint256 avg,
        uint256 last,
        uint256 spotTotal,
        uint256 window,
        uint256 nowTs
    ) external pure {
        vm.assume(last != 0);
        vm.assume(avg <= 1e30 && spotTotal <= 1e30);
        vm.assume(window <= type(uint64).max);
        vm.assume(nowTs >= last);
        vm.assume(nowTs - last < window);

        uint256 r = SwapFormulas.projectUtilAvg(avg, last, spotTotal, window, nowTs);

        if (spotTotal >= avg) {
            assert(r >= avg);
        } else {
            assert(r <= avg);
        }
    }

    // ── Calm-certificate obligations (certDualRanges soundness; see the δ-lemma at
    //    CERT_COMPOUND_SLACK_* and the _certFixedFamily doc) ──────────────────────

    /// @notice CALM-CERT fold cancellation is EXACT: the straight-line fixed leg the certificate
    ///         evaluates with zero fees equals the enumeration's accruedFixedLeg over the folded
    ///         rate with the fees passed separately — bit-for-bit, for every input. This is the
    ///         containment-by-construction claim for the straight-line fixed family.
    /// @dev Bounds keep r − f − p and the payment inside int256 (fees are WAD rates ≤ ~1e20 in any
    ///      sane market; r spans ±1e30, dwarfing MAX_RATE_WAD).
    function check_certStraightLineFoldCancellation(
        uint256 n,
        int256 r,
        uint256 f,
        uint256 p,
        uint256 e,
        uint32 term
    ) external pure {
        vm.assume(f <= 1e20 && p <= 1e20);
        vm.assume(r >= -1e30 && r <= 1e30);
        vm.assume(n <= 1e40 && e <= 4e9);

        int256 folded = r - SwapFormulas.safeCast(f) - SwapFormulas.safeCast(p);
        int256 viaFold = SwapFormulas.accruedFixedLeg(n, folded, f, p, e, term, false);
        int256 direct = SwapFormulas.calculateSwapPayment(n, r, e, 0, 0);

        assert(viaFold == direct);
    }

    /// @notice CALM-CERT seam-bail margin: every fold the bail lets THROUGH keeps the compound
    ///         base onePlusY = WAD − yMag strictly above WAD/2 — the bound that caps lnWad's
    ///         input sensitivity (d ln/dy = WAD/onePlusY ≤ 2) in the δ-lemma's step (1).
    /// @dev Mirrors _certFixedFamily's bail condition and calculateCompoundAccruedFixedPayment's
    ///      yMag derivation verbatim. The FOLD is fully symbolic (it is the bail's variable);
    ///      `term` is concretized to the regime extremes (1d, 90d, MAX_SWAP_TERM) because a
    ///      symbolic term couples the two mulDivs nonlinearly and times the solver out — the
    ///      general-term case is covered by the same derivation in the δ-lemma and the
    ///      CalmCertificate long-tenor fuzz. Positive folds are trivial (onePlusY ≥ WAD).
    function check_certSeamBailMargin_onePlusYAboveHalfWad(int256 fold, uint8 termSel) external pure {
        uint32 term = termSel % 3 == 0 ? uint32(1 days) : termSel % 3 == 1 ? uint32(90 days) : uint32(10 * 365 days);
        vm.assume(fold < 0 && fold >= -1e40);
        vm.assume(
            uint256(-fold) * 2 < Math.mulDiv(SwapFormulas.WAD, SwapFormulas.SECONDS_IN_YEAR, term)
        ); // i.e. NOT bailed

        // |fold|·term ≤ 1e40·3.16e8 < 2^256, so Math.mulDiv provably takes its single-word fast
        // path here and equals this plain mul/div — mirrored without mulmod so the solver converges.
        uint256 yMag = uint256(-fold) * term / SwapFormulas.SECONDS_IN_YEAR;

        assert(yMag < SwapFormulas.WAD / 2);
    }
}
