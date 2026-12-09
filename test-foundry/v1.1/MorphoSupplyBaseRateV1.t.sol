// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "forge-std/Test.sol";
import { MorphoBaseRateV1, IMorphoBlue, IAdaptiveCurveIrm } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/MorphoBaseRateV1.sol";
import { MorphoSupplyBaseRateV1 } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/MorphoSupplyBaseRateV1.sol";
import { RawMorphoBaseRateV1 } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/RawMorphoBaseRateV1.sol";
import { IMorphoSupplyIndexSource } from "../../contracts/v1.1/oracles/cumulativeIndex/IMorphoSupplyIndexSource.sol";
import { MockCumulativeOnlyOracle } from "../mocks/MockCumulativeOnlyOracle.sol";
import { ICumulativeRateOracle, IOracleMetadata } from "../../contracts/interfaces/External.sol";
import { ERC165 } from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { BaseTest } from "../base/BaseTest.sol";
import { Types } from "../../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../../contracts/lib/SwapFormulas.sol";

// ─── Mocks ────────────────────────────────────────────────────────────────

contract MockMorpho is IMorphoBlue {
    mapping(bytes32 => address) internal _irmFor;
    address public defaultIrm;
    mapping(bytes32 => Market) internal _market;
    bool public shouldRevert;

    function setIrm(bytes32 id, address irm) external { _irmFor[id] = irm; }
    function setDefaultIrm(address irm) external { defaultIrm = irm; }
    function setMarket(bytes32 id, Market memory m) external { _market[id] = m; }
    function setShouldRevert(bool v) external { shouldRevert = v; }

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
        if (shouldRevert) revert("morpho revert");
        return _market[id];
    }
}

contract MockAdaptiveCurveIrm is IAdaptiveCurveIrm {
    mapping(bytes32 => int256) internal _rates;
    function setRate(bytes32 id, int256 rps) external { _rates[id] = rps; }
    function rateAtTarget(bytes32 id) external view returns (int256) { return _rates[id]; }
}

/// @notice Ratcheting supply-index source. Models `CumulativeIndexSupplyMorpho`'s contract
///         exactly where it matters here: the reported index is the committed checkpoint or
///         the live value, whichever is HIGHER, and `poke()` crystallizes live into committed.
///         A write-down moves `live` down; the checkpoint never follows it.
/// @dev Standalone rather than a subclass of `MockCumulativeOnlyOracle`, whose
///      `getCumulativeIndex` is not virtual — the ratcheted read is the whole point here.
contract MockSupplyIndexSource is ERC165, ICumulativeRateOracle, IMorphoSupplyIndexSource {
    string public description = "MockSupplyIndexSource";
    bytes32 public marketId;

    uint256 public committed;
    uint256 public live;
    uint256 public pokeCount;

    function setMarketId(bytes32 id) external { marketId = id; }
    function setLive(uint256 v) external { live = v; }
    function setCommitted(uint256 v) external { committed = v; }

    function decimals() external pure returns (uint8) { return 27; }
    function setReferenceRate(int256) external {}

    /// @dev The ratchet: never reports below the committed checkpoint.
    function getCumulativeIndex() external view returns (uint256, bool) {
        return (live > committed ? live : committed, true);
    }

    function poke() external override {
        pokeCount++;
        if (live > committed) committed = live;
    }

    function liveShareRatio() external view override returns (uint256, bool) {
        return (live, true);
    }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IMorphoSupplyIndexSource).interfaceId
            || interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(ICumulativeRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }
}

// ─── Harnesses ────────────────────────────────────────────────────────────

/// @dev Exposes the internal clamp so the supply envelope can be pinned directly,
///      without routing every case through the full quote pipeline.
contract SupplyClampHarness is MorphoSupplyBaseRateV1 {
    constructor(
        ICumulativeRateOracle s, address m, IAdaptiveCurveIrm i, bytes32 id,
        uint256 w, uint256 sp, uint64 seedTs, uint192 seedIdx
    ) MorphoSupplyBaseRateV1(s, m, i, id, w, sp, seedTs, seedIdx, "supply clamp harness") {}

    function blendAndClamp(uint256 wWad, uint256 spotCc, uint256 targetCcWad) external pure returns (uint256) {
        return _blendAndClamp(wWad, spotCc, targetCcWad);
    }

    function exposedTargetCc() external view returns (uint256, bool) { return _targetCc(); }

    function applyTenorBump(uint256 ccWad, uint256 tenorSeconds) external pure returns (uint256, bool) {
        return _applyTenorBump(ccWad, tenorSeconds);
    }

    function wTenor(uint256 tenorSeconds) external pure returns (uint256) {
        return _wTenor(tenorSeconds);
    }
}

/// @dev Same as above on the BORROW contract — the positive control proving the two clamps
///      genuinely differ rather than the supply assertions passing vacuously.
contract BorrowClampHarness is MorphoBaseRateV1 {
    constructor(
        ICumulativeRateOracle s, address m, IAdaptiveCurveIrm i, bytes32 id,
        uint256 w, uint256 sp, uint64 seedTs, uint192 seedIdx
    ) MorphoBaseRateV1(s, m, i, id, w, sp, seedTs, seedIdx, "borrow clamp harness") {}

    function blendAndClamp(uint256 wWad, uint256 spotCc, uint256 targetCc) external pure returns (uint256) {
        return _blendAndClamp(wWad, spotCc, targetCc);
    }
}

