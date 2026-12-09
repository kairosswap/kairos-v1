// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { MorphoSupplyBaseRateV1 } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/MorphoSupplyBaseRateV1.sol";
import { RawMorphoBaseRateV1 } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/RawMorphoBaseRateV1.sol";
import { IAdaptiveCurveIrm } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/MorphoBaseRateV1.sol";
import { CumulativeIndexSupplyMorpho } from "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexSupplyMorpho.sol";
import { Market, MarketParams } from "../../contracts/v1.1/oracles/cumulativeIndex/AbstractCumulativeIndexMorpho.sol";
import { ICumulativeRateOracle } from "../../contracts/interfaces/External.sol";
import "../base/BaseTest.sol";

/// @dev AdaptiveCurve IRM surface with `rateAtTarget` held fixed. `flat` returns the target
///      rate at every utilization (a constant-rate path); otherwise the borrow rate follows
///      Morpho's curve `(1 + coeff·err)·rateAtTarget`, coeff `1 − 1/C` below target and
///      `C − 1` above. Holding the target fixed is conservative below target, where the real
///      IRM would adapt it down.
contract FixedTargetIrm {
    int256 public immutable rps;
    bool public immutable flat;

    constructor(int256 rps_, bool flat_) {
        rps = rps_;
        flat = flat_;
    }

    function rateAtTarget(bytes32) external view returns (int256) {
        return rps;
    }

    function borrowRateView(MarketParams memory, Market memory m) external view returns (uint256) {
        if (flat) return uint256(rps);
        uint256 u = m.totalSupplyAssets == 0
            ? 0
            : (uint256(m.totalBorrowAssets) * 1e18) / uint256(m.totalSupplyAssets);
        int256 err = u > 0.9e18
            ? (int256(u - 0.9e18) * 1e18) / 0.1e18
            : -((int256(0.9e18 - u) * 1e18) / 0.9e18);
        int256 coeff = err > 0 ? int256(3e18) : int256(0.75e18);
        return uint256((rps * (1e18 + (coeff * err) / 1e18)) / 1e18);
    }
}

/// @dev IRM surface whose borrow rate is decoupled from `rateAtTarget`: a constant `borrowRps`
///      at every utilization, so a live state can sit off target at any chosen supply rate.
contract OffTargetIrm {
    int256 public immutable rps;
    uint256 public immutable borrowRps;

    constructor(int256 rps_, uint256 borrowRps_) {
        rps = rps_;
        borrowRps = borrowRps_;
    }

    function rateAtTarget(bytes32) external view returns (int256) {
        return rps;
    }

    function borrowRateView(MarketParams memory, Market memory) external view returns (uint256) {
        return borrowRps;
    }
}

/// @dev Morpho market surface over stored state. The supply adapter projects this state with
///      Morpho's own Taylor accrual, so a stale `lastUpdate` is one coarse accrual.
contract StoredMorphoMarket {
    Market internal storedMarket;
    address public immutable irm;

    constructor(address irm_) {
        irm = irm_;
    }

    function setMarket(Market memory m) external {
        storedMarket = m;
    }

    function market(bytes32) external view returns (Market memory) {
        return storedMarket;
    }

    function idToMarketParams(bytes32) external view returns (MarketParams memory) {
        return MarketParams({
            loanToken: address(0x1001),
            collateralToken: address(0x1002),
            oracle: address(0x1003),
            irm: irm,
            lltv: 0.86e18
        });
    }
}

