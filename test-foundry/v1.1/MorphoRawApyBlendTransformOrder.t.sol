// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "forge-std/Test.sol";
import { MorphoBaseRateV1, IAdaptiveCurveIrm } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/MorphoBaseRateV1.sol";
import { RawMorphoBaseRateV1 } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/RawMorphoBaseRateV1.sol";
import { Market, MarketParams } from "../../contracts/v1.1/oracles/cumulativeIndex/AbstractCumulativeIndexMorpho.sol";
import { ICumulativeRateOracle } from "../../contracts/interfaces/External.sol";
import { SwapFormulas } from "../../contracts/lib/SwapFormulas.sol";
import { Types } from "../../contracts/interfaces/Types.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

// ─── Mocks ────────────────────────────────────────────────────────────────

/// @notice IRM mock: `rateAtTarget` pinned at the AdaptiveCurve's 200%/yr cap. The
///         market is held at exactly 90% target utilization, so the oracle's
///         `_projectRateAtTarget` is an identity and `targetCc` is the exact capped rate.
contract MockCapIrm {
    int256 public immutable rps;

    constructor(int256 _rps) {
        rps = _rps;
    }

    function rateAtTarget(bytes32) external view returns (int256) {
        return rps;
    }
}

/// @notice Morpho Blue core mock. `market` is read by `_projectRateAtTarget`;
///         `idToMarketParams` is read once at construction for the IRM-binding check.
contract MockCapMorpho {
    address public immutable irm;
    Market internal _m;

    constructor(address _irm) {
        irm = _irm;
    }

    function setMarket(Market memory m) external {
        _m = m;
    }

    function market(bytes32) external view returns (Market memory) {
        return _m;
    }

    function idToMarketParams(bytes32) external view returns (MarketParams memory) {
        return MarketParams({
            loanToken: address(0xdEaD),
            collateralToken: address(0xbEEF),
            oracle: address(0xC0DE),
            irm: irm,
            lltv: 0.86e18
        });
    }
}

/// @notice Directly-controllable cumulative borrow-index source. Lets the test set the
///         24h window ratio independently of the IRM target, so the trailing spot leg can
///         sit well above the long-end anchor (a stressed spread the constant-rate M-05
///         harness cannot express).
contract MockSpreadSource {
    bytes32 public immutable mkt;
    uint256 public index;

    constructor(bytes32 _mkt, uint256 _index) {
        mkt = _mkt;
        index = _index;
    }

    function setIndex(uint256 _index) external {
        index = _index;
    }

    function marketId() external view returns (bytes32) {
        return mkt;
    }

    function getCumulativeIndex() external view returns (uint256, bool) {
        return (index, true);
    }

    function decimals() external pure returns (uint8) {
        return 27;
    }

    function description() external pure returns (string memory) {
        return "mock spread borrow index";
    }
}

/**
 * @title MorphoRawApyBlendTransformOrderTest
 * @notice Regression guard for the "transform-order" finding on the raw (BUY_FLOATING)
 *         Morpho base-rate quote — the case where the trailing spot leg and the IRM
 *         long-end anchor differ sharply (stressed market, large spot/target spread).
 *
 *         The finding describes the PRE-M-05 pipeline, which blended the endpoint APYs and
 *         then took a single logarithm:
 *
 *             rawQuote_old = ln(1 + w·spotApy + (1 − w)·targetApy)
 *
 *         Because ln is concave that exceeds the average continuously-compounded rate along
 *         the same exp-mean-reversion path, `w·spotCc + (1 − w)·targetCc`, so the raw
 *         BUY_FLOATING receipt could be quoted ABOVE reference-index growth and drain LP
 *         collateral. At the finding's canonical Base scenario (target at the 200%/yr cap,
 *         a one-day spot window at 4× target, 30d/3.5x) the old formula quotes ~6.5769
 *         while the correct rate-space blend is ~3.4360.
 *
 *         M-05 (#1031) moved the blend and clamp into continuously-compounded rate space and
 *         made `RawMorphoBaseRateV1` return `ccBlend` directly. This test drives the real,
 *         post-M-05 oracle through the finding's exact varying-rate scenario and asserts the
 *         raw quote IS the rate-space control (~3.4360, the finding's recommended value),
 *         NOT the APY-space overquote (~6.5769). It also replays the pre-M-05 APY-blend
 *         formula inline to show it still reproduces the overquote, and it settles the
 *         floating leg along the same exp-mean-reversion path to show the current raw charge
 *         stays UNDER realized growth (pool safe) exactly where the pre-M-05 APY-blend charge
 *         sits above it (the drain). The tight fixed↔realized bound at fine accrual cadence
 *         is covered separately by `MorphoBaseRateCcBlendM05.t.sol`.
 */
