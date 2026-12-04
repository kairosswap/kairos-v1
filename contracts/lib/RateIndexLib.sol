// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import "./SwapFormulas.sol";
import "./Errors.sol";
import "./Utils.sol";
import { ICumulativeRateOracle, IRateOracle } from "../interfaces/External.sol";
import { Types } from "../interfaces/Types.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";


/**
 * @title RateIndexLib
 * @notice Library for managing global rate indices per oracle with multiple convention support.
 * @dev Rate indices are shared across all markets using the same reference rate oracle.
 *      Three conventions are supported:
 *        - Cumulative: oracle provides index directly (e.g., Aave liquidityIndex, wstETH share rate);
 *          readings below the last recorded value are clamped up to a monotonic floor
 *        - SpotRate: oracle provides spot rate; library accumulates via true simple interest
 *        - SpotCompoundRate: oracle provides spot rate; accumulates via continuous compounding
 *      Historical snapshots are stored in an append-only dynamic array with binary search
 *      for efficient O(log n) lookups at arbitrary past timestamps.
 */
library RateIndexLib {
    /// @dev Minimum time gap between snapshots for deduplication (seconds).
    ///      Two updates within this window overwrite the same slot.
    uint256 internal constant MIN_SNAPSHOT_GAP = 12;

    /// @dev Packed snapshot: real timestamp + index value in a single storage slot.
    ///      uint48 timestamp is good until year ~8.9 million.
    ///      uint208 index caps values at ~4.1e62 (INITIAL_INDEX is 1e27 ≈ 2^90). That cap is an
    ///      ENFORCED invariant, not an assumption: SwapFormulas.MAX_INDEX carries it and every
    ///      producer of an index checks it (readCumulativeIndex here, and the compound derivation
    ///      in SwapFormulas), so the casts below can never truncate.
    struct Snapshot {
        uint48 timestamp;
        uint208 indexValue;
    }

    struct RateIndex {
        mapping(address => uint256) indices;                       // current index per oracle
        mapping(address => uint256) lastUpdates;                   // last update timestamp per oracle
        mapping(address => Snapshot[]) snapshots;                  // append-only array per oracle
        mapping(address => Types.RateConvention) conventions;      // convention per oracle
        mapping(address => int256) cumulativeRateTime;             // additive rate·time accumulator for SpotRate/SpotCompoundRate (WAD·seconds)
        mapping(address => uint256) lastAppendTime;                // original timestamp of the latest append (anchor for dedup window — does NOT roll forward on overwrite)
        mapping(address => bool) pokeable;                         // RETIRED cache (OraclePokeLib now probes live) — kept for storage layout, never read or written
        mapping(address => uint256) lastPokes;                     // last block.timestamp an oracle was considered (probed / poked) — set/read by OraclePokeLib
    }

    /// @notice Emitted when a `Cumulative` oracle reported an index below the last
    ///         recorded value and `update` clamped it back up to the monotonic floor.
    /// @dev    A conformant (monotonic) accumulator never triggers this. A clamp signals
    ///         the source reported below its last recorded index — rounding noise or a
    ///         genuine downward move — which the monotonic-non-decreasing invariant masks.
    /// @param oracle   The reference rate oracle whose reading was clamped.
    /// @param reported The lower index value the oracle returned.
    /// @param floor    The monotonic floor it was clamped up to (the prior recorded index).
    event IndexClamped(address indexed oracle, uint256 reported, uint256 floor);

    // ============ Core Functions ============

    /**
     * @notice Updates the rate index for a given oracle
     * @dev Branches on the stored convention:
     *      - Cumulative: reads the live index directly from the oracle adapter, even when
     *        called multiple times in the same block. The source cumulative index can move
     *        intra-block (e.g. an Aave/Morpho deposit advancing `liquidityIndex` earlier in
     *        the same block), and skipping the re-read would let a subsequent `buySwap`
     *        record a stale `entryFloatingIndex`. A reading below the last recorded index
     *        is clamped up to enforce the monotonic-non-decreasing invariant (emits
     *        `IndexClamped`); see the `RateConvention.Cumulative` note in Types.sol.
     *      - SpotRate: reads spot rate, accumulates CRT via true simple interest (additive)
     *      - SpotCompoundRate: reads spot rate, accumulates CRT, derives index via exp(crt/YEAR)
     *
     *      The `elapsed == 0` same-block short-circuit only applies to spot conventions,
     *      where CRT accumulation depends on elapsed time and same-block re-evaluation
     *      is a true no-op.
     * @param index The RateIndex storage reference
     * @param oracle The reference rate oracle address
     * @return The updated index
     */
    function update(RateIndex storage index, address oracle) public returns (uint256) {
        if (index.lastUpdates[oracle] == 0) revert Errors.E608();
        Types.RateConvention convention = index.conventions[oracle];

        if (convention == Types.RateConvention.Cumulative) {
            // Always read live for Cumulative — the source index can move intra-block.
            uint256 ci = readCumulativeIndex(oracle);

            // Enforce the monotonic-non-decreasing invariant that RateConvention.Cumulative
            // promises: a reading below the last recorded index is clamped up to that floor,
            // so settlement never prices a phantom negative floating rate. This deliberately
            // masks genuine decreases — see the RateConvention.Cumulative note in Types.sol
            // for when NOT to use this convention.
            uint256 floor = index.indices[oracle];
            if (ci < floor) {
                emit IndexClamped(oracle, ci, floor);
                ci = floor;
            }

            // Persist when the live value differs from the cache OR when time has advanced.
            // The time-advanced branch keeps snapshot density consistent for historical
            // resolution: a quiet oracle that hasn't moved still gets a snapshot when called
            // on a new block, so `getIndexAt` interpolations have a tight bracketing pair.
            // The skip branch is not a hole in the MAX_INDEX invariant: `floor` is a previously
            // stored index and therefore already bounded, so `ci == floor` implies `ci` is in
            // range. An out-of-range reading always has `valueChanged == true` — and would have
            // reverted in readCumulativeIndex above regardless.
            bool valueChanged = ci != floor;
            bool timeAdvanced = block.timestamp > index.lastUpdates[oracle];
            if (valueChanged || timeAdvanced) {
                index.indices[oracle] = ci;
                index.lastUpdates[oracle] = block.timestamp;
                _appendSnapshot(index, oracle, block.timestamp, ci);
            }
            return ci;
        }

        // SpotRate / SpotCompoundRate: CRT depends on elapsed time, so elapsed==0 is a true no-op.
        // The oracle is not read here, so a validity change (e.g. a wrapper cutoff) applies
        // once the timestamp advances.
        uint256 elapsed = block.timestamp - index.lastUpdates[oracle];
        if (elapsed == 0) return index.indices[oracle];

        (int256 rate, bool isValid) = IRateOracle(oracle).getRate();
        if (!isValid) revert Errors.E606();
        // Normalize and bound the reading before the checked rate*time accumulation, so a broken or
        // misconfigured oracle reverts with a named error (E725) instead of overflowing the
        // accumulator — covering the sub-18-decimal scale-up as well.
        int256 rateWad = Utils.normalizeRateInBounds(rate, IRateOracle(oracle).decimals());
        index.cumulativeRateTime[oracle] += rateWad * int256(elapsed);
        int256 crt = index.cumulativeRateTime[oracle];
        uint256 newIndex = convention == Types.RateConvention.SpotCompoundRate
            ? SwapFormulas.indexFromCumulativeRateTimeCompound(crt)
            : SwapFormulas.indexFromCumulativeRateTime(crt);

        index.indices[oracle] = newIndex;
        index.lastUpdates[oracle] = block.timestamp;
        _appendSnapshot(index, oracle, block.timestamp, newIndex);
        return newIndex;
    }

    /// @notice Returns the current rate index for a given oracle
    function getIndex(RateIndex storage index, address oracle) internal view returns (uint256) {
        return index.indices[oracle];
    }

    /// @notice Timestamp of the oldest stored snapshot (0 if none).
    function getFirstSnapshotTimestamp(RateIndex storage index, address oracle) public view returns (uint256) {
        Snapshot[] storage snaps = index.snapshots[oracle];
        return snaps.length == 0 ? 0 : snaps[0].timestamp;
    }

    /// @notice Returns the last update timestamp for a given oracle
    function getLastUpdate(RateIndex storage index, address oracle) internal view returns (uint256) {
        return index.lastUpdates[oracle];
    }

    /// @notice Returns the stored convention for an oracle
    /// @dev Public entry point delegatecalled by linked callers (SwapCore); the body lives in
    ///      the internal twin so link-free callers (halmos harness) can inline it without a
    ///      library placeholder in their bytecode.
    function getConvention(RateIndex storage index, address oracle) public view returns (Types.RateConvention) {
        return _getConvention(index, oracle);
    }

    function _getConvention(RateIndex storage index, address oracle) internal view returns (Types.RateConvention) {
        return index.conventions[oracle];
    }

    /**
     * @notice Initializes the rate index for an oracle if not already initialized
     * @dev For Cumulative: reads initial index from oracle.
     *      For SpotRate/SpotCompoundRate: starts at INITIAL_INDEX (1e27).
     *      No-op if the oracle has already been initialized (validates convention matches).
     *      The first call permanently binds `convention` to the oracle address. SpotRate and
     *      SpotCompoundRate pass the same `getRate()` probe, so either can claim a fresh spot oracle.
     */
    function initialize(RateIndex storage index, address oracle, Types.RateConvention convention) public {
        _initialize(index, oracle, convention);
    }

    /// @dev Internal twin of `initialize` — see `getConvention` for the twin pattern rationale.
    function _initialize(RateIndex storage index, address oracle, Types.RateConvention convention) internal {
        if (index.lastUpdates[oracle] == 0) {
            index.conventions[oracle] = convention;

            uint256 initialIndex;
            if (convention == Types.RateConvention.Cumulative) {
                initialIndex = readCumulativeIndex(oracle);
            } else {
                // SpotRate / SpotCompoundRate: validate oracle, start at INITIAL_INDEX
                (, bool isValid) = IRateOracle(oracle).getRate();
                if (!isValid) revert Errors.E606();
                initialIndex = SwapFormulas.INITIAL_INDEX;
                // cumulativeRateTime defaults to 0 (no accumulated rate·time yet)
            }

            index.indices[oracle] = initialIndex;
            index.lastUpdates[oracle] = block.timestamp;
            _appendSnapshot(index, oracle, block.timestamp, initialIndex);
        } else {
            if (index.conventions[oracle] != convention) revert Errors.E607();
        }
    }

    /// @notice Returns the cumulative rate·time accumulator for a SpotRate/SpotCompoundRate oracle
    function getCumulativeRateTime(RateIndex storage index, address oracle) internal view returns (int256) {
        return index.cumulativeRateTime[oracle];
    }

    /// @notice Returns all index data for a given oracle in a single read
    /// @param index The RateIndex storage reference
    /// @param oracle The reference rate oracle address
    /// @return currentIndex The stored index value
    /// @return lastUpdate Timestamp of the last update (0 if never initialized)
    /// @return convention The rate convention for this oracle
    /// @return crt The cumulative rate·time accumulator (0 for Cumulative convention)
    function getIndexData(
        RateIndex storage index,
        address oracle
    ) public view returns (uint256 currentIndex, uint256 lastUpdate, Types.RateConvention convention, int256 crt) {
        currentIndex = index.indices[oracle];
        lastUpdate = index.lastUpdates[oracle];
        convention = index.conventions[oracle];
        crt = index.cumulativeRateTime[oracle];
    }

    // ============ Historical Index Resolution ============

    /**
     * @notice Resolve the oracle index at a specific historical timestamp
     * @dev Uses binary search over the append-only snapshot array, then linearly
     *      interpolates or extrapolates between surrounding snapshots.
     *      Linear interpolation is exact under simple-interest conventions and
     *      approximately correct for compound conventions with tight snapshots.
     *
     *      Dedup artifact: when an update lands within MIN_SNAPSHOT_GAP of the
     *      anchor, `_appendSnapshot` overwrites the latest slot in place rather
     *      than appending. The lower interpolation bracket can therefore shift
     *      one slot earlier than the most recent reading — e.g. a sub-gap
     *      pre-target snapshot replaced by a later post-target one. The resolved
     *      value then differs from a preserved-anchor bracket by at most the
     *      rate drift across that sub-MIN_SNAPSHOT_GAP window (exact for
     *      Cumulative live reads; a piecewise-linear approximation error for
     *      SpotRate/SpotCompoundRate). The deviation is structurally bounded by
     *      the gap and is accepted as the cost of bounding snapshot-array growth.
     * @param index The RateIndex storage reference
     * @param oracle The oracle address
     * @param targetTime The timestamp to resolve the index for
     * @return resolvedIndex The interpolated/extrapolated index at targetTime (always non-zero after initialization)
     */
    function getIndexAt(
        RateIndex storage index,
        address oracle,
        uint256 targetTime
    ) public view returns (uint256 resolvedIndex) {
        return _getIndexAt(index, oracle, targetTime);
    }

    /// @dev Internal twin of `getIndexAt` — see `getConvention` for the twin pattern rationale.
    function _getIndexAt(
        RateIndex storage index,
        address oracle,
        uint256 targetTime
    ) internal view returns (uint256 resolvedIndex) {
        Snapshot[] storage snaps = index.snapshots[oracle];
        uint256 len = snaps.length;

        // No snapshots (unreachable — initialize() always appends one)
        if (len == 0) return 0;
        // Target at or before first snapshot — return first known value (zero-growth
        // conservative; equality short-circuits here instead of the binary-search path)
        if (targetTime <= snaps[0].timestamp) return snaps[0].indexValue;

        // Exact match or past last snapshot → extrapolate
        uint256 lastIdx = len - 1;
        if (targetTime >= snaps[lastIdx].timestamp) {
            if (snaps[lastIdx].timestamp == targetTime) return snaps[lastIdx].indexValue;
            // Single snapshot — assume zero growth (conservative)
            if (len == 1) return snaps[lastIdx].indexValue;
            Snapshot storage prev = snaps[lastIdx - 1];
            Snapshot storage last = snaps[lastIdx];
            return _extrapolate(prev.timestamp, prev.indexValue, last.timestamp, last.indexValue, targetTime);
        }

        // Binary search: find largest index i where snaps[i].timestamp <= targetTime
        uint256 lo = 0;
        uint256 hi = lastIdx;
        while (lo < hi) {
            uint256 mid = (lo + hi + 1) / 2;
            if (snaps[mid].timestamp <= targetTime) {
                lo = mid;
            } else {
                hi = mid - 1;
            }
        }

        // Exact match at lo
        if (snaps[lo].timestamp == targetTime) return snaps[lo].indexValue;

        // Interpolate between lo and lo+1
        return _interpolate(snaps[lo], snaps[lo + 1], targetTime);
    }

    /// @notice True iff a *dedup-stable* snapshot exists at or after `targetTime`.
    /// @dev Used by view paths to decide whether `getIndexAt(targetTime)` would
    ///      produce the same value as settlement's `update() + getIndexAt(targetTime)`
    ///      (safe to take the cheap stored-snapshot path), or whether a divergence
    ///      could open (caller must fall back to `getIndexAtVirtual`).
    ///
    ///      The non-obvious branch: when `block.timestamp - lastAppendTime <
    ///      MIN_SNAPSHOT_GAP`, settle's next `update()` will *overwrite* snaps[len-1]
    ///      in place rather than appending. In that state the latest snapshot is at
    ///      risk — only snapshots at index `len-2` or earlier are guaranteed to
    ///      survive a settle. If the only post-target snapshot is the at-risk one,
    ///      view-vs-settle brackets would diverge (view uses old `snaps[len-1]`,
    ///      settle uses the overwritten `(block.timestamp, freshIdx)`), so the
    ///      caller must route through `getIndexAtVirtual`, which is dedup-aware.
    function hasSnapshotAtOrAfter(
        RateIndex storage index,
        address oracle,
        uint256 targetTime
    ) public view returns (bool) {
        return _hasSnapshotAtOrAfter(index, oracle, targetTime);
    }

    /// @dev Internal twin of `hasSnapshotAtOrAfter` — see `getConvention` for the twin pattern rationale.
    function _hasSnapshotAtOrAfter(
        RateIndex storage index,
        address oracle,
        uint256 targetTime
    ) internal view returns (bool) {
        Snapshot[] storage snaps = index.snapshots[oracle];
        uint256 len = snaps.length;
        if (len == 0) return false;

        // If settle's next `update()` would overwrite snaps[len-1], only earlier
        // snapshots are guaranteed to survive — fall through to checking those.
        bool dedupOverwritePending = block.timestamp >= index.lastAppendTime[oracle]
            && block.timestamp - index.lastAppendTime[oracle] < MIN_SNAPSHOT_GAP;
        if (dedupOverwritePending) {
            return len >= 2 && snaps[len - 2].timestamp >= targetTime;
        }
        return snaps[len - 1].timestamp >= targetTime;
    }

    /// @notice Resolve the index at `targetTime` as if a virtual snapshot existed
    ///         at (virtualTs, virtualIdx). Purely view, never writes storage.
    /// @dev View-side equivalent of `update() + getIndexAt(targetTime)`. Caller is
    ///      responsible for verifying via `hasSnapshotAtOrAfter` that no real
    ///      post-target snapshot exists; otherwise the standard `getIndexAt` should
    ///      be used (its bracket would differ from the virtual one).
    ///
    ///      Correctness vs. settlement requires mirroring the dedup-anchor logic in
    ///      `_appendSnapshot`: if `virtualTs - lastAppendTime < MIN_SNAPSHOT_GAP`,
    ///      a real `update(...)` call would overwrite `snaps[last]` instead of
    ///      appending — meaning the interpolation bracket would be
    ///      (snaps[last-1], (virtualTs, virtualIdx)), not (snaps[last], ...).
    ///      This function reproduces that branch so any subsequent state-changing
    ///      path that calls `update()` cannot move the value an upstream consumer
    ///      has already observed in the same transaction.
    ///
    /// @param index The RateIndex storage reference
    /// @param oracle The oracle address
    /// @param targetTime The historical timestamp to resolve
    /// @param virtualTs The "virtual" snapshot timestamp (typically `block.timestamp`)
    /// @param virtualIdx The "virtual" snapshot index value (typically `getFreshIndex(...)`)
    /// @return The interpolated index at targetTime, bit-equivalent to what
    ///         `update(virtualIdx at virtualTs) + getIndexAt(targetTime)` would resolve.
    function getIndexAtVirtual(
        RateIndex storage index,
        address oracle,
        uint256 targetTime,
        uint256 virtualTs,
        uint256 virtualIdx
    ) public view returns (uint256) {
        // The virtual point carries the same MAX_INDEX bound every producer enforces, keeping this
        // helper's "bit-equivalent to update() + getIndexAt" contract true at the edge: a view must
        // not resolve an index the state-changing path refuses. Backstop — both callers source
        // `virtualIdx` from a bounded producer.
        SwapFormulas.requireIndexInRange(virtualIdx);

        Snapshot[] storage snaps = index.snapshots[oracle];
        uint256 len = snaps.length;
        if (len == 0) return virtualIdx;

        // Determine which stored snapshot would be the lower bracket after the
        // virtual append. If the virtual ts falls inside the dedup window of the
        // current last snapshot, `_appendSnapshot` would overwrite it — so the
        // real anchor for interpolation shifts one slot earlier.
        uint256 anchorTs = snaps[len - 1].timestamp;
        uint256 anchorVal = snaps[len - 1].indexValue;
        bool dedupOverwrite = (virtualTs >= index.lastAppendTime[oracle])
            && (virtualTs - index.lastAppendTime[oracle] < MIN_SNAPSHOT_GAP);

        if (dedupOverwrite) {
            if (len == 1) {
                // Only one stored snapshot exists and it would be replaced by the
                // virtual append. Post-update, `getIndexAt(targetTime)` for any
                // `targetTime <= virtualTs` returns the virtual value (target falls
                // before/at the single remaining snapshot).
                return virtualIdx;
            }
            anchorTs = snaps[len - 2].timestamp;
            anchorVal = snaps[len - 2].indexValue;
        }

        // Defensive guards: if the caller violated the precondition and targetTime
        // is at or before the anchor, fall back to the standard historical path.
        if (targetTime <= anchorTs) return getIndexAt(index, oracle, targetTime);
        // If virtualTs equals targetTime (or precedes it, malformed input), return
        // the virtual value directly — it's the right answer at that point.
        if (virtualTs <= targetTime) return virtualIdx;

        // Linear interpolation between (anchorTs, anchorVal) and (virtualTs, virtualIdx).
        // Mirrors `_interpolate`'s arithmetic exactly so settle and view stay aligned.
        // The earlier guards ensure anchorTs < targetTime < virtualTs strictly, so
        // `elapsed < timeDelta` and the projected delta cannot exceed `anchorVal` —
        // no MIN_INDEX floor is needed here (unlike `extrapolate`).
        uint256 timeDelta = virtualTs - anchorTs;
        uint256 elapsed = targetTime - anchorTs;
        if (virtualIdx >= anchorVal) {
            uint256 indexDelta = virtualIdx - anchorVal;
            return anchorVal + Math.mulDiv(indexDelta, elapsed, timeDelta);
        } else {
            uint256 indexDelta = anchorVal - virtualIdx;
            return anchorVal - Math.mulDiv(indexDelta, elapsed, timeDelta);
        }
    }

    // ============ Internal Helpers ============

    /// @notice The ONE read of a Cumulative source: fetch, validate, and bound.
    /// @dev Every Cumulative index in the protocol enters through here — `update`, `_initialize`,
    ///      and `Utils.getFreshIndex` — so MAX_INDEX holds on both the state path and the view
    ///      path without each consumer carrying its own guard. Unlike the derived conventions
    ///      there is no computation to attach the bound to: the source value IS the index, so the
    ///      read itself is the only chokepoint.
    function readCumulativeIndex(address oracle) internal view returns (uint256 ci) {
        bool isValid;
        (ci, isValid) = ICumulativeRateOracle(oracle).getCumulativeIndex();
        if (!isValid || ci == 0) revert Errors.E606();
        SwapFormulas.requireIndexInRange(ci);
    }

    /// @dev Append a snapshot with anchored dedup.
    ///      Dedups (overwrites the last slot in place) only when `ts` is within
    ///      MIN_SNAPSHOT_GAP of the ORIGINAL append time recorded in `lastAppendTime`,
    ///      not the rolling timestamp of the latest snapshot. This caps the dedup chain
    ///      so the array cannot stagnate at one rolling entry under sustained sub-gap
    ///      updates (which would otherwise destroy historical snapshot resolution on
    ///      fast L2s with continuous activity).
    function _appendSnapshot(
        RateIndex storage index,
        address oracle,
        uint256 ts,
        uint256 val
    ) private {
        // Backstop, so the uint208 casts below are locally provable rather than provable only by
        // tracing every call path. Rationale: SwapFormulas.MAX_INDEX.
        SwapFormulas.requireIndexInRange(val);

        Snapshot[] storage snaps = index.snapshots[oracle];
        uint256 len = snaps.length;
        uint256 anchor = index.lastAppendTime[oracle];

        if (len > 0 && ts - anchor < MIN_SNAPSHOT_GAP) {
            // Within the original anchor's window — overwrite in place, anchor unchanged.
            snaps[len - 1] = Snapshot(uint48(ts), uint208(val));
        } else {
            // First append, or anchor window expired — append and re-anchor.
            snaps.push(Snapshot(uint48(ts), uint208(val)));
            index.lastAppendTime[oracle] = ts;
        }
    }

    /// @dev Linear interpolation between two snapshots. Exact for SpotRate; approximately
    ///      correct for Cumulative and SpotCompoundRate with tight snapshots.
    function _interpolate(
        Snapshot storage before,
        Snapshot storage after_,
        uint256 targetTime
    ) private view returns (uint256) {
        uint256 beforeTime = before.timestamp;
        uint256 afterTime = after_.timestamp;
        uint256 beforeIdx = before.indexValue;
        uint256 afterIdx = after_.indexValue;

        uint256 timeDelta = afterTime - beforeTime;
        uint256 elapsed = targetTime - beforeTime;

        if (afterIdx >= beforeIdx) {
            uint256 indexDelta = afterIdx - beforeIdx;
            return beforeIdx + Math.mulDiv(indexDelta, elapsed, timeDelta);
        } else {
            uint256 indexDelta = beforeIdx - afterIdx;
            return beforeIdx - Math.mulDiv(indexDelta, elapsed, timeDelta);
        }
    }

    /// @dev Linear extrapolation from two points. Exact for SpotRate; slightly
    ///      underestimates compound-growth Cumulative oracles (convexity gap grows with
    ///      staleness). Settlement always interpolates (update() runs first), but view-only
    ///      paths (_realAssets, getPoolSharePrice) may extrapolate from stale snapshots,
    ///      and the dead-oracle settlement fallback (Utils.resolveExpiryIndex) projects
    ///      through a window-anchored point pair. Precondition: prevTime < lastTime.
    function extrapolate(
        uint256 prevTime,
        uint256 prevIdx,
        uint256 lastTime,
        uint256 lastIdx,
        uint256 targetTime
    ) public pure returns (uint256) {
        return _extrapolate(prevTime, prevIdx, lastTime, lastIdx, targetTime);
    }

    /// @dev Internal twin of `extrapolate` — see `getConvention` for the twin pattern rationale.
    function _extrapolate(
        uint256 prevTime,
        uint256 prevIdx,
        uint256 lastTime,
        uint256 lastIdx,
        uint256 targetTime
    ) internal pure returns (uint256) {
        uint256 extrapDelta = lastTime - prevTime;
        uint256 extrapElapsed = targetTime - prevTime;

        if (lastIdx >= prevIdx) {
            uint256 indexDelta = lastIdx - prevIdx;
            return prevIdx + Math.mulDiv(indexDelta, extrapElapsed, extrapDelta);
        } else {
            uint256 indexDelta = prevIdx - lastIdx;
            uint256 projected = Math.mulDiv(indexDelta, extrapElapsed, extrapDelta);
            // The index is floored at MIN_INDEX for recoverability; a decreasing
            // projection must hold that floor whether it fully consumes prevIdx or
            // only partially drops below the floor.
            return projected >= prevIdx
                ? SwapFormulas.MIN_INDEX
                : Math.max(prevIdx - projected, SwapFormulas.MIN_INDEX);
        }
    }
}