/**
 * @title MorphoSupplyBaseRateV1Test
 * @notice Pins the three things that make the supply oracle different from its parent:
 *           - Leg binding: each oracle rejects the other's source, both directions
 *           - Target: `borrowTarget · TARGET_UTILIZATION · (1 − fee)`, fee read live
 *           - Clamp: `[MIN_SUPPLY_CC_WAD, target · C / TARGET_UTILIZATION]`, floor wins inverted
 *           - Checkpoint hook: the high-water clamp is unreachable, vs a no-hook control
 *           - Tenor transform: compounds the implied borrow rate, scaled by the leg share
 *         The transform's bound against the real supply adapter is in
 *         `MorphoSupplyTenorBound.t.sol`.
 */
contract MorphoSupplyBaseRateV1Test is Test {
    uint256 constant WAD = 1e18;
    uint256 constant RAY = 1e27;
    uint256 constant Y = 365 days;
    uint256 constant W = 24 hours;
    uint256 constant SPACING = 4 hours;
    uint256 constant SETUP_TIME = 1_700_000_000;

    bytes32 constant MARKET_ID = bytes32(uint256(0x9103));

    event IndexClamped(uint256 reported, uint256 floor);

    MockSupplyIndexSource supplySrc;
    MockCumulativeOnlyOracle borrowSrc;
    MockMorpho morpho;
    MockAdaptiveCurveIrm irm;

    function setUp() public {
        vm.warp(SETUP_TIME);

        supplySrc = new MockSupplyIndexSource();
        supplySrc.setMarketId(MARKET_ID);
        supplySrc.setLive(RAY);
        supplySrc.setCommitted(RAY);

        borrowSrc = new MockCumulativeOnlyOracle();
        borrowSrc.setMarketId(MARKET_ID);
        borrowSrc.setProjectionRate(0);
        borrowSrc.setCumulativeIndex(RAY);

        irm = new MockAdaptiveCurveIrm();
        irm.setRate(MARKET_ID, int256(5e16) / int256(Y)); // ~5%/yr rateAtTarget

        morpho = new MockMorpho();
        morpho.setDefaultIrm(address(irm));
        _setMarket(900_000e18, 1_000_000e18, 0); // 90% utilization == target, zero fee
    }

    // ─── Helpers ──────────────────────────────────────────────────────────

    function _setMarket(uint256 borrowAssets, uint256 supplyAssets, uint256 feeWad) internal {
        IMorphoBlue.Market memory m;
        m.totalSupplyAssets = uint128(supplyAssets);
        m.totalBorrowAssets = uint128(borrowAssets);
        m.lastUpdate = uint128(SETUP_TIME);
        m.fee = uint128(feeWad);
        morpho.setMarket(MARKET_ID, m);
    }

    function _deploySupply() internal returns (MorphoSupplyBaseRateV1) {
        return new MorphoSupplyBaseRateV1(
            ICumulativeRateOracle(address(supplySrc)), address(morpho),
            IAdaptiveCurveIrm(address(irm)), MARKET_ID, W, SPACING,
            uint64(SETUP_TIME - W), uint192(RAY), "Morpho supply baseRate v1"
        );
    }

    function _supplyHarness() internal returns (SupplyClampHarness) {
        return new SupplyClampHarness(
            ICumulativeRateOracle(address(supplySrc)), address(morpho),
            IAdaptiveCurveIrm(address(irm)), MARKET_ID, W, SPACING,
            uint64(SETUP_TIME - W), uint192(RAY)
        );
    }

    function _borrowHarness() internal returns (BorrowClampHarness) {
        return new BorrowClampHarness(
            ICumulativeRateOracle(address(borrowSrc)), address(morpho),
            IAdaptiveCurveIrm(address(irm)), MARKET_ID, W, SPACING,
            uint64(SETUP_TIME - W), uint192(RAY)
        );
    }

    // ─── 1. Leg binding, both directions ──────────────────────────────────

    function test_supplyOracle_rejects_borrow_source() public {
        vm.expectRevert(MorphoBaseRateV1.SourceLegMismatch.selector);
        new MorphoSupplyBaseRateV1(
            ICumulativeRateOracle(address(borrowSrc)), address(morpho),
            IAdaptiveCurveIrm(address(irm)), MARKET_ID, W, SPACING,
            uint64(SETUP_TIME - W), uint192(RAY), "wrong leg"
        );
    }

    function test_borrowOracle_rejects_supply_source() public {
        vm.expectRevert(MorphoBaseRateV1.SourceLegMismatch.selector);
        new MorphoBaseRateV1(
            ICumulativeRateOracle(address(supplySrc)), address(morpho),
            IAdaptiveCurveIrm(address(irm)), MARKET_ID, W, SPACING,
            uint64(SETUP_TIME - W), uint192(RAY), "wrong leg"
        );
    }

    /// @dev Positive control: both constructors succeed on their OWN source, so the two
    ///      reverts above are the leg check firing and not some unrelated rejection.
    function test_legBinding_positiveControl_bothAcceptOwnSource() public {
        MorphoSupplyBaseRateV1 s = _deploySupply();
        assertEq(s.marketId(), MARKET_ID, "supply oracle deployed on supply source");

        MorphoBaseRateV1 b = new MorphoBaseRateV1(
            ICumulativeRateOracle(address(borrowSrc)), address(morpho),
            IAdaptiveCurveIrm(address(irm)), MARKET_ID, W, SPACING,
            uint64(SETUP_TIME - W), uint192(RAY), "right leg"
        );
        assertEq(b.marketId(), MARKET_ID, "borrow oracle deployed on borrow source");
    }

    function test_marker_interfaceId_isNonZero_andDistinctFromPokeable() public pure {
        bytes4 marker = type(IMorphoSupplyIndexSource).interfaceId;
        assertTrue(marker != bytes4(0), "empty-interface id 0x00000000 would collide");
        assertTrue(marker != IMorphoSupplyIndexSource.poke.selector, "must not be poke() alone");
    }

    // ─── 2. Target scaling ────────────────────────────────────────────────

    function test_target_isBorrowTarget_scaledByUtilizationAndFee_zeroFee() public {
        SupplyClampHarness h = _supplyHarness();
        (uint256 t, bool ok) = h.exposedTargetCc();
        assertTrue(ok);

        // rateAtTarget · YEAR is the borrow target; supply target is 90% of it at zero fee.
        uint256 borrowTarget = uint256(int256(5e16) / int256(Y)) * Y;
        assertApproxEqRel(t, (borrowTarget * 9) / 10, 1e12, "supply target = borrow x 0.9");
        assertLt(t, borrowTarget, "supply target strictly below borrow target");
    }

    function test_target_scalesWithLiveFee() public {
        SupplyClampHarness h = _supplyHarness();
        (uint256 zeroFeeTarget,) = h.exposedTargetCc();

        // Morpho's MAX_FEE is 25%; governance can set it on a live market.
        _setMarket(900_000e18, 1_000_000e18, 0.25e18);
        (uint256 feeTarget, bool ok) = h.exposedTargetCc();
        assertTrue(ok);

        assertApproxEqRel(feeTarget, (zeroFeeTarget * 75) / 100, 1e12, "target tracks (1 - fee)");
        // The thing hardcoding 0.9 would have got wrong: a third too high.
        assertApproxEqRel(zeroFeeTarget, (feeTarget * 4) / 3, 1e12, "zero-fee anchor is 33% high");
    }

    function test_target_failsClosed_onDegenerateFee_doesNotRevert() public {
        SupplyClampHarness h = _supplyHarness();
        _setMarket(900_000e18, 1_000_000e18, WAD); // fee == 100%

        (uint256 t, bool ok) = h.exposedTargetCc();
        assertFalse(ok, "fee >= WAD must fail closed");
        assertEq(t, 0);

        // And the public quote path reports invalid rather than reverting.
        (, bool quoteOk) = h.getRateByTenor(1 days);
        assertFalse(quoteOk, "quote fails closed, never reverts");
    }

    function test_target_failsClosed_whenMarketReadReverts() public {
        SupplyClampHarness h = _supplyHarness();
        morpho.setShouldRevert(true);
        (, bool ok) = h.exposedTargetCc();
        assertFalse(ok, "market read revert must fail closed");
    }

    // ─── 3. Clamp geometry ────────────────────────────────────────────────

    function test_clamp_upperBound_is_C_over_targetUtilization() public {
        SupplyClampHarness sh = _supplyHarness();
        uint256 target = 5e16;

        // Spot far above any admissible supply rate; w=WAD puts the blend entirely on spot.
        uint256 clamped = sh.blendAndClamp(WAD, target * 100, target);

        // Supply ceiling: target · C / 0.9 == 4.444x, not the borrow leg's 4x.
        uint256 expected = (target * 4 * WAD) / 0.9e18;
        assertEq(clamped, expected, "supply ceiling is C / TARGET_UTILIZATION");
        assertGt(clamped, target * 4, "strictly above the inherited borrow ceiling");
    }

    /// @dev The headline divergence. At low utilization the honest supply blend sits far below
    ///      `target/C`, and the parent's floor would lift it — a large over-quote on exactly
    ///      the short tenors where the blend is nearly all spot.
    ///
    ///      Spot multiples come from Morpho's own curve, `f(err(u)) · u / TARGET_UTILIZATION`:
    ///      u=20% gives 0.0926x target, u=10% gives 0.0370x. Blended at w(1d)=0.9345 those
    ///      become 0.152x and 0.100x, against an inherited floor of 0.25x.
    function test_clamp_lowUtilization_notLiftedToBorrowFloor() public {
        SupplyClampHarness sh = _supplyHarness();
        BorrowClampHarness bh = _borrowHarness();

        uint256 target = 5e16;
        uint256 wOneDay = 0.93453e18;
        uint256 borrowFloor = target / 4;

        // u = 20%: honest blend 0.152x target, inherited floor would quote 0.25x — +64%.
        _assertFloorDivergence(sh, bh, wOneDay, target, (target * 9259) / 100_000, 0.152e18, 1.645e18);

        // u = 10%: honest blend 0.100x target — +150%.
        _assertFloorDivergence(sh, bh, wOneDay, target, (target * 3704) / 100_000, 0.100e18, 2.498e18);

        // Control at target utilization: spot == target, both clamps inactive and identical.
        assertEq(
            sh.blendAndClamp(wOneDay, target, target),
            bh.blendAndClamp(wOneDay, target, target),
            "control: the two clamps agree where neither binds"
        );
        assertGt(sh.blendAndClamp(wOneDay, target, target), borrowFloor, "and sit above the floor");
    }

    function _assertFloorDivergence(
        SupplyClampHarness sh,
        BorrowClampHarness bh,
        uint256 wWad,
        uint256 target,
        uint256 spot,
        uint256 expectedBlendMultiple,
        uint256 expectedOverQuote
    ) internal view {
        uint256 supplyOut = sh.blendAndClamp(wWad, spot, target);
        uint256 borrowOut = bh.blendAndClamp(wWad, spot, target);
        uint256 borrowFloor = target / 4;

        // The supply answer is the unclamped blend itself, at the multiple the curve implies.
        uint256 blend = (wWad * spot + (WAD - wWad) * target) / WAD;
        assertEq(supplyOut, blend, "supply output is the honest blend, unclamped");
        assertApproxEqRel((supplyOut * WAD) / target, expectedBlendMultiple, 1e15, "blend multiple");

        // Control: the parent's floor really does bind on this same input.
        assertEq(borrowOut, borrowFloor, "control: parent's floor DOES bind here");
        assertLt(supplyOut, borrowFloor, "supply clamp does not lift to target/C");

        assertApproxEqRel((borrowOut * WAD) / supplyOut, expectedOverQuote, 1e15, "over-quote size");
    }

    /// @dev Inverted band: the ceiling is proportional to a target the fee shrinks, the floor
    ///      is absolute, so they cross at an extreme fee. The FLOOR must win — the parent's
    ///      lower-then-upper order would return zero and panic in `_applyTenorBump`.
    function test_clamp_invertedBand_floorWins_andBumpSurvives() public {
        SupplyClampHarness sh = _supplyHarness();

        // Target small enough that target·C/0.9 < MIN_SUPPLY_CC_WAD. Reachable from a fee
        // within ~1e3 wei of 100%, which passes the `fee >= WAD` guard in `_targetCc`.
        uint256 tinyTarget = 0;
        uint256 upper = (tinyTarget * 4 * WAD) / 0.9e18;
        assertLt(upper, sh.MIN_SUPPLY_CC_WAD(), "precondition: band really is inverted");

        uint256 out = sh.blendAndClamp(WAD, 0, tinyTarget);
        assertEq(out, sh.MIN_SUPPLY_CC_WAD(), "floor wins on an inverted band");
        assertGt(out, 0, "never zero - the bump divides by this");

        // The reason the floor matters at all: a zero here is a division panic, not a
        // fail-closed. At the floor the bump is comfortably in domain.
        (uint256 bumped, bool ok) = sh.applyTenorBump(out, 365 days);
        assertTrue(ok, "bump in domain at the floor");
        assertGt(bumped, 0);
    }

    function test_clamp_floorNeverZero_acrossFullSpotRange() public {
        SupplyClampHarness sh = _supplyHarness();
        uint256 target = 5e16;
        for (uint256 w = 0; w <= WAD; w += WAD / 8) {
            uint256 out = sh.blendAndClamp(w, 0, target);
            assertGe(out, sh.MIN_SUPPLY_CC_WAD(), "floor holds at zero spot");
            (, bool ok) = sh.applyTenorBump(out, 365 days);
            assertTrue(ok, "bump stays in domain");
        }
    }

    /// @dev Dormant market: no borrowers, target decayed to Morpho's minimum, flat index. The
    ///      raw quote is the model's own blend rather than an economic floor, because settlement
    ///      pays the stored quote against the flat index.
    function test_raw_dormantMarket_quotesPreFloorBlend() public {
        SupplyClampHarness sh = _supplyHarness();
        RawMorphoBaseRateV1 raw = new RawMorphoBaseRateV1(sh);
        irm.setRate(MARKET_ID, sh.MIN_RATE_AT_TARGET());
        _setMarket(0, 1_000_000e18, 0);

        (uint256 target, bool targetOk) = sh.exposedTargetCc();
        assertTrue(targetOk);
        uint256 expected = ((WAD - sh.wTenor(1 hours)) * target) / WAD; // spot is zero

        (int256 quote, bool ok) = raw.getRateByTenor(1 hours);
        assertTrue(ok, "quote valid");
        assertEq(uint256(quote), expected, "raw quote is the pre-floor blend");
        assertGt(quote, 0, "positive: the target term never vanishes");
        assertLt(uint256(quote), 1e14 / 10, "an order of magnitude below a MIN_RATE-sized floor");

        (, bool bumpOk) = sh.getRateByTenor(1 hours);
        assertTrue(bumpOk, "compounded side stays valid on the same input");
    }

    // ─── 4. Checkpoint hook ───────────────────────────────────────────────

    function test_poke_checkpointsSource_beforeReading() public {
        MorphoSupplyBaseRateV1 o = _deploySupply();
        uint256 before = supplySrc.pokeCount();

        supplySrc.setLive(RAY * 101 / 100);
        vm.warp(SETUP_TIME + SPACING);
        o.poke();

        assertEq(supplySrc.pokeCount(), before + 1, "source poked exactly once");
        assertEq(supplySrc.committed(), RAY * 101 / 100, "growth committed before the read");
    }

    /// @dev The scenario the hook exists for, with its own positive control.
    ///
    ///      CONTROL: read the source WITHOUT checkpointing it, then write down. The reported
    ///      index genuinely falls — this is the rollback `IndexBaseRateV1` and
    ///      `RateIndexLib.update()` are exposed to, and it is what would drive an unhooked
    ///      ring below its high-water. Without this half the main assertion could pass simply
    ///      because the scenario never produced a decrease at all.
    ///
    ///      MAIN: the hooked oracle commits the same value before storing it, so after the
    ///      identical write-down the source still reports it and the clamp never fires.
    function test_highWaterClamp_unreachable_becauseTheHookCommitsFirst() public {
        // ── Control: an uncommitted read really can roll back ──
        supplySrc.setLive(RAY * 102 / 100);
        (uint256 uncommittedRead,) = supplySrc.getCumulativeIndex();

        supplySrc.setLive(RAY * 101 / 100); // write-down inside the same interval
        (uint256 afterWriteDown,) = supplySrc.getCumulativeIndex();
        assertLt(afterWriteDown, uncommittedRead, "control: uncommitted reads DO roll back");

        // ── Main: the same sequence against an oracle that checkpoints first ──
        supplySrc.setCommitted(RAY);
        supplySrc.setLive(RAY);
        MorphoSupplyBaseRateV1 o = _deploySupply();

        supplySrc.setLive(RAY * 102 / 100);
        vm.warp(SETUP_TIME + SPACING);
        vm.recordLogs();
        o.poke();
        assertFalse(_sawIndexClamped(), "no clamp on the growth poke");
        assertEq(supplySrc.committed(), RAY * 102 / 100, "hook committed before the ring stored");

        // Identical write-down. The checkpoint holds, so the read cannot fall below what the
        // ring stored, and the high-water clamp has nothing to do.
        supplySrc.setLive(RAY * 101 / 100);
        vm.warp(SETUP_TIME + 2 * SPACING);
        vm.recordLogs();
        o.poke();
        assertFalse(_sawIndexClamped(), "clamp unreachable once every stored value is committed");
    }

    /// @dev The seed observation is the ring's initial high-water, and `_realizedSpotCc` fails
    ///      CLOSED on a live read materially below the head — it does not clamp. So an
    ///      uncommitted seed would take the whole oracle dark on the first write-down, for a
    ///      window no poke can shorten: the poke clamp ratchets the head UP, and `TooEarly`
    ///      bars a ring poke for a full `minSpacingSec` regardless.
    ///
    ///      CONTROL: leave uncommitted growth on the source and confirm the write-down really
    ///      does push the live read below what the constructor would otherwise have stored.
    function test_constructorSeed_isCommitted_soAWriteDownDoesNotGoDark() public {
        uint256 grown = (RAY * 10_050) / 10_000; // +50 bp of uncommitted growth

        // CONTROL: an identical source that nobody commits. Measured on its own instance,
        // because the oracle under test fixes the very thing the control has to exhibit.
        MockSupplyIndexSource uncommitted = new MockSupplyIndexSource();
        uncommitted.setMarketId(MARKET_ID);
        uncommitted.setCommitted(RAY);
        uncommitted.setLive(grown);
        (uint256 seedItWouldStore,) = uncommitted.getCumulativeIndex();
        uncommitted.setLive(RAY); // write-down
        (uint256 afterLoss,) = uncommitted.getCumulativeIndex();
        assertEq(seedItWouldStore, grown, "control: an uncommitted read reports the grown value");
        assertLt(afterLoss, seedItWouldStore, "control: and falls back below it after the loss");
        // ~50 bp, four orders of magnitude past the 1e-6 read-guard tolerance.
        assertGt(((seedItWouldStore - afterLoss) * 1e18) / seedItWouldStore, 1e12, "control: material");

        // MAIN: the same starting state, but under the oracle. The constructor's hook commits
        // before the seed is taken, so the source can never report below it afterwards.
        supplySrc.setCommitted(RAY);
        supplySrc.setLive(grown);
        MorphoSupplyBaseRateV1 o = _deploySupply();
        assertEq(supplySrc.committed(), grown, "constructor committed the source before seeding");

        supplySrc.setLive(RAY); // identical write-down
        (uint256 liveNow,) = supplySrc.getCumulativeIndex();
        assertEq(liveNow, grown, "checkpoint held the read at the committed level");

        // Move off the construction block but stay inside the spacing period, so neither
        // `advanced` nor the same-block dedup applies. No ring poke is available to cure the
        // seed even if one were needed — which is why the constructor call, not a later poke,
        // is what closes this.
        vm.warp(SETUP_TIME + 1 hours);
        vm.expectRevert(MorphoBaseRateV1.TooEarly.selector);
        o.poke();

        (, bool ok) = o.getRateByTenor(1 days);
        assertTrue(ok, "reads stay live across a write-down inside the first spacing period");
    }

    function _sawIndexClamped() internal returns (bool) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == IndexClamped.selector) return true;
        }
        return false;
    }

    // ─── 5. Gas ───────────────────────────────────────────────────────────

    /// @dev `OraclePokeLib.POKE_GAS_LIMIT` is 500k and the supply path is one hop longer than
    ///      borrow (oracle -> source -> Morpho), so the hook's cost needs a ceiling. Run under
    ///      `--isolate`; a non-isolated run reads materially low because the source account is
    ///      already warm.
    ///
    ///      SCOPE: this pins the ORACLE-side overhead — the ring write plus the hook's external
    ///      call — against a mock source. It does not pin the real
    ///      `CumulativeIndexSupplyMorpho.poke()`, which reads live Morpho market state and
    ///      writes two checkpoint slots; that cost is the adapter's own and is exercised in
    ///      `MorphoSupplyRatchet.t.sol`. The headroom here is what says the hook itself is not
    ///      what pushes the combined path over the cap.
    function test_poke_withinOraclePokeLibGasCap() public {
        MorphoSupplyBaseRateV1 o = _deploySupply();
        supplySrc.setLive(RAY * 101 / 100);
        vm.warp(SETUP_TIME + SPACING);

        uint256 g0 = gasleft();
        o.poke();
        uint256 used = g0 - gasleft();

        emit log_named_uint("supply poke gas (run with --isolate)", used);
        assertLt(used, 500_000, "must fit OraclePokeLib.POKE_GAS_LIMIT");
    }

    // ─── 6. Raw reuse ─────────────────────────────────────────────────────

    /// @dev `RawMorphoBaseRateV1` composes a `MorphoBaseRateV1`, so it accepts the supply
    ///      subclass unchanged and picks up both overrides through virtual dispatch.
    function test_raw_reusesSupplyParent_andQuotesBelowCompounded() public {
        MorphoSupplyBaseRateV1 parent = _deploySupply();
        RawMorphoBaseRateV1 raw = new RawMorphoBaseRateV1(parent);

        assertEq(raw.baseRateRing(), address(parent), "shared ring identity (E615)");

        (int256 compounded, bool okC) = parent.getRateByTenor(30 days);
        (int256 rawRate, bool okR) = raw.getRateByTenor(30 days);
        assertTrue(okC && okR, "both legs valid");
        assertGe(compounded, rawRate, "compounded >= raw by convexity");
    }

    /// @dev The raw view's batch path reaches the supply overrides too: every batch entry equals the
    ///      single-tenor supply quote.
    function test_raw_overSupplyParent_batchMatchesSingleQuotes() public {
        RawMorphoBaseRateV1 raw = new RawMorphoBaseRateV1(_deploySupply());
        uint256[] memory tenors = new uint256[](5);
        tenors[0] = 1 hours;
        tenors[1] = 1 days;
        tenors[2] = 7 days;
        tenors[3] = 30 days;
        tenors[4] = 90 days;
        (int256[] memory rates, bool ok) = raw.getRates(tenors);
        assertTrue(ok);
        for (uint256 i; i < tenors.length; i++) {
            (int256 single, bool okS) = raw.getRateByTenor(tenors[i]);
            assertTrue(okS);
            assertEq(rates[i], single, "supply batch matches single quote");
        }
    }

    /// @dev The supply Raw must quote the SUPPLY rate, not the borrow one — i.e. the override
    ///      really does reach through the composition boundary.
    function test_raw_overSupplyParent_quotesBelowBorrowEquivalent() public {
        RawMorphoBaseRateV1 supplyRaw = new RawMorphoBaseRateV1(_deploySupply());
        RawMorphoBaseRateV1 borrowRaw = new RawMorphoBaseRateV1(
            new MorphoBaseRateV1(
                ICumulativeRateOracle(address(borrowSrc)), address(morpho),
                IAdaptiveCurveIrm(address(irm)), MARKET_ID, W, SPACING,
                uint64(SETUP_TIME - W), uint192(RAY), "borrow"
            )
        );

        (int256 s, bool okS) = supplyRaw.getRateByTenor(90 days);
        (int256 b, bool okB) = borrowRaw.getRateByTenor(90 days);
        assertTrue(okS && okB);
        assertLt(s, b, "supply quote below borrow at a target-weighted tenor");
    }

    // ─── 7. Tenor transform ───────────────────────────────────────────────

    /// @dev At target utilization and zero fee the leg share is 0.9 at every tenor, so the
    ///      quote is the closed form `0.9 · (e^((s/0.9)·T) − 1) / T` — strictly above the
    ///      parent's plain bump of the same blended rate.
    function test_transform_atTarget_compoundsImpliedBorrowRate() public {
        SupplyClampHarness h = _supplyHarness();
        uint256 tenor = 90 days;
        (uint256 s, bool okS) = h.blendedCcForTenor(tenor);
        (int256 q, bool okQ) = h.getRateByTenor(tenor);
        assertTrue(okS && okQ);

        uint256 borrowCc = (s * WAD) / 0.9e18;
        uint256 growth = uint256(FixedPointMathLib.expWad(int256((borrowCc * tenor) / Y))) - WAD;
        uint256 expected = (((growth * Y) / tenor) * 0.9e18) / WAD;
        assertApproxEqRel(uint256(q), expected, 1e9, "closed form");

        (uint256 plain,) = h.applyTenorBump(s, tenor);
        assertGt(uint256(q), plain, "above the plain bump");
    }

    /// @dev The borrow leg's share is WAD, which routes to `_applyTenorBump` unchanged.
    function test_transform_borrowLeg_isPlainBump() public {
        SupplyClampHarness h = _supplyHarness();
        MorphoBaseRateV1 borrow = new MorphoBaseRateV1(
            ICumulativeRateOracle(address(borrowSrc)), address(morpho),
            IAdaptiveCurveIrm(address(irm)), MARKET_ID, W, SPACING,
            uint64(SETUP_TIME - W), uint192(RAY), "borrow"
        );
        uint256[3] memory tenors = [uint256(1 days), 30 days, 365 days];
        for (uint256 i = 0; i < tenors.length; i++) {
            (uint256 cc,) = borrow.blendedCcForTenor(tenors[i]);
            (int256 q, bool ok) = borrow.getRateByTenor(tenors[i]);
            (uint256 plain,) = h.applyTenorBump(cc, tenors[i]);
            assertTrue(ok);
            assertEq(uint256(q), plain, "borrow quote is the plain bump, bit for bit");
        }
    }

    /// @dev Live utilization can be moved inside the quoting transaction (a flash-funded Morpho
    ///      borrow or supply), so the share must not read it. Control: the share does read the
    ///      market's fee live — at 25% the quote is the closed form with `k = 0.9 · 0.75`.
    function test_transform_ignoresLiveUtilization_readsFee() public {
        SupplyClampHarness h = _supplyHarness();
        uint256 tenor = 30 days;

        (int256 atTarget,) = h.getRateByTenor(tenor);
        _setMarket(990_000e18, 1_000_000e18, 0);
        (int256 above,) = h.getRateByTenor(tenor);
        _setMarket(10_000e18, 1_000_000e18, 0);
        (int256 below,) = h.getRateByTenor(tenor);
        assertEq(above, atTarget, "utilization above target does not move the quote");
        assertEq(below, atTarget, "utilization below target does not move the quote");

        _setMarket(900_000e18, 1_000_000e18, 0.25e18);
        (uint256 s,) = h.blendedCcForTenor(tenor);
        (int256 withFee, bool ok) = h.getRateByTenor(tenor);
        assertTrue(ok);
        uint256 k = 0.675e18;
        uint256 growth = uint256(FixedPointMathLib.expWad(int256((((s * WAD) / k) * tenor) / Y))) - WAD;
        assertApproxEqRel(uint256(withFee), (((growth * Y) / tenor) * k) / WAD, 1e9, "control: share = 0.9 x (1 - fee)");
    }

    /// @dev Never below the parent's plain bump (the transform only adds margin) and never
    ///      below the raw quote (`compounded >= raw`, E615), across utilization, fee, spot and
    ///      tenor. Tenors start at 1 day so floor rounding (~YEAR/T wei) stays far below the
    ///      margin being asserted.
    function testFuzz_transform_aboveRawAndPlainBump(
        uint256 utilBps,
        uint256 feeBps,
        uint256 dailyGrowthBps,
        uint256 tenor
    ) public {
        utilBps = bound(utilBps, 0, 10_000);
        feeBps = bound(feeBps, 0, 2_500);
        dailyGrowthBps = bound(dailyGrowthBps, 0, 50);
        tenor = bound(tenor, 1 days, 730 days);

        supplySrc.setLive(RAY + (RAY * dailyGrowthBps) / 10_000);
        SupplyClampHarness h = _supplyHarness();
        _setMarket(utilBps * 100e18, 1_000_000e18, feeBps * 1e14);

        (uint256 s, bool okS) = h.blendedCcForTenor(tenor);
        (int256 q, bool okQ) = h.getRateByTenor(tenor);
        assertTrue(okS && okQ, "valid across the domain");

        (uint256 plain,) = h.applyTenorBump(s, tenor);
        assertGe(uint256(q), plain, "never below the plain bump");
        assertGe(uint256(q), s, "compounded >= raw");
    }

    /// @dev A fee one wei short of 100% passes `_targetCc`'s guard but leaves a zero share.
    ///      The quote must fail closed, not divide by zero, and the raw quote with it on both
    ///      the single-tenor and the batch path. Control: the same oracles are valid before the
    ///      fee moves, so the failures are the share gate and not the setup.
    function test_transform_failsClosed_onZeroShare_doesNotRevert() public {
        SupplyClampHarness h = _supplyHarness();
        RawMorphoBaseRateV1 raw = new RawMorphoBaseRateV1(h);
        uint256[] memory tenors = new uint256[](2);
        tenors[0] = 7 days;
        tenors[1] = 30 days;

        (, bool batchOkBefore) = raw.getRates(tenors);
        (, bool compoundedOkBefore) = h.getRates(tenors);
        assertTrue(batchOkBefore && compoundedOkBefore, "control: valid at a normal fee");

        _setMarket(900_000e18, 1_000_000e18, WAD - 1);
        (int256 rate, bool ok) = h.getRateByTenor(30 days);
        assertFalse(ok, "zero share fails closed");
        assertEq(rate, 0);
        (, bool rawOk) = raw.getRateByTenor(30 days);
        assertFalse(rawOk, "raw quote fails closed alongside");
        (, bool compoundedBatchOk) = h.getRates(tenors);
        (int256[] memory rawRates, bool rawBatchOk) = raw.getRates(tenors);
        assertFalse(compoundedBatchOk, "compounded batch fails closed");
        assertFalse(rawBatchOk, "raw batch fails closed alongside");
        assertEq(rawRates[0], 0);
        assertEq(rawRates[1], 0);
    }

    /// @dev `ICompoundedTenorQuote` round trip: the interim valuation recovers
    ///      `r = ln(1 + B·T/YEAR)·YEAR/T` and re-accrues `e^(r·T/YEAR) − 1`, which must give back
    ///      the quote's full-tenor growth. The represented `r` sits above the raw quote.
    function test_transform_compoundedQuote_roundTrips() public {
        SupplyClampHarness h = _supplyHarness();
        _setMarket(900_000e18, 1_000_000e18, 0.25e18);
        uint256[3] memory tenors = [uint256(7 days), 90 days, 365 days];
        for (uint256 i = 0; i < tenors.length; i++) {
            uint256 tenor = tenors[i];
            (int256 q,) = h.getRateByTenor(tenor);
            (uint256 s,) = h.blendedCcForTenor(tenor);
            uint256 growth = (uint256(q) * tenor) / Y;
            int256 r = (FixedPointMathLib.lnWad(int256(WAD + growth)) * int256(Y)) / int256(tenor);
            uint256 regrown = uint256(FixedPointMathLib.expWad((r * int256(tenor)) / int256(Y))) - WAD;
            assertApproxEqRel(regrown, growth, 1e9, "re-accrual reproduces the full-tenor growth");
            assertGt(uint256(r), s, "represented CC rate is above the raw quote");
        }
    }
}

