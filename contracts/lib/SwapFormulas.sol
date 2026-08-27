// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import "./Errors.sol";
import { Types } from "../interfaces/Types.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/**
 * @title SwapFormulas
 * @notice Library containing all swap calculation formulas
 */
library SwapFormulas {
    // Constants
    uint256 internal constant SECONDS_IN_YEAR = 31536000; // 365 days * 24 hours * 60 minutes * 60 seconds

    uint256 internal constant WAD = 1e18;
    int256 internal constant WAD_INT = 1e18;

    uint256 internal constant MIN_RATE = 1e14; // 0.01% minimum rate in WAD
    uint256 internal constant MIN_INDEX = 1e6; // Floor for floating index to ensure recoverability

    // SpotCompound netting requires every member entry index within 1000x decay of INITIAL
    // (index box min >= this): the geometric-mean roundtrip returns an integer-RAY index, so its
    // log quantization is ~1/geoMean — inside nettingMargin's flat per-member dust for any
    // notional only when geoMean is large. Below the floor (an index regime reachable only after
    // years of extreme negative funding) the bucket keeps the conservative bracket.
    uint256 internal constant SPOT_COMPOUND_NETTING_INDEX_FLOOR = 1e24;
    uint256 internal constant INITIAL_INDEX = 1e27; // Starting value for floating rate indices (RAY scale)

    // Magnitude ceiling for a single spot-rate oracle reading (WAD). 1e27 WAD = 1e9x notional/yr —
    // ~5 orders above any plausible reference rate, ~34 below the first downstream overflow (the
    // simple-interest mulDiv at crt ~ 3.6e75). Bounds the rate*time accumulation; see Utils.normalizeRateInBounds.
    uint256 internal constant MAX_RATE_WAD = 1e27;

    // Decimal ceiling for a spot-rate oracle: the protocol's unit band runs WAD (18) … RAY (27), and
    // real feeds use 18. Enforced both at market creation and in normalizeRateInBounds, keeping the WAD
    // scale factor 10**|18-decimals| far below the ~95-decimal point where it would overflow uint256.
    uint8 internal constant MAX_RATE_ORACLE_DECIMALS = 27;

    // Largest WAD-scaled input FixedPointMathLib.expWad accepts before it overflows/reverts (~e^135.3).
    int256 internal constant MAX_EXP_INPUT_WAD = 135305999368893231589;

    // Calm-certificate compound-family slack (see _certFixedFamily). δ-LEMMA — deviation of
    // calculateCompoundAccruedFixedPayment from its real-arithmetic value, per evaluation, on the
    // certificate's domain. payment = n·(e^x − 1)/WAD with x = ln(1 + y)·elapsed/term (WAD-scaled),
    // y = fold·term/YEAR. Exponent error sources (wei of x):
    //   (1) yMag mulDiv floor: ≤ 1 wei of y, amplified by d ln/dy = WAD/onePlusY ≤ 2 — the seam
    //       bail guarantees onePlusY > WAD/2 on every non-bailed fold (proven for all inputs:
    //       SwapFormulasHalmos.check_certSeamBailMargin_onePlusYAboveHalfWad) ⇒ ≤ 2 wei.
    //   (2) lnWad approximation: ≤ ~1 ulp (Remco Bloemen's exp/ln, credited in solady — the
    //       published error analysis is the one EXTERNAL dependency of this bound).
    //   (3) (ln·elapsed)/term integer divide: ≤ 1 wei.
    // Total δx ≤ ~4 wei; growth error ≤ δx·e^x plus expWad's own ~1 ulp relative ⇒ ≤ ~6·e^x wei
    // (WAD scale); payment error ≤ 6·n·e^x/WAD + 1 (final mulDiv floor). The interior-fold-vs-
    // endpoint comparison is two-sided: ≤ 12·n·e^x/WAD + 2. Since n·e^x == n + |payment| ≤
    // notional + max(|cLo|,|cHi|), COEFF = 24 ≥ 2·12 dominates with ~2x headroom; FLOOR covers the
    // flat terms and the straight-line branches (single mulDiv, ≤ 1 wei). Status: proof modulo the
    // library accuracy in (2)/expWad; empirically backstopped by the CalmCertificate containment
    // fuzz (path-consistent / stale-box / long-tenor / 1e26-notional generators). Economically nil
    // at any scale (≤ tens of parts per 1e18 of notional + bound magnitude).
    uint256 internal constant CERT_COMPOUND_SLACK_COEFF = 24; // wei per WAD of (notional + bound magnitude)
    uint256 internal constant CERT_COMPOUND_SLACK_FLOOR = 16; // flat wei floor (mulDiv floors, degenerate boxes)

    // nettingMargin coefficients (see its dust/tail doc; validation envelope in
    // docs/launch-checklist-and-audit-scope.md). Fitted independently of
    // BucketBoundsLib.DUST_PER_MEMBER — same value today, no required equality.
    uint256 internal constant NETTING_DUST_PER_MEMBER = 64; // atoms per member: per-member mark division floors
    uint256 internal constant NETTING_DUST_NOTIONAL_WAD = 2048; // wei per WAD of notional: SpotCompound exp/ln chain
    uint256 internal constant NETTING_LIN_TAIL_DIVISOR = 1e7; // n·rate/(WAD·this): the W-independent linear tail

    /**
     * @notice Safely cast a uint256 to int256, reverting on overflow
     * @param a The unsigned integer to cast
     * @return The value as a signed integer
     */
    function safeCast(uint256 a) internal pure returns (int256) {
        if (a > uint256(type(int256).max)) revert Errors.E724();
        return int256(a);
    }

    /**
     * @notice Returns the absolute value of a signed integer
     * @param x The signed integer
     * @return The absolute value as uint256
     */
    function abs(int256 x) internal pure returns (uint256) {
        return x >= 0 ? uint256(x) : uint256(-x);
    }

    /**
     * @notice Returns abs(rate) floored at MIN_RATE to prevent division by zero or extreme values
     * @param rate Rate in WAD, can be negative
     * @return Effective rate as uint256, guaranteed >= MIN_RATE
     */
    function effectiveRate(int256 rate) internal pure returns (uint256) {
        uint256 absRate = abs(rate);
        return absRate < MIN_RATE ? MIN_RATE : absRate;
    }

    /**
     * @notice Calculate available liquidity based on collateral amount
     * @dev Inverse of calculateLPCollateral: given collateral, solve for the max notional it can back.
     *      Formula: liquidity = collateral * leverageMultiplier * SECONDS_IN_YEAR / (effectiveRate * term)
     * @param poolCollateral Amount of LP collateral in market pool in swap token decimals
     * @param baseRate Base rate as WAD (1e18 = 100%), can be negative
     * @param term Term in seconds
     * @param leverageMultiplier Leverage multiplier as WAD (1e18 = no change, 2e18 = 2x leverage)
     * @return Available liquidity amount in swap token decimals
     */
    function calculateAvailableLiquidity(
        uint256 poolCollateral,
        int256 baseRate,
        uint256 term,
        uint256 leverageMultiplier
    ) public pure returns (uint256) {
        // floor(poolCollateral * leverageMultiplier * SECONDS_IN_YEAR / (effectiveRate * term)), single rounding.
        // Via floor(floor(x/R)/T) == floor(x/(R*T)): mulDiv holds the numerator in 512 bits, then term divides
        // separately — so the effectiveRate*term denominator is never formed in uint256 (it would overflow at a
        // large, oracle-driven rate). Do NOT collapse to a divide-by-effectiveRate-first two-step: that floors
        // the intermediate to zero when effectiveRate exceeds poolCollateral*leverageMultiplier.
        // leverageMultiplier is a uint64 Market field, so physically <= ~1.84e19 (E713 caps it far
        // lower, at Utils.MAX_LEVERAGE = 12e18; the bound below leans only on the uint64 width).
        // Hence leverageMultiplier * SECONDS_IN_YEAR <= ~5.8e26 — no overflow. It's the only pair of numerator
        // factors with both operands bounded, so it's the safe one to fold outside mulDiv.
        uint256 numeratorFactor = leverageMultiplier * SECONDS_IN_YEAR;
        return Math.mulDiv(poolCollateral, numeratorFactor, effectiveRate(baseRate)) / term;
    }

    /**
     * @notice Calculate required buyer collateral in swap token decimals
     * @dev For proper collateralization with negative rates, we use abs(baseRate) + fees
     *      This ensures the buyer is properly collateralized even when baseRate is negative
     * @param notional Notional amount in swap token decimals
     * @param baseRateWad Base rate in WAD (18 decimals, where 1e18 = 100%), can be negative
     * @param utilFeeWad Utilization fee in WAD
     * @param riskPremiumWad Risk premium in WAD
     * @param term Term in seconds
     * @param leverageMultiplierWad Leverage multiplier in WAD (1e18 = no change, 2e18 = 2x leverage)
     * @return Required collateral amount in swap token decimals
     */
    function calculateBuyerCollateral(
        uint256 notional,
        int256 baseRateWad,
        uint256 utilFeeWad,
        uint256 riskPremiumWad,
        uint256 term,
        uint256 leverageMultiplierWad
    ) public pure returns (uint256) {
        // Round UP so splitting one exposure into many small swaps can't capture the per-swap discarded
        // fraction (which would under-collateralize the aggregate vs the unsplit formula). Ceil BOTH
        // decomposition steps rather than a single folded mulDiv: folding would form collateralRate*term
        // in checked 256-bit math and revert on a large oracle-driven rate, while mulDiv keeps each pair's
        // product in 512 bits. Double-ceil never under-collateralizes; the cost is over-collateralizing by
        // at most ~notional/leverage atomic units, which is protocol-favorable and sub-microtoken at any
        // realistic notional.
        uint256 collateralRate = effectiveRate(baseRateWad) + utilFeeWad + riskPremiumWad;
        uint256 rateTimeFraction = Math.mulDiv(collateralRate, term, SECONDS_IN_YEAR, Math.Rounding.Ceil);
        return Math.mulDiv(notional, rateTimeFraction, leverageMultiplierWad, Math.Rounding.Ceil);
    }

    /**
     * @notice Calculate required LP collateral in swap token decimals
     * @dev Same formula as calculateBuyerCollateral but without utilization fee and risk premium,
     *      since the LP side only collateralizes the base rate exposure.
     * @param notional Notional amount in swap token decimals
     * @param baseRateWad Base rate in WAD, can be negative
     * @param term Term in seconds
     * @param leverageMultiplierWad Leverage multiplier in WAD (1e18 = no change, 2e18 = 2x leverage)
     * @return Required collateral amount in swap token decimals
     */
    function calculateLPCollateral(
        uint256 notional,
        int256 baseRateWad,
        uint256 term,
        uint256 leverageMultiplierWad
    ) public pure returns (uint256) {
        // Ceil both decomposition steps, same rationale as calculateBuyerCollateral: it avoids the
        // overflow-prone folded product and never under-collateralizes LP backing on split exposures.
        uint256 rateTimeFraction = Math.mulDiv(effectiveRate(baseRateWad), term, SECONDS_IN_YEAR, Math.Rounding.Ceil);
        return Math.mulDiv(notional, rateTimeFraction, leverageMultiplierWad, Math.Rounding.Ceil);
    }

    /**
     * @notice Calculate maximum leverage given swap parameters
     * @param swapRateWad Swap rate in WAD (18 decimals, where 1e18 = 100%), can be negative
     * @param term Term in seconds
     * @param leverageMultiplierWad Leverage multiplier in WAD (1e18 = no change, 2e18 = 2x leverage)
     * @return Maximum leverage ratio (unitless, in WAD precision)
     */
    function calculateMaxLeverage(
        int256 swapRateWad,
        uint256 term,
        uint256 leverageMultiplierWad
    ) internal pure returns (uint256) {
        // floor(leverageMultiplierWad * WAD * SECONDS_IN_YEAR / (effectiveRate * term)), single rounding.
        // Same shape as calculateAvailableLiquidity: WAD*SECONDS_IN_YEAR is a compile-time constant, mulDiv
        // holds the numerator in 512 bits, term divides separately — so effectiveRate*term is never formed.
        return Math.mulDiv(leverageMultiplierWad, WAD * SECONDS_IN_YEAR, effectiveRate(swapRateWad)) / term;
    }

    /**
     * @notice Calculate new floating index by applying linear interest over the elapsed interval
     * @dev newIndex = currentIndex * (1 + rate * secondsElapsed / SECONDS_IN_YEAR)
     *      Each step applies simple interest, but successive multiplicative updates
     *      produce discrete compounding that converges toward e^(r·t) as update
     *      frequency increases.
     *      Result is floored at MIN_INDEX to ensure recoverability if the multiplier drops to zero or below.
     * @param currentFloatingIndex Current floating index (RAY scale, i.e. starts at 1e27)
     * @param rateWad Current reference rate in WAD (18 decimals, where 1e18 = 100%), can be negative
     * @param secondsElapsed Seconds elapsed since last index update, note that this argument is assumed not to overflow u128.
     * @return New floating index in the same scale as the input (RAY)
     */
    function calculateNewRateIndex(
        uint256 currentFloatingIndex,
        int256 rateWad,
        uint256 secondsElapsed
    ) internal pure returns (uint256) {
        // Calculate rate adjustment: rateWad * secondsElapsed / SECONDS_IN_YEAR
        int256 rateAdjustment = (rateWad * int256(secondsElapsed)) / int256(SECONDS_IN_YEAR);
        // New multiplier = WAD + rateAdjustment (can be < WAD if rate is negative)
        int256 multiplier = WAD_INT + rateAdjustment;
        if (multiplier <= 0) return MIN_INDEX;
        uint256 result = Math.mulDiv(currentFloatingIndex, uint256(multiplier), WAD);
        return result > MIN_INDEX ? result : MIN_INDEX;
    }

    /**
     * @notice Derive the annualized rate from the observed growth between two floating index snapshots
     * @dev Behavior depends on the oracle's rate convention:
     *      - Cumulative:       rate = (closingIndex / entryIndex - 1) * YEAR / elapsed  (unbiased — index IS the truth)
     *      - SpotRate:         same ratio, then multiplied by (entryIndex / INITIAL_INDEX) to undo the
     *                          (wadYear + entryCRT) denominator bias introduced by the simple-interest index
     *                          encoding. Mathematically equivalent to (CRT2 − CRT1) / elapsed.
     *      - SpotCompoundRate: rate = (ln(closingIndex) − ln(entryIndex)) * YEAR / elapsed.
     *                          Mathematically equivalent to (CRT2 − CRT1) / elapsed for this convention,
     *                          since index = INITIAL × exp(CRT/wadYear) implies ln(idx2/idx1) = (CRT2−CRT1)/wadYear.
     *                          Evaluated as a log difference on the raw RAY indices — the WAD-rounded
     *                          ratio form truncates to 0 deep in the negative tail and reverts.
     * @param entryFloatingIndex Entry floating index (RAY scale)
     * @param closingFloatingIndex Closing floating index (RAY scale)
     * @param timeElapsed Time elapsed in seconds between the two snapshots, note that this argument is assumed not to overflow u128.
     * @param convention The oracle's rate convention — determines which (if any) correction is applied.
     * @return Annualized rate in WAD (18 decimals, where 1e18 = 100%), can be negative if index decreased
     */
    function deriveRateFromIndex(
        uint256 entryFloatingIndex,
        uint256 closingFloatingIndex,
        uint256 timeElapsed,
        Types.RateConvention convention
    ) public pure returns (int256) {
        if (convention == Types.RateConvention.SpotCompoundRate) {
            // SpotCompoundRate truth: rate = ln(closingIdx/entryIdx) × YEAR / elapsed
            // Derivation: index = INITIAL × exp(CRT/wadYear) ⇒ ln(idx2/idx1) = (CRT2−CRT1)/wadYear,
            // and (CRT2−CRT1)/elapsed is the continuously-compounded average rate over the window.
            //
            // Taken as the DIFFERENCE OF LOGS of the two raw RAY indices, never as lnWad() of a
            // WAD-rounded ratio. lnWad reads each operand against the same 1e18 denominator,
            // and that denominator cancels in the subtraction, so the shared RAY scale is immaterial
            // and the identity is exact. Forming closing·WAD/entry first would truncate to 0 whenever
            // the ratio falls below 1e-18 — reachable when deep negative accrual pins the closing
            // index at MIN_INDEX (1e6) against a near-INITIAL_INDEX (1e27) entry — and lnWad(0)
            // reverts, permanently bricking settlement, liquidation and MTM for the market.
            //
            // Domain: lnWad requires strictly positive operands. Every index the protocol produces is
            // floored at MIN_INDEX (see indexFromCumulativeRateTime*, calculateNewRateIndex) and entry
            // at or below MIN_INDEX is refused at buy time (E728), so both operands are > MIN_INDEX > 0.
            int256 lnRatio = FixedPointMathLib.lnWad(safeCast(closingFloatingIndex)) -
                FixedPointMathLib.lnWad(safeCast(entryFloatingIndex));
            return (lnRatio * int256(SECONDS_IN_YEAR)) / int256(timeElapsed);
        }

        // Calculate ratio: closingIndex / entryIndex (in WAD)
        int256 indexRatio = safeCast(Math.mulDiv(closingFloatingIndex, WAD, entryFloatingIndex));

        // Subtract WAD to get the growth factor, then annualize.
        // (Biased for SpotRate; unbiased for Cumulative.)
        // mulDiv holds growthFactor·SECONDS_IN_YEAR in 512 bits before the timeElapsed divide: an index
        // ratio that survives safeCast can still exceed int256.max/SECONDS_IN_YEAR (~1.83e69), which would
        // panic a plain checked multiply. Decompose on the magnitude, reapply sign, and let safeCast turn a
        // genuinely unrepresentable annualized rate into a typed E724 rather than a Panic(0x11).
        int256 growthFactor = indexRatio - WAD_INT;
        int256 annualizedMag = safeCast(Math.mulDiv(abs(growthFactor), SECONDS_IN_YEAR, timeElapsed));
        int256 rate = growthFactor < 0 ? -annualizedMag : annualizedMag;

        if (convention != Types.RateConvention.SpotRate) {
            // Cumulative: index is the oracle's source of truth, ratio already gives unbiased rate.
            return rate;
        }

        // SpotRate correction: true_rate = biased_rate × entryIndex / INITIAL_INDEX.
        // Derivation: index = INITIAL × (wadYear + CRT) / wadYear, so
        //   (closingIdx/entryIdx − 1) = (CRT2 − CRT1) / (wadYear + CRT1)
        // while truth is (CRT2 − CRT1) / wadYear. Ratio of truth to biased = (wadYear + CRT1)/wadYear = entryIdx/INITIAL.
        uint256 absRate = abs(rate);
        uint256 corrected = Math.mulDiv(absRate, entryFloatingIndex, INITIAL_INDEX);
        int256 correctedInt = safeCast(corrected);
        return rate < 0 ? -correctedInt : correctedInt;
    }

    /// @notice Compounding cross-term for an early-exit remaining floating leg under the
    ///         Cumulative convention.
    /// @dev Under a multiplicative (Cumulative) index, the floating leg over [entry, close] is
    ///      notional·(closeIdx/entryIdx − 1). Early exit splits this into an accrued leg over
    ///      [entry, now] — priced by deriveRateFromIndex as notional·(currentIdx/entryIdx − 1) —
    ///      and a remaining leg over [now, close] priced as simple interest from `now`. To keep the
    ///      two legs consistent (accrued + remaining == full-term leg), the remaining BASE must carry
    ///      the realized currentIdx/entryIdx factor. The dropped piece is the cross-term returned here:
    ///          remainingBase · (currentIndex − entryIndex) / entryIndex
    ///      Additive conventions (SpotRate, SpotCompoundRate) need no correction — deriveRateFromIndex
    ///      already linearizes accrued and remaining into the same rate·time space — so this returns 0.
    ///      Only the rate-driven base compounds; util/risk fees stay simple and are excluded by the caller.
    /// @param remainingFloatingBase Fee-free remaining floating leg (notional·projectedRate·Δt/YEAR), signed
    /// @param entryIndex Floating index captured at swap entry (RAY)
    /// @param currentIndex Current floating index at exit (RAY); for Cumulative this is >= entryIndex
    /// @param convention The reference oracle's rate convention
    /// @return The additive correction to apply to the remaining floating payment (signed)
    function cumulativeRemainingCrossTerm(
        int256 remainingFloatingBase,
        uint256 entryIndex,
        uint256 currentIndex,
        Types.RateConvention convention
    ) internal pure returns (int256) {
        if (convention != Types.RateConvention.Cumulative) return 0;
        // The Cumulative index is monotonic-non-decreasing: it is clamped to a rising floor on both
        // the settlement path (RateIndexLib.update) and the view path (Utils.getFreshIndex), and the
        // entry index is itself a recorded floor value. So `currentIndex >= entryIndex` always holds
        // here and the `<` case is unreachable — declining/negative rates live in the SpotRate /
        // SpotCompoundRate conventions, which short-circuit to 0 above. Returning 0 on `<=` is also
        // the safe default: a negative correction would shrink the buyer's obligation / inflate NAV.
        if (entryIndex == 0 || currentIndex <= entryIndex) return 0;
        uint256 growth = currentIndex - entryIndex;
        uint256 magnitude = Math.mulDiv(abs(remainingFloatingBase), growth, entryIndex);
        int256 magnitudeInt = safeCast(magnitude);
        return remainingFloatingBase < 0 ? -magnitudeInt : magnitudeInt;
    }

    /// @notice Full Cumulative-convention correction for a projected remaining floating leg:
    ///         compounding of a raw base quote over the remaining interval, plus the
    ///         realized-growth cross-term (see `cumulativeRemainingCrossTerm`) on the
    ///         compounded base.
    /// @dev The Cumulative BUY_FLOATING side quotes a raw (un-bumped) continuously compounded
    ///      rate r (creation gate, E614), which `calculateSwapPayment` prices linearly as
    ///      notional·r·Δt/YEAR — projecting a closing index of currentIdx·(1 + r·Δt/YEAR) while
    ///      the reference index compounds to currentIdx·exp(r·Δt/YEAR). This adds the convexity
    ///      notional·(exp(u) − 1 − u), u = r·Δt/YEAR, so the projected leg matches the compounded
    ///      closing index the reference source realizes. The BUY_FIXED side's
    ///      compounded-equivalent (bumped) quote (E613) already collapses to exp(u) − 1 under
    ///      linear pricing, so it takes only the cross-term — compounding it again would
    ///      double-count. Settlement-only; active-bucket MTM deliberately stays on the linear
    ///      base (rationale at the `calculateBucketUnrealizedPnL` call site). Out-of-domain
    ///      exponents fall back to the linear base rather than revert (the closeout path also
    ///      serves NAV/view reads). Fees stay linear and are the caller's concern; the result is
    ///      added to a `calculateSwapPayment`-priced leg.
    /// @param notional Notional in swap token decimals
    /// @param projectedRate Projected base rate for the remaining interval (WAD); precondition:
    ///        non-negative on Cumulative markets (see requireNonNegativeCumulativeRate) — a
    ///        non-positive rate contributes no convexity term
    /// @param timeRemaining Remaining seconds to maturity
    /// @param entryIndex Floating index at swap entry (RAY)
    /// @param currentIndex Current floating index (RAY)
    /// @param convention The reference oracle's rate convention; additive conventions return 0
    /// @param rateType Market side; BUY_FLOATING is the raw-quote side per the creation gate
    /// @return Additive correction to the linearly-priced remaining floating payment (signed)
    function cumulativeRemainingCorrection(
        uint256 notional,
        int256 projectedRate,
        uint256 timeRemaining,
        uint256 entryIndex,
        uint256 currentIndex,
        Types.RateConvention convention,
        Types.RateType rateType
    ) public pure returns (int256) {
        if (convention != Types.RateConvention.Cumulative) return 0;
        int256 base = calculateSwapPayment(notional, projectedRate, timeRemaining, 0, 0);
        int256 compounding = 0;
        if (rateType == Types.RateType.BUY_FLOATING && projectedRate > 0 && timeRemaining > 0) {
            // u = r·Δt/YEAR in WAD; mulDiv keeps the rate·time product in 512 bits.
            uint256 u = Math.mulDiv(uint256(projectedRate), timeRemaining, SECONDS_IN_YEAR);
            if (u < uint256(MAX_EXP_INPUT_WAD)) {
                uint256 compounded = uint256(FixedPointMathLib.expWad(int256(u)));
                uint256 linear = WAD + u;
                // exp(u) ≥ 1 + u for u ≥ 0; guard the subtraction against 1-ulp expWad rounding.
                if (compounded > linear) {
                    compounding = safeCast(Math.mulDiv(notional, compounded - linear, WAD));
                    base += compounding;
                }
            }
        }
        return compounding + cumulativeRemainingCrossTerm(base, entryIndex, currentIndex, convention);
    }

    /// @notice Compute index from cumulative rate·time using true simple interest.
    ///         index = INITIAL_INDEX * (1 + cumulativeRateTime / (WAD * YEAR))
    function indexFromCumulativeRateTime(int256 crt) internal pure returns (uint256) {
        int256 wadYear = int256(WAD) * int256(SECONDS_IN_YEAR);
        int256 multiplier = wadYear + crt;
        if (multiplier <= 0) return MIN_INDEX;
        uint256 result = Math.mulDiv(INITIAL_INDEX, uint256(multiplier), uint256(wadYear));
        return result > MIN_INDEX ? result : MIN_INDEX;
    }

    /// @notice Compute index from cumulative rate·time using continuous compounding.
    ///         index = INITIAL_INDEX * exp(cumulativeRateTime / (WAD * YEAR))
    /// @dev Uses additive CRT (update-frequency-independent) with exponential derivation.
    ///      Better models DeFi borrow rates where debt compounds continuously.
    function indexFromCumulativeRateTimeCompound(int256 crt) internal pure returns (uint256) {
        // exponent = crt / SECONDS_IN_YEAR (result in WAD)
        int256 exponent = crt / int256(SECONDS_IN_YEAR);
        if (exponent >= MAX_EXP_INPUT_WAD) revert Errors.E726();
        int256 expResult = FixedPointMathLib.expWad(exponent);
        if (expResult <= 0) return MIN_INDEX;
        uint256 result = Math.mulDiv(INITIAL_INDEX, uint256(expResult), WAD);
        return result > MIN_INDEX ? result : MIN_INDEX;
    }

    /// @notice A swap's contribution to a bucket's log index moment (Types.Bucket.weightedLnIndex):
    ///         notional · WAD-log of entryIndex/INITIAL_INDEX. The ONE definition every maintenance
    ///         site uses (Utils.add/removeSwapFromBucket, VirtualShareLib's virtual removal,
    ///         PoolInternalsLib's marginal-MTM re-add) — a single shared expression makes removal
    ///         subtract exactly what addition added, and keeps the read-side reconstruction
    ///         (_geoMeanIndex via _reconAvgIdx) byte-consistent across libraries.
    /// @dev Symmetric-ratio form: the ratio fed to lnWad is always >= WAD (invert below INITIAL and
    ///      negate), so quantization stays <= 1 ulp over the whole admissible index range and a low
    ///      entry index can never floor the ratio to 0 (lnWad(0) reverts — the naive
    ///      lnWad(idx·WAD/INITIAL) bricks entry across the whole admissible low range
    ///      (MIN_INDEX, INITIAL/WAD) = (1e6, 1e9) — open at the bottom because E728 rejects an
    ///      index AT the floor, not just below it; at idx == INITIAL/WAD the WAD ratio floors to
    ///      1 ulp (1e-18), not to 0, which lnWad accepts).
    /// @param notional Swap notional in token units (> 0 for any live swap)
    /// @param entryIndex Entry floating index (RAY); precondition: > 0 (E728 rejects entry when the
    ///        oracle index is at or below MIN_INDEX, so stored entries are strictly above it)
    function lnIndexMoment(uint256 notional, uint256 entryIndex) public pure returns (int256) {
        if (entryIndex >= INITIAL_INDEX) {
            return safeCast(notional) * FixedPointMathLib.lnWad(safeCast(Math.mulDiv(entryIndex, WAD, INITIAL_INDEX)));
        }
        return -(safeCast(notional) * FixedPointMathLib.lnWad(safeCast(Math.mulDiv(INITIAL_INDEX, WAD, entryIndex))));
    }

    /// @dev Geometric-mean entry index from the log moment: INITIAL·exp(moment/n), floored at
    ///      MIN_INDEX. The ONE reconstruction shared by the monolith's SpotCompound mean and
    ///      _reconAvgIdx's single-profile corners (byte-identity chain). The int division truncates
    ///      toward zero; for a single-profile moment (n·L)/n it is exact for either sign, so
    ///      corners reconstruct the monolith's value bit-for-bit. Precondition: n > 0 (callers
    ///      gate on occupancy or a nonzero harmonic contribution).
    ///      Symmetric form (the write side's lnIndexMoment trick, mirrored): a negative mean
    ///      exponentiates its NEGATION, keeping expWad's WAD-quantized output >= WAD (~ulp
    ///      relative error) with the result dividing INITIAL. Feeding expWad the negative mean
    ///      directly loses precision as 1/expWad(mean) and returns 0 outright below ~-41.45e18 —
    ///      both inside the admissible mean range [~-48.4e18, ~+15.5e18] (the MIN_INDEX entry
    ///      floor / uint112 box cap). The <= -MAX_EXP_INPUT_WAD guard keeps synthetic
    ///      (out-of-range) moments total: the true value there is e^-135·INITIAL, far below the
    ///      floor. It also catches int256.min before negation.
    function _geoMeanIndex(int256 lnMoment, uint256 n) private pure returns (uint256) {
        int256 meanLog = lnMoment / safeCast(n);
        if (meanLog <= -MAX_EXP_INPUT_WAD) return MIN_INDEX;
        uint256 idx = meanLog >= 0
            ? Math.mulDiv(INITIAL_INDEX, uint256(FixedPointMathLib.expWad(meanLog)), WAD)
            : Math.mulDiv(INITIAL_INDEX, WAD, uint256(FixedPointMathLib.expWad(-meanLog)));
        return idx > MIN_INDEX ? idx : MIN_INDEX;
    }

    /**
     * @notice Calculate swap payment with optional utilization fee and risk premium
     * @param notional Notional amount in swap token decimals
     * @param rateWad Swap rate or TWAR in WAD (18 decimals), can be negative
     * @param timeElapsed Time elapsed in seconds, note that this argument is assumed not to overflow u128.
     * @param utilFee Utilization fee in WAD (18 decimals, where 1e18 = 100%). Set to 0 for no fee
     * @param riskPremium Risk premium in WAD. Set to 0 for no premium
     * @return Payment amount in swap token decimals (signed: negative when the negative rate leg
     *         outweighs the utilFee/riskPremium leg, not merely when rateWad < 0)
     */
    function calculateSwapPayment(
        uint256 notional,
        int256 rateWad,
        uint256 timeElapsed,
        uint256 utilFee,
        uint256 riskPremium
    ) public pure returns (int256) {
        // 1. capture sign of rate so we can adjust sign after full-prec muldiv.
        int256 sign = rateWad < 0 ? int256(-1) : int256(1);

        // 2. Compute the unsigned base payment.
        uint256 basePayment = Math.mulDiv(notional, abs(rateWad) * timeElapsed, SECONDS_IN_YEAR * WAD);

        // 3. Apply sign to base payment.
        int256 basePaymentInt = sign * safeCast(basePayment);

        // 4. Compute the unsigned fee payment, always positive.
        uint256 feePayment = Math.mulDiv(notional, (utilFee + riskPremium) * timeElapsed, WAD * SECONDS_IN_YEAR);

        return basePaymentInt + safeCast(feePayment);
    }

    /**
     * @notice Fixed-leg payment accrued over `elapsed` on the compounded curve of a full-tenor
     *         compounded-equivalent quote, instead of straight-line prorated.
     * @dev A full-tenor compounded-equivalent (bumped) quote B satisfies B·term/YEAR == exp(r·T/YEAR)−1,
     *      so the fair accrued fixed leg is notional·((1 + B·term/YEAR)^(elapsed/term) − 1), computed as
     *      notional·(expWad((elapsed/term)·lnWad(1 + B·term/YEAR)) − 1). It equals the straight-line base
     *      term at elapsed == term and lies below it for 0 < elapsed < term (positive rate) — mirroring a
     *      convex Cumulative floating leg so a fairly-priced swap nets ~0 before maturity. Floors via
     *      mulDiv (accrued mark ≤ true value by ≤1 wei). Out-of-domain inputs fall back to the straight
     *      line rather than revert, since callers are liquidation/view reads where a revert has wide
     *      blast radius.
     * @param notional Notional in swap token decimals
     * @param rateWad Full-tenor compounded-equivalent fixed rate in WAD, can be negative
     * @param elapsed Elapsed seconds since entry; precondition: elapsed <= term
     * @param term Full swap term in seconds
     * @return Signed fixed payment in swap token decimals
     */
    function calculateCompoundAccruedFixedPayment(
        uint256 notional,
        int256 rateWad,
        uint256 elapsed,
        uint256 term
    ) internal pure returns (int256) {
        // Boundary/degenerate cases collapse to the straight-line base term — which is also the exact
        // value at t == term, so full-term (settlement-scale) durations are never perturbed by exp/ln drift.
        if (elapsed == 0 || term == 0 || notional == 0) return 0;
        if (elapsed >= term) return calculateSwapPayment(notional, rateWad, term, 0, 0);

        // y = |rateWad|·term/YEAR == |exp(r·term/YEAR) − 1|, the full-term growth magnitude. mulDiv keeps
        // the rateWad·term product in 512 bits (rateWad can be large post tenor-bump). If the oracle
        // bump ceiling is ever bypassed and y overflows int256, fall back to the straight line.
        uint256 yMag = Math.mulDiv(abs(rateWad), term, SECONDS_IN_YEAR);
        if (yMag > uint256(type(int256).max)) return calculateSwapPayment(notional, rateWad, elapsed, 0, 0);
        int256 onePlusY = WAD_INT + (rateWad < 0 ? -int256(yMag) : int256(yMag));

        // Non-positive base: a rate so negative the full-term factor is <= 0. lnWad's domain is > 0, so
        // fall back to the straight line (conservative, revert-free) rather than compound.
        if (onePlusY <= 0) return calculateSwapPayment(notional, rateWad, elapsed, 0, 0);

        // exponent = (elapsed/term)·ln(1 + y) == r·elapsed/YEAR. |ln(1+y)| is bounded by the oracle's
        // bump ceiling and elapsed <= term, keeping this inside expWad's input domain; guard defensively.
        int256 exponent = (FixedPointMathLib.lnWad(onePlusY) * safeCast(elapsed)) / safeCast(term);
        if (exponent >= MAX_EXP_INPUT_WAD) return calculateSwapPayment(notional, rateWad, elapsed, 0, 0);
        int256 growth = FixedPointMathLib.expWad(exponent) - WAD_INT; // exp(r·elapsed/YEAR) − 1, signed

        // The exponent guard caps growth at ~exp(135.3) ≈ 4.3e58 (WAD). A residual safeCast overflow
        // here would need notional·growth/WAD > int256.max — i.e. notional ≳ 1.3e18 base units AND a
        // rate near the ~13,500%/yr guard boundary simultaneously, both far outside any rate the oracle
        // bump ceiling permits, so this is unreachable for a well-formed oracle.
        uint256 magnitude = Math.mulDiv(notional, abs(growth), WAD);
        return growth < 0 ? -safeCast(magnitude) : safeCast(magnitude);
    }

    /**
     * @notice Accrued fixed-leg payment for interim (liquidation / NAV) valuations: base-rate
     *         component plus the simple fee slice (utilFee + riskPremium), which never compounds.
     * @dev Splits base and fee only for genuine interim compounding (`compound` && elapsed < term):
     *      the base rides the compounded curve (see `calculateCompoundAccruedFixedPayment`), the fee
     *      stays linear. Otherwise — no compounding, or elapsed == term — it folds fees back into the
     *      rate and does a single `calculateSwapPayment(baseRate + fees)`, byte-identical to how
     *      settlement values the fixed leg (`calculateSwapPayment(swapRate)`, since
     *      baseRate + utilFee + riskPremium == swapRate). That keeps accrued == settled at maturity, so
     *      NAV is stable across settlement. Pass 0 fees for a leg that carries none (BUY_FLOATING fixed).
     * @param compound Accrue the base on the compounded curve (BUY_FIXED Cumulative only)
     */
    function accruedFixedLeg(
        uint256 notional,
        int256 baseRate,
        uint256 utilFee,
        uint256 riskPremium,
        uint256 elapsed,
        uint256 term,
        bool compound
    ) public pure returns (int256) {
        // Straight-line / maturity: one floor on the combined rate, matching settlement bit-for-bit.
        // Cast the fees SEPARATELY in the same order swapRate was built at entry
        // (baseRate + safeCast(utilFee) + safeCast(riskPremium), see SwapCore.buySwap). Casting the
        // combined `utilFee + riskPremium` could overflow int256 where the sum exceeds int256.max even
        // though each operand fit and swapRate stayed in range via a negative baseRate offset — a revert
        // path this accrued-only view/liquidation code must not introduce. Separate casts reproduce the
        // exact entry computation, so any swap that opened can always be valued.
        if (!compound || elapsed >= term) {
            return calculateSwapPayment(notional, baseRate + safeCast(utilFee) + safeCast(riskPremium), elapsed, 0, 0);
        }
        // Interim compounding: compounded base + linear fee slice.
        return calculateCompoundAccruedFixedPayment(notional, baseRate, elapsed, term)
            + calculateSwapPayment(notional, int256(0), elapsed, utilFee, riskPremium);
    }

    /**
     * @notice Calculate net obligation
     * @param fixedPayment Fixed payment amount (can be negative if fixed rate is negative)
     * @param floatingPayment Floating payment amount (can be negative if floating rate is negative)
     * @return netObligation Absolute value of net obligation
     * @return buyerOwes True if buyer owes, false if buyer is owed
     */
    function calculateNetObligation(
        int256 fixedPayment,
        int256 floatingPayment
    ) internal pure returns (uint256 netObligation, bool buyerOwes) {
        // Net obligation = fixed payment - floating payment
        // Positive means buyer owes, negative means buyer is owed
        int256 net = fixedPayment - floatingPayment;
        buyerOwes = net > 0;
        netObligation = abs(net);
    }

    /**
     * @notice Calculate swap interest rate BEFORE ADDING RISK PREMIUM
     * @param baseRate Base rate in WAD, can be negative
     * @param utilFee Utilization fee in WAD (non-negative): the average marginal fee over the
     *        utilization move — the exact curve integral within seasoned capacity, a point or
     *        blended rate at/past 100%
     * @return Total swap rate (can be negative if base rate is sufficiently negative)
     */
    function calculateSwapInterestRate(int256 baseRate, uint256 utilFee) internal pure returns (int256) {
        // base rate + utilization fee
        return baseRate + safeCast(utilFee);
    }

    /**
     * @notice Antiderivative of the fee curve: F(u) = ∫[0→u] f(t) dt
     * @dev Used internally by calculateUtilizationFee for integral-based pricing.
     *      Linear region:    F(u) = slope * u² / 2
     *      Quadratic region: F(u) = F(kink) + slope*kink*(u-kink) + maxKinkFee*excess³/(3*maxExcess²)
     *      F is continuous and differentiable at kink by construction.
     */
    function _feeIntegral(
        uint256 u,
        uint256 utilFeeSlopeWad,
        uint256 kinkUtilization,
        uint256 maxKinkFeeWad
    ) private pure returns (uint256) {
        if (u == 0) return 0;

        if (u <= kinkUtilization) {
            // F_lin(u) = slope * u² / 2
            return Math.mulDiv(Math.mulDiv(u, u, WAD), utilFeeSlopeWad, 2 * WAD);
        } else {
            // F_lin(kink) = slope * kink² / 2
            uint256 fAtKink = Math.mulDiv(
                Math.mulDiv(kinkUtilization, kinkUtilization, WAD),
                utilFeeSlopeWad,
                2 * WAD
            );
            uint256 excess    = u - kinkUtilization;
            uint256 maxExcess = WAD - kinkUtilization;

            // slope * kink * (u - kink)
            uint256 linearTerm = Math.mulDiv(
                Math.mulDiv(utilFeeSlopeWad, kinkUtilization, WAD),
                excess,
                WAD
            );

            // maxKinkFee * excess³ / (3 * maxExcess²)
            // = maxKinkFee * (excess/maxExcess)² * excess / 3
            uint256 excessNorm   = Math.mulDiv(excess, WAD, maxExcess);
            uint256 excessNormSq = Math.mulDiv(excessNorm, excessNorm, WAD);
            uint256 cubicTerm    = Math.mulDiv(
                Math.mulDiv(excessNormSq, maxKinkFeeWad, WAD),
                excess,
                3 * WAD
            );

            return fAtKink + linearTerm + cubicTerm;
        }
    }

    /**
     * @notice Calculate utilization fee using integral-based pricing over the full utilization range
     * @dev Integrates the kinked fee curve from pre-trade to post-trade global utilization.
     *      This makes the total fee path-independent: splitting a trade into N sub-trades
     *      produces the same total fee as a single trade of the same size.
     *      avg fee rate = (F(uPost) - F(uPre)) / (uPost - uPre)
     *                   = (F(uPost) - F(uPre)) * totalLiquidity / tradeSize
     * @param tradeSize Notional amount of the trade in token decimals
     * @param availableLiquidity Pre-trade available liquidity in token decimals
     * @param totalLiquidity Total pool notional capacity in token decimals
     * @param utilFeeSlopeWad Fee per unit utilization in linear portion (e.g., 0.01e18 = 1%)
     * @param kinkUtilization Utilization level where quadratic kicks in (e.g., 0.7e18 = 70%)
     * @param maxKinkFeeWad Max additional fee from quadratic portion (e.g., 0.05e18 = 5%)
     * @return Fee rate in WAD (18 decimals, where 1e18 = 100%)
     */
    function calculateUtilizationFee(
        uint256 tradeSize,
        uint256 availableLiquidity,
        uint256 totalLiquidity,
        uint256 utilFeeSlopeWad,
        uint256 kinkUtilization,
        uint256 maxKinkFeeWad
    ) internal pure returns (uint256) {
        if (totalLiquidity == 0) revert Errors.E706();
        if (availableLiquidity > totalLiquidity) revert Errors.E707();
        if (tradeSize > availableLiquidity) revert Errors.E702();

        // Pre- and post-trade global utilization in WAD. Both floor the locked fraction so uPost >= uPre
        // holds structurally (tradeSize > 0, floor monotone): a dust trade can never invert the integrals
        // and underflow the subtraction below, and a split trade's uPost matches the next leg's uPre exactly.
        uint256 lockedLiquidity = totalLiquidity - availableLiquidity;
        uint256 uPre  = Math.mulDiv(lockedLiquidity, WAD, totalLiquidity);
        uint256 uPost = Math.mulDiv(lockedLiquidity + tradeSize, WAD, totalLiquidity);

        uint256 integralPre  = _feeIntegral(uPre,  utilFeeSlopeWad, kinkUtilization, maxKinkFeeWad);
        uint256 integralPost = _feeIntegral(uPost, utilFeeSlopeWad, kinkUtilization, maxKinkFeeWad);

        // avg fee rate = (F(uPost) - F(uPre)) * totalLiquidity / tradeSize
        // tradeSize > 0 guaranteed by validateSwapParams upstream
        return Math.mulDiv(integralPost - integralPre, totalLiquidity, tradeSize);
    }

    // ============ Utilization-Fee Seasoning (pure core) ============

    /**
     * @notice Projects a totalCollateral EMA forward to `nowTs` without touching storage.
     * @dev Single source of truth for the seasoning blend, shared by the live buy path
     *      (Utils.accrueUtilAvg, which persists the result) and the off-chain preview
     *      (Views.previewUtilizationFee, which only reads). Each call re-anchors the EMA to now,
     *      so an actively-traded market seasons toward spot exponentially while an untouched one
     *      (elapsed >= window) snaps in full. Returns only the re-anchored average; the caller caps
     *      it at spot (min(newAvg, spot)) so seasoning lag can never understate utilization.
     * @param avg Stored EMA (acc.avgTotalCollateral)
     * @param last Timestamp of last accrual (acc.lastUpdate; 0 = uninitialized)
     * @param spotTotal Current pool.totalCollateral
     * @param window EMA horizon in seconds
     * @param nowTs Current block timestamp
     * @return newAvg Re-anchored EMA
     */
    function projectUtilAvg(
        uint256 avg,
        uint256 last,
        uint256 spotTotal,
        uint256 window,
        uint256 nowTs
    ) internal pure returns (uint256 newAvg) {
        if (last == 0) {
            // Cold start: seed to current so a fresh market doesn't ramp from zero.
            return spotTotal;
        }
        uint256 elapsed = nowTs - last;
        if (elapsed >= window) {
            // Fully decayed to the value held across the whole window.
            return spotTotal;
        }
        if (elapsed == 0) {
            return avg;
        }
        // Blend toward the value held during [last, now] by elapsed/window. Branch on sign since
        // both operands are unsigned; mulDiv holds the product in 512 bits so gap*elapsed can't overflow.
        if (spotTotal >= avg) {
            return avg + Math.mulDiv(spotTotal - avg, elapsed, window);
        }
        return avg - Math.mulDiv(avg - spotTotal, elapsed, window);
    }

    /**
     * @notice Prices the integral utilization fee against an already-seasoned total collateral.
     * @dev Pure core shared by the live buy path (Utils.seasonedUtilizationFee) and the off-chain
     *      preview (Views.previewUtilizationFee), so the charged fee and the quoted fee cannot drift.
     *      A trade within seasoned capacity pays the exact path-independent integral over [uPre, uPost].
     *      A trade that EXCEEDS seasoned capacity is a blend: the in-capacity slice pays the band average
     *      and the excess — drawing on liquidity absent from the seasoned view — pays the top-of-curve
     *      rate f(100%). When seasoned available or total is zero (fresh/unseasoned or fully locked), the
     *      whole trade is at/over 100% utilization and pays f(100%).
     * @param seasonedTotalColl Seasoned (min(EMA, spot)) total collateral
     * @param lockedColl Current pool.lockedCollateral
     * @param notionalAmount Trade notional in token decimals
     * @param baseRate Base rate in WAD (signed)
     * @param term Swap term in seconds
     * @param leverageMultiplier Market leverage multiplier
     * @param utilFeeSlopeWad Linear fee slope (WAD)
     * @param kinkUtilization Kink utilization (WAD)
     * @param maxKinkFeeWad Max quadratic fee (WAD)
     * @return utilizationFee Fee rate in WAD
     */
    function seasonedUtilizationFee(
        uint256 seasonedTotalColl,
        uint256 lockedColl,
        uint256 notionalAmount,
        int256 baseRate,
        uint256 term,
        uint256 leverageMultiplier,
        uint256 utilFeeSlopeWad,
        uint256 kinkUtilization,
        uint256 maxKinkFeeWad
    ) internal pure returns (uint256 utilizationFee) {
        uint256 seasonedAvailColl = seasonedTotalColl > lockedColl ? seasonedTotalColl - lockedColl : 0;

        uint256 feeTotalLiq = calculateAvailableLiquidity(seasonedTotalColl, baseRate, term, leverageMultiplier);
        uint256 feeAvailLiq = calculateAvailableLiquidity(seasonedAvailColl, baseRate, term, leverageMultiplier);

        if (feeAvailLiq == 0 || feeTotalLiq == 0) {
            // Fresh/unseasoned pool (total == 0) or fully locked (avail == 0): the trade is wholly
            // at/over 100% utilization, so charge the max marginal rate f(100%) = slope·kink + maxKinkFee.
            utilizationFee = Math.mulDiv(utilFeeSlopeWad, kinkUtilization, WAD) + maxKinkFeeWad;
        } else if (notionalAmount <= feeAvailLiq) {
            // Within seasoned capacity: exact path-independent integral over [uPre, uPost].
            utilizationFee = calculateUtilizationFee(
                notionalAmount,
                feeAvailLiq,
                feeTotalLiq,
                utilFeeSlopeWad,
                kinkUtilization,
                maxKinkFeeWad
            );
        } else {
            // Over capacity: weighted-average the fit at its band rate and the excess at f(100%)
            // (feeAvailLiq + excess == notionalAmount). mulDiv holds each product in 512 bits.
            uint256 fitRate = calculateUtilizationFee(
                feeAvailLiq,
                feeAvailLiq,
                feeTotalLiq,
                utilFeeSlopeWad,
                kinkUtilization,
                maxKinkFeeWad
            );
            uint256 maxRate = Math.mulDiv(utilFeeSlopeWad, kinkUtilization, WAD) + maxKinkFeeWad;
            uint256 excess = notionalAmount - feeAvailLiq;
            utilizationFee =
                Math.mulDiv(fitRate, feeAvailLiq, notionalAmount) +
                Math.mulDiv(maxRate, excess, notionalAmount);
        }
    }

    /// @dev The bucket-only / convention-only prelude of calculateBucketUnrealizedPnL — the
    ///      intermediates that are IDENTICAL between the accrued and fair marks (they depend on none of
    ///      projectedRate / accruedOnly / compoundAccruedBase). calculateBucketNettedDual computes this
    ///      ONCE and runs the tail twice, so the SpotCompound geoMean expWad + deriveRateFromIndex lnWad
    ///      pair is paid once per bucket, not once per mark. Caller guarantees bucket.lpNotional > 0.
    struct PnLShared {
        uint256 avgEntryTime;
        uint256 avgEntryIndex;
        int256 avgFixedRate;
        uint256 timeElapsed; // capped at swapTerm
        uint256 timeRemainingBase; // swapTerm - timeElapsed, before the accruedOnly override
        int256 accruedFloatingRate;
    }

    function _bucketPnLShared(
        Types.Bucket memory bucket,
        uint32 swapTerm,
        uint256 oracleIndex,
        uint256 expiryRateDuration,
        Types.RateConvention convention,
        uint256 currentTime
    ) private pure returns (PnLShared memory sh) {
        sh.avgEntryTime = bucket.weightedEntryTime / bucket.lpNotional;
        // Convention-matched mean of entry indices (netting rationale in the tail): harmonic for
        // Cumulative, arithmetic for SpotRate, geometric for SpotCompound. Zero-moment guards degrade
        // to a dropped float leg exactly as before.
        if (convention == Types.RateConvention.SpotRate) {
            sh.avgEntryIndex = bucket.weightedEntryIndex > 0 ? bucket.weightedEntryIndex / bucket.lpNotional : 0;
        } else if (convention == Types.RateConvention.SpotCompoundRate) {
            sh.avgEntryIndex = bucket.weightedInverseIndex > 0
                ? _geoMeanIndex(bucket.weightedLnIndex, bucket.lpNotional)
                : 0;
        } else {
            sh.avgEntryIndex = bucket.weightedInverseIndex > 0
                ? Math.mulDiv(bucket.lpNotional, INITIAL_INDEX, bucket.weightedInverseIndex)
                : 0;
        }
        sh.avgFixedRate = bucket.weightedLpRate / safeCast(bucket.lpNotional);

        uint256 timeElapsed = currentTime > sh.avgEntryTime ? currentTime - sh.avgEntryTime : 0;
        uint256 totalElapsed = timeElapsed;
        if (timeElapsed > swapTerm) timeElapsed = swapTerm; // can't accrue beyond term
        sh.timeElapsed = timeElapsed;
        sh.timeRemainingBase = swapTerm > timeElapsed ? swapTerm - timeElapsed : 0;

        // Floating rate derived from the oracle index over the accrual duration (expired: passed
        // duration + resolved expiry index; active: totalElapsed). Independent of the per-mark params,
        // so both marks share it.
        uint256 rateDuration = expiryRateDuration > 0 ? expiryRateDuration : totalElapsed;
        if (rateDuration > 0 && sh.avgEntryIndex > 0) {
            sh.accruedFloatingRate = deriveRateFromIndex(sh.avgEntryIndex, oracleIndex, rateDuration, convention);
        }
    }

    /**
     * @notice Calculates the unrealized P&L for a bucket from the LP's perspective
     * @dev Callers must refresh the oracle index before this so oracleIndex is current.
     * @dev AGGREGATE APPROXIMATION — bucket MTM does not reconstruct Σ(per-swap settlement) exactly.
     *      Payments are computed once on aggregate `lpNotional` with bucket-averaged inputs, diverging
     *      from the per-swap sum via four bounded sources (net sign indeterminate, ~cents at scale):
     *        - Payment floor-rounding: the aggregate mulDiv floors UP vs Σfloor(per-swap) by
     *          ≤ (positions−1) wei per leg.
     *        - Averaged-input truncation: floored avgFixedRate / avg util+risk fees round DOWN, a few wei/leg.
     *        - Convention-matched avgEntryIndex: the harmonic mean is exact for the Cumulative ratio
     *          leg, the arithmetic mean (weightedEntryIndex) for SpotRate's additive payment, and
     *          the geometric mean (weightedLnIndex) for SpotCompoundRate's ln payment — all three
     *          net without index bias (the geometric recon adds exp/ln ulp dust, covered by
     *          nettingMargin's notional-proportional term).
     *        - Averaged remaining tenor: the remaining leg reads `projectedRate` at one bucket-averaged
     *          tenor — a convexity (Jensen) approximation under nonlinear base-rate curves (e.g. exp(r·T)).
     *          The within-bucket entry-time/tenor convexity leak is covered by the conservative
     *          SwapFormulas.nettingMargin + the varB _fixedLegConvexityCorrection (O(bucketInterval²)),
     *          not by a bucket-count floor.
     *      All four are inherent to active-bucket aggregation: there is no wei-exact NAV for still-active
     *      positions (getVirtualSharePrice per-swap-settles only EXPIRED-unsettled swaps — the stale
     *      bucket case SwapCore._revertIfExpiredUnsettled also gates). The divergence is transient (each
     *      settlement writes its bucket back to truth), capital/gas-bounded (every position locks
     *      ≥ market.minCollateral), realizable only at the margin (a deposit minting slightly excess
     *      shares, or a vest-capped withdraw burning slightly fewer), and lpPnL is further capped to the
     *      collateral bounds below.
     *
     *      The collateral cap below is applied ONCE to the aggregate; since clamping is nonlinear,
     *      that equals Σ(per-swap clamp) only for cohorts that win or lose together. Cohorting is the
     *      caller's job — swaps are grouped by entry time AND entry-rate band (Utils.getBucketId) so a
     *      cohort's rate spread is bounded and opposite-sign positions don't share one clamp. This
     *      body just clamps whatever cohort it is handed.
     *      NOTE: the per-leg formulas here are mirrored symbolically in
     *      scripts/verify_entry_time_monotonicity.py (the _entryTimeCorners lemma derivation) —
     *      any change to a valuation leg must be reflected there, or the proof silently describes
     *      the old legs. The BucketCornerPremise fuzz is the bytecode-level guard either way.
     * @param bucket The bucket to calculate P&L for. Taken by memory so one body serves every
     *        pipeline: BucketBoundsLib.calculateTotalUnrealizedPnL passes copies of live storage
     *        buckets, VirtualShareLib passes its virtually-settled bucket copies (which cannot live
     *        in storage — the settlement runs inside a view), and PoolInternalsLib._markActiveBucket
     *        passes both a plain storage copy and a hand-reconstructed memory twin (the two legs of
     *        its marginal-MTM delta).
     * @param swapTerm The market's swap term in seconds
     * @param rateType The market's rate type (BUY_FIXED or BUY_FLOATING)
     * @param projectedRate The projected rate to use for remaining payments (e.g., from TWAP oracle)
     * @param oracleIndex The current reference rate index (or resolved expiry index for expired buckets)
     * @param expiryRateDuration 0 = active bucket (use totalElapsed), >0 = expired (use this as rateDuration)
     * @param convention The reference oracle's rate convention. Selects the entry-index mean
     *        (arithmetic / geometric / harmonic for SpotRate / SpotCompoundRate / Cumulative),
     *        parameterizes deriveRateFromIndex itself, and gates the Cumulative-only remaining-leg
     *        cross-term
     * @param accruedOnly When true, drops the remaining (projected) leg and values the bucket at its
     *        accrued-to-now P&L only. This is the conservative floor the adapter NAV path uses (via
     *        min with the fair price) so vault shares never price above what a live liquidation would
     *        leave — see KairosMarketAdapter._realAssets. Reuses the expired-bucket code path
     *        (timeRemaining == 0), so behaviour matches an already-expired bucket.
     * @param compoundAccruedBase Accrue the fixed leg's base component on the compounded curve
     *        implied by the bumped quote, matching the per-swap interim basis
     *        (Utils._calculateAccruedPayments). Callers set it only under accruedOnly on a Cumulative
     *        market whose base oracle attests a compounded quote; fair mode values the fixed leg
     *        over the full term, where chord and curve agree.
     * @param currentTime The valuation timestamp (callers pass block.timestamp); a parameter so this
     *        library stays pure.
     * @return lpPnL The LP's unrealized P&L (positive = LP profit, negative = LP loss)
     */
    function calculateBucketUnrealizedPnL(
        Types.Bucket memory bucket,
        uint32 swapTerm,
        Types.RateType rateType,
        int256 projectedRate,
        uint256 oracleIndex,
        uint256 expiryRateDuration, // 0 = active bucket (use totalElapsed), >0 = expired (use this as rateDuration)
        Types.RateConvention convention,
        bool accruedOnly,
        bool compoundAccruedBase,
        uint256 currentTime
    ) public pure returns (int256 lpPnL) {
        if (bucket.lpNotional == 0) return 0;
        PnLShared memory sh =
            _bucketPnLShared(bucket, swapTerm, oracleIndex, expiryRateDuration, convention, currentTime);
        return _bucketPnLTail(
            bucket, swapTerm, rateType, projectedRate, oracleIndex, convention, accruedOnly, compoundAccruedBase, currentTime, sh
        );
    }

    /// @dev Per-mark tail of calculateBucketUnrealizedPnL: the projectedRate / accruedOnly /
    ///      compoundAccruedBase-dependent leg assembly, unaccrued-fee exclusion, covariance corrections,
    ///      and collateral caps, over the shared prelude `sh`. The accruedOnly override of
    ///      timeRemaining is the only per-mark divergence; statement order and rounding are
    ///      value-locked by the corner/cert differential tests.
    function _bucketPnLTail(
        Types.Bucket memory bucket,
        uint32 swapTerm,
        Types.RateType rateType,
        int256 projectedRate,
        uint256 oracleIndex,
        Types.RateConvention convention,
        bool accruedOnly,
        bool compoundAccruedBase,
        uint256 currentTime,
        PnLShared memory sh
    ) private pure returns (int256 lpPnL) {
        // Shared prelude (computed once by _bucketPnLShared; see PnLShared). The accruedOnly override
        // of timeRemaining is the one per-mark divergence, applied here.
        uint256 avgEntryTime = sh.avgEntryTime;
        uint256 avgEntryIndex = sh.avgEntryIndex;
        int256 avgFixedRate = sh.avgFixedRate;
        uint256 timeElapsed = sh.timeElapsed;
        int256 accruedFloatingRate = sh.accruedFloatingRate;
        uint256 timeRemaining = accruedOnly ? 0 : sh.timeRemainingBase;

        // Fees ride the floating leg for BUY_FLOATING. For BUY_FIXED they are carried as separate
        // weighted moments (weightedUtilFee/weightedRiskPremium) — avgFixedRate is the pure base
        // rate (weightedLpRate carries baseRate, see Utils.lpRateOf), so the fixed leg applies the
        // fees additively. avgFixedRate is int256 (weighted rates can be negative); all payments
        // in swap token decimals.
        bool feesOnFloating = rateType == Types.RateType.BUY_FLOATING;
        uint256 avgUtilFee = bucket.weightedUtilFee / bucket.lpNotional;
        uint256 avgRiskPremium = bucket.weightedRiskPremium / bucket.lpNotional;
        uint256 floatUtilFee = feesOnFloating ? avgUtilFee : 0;
        uint256 floatRiskPremium = feesOnFloating ? avgRiskPremium : 0;

        // Accrued fixed leg on the same basis as the per-swap interim valuations
        // (Utils._calculateAccruedPayments): with compoundAccruedBase the base component rides the
        // compounded curve and the fee slice stays linear. With it off — or at/after maturity —
        // accruedFixedLeg folds the components back together, identical to
        // calculateSwapPayment(avgFixedRate, …, avgUtilFee, avgRiskPremium).
        int256 accruedFixedPayment = accruedFixedLeg(
            bucket.lpNotional,
            avgFixedRate,
            feesOnFloating ? 0 : avgUtilFee,
            feesOnFloating ? 0 : avgRiskPremium,
            timeElapsed,
            swapTerm,
            compoundAccruedBase
        );
        // Restore the base-rate/entry-time covariance the bucket-average compounded leg drops. Gated on
        // accruedOnly && compoundAccruedBase: only there is the fixed leg both compounded AND fully
        // accrued — the regime the conservative adapter mark and the accrued leg of PoolInternalsLib's
        // vesting marginal read. Fair-mode callers never reach it: every fair valuation marks the
        // accrued fixed leg straight-line and aggregates exactly (the getPoolSharePrice basis via
        // calculateTotalUnrealizedPnL, and the fair leg of the vesting marginal, which must match it
        // or the withheld jump desyncs from what the fair share price releases).
        // memberCount > 1 skips single-profile buckets (zero covariance), keeping
        // BucketBoundsLib's corner valuations byte-identical so the conservative bounds are unchanged and
        // only the netted accrued mark gains precision.
        if (accruedOnly && compoundAccruedBase && bucket.memberCount > 1 && timeElapsed > 0 && timeElapsed < swapTerm) {
            accruedFixedPayment += _fixedLegConvexityCorrection(
                bucket,
                avgFixedRate,
                avgEntryTime,
                timeElapsed,
                swapTerm
            );
        }
        // Straight-line twin of the convexity correction (the !compoundAccruedBase complement, so every
        // accrued-only base leg is corrected exactly once): the linear accrued base baked in above is
        // avgBaseRate·(now − avgEntryTime), dropping the base-rate/entry-time covariance the same way
        // the fee slice drops the fee/entry-time covariance below. Restore it with the exact per-swap
        // cross-moment — linear, so no Taylor residual:
        //
        //   exact − averaged = (ΣNb·avgEntryTime − weightedRateTime) / (YEAR·WAD),  ΣNb = Σ nᵢ·baseRateᵢ
        //
        // ΣNb is weightedLpRate (lpRate == baseRate, see Utils.lpRateOf); the fee slice has its own exact
        // correction below — the two are disjoint. The int256 product cannot overflow for any oracle-
        // admissible rate and notional (|ΣNb·entryTime| needs |ΣNb| > ~3e67), matching the convexity
        // correction's covBt arithmetic. memberCount > 1 keeps single-profile BucketBoundsLib corners
        // byte-identical (their moments also self-cancel); timeElapsed < swapTerm keeps the averaged
        // accrual uncapped so the identity above matches what is actually baked in.
        if (accruedOnly && !compoundAccruedBase && bucket.memberCount > 1 && timeElapsed > 0 && timeElapsed < swapTerm) {
            int256 sumNotionalBase = bucket.weightedLpRate; // Σ nᵢ·baseRateᵢ (weightedLpRate carries baseRate)
            int256 crossGap = sumNotionalBase * safeCast(avgEntryTime) - bucket.weightedRateTime;
            accruedFixedPayment += _sgnMulDiv(crossGap, 1, SECONDS_IN_YEAR * WAD);
        }
        int256 accruedFloatingPayment = calculateSwapPayment(
            bucket.lpNotional, accruedFloatingRate, timeElapsed, floatUtilFee, floatRiskPremium
        );
        // Remaining fixed leg: base over timeRemaining plus the same fee slice the accrued leg carries
        // (0 for BUY_FLOATING). accrued + remaining fixed = full base+fee obligation over the term.
        int256 remainingFixedPayment = calculateSwapPayment(
            bucket.lpNotional,
            avgFixedRate,
            timeRemaining,
            feesOnFloating ? 0 : avgUtilFee,
            feesOnFloating ? 0 : avgRiskPremium
        );
        int256 remainingFloatingPayment = calculateSwapPayment(
            bucket.lpNotional, projectedRate, timeRemaining, floatUtilFee, floatRiskPremium
        );

        // Cumulative convention: the accrued floating leg is multiplicative growth
        // (lpNotional·(oracleIndex/avgEntryIndex − 1)), but the remaining leg above is priced as
        // simple interest from `now`. Add the dropped compounding cross-term so accrued + remaining
        // equal the full-term floating leg lpNotional·(closeIdx/avgEntryIndex − 1). Additive
        // conventions (SpotRate/SpotCompoundRate) contribute 0. Only the rate-driven base compounds,
        // so it is recomputed fee-free here; the util/risk fee portion stays simple. For expired
        // buckets timeRemaining == 0, so both the base and the correction are 0.
        //
        // Deliberately NOT the full raw-quote convexity settlement charges at early exit
        // (cumulativeRemainingCorrection): the un-earned compounding margin of a raw BUY_FLOATING
        // quote is deferred from MTM exactly like unaccrued fee income — recognizing it here would
        // jump the share price at swap open. It accrues into the mark through the realized index as
        // time passes; settlement realizes any remainder when the buyer exits.
        int256 remainingFloatingBase = calculateSwapPayment(
            bucket.lpNotional, projectedRate, timeRemaining, 0, 0
        );
        remainingFloatingPayment += cumulativeRemainingCrossTerm(
            remainingFloatingBase, avgEntryIndex, oracleIndex, convention
        );

        // Total payments (signed)
        int256 totalFixedPayment = accruedFixedPayment + remainingFixedPayment;
        int256 totalFloatingPayment = accruedFloatingPayment + remainingFloatingPayment;

        // Calculate LP P&L based on market type
        // In BUY_FIXED: Buyer pays fixed, LP receives fixed. Buyer receives floating, LP pays floating.
        //   LP P&L = fixedPayment (received) - floatingPayment (paid)
        // In BUY_FLOATING: Buyer pays floating, LP receives floating. Buyer receives fixed, LP pays fixed.
        //   LP P&L = floatingPayment (received) - fixedPayment (paid)
        if (rateType == Types.RateType.BUY_FIXED) {
            lpPnL = totalFixedPayment - totalFloatingPayment;
        } else {
            lpPnL = totalFloatingPayment - totalFixedPayment;
        }

        // Exclude unaccrued fee income from MTM. Prevents share-price jump at swap open.
        // Exact per-swap accrual via weightedFeeTime eliminates fee/entry-time
        // covariance bias when the bucket contains swaps with different fees entering
        // at different times.
        //
        //   accruedFees(exact) = Σ feeᵢ·nᵢ·(now − tᵢ) = weightedFees × now − weightedFeeTime
        //   fullFees           = weightedFees × swapTerm
        //   unaccrued          = fullFees − accruedFees
        //                     = feesAtSwapEnd + weightedFeeTime − feesAtNow
        //
        // Non-negativity holds while every swap in the bucket is active. If the
        // bucket contains a recently-expired-but-unsettled swap, that swap's
        // per-swap contribution (T + tᵢ − now) is negative and the sum can drop
        // below zero. The SwapCore._revertIfExpiredUnsettled gate blocks LP ops
        // against this transient state, but passive views (getPoolSharePrice)
        // must not revert — clamp to zero when expired contributions dominate.
        if (timeRemaining > 0) {
            uint256 weightedFees = bucket.weightedUtilFee + bucket.weightedRiskPremium;
            if (weightedFees > 0) {
                uint256 divisor = SECONDS_IN_YEAR * WAD;
                uint256 feesAtSwapEndScaled = Math.mulDiv(weightedFees, swapTerm, divisor);
                uint256 feeTimeScaled = bucket.weightedFeeTime / divisor;
                uint256 feesAtNowScaled = Math.mulDiv(weightedFees, currentTime, divisor);
                uint256 numeratorScaled = feesAtSwapEndScaled + feeTimeScaled;
                if (numeratorScaled > feesAtNowScaled) {
                    lpPnL -= safeCast(numeratorScaled - feesAtNowScaled);
                }
                // else: expired-but-unsettled swap dominates; accrued-only portion
                // stays in lpPnL unmodified.
            }
        }

        // accruedOnly fee leg: the fee baked into the accrued legs above is avgFee·(now − avgEntryTime),
        // which drops the fee/entry-time covariance exactly as the compounded base leg drops the
        // rate/entry-time covariance. Restore it with the exact per-swap term:
        //
        //   accruedFees(exact)    = Σ feeᵢ·nᵢ·(now − tᵢ) = weightedFees·now − weightedFeeTime
        //   accruedFees(averaged) = weightedFees·(now − avgEntryTime)
        //   correction            = exact − averaged = weightedFees·avgEntryTime − weightedFeeTime
        //
        // The fee accrual is linear in entry time, so this correction is exact (no Taylor residual) up
        // to the sub-unit dust of the averaged legs' fee rounding. It is always additive to LP fee
        // income — the LP earns the fees on the fixed leg (BUY_FIXED) or floating leg (BUY_FLOATING) —
        // so it applies to both sides and to every convention (unlike the base convexity correction,
        // which is compoundAccruedBase-gated). memberCount > 1 keeps single-profile BucketBoundsLib
        // corners byte-identical (zero covariance there); timeElapsed < swapTerm keeps the averaged
        // accrual uncapped, so the correction matches what is actually baked in.
        if (accruedOnly && bucket.memberCount > 1 && timeElapsed > 0 && timeElapsed < swapTerm) {
            uint256 weightedFees = bucket.weightedUtilFee + bucket.weightedRiskPremium;
            if (weightedFees > 0) {
                uint256 divisor = SECONDS_IN_YEAR * WAD;
                uint256 feesAtAvgEntryScaled = Math.mulDiv(weightedFees, avgEntryTime, divisor);
                uint256 feeTimeScaled = bucket.weightedFeeTime / divisor;
                if (feesAtAvgEntryScaled >= feeTimeScaled) {
                    lpPnL += safeCast(feesAtAvgEntryScaled - feeTimeScaled);
                } else {
                    lpPnL -= safeCast(feeTimeScaled - feesAtAvgEntryScaled);
                }
            }
        }

        // Cap LP PnL to realizable collateral bounds
        if (lpPnL > 0) {
            int256 maxGain = safeCast(bucket.totalBuyerCollateral);
            if (lpPnL > maxGain) lpPnL = maxGain;
        } else if (lpPnL < 0) {
            int256 maxLoss = -safeCast(bucket.totalPoolBacking);
            if (lpPnL < maxLoss) lpPnL = maxLoss;
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Single-profile corner range (hoisted equivalent of the test-side reference chain,
    //  test-foundry/base/BucketBoundsRef.memberPnlRange)
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Box extremes + valuation context for a bucket's corner enumeration. Mirrors
    ///         BucketBoundsLib's Boxes/Ctx but flattened so this pure library owns the corner math.
    struct CornerRangeParams {
        uint256 notional;
        int256 rLo; // member lpRate box (WAD)
        int256 rHi;
        uint256 iLo; // member entry index box (RAY)
        uint256 iHi;
        uint256 fLo; // combined fee box: member (utilFee + riskPremium) sums (WAD) — ONE axis end-to-end
        uint256 fHi;
        // Box-min cap surplus (Types.Bucket.minCapSurplus, WAD rate): the fee-like delta restoring
        // the pair-level collateral basis buySwap sized members off. Augments the BUYER-CAP
        // reconstructions only (a constant shift of the cap's fee coordinate) — it never enters a
        // PnL leg and is NOT an enumeration axis (no new corners).
        uint256 dLo;
        uint256 tLo; // entry-time box
        uint256 tHi;
        uint32 swapTerm;
        Types.RateType rateType;
        int256 projectedRate;
        uint256 oracleIndex;
        Types.RateConvention convention;
        bool accruedOnly;
        bool compoundAccruedBase;
        uint256 currentTime;
        uint256 leverageMultiplier; // WAD; for the coupled per-fee-corner buyer caps (gainOvershoot)
    }

    /// @notice Both netted marks (accrued + fair) for a bucket from ONE shared prelude — the
    ///         netting-only path for narrow-band buckets AND the exact-point valuation for expired
    ///         buckets. Internal, so it compiles into the caller: the Bucket struct is never
    ///         marshaled across a library boundary and no delegatecall is involved. Routes through
    ///         `_nettedMarks`, yielding the same values as two separate
    ///         `calculateBucketUnrealizedPnL` calls.
    /// @param expiryRateDuration 0 for active buckets; swapTerm (with the resolved expiry index as
    ///        oracleIndex) for expired buckets — threaded to both marks, matching settlement's
    ///        deriveRateFromIndex duration.
    function calculateBucketNettedDual(
        Types.Bucket memory bucket,
        uint32 swapTerm,
        Types.RateType rateType,
        int256 fairProjectedRate,
        uint256 oracleIndex,
        uint256 expiryRateDuration,
        Types.RateConvention convention,
        bool compoundAccrued,
        uint256 currentTime
    ) internal pure returns (int256 accrued, int256 fair) {
        return _nettedMarks(
            bucket, swapTerm, rateType, fairProjectedRate, oracleIndex, expiryRateDuration, convention,
            compoundAccrued, currentTime, true, true
        );
    }

    /// @dev Parametrized twin: shared prelude once (the SpotCompound geoMean expWad +
    ///      deriveRateFromIndex lnWad pair), then ONLY the requested marks' tails — same values as
    ///      separate calculateBucketUnrealizedPnL calls; an unrequested mark returns 0 and must not
    ///      be consumed (the per-mark netting gate routes accordingly).
    function _nettedMarks(
        Types.Bucket memory bucket,
        uint32 swapTerm,
        Types.RateType rateType,
        int256 fairProjectedRate,
        uint256 oracleIndex,
        uint256 expiryRateDuration,
        Types.RateConvention convention,
        bool compoundAccrued,
        uint256 currentTime,
        bool wantAccrued,
        bool wantFair
    ) private pure returns (int256 accrued, int256 fair) {
        if (bucket.lpNotional == 0) return (0, 0);
        PnLShared memory sh =
            _bucketPnLShared(bucket, swapTerm, oracleIndex, expiryRateDuration, convention, currentTime);
        if (wantAccrued) {
            accrued = _bucketPnLTail(
                bucket, swapTerm, rateType, 0, oracleIndex, convention, true, compoundAccrued, currentTime, sh
            );
        }
        if (wantFair) {
            fair = _bucketPnLTail(
                bucket, swapTerm, rateType, fairProjectedRate, oracleIndex, convention, false, false, currentTime, sh
            );
        }
    }

    /// @notice [min, max] of the single-profile (uncapped) LP PnL over the box corners of
    ///         (rate, index, fee, entryTime) — the fee axis is the merged (utilFee + riskPremium)
    ///         sum — the exact value BucketBoundsLib brackets — plus the rate/fee-coupled gain
    ///         overshoot for this mark (see DualResult).
    /// @dev BYTE-IDENTICAL to valuing each corner through calculateBucketUnrealizedPnL on a synthetic
    ///      single-profile bucket (the memberCount>1 covariance corrections vanish there, and the
    ///      caps are the int256.max sentinels so nothing clamps) and taking the extremes — but the
    ///      floating leg and fee exclusion, which do NOT depend on the fixed rate, are computed once
    ///      per (index, fee, entryTime) instead of once per corner. The legs reuse the
    ///      same audited helpers (accruedFixedLeg / calculateSwapPayment / deriveRateFromIndex /
    ///      cumulativeRemainingCrossTerm) in the same order and with the same arguments as the monolith,
    ///      so each corner value matches bit-for-bit. Differential-verified in BucketCornerRange.t.sol;
    ///      the conservative-bounds soundness (BucketBounds containment + BucketBoundsHalmos) is
    ///      unaffected because the corner SET and each corner VALUE are unchanged.
    ///      INTERNAL (not public): production routes exclusively through
    ///      priceBucketForPool — this single-mark enumeration is the
    ///      differential reference for the test-side chain (BucketBoundsRef / BucketCornerRange),
    ///      which compiles it in; keeping it out of the deployed library saves the EIP-170 headroom
    ///      its dead public body cost. It stays in THIS library so the byte-identity chain (shared
    ///      private corner helpers: _cornerFixedLeg/_cornerFloatingLeg/_entryTimeCorners/
    ///      _reconAvgIdx/_negFoldEscapeCover/_rateEvalPoints/_foldOvershoot) is
    ///      identity-by-construction, not identity-by-testing.
    function calculateBucketPnLCornerRange(
        CornerRangeParams memory p
    ) internal pure returns (int256 pnlLo, int256 pnlHi, uint256 gainOvershoot) {
        pnlLo = type(int256).max;
        pnlHi = type(int256).min;
        uint256 n = p.notional;

        (int256[4] memory ra, uint256 nr, uint256 nA) = _rateEvalPoints(p.rLo, p.rHi);
        uint256[2] memory fs = [p.fLo, p.fHi];
        (uint256[3] memory ts, uint256 nt) = _entryTimeCorners(p.tLo, p.tHi, p.currentTime, p.swapTerm);

        uint256 ni = p.iLo == p.iHi ? 1 : 2;
        uint256 nf = p.fLo == p.fHi ? 1 : 2;

        // Per-(rate-point, fee-corner) PnL maxima for the coupled gain overshoot — folded through
        // the SAME shared _foldOvershoot as _dualPnlRanges behind the same per-mark screen, so the
        // dual/single differential stays bit-identical. FLAT [c<<2 | a] layout (fee-corner major,
        // matching _foldOvershoot's reads) merged from scalars per (g, c, a). This test-only twin
        // keeps the plain a-loop (no unroll) — max-merging is associative, so the tracked values
        // match _dualPnlRanges' unrolled merge exactly. Min-initialized; only visited slots are
        // read back.
        int256[8] memory maxCd;
        {
            int256 nMin = type(int256).min;
            for (uint256 k = 0; k < 8; k++) {
                maxCd[k] = nMin;
            }
        }

        // avgEntryIndex reconstructed per index corner exactly as the monolith's convention-matched
        // mean — via the ONE shared helper (byte-identity is the invariant; see _reconAvgIdx).
        uint256[2] memory avgIdx;
        {
            uint256[2] memory ixs = [p.iLo, p.iHi];
            for (uint256 b = 0; b < ni; b++) {
                avgIdx[b] = _reconAvgIdx(n, ixs[b], p.convention);
            }
        }

        for (uint256 g = 0; g < nt; g++) {
            uint256 entryTime = ts[g];
            uint256 timeElapsed = p.currentTime > entryTime ? p.currentTime - entryTime : 0;
            uint256 totalElapsed = timeElapsed;
            if (timeElapsed > p.swapTerm) timeElapsed = p.swapTerm;
            uint256 timeRemaining = p.accruedOnly ? 0 : (p.swapTerm > timeElapsed ? p.swapTerm - timeElapsed : 0);

            // Accrued floating rate hoisted per (index, entryTime) corner — see _dualPnlRanges'
            // hoist doc (same ≤ ni·nt ≤ 6 bound and monolith-matching guard).
            int256[2] memory accRates;
            for (uint256 b = 0; b < ni; b++) {
                accRates[b] = (totalElapsed > 0 && avgIdx[b] > 0)
                    ? deriveRateFromIndex(avgIdx[b], p.oracleIndex, totalElapsed, p.convention)
                    : int256(0);
            }

            for (uint256 c = 0; c < nf; c++) {
                // Fee exclusion + floating leg are rate-invariant — computed once per (fee,
                // index, entryTime) and reused across the rate corners.
                int256 excl = _cornerFeeExclusion(n, fs[c], entryTime, timeRemaining, p.swapTerm, p.currentTime);

                // Rate loop runs the FULL evaluation set (a < nA) — injected kink points feed
                // the overshoot tracking only; the published range takes the a < nr box-corner
                // prefix, mirroring _dualPnlRanges.
                int256[4] memory fixedArr;
                for (uint256 a = 0; a < nA; a++) {
                    fixedArr[a] = _cornerFixedLeg(
                        n, ra[a], fs[c], timeElapsed, timeRemaining, p.swapTerm, p.rateType, p.compoundAccruedBase
                    );
                }
                int256[2] memory floatArr;
                for (uint256 b = 0; b < ni; b++) {
                    floatArr[b] = _cornerFloatingLeg(
                        n, avgIdx[b], accRates[b], fs[c], timeElapsed, timeRemaining,
                        p.rateType, p.projectedRate, p.oracleIndex, p.convention
                    );
                }

                for (uint256 a = 0; a < nA; a++) {
                    int256 aLo = type(int256).max;
                    int256 aHi = type(int256).min;
                    for (uint256 b = 0; b < ni; b++) {
                        int256 pnl = p.rateType == Types.RateType.BUY_FIXED
                            ? fixedArr[a] - floatArr[b]
                            : floatArr[b] - fixedArr[a];
                        pnl -= excl;
                        if (pnl < aLo) aLo = pnl;
                        if (pnl > aHi) aHi = pnl;
                    }
                    if (a < nr) {
                        if (aLo < pnlLo) pnlLo = aLo;
                        if (aHi > pnlHi) pnlHi = aHi;
                    }
                    uint256 ix = (c << 2) | a;
                    if (aHi > maxCd[ix]) maxCd[ix] = aHi;
                }
            }
        }

        // Mirrors _dualPnlRanges' accrued-mark cover (the fair context passes compound=false,
        // so it stays cover-free there too — the dual/single differential is bit-identical).
        int256 cover;
        if (p.compoundAccruedBase) {
            // rLo/rHi is the base-rate box (fees ride the separate merged fee box — see Utils.lpRateOf).
            cover = _negFoldEscapeCover(n, p.rLo, p.rHi, p.swapTerm);
            if (cover != 0) {
                pnlLo -= cover;
                pnlHi += cover;
            }
        }

        // Coupled-overshoot screen, mirroring _dualPnlRanges' per-mark gate: the surplus-shifted
        // fLo cap at the box-min |base| IS the box-min capBuyerMin (same args as _dualBoxMinCaps),
        // every evaluation point's cap dominates it, and every point's PnL is bounded by pnlHi
        // (cover-widened above), so pnlHi <= capMin forces a zero overshoot with no fold and no
        // pads. When the screen trips, the SHARED _foldOvershoot runs — the dual/single overshoot
        // identity is by construction.
        {
            (uint256 bAbsLo,) = _baseAbsRange(p.rLo, p.rHi);
            int256 capMin = safeCast(
                calculateBuyerCollateral(n, safeCast(bAbsLo), p.fLo + p.dLo, 0, p.swapTerm, p.leverageMultiplier)
            );
            if (pnlHi > capMin) {
                RateFold memory q = RateFold({
                    notional: n,
                    ra: ra,
                    nr: nr,
                    nA: nA,
                    fs: fs,
                    nf: nf,
                    dLo: p.dLo,
                    swapTerm: p.swapTerm,
                    leverageMultiplier: p.leverageMultiplier,
                    rLo: p.rLo,
                    rHi: p.rHi
                });
                gainOvershoot = _foldOvershoot(q, maxCd, p.compoundAccruedBase, cover);
            }
        }
    }

    /// @notice Box extremes + shared context for pricing BOTH marks of a bucket in one pass: the
    ///         accrued-only mark (mint-upper / accrued-lower basis) and the fair mark (fair-lower basis).
    struct DualCornerParams {
        uint256 notional;
        int256 rLo; // member lpRate box (WAD)
        int256 rHi;
        uint256 iLo; // member entry index box (RAY)
        uint256 iHi;
        uint256 fLo; // combined fee box: member (utilFee + riskPremium) sums (WAD) — ONE axis end-to-end
        uint256 fHi;
        uint256 dLo; // box-min cap surplus (WAD rate) — buyer-cap reconstruction only; see CornerRangeParams
        uint256 tLo; // entry-time box (seconds)
        uint256 tHi;
        uint32 swapTerm;
        Types.RateType rateType;
        uint256 oracleIndex;
        Types.RateConvention convention;
        uint256 currentTime;
        uint256 leverageMultiplier; // WAD; for the folded box-min collateral caps
        uint256 liquidationIncentive; // WAD; pool-side reward backoff for the accrued netting gate
        bool accruedCompound; // compoundAccruedBase for the accrued mark (the fair mark is always straight-line)
        int256 fairProjectedRate; // projected remaining base rate for the fair mark
    }

    /// @notice Both marks' uncapped PnL ranges, the folded box-min collateral caps, and the per-fee-corner
    ///         coupled gain overshoots, returned as one struct so callers hold a single pointer — keeps
    ///         the caller within the stack.
    struct DualResult {
        int256 accruedLo;
        int256 accruedHi;
        int256 fairLo;
        int256 fairHi;
        uint256 capBuyerMin;
        uint256 capPoolMin;
        uint256 capPoolMax;
        // Coupled buyer-side gain overshoots: max over the rate evaluation set × fee corners of
        // (pnl − capAt(rate point, fee corner)) plus the fold's soundness pads, clamped at 0 —
        // each point's gain measured against THAT point's own buyer cap, coupled across both
        // cap dimensions (see _foldOvershoot for the evaluation set, the pads, and the
        // compound-negative-fold bail regime). Zero ⟺ no member's own cap can bind on that mark.
        // Populated only when the enumeration ran (see BucketPriceResult).
        uint256 accGainOvershoot;
        uint256 fairGainOvershoot;
    }

    /// @notice [min,max] of the single-profile uncapped LP PnL over the box corners, for BOTH the accrued
    ///         mark (timeRemaining = 0) and the fair mark (timeRemaining > 0, projected leg), in ONE call.
    /// @dev Equivalent to two calculateBucketPnLCornerRange calls — one with the accrued context
    ///      (accruedOnly, projectedRate 0, compound = accruedCompound) and one with the fair context
    ///      (projectedRate = fairProjectedRate, compound = false) — but the box decode, the avgEntryIndex
    ///      reconstruction, the per-entry-time windows, and the ACCRUED legs (identical across the two
    ///      marks) are computed ONCE. TEST-FACING: production reaches this machinery only through
    ///      priceBucketForPool; this entry is the dual-mark reference for the differential chain
    ///      (BucketCornerRange.t.sol). Kept public DELIBERATELY: as _dualPnlRanges' second caller it
    ///      keeps that body outlined — demoting or deleting this entry makes the optimizer inline
    ///      _dualPnlRanges into priceBucketForPool and the deployed library GROWS past EIP-170.
    ///      The accrued mark drops the remaining leg entirely (timeRemaining = 0 => remaining fixed 0,
    ///      remaining floating 0, fee exclusion 0 — cumulativeRemainingCrossTerm of a zero base is zero),
    ///      so accruedPnl = sign*(fixedAccrued - floatAccrued). The fair mark adds the projected remaining
    ///      legs + fee exclusion and prices its accrued fixed leg straight-line (compound = false); that
    ///      accrued fixed leg is only recomputed for the fair mark when accruedCompound is true, else both
    ///      marks share it. Byte-identical to the two separate calls — differential-verified in
    ///      BucketCornerRange.t.sol; the shared floating-accrued term carries the deriveRateFromIndex
    ///      exp/ln, so sharing it is the win.
    function calculateBucketPnLDualRange(DualCornerParams memory p) public pure returns (DualResult memory r) {
        // Caps FIRST — _dualPnlRanges' overshoot screen reads r.capBuyerMin. Split so the
        // corner-loop locals (in _dualPnlRanges) don't co-occupy the stack with the caps.
        (r.capBuyerMin, r.capPoolMin, r.capPoolMax) = _dualBoxMinCaps(p);
        _dualPnlRanges(p, r);
    }

    /// @dev BucketPriceResult.nettedFlags bits — one per mark, set when that mark's gate clauses pass.
    uint8 internal constant NETTED_ACCRUED = 1; // mintUpper/accruedLower carry the margined netted accrued mark
    uint8 internal constant NETTED_FAIR = 2; // fairLower carries the margined netted fair mark

    struct BucketPriceResult {
        uint8 nettedFlags; // per-mark gate results: a set bit's outputs below are the margined netted mark; a clear bit's mark composes from `dual`
        int256 mintUpper; // accNet + accruedMargin (NETTED_ACCRUED only; else zero-default)
        int256 accruedLower; // accNet − accruedMargin (NETTED_ACCRUED only; else zero-default)
        int256 fairLower; // fairNet − fairMargin (NETTED_FAIR only; else zero-default)
        // caps always populated. A mark whose bit is CLEAR always has its dual ranges + gain
        // overshoots populated (the certificate route sets both bits and populates neither). No
        // consumer reads a mark's overshoot when its bit is set — that mark's gate implies zero.
        // The heterogeneity test is an OR across marks, so a mark with a coincidentally degenerate
        // range nets through the trio when only the other mark is heterogeneous: sound both ways
        // (margin ≥ the bracket's dust), sub-dust either way.
        DualResult dual;
    }

    /// @notice One-call bucket pricing for the mint/burn scan: a SINGLE delegatecall from
    ///         BucketBoundsLib prices the whole bucket — the dual range + caps, and, when the
    ///         narrow-band danger gate passes, the margined netted trio.
    /// @dev DANGER GATE (narrow bands only), evaluated PER MARK: if no per-swap cap can bind on a
    ///      mark — that mark's uncapped member range sits inside the box-minimum caps — the
    ///      composition cannot move that mark's realizable sum, so the aggregate netted point IS the
    ///      true per-swap sum for that mark. Each mark nets on its own clauses; a mark whose clauses
    ///      fail keeps its composed bracket (the certificate fast path still requires both marks).
    ///      Only netted when the bucket is actually HETEROGENEOUS (a homogeneous bucket's bracket
    ///      self-collapses to the same point at zero tax — netting would cost ~2 extra valuations for
    ///      nothing). All three conventions net: the harmonic-mean index is exact for the
    ///      Cumulative ratio leg, the arithmetic moment for SpotRate's additive leg, and the
    ///      geometric mean of the log moment for SpotCompound's ln leg. The margins are
    ///      applied incumbent-favored on all three outputs (see nettingMargin): mint UP, both burns
    ///      DOWN, so netting can never move value against the pool (theft → bounded tax). The ranges
    ///      here are sound intrinsically — the corner set includes the maturity-kink entry-time point
    ///      (_entryTimeCorners), so straddling boxes need no caller guard; only the caller's
    ///      corner-cap backstop precedes this.
    function priceBucketForPool(
        DualCornerParams memory p,
        Types.Bucket memory bucket,
        bool narrow
    ) public pure returns (BucketPriceResult memory r) {
        // CALM CERTIFICATE (fast path): on the netting-eligible shape, first try to prove the danger
        // gate with the DECOUPLED per-leg-family ranges (certDualRanges) — a strict over-approximation
        // of the corner enumeration costing ≤6 deriveRateFromIndex (6 only for a maturity-straddling
        // box) + ≤4 compounded-leg evaluations
        // and linear assembly, instead of ≤24 compounded-leg evaluations (16 non-straddling) plus
        // the full corner loops.
        // Certificate-pass ⟹ enumerated-gate-pass (containment), so routing straight to the netted
        // trio is value-identical to the enumerated route; certificate-fail falls through to the exact
        // enumerated path unchanged. The certificate is conservative one-way: it can only MISS
        // nettings (paying today's cost), never admit one the enumeration would reject.
        // Eligibility tests BOX heterogeneity (decidable pre-enumeration) where the enumerated gate
        // tested range heterogeneity; a heterogeneous box with coincidentally degenerate ranges nets
        // here where it previously bracketed — sound (the gate passed) and strictly tighter.
        // Conventions: Cumulative nets exactly via the harmonic index moment; SpotRate via the
        // arithmetic moment; SpotCompound via the log moment's geometric mean (each convention's
        // float payment is linear in 1/idx, idx, and ln(idx) respectively — see the monolith's
        // convention-matched mean). Netting also requires the convention-matched moment to be
        // present: when it is absent the netted mark drops the float leg the corner ranges retain,
        // so such buckets keep the bracket. SpotRate keys presence on its own unsigned moment;
        // Cumulative and SpotCompound key it on the harmonic moment (the SIGNED log moment has no
        // distinguishable "present" value — idx == INITIAL gives 0 — and it is maintained in
        // lockstep with the harmonic moment by the same add/remove sites). That lockstep IS the
        // correctness invariant for SpotCompound: a desynced log moment nets against a wrong
        // geometric mean (zero reconstructs to INITIAL) rather than falling back to the bracket,
        // so every add/remove path must thread the market's convention (contracts/CLAUDE.md).
        // SpotCompound additionally requires the index box floor: below it the geometric
        // roundtrip's integer-RAY quantization outgrows nettingMargin's dust budget. Staleness only
        // widens iLo downward and certifiedBoxTighten raises it only within containment (iLo stays
        // a lower bound on every live member's index), so iLo ≥ floor still implies every member
        // clears the floor — the check can only fail toward the bracket.
        bool eligible = narrow
            && (
                p.convention == Types.RateConvention.SpotRate
                    ? bucket.weightedEntryIndex > 0
                    : bucket.weightedInverseIndex > 0
            )
            && (
                p.convention != Types.RateConvention.SpotCompoundRate
                    || p.iLo >= SPOT_COMPOUND_NETTING_INDEX_FLOOR
            )
            && (p.rLo != p.rHi || p.iLo != p.iHi || p.fLo != p.fHi || p.tLo != p.tHi);
        if (eligible) {
            (r.dual.capBuyerMin, r.dual.capPoolMin, r.dual.capPoolMax) =
                _dualBoxMinCaps(p);
            // Accrued-leg gate cap backed off by the pool-side liquidation reward: netting requires
            // worst loss < capPoolMin - reward, the exact complement of composeBounds' liqExt trigger,
            // so a netted burn cannot dodge the reward slice the bracket charges on a member that may
            // already be past the liquidation trigger (poolBurnPrice invariant).
            int256 accPoolCap = _accGateCap(r.dual.capPoolMin, p.liquidationIncentive);
            (bool ok, int256 cAccLo, int256 cAccHi, int256 cFairLo, int256 cFairHi) = certDualRanges(p);
            if (
                ok && cAccHi <= safeCast(r.dual.capBuyerMin) && cAccLo > -accPoolCap
                    && cFairHi <= safeCast(r.dual.capBuyerMin) && cFairLo >= -safeCast(r.dual.capPoolMin)
            ) {
                _nettedTrio(p, bucket, r, true, true);
                return r;
            }
        }

        // Caps first (the eligible path computed them for the gate above) — _dualPnlRanges'
        // overshoot screen reads r.dual.capBuyerMin.
        if (!eligible) {
            (r.dual.capBuyerMin, r.dual.capPoolMin, r.dual.capPoolMax) =
                _dualBoxMinCaps(p);
        }
        _dualPnlRanges(p, r.dual);

        if (eligible && (r.dual.accruedLo != r.dual.accruedHi || r.dual.fairLo != r.dual.fairHi)) {
            // Buyer side reads the COUPLED overshoots (zero ⟺ no member's own cap can bind at any
            // rate/fee evaluation point) — strictly more sound nettings than the box-min
            // capBuyerMin comparison, each exact by the same no-cap-binds premise.
            // Certificate-pass still implies enumerated-gate-pass PER MARK: cert ranges
            // over-approximate, so cAccHi ≤ capBuyerMin forces the enumeration's hi under capMin —
            // the per-mark screen then reports a zero overshoot before any fold or pad runs.
            // Each mark's clause set is mark-local (the accrued gate cap backs off the pool-side
            // liquidation reward; the fair bracket never carried it), so a mark nets on its own
            // clauses while the other keeps its composed bracket.
            int256 poolCap = safeCast(r.dual.capPoolMin);
            bool accOk = r.dual.accGainOvershoot == 0
                && r.dual.accruedLo > -_accGateCap(r.dual.capPoolMin, p.liquidationIncentive);
            bool fairOk = r.dual.fairGainOvershoot == 0 && r.dual.fairLo >= -poolCap;
            if (accOk || fairOk) {
                _nettedTrio(p, bucket, r, accOk, fairOk);
            }
        }
    }

    /// @dev capPoolMin backed off by the pool-side liquidation reward (liqInc <= 5e16, E714).
    function _accGateCap(uint256 capPoolMin, uint256 liquidationIncentive) private pure returns (int256) {
        return safeCast(capPoolMin - Math.mulDiv(capPoolMin, liquidationIncentive, WAD));
    }

    /// @dev The margined netted trio, written PER MARK: `acc` writes mintUpper/accruedLower and sets
    ///      NETTED_ACCRUED; `fair` writes fairLower and sets NETTED_FAIR. An unflagged mark keeps its
    ///      zero-default outputs and composes from the bracket. Shared by the certificate route (both
    ///      marks) and the enumerated gate (each mark on its own clauses); see the gate doc above and
    ///      nettingMargin.
    function _nettedTrio(
        DualCornerParams memory p,
        Types.Bucket memory bucket,
        BucketPriceResult memory r,
        bool acc,
        bool fair
    ) private pure {
        // A single-mark route pays only its own mark's tail over the one shared prelude
        // (_nettedMarks) — identical values to the dual by construction, the other tail skipped. The
        // margin call's fair keys zero out when the fair mark isn't netting: fairRate folds to the
        // entry rate (base reuse) and the zero cross-term skips the covBound sqrt.
        (int256 accNet, int256 fairNet) = _nettedMarks(
            bucket, p.swapTerm, p.rateType, p.fairProjectedRate, p.oracleIndex, 0, p.convention,
            p.accruedCompound, p.currentTime, acc, fair
        );
        (uint256 fm, uint256 am) =
            nettingMargin(bucket, fair ? uint256(abs(p.fairProjectedRate)) : 0, fair ? fairCrossTerm(p) : 0);
        if (acc) {
            int256 accruedMargin = safeCast(am);
            r.nettedFlags |= NETTED_ACCRUED;
            r.mintUpper = accNet + accruedMargin;
            r.accruedLower = accNet - accruedMargin;
        }
        if (fair) {
            r.nettedFlags |= NETTED_FAIR;
            r.fairLower = fairNet - safeCast(fm);
        }
    }

    /// @dev nettingMargin's fair cross-term scale: |projRate|·gSpread/WAD, gSpread = the ratio-leg
    ///      growth spread across the entry-index box (g = O/I − 1, WAD). Cumulative only — the Spot
    ///      conventions' netted legs carry no O/I ratio term (their index legs are moment-exact).
    function fairCrossTerm(DualCornerParams memory p) internal pure returns (uint256) {
        if (p.convention != Types.RateConvention.Cumulative || p.iLo == 0) return 0;
        uint256 gSpread = Math.mulDiv(p.oracleIndex, WAD, p.iLo) - Math.mulDiv(p.oracleIndex, WAD, p.iHi);
        return Math.mulDiv(uint256(abs(p.fairProjectedRate)), gSpread, WAD);
    }

    // ── Chebyshev mass cap ──────────────────────────────────────────────────────────────────────
    // The bracket's corner allocation prices 100% of bucket notional at the worst box corner.
    // When the cohort is concentrated, the weighted Chebyshev inequality bounds the notional that
    // can actually sit near a box extreme: Σ over members beyond distance d of the weighted mean
    // ≤ N·Var/d². The mass cap re-prices each bracketed mark as the whole bucket on a CLAMPED box
    // (mean ± d per covered axis) plus a near-mass correction charged at the full-box extreme.
    // ORCHESTRATION LIVES IN BucketBoundsLib (the bracketed route of _activeBucketBounds →
    // composeMassCapBounds); only the pure primitives are hosted here, all INTERNAL so they inline
    // into their consumers — priceBucketForPool's params and result are untouched, keeping the
    // netted/calm paths entirely free of mass-cap overhead (the squares the axes need are lazily
    // SLOADed by the caller on the bracketed route only, never hot-copied). Consumption is
    // tighten-only with skip-to-full-bracket gates, so a desynced or uncovered moment degrades
    // to the full-box bracket — never a revert, never a widening.

    /// @dev Threshold scale: d = ceilSqrt(K·varUp) puts the per-side near-mass bound at
    ///      ≤ ceil(N/K) by construction. Larger K shrinks what the full corner is charged against
    ///      but requires the thresholds to clamp strictly inside the box before the cap applies —
    ///      and that condition fails first on moderate-skew books, whose residual then reverts to
    ///      the full bracket. Swept at 16/32/64: the worst launch-leverage case degrades
    ///      monotonically with K while extreme-skew books improve only ~2×, so 16 minimizes the
    ///      worst realistic residual.
    uint256 internal constant MASS_CAP_K = 16;
    /// @dev Flat atom pad on the tightened range ends — covers the sub-atom wobble between
    ///      per-member values and the (M/N)-scaled corner totals (mulDiv floors on both sides).
    int256 internal constant MASS_CAP_ATOM_PAD = 8;
    /// @dev Variance armor: real rates/fees are ≤ 1e27 WAD so varUp ≤ ~1e54; anything above this
    ///      ceiling is moment desync and the axis skips. Also keeps K·varUp and d² comfortably
    ///      inside uint256 (d ≤ ~1.3e32).
    uint256 internal constant MASS_CAP_VAR_CEIL = 1e63;

    struct MassAxes {
        bool any; // at least one side of one axis clamps strictly inside the box
        int256 rcLo; // clamped rate box (== the full box on unclamped sides)
        int256 rcHi;
        uint256 fcLo; // clamped fee box
        uint256 fcHi;
        uint256 m; // total near-mass bound M (union bound over clamped sides)
    }

    /// @dev Outward-rounded weighted variance, _certHalf's e2 shape at scale WAD: E[x²] padded up
    ///      (+memberCount covers the per-term ÷WAD floor loss in the stored square), μ² from the
    ///      magnitude-truncated integer mean (|μ| ≤ |μ_true| ⇒ understates) — so the result is
    ///      ≥ the true weighted variance about the true mean.
    function _massVarUp(uint256 wSecond, uint256 absMu, uint256 n, uint256 memberCount)
        private
        pure
        returns (uint256)
    {
        uint256 e2 = Math.mulDiv(wSecond + memberCount, WAD, n, Math.Rounding.Ceil);
        uint256 muSq = absMu * absMu;
        return e2 > muSq ? e2 - muSq : 0;
    }

    /// @dev Per-axis thresholds and near mass. Integer Chebyshev soundness: μ is the truncated
    ///      integer mean, so μ_true ∈ (μ − 1, μ + 1); a member STRICTLY beyond x* = μ ∓ d sits at
    ///      true distance > d from μ_true, hence Σ their notionals ≤ N·Var/d² ≤
    ///      mulDiv(N, varUp, d², Ceil). Every rounding overstates the mass — the conservative
    ///      direction. Coverage gates mirror certifiedBoxTighten's (nonzero square, or a genuinely
    ///      all-zero linear); μ outside the box is desync — skip the axis. Scalar inputs: the
    ///      linears ride the hot copy, the squares are the caller's lazy SLOADs (rateSq is
    ///      weightedRateSq == weightedLpRateSq by definition — Utils.lpRateOf returns
    ///      swap.baseRate for both rate types — so it serves the lpRate box axis directly).
    ///      Internal so BucketBoundsLib and the test-side reference chain (BucketBoundsRef)
    ///      compose the same primitive with no call overhead.
    function massCapAxes(
        uint256 n,
        uint256 memberCount,
        int256 rateLinear,
        uint256 rateSq,
        uint256 feeLinear,
        uint256 feeSq,
        int256 rLo,
        int256 rHi,
        uint256 fLo,
        uint256 fHi
    ) internal pure returns (MassAxes memory a) {
        a.rcLo = rLo;
        a.rcHi = rHi;
        a.fcLo = fLo;
        a.fcHi = fHi;
        if (memberCount < 2 || n == 0 || (n >> 128) != 0) return a;
        // Rate axis.
        if (rateSq != 0 || rateLinear == 0) {
            int256 mu = rateLinear / safeCast(n);
            if (mu >= rLo && mu <= rHi) {
                uint256 varUp = _massVarUp(rateSq, abs(mu), n, memberCount);
                if (varUp != 0 && varUp <= MASS_CAP_VAR_CEIL) {
                    uint256 d = Math.sqrt(MASS_CAP_K * varUp, Math.Rounding.Ceil);
                    uint256 mSide = Math.mulDiv(n, varUp, d * d, Math.Rounding.Ceil);
                    int256 xLo = mu - safeCast(d);
                    int256 xHi = mu + safeCast(d);
                    if (xLo > rLo) {
                        a.rcLo = xLo;
                        a.m += mSide;
                    }
                    if (xHi < rHi) {
                        a.rcHi = xHi;
                        a.m += mSide;
                    }
                }
            }
        }
        // Fee axis — merged (utilFee + riskPremium) sum, matching the box coordinate end-to-end.
        if (feeSq != 0 || feeLinear == 0) {
            uint256 muF = feeLinear / n;
            if (muF >= fLo && muF <= fHi) {
                uint256 varUp = _massVarUp(feeSq, muF, n, memberCount);
                if (varUp != 0 && varUp <= MASS_CAP_VAR_CEIL) {
                    uint256 d = Math.sqrt(MASS_CAP_K * varUp, Math.Rounding.Ceil);
                    uint256 mSide = Math.mulDiv(n, varUp, d * d, Math.Rounding.Ceil);
                    uint256 xLo = muF > d ? muF - d : 0;
                    if (xLo > fLo) {
                        a.fcLo = xLo;
                        a.m += mSide;
                    }
                    if (muF + d < fHi) {
                        a.fcHi = muF + d;
                        a.m += mSide;
                    }
                }
            }
        }
        a.any = a.rcLo != rLo || a.rcHi != rHi || a.fcLo != fLo || a.fcHi != fHi;
    }

    /// @dev Pair-screen coordinate armor, same rationale as MASS_CAP_VAR_CEIL (real rates/fees are
    ///      ≤ 1e27 WAD): keeps every product below overflow without widening casts.
    uint256 internal constant MASS_CAP_PAIR_COORD_CEIL = 1e27;

    /// @dev SLOAD-free pre-screen for 2-member buckets — the pair shape fills every calm/netting
    ///      book, so this is what keeps the bracket regime's cap-bind scans from paying the axes'
    ///      lazy square loads 63 times. With two members both box endpoints are member-attained and
    ///      the per-axis split is recoverable from the hot linear moment (nHi = linOff/width), so
    ///      the two-point variance nLo·nHi·width²/N² is the true variance on fresh boxes; an axis
    ///      provably cannot clamp when K·var ≥ maxSide² (then d = ceilSqrt(K·varUp) ≥ maxSide, and
    ///      μ ± d reaches the box edge). Squared comparison — no sqrt. Heuristic in the safe
    ///      direction only: a stale-wide box (post-removal certification failure) or the floor-mean
    ///      atom can skip an axis the stored-square path would clamp, forfeiting an OPTIONAL
    ///      tightening — never a bound (skip == the full-box bracket). Any desync shape falls
    ///      through (returns false) to massCapAxes' own gates. Shared verbatim by the reference
    ///      chain (BucketBoundsRef) so fused == ref stays bit-identical on pair buckets.
    function massCapPairSkip(
        uint256 n,
        int256 rateLinear,
        uint256 feeLinear,
        int256 rLo,
        int256 rHi,
        uint256 fLo,
        uint256 fHi
    ) internal pure returns (bool) {
        if (
            n == 0 || (n >> 128) != 0 || rHi < rLo || fHi < fLo
                || rLo < -int256(MASS_CAP_PAIR_COORD_CEIL) || rHi > int256(MASS_CAP_PAIR_COORD_CEIL)
                || fHi > MASS_CAP_PAIR_COORD_CEIL
        ) return false;
        int256 rOff = rateLinear - safeCast(n) * rLo;
        if (rOff < 0 || feeLinear < n * fLo) return false;
        return _pairAxisNoClamp(n, uint256(rOff), uint256(rHi - rLo))
            && _pairAxisNoClamp(n, feeLinear - n * fLo, fHi - fLo);
    }

    /// @dev One axis of the pair screen, in offsets from the box floor (linOff = linear − N·lo,
    ///      width = hi − lo; caller guarantees linOff ≥ 0 and width ≤ 2·MASS_CAP_PAIR_COORD_CEIL).
    function _pairAxisNoClamp(uint256 n, uint256 linOff, uint256 width) private pure returns (bool) {
        if (width == 0) return true; // degenerate axis never clamps
        uint256 muOff = linOff / n;
        if (muOff > width) return false; // mean outside the box — desync, let the axes gates decide
        uint256 maxSide = muOff > width - muOff ? muOff : width - muOff;
        uint256 nHi = linOff / width;
        if (nHi > n) return false;
        uint256 v = Math.mulDiv(nHi * (n - nHi), width * width, n * n);
        return MASS_CAP_K * v >= maxSide * maxSide;
    }

    /// @dev Two-region composite lower bound (upper mirrors). With per-unit corner values
    ///      uLo_far ≥ uLo_full (the far box is a subset) and actual near mass ≤ M:
    ///          Σ nᵢuᵢ ≥ mass_near·uLo_full + (N − mass_near)·uLo_far ≥ N·uLo_far − M·(uLo_far − uLo_full)
    ///      Corrections round OUTWARD (Ceil); the outer max/min against the full-box value absorbs
    ///      any integer wobble that inverts the real-arithmetic subset ordering.
    function massCapTightLo(int256 loFull, int256 loFar, uint256 m, uint256 n) internal pure returns (int256) {
        if (loFar <= loFull) return loFull;
        int256 t = loFar - safeCast(Math.mulDiv(m, uint256(loFar - loFull), n, Math.Rounding.Ceil))
            - MASS_CAP_ATOM_PAD;
        return t > loFull ? t : loFull;
    }

    function massCapTightHi(int256 hiFull, int256 hiFar, uint256 m, uint256 n) internal pure returns (int256) {
        if (hiFar >= hiFull) return hiFull;
        int256 t = hiFar + safeCast(Math.mulDiv(m, uint256(hiFull - hiFar), n, Math.Rounding.Ceil))
            + MASS_CAP_ATOM_PAD;
        return t < hiFull ? t : hiFull;
    }

    /// @dev Composite overshoot: min of two P2′-sound arms. The full fold dominates Σ escapes by
    ///      premise P2′; the composite arm because a near member's escape is ≤ (nᵢ/N)·over_full
    ///      (notional linearity of the fold's totals, nᵢ ≤ mass_near ≤ M with the Ceil making the
    ///      scaled slice ≥ 1 atom whenever over_full > 0) and every far member's profile lies in
    ///      the clamped box, whose own fold covers it. A genuinely binding member therefore keeps
    ///      BOTH arms positive — the cap-bind gate stays non-maskable even if a consumer ever
    ///      switches it to the tightened overshoot.
    function massCapTightOver(uint256 overFull, uint256 overFar, uint256 m, uint256 n)
        internal
        pure
        returns (uint256)
    {
        uint256 t = Math.mulDiv(m, overFull, n, Math.Rounding.Ceil) + overFar;
        return t < overFull ? t : overFull;
    }

    /// @dev Near-slice liquidation correction — mirrors composeBounds' liqExt trigger exactly
    ///      (accrued mark only; the fair compose never charges liqExt). Nonzero only when the
    ///      FULL-box loss reaches the trigger while the tightened loss does not: the near slice may
    ///      then hold a member past the trigger whose reward slice (≤ (nᵢ/N)·capPoolMax·liqInc,
    ///      nᵢ ≤ M) the tightened compose would otherwise drop. Internal for BucketBoundsLib's
    ///      fold and the BucketBoundsRef reference chain.
    function massCapNearLiqExt(
        int256 accLoFull,
        int256 accLoT,
        uint256 capPoolMin,
        uint256 capPoolMax,
        uint256 liquidationIncentive,
        uint256 m,
        uint256 n
    ) internal pure returns (uint256) {
        uint256 lossFull = accLoFull < 0 ? uint256(-accLoFull) : 0;
        uint256 lossT = accLoT < 0 ? uint256(-accLoT) : 0;
        uint256 trigFloor = capPoolMin - Math.mulDiv(capPoolMin, liquidationIncentive, WAD);
        if ((lossFull > 0 && lossFull >= trigFloor) && !(lossT > 0 && lossT >= trigFloor)) {
            return Math.mulDiv(m, Math.mulDiv(capPoolMax, liquidationIncentive, WAD), n, Math.Rounding.Ceil);
        }
        return 0;
    }

    struct CertState {
        uint256 eLo; // clamped elapsed at the youngest entry corner
        uint256 eHi; // clamped elapsed at the oldest entry corner
        int256 faLo; // fixed-leg family, accrued mark
        int256 faHi;
        int256 ffLo; // fixed-leg family, fair mark
        int256 ffHi;
        int256 flaLo; // floating-leg family, accrued mark
        int256 flaHi;
        int256 flfLo; // floating-leg family, fair mark
        int256 flfHi;
        int256 feLo; // fee exclusion (fair mark only)
        int256 feHi;
    }

    /// @dev CALM-CERTIFICATE ranges: a decoupled per-leg-family over-approximation of _dualPnlRanges.
    ///      Containment is per-family, mostly BY CONSTRUCTION: the floating family, the fee
    ///      exclusion, and the straight-line fixed family evaluate the enumeration's OWN corner
    ///      helpers at that family's full corner set, so each interval contains every enumerated
    ///      corner bit-for-bit; dropping corner consistency ACROSS families (the looseness) only
    ///      widens the assembled intervals. The one lemma-based piece is the compounded fixed base
    ///      (accruedCompound, honored exactly as the enumeration does — for either rate type),
    ///      bounded at the extreme folded rates — accruedFixedLeg is
    ///      monotone in rate on every branch in real arithmetic — where floor rounding can perturb
    ///      monotonicity; an explicit pad (CERT_COMPOUND_SLACK_*) sized to the exponential error
    ///      envelope carries the containment argument for that family on its own.
    ///      Cost: ≤6 deriveRateFromIndex evaluations (the enumeration's hoisted count, 6 only for
    ///      a maturity-straddling box; cheap mulDiv reconstructions for Cumulative/SpotRate, one
    ///      lnWad+expWad pair per index corner for SpotCompound's geometric recon) + ≤4
    ///      compounded-fixed evaluations (vs the enumeration's ≤24, 16 non-straddling; never fires
    ///      for SpotRate/SpotCompound — no compounded quotes, E613; the kink corner's clamped
    ///      elapsed equals the tLo corner's, so the fixed family's corner set is unchanged) and
    ///      linear assembly — no full corner-enumeration loops.
    ///      Scope: meaningful only on the narrow-band netting-eligible gate path (all three
    ///      conventions; Spot indices may FALL below entry — containment does not lean on index
    ///      monotonicity, only on evaluating the enumeration's own corners); callers gate
    ///      accordingly. `ok=false`
    ///      (fall back to enumeration) when the folded-rate floor nears the compound branch seam,
    ///      where cross-branch rate monotonicity is not established — unreachable for narrow-band
    ///      boxes with sane fees.
    ///      Differential-fuzzed against the enumeration in CalmCertificate.t.sol over BOTH
    ///      path-consistent and unconstrained boxes (value boxes are widen-only, so stale boxes
    ///      reachable after removals need no path consistency); organic fire-rate in CalmCertificateProbe.
    function certDualRanges(DualCornerParams memory p)
        internal
        pure
        returns (bool ok, int256 accLo, int256 accHi, int256 fairLo, int256 fairHi)
    {
        CertState memory s;
        (, s.eLo) = _elapsedAt(p, p.tHi);
        (, s.eHi) = _elapsedAt(p, p.tLo);
        if (!_certFixedFamily(p, s)) return (false, 0, 0, 0, 0);
        _certFloatFamily(p, s);
        _certFeeExclusion(p, s);
        ok = true;
        if (p.rateType == Types.RateType.BUY_FIXED) {
            accLo = s.faLo - s.flaHi;
            accHi = s.faHi - s.flaLo;
            fairLo = s.ffLo - s.flfHi - s.feHi;
            fairHi = s.ffHi - s.flfLo - s.feLo;
        } else {
            accLo = s.flaLo - s.faHi;
            accHi = s.flaHi - s.faLo;
            fairLo = s.flfLo - s.ffHi - s.feHi;
            fairHi = s.flfHi - s.ffLo - s.feLo;
        }
    }

    /// @dev The single-profile avgEntryIndex reconstruction for one index corner — MUST mirror the
    ///      monolith's convention-matched mean bit-for-bit (the byte-identity chain: monolith ↔
    ///      corner enumeration ↔ certificate all reconstruct through THIS one helper).
    ///      Cumulative: the harmonic mulDiv roundtrip the monolith reads back from the stored
    ///      inverse moment — the double floor is load-bearing (it is biased ≥ idx generically).
    ///      SpotRate: the arithmetic identity — the monolith computes (n·idx)/n == idx exactly, so
    ///      the corner index passes through unchanged.
    ///      SpotCompound: the geometric roundtrip through the SAME lnIndexMoment/_geoMeanIndex pair
    ///      the maintenance sites and monolith use; the single-profile mean (n·L)/n is exact for
    ///      either sign, so the corner reconstructs the monolith's exp/ln value bit-for-bit. A
    ///      profile whose harmonic contribution floors to 0 (n == 0, or dust notional at an
    ///      extreme index — E728 makes both unreachable for stored members) degrades to a dropped
    ///      float leg exactly like the monolith's absent-moment guard, keeping the function total
    ///      (never reaches _geoMeanIndex's n > 0 precondition) and the mirror bit-exact.
    function _reconAvgIdx(uint256 n, uint256 idx, Types.RateConvention convention) private pure returns (uint256) {
        if (convention == Types.RateConvention.SpotRate) return idx;
        if (convention == Types.RateConvention.SpotCompoundRate) {
            if (idx == 0 || Math.mulDiv(n, INITIAL_INDEX, idx) == 0) return 0;
            return _geoMeanIndex(lnIndexMoment(n, idx), n);
        }
        uint256 wInv = idx == 0 ? 0 : Math.mulDiv(n, INITIAL_INDEX, idx);
        return wInv > 0 ? Math.mulDiv(n, INITIAL_INDEX, wInv) : 0;
    }

    /// @dev Two-sided escape cover for the corner-set lemma's excluded regime — a negative base
    ///      floor on the compound accrued leg. The fold argument is the base-rate box itself
    ///      (fees ride the separate merged fee box — see Utils.lpRateOf), and compound accrual is
    ///      Cumulative-BUY_FIXED-only (Utils.compoundedAccrualBasis) where E512 bars negative
    ///      member bases — so the regime is synthetic-only, exercised defensively. Two escape
    ///      channels, one quadratic term each (growth units: y = rate·term/YEAR):
    ///        - rate-axis bump (concave in the folded rate where it crosses zero): keyed to the
    ///          box SPAN, ≤ notional·ln(1+ySpan)²/8;
    ///        - entry-time dip (convex-plus-linear in entry time at a negative base): keyed to
    ///          the floor MAGNITUDE, ≤ notional·ln(1+yLo)²/8 — present even for a degenerate
    ///          (zero-span) all-negative box, so a span-only cover cannot dominate it.
    ///      Both bounded via ln(1+y)² ≤ 2·y² (valid through |y| ≤ 1/2, the seam-bail region
    ///      below), giving notional·(ySpan² + yLo²)/4 ceil-composed so the integer cover
    ///      dominates the real-arithmetic bound; 0 whenever the folded floor is non-negative —
    ///      the entire E512-clean regime pays nothing. Applied symmetrically at every
    ///      accrued-range assembly site (enumeration, single-mark reference, certificate fixed
    ///      family), so the danger gate and the composed bracket consume covered ranges on both
    ///      routes. LIMIT: ln(1+y)² ≤ 2y² holds only through |y| ≤ 1/2 — the bound under-covers
    ///      from yLo ≈ 0.53, long before the compound seam (1 + y → 0) at −YEAR/term. The
    ///      certificate fixed family bails at exactly yLo ≥ 1/2 (_certFixedFamily); the
    ///      enumeration applies the cover unconditionally and relies on E512 barring any member
    ///      base at or beyond −½·YEAR/term (≤ −200% at a 90-day term), so no production box can
    ///      reach the under-covered region. Synthetic containment claims stop at |y| ≤ 1/2.
    ///      Derivation: scripts/verify_entry_time_monotonicity.py; containment:
    ///      BucketCornerRange.testFuzz_negativeSyntheticBase_escapeBounded; dip witness (raw
    ///      corner values, uncovered): BucketCornerPremise.
    function _negFoldEscapeCover(uint256 notional, int256 foldLo, int256 foldHi, uint32 swapTerm)
        private
        pure
        returns (int256)
    {
        if (foldLo >= 0) return 0;
        uint256 ySpan = Math.mulDiv(uint256(foldHi - foldLo), swapTerm, SECONDS_IN_YEAR, Math.Rounding.Ceil);
        uint256 yLo = Math.mulDiv(uint256(-foldLo), swapTerm, SECONDS_IN_YEAR, Math.Rounding.Ceil);
        uint256 q = Math.mulDiv(ySpan, ySpan, WAD, Math.Rounding.Ceil)
            + Math.mulDiv(yLo, yLo, WAD, Math.Rounding.Ceil);
        return safeCast(Math.mulDiv(notional, q, 4 * WAD, Math.Rounding.Ceil));
    }

    /// @dev Unclamped and swapTerm-clamped elapsed for one entry-time corner — the ONE definition
    ///      shared by every certificate family, matching _dualPnlRanges' derivation exactly.
    function _elapsedAt(DualCornerParams memory p, uint256 entryTime)
        private
        pure
        returns (uint256 totEl, uint256 el)
    {
        totEl = p.currentTime > entryTime ? p.currentTime - entryTime : 0;
        el = totEl > p.swapTerm ? p.swapTerm : totEl;
    }

    /// @dev Entry-time evaluation set for one box: {tLo, tHi}, plus the maturity-kink point
    ///      tK = currentTime − swapTerm when the box straddles it (tLo < tK < tHi) — the ONE
    ///      definition shared by both corner enumerations and the certificate families (the
    ///      byte-identity chain extends through this helper, like _elapsedAt/_reconAvgIdx).
    ///      Lemma: corner PnL is monotone in entryTime on each side of tK — the elapsed clamp
    ///      (el = min(now − t, term)) is the only entry-time nonlinearity, so evaluating both
    ///      box corners plus tK brackets the value over the whole box. The other clamp
    ///      boundaries need no extra points: elapsed == 0 cannot be interior (tHi ≤ currentTime),
    ///      and remaining == 0 and the compound branch's elapsed ≥ term seam ARE tK.
    ///      Preconditions: (1) — held by every in-contract caller — the compound accrued base
    ///      is only combined with ACCRUED marks; the fair mark recomputes its accrued base
    ///      straight-line (see _dualPnlRanges), because a fair-mark compound-base combination (convex
    ///      accrued + linear remaining) would have an interior minimum on the ACTIVE side that
    ///      this set does not bracket. (2) The compound base rate is non-negative — a negative
    ///      base plus a positive fee slice is convex-plus-linear in entry time and can dip below
    ///      the corner bracket by up to notional*ln(1+y)^2/8 (y = baseRate*term/YEAR), centered
    ///      where the folded rate ~ 0. Member-level this is enforced: E512 reverts a negative
    ///      baseRate at buySwap on Cumulative BUY_FIXED — the only combination that compounds.
    ///      The residual — synthetic box corners (a min-rate member's folded rate paired with a
    ///      max-fee member's fees), whose reconstructed base goes negative only when within-bucket
    ///      fee dispersion exceeds the smallest member base rate — is COVERED: every accrued-range
    ///      assembly site widens both bounds by _negFoldEscapeCover, which dominates the dip/bump
    ///      quadratically and is 0 outside the crossing regime.
    ///      Mechanized derivation of the lemma: scripts/verify_entry_time_monotonicity.py;
    ///      integer-semantics guard: test-foundry/BucketCornerPremise.t.sol.
    ///      tK is appended LAST so non-straddling boxes iterate byte-identically to the 2-corner set.
    function _entryTimeCorners(uint256 tLo, uint256 tHi, uint256 currentTime, uint32 swapTerm)
        private
        pure
        returns (uint256[3] memory ts, uint256 nt)
    {
        ts[0] = tLo;
        nt = 1;
        if (tHi != tLo) {
            ts[1] = tHi;
            nt = 2;
            if (currentTime > swapTerm) {
                uint256 tK = currentTime - swapTerm;
                if (tLo < tK && tK < tHi) {
                    ts[2] = tK;
                    nt = 3;
                }
            }
        }
    }

    /// @dev Fixed-leg family bounds. The rate box is the BASE box (fees ride the separate merged fee box); the straight
    ///      accrued/fair base legs depend only on (base, elapsed) — joint evaluations keep the
    ///      accrued+remaining elapsed cancellation a decoupled form would lose — and the monotone
    ///      linear fee slice is added separately when fees ride this leg (BUY_FIXED; the BUY_FLOATING
    ///      fixed leg is fee-free, mirroring _cornerFixedAccrued). The compounded accrued base is
    ///      bounded at the extreme base rates (calculateCompoundAccruedFixedPayment is monotone in
    ///      rate on every branch) at both elapsed endpoints, plus that same fee slice. Returns false within 2x of the compound branch seam
    ///      (onePlusY < ~WAD/2): past that margin lnWad's sensitivity (d ln/dy = WAD/onePlusY)
    ///      outgrows the slack pad's error budget, and at the seam itself cross-branch rate
    ///      monotonicity is not established — the enumeration handles both exactly.
    ///      This family needs NO maturity-kink corner (_entryTimeCorners): it depends only on
    ///      clamped elapsed {eLo, eHi}, and a straddling box's kink corner clamps to elapsed ==
    ///      swapTerm == eHi (the tLo corner's clamped elapsed) — bitwise-coincident with an
    ///      evaluation already performed here, so containment of the enumeration's third corner
    ///      is inherited.
    function _certFixedFamily(DualCornerParams memory p, CertState memory s) private pure returns (bool) {
        s.faLo = type(int256).max;
        s.faHi = type(int256).min;
        s.ffLo = type(int256).max;
        s.ffHi = type(int256).min;
        bool compound = p.accruedCompound;
        bool feesOnFixed = p.rateType == Types.RateType.BUY_FIXED;
        int256[2] memory rr = [p.rLo, p.rHi];
        uint256[2] memory ee = [s.eLo, s.eHi];
        uint256 na = p.rLo == p.rHi ? 1 : 2;
        uint256 ng = s.eLo == s.eHi ? 1 : 2;
        // The rate box is the BASE box now; fees ride the fixed leg on BUY_FIXED (carried as the ONE
        // merged fee box). The straight-line accrued and fair legs are monotone in the fee sum, so
        // the low family edge takes fLo and the high edge fHi. Evaluate through the SAME helpers the
        // enumeration uses at those extreme fee corners — the family then matches the enumeration's
        // floored per-corner values bit-for-bit (calculateSwapPayment floors base and fee separately,
        // so re-adding a standalone fee slice would drop up to a wei below the enumeration and break
        // the superset; folding through the helper avoids that). BUY_FLOATING passes fees the helper
        // zeroes anyway.
        // Fee edges as a memory pair rather than two stack scalars — via-IR's stack allocator sits
        // at its limit in this body, and the array trades two always-live slots for indexed loads.
        uint256[2] memory ff = [feesOnFixed ? p.fLo : 0, feesOnFixed ? p.fHi : 0];
        for (uint256 a = 0; a < na; a++) {
            for (uint256 g = 0; g < ng; g++) {
                if (!compound) {
                    int256 accLo = _cornerFixedAccrued(p.notional, rr[a], ff[0], ee[g], p.swapTerm, p.rateType, false);
                    int256 accHi = _cornerFixedAccrued(p.notional, rr[a], ff[1], ee[g], p.swapTerm, p.rateType, false);
                    if (accLo < s.faLo) s.faLo = accLo;
                    if (accHi > s.faHi) s.faHi = accHi;
                }
                uint256 rem = p.swapTerm - ee[g];
                int256 fairLo = _cornerFixedAccrued(p.notional, rr[a], ff[0], ee[g], p.swapTerm, p.rateType, false)
                    + _cornerFixedRemaining(p.notional, rr[a], ff[0], rem, p.rateType);
                int256 fairHi = _cornerFixedAccrued(p.notional, rr[a], ff[1], ee[g], p.swapTerm, p.rateType, false)
                    + _cornerFixedRemaining(p.notional, rr[a], ff[1], rem, p.rateType);
                if (fairLo < s.ffLo) s.ffLo = fairLo;
                if (fairHi > s.ffHi) s.ffHi = fairHi;
            }
        }
        if (compound) {
            // The fold argument is the base box directly (fees ride the separate merged fee box).
            int256 foldLo = p.rLo;
            int256 foldHi = p.rHi;
            if (foldLo < 0 && uint256(-foldLo) * 2 >= Math.mulDiv(WAD, SECONDS_IN_YEAR, p.swapTerm)) {
                return false; // seam bail with 2x margin — see _negFoldEscapeCover's LIMIT note
            }
            int256[2] memory folds = [foldLo, foldHi];
            uint256 nfold = foldLo == foldHi ? 1 : 2;
            int256 cLo = type(int256).max;
            int256 cHi = type(int256).min;
            for (uint256 a = 0; a < nfold; a++) {
                for (uint256 g = 0; g < ng; g++) {
                    int256 v = accruedFixedLeg(p.notional, folds[a], 0, 0, ee[g], p.swapTerm, true);
                    if (v < cLo) cLo = v;
                    if (v > cHi) cHi = v;
                }
            }
            // accruedFixedLeg is monotone in the folded rate and in elapsed on every branch only in
            // real arithmetic: floor rounding can lift an interior fold above the endpoint
            // evaluations. Pad both compound bounds by the dominating slack (see the
            // CERT_COMPOUND_SLACK_* doc): the error scales with n·e^x == notional + |payment|, so
            // sizing off (notional + the larger bound magnitude) tracks the exponential
            // amplification at any legal (rate, term, notional). The pad plus the negative-fold
            // escape cover (mirroring the enumeration's — preserves certificate ⊇ enumeration)
            // carry the containment argument for this family — they are NOT backstopped by
            // nettingMargin, which pads netted values after the gate and cannot repair a
            // wrongly-admitted gate pass.
            uint256 mLo = abs(cLo);
            uint256 mHi = abs(cHi);
            int256 slack = safeCast(
                CERT_COMPOUND_SLACK_FLOOR
                    + Math.mulDiv(p.notional + (mHi > mLo ? mHi : mLo), CERT_COMPOUND_SLACK_COEFF, WAD)
            ) + _negFoldEscapeCover(p.notional, foldLo, foldHi, p.swapTerm);
            s.faLo = cLo - slack
                + (feesOnFixed ? calculateSwapPayment(p.notional, int256(0), s.eLo, p.fLo, 0) : int256(0));
            s.faHi = cHi + slack
                + (feesOnFixed ? calculateSwapPayment(p.notional, int256(0), s.eHi, p.fHi, 0) : int256(0));
        }
        return true;
    }

    /// @dev Floating-leg family bounds: the enumeration's OWN per-corner float values, evaluated with
    ///      the same helpers at the family's full (index, entryTime[, fee]) corner set — so
    ///      the intervals contain every enumerated corner bit-for-bit, with no monotonicity lemma.
    ///      Joint evaluation is essential, not a convenience: the accrued Cumulative payment
    ///      n·rate·elapsed/YEAR = n·(oracleIndex/idx − 1) is set by the entry-index RATIO (elapsed
    ///      cancels), while the remaining leg length is set by the entry-TIME corner, so the fair mark
    ///      pairs a full-ratio accrued payment with the longest remaining leg — a combination any
    ///      decoupled rate-interval × elapsed-interval box drops (by the window-width fraction at wide
    ///      boxes, and entirely when a same-block member zero-guards the short-elapsed derivation).
    ///      The Cumulative cross-term rides inside _cornerFloatRemaining per corner, exactly as in the
    ///      enumeration. Fees ride this family only on BUY_FLOATING.
    function _certFloatFamily(DualCornerParams memory p, CertState memory s) private pure {
        s.flaLo = type(int256).max;
        s.flaHi = type(int256).min;
        s.flfLo = type(int256).max;
        s.flfHi = type(int256).min;
        bool fees = p.rateType == Types.RateType.BUY_FLOATING;
        uint256[2] memory aa;
        aa[0] = _reconAvgIdx(p.notional, p.iLo, p.convention);
        aa[1] = _reconAvgIdx(p.notional, p.iHi, p.convention);
        // Degenerate box dimensions collapse to one corner (bitwise-identical duplicates otherwise),
        // mirroring the enumeration's nX collapse — including its maturity-kink third entry-time
        // corner (this family is the one where the kink evaluation (totEl, el) = (term, term) is a
        // genuinely new value; see _entryTimeCorners).
        (uint256[3] memory tt, uint256 ng) = _entryTimeCorners(p.tLo, p.tHi, p.currentTime, p.swapTerm);
        uint256 nb = p.iLo == p.iHi ? 1 : 2;
        // Fee corners precomputed as a memory pair (zeroed off the fee-bearing rate type) and the
        // remaining-leg length hoisted per entry-time corner: via-IR's stack allocator sits at its
        // limit in this body, and inner-loop ternaries/subtractions push it over.
        uint256[2] memory fe = [fees ? p.fLo : 0, fees ? p.fHi : 0];
        uint256 nc = fees && p.fLo != p.fHi ? 2 : 1;
        for (uint256 g = 0; g < ng; g++) {
            (uint256 totEl, uint256 el) = _elapsedAt(p, tt[g]);
            uint256 rem = p.swapTerm - el;
            for (uint256 b = 0; b < nb; b++) {
                int256 rate = (totEl > 0 && aa[b] > 0)
                    ? deriveRateFromIndex(aa[b], p.oracleIndex, totEl, p.convention)
                    : int256(0);
                for (uint256 c = 0; c < nc; c++) {
                    int256 acc = _cornerFloatAccrued(p.notional, rate, fe[c], el, p.rateType);
                    if (acc < s.flaLo) s.flaLo = acc;
                    if (acc > s.flaHi) s.flaHi = acc;
                    int256 fair = acc
                        + _cornerFloatRemaining(
                            p.notional, aa[b], fe[c], rem, p.rateType, p.fairProjectedRate, p.oracleIndex, p.convention
                        );
                    if (fair < s.flfLo) s.flfLo = fair;
                    if (fair > s.flfHi) s.flfHi = fair;
                }
            }
        }
    }

    /// @dev Fee-exclusion interval over its (fee, entryTime) corners — the same
    ///      _cornerFeeExclusion the enumeration evaluates, consistent within the leg
    ///      (remaining tied to entry time).
    function _certFeeExclusion(DualCornerParams memory p, CertState memory s) private pure {
        s.feLo = type(int256).max;
        s.feHi = type(int256).min;
        uint256[2] memory ff = [p.fLo, p.fHi];
        (uint256[3] memory tt, uint256 ng) = _entryTimeCorners(p.tLo, p.tHi, p.currentTime, p.swapTerm);
        uint256 nc = p.fLo == p.fHi ? 1 : 2;
        for (uint256 c = 0; c < nc; c++) {
            for (uint256 g = 0; g < ng; g++) {
                (, uint256 el) = _elapsedAt(p, tt[g]);
                int256 v = _cornerFeeExclusion(
                    p.notional, ff[c], tt[g], p.swapTerm - el, p.swapTerm, p.currentTime
                );
                if (v < s.feLo) s.feLo = v;
                if (v > s.feHi) s.feHi = v;
            }
        }
    }

    /// @dev The corner enumeration for both marks — see calculateBucketPnLDualRange. Writes the uncapped
    ///      PnL ranges and the coupled gain overshoots into `r` (struct-out keeps the corner-loop locals
    ///      off the caller's stack); the caller folds in the box-min caps separately.
    function _dualPnlRanges(DualCornerParams memory p, DualResult memory r) private pure {
        int256 accruedLo = type(int256).max;
        int256 accruedHi = type(int256).min;
        int256 fairLo = type(int256).max;
        int256 fairHi = type(int256).min;
        uint256 n = p.notional;
        bool isFixed = p.rateType == Types.RateType.BUY_FIXED;

        // Per-(rate-point, fee-corner) PnL maxima for the coupled overshoot — folded against each
        // point's own cap AFTER the loop, behind the box-min screen (see below). FLAT
        // [c<<2 | a] layout (fee-corner major), merged once per (g, c, a) from scalar
        // accumulators (never inside the (b) loop): 2D array indexing in the innermost loop is a
        // six-figure per-withdraw cost at the occupancy ceiling (gas budget suites). No sentinel
        // initialization: g == 0 is every slot's first touch and assigns directly.
        int256[8] memory maxAccCd;
        int256[8] memory maxFairCd;

        (int256[4] memory ra, uint256 nr, uint256 nA) = _rateEvalPoints(p.rLo, p.rHi);
        uint256[2] memory fs = [p.fLo, p.fHi];
        (uint256[3] memory ts, uint256 nt) = _entryTimeCorners(p.tLo, p.tHi, p.currentTime, p.swapTerm);

        uint256 ni = p.iLo == p.iHi ? 1 : 2;
        uint256 nf = p.fLo == p.fHi ? 1 : 2;

        uint256[2] memory avgIdx;
        {
            uint256[2] memory ixs = [p.iLo, p.iHi];
            for (uint256 b = 0; b < ni; b++) {
                avgIdx[b] = _reconAvgIdx(n, ixs[b], p.convention);
            }
        }

        for (uint256 g = 0; g < nt; g++) {
            uint256 entryTime = ts[g];
            uint256 timeElapsed = p.currentTime > entryTime ? p.currentTime - entryTime : 0;
            uint256 totalElapsed = timeElapsed;
            if (timeElapsed > p.swapTerm) timeElapsed = p.swapTerm;
            uint256 timeRemaining = p.swapTerm > timeElapsed ? p.swapTerm - timeElapsed : 0; // fair mark only

            // Accrued floating rate per index corner — the deriveRateFromIndex exp/ln, the only
            // expensive term in the enumeration — depends solely on (index, entryTime), so it is
            // hoisted here: ≤ ni·nt ≤ 6 evaluations (6 only for a maturity-straddling box)
            // regardless of corner count. This is what keeps the full enumeration affordable
            // (BucketBoundsLib.MAX_CORNERS). Guard and arguments match the monolith's
            // accrued-floating derivation exactly.
            int256[2] memory accRates;
            for (uint256 b = 0; b < ni; b++) {
                accRates[b] = (totalElapsed > 0 && avgIdx[b] > 0)
                    ? deriveRateFromIndex(avgIdx[b], p.oracleIndex, totalElapsed, p.convention)
                    : int256(0);
            }

            // Exactly one leg family carries the fees (fees ride the floating leg on BUY_FLOATING,
            // the fixed leg on BUY_FIXED), so the OTHER family is invariant across the fee
            // corners: hoist it out of the (c) loop, passing zero fees — identical values, the
            // helpers zero the fee args for that rate type anyway. The fee-bearing family stays
            // per-(c) below.
            bool feesOnFloating = p.rateType == Types.RateType.BUY_FLOATING;
            int256[2] memory floatAccG;
            int256[2] memory floatFairG;
            if (!feesOnFloating) {
                for (uint256 b = 0; b < ni; b++) {
                    int256 accFloat = _cornerFloatAccrued(n, accRates[b], 0, timeElapsed, p.rateType);
                    floatAccG[b] = accFloat;
                    floatFairG[b] = accFloat
                        + _cornerFloatRemaining(n, avgIdx[b], 0, timeRemaining, p.rateType, p.fairProjectedRate, p.oracleIndex, p.convention);
                }
            }
            // BUY_FLOATING: the whole fixed leg is fee-free, so it hoists out of the (c) fee loop.
            // BUY_FIXED: the fixed leg carries the fee slice (base-rate bands; fees ride the fixed leg),
            // so BOTH its accrued and remaining parts are fee-bearing and are computed per (c) below.
            // Rate loops run the FULL evaluation set (a < nA): injected kink points are ordinary
            // extra evaluations of the same helpers, feeding the overshoot tracking only.
            int256[4] memory fixedAccG;
            int256[4] memory fixedFairG;
            int256[4] memory fixedRemBaseG; // BUY_FIXED: base remaining leg, fee-free, hoisted out of (c)
            if (feesOnFloating) {
                for (uint256 a = 0; a < nA; a++) {
                    int256 accFixed = _cornerFixedAccrued(n, ra[a], 0, timeElapsed, p.swapTerm, p.rateType, p.accruedCompound);
                    fixedAccG[a] = accFixed;
                    int256 fairAccFixed = p.accruedCompound
                        ? _cornerFixedAccrued(n, ra[a], 0, timeElapsed, p.swapTerm, p.rateType, false)
                        : accFixed;
                    fixedFairG[a] = fairAccFixed + _cornerFixedRemaining(n, ra[a], 0, timeRemaining, p.rateType);
                }
            } else {
                // The base part of the remaining fixed leg is fee-free — hoist it. calculateSwapPayment
                // floors base and fee separately, so base-hoist + per-(c) fee slice is bit-identical to
                // the fused _cornerFixedRemaining. The accrued fixed leg still folds base+fee into one rate
                // (matching settlement) so it stays fee-dependent inside the loop.
                for (uint256 a = 0; a < nA; a++) {
                    fixedRemBaseG[a] = calculateSwapPayment(n, ra[a], timeRemaining, 0, 0);
                }
            }

            for (uint256 c = 0; c < nf; c++) {
                // Explicit scope: the per-fee-corner locals (exclusion + leg arrays) release their
                // stack/memory slots each iteration, exactly as before the premium loop's removal.
                {
                    int256 fairExcl = _cornerFeeExclusion(n, fs[c], entryTime, timeRemaining, p.swapTerm, p.currentTime);

                    // Fixed leg per rate point: accrued basis (shared) + fair-only remaining.
                    // Fee-invariant on BUY_FLOATING (hoisted above); fee-bearing on BUY_FIXED.
                    int256[4] memory fixedAccArr; // accrued mark
                    int256[4] memory fixedFairArr; // fair mark
                    if (feesOnFloating) {
                        fixedAccArr = fixedAccG;
                        fixedFairArr = fixedFairG;
                    } else {
                        int256 remFee = calculateSwapPayment(n, int256(0), timeRemaining, fs[c], 0);
                        for (uint256 a = 0; a < nA; a++) {
                            int256 accFixed = _cornerFixedAccrued(n, ra[a], fs[c], timeElapsed, p.swapTerm, p.rateType, p.accruedCompound);
                            fixedAccArr[a] = accFixed;
                            int256 fairAccFixed = p.accruedCompound
                                ? _cornerFixedAccrued(n, ra[a], fs[c], timeElapsed, p.swapTerm, p.rateType, false)
                                : accFixed;
                            // remaining = hoisted base + fee slice (bit-identical to _cornerFixedRemaining).
                            fixedFairArr[a] = fairAccFixed + fixedRemBaseG[a] + remFee;
                        }
                    }

                    // Floating leg per index corner: accrued (shared, hoisted rate) + fair remaining.
                    // Fee-invariant on BUY_FIXED (hoisted above); fee-bearing on BUY_FLOATING.
                    int256[2] memory floatAccArr;
                    int256[2] memory floatFairArr;
                    if (!feesOnFloating) {
                        floatAccArr = floatAccG;
                        floatFairArr = floatFairG;
                    } else {
                        for (uint256 b = 0; b < ni; b++) {
                            int256 accFloat = _cornerFloatAccrued(n, accRates[b], fs[c], timeElapsed, p.rateType);
                            floatAccArr[b] = accFloat;
                            floatFairArr[b] = accFloat
                                + _cornerFloatRemaining(n, avgIdx[b], fs[c], timeRemaining, p.rateType, p.fairProjectedRate, p.oracleIndex, p.convention);
                        }
                    }

                    // Per-corner maxima accumulate in SCALARS across the (b) loop — the rate
                    // corners are UNROLLED (a = 0 / a = 1) so the hot loop indexes the leg arrays
                    // at constant offsets and pays no extra compares for the overshoot — and merge
                    // into the flat arrays once per (g, c, a), never inside the (b) loop.
                    // Injected kink points (a >= nr; only when the box straddles ±MIN_RATE —
                    // reachable in the low band only: Spot band 0 spans negatives through +1.5%
                    // and Cumulative band 0 admits rates below MIN_RATE) are priced in a separate
                    // trailing loop to keep the corner path lean; they feed the overshoot tracking
                    // exclusively, so the published lo/hi keep the original corner set
                    // bit-identically.
                    int256 cdAcc0 = type(int256).min;
                    int256 cdFair0 = type(int256).min;
                    int256 cdAcc1 = type(int256).min;
                    int256 cdFair1 = type(int256).min;
                    for (uint256 b = 0; b < ni; b++) {
                        int256 accPnl = isFixed ? fixedAccArr[0] - floatAccArr[b] : floatAccArr[b] - fixedAccArr[0];
                        if (accPnl < accruedLo) accruedLo = accPnl;
                        if (accPnl > accruedHi) accruedHi = accPnl;
                        if (accPnl > cdAcc0) cdAcc0 = accPnl;

                        int256 fairPnl = (isFixed ? fixedFairArr[0] - floatFairArr[b] : floatFairArr[b] - fixedFairArr[0]) - fairExcl;
                        if (fairPnl < fairLo) fairLo = fairPnl;
                        if (fairPnl > fairHi) fairHi = fairPnl;
                        if (fairPnl > cdFair0) cdFair0 = fairPnl;

                        if (nr == 2) {
                            accPnl = isFixed ? fixedAccArr[1] - floatAccArr[b] : floatAccArr[b] - fixedAccArr[1];
                            if (accPnl < accruedLo) accruedLo = accPnl;
                            if (accPnl > accruedHi) accruedHi = accPnl;
                            if (accPnl > cdAcc1) cdAcc1 = accPnl;

                            fairPnl = (isFixed ? fixedFairArr[1] - floatFairArr[b] : floatFairArr[b] - fixedFairArr[1]) - fairExcl;
                            if (fairPnl < fairLo) fairLo = fairPnl;
                            if (fairPnl > fairHi) fairHi = fairPnl;
                            if (fairPnl > cdFair1) cdFair1 = fairPnl;
                        }
                    }
                    uint256 ixB = c << 2; // fee-corner major, rate-point minor
                    if (g == 0) {
                        maxAccCd[ixB] = cdAcc0;
                        maxFairCd[ixB] = cdFair0;
                        if (nr == 2) {
                            maxAccCd[ixB | 1] = cdAcc1;
                            maxFairCd[ixB | 1] = cdFair1;
                        }
                    } else {
                        if (cdAcc0 > maxAccCd[ixB]) maxAccCd[ixB] = cdAcc0;
                        if (cdFair0 > maxFairCd[ixB]) maxFairCd[ixB] = cdFair0;
                        if (nr == 2) {
                            if (cdAcc1 > maxAccCd[ixB | 1]) maxAccCd[ixB | 1] = cdAcc1;
                            if (cdFair1 > maxFairCd[ixB | 1]) maxFairCd[ixB | 1] = cdFair1;
                        }
                    }
                    for (uint256 a = nr; a < nA; a++) {
                        int256 mAcc = type(int256).min;
                        int256 mFair = type(int256).min;
                        for (uint256 b = 0; b < ni; b++) {
                            int256 accPnl = isFixed ? fixedAccArr[a] - floatAccArr[b] : floatAccArr[b] - fixedAccArr[a];
                            if (accPnl > mAcc) mAcc = accPnl;
                            int256 fairPnl = (isFixed ? fixedFairArr[a] - floatFairArr[b] : floatFairArr[b] - fixedFairArr[a]) - fairExcl;
                            if (fairPnl > mFair) mFair = fairPnl;
                        }
                        uint256 ix = ixB | a;
                        if (g == 0) {
                            maxAccCd[ix] = mAcc;
                            maxFairCd[ix] = mFair;
                        } else {
                            if (mAcc > maxAccCd[ix]) maxAccCd[ix] = mAcc;
                            if (mFair > maxFairCd[ix]) maxFairCd[ix] = mFair;
                        }
                    }
                }
            }
        }

        // Accrued mark only: the fair mark recomputes its accrued base straight-line, so the
        // compound escape regime never reaches it (_entryTimeCorners precondition (1)).
        int256 cover;
        if (p.accruedCompound) {
            // rLo/rHi is the base-rate box (fees ride the separate merged fee box — see Utils.lpRateOf).
            cover = _negFoldEscapeCover(n, p.rLo, p.rHi, p.swapTerm);
            if (cover != 0) {
                accruedLo -= cover;
                accruedHi += cover;
            }
        }

        r.accruedLo = accruedLo;
        r.accruedHi = accruedHi;
        r.fairLo = fairLo;
        r.fairHi = fairHi;

        // Coupled-overshoot screen, PER MARK. PRECONDITION: the caller populated r.capBuyerMin
        // before this call (see calculateBucketPnLDualRange / priceBucketForPool). Every
        // evaluation point's cap dominates the box-min cap (calculateBuyerCollateral is monotone
        // in |rate| and the fee sum, ceil-preserved in integers) and every evaluation point's PnL
        // is bounded by the mark's corner hi (straight-line legs are linear in rate; the compound
        // accrued leg is rate-monotone, and accruedHi is already cover-widened for its
        // negative-fold interior excursions) — so hi <= capMin forces a zero exact overshoot with
        // no fold and no pads. This spares calm bracket-priced buckets (the open-cap bands
        // especially, which never net) the fold's cost entirely; only marks where a bind
        // is genuinely in question pay for the per-point cap fold. The per-mark gate also keeps
        // the dual/single differential exact: the single-mark twin screens each mark on its own
        // hi, and the fold's pads would otherwise leak into a mark whose own screen passed.
        int256 capMin = safeCast(r.capBuyerMin);
        if (accruedHi > capMin || fairHi > capMin) {
            RateFold memory q = RateFold({
                notional: n,
                ra: ra,
                nr: nr,
                nA: nA,
                fs: fs,
                nf: nf,
                dLo: p.dLo,
                swapTerm: p.swapTerm,
                leverageMultiplier: p.leverageMultiplier,
                rLo: p.rLo,
                rHi: p.rHi
            });
            if (accruedHi > capMin) r.accGainOvershoot = _foldOvershoot(q, maxAccCd, p.accruedCompound, cover);
            if (fairHi > capMin) r.fairGainOvershoot = _foldOvershoot(q, maxFairCd, false, 0);
        }
        // else: both overshoots stay at their zero default.
    }

    /// @dev |base| range over the signed lpRate box (abs is not monotone across zero — handled exactly).
    ///      The ONE shared abs-range primitive for the caps and the coupled per-fee-corner overshoot
    ///      (_dualPnlRanges) — byte-identical to BucketBoundsLib._absRange.
    function _baseAbsRange(int256 bLo, int256 bHi) private pure returns (uint256 absLo, uint256 absHi) {
        uint256 aAbs = bLo < 0 ? uint256(-bLo) : uint256(bLo);
        uint256 bAbs = bHi < 0 ? uint256(-bHi) : uint256(bHi);
        absHi = aAbs > bAbs ? aAbs : bAbs;
        absLo = (bLo <= 0 && bHi >= 0) ? 0 : (aAbs < bAbs ? aAbs : bAbs);
    }

    /// @dev Rate evaluation set for the coupled overshoot fold: the box corners plus the cap's
    ///      ±MIN_RATE kink points when strictly interior. cap(r) (calculateBuyerCollateral) is
    ///      piecewise-linear in r with kinks ONLY at ±MIN_RATE (effectiveRate's floor — flat
    ///      between them, |r|-linear outside; the |r| kink at 0 sits inside the flat segment), and
    ///      the straight-line PnL legs are linear in r, so gain − cap is linear per segment and
    ///      its box maximum is attained on this set in real arithmetic (_foldOvershoot's pads
    ///      carry the integer and compound-concavity residuals). Corners FIRST (rLo, rHi, then
    ///      injected) so non-straddling boxes — every production band — iterate byte-identically
    ///      to the 2-corner set, and a < nr is exactly the original corner subset.
    function _rateEvalPoints(int256 rLo, int256 rHi)
        private
        pure
        returns (int256[4] memory ra, uint256 nr, uint256 nA)
    {
        ra[0] = rLo;
        ra[1] = rHi;
        nr = rLo == rHi ? 1 : 2;
        nA = nr;
        int256 mr = int256(MIN_RATE);
        if (rLo < -mr && -mr < rHi) ra[nA++] = -mr;
        if (rLo < mr && mr < rHi) ra[nA++] = mr;
    }

    /// @dev Integer-quantization pad for the rate-coupled overshoot fold. The evaluation-set
    ///      argument is real-arithmetic; in integers, calculateBuyerCollateral's double ceil
    ///      quantizes each cap upward by up to ~notional/leverage atoms (the outer mulDiv scales
    ///      the inner ceil's < 1 WAD-unit excess by notional/leverage) and the sign-decomposed
    ///      legs floor by a few wei — so a member's integer (gain − cap) between two evaluation
    ///      points can exceed the interpolated fold value by that much. Uniform across
    ///      (rate, fee) points — added once after the fold's max. The flat +3 covers the
    ///      typical per-leg alignment, not the theoretical worst-case simultaneous stacking of
    ///      every subtracted-leg floor (a few wei beyond); that residual is absorbed by the
    ///      per-member dust the fold's consumers always carry (NETTING_DUST_PER_MEMBER on the
    ///      netted outputs, DUST_PER_MEMBER on the composed lower) — pad plus dust carry
    ///      atom-level soundness together, not the pad alone.
    function _capQuantPad(uint256 notional, uint256 leverageMultiplier) private pure returns (int256) {
        return safeCast(Math.mulDiv(notional, 1, leverageMultiplier, Math.Rounding.Ceil) + 3);
    }

    /// @dev Chord-deviation pad for the rate-coupled accrued fold on the COMPOUND branch with a
    ///      non-negative rate box: the compound accrued leg n·((1+y)^s − 1), s = elapsed/term ∈
    ///      [0, 1], is CONCAVE in the folded rate, so gain − cap can peak at an interior rate the
    ///      evaluation-set fold misses — by at most the chord deviation |f″|·Δy²/8 ≤ n·Δy²/32
    ///      (|f″| = n·s(1−s)·(1+y)^{s−2} ≤ n/4 for y ≥ 0), Δy = rate-box span in growth units.
    ///      Ceil-composed so the integer pad dominates the real bound; quadratically small in the
    ///      (narrow) band width. Derivation mechanized in scripts/verify_rate_axis_coupling.py
    ///      (CI-gated alongside the entry-time lemma's script).
    function _rateFoldConcavityPad(uint256 notional, int256 rLo, int256 rHi, uint32 swapTerm)
        private
        pure
        returns (int256)
    {
        if (rLo >= rHi) return 0;
        uint256 y = Math.mulDiv(uint256(rHi - rLo), swapTerm, SECONDS_IN_YEAR, Math.Rounding.Ceil);
        uint256 ySq = Math.mulDiv(y, y, WAD, Math.Rounding.Ceil);
        return safeCast(Math.mulDiv(notional, ySq, 32 * WAD, Math.Rounding.Ceil));
    }

    /// @dev Everything the per-mark overshoot fold needs besides the mark's own maxima — one
    ///      struct so the fold is a single shared body for BOTH enumerations (_dualPnlRanges and
    ///      calculateBucketPnLCornerRange): the dual/single overshoot identity holds by
    ///      construction, not by testing.
    struct RateFold {
        uint256 notional;
        int256[4] ra; // rate evaluation set (_rateEvalPoints)
        uint256 nr; // box-corner prefix of ra
        uint256 nA; // full evaluation-set length
        uint256[2] fs; // merged fee-axis corners
        uint256 nf;
        // Box-min cap surplus: added to the fee coordinate at the CAP evaluations only (fs also
        // parameterizes the PnL maxima, which the surplus must not touch). A constant shift, so
        // the per-segment linearity of gain − cap and the ±MIN_RATE kink set are unchanged, and
        // every member's true cap still dominates its evaluation-point cap (its own surplus is
        // >= the box min).
        uint256 dLo;
        uint32 swapTerm;
        uint256 leverageMultiplier;
        int256 rLo; // regime split + pads
        int256 rHi;
    }

    /// @dev The per-mark coupled gain-overshoot fold. Each rate evaluation point's per-fee-corner
    ///      PnL max is measured against THAT (rate, fee) point's own cap — coupled across
    ///      both cap dimensions — except on the compound-accrued negative-fold regime
    ///      (compound && rLo < 0, synthetic-only: E512 bars real members), where the compound
    ///      leg's cross-seam rate behavior is underived and the fold BAILS to the box-min-|base|,
    ///      fee-corner-coupled caps over the box corners (rate coupling dropped) plus the escape
    ///      cover: sound-loose, gas-free in production. Both branches add the integer-quantization
    ///      pad (the cap subtraction quantizes identically in either regime); the coupled branch
    ///      additionally adds the concavity pad (compound only — its escape cover is structurally
    ///      0 there: rLo ≥ 0 zeroes _negFoldEscapeCover). Pads/cover fold in PRE-clamp, so a
    ///      deeply negative max still clamps to a zero overshoot.
    function _foldOvershoot(RateFold memory q, int256[8] memory maxCd, bool compound, int256 cover)
        private
        pure
        returns (uint256)
    {
        int256 maxOver = type(int256).min;
        if (!compound || q.rLo >= 0) {
            for (uint256 c = 0; c < q.nf; c++) {
                uint256 ixB = c << 2; // fee-corner major, matching the merge
                for (uint256 a = 0; a < q.nA; a++) {
                    int256 capA = safeCast(
                        calculateBuyerCollateral(
                            q.notional, q.ra[a], q.fs[c] + q.dLo, 0, q.swapTerm, q.leverageMultiplier
                        )
                    );
                    int256 over = maxCd[ixB | a] - capA;
                    if (over > maxOver) maxOver = over;
                }
            }
            maxOver += _capQuantPad(q.notional, q.leverageMultiplier);
            if (compound) maxOver += _rateFoldConcavityPad(q.notional, q.rLo, q.rHi, q.swapTerm);
        } else {
            (uint256 bAbsLo,) = _baseAbsRange(q.rLo, q.rHi);
            for (uint256 c = 0; c < q.nf; c++) {
                int256 capCd = safeCast(
                    calculateBuyerCollateral(
                        q.notional, safeCast(bAbsLo), q.fs[c] + q.dLo, 0, q.swapTerm, q.leverageMultiplier
                    )
                );
                uint256 ixB = c << 2;
                for (uint256 a = 0; a < q.nr; a++) {
                    int256 over = maxCd[ixB | a] - capCd;
                    if (over > maxOver) maxOver = over;
                }
            }
            maxOver += cover + _capQuantPad(q.notional, q.leverageMultiplier);
        }
        return maxOver > 0 ? uint256(maxOver) : 0;
    }

    /// @dev Box-min member collateral caps for the dual range — byte-identical to
    ///      BucketBoundsLib._boxMinCaps via _absRange: the box-minimum |base rate| drives
    ///      capBuyerMin / capPoolMin, the box-maximum |base rate| drives capPoolMax (the liq-slice term).
    ///      capBuyerMin stays fee-corner-fixed at fLo + the box-min cap surplus (restoring the
    ///      pair-level collateral basis — see CornerRangeParams.dLo): it feeds only the box-min
    ///      gates (the calm certificate) — the composition bracket consumes the COUPLED overshoots
    ///      from _dualPnlRanges. Pool caps stay surplus-free: LP backing is sized off this
    ///      market's own rate (calculateLPCollateral at buySwap).
    function _dualBoxMinCaps(
        DualCornerParams memory p
    ) private pure returns (uint256 capBuyerMin, uint256 capPoolMin, uint256 capPoolMax) {
        // The lpRate box IS the base-rate box (fees are carried as the separate merged fee box —
        // see Utils.lpRateOf), so the member base range is read straight off it.
        (uint256 bAbsLo, uint256 bAbsHi) = _baseAbsRange(p.rLo, p.rHi);
        capBuyerMin =
            calculateBuyerCollateral(p.notional, safeCast(bAbsLo), p.fLo + p.dLo, 0, p.swapTerm, p.leverageMultiplier);
        capPoolMin = calculateLPCollateral(p.notional, safeCast(bAbsLo), p.swapTerm, p.leverageMultiplier);
        capPoolMax = calculateLPCollateral(p.notional, safeCast(bAbsHi), p.swapTerm, p.leverageMultiplier);
    }

    /// @dev Fixed leg of one single-profile corner (accrued + remaining). Depends on baseRate/fee/
    ///      entryTime, NOT the entry index. The corner rate box is the BASE rate (lpRate bands on
    ///      baseRate — see Utils.lpRateOf); `fee` is the merged (utilFee + riskPremium) axis and rides
    ///      the fixed leg for BUY_FIXED (applied additively here), the floating leg for BUY_FLOATING
    ///      (zeroed here).
    function _cornerFixedLeg(
        uint256 n,
        int256 baseRate,
        uint256 fee,
        uint256 timeElapsed,
        uint256 timeRemaining,
        uint32 swapTerm,
        Types.RateType rateType,
        bool compoundAccruedBase
    ) private pure returns (int256) {
        return _cornerFixedAccrued(n, baseRate, fee, timeElapsed, swapTerm, rateType, compoundAccruedBase)
            + _cornerFixedRemaining(n, baseRate, fee, timeRemaining, rateType);
    }

    /// @dev Accrued (already-elapsed) portion of the fixed leg; independent of timeRemaining/projection,
    ///      so the dual-range enumeration computes it once and shares it across the accrued and fair marks
    ///      (when their compound flags match). baseRate is the pure base rate; the fee slice is applied
    ///      additively (BUY_FIXED) or on the floating leg (BUY_FLOATING → zeroed here).
    function _cornerFixedAccrued(
        uint256 n,
        int256 baseRate,
        uint256 fee,
        uint256 timeElapsed,
        uint32 swapTerm,
        Types.RateType rateType,
        bool compoundAccruedBase
    ) private pure returns (int256) {
        bool feesOnFloating = rateType == Types.RateType.BUY_FLOATING;
        return accruedFixedLeg(
            n,
            baseRate,
            feesOnFloating ? 0 : fee,
            0, // the fee arg above carries the merged (utilFee + riskPremium) axis
            timeElapsed,
            swapTerm,
            compoundAccruedBase
        );
    }

    /// @dev Remaining (projected) portion of the fixed leg — base priced straight-line over the
    ///      unelapsed interval, plus the fee slice for BUY_FIXED (0 for BUY_FLOATING). The fair mark
    ///      nets the unaccrued fee back out via _cornerFeeExclusion. Zero when timeRemaining == 0.
    function _cornerFixedRemaining(
        uint256 n,
        int256 baseRate,
        uint256 fee,
        uint256 timeRemaining,
        Types.RateType rateType
    ) private pure returns (int256) {
        bool feesOnFloating = rateType == Types.RateType.BUY_FLOATING;
        return calculateSwapPayment(n, baseRate, timeRemaining, feesOnFloating ? 0 : fee, 0);
    }

    /// @dev Floating leg of one single-profile corner (accrued + remaining + cumulative cross-term).
    ///      Depends on entry index / entryTime / (fee on BUY_FLOATING), NOT the fixed rate.
    ///      `accruedFloatingRate` is the (index, entryTime)-corner deriveRateFromIndex result the
    ///      caller hoisted out of the fee loop.
    function _cornerFloatingLeg(
        uint256 n,
        uint256 avgEntryIndex,
        int256 accruedFloatingRate,
        uint256 fee,
        uint256 timeElapsed,
        uint256 timeRemaining,
        Types.RateType rateType,
        int256 projectedRate,
        uint256 oracleIndex,
        Types.RateConvention convention
    ) private pure returns (int256) {
        return _cornerFloatAccrued(n, accruedFloatingRate, fee, timeElapsed, rateType)
            + _cornerFloatRemaining(n, avgEntryIndex, fee, timeRemaining, rateType, projectedRate, oracleIndex, convention);
    }

    /// @dev Accrued (already-elapsed) portion of the floating leg: realized index growth priced over
    ///      the elapsed interval. Independent of the projected remaining rate — the term the accrued and
    ///      fair marks share. The deriveRateFromIndex exp/ln is the caller's hoisted `accruedFloatingRate`
    ///      (per (index, entryTime) corner), leaving only the cheap payment assembly here.
    function _cornerFloatAccrued(
        uint256 n,
        int256 accruedFloatingRate,
        uint256 fee,
        uint256 timeElapsed,
        Types.RateType rateType
    ) private pure returns (int256) {
        bool feesOnFloating = rateType == Types.RateType.BUY_FLOATING;
        return calculateSwapPayment(n, accruedFloatingRate, timeElapsed, feesOnFloating ? fee : 0, 0);
    }

    /// @dev Remaining (projected) portion of the floating leg + the Cumulative realized-growth
    ///      cross-term. Zero when timeRemaining == 0 (accrued-only mark): the projected base is zero and
    ///      cumulativeRemainingCrossTerm of a zero base is zero (mulDiv(0, ...) == 0).
    function _cornerFloatRemaining(
        uint256 n,
        uint256 avgEntryIndex,
        uint256 fee,
        uint256 timeRemaining,
        Types.RateType rateType,
        int256 projectedRate,
        uint256 oracleIndex,
        Types.RateConvention convention
    ) private pure returns (int256) {
        bool feesOnFloating = rateType == Types.RateType.BUY_FLOATING;
        int256 remainingFloatingBase = calculateSwapPayment(n, projectedRate, timeRemaining, 0, 0);
        return calculateSwapPayment(n, projectedRate, timeRemaining, feesOnFloating ? fee : 0, 0)
            + cumulativeRemainingCrossTerm(remainingFloatingBase, avgEntryIndex, oracleIndex, convention);
    }

    /// @dev The unaccrued-fee exclusion for one single-profile corner (the amount SUBTRACTED from PnL
    ///      while timeRemaining > 0). `fee` is the merged (utilFee + riskPremium) axis, so the
    ///      single-profile weighted terms are weightedFees = fee·n, weightedFeeTime = fee·n·entryTime —
    ///      matching the synthetic bucket the monolith reads.
    function _cornerFeeExclusion(
        uint256 n,
        uint256 fee,
        uint256 entryTime,
        uint256 timeRemaining,
        uint32 swapTerm,
        uint256 currentTime
    ) private pure returns (int256) {
        if (timeRemaining == 0) return 0;
        uint256 weightedFees = fee * n;
        if (weightedFees == 0) return 0;
        uint256 divisor = SECONDS_IN_YEAR * WAD;
        uint256 feesAtSwapEndScaled = Math.mulDiv(weightedFees, swapTerm, divisor);
        uint256 feeTimeScaled = (fee * n * entryTime) / divisor;
        uint256 feesAtNowScaled = Math.mulDiv(weightedFees, currentTime, divisor);
        uint256 numeratorScaled = feesAtSwapEndScaled + feeTimeScaled;
        if (numeratorScaled > feesAtNowScaled) {
            return safeCast(numeratorScaled - feesAtNowScaled);
        }
        return 0;
    }

    /**
     * @notice Second-order (Taylor) correction restoring the base-rate/entry-time covariance that the
     *         bucket-average compounded fixed leg drops.
     * @dev The per-swap accrued base rides an exp curve (calculateCompoundAccruedFixedPayment), so
     *      valuing one notional-weighted-average rate at one average elapsed does NOT equal the sum of
     *      the members' compounded accruals: it understates when higher-rate members entered earlier
     *      (accrued longer), overstates when they entered later. This is the compounded twin of the
     *      LINEAR fee-covariance term the fee leg already corrects exactly via weightedFeeTime; the
     *      fixed leg is exp-nonlinear, so one term is not exact but a second-order expansion removes the
     *      dominant (covariance) error and the marginal rate/time curvatures.
     *
     *      Expands g(B,t) = exp(ln(1 + B·term/YEAR)·(now − t)/term) about the notional-weighted means
     *      (baseRateAgg, avgEntryTime) using the bucket's stored second moments:
     *          correction = n·[ ½·g_BB·Var(B) + g_Bt·Cov(B,t) + ½·g_tt·Var(t) ]
     *      Every moment is zero for a homogeneous bucket, so this vanishes on BucketBoundsLib's
     *      single-profile corner valuations — the conservative bounds are unchanged; only the netted
     *      mark (getPoolSharePrice / the adapter's virtual accrued-only price) gains the correction.
     *
     *      Revert-free: an out-of-domain center (onePlusY ≤ 0, exp overflow, X+1 ≤ 0) returns 0, so the
     *      mark degrades to the uncorrected aggregate rather than reverting a view/NAV path — the same
     *      conservative fallback calculateCompoundAccruedFixedPayment itself takes. Caller guarantees
     *      lpNotional > 0 and 0 < elapsed < term.
     * @param baseRateAgg Notional-weighted mean base rate R̄ (WAD, fees excluded) — the value passed to
     *        accruedFixedLeg for the aggregate's base leg.
     * @param avgEntryTime Notional-weighted mean entry time t̄ (seconds).
     * @param elapsed Aggregate elapsed s = now − t̄ (seconds), precondition 0 < s < term.
     * @return Signed correction in swap token decimals (added to the accrued fixed payment).
     */
    function _fixedLegConvexityCorrection(
        Types.Bucket memory bucket,
        int256 baseRateAgg,
        uint256 avgEntryTime,
        uint256 elapsed,
        uint32 term
    ) private pure returns (int256) {
        uint256 n = bucket.lpNotional;

        // Center exponent quantities, mirroring calculateCompoundAccruedFixedPayment at the aggregate.
        int256 onePlusY = WAD_INT + (baseRateAgg * safeCast(term)) / safeCast(SECONDS_IN_YEAR);
        if (onePlusY <= 0) return 0; // straight-line fallback domain — no compounding to correct
        int256 uWad = FixedPointMathLib.lnWad(onePlusY); // u = ln(1 + R̄·term/YEAR)
        int256 xWad = (uWad * safeCast(elapsed)) / safeCast(term); // X = u·s/term (naive growth exponent)
        if (xWad >= MAX_EXP_INPUT_WAD) return 0;
        int256 xPlus1 = xWad + WAD_INT;
        if (xPlus1 <= 0) return 0; // deeply negative base (off the Cumulative BUY_FIXED path)
        uint256 gWad = uint256(FixedPointMathLib.expWad(xWad)); // g = exp(X) > 0

        // u' = (term/YEAR)/(1 + R̄·term/YEAR). onePlusY is WAD-scaled, so u'·WAD = (term/YEAR·WAD)·WAD/onePlusY.
        uint256 tOverYearWad = Math.mulDiv(term, WAD, SECONDS_IN_YEAR);
        uint256 upWad = Math.mulDiv(tOverYearWad, WAD, uint256(onePlusY)); // u'·WAD (positive)
        uint256 sOverTWad = Math.mulDiv(elapsed, WAD, term); // s/term (< WAD)

        // Central second moments. Var(B) in WAD² (rate²), Cov(B,t) in WAD·sec, Var(t) in sec².
        // weightedRateSq = Σ N·baseRate²/WAD ⇒ mean(baseRate²) = weightedRateSq·WAD/n.
        int256 varB = safeCast(Math.mulDiv(bucket.weightedRateSq, WAD, n)) - baseRateAgg * baseRateAgg;
        int256 covBt = bucket.weightedRateTime / safeCast(n) - baseRateAgg * safeCast(avgEntryTime);
        int256 varT = safeCast(bucket.weightedTimeSq / n) - safeCast(avgEntryTime * avgEntryTime);

        // Coefficients (WAD-scaled). g_BB = g·(s/T)·u'²·(s/T − 1) < 0; g_Bt = −g·(u'/T)·(X + 1) < 0;
        // g_tt = g·(u/T)² > 0. Division by term floors tiny per-second factors (negligible for g_tt/g_Bt).
        uint256 up2Wad = Math.mulDiv(upWad, upWad, WAD);
        uint256 gbbMag = Math.mulDiv(Math.mulDiv(gWad, sOverTWad, WAD), up2Wad, WAD);
        int256 gBB = -safeCast(Math.mulDiv(gbbMag, uint256(WAD_INT - safeCast(sOverTWad)), WAD)); // (s/T−1)<0
        uint256 uOverTWad = uint256(abs(uWad)) / term;
        int256 gTT = safeCast(Math.mulDiv(gWad, Math.mulDiv(uOverTWad, uOverTWad, WAD), WAD));
        int256 gBt = -safeCast(Math.mulDiv(Math.mulDiv(gWad, upWad / term, WAD), uint256(xPlus1), WAD));

        // cWad = ½·g_BB·Var(B)/WAD² + g_Bt·Cov(B,t)/WAD + ½·g_tt·Var(t)  (per-unit-notional, WAD).
        int256 cWad =
            _sgnMulDiv(gBB, varB, WAD * WAD * 2) + _sgnMulDiv(gBt, covBt, WAD) + _sgnMulDiv(gTT, varT, 2);

        return _sgnMulDiv(cWad, safeCast(n), WAD); // scale by notional
    }

    /// @notice Conservative one-sided margins for the netted bucket marks' entry-time convexity leaks.
    /// @dev The netted mark drops the entry-time second-order term across the members. Measured
    ///      (NettingIndexResidual), both leaked marks scale with the same base κ·Var(t),
    ///      κ = notional·avgRate²/(WAD²·YEAR²) — QUADRATIC in rate, LINEAR in Var(t) (= O(bucketInterval²)),
    ///      plus a small W-independent linear-in-rate tail that peaks at tiny intervals. Two marks leak:
    ///        - FAIR (remaining-leg) mark: the crossGap/convexity corrections are gated to accruedOnly, so
    ///          the fair mark keeps the RAW residual — the dominant leak (fitted coeff ≈ 1.05 of base).
    ///          `fairMargin` ships at 2× base + linear (~1.9× the measured leak) → subtract from the fair
    ///          BURN floor so the netted point can never over-value it (theft → tax).
    ///        - ACCRUED (mint/anchor) mark: the compound convexity correction is applied, leaving only the
    ///          irregular higher-order tail — ~40× smaller than fair but non-monotone in rate (worst
    ///          observed ~0.19× base) and two-directional. `accruedMargin` ships at 0.5× base + 1/8 linear
    ///          (≥2.6× the worst observed) → ADD to the mint upper and SUBTRACT from the accrued burn lower,
    ///          so netting can neither under-value the mint (LP dilution) nor over-value the accrued burn.
    ///      Both terms are dust below ~1d and grow O(bucketInterval²); the accrued term only breaches dust
    ///      past ~3d, which is exactly the wide-withdraw-bucket regime this unlocks. Applied on all three
    ///      netting conventions: Cumulative's residual is the convexity family above; SpotRate's netting
    ///      is moment-exact on both legs (arithmetic index moment; elapsed-free float payment), leaving
    ///      only rounding — over-covered by the same coefficients (validated in NettingIndexResidual).
    ///      SpotCompound's netting is moment-exact in ln-space; its exp/ln reconstruction adds a
    ///      NOTIONAL-PROPORTIONAL quantization (WAD-log ulps scale with the payment, unlike the
    ///      RAY-quantized unsigned moments), covered by the n-scaled dust term below.
    ///
    ///      DECOUPLED-RATE COVER (absProjRateWad, fairCrossWad): the entry-rate base under-covers
    ///      when the fair projection / realized index growth decouple from the cohort's entry rates
    ///      (rates moved after entry — the bucket keeps its entry band while ρ_proj and the window
    ///      growth are unconstrained). Two fair-leg leak families need decoupled keys:
    ///        - remaining-leg Jensen: scales with ρ_proj²·Var(t), so the FAIR quadratic base is
    ///          keyed to max(entryRate, |ρ_proj|) (the accrued base stays entry-keyed — the accrued
    ///          mark has no projected leg);
    ///        - growth cross-term: N·ρ_proj·Cov(g, rem)/Y with |Cov(g, rem)| ≤ (gSpread/2)·σ_t —
    ///          distribution-free (Cauchy–Schwarz; g's range is bracketed by the entry-index box) —
    ///          covered by covBound = n·fairCrossWad·σ_t/(2·YEAR), fairCrossWad = |ρ_proj|·gSpread/WAD
    ///          (fairCrossTerm; 0 for the Spot conventions), DOUBLED for the e^(ρ·rem/YEAR) slope
    ///          amplification of the compounding remaining leg.
    ///      The two families are additive (fairMargin = 2·fairBase + 2·covBound + …), so no
    ///      crossover regime leans on one cover absorbing the other. Coupled books reduce to the
    ///      fitted 2× base plus a covBound of the same order; the decoupled regime is pinned by
    ///      NettingIndexResidual's decoupled-rate fuzz across all three conventions.
    function nettingMargin(Types.Bucket memory bucket, uint256 absProjRateWad, uint256 fairCrossWad)
        public
        pure
        returns (uint256 fairMargin, uint256 accruedMargin)
    {
        uint256 n = bucket.lpNotional;
        if (n == 0 || bucket.memberCount < 2) return (0, 0);
        // Rounding dust owed on EVERY netted multi-member bucket, independent of the variance
        // terms below (so the degenerate-variance early returns still carry it): a flat
        // per-member atom floor (each single-member mark floors its divisions independently;
        // 64/member ≫ the observed ~1/member need) plus a notional-proportional term for the
        // SpotCompound exp/ln chain (~2e-15 relative — ~250x the ulp-chain need; floors to 0 for
        // 6-decimal tokens at any realistic notional, harmless to widen unconditionally). The
        // SpotCompound coverage additionally leans on SPOT_COMPOUND_NETTING_INDEX_FLOOR: it caps
        // the geometric roundtrip's integer-RAY quantization (~n/geoMean) at n·1e-24 on every
        // netted bucket, far inside the per-member floor.
        uint256 dust = bucket.memberCount * NETTING_DUST_PER_MEMBER + Math.mulDiv(n, NETTING_DUST_NOTIONAL_WAD, WAD);
        // Var(t) = E[t²] − E[t]² from the stored second moment (sec²). Homogeneous entry time → 0.
        uint256 avgT = bucket.weightedEntryTime / n;
        uint256 eT2 = bucket.weightedTimeSq / n;
        uint256 avgT2 = avgT * avgT;
        if (eT2 <= avgT2) return (dust, dust);
        uint256 varT = eT2 - avgT2;
        // Distribution-free fair cross cover: n·fairCross·σ_t/(2·YEAR) (decoupled-rate note above).
        // Zero cross-term (Spot conventions; accrued-only callers) short-circuits the sqrt.
        uint256 covBound = fairCrossWad == 0
            ? 0
            : Math.mulDiv(Math.mulDiv(n, fairCrossWad, WAD), Math.sqrt(varT), 2 * SECONDS_IN_YEAR);
        int256 avgRate = bucket.weightedLpRate / safeCast(n);
        uint256 absRate = uint256(abs(avgRate));
        // base = n·rate²·Var(t)/(WAD²·YEAR²) (the raw quadratic leak, ≈ |fair residual|/1.05).
        // Accrued family: ENTRY rate. Fair family: max(entry, |proj|) — the remaining-leg Jensen
        // term scales with the projection, unbounded by the cohort's entry band.
        uint256 fairRate = Math.max(absRate, absProjRateWad);
        uint256 base = Math.mulDiv(n, Math.mulDiv(absRate, absRate, WAD), WAD); // n·absRate²/WAD²
        base = Math.mulDiv(base, varT, SECONDS_IN_YEAR * SECONDS_IN_YEAR); // ·Var(t)/YEAR²
        // Common regime (|proj| ≤ entry rate): fairRate == absRate and the chain is token-identical
        // to `base` — reuse it instead of recomputing the three mulDivs.
        uint256 fairBase = fairRate == absRate
            ? base
            : Math.mulDiv(
                Math.mulDiv(n, Math.mulDiv(fairRate, fairRate, WAD), WAD), varT, SECONDS_IN_YEAR * SECONDS_IN_YEAR
            );
        uint256 lin = Math.mulDiv(n, absRate, WAD * NETTING_LIN_TAIL_DIVISOR); // W-independent linear-in-rate tail
        fairMargin = fairBase * 2 + covBound * 2 + lin + dust;
        accruedMargin = base / 2 + lin / 8 + dust;
    }

    /// @dev Signed a·b/den via unsigned mulDiv on magnitudes (den > 0). Floors magnitude by ≤1 ulp.
    function _sgnMulDiv(int256 a, int256 b, uint256 den) private pure returns (int256) {
        if (a == 0 || b == 0) return 0;
        uint256 mag = Math.mulDiv(abs(a), abs(b), den);
        return (a < 0) != (b < 0) ? -safeCast(mag) : safeCast(mag);
    }
}
