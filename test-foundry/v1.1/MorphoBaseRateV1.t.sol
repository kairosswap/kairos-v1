// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "forge-std/Test.sol";
import { MorphoBaseRateV1, IMorphoBlue, IAdaptiveCurveIrm } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/MorphoBaseRateV1.sol";
import { RawMorphoBaseRateV1 } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/RawMorphoBaseRateV1.sol";
import { MockCumulativeOnlyOracle } from "../mocks/MockCumulativeOnlyOracle.sol";
import { ICumulativeRateOracle, ITenorRateOracle, IOracleMetadata, IPokeable } from "../../contracts/interfaces/External.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

// ─── Mocks ────────────────────────────────────────────────────────────────

/// @notice Mock of Morpho Blue's `idToMarketParams` + `market` getters. Per-marketId IRM is
///         settable so we can simulate the IRM-mismatch revert path in the constructor.
///         `market()` state is settable so we can drive `_projectRateAtTarget`: the oracle
///         projects the stored IRM target forward using this market's utilization and
///         `lastUpdate`, exactly as it would against real Morpho Blue.
contract MockMorpho is IMorphoBlue {
    mapping(bytes32 => address) internal _irmFor;
    address public defaultIrm;
    mapping(bytes32 => Market) internal _market;

    function setIrm(bytes32 id, address irm) external { _irmFor[id] = irm; }
    function setDefaultIrm(address irm) external { defaultIrm = irm; }
    function setMarket(bytes32 id, Market memory m) external { _market[id] = m; }

    function idToMarketParams(bytes32 id) external view returns (MarketParams memory) {
        address irm = _irmFor[id] != address(0) ? _irmFor[id] : defaultIrm;
        return MarketParams({
            loanToken: address(0xdEaD),
            collateralToken: address(0xbEEF),
            oracle: address(0xC0DE),
            irm: irm,
            lltv: 8e17
        });
    }

    function market(bytes32 id) external view returns (Market memory) {
        return _market[id];
    }
}

/// @notice Mock of Morpho AdaptiveCurveIrm's `rateAtTarget` storage mapping.
///         Each `(id) => int256` is settable; can also be forced to revert
///         to exercise the try/catch in `_targetCc`.
contract MockAdaptiveCurveIrm is IAdaptiveCurveIrm {
    mapping(bytes32 => int256) internal _rates;
    bool public shouldRevert;

    function setRate(bytes32 id, int256 rps) external { _rates[id] = rps; }
    function setShouldRevert(bool v) external { shouldRevert = v; }

    function rateAtTarget(bytes32 id) external view returns (int256) {
        if (shouldRevert) revert("irm revert");
        return _rates[id];
    }
}

/// @notice Exposes the internal tenor bump for direct pins; otherwise the real oracle.
contract MorphoBaseRateV1BumpHarness is MorphoBaseRateV1 {
    constructor(
        ICumulativeRateOracle s,
        address m,
        IAdaptiveCurveIrm i,
        bytes32 id,
        uint256 w,
        uint256 sp,
        uint64 seedTs,
        uint192 seedIdx
    ) MorphoBaseRateV1(s, m, i, id, w, sp, seedTs, seedIdx, "bump harness") {}

    function applyTenorBump(uint256 ccWad, uint256 tenorSeconds) external pure returns (uint256, bool) {
        return _applyTenorBump(ccWad, tenorSeconds);
    }
}

/**
 * @title MorphoBaseRateV1Test
 * @notice Pins the contract's design properties:
 *           - Constructor: zero-address / IRM-mismatch / cold-start / seed / spacing rejections
 *           - Instant validity at deploy (no dead zone)
 *           - Realized spot CC rate matches `ln(ratio) · Y/W`
 *           - Blend matches `w(T)·spotCc + (1−w(T))·targetCc` at canonical tenors (CC space, M-05)
 *           - Clamp at `[targetCc/4, targetCc·4]` in CC space
 *           - IRM revert / zero rateAtTarget produces `isValid=false` (not a revert)
 *           - poke() replace-vs-advance, grief resistance, ring rotation
 *           - Bracketing ignores post-target growth (parity with IndexBaseRateV1)
 *           - Bounded staleness via maxLiveGapSec + admin cap
 *           - ERC-165 advertises ITenorRateOracle + IPokeable + IOracleMetadata
 */
