// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/lib/RateIndexLib.sol";
import "../contracts/lib/SwapFormulas.sol";
import "../contracts/interfaces/Types.sol";
import "./mocks/MockOracle.sol";

/// @notice Harness that exposes RateIndexLib internals for differential fuzzing.
contract MirrorHarness {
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

    function getIndexAt(address oracle, uint256 target) external view returns (uint256) {
        return rateIndex.getIndexAt(oracle, target);
    }

    function getIndexAtVirtual(
        address oracle,
        uint256 target,
        uint256 virtualTs,
        uint256 virtualIdx
    ) external view returns (uint256) {
        return rateIndex.getIndexAtVirtual(oracle, target, virtualTs, virtualIdx);
    }

    function hasSnapshotAtOrAfter(address oracle, uint256 target) external view returns (bool) {
        return rateIndex.hasSnapshotAtOrAfter(oracle, target);
    }

    function getSnapshotCount(address oracle) external view returns (uint256) {
        return rateIndex.snapshots[oracle].length;
    }

    function getLastSnapshotTs(address oracle) external view returns (uint48) {
        uint256 len = rateIndex.snapshots[oracle].length;
        if (len == 0) return 0;
        return rateIndex.snapshots[oracle][len - 1].timestamp;
    }

    function getLastAppendTime(address oracle) external view returns (uint256) {
        return rateIndex.lastAppendTime[oracle];
    }
}

/// @title Differential fuzz: getIndexAtVirtual mirrors update() + getIndexAt
/// @notice
///   The whole point of `getIndexAtVirtual` is to compute, in a view, the same value
///   that `rateIndex.update() + rateIndex.getIndexAt(target)` would produce in a
///   state-changing path. The H-01 fix depends on this equality holding bit-exactly
///   so that a third-party `makePayment` cannot move the cached vault NAV.
///
///   Point tests covered the obvious cases (single/two snapshots, normal vs. dedup
///   window). This fuzz hammers the input space with randomized snapshot histories
///   and verifies the equivalence holds across:
///     - varying snapshot density and spacing,
///     - increasing and decreasing index trajectories,
///     - target timestamps anywhere in (last_snap, now],
///     - dedup-window vs. non-dedup-window virtualTs,
///     - the three supported rate conventions (Cumulative, SpotRate, SpotCompoundRate).
///
///   For each fuzz iteration we:
///     1. Build a snapshot history via repeated `update()` calls with varying time
///        warps and rates.
///     2. Snapshot the VM state.
///     3. Path A — call `update()` (which writes (now, freshIdx)) and capture the
///        result of `getIndexAt(target)`. This is the canonical "settle" answer.
///     4. Revert the VM state to undo path A's snapshot write.
///     5. Path B — call `getIndexAtVirtual(target, block.timestamp, freshIdx)` using
///        path A's return value as the virtual point.
///     6. Assert path B equals path A bit-exactly.
///
///   We also fuzz the anchor-dedup property: under arbitrary sub-MIN_SNAPSHOT_GAP
///   update cadences, the snapshot array must keep growing at the bounded rate of
///   ~one entry per gap window — never stagnating at a single rolling slot.

