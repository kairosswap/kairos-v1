// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/lib/RateIndexLib.sol";
import "../contracts/lib/SwapFormulas.sol";
import "../contracts/lib/Errors.sol";
import "../contracts/interfaces/Types.sol";
import "./mocks/MockOracle.sol";

/// Regression for the MAX_INDEX bound on floating rate indices.
///
/// `RateIndexLib.Snapshot` packs the index into uint208. Before this bound the narrowing casts in
/// `_appendSnapshot` were raw, so an index past 2^208 was stored as `value mod 2^208` — an
/// arbitrary number that could land BELOW a swap's entry index and invert the sign of its P&L,
/// while `indices[oracle]` kept the untruncated value. The Cumulative monotonic clamp compares
/// against that untruncated value, so it never fired on the truncated series and the corruption
/// was permanent.
///
/// Every producer of an index now enforces the bound: `readCumulativeIndex` (the single raw
/// Cumulative read) and `indexFromCumulativeRateTimeCompound` (via MAX_COMPOUND_EXP_WAD). The
/// checks in `_appendSnapshot` and `getIndexAtVirtual` are backstops at the narrowing sites.
contract Harness {
    using RateIndexLib for RateIndexLib.RateIndex;

    RateIndexLib.RateIndex internal rateIndex;

    function initialize(address oracle, Types.RateConvention convention) external {
        rateIndex.initialize(oracle, convention);
    }

    function update(address oracle) external returns (uint256) {
        return rateIndex.update(oracle);
    }

    function getIndex(address oracle) external view returns (uint256) {
        return rateIndex.getIndex(oracle);
    }

    function getIndexAt(address oracle, uint256 t) external view returns (uint256) {
        return rateIndex.getIndexAt(oracle, t);
    }

    function getIndexAtVirtual(
        address oracle,
        uint256 targetTime,
        uint256 virtualTs,
        uint256 virtualIdx
    ) external view returns (uint256) {
        return RateIndexLib.getIndexAtVirtual(rateIndex, oracle, targetTime, virtualTs, virtualIdx);
    }

    function snapCount(address oracle) external view returns (uint256) {
        return rateIndex.snapshots[oracle].length;
    }

    /// @dev External wrapper so `vm.expectRevert` sees the revert at a lower call depth —
    ///      the library function is `internal` and would otherwise inline into the test.
    function compoundIndex(int256 crt) external pure returns (uint256) {
        return SwapFormulas.indexFromCumulativeRateTimeCompound(crt);
    }

    function snapVal(address oracle, uint256 i) external view returns (uint256) {
        return rateIndex.snapshots[oracle][i].indexValue;
    }
}

