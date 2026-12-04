// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { ICumulativeRateOracle, IPokeable } from "../contracts/interfaces/External.sol";
import { CumulativeIndexBorrowAave, IAavePool } from "../contracts/oracles/cumulativeIndex/CumulativeIndexBorrowAave.sol";
import { IndexBaseRateV1, RawIndexBaseRateV1 } from "../contracts/oracles/BaseRateAverageIndex/IndexBaseRateV1.sol";
import { AaveBaseBorrowRateMinimum } from "../contracts/oracles/BaseRateAverageIndex/AaveBaseBorrowRateMinimum.sol";
import { IBaseRateMinimum } from "../contracts/oracles/BaseRateAverageIndex/IBaseRateMinimum.sol";
import { UpgradableTenorRateOracle } from "../contracts/oracles/wrappers/UpgradableTenorRateOracle.sol";

// ── Minimal deterministic Aave V3 surface (same shape as the H-02/M-10 PoCs) ──
contract SharedRingAavePool {
    uint256 public variableDebtIndex;
    constructor(uint256 initialIndex) { variableDebtIndex = initialIndex; }
    function setVariableDebtIndex(uint256 newIndex) external { variableDebtIndex = newIndex; }
    function getReserveNormalizedVariableDebt(address) external view returns (uint256) { return variableDebtIndex; }
    // Nonzero scaled debt keeps the adapter on the projected-index path; the pool is its own debt token.
    function scaledTotalSupply() external pure returns (uint256) { return 1; }
    function getReserveData(address) external view returns (IAavePool.ReserveDataLegacy memory r) {
        r.variableBorrowIndex = uint128(variableDebtIndex);
        r.variableDebtTokenAddress = address(this);
    }
}

contract SharedRingAaveStrategy {
    uint256 public immutable baseVariableBorrowRateRay;
    constructor(uint256 rateRay) { baseVariableBorrowRateRay = rateRay; }
    function getBaseVariableBorrowRate(address) external view returns (uint256) { return baseVariableBorrowRateRay; }
}

contract SharedRingAaveDataProvider {
    address public immutable strategy;
    address public immutable variableDebtToken;
    constructor(address strategy_, address variableDebtToken_) { strategy = strategy_; variableDebtToken = variableDebtToken_; }
    function getInterestRateStrategyAddress(address) external view returns (address) { return strategy; }
    function getReserveTokensAddresses(address) external view returns (address, address, address) {
        return (address(0), address(0), variableDebtToken);
    }
}