abstract contract VirtualMirrorFuzzBase is Test {
    MirrorHarness public harness;
    MockOracle public oracle;

    uint256 internal constant MIN_SNAPSHOT_GAP = 12;
    uint256 internal constant INITIAL_INDEX = 1e27;
    uint256 internal constant SECONDS_IN_YEAR = 31536000;
    uint256 internal constant INIT_TIMESTAMP = 1_000_000;

    /// @dev Subclasses choose the rate convention under test.
    function _convention() internal pure virtual returns (Types.RateConvention);

    /// @dev Seed the oracle to a sensible starting value for the convention.
    function _seedOracle() internal virtual;

    function setUp() public {
        harness = new MirrorHarness();
        oracle = new MockOracle();
        _seedOracle();

        vm.warp(INIT_TIMESTAMP);
        harness.initialize(address(oracle), _convention());
    }

    // ── Snapshot-history builder ─────────────────────────────────────────────

    /// @dev Builds a snapshot history of `steps` updates. Each step advances time
    ///      by `dt_i` and (optionally) sets a new oracle rate before calling update().
    ///      Caller-supplied entropy is bounded to non-pathological ranges so that
    ///      arithmetic stays within bounds and the fuzz iteration is informative.
    function _buildHistory(
        uint8 steps,
        uint256 seed
    ) internal returns (uint256 finalTs, uint256 lastSnapTs) {
        for (uint8 i = 0; i < steps; i++) {
            // Time advances [1s, 3 days). Mix of sub-gap (<12s) and beyond-gap.
            uint256 dt = (uint256(keccak256(abi.encode(seed, i, "dt"))) % (3 days - 1)) + 1;
            vm.warp(block.timestamp + dt);

            // Rate / index move (uses MockOracle setters relevant to convention).
            _advanceOracle(seed, i);

            harness.update(address(oracle));
        }
        finalTs = block.timestamp;
        lastSnapTs = uint256(harness.getLastSnapshotTs(address(oracle)));
    }

    /// @dev Convention-specific oracle nudging during history construction.
    function _advanceOracle(uint256 seed, uint8 i) internal virtual;

    // ── The mirror invariant ─────────────────────────────────────────────────

    /// @dev Differential check at one (history, target, virtualTs=now) triple.
    function _assertMirror(uint256 target) internal {
        // Bracket precondition: getIndexAtVirtual is only meaningful when no real
        // snapshot exists at or after target.
        if (harness.hasSnapshotAtOrAfter(address(oracle), target)) return;
        // Target must be in the past or now.
        if (target > block.timestamp) return;
        // Target must be after the latest snapshot (else getIndexAt would have answered).
        if (target <= harness.getLastSnapshotTs(address(oracle))) return;

        uint256 stateSnap = vm.snapshotState();

        // Path A: emulate settlement — update writes (block.timestamp, freshIdx),
        // then getIndexAt resolves target against the new snapshot history.
        uint256 freshIdx = harness.update(address(oracle));
        uint256 expected = harness.getIndexAt(address(oracle), target);

        vm.revertToState(stateSnap);

        // Path B: view-only equivalent.
        uint256 actual = harness.getIndexAtVirtual(
            address(oracle), target, block.timestamp, freshIdx
        );

        assertEq(actual, expected, "getIndexAtVirtual must mirror update + getIndexAt");
    }

    // ── Fuzz: the core mirror property ───────────────────────────────────────

    /// @notice For random snapshot histories and target times, the view's virtual
    ///         interpolation must equal what settle would resolve.
    function testFuzz_mirror_acrossRandomHistories(
        uint8 steps,
        uint256 seed,
        uint256 targetOffset,
        uint256 postHistoryWarp
    ) public {
        steps = uint8(bound(steps, 1, 30));

        _buildHistory(steps, seed);

        // Optionally warp further past the last snapshot before reading. This forces
        // exactly the "no post-expiry snapshot" precondition that the H-01 fix
        // exists to handle.
        postHistoryWarp = bound(postHistoryWarp, 1, 30 days);
        vm.warp(block.timestamp + postHistoryWarp);

        // Pick a target somewhere in (lastSnapTs, now].
        uint256 lastTs = harness.getLastSnapshotTs(address(oracle));
        uint256 windowLen = block.timestamp - lastTs;
        targetOffset = bound(targetOffset, 1, windowLen);
        uint256 target = lastTs + targetOffset;

        _assertMirror(target);
    }

    /// @notice The dedup-window case the auditor explicitly flagged: when
    ///         `virtualTs - lastAppendTime < MIN_SNAPSHOT_GAP`, settle's `update()`
    ///         would overwrite snaps[last] in place; the view's `getIndexAtVirtual`
    ///         must mirror that shift in interpolation anchor.
    function testFuzz_mirror_dedupWindow(uint8 steps, uint256 seed, uint256 targetOffset) public {
        steps = uint8(bound(steps, 2, 30));
        _buildHistory(steps, seed);

        // Warp into the dedup window of the last append.
        uint256 anchor = harness.getLastAppendTime(address(oracle));
        uint256 maxInWindow = anchor + MIN_SNAPSHOT_GAP - 1;
        if (block.timestamp < maxInWindow) {
            vm.warp(maxInWindow);
        }
        // Sanity: we're now within the dedup window from the anchor.
        require(block.timestamp - anchor < MIN_SNAPSHOT_GAP, "fuzz setup: not in dedup window");

        uint256 lastTs = harness.getLastSnapshotTs(address(oracle));
        if (block.timestamp <= lastTs) return; // nothing meaningful to query
        uint256 windowLen = block.timestamp - lastTs;
        targetOffset = bound(targetOffset, 1, windowLen);
        uint256 target = lastTs + targetOffset;

        _assertMirror(target);
    }

    /// @notice Edge: target at the boundary between bracket and virtual point.
    function testFuzz_mirror_targetAtVirtualTs(uint8 steps, uint256 seed) public {
        steps = uint8(bound(steps, 1, 30));
        _buildHistory(steps, seed);
        vm.warp(block.timestamp + 1);

        // target == virtualTs should resolve to virtualIdx (no interpolation needed).
        _assertMirror(block.timestamp);
    }

    /// @notice Caller-level integration mirror: for ARBITRARY target (including
    ///         targets covered by existing snapshots), the value a caller would
    ///         observe — by routing through `hasSnapshotAtOrAfter` to either
    ///         `getIndexAt` or `getIndexAtVirtual` — must equal what settle
    ///         resolves via `update() + getIndexAt(target)`.
    ///
    ///         This catches the dedup-window predicate bug: if `hasSnapshotAtOrAfter`
    ///         returns true on an at-risk latest snapshot, the caller takes the
    ///         bare path while settle would overwrite and use a different bracket.
    function testFuzz_callerMirror_arbitraryTarget(
        uint8 steps,
        uint256 seed,
        uint256 targetOffset,
        uint256 postHistoryWarp
    ) public {
        steps = uint8(bound(steps, 2, 30));
        _buildHistory(steps, seed);

        // Mix of in-window and out-of-window post-history warps so we exercise both
        // the dedup-pending and not-pending branches of `hasSnapshotAtOrAfter`.
        postHistoryWarp = bound(postHistoryWarp, 0, 30);
        vm.warp(block.timestamp + postHistoryWarp);

        // Target anywhere in [INIT_TIMESTAMP, block.timestamp]. This deliberately
        // includes targets covered by snaps[last] — the case the original fuzz
        // missed.
        uint256 windowLen = block.timestamp - INIT_TIMESTAMP;
        if (windowLen == 0) return;
        targetOffset = bound(targetOffset, 0, windowLen);
        uint256 target = INIT_TIMESTAMP + targetOffset;

        // What a caller would observe — same routing logic as the production code.
        bool useBareGetIndexAt = harness.hasSnapshotAtOrAfter(address(oracle), target);

        uint256 stateSnap = vm.snapshotState();

        // Path A: what settle resolves.
        uint256 freshIdx = harness.update(address(oracle));
        uint256 expected = harness.getIndexAt(address(oracle), target);

        vm.revertToState(stateSnap);

        // Path B: what the caller observes via the predicate-routed view path.
        uint256 actual;
        if (useBareGetIndexAt) {
            actual = harness.getIndexAt(address(oracle), target);
        } else {
            actual = harness.getIndexAtVirtual(
                address(oracle), target, block.timestamp, freshIdx
            );
        }

        assertEq(actual, expected, "caller-routed view must mirror settle for arbitrary target");
    }

    // ── Fuzz: dedup-anchor bound on snapshot density ────────────────────────

    /// @notice The dedup anchor must prevent the snapshot array from stagnating at
    ///         a single rolling entry under sustained sub-MIN_SNAPSHOT_GAP updates —
    ///         that was the pre-fix regression. Once enough wall-clock time has
    ///         passed for an anchor window to close, at least one append must have
    ///         happened beyond the init snapshot.
    function testFuzz_anchor_snapshotChainDoesNotStagnate(uint8 steps, uint256 baseDt) public {
        steps = uint8(bound(steps, 3, 60));
        baseDt = bound(baseDt, 1, MIN_SNAPSHOT_GAP - 1);

        uint256 startTs = block.timestamp;
        for (uint8 i = 0; i < steps; i++) {
            vm.warp(block.timestamp + baseDt);
            _advanceOracle(uint256(keccak256(abi.encode(i, "rate"))), i);
            harness.update(address(oracle));
        }

        uint256 windowSpan = block.timestamp - startTs;
        uint256 snapCount = harness.getSnapshotCount(address(oracle));

        // Core invariant: once a full anchor window has elapsed, the chain MUST have
        // appended at least once. Pre-fix it would have stayed at 1 indefinitely under
        // this update pattern.
        if (windowSpan >= MIN_SNAPSHOT_GAP) {
            assertGe(snapCount, 2, "anchor must prevent indefinite chain rolling");
        }
    }

    /// @notice Conversely, the anchor must still allow same-block / sub-gap updates
    ///         to collapse into a single slot (the original dedup purpose), so that
    ///         MEV-style update spam can't bloat the snapshot array.
    function testFuzz_anchor_subGapBurstStaysCollapsed(uint8 burstSize) public {
        burstSize = uint8(bound(burstSize, 1, 50));

        // Tight burst: all updates within MIN_SNAPSHOT_GAP - 1 of init.
        uint256 startCount = harness.getSnapshotCount(address(oracle));
        for (uint8 i = 0; i < burstSize; i++) {
            // Advance 0 seconds (same block) — exercises the elapsed==0 paths too.
            _advanceOracle(uint256(keccak256(abi.encode(i, "burst"))), i);
            harness.update(address(oracle));
        }
        uint256 endCount = harness.getSnapshotCount(address(oracle));
        assertEq(endCount, startCount, "same-block burst must not grow snapshot array");
    }
}

