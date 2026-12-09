// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "forge-std/Test.sol";
import { MorphoBaseRateV1, IAdaptiveCurveIrm } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/MorphoBaseRateV1.sol";
import { RawMorphoBaseRateV1 } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/RawMorphoBaseRateV1.sol";
import { CumulativeIndexBorrowMorpho } from "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexBorrowMorpho.sol";
import { Market, MarketParams } from "../../contracts/v1.1/oracles/cumulativeIndex/AbstractCumulativeIndexMorpho.sol";
import { ICumulativeRateOracle } from "../../contracts/interfaces/External.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

// ─── Mocks ────────────────────────────────────────────────────────────────

/// @notice Constant-rate IRM mock: serves `rateAtTarget` to `MorphoBaseRateV1` and
///         `borrowRateView` to `CumulativeIndexBorrowMorpho`'s staleness projection —
///         the same per-second WAD rate for both, modeling a market pinned at the IRM
///         target (utilization held at 90%, so the live borrow rate IS the target rate).
contract ConstantRateIrmM05 {
    int256 public immutable rps;

    constructor(int256 _rps) {
        rps = _rps;
    }

    function rateAtTarget(bytes32) external view returns (int256) {
        return rps;
    }

    function borrowRateView(MarketParams memory, Market memory) external view returns (uint256) {
        return uint256(rps);
    }
}

/// @notice Morpho Blue core mock shared by both consumers. `market`/`idToMarketParams`
///         are ABI-identical between `MorphoBaseRateV1.IMorphoBlue` and
///         `AbstractCumulativeIndexMorpho.IMorpho`, so one implementation serves both.
///         The test drives accrual through `setMarket`, replaying Morpho's
///         `_accrueInterest` Taylor step at a chosen cadence.
contract MockMorphoM05 {
    Market internal _market;
    address public immutable irm;

    constructor(address _irm) {
        irm = _irm;
    }

    function setMarket(Market memory m) external {
        _market = m;
    }

    function market(bytes32) external view returns (Market memory) {
        return _market;
    }

    function getMarket() external view returns (Market memory) {
        return _market;
    }

    function idToMarketParams(bytes32) external view returns (MarketParams memory) {
        return MarketParams({
            loanToken: address(0xdEaD),
            collateralToken: address(0xbEEF),
            oracle: address(0xC0DE),
            irm: irm,
            lltv: 8e17
        });
    }
}

/**
 * @title MorphoBaseRateCcBlendM05Test
 * @notice Regression + PoC validation for finding M-05 (Morpho target conversion
 *         underquotes growth) and the CC-space blend that fixes it.
 *
 *         Pre-fix, `MorphoBaseRateV1` converted the IRM target through Morpho's 3-term
 *         Taylor APY (truncating `e^x − 1` low) and compounded that truncated APY over
 *         the tenor, while the floating leg (`CumulativeIndexBorrowMorpho`) realizes
 *         Morpho's per-accrual Taylor factor on updated principal — a product that
 *         approaches `e^(r·T)` under fine, permissionlessly-selectable accrual cadence.
 *         At the AdaptiveCurve's 200%/yr maximum target over 90 days the fixed leg
 *         quoted 235.8774% annualized against a realized 258.5284% — a 1.73M USDC gap
 *         on the audit PoC's 30.917M notional that consumed all 999k of reserved LP
 *         backing at 18x leverage.
 *
 *         Post-fix the pipeline blends and clamps CC rates and only converts per side:
 *         the fixed (bumped) quote `e^(ccBlend·T/YEAR) − 1` upper-bounds the realized
 *         growth of ANY accrual partition, and the raw quote (ccBlend, charged linearly)
 *         lower-bounds it — both sides' residual error is pool-safe.
 */
