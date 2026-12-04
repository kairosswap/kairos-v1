// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { ICumulativeRateOracle } from "../contracts/interfaces/External.sol";
import { CumulativeIndexBorrowAave, IAavePool } from "../contracts/oracles/cumulativeIndex/CumulativeIndexBorrowAave.sol";
import { IndexBaseRateV1, RawIndexBaseRateV1 } from "../contracts/oracles/BaseRateAverageIndex/IndexBaseRateV1.sol";
import { AaveBaseBorrowRateMinimum } from "../contracts/oracles/BaseRateAverageIndex/AaveBaseBorrowRateMinimum.sol";
import { IBaseRateMinimum } from "../contracts/oracles/BaseRateAverageIndex/IBaseRateMinimum.sol";
import { UpgradableTenorRateOracle } from "../contracts/oracles/wrappers/UpgradableTenorRateOracle.sol";

// ── Minimal deterministic Aave V3 surface (same shape as SharedBaseRingH02M10.t.sol) ──
contract RetargetAavePool {
    uint256 public variableDebtIndex;
    constructor(uint256 initialIndex) { variableDebtIndex = initialIndex; }
    function setVariableDebtIndex(uint256 newIndex) external { variableDebtIndex = newIndex; }
    function getReserveNormalizedVariableDebt(address) external view returns (uint256) { return variableDebtIndex; }
    function scaledTotalSupply() external pure returns (uint256) { return 1; }
    function getReserveData(address) external view returns (IAavePool.ReserveDataLegacy memory r) {
        r.variableBorrowIndex = uint128(variableDebtIndex);
        r.variableDebtTokenAddress = address(this);
    }
}

contract RetargetAaveStrategy {
    uint256 public immutable baseVariableBorrowRateRay;
    constructor(uint256 rateRay) { baseVariableBorrowRateRay = rateRay; }
    function getBaseVariableBorrowRate(address) external view returns (uint256) { return baseVariableBorrowRateRay; }
}

contract RetargetAaveDataProvider {
    address public immutable strategy;
    address public immutable variableDebtToken;
    constructor(address strategy_, address variableDebtToken_) { strategy = strategy_; variableDebtToken = variableDebtToken_; }
    function getInterestRateStrategyAddress(address) external view returns (address) { return strategy; }
    function getReserveTokensAddresses(address) external view returns (address, address, address) {
        return (address(0), address(0), variableDebtToken);
    }
}

