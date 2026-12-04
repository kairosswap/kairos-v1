// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "forge-std/Test.sol";
import { IndexBaseRateV1 } from "../contracts/oracles/BaseRateAverageIndex/IndexBaseRateV1.sol";
import { IBaseRateMinimum } from "../contracts/oracles/BaseRateAverageIndex/IBaseRateMinimum.sol";
import { MockCumulativeOnlyOracle } from "./mocks/MockCumulativeOnlyOracle.sol";
import { ICumulativeRateOracle } from "../contracts/interfaces/External.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/// @notice Mock floor adapter that returns a fixed WAD value, optionally reverting.
contract MockMinimum is IBaseRateMinimum {
    uint256 public minWad;
    bool public reverts;
    bool public reportsValid = true;

    constructor(uint256 _minWad) { minWad = _minWad; }
    function setMin(uint256 v) external { minWad = v; }
    function setReverts(bool r) external { reverts = r; }
    function setReportsValid(bool v) external { reportsValid = v; }

    function getMinimumWad() external view returns (uint256, bool) {
        if (reverts) revert("minimum revert");
        return (minWad, reportsValid);
    }
}

/**
 * @title IndexBaseRateV1Test
 * @notice Pins V1's design properties:
 *           - Constructor seed validation
 *           - Instant validity at deploy (no 12h dead zone)
 *           - Realized TWAR matches lnWad math
 *           - Tenor convexity bump (matches AaveIndexBaseRateV1)
 *           - Floor binds when above realized; revert tolerated via try/catch
 *           - Replace-vs-advance based on minSpacingSec
 *           - Spam invariance (rapid pokes don't compress buffer)
 *           - Bracketing: post-target growth never smears into the historical estimate
 *           - Bounded staleness: reads valid only while the left anchor is within maxLiveGapSec
 *           - Ring rotation across N slots
 */
