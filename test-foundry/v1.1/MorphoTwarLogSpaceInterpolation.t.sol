// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "forge-std/Test.sol";
import { MorphoBaseRateV1, IMorphoBlue, IAdaptiveCurveIrm } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/MorphoBaseRateV1.sol";
import { MockMorpho, MockAdaptiveCurveIrm } from "./MorphoBaseRateV1.t.sol";
import { MockCumulativeOnlyOracle } from "../mocks/MockCumulativeOnlyOracle.sol";
import { ICumulativeRateOracle } from "../../contracts/interfaces/External.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/**
 * @title MorphoTwarLogSpaceInterpolationTest
 * @notice Same chord pins for `MorphoBaseRateV1._realizedSpotCc`, isolated through the IRM
 *         blend: with the source compounding at exactly the projected target's CC rate,
 *         `blend(spotCc, targetCc)` is weight-independent — spot == target makes every
 *         w(T) mix collapse to the same value — so any deviation of the blended CC quote
 *         from that rate is interpolation error, not blend behavior. Rate sits at Morpho's
 *         `MAX_RATE_AT_TARGET` ceiling (200% CC), the highest regime where spot == target
 *         is representable, maximizing chord curvature.
 */
contract MorphoTwarLogSpaceInterpolationTest is Test {
    uint256 constant WAD = 1e18;
    uint256 constant RAY = 1e27;
    uint256 constant Y = 365 days;
    uint256 constant W = 24 hours;
    uint256 constant SPACING = 4 hours;
    uint256 constant SETUP_TIME = 1_700_000_000;
    uint256 constant T_EPOCH = SETUP_TIME - W;
    bytes32 constant MARKET_ID = bytes32(uint256(0x9104));
    int256 constant R_CC = 2e18;

    MockCumulativeOnlyOracle src;
    MockMorpho morpho;
    MockAdaptiveCurveIrm irm;
    MorphoBaseRateV1 oracle;

    function setUp() public {
        vm.warp(SETUP_TIME);
        src = new MockCumulativeOnlyOracle();
        src.setProjectionRate(0);
        src.setMarketId(MARKET_ID);
        _setLive();

        irm = new MockAdaptiveCurveIrm();
        // targetCc == R_CC up to the /Y truncation (< Y wei of CC rate, ~3e-11 relative).
        irm.setRate(MARKET_ID, R_CC / int256(Y));

        morpho = new MockMorpho();
        morpho.setDefaultIrm(address(irm));
        // Exactly target utilization (90%): the AdaptiveCurve error term is zero, so
        // `_projectRateAtTarget` is an identity on the stored rate at any read time.
        IMorphoBlue.Market memory m;
        m.totalSupplyAssets = 1_000_000e18;
        m.totalBorrowAssets = 900_000e18;
        m.lastUpdate = uint128(SETUP_TIME);
        morpho.setMarket(MARKET_ID, m);

        oracle = new MorphoBaseRateV1(
            ICumulativeRateOracle(address(src)),
            address(morpho),
            IAdaptiveCurveIrm(address(irm)),
            MARKET_ID,
            W,
            SPACING,
            uint64(T_EPOCH),
            uint192(_idxAt(T_EPOCH)),
            "MorphoLogLerp"
        );
    }

    /// @dev Honest constant-CC-rate index: RAY · e^(R_CC · (t − T_EPOCH) / Y).
    function _idxAt(uint256 t) internal pure returns (uint256) {
        int256 u = (R_CC * int256(t - T_EPOCH)) / int256(Y);
        return uint256(FixedPointMathLib.expWad(u)) * (RAY / WAD);
    }

    function _setLive() internal {
        src.setCumulativeIndex(_idxAt(block.timestamp));
    }

    /// @dev Mirrors `MorphoBaseRateV1._wTenor`: w(T) = (1 − e^(−λT)) / (λT), λ = 50/yr.
    function _wTenor(uint256 tenorSeconds) internal pure returns (uint256) {
        int256 lambdaT = (int256(50e18) / int256(Y)) * int256(tenorSeconds);
        int256 expNeg = FixedPointMathLib.expWad(-lambdaT);
        return uint256(((int256(WAD) - expNeg) * int256(WAD)) / lambdaT);
    }

    function test_midChord_blend_matches_constant_cc_rate() public {
        // No pokes after deploy. At +36h the TWAR boundary (+12h) falls strictly between the
        // deploy head (SETUP_TIME) and the live-read fallback right anchor (+36h).
        vm.warp(SETUP_TIME + 36 hours);
        _setLive();

        // Positive control (geometry): the interpolation path is engaged.
        (uint8 leftIdx, bool found) = oracle.findLeftAnchorIndex(SETUP_TIME + 12 hours);
        assertTrue(found, "left anchor exists");
        assertEq(leftIdx, 1, "left anchor is the deploy head, strictly before the boundary");

        (uint256 cc, bool ok) = oracle.blendedCcForTenor(7 days);
        assertTrue(ok, "mid-chord read valid");
        assertApproxEqAbs(cc, uint256(R_CC), 1e12, "blended CC equals the source's constant CC rate");

        // Positive control (curvature): the same anchors through an arithmetic chord
        // understate the 7d blend materially (spot weight ~0.64) — the bound the old
        // interpolation fails.
        uint256 lRay = _idxAt(SETUP_TIME);
        uint256 liveRay = _idxAt(SETUP_TIME + 36 hours);
        uint256 histArith = lRay + ((liveRay - lRay) * uint256(12 hours)) / uint256(36 hours);
        int256 spotArith =
            (FixedPointMathLib.lnWad(int256((liveRay * WAD) / histArith)) * int256(Y)) / int256(W);
        uint256 wT = _wTenor(7 days);
        uint256 blendArith = (wT * uint256(spotArith) + (WAD - wT) * uint256(R_CC)) / WAD;
        assertLt(blendArith, uint256(R_CC) - 1e14, "arithmetic chord biases the blend low materially");
    }

    function test_blend_independent_of_anchor_placement() public {
        // Read 1: an anchor laid exactly at what becomes the +48h read's boundary.
        vm.warp(SETUP_TIME + 24 hours);
        _setLive();
        oracle.poke();
        vm.warp(SETUP_TIME + 48 hours);
        _setLive();
        (uint256 ccExact, bool okExact) = oracle.blendedCcForTenor(7 days);
        assertTrue(okExact, "anchor-on-boundary read valid");

        // Read 2: same oracle 12h later — the boundary (+36h) now sits mid-chord between the
        // +24h anchor and the live-read fallback (+60h).
        vm.warp(SETUP_TIME + 60 hours);
        _setLive();
        (uint256 ccMid, bool okMid) = oracle.blendedCcForTenor(7 days);
        assertTrue(okMid, "mid-chord read valid");

        assertApproxEqAbs(ccExact, uint256(R_CC), 1e12, "exact-anchor blend matches source rate");
        assertApproxEqAbs(ccMid, ccExact, 1e12, "blend does not move with anchor placement");
    }
}
