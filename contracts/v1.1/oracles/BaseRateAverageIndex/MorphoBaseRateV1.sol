// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { ERC165 } from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { IMorphoSupplyIndexSource } from "../cumulativeIndex/IMorphoSupplyIndexSource.sol";
import { Ownable2Step, Ownable } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { ITenorRateOracle, ICumulativeRateOracle, IOracleMetadata, IPokeable, ICompoundedTenorQuote, ISharedRingBaseRate } from "../../../interfaces/External.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/// @notice Minimal Morpho Blue interface. `idToMarketParams` is used at construction to
///         verify that the supplied IRM is the one bound to `marketId` on Morpho; `market`
///         is read on the view path to project the IRM target rate forward through the
///         interval since the market last accrued (`Market.lastUpdate`). The `Market` layout
///         matches Morpho's on-chain struct (mirrors `AbstractCumulativeIndexMorpho.Market`).
interface IMorphoBlue {
    struct MarketParams {
        address loanToken;
        address collateralToken;
        address oracle;
        address irm;
        uint256 lltv;
    }
    struct Market {
        uint128 totalSupplyAssets;
        uint128 totalSupplyShares;
        uint128 totalBorrowAssets;
        uint128 totalBorrowShares;
        uint128 lastUpdate;
        uint128 fee;
    }
    function idToMarketParams(bytes32 id) external view returns (MarketParams memory);
    function market(bytes32 id) external view returns (Market memory);
}

/// @notice Minimal Morpho AdaptiveCurveIrm interface. `rateAtTarget` mirrors Morpho's
///         public storage mapping `mapping(Id => int256) public rateAtTarget`. Returns
///         a per-second WAD-scaled rate as of the market's last accrual; projected forward
///         to the current block by `_projectRateAtTarget` before use as the long-end anchor.
interface IAdaptiveCurveIrm {
    function rateAtTarget(bytes32 id) external view returns (int256);
}

/// @notice Minimal interface for a market-scoped cumulative source. `CumulativeIndexBorrowMorpho`
///         (via `AbstractCumulativeIndexMorpho`) exposes the Morpho market id it tracks. The
///         constructor uses it to enforce that `source` and this oracle quote the same market.
interface IMarketScopedSource {
    function marketId() external view returns (bytes32);
}

/**
 * @title MorphoBaseRateV1
 * @notice Permissionless base-rate oracle for a single Morpho Blue market. Blends the 24h
 *         trailing realized CC borrow rate with the IRM's CC rate-at-target via a closed-form,
 *         tenor-aware mean-reversion weight. Sized for the Morpho cbBTC/USDC stack on Base
 *         but the contract is market-agnostic — any Morpho market with a working
 *         AdaptiveCurveIRM works.
 *
 *         Outputs (per tenor T):
 *
 *             spotCc       = ln(liveIdx / historicalIdx) · YEAR / twarWindowSec
 *             targetCc     = rateAtTarget · YEAR        (per-year CC rate, projected)
 *             w(T)         = (1 − exp(−λ·T)) / (λ·T)
 *             ccBlend(T)   = clamp(w(T)·spotCc + (1 − w(T))·targetCc,
 *                                  targetCc / C, targetCc · C)
 *             baseRate(T)  = (e^(ccBlend·T/YEAR) − 1) · YEAR / T
 *
 *         The model blends and clamps continuously-compounded (CC) rates and converts to a
 *         quote only in the final per-side transform. The previous APY-space
 *         pipeline converted the IRM target through Morpho's 3-term Taylor APY, which
 *         truncates `e^x − 1` low; the floating leg (`CumulativeIndexBorrowMorpho`) instead
 *         realizes Morpho's per-accrual Taylor factor applied to an updated principal, whose
 *         product approaches `e^(r·T)` from below as accrual cadence gets finer — cadence
 *         that permissionless `accrueInterest` calls select. At stressed targets the fixed
 *         leg underquoted the floating leg materially. In CC space the clamp is exact
 *         (Morpho's IRM bounds the *rate* to rateAtTarget·[1/C, C]) and the fixed-leg quote
 *         `e^(ccBlend·T/YEAR) − 1` is an upper bound on the growth ANY accrual partition of
 *         the same rate path realizes, while the un-bumped subclass quote
 *         (`RawMorphoBaseRateV1` returns ccBlend directly) is the matching lower bound —
 *         each side's residual error is pool-safe.
 *
 *         The final tenor bump converts the blended CC rate into the rate that, charged
 *         linearly by SwapCore as `notional · rate · T / YEAR`, reproduces compound
 *         growth `e^(ccBlend·T/YEAR) − 1` — the same index-ratio basis the floating leg
 *         settles on. Without it the fixed leg would be simple-interest-on-CC and sit
 *         above the floating basis at sub-year tenors. This is identical to
 *         `IndexBaseRateV1._applyTenorBump` (both start from a CC rate).
 *
 *         λ = `ADJUSTMENT_SPEED` (50/yr) and C = `CURVE_STEEPNESS` (4) are both adopted
 *         verbatim from Morpho's `ConstantsLib`; no fitting. SwapCore consumes the
 *         returned value as `notional · rate · T / YEAR` — same convention as
 *         `IndexBaseRateV1`.
 *
 *         Storage is an N=8 ring buffer of `(timestamp, rayIndex)` observations of the
 *         source borrow index, identical in shape to `IndexBaseRateV1`. Reads bracket
 *         `now − twarWindowSec` between the youngest stored observation at-or-before
 *         the target (left anchor) and the oldest stored observation at-or-after it
 *         (right anchor), with linear interpolation. If no stored anchor brackets the
 *         right side, the live source read is used as the fallback right anchor.
 *
 *         The left anchor must sit within `maxLiveGapSec` of the target boundary; past
 *         that the read reports `isValid=false` rather than interpolating over an
 *         unbounded stale span. `maxLiveGapSec` is admin-tunable, capped at
 *         `maxLiveGapSecCap = 2 · twarWindowSec`.
 *
 * @dev Cold-start guard: if `rateAtTarget(marketId) == 0` the IRM has never been touched
 *      for this market and the model has no anchor for the long end. Reads return
 *      `isValid=false` rather than collapsing to a pure-spot estimator.
 *
 * @dev IRM is held as immutable, validated at construction against
 *      `morpho.idToMarketParams(marketId).irm`. The Morpho-side binding is permanent
 *      (Morpho Blue markets are immutable), so a deploy-time check is sufficient.
 *
 * @dev Permissionless `poke()`. Advances on `block.timestamp ≥ lastAdvanceTimestamp +
 *      minSpacingSec`, deduplicates within the same block, reverts `TooEarly()`
 *      otherwise. Same mechanics as `IndexBaseRateV1.poke()`.
 *
 * @dev Mandatory seed observation: a single archived `(seedTimestamp, seedRayIndex)`
 *      pair from `block.timestamp − twarWindowSec` is written into slot 0; the live
 *      reading goes into slot 1 as the head. The oracle reads `isValid=true` from
 *      block 0 with no dead zone.
 *
 * @dev Documented residual bias profile (mean error in bps, cbBTC/USDC eval Sep 2025 –
 *      May 2026, see backtest doc):
 *
 *          7d: −8.2   14d: −11.4   30d: −10.5   60d: +8.1   90d: +23.9
 *
 *      This is structural (driven by the flat-ρ assumption) and is absorbed by the
 *      downstream spread layer, not by this contract. Measured under the earlier
 *      APY-space blend; the CC-space model shifts quotes sub-bp at the historical rate
 *      range (both the Taylor truncation and the blend-space Jensen term are ≲ 0.1 bp
 *      below ~50% rates), so the table remains representative pending a re-run.
 */