contract MorphoBaseRateCcBlendM05Test is Test {
    uint256 constant WAD = 1e18;
    uint256 constant Y = 365 days;
    uint256 constant W = 24 hours;
    uint256 constant SPACING = 4 hours;
    uint256 constant TENOR = 90 days;
    uint256 constant SETUP_TIME = 1_700_000_000;
    bytes32 constant MARKET_ID = bytes32(uint256(0x9105));

    /// @dev The AdaptiveCurve's MAX_RATE_AT_TARGET: 200%/yr CC, per-second WAD —
    ///      the stressed-market bound the audit PoC drives the target to.
    int256 constant RPS = int256(2e18) / int256(365 days);

    /// @dev Audit PoC notional and leverage (isolated 18x max-leverage configuration).
    uint256 constant NOTIONAL = 30_917_000e18;
    uint256 constant LEVERAGE = 18;

    ConstantRateIrmM05 irm;
    MockMorphoM05 morpho;
    CumulativeIndexBorrowMorpho source;

    function setUp() public {
        vm.warp(SETUP_TIME);
        irm = new ConstantRateIrmM05(RPS);
        morpho = new MockMorphoM05(address(irm));

        // Borrow principal 1e24 against shares 1e24 (index starts ≈ 1e27); supply sized
        // to hold utilization at exactly Morpho's 90% target, mirroring the audit PoC's
        // test-provisioned USDC. At target utilization `_projectRateAtTarget` is an
        // identity, so the quote's long-end anchor is exactly the 200%/yr target.
        Market memory m;
        m.totalBorrowAssets = 1e24;
        m.totalBorrowShares = 1e24;
        m.totalSupplyAssets = uint128((uint256(1e24) * 10) / 9);
        m.lastUpdate = uint128(SETUP_TIME);
        morpho.setMarket(m);

        source = new CumulativeIndexBorrowMorpho(address(morpho), MARKET_ID, 1, 1e6, "M05 borrow index");
    }

    // ─── Accrual driver ───────────────────────────────────────────────────

    /// @dev Replays Morpho's `_accrueInterest` at the current timestamp:
    ///      `interest = totalBorrowAssets · taylor3(rate · elapsed)`, principal updated,
    ///      supply re-sized to hold 90% utilization, `lastUpdate` advanced.
    function _accrue() internal {
        Market memory m = morpho.getMarket();
        uint256 elapsed = block.timestamp - uint256(m.lastUpdate);
        if (elapsed == 0) return;
        uint256 interest = (uint256(m.totalBorrowAssets) * _taylor3(uint256(RPS) * elapsed)) / WAD;
        m.totalBorrowAssets += uint128(interest);
        m.totalSupplyAssets = uint128((uint256(m.totalBorrowAssets) * 10) / 9);
        m.lastUpdate = uint128(block.timestamp);
        morpho.setMarket(m);
    }

    /// @dev Morpho MathLib's 3-term Taylor of `e^x − 1` (WAD).
    function _taylor3(uint256 x) internal pure returns (uint256) {
        uint256 second = (x * x) / 2 / WAD;
        uint256 third = (second * x) / 3 / WAD;
        return x + second + third;
    }

    function _liveIndex() internal view returns (uint256) {
        (uint256 idx, bool ok) = source.getCumulativeIndex();
        assertTrue(ok, "source valid");
        return idx;
    }

    /// @dev Accrues daily through `numDays`, ending exactly on the last day boundary.
    function _accrueDaily(uint256 start, uint256 numDays) internal {
        for (uint256 d = 1; d <= numDays; d++) {
            vm.warp(start + d * 1 days);
            _accrue();
        }
    }

    /// @dev One day of history (so the 24h TWAR window has a seed anchor), then deploys
    ///      the oracle pair seeded with the true index from 24h ago.
    function _deployOracles() internal returns (MorphoBaseRateV1 fixedOracle, RawMorphoBaseRateV1 rawOracle) {
        _accrueDaily(SETUP_TIME, 1);
        uint192 seedIdx = uint192(_liveIndex());
        // Use vm.getBlockTimestamp() (an opaque cheatcode call), not `block.timestamp`: the optimizer
        // treats the TIMESTAMP opcode as movable and doesn't model that the `_accrueDaily`→`vm.warp`
        // below mutates it, so a plain read can be deferred past the warp (stack-scheduling-dependent),
        // capturing the post-warp time and tripping the constructor's InvalidSeed guard.
        uint64 seedTs = uint64(vm.getBlockTimestamp());

        _accrueDaily(SETUP_TIME + 1 days, 1);

        fixedOracle = new MorphoBaseRateV1(
            ICumulativeRateOracle(address(source)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, SPACING, seedTs, seedIdx, "M05 fixed (bumped)"
        );
        // Shared-ring VIEW over the compounded parent (H-02): reads the parent's blended CC rate.
        rawOracle = new RawMorphoBaseRateV1(fixedOracle);
    }

    /// @dev Reference implementation of the PRE-M-05 pipeline (APY-space blend, Taylor
    ///      target conversion, APY→CC→bump), used to demonstrate the defect this fix
    ///      removes. Mirrors the removed code path operation-for-operation.
    function _oldModelQuote(uint256 spotCcWad, uint256 targetCcWad, uint256 tenorSeconds)
        internal
        pure
        returns (uint256)
    {
        uint256 spotApy = uint256(FixedPointMathLib.expWad(int256(spotCcWad))) - WAD;
        uint256 targetApy = _taylor3(targetCcWad);
        int256 lambdaT = (int256(50e18) / int256(Y)) * int256(tenorSeconds);
        uint256 w = uint256(((int256(WAD) - FixedPointMathLib.expWad(-lambdaT)) * int256(WAD)) / lambdaT);
        uint256 apy = (w * spotApy + (WAD - w) * targetApy) / WAD;
        uint256 lower = uint256(FixedPointMathLib.expWad(int256(targetCcWad / 4))) - WAD;
        uint256 upper = uint256(FixedPointMathLib.expWad(int256(targetCcWad * 4))) - WAD;
        if (apy < lower) apy = lower;
        if (apy > upper) apy = upper;
        int256 rCc = FixedPointMathLib.lnWad(int256(WAD + apy));
        int256 fWad = FixedPointMathLib.expWad((rCc * int256(tenorSeconds)) / int256(Y));
        return uint256(((fWad - int256(WAD)) * int256(Y)) / int256(tenorSeconds));
    }

    // ─── M-05 PoC: daily accrual at the 200%/yr maximum target ────────────

    function test_m05_fixed_quote_covers_daily_accrual_at_max_target() public {
        (MorphoBaseRateV1 fixedOracle, RawMorphoBaseRateV1 rawOracle) = _deployOracles();

        (int256 fixedRate, bool okF) = fixedOracle.getRateByTenor(TENOR);
        (int256 rawRate, bool okR) = rawOracle.getRateByTenor(TENOR);
        assertTrue(okF && okR, "quotes valid at buy time");

        // Ticket figure: the CC-space fixed quote at the 200% target over 90d is
        // ~258.53% annualized — the pre-fix pipeline quoted 235.8774%.
        assertApproxEqRel(uint256(fixedRate), 2.5852e18, 5e15, "fixed quote ~258.5% annualized");

        // Realize the floating leg: 90 days of daily Morpho Taylor accrual at the
        // constant 200%/yr rate — the cadence permissionless accrueInterest selects.
        uint256 idxStart = _liveIndex();
        uint256 buyTime = block.timestamp;
        _accrueDaily(buyTime, 90);
        uint256 realizedGrowth = (_liveIndex() * WAD) / idxStart - WAD;

        assertApproxEqRel(realizedGrowth * Y / TENOR, 2.5853e18, 5e15, "realized ~258.53% annualized (ticket)");

        // THE FIX: the fixed leg's linear charge covers the realized floating growth …
        uint256 fixedCharge = (uint256(fixedRate) * TENOR) / Y;
        assertGe(fixedCharge, realizedGrowth, "fixed leg covers daily-accrual floating growth");
        // … and is tight — the continuous-compounding bound gives away < 0.001% of
        // notional versus daily accrual (no punitive overcharge for buyers).
        assertLe(fixedCharge - realizedGrowth, 1e13, "upper bound is tight vs daily accrual");

        // Raw side (BUY_FLOATING): the un-bumped CC quote stays a lower bound, so the
        // pool never promises a fixed leg the reference index cannot cover.
        uint256 rawCharge = (uint256(rawRate) * TENOR) / Y;
        assertLe(rawCharge, realizedGrowth, "raw leg stays below realized floating growth");
    }

    function test_m05_old_model_underquote_reproduces_ticket_loss() public {
        (MorphoBaseRateV1 fixedOracle,) = _deployOracles();

        // Spot CC exactly as the oracle derives it: the 24h window ratio annualized.
        (, , , uint192 seedIdx) = _windowAnchors(fixedOracle);
        uint256 ratioWad = (_liveIndex() * WAD) / uint256(seedIdx);
        uint256 spotCc = uint256((FixedPointMathLib.lnWad(int256(ratioWad)) * int256(Y)) / int256(W));
        uint256 targetCc = uint256(RPS) * Y;

        uint256 oldQuote = _oldModelQuote(spotCc, targetCc, TENOR);
        assertApproxEqRel(oldQuote, 2.358774e18, 5e15, "pre-fix pipeline quoted 235.8774% (ticket)");

        uint256 idxStart = _liveIndex();
        _accrueDaily(block.timestamp, 90);
        uint256 realizedGrowth = (_liveIndex() * WAD) / idxStart - WAD;

        // The defect: the old quote's linear charge sits BELOW realized growth …
        uint256 oldCharge = (oldQuote * TENOR) / Y;
        assertLt(oldCharge, realizedGrowth, "old model underquotes daily accrual");

        // … by the ticket's magnitude: ≈1.727M on 30.917M notional, exceeding the
        // ≈999k of LP backing locked at 18x leverage — the full-drain scenario.
        uint256 gapTokens = (NOTIONAL * (realizedGrowth - oldCharge)) / WAD;
        uint256 backingTokens = (NOTIONAL * oldCharge) / WAD / LEVERAGE;
        assertApproxEqRel(gapTokens, 1_726_000e18, 1e16, "payment gap ~1.727M (ticket)");
        assertApproxEqRel(backingTokens, 999_000e18, 1e16, "locked LP backing ~999k (ticket)");
        assertGt(gapTokens, backingTokens, "uncapped gap exceeds reserved backing (full drain)");
    }

    /// @dev Reads the oracle's seed anchor (slot 0) — the left anchor of the first read.
    function _windowAnchors(MorphoBaseRateV1 o)
        internal
        view
        returns (uint64 seedTs, uint192, uint64, uint192 seedIdx)
    {
        (seedTs, seedIdx) = o.observations(0);
        return (seedTs, seedIdx, 0, seedIdx);
    }

    // ─── Partition-bound theorem: bumped ≥ any cadence ≥ raw ──────────────

    function test_m05_quote_bounds_hold_for_any_accrual_partition() public {
        (MorphoBaseRateV1 fixedOracle, RawMorphoBaseRateV1 rawOracle) = _deployOracles();
        (int256 fixedRate,) = fixedOracle.getRateByTenor(TENOR);
        (int256 rawRate,) = rawOracle.getRateByTenor(TENOR);

        uint256 fixedCharge = (uint256(fixedRate) * TENOR) / Y;
        uint256 rawCharge = (uint256(rawRate) * TENOR) / Y;
        // The quotes embed the trailing spot leg, which sits a hair below the exact
        // target CC (its history realized daily — not continuous — accrual). Bound the
        // partition comparison against the blend actually quoted: raw IS that blend.
        uint256 ccBlend = uint256(rawRate);

        // Morpho growth from rate ccBlend under n-interval accrual:
        // ∏(1 + taylor3(ccBlend·T/(n·YEAR))) − 1. Monotone in n toward e^(cc·T/Y) − 1.
        uint256[6] memory partitions = [uint256(1), 2, 6, 13, 90, 2160];
        uint256 prevGrowth;
        for (uint256 i; i < partitions.length; i++) {
            uint256 n = partitions[i];
            uint256 step = _taylor3((ccBlend * TENOR) / Y / n);
            uint256 growth = WAD;
            for (uint256 k; k < n; k++) {
                growth = (growth * (WAD + step)) / WAD;
            }
            growth -= WAD;

            assertGe(fixedCharge, growth, "bumped quote covers this accrual partition");
            assertGe(growth, rawCharge, "raw quote stays below this accrual partition");
            assertGe(growth + 1, prevGrowth, "finer cadence never shrinks growth");
            prevGrowth = growth;
        }

        // The two bounds bracket a real spread: bumped strictly above raw.
        assertGt(fixedCharge, rawCharge, "compounded-equivalent quote strictly above CC quote");
    }
}
