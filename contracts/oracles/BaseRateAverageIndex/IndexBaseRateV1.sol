// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { ERC165 } from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import { Ownable2Step, Ownable } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { ITenorRateOracle, ICumulativeRateOracle, IOracleMetadata, IPokeable, ICompoundedTenorQuote, ISharedRingBaseRate } from "../../interfaces/External.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { IBaseRateMinimum } from "./IBaseRateMinimum.sol";

/**
 * @title IndexBaseRateV1
 * @notice Permissionless trailing-TWAR base-rate oracle over a generic cumulative borrow
 *         index source. Both the index source and the optional minimum-rate floor are
 *         pluggable via per-protocol adapters (Aave / Compound / Morpho / etc.).
 *
 *         Storage is an N=8 ring buffer of `(timestamp, rayIndex)` observations. Reads
 *         resolve the historical index at the TWAR boundary `now − twarWindowSec` with a
 *         true bracketing lookup: the youngest stored observation at or before the target
 *         (left anchor) and the oldest stored observation at or after it (right anchor),
 *         interpolated between the two. This keeps post-target rate movement out of the
 *         historical estimate.
 *
 *         The left anchor must sit within `maxLiveGapSec` of the boundary; otherwise the
 *         read reports `isValid=false` rather than interpolating over an unbounded stale
 *         span. When no stored observation sits at or after the boundary, the live source
 *         index is used as the fallback right anchor. `maxLiveGapSec` is admin-configurable
 *         (defaults to `twarWindowSec`) so reasonable poke downtime is tolerated without
 *         locking the oracle to a strict poke schedule. The gap is measured against the
 *         left anchor — which a fresh poke cannot move — so a single poke after a long
 *         outage cannot revive a stale quote; recovery requires fresh observations laid
 *         close enough to the boundary to bracket it tightly.
 *
 *         APR exponent (continuously-compounded, WAD):
 *
 *             r = ln(liveIdx / historicalIdx) · YEAR / twarWindowSec
 *
 *         Per-tenor APY (matches `AaveIndexBaseRateV1`'s convention):
 *
 *             baseRate(T) = (exp(r · T / YEAR) − 1) · YEAR / T
 *
 *         If `minimum != address(0)`, the realized TWAR is clamped UP to whatever the
 *         minimum adapter returns. This is how V1's R0-floor behavior is preserved.
 *
 *         Rollback guard: the monotone clamp absorbs sub-RAY rounding drift,
 *         but a *material* source decrease — a real economic loss such as bad-debt
 *         socialization in a supply-share index — must not be masked. `poke()` keeps a
 *         running high-water in `observations[head].rayIndex`; if a read sees a live index
 *         more than `ROLLBACK_TOLERANCE_WAD` (relative) below that high-water, it reports
 *         `isValid=false` instead of pricing a fixed leg off a value the clamp would hide
 *         (and that a high-water-clamped settlement index would under-pay against). The
 *         oracle simply pauses quoting through the drawdown and resumes once the source
 *         recovers to within tolerance of the high-water. Strictly-monotonic sources
 *         (Aave/Compound) never trip this; it is a defensive bound for rollback-prone
 *         pluggable sources.
 *
 *         Limitation: the high-water this guard compares against is THIS oracle's own,
 *         built from `poke()` observations. Settlement (`RateIndexLib`) tracks its own
 *         high-water for the same source on an independent `updateMarketRateIndex`
 *         cadence. If the source spikes and rolls back within a single `minSpacingSec`
 *         poke interval such that settlement captures a peak this oracle's `poke()`
 *         missed, the guard can pass while settlement's floating leg stays frozen at the
 *         higher peak — a narrow, timing-dependent residual of the same mispricing. The
 *         guard is therefore defense-in-depth, not a complete cross-oracle guarantee:
 *         operators sharing one source across both legs must poke this oracle at least as
 *         often as settlement is updated, and the primary remediation remains NOT pairing
 *         a rollback-prone source with the high-water-clamped Cumulative settlement path.
 *
 * @dev Sizing: N=8 slots fixed at compile time. With `minSpacingSec = twarWindowSec`,
 *      on-time keeper pokes (one per `twarWindowSec`) lay down anchors evenly spaced at
 *      `twarWindowSec` intervals; the buffer covers `(N − 1) · twarWindowSec` of history.
 *
 * @dev Mandatory constructor seed: a single archived `(seedTimestamp, seedRayIndex)`
 *      pair from the source's reading at `block.timestamp − twarWindowSec` is written
 *      into slot 0. The deploy-day live reading goes into slot 1 as the head. The oracle
 *      reads `isValid=true` from block 0 — no 12h dead zone.
 *
 * @dev Permissionless `poke()`. A poke either advances into the next ring slot (when at
 *      least `minSpacingSec` has elapsed since the last advance) or deduplicates within
 *      the same block; anything else reverts `TooEarly()`. The advance schedule is gated
 *      by `lastAdvanceTimestamp`, not by the head observation's mutable timestamp, so
 *      neither spam nor mistimed pokes can compress the buffer or delay advancement.
 */