contract MorphoBaseRateV1 is ITenorRateOracle, IPokeable, ReentrancyGuard, ERC165, Ownable2Step {
    // ============ Constants ============

    uint256 public constant SECONDS_IN_YEAR = 365 days;
    uint256 public constant WAD = 1e18;

    /// @notice Ring-buffer length. Mirrors `IndexBaseRateV1` for operational symmetry
    ///         with the existing Aave stack.
    uint8 public constant N = 8;

    /// @notice Per-second WAD of Morpho's `ADJUSTMENT_SPEED = 50e18 / 365 days`. The
    ///         model uses this as the mean-reversion rate of utilization deviations
    ///         (`λ` in the spec). Adopted from `ConstantsLib`, not fitted.
    int256 public constant LAMBDA_PER_SECOND_WAD = int256(50e18) / int256(SECONDS_IN_YEAR);

    /// @notice IRM curve steepness — Morpho's `ConstantsLib.CURVE_STEEPNESS = 4`. Used as
    ///         the IRM envelope multiplier on the blended CC rate (`targetCc·[1/C, C]`) for
    ///         the defensive clamp; see `_blendAndClamp`.
    uint256 public constant CURVE_STEEPNESS = 4;

    /// @notice Morpho's `ConstantsLib.TARGET_UTILIZATION = 0.9e18`. The utilization the
    ///         AdaptiveCurve mean-reverts toward; the sign of `utilization − target` sets
    ///         whether the projected target rises or falls. Used by `_projectRateAtTarget`.
    uint256 public constant TARGET_UTILIZATION_WAD = 0.9e18;

    /// @notice Morpho's `ConstantsLib.MIN_RATE_AT_TARGET = 0.001e18 / 365 days` (per-second
    ///         WAD). Lower bound the AdaptiveCurve clamps the target rate to; `_projectRateAtTarget`
    ///         applies the same clamp so a decaying projection can never fall below Morpho's floor.
    int256 public constant MIN_RATE_AT_TARGET = int256(0.001e18) / int256(SECONDS_IN_YEAR);

    /// @notice Morpho's `ConstantsLib.MAX_RATE_AT_TARGET = 2e18 / 365 days` (per-second WAD).
    ///         Upper bound the AdaptiveCurve clamps the target rate to. Sits an order of
    ///         magnitude below the `_targetCc` domain guard `MAX_EXP_INPUT_WAD / C / YEAR`,
    ///         so a `[MIN, MAX]`-bounded projection always passes that guard.
    int256 public constant MAX_RATE_AT_TARGET = int256(2e18) / int256(SECONDS_IN_YEAR);

    /// @notice Upper bound on `tenorSeconds` accepted by the view entry points: a type-safety
    ///         bound matching the `uint32` storage of `Market.swapTerm` (≈ 136 years). Markets
    ///         themselves are capped at `Utils.MAX_SWAP_TERM` (10 years). Tenors above this return
    ///         `(0, false)` — the same `isValid=false` pattern used for `tenorSeconds == 0`.
    ///         Without this cap, callers passing absurd `uint256` tenors could trip the
    ///         `int256(tenorSeconds)` wraparound and force `expWad` out of its input
    ///         domain, reverting instead of returning a clean invalid sentinel.
    uint256 public constant MAX_TENOR_SECONDS = type(uint32).max;

    /// @notice Upper bound on the per-tenor compounding exponent `u = r·T/YEAR` (WAD) that
    ///         `_applyTenorBump` exponentiates, where `r` is the blended CC rate.
    ///         Kept below both expWad's input ceiling and the point where the post-exp
    ///         scaling `(fWad − WAD)·YEAR` overflows. A read whose exponent exceeds this
    ///         returns `isValid=false` instead of reverting. Mirrors `IndexBaseRateV1`.
    int256 internal constant MAX_BUMP_EXPONENT_WAD = 100e18;

    /// @notice Rollback tolerance for the high-water guard in `_realizedSpotCc`, as a
    ///         WAD-relative fraction of the high-water. Sub-tolerance dips are the sub-wei
    ///         rounding drift of Morpho's share-ratio source (`poke()` clamps those up);
    ///         a larger live drop is a real source decrease and invalidates reads rather
    ///         than pricing the fixed leg off it. Mirrors `IndexBaseRateV1` (#879).
    uint256 public constant ROLLBACK_TOLERANCE_WAD = 1e12; // 1e-6 relative (0.0001%)

    /// @notice Fail-closed bound on the read path's CC magnitudes and any `expWad` input.
    ///         Applied to the spot-path CC rate (`spotCc`), to the stored IRM rate before
    ///         the projection multiply (`_targetCc` bounds `rps · C · YEAR` against it),
    ///         and as the input clamp of the projection exponential. An out-of-spec source
    ///         ratio or IRM `rateAtTarget` yields `isValid=false` rather than reverting the
    ///         view. For real Morpho markets both are far below it (`spotCc ≲ 8e18`;
    ///         `targetCc·C ≤ MAX_RATE_AT_TARGET·YEAR·C = 8e18`), so this never rejects
    ///         legitimate data — it only removes the reliance on Morpho's parameter bounds
    ///         for domain safety on this market-agnostic contract.
    int256 internal constant MAX_EXP_INPUT_WAD = 90e18;

    // ============ Immutables ============

    /// @notice Cumulative *borrow*-index source — RAY-scaled, monotone non-decreasing.
    ///         MUST be a `CumulativeIndexBorrowMorpho` for `marketId`. The constructor binds
    ///         `source.marketId() == marketId`, but that check does NOT distinguish a borrow
    ///         source from a supply source (both share `marketId()`). The discriminator is the
    ///         `IMorphoSupplyIndexSource` ERC-165 marker, which the constructor rejects:
    ///         without it a supply source passes every check here and then quotes the supply
    ///         leg's realized rate against the *borrow* IRM target at `isValid = true`.
    ///
    ///         That marker replaced the `_realizedSpotCc` high-water guard as the mis-wire
    ///         backstop. The guard only ever caught this case as a side effect of the supply
    ///         index rolling back on bad debt; the supply adapter now ratchets, so those
    ///         rollbacks — and with them the detection — are gone. The marker is strictly
    ///         stronger: it fails at deploy time rather than on the first write-down, and it
    ///         covers the reverse mis-wire too (see `MorphoSupplyBaseRateV1`, which requires
    ///         the same marker). The high-water guard remains, doing what it is named for:
    ///         guarding the read path against a genuinely rolling-back source.
    ICumulativeRateOracle public immutable source;

    /// @notice Morpho AdaptiveCurveIrm bound to `marketId`. Validated at construction
    ///         against `morpho.idToMarketParams(marketId).irm`.
    IAdaptiveCurveIrm public immutable irm;

    /// @notice Morpho Blue core. Read on the view path (`morpho.market(marketId)`) to obtain
    ///         the market's utilization and `lastUpdate`, which `_projectRateAtTarget` uses to
    ///         project the stored IRM target rate forward to the current block. Also used at
    ///         construction for the IRM-binding check.
    IMorphoBlue public immutable morpho;

    /// @notice Morpho Blue market identifier.
    bytes32 public immutable marketId;

    /// @notice Trailing window length in seconds — K in the spec. 24h for v1.
    uint256 public immutable twarWindowSec;

    /// @notice Minimum seconds between distinct ring-buffer slots. Pokes within
    ///         `minSpacingSec` of `observations[head].timestamp` replace the head in
    ///         place; pokes past `minSpacingSec` advance the head to a new slot.
    uint256 public immutable minSpacingSec;

    /// @notice Immutable upper bound on `maxLiveGapSec`. Set to `2 · twarWindowSec` at
    ///         construction; the owner can only tighten the freshness gate, never widen
    ///         it past this cap.
    uint256 public immutable maxLiveGapSecCap;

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

    /// @notice Maximum seconds the left interpolation anchor may sit before the TWAR
    ///         boundary `now − twarWindowSec`. Wider gaps cause `isValid=false`
    ///         instead of interpolation over an unbounded stale span. Admin-tunable
    ///         via `setMaxLiveGapSec`, capped at `maxLiveGapSecCap`.
    uint256 public maxLiveGapSec;

    // ============ Events ============

    event Poked(uint256 timestamp, uint256 rayIndex, uint8 head, uint8 count, bool advanced);
    event MaxLiveGapUpdated(uint256 oldMaxLiveGapSec, uint256 newMaxLiveGapSec);
    /// @notice Emitted when a live source read sits below the running high-water and is
    ///         clamped up before storage. Named to mirror `IndexBaseRateV1.IndexClamped`
    ///         and `RateIndexLib.IndexClamped` so monitoring is symmetric across the stack.
    event IndexClamped(uint256 reported, uint256 floor);

    // ============ Errors ============

    error SourceInvalid();
    error SourceMarketMismatch();
    /// @notice The source's leg (borrow vs supply) does not match this oracle's. Raised in
    ///         both directions: a supply source in `MorphoBaseRateV1`, or a borrow source in
    ///         `MorphoSupplyBaseRateV1`.
    error SourceLegMismatch();
    error IrmInvalid();
    error IrmMismatch();
    error IndexOverflow();
    error ZeroAddress();
    error ZeroMarketId();
    error ZeroInterval();
    error InvalidSpacing();
    error InvalidSeed();
    error TooEarly();
    error MaxLiveGapTooLarge();

    // ============ Constructor ============

    /**
     * @param _source           Cumulative borrow-index source for the Morpho market.
     * @param _morpho           Morpho Blue core. Verifies
     *                          `morpho.idToMarketParams(marketId).irm == _irm` at construction, and
     *                          is stored immutably: `_projectRateAtTarget` reads `morpho.market`
     *                          on every view-path quote.
     * @param _irm              Morpho AdaptiveCurveIrm address. Stored immutably; the
     *                          Morpho-side binding is permanent at the market level.
     * @param _marketId         Morpho market identifier.
     * @param _twarWindowSec    Trailing window in seconds. K in the spec.
     * @param _minSpacingSec    Min seconds between distinct ring-buffer slot advances.
     *                          Must satisfy `_minSpacingSec · (N − 1) ≥ _twarWindowSec`
     *                          so the ring retains a left anchor under minimum-spacing
     *                          pokes.
     * @param _seedTimestamp    Seed observation timestamp. Must satisfy
     *                          `_seedTimestamp ≤ block.timestamp − _twarWindowSec`.
     * @param _seedRayIndex     Seed observation borrow index (RAY). `> 0` and `≤` the
     *                          live source reading at deploy time.
     * @param desc_             Human-readable description.
     */
    constructor(
        ICumulativeRateOracle _source,
        address _morpho,
        IAdaptiveCurveIrm _irm,
        bytes32 _marketId,
        uint256 _twarWindowSec,
        uint256 _minSpacingSec,
        uint64 _seedTimestamp,
        uint192 _seedRayIndex,
        string memory desc_
    ) Ownable(msg.sender) {
        if (address(_source) == address(0)) revert ZeroAddress();
        if (_morpho == address(0)) revert ZeroAddress();
        if (address(_irm) == address(0)) revert ZeroAddress();
        if (_marketId == bytes32(0)) revert ZeroMarketId();
        if (_twarWindowSec == 0) revert ZeroInterval();
        if (_minSpacingSec == 0) revert ZeroInterval();
        // Ring retention: N − 1 minimum-spacing pokes must still span the window, else
        // permissionless pokes can evict every anchor older than the read target.
        if (_minSpacingSec * (N - 1) < _twarWindowSec) revert InvalidSpacing();

        // Verify the supplied IRM is the one Morpho has bound to this market. The
        // binding is immutable on Morpho's side so a one-shot check is sufficient.
        IMorphoBlue.MarketParams memory mp = IMorphoBlue(_morpho).idToMarketParams(_marketId);
        if (mp.irm != address(_irm)) revert IrmMismatch();

        // Cold-start guard: rateAtTarget must be initialized for the market. A zero
        // reading means Morpho has never accrued interest for this id; the model's
        // long-end anchor is undefined in that state.
        int256 rps = _irm.rateAtTarget(_marketId);
        if (rps <= 0) revert IrmInvalid();

        // Source binding: the spot leg's index source must track the same Morpho market as
        // the IRM long-end anchor. `CumulativeIndexBorrowMorpho` exposes its market id; a
        // source scoped to a different market would blend two unrelated rate regimes while
        // still reporting isValid=true. Constructor-only — the binding is immutable.
        if (IMarketScopedSource(address(_source)).marketId() != _marketId) revert SourceMarketMismatch();

        // Leg binding: this oracle takes a BORROW source, its supply subclass takes a supply
        // one. `marketId()` above cannot tell the two adapters apart, and the read-path
        // high-water guard no longer can either now that the supply adapter ratchets (see the
        // `source` docstring). `_requiresSupplyIndexSource()` is `pure` and returns a literal
        // in both this contract and its subclass — it reads no storage and no immutable, which
        // is what makes calling a virtual from a constructor safe here.
        if (_probeSupplyIndexSource(address(_source)) != _requiresSupplyIndexSource()) {
            revert SourceLegMismatch();
        }

        source = _source;
        irm = _irm;
        morpho = IMorphoBlue(_morpho);
        marketId = _marketId;
        twarWindowSec = _twarWindowSec;
        minSpacingSec = _minSpacingSec;
        // Seed at one window; admin can tighten via `setMaxLiveGapSec` but cannot widen
        // past `maxLiveGapSecCap = 2 · twarWindowSec`.
        maxLiveGapSec = _twarWindowSec;
        maxLiveGapSecCap = 2 * _twarWindowSec;
        // Keeper liveness: spacing must not exceed the widest freshness gap the owner can
        // ever configure. Past the cap, `poke()`'s TooEarly gate locks keepers out for
        // longer than any admissible `maxLiveGapSec` tolerates, so reads go invalid on a
        // recurring schedule that neither pokes nor admin action can cure. Everything
        // accepted here is at worst one `setMaxLiveGapSec` call from outage-free.
        // Mirrors `IndexBaseRateV1`.
        if (_minSpacingSec > maxLiveGapSecCap) revert InvalidSpacing();
        _description = desc_;

        // Same rule as `poke()`: commit the source's checkpoint before reading it. The seed
        // observation is a high-water the read path measures rollbacks against, so an
        // uncommitted value here would leave `_realizedSpotCc` failing closed on the first
        // write-down — and neither the poke clamp nor a poke of this ring can cure that, since
        // the clamp ratchets the head UP and the head is what the read guard compares to.
        // Safe to call a virtual here: `source` is assigned above, the override reads nothing
        // else, and this constructor already reads `maxLiveGapSecCap` the same way. A future
        // override MUST NOT read its own subclass state, which is not yet initialized.
        _beforeSourceRead();

        (uint256 idx, bool ok) = _source.getCumulativeIndex();
        if (!ok) revert SourceInvalid();
        // Bounds-check the live read against the packed Observation field width before
        // storing. Practically unreachable given Morpho's IRM bounds (idx grows from
        // ~1e21 and the RAY-scaled index would need to exceed 6.27e57 to overflow),
        // but a silent truncation would corrupt monotonicity invariants on which the
        // poke and interpolation paths depend — cheap defense-in-depth.
        if (idx > type(uint192).max) revert IndexOverflow();

        // Seed validation — mandatory; eliminates a post-deploy dead zone.
        if (block.timestamp < _twarWindowSec) revert InvalidSeed();
        if (_seedTimestamp == 0) revert InvalidSeed();
        // Upper bound: seed must sit at or before the TWAR boundary so it can
        // serve as the left anchor for the first read.
        if (uint256(_seedTimestamp) > block.timestamp - _twarWindowSec) revert InvalidSeed();
        // Lower bound: seed must sit within `twarWindowSec + initial maxLiveGapSec`
        // of `block.timestamp` so the freshness gate doesn't reject the very first
        // read. `maxLiveGapSec` is initialized to `_twarWindowSec`, so the seed must
        // be no more than `2 * _twarWindowSec` old. Without this, the constructor
        // accepts arbitrarily-old seeds that silently break the no-dead-zone promise.
        if (block.timestamp > uint256(_seedTimestamp) + 2 * _twarWindowSec) revert InvalidSeed();
        if (_seedRayIndex == 0) revert InvalidSeed();
        if (uint256(_seedRayIndex) > idx) revert InvalidSeed();

        observations[0] = Observation({ timestamp: _seedTimestamp, rayIndex: _seedRayIndex });
        observations[1] = Observation({ timestamp: uint64(block.timestamp), rayIndex: uint192(idx) });
        head = 1;
        count = 2;
        lastAdvanceTimestamp = uint64(block.timestamp);
    }

    // ============ Leg binding ============

    /// @dev ERC-165 probe for the supply-leg marker. A source that does not implement ERC-165
    ///      answers `false` rather than reverting: it cannot be the supply adapter, which
    ///      always does, and the `marketId()` binding has already established that the source
    ///      is a Morpho index adapter for this market.
    function _probeSupplyIndexSource(address candidate) internal view returns (bool) {
        try IERC165(candidate).supportsInterface(type(IMorphoSupplyIndexSource).interfaceId)
            returns (bool answered)
        {
            return answered;
        } catch {
            return false;
        }
    }

    /// @dev Which leg this oracle's source must be: `false` = borrow (this contract),
    ///      `true` = supply (`MorphoSupplyBaseRateV1`). Constant per contract — `pure`, reads
    ///      no storage and no immutable, which is what makes the constructor's call to it safe
    ///      despite being virtual.
    function _requiresSupplyIndexSource() internal pure virtual returns (bool) {
        return false;
    }

    /// @dev Hook run before this ring reads its source — inside `poke()` after the cadence
    ///      gate, and once in the constructor before the seed observation. No-op here:
    ///      `CumulativeIndexBorrowMorpho` carries no checkpoint, so there is nothing to commit
    ///      ahead of reading it. `MorphoSupplyBaseRateV1` overrides this to poke its ratcheting
    ///      source, which is what makes every value this ring stores a committed checkpoint
    ///      rather than a live reading carrying uncommitted growth.
    ///
    ///      Both call sites matter and for different reasons. In `poke()` an uncommitted value
    ///      would let a later write-down net away growth the ring had already recorded. In the
    ///      constructor it is worse: the seed is the initial high-water, and `_realizedSpotCc`
    ///      fails CLOSED on a live read that falls materially below the head — a state no poke
    ///      of this ring can clear, because the poke clamp ratchets the head up rather than
    ///      down. Without the constructor call that leaves reads dark from the first
    ///      write-down until the index regrows past the seed.
    ///
    ///      A hook rather than an override of `poke()` itself, because `poke()` is
    ///      `nonReentrant`: a subclass calling `super.poke()` would re-enter the guard in the
    ///      same frame and revert.
    ///
    ///      Constructor-safety contract for overriders: this runs before subclass
    ///      initialization, so an override may read the parent's already-assigned immutables
    ///      (`source` in particular) and NOTHING of its own.
    function _beforeSourceRead() internal virtual {}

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

    /// @notice Tightens or relaxes the left-anchor freshness gate. Bounded above by the
    ///         immutable `maxLiveGapSecCap` so a compromised owner cannot widen it to
    ///         disable freshness checks. Takes effect immediately (no timelock) — kept that
    ///         way deliberately so tightening can be used as an emergency fail-closed lever.
    ///         Note tightening is the data-quality-safe direction but NOT availability-safe:
    ///         a very small value (→ 0) makes nearly all reads `isValid=false`, which on the
    ///         settlement feed blocks new buys / early exits (normal-expiry settlement is
    ///         unaffected — it uses the stored `swap.baseRate`). There is no lower bound, and
    ///         because `poke()` only advances a new ring slot once `minSpacingSec` has elapsed,
    ///         any value below `minSpacingSec` invalidates the left anchor on a recurring
    ///         schedule even under a perfectly regular poke cadence. The owner is trusted; the
    ///         worst case is a reversible availability change, never a fabricated rate.
    ///         Widening cannot re-validate reads whose interpolation chord exceeds
    ///         2 · twarWindowSec — the chord-width invariant in `_realizedSpotCc` binds
    ///         independently of this gate.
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
    ///         Any other call reverts `TooEarly()`.
    function poke() external nonReentrant {
        bool advanced = block.timestamp >= uint256(lastAdvanceTimestamp) + minSpacingSec;
        bool sameBlock = uint256(observations[head].timestamp) == block.timestamp;
        if (!advanced && !sameBlock) revert TooEarly();

        // Commit the source's own checkpoint before reading it, where the source has one.
        // Placed after the cadence gate so a `TooEarly` revert costs no external call.
        _beforeSourceRead();

        (uint256 idx, bool ok) = source.getCumulativeIndex();
        if (!ok) revert SourceInvalid();
        // Clamp the stored value up to the running high-water. Morpho's share-ratio source
        // can tick down sub-wei from asymmetric rounding (see CumulativeIndexBorrowMorpho),
        // so reverting on every dip would freeze the ring on a rollback-prone source.
        // Ratcheting keeps the buffer monotone (preserving the interpolation no-underflow
        // invariant and a clean high-water); a *material* live drop is caught on the read
        // path by the `_realizedSpotCc` high-water guard, not masked here. Mirrors
        // `IndexBaseRateV1` (#828).
        uint256 lastIdx = uint256(observations[head].rayIndex);
        if (idx < lastIdx) {
            emit IndexClamped(idx, lastIdx);
            idx = lastIdx;
        }
        // Bounds-check before packing into Observation.rayIndex — same rationale as
        // the constructor's check; silent truncation would corrupt the ring.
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

    function getRateByTenor(uint256 tenorSeconds) external view returns (int256 rate, bool isValid) {
        if (tenorSeconds == 0 || tenorSeconds > MAX_TENOR_SECONDS) return (0, false);
        (uint256 spotCcWad, bool spotOk) = _realizedSpotCc();
        if (!spotOk) return (0, false);
        (uint256 targetCcWad, bool targetOk) = _targetCc();
        if (!targetOk) return (0, false);
        (uint256 shareWad, bool shareOk) = _legShare();
        if (!shareOk) return (0, false);
        uint256 ccBlendWad = _blendAndClamp(_wTenor(tenorSeconds), spotCcWad, targetCcWad);
        (uint256 baseRateWad, bool quoteOk) = _ccToTenorRate(ccBlendWad, tenorSeconds, shareWad);
        if (!quoteOk) return (0, false);
        return (int256(baseRateWad), true);
    }

    function getRates(uint256[] calldata tenorSeconds) external view returns (int256[] memory rates, bool isValid) {
        rates = new int256[](tenorSeconds.length);
        for (uint256 i = 0; i < tenorSeconds.length; i++) {
            if (tenorSeconds[i] == 0 || tenorSeconds[i] > MAX_TENOR_SECONDS) return (rates, false);
        }
        (uint256 spotCcWad, bool spotOk) = _realizedSpotCc();
        if (!spotOk) return (rates, false);
        (uint256 targetCcWad, bool targetOk) = _targetCc();
        if (!targetOk) return (rates, false);
        (uint256 shareWad, bool shareOk) = _legShare();
        if (!shareOk) return (rates, false);
        for (uint256 i = 0; i < tenorSeconds.length; i++) {
            uint256 ccBlendWad = _blendAndClamp(_wTenor(tenorSeconds[i]), spotCcWad, targetCcWad);
            (uint256 baseRateWad, bool quoteOk) = _ccToTenorRate(ccBlendWad, tenorSeconds[i], shareWad);
            if (!quoteOk) return (rates, false);
            rates[i] = int256(baseRateWad);
        }
        return (rates, true);
    }

    /// @notice Advertises that per-tenor quotes are full-tenor compounded-equivalent (bumped) rates —
    ///         `_ccToTenorRate` returns (e^(r·T/YEAR) − 1)·YEAR/T for the CC rate r it represents
    ///         (`ccBlend` on the borrow leg, above it on a partial-share leg). Interim valuations use
    ///         this to accrue the fixed leg on the compounded curve. `virtual` so the un-bumped
    ///         subclass overrides.
    function isCompoundedTenorQuote() external view virtual returns (bool) {
        return true;
    }

    /// @notice The blended, IRM-clamped per-tenor CC rate `ccBlend(T)` — the exact value fed to the
    ///         final compounding transform (`_ccToTenorRate`) inside `getRateByTenor`. Exposed so a
    ///         bound `RawMorphoBaseRateV1` view reads THIS oracle's observation ring instead of
    ///         maintaining its own: the compounded quote is `_ccToTenorRate(ccBlend, T, ·)` and the
    ///         raw quote is `ccBlend`, two transforms of one `ccBlend(T)`, and `_ccToTenorRate` is
    ///         floored at its input, so `compounded ≥ raw` holds at every block. Returns `ok=false`
    ///         on every read failure `getRateByTenor` would, so the raw view fails closed with it;
    ///         the one difference is the compounded quote's exponent cap (`_applyTenorBump`),
    ///         which only binds at multi-year tenors on out-of-spec rates.
    function blendedCcForTenor(uint256 tenorSeconds) external view returns (uint256 ccWad, bool ok) {
        if (tenorSeconds == 0 || tenorSeconds > MAX_TENOR_SECONDS) return (0, false);
        (uint256 spotCcWad, bool spotOk) = _realizedSpotCc();
        if (!spotOk) return (0, false);
        (uint256 targetCcWad, bool targetOk) = _targetCc();
        if (!targetOk) return (0, false);
        (, bool shareOk) = _legShare();
        if (!shareOk) return (0, false);
        return (_blendAndClamp(_wTenor(tenorSeconds), spotCcWad, targetCcWad), true);
    }

    /// @notice Batch `blendedCcForTenor`: derives spot and target ONCE for the whole batch, so the raw
    ///         view's `getRates` costs one ring/IRM read per call rather than one per tenor. Any invalid
    ///         tenor or ring state returns `ok=false`, matching the per-tenor gate.
    function blendedCcForTenors(uint256[] calldata tenorSeconds) external view returns (uint256[] memory ccWad, bool ok) {
        ccWad = new uint256[](tenorSeconds.length);
        for (uint256 i = 0; i < tenorSeconds.length; i++) {
            if (tenorSeconds[i] == 0 || tenorSeconds[i] > MAX_TENOR_SECONDS) return (ccWad, false);
        }
        (uint256 spotCcWad, bool spotOk) = _realizedSpotCc();
        if (!spotOk) return (ccWad, false);
        (uint256 targetCcWad, bool targetOk) = _targetCc();
        if (!targetOk) return (ccWad, false);
        (, bool shareOk) = _legShare();
        if (!shareOk) return (ccWad, false);
        for (uint256 i = 0; i < tenorSeconds.length; i++) {
            ccWad[i] = _blendAndClamp(_wTenor(tenorSeconds[i]), spotCcWad, targetCcWad);
        }
        return (ccWad, true);
    }

    /// @notice This oracle owns its observation ring, so its ring identity is its own address. A bound
    ///         `RawMorphoBaseRateV1` returns this same address, letting `createMarket` prove the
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

    /// @dev Realized CC borrow rate over the trailing window — `spotCc` in the spec.
    ///      Same two-index identity as `IndexBaseRateV1._realizedTwar`:
    ///      `spotCc = ln(liveIdx / historicalIdx) · YEAR / W`.
    function _realizedSpotCc() internal view returns (uint256 spotCcWad, bool ok) {
        (uint256 liveIdx, bool sourceOk) = source.getCumulativeIndex();
        if (!sourceOk) return (0, false);
        // Read-path counterpart of the constructor/poke() uint192 bound: an out-of-spec
        // live reading fails closed instead of overflowing the ratio math below.
        if (liveIdx > type(uint192).max) return (0, false);

        // Reject a material rollback: a live index more than ROLLBACK_TOLERANCE_WAD below
        // the running high-water is a real source decrease (e.g. bad-debt socialization on
        // a rollback-prone source), not the sub-wei rounding drift `poke()` clamps. Pricing
        // the fixed leg off it would diverge from the high-water-clamped settlement index
        // (`RateIndexLib`). `observations[head].rayIndex` is the high-water poke() ratchets
        // up. Mirrors `IndexBaseRateV1` (#879).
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
        // by the high-water guard above, so a `liveIdx` reaching here is at most the sub-wei
        // rounding drift of the Morpho share-ratio source, momentarily below a stored anchor
        // that was itself clamped up; treat it as a non-decrease rather than invalidating.
        // Mirrors `IndexBaseRateV1._realizedTwar`.
        if (liveIdx < uint256(left.rayIndex)) liveIdx = uint256(left.rayIndex);

        if (targetTime - uint256(left.timestamp) > maxLiveGapSec) return (0, false);

        // Right anchor: stored observation if available, else live read as fallback.
        uint256 rightTs;
        uint256 rightRay;
        if (hasRight) {
            rightTs  = uint256(right.timestamp);
            rightRay = uint256(right.rayIndex);
        } else {
            rightTs  = block.timestamp;
            rightRay = liveIdx;
        }

        // Chord-width invariant, both anchor paths. Geometry already bounds the chord at
        // twarWindowSec + maxLiveGapSec (left is gated above; rightTs ≤ now = targetTime +
        // twarWindowSec), so a poke gap can never smear more than that — interpolation
        // error inside the chord is bounded by the source rate's in-gap variation scaled
        // by offset/twarWindowSec, w(T)-weighted and IRM-clamped downstream. Enforcing the
        // deploy-time form (2 · twarWindowSec) keeps that worst chord independent of any
        // later admin widening of maxLiveGapSec; a no-op at the default gap.
        if (rightTs - uint256(left.timestamp) > 2 * twarWindowSec) return (0, false);

        // Geometric (log-space) interpolation at targetTime — exact for a constant-CC-rate
        // source, so the quote is independent of anchor placement (an arithmetic chord sits
        // above the compounding path and biases the TWAR low by O((r·span)²)). Domain and
        // rounding rationale mirror `IndexBaseRateV1._realizedTwar`: anchors ≤ uint192.max
        // (storage width; live fallback via the read-path bound above) keep rightRay·WAD
        // within int256 and lnWad's output inside expWad's dome; span > 0 because
        // left.timestamp ≤ targetTime < rightTs; rightRay ≥ lRay ≥ 1 via the poke/read clamps.
        uint256 span   = rightTs - uint256(left.timestamp);
        uint256 offset = targetTime - uint256(left.timestamp);
        uint256 lRay   = uint256(left.rayIndex);
        int256 lnRatioWad = FixedPointMathLib.lnWad(int256((rightRay * WAD) / lRay));
        if (lnRatioWad > 0) lnRatioWad -= 1;
        int256 expWeighted = FixedPointMathLib.expWad((lnRatioWad * int256(offset)) / int256(span));
        if (expWeighted > int256(WAD)) expWeighted -= 1;
        uint256 historicalIdx = FixedPointMathLib.fullMulDiv(lRay, uint256(expWeighted), WAD);

        // Same clamp rationale as above: rounding drift can leave `liveIdx` a few wei
        // below `historicalIdx` (interpolated from clamped-up anchors). The subsequent
        // `ratioWad < WAD` check is kept as a defensive floor, unreachable post-clamp.
        if (liveIdx < historicalIdx) liveIdx = historicalIdx;
        uint256 ratioWad = (liveIdx * WAD) / historicalIdx;
        if (ratioWad < WAD) return (0, false);

        // spotCc = ln(ratio) · YEAR / W.
        int256 rCc = (FixedPointMathLib.lnWad(int256(ratioWad)) * int256(SECONDS_IN_YEAR))
            / int256(twarWindowSec);
        // Fail closed on an out-of-spec CC magnitude instead of feeding it downstream.
        // Only reachable from an out-of-spec window ratio (a >27% borrow-index jump
        // within W); for real Morpho markets rCc ≲ 8e18 (borrow rate ≤ CURVE_STEEPNESS
        // · MAX_RATE_AT_TARGET ≈ 800% APR), far below MAX_EXP_INPUT_WAD.
        if (rCc > MAX_EXP_INPUT_WAD) return (0, false);
        // ratioWad ≥ WAD post-clamp ⇒ rCc ≥ 0; cast is safe.
        return (uint256(rCc), true);
    }

    /// @dev `targetCc = rateAtTarget · YEAR` — the per-year CC rate of the IRM target,
    ///      where `rateAtTarget` is *projected forward* to the current block (see
    ///      `_projectRateAtTarget`) rather than the raw stored mapping. Morpho only writes the
    ///      stored target when the market accrues; between accruals it omits the movement over
    ///      `now − market.lastUpdate`, while the paired floating-index source already projects
    ///      the same interval. Anchoring on the stale stored value understated the long end and
    ///      the clamp band during idle intervals. No APY conversion happens here: the blend,
    ///      clamp and both subclass quote transforms operate on CC
    ///      rates. Returns `isValid=false` on a zero/negative stored read (uninitialized
    ///      market) or if the projection read fails.
    function _targetCc() internal view virtual returns (uint256 targetCcWad, bool ok) {
        int256 storedRps;
        try irm.rateAtTarget(marketId) returns (int256 rps) {
            if (rps <= 0) return (0, false);
            // Fail closed on an out-of-spec stored rate BEFORE it reaches the projection
            // multiply (`startRps · expWad`), whose input this contract must keep in-domain
            // WITHOUT relying on Morpho's parameter bounds (it is market-agnostic). An
            // unbounded value there could overflow int256 and revert the view instead of
            // returning `(0,false)`; this same bound also keeps the clamp's
            // `targetCc · CURVE_STEEPNESS` multiply and the blend products in-domain.
            // Checked here (not after projection) because a panic inside the
            // projection is NOT absorbed by the try/catch above (it only covers the external
            // call and return decoding), and because `_projectRateAtTarget` returns the stored
            // rate unchanged when `elapsed == 0` — so an unbounded input must be rejected up
            // front on every path. Real Morpho `rateAtTarget` is ≤ MAX_RATE_AT_TARGET = 2e18/YEAR,
            // an order of magnitude below this bound, so it never rejects well-formed data.
            if (uint256(rps) > uint256(MAX_EXP_INPUT_WAD) / CURVE_STEEPNESS / SECONDS_IN_YEAR) {
                return (0, false);
            }
            storedRps = rps;
        } catch {
            return (0, false);
        }

        // Project the stored target forward through the idle interval. `_projectRateAtTarget`
        // reads Morpho market state in its own try/catch and fails closed to `ok=false`, so a
        // reverting/uninitialized market yields `isValid=false` rather than reverting the view.
        // With `storedRps` bounded above, the multiply cannot overflow and the projection
        // output is ≤ MAX_RATE_AT_TARGET (clamp) or the bounded stored value (`elapsed == 0`),
        // so the downstream year-multiply and clamp envelope stay in-domain.
        (int256 projectedRps, bool projOk) = _projectRateAtTarget(storedRps);
        if (!projOk || projectedRps <= 0) return (0, false);

        // rateAtTarget is per-second WAD; per-year CC = rps · YEAR.
        return (uint256(projectedRps) * SECONDS_IN_YEAR, true);
    }

    /// @dev Leg share `k`: the fraction of borrow interest the source index realizes (WAD).
    ///      Consumed only by `_ccToTenorRate`. The borrow index realizes all of it, so this is
    ///      `WAD` and the transform is the plain bump.
    function _legShare() internal view virtual returns (uint256 shareWad, bool ok) {
        return (WAD, true);
    }

    /// @dev Projects Morpho's stored `rateAtTarget` forward to the current block using the
    ///      canonical AdaptiveCurve adaptation law, mirroring `AdaptiveCurveIrm._borrowRate`'s
    ///      `endRateAtTarget`:
    ///
    ///          util     = totalBorrowAssets / totalSupplyAssets        (0 if no supply)
    ///          err      = (util − TARGET) / (util > TARGET ? 1−TARGET : TARGET)   ∈ [−1, 1]
    ///          speed    = ADJUSTMENT_SPEED · err                       (per-second WAD)
    ///          endRate  = clamp(startRate · e^(speed · elapsed), MIN_RATE_AT_TARGET, MAX_RATE_AT_TARGET)
    ///
    ///      Signed `int256 /` truncates toward zero, matching Morpho's `wDivToZero`/`wMulToZero`
    ///      exactly; only the exponential differs — solady `expWad` in place of Morpho's
    ///      `ExpLib.wExp`. Near wExp's range-reduction boundaries the two can differ by ~90 bp of
    ///      the rate (relative), and once Morpho accrues in a block `elapsed == 0` returns Morpho's
    ///      stored wExp result, so the quote can step within one block. Both sides of a pair read
    ///      the same blended rate, so an offsetting position still has to clear the raw-vs-bumped
    ///      spread and fees. The exponent is clamped to `±MAX_EXP_INPUT_WAD` before `expWad`;
    ///      beyond that the `[MIN, MAX]` bound already saturates the result, so clamping the
    ///      input cannot change the output — it only avoids an `expWad` revert on an
    ///      implausibly long idle span (>~2.7yr without accrual). Reads `morpho.market` in a
    ///      try/catch and returns `ok=false` (never reverts) if the market read fails or the
    ///      market is uninitialized (`lastUpdate == 0`). `elapsed == 0` returns the stored rate
    ///      unchanged (market already fresh this block).
    function _projectRateAtTarget(int256 startRps) internal view returns (int256 endRps, bool ok) {
        IMorphoBlue.Market memory m;
        try morpho.market(marketId) returns (IMorphoBlue.Market memory mkt) {
            m = mkt;
        } catch {
            return (0, false);
        }
        // Uninitialized / non-existent market — no basis to project. Mirrors
        // `CumulativeIndexBorrowMorpho.getCumulativeIndex`.
        if (m.lastUpdate == 0) return (0, false);
        // Morpho advances `lastUpdate` to `block.timestamp` on accrual, so it is never in the
        // future; the subtraction cannot underflow.
        uint256 elapsed = block.timestamp - uint256(m.lastUpdate);
        if (elapsed == 0) return (startRps, true);

        // Utilization in WAD. Zero supply ⇒ zero utilization (matches Morpho).
        uint256 utilWad = m.totalSupplyAssets == 0
            ? 0
            : (uint256(m.totalBorrowAssets) * WAD) / uint256(m.totalSupplyAssets);

        // err ∈ [−WAD, WAD]. Normalizer switches at the target so both sides map to a unit band.
        uint256 normFactor = utilWad > TARGET_UTILIZATION_WAD
            ? (WAD - TARGET_UTILIZATION_WAD)
            : TARGET_UTILIZATION_WAD;
        int256 err = ((int256(utilWad) - int256(TARGET_UTILIZATION_WAD)) * int256(WAD)) / int256(normFactor);

        // speed = ADJUSTMENT_SPEED · err (per-second); adaptation exponent = speed · elapsed.
        // LAMBDA_PER_SECOND_WAD is Morpho's ADJUSTMENT_SPEED expressed per second.
        int256 speed = (LAMBDA_PER_SECOND_WAD * err) / int256(WAD);
        int256 linearAdaptation = speed * int256(elapsed);

        // Clamp the exponent into expWad's safe domain (see docstring — output-neutral).
        if (linearAdaptation > MAX_EXP_INPUT_WAD) {
            linearAdaptation = MAX_EXP_INPUT_WAD;
        } else if (linearAdaptation < -MAX_EXP_INPUT_WAD) {
            linearAdaptation = -MAX_EXP_INPUT_WAD;
        }

        // endRate = startRate · e^(linearAdaptation). startRps ≤ MAX_RATE_AT_TARGET (~6.3e10)
        // and expWad(MAX_EXP_INPUT_WAD) ~1.2e57, so the product stays well inside int256.
        int256 projected = (startRps * FixedPointMathLib.expWad(linearAdaptation)) / int256(WAD);

        // Apply Morpho's target-rate bounds — a projection can never leave the IRM's own band.
        if (projected < MIN_RATE_AT_TARGET) {
            projected = MIN_RATE_AT_TARGET;
        } else if (projected > MAX_RATE_AT_TARGET) {
            projected = MAX_RATE_AT_TARGET;
        }
        return (projected, true);
    }

    /// @dev w(T) = (1 − exp(−λT)) / (λT). λ is per-second WAD; T is seconds. λT is
    ///      dimensionless WAD. Limits: w → 1 as T → 0; w → 0 as T → ∞.
    function _wTenor(uint256 tenorSeconds) internal pure returns (uint256 wWad) {
        int256 lambdaT = LAMBDA_PER_SECOND_WAD * int256(tenorSeconds);
        // For tenorSeconds == 0 the caller has already returned isValid=false; we don't
        // need to handle the T → 0 limit here.
        int256 expNeg = FixedPointMathLib.expWad(-lambdaT);
        int256 numerator = int256(WAD) - expNeg;
        // numerator ≥ 0 because expNeg ≤ WAD for lambdaT ≥ 0; lambdaT > 0 here, so the
        // division is safe and yields a non-negative result.
        return uint256((numerator * int256(WAD)) / lambdaT);
    }

    /// @dev Closed-form CC blend + defense-in-depth clamp to Morpho's IRM envelope
    ///      `targetCc · [1/C, C]`. The band is exact in CC space: the AdaptiveCurve bounds
    ///      the per-second borrow *rate* to rateAtTarget·[1/C, C] (the curve multiplier
    ///      f(err) ∈ [1/C, C]), so no convexity correction is needed. `_targetCc` has
    ///      already bounded `targetCcWad` to `MAX_EXP_INPUT_WAD / C`, so the upper-bound
    ///      multiply is in-domain by construction (≤ 8e18 for real Morpho markets, where
    ///      rps ≤ MAX_RATE_AT_TARGET = 2e18/YEAR). The clamp is expected inactive in
    ///      normal operation; load-bearing only for tail-stress / oracle-anomaly safety.
    ///      Off-chain monitoring should diff pre-clamp vs post-clamp to flag activations.
    function _blendAndClamp(uint256 wWad, uint256 spotCcWad, uint256 targetCcWad)
        internal
        pure
        virtual
        returns (uint256)
    {
        uint256 ccBlend = (wWad * spotCcWad + (WAD - wWad) * targetCcWad) / WAD;
        uint256 lowerWad = targetCcWad / CURVE_STEEPNESS;
        uint256 upperWad = targetCcWad * CURVE_STEEPNESS;
        if (ccBlend < lowerWad) ccBlend = lowerWad;
        if (ccBlend > upperWad) ccBlend = upperWad;
        return ccBlend;
    }

    /// @dev Final transform from the blended per-tenor CC rate to the linear rate SwapCore
    ///      charges as `notional · rate · T / YEAR`: the full-tenor growth the index can
    ///      realize from the underlying borrow rate `r = ccWad / k`,
    ///
    ///          k · (e^(r·T/YEAR) − 1) · YEAR / T
    ///
    ///      Borrow debt compounds at most continuously and the index is credited the fraction
    ///      `k` of it, so this bounds every accrual partition of a constant rate. With `k < 1`
    ///      the plain bump of `ccWad` does NOT: one coarse accrual credits `k·taylor3(r·T)`,
    ///      which exceeds `e^(k·r·T) − 1` by convexity. At `k = WAD` (the borrow leg) this is
    ///      `_applyTenorBump` exactly. Both scalings round up, so the quote rounds toward the
    ///      pool. Floored at `ccWad`, the matching raw quote, so rounding cannot invert
    ///      `compounded ≥ raw`. Fails closed on a zero share.
    ///
    ///      Known deviation (`k < 1` only): the accrued-only mark (mint price, burn floor,
    ///      adapter NAV) accrues this quote along the exponential curve through its full-tenor
    ///      growth (`SwapFormulas.calculateCompoundAccruedFixedPayment`), while the index grows
    ///      as `k · (e^(r·t/YEAR) − 1)`. Before maturity that mark's fixed leg therefore exceeds
    ///      realized growth, peaking at about `k·(1 − k)·(r·T/YEAR)² / 8` of notional at
    ///      mid-term and closing to zero at maturity. Fair marks accrue straight-line and are
    ///      unaffected, so a burn sees at most this; settlement is unaffected. Sub-basis-point at ordinary rates, ~28bp at Morpho's
    ///      200%/yr ceiling over 90 days. Matching the curve exactly would need `k` at
    ///      valuation time, which a stored quote does not carry.
    function _ccToTenorRate(uint256 ccWad, uint256 tenorSeconds, uint256 shareWad)
        internal
        pure
        returns (uint256 rateWad, bool ok)
    {
        if (shareWad >= WAD) return _applyTenorBump(ccWad, tenorSeconds);
        if (shareWad == 0) return (0, false);
        (uint256 borrowRateWad, bool bumpOk) =
            _applyTenorBump(FixedPointMathLib.fullMulDivUp(ccWad, WAD, shareWad), tenorSeconds);
        if (!bumpOk) return (0, false);
        // 512-bit: the bumped rate can reach ~1e69 at the exponent cap and tenor 1s.
        rateWad = FixedPointMathLib.fullMulDivUp(borrowRateWad, shareWad, WAD);
        return (rateWad > ccWad ? rateWad : ccWad, true);
    }

    /// @dev Tenor bump: baseRate(T) = (e^(rCc·T/YEAR) − 1) · YEAR / T, where rCc is the
    ///      blended CC rate, floored at rCc itself. Charged linearly by SwapCore as
    ///      `notional·rate·T/YEAR`, this reproduces compound growth `e^(rCc·T/YEAR) − 1` —
    ///      the continuous-compounding upper bound on the index-ratio basis the floating
    ///      leg settles on. `IndexBaseRateV1._applyTenorBump` minus the floor (the Aave
    ///      family retains the unfloored form). Returns `ok=false` when the compounding
    ///      exponent rCc·T/YEAR exceeds `MAX_BUMP_EXPONENT_WAD` — which would otherwise
    ///      hard-revert inside expWad or overflow the post-exp scaling — so the views fail
    ///      closed (isValid=false) instead of reverting.
    function _applyTenorBump(uint256 ccWad, uint256 tenorSeconds) internal pure returns (uint256 bumped, bool ok) {
        // Caller guarantees tenorSeconds ∈ [1, MAX_TENOR_SECONDS]. ccWad > 0 post-clamp
        // (lower bound targetCc/C is strictly positive for rps > 0), so the division below
        // cannot hit zero.
        int256 rCc = int256(ccWad);
        // Bound the tenor BEFORE multiplying so an extreme tenorSeconds fails closed
        // (isValid=false) rather than overflowing the rCc·tenor product. Dividing first
        // keeps the bound overflow-free; any tenor at or below it keeps rCc·tenor ≤
        // MAX_BUMP_EXPONENT_WAD·YEAR, well inside int256.
        uint256 maxTenor = uint256((MAX_BUMP_EXPONENT_WAD * int256(SECONDS_IN_YEAR)) / rCc);
        if (tenorSeconds > maxTenor) return (0, false);
        int256 uWad = (rCc * int256(tenorSeconds)) / int256(SECONDS_IN_YEAR);
        int256 fWad = FixedPointMathLib.expWad(uWad);
        uint256 raw = uint256(((fWad - int256(WAD)) * int256(SECONDS_IN_YEAR)) / int256(tenorSeconds));
        // Floor at the input CC rate. The exact bump satisfies B ≥ rCc (convexity), but the
        // floor-roundings above can shave up to ~YEAR/tenor wei below it at sub-minute
        // tenors, inverting the paired compounded ≥ raw ordering by rounding dust. Clamping
        // up makes the ordering hold by construction; the deviation from the exact
        // exponential identity (see ICompoundedTenorQuote) is bounded by the rounding it
        // corrects and is in the conservative direction for interim valuation.
        return (raw > ccWad ? raw : ccWad, true);
    }

    /// @dev Bracketing lookup around `targetTime`. Linear scan from newest to oldest;
    ///      ring wrap via `(head + N − i) % N`. Identical mechanics to
    ///      `IndexBaseRateV1._findBracket`.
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
            right = obs;
            hasRight = true;
        }
        return (left, false, 0, right, hasRight);
    }
}