contract MorphoRawApyBlendTransformOrderTest is Test {
    uint256 constant WAD = 1e18;
    uint256 constant YEAR = 365 days;
    uint256 constant W = 24 hours;
    uint256 constant SPACING = 4 hours;
    uint256 constant TERM = 30 days;
    uint256 constant STEP = 6 hours;
    uint256 constant SETUP_TIME = 1_800_000_000;
    uint256 constant SEED = 1e27;
    bytes32 constant MARKET_ID = bytes32(uint256(0x9105ABCDEF));

    /// @dev AdaptiveCurve MAX_RATE_AT_TARGET: 200%/yr CC, per-second WAD (integer floor,
    ///      matching the oracle's own constant).
    int256 constant RPS = int256(2e18) / int256(365 days);

    // Finding's canonical headline figures (Base fork), used as ~1% ties.
    uint256 constant FINDING_RATE_SPACE_CONTROL = 3.436034802458983200e18;
    uint256 constant FINDING_PRODUCTION_QUOTE = 6.576852449216882735e18;
    uint256 constant FINDING_CANONICAL_REALIZED = 3.970317501621355592e18;

    // POC settlement configuration (30-day / 3.5x, fresh 1,000,000-USDC LP pool).
    uint256 constant LP_POOL = 1_000_000e6;
    uint256 constant LEVERAGE_WAD = 3.5e18;
    uint256 constant UTIL_FEE = 0.01e18; // configured utilization defense (POC: >= 1%)
    uint256 constant RISK_PREMIUM = 0.005e18; // 50 bp lower-side risk premium (POC)

    MockCapIrm irm;
    MockCapMorpho morpho;
    MockSpreadSource source;
    MorphoBaseRateV1 fixedOracle;
    RawMorphoBaseRateV1 rawOracle;

    uint256 targetCcWad; // rateAtTarget · YEAR  (~2.0)
    uint256 spotCcWad; // rate(0) = 4 · targetCc (~8.0), the mean-reversion path start

    function setUp() public {
        vm.warp(SETUP_TIME);

        irm = new MockCapIrm(RPS);
        morpho = new MockCapMorpho(address(irm));

        // Market pinned at exactly 90% target utilization: `_projectRateAtTarget` is an
        // identity here, so `targetCc` is exactly the capped rateAtTarget · YEAR.
        Market memory m;
        m.totalSupplyAssets = uint128(1e24);
        m.totalSupplyShares = uint128(1e24);
        m.totalBorrowAssets = uint128(9e23);
        m.totalBorrowShares = uint128(9e23);
        m.lastUpdate = uint128(SETUP_TIME);
        morpho.setMarket(m);

        targetCcWad = uint256(RPS) * YEAR;
        // The mean-reversion path is rate(t) = target·(1 + 3·exp(−λt)); its t=0 value (the
        // trailing spot the oracle reads at 100% utilization) is 4× the target.
        spotCcWad = 4 * targetCcWad;

        // Encode that spot into the 24h window ratio: ratio = exp(spotCc·W/YEAR). The seed
        // sits at t−W with index SEED; the live index is SEED·ratio, so the oracle derives
        // spotCc = ln(ratio)·YEAR/W back out.
        uint256 ratioWad = uint256(FixedPointMathLib.expWad(int256(spotCcWad * W / YEAR)));
        uint256 liveIdx = SEED * ratioWad / WAD;
        source = new MockSpreadSource(MARKET_ID, liveIdx);

        uint64 seedTs = uint64(SETUP_TIME - W);
        fixedOracle = new MorphoBaseRateV1(
            ICumulativeRateOracle(address(source)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, SPACING, seedTs, uint192(SEED), "Jensen fixed (bumped)"
        );
        // Shared-ring VIEW over the compounded parent (H-02): reads the parent's blended CC rate.
        rawOracle = new RawMorphoBaseRateV1(fixedOracle);
    }

    // ─── The raw quote is the rate-space control, not the APY-space overquote ──

    function test_rawQuote_isRateSpaceControl_notApyBlendOverquote() public {
        (int256 rawQuote, bool okR) = rawOracle.getRateByTenor(TERM);
        assertTrue(okR, "raw quote valid");

        // Self-consistency: the raw quote is exactly the CC-space blend of the oracle's
        // own spot/target inputs — w(T)·spotCc + (1 − w(T))·targetCc.
        uint256 w = _wTenor(TERM);
        uint256 expectedCcBlend = (w * spotCcWad + (WAD - w) * targetCcWad) / WAD;
        assertApproxEqRel(uint256(rawQuote), expectedCcBlend, 1e13, "raw quote == CC-space blend of inputs");

        // Ties to the finding's canonical rate-space control (~3.4360).
        assertApproxEqRel(uint256(rawQuote), FINDING_RATE_SPACE_CONTROL, 1e16, "raw quote == finding rate-space control");

        // The pre-M-05 APY-space formula the finding calls "production" — replayed inline —
        // still reproduces the ~6.5769 overquote, so it is a faithful reference.
        uint256 apyBlendQuote = _apyBlendReferenceQuote(spotCcWad, targetCcWad, TERM);
        assertApproxEqRel(apyBlendQuote, FINDING_PRODUCTION_QUOTE, 1e16, "APY-blend reference == finding production quote");

        // THE FIX: the live oracle returns the rate-space control, roughly HALF the
        // APY-space overquote. The finding's own PoC precondition — `productionQuote > 6e18`
        // — therefore fails against the post-M-05 code.
        assertLt(uint256(rawQuote), apyBlendQuote, "current raw quote below pre-M-05 APY-space overquote");
        assertLt(uint256(rawQuote), 6e18, "current raw quote < 6e18 (finding PoC precondition fails post-M-05)");
    }

    // ─── Pool safety across the mean-reversion path ───────────────────────────

    function test_rawQuote_poolSafe_whereApyBlendWouldDrain() public {
        (int256 rawQuote, bool okR) = rawOracle.getRateByTenor(TERM);
        (int256 fixedQuote, bool okF) = fixedOracle.getRateByTenor(TERM);
        assertTrue(okR && okF, "quotes valid");

        // Realize the floating leg along rate(t) = target·(1 + 3·exp(−λt)) via Morpho's
        // per-accrual Taylor factor at 6h cadence — the cadence permissionless
        // accrueInterest selects. This is the reference-index growth the swap settles on.
        uint256 realizedGrowth = _realizedMeanReversionGrowth(targetCcWad, TERM, STEP);
        uint256 realizedAnnual = realizedGrowth * YEAR / TERM;
        assertApproxEqRel(realizedAnnual, FINDING_CANONICAL_REALIZED, 1e16, "realized floating == finding canonical");

        // SwapCore charges the fixed leg linearly as notional·rate·T/YEAR.
        uint256 rawCharge = uint256(rawQuote) * TERM / YEAR;
        uint256 apyBlendCharge = _apyBlendReferenceQuote(spotCcWad, targetCcWad, TERM) * TERM / YEAR;

        // POOL SAFE: the current CC-space raw (BUY_FLOATING) receipt stays UNDER realized
        // floating growth — the pool never promises a fixed leg the reference cannot cover.
        assertLe(rawCharge, realizedGrowth, "raw BUY_FLOATING charge stays below realized floating growth (pool safe)");

        // DRAIN: the pre-M-05 APY-blend receipt sits ABOVE realized growth by ~64% of the
        // realized figure — the fixed-receipt-exceeds-floating gap the finding exploits.
        assertGt(apyBlendCharge, realizedGrowth, "pre-M-05 APY-blend charge exceeds realized growth (would drain)");

        // The bumped BUY_FIXED quote remains strictly above the raw BUY_FLOATING quote —
        // the two-sided pool-safe spread M-05 establishes (tight fixed↔realized bound at
        // fine cadence is covered by MorphoBaseRateCcBlendM05.t.sol).
        assertGt(uint256(fixedQuote), uint256(rawQuote), "bumped BUY_FIXED quote strictly above raw BUY_FLOATING quote");

        emit log_named_decimal_uint("raw (BUY_FLOATING) quote     ", uint256(rawQuote), 18);
        emit log_named_decimal_uint("bumped (BUY_FIXED) quote      ", uint256(fixedQuote), 18);
        emit log_named_decimal_uint("pre-M-05 APY-blend quote      ", _apyBlendReferenceQuote(spotCcWad, targetCcWad, TERM), 18);
        emit log_named_decimal_uint("realized floating annualized  ", realizedAnnual, 18);
    }

    // ─── POC settlement proof: the fixed quote no longer drains the pool ──────

    /// @notice Mirrors the finding's PoC through the real audited settlement math
    ///         (`SwapFormulas.calculateAvailableLiquidity` / `calculateLPCollateral` /
    ///         `deriveRateFromIndex` / `calculateSwapPayment` — the exact primitives the PoC
    ///         uses for its drain assertion) but reads the live post-M-05 oracle quote. Where
    ///         the PoC asserted the fixed receipt exceeds floating growth by more than the
    ///         reserved backing (transferring all 990k of LP collateral to the buyer), this
    ///         asserts the current fixed receipt stays UNDER floating growth — the buyer's net
    ///         is negative, so settlement drains nothing — while confirming the pre-M-05
    ///         APY-blend quote would still have drained the whole reserve on the same swap.
    function test_settlement_fixedRawQuote_doesNotDrainPool_whereApyBlendWould() public {
        (int256 rawQuote, bool ok) = rawOracle.getRateByTenor(TERM);
        assertTrue(ok, "raw quote valid");

        // Size the near-capacity BUY_FLOATING swap at the FIXED quote, exactly as buySwap does.
        uint256 maxNotional = SwapFormulas.calculateAvailableLiquidity(LP_POOL, rawQuote, TERM, LEVERAGE_WAD);
        uint256 notional = maxNotional * 99 / 100;
        uint256 poolBacking = SwapFormulas.calculateLPCollateral(notional, rawQuote, TERM, LEVERAGE_WAD);
        // At ~max capacity the reserved LP backing is ~99% of the pool — the PoC's 990k figure.
        assertApproxEqRel(poolBacking, 990_000e6, 2e16, "reserved LP backing ~= 990k USDC (PoC)");

        // Realize the floating leg along the same exp-mean-reversion path, as a Cumulative
        // index ratio, and derive its annualized rate with the settlement library.
        uint256 entryIndex = 1e27;
        uint256 realizedGrowth = _realizedMeanReversionGrowth(targetCcWad, TERM, STEP);
        uint256 closingIndex = entryIndex * (WAD + realizedGrowth) / WAD;
        int256 realizedFloatingRate =
            SwapFormulas.deriveRateFromIndex(entryIndex, closingIndex, TERM, Types.RateConvention.Cumulative);

        // BUY_FLOATING settles as (fixed receipt) − (floating leg + util fee + risk premium).
        int256 fixedPayment = SwapFormulas.calculateSwapPayment(notional, rawQuote, TERM, 0, 0);
        int256 floatingBase = SwapFormulas.calculateSwapPayment(notional, realizedFloatingRate, TERM, 0, 0);
        int256 floatingWithFees =
            SwapFormulas.calculateSwapPayment(notional, realizedFloatingRate, TERM, UTIL_FEE, RISK_PREMIUM);

        // POOL SAFE: the fixed receipt does not exceed floating growth even with ZERO fee
        // defense, so the BUY_FLOATING buyer's net is <= 0 and settlement transfers nothing
        // from the pool. `makePayment` would cap the buyer's gain at 0, not at poolBacking.
        assertLe(fixedPayment, floatingBase, "fixed receipt <= realized floating growth (no drain, base leg alone)");
        assertLe(fixedPayment, floatingWithFees, "buyer net <= 0 after util fee + risk premium");

        // CONTRAST: had the oracle still produced the pre-M-05 APY-blend overquote, the SAME
        // swap would pay the buyer a net exceeding every token of reserved LP backing — the
        // PoC's full-drain outcome. This is what M-05 removed.
        int256 apyQuote = int256(_apyBlendReferenceQuote(spotCcWad, targetCcWad, TERM));
        int256 oldBuyerNet = SwapFormulas.calculateSwapPayment(notional, apyQuote, TERM, 0, 0) - floatingWithFees;
        assertGt(oldBuyerNet, int256(0), "pre-M-05 quote pays the buyer");
        assertGt(uint256(oldBuyerNet), poolBacking, "pre-M-05 drain exceeds reserved LP backing (PoC)");

        emit log_named_decimal_uint("notional (USDC)           ", notional, 6);
        emit log_named_decimal_uint("reserved LP backing (USDC) ", poolBacking, 6);
        emit log_named_decimal_int("fixed receipt (USDC)        ", fixedPayment, 6);
        emit log_named_decimal_int("floating + fees (USDC)      ", floatingWithFees, 6);
        emit log_named_decimal_int("buyer net, fixed quote (USDC)", fixedPayment - floatingWithFees, 6);
        emit log_named_decimal_int("buyer net, pre-M-05 (USDC)  ", oldBuyerNet, 6);
    }

    // ─── Helpers (mirror the oracle / the removed pre-M-05 path) ──────────────

    /// @dev w(T) = (1 − exp(−λT)) / (λT), λ = LAMBDA_PER_SECOND_WAD — identical to the oracle.
    function _wTenor(uint256 tenor) internal pure returns (uint256) {
        int256 lambdaT = (int256(50e18) / int256(YEAR)) * int256(tenor);
        int256 expNeg = FixedPointMathLib.expWad(-lambdaT);
        return uint256((int256(WAD) - expNeg) * int256(WAD) / lambdaT);
    }

    /// @dev Morpho MathLib's 3-term Taylor of e^x − 1 (WAD).
    function _taylor3(uint256 x) internal pure returns (uint256) {
        uint256 second = (x * x) / 2 / WAD;
        uint256 third = (second * x) / 3 / WAD;
        return x + second + third;
    }

    /// @dev Faithful replay of the PRE-M-05 raw pipeline: blend endpoint APYs, clamp in APY
    ///      space, then take one logarithm. `RawMorphoBaseRateV1._apyToTenorRate` returned
    ///      exactly `ln(1 + apy)`. This is the transform order the finding flags.
    function _apyBlendReferenceQuote(uint256 spotCc, uint256 targetCc, uint256 tenor) internal pure returns (uint256) {
        uint256 spotApy = uint256(FixedPointMathLib.expWad(int256(spotCc))) - WAD;
        uint256 targetApy = _taylor3(targetCc);
        uint256 w = _wTenor(tenor);
        uint256 blendApy = (w * spotApy + (WAD - w) * targetApy) / WAD;
        uint256 lower = uint256(FixedPointMathLib.expWad(int256(targetCc / 4))) - WAD;
        uint256 upper = uint256(FixedPointMathLib.expWad(int256(targetCc * 4))) - WAD;
        if (blendApy < lower) blendApy = lower;
        if (blendApy > upper) blendApy = upper;
        return uint256(FixedPointMathLib.lnWad(int256(WAD + blendApy)));
    }

    /// @dev Index growth over `tenor` when the borrow rate follows the oracle's own
    ///      exp-mean-reversion path rate(t) = target·(1 + 3·exp(−λt)), accrued with Morpho's
    ///      3-term Taylor factor on updated principal at `step` cadence.
    function _realizedMeanReversionGrowth(uint256 targetCc, uint256 tenor, uint256 step)
        internal
        pure
        returns (uint256)
    {
        int256 lambda = int256(50e18) / int256(YEAR);
        uint256 growth = WAD;
        for (uint256 e = 0; e < tenor; e += step) {
            int256 decayStart = FixedPointMathLib.expWad(-lambda * int256(e));
            int256 decayEnd = FixedPointMathLib.expWad(-lambda * int256(e + step));
            uint256 lambdaInterval = uint256(lambda * int256(step));
            uint256 avgDecay = uint256(decayStart - decayEnd) * WAD / lambdaInterval;
            uint256 annualCc = targetCc * (WAD + 3 * avgDecay) / WAD;
            uint256 stepX = annualCc * step / YEAR;
            growth = growth * (WAD + _taylor3(stepX)) / WAD;
        }
        return growth - WAD;
    }
}