/// @dev The previous raw quote: the same ring's blend held at a 1e14 floor. Advertises the
///      parent's ring, so `createMarket` pairs it exactly as it pairs `RawMorphoBaseRateV1`.
contract LegacyFlooredRaw {
    uint256 internal constant LEGACY_FLOOR = 1e14;
    MorphoBaseRateV1 public immutable parent;

    constructor(MorphoBaseRateV1 p) { parent = p; }

    function getRateByTenor(uint256 tenorSeconds) public view returns (int256, bool) {
        (uint256 cc, bool ok) = parent.blendedCcForTenor(tenorSeconds);
        if (!ok) return (0, false);
        return (int256(cc < LEGACY_FLOOR ? LEGACY_FLOOR : cc), true);
    }

    function getRates(uint256[] calldata tenorSeconds) external view returns (int256[] memory rates, bool ok) {
        rates = new int256[](tenorSeconds.length);
        for (uint256 i = 0; i < tenorSeconds.length; i++) {
            (rates[i], ok) = getRateByTenor(tenorSeconds[i]);
            if (!ok) return (rates, false);
        }
        return (rates, true);
    }

    function decimals() external view returns (uint8) { return parent.decimals(); }
    function isCompoundedTenorQuote() external pure returns (bool) { return false; }
    function baseRateRing() external view returns (address) { return address(parent); }
}