/// @dev Shared construction: a deep market, the real supply adapter, and a ring seeded so the
///      trailing supply rate is the steady-state rate of the stored market.
abstract contract SupplyTenorBoundBase {
    uint256 internal constant B_WAD = 1e18;
    uint256 internal constant B_YEAR = 365 days;
    uint256 internal constant WINDOW = 1 days;
    uint256 internal constant SPACING = 4 hours;
    uint256 internal constant VIRTUAL_ASSETS = 1;
    uint256 internal constant VIRTUAL_SHARES = 1e6;
    bytes32 internal constant MARKET_ID = bytes32(uint256(0x515550504c59));

    /// @dev 200%/yr — Morpho's `MAX_RATE_AT_TARGET`, where the convexity gap is largest.
    int256 internal constant RPS = int256(2e18) / int256(365 days);

    function _marketAt(uint256 feeWad, uint256 utilWad, uint256 timestamp) internal pure returns (Market memory m) {
        m.totalSupplyAssets = uint128(1_000_000e18);
        m.totalSupplyShares = uint128(1_000_000e18);
        m.totalBorrowAssets = uint128((1_000_000e18 * utilWad) / B_WAD);
        m.totalBorrowShares = m.totalBorrowAssets;
        m.lastUpdate = uint128(timestamp);
        m.fee = uint128(feeWad);
    }

    /// @dev Steady-state per-year supply CC rate: `u · (1 − fee) · borrowRate`.
    function _supplyCc(StoredMorphoMarket morpho, Market memory m) internal view returns (uint256) {
        MarketParams memory p = morpho.idToMarketParams(MARKET_ID);
        uint256 borrowRps = FixedTargetIrm(morpho.irm()).borrowRateView(p, m);
        uint256 util = (uint256(m.totalBorrowAssets) * B_WAD) / uint256(m.totalSupplyAssets);
        return (borrowRps * B_YEAR * util * (B_WAD - uint256(m.fee))) / (B_WAD * B_WAD);
    }

    function _deployOracle(StoredMorphoMarket morpho, CumulativeIndexSupplyMorpho source, uint256 supplyCcWad, uint256 nowTs)
        internal
        returns (MorphoSupplyBaseRateV1)
    {
        (uint256 liveIndex,) = source.getCumulativeIndex();
        uint256 oneDayFactor = uint256(FixedPointMathLib.expWad(int256((supplyCcWad * WINDOW) / B_YEAR)));
        return new MorphoSupplyBaseRateV1(
            ICumulativeRateOracle(address(source)),
            address(morpho),
            IAdaptiveCurveIrm(morpho.irm()),
            MARKET_ID,
            WINDOW,
            SPACING,
            uint64(nowTs - WINDOW),
            uint192((liveIndex * B_WAD) / oneDayFactor),
            "supply tenor bound"
        );
    }

    /// @dev Morpho's `_accrueInterest` at the IRM's rate for the stored state: Taylor-compounded
    ///      interest on borrow, all of it to supply, the fee minted as supply shares at the
    ///      post-interest price.
    function _accrue(StoredMorphoMarket morpho, Market memory m, uint256 elapsed) internal view returns (Market memory) {
        uint256 rps = FixedTargetIrm(morpho.irm()).borrowRateView(morpho.idToMarketParams(MARKET_ID), m);
        uint256 first = rps * elapsed;
        uint256 second = (first * first) / (2 * B_WAD);
        uint256 third = (second * first) / (3 * B_WAD);
        uint256 interest = (uint256(m.totalBorrowAssets) * (first + second + third)) / B_WAD;
        uint256 supplyAssets = uint256(m.totalSupplyAssets) + interest;
        uint256 supplyShares = uint256(m.totalSupplyShares);
        uint256 feeAmount = (interest * uint256(m.fee)) / B_WAD;
        if (feeAmount > 0) {
            supplyShares += (feeAmount * (supplyShares + VIRTUAL_SHARES)) / (supplyAssets - feeAmount + VIRTUAL_ASSETS);
        }
        m.totalSupplyAssets = uint128(supplyAssets);
        m.totalSupplyShares = uint128(supplyShares);
        m.totalBorrowAssets = uint128(uint256(m.totalBorrowAssets) + interest);
        return m;
    }
}

/**
 * @title MorphoSupplyTenorBoundTest
 * @notice The BUY_FIXED supply quote must bound the supply index's growth over the tenor for a
 *         given market state, whatever the accrual schedule. One coarse accrual is the case the
 *         plain bump `e^(s·T) − 1` misses: it credits `k·taylor3(r·T)`, which exceeds
 *         `e^(k·r·T) − 1` by convexity. At-target cases carry the plain bump as a positive
 *         control; below-target cases check that taking the share at target utilization (not
 *         live) still bounds the live state.
 */