/// @title WrapperRingRetargetTest
/// @notice `UpgradableTenorRateOracle` forwards `baseRateRing()` live from its downstream and does not
///         gate ring identity at activation, so a market pair's wrappers can be moved onto a NEW ring
///         pair (here: a 24h TWAR replacing a 12h one) through the ordinary 3-day timelock. The shared-
///         ring invariant (E615, H-02) is enforced at market creation against the live topology and
///         kept across retargets by moving both sides together under the emergency-cutoff bracket.
///
///         Timeline (warp targets are literals derived from `START` — via_ir rematerializes
///         `block.timestamp + n` after a warp, see tasks/lessons.md):
///           START            12h ring pair, wrappers, and a market pair created
///           T_QUEUE          24h ring pair deployed and queued on both wrappers
///           T_QUEUE + k·12h  keeper pokes through the timelock (24h ring on even k)
///           T_ACTIVATE       cutoff bracket: engage → activate both → release
contract WrapperRingRetargetTest is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant START = 1_800_000_000;
    uint256 internal constant W12 = 12 hours;
    uint256 internal constant W24 = 24 hours;
    uint256 internal constant T_QUEUE = START + 12 hours;
    uint256 internal constant T_ACTIVATE = T_QUEUE + 3 days + 1;
    int256 internal constant NORMAL_RATE = 0.05e18;
    int256 internal constant SPIKE_RATE = 0.2e18;

    address internal asset = address(0xA11CE);
    RetargetAavePool internal pool;
    CumulativeIndexBorrowAave internal source;
    AaveBaseBorrowRateMinimum internal floor;
    /// @dev Test-side clock. Never read `block.timestamp` after a warp in this frame (via_ir CSE).
    uint256 internal ts;

    // The live pair: 12h ring, raw view, and the two wrappers markets point at.
    IndexBaseRateV1 internal ring12;
    RawIndexBaseRateV1 internal raw12;
    UpgradableTenorRateOracle internal fixedW;
    UpgradableTenorRateOracle internal floatingW;

    function setUp() public override {
        super.setUp();
        vm.warp(START);
        ts = START;
        pool = new RetargetAavePool(RAY);
        source = new CumulativeIndexBorrowAave(address(pool), asset, "retarget aave source");
        RetargetAaveStrategy strat = new RetargetAaveStrategy(0.02e27);
        floor = new AaveBaseBorrowRateMinimum(address(new RetargetAaveDataProvider(address(strat), address(pool))), asset);

        ring12 = new IndexBaseRateV1(
            ICumulativeRateOracle(address(source)), IBaseRateMinimum(address(floor)), W12, W12, uint64(START - W12), uint192(RAY), "12h ring"
        );
        raw12 = new RawIndexBaseRateV1(ring12);
        fixedW = _wrap(address(ring12));
        floatingW = _wrap(address(raw12));
        (bytes32 f, bytes32 fl) = _create(address(fixedW), address(floatingW));
        assertTrue(f != bytes32(0) && fl != bytes32(0), "live market pair created against the 12h wrappers");
    }

    // ── Helpers ───────────────────────────────────────────────────────────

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
            address(0),
            0,
            type(uint256).max
        );
    }

    /// @dev Moves the clock to `t` (a literal-derived target) and grows the source index at
    ///      `annualRate` over the elapsed span.
    function _advanceSourceTo(uint256 t, int256 annualRate) internal {
        uint256 elapsed = t - ts;
        pool.setVariableDebtIndex(SwapFormulas.calculateNewRateIndex(pool.variableDebtIndex(), annualRate, elapsed));
        ts = t;
        vm.warp(t);
    }

    /// @dev A plain 24h ring deployed at T_QUEUE, seeded at exactly the constructor's `now − W` bound.
    function _newRing24() internal returns (IndexBaseRateV1) {
        return new IndexBaseRateV1(
            ICumulativeRateOracle(address(source)), IBaseRateMinimum(address(floor)), W24, W24, uint64(T_QUEUE - W24), uint192(RAY), "24h ring"
        );
    }

    /// @dev First 12h at 5%, poke the live ring, land on T_QUEUE.
    function _reachQueueTime() internal {
        _advanceSourceTo(T_QUEUE, NORMAL_RATE);
        ring12.poke();
    }

    /// @dev Keeper cadence through the timelock: every 12h the 12h ring advances, every 24h the
    ///      24h ring advances (its `poke()` is TooEarly in between). Ends at T_QUEUE + 72h.
    function _pokeThroughTimelock(IndexBaseRateV1 ring24) internal {
        for (uint256 k = 1; k <= 6; k++) {
            _advanceSourceTo(T_QUEUE + k * 12 hours, NORMAL_RATE);
            ring12.poke();
            if (k % 2 == 0) ring24.poke();
        }
    }

    /// @dev Deploys the 24h pair, queues it on both wrappers, and walks to T_ACTIVATE.
    function _queuePairAndWait() internal returns (IndexBaseRateV1 ring24, RawIndexBaseRateV1 raw24) {
        _reachQueueTime();
        ring24 = _newRing24();
        raw24 = new RawIndexBaseRateV1(ring24);
        fixedW.queueDownstream(address(ring24));
        floatingW.queueDownstream(address(raw24));
        _pokeThroughTimelock(ring24);
        _advanceSourceTo(T_ACTIVATE, NORMAL_RATE);
    }

    /// @dev The runbook's atomic-activation bracket.
    function _activateBothUnderCutoff() internal {
        fixedW.engageEmergencyCutoff();
        floatingW.engageEmergencyCutoff();
        (, bool okF) = fixedW.getRateByTenor(DEFAULT_SWAP_TERM);
        (, bool okFl) = floatingW.getRateByTenor(DEFAULT_SWAP_TERM);
        assertTrue(!okF && !okFl, "cutoff fails both sides closed for the swap");
        fixedW.activateDownstream();
        floatingW.activateDownstream();
        fixedW.releaseEmergencyCutoff();
        floatingW.releaseEmergencyCutoff();
    }

    // ── Live ring identity ────────────────────────────────────────────────

    function test_wrapperForwardsDownstreamRing_live() public view {
        assertEq(fixedW.baseRateRing(), address(ring12), "fixed wrapper forwards its downstream's ring");
        assertEq(floatingW.baseRateRing(), address(ring12), "floating wrapper forwards the raw view's parent ring");
    }

    // ── The retarget ─────────────────────────────────────────────────────

    function test_plain24hPair_retargetsBothWrappersThroughTimelock() public {
        (IndexBaseRateV1 ring24, RawIndexBaseRateV1 raw24) = _queuePairAndWait();
        assertEq(fixedW.pendingDownstream(), address(ring24));
        assertEq(floatingW.pendingDownstream(), address(raw24));
        assertEq(fixedW.pendingDownstreamActivation(), T_QUEUE + 3 days);

        _activateBothUnderCutoff();

        assertEq(fixedW.downstream(), address(ring24));
        assertEq(floatingW.downstream(), address(raw24));
        assertEq(fixedW.baseRateRing(), address(ring24), "fixed wrapper now reports the 24h ring");
        assertEq(floatingW.baseRateRing(), address(ring24), "floating wrapper now reports the 24h ring");
        assertEq(IndexBaseRateV1(fixedW.downstream()).twarWindowSec(), W24, "markets now price off a 24h TWAR");

        // The existing market pair (created in setUp against these wrapper addresses) quotes again,
        // and the quote IS the 24h ring's.
        (int256 viaFixedW, bool okF) = fixedW.getRateByTenor(DEFAULT_SWAP_TERM);
        (int256 viaRing24, bool okR) = ring24.getRateByTenor(DEFAULT_SWAP_TERM);
        assertTrue(okF && okR, "fixed side quotes after retarget");
        assertEq(viaFixedW, viaRing24, "fixed wrapper serves the 24h ring's compounded quote");
        (int256 viaFloatingW, bool okFl) = floatingW.getRateByTenor(DEFAULT_SWAP_TERM);
        (int256 r24, bool okRt) = ring24.realizedTwar();
        assertTrue(okFl && okRt, "floating side quotes after retarget");
        assertEq(viaFloatingW, r24, "floating wrapper serves the 24h ring's raw TWAR");
    }

    /// @dev H-02's invariant survives the migration: with one ring behind both wrappers, the
    ///      compounded fixed quote never falls below the raw floating quote at any tenor, even
    ///      through the PoC's rate spike.
    function test_afterRetarget_fixedGeFloating_acrossTenors() public {
        (IndexBaseRateV1 ring24, ) = _queuePairAndWait();
        _activateBothUnderCutoff();

        _advanceSourceTo(T_ACTIVATE + 24 hours, SPIKE_RATE);
        ring24.poke();

        uint256[4] memory tenors = [uint256(1 days), 7 days, 30 days, 90 days];
        for (uint256 i; i < tenors.length; i++) {
            (int256 fq, bool a) = fixedW.getRateByTenor(tenors[i]);
            (int256 flq, bool b) = floatingW.getRateByTenor(tenors[i]);
            assertTrue(a && b, "quotes valid through the wrappers");
            assertGe(fq, flq, "fixed >= floating at every tenor after retarget");
        }
    }

    /// @dev New markets can still be created against the migrated wrappers: both forward the new
    ///      ring, so E615 passes on the live topology.
    function test_afterRetarget_newMarketPairPassesSharedRingGate() public {
        _queuePairAndWait();
        _activateBothUnderCutoff();
        (bytes32 f, bytes32 fl) = _create(address(fixedW), address(floatingW));
        assertTrue(f != bytes32(0) && fl != bytes32(0), "E615 accepts the migrated pair");
    }

    // ── What the wrapper does NOT protect against, and what does ─────────

    /// @dev Moving only one side leaves the wrappers on two rings. The wrapper accepts that — it
    ///      cannot see its pair — and E615 catches it at the next market creation because both sides
    ///      now forward LIVE ring identities. This is why the runbook activates both sides under the
    ///      cutoff bracket.
    function test_halfRetarget_wrappersDiverge_andE615RejectsNewMarket() public {
        _queuePairAndWait();
        fixedW.activateDownstream(); // floating side left on the 12h raw view

        assertTrue(fixedW.baseRateRing() != floatingW.baseRateRing(), "the pair now reads two rings");
        vm.expectRevert(Errors.E615.selector);
        _create(address(fixedW), address(floatingW));
    }

    /// @dev Check (C) is untouched: the fixed wrapper still refuses a downstream of the other quote
    ///      shape, so a retarget cannot swap a compounded quote for a raw one under live swaps.
    function test_compoundedQuoteContinuity_stillEnforced() public {
        _reachQueueTime();
        IndexBaseRateV1 ring24 = _newRing24();
        RawIndexBaseRateV1 raw24 = new RawIndexBaseRateV1(ring24);
        fixedW.queueDownstream(address(raw24)); // raw view on the COMPOUNDED side
        _pokeThroughTimelock(ring24);
        _advanceSourceTo(T_ACTIVATE, NORMAL_RATE);
        vm.expectRevert(UpgradableTenorRateOracle.CompoundedQuoteMismatch.selector);
        fixedW.activateDownstream();
    }
}