contract IndexBaseRateV1 is ITenorRateOracle, IPokeable, ReentrancyGuard, ERC165, Ownable2Step {
    // ============ Constants ============

    uint256 public constant SECONDS_IN_YEAR = 365 days;
    uint256 public constant WAD = 1e18;

    /// @notice Upper bound on the per-tenor compounding exponent u = r·T/YEAR (WAD) that
    ///         `_applyTenorBump` exponentiates. Kept below both expWad's input ceiling
    ///         (~135.3e18) and the int256-overflow threshold of the post-exp scaling
    ///         (`(fWad - WAD)·YEAR` overflows once u exceeds ~118e18). A read whose exponent
    ///         exceeds this returns isValid=false instead of reverting. A real rate·tenor
    ///         product never approaches it (u = r·T/YEAR; even 200% APR over 100y is ~2).
    int256 internal constant MAX_BUMP_EXPONENT_WAD = 100e18;

    /// @notice Ring-buffer length. Sized so 7 historical anchors plus a refreshing head
    ///         comfortably tolerate multi-cycle keeper outages while keeping the read-side
    ///         linear scan cheap.
    uint8 public constant N = 8;

    /// @notice Rollback tolerance for the high-water guard in `_realizedTwar`, as a
    ///         WAD-relative fraction of the high-water. Sized ~1e3x above the worst-case
    ///         sub-RAY rounding drift of approximately-monotone sources (Morpho borrow
    ///         ≈ 9.4e-10 relative/yr) and ~1e2x below the smallest material move, so
    ///         strictly-monotonic sources (Aave/Compound) and rounding-only drift never
    ///         trip the guard.
    uint256 public constant ROLLBACK_TOLERANCE_WAD = 1e12; // 1e-6 relative (0.0001%)

    // ============ Immutables ============

    /// @notice Pluggable cumulative-index source. RAY-scaled, approximately monotone:
    ///         sub-RAY decreases are clamped up to the prior floor (with `IndexClamped`
    ///         event) so sources whose rounding model can dip by sub-wei amounts
    ///         (e.g. Morpho share-ratio adapters) remain usable; a *material* decrease
    ///         beyond `ROLLBACK_TOLERANCE_WAD` instead invalidates reads (see the rollback
    ///         guard above). Any `ICumulativeRateOracle` works (e.g.
    ///         `CumulativeIndexBorrowAave`, `CumulativeIndexBorrowMorpho`).
    ICumulativeRateOracle public immutable source;

    /// @notice Trailing TWAR window length in seconds. Reads return the annualized growth
    ///         of the source index over `(now − twarWindowSec, now]`.
    uint256 public immutable twarWindowSec;

    /// @notice Minimum seconds between distinct ring-buffer slots. Pokes within
    ///         `minSpacingSec` of `observations[head].timestamp` replace the head in
    ///         place; pokes past `minSpacingSec` advance the head to a new slot.
    uint256 public immutable minSpacingSec;

    /// @notice Pluggable minimum-rate adapter. `address(0)` disables the clamp entirely.
    ///         When set, the realized TWAR is clamped up to `minimum.getMinimumWad()`.
    IBaseRateMinimum public immutable minimum;

    // ============ Storage ============

    string private _description;

    struct Observation {
        uint64 timestamp;
        uint192 rayIndex;
    }

    Observation[N] public observations;
    uint8 public head;
    uint8 public count;
    /// @notice Wall-clock timestamp of the last ring-slot advance. Decoupled from the
    ///         head observation's timestamp so non-advancing pokes cannot push the
    ///         advancement threshold forward.
    uint64 public lastAdvanceTimestamp;

    /// @notice Maximum seconds the left interpolation anchor (the youngest observation at
    ///         or before the TWAR boundary `now − twarWindowSec`) may sit before that
    ///         boundary. When the gap exceeds this, reads report `isValid=false` instead
    ///         of interpolating over an unbounded stale span — enforced whether the right
    ///         anchor is a stored observation or the live-read fallback. Admin-tunable via
    ///         `setMaxLiveGapSec`; seeded to `twarWindowSec` and capped at
    ///         `maxLiveGapSecCap` so a compromised owner cannot disable freshness checks.
    uint256 public maxLiveGapSec;

    /// @notice Immutable upper bound on `maxLiveGapSec`. The owner can tighten freely but
    ///         can only widen up to this cap, so the freshness guarantee that downstream
    ///         markets rely on is bounded at deployment time rather than left to runtime
    ///         governance. Set to `2 · twarWindowSec` in the constructor: enough headroom
    ///         to absorb an unusual keeper outage without a redeploy, but well short of
    ///         the ring's physical retention `(N − 1) · minSpacingSec`.
    uint256 public immutable maxLiveGapSecCap;

    // ============ Events ============

    event Poked(uint256 timestamp, uint256 rayIndex, uint8 head, uint8 count, bool advanced);
    event MaxLiveGapUpdated(uint256 oldMaxLiveGapSec, uint256 newMaxLiveGapSec);
    /// @notice Emitted when the source reported an index below the prior stored floor
    ///         and the value was clamped up to that floor. Mirrors the behavior of
    ///         `RateIndexLib.IndexClamped` so monitoring is symmetric across both
    ///         cumulative-index consumers. A conformant strictly-monotonic source
    ///         never triggers this; persistent emissions indicate either rounding
    ///         drift in the source (expected for Morpho share-ratio adapters) or a
    ///         genuine source anomaly worth investigating.
    event IndexClamped(uint256 reported, uint256 floor);

    // ============ Errors ============

    error SourceInvalid();
    error ZeroAddress();
    error ZeroInterval();
    error InvalidSpacing();
    error InvalidSeed();
    error TooEarly();
    error MaxLiveGapTooLarge();
    error IndexOverflow();

    // ============ Constructor ============

    /**
     * @param _source         Cumulative-index source. RAY-scaled, approximately
     *                        monotone — sub-RAY decreases are absorbed via a clamp
     *                        (see `IndexClamped`).
     * @param _minimum        Optional minimum-rate adapter. `address(0)` disables.
     * @param _twarWindowSec  Trailing TWAR window length in seconds.
     * @param _minSpacingSec  Min seconds between distinct ring slots. Must satisfy
     *                        `_minSpacingSec · (N − 1) ≥ _twarWindowSec` so the ring
     *                        retains a left anchor under minimum-spacing pokes, and
     *                        `_minSpacingSec ≤ 2 · _twarWindowSec` (`maxLiveGapSecCap`)
     *                        so on-schedule pokes can always keep the left anchor fresh.
     *                        Spacing above `_twarWindowSec` starts outage-prone at the
     *                        default gap: raise `maxLiveGapSec` to at least the spacing
     *                        for outage-free reads.
     * @param _seedTimestamp  Seed observation timestamp. Must satisfy
     *                        `block.timestamp − 2·_twarWindowSec ≤ _seedTimestamp ≤
     *                        block.timestamp − _twarWindowSec` — both historical (past the
     *                        TWAR boundary) and fresh enough to be a valid left anchor at
     *                        deploy (within the initial `maxLiveGapSec == _twarWindowSec`).
     * @param _seedRayIndex   Seed observation index (RAY). > 0 and ≤ live source index.
     * @param desc_           Human-readable description.
     */
    constructor(
        ICumulativeRateOracle _source,
        IBaseRateMinimum _minimum,
        uint256 _twarWindowSec,
        uint256 _minSpacingSec,
        uint64 _seedTimestamp,
        uint192 _seedRayIndex,
        string memory desc_
    ) Ownable(msg.sender) {
        if (address(_source) == address(0)) revert ZeroAddress();
        if (_twarWindowSec == 0) revert ZeroInterval();
        if (_minSpacingSec == 0) revert ZeroInterval();
        // Ring retention: N − 1 minimum-spacing pokes must still span the TWAR window,
        // else permissionless pokes can evict every anchor older than the read target.
        if (_minSpacingSec * (N - 1) < _twarWindowSec) revert InvalidSpacing();

        source = _source;
        minimum = _minimum;
        twarWindowSec = _twarWindowSec;
        minSpacingSec = _minSpacingSec;
        // Sane default: tolerate the youngest anchor sitting up to one full window
        // before the TWAR boundary before the live-read fallback is rejected. Admin
        // can retune via `setMaxLiveGapSec` without a redeploy, but only within
        // `maxLiveGapSecCap` — the parameter is a safety control, not a free knob.
        maxLiveGapSec = _twarWindowSec;
        maxLiveGapSecCap = 2 * _twarWindowSec;
        // Keeper liveness: spacing must not exceed the widest freshness gap the owner can
        // ever configure. Past the cap, `poke()`'s TooEarly gate locks keepers out for
        // longer than any admissible `maxLiveGapSec` tolerates, so reads go invalid on a
        // recurring schedule that neither pokes nor admin action can cure. Everything
        // accepted here is at worst one `setMaxLiveGapSec` call from outage-free.
        if (_minSpacingSec > maxLiveGapSecCap) revert InvalidSpacing();
        _description = desc_;

        (uint256 idx, bool ok) = _source.getCumulativeIndex();
        if (!ok) revert SourceInvalid();
        // Bounds-check before packing into Observation.rayIndex: a silent truncation would corrupt
        // the ring's monotonicity and interpolation invariants. Read-path counterpart is the
        // `liveIdx > type(uint192).max` gate in `_realizedTwar`.
        if (idx > type(uint192).max) revert IndexOverflow();

        // Seed validation — mandatory; eliminates the V1-style 12h dead zone post-deploy.
        if (block.timestamp < _twarWindowSec) revert InvalidSeed();
        if (_seedTimestamp == 0) revert InvalidSeed();
        if (uint256(_seedTimestamp) > block.timestamp - _twarWindowSec) revert InvalidSeed();
        // Lower-bound the seed too. The read path treats slot 0 (the seed) as the left
        // interpolation anchor and rejects the quote once that anchor sits more than
        // `maxLiveGapSec` before the TWAR boundary (now - twarWindowSec). A seed older
        // than that would deploy the oracle straight into isValid=false - the very dead
        // zone the mandatory seed exists to remove. `maxLiveGapSec` was set to
        // `_twarWindowSec` above, so the seed must land within 2 * twarWindowSec of now.
        if (block.timestamp - _twarWindowSec - uint256(_seedTimestamp) > maxLiveGapSec) {
            revert InvalidSeed();
        }
        if (_seedRayIndex == 0) revert InvalidSeed();
        if (uint256(_seedRayIndex) > idx) revert InvalidSeed();

        observations[0] = Observation({ timestamp: _seedTimestamp, rayIndex: _seedRayIndex });
        observations[1] = Observation({ timestamp: uint64(block.timestamp), rayIndex: uint192(idx) });
        head = 1;
        count = 2;
        lastAdvanceTimestamp = uint64(block.timestamp);
    }

    // ============ Metadata ============

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function description() external view returns (string memory) {
        return _description;
    }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(ITenorRateOracle).interfaceId
            || interfaceId == type(IPokeable).interfaceId
            || interfaceId == type(ICompoundedTenorQuote).interfaceId
            || interfaceId == type(ISharedRingBaseRate).interfaceId
            || super.supportsInterface(interfaceId);
    }

    // ============ Admin ============

    /// @notice Sets the maximum gap between the left interpolation anchor and the TWAR
    ///         boundary for which a read is considered valid.
    /// @dev    A larger value tolerates longer poke downtime at the cost of accepting a
    ///         wider interpolation chord; a value of 0 requires a stored observation
    ///         exactly at the TWAR boundary for any read to be valid. Bounded above by
    ///         the immutable `maxLiveGapSecCap` so the owner cannot disable the freshness
    ///         gate; tightening (any value ≤ current) is always permitted. Takes effect
    ///         immediately (no timelock) — kept that way deliberately so tightening can be
    ///         used as an emergency fail-closed lever.
    ///
    ///         Tightening is the data-quality-safe direction but NOT availability-safe,
    ///         and there is no lower bound — every value down to 0 is accepted. New
    ///         ring slots only appear once `minSpacingSec` has elapsed (`poke()` reverts
    ///         `TooEarly()` before that), so the left anchor necessarily ages up to
    ///         `minSpacingSec` between advances and no keeper can refresh it sooner.
    ///         A `maxLiveGapSec` below `minSpacingSec` therefore invalidates the left
    ///         anchor on a recurring schedule even under a perfectly regular poke cadence,
    ///         and reads return `isValid=false` that neither extra pokes nor liveness can
    ///         cure. That blocks every consumer requiring a live base-rate quote — new
    ///         swaps, early exits, and oracle-priced LP valuation (normal-expiry settlement
    ///         is unaffected — it uses the stored `swap.baseRate`). Keep `maxLiveGapSec`
    ///         at or above `minSpacingSec` for outage-free reads. The owner is trusted; the
    ///         worst case is a reversible availability change, never a fabricated rate.
    function setMaxLiveGapSec(uint256 newMaxLiveGapSec) external onlyOwner {
        if (newMaxLiveGapSec > maxLiveGapSecCap) revert MaxLiveGapTooLarge();
        uint256 old = maxLiveGapSec;
        maxLiveGapSec = newMaxLiveGapSec;
        emit MaxLiveGapUpdated(old, newMaxLiveGapSec);
    }

    // ============ Mutation ============

    /// @notice Permissionless. Reads the live source index and writes it to the buffer.
    ///         Two valid modes:
    ///           - Advance: `block.timestamp ≥ lastAdvanceTimestamp + minSpacingSec`.
    ///             A new ring slot is taken and `lastAdvanceTimestamp` is reset.
    ///           - Same-block dedup: `observations[head].timestamp == block.timestamp`.
    ///             The head observation is refreshed in place; useful when multiple
    ///             keepers race in the same block.
    ///         Any other call reverts `TooEarly()`. Decoupling advancement from the
    ///         head observation's timestamp prevents non-advancing pokes from pushing
    ///         the next-advance threshold forward.
    ///
    ///         If the source reports an index below the prior stored floor, the
    ///         reading is clamped up to that floor and `IndexClamped` is emitted —
    ///         tolerating sub-RAY rounding wobble from sources whose internal
    ///         arithmetic is not strictly monotonic (e.g. Morpho share-ratio
    ///         adapters). Mirrors the behavior `RateIndexLib.update` enforces for
    ///         settlement-side cumulative reads.
    function poke() external nonReentrant {
        bool advanced = block.timestamp >= uint256(lastAdvanceTimestamp) + minSpacingSec;
        bool sameBlock = uint256(observations[head].timestamp) == block.timestamp;
        if (!advanced && !sameBlock) revert TooEarly();

        (uint256 idx, bool ok) = source.getCumulativeIndex();
        if (!ok) revert SourceInvalid();
        uint256 lastIdx = uint256(observations[head].rayIndex);
        if (idx < lastIdx) {
            emit IndexClamped(idx, lastIdx);
            idx = lastIdx;
        }
        // Bounds-check before packing into Observation.rayIndex — same rationale as the
        // constructor's check.
        if (idx > type(uint192).max) revert IndexOverflow();

        if (advanced) {
            head = (head + 1) % N;
            if (count < N) count++;
            lastAdvanceTimestamp = uint64(block.timestamp);
        }
        observations[head] = Observation({
            timestamp: uint64(block.timestamp),
            rayIndex: uint192(idx)
        });
        emit Poked(block.timestamp, idx, head, count, advanced);
    }

    // ============ Views ============

    function getRateByTenor(uint256 tenorSeconds) external view virtual returns (int256 rate, bool isValid) {
        if (tenorSeconds == 0) return (0, false);
        (int256 r, bool ok) = _realizedTwar();
        if (!ok) return (0, false);
        (int256 bumped, bool bok) = _applyTenorBump(r, tenorSeconds);
        if (!bok) return (0, false);
        return (bumped, true);
    }

    function getRates(uint256[] calldata tenorSeconds) external view virtual returns (int256[] memory rates, bool isValid) {
        rates = new int256[](tenorSeconds.length);
        for (uint256 i = 0; i < tenorSeconds.length; i++) {
            if (tenorSeconds[i] == 0) return (rates, false);
        }
        (int256 r, bool ok) = _realizedTwar();
        if (!ok) return (rates, false);
        for (uint256 i = 0; i < tenorSeconds.length; i++) {
            (int256 bumped, bool bok) = _applyTenorBump(r, tenorSeconds[i]);
            if (!bok) return (rates, false);
            rates[i] = bumped;
        }
        return (rates, true);
    }

    /// @notice Advertises that per-tenor quotes are full-tenor compounded-equivalent (bumped) rates —
    ///         `_applyTenorBump` returns (exp(r·T/YEAR) − 1)·YEAR/T. Interim valuations use this to
    ///         accrue the fixed leg on the compounded curve. `virtual` so an un-bumped subclass overrides.
    function isCompoundedTenorQuote() external view virtual returns (bool) {
        return true;
    }

    /// @notice The realized trailing-TWAR rate `r` (WAD, signed, minimum-floored) computed from
    ///         THIS oracle's observation ring — the single reading from which both the compounded
    ///         per-tenor quote (`getRateByTenor`, via `_applyTenorBump`) and the raw quote served by
    ///         a bound `RawIndexBaseRateV1` view are derived. Exposed so the raw view reads ONE ring
    ///         instead of maintaining its own, making `compounded ≥ raw` hold at every block by the
    ///         convexity of the bump. Returns `ok=false` whenever a `getRateByTenor` read
    ///         would (stale/invalid), so the raw view fails closed identically.
    function realizedTwar() external view returns (int256 rWad, bool ok) {
        return _realizedTwar();
    }

    /// @notice This oracle owns its observation ring, so its ring identity is its own address. A
    ///         bound `RawIndexBaseRateV1` returns this same address, letting `createMarket` prove the
    ///         fixed/floating base-rate pair shares one history and reject independent rings (E615).
    ///         See `ISharedRingBaseRate`.
    function baseRateRing() external view virtual returns (address) {
        return address(this);
    }

    /// @notice Helper for off-chain inspection: returns the index in `observations` of
    ///         the youngest observation with `timestamp ≤ targetTime`.
    function findLeftAnchorIndex(uint256 targetTime) external view returns (uint8 idx, bool found) {
        (, bool hasLeft, uint8 leftIdx, , ) = _findBracket(targetTime);
        return (leftIdx, hasLeft);
    }

    // ============ Internal ============

    function _realizedTwar() internal view returns (int256 rWad, bool ok) {
        (uint256 liveIdx, bool sourceOk) = source.getCumulativeIndex();
        if (!sourceOk) return (0, false);
        // Read-path counterpart of the poke() uint192 storage bound: an out-of-spec live
        // reading fails closed instead of overflowing the interpolation/ratio math below.
        if (liveIdx > type(uint192).max) return (0, false);

        // Reject a material rollback: a live index more than ROLLBACK_TOLERANCE_WAD below
        // the running high-water is a real source decrease, not the rounding drift the
        // clamps below absorb — invalidate rather than mask it (rationale in contract
        // NatSpec). `observations[head].rayIndex` is the high-water poke() only ratchets up.
        uint256 highWater = uint256(observations[head].rayIndex);
        if (liveIdx < highWater && highWater - liveIdx > (highWater * ROLLBACK_TOLERANCE_WAD) / WAD) {
            return (0, false);
        }

        if (block.timestamp < twarWindowSec) return (0, false);
        uint256 targetTime = block.timestamp - twarWindowSec;

        (Observation memory left, bool hasLeft, , Observation memory right, bool hasRight)
            = _findBracket(targetTime);
        if (!hasLeft) return (0, false);

        // Read-side counterpart to the `poke()` clamp. Material drops were already rejected
        // by the high-water guard above, so a `liveIdx` reaching here is at most sub-RAY
        // rounding drift below the stored left anchor; treat it as a non-decrease. For
        // strictly-monotonic sources `liveIdx >= left.rayIndex`, so this branch is dead.
        if (liveIdx < uint256(left.rayIndex)) liveIdx = uint256(left.rayIndex);

        // The left anchor must sit within `maxLiveGapSec` of the TWAR boundary —
        // enforced regardless of whether the right anchor is a stored observation or
        // the live read. A wider gap means interpolation runs over an unbounded stale
        // span and post-target growth smears into the historical estimate. `poke()` is
        // permissionless: after a long outage a single poke lays a fresh right anchor
        // at the current block, but it cannot move the stale left anchor — so this
        // check still rejects the quote until enough fresh observations have been laid
        // to bracket the boundary tightly.
        if (targetTime - uint256(left.timestamp) > maxLiveGapSec) return (0, false);

        // Resolve the right interpolation anchor that brackets the TWAR boundary.
        //   - hasRight: a stored observation sits at or after the target. Interpolate
        //     left → right, so post-target growth never leaks into the historical estimate.
        //   - else: no stored observation brackets the right side. Fall back to the live
        //     read as the right anchor (the left-anchor gap check above already bounds
        //     the chord).
        uint256 rightTs;
        uint256 rightRay;
        if (hasRight) {
            rightTs  = uint256(right.timestamp);
            rightRay = uint256(right.rayIndex);
        } else {
            rightTs  = block.timestamp;
            rightRay = liveIdx;
        }

        // Geometric (log-space) interpolation between (left.ts, left.rayIndex) and
        // (rightTs, rightRay) at targetTime:
        //
        //     historicalIdx = lRay · exp((offset / span) · ln(rightRay / lRay))
        //
        // Exact for a source compounding at a constant CC rate, making the quote independent
        // of where anchors land relative to the boundary; an arithmetic chord sits above the
        // compounding path (convexity) and biases the TWAR low by O((r·span)²) — a
        // one-directional, buyer-favorable error on the compounded quote. span > 0 because
        // `left.timestamp ≤ targetTime < rightTs`. rightRay ≥ lRay ≥ 1 because stored indices
        // are monotone (poke clamp), liveIdx ≥ left.rayIndex (read clamp above) and the seed
        // is nonzero — so the ratio is ≥ WAD and lnWad ≥ 0. Both anchors are ≤ uint192.max
        // (storage width; the live fallback via the read-path bound above), keeping
        // rightRay·WAD within int256 and lnWad's output ≤ ln(2^192) ≈ 133.1e18 — inside
        // expWad's ~135.3e18 input dome, which the offset/span weighting only shrinks.
        // Rounding: every division floors, and since lnWad/expWad are accurate to within a
        // wei but not directionally rounded, each positive transcendental result is debited
        // one wei — making historicalIdx a strict lower bound (the fixed-quote-conservative
        // direction) while the guards keep the degenerate paths (offset == 0, flat chord)
        // bit-exact and preserve historicalIdx ≥ lRay.
        uint256 span   = rightTs - uint256(left.timestamp);
        uint256 offset = targetTime - uint256(left.timestamp);
        uint256 lRay   = uint256(left.rayIndex);
        int256 lnRatioWad = FixedPointMathLib.lnWad(int256((rightRay * WAD) / lRay));
        if (lnRatioWad > 0) lnRatioWad -= 1;
        int256 expWeighted = FixedPointMathLib.expWad((lnRatioWad * int256(offset)) / int256(span));
        if (expWeighted > int256(WAD)) expWeighted -= 1;
        uint256 historicalIdx = FixedPointMathLib.fullMulDiv(lRay, uint256(expWeighted), WAD);

        // Same clamp rationale as above: sub-RAY rounding drift in the source can
        // leave `liveIdx` a few wei below `historicalIdx` (interpolated from clamped-
        // up anchors). Clamp rather than invalidate; for strictly-monotonic sources
        // this branch is unreachable. The subsequent `ratioWad < WAD` check is kept
        // as a defensive floor and is unreachable post-clamp.
        if (liveIdx < historicalIdx) liveIdx = historicalIdx;
        uint256 ratioWad = (liveIdx * WAD) / historicalIdx;
        if (ratioWad < WAD) return (0, false);

        int256 rawRate = (FixedPointMathLib.lnWad(int256(ratioWad)) * int256(SECONDS_IN_YEAR))
            / int256(twarWindowSec);

        if (address(minimum) != address(0)) {
            (uint256 minWad, bool minOk) = _readMinimum();
            if (!minOk) return (0, false);
            if (rawRate < int256(minWad)) rawRate = int256(minWad);
        }

        return (rawRate, true);
    }

    /// @dev Bracketing lookup around `targetTime`. Single linear scan from newest to
    ///      oldest — N=8 makes binary-search overhead not worth the complexity; ring
    ///      wrap-around is handled by `(head + N - i) % N`. Stored timestamps are
    ///      strictly decreasing in scan order (every advance is `≥ minSpacingSec ≥ 1`
    ///      apart), so the first observation with `timestamp ≤ targetTime` is the
    ///      youngest such (the left anchor), and the last observation seen with
    ///      `timestamp > targetTime` before crossing below is the oldest such (the
    ///      right anchor — the closest observation strictly after the boundary).
    function _findBracket(uint256 targetTime)
        internal
        view
        returns (
            Observation memory left,
            bool hasLeft,
            uint8 leftIdx,
            Observation memory right,
            bool hasRight
        )
    {
        uint8 c = count;
        if (c == 0) return (left, false, 0, right, false);
        uint8 h = head;
        for (uint8 i = 0; i < c; i++) {
            uint8 ringIdx = uint8((uint256(h) + N - i) % N);
            Observation memory obs = observations[ringIdx];
            if (uint256(obs.timestamp) <= targetTime) {
                return (obs, true, ringIdx, right, hasRight);
            }
            // obs.timestamp > targetTime — a right-anchor candidate. Overwrite as the
            // scan moves toward older slots so `right` ends as the oldest such (smallest
            // timestamp strictly greater than the target).
            right = obs;
            hasRight = true;
        }
        return (left, false, 0, right, hasRight);
    }

    /// @dev Wraps the minimum adapter call in a try/catch so a misbehaving (reverting)
    ///      adapter cannot DoS reads — it just produces `isValid=false`.
    function _readMinimum() internal view returns (uint256 minWad, bool ok) {
        try minimum.getMinimumWad() returns (uint256 mw, bool mok) {
            return (mw, mok);
        } catch {
            return (0, false);
        }
    }

    /// @dev baseRate(T) = (expWad(r·T/YEAR) − 1) · YEAR / T, all WAD. Returns ok=false when
    ///      the compounding exponent r·T/YEAR exceeds MAX_BUMP_EXPONENT_WAD — which would
    ///      otherwise hard-revert inside expWad or overflow the post-exp scaling — so callers
    ///      fail closed (isValid=false) instead of reverting.
    function _applyTenorBump(int256 rWad, uint256 tenorSeconds) internal pure returns (int256 bumped, bool ok) {
        // Zero tenor is invalid: the final divide-by-tenor would panic for a positive rate, and the
        // non-positive shortcut below would otherwise mark a zero tenor valid. Fail closed here so
        // the pure helper rejects it consistently regardless of caller.
        if (tenorSeconds == 0) return (0, false);
        if (rWad <= 0) return (rWad, true);
        // Bound the tenor BEFORE multiplying so an extreme tenorSeconds fails closed
        // (isValid=false) instead of overflowing the rWad*tenor product (revert) or wrapping the
        // uint->int cast. Dividing first keeps the bound itself overflow-free; any tenor at or
        // below it keeps rWad*tenor <= MAX_BUMP_EXPONENT_WAD*YEAR, well inside int256.
        uint256 maxTenor = uint256((MAX_BUMP_EXPONENT_WAD * int256(SECONDS_IN_YEAR)) / rWad);
        if (tenorSeconds > maxTenor) return (0, false);
        int256 uWad = (rWad * int256(tenorSeconds)) / int256(SECONDS_IN_YEAR);
        int256 fWad = FixedPointMathLib.expWad(uWad);
        return (((fWad - int256(WAD)) * int256(SECONDS_IN_YEAR)) / int256(tenorSeconds), true);
    }
}