contract MorphoSupplyTenorBoundTest is Test, SupplyTenorBoundBase {
    uint256 internal constant SETUP_TIME = 1_800_000_000;

    struct Case {
        uint256 feeWad;
        uint256 utilWad;
        uint256 tenor;
        uint256 steps; // 0 = never accrued: the adapter projects one Taylor step
        bool rebalance; // flows restore the starting utilization after each accrual
        bool flatRate; // constant borrow rate, else Morpho's curve at a fixed target
    }

    struct Run {
        uint256 quoteGrowth;
        uint256 plainGrowth;
        uint256 realizedGrowth;
    }

    function _run(Case memory c) internal returns (Run memory) {
        return _runOn(c, address(new FixedTargetIrm(RPS, c.flatRate)));
    }

    /// @dev `_run` on a caller-supplied IRM; `c.flatRate` is then unused.
    function _runOn(Case memory c, address irm) internal returns (Run memory r) {
        vm.warp(SETUP_TIME);
        StoredMorphoMarket morpho = new StoredMorphoMarket(irm);
        Market memory m = _marketAt(c.feeWad, c.utilWad, SETUP_TIME);
        morpho.setMarket(m);
        CumulativeIndexSupplyMorpho source =
            new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, 1e6, 1e12, "supply source");
        MorphoSupplyBaseRateV1 oracle = _deployOracle(morpho, source, _supplyCc(morpho, m), SETUP_TIME);

        (uint256 entryIndex, bool entryOk) = source.getCumulativeIndex();
        (int256 quote, bool quoteOk) = oracle.getRateByTenor(c.tenor);
        (uint256 rawCc, bool rawOk) = oracle.blendedCcForTenor(c.tenor);
        assertTrue(entryOk && quoteOk && rawOk, "entry reads valid");
        r.quoteGrowth = (uint256(quote) * c.tenor) / B_YEAR;
        r.plainGrowth = uint256(FixedPointMathLib.expWad(int256((rawCc * c.tenor) / B_YEAR))) - B_WAD;

        for (uint256 i = 1; i <= c.steps; i++) {
            uint256 t = SETUP_TIME + (c.tenor * i) / c.steps;
            m = _accrue(morpho, m, t - uint256(m.lastUpdate));
            m.lastUpdate = uint128(t);
            if (c.rebalance) m.totalBorrowAssets = uint128((uint256(m.totalSupplyAssets) * c.utilWad) / B_WAD);
            morpho.setMarket(m);
        }

        vm.warp(SETUP_TIME + c.tenor);
        (uint256 maturityIndex, bool maturityOk) = source.getCumulativeIndex();
        assertTrue(maturityOk, "maturity read valid");
        r.realizedGrowth = (maturityIndex * B_WAD) / entryIndex - B_WAD;
    }

    function _assertBound(Run memory r) internal pure {
        assertGe(r.quoteGrowth, r.realizedGrowth, "quote bounds realized supply growth");
    }

    function test_quoteBoundsOneCoarseAccrual_zeroFee() public {
        Run memory r = _run(Case(0, 0.9e18, 90 days, 0, false, true));
        emit log_named_uint("quote growth", r.quoteGrowth);
        emit log_named_uint("realized growth", r.realizedGrowth);
        _assertBound(r);
        // Positive control: the plain bump of the supply rate really is exceeded here.
        assertGt(r.realizedGrowth, r.plainGrowth, "control: plain bump is not a bound");
        assertGt(r.realizedGrowth - r.plainGrowth, 0.012e18, "control: by over 120 bp of notional");
    }

    function test_quoteBoundsOneCoarseAccrual_maxFee() public {
        Run memory r = _run(Case(0.25e18, 0.9e18, 90 days, 0, false, true));
        _assertBound(r);
        assertGt(r.realizedGrowth, r.plainGrowth, "control: plain bump is not a bound");
    }

    /// @dev Constant rate, no flows: utilization drifts up as borrow compounds, the tightest
    ///      case for the bound (`k·(e^(r·T) − 1)` is its continuous-accrual limit).
    function test_quoteBoundsAccrualPartitions_noFlows() public {
        uint256[4] memory steps = [uint256(1), 2, 7, 90];
        for (uint256 f = 0; f < 2; f++) {
            for (uint256 i = 0; i < steps.length; i++) {
                _assertBound(_run(Case(f * 0.25e18, 0.9e18, 90 days, steps[i], false, true)));
            }
        }
    }

    /// @dev Constant rate, flows hold utilization at target: realized growth approaches
    ///      `e^(k·r·T) − 1` as accrual gets finer, so the quote's margin is largest here.
    function test_quoteBoundsAccrualPartitions_steadyUtilization() public {
        uint256[4] memory steps = [uint256(1), 2, 7, 90];
        for (uint256 f = 0; f < 2; f++) {
            for (uint256 i = 0; i < steps.length; i++) {
                _assertBound(_run(Case(f * 0.25e18, 0.9e18, 90 days, steps[i], true, true)));
            }
        }
    }

    /// @dev Below target the quote takes the share at target utilization, above the live
    ///      share. It must still bound the live state on Morpho's curve, across tenors (short
    ///      tenors are the tight end: the blend is nearly all spot there) and schedules.
    function test_quoteBoundsLiveStateBelowTarget() public {
        uint256[3] memory utils = [uint256(0.1e18), 0.5e18, 0.85e18];
        uint256[4] memory tenors = [uint256(1 days), 7 days, 30 days, 90 days];
        for (uint256 f = 0; f < 2; f++) {
            for (uint256 u = 0; u < utils.length; u++) {
                for (uint256 t = 0; t < tenors.length; t++) {
                    _assertBound(_run(Case(f * 0.25e18, utils[u], tenors[t], 0, false, false)));
                    _assertBound(_run(Case(f * 0.25e18, utils[u], tenors[t], 7, false, false)));
                    _assertBound(_run(Case(f * 0.25e18, utils[u], tenors[t], 7, true, false)));
                }
            }
        }
    }

    /// @dev Above target the quote's target share is below the live share. The live borrow rate
    ///      is set so the market's supply rate equals the target supply rate the ring carries,
    ///      which pins the blend at every tenor and leaves the share as the only difference.
    ///      The target share is then the conservative side: `k·(e^(s·T/k) − 1)` falls as `k`
    ///      rises. A live rate above the blend's is the forecast's error, not the transform's.
    function test_quoteBoundsLiveStateAboveTarget() public {
        uint256[3] memory utils = [uint256(0.92e18), 0.96e18, 1e18];
        uint256[4] memory tenors = [uint256(1 days), 7 days, 30 days, 90 days];
        for (uint256 f = 0; f < 2; f++) {
            for (uint256 u = 0; u < utils.length; u++) {
                uint256 borrowRps = (uint256(RPS) * 0.9e18) / utils[u];
                for (uint256 t = 0; t < tenors.length; t++) {
                    Case memory c = Case(f * 0.25e18, utils[u], tenors[t], 0, false, true);
                    _assertBound(_runOn(c, address(new OffTargetIrm(RPS, borrowRps))));
                    c.steps = 7;
                    _assertBound(_runOn(c, address(new OffTargetIrm(RPS, borrowRps))));
                    c.rebalance = true;
                    _assertBound(_runOn(c, address(new OffTargetIrm(RPS, borrowRps))));
                }
            }
        }
    }
}

