// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../../contracts/lib/RateIndexLib.sol";
import "../../contracts/lib/Errors.sol";
import { Types } from "../../contracts/interfaces/Types.sol";

/// @notice Halmos symbolic property tests for RateIndexLib.
///         RateIndexLib's functions take a `RateIndex storage` reference, so this
///         harness owns one and exposes the library through external check functions.
///         The harness calls the INTERNAL twins (`_initialize`, `_getIndexAt`, ...) of the
///         public linked entry points: internal calls inline the library code into this
///         contract, keeping its bytecode free of library-link placeholders, which halmos
///         cannot parse. The public functions are one-line forwarders to these twins, so
///         the verified bodies are the production bodies.
///
///         Scope note: code paths that call out to the rate oracle (`update` and the fresh-state
///         branch of `initialize`) are NOT covered here. Halmos treats external calls as opaque,
///         so even self-call mocking causes those paths to revert under symbolic execution.
///         Reaching them would require `vm.mockCall` with concrete returns (weakening the proof
///         to a single oracle response) or installing halmos-cheatcodes for symbolic mocking.
///         The properties below cover everything the library does WITHOUT an oracle round-trip:
///         the storage-read getters, the no-op branch of `initialize`, the revert-on-mismatch
///         branch, and `getIndexAt`'s edge cases over a manually-prepared snapshot array.
contract RateIndexLibHalmos is Test {
    RateIndexLib.RateIndex private idx;

    // ========== Pure storage getters ==========

    /// @notice getIndex returns whatever is in `indices[oracle]`.
    function check_getIndex_returnsStoredValue(address oracle, uint256 v) external {
        idx.indices[oracle] = v;
        assert(RateIndexLib.getIndex(idx, oracle) == v);
    }

    /// @notice getLastUpdate returns whatever is in `lastUpdates[oracle]`.
    function check_getLastUpdate_returnsStoredValue(address oracle, uint256 t) external {
        idx.lastUpdates[oracle] = t;
        assert(RateIndexLib.getLastUpdate(idx, oracle) == t);
    }

    /// @notice getConvention returns whatever is in `conventions[oracle]`.
    function check_getConvention_returnsStoredValue(address oracle, Types.RateConvention c) external {
        idx.conventions[oracle] = c;
        assert(RateIndexLib._getConvention(idx, oracle) == c);
    }

    /// @notice getCumulativeRateTime returns whatever is in `cumulativeRateTime[oracle]`.
    function check_getCumulativeRateTime_returnsStoredValue(address oracle, int256 v) external {
        idx.cumulativeRateTime[oracle] = v;
        assert(RateIndexLib.getCumulativeRateTime(idx, oracle) == v);
    }

    // ========== initialize() control-flow on already-initialized state ==========

    /// @notice initialize() on an already-initialized oracle with the SAME convention is a no-op.
    /// @dev Avoids the oracle-call path entirely. Catches regressions where the function would
    ///      re-write storage or re-emit a snapshot when called twice with the same convention.
    function check_initialize_sameConvention_isNoOp(
        address oracle,
        Types.RateConvention c,
        uint256 priorLastUpdate,
        uint256 priorIndex
    ) external {
        vm.assume(priorLastUpdate != 0);
        idx.lastUpdates[oracle] = priorLastUpdate;
        idx.conventions[oracle] = c;
        idx.indices[oracle] = priorIndex;

        RateIndexLib._initialize(idx, oracle, c);

        // No-op branch: state unchanged.
        assert(idx.lastUpdates[oracle] == priorLastUpdate);
        assert(idx.indices[oracle] == priorIndex);
        assert(idx.conventions[oracle] == c);
    }

    /// @notice initialize() on an already-initialized oracle with a DIFFERENT convention reverts.
    /// @dev Tests the convention-mismatch guard. Halmos: if the call doesn't revert, the
    ///      assert(false) fires; if it does revert, this function returns from the catch with
    ///      `reverted == true`, and we assert that.
    function check_initialize_differentConvention_reverts(
        address oracle,
        Types.RateConvention stored,
        Types.RateConvention attempted,
        uint256 priorLastUpdate
    ) external {
        vm.assume(priorLastUpdate != 0);
        vm.assume(stored != attempted);
        idx.lastUpdates[oracle] = priorLastUpdate;
        idx.conventions[oracle] = stored;

        try this._extInitialize(oracle, attempted) {
            assert(false); // reaching here means it did NOT revert — that's a bug
        } catch (bytes memory data) {
            // Match the specific E607 selector — a bare `catch` would also accept
            // unrelated reverts and silently pass over real regressions.
            assert(data.length >= 4);
            assert(bytes4(data) == Errors.E607.selector);
        }
    }

    /// @dev External wrapper purely to enable try/catch on a library call.
    function _extInitialize(address oracle, Types.RateConvention c) external {
        require(msg.sender == address(this), "self-only");
        RateIndexLib._initialize(idx, oracle, c);
    }

    // ========== getIndexAt edge cases ==========

    /// @notice getIndexAt with an empty snapshot array returns 0 (the documented "unreachable" branch).
    function check_getIndexAt_emptySnapshots_returnsZero(address oracle, uint256 t) external view {
        assert(idx.snapshots[oracle].length == 0);
        uint256 r = RateIndexLib._getIndexAt(idx, oracle, t);
        assert(r == 0);
    }

    /// @notice With exactly one snapshot, getIndexAt returns that snapshot's value for any target.
    /// @dev Three branches all converge on the single value:
    ///        - target < snap.timestamp → "before first" branch returns snap.indexValue
    ///        - target == snap.timestamp → "exact match" branch returns snap.indexValue
    ///        - target > snap.timestamp → "len == 1" extrapolation guard returns snap.indexValue
    function check_getIndexAt_singleSnapshot_isConstant(
        address oracle,
        uint48 ts,
        uint208 v,
        uint256 target
    ) external {
        idx.snapshots[oracle].push(RateIndexLib.Snapshot({timestamp: ts, indexValue: v}));

        uint256 r = RateIndexLib._getIndexAt(idx, oracle, target);

        assert(r == v);
    }

    /// @notice getIndexAt at a target equal to a snapshot's exact timestamp returns that snapshot's value.
    /// @dev Setup with two snapshots; query the second one's exact timestamp.
    function check_getIndexAt_exactMatch_returnsSnapValue(
        address oracle,
        uint48 ts1,
        uint48 ts2,
        uint208 v1,
        uint208 v2
    ) external {
        vm.assume(ts1 < ts2);
        idx.snapshots[oracle].push(RateIndexLib.Snapshot({timestamp: ts1, indexValue: v1}));
        idx.snapshots[oracle].push(RateIndexLib.Snapshot({timestamp: ts2, indexValue: v2}));

        uint256 r = RateIndexLib._getIndexAt(idx, oracle, ts2);

        assert(r == v2);
    }

    /// @notice For a target time before the first snapshot, getIndexAt returns the first snapshot's value.
    function check_getIndexAt_beforeFirst_returnsFirst(
        address oracle,
        uint48 ts1,
        uint48 ts2,
        uint208 v1,
        uint208 v2,
        uint256 target
    ) external {
        vm.assume(ts1 > 0); // need room below
        vm.assume(ts1 < ts2);
        vm.assume(target < ts1);
        idx.snapshots[oracle].push(RateIndexLib.Snapshot({timestamp: ts1, indexValue: v1}));
        idx.snapshots[oracle].push(RateIndexLib.Snapshot({timestamp: ts2, indexValue: v2}));

        uint256 r = RateIndexLib._getIndexAt(idx, oracle, target);

        assert(r == v1);
    }

    // Deferred: the full two-sided interpolation bracket `getIndexAt(target) ∈ [min(v1,v2),
    // max(v1,v2)]` for ts1 < target < ts2. The overshoot side needs the solver to prove
    // floor(indexDelta·elapsed/timeDelta) <= indexDelta — a symbolic mul-then-div bound
    // through Math.mulDiv's mulmod machinery, same class as the SwapFormulas mulDiv-identity
    // deferrals. Solver OOM-killed (rc -9) at full widths and still timed out at 120s/query
    // with the snapshot gap concretized to {MIN_SNAPSHOT_GAP, 1h, 1d}. The provable half
    // lives on as the direction check below. Revisit with CHC or concrete-witness testing.

    /// @notice Two snapshots bracketing the target (ts1 < target < ts2): the interpolated
    ///         value moves from v1 TOWARD v2, never away: v2 >= v1 → result >= v1,
    ///         v2 < v1 → result <= v1.
    /// @dev One-sided half of the full bracket property (see deferral above): `_interpolate`
    ///      adds a non-negative delta in the rising branch and subtracts one in the falling
    ///      branch, so a swapped +/- or inverted `afterIdx >= beforeIdx` comparison is caught
    ///      here. The far bound (result never overshoots v2) is the deferred half. Also pins
    ///      the binary search to the (0, 1) bracket for len == 2. Values capped at 1e45 (same
    ///      ceiling as the SwapFormulas index checks; RAY-scale in practice) so
    ///      indexDelta·elapsed stays in mulDiv's single-word path.
    function check_getIndexAt_interpolation_directionFromFirst(
        address oracle,
        uint48 ts1,
        uint48 ts2,
        uint208 v1,
        uint208 v2,
        uint256 target
    ) external {
        vm.assume(ts1 < target && target < ts2);
        vm.assume(uint256(v1) <= 1e45 && uint256(v2) <= 1e45);
        idx.snapshots[oracle].push(RateIndexLib.Snapshot({timestamp: ts1, indexValue: v1}));
        idx.snapshots[oracle].push(RateIndexLib.Snapshot({timestamp: ts2, indexValue: v2}));

        uint256 r = RateIndexLib._getIndexAt(idx, oracle, target);

        if (v2 >= v1) {
            assert(r >= v1);
        } else {
            assert(r <= v1);
        }
    }

    // ========== hasSnapshotAtOrAfter ==========

    /// @notice With no dedup overwrite pending, hasSnapshotAtOrAfter is exactly "does a snapshot
    ///         with ts >= target exist" — proven over symbolic 0-, 1- and 2-snapshot arrays.
    /// @dev `count` selects the array size symbolically (halmos branches on it), and the ground
    ///      truth is computed as an explicit existence disjunction, independent of the function's
    ///      last-element shortcut. Snapshots are seeded directly into storage, so
    ///      `lastAppendTime` stays 0; warping to >= MIN_SNAPSHOT_GAP forces
    ///      `dedupOverwritePending == false`, i.e. the pure-existence branch. The dedup-pending
    ///      branch intentionally answers a different question (survivor snapshots only) and is
    ///      covered by the next check. ts1 <= ts2 mirrors the append-only array's timestamp order.
    ///      Snapshot VALUES are irrelevant to this predicate (it only reads timestamps), so they
    ///      are fixed at 1 to keep the parameter count below the stack-too-deep threshold.
    function check_hasSnapshotAtOrAfter_matchesExistence(
        address oracle,
        uint8 count,
        uint48 ts1,
        uint48 ts2,
        uint256 target,
        uint64 nowTs
    ) external {
        vm.assume(count <= 2);
        vm.assume(ts1 <= ts2);
        if (count >= 1) idx.snapshots[oracle].push(RateIndexLib.Snapshot({timestamp: ts1, indexValue: 1}));
        if (count == 2) idx.snapshots[oracle].push(RateIndexLib.Snapshot({timestamp: ts2, indexValue: 1}));

        vm.assume(nowTs >= RateIndexLib.MIN_SNAPSHOT_GAP); // lastAppendTime == 0 → no dedup pending
        vm.warp(nowTs);

        bool result = RateIndexLib._hasSnapshotAtOrAfter(idx, oracle, target);

        bool exists = (count >= 1 && ts1 >= target) || (count == 2 && ts2 >= target);
        assert(result == exists);
    }

    /// @notice While a dedup overwrite is pending (block.timestamp within MIN_SNAPSHOT_GAP of
    ///         lastAppendTime), only survivor snapshots (index <= len-2) count: with two
    ///         snapshots the answer is exactly `ts1 >= target`, ignoring the at-risk last one.
    /// @dev This is the non-obvious branch documented on the production function: settle's next
    ///      update() would overwrite snaps[len-1] in place, so it must not be treated as stable.
    ///      Snapshot values are fixed at 1 (irrelevant — only timestamps are read).
    function check_hasSnapshotAtOrAfter_dedupPending_usesSurvivors(
        address oracle,
        uint48 ts1,
        uint48 ts2,
        uint256 target,
        uint64 anchor,
        uint64 nowTs
    ) external {
        vm.assume(ts1 <= ts2);
        idx.snapshots[oracle].push(RateIndexLib.Snapshot({timestamp: ts1, indexValue: 1}));
        idx.snapshots[oracle].push(RateIndexLib.Snapshot({timestamp: ts2, indexValue: 1}));

        idx.lastAppendTime[oracle] = anchor;
        vm.assume(nowTs >= anchor && uint256(nowTs) - anchor < RateIndexLib.MIN_SNAPSHOT_GAP);
        vm.warp(nowTs);

        bool result = RateIndexLib._hasSnapshotAtOrAfter(idx, oracle, target);

        assert(result == (ts1 >= target));
    }
}