/// @notice End to end through SwapCore: a capacity-sized BUY_FLOATING on a dormant Morpho supply
///         market, with a utilization fee above the honest 1h quote but below the old floor.
contract MorphoSupplyDormantMarketTest is BaseTest {
    bytes32 internal constant MARKET_ID = bytes32(uint256(0x9104));
    uint256 internal constant START = 1_700_000_000;
    uint256 internal constant RING_WINDOW = 24 hours;
    uint32 internal constant TERM = 1 hours;
    uint64 internal constant LEVERAGE = 12e18;
    uint256 internal constant LP_AMOUNT = 1_000_000e6;
    /// @dev Averages ~1e13 over a full-capacity buy: above the dormant 1h blend (~2.6e12), below 1e14.
    uint256 internal constant UTIL_FEE_SLOPE = 2e13;

    MockSupplyIndexSource internal src;
    MorphoSupplyBaseRateV1 internal parent;

    function setUp() public override {
        super.setUp();
        vm.warp(START);

        src = new MockSupplyIndexSource();
        src.setMarketId(MARKET_ID);
        src.setLive(1e27);
        src.setCommitted(1e27);

        MockAdaptiveCurveIrm irm = new MockAdaptiveCurveIrm();
        irm.setRate(MARKET_ID, int256(5e16) / int256(365 days));
        MockMorpho morpho = new MockMorpho();
        morpho.setDefaultIrm(address(irm));
        IMorphoBlue.Market memory m;
        m.totalSupplyAssets = 1_000_000e18; // supplied, no borrowers
        m.lastUpdate = uint128(START);
        morpho.setMarket(MARKET_ID, m);

        parent = new MorphoSupplyBaseRateV1(
            ICumulativeRateOracle(address(src)), address(morpho), IAdaptiveCurveIrm(address(irm)),
            MARKET_ID, RING_WINDOW, 4 hours, uint64(START - RING_WINDOW), uint192(1e27), "dormant supply"
        );
        irm.setRate(MARKET_ID, parent.MIN_RATE_AT_TARGET()); // target decayed to Morpho's minimum
    }

    function _openFloating(address floatingBase, address lp) internal returns (bytes32 floatingId) {
        (, floatingId) = swapCore.createMarket(
            address(src), address(parent), floatingBase, address(token), LEVERAGE, TERM,
            UTIL_FEE_SLOPE, 0.99e18, 0, false, 0, 0, 25, 1800, address(0), address(0), false, 1,
            Types.RateConvention.Cumulative, 0, false, address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp, floatingId, LP_AMOUNT);
    }

    function _capacityBuy(bytes32 marketId, int256 quote, address buyer) internal returns (bytes32 swapId) {
        uint256 avail = swapCore.totalLPAvailableCollateral(marketId);
        uint256 notional = (SwapFormulas.calculateAvailableLiquidity(avail, quote, TERM, LEVERAGE) * 999) / 1000;
        _mintAndApprove(buyer, LP_AMOUNT * 4);
        vm.prank(buyer);
        swapId = swapCore.buySwap(marketId, notional, buyer, type(int256).max, 0, type(uint256).max);
    }

    function _settle(bytes32 swapId) internal {
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);
    }

    function _poolTotal(bytes32 marketId) internal view returns (uint256 total) {
        (, total, ) = swapCore.getPoolMetrics(marketId);
    }

    function test_dormantMarket_floorNoLongerPaysOutLpBacking() public {
        LegacyFlooredRaw legacy = new LegacyFlooredRaw(parent);
        RawMorphoBaseRateV1 raw = new RawMorphoBaseRateV1(parent);
        bytes32 legacyId = _openFloating(address(legacy), lp1);
        bytes32 rawId = _openFloating(address(raw), lp2);

        (int256 legacyQuote, ) = legacy.getRateByTenor(TERM);
        (int256 rawQuote, bool ok) = raw.getRateByTenor(TERM);
        assertTrue(ok, "raw quote valid");
        assertEq(legacyQuote, 1e14, "precondition: the old floor binds");
        assertLt(rawQuote, legacyQuote / 10, "precondition: the honest blend sits far below it");

        bytes32 legacySwap = _capacityBuy(legacyId, legacyQuote, buyer1);
        bytes32 rawSwap = _capacityBuy(rawId, rawQuote, buyer2);
        uint256 legacyBefore = _poolTotal(legacyId);
        uint256 rawBefore = _poolTotal(rawId);

        vm.warp(block.timestamp + TERM + 1);
        _settle(legacySwap);
        _settle(rawSwap);

        // Control: the floored quote pays out nearly the whole pool against a flat index.
        assertLt(_poolTotal(legacyId), legacyBefore / 100, "control: old floor drains the pool");
        // Fix: the fee exceeds the honest quote, so the buyer owes the pool instead.
        assertGe(_poolTotal(rawId), rawBefore, "pool keeps its backing");
    }
}
