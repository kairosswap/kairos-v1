// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "forge-std/Test.sol";
import { IndexBaseRateV1, RawIndexBaseRateV1 } from "../contracts/oracles/BaseRateAverageIndex/IndexBaseRateV1.sol";
import { IBaseRateMinimum } from "../contracts/oracles/BaseRateAverageIndex/IBaseRateMinimum.sol";
import { MockCumulativeOnlyOracle } from "./mocks/MockCumulativeOnlyOracle.sol";
import { ICumulativeRateOracle } from "../contracts/interfaces/External.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/**
 * @title TwarLogSpaceInterpolationTest
 * @notice Pins the geometric (log-space) chord interpolation in `IndexBaseRateV1._realizedTwar`:
 *         against a source compounding at a constant CC rate, the realized TWAR must equal that
 *         rate regardless of where ring anchors land relative to the TWAR boundary — including
 *         the worst case, boundary strictly inside a wide chord closed by the live-read
 *         fallback. The arithmetic chord this replaced sits above the compounding path and
 *         understates the rate by O((r·span)²), a one-directional buyer-favorable bias on the
 *         compounded (BUY_FIXED) quote; each exactness test carries a positive control proving
 *         its scenario has enough curvature that the old interpolation fails the same bound.
 *
 *         Rate is set at the Morpho AdaptiveCurve ceiling (CURVE_STEEPNESS · MAX_RATE_AT_TARGET
 *         ≈ 800% APR CC) — the regime where the chord bias is material (~2% APR here).
 */
contract TwarLogSpaceInterpolationTest is Test {
    uint256 constant WAD = 1e18;
    uint256 constant RAY = 1e27;
    uint256 constant Y = 365 days;
    uint256 constant W = 12 hours;
    uint256 constant SETUP_TIME = 1_700_000_000;
    /// @dev Index epoch: the seed observation's timestamp, where the honest index is exactly RAY.
    uint256 constant T_EPOCH = SETUP_TIME - W;
    int256 constant R_CC = 8e18;

    MockCumulativeOnlyOracle src;
    IndexBaseRateV1 oracle;

    function setUp() public {
        vm.warp(SETUP_TIME);
        src = new MockCumulativeOnlyOracle();
        src.setProjectionRate(0);
        _setLive();
        oracle = new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W,
            W,
            uint64(T_EPOCH),
            uint192(_idxAt(T_EPOCH)),
            "LogLerp"
        );
    }

    /// @dev Honest constant-CC-rate index: RAY · e^(R_CC · (t − T_EPOCH) / Y).
    function _idxAt(uint256 t) internal pure returns (uint256) {
        int256 u = (R_CC * int256(t - T_EPOCH)) / int256(Y);
        return uint256(FixedPointMathLib.expWad(u)) * (RAY / WAD);
    }

    /// @dev Refresh the mock to the honest index at the current block (same-block set, so the
    ///      mock's projection never runs and the read is exact).
    function _setLive() internal {
        src.setCumulativeIndex(_idxAt(block.timestamp));
    }

    // --------------------------------------------------------------------
    // Boundary mid-chord (live-read fallback) — the widest valid chord
    // --------------------------------------------------------------------

    function test_midChord_quote_matches_constant_cc_rate() public {
        // No pokes after deploy. At +18h the TWAR boundary (+6h) falls strictly between the
        // deploy head (SETUP_TIME) and the live-read fallback right anchor (+18h): an 18h
        // chord with the boundary at w = 1/3.
        vm.warp(SETUP_TIME + 18 hours);
        _setLive();

        // Positive control (geometry): the interpolation path is engaged — the left anchor is
        // the deploy head, not the boundary itself.
        (uint8 leftIdx, bool found) = oracle.findLeftAnchorIndex(SETUP_TIME + 6 hours);
        assertTrue(found, "left anchor exists");
        assertEq(leftIdx, 1, "left anchor is the deploy head, strictly before the boundary");

        (int256 r, bool ok) = oracle.realizedTwar();
        assertTrue(ok, "mid-chord read valid");
        assertApproxEqRel(r, R_CC, 1e10, "TWAR equals the source's constant CC rate");

        // Positive control (curvature): the arithmetic chord over the same anchors understates
        // the rate materially — the bound the old interpolation fails.
        uint256 lRay = _idxAt(SETUP_TIME);
        uint256 liveRay = _idxAt(SETUP_TIME + 18 hours);
        uint256 histArith = lRay + ((liveRay - lRay) * uint256(6 hours)) / uint256(18 hours);
        int256 rArith =
            (FixedPointMathLib.lnWad(int256((liveRay * WAD) / histArith)) * int256(Y)) / int256(W);
        assertLt(rArith, R_CC - 1e16, "arithmetic chord biases low by >1% APR in this scenario");
    }

    // --------------------------------------------------------------------
    // Timing independence: anchor exactly on the boundary vs mid-chord
    // --------------------------------------------------------------------

    function test_quote_independent_of_anchor_placement() public {
        // Read 1: an anchor laid exactly at what becomes the +24h read's boundary — no
        // interpolation at all.
        vm.warp(SETUP_TIME + 12 hours);
        _setLive();
        oracle.poke();
        vm.warp(SETUP_TIME + 24 hours);
        _setLive();
        (int256 rExact, bool okExact) = oracle.realizedTwar();
        assertTrue(okExact, "anchor-on-boundary read valid");

        // Read 2: same oracle 6h later — the boundary (+18h) now sits mid-chord between the
        // +12h anchor and the live-read fallback (+30h).
        vm.warp(SETUP_TIME + 30 hours);
        _setLive();
        (int256 rMid, bool okMid) = oracle.realizedTwar();
        assertTrue(okMid, "mid-chord read valid");

        assertApproxEqRel(rExact, R_CC, 1e10, "exact-anchor quote matches source rate");
        assertApproxEqAbs(rMid, rExact, 1e10, "quote does not move with anchor placement");
    }

    // --------------------------------------------------------------------
    // Degenerate chords are unchanged
    // --------------------------------------------------------------------

    function test_flat_index_quotes_zero() public {
        MockCumulativeOnlyOracle flat = new MockCumulativeOnlyOracle();
        flat.setProjectionRate(0);
        flat.setCumulativeIndex(RAY);
        IndexBaseRateV1 o = new IndexBaseRateV1(
            ICumulativeRateOracle(address(flat)),
            IBaseRateMinimum(address(0)),
            W,
            W,
            uint64(SETUP_TIME - W),
            uint192(RAY),
            "Flat"
        );
        vm.warp(SETUP_TIME + 18 hours);
        (int256 r, bool ok) = o.realizedTwar();
        assertTrue(ok, "flat read valid");
        assertEq(r, 0, "flat index quotes exactly zero mid-chord");
    }

    // --------------------------------------------------------------------
    // Shared-ring ordering survives at the tenor extreme
    // --------------------------------------------------------------------

    function test_compounded_quote_not_below_raw_mid_chord() public {
        RawIndexBaseRateV1 raw = new RawIndexBaseRateV1(oracle);
        vm.warp(SETUP_TIME + 18 hours);
        _setLive();
        (int256 rawR, bool rawOk) = raw.getRateByTenor(730 days);
        (int256 comp, bool ok) = oracle.getRateByTenor(730 days);
        assertTrue(rawOk && ok, "both sides valid");
        assertGe(comp, rawR, "compounded >= raw off the shared ring");
    }
}