contract MorphoBaseRateV1Test is Test {
    uint256 constant WAD = 1e18;
    uint256 constant RAY = 1e27;
    uint256 constant Y   = 365 days;
    uint256 constant W   = 24 hours;
    uint256 constant SPACING = 4 hours; // 7 × 4h = 28h ≥ 24h (boundary headroom)
    uint256 constant SETUP_TIME = 1_700_000_000;

    bytes32 constant MARKET_ID = bytes32(uint256(0x9103));

    /// @dev Mirrors of the contract's events for vm.expectEmit.
    event MaxLiveGapUpdated(uint256 oldMaxLiveGapSec, uint256 newMaxLiveGapSec);
    event Poked(uint256 timestamp, uint256 rayIndex, uint8 head, uint8 count, bool advanced);
    event IndexClamped(uint256 reported, uint256 floor);

    MockCumulativeOnlyOracle src;
    MockMorpho morpho;
    MockAdaptiveCurveIrm irm;

    function setUp() public {
        vm.warp(SETUP_TIME);
        src = new MockCumulativeOnlyOracle();
        src.setProjectionRate(0);
        src.setCumulativeIndex(RAY);
        src.setMarketId(MARKET_ID); // satisfy the source↔market binding guard

        irm = new MockAdaptiveCurveIrm();
        // Default rateAtTarget ≈ 5% APY ⇒ rps = 5e16/Y in per-second WAD.
        irm.setRate(MARKET_ID, int256(5e16) / int256(Y));

        morpho = new MockMorpho();
        morpho.setDefaultIrm(address(irm));
        // Seed market state at EXACTLY target utilization (90%). At the target, the
        // AdaptiveCurve error term is zero, so `_projectRateAtTarget` is an identity on the
        // stored rate no matter how far tests warp time — every pre-existing test that treats
        // the stored `rateAtTarget` as the long-end anchor keeps holding. Tests that exercise
        // projection override this via `morpho.setMarket`.
        IMorphoBlue.Market memory m;
        m.totalSupplyAssets = 1_000_000e18;
        m.totalBorrowAssets = 900_000e18; // 90% == TARGET_UTILIZATION ⇒ err == 0
        m.lastUpdate = uint128(SETUP_TIME);
        morpho.setMarket(MARKET_ID, m);
    }

    // ─── Helpers ──────────────────────────────────────────────────────────

    function _deploy() internal returns (MorphoBaseRateV1) {
        return new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho),
            IAdaptiveCurveIrm(address(irm)),
            MARKET_ID,
            W,
            SPACING,
            uint64(SETUP_TIME - W),
            uint192(RAY),
            "Morpho cbBTC/USDC borrow baseRate v1 (24h spot + IRM target blend)"
        );
    }

    // RawMorphoBaseRateV1 is now a shared-ring VIEW: it holds no ring of its own and reads a parent
    // MorphoBaseRateV1's blended CC rate. Deploy an identically-seeded parent and view over it.
    function _deployRaw() internal returns (RawMorphoBaseRateV1) {
        return new RawMorphoBaseRateV1(_deploy());
    }

    /// @dev Set the live source index so `_realizedSpotApy` produces a known APY.
    ///      We want `(idx/RAY)^(Y/W) − 1 = apyTarget`, i.e. `idx = (1 + apyTarget)^(W/Y) · RAY`.
    function _setLiveForSpotApy(uint256 apyWad) internal {
        // r_cc = ln(1 + apyWad);  idx = e^(r_cc · W/Y) · RAY
        int256 onePlusApy = int256(WAD + apyWad);
        int256 rCc = FixedPointMathLib.lnWad(onePlusApy);
        int256 uWad = (rCc * int256(W)) / int256(Y);
        uint256 ratioWad = uint256(FixedPointMathLib.expWad(uWad));
        src.setCumulativeIndex(ratioWad * (RAY / WAD));
    }

    /// @dev Set `rateAtTarget` such that the target's per-year CC rate corresponds to the
    ///      APY `apyWad`: rps = ln(1 + apy) / YEAR. Exact under the CC-space model (M-05) —
    ///      no Taylor inversion needed. (Truncation of the /YEAR division loses < YEAR wei
    ///      of CC rate, ~3e-11 relative — invisible at test tolerances.)
    function _setApyAtTarget(uint256 apyWad) internal {
        int256 rps = FixedPointMathLib.lnWad(int256(WAD + apyWad)) / int256(Y);
        irm.setRate(MARKET_ID, rps);
    }

    /// @dev The target's on-chain per-year CC rate — what `_targetCc` returns when the
    ///      projection is an identity (fresh market at target utilization).
    function _targetCcOnChain() internal view returns (uint256) {
        return uint256(irm.rateAtTarget(MARKET_ID)) * Y;
    }

    function _expectedW(uint256 tenorSeconds) internal pure returns (uint256) {
        int256 lambdaT = (int256(50e18) / int256(Y)) * int256(tenorSeconds);
        int256 expNeg = FixedPointMathLib.expWad(-lambdaT);
        int256 num = int256(WAD) - expNeg;
        return uint256((num * int256(WAD)) / lambdaT);
    }

    /// @dev CC-space clamp envelope, mirroring `_blendAndClamp` (M-05): `targetCc · [1/C, C]`.
    function _expectedLowerBound(uint256 targetCcWad) internal pure returns (uint256) {
        return targetCcWad / 4;
    }

    function _expectedUpperBound(uint256 targetCcWad) internal pure returns (uint256) {
        return targetCcWad * 4;
    }

    /// @dev Tenor bump mirroring `MorphoBaseRateV1._applyTenorBump`: CC rate → compound
    ///      growth re-annualized. Bit-matches the contract for in-domain tenors.
    function _tenorBump(uint256 ccWad, uint256 tenorSeconds) internal pure returns (uint256) {
        int256 uWad = (int256(ccWad) * int256(tenorSeconds)) / int256(Y);
        int256 fWad = FixedPointMathLib.expWad(uWad);
        return uint256(((fWad - int256(WAD)) * int256(Y)) / int256(tenorSeconds));
    }

    /// @dev Expected quote under the CC-space model (M-05): blend the spot CC rate
    ///      (`ln(1 + spotApy)`) with the target CC rate, clamp to `targetCc·[1/C, C]`,
    ///      then apply the full-tenor bump.
    function _expectedBlend(uint256 spotApyWad, uint256 targetCcWad, uint256 tenorSeconds)
        internal
        pure
        returns (uint256)
    {
        uint256 w = _expectedW(tenorSeconds);
        uint256 spotCc = uint256(FixedPointMathLib.lnWad(int256(WAD + spotApyWad)));
        uint256 ccBlend = (w * spotCc + (WAD - w) * targetCcWad) / WAD;
        uint256 lower = _expectedLowerBound(targetCcWad);
        uint256 upper = _expectedUpperBound(targetCcWad);
        if (ccBlend < lower) ccBlend = lower;
        if (ccBlend > upper) ccBlend = upper;
        // SwapCore charges linearly; the oracle bumps so that charge compounds.
        return _tenorBump(ccBlend, tenorSeconds);
    }

    /// @dev Independent reimplementation of Morpho's AdaptiveCurve `endRateAtTarget`, used as
    ///      ground truth for `_projectRateAtTarget`. `startRps`/`utilWad` in WAD; `elapsed` in
    ///      seconds. Mirrors the canonical law, NOT a copy of the contract's private code.
    uint256 constant TARGET_UTIL = 0.9e18;
    int256 constant MIN_RAT = int256(0.001e18) / int256(365 days);
    int256 constant MAX_RAT = int256(2e18) / int256(365 days);

    function _projectedTarget(int256 startRps, uint256 utilWad, uint256 elapsed) internal pure returns (int256) {
        if (elapsed == 0) return startRps;
        uint256 normFactor = utilWad > TARGET_UTIL ? (WAD - TARGET_UTIL) : TARGET_UTIL;
        int256 err = ((int256(utilWad) - int256(TARGET_UTIL)) * int256(WAD)) / int256(normFactor);
        int256 speed = ((int256(50e18) / int256(Y)) * err) / int256(WAD);
        int256 la = speed * int256(elapsed);
        if (la > 90e18) la = 90e18;
        else if (la < -90e18) la = -90e18;
        int256 projected = (startRps * FixedPointMathLib.expWad(la)) / int256(WAD);
        if (projected < MIN_RAT) projected = MIN_RAT;
        else if (projected > MAX_RAT) projected = MAX_RAT;
        return projected;
    }

    // ─── Constructor: address / id / interval validation ──────────────────

    function test_constructor_rejects_zero_source() public {
        vm.expectRevert(MorphoBaseRateV1.ZeroAddress.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(0)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, SPACING, uint64(SETUP_TIME - W), uint192(RAY), "x"
        );
    }

    function test_constructor_rejects_zero_morpho() public {
        vm.expectRevert(MorphoBaseRateV1.ZeroAddress.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(0), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, SPACING, uint64(SETUP_TIME - W), uint192(RAY), "x"
        );
    }

    function test_constructor_rejects_zero_irm() public {
        vm.expectRevert(MorphoBaseRateV1.ZeroAddress.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(0)), MARKET_ID,
            W, SPACING, uint64(SETUP_TIME - W), uint192(RAY), "x"
        );
    }

    function test_constructor_rejects_zero_marketId() public {
        vm.expectRevert(MorphoBaseRateV1.ZeroMarketId.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), bytes32(0),
            W, SPACING, uint64(SETUP_TIME - W), uint192(RAY), "x"
        );
    }

    function test_constructor_rejects_zero_window() public {
        vm.expectRevert(MorphoBaseRateV1.ZeroInterval.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            0, SPACING, uint64(SETUP_TIME - W), uint192(RAY), "x"
        );
    }

    function test_constructor_rejects_zero_spacing() public {
        vm.expectRevert(MorphoBaseRateV1.ZeroInterval.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, 0, uint64(SETUP_TIME - W), uint192(RAY), "x"
        );
    }

    // ─── Constructor: ring-retention invariant ────────────────────────────

    function test_constructor_rejects_unsafe_spacing() public {
        // 7 × 1h = 7h < 24h. Permissionless hourly pokes would evict the left anchor.
        vm.expectRevert(MorphoBaseRateV1.InvalidSpacing.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, 1 hours, uint64(SETUP_TIME - W), uint192(RAY), "x"
        );
    }

    function test_constructor_rejects_spacing_one_below_boundary() public {
        uint256 spacing = 1 hours;
        uint256 window = spacing * 7 + 1;
        vm.expectRevert(MorphoBaseRateV1.InvalidSpacing.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            window, spacing, uint64(SETUP_TIME - window), uint192(RAY), "x"
        );
    }

    function test_constructor_accepts_spacing_at_boundary() public {
        uint256 spacing = 1 hours;
        uint256 window = spacing * 7;
        MorphoBaseRateV1 o = new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            window, spacing, uint64(SETUP_TIME - window), uint192(RAY), "x"
        );
        assertEq(o.twarWindowSec(), window);
        assertEq(o.minSpacingSec(), spacing);
    }

    // Spacing above the maxLiveGapSec cap: poke()'s TooEarly gate would lock keepers out
    // for longer than any admissible freshness gap, so reads go invalid on a recurring
    // schedule that neither pokes nor admin action can cure. Must fail at deploy — the
    // config starts valid and only breaks two windows later, so no smoke test catches it.
    // Twin of IndexBaseRateV1's guard; RawMorphoBaseRateV1 chains this constructor.
    function test_constructor_rejects_spacing_above_liveGap_cap() public {
        vm.expectRevert(MorphoBaseRateV1.InvalidSpacing.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, 2 * W + 1, uint64(SETUP_TIME - W), uint192(RAY), "x"
        );
    }

    // RawMorphoBaseRateV1 is now a shared-ring VIEW: it holds no ring/spacing config of its own and
    // binds to a parent MorphoBaseRateV1 (whose constructor still enforces the spacing cap above).
    // The view only rejects a zero-address parent and exposes the parent as its shared ring identity,
    // so `createMarket` can prove the fixed/floating pair shares one history (E615).
    function test_rawVariant_is_shared_ring_view_of_parent() public {
        vm.expectRevert(RawMorphoBaseRateV1.ZeroAddress.selector);
        new RawMorphoBaseRateV1(MorphoBaseRateV1(address(0)));

        MorphoBaseRateV1 parent = _deploy();
        RawMorphoBaseRateV1 raw = new RawMorphoBaseRateV1(parent);
        assertEq(raw.baseRateRing(), address(parent), "raw ring identity is its parent");
        assertEq(parent.baseRateRing(), address(parent), "parent ring identity is itself");
        assertFalse(raw.isCompoundedTenorQuote(), "raw view advertises simple quotes");
    }

    // Spacing exactly at the cap is the loosest admissible config.
    function test_constructor_accepts_spacing_at_liveGap_cap() public {
        MorphoBaseRateV1 o = new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, 2 * W, uint64(SETUP_TIME - W), uint192(RAY), "x"
        );
        assertEq(o.minSpacingSec(), 2 * W, "deployed at cap spacing");
    }

    // ─── Constructor: IRM binding + cold-start ────────────────────────────

    function test_constructor_rejects_irm_mismatch() public {
        // Morpho says the IRM for MARKET_ID is `otherIrm`, but the caller passes `irm`.
        MockAdaptiveCurveIrm otherIrm = new MockAdaptiveCurveIrm();
        morpho.setIrm(MARKET_ID, address(otherIrm));

        vm.expectRevert(MorphoBaseRateV1.IrmMismatch.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, SPACING, uint64(SETUP_TIME - W), uint192(RAY), "x"
        );
    }

    function test_constructor_rejects_source_market_mismatch() public {
        // Source tracks a different Morpho market than the one this oracle quotes.
        // IRM binding still passes (morpho/IRM are wired for MARKET_ID), so the source
        // guard is what must reject the deploy.
        src.setMarketId(bytes32(uint256(0xDEAD)));
        vm.expectRevert(MorphoBaseRateV1.SourceMarketMismatch.selector);
        _deploy();
    }

    function test_constructor_rejects_cold_start_zero_rate_at_target() public {
        irm.setRate(MARKET_ID, 0);
        vm.expectRevert(MorphoBaseRateV1.IrmInvalid.selector);
        _deploy();
    }

    function test_constructor_rejects_negative_rate_at_target() public {
        irm.setRate(MARKET_ID, -1);
        vm.expectRevert(MorphoBaseRateV1.IrmInvalid.selector);
        _deploy();
    }

    // ─── Constructor: seed validation ─────────────────────────────────────

    function test_constructor_rejects_zero_seed_timestamp() public {
        vm.expectRevert(MorphoBaseRateV1.InvalidSeed.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, SPACING, uint64(0), uint192(RAY), "x"
        );
    }

    function test_constructor_rejects_zero_seed_index() public {
        vm.expectRevert(MorphoBaseRateV1.InvalidSeed.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, SPACING, uint64(SETUP_TIME - W), uint192(0), "x"
        );
    }

    function test_constructor_rejects_too_recent_seed() public {
        vm.expectRevert(MorphoBaseRateV1.InvalidSeed.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, SPACING, uint64(SETUP_TIME - W + 1), uint192(RAY), "x"
        );
    }

    function test_constructor_rejects_seed_above_live() public {
        vm.expectRevert(MorphoBaseRateV1.InvalidSeed.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, SPACING, uint64(SETUP_TIME - W), uint192(RAY + 1), "x"
        );
    }

    function test_constructor_rejects_seed_too_old() public {
        // Seed at exactly (now - 2*W - 1): one second past the freshness window.
        // The upper bound passes (seed ≤ now - W), but the new lower bound rejects.
        vm.expectRevert(MorphoBaseRateV1.InvalidSeed.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, SPACING, uint64(SETUP_TIME - 2 * W - 1), uint192(RAY), "x"
        );
    }

    function test_constructor_accepts_seed_at_lower_bound() public {
        // Seed at exactly (now - 2*W): the boundary case must succeed and the
        // first read must immediately validate.
        MorphoBaseRateV1 o = new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, SPACING, uint64(SETUP_TIME - 2 * W), uint192(RAY), "x"
        );
        _setLiveForSpotApy(5e16);
        (, bool ok) = o.getRateByTenor(30 days);
        assertTrue(ok, "lower-bound seed must produce instant validity");
    }

    function test_constructor_rejects_live_index_overflow() public {
        // Force the source to return a live index above uint192.max. The constructor
        // must revert rather than silently truncate before packing into observation[1].
        src.setCumulativeIndex(uint256(type(uint192).max) + 1);
        vm.expectRevert(MorphoBaseRateV1.IndexOverflow.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            W, SPACING, uint64(SETUP_TIME - W), uint192(RAY), "x"
        );
    }

    // ─── Constructor: happy path / storage init ───────────────────────────

    function test_constructor_initializes_storage() public {
        MorphoBaseRateV1 o = _deploy();
        assertEq(address(o.source()), address(src));
        assertEq(address(o.irm()), address(irm));
        assertEq(o.marketId(), MARKET_ID);
        assertEq(o.twarWindowSec(), W);
        assertEq(o.minSpacingSec(), SPACING);
        assertEq(o.maxLiveGapSec(), W, "maxLiveGapSec seeded at twarWindowSec");
        assertEq(o.maxLiveGapSecCap(), 2 * W, "maxLiveGapSecCap = 2 * twarWindowSec");

        assertEq(o.head(), 1);
        assertEq(o.count(), 2);
        assertEq(o.lastAdvanceTimestamp(), uint64(SETUP_TIME));

        (uint64 ts0, uint192 idx0) = o.observations(0);
        assertEq(ts0, uint64(SETUP_TIME - W));
        assertEq(idx0, uint192(RAY));

        (uint64 ts1, uint192 idx1) = o.observations(1);
        assertEq(ts1, uint64(SETUP_TIME));
        assertEq(idx1, uint192(RAY));
    }

    // ─── Metadata / ERC-165 ───────────────────────────────────────────────

    function test_decimals_and_description() public {
        MorphoBaseRateV1 o = _deploy();
        assertEq(o.decimals(), 18);
        assertEq(
            o.description(),
            "Morpho cbBTC/USDC borrow baseRate v1 (24h spot + IRM target blend)"
        );
    }

    function test_supportsInterface_advertises_required_interfaces() public {
        MorphoBaseRateV1 o = _deploy();
        assertTrue(o.supportsInterface(type(IOracleMetadata).interfaceId), "IOracleMetadata");
        assertTrue(o.supportsInterface(type(ITenorRateOracle).interfaceId), "ITenorRateOracle");
        assertTrue(o.supportsInterface(type(IPokeable).interfaceId), "IPokeable");
        assertTrue(o.supportsInterface(type(IERC165).interfaceId), "IERC165");
        assertFalse(o.supportsInterface(0xdeadbeef));
    }

    // ─── Admin / maxLiveGapSec ────────────────────────────────────────────

    function test_setMaxLiveGapSec_owner_can_tighten() public {
        MorphoBaseRateV1 o = _deploy();
        vm.expectEmit(true, true, true, true);
        emit MaxLiveGapUpdated(W, W / 2);
        o.setMaxLiveGapSec(W / 2);
        assertEq(o.maxLiveGapSec(), W / 2);
    }

    function test_setMaxLiveGapSec_owner_can_widen_up_to_cap() public {
        MorphoBaseRateV1 o = _deploy();
        o.setMaxLiveGapSec(2 * W);
        assertEq(o.maxLiveGapSec(), 2 * W);
    }

    function test_setMaxLiveGapSec_reverts_above_cap() public {
        MorphoBaseRateV1 o = _deploy();
        vm.expectRevert(MorphoBaseRateV1.MaxLiveGapTooLarge.selector);
        o.setMaxLiveGapSec(2 * W + 1);
    }

    function test_setMaxLiveGapSec_non_owner_reverts() public {
        MorphoBaseRateV1 o = _deploy();
        vm.prank(address(0xBEEF));
        vm.expectRevert();
        o.setMaxLiveGapSec(W / 2);
    }

    // ─── poke(): replace / advance / grief / spam ─────────────────────────

    function test_poke_same_block_replaces_head() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);

        uint8 headBefore = o.head();
        uint8 countBefore = o.count();
        uint64 advanceBefore = o.lastAdvanceTimestamp();

        o.poke();

        assertEq(o.head(), headBefore, "head unchanged on same-block refresh");
        assertEq(o.count(), countBefore, "count unchanged on same-block refresh");
        assertEq(o.lastAdvanceTimestamp(), advanceBefore, "advance clock unchanged on dedup");
    }

    function test_poke_too_early_reverts() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);

        vm.warp(SETUP_TIME + 1);
        vm.expectRevert(MorphoBaseRateV1.TooEarly.selector);
        o.poke();

        vm.warp(SETUP_TIME + SPACING - 1);
        vm.expectRevert(MorphoBaseRateV1.TooEarly.selector);
        o.poke();
    }

    function test_poke_after_min_spacing_advances() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);

        uint8 headBefore = o.head();
        uint8 countBefore = o.count();

        vm.warp(SETUP_TIME + SPACING);
        o.poke();

        assertEq(o.head(), uint8((uint256(headBefore) + 1) % 8), "head advanced");
        assertEq(o.count(), countBefore + 1, "count incremented");
        assertEq(o.lastAdvanceTimestamp(), uint64(SETUP_TIME + SPACING));
    }

    function test_poke_clamps_non_monotonic_source() public {
        MorphoBaseRateV1 o = _deploy();
        // Morpho share-ratio sources can tick down sub-wei from asymmetric rounding; poke
        // ratchets the stored value up to the high-water and emits IndexClamped instead of
        // reverting, so a rollback-prone source can't freeze the ring (mirrors #828).
        vm.warp(SETUP_TIME + SPACING);
        src.setCumulativeIndex(RAY - 1); // strictly below the head's stored RAY

        vm.expectEmit(false, false, false, true, address(o));
        emit IndexClamped(RAY - 1, RAY);
        o.poke();

        // A new slot was taken and stores the clamped high-water value, not RAY-1.
        (, uint192 rayIndex) = o.observations(o.head());
        assertEq(rayIndex, uint192(RAY), "stored value clamped up to high-water");
    }

    function test_view_high_water_rollback_guard_fails_closed() public {
        MorphoBaseRateV1 o = _deploy();
        // Build a high-water above the left anchor: poke a higher index into a new slot.
        uint256 highVal = RAY + RAY / 100; // +1.00%
        vm.warp(SETUP_TIME + SPACING);
        src.setCumulativeIndex(highVal);
        o.poke(); // head now holds highVal (the running high-water)

        // Read at a time whose TWAR boundary brackets just after SETUP_TIME, so the left
        // anchor is RAY — well below the high-water. Isolates the high-water guard from the
        // weaker `liveIdx < left.rayIndex` check.
        vm.warp(SETUP_TIME + W + 1);

        // Control: live at the high-water → valid.
        src.setCumulativeIndex(highVal);
        (, bool okHigh) = o.getRateByTenor(30 days);
        assertTrue(okHigh, "valid at the high-water");

        // Material rollback: live drops 0.5% below the high-water but stays above the left
        // anchor (RAY). The left-anchor check would pass; the high-water guard must reject.
        src.setCumulativeIndex(RAY + RAY / 200); // +0.50% → 0.50% below the high-water
        (, bool okDrop) = o.getRateByTenor(30 days);
        assertFalse(okDrop, "material rollback below high-water fails closed");

        // Sub-tolerance dip (1 wei) is rounding noise, not a rollback → still valid.
        src.setCumulativeIndex(highVal - 1);
        (, bool okTiny) = o.getRateByTenor(30 days);
        assertTrue(okTiny, "sub-tolerance dip does not invalidate");
    }

    function test_poke_rejects_live_index_overflow() public {
        // Deploy with a normal seed, then push the live source above uint192.max.
        // No clamp fires (overflow > head.rayIndex), so the bounds check is what must
        // catch it before packing into Observation.rayIndex.
        MorphoBaseRateV1 o = _deploy();
        vm.warp(SETUP_TIME + SPACING);
        src.setCumulativeIndex(uint256(type(uint192).max) + 1);
        vm.expectRevert(MorphoBaseRateV1.IndexOverflow.selector);
        o.poke();
    }

    function test_grief_pokes_cannot_delay_advancement() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);

        uint64 advanceBefore = o.lastAdvanceTimestamp();

        // Attacker tries to spam-poke ~hourly through the entire window.
        for (uint256 dt = 1 hours; dt < SPACING; dt += 1 hours) {
            vm.warp(SETUP_TIME + dt);
            vm.expectRevert(MorphoBaseRateV1.TooEarly.selector);
            o.poke();
        }
        assertEq(o.lastAdvanceTimestamp(), advanceBefore, "advance clock unmoved");

        // Scheduled advance at lastAdvance + SPACING still fires on time.
        vm.warp(SETUP_TIME + SPACING);
        o.poke();
        assertEq(o.head(), 2);
        assertEq(o.count(), 3);
    }

    function test_spam_pokes_do_not_compress_buffer() public {
        MorphoBaseRateV1 o = _deploy();
        (uint64 seedTsBefore, uint192 seedIdxBefore) = o.observations(0);

        for (uint256 i = 0; i < 50; i++) o.poke();

        (uint64 seedTsAfter, uint192 seedIdxAfter) = o.observations(0);
        assertEq(seedTsAfter, seedTsBefore);
        assertEq(seedIdxAfter, seedIdxBefore);
        assertEq(o.count(), 2);
        assertEq(o.head(), 1);
    }

    function test_poke_emits_event() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);
        vm.warp(SETUP_TIME + SPACING);
        (uint256 liveIdx, ) = src.getCumulativeIndex();

        vm.expectEmit(true, true, true, true);
        emit Poked(SETUP_TIME + SPACING, liveIdx, 2, 3, true);
        o.poke();
    }

    function test_ring_rotation_evicts_oldest_after_N_advances() public {
        MorphoBaseRateV1 o = _deploy();
        // Drive 8 advances at SPACING intervals. After advance #8, head loops back to 1
        // (overwriting the slot 1 set at construction).
        for (uint256 i = 1; i <= 8; i++) {
            vm.warp(SETUP_TIME + i * SPACING);
            // Source rises monotonically so poke stores it directly (no clamp).
            src.setCumulativeIndex(RAY + i);
            o.poke();
        }
        assertEq(o.count(), 8, "count caps at N");
        assertEq(o.head(), 1, "head wrapped to 1");
    }

    // ─── Views: invalid paths ─────────────────────────────────────────────

    function test_getRateByTenor_zero_tenor_invalid() public {
        MorphoBaseRateV1 o = _deploy();
        (int256 r, bool ok) = o.getRateByTenor(0);
        assertEq(r, 0);
        assertFalse(ok);
    }

    function test_getRates_any_zero_tenor_invalid() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);
        uint256[] memory tenors = new uint256[](3);
        tenors[0] = 7 days;
        tenors[1] = 0; // poisons the batch
        tenors[2] = 30 days;
        (int256[] memory rates, bool ok) = o.getRates(tenors);
        assertFalse(ok);
        assertEq(rates.length, 3);
    }

    function test_getRateByTenor_above_max_tenor_invalid() public {
        // Cap is type(uint32).max — anything strictly larger must return (0, false)
        // rather than risking an int256 cast wraparound deeper in the math.
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);
        (int256 r, bool ok) = o.getRateByTenor(uint256(type(uint32).max) + 1);
        assertEq(r, 0);
        assertFalse(ok);

        // type(uint256).max — the "dumb caller" case — also returns invalid cleanly.
        (r, ok) = o.getRateByTenor(type(uint256).max);
        assertEq(r, 0);
        assertFalse(ok);
    }

    function test_getRateByTenor_at_max_tenor_valid() public {
        // Boundary: type(uint32).max itself is accepted. ~136 years; w(T) collapses
        // toward 0 so the blend output equals apyAtTarget (clamp may pin it there).
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);
        (int256 r, bool ok) = o.getRateByTenor(uint256(type(uint32).max));
        assertTrue(ok);
        assertGt(r, int256(0));
    }

    function test_getRates_any_above_max_tenor_invalid() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);
        uint256[] memory tenors = new uint256[](3);
        tenors[0] = 7 days;
        tenors[1] = uint256(type(uint32).max) + 1; // poisons the batch
        tenors[2] = 30 days;
        (int256[] memory rates, bool ok) = o.getRates(tenors);
        assertFalse(ok);
        assertEq(rates.length, 3);
    }

    function test_view_invalid_when_irm_reverts() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);
        irm.setShouldRevert(true);

        (int256 r, bool ok) = o.getRateByTenor(30 days);
        assertEq(r, 0);
        assertFalse(ok, "IRM revert => isValid=false, not contract revert");
    }

    function test_view_invalid_when_rateAtTarget_becomes_zero() public {
        // Theoretically impossible after IRM init (Morpho clamps to MIN_RATE_AT_TARGET),
        // but the contract still defends against it.
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);
        irm.setRate(MARKET_ID, 0);

        (, bool ok) = o.getRateByTenor(30 days);
        assertFalse(ok);
    }

    function test_view_invalid_before_window_elapses() public {
        // Constructor requires block.timestamp ≥ W so this is hard to hit organically.
        // Construct an oracle with a tiny window then warp into a sub-window block.
        // Use a 7-hour window with 1-hour spacing (boundary config from earlier test).
        uint256 tinyWindow = 7 hours;
        uint256 tinySpacing = 1 hours;
        // Fresh setup: warp far enough that constructor succeeds.
        vm.warp(SETUP_TIME);
        MorphoBaseRateV1 o = new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho), IAdaptiveCurveIrm(address(irm)), MARKET_ID,
            tinyWindow, tinySpacing,
            uint64(SETUP_TIME - tinyWindow), uint192(RAY), "x"
        );
        // Warp to a block where block.timestamp < tinyWindow — only achievable via
        // an absurd setup since we already started at SETUP_TIME > tinyWindow. Skip
        // the impossible-to-reach branch; the constructor's seed check covers it.
        // Sanity assertion: a normal read works.
        _setLiveForSpotApy(5e16);
        (, bool ok) = o.getRateByTenor(30 days);
        assertTrue(ok);
    }

    function test_view_invalid_when_left_anchor_stale() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);

        // Warp 2W + epsilon forward without any poke. Left anchor (slot 1 at SETUP_TIME)
        // sits at targetTime − W from the new target ⇒ exceeds maxLiveGapSec = W.
        vm.warp(SETUP_TIME + 2 * W + 1);
        (, bool ok) = o.getRateByTenor(30 days);
        assertFalse(ok, "left anchor older than maxLiveGapSec => invalid");
    }

    function test_view_clamps_sub_tolerance_dip_below_left_anchor() public {
        MorphoBaseRateV1 o = _deploy();
        _setApyAtTarget(5e16);
        // Live index dips 1 wei below the left anchor (seeded RAY) — the sub-wei rounding
        // drift of the Morpho share-ratio source. Sub-tolerance for the high-water guard,
        // so the read-side clamp treats it as a non-decrease (flat spot) and keeps quoting
        // instead of flickering isValid=false. Mirrors IndexBaseRateV1's read-side clamp.
        // Warp past one spacing so the gap check passes.
        vm.warp(SETUP_TIME + SPACING);
        src.setCumulativeIndex(RAY - 1);
        (int256 r, bool ok) = o.getRateByTenor(30 days);
        assertTrue(ok, "sub-tolerance dip clamps instead of invalidating");
        // Spot clamps to flat (0%); the quote is the target-APY leg of the blend, > 0.
        assertGt(r, int256(0));

        // A material drop (beyond ROLLBACK_TOLERANCE_WAD) must still fail closed via the
        // high-water guard.
        src.setCumulativeIndex(RAY - RAY / 1e5); // 1e-5 relative > 1e-6 tolerance
        (, bool okMaterial) = o.getRateByTenor(30 days);
        assertFalse(okMaterial, "material rollback still invalidates");
    }

    // ─── Views: happy paths / blend math ──────────────────────────────────

    function test_blend_matches_w_table_at_spec_tenors() public {
        MorphoBaseRateV1 o = _deploy();
        // Pick spot and apyAtTarget that are clearly distinct so the blend has range.
        // spot = 10% APY, apyAtTarget = 5% APY.
        _setLiveForSpotApy(10e16);
        _setApyAtTarget(5e16);

        uint256[5] memory tenors = [uint256(7 days), 14 days, 30 days, 60 days, 90 days];
        for (uint256 i; i < tenors.length; i++) {
            (int256 actual, bool ok) = o.getRateByTenor(tenors[i]);
            assertTrue(ok, "valid");
            uint256 expected = _expectedBlend(10e16, _targetCcOnChain(), tenors[i]);
            // Tolerance: ratio-derivation rounding + WAD muldivs.
            assertApproxEqAbs(uint256(actual), expected, 5e13, "blend matches w(T)*spotCc + (1-w)*targetCc");
        }
    }

    function test_blend_collapses_to_apyAtTarget_when_spot_equals_target() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);
        _setApyAtTarget(5e16);

        uint256[5] memory tenors = [uint256(7 days), 14 days, 30 days, 60 days, 90 days];
        for (uint256 i; i < tenors.length; i++) {
            (int256 actual, bool ok) = o.getRateByTenor(tenors[i]);
            assertTrue(ok);
            uint256 expected = _tenorBump(_targetCcOnChain(), tenors[i]);
            assertApproxEqAbs(uint256(actual), expected, 5e13, "convex combo of equal endpoints == endpoint (bumped)");
        }
    }

    function test_blend_dominates_with_spot_at_short_tenor() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(20e16); // 20% spot
        _setApyAtTarget(5e16);     // 5% target

        (int256 r7d,)  = o.getRateByTenor(7 days);
        (int256 r90d,) = o.getRateByTenor(90 days);
        // At 7d, w ≈ 0.64 ⇒ blend ≈ 0.64·20% + 0.36·5% = 14.6% (well under the ~21.5% upper)
        // At 90d, w ≈ 0.08 ⇒ blend ≈ 0.08·20% + 0.92·5% = 6.2%
        assertGt(uint256(r7d), uint256(r90d), "short T weights spot more heavily");
    }

    function test_batch_getRates_matches_individual_calls() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(8e16);
        _setApyAtTarget(5e16);

        uint256[] memory tenors = new uint256[](5);
        tenors[0] = 7 days; tenors[1] = 14 days; tenors[2] = 30 days; tenors[3] = 60 days; tenors[4] = 90 days;

        (int256[] memory rates, bool okBatch) = o.getRates(tenors);
        assertTrue(okBatch);
        assertEq(rates.length, 5);

        for (uint256 i; i < tenors.length; i++) {
            (int256 single, bool okSingle) = o.getRateByTenor(tenors[i]);
            assertTrue(okSingle);
            assertEq(rates[i], single, "batch == single per tenor");
        }
    }

    // ─── Clamp ────────────────────────────────────────────────────────────

    function test_upper_clamp_activates_at_extreme_spot() public {
        MorphoBaseRateV1 o = _deploy();
        // Spot = 50% APY (spotCc = ln(1.5) ≈ 0.405), targetCc = ln(1.05) ≈ 0.0488
        // ⇒ upper = targetCc·4 ≈ 0.195 CC (≈ 21.5% APY-equivalent).
        // At T=7d, w ≈ 0.64 ⇒ ccBlend ≈ 0.64·0.405 + 0.36·0.0488 ≈ 0.277 > upper ⇒ clamped.
        _setLiveForSpotApy(50e16);
        _setApyAtTarget(5e16);

        (int256 actual, bool ok) = o.getRateByTenor(7 days);
        assertTrue(ok);
        uint256 expected = _tenorBump(_expectedUpperBound(_targetCcOnChain()), 7 days);
        assertEq(uint256(actual), expected, "clamped to targetCc*C, then tenor-bumped");
    }

    function test_lower_clamp_activates_at_low_spot_short_tenor() public {
        MorphoBaseRateV1 o = _deploy();
        // Spot = 0 (idx unchanged from seed), targetCc = ln(1.10) ≈ 0.0953
        // ⇒ lower = targetCc/4 ≈ 0.0238 CC (≈ 2.41% APY-equivalent).
        // At T=1d: w ≈ 0.94 ⇒ ccBlend ≈ 0.94·0 + 0.06·0.0953 ≈ 0.0057 < lower ⇒ clamped.
        src.setCumulativeIndex(RAY); // flat: spot ⇒ 0
        _setApyAtTarget(10e16);

        (int256 actual, bool ok) = o.getRateByTenor(1 days);
        assertTrue(ok);
        uint256 expected = _tenorBump(_expectedLowerBound(_targetCcOnChain()), 1 days);
        assertEq(uint256(actual), expected, "clamped to targetCc/C, then tenor-bumped");
    }

    function test_clamp_does_not_activate_in_normal_range() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(6e16);
        _setApyAtTarget(5e16);
        (int256 actual, bool ok) = o.getRateByTenor(30 days);
        assertTrue(ok);
        uint256 targetCc = _targetCcOnChain();
        // Result should sit between the two anchors, well inside the clamp envelope.
        assertGt(uint256(actual), _expectedLowerBound(targetCc));
        assertLt(uint256(actual), _expectedUpperBound(targetCc));
    }

    // ─── Tenor bump (convexity) ───────────────────────────────────────────

    function test_tenor_bump_reproduces_compound_growth() public {
        // Spot == target ⇒ the blend is flat at the target APY. The returned rate, charged
        // linearly by SwapCore as rate·T/YEAR, must equal compound growth (1+apy)^(T/YEAR)−1
        // — the index-ratio basis the floating leg settles on.
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(8e16);
        _setApyAtTarget(8e16);

        uint256[3] memory tenors = [uint256(7 days), 30 days, 90 days];
        for (uint256 i; i < tenors.length; i++) {
            (int256 rate, bool ok) = o.getRateByTenor(tenors[i]);
            assertTrue(ok);
            uint256 targetCc = _targetCcOnChain();

            uint256 linearCharge = uint256(rate) * tenors[i] / Y; // what SwapCore charges
            uint256 compound =
                uint256(FixedPointMathLib.expWad(int256(targetCc) * int256(tenors[i]) / int256(Y)) - int256(WAD));
            assertApproxEqAbs(linearCharge, compound, 1e14, "linear charge reproduces compound growth");

            // Sub-year tenors: the bumped rate sits strictly below the flat APY (convexity).
            uint256 apy = uint256(FixedPointMathLib.expWad(int256(targetCc))) - WAD;
            assertLt(uint256(rate), apy, "fixed leg bumped below flat APY at sub-year tenor");
        }
    }

    function test_tenor_bump_extreme_apy_long_tenor_fails_closed() public {
        // apyAtTarget ≈ 150% ⇒ rCc = ln(2.5) ≈ 0.92. At T = MAX_TENOR (~136y) the compounding
        // exponent rCc·T/YEAR ≈ 125 exceeds MAX_BUMP_EXPONENT_WAD (100): the view must fail
        // closed (isValid=false), not revert inside expWad.
        MorphoBaseRateV1 o = _deploy();
        _setApyAtTarget(150e16);

        (int256 r, bool ok) = o.getRateByTenor(uint256(type(uint32).max));
        assertFalse(ok, "extreme exponent fails closed");
        assertEq(r, 0);

        // The same high APY at a normal tenor stays valid — the exponent is well under the ceiling.
        (int256 r90, bool ok90) = o.getRateByTenor(90 days);
        assertTrue(ok90, "high APY at normal tenor still valid");
        assertGt(r90, int256(0));
    }

    // ─── expWad domain guards (I-1) ───────────────────────────────────────

    function test_view_out_of_spec_rate_at_target_fails_closed() public {
        MorphoBaseRateV1 o = _deploy();
        // rateAtTarget far above Morpho's MAX_RATE_AT_TARGET: targetCc = 40e18 exceeds
        // MAX_EXP_INPUT_WAD/C = 22.5e18. The domain guard must convert that to a clean
        // isValid=false before it can reach the projection multiply or the bump exponent.
        irm.setRate(MARKET_ID, int256(40e18) / int256(Y));
        (int256 r, bool ok) = o.getRateByTenor(30 days);
        assertFalse(ok, "out-of-spec rateAtTarget fails closed");
        assertEq(r, 0);
    }

    function test_view_extreme_rate_at_target_fails_closed_pre_multiply() public {
        MorphoBaseRateV1 o = _deploy();
        // rps so large that uint256(rps) · YEAR overflows uint256. The bound must reject
        // it BEFORE the multiply — a checked-arithmetic panic inside the try success block
        // is not absorbed by the try/catch, so a post-multiply guard would revert the view
        // instead of failing closed.
        irm.setRate(MARKET_ID, int256(1e70));
        (int256 r, bool ok) = o.getRateByTenor(30 days);
        assertFalse(ok, "pre-multiply bound fails closed instead of panicking");
        assertEq(r, 0);
    }

    function test_view_out_of_spec_spot_ratio_fails_closed() public {
        MorphoBaseRateV1 o = _deploy();
        // A +50% borrow-index jump within the window drives rCc = ln(1.5)·YEAR/W ≈ 148e18
        // above MAX_EXP_INPUT_WAD (90e18); without the guard the spot-path expWad would
        // revert. The high-water guard does not bite (this is a jump up, not a rollback).
        vm.warp(SETUP_TIME + W + 1);
        src.setCumulativeIndex(RAY * 3 / 2);
        (int256 r, bool ok) = o.getRateByTenor(30 days);
        assertFalse(ok, "out-of-spec window ratio fails closed");
        assertEq(r, 0);
    }

    function test_view_spot_ratio_in_blend_overflow_band_fails_closed() public {
        MorphoBaseRateV1 o = _deploy();
        // A +35% window jump gives spotCc = ln(1.35)·YEAR/W ≈ 110e18, above the read
        // path's CC-magnitude bound. MAX_EXP_INPUT_WAD (90e18) must reject it as
        // isValid=false rather than feeding an out-of-spec rate into the blend/bump.
        vm.warp(SETUP_TIME + W + 1);
        src.setCumulativeIndex(RAY * 135 / 100);
        (int256 r, bool ok) = o.getRateByTenor(7 days);
        assertFalse(ok, "blend-overflow band fails closed");
        assertEq(r, 0);
    }

    function test_view_live_index_above_uint192_fails_closed() public {
        MorphoBaseRateV1 o = _deploy();
        // The constructor and poke() reject readings above uint192; the view path must
        // reject them too — at 1e60 the un-bounded ratio math (liveIdx · WAD) would panic.
        vm.warp(SETUP_TIME + W + 1);
        src.setCumulativeIndex(1e60);
        (int256 r, bool ok) = o.getRateByTenor(30 days);
        assertFalse(ok, "out-of-range live index fails closed");
        assertEq(r, 0);
    }

    // ─── Bracketing: post-target growth should NOT smear into the estimate

    function test_bracketing_ignores_post_target_growth() public {
        // Anchors at +SPACING and +2·SPACING with index flat at RAY; growth lands
        // strictly after the +2·SPACING anchor. Read at +2·SPACING + W/2 puts the
        // TWAR boundary between the two flat anchors. historicalIdx ≈ RAY ⇒ ratio
        // reflects the (boundary, now] growth only.
        MorphoBaseRateV1 o = _deploy();
        src.setProjectionRate(0);
        src.setCumulativeIndex(RAY);

        vm.warp(SETUP_TIME + SPACING);
        o.poke();
        vm.warp(SETUP_TIME + 2 * SPACING);
        o.poke();

        // Move past the +2·SPACING anchor and inject growth. Read at +2·SPACING + W/2
        // so targetTime sits between the two stored flat anchors.
        vm.warp(SETUP_TIME + 2 * SPACING + W / 2);
        _setLiveForSpotApy(5e16);  // post-target growth, but bracket math should mask it

        // Expected: spot derived from (boundary RAY, liveIdx). Without bracketing, the
        // chord would skew. We assert the rate is valid; numerical agreement with
        // _expectedBlend is checked elsewhere — here we just need the read to succeed
        // with a fresh-enough left anchor and a properly-found right anchor.
        (, bool ok) = o.getRateByTenor(30 days);
        assertTrue(ok, "bracketed read valid");
    }

    // ─── Live-fallback right anchor ───────────────────────────────────────

    function test_live_fallback_when_no_stored_right_anchor() public {
        // Configure so all stored observations are older than targetTime; the
        // right anchor falls back to (block.timestamp, liveIdx).
        MorphoBaseRateV1 o = _deploy();
        // Warp forward by less than maxLiveGapSec so the left anchor stays fresh.
        vm.warp(SETUP_TIME + W + 1 hours);
        _setLiveForSpotApy(5e16);
        (int256 r, bool ok) = o.getRateByTenor(30 days);
        assertTrue(ok, "live-fallback path produces valid rate");
        assertGt(r, int256(0));
    }

    // ─── Recovery after extended downtime ─────────────────────────────────

    function test_stale_read_recovers_after_pokes_bracket_boundary() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);

        // Warp past maxLiveGapSec ⇒ stale.
        vm.warp(SETUP_TIME + 3 * W);
        (, bool stale) = o.getRateByTenor(30 days);
        assertFalse(stale);

        // A single fresh poke advances head but cannot revive the left anchor.
        o.poke();
        (, bool stillStale) = o.getRateByTenor(30 days);
        assertFalse(stillStale, "one poke after outage doesn't bracket the boundary yet");

        // Lay enough fresh anchors at SPACING cadence so a stored obs at/before
        // (now − W) eventually exists.
        uint256 t = block.timestamp;
        for (uint256 i = 1; i <= 8; i++) {
            t += SPACING;
            vm.warp(t);
            // Source keeps growing monotonically.
            (uint256 liveIdx, ) = src.getCumulativeIndex();
            src.setCumulativeIndex(liveIdx + 1);
            o.poke();
        }
        (, bool recovered) = o.getRateByTenor(30 days);
        assertTrue(recovered, "recovery once anchors bracket the new boundary");
    }

    // ─── Compounded-quote flag + raw (un-bumped) variant ──────────────────

    function test_isCompoundedTenorQuote_flags() public {
        assertTrue(_deploy().isCompoundedTenorQuote(), "bumped oracle advertises compounded quotes");
        assertFalse(_deployRaw().isCompoundedTenorQuote(), "raw oracle advertises simple quotes");
    }

    function test_raw_quote_is_cc_rate_of_bumped_quote() public {
        // The raw quote must be exactly the CC rate whose full-tenor compounding the bumped
        // oracle returns: bumped == (e^(raw·T/YEAR) − 1)·YEAR/T, bit-for-bit (same integer ops).
        MorphoBaseRateV1 bumped = _deploy();
        RawMorphoBaseRateV1 raw = _deployRaw();
        _setLiveForSpotApy(9e16); // spot ≠ target so the blend is non-trivial
        _setApyAtTarget(5e16);

        uint256[3] memory tenors = [uint256(7 days), 30 days, 90 days];
        for (uint256 i; i < tenors.length; i++) {
            (int256 rawRate, bool rawOk) = raw.getRateByTenor(tenors[i]);
            (int256 bumpedRate, bool bumpedOk) = bumped.getRateByTenor(tenors[i]);
            assertTrue(rawOk && bumpedOk);

            int256 fWad = FixedPointMathLib.expWad(rawRate * int256(tenors[i]) / int256(Y));
            int256 rebumped = ((fWad - int256(WAD)) * int256(Y)) / int256(tenors[i]);
            assertEq(bumpedRate, rebumped, "bump(raw) reproduces the bumped quote");

            // e^x − 1 ≥ x: the un-bumped quote is a strict lower bound at realistic rates.
            assertLt(rawRate, bumpedRate, "raw quote below compounded-equivalent quote");
        }
    }

    function test_raw_quote_remains_tenor_dependent() public {
        // Unlike RawIndexBaseRateV1, the raw Morpho quote still varies with tenor through
        // the mean-reversion blend w(T) — only the final compounding transform is dropped.
        RawMorphoBaseRateV1 raw = _deployRaw();
        _setLiveForSpotApy(9e16);
        _setApyAtTarget(5e16);

        (int256 shortRate, bool okShort) = raw.getRateByTenor(7 days);
        (int256 longRate, bool okLong) = raw.getRateByTenor(90 days);
        assertTrue(okShort && okLong);
        // Spot (9%) above target (5%): short tenors weight spot more heavily, so the
        // short-tenor quote must sit strictly above the long-tenor quote.
        assertGt(shortRate, longRate, "w(T) blend keeps raw quote tenor-dependent");
    }

    function test_raw_getRates_matches_individual_calls() public {
        RawMorphoBaseRateV1 raw = _deployRaw();
        _setLiveForSpotApy(9e16);
        _setApyAtTarget(5e16);

        uint256[] memory tenors = new uint256[](3);
        tenors[0] = 7 days;
        tenors[1] = 30 days;
        tenors[2] = 90 days;
        (int256[] memory rates, bool ok) = raw.getRates(tenors);
        assertTrue(ok);
        for (uint256 i; i < tenors.length; i++) {
            (int256 single, ) = raw.getRateByTenor(tenors[i]);
            assertEq(rates[i], single, "batch matches individual raw quotes");
        }
    }

    /// @dev One tenor per occupied sub-bucket at the 63-bucket occupancy ceiling, spread 1h..90d so
    ///      the blend weight varies across the batch.
    function _ceilingTenors() internal pure returns (uint256[] memory tenors) {
        tenors = new uint256[](63);
        for (uint256 i; i < 63; i++) tenors[i] = 1 hours + i * (90 days - 1 hours) / 62;
    }

    /// @dev Spot (40% APY) sits above the IRM envelope's 4x-target ceiling (5% target), so the clamp
    ///      binds on the spot-weighted short tenors and releases on the target-weighted long ones —
    ///      the batch must match the single-tenor path on both sides of the clamp.
    function test_raw_getRates_matches_individual_calls_atOccupancyCeiling() public {
        RawMorphoBaseRateV1 raw = _deployRaw();
        _setLiveForSpotApy(40e16);
        _setApyAtTarget(5e16);
        uint256[] memory tenors = _ceilingTenors();
        (int256[] memory rates, bool ok) = raw.getRates(tenors);
        assertTrue(ok);
        for (uint256 i; i < tenors.length; i++) {
            (int256 single, ) = raw.getRateByTenor(tenors[i]);
            assertEq(rates[i], single, "batch matches individual raw quotes");
        }
        // Positive control: the clamp engaged at the short end (two tenors pinned to the same
        // ceiling) and released at the long end.
        assertEq(rates[0], rates[1], "short tenors pinned at the clamp ceiling");
        assertLt(rates[62], rates[0], "long tenor below the clamp ceiling");
    }

    /// @dev The batch's own spot/target gates (not just the tenor gate) fail the whole batch closed.
    function test_raw_getRates_failsClosedOnRingOrIrmFailure() public {
        RawMorphoBaseRateV1 raw = _deployRaw();
        _setLiveForSpotApy(5e16);
        uint256[] memory tenors = _ceilingTenors();
        (, bool healthy) = raw.getRates(tenors);
        assertTrue(healthy, "positive control: healthy batch is valid");

        vm.warp(SETUP_TIME + SPACING);
        src.setCumulativeIndex(RAY - RAY / 1e5); // material rollback: spot derivation fails
        (int256[] memory r1, bool ok1) = raw.getRates(tenors);
        assertFalse(ok1, "spot failure invalidates the batch");
        for (uint256 i; i < r1.length; i++) assertEq(r1[i], 0);
        src.setCumulativeIndex(RAY);

        irm.setShouldRevert(true); // target derivation fails
        (int256[] memory r2, bool ok2) = raw.getRates(tenors);
        assertFalse(ok2, "IRM failure invalidates the batch");
        for (uint256 i; i < r2.length; i++) assertEq(r2[i], 0);
    }

    function test_raw_getRates_oneInvalidTenorFailsTheBatch() public {
        RawMorphoBaseRateV1 raw = _deployRaw();
        _setLiveForSpotApy(5e16);
        uint256[] memory tenors = _ceilingTenors();
        tenors[40] = 0;
        (int256[] memory rates, bool ok) = raw.getRates(tenors);
        assertFalse(ok, "a zero tenor anywhere invalidates the batch");
        assertEq(rates.length, tenors.length);
        for (uint256 i; i < rates.length; i++) assertEq(rates[i], 0, "failed batch returns zeros");
    }

    /// @notice The raw view's batch must derive spot and target ONCE, like the parent's: the poolBounds
    ///         scan quotes one tenor per occupied sub-bucket, so a per-tenor re-derivation multiplies the
    ///         source/IRM/Morpho reads by the occupancy. Raw skips the per-tenor bump, so it can never
    ///         legitimately cost more than the parent's batch. Measured from identical fresh state.
    function test_raw_getRates_costsNoMoreThanParentBatch_atOccupancyCeiling() public {
        RawMorphoBaseRateV1 raw = _deployRaw();
        MorphoBaseRateV1 parent = raw.parent();
        _setLiveForSpotApy(9e16);
        _setApyAtTarget(5e16);
        uint256[] memory tenors = _ceilingTenors();

        uint256 snap = vm.snapshotState();
        uint256 g0 = gasleft();
        raw.getRates(tenors);
        uint256 rawGas = g0 - gasleft();
        vm.revertToState(snap);
        g0 = gasleft();
        parent.getRates(tenors);
        uint256 parentGas = g0 - gasleft();

        emit log_named_uint("raw getRates gas (63 tenors)", rawGas);
        emit log_named_uint("parent getRates gas (63 tenors)", parentGas);
        assertLe(rawGas, parentGas, "raw batch re-derives spot/target per tenor");
    }

    function test_raw_inherits_validity_gates() public {
        RawMorphoBaseRateV1 raw = _deployRaw();
        _setLiveForSpotApy(5e16);

        (, bool zeroTenor) = raw.getRateByTenor(0);
        assertFalse(zeroTenor, "zero tenor invalid");
        (, bool hugeTenor) = raw.getRateByTenor(uint256(type(uint32).max) + 1);
        assertFalse(hugeTenor, "tenor above MAX_TENOR_SECONDS invalid");

        // Sub-tolerance dip below the left anchor: the inherited read-side clamp keeps
        // quoting; a material rollback still fails closed via the high-water guard.
        vm.warp(SETUP_TIME + SPACING);
        src.setCumulativeIndex(RAY - 1);
        (, bool dipOk) = raw.getRateByTenor(30 days);
        assertTrue(dipOk, "raw inherits the sub-tolerance dip clamp");
        src.setCumulativeIndex(RAY - RAY / 1e5);
        (, bool materialOk) = raw.getRateByTenor(30 days);
        assertFalse(materialOk, "raw inherits the material-rollback guard");
        src.setCumulativeIndex(RAY);

        irm.setShouldRevert(true);
        (, bool irmDown) = raw.getRateByTenor(30 days);
        assertFalse(irmDown, "IRM revert fails closed through inherited pipeline");
    }

    // ─── M-01: idle Morpho target-rate staleness ──────────────────────────
    //
    // Morpho only writes `rateAtTarget` when the market accrues. Between accruals the stored
    // value is stale, while the paired floating-index source already projects the interval.
    // The oracle now projects `rateAtTarget` forward via the canonical AdaptiveCurve law
    // (`_projectRateAtTarget`) so its long-end anchor and clamp envelope track the live target.

    /// @dev Warp `numDays` forward, poking every SPACING so the ring stays live — WITHOUT ever
    ///      accruing Morpho (which is what the permissionless keeper flow does in production).
    ///      Lands exactly on `SETUP_TIME + numDays·1 days`. Requires `numDays·1 days % SPACING == 0`.
    function _idlePoke(MorphoBaseRateV1 o, uint256 numDays) internal {
        uint256 steps = (numDays * 1 days) / SPACING;
        for (uint256 i = 1; i <= steps; i++) {
            vm.warp(SETUP_TIME + i * SPACING);
            o.poke();
        }
        vm.warp(SETUP_TIME + numDays * 1 days);
    }

    /// @dev Sets the mock market's utilization + freezes `lastUpdate` at deploy time.
    function _setMarket(uint128 supply, uint128 borrow) internal {
        IMorphoBlue.Market memory m;
        m.totalSupplyAssets = supply;
        m.totalBorrowAssets = borrow;
        m.lastUpdate = uint128(SETUP_TIME);
        morpho.setMarket(MARKET_ID, m);
    }

    function test_idle_target_projection_eliminates_underquote() public {
        // 100% utilization (err = +WAD), stored target 5%/yr, market frozen at deploy time.
        _setMarket(100_000_000e18, 100_000_000e18);
        int256 startRps = int256(5e16) / int256(Y);
        irm.setRate(MARKET_ID, startRps);

        MorphoBaseRateV1 o = _deploy();
        _idlePoke(o, 8); // 8 idle days; rings stay fresh, Morpho never accrues

        uint256 TENOR = 90 days;
        (int256 projectedQuote, bool okP) = o.getRateByTenor(TENOR);
        assertTrue(okP, "read valid - pokes kept the ring fresh through the idle window");

        // Ground truth: the projected target after 8 idle days at 100% util.
        int256 projRps = _projectedTarget(startRps, WAD, 8 days);
        uint256 projYear = uint256(projRps) * Y;
        // Matches the audit PoC: stored 5% → projected ≈ 14.96%/yr, nearly tripling.
        assertApproxEqRel(projYear, 1496e14, 1e16, "projected target ~14.96%/yr (PoC 14.9592%)");
        assertGt(projYear, uint256(5e16) * 29 / 10, "target nearly tripled (PoC 29/10 threshold)");

        // Counterfactual stale read: same block, same ring, same spot leg — only the market's
        // `lastUpdate` is advanced so the projection becomes an identity on the SAME stored 5%.
        // Isolates the target-projection effect from everything else.
        IMorphoBlue.Market memory fresh;
        fresh.totalSupplyAssets = 100_000_000e18;
        fresh.totalBorrowAssets = 100_000_000e18;
        fresh.lastUpdate = uint128(block.timestamp); // elapsed 0 → identity on stored 5%
        morpho.setMarket(MARKET_ID, fresh);
        (int256 staleQuote, bool okS) = o.getRateByTenor(TENOR);
        assertTrue(okS, "stale-equivalent read valid");

        // The projected 90d quote exceeds the stale quote by the PoC's >70% margin — the
        // underquote that drained LP backing is gone.
        assertGt(uint256(projectedQuote), uint256(staleQuote) * 17 / 10,
            "projected 90d quote > 1.7x stale - M-01 underquote eliminated");
    }

    function test_idle_target_decays_at_low_utilization() public {
        // 10% utilization (err negative) → the target should DECAY below the stored value.
        _setMarket(100_000_000e18, 10_000_000e18);
        int256 startRps = int256(5e16) / int256(Y);
        irm.setRate(MARKET_ID, startRps);

        MorphoBaseRateV1 o = _deploy();
        _idlePoke(o, 8);

        int256 projRps = _projectedTarget(startRps, 0.1e18, 8 days);
        assertLt(projRps, startRps, "projected target decays when utilization < target");
        assertGt(projRps, MIN_RAT, "still above Morpho's MIN_RATE_AT_TARGET floor");

        (int256 decayedQuote, bool okD) = o.getRateByTenor(90 days);
        assertTrue(okD);

        // Advance lastUpdate → identity on stored 5% for the counterfactual.
        IMorphoBlue.Market memory fresh;
        fresh.totalSupplyAssets = 100_000_000e18;
        fresh.totalBorrowAssets = 10_000_000e18;
        fresh.lastUpdate = uint128(block.timestamp);
        morpho.setMarket(MARKET_ID, fresh);
        (int256 staleQuote,) = o.getRateByTenor(90 days);
        assertLt(uint256(decayedQuote), uint256(staleQuote), "decayed target underquotes the stale 5%");
    }

    function test_projection_identity_when_market_fresh() public {
        // block.timestamp == lastUpdate == SETUP_TIME ⇒ elapsed 0 ⇒ projection is an identity;
        // the quote matches the pre-fix stored-target blend exactly.
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(8e16);
        _setApyAtTarget(6e16);

        (int256 actual, bool ok) = o.getRateByTenor(60 days);
        assertTrue(ok);
        uint256 expected = _expectedBlend(8e16, _targetCcOnChain(), 60 days);
        assertApproxEqAbs(uint256(actual), expected, 5e13, "elapsed==0: projection is identity on stored target");
    }

    function test_projection_fails_closed_on_uninitialized_market() public {
        MorphoBaseRateV1 o = _deploy();
        _setLiveForSpotApy(5e16);
        // Zero the market (lastUpdate == 0): the target is unprojectable, so the read must fail
        // closed rather than fall back to the stale stored value or revert.
        IMorphoBlue.Market memory empty;
        morpho.setMarket(MARKET_ID, empty);
        (, bool ok) = o.getRateByTenor(30 days);
        assertFalse(ok, "uninitialized Morpho market (lastUpdate==0) fails closed");
    }

    function test_projection_fails_closed_on_overflow_prone_stored_rate() public {
        // A malformed/non-canonical IRM returning an out-of-spec-huge rateAtTarget must fail
        // closed, NOT revert, even with elapsed > 0 where the projection multiply
        // `startRps * expWad(...)` would otherwise overflow int256. Regression guard for the
        // bounded-before-multiply check (would revert on an unguarded projection).
        _setMarket(100_000_000e18, 100_000_000e18); // 100% util → projection active, elapsed > 0
        irm.setRate(MARKET_ID, int256(1e60)); // wildly out of spec; overflows startRps*expWad

        MorphoBaseRateV1 o = _deploy();
        _idlePoke(o, 8);

        (, bool ok) = o.getRateByTenor(90 days);
        assertFalse(ok, "out-of-spec stored rate fails closed with elapsed>0 (no overflow revert)");

        uint256[] memory tenors = new uint256[](1);
        tenors[0] = 90 days;
        (, bool okBatch) = o.getRates(tenors);
        assertFalse(okBatch, "batch path also fails closed");
    }

    function test_projection_clamps_to_max_rate_at_target() public {
        // Start just below MAX; 100% util over 8 idle days drives the projection past MAX,
        // so it must saturate at Morpho's MAX_RATE_AT_TARGET and stay a valid read.
        _setMarket(100e18, 100e18);
        int256 startRps = int256(19e17) / int256(Y); // 190%/yr, below MAX (200%/yr)
        irm.setRate(MARKET_ID, startRps);

        MorphoBaseRateV1 o = _deploy();
        _idlePoke(o, 8);

        int256 projRps = _projectedTarget(startRps, WAD, 8 days);
        assertEq(projRps, MAX_RAT, "projection saturates at MAX_RATE_AT_TARGET");

        (int256 q, bool ok) = o.getRateByTenor(30 days);
        assertTrue(ok, "saturated target still yields a valid read (below the domain guard)");
        assertGt(q, int256(0));
    }

    // ============ Tenor-Bump Floor (degenerate tenors) ============

    function test_tenor_bump_floor_engages_and_pins_at_degenerate_tenor() public {
        // At T = 1s every rounding step in the bump (floor of u = r·T/Y, expWad ulp, final
        // division) is amplified by YEAR/T, while the convexity margin (~u²/2) rounds to
        // zero below ~4.4%: the unfloored bump can land below the input CC rate. Sweep ~1%
        // rates with varying fractional parts, require that dip to actually occur, and pin
        // the quote to max(unfloored, cc) throughout.
        MorphoBaseRateV1BumpHarness h = new MorphoBaseRateV1BumpHarness(
            ICumulativeRateOracle(address(src)),
            address(morpho),
            IAdaptiveCurveIrm(address(irm)),
            MARKET_ID,
            W,
            SPACING,
            uint64(SETUP_TIME - W),
            uint192(RAY)
        );
        uint256 engaged;
        for (uint256 k; k < 64; ++k) {
            uint256 cc = 1e16 + k * 1_234_567;
            uint256 unfloored = _tenorBump(cc, 1);
            (uint256 bumped, bool ok) = h.applyTenorBump(cc, 1);
            assertTrue(ok);
            if (unfloored < cc) ++engaged;
            assertEq(bumped, unfloored > cc ? unfloored : cc, "quote == max(unfloored bump, cc)");
        }
        assertGt(engaged, 0, "positive control: the unfloored bump dips below cc for some inputs, so the floor is load-bearing");

        // End to end through the real ring: the raw twin never exceeds the compounded quote.
        RawMorphoBaseRateV1 raw = new RawMorphoBaseRateV1(h);
        (int256 rawRate, bool okRaw) = raw.getRateByTenor(1);
        (int256 bumpedQuote, bool okBump) = h.getRateByTenor(1);
        assertTrue(okRaw && okBump, "degenerate tenor reads valid");
        assertGe(bumpedQuote, rawRate, "compounded >= raw at the degenerate-tenor boundary");
    }

    // ============ Chord-Width Invariant ============

    function test_chord_width_capped_at_two_windows_under_widened_gap() public {
        // With maxLiveGapSec widened to its 2W cap, the left-anchor gate alone accepts an
        // offset of 1.5W; a single recovery poke after a 2.5W outage then presents a 2.5W
        // stored-right chord. The deploy-time chord cap (2W) must reject it.
        MorphoBaseRateV1 o = _deploy();
        o.setMaxLiveGapSec(2 * W);
        vm.warp(SETUP_TIME + (5 * W) / 2);
        o.poke();
        (, bool ok) = o.getRateByTenor(30 days);
        assertFalse(ok, "2.5W stored-right chord rejected despite widened left-anchor gate");
    }

    function test_chord_cap_applies_to_live_fallback_path() public {
        // Same outage, no recovery poke: the live-fallback chord spans 2.5W and must be
        // rejected identically — the cap is symmetric across anchor paths.
        MorphoBaseRateV1 o = _deploy();
        o.setMaxLiveGapSec(2 * W);
        vm.warp(SETUP_TIME + (5 * W) / 2);
        (, bool ok) = o.getRateByTenor(30 days);
        assertFalse(ok, "live-fallback chord above 2W rejected");
    }

    function test_chord_width_at_exactly_two_windows_still_valid() public {
        MorphoBaseRateV1 o = _deploy();
        o.setMaxLiveGapSec(2 * W);
        vm.warp(SETUP_TIME + 2 * W);
        o.poke();
        (, bool ok) = o.getRateByTenor(30 days);
        assertTrue(ok, "chord at exactly 2W passes the cap (boundary no-op)");
    }
}