/**
 * @title RawIndexBaseRateV1
 * @notice Raw (un-bumped) trailing-TWAR quote that SHARES the observation ring of a bound
 *         `IndexBaseRateV1` parent. It holds no ring, no source and no `poke()` of its own: every
 *         quote is the parent's `realizedTwar()` reading `r`, so the parent's compounded
 *         `getRateByTenor` (`(exp(r·T/YEAR) − 1)·YEAR/T`) and this contract's raw `r` are two
 *         transforms of ONE snapshot. By convexity (`exp(x) − 1 ≥ x`), the compounded (fixed-side)
 *         quote can never fall below this raw (floating-side) quote — the guarantee that closes the
 *         independent-ring inversion, and with it the transient-liquidity amplification
 *         that depended on the pair being profitable.
 *
 *         The bump the parent applies assumes the source index compounds continuously over the full
 *         tenor. Cumulative-index adapters (Aave binomial, Compound simple, Morpho Taylor) compound
 *         sub-exponentially, so the un-bumped `r` sits at the lower (idle-floor) bound of realized
 *         growth, tenor-independent.
 *
 *         Precondition: use as the base-rate oracle for the BUY_FLOATING side of Cumulative markets
 *         only, where the buyer RECEIVES the fixed leg — quoting the lower bound keeps the pool from
 *         paying a fixed leg the reference index cannot cover; any surplus from an actively compounding
 *         source accrues to the pool. Pair it with its `parent` on the BUY_FIXED side; `createMarket`
 *         enforces the shared ring (E615).
 *
 * @dev Operational note: only the PARENT is poked. A keeper that previously poked a standalone raw
 *      twin pokes the parent instead — one ring feeds both sides.
 */