/// @notice Full SwapCore lifecycle on the at-target scenario: one 1m-notional BUY_FIXED position
///         in a 1m pool at 1.75x leverage, 1% utilization slope and a 1.15% risk premium, with
///         Morpho left unaccrued for the whole tenor. Before the fix the buyer netted
///         9,345.69 USDC from the pool; the bound must leave the pool whole.
contract MorphoSupplyTenorBoundEndToEndTest is BaseTest, SupplyTenorBoundBase {
    uint256 internal constant E2E_START = 1_800_000_000;
    uint32 internal constant E2E_TENOR = 90 days;
    uint256 internal constant E2E_POOL = 1_000_000e6;
    uint256 internal constant E2E_NOTIONAL = 1_000_000e6;

    StoredMorphoMarket internal e2eMorpho;
    CumulativeIndexSupplyMorpho internal e2eSource;

    function setUp() public override {
        vm.warp(E2E_START);
        lp1 = makeAddr("supply-bound-lp");
        buyer1 = makeAddr("supply-bound-buyer");

        admin = new Admin(address(0), 0, address(0), 0);
        swapCore = deployCore(address(admin));
        token = new TestERC20("Test USDC", "tUSDC", 6);

        e2eMorpho = new StoredMorphoMarket(address(new FixedTargetIrm(RPS, true)));
        Market memory m = _marketAt(0, 0.9e18, E2E_START);
        e2eMorpho.setMarket(m);
        e2eSource = new CumulativeIndexSupplyMorpho(address(e2eMorpho), MARKET_ID, 1e6, 1e12, "e2e supply source");
        MorphoSupplyBaseRateV1 fixedBase = _deployOracle(e2eMorpho, e2eSource, _supplyCc(e2eMorpho, m), E2E_START);

        riskPremiumOracle = new MockOracle();
        riskPremiumOracle.setValue(0.0115e18);

        (fixedMarketId, floatingMarketId) = swapCore.createMarket(
            address(e2eSource),
            address(fixedBase),
            address(new RawMorphoBaseRateV1(fixedBase)),
            address(token),
            uint64(1.75e18),
            E2E_TENOR,
            0.01e18,
            0.85e18,
            0.20e18,
            false,
            0,
            0.02e18,
            8,
            15 days,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            5e6,
            Types.RateConvention.Cumulative,
            0,
            true,
            address(0),
            0,
            type(uint256).max
        );

        _supplyCollateral(lp1, fixedMarketId, E2E_POOL);
    }

    function test_endToEnd_poolNotChargedForCoarseAccrual() public {
        // One day of committed history at the target rate, materialized in the stored market
        // at exactly 90% utilization, so entry sits at the IRM target with a fresh market.
        vm.warp(E2E_START + 1 days);
        e2eSource.poke();
        Market memory rolled = _accrue(e2eMorpho, _marketAt(0, 0.9e18, E2E_START), 1 days);
        rolled.totalBorrowAssets = uint128((uint256(rolled.totalSupplyAssets) * 9) / 10);
        rolled.lastUpdate = uint128(block.timestamp);
        e2eMorpho.setMarket(rolled);

        bytes32 swapId = _buySwap(buyer1, fixedMarketId, E2E_NOTIONAL);
        (,,,,,, int256 baseRate,,, uint256 entryIndex,, uint256 utilFee, uint256 riskPremium,) =
            swapCore.swapPositions(swapId);

        vm.warp(E2E_START + 1 days + E2E_TENOR);
        (uint256 maturityIndex,) = e2eSource.getCumulativeIndex();
        _settleSwap(swapId);

        uint256 buyerAfter = token.balanceOf(buyer1);
        (, uint256 poolAfter,) = swapCore.getPoolMetrics(fixedMarketId);
        emit log_named_uint("buyer balance after settlement (minted notional)", buyerAfter);
        emit log_named_uint("pool after settlement", poolAfter);

        // The tight check: the base leg alone funds the realized floating leg, so the pool is
        // whole before any fee. Fees cannot paper over a residual gap here.
        uint256 baseGrowth = (uint256(baseRate) * E2E_TENOR) / SECONDS_IN_YEAR;
        uint256 floatingGrowth = (maturityIndex * WAD) / entryIndex - WAD;
        assertGe(baseGrowth, floatingGrowth, "base leg covers the realized floating leg");

        // And settlement agrees: the pool keeps at least its fee income.
        uint256 feeIncome = (E2E_NOTIONAL * (utilFee + riskPremium) * E2E_TENOR) / (WAD * SECONDS_IN_YEAR);
        assertGe(poolAfter, E2E_POOL + feeIncome, "pool gains at least its fees");
        assertLt(buyerAfter, E2E_NOTIONAL, "buyer no longer profits");
    }
}