/// @title SharedBaseRingH02M10Test
/// @notice Verifies the H-02 fix (and the M-10 amplification it dissolves): a Cumulative market
///         pair's fixed (compounded) and floating (raw) base-rate oracles must derive from ONE shared
///         observation ring, so `RawIndexBaseRateV1` is now a VIEW over its compounded parent rather
///         than an independent ring.
///
///         H-02 exploited two independent rings whose poke histories diverged, letting the compounded
///         (fixed) quote fall BELOW the raw (floating) quote; a paired equal-notional position then
///         drained both LP pools. M-10 rode on that same inversion (transient LP liquidity only turns a
///         profit once the pair is profitable). With one shared ring, `compounded ≥ raw` holds at every
///         block by the convexity of the tenor bump, so the pair is always loss-making and neither
///         exploit has a positive base to work with.
contract SharedBaseRingH02M10Test is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant START = 1_800_000_000;
    uint256 internal constant WINDOW = 12 hours;
    uint256 internal constant SPACING = 12 hours;
    int256 internal constant NORMAL_RATE = 0.05e18;
    int256 internal constant SPIKE_RATE = 0.2e18;

    address internal asset = address(0xA11CE);
    SharedRingAavePool internal pool;
    CumulativeIndexBorrowAave internal source;
    AaveBaseBorrowRateMinimum internal floor;
    uint256 internal ts;

    function setUp() public override {
        super.setUp();
        vm.warp(START);
        ts = START;
        pool = new SharedRingAavePool(RAY);
        source = new CumulativeIndexBorrowAave(address(pool), asset, "shared-ring aave source");
        SharedRingAaveStrategy strat = new SharedRingAaveStrategy(0.02e27);
        floor = new AaveBaseBorrowRateMinimum(address(new SharedRingAaveDataProvider(address(strat), address(pool))), asset);
    }

    // ── Helpers ───────────────────────────────────────────────────────────

    function _newRing(string memory desc) internal returns (IndexBaseRateV1) {
        return new IndexBaseRateV1(
            ICumulativeRateOracle(address(source)),
            IBaseRateMinimum(address(floor)),
            WINDOW,
            SPACING,
            uint64(START - WINDOW),
            uint192(RAY),
            desc
        );
    }

    function _wrap(address downstream) internal returns (UpgradableTenorRateOracle) {
        return new UpgradableTenorRateOracle(DEFAULT_SWAP_TERM, Types.RateConvention.Cumulative, downstream, address(this));
    }

    function _create(address fixedBase, address floatingBase) internal returns (bytes32, bytes32) {
        return swapCore.createMarket(
            address(referenceRateOracle),
            fixedBase,
            floatingBase,
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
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

    // ── Liveness: poking the raw view keeps the shared ring fresh (Neo review) ─

    /// @dev The raw view holds no ring, so it forwards `poke()` to the parent and advertises
    ///      `IPokeable`. This keeps the floating market's `updateMarketRateIndex` (which pokes the
    ///      floating base wrapper → this view) able to refresh the one shared ring by itself, without
    ///      depending on the fixed market being poked separately.
    function test_pokingRawView_forwardsToParentRing() public {
        IndexBaseRateV1 ring = _newRing("shared ring");
        RawIndexBaseRateV1 raw = new RawIndexBaseRateV1(ring);
        assertTrue(raw.supportsInterface(type(IPokeable).interfaceId), "raw view advertises IPokeable");

        uint64 lastAdvanceBefore = ring.lastAdvanceTimestamp();
        vm.warp(block.timestamp + SPACING);
        raw.poke(); // forwards to parent
        assertGt(ring.lastAdvanceTimestamp(), lastAdvanceBefore, "poking the raw view advanced the shared parent ring");
    }

    function _advanceSource(int256 annualRate) internal {
        uint256 nextIndex = SwapFormulas.calculateNewRateIndex(pool.variableDebtIndex(), annualRate, SPACING);
        ts += SPACING;
        vm.warp(ts);
        pool.setVariableDebtIndex(nextIndex);
    }

    // ── The fix: independent rings are rejected at creation ─────────────────

    /// @dev The PoC's exact topology: a compounded fixed ring and a raw floating quote sourced from a
    ///      DIFFERENT ring. Both pass the quote-semantics gate (fixed compounded, floating raw) but the
    ///      shared-ring gate rejects the divergent-history pair.
    function test_independentRings_rejected_direct() public {
        IndexBaseRateV1 ringA = _newRing("ring A");
        IndexBaseRateV1 ringB = _newRing("ring B");
        RawIndexBaseRateV1 rawB = new RawIndexBaseRateV1(ringB); // raw view of a DIFFERENT ring
        vm.expectRevert(Errors.E615.selector);
        _create(address(ringA), address(rawB));
    }

    function test_independentRings_rejected_throughWrappers() public {
        IndexBaseRateV1 ringA = _newRing("ring A");
        IndexBaseRateV1 ringB = _newRing("ring B");
        RawIndexBaseRateV1 rawB = new RawIndexBaseRateV1(ringB);
        UpgradableTenorRateOracle fixedW = _wrap(address(ringA));
        UpgradableTenorRateOracle floatingW = _wrap(address(rawB));
        assertEq(fixedW.baseRateRing(), address(ringA), "wrapper forwards fixed ring identity");
        assertEq(floatingW.baseRateRing(), address(ringB), "wrapper forwards floating ring identity");
        vm.expectRevert(Errors.E615.selector);
        _create(address(fixedW), address(floatingW));
    }

    // ── Shared ring: pairing is accepted ────────────────────────────────────

    function test_sharedRing_accepted_direct() public {
        IndexBaseRateV1 ring = _newRing("shared ring");
        RawIndexBaseRateV1 raw = new RawIndexBaseRateV1(ring);
        assertEq(ring.baseRateRing(), address(ring), "compounded ring identity is itself");
        assertEq(raw.baseRateRing(), address(ring), "raw view shares the parent ring");
        (bytes32 f, bytes32 fl) = _create(address(ring), address(raw));
        assertTrue(f != bytes32(0) && fl != bytes32(0), "shared-ring pair creates");
    }

    function test_sharedRing_accepted_throughWrappers() public {
        IndexBaseRateV1 ring = _newRing("shared ring");
        RawIndexBaseRateV1 raw = new RawIndexBaseRateV1(ring);
        UpgradableTenorRateOracle fixedW = _wrap(address(ring));
        UpgradableTenorRateOracle floatingW = _wrap(address(raw));
        assertEq(fixedW.baseRateRing(), floatingW.baseRateRing(), "both wrappers resolve to one ring");
        (bytes32 f, bytes32 fl) = _create(address(fixedW), address(floatingW));
        assertTrue(f != bytes32(0) && fl != bytes32(0), "shared-ring pair creates through wrappers");
    }

    // ── The invariant: no inversion, even under the PoC's divergent history ──

    /// @dev Reproduces the PoC's rising-rate sequence (5% then 20%). With one shared ring, the fixed
    ///      (compounded) quote can never fall below the floating (raw) quote — the inversion H-02
    ///      required, and the profitable base M-10 amplified, are both impossible.
    function test_sharedRing_noInversion_underDivergentHistory() public {
        IndexBaseRateV1 ring = _newRing("shared ring");
        RawIndexBaseRateV1 raw = new RawIndexBaseRateV1(ring);

        // First 12h at 5% (the PoC poked only the raw ring here; now there is one ring to poke).
        _advanceSource(NORMAL_RATE);
        ring.poke();
        // Second 12h at 20%.
        _advanceSource(SPIKE_RATE);

        (int256 fixedQuote, bool fOk) = ring.getRateByTenor(DEFAULT_SWAP_TERM);
        (int256 floatingQuote, bool flOk) = raw.getRateByTenor(DEFAULT_SWAP_TERM);
        assertTrue(fOk && flOk, "both quotes healthy");

        // The floating (raw) quote is exactly the parent ring's realized TWAR `r`...
        (int256 r, bool rOk) = ring.realizedTwar();
        assertTrue(rOk);
        assertEq(floatingQuote, r, "raw floating quote is the parent ring's realized TWAR");

        // ...and the fixed (compounded) quote is its convex bump, so fixed >= floating ALWAYS.
        // This is the negation of the PoC precondition `assertLt(fixedQuote, floatingQuote)`.
        assertGe(fixedQuote, floatingQuote, "compounded fixed quote never below raw floating quote");
    }

    /// @dev The non-inversion invariant holds across tenors, not just the market term — the paired
    ///      fixed-leg spread (compounded_fixed − raw_floating) is non-negative everywhere, so a paired
    ///      equal-notional position is loss-making regardless of any transient LP liquidity (M-10).
    function test_sharedRing_fixedGeFloating_acrossTenors() public {
        IndexBaseRateV1 ring = _newRing("shared ring");
        RawIndexBaseRateV1 raw = new RawIndexBaseRateV1(ring);
        _advanceSource(NORMAL_RATE);
        ring.poke();
        _advanceSource(SPIKE_RATE);

        uint256[4] memory tenors = [uint256(1 days), 7 days, 30 days, 90 days];
        for (uint256 i; i < tenors.length; i++) {
            (int256 fq, bool a) = ring.getRateByTenor(tenors[i]);
            (int256 flq, bool b) = raw.getRateByTenor(tenors[i]);
            assertTrue(a && b, "quotes valid");
            assertGe(fq, flq, "fixed >= floating at every tenor");
        }
    }
}