// ─── Cumulative convention ───────────────────────────────────────────────────

contract VirtualMirrorFuzz_Cumulative is VirtualMirrorFuzzBase {
    function _convention() internal pure override returns (Types.RateConvention) {
        return Types.RateConvention.Cumulative;
    }

    function _seedOracle() internal override {
        oracle.setCumulativeIndex(INITIAL_INDEX);
    }

    function _advanceOracle(uint256 seed, uint8 i) internal override {
        // Bump the cumulative index forward by a random amount. The MockOracle auto-
        // projects between calls based on its stored rate and elapsed time, so an
        // explicit bump just adds extra entropy on top of the time-driven growth.
        uint256 bump = (uint256(keccak256(abi.encode(seed, i, "ci"))) % 1e25) + 1;
        (uint256 current, ) = oracle.getCumulativeIndex();
        oracle.setCumulativeIndex(current + bump);
    }
}

// ─── SpotRate convention ─────────────────────────────────────────────────────

contract VirtualMirrorFuzz_SpotRate is VirtualMirrorFuzzBase {
    function _convention() internal pure override returns (Types.RateConvention) {
        return Types.RateConvention.SpotRate;
    }

    function _seedOracle() internal override {
        oracle.setValue(0.05e18); // 5% APR baseline
    }

    function _advanceOracle(uint256 seed, uint8 i) internal override {
        // Random rate in [-0.20e18, +0.50e18] — covers negative-rate paths.
        int256 raw = int256(uint256(keccak256(abi.encode(seed, i, "rate"))) % uint256(0.70e18));
        int256 rate = raw - int256(0.20e18);
        oracle.setValue(rate);
    }
}

// ─── SpotCompoundRate convention ─────────────────────────────────────────────

contract VirtualMirrorFuzz_SpotCompound is VirtualMirrorFuzzBase {
    function _convention() internal pure override returns (Types.RateConvention) {
        return Types.RateConvention.SpotCompoundRate;
    }

    function _seedOracle() internal override {
        oracle.setValue(0.05e18);
    }

    function _advanceOracle(uint256 seed, uint8 i) internal override {
        int256 raw = int256(uint256(keccak256(abi.encode(seed, i, "rate"))) % uint256(0.50e18));
        // Compound conventions tolerate slightly negative rates but extreme negatives
        // can hit the MIN_INDEX floor — keep the range modest.
        int256 rate = raw - int256(0.10e18);
        oracle.setValue(rate);
    }
}