contract RateIndexBoundsRegression is Test {
    uint256 constant SETUP_TIME = 1_800_000_000;
    uint256 constant MAX_INDEX = type(uint208).max; // ~4.11e62
    uint256 constant U192_MAX = type(uint192).max; // ~6.28e57

    Harness h;
    MockOracle oracle;

    function setUp() public {
        vm.warp(SETUP_TIME);
        h = new Harness();
        oracle = new MockOracle();
        oracle.setValue(0); // no auto-projection between explicit sets
    }

    // ─────────────────────────── Cumulative: the raw-read chokepoint ───────────────────────────

    /// An out-of-range Cumulative reading is refused, and the refusal rolls back the live index
    /// written immediately before the append — so the poisoned-floor state is unreachable.
    function test_cumulative_above_max_reverts_and_rolls_back() public {
        oracle.setCumulativeIndex(12e26);
        h.initialize(address(oracle), Types.RateConvention.Cumulative);

        uint256 idxBefore = h.getIndex(address(oracle));
        uint256 snapsBefore = h.snapCount(address(oracle));

        vm.warp(SETUP_TIME + 60);
        oracle.setCumulativeIndex(MAX_INDEX + 1);

        vm.expectRevert(Errors.E731.selector);
        h.update(address(oracle));

        // POSITIVE CONTROL: the revert left no trace. Both the live index and the snapshot array
        // are untouched — this is what makes the old "poisoned floor is unrecoverable" case
        // unreachable rather than merely harder to hit.
        assertEq(h.getIndex(address(oracle)), idxBefore, "live index rolled back");
        assertEq(h.snapCount(address(oracle)), snapsBefore, "no snapshot appended");
    }

    /// The guard is not over-broad: exactly MAX_INDEX is accepted and round-trips bit-for-bit.
    /// This is the boundary control — a bound set one too low would silently break large-but-valid
    /// sources, and the assertion below would catch it.
    function test_cumulative_at_max_appends_exactly() public {
        oracle.setCumulativeIndex(12e26);
        h.initialize(address(oracle), Types.RateConvention.Cumulative);

        vm.warp(SETUP_TIME + 60);
        oracle.setCumulativeIndex(MAX_INDEX);
        uint256 live = h.update(address(oracle));

        assertEq(live, MAX_INDEX, "boundary value accepted");
        assertEq(h.snapVal(address(oracle), 1), MAX_INDEX, "snapshot stores it untruncated");
        assertEq(h.getIndex(address(oracle)), h.snapVal(address(oracle), 1), "live == stored");
    }

    /// The bound holds on the seeding path too, not just on update().
    function test_initialize_above_max_reverts() public {
        oracle.setCumulativeIndex(MAX_INDEX + 1);
        vm.expectRevert(Errors.E731.selector);
        h.initialize(address(oracle), Types.RateConvention.Cumulative);
    }

    /// After a rejected reading the oracle recovers normally — the index tracks the source rather
    /// than staying pinned to a poisoned high-water.
    function test_recovers_after_rejected_reading() public {
        oracle.setCumulativeIndex(12e26);
        h.initialize(address(oracle), Types.RateConvention.Cumulative);

        vm.warp(SETUP_TIME + 60);
        oracle.setCumulativeIndex(MAX_INDEX + 1);
        vm.expectRevert(Errors.E731.selector);
        h.update(address(oracle));

        // Source is fixed; the index resumes tracking it.
        for (uint256 i = 1; i <= 3; i++) {
            vm.warp(SETUP_TIME + 60 + i * 1 days);
            oracle.setCumulativeIndex(12e26 + i * 1e24);
            h.update(address(oracle));
        }
        assertEq(h.getIndex(address(oracle)), 12e26 + 3e24, "index follows the recovered source");

        uint256 n = h.snapCount(address(oracle));
        assertEq(h.snapVal(address(oracle), n - 1), 12e26 + 3e24, "latest snapshot is clean");
    }

    // ─────────────────────── SpotCompound: the derivation chokepoint ───────────────────────

    /// The band that used to wrap silently. expWad tolerates ~135.3 e-folds but the index passes
    /// MAX_INDEX at ~82, so this reading — in-bounds for MAX_RATE_WAD — previously produced a
    /// truncated snapshot. It now reverts at the producer.
    function test_spotCompound_reverts_instead_of_wrapping() public {
        oracle.setValue(15e25); // 1.5e26 WAD, inside MAX_RATE_WAD (1e27)
        h.initialize(address(oracle), Types.RateConvention.SpotCompoundRate);

        // crt = 1.5e26 * 20 = 3e27 -> exponent ~95.1e18, past MAX_COMPOUND_EXP_WAD (82e18).
        vm.warp(SETUP_TIME + 20);
        vm.expectRevert(Errors.E726.selector);
        h.update(address(oracle));
    }

    /// POSITIVE CONTROL for the retargeted threshold: just below it, a very large index is still
    /// produced and stored without truncation. The stored value here (~1.1e60) deliberately
    /// EXCEEDS uint192 while fitting uint208, pinning the bound to the right width — a guard set
    /// at uint192 would fail this test, and one that still masked would fail the equality.
    function test_spotCompound_below_threshold_round_trips_exactly() public {
        oracle.setValue(12e25); // 1.2e26 WAD
        h.initialize(address(oracle), Types.RateConvention.SpotCompoundRate);

        // crt = 1.2e26 * 20 = 2.4e27 -> exponent ~76.1e18, inside the bound.
        vm.warp(SETUP_TIME + 20);
        uint256 live = h.update(address(oracle));

        assertGt(live, U192_MAX, "index exceeds uint192 (bound is at uint208, not narrower)");
        assertLe(live, MAX_INDEX, "index within the snapshot bound");
        assertEq(h.snapVal(address(oracle), 1), live, "snapshot equals the live index -- no truncation");
    }

    // ───────────────────────────── Backstops at the cast sites ─────────────────────────────

    /// `getIndexAtVirtual` used to mask its virtual point to uint208, so a view could price a
    /// truncated index the state-changing path refuses. It now rejects instead.
    function test_getIndexAtVirtual_rejects_out_of_range() public {
        oracle.setCumulativeIndex(12e26);
        h.initialize(address(oracle), Types.RateConvention.Cumulative);

        vm.warp(SETUP_TIME + 60);
        vm.expectRevert(Errors.E731.selector);
        h.getIndexAtVirtual(address(oracle), SETUP_TIME + 30, SETUP_TIME + 60, MAX_INDEX + 1);
    }

    // ─────────────────────── Derived-constant pins ───────────────────────

    /// MAX_COMPOUND_EXP_WAD is DERIVED from MAX_INDEX and INITIAL_INDEX, and the guard admits it
    /// inclusively. Pin both halves: the ceiling exponent must produce a representable index (so
    /// `>=` would reject a valid state), and one wei above it must be rejected.
    function test_exponent_at_ceiling_is_representable() public view {
        uint256 atCeiling = h.compoundIndex(SwapFormulas.MAX_COMPOUND_EXP_WAD * int256(uint256(31536000)));
        assertLe(atCeiling, SwapFormulas.MAX_INDEX, "e^MAX_COMPOUND_EXP_WAD must fit the snapshot bound");
        assertGt(atCeiling, type(uint192).max, "ceiling index is genuinely large, not a degenerate 0");
    }

    function test_exponent_above_ceiling_reverts() public {
        vm.expectRevert(Errors.E726.selector);
        h.compoundIndex((SwapFormulas.MAX_COMPOUND_EXP_WAD + 1) * int256(uint256(31536000)));
    }

    /// Drift pin: `Snapshot.indexValue`'s width and `MAX_INDEX` are linked only by comment —
    /// Solidity cannot derive a struct field's width from a constant. Widening the field without
    /// updating MAX_INDEX would silently keep the bound narrow; this makes that loud.
    function test_maxIndex_tracks_snapshot_field_width() public pure {
        assertEq(SwapFormulas.MAX_INDEX, type(uint208).max, "MAX_INDEX must match Snapshot.indexValue width");
    }

    /// POSITIVE CONTROL: the same call with an in-range virtual point resolves normally, so the
    /// test above is proving a bound rather than a broken code path.
    function test_getIndexAtVirtual_accepts_in_range() public {
        oracle.setCumulativeIndex(12e26);
        h.initialize(address(oracle), Types.RateConvention.Cumulative);

        vm.warp(SETUP_TIME + 60);
        uint256 resolved = h.getIndexAtVirtual(address(oracle), SETUP_TIME + 30, SETUP_TIME + 60, 13e26);
        assertGe(resolved, 12e26, "interpolates between the stored anchor and the virtual point");
        assertLe(resolved, 13e26, "stays inside the bracket");
    }
}