contract RawIndexBaseRateV1 is ERC165, ITenorRateOracle, ICompoundedTenorQuote, ISharedRingBaseRate, IPokeable {
    /// @notice The compounded `IndexBaseRateV1` whose observation ring this view reads.
    IndexBaseRateV1 public immutable parent;

    error ZeroAddress();

    constructor(IndexBaseRateV1 _parent) {
        if (address(_parent) == address(0)) revert ZeroAddress();
        parent = _parent;
    }

    /// @notice Forwards a permissionless keeper poke to the shared parent ring. The view holds no ring
    ///         of its own, so a poke of THIS oracle (e.g. from the floating market's
    ///         `updateMarketRateIndex` via its wrapper) lays a fresh anchor on the one ring that feeds
    ///         both sides — keeping the floating base oracle fresh without depending on the fixed market
    ///         being poked separately. Advertising `IPokeable` also makes the wrapper's poke-forward
    ///         gate (`BaseUpgradableOracleWrapper._downstreamSupportsPoke`) accept this downstream.
    function poke() external {
        parent.poke();
    }

    function decimals() external view returns (uint8) {
        return parent.decimals();
    }

    function description() external view returns (string memory) {
        return string.concat("Raw (un-bumped) view of ", parent.description());
    }

    /// @dev Un-bumped `r` is tenor-independent: every non-zero tenor resolves to the parent ring's
    ///      realized-TWAR rate. Zero tenor is invalid, matching the parent.
    function getRateByTenor(uint256 tenorSeconds) external view returns (int256 rate, bool isValid) {
        if (tenorSeconds == 0) return (0, false);
        return parent.realizedTwar();
    }

    function getRates(uint256[] calldata tenorSeconds) external view returns (int256[] memory rates, bool isValid) {
        rates = new int256[](tenorSeconds.length);
        for (uint256 i = 0; i < tenorSeconds.length; i++) {
            if (tenorSeconds[i] == 0) return (rates, false);
        }
        (int256 r, bool ok) = parent.realizedTwar();
        if (!ok) return (rates, false);
        for (uint256 i = 0; i < tenorSeconds.length; i++) {
            rates[i] = r;
        }
        return (rates, true);
    }

    /// @notice The quote is the parent's realized log-TWAR, an annualized continuously compounded rate
    ///         without the full-tenor exp bump, so interim valuations accrue its fixed leg straight-line.
    ///         `false` attests only that the bump is absent, not that the quote is a simple annual rate:
    ///         this view is not a SpotRate quote.
    function isCompoundedTenorQuote() external pure returns (bool) {
        return false;
    }

    /// @notice Ring identity is the parent's address: this view and its compounded parent resolve to
    ///         the SAME ring, which is exactly what `createMarket` requires of the pair (E615).
    function baseRateRing() external view returns (address) {
        return address(parent);
    }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(ITenorRateOracle).interfaceId
            || interfaceId == type(ICompoundedTenorQuote).interfaceId
            || interfaceId == type(ISharedRingBaseRate).interfaceId
            || interfaceId == type(IPokeable).interfaceId
            || super.supportsInterface(interfaceId);
    }
}