contract IndexBaseRateV1Test is Test {
    uint256 constant WAD = 1e18;
    uint256 constant RAY = 1e27;
    uint256 constant Y   = 365 days;
    uint256 constant W   = 12 hours;
    uint256 constant SETUP_TIME = 1_700_000_000;

    /// @dev Mirror of `IndexBaseRateV1.MaxLiveGapUpdated` for `vm.expectEmit`.
    event MaxLiveGapUpdated(uint256 oldMaxLiveGapSec, uint256 newMaxLiveGapSec);
    /// @dev Mirror of `IndexBaseRateV1.IndexClamped` for `vm.expectEmit`.
    event IndexClamped(uint256 reported, uint256 floor);

    MockCumulativeOnlyOracle src;

    function setUp() public {
        vm.warp(SETUP_TIME);
        src = new MockCumulativeOnlyOracle();
        src.setProjectionRate(0);
        src.setCumulativeIndex(RAY);
    }

    // --------------------------------------------------------------------
    // Helpers
    // --------------------------------------------------------------------

    function _deployNoFloor() internal returns (IndexBaseRateV1) {
        return new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W,
            W,
            uint64(SETUP_TIME - W),
            uint192(RAY),
            "Test"
        );
    }

    function _deployWithFloor(uint256 floorWad) internal returns (IndexBaseRateV1 o, MockMinimum f) {
        f = new MockMinimum(floorWad);
        o = new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(f)),
            W,
            W,
            uint64(SETUP_TIME - W),
            uint192(RAY),
            "TestFloor"
        );
    }

    function _ratioRay(int256 rWad) internal pure returns (uint256) {
        int256 uWad = (rWad * int256(W)) / int256(Y);
        int256 fWad = FixedPointMathLib.expWad(uWad);
        return uint256(fWad) * (RAY / WAD);
    }

    function _expectedTenorRate(int256 rWad, uint256 tenor) internal pure returns (int256) {
        int256 uWad = (rWad * int256(tenor)) / int256(Y);
        int256 fWad = FixedPointMathLib.expWad(uWad);
        return ((fWad - int256(WAD)) * int256(Y)) / int256(tenor);
    }

    // --------------------------------------------------------------------
    // Constructor / seed validation
    // --------------------------------------------------------------------

    function test_constructor_rejects_zero_seed_timestamp() public {
        vm.expectRevert(IndexBaseRateV1.InvalidSeed.selector);
        new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W, W,
            uint64(0),
            uint192(RAY),
            "x"
        );
    }

    function test_constructor_rejects_zero_seed_index() public {
        vm.expectRevert(IndexBaseRateV1.InvalidSeed.selector);
        new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W, W,
            uint64(SETUP_TIME - W),
            uint192(0),
            "x"
        );
    }

    function test_constructor_rejects_too_recent_seed() public {
        vm.expectRevert(IndexBaseRateV1.InvalidSeed.selector);
        new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W, W,
            uint64(SETUP_TIME - W + 1),
            uint192(RAY),
            "x"
        );
    }

    function test_constructor_rejects_seed_above_live() public {
        vm.expectRevert(IndexBaseRateV1.InvalidSeed.selector);
        new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W, W,
            uint64(SETUP_TIME - W),
            uint192(RAY + 1),
            "x"
        );
    }

    // L-22: the seed is also lower-bounded. A seed older than the boundary minus the
    // initial maxLiveGapSec (== twarWindowSec) — i.e. older than now − 2·W — could not
    // serve as a valid left anchor at deploy, so the constructor must reject it rather
    // than ship an oracle that reads isValid=false from block 0.
    function test_constructor_rejects_too_old_seed() public {
        vm.expectRevert(IndexBaseRateV1.InvalidSeed.selector);
        new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W, W,
            uint64(SETUP_TIME - 2 * W - 1), // one second past the freshness floor
            uint192(RAY),
            "x"
        );
    }

    // The freshness floor is inclusive: a seed exactly at now − 2·W is the oldest
    // admissible value and must both deploy and read valid immediately (gap == maxLiveGapSec).
    function test_constructor_accepts_seed_at_freshness_floor_and_reads_valid() public {
        IndexBaseRateV1 o = new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W, W,
            uint64(SETUP_TIME - 2 * W), // exactly maxLiveGapSec before the TWAR boundary
            uint192(RAY),
            "x"
        );

        (, bool isValid) = o.getRateByTenor(30 days);
        assertTrue(isValid, "boundary-fresh seed must read valid at deploy (no dead zone)");
    }

    // --------------------------------------------------------------------
    // Constructor / spacing validation (audit L-18)
    // --------------------------------------------------------------------

    // N − 1 minimum-spacing pokes must still span the TWAR window. A 12h window with
    // 1h spacing fails it: 7 × 1h = 7h < 12h, so permissionless hourly pokes would
    // evict every anchor older than `now − twarWindowSec` and break getRateByTenor.
    function test_constructor_rejects_unsafe_spacing() public {
        vm.expectRevert(IndexBaseRateV1.InvalidSpacing.selector);
        new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W,
            1 hours,
            uint64(SETUP_TIME - W),
            uint192(RAY),
            "x"
        );
    }

    // minSpacingSec × (N − 1) == twarWindowSec − 1: one second short of retention.
    function test_constructor_rejects_spacing_one_below_boundary() public {
        uint256 spacing = 1 hours;
        uint256 window = spacing * 7 + 1;
        vm.expectRevert(IndexBaseRateV1.InvalidSpacing.selector);
        new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            window,
            spacing,
            uint64(SETUP_TIME - window),
            uint192(RAY),
            "x"
        );
    }

    // minSpacingSec × (N − 1) == twarWindowSec exactly: the minimum safe config.
    function test_constructor_accepts_spacing_at_boundary() public {
        uint256 spacing = 1 hours;
        uint256 window = spacing * 7;
        IndexBaseRateV1 o = new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            window,
            spacing,
            uint64(SETUP_TIME - window),
            uint192(RAY),
            "x"
        );
        assertEq(o.twarWindowSec(), window, "deployed at boundary window");
        assertEq(o.minSpacingSec(), spacing, "deployed at boundary spacing");
    }

    // Spacing above the maxLiveGapSec cap: poke()'s TooEarly gate would lock keepers out
    // for longer than any admissible freshness gap, so reads go invalid on a recurring
    // schedule that neither pokes nor admin action can cure. Must fail at deploy — the
    // config starts valid and only breaks two windows later, so no smoke test catches it.
    function test_constructor_rejects_spacing_above_liveGap_cap() public {
        vm.expectRevert(IndexBaseRateV1.InvalidSpacing.selector);
        new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W,
            2 * W + 1,
            uint64(SETUP_TIME - W),
            uint192(RAY),
            "x"
        );
    }

    // Spacing exactly at the cap is the loosest admissible config.
    function test_constructor_accepts_spacing_at_liveGap_cap() public {
        IndexBaseRateV1 o = new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W,
            2 * W,
            uint64(SETUP_TIME - W),
            uint192(RAY),
            "x"
        );
        assertEq(o.minSpacingSec(), 2 * W, "deployed at cap spacing");
    }

    // Spacing in (twarWindowSec, cap] is accepted but starts outage-prone at the default
    // maxLiveGapSec == twarWindowSec; one setMaxLiveGapSec call to at least the spacing
    // makes on-schedule pokes outage-free. Pins the invariant that every config the
    // constructor accepts is curable with the existing admin knob.
    function test_spacing_at_cap_outage_free_once_gap_widened() public {
        uint256 spacing = 2 * W;
        IndexBaseRateV1 o = new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W,
            spacing,
            uint64(SETUP_TIME - W),
            uint192(RAY),
            "x"
        );
        src.setCumulativeIndex(RAY);
        src.setProjectionRate(5e16);

        // Default gap (== W) cannot keep up with 2W spacing: reads break before the
        // first permitted poke.
        vm.warp(SETUP_TIME + 2 * W + 1);
        (, bool okDefault) = o.getRateByTenor(30 days);
        assertFalse(okDefault, "outage at default maxLiveGapSec when spacing exceeds it");

        // Admin cure: widen the gap to the spacing.
        o.setMaxLiveGapSec(spacing);
        (, bool okWidened) = o.getRateByTenor(30 days);
        assertTrue(okWidened, "read valid again once maxLiveGapSec covers the spacing");

        // On-schedule pokes every `spacing` stay valid, checked at each cycle's
        // worst-case instant: one window after a poke minus 1s, where the previous
        // anchor's boundary gap peaks at spacing − 1 ≤ maxLiveGapSec.
        uint256 tk = SETUP_TIME + 2 * W + 1;
        o.poke();
        for (uint256 i = 0; i < 3; i++) {
            uint256 tNext = tk + spacing;
            vm.warp(tNext);
            o.poke();
            vm.warp(tk + spacing + W - 1);
            (, bool ok) = o.getRateByTenor(30 days);
            assertTrue(ok, "on-schedule pokes are outage-free at the widened gap");
            tk = tNext;
        }
    }

    // --------------------------------------------------------------------
    // Instant validity
    // --------------------------------------------------------------------

    function test_valid_immediately_after_deploy() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(_ratioRay(5e16));
        (, bool ok) = o.getRateByTenor(30 days);
        assertTrue(ok, "valid at deploy block when chord is non-flat");
    }

    function test_realized_twar_matches_lnWad_at_deploy() public {
        int256 R = 5e16;
        uint256 idx1 = _ratioRay(R);

        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(idx1);

        (int256 rateW, bool ok) = o.getRateByTenor(W);
        assertTrue(ok, "valid");

        uint256 ratioWad = idx1 / (RAY / WAD);
        int256 expectedW = int256(((ratioWad - WAD) * Y) / W);
        assertApproxEqAbs(rateW, expectedW, 1e10, "tenor-W self-consistency");
    }

    function test_tenor_bump_matches_pure_exp() public {
        int256 R = 30e16;
        uint256 idx1 = _ratioRay(R);

        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(idx1);

        uint256[5] memory tenors = [uint256(7 days), 14 days, 30 days, 60 days, 90 days];
        for (uint256 i; i < tenors.length; i++) {
            (int256 actual, bool ok) = o.getRateByTenor(tenors[i]);
            assertTrue(ok, "valid");
            int256 expected = _expectedTenorRate(R, tenors[i]);
            assertApproxEqAbs(actual, expected, 1e10, "tenor bump matches exp form");
        }
    }

    // --------------------------------------------------------------------
    // Tenor-bump exponent bound (L-10)
    // --------------------------------------------------------------------

    /// @dev An extreme rate·tenor product drives the compounding exponent u = r·T/YEAR past
    ///      MAX_BUMP_EXPONENT_WAD. Above that the post-exp scaling (fWad·YEAR) overflows
    ///      int256 (and higher still, expWad itself reverts). The read must fail closed
    ///      (isValid=false), not revert. 30% realized over a 400-year tenor gives u ≈ 120e18 —
    ///      in the band where expWad succeeds but the scaling overflows.
    function test_tenor_bump_extreme_exponent_returns_invalid_not_revert() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(_ratioRay(30e16)); // realized ≈ 30% APR

        (int256 rate, bool ok) = o.getRateByTenor(400 * Y);
        assertFalse(ok, "extreme exponent must read invalid");
        assertEq(rate, 0, "invalid read returns zero rate");

        // Same fail-closed behaviour through the batch path when any tenor is extreme.
        uint256[] memory tenors = new uint256[](2);
        tenors[0] = 30 days; // normal
        tenors[1] = 400 * Y; // extreme
        (, bool batchOk) = o.getRates(tenors);
        assertFalse(batchOk, "batch with one extreme tenor must read invalid");
    }

    /// @dev A large tenor whose exponent stays just under the ceiling still reads valid — the
    ///      bound rejects only genuinely overflowing inputs, not merely large ones.
    ///      30% × 300y ⇒ u ≈ 90e18 < MAX_BUMP_EXPONENT_WAD (100e18).
    function test_tenor_bump_under_ceiling_still_valid() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(_ratioRay(30e16)); // realized ≈ 30% APR

        (, bool ok) = o.getRateByTenor(300 * Y);
        assertTrue(ok, "exponent just under the ceiling must stay valid");
    }

    /// @dev Overflow hardening for the tenor bound (review follow-up to L-10). The bound is
    ///      checked BEFORE the rate·tenor multiply, so a tenor large enough to overflow that
    ///      product — or to wrap the uint256->int256 cast — fails closed (isValid=false) rather
    ///      than reverting or returning a garbage rate flagged valid:
    ///        - type(uint256).max casts to int256 -1; the pre-fix post-multiply check then saw a
    ///          tiny negative exponent and returned a ~0 rate with isValid=TRUE (silent corruption).
    ///        - 1e60 fits int256 but 0.3e18 · 1e60 overflows int256, reverting pre-fix.
    function test_tenor_bump_overflowing_tenor_fails_closed() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(_ratioRay(30e16)); // realized ≈ 30% APR — bump path is live

        (int256 r1, bool ok1) = o.getRateByTenor(type(uint256).max);
        assertFalse(ok1, "uint256-max tenor must read invalid, not wrap to a valid rate");
        assertEq(r1, 0, "invalid read returns zero rate");

        (int256 r2, bool ok2) = o.getRateByTenor(1e60);
        assertFalse(ok2, "multiply-overflowing tenor must read invalid, not revert");
        assertEq(r2, 0, "invalid read returns zero rate");

        // Batch path fails closed identically when one entry overflows.
        uint256[] memory tenors = new uint256[](2);
        tenors[0] = 30 days;
        tenors[1] = type(uint256).max;
        (, bool batchOk) = o.getRates(tenors);
        assertFalse(batchOk, "batch with an overflowing tenor must read invalid");
    }

    // --------------------------------------------------------------------
    // Floor
    // --------------------------------------------------------------------

    function test_floor_binds_when_above_realized() public {
        int256 realizedR = 5e16;
        uint256 floorWad = 8e16; // 8% > 5% realized
        uint256 idx1 = _ratioRay(realizedR);

        (IndexBaseRateV1 o, ) = _deployWithFloor(floorWad);
        src.setCumulativeIndex(idx1);

        (int256 rate30, bool ok) = o.getRateByTenor(30 days);
        assertTrue(ok, "valid");
        int256 expected = _expectedTenorRate(int256(floorWad), 30 days);
        assertApproxEqAbs(rate30, expected, 1e10, "floor binds at floorWad");
    }

    function test_floor_does_not_bind_when_below_realized() public {
        int256 realizedR = 10e16;
        uint256 floorWad = 3e16; // 3% < 10% realized
        uint256 idx1 = _ratioRay(realizedR);

        (IndexBaseRateV1 o, ) = _deployWithFloor(floorWad);
        src.setCumulativeIndex(idx1);

        (int256 rate30, bool ok) = o.getRateByTenor(30 days);
        assertTrue(ok, "valid");
        int256 expected = _expectedTenorRate(realizedR, 30 days);
        assertApproxEqAbs(rate30, expected, 1e10, "floor does not bind below realized");
    }

    function test_floor_invalid_when_floor_reports_invalid() public {
        uint256 idx1 = _ratioRay(5e16);
        (IndexBaseRateV1 o, MockMinimum f) = _deployWithFloor(8e16);
        src.setCumulativeIndex(idx1);

        f.setReportsValid(false);
        (, bool ok) = o.getRateByTenor(30 days);
        assertFalse(ok, "floor reports invalid -> oracle invalid");
    }

    function test_floor_invalid_when_floor_reverts() public {
        uint256 idx1 = _ratioRay(5e16);
        (IndexBaseRateV1 o, MockMinimum f) = _deployWithFloor(8e16);
        src.setCumulativeIndex(idx1);

        f.setReverts(true);
        (, bool ok) = o.getRateByTenor(30 days);
        assertFalse(ok, "floor reverts -> oracle invalid (caught by try/catch)");
    }

    // --------------------------------------------------------------------
    // Replace vs advance
    // --------------------------------------------------------------------

    function test_poke_same_block_replaces_head() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(_ratioRay(5e16));
        (uint8 headBefore, uint8 countBefore) = (o.head(), o.count());
        assertEq(headBefore, 1, "initial head=1");
        assertEq(countBefore, 2, "initial count=2");
        uint64 advanceBefore = o.lastAdvanceTimestamp();

        // Same block as the constructor's head write — dedup path.
        o.poke();

        assertEq(o.head(), headBefore, "head unchanged on same-block refresh");
        assertEq(o.count(), countBefore, "count unchanged on same-block refresh");
        assertEq(o.lastAdvanceTimestamp(), advanceBefore, "advance clock unchanged on dedup");
    }

    function test_poke_too_early_reverts() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(_ratioRay(5e16));

        // One second past head's block, well before minSpacingSec — must revert.
        vm.warp(SETUP_TIME + 1);
        vm.expectRevert(IndexBaseRateV1.TooEarly.selector);
        o.poke();

        // Still inside the window — still reverts.
        vm.warp(SETUP_TIME + W - 1);
        vm.expectRevert(IndexBaseRateV1.TooEarly.selector);
        o.poke();
    }

    function test_grief_pokes_cannot_delay_advancement() public {
        // Audit M-06: prior to the fix, repeated just-before-spacing pokes refreshed
        // the head's timestamp and pushed the advancement threshold forward
        // indefinitely. With lastAdvanceTimestamp gating advancement, the next legitimate
        // poke at lastAdvance + minSpacingSec still advances on schedule.
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(_ratioRay(5e16));

        uint64 advanceBefore = o.lastAdvanceTimestamp();

        // Attacker tries to spam-poke ~hourly through the entire window.
        for (uint256 dt = 1 hours; dt < W; dt += 1 hours) {
            vm.warp(SETUP_TIME + dt);
            vm.expectRevert(IndexBaseRateV1.TooEarly.selector);
            o.poke();
        }

        // Advance clock has not moved.
        assertEq(o.lastAdvanceTimestamp(), advanceBefore, "advance clock unmoved by grief attempts");

        // First legitimate poke at lastAdvance + minSpacingSec advances normally.
        vm.warp(SETUP_TIME + W);
        o.poke();
        assertEq(o.head(), 2, "head advanced on schedule despite grief attempts");
        assertEq(o.count(), 3, "count incremented");
        assertEq(o.lastAdvanceTimestamp(), uint64(SETUP_TIME + W), "advance clock updated");
    }

    function test_poke_after_minSpacing_advances_head() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(_ratioRay(5e16));
        (uint8 headBefore, uint8 countBefore) = (o.head(), o.count());

        vm.warp(SETUP_TIME + W);
        o.poke();

        assertEq(o.head(), uint8((uint256(headBefore) + 1) % 8), "head advanced");
        assertEq(o.count(), countBefore + 1, "count incremented");
    }

    function test_spam_pokes_do_not_compress_buffer() public {
        IndexBaseRateV1 o = _deployNoFloor();
        (uint64 seedTsBefore, uint192 seedIdxBefore) = o.observations(0);

        for (uint256 i = 0; i < 50; i++) {
            o.poke();
        }

        (uint64 seedTsAfter, uint192 seedIdxAfter) = o.observations(0);
        assertEq(seedTsAfter, seedTsBefore, "seed timestamp unchanged");
        assertEq(seedIdxAfter, seedIdxBefore, "seed index unchanged");
        assertEq(o.count(), 2, "no slot advancement under spam");
        assertEq(o.head(), 1, "head still on slot 1");
    }

    // --------------------------------------------------------------------
    // Bracketing — post-target growth must not smear into the estimate
    // --------------------------------------------------------------------

    function test_bracketing_ignores_post_target_growth() public {
        // Lay anchors at +W and +2W while the index is flat at RAY, then put ALL
        // growth strictly after the +2W anchor. Reading at +2.5W puts the TWAR
        // boundary (+1.5W) between the two flat stored anchors. A true bracketing
        // lookup resolves historicalIdx == RAY from those anchors, so the quote
        // reflects the real (boundary, now] growth — undistorted by where in the
        // interpolation span the growth actually landed. The pre-fix code, which
        // chorded the +W anchor straight to the live index, would smear part of
        // the post-boundary jump backward and understate the trailing rate.
        IndexBaseRateV1 o = _deployNoFloor();
        src.setProjectionRate(0);
        src.setCumulativeIndex(RAY);

        vm.warp(SETUP_TIME + W);
        o.poke();
        vm.warp(SETUP_TIME + 2 * W);
        o.poke();

        int256 R = 5e16;
        src.setCumulativeIndex(_ratioRay(R));

        vm.warp(SETUP_TIME + 2 * W + W / 2);
        (int256 rate, bool ok) = o.getRateByTenor(W);
        assertTrue(ok, "valid with anchors bracketing the boundary");
        assertApproxEqAbs(rate, _expectedTenorRate(R, W), 1e11, "bracketed rate ignores post-target growth");
    }

    // --------------------------------------------------------------------
    // Bounded staleness — left-anchor gap gated by maxLiveGapSec
    // --------------------------------------------------------------------

    function test_default_maxLiveGap_equals_window() public {
        IndexBaseRateV1 o = _deployNoFloor();
        assertEq(o.maxLiveGapSec(), W, "constructor seeds maxLiveGapSec to twarWindowSec");
    }

    function test_keeper_outage_valid_within_max_live_gap() public {
        // No pokes: the youngest stored anchor is the deploy head at SETUP_TIME.
        // At +2W the boundary (+W) sits exactly maxLiveGapSec (== W) past that
        // anchor, so the live-read fallback is still accepted.
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(RAY);
        src.setProjectionRate(5e16);

        vm.warp(SETUP_TIME + 2 * W);
        (, bool ok) = o.getRateByTenor(30 days);
        assertTrue(ok, "valid while youngest anchor is within maxLiveGapSec of the boundary");
    }

    function test_keeper_outage_invalid_past_max_live_gap() public {
        // One second past the tolerated gap — the stale-to-live chord is now
        // unbounded relative to maxLiveGapSec, so the quote is rejected.
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(RAY);
        src.setProjectionRate(5e16);

        vm.warp(SETUP_TIME + 2 * W + 1);
        (, bool ok) = o.getRateByTenor(30 days);
        assertFalse(ok, "invalid once the live-read chord exceeds maxLiveGapSec");
    }

    function test_single_poke_cannot_revive_stale_oracle() public {
        // poke() is permissionless. After an outage past maxLiveGapSec, a single
        // poke lays a fresh RIGHT anchor at the current block — but the LEFT
        // anchor is still the pre-outage observation, so the bracket would chord
        // across the whole outage. The gap check is measured against the left
        // anchor, so the quote stays rejected: a stored right anchor is NOT a
        // bypass of the staleness bound.
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(RAY);
        src.setProjectionRate(5e16);

        vm.warp(SETUP_TIME + 7 days);
        (, bool okStale) = o.getRateByTenor(30 days);
        assertFalse(okStale, "invalid after a 7d keeper outage");

        o.poke();
        (, bool okAfterPoke) = o.getRateByTenor(30 days);
        assertFalse(okAfterPoke, "a single poke must not revive a stale oracle");
    }

    function test_recovery_after_outage_takes_a_fresh_window() public {
        // Recovery requires laying fresh observations that bracket the boundary:
        // once an anchor poked after the outage has aged to within maxLiveGapSec
        // of the TWAR boundary, the oracle quotes again.
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(RAY);
        src.setProjectionRate(5e16);

        uint256 resume = SETUP_TIME + 7 days;
        vm.warp(resume);
        o.poke(); // fresh anchor at `resume`
        (, bool okImmediately) = o.getRateByTenor(30 days);
        assertFalse(okImmediately, "still invalid right after resuming pokes");

        vm.warp(resume + W);
        o.poke(); // the `resume` anchor now sits exactly at the boundary
        (, bool okRecovered) = o.getRateByTenor(30 days);
        assertTrue(okRecovered, "valid once a fresh anchor brackets the boundary");
    }

    function test_setMaxLiveGap_extends_outage_tolerance() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(RAY);
        src.setProjectionRate(5e16);

        vm.warp(SETUP_TIME + 2 * W + 1);
        (, bool okBefore) = o.getRateByTenor(30 days);
        assertFalse(okBefore, "invalid at the default gap");

        o.setMaxLiveGapSec(2 * W);
        (, bool okAfter) = o.getRateByTenor(30 days);
        assertTrue(okAfter, "valid after admin widens maxLiveGapSec");
    }

    function test_setMaxLiveGap_only_owner() public {
        IndexBaseRateV1 o = _deployNoFloor();
        vm.prank(address(0xBEEF));
        vm.expectRevert();
        o.setMaxLiveGapSec(1 days);
    }

    function test_setMaxLiveGap_updates_value_and_emits() public {
        IndexBaseRateV1 o = _deployNoFloor();
        vm.expectEmit(false, false, false, true, address(o));
        emit MaxLiveGapUpdated(W, 2 * W);
        o.setMaxLiveGapSec(2 * W);
        assertEq(o.maxLiveGapSec(), 2 * W, "value updated");
    }

    function test_constructor_sets_maxLiveGapCap_to_two_windows() public {
        IndexBaseRateV1 o = _deployNoFloor();
        assertEq(o.maxLiveGapSecCap(), 2 * W, "cap seeded to 2 * twarWindowSec");
    }

    function test_setMaxLiveGap_at_cap_succeeds() public {
        IndexBaseRateV1 o = _deployNoFloor();
        o.setMaxLiveGapSec(2 * W);
        assertEq(o.maxLiveGapSec(), 2 * W, "exactly-at-cap permitted");
    }

    function test_setMaxLiveGap_above_cap_reverts() public {
        IndexBaseRateV1 o = _deployNoFloor();
        vm.expectRevert(IndexBaseRateV1.MaxLiveGapTooLarge.selector);
        o.setMaxLiveGapSec(2 * W + 1);
    }

    function test_setMaxLiveGap_can_tighten_to_zero() public {
        IndexBaseRateV1 o = _deployNoFloor();
        o.setMaxLiveGapSec(0);
        assertEq(o.maxLiveGapSec(), 0, "owner may always tighten");
    }

    // --------------------------------------------------------------------
    // Ring rotation
    // --------------------------------------------------------------------

    function test_ring_rotation_through_full_buffer() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(RAY);
        src.setProjectionRate(5e16);

        uint256 t = SETUP_TIME;
        for (uint256 i = 0; i < 7; i++) {
            t += W;
            vm.warp(t);
            o.poke();
        }

        assertEq(o.head(), 0, "head wrapped to 0");
        assertEq(o.count(), 8, "count saturated at N");

        (, bool ok) = o.getRateByTenor(W);
        assertTrue(ok, "valid post-rotation");
    }

    // --------------------------------------------------------------------
    // Source / monotonicity
    // --------------------------------------------------------------------

    function test_poke_clamps_on_index_decrease() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setProjectionRate(0);
        src.setCumulativeIndex(RAY);

        vm.warp(SETUP_TIME + W);
        uint256 high = _ratioRay(5e16);
        src.setCumulativeIndex(high);
        o.poke();

        // Dip below the stored floor — must NOT revert; must emit IndexClamped
        // and retain the prior floor as the stored head value.
        uint256 dipped = high - 5;
        src.setCumulativeIndex(dipped);
        vm.warp(SETUP_TIME + 2 * W);

        vm.expectEmit(false, false, false, true);
        emit IndexClamped(_currentLiveIdx(), high);
        o.poke();

        (, uint192 rayIndex) = o.observations(o.head());
        assertEq(uint256(rayIndex), high, "head clamped up to prior floor");
    }

    function test_read_clamps_liveIdx_below_left_anchor() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setProjectionRate(0);

        // Source dips a few wei below the stored seed anchor (RAY at SETUP_TIME - W).
        src.setCumulativeIndex(RAY - 5);

        (int256 rate, bool ok) = o.getRateByTenor(W);
        assertTrue(ok, "read must remain valid under sub-RAY source dip");
        assertEq(rate, 0, "clamped read yields zero rate when anchors are flat");
    }

    // A *material* drop below the high-water (here ~half the prior elevation, far beyond
    // ROLLBACK_TOLERANCE_WAD) is a real economic decrease the monotone clamp must not mask:
    // the read must report invalid rather than a clamped zero, so no fixed leg is priced
    // while the settlement index would be frozen at the masked high-water.
    function test_read_rejects_material_drop_below_historicalIdx() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setProjectionRate(0);

        // Advance head to an elevated high-water at SETUP_TIME + W.
        vm.warp(SETUP_TIME + W);
        uint256 high = _ratioRay(5e16);
        src.setCumulativeIndex(high);
        o.poke();
        // Observations: [(SETUP_TIME - W, RAY), (SETUP_TIME, RAY), (SETUP_TIME + W, high)].

        // Warp halfway into the next window so the TWAR target sits between the last
        // two stored anchors and the historical index is interpolated > RAY.
        vm.warp(SETUP_TIME + W + W / 2);
        uint256 expectedHistorical = (RAY + high) / 2;

        // liveIdx just below historicalIdx — but ~3.4e-5 below the `high` high-water,
        // which exceeds the rollback tolerance.
        uint256 liveBelow = expectedHistorical - 1;
        src.setCumulativeIndex(liveBelow);

        (, bool ok) = o.getRateByTenor(W);
        assertFalse(ok, "material drop below high-water must report invalid, not a masked zero");
    }

    function test_strictly_monotonic_source_emits_no_clamp() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setProjectionRate(0);

        vm.recordLogs();
        uint256 idx = RAY;
        for (uint256 i = 1; i <= 5; i++) {
            vm.warp(SETUP_TIME + i * W);
            idx = (idx * 101) / 100; // strictly increasing
            src.setCumulativeIndex(idx);
            o.poke();
        }

        bytes32 clampedSig = keccak256("IndexClamped(uint256,uint256)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length > 0) {
                assertFalse(
                    logs[i].topics[0] == clampedSig,
                    "strictly-monotonic source must never trigger IndexClamped"
                );
            }
        }
    }

    // Core exploit: liveIdx ABOVE the window-ago historical anchor but BELOW the recent
    // high-water. Without the guard this quotes a POSITIVE fixed rate (ratio =
    // liveIdx/historicalIdx > 1) while a high-water-clamped settlement index stays frozen,
    // letting a BUY_FLOATING buyer collect a fixed leg against a near-zero floating leg.
    // Note: an anchor-only reject (liveIdx vs historicalIdx) would MISS this, since here
    // liveIdx > historicalIdx — the comparison must be against the high-water.
    function test_read_rejects_rollback_that_would_quote_positive() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setProjectionRate(0);

        // Establish a high-water well above the flat RAY anchors.
        vm.warp(SETUP_TIME + W);
        uint256 high = _ratioRay(5e16);
        src.setCumulativeIndex(high);
        o.poke();
        // Observations: [(SETUP_TIME - W, RAY), (SETUP_TIME, RAY), (SETUP_TIME + W, high)].

        // Read at +1.5W: target +0.5W brackets left=(SETUP_TIME, RAY), right=(+W, high),
        // so historicalIdx = (RAY + high) / 2.
        vm.warp(SETUP_TIME + W + W / 2);
        uint256 historical = (RAY + high) / 2;

        // liveIdx strictly between historicalIdx and the high-water -> old code: positive.
        uint256 liveBetween = (historical + high) / 2;
        assertGt(liveBetween, historical, "setup: liveIdx above historical (old code would quote positive)");
        assertLt(liveBetween, high, "setup: liveIdx below high-water");
        src.setCumulativeIndex(liveBetween);

        (, bool ok) = o.getRateByTenor(W);
        assertFalse(ok, "rollback below high-water must be invalid even when it would quote positive");
    }

    // The guard absorbs decreases within ROLLBACK_TOLERANCE_WAD (rounding drift) and
    // rejects anything beyond it. Pinned at the exact boundary against the RAY high-water.
    function test_rollback_guard_tolerance_boundary() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setProjectionRate(0);
        // head high-water = RAY (deploy head); flat RAY anchors -> historicalIdx = RAY.

        uint256 threshold = (RAY * o.ROLLBACK_TOLERANCE_WAD()) / WAD; // 1e21

        // Exactly at the tolerance: not a material drop -> absorbed by the clamp, valid.
        src.setCumulativeIndex(RAY - threshold);
        (int256 rateAt, bool okAt) = o.getRateByTenor(W);
        assertTrue(okAt, "drop exactly at tolerance is absorbed (valid)");
        assertEq(rateAt, 0, "absorbed drop clamps to a zero rate");

        // One wei beyond the tolerance: material -> rejected.
        src.setCumulativeIndex(RAY - threshold - 1);
        (, bool okOver) = o.getRateByTenor(W);
        assertFalse(okOver, "drop one wei beyond tolerance reports invalid");
    }

    // Proxy for Aave/Compound (strictly non-decreasing): a monotonically growing source
    // keeps liveIdx >= high-water at every read, so the rollback guard never trips.
    function test_monotonic_growth_never_triggers_rollback_guard() public {
        IndexBaseRateV1 o = _deployNoFloor();
        src.setProjectionRate(0);

        uint256 idx = RAY;
        uint256 t = SETUP_TIME;
        for (uint256 i = 1; i <= 7; i++) {
            t += W;
            vm.warp(t);
            idx = (idx * 1001) / 1000; // +0.1% per step, strictly increasing
            src.setCumulativeIndex(idx);
            o.poke();
            (, bool ok) = o.getRateByTenor(W);
            assertTrue(ok, "monotonic growth must never be rejected by the rollback guard");
        }
    }

    /// @dev Returns the source's current `getCumulativeIndex()` reading for use in
    ///      `expectEmit` calls where the live value is the first event arg.
    function _currentLiveIdx() internal view returns (uint256) {
        (uint256 v, ) = src.getCumulativeIndex();
        return v;
    }

    // --------------------------------------------------------------------
    // Batch reads
    // --------------------------------------------------------------------

    function test_getRateByTenor_zero_returns_invalid() public {
        int256 R = 12e16;
        src.setCumulativeIndex(_ratioRay(R));

        IndexBaseRateV1 o = _deployNoFloor();

        (int256 rate, bool ok) = o.getRateByTenor(0);
        assertFalse(ok, "zero tenor must report invalid");
        assertEq(rate, 0, "zero tenor returns zero rate");
    }

    function test_getRates_zero_in_batch_returns_invalid() public {
        int256 R = 12e16;
        src.setCumulativeIndex(_ratioRay(R));

        IndexBaseRateV1 o = _deployNoFloor();

        uint256[] memory tenors = new uint256[](3);
        tenors[0] = 7 days;
        tenors[1] = 0;
        tenors[2] = 90 days;

        (int256[] memory rates, bool ok) = o.getRates(tenors);
        assertFalse(ok, "any zero in batch invalidates batch");
        for (uint256 i; i < rates.length; i++) {
            assertEq(rates[i], 0, "invalid batch must return fully-zeroed rates");
        }
    }

    function test_getRates_batches_match_single_calls() public {
        int256 R = 12e16;
        uint256 idx1 = _ratioRay(R);

        IndexBaseRateV1 o = _deployNoFloor();
        src.setCumulativeIndex(idx1);

        uint256[] memory tenors = new uint256[](3);
        tenors[0] = 7 days;
        tenors[1] = 30 days;
        tenors[2] = 90 days;

        (int256[] memory batch, bool okBatch) = o.getRates(tenors);
        assertTrue(okBatch, "batch valid");

        for (uint256 i; i < tenors.length; i++) {
            (int256 single, bool okSingle) = o.getRateByTenor(tenors[i]);
            assertTrue(okSingle, "single valid");
            assertEq(batch[i], single, "batch matches single");
        }
    }

    // --------------------------------------------------------------------
    // uint192 storage bound (Observation.rayIndex)
    //
    // `_realizedTwar` already refused an out-of-spec live reading, but `poke()` wrote the
    // truncated value into the ring regardless -- so once the source returned to range, reads
    // went valid again over a corrupted anchor. The write path now fails closed too, matching
    // MorphoBaseRateV1 and the claim `_realizedTwar`'s own comment already made.
    // --------------------------------------------------------------------

    function test_constructor_rejects_source_above_uint192() public {
        src.setCumulativeIndex(uint256(type(uint192).max) + 1);
        vm.expectRevert(IndexBaseRateV1.IndexOverflow.selector);
        _deployNoFloor();
    }

    function test_poke_rejects_source_above_uint192() public {
        IndexBaseRateV1 o = _deployNoFloor();

        vm.warp(SETUP_TIME + W);
        src.setCumulativeIndex(uint256(type(uint192).max) + 1);

        vm.expectRevert(IndexBaseRateV1.IndexOverflow.selector);
        o.poke();
    }

    /// POSITIVE CONTROL: the bound is at uint192, not below it. Exactly type(uint192).max is
    /// accepted and stored verbatim -- a guard that were off by one, or that still truncated,
    /// fails here rather than passing silently alongside the two reverts above.
    function test_poke_accepts_exactly_uint192_max() public {
        IndexBaseRateV1 o = _deployNoFloor();

        vm.warp(SETUP_TIME + W);
        src.setCumulativeIndex(uint256(type(uint192).max));
        o.poke();

        (, uint192 stored) = o.observations(o.head());
        assertEq(uint256(stored), uint256(type(uint192).max), "boundary value stored untruncated");
    }
}
