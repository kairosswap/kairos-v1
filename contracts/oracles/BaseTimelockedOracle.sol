// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import "../interfaces/External.sol";

/**
 * @title BaseTimelockedOracle
 * @notice Abstract base for tenor-bucketed oracles with EIP-712 N-of-M signer verification,
 *         timelocked admin, circuit breakers, and linear tenor interpolation.
 *
 *         Concrete children (FixedRatePricingOracle, RiskRateOracle) supply their own
 *         storage structs, posting logic, and EIP-712 typehash — inheriting ~600 lines
 *         of shared infrastructure from this contract.
 *
 * @dev Rates are stored in WAD format (18 decimals). Tenor interpolation uses linear
 *      interpolation between configured bucket points, with flat extrapolation BELOW the
 *      shortest bucket. Tenors beyond the longest bucket fail closed (`isValid = false`)
 *      rather than extrapolating, so the oracle never quotes a tenor it has no data for.
 */
abstract contract BaseTimelockedOracle is Ownable2Step, EIP712, ERC165, ITenorRateOracle {
    using EnumerableSet for EnumerableSet.AddressSet;

    // ============ Constants & Immutables ============

    uint256 public constant SIGNER_TIMELOCK = 3 days;

    /// @notice Sanity ceiling on the number of tenor buckets. A real rate curve is
    ///         ~15-20 points; this only blocks an absurd misconfiguration that would
    ///         make a full-vector post (every update must resubmit the complete set,
    ///         see `_validateTenorsAndCadence`) or an LP-valuation batch read too
    ///         gas-heavy to land. Sized with generous headroom for the heaviest child
    ///         (`RiskRateOracle` stores two vectors per tenor), so it never constrains
    ///         a legitimate curve. Constant, not a constructor param: the cap guards
    ///         against deploy/governance misconfiguration, so the deployer must not be
    ///         able to choose it.
    uint256 public constant MAX_TENOR_BUCKETS = 64;

    /// @notice Sanity ceiling on an individual tenor bucket (guards the tenor-gap sign
    ///         overflow). Combined with the strict-ascending requirement this bounds every
    ///         adjacent bucket gap to a value representable as a *positive* `int256`, which is what
    ///         `_interpolateFromMemory` needs for its range/offset arithmetic to keep the
    ///         sign it is supposed to have. Without it a gap above `type(int256).max`
    ///         casts negative and turns bounded interpolation into unbounded signed
    ///         extrapolation, so an ordinary in-range query can return a rate far outside
    ///         the immutable `[ABSOLUTE_MIN_RATE, ABSOLUTE_MAX_RATE]` envelope while still
    ///         reporting `isValid == true`. No legitimate curve comes anywhere near this
    ///         ceiling — it only blocks a deploy/governance misconfiguration.
    uint256 public constant MAX_TENOR_SECONDS = uint256(type(int256).max);

    /// @notice Ceiling on how far past `block.timestamp` a post's signature `deadline` may
    ///         sit, enforced in `_verifySignatures`. Posting is permissionless and the
    ///         signatures are the sole authorization, so an unposted signed payload is a
    ///         bearer instrument: without this bound its holder (a stalled-and-replaced
    ///         mempool transaction, a compromised RPC) could withhold a quorum-approved
    ///         curve and land it later against a reference state the signers never priced.
    ///         `maxAgeSec` does not close this — it bounds the data's age, not the holder's
    ///         timing discretion within it. Constant, not a constructor param: the bound
    ///         guards against signer/deploy configuration drift, so the deployer must not
    ///         be able to choose it. Sized with headroom above the poster's ~10-minute
    ///         per-attempt deadline buffer for congestion re-signing and quorum assembly.
    uint256 public constant MAX_DEADLINE_WINDOW_SEC = 1 hours;

    /// @notice Immutable absolute floor for rates (cannot be changed post-deploy)
    int256 public immutable ABSOLUTE_MIN_RATE;

    /// @notice Immutable absolute ceiling for rates (cannot be changed post-deploy)
    int256 public immutable ABSOLUTE_MAX_RATE;

    // ============ Structs ============

    struct PendingSignerChange {
        address signer;
        bool isAddition;
        uint256 activationTime;
    }

    struct PendingThresholdChange {
        uint256 newThreshold;
        uint256 activationTime;
    }

    struct PendingMaxAgeChange {
        uint256 newMaxAgeSec;
        uint256 activationTime;
    }

    struct PendingMaxRateChangeChange {
        uint256 newMaxRateChangeWad;
        uint256 activationTime;
    }

    struct PendingRateBoundsChange {
        int256 newMinRateBoundWad;
        int256 newMaxRateBoundWad;
        uint256 activationTime;
    }

    struct PendingMinUpdateIntervalChange {
        uint256 newMinUpdateIntervalSec;
        uint256 activationTime;
    }

    struct PendingTenorBucketsChange {
        uint256[] newTenorBuckets;
        uint256 activationTime;
    }

    struct PendingRevokePausabilityChange {
        uint256 activationTime;
    }

    // ============ State ============

    /// @notice Sorted array of tenor bucket points (in seconds)
    uint256[] public tenorBuckets;

    /// @notice Human-readable description
    string public description;

    /// @notice Maximum age in seconds before rates are considered stale
    uint256 public maxAgeSec;

    /// @notice Maximum absolute rate change allowed per update (WAD)
    uint256 public maxRateChangeWad;

    /// @notice Absolute upper bound for rates (WAD)
    int256 public maxRateBoundWad;

    /// @notice Absolute lower bound for rates (WAD)
    int256 public minRateBoundWad;

    /// @notice Minimum seconds between rate updates
    uint256 public minUpdateIntervalSec;

    /// @notice Timestamp of last successful post
    uint256 public lastPostTimestamp;

    /// @notice Observed (data) timestamp of the last accepted post. The posting cadence is
    ///         gated on this — not relay (`block.timestamp`) time — so a valid-but-near-stale
    ///         payload posted at the cadence boundary cannot reset the cooldown and lock out
    ///         fresher corrective posts while its stored observation expires.
    uint256 public lastObservedAt;

    /// @notice Highest `observedAt` ever accepted. Unlike `lastObservedAt` and the stored
    ///         `updatedAt`s, no reset clears it, so a signed report can never land twice or
    ///         after a newer one, including straight after a forced bounds activation or a
    ///         tenor bucket change.
    uint256 public highestObservedAt;

    /// @notice Set of authorized signers
    EnumerableSet.AddressSet internal _signers;

    /// @notice Minimum number of valid signatures required
    uint256 public requiredSignatures;

    /// @notice Monotonic post counter — advances once per accepted post. Retained
    ///         for off-chain telemetry/monitoring (indexer, poster logs) and left
    ///         as a public getter for back-compat. It is NOT part of the signed
    ///         EIP-712 digest and provides NO replay protection: binding signatures
    ///         to a confirmation-dependent nonce let a relayer holding two same-nonce
    ///         quorum packets land the stale one and burn the fresher correction (H-02).
    ///         Replay/ordering is now enforced by strictly-increasing signer-attested
    ///         `observedAt` (see `_validateTenorsAndCadence` / `_validateRateVector`).
    uint256 public forecastNonce;

    /// @notice When true, all rate reads return isValid = false
    bool public isPaused;

    /// @notice When true, the oracle can be paused. Once revoked, pausing is permanently disabled.
    bool public isPausable;

    // Pending timelocked changes
    PendingSignerChange public pendingSignerChange;
    PendingThresholdChange public pendingThresholdChange;
    PendingMaxAgeChange public pendingMaxAgeChange;
    PendingMaxRateChangeChange public pendingMaxRateChangeChange;
    PendingRateBoundsChange public pendingRateBoundsChange;
    PendingMinUpdateIntervalChange public pendingMinUpdateIntervalChange;
    PendingTenorBucketsChange internal _pendingTenorBucketsChange;
    PendingRevokePausabilityChange public pendingRevokePausability;

    // ============ Events ============

    event TenorBucketsUpdated(uint256[] newBuckets);
    event SignerAdded(address indexed signer);
    event SignerRemoved(address indexed signer);
    event RequiredSignaturesUpdated(uint256 oldValue, uint256 newValue);
    event SignerChangeQueued(address indexed signer, bool isAddition, uint256 activationTime);
    event SignerChangeCancelled(address indexed signer, bool isAddition);
    event ThresholdChangeQueued(uint256 newThreshold, uint256 activationTime);
    event ThresholdChangeCancelled(uint256 cancelledThreshold);
    event MaxAgeChangeQueued(uint256 newMaxAgeSec, uint256 activationTime);
    event MaxAgeChangeActivated(uint256 oldMaxAgeSec, uint256 newMaxAgeSec);
    event MaxAgeChangeCancelled(uint256 cancelledMaxAgeSec);
    event MaxRateChangeChangeQueued(uint256 newMaxRateChangeWad, uint256 activationTime);
    event MaxRateChangeChangeActivated(uint256 oldMaxRateChangeWad, uint256 newMaxRateChangeWad);
    event MaxRateChangeChangeCancelled(uint256 cancelledMaxRateChangeWad);
    event RateBoundsChangeQueued(int256 newMinRateBoundWad, int256 newMaxRateBoundWad, uint256 activationTime);
    event RateBoundsChangeActivated(int256 oldMinRateBoundWad, int256 oldMaxRateBoundWad, int256 newMinRateBoundWad, int256 newMaxRateBoundWad, bool forced);
    event RateBoundsChangeCancelled(int256 cancelledMinRateBoundWad, int256 cancelledMaxRateBoundWad);
    event StoredRatesReset();
    event MinUpdateIntervalChangeQueued(uint256 newMinUpdateIntervalSec, uint256 activationTime);
    event MinUpdateIntervalChangeActivated(uint256 oldMinUpdateIntervalSec, uint256 newMinUpdateIntervalSec);
    event MinUpdateIntervalChangeCancelled(uint256 cancelledMinUpdateIntervalSec);
    event TenorBucketsChangeQueued(uint256[] newTenorBuckets, uint256 activationTime);
    event TenorBucketsChangeCancelled();
    event Paused();
    event Unpaused();
    event RevokePausabilityQueued(uint256 activationTime);
    event RevokePausabilityCancelled();
    event PausabilityRevoked();

    // ============ Errors ============

    error InvalidMaxAge();
    error InvalidBounds();
    error InvalidMaxRateChange();
    error BoundsExceedAbsoluteLimits();
    error ArrayLengthMismatch();
    error EmptyArray();
    error TenorBucketsNotSorted();
    error TooManyTenorBuckets(uint256 provided, uint256 max);
    error TenorBucketTooLarge(uint256 tenorSeconds, uint256 max);
    error TenorBucketsUnchanged();
    error RateExceedsBounds(uint256 tenorSeconds, int256 rate);
    error RateChangeTooLarge(uint256 tenorSeconds, int256 oldRate, int256 newRate, uint256 delta);
    error ObservationNotNewer(uint256 tenorSeconds, uint256 observedAt, uint256 prevObservedAt);
    error ObservationNotAfterHighest(uint256 observedAt, uint256 highestObservedAt);
    error TenorCountMismatch(uint256 expected, uint256 actual);
    error TenorMismatch(uint256 expected, uint256 actual);
    error UpdateTooFrequent(uint256 lastUpdate, uint256 minInterval);
    error DeadlineExpired();
    error DeadlineTooFar(uint256 deadline, uint256 maxDeadline);
    error InsufficientSignatures(uint256 provided, uint256 required);
    error UnauthorizedSigner(address recovered);
    error DuplicateOrUnsortedSigner(address signer);
    error InvalidSignerAddress();
    error SignerAlreadyAuthorized(address signer);
    error SignerNotAuthorized(address signer);
    error InvalidRequiredSignatures();
    error NoPendingSignerChange();
    error NoPendingThresholdChange();
    error NoPendingMaxAgeChange();
    error NoPendingMaxRateChangeChange();
    error NoPendingRateBoundsChange();
    error NoPendingMinUpdateIntervalChange();
    error NoPendingTenorBucketsChange();
    error NoPendingRevokePausability();
    error ChangeAlreadyPending();
    error TimelockNotElapsed(uint256 activationTime);
    error NoSignersProvided();
    error InvalidMinUpdateInterval();
    error NotPausable();
    error AlreadyPaused();
    error NotPaused();
    error StoredRateOutsideNewBounds(uint256 tenorSeconds, int256 rate, int256 newMinRateBoundWad, int256 newMaxRateBoundWad);
    error ObservedAtInFuture(uint256 observedAt);
    error ObservedAtTooStale(uint256 observedAt);
    error RenounceOwnershipDisabled();

    // ============ Constructor ============

    constructor(
        string memory _description,
        uint256 _maxAgeSec,
        uint256 _maxRateChangeWad,
        int256 _maxRateBoundWad,
        int256 _minRateBoundWad,
        int256 _absoluteMaxRate,
        int256 _absoluteMinRate,
        uint256 _minUpdateIntervalSec,
        uint256[] memory _tenorBuckets,
        address[] memory _initialSigners,
        uint256 _requiredSignatures,
        bool _isPausable,
        string memory _eip712Name,
        string memory _eip712Version
    ) Ownable(msg.sender) EIP712(_eip712Name, _eip712Version) {
        if (_maxAgeSec == 0 || _maxAgeSec > SIGNER_TIMELOCK) revert InvalidMaxAge();
        if (_maxRateChangeWad == 0) revert InvalidMaxRateChange();
        // `minUpdateIntervalSec` must not exceed `maxAgeSec`: otherwise a post can land,
        // go stale after `maxAgeSec`, and still be inside the posting cooldown — leaving
        // a forced `isValid=false` window that signers cannot close.
        if (_minUpdateIntervalSec == 0 || _minUpdateIntervalSec > _maxAgeSec) {
            revert InvalidMinUpdateInterval();
        }
        if (_maxRateBoundWad <= _minRateBoundWad) revert InvalidBounds();
        if (_absoluteMaxRate <= _absoluteMinRate) revert InvalidBounds();
        if (_minRateBoundWad < _absoluteMinRate || _maxRateBoundWad > _absoluteMaxRate) {
            revert BoundsExceedAbsoluteLimits();
        }
        _validateTenorBuckets(_tenorBuckets);
        if (_initialSigners.length == 0) revert NoSignersProvided();
        if (_requiredSignatures == 0 || _requiredSignatures > _initialSigners.length) {
            revert InvalidRequiredSignatures();
        }

        ABSOLUTE_MIN_RATE = _absoluteMinRate;
        ABSOLUTE_MAX_RATE = _absoluteMaxRate;

        description = _description;
        maxAgeSec = _maxAgeSec;
        maxRateChangeWad = _maxRateChangeWad;
        maxRateBoundWad = _maxRateBoundWad;
        minRateBoundWad = _minRateBoundWad;
        minUpdateIntervalSec = _minUpdateIntervalSec;
        tenorBuckets = _tenorBuckets;
        requiredSignatures = _requiredSignatures;
        isPausable = _isPausable;

        for (uint256 i = 0; i < _initialSigners.length; i++) {
            if (_initialSigners[i] == address(0)) revert InvalidSignerAddress();
            bool added = _signers.add(_initialSigners[i]);
            if (!added) revert SignerAlreadyAuthorized(_initialSigners[i]);
            emit SignerAdded(_initialSigners[i]);
        }
    }

    // ============ Virtual Hook ============

    /**
     * @notice Returns the stored rate and its update timestamp for a given tenor bucket.
     * @dev Children implement this to read from their own storage (e.g. forecasts, riskRates).
     */
    function _getStoredRate(uint256 tenorSeconds) internal view virtual returns (int256 rate, uint256 updatedAt);

    // ============ ITenorRateOracle ============

    /// @inheritdoc ITenorRateOracle
    function getRateByTenor(uint256 tenorSeconds) external view returns (int256 rate, bool isValid) {
        uint256[] memory tenors = new uint256[](1);
        tenors[0] = tenorSeconds;
        (int256[] memory rates, bool valid) = _getRatesInternal(tenors);
        return (rates[0], valid);
    }

    /// @inheritdoc ITenorRateOracle
    function getRates(uint256[] calldata tenorSeconds) external view returns (int256[] memory rates, bool isValid) {
        return _getRatesInternal(tenorSeconds);
    }

    /// @inheritdoc IOracleMetadata
    function decimals() external pure returns (uint8) {
        return 18;
    }

    // ============ Signature Verification ============

    /**
     * @notice Verifies EIP-712 signatures from N-of-M authorized signers.
     * @param digest The EIP-712 typed data hash
     * @param deadline Timestamp after which signatures are no longer valid. Must lie
     *        within `MAX_DEADLINE_WINDOW_SEC` of the current block, bounding every
     *        payload's total shelf life regardless of what the signer stamped.
     * @param signatures Array of signatures sorted by signer address (ascending)
     */
    function _verifySignatures(bytes32 digest, uint256 deadline, bytes[] calldata signatures) internal {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (deadline > block.timestamp + MAX_DEADLINE_WINDOW_SEC) {
            revert DeadlineTooFar(deadline, block.timestamp + MAX_DEADLINE_WINDOW_SEC);
        }
        if (signatures.length < requiredSignatures) {
            revert InsufficientSignatures(signatures.length, requiredSignatures);
        }

        address lastSigner = address(0);
        for (uint256 i = 0; i < signatures.length; i++) {
            address recovered = ECDSA.recover(digest, signatures[i]);
            if (!_signers.contains(recovered)) revert UnauthorizedSigner(recovered);
            if (recovered <= lastSigner) revert DuplicateOrUnsortedSigner(recovered);
            lastSigner = recovered;
        }

        // Telemetry only — the digest above does NOT bind to this value (H-02).
        // Replay protection is enforced downstream by strictly-increasing `observedAt`.
        forecastNonce++;
    }

    // ============ Core Rate Validation ============

    /**
     * @notice Validates rate constraints (bounds, rate change, interval, tenor matching).
     * @dev Single-rate-vector entry point. Children with multiple rate vectors per
     *      post (e.g. `RiskRateOracle` with up/lo premiums) call
     *      `_validateTenorsAndCadence` once and `_validateRateVector` per vector
     *      with side-specific previous-rate accessors.
     */
    function _validateCoreRateConstraints(
        uint256[] calldata tenors,
        int256[] calldata rates,
        uint256 observedAt
    ) internal {
        // Pre-check rate-vector length so existing single-vector callers still see
        // `ArrayLengthMismatch` before tenor-set / cadence errors. Multi-vector
        // children (`RiskRateOracle.postRiskPremiums`) check each vector's length
        // up front in their own bodies before invoking the helpers below.
        if (rates.length != tenors.length) revert ArrayLengthMismatch();
        _validateTenorsAndCadence(tenors, observedAt);
        _validateRateVector(tenors, rates, _defaultPrevRate, observedAt);
    }

    /**
     * @notice Empty / cadence / tenor-set checks. Mutates `lastPostTimestamp` and
     *         `lastObservedAt`; the cadence cooldown is gated on `observedAt`.
     * @dev Must be called exactly once per post even when multiple rate vectors
     *      are validated, otherwise the cadence check fails on the second call.
     * @param observedAt Signer-attested observation time of this post. The cadence is
     *        measured against the previous post's observation time, not relay time, so a
     *        near-stale payload cannot reset the cooldown against fresher corrective posts.
     */
    function _validateTenorsAndCadence(uint256[] calldata tenors, uint256 observedAt) internal {
        uint256 len = tenors.length;
        if (len == 0) revert EmptyArray();

        // Gate the cooldown on OBSERVATION time, mirroring the observation-time delta gate in
        // `_validateRateVector`. The `observedAt < lastObservedAt + minUpdateIntervalSec` form
        // avoids underflow and cleanly rejects an out-of-order (older) observation with
        // `UpdateTooFrequent` rather than an arithmetic panic.
        if (lastObservedAt > 0 && observedAt < lastObservedAt + minUpdateIntervalSec) {
            revert UpdateTooFrequent(lastObservedAt, minUpdateIntervalSec);
        }
        // Replay floor that survives every reset. A forced bounds activation or a tenor
        // change zeroes `lastObservedAt` and the stored `updatedAt`s, which switches off the
        // cooldown above and the per-tenor ordering in `_validateRateVector`; without this,
        // any unexpired report signed before the reset could be posted again.
        if (observedAt <= highestObservedAt) revert ObservationNotAfterHighest(observedAt, highestObservedAt);

        if (len != tenorBuckets.length) revert TenorCountMismatch(tenorBuckets.length, len);

        for (uint256 i = 0; i < len; i++) {
            if (tenors[i] != tenorBuckets[i]) revert TenorMismatch(tenorBuckets[i], tenors[i]);
        }

        lastPostTimestamp = block.timestamp;
        lastObservedAt = observedAt;
        highestObservedAt = observedAt;
    }

    /**
     * @notice Per-tenor bounds + rate-change-delta check for one rate vector against
     *         a side-specific previous-rate accessor.
     * @dev `prevRateFn` is an internal function pointer so children with multiple
     *      sides can validate up and lo independently — each side's delta is
     *      compared to its own previous storage, not a shared default.
     * @param observedAt Signer-attested observation time of this post (freshness-bounded
     *        vs `block.timestamp` by `_requireFreshObservation` at the caller). The
     *        rate-change breaker is gated on the OBSERVATION-time gap to the previous post,
     *        not the relay (`block.timestamp`) gap — see the delta check below.
     */
    function _validateRateVector(
        uint256[] calldata tenors,
        int256[] calldata rates,
        function(uint256) internal view returns (int256, uint256) prevRateFn,
        uint256 observedAt
    ) internal view {
        uint256 len = tenors.length;
        if (rates.length != len) revert ArrayLengthMismatch();

        for (uint256 i = 0; i < len; i++) {
            int256 newRate = rates[i];

            if (newRate < minRateBoundWad || newRate > maxRateBoundWad) {
                revert RateExceedsBounds(tenors[i], newRate);
            }

            (int256 prevRate, uint256 prevUpdatedAt) = prevRateFn(tenors[i]);
            if (prevUpdatedAt > 0) {
                // Observations must advance per tenor. Reject a post whose attested
                // observation is not strictly newer than the stored one — that is stale or
                // replayed data, and posting an older `observedAt` must not be a way to
                // duck the rate-change breaker (and it would underflow the gap below).
                if (observedAt <= prevUpdatedAt) {
                    revert ObservationNotNewer(tenors[i], observedAt, prevUpdatedAt);
                }
                // Gate the rate-change breaker on the OBSERVATION-time gap, not the relay
                // (block.timestamp) gap. Otherwise a relayer could stall submission until
                // `block.timestamp - prevUpdatedAt` exceeds maxAgeSec and skip the delta
                // check while still posting a fresh `observedAt`. A genuine
                // gap wider than maxAgeSec between observations still relaxes the breaker,
                // as before — but it is the data gap that matters, not the relay delay.
                if (observedAt - prevUpdatedAt <= maxAgeSec) {
                    uint256 delta = _absDiff(newRate, prevRate);
                    if (delta > maxRateChangeWad) {
                        revert RateChangeTooLarge(tenors[i], prevRate, newRate, delta);
                    }
                }
            }
        }
    }

    /// @dev Concrete forwarder so internal-function-pointer references resolve
    ///      via the abstract `_getStoredRate` virtual dispatch at runtime.
    function _defaultPrevRate(uint256 tenorSeconds) internal view returns (int256, uint256) {
        return _getStoredRate(tenorSeconds);
    }

    // ============ View Functions ============

    function tenorBucketCount() external view returns (uint256) {
        return tenorBuckets.length;
    }

    function getSigners() external view returns (address[] memory) {
        return _signers.values();
    }

    function signerCount() external view returns (uint256) {
        return _signers.length();
    }

    function isSigner(address account) external view returns (bool) {
        return _signers.contains(account);
    }

    function domainSeparator() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    function pendingTenorBucketsChange() external view returns (uint256[] memory newTenorBuckets, uint256 activationTime) {
        return (_pendingTenorBucketsChange.newTenorBuckets, _pendingTenorBucketsChange.activationTime);
    }

    // ============ Pause Functions ============

    function pause() external onlyOwner {
        if (!isPausable) revert NotPausable();
        if (isPaused) revert AlreadyPaused();
        isPaused = true;
        emit Paused();
    }

    function unpause() external onlyOwner {
        if (!isPaused) revert NotPaused();
        isPaused = false;
        emit Unpaused();
    }

    /**
     * @notice Disabled. OpenZeppelin's `Ownable.renounceOwnership` is a
     *         single-tx, no-timelock path to `owner() == address(0)` — renouncing while
     *         `isPaused` is true would leave every rate read permanently
     *         `isValid = false` with no account able to call `unpause()`, and it would
     *         strand any pending timelocked governance change. The contract already
     *         treats removal of emergency controls as a timelocked operation: use
     *         `queueRevokePausability` → `activateRevokePausability` (which clears
     *         `isPaused`) instead. Ownership remains transferable via the
     *         `Ownable2Step` two-step handshake.
     */
    function renounceOwnership() public pure override {
        revert RenounceOwnershipDisabled();
    }

    // ============ Timelocked Revoke Pausability ============

    function queueRevokePausability() external onlyOwner {
        if (!isPausable) revert NotPausable();
        if (pendingRevokePausability.activationTime != 0) revert ChangeAlreadyPending();

        uint256 activation = block.timestamp + SIGNER_TIMELOCK;
        pendingRevokePausability = PendingRevokePausabilityChange({activationTime: activation});
        emit RevokePausabilityQueued(activation);
    }

    function activateRevokePausability() external onlyOwner {
        PendingRevokePausabilityChange memory pending = pendingRevokePausability;
        if (pending.activationTime == 0) revert NoPendingRevokePausability();
        if (block.timestamp < pending.activationTime) revert TimelockNotElapsed(pending.activationTime);

        isPausable = false;
        isPaused = false;
        emit PausabilityRevoked();
        delete pendingRevokePausability;
    }

    function cancelRevokePausability() external onlyOwner {
        if (pendingRevokePausability.activationTime == 0) revert NoPendingRevokePausability();
        emit RevokePausabilityCancelled();
        delete pendingRevokePausability;
    }

    // ============ Timelocked Tenor Buckets ============

    /**
     * @notice Queue a timelocked replacement of the active tenor bucket set.
     *
     * @dev A set element-for-element identical to the active one is rejected with
     *      `TenorBucketsUnchanged`. Activation is a hard reset — it wipes every
     *      stored rate and zeroes `lastObservedAt` — so the next post is treated as a first
     *      post and skips BOTH continuity checks: the `maxRateChangeWad` delta check
     *      (`_validateRateVector` only applies it when the previous `updatedAt` is nonzero)
     *      and the `minUpdateIntervalSec` cadence check (`_validateTenorsAndCadence` only
     *      applies it when `lastObservedAt` is nonzero). Without this guard a no-op update
     *      was a governance-reachable way to clear both checks for the *unchanged* bucket
     *      set, letting the next post move any tenor to any in-bounds value at any cadence.
     *
     *      Gating the queue gates activation. `activateTenorBucketsChange` installs the queued
     *      set verbatim and is — after the constructor — the only writer of `tenorBuckets`;
     *      it requires a pending change, and `ChangeAlreadyPending` permits only one at a
     *      time. So the active set cannot move between a change being queued and that same
     *      change activating, and a set that differs at queue time still differs at
     *      activation. Neither function is `virtual`, so no child can widen this.
     *
     *      Residual caveat (accepted by design). A *genuine* bucket change still resets
     *      forecast history, so the first post for the new set is a fresh initialization that
     *      legitimately skips both continuity checks. That reset is required for correctness
     *      — rates attested under the old geometry are not a valid baseline for the new one,
     *      and leaving them would let a read interpolate an unattested curve — so it cannot be
     *      removed, only kept behind an actual change of the bucket set.
     */
    function setTenorBuckets(uint256[] calldata _tenorBuckets) external onlyOwner {
        _validateTenorBuckets(_tenorBuckets);
        if (_sameAsActiveTenorBuckets(_tenorBuckets)) revert TenorBucketsUnchanged();
        if (_pendingTenorBucketsChange.activationTime != 0) revert ChangeAlreadyPending();

        uint256 activation = block.timestamp + SIGNER_TIMELOCK;
        _pendingTenorBucketsChange.newTenorBuckets = _tenorBuckets;
        _pendingTenorBucketsChange.activationTime = activation;
        emit TenorBucketsChangeQueued(_tenorBuckets, activation);
    }

    /**
     * @notice Install a queued tenor bucket set, clearing all rate history attested under the
     *         previous configuration.
     *
     * @dev The queued set is guaranteed to differ from the active one: `setTenorBuckets`
     *      rejects a no-op with `TenorBucketsUnchanged`, and the active set
     *      cannot move during the timelock window — see the reasoning on `setTenorBuckets`.
     *      No re-check is done here for that reason; the queue-time gate is not a
     *      "queue-time-valid, activation-time-stale" parameter the way `maxAgeSec` and
     *      `minUpdateIntervalSec` are (those two re-validate on activation because a sibling
     *      change *can* land in between).
     *
     *      The reset below makes the next post a first post for the new set — it skips the
     *      `maxRateChangeWad` and `minUpdateIntervalSec` continuity checks, though not the
     *      `highestObservedAt` replay floor. That is inherent
     *      to a genuine bucket change and is the accepted residual documented on
     *      `setTenorBuckets`; what the queue-time gate removes is the ability to reach this
     *      reset *without* changing the bucket set.
     */
    function activateTenorBucketsChange() external onlyOwner {
        PendingTenorBucketsChange storage pending = _pendingTenorBucketsChange;
        if (pending.activationTime == 0) revert NoPendingTenorBucketsChange();
        if (block.timestamp < pending.activationTime) revert TimelockNotElapsed(pending.activationTime);

        // Clear every rate attested under the prior bucket configuration before
        // installing the new set. Without this, any tenor shared between the old and
        // new sets keeps its stored rate + updatedAt, so a read can interpolate an
        // unattested curve over the new configuration (or extrapolate from a lone
        // survivor) instead of failing closed until a fresh full-curve post lands.
        // Resetting *before* reassigning iterates the outgoing buckets, so dropped
        // tenors are wiped too and no orphaned stored rate survives the change.
        _resetStoredRates();
        tenorBuckets = pending.newTenorBuckets;
        // Every bucket in the new set now reads as never-posted (updatedAt == 0), so
        // reads fail closed until fresh rates land. Reset the cadence so signers can
        // post the new set immediately instead of waiting out minUpdateIntervalSec.
        lastPostTimestamp = 0;
        lastObservedAt = 0;
        emit StoredRatesReset();
        emit TenorBucketsUpdated(pending.newTenorBuckets);
        delete _pendingTenorBucketsChange;
    }

    function cancelTenorBucketsChange() external onlyOwner {
        if (_pendingTenorBucketsChange.activationTime == 0) revert NoPendingTenorBucketsChange();
        emit TenorBucketsChangeCancelled();
        delete _pendingTenorBucketsChange;
    }

    // ============ Timelocked Signer Management ============

    /// @dev Membership and threshold changes activate independently, and a threshold cannot be
    ///      queued above the current signer count. Rotating a member in place under a threshold
    ///      of 2 or more therefore passes through an intermediate policy (e.g. 2-of-3 after adding
    ///      the replacement) that accepts signer pairs neither the old nor the target policy would.
    ///      Rotate such policies by deploying a new instance with the full target set and threshold
    ///      and repointing the fronting wrapper(s). In-place add/remove is safe for 1-of-N.
    function queueAddSigner(address signer) external onlyOwner {
        if (signer == address(0)) revert InvalidSignerAddress();
        if (_signers.contains(signer)) revert SignerAlreadyAuthorized(signer);
        if (pendingSignerChange.activationTime != 0) revert ChangeAlreadyPending();

        uint256 activation = block.timestamp + SIGNER_TIMELOCK;
        pendingSignerChange = PendingSignerChange({signer: signer, isAddition: true, activationTime: activation});
        emit SignerChangeQueued(signer, true, activation);
    }

    function queueRemoveSigner(address signer) external onlyOwner {
        if (!_signers.contains(signer)) revert SignerNotAuthorized(signer);
        if (pendingSignerChange.activationTime != 0) revert ChangeAlreadyPending();

        uint256 activation = block.timestamp + SIGNER_TIMELOCK;
        pendingSignerChange = PendingSignerChange({signer: signer, isAddition: false, activationTime: activation});
        emit SignerChangeQueued(signer, false, activation);
    }

    function activateSignerChange() external onlyOwner {
        PendingSignerChange memory pending = pendingSignerChange;
        if (pending.activationTime == 0) revert NoPendingSignerChange();
        if (block.timestamp < pending.activationTime) revert TimelockNotElapsed(pending.activationTime);

        if (pending.isAddition) {
            _signers.add(pending.signer);
            emit SignerAdded(pending.signer);
        } else {
            if (_signers.length() - 1 < requiredSignatures) revert InvalidRequiredSignatures();
            _signers.remove(pending.signer);
            emit SignerRemoved(pending.signer);
        }

        delete pendingSignerChange;
    }

    function cancelSignerChange() external onlyOwner {
        PendingSignerChange memory pending = pendingSignerChange;
        if (pending.activationTime == 0) revert NoPendingSignerChange();
        emit SignerChangeCancelled(pending.signer, pending.isAddition);
        delete pendingSignerChange;
    }

    function queueRequiredSignatures(uint256 newThreshold) external onlyOwner {
        if (newThreshold == 0 || newThreshold > _signers.length()) revert InvalidRequiredSignatures();
        if (pendingThresholdChange.activationTime != 0) revert ChangeAlreadyPending();

        uint256 activation = block.timestamp + SIGNER_TIMELOCK;
        pendingThresholdChange = PendingThresholdChange({newThreshold: newThreshold, activationTime: activation});
        emit ThresholdChangeQueued(newThreshold, activation);
    }

    function activateRequiredSignatures() external onlyOwner {
        PendingThresholdChange memory pending = pendingThresholdChange;
        if (pending.activationTime == 0) revert NoPendingThresholdChange();
        if (block.timestamp < pending.activationTime) revert TimelockNotElapsed(pending.activationTime);
        if (pending.newThreshold == 0 || pending.newThreshold > _signers.length()) revert InvalidRequiredSignatures();

        uint256 oldValue = requiredSignatures;
        requiredSignatures = pending.newThreshold;
        emit RequiredSignaturesUpdated(oldValue, pending.newThreshold);
        delete pendingThresholdChange;
    }

    function cancelRequiredSignatures() external onlyOwner {
        PendingThresholdChange memory pending = pendingThresholdChange;
        if (pending.activationTime == 0) revert NoPendingThresholdChange();
        emit ThresholdChangeCancelled(pending.newThreshold);
        delete pendingThresholdChange;
    }

    // ============ Timelocked Circuit Breaker Management ============

    // --- Max Age ---

    function queueMaxAgeChange(uint256 _maxAgeSec) external onlyOwner {
        if (_maxAgeSec == 0 || _maxAgeSec > SIGNER_TIMELOCK) revert InvalidMaxAge();
        // Keep the `minUpdateIntervalSec <= maxAgeSec` invariant — a
        // shorter `maxAgeSec` must not drop below the posting cooldown. Validate
        // against the lower of the active and pending cooldown so both parameters
        // can be tightened within one timelock window; `activateMaxAgeChange`
        // re-checks against the active value, so the pending cooldown decrease
        // must activate first, and cancelling it cannot yield an invalid config.
        uint256 effectiveMinInterval = minUpdateIntervalSec;
        PendingMinUpdateIntervalChange memory pendingInterval = pendingMinUpdateIntervalChange;
        if (pendingInterval.activationTime != 0 && pendingInterval.newMinUpdateIntervalSec < effectiveMinInterval) {
            effectiveMinInterval = pendingInterval.newMinUpdateIntervalSec;
        }
        if (_maxAgeSec < effectiveMinInterval) revert InvalidMaxAge();
        if (pendingMaxAgeChange.activationTime != 0) revert ChangeAlreadyPending();

        uint256 activation = block.timestamp + SIGNER_TIMELOCK;
        pendingMaxAgeChange = PendingMaxAgeChange({newMaxAgeSec: _maxAgeSec, activationTime: activation});
        emit MaxAgeChangeQueued(_maxAgeSec, activation);
    }

    function activateMaxAgeChange() external onlyOwner {
        PendingMaxAgeChange memory pending = pendingMaxAgeChange;
        if (pending.activationTime == 0) revert NoPendingMaxAgeChange();
        if (block.timestamp < pending.activationTime) revert TimelockNotElapsed(pending.activationTime);
        // Re-check the `minUpdateIntervalSec <= maxAgeSec` invariant:
        // `minUpdateIntervalSec` may have been raised by a separate change activated
        // during this timelock window, so a queue-time-valid value can be stale here.
        if (pending.newMaxAgeSec < minUpdateIntervalSec) revert InvalidMaxAge();

        uint256 oldValue = maxAgeSec;
        maxAgeSec = pending.newMaxAgeSec;
        emit MaxAgeChangeActivated(oldValue, pending.newMaxAgeSec);
        delete pendingMaxAgeChange;
    }

    function cancelMaxAgeChange() external onlyOwner {
        PendingMaxAgeChange memory pending = pendingMaxAgeChange;
        if (pending.activationTime == 0) revert NoPendingMaxAgeChange();
        emit MaxAgeChangeCancelled(pending.newMaxAgeSec);
        delete pendingMaxAgeChange;
    }

    // --- Max Rate Change ---

    function queueMaxRateChangeChange(uint256 _maxRateChangeWad) external onlyOwner {
        if (_maxRateChangeWad == 0) revert InvalidMaxRateChange();
        if (pendingMaxRateChangeChange.activationTime != 0) revert ChangeAlreadyPending();

        uint256 activation = block.timestamp + SIGNER_TIMELOCK;
        pendingMaxRateChangeChange = PendingMaxRateChangeChange({newMaxRateChangeWad: _maxRateChangeWad, activationTime: activation});
        emit MaxRateChangeChangeQueued(_maxRateChangeWad, activation);
    }

    function activateMaxRateChangeChange() external onlyOwner {
        PendingMaxRateChangeChange memory pending = pendingMaxRateChangeChange;
        if (pending.activationTime == 0) revert NoPendingMaxRateChangeChange();
        if (block.timestamp < pending.activationTime) revert TimelockNotElapsed(pending.activationTime);

        uint256 oldValue = maxRateChangeWad;
        maxRateChangeWad = pending.newMaxRateChangeWad;
        emit MaxRateChangeChangeActivated(oldValue, pending.newMaxRateChangeWad);
        delete pendingMaxRateChangeChange;
    }

    function cancelMaxRateChangeChange() external onlyOwner {
        PendingMaxRateChangeChange memory pending = pendingMaxRateChangeChange;
        if (pending.activationTime == 0) revert NoPendingMaxRateChangeChange();
        emit MaxRateChangeChangeCancelled(pending.newMaxRateChangeWad);
        delete pendingMaxRateChangeChange;
    }

    // --- Rate Bounds ---

    function queueRateBoundsChange(int256 _minRateBoundWad, int256 _maxRateBoundWad) external onlyOwner {
        if (_maxRateBoundWad <= _minRateBoundWad) revert InvalidBounds();
        if (_minRateBoundWad < ABSOLUTE_MIN_RATE || _maxRateBoundWad > ABSOLUTE_MAX_RATE) {
            revert BoundsExceedAbsoluteLimits();
        }
        if (pendingRateBoundsChange.activationTime != 0) revert ChangeAlreadyPending();

        uint256 activation = block.timestamp + SIGNER_TIMELOCK;
        pendingRateBoundsChange = PendingRateBoundsChange({
            newMinRateBoundWad: _minRateBoundWad,
            newMaxRateBoundWad: _maxRateBoundWad,
            activationTime: activation
        });
        emit RateBoundsChangeQueued(_minRateBoundWad, _maxRateBoundWad, activation);
    }

    /**
     * @notice Activate a queued rate-bounds change in **strict mode**. Reverts with
     *         `StoredRateOutsideNewBounds` if any currently-stored rate would fall
     *         outside the new window — preventing the post-activation `isValid=false`
     *         window a bounds tightening would otherwise open.
     *
     * @dev    Recommended governance flow ("graceful path"):
     *           1. `queueRateBoundsChange(newMin, newMax)` — 3-day timelock starts.
     *           2. During the timelock window, coordinate with the keeper to post
     *              rates inside the proposed `[newMin, newMax]` window. Posts during
     *              this window are still validated against the *current* (pre-change)
     *              bounds, so any value inside `current ∩ proposed` will land.
     *           3. `activateRateBoundsChange()` — strict mode succeeds because every
     *              stored bucket already complies. Zero `isValid=false` window.
     *
     *         For emergencies where governance must tighten regardless of keeper
     *         posting cadence, use the overload below with `acceptOutOfBoundsForce`.
     */
    function activateRateBoundsChange() external onlyOwner {
        _activateRateBoundsChange(false);
    }

    /**
     * @notice Activate with an explicit acknowledgement of the out-of-bounds case.
     *         When `acceptOutOfBoundsForce == true`, the strict-mode check is
     *         skipped AND `_resetStoredRates()` is invoked — children clear their
     *         stored rate state so the next post is not blocked by the
     *         `maxRateChangeWad` delta check.
     *
     * @dev    Recovery after a forced activation is a **single post** of a fresh
     *         curve inside the new bounds. The cleared `updatedAt` causes
     *         `_validateRateVector` to skip its delta-check (its `prevUpdatedAt > 0`
     *         guard fails), and the reset `lastObservedAt` causes
     *         `_validateTenorsAndCadence` to skip its cooldown check (its
     *         `lastObservedAt > 0` guard fails), so any in-bounds curve lands
     *         without needing a `maxRateChangeWad` increase, a `maxAgeSec`
     *         staleness wait, or a `minUpdateIntervalSec` cadence wait. It must be
     *         observed after `highestObservedAt`, which the reset leaves in place, so
     *         a report signed before activation cannot be replayed as the recovery.
     *
     *         Between activation and the next valid post, reads return
     *         `isValid=false`. Cap that gap by coordinating with the keeper to
     *         post immediately after activation.
     */
    function activateRateBoundsChange(bool acceptOutOfBoundsForce) external onlyOwner {
        _activateRateBoundsChange(acceptOutOfBoundsForce);
    }

    function _activateRateBoundsChange(bool acceptOutOfBoundsForce) internal {
        PendingRateBoundsChange memory pending = pendingRateBoundsChange;
        if (pending.activationTime == 0) revert NoPendingRateBoundsChange();
        if (block.timestamp < pending.activationTime) revert TimelockNotElapsed(pending.activationTime);

        if (!acceptOutOfBoundsForce) {
            (bool ok, uint256 violatingTenor, int256 violatingRate) =
                _allStoredRatesWithinBounds(pending.newMinRateBoundWad, pending.newMaxRateBoundWad);
            if (!ok) {
                revert StoredRateOutsideNewBounds(
                    violatingTenor,
                    violatingRate,
                    pending.newMinRateBoundWad,
                    pending.newMaxRateBoundWad
                );
            }
        }

        int256 oldMin = minRateBoundWad;
        int256 oldMax = maxRateBoundWad;
        minRateBoundWad = pending.newMinRateBoundWad;
        maxRateBoundWad = pending.newMaxRateBoundWad;

        if (acceptOutOfBoundsForce) {
            _resetStoredRates();
            // Also clear the posting cadence. The documented single recovery post
            // must be able to land immediately, but `_validateTenorsAndCadence`
            // would otherwise reject it while
            // `observedAt < lastObservedAt + minUpdateIntervalSec` (the cooldown is
            // gated on observation time, not relay time). Zeroing both (mirrors
            // `activateTenorBucketsChange`) makes the next post a clean "first post"
            // on the delta and the cadence checks alike.
            lastPostTimestamp = 0;
            lastObservedAt = 0;
            emit StoredRatesReset();
        }

        emit RateBoundsChangeActivated(
            oldMin,
            oldMax,
            pending.newMinRateBoundWad,
            pending.newMaxRateBoundWad,
            acceptOutOfBoundsForce
        );
        delete pendingRateBoundsChange;
    }

    /**
     * @notice Hook used by strict-mode bound activation to verify every stored
     *         rate fits inside `[minBound, maxBound]`. Buckets that have never
     *         been posted (`updatedAt == 0`) are skipped — they cannot serve
     *         valid reads and therefore should not block governance.
     *
     * @dev Default implementation walks `tenorBuckets` via `_getStoredRate`.
     *      Children with side-specific rate vectors (e.g. `RiskRateOracle`'s
     *      up + lo) must override to check every side.
     */
    function _allStoredRatesWithinBounds(int256 minBound, int256 maxBound)
        internal
        view
        virtual
        returns (bool ok, uint256 violatingTenor, int256 violatingRate)
    {
        uint256 len = tenorBuckets.length;
        for (uint256 i = 0; i < len; i++) {
            uint256 tenor = tenorBuckets[i];
            (int256 r, uint256 updatedAt) = _getStoredRate(tenor);
            if (updatedAt == 0) continue;
            if (r < minBound || r > maxBound) {
                return (false, tenor, r);
            }
        }
        return (true, 0, 0);
    }

    /**
     * @notice Hook invoked only when a forced bound activation lands. Children
     *         must clear their stored rate state so the next post is accepted as
     *         a "first post" (no `maxRateChangeWad` delta check against an
     *         out-of-bounds prior value).
     *
     * @dev Mandatory — every concrete oracle has stored rate state (it must
     *      implement `_getStoredRate`), and a no-op default would let a forced
     *      activation silently leave out-of-bounds rates in place, breaking the
     *      single-post recovery guarantee documented above.
     */
    function _resetStoredRates() internal virtual;

    function cancelRateBoundsChange() external onlyOwner {
        PendingRateBoundsChange memory pending = pendingRateBoundsChange;
        if (pending.activationTime == 0) revert NoPendingRateBoundsChange();
        emit RateBoundsChangeCancelled(pending.newMinRateBoundWad, pending.newMaxRateBoundWad);
        delete pendingRateBoundsChange;
    }

    // --- Min Update Interval ---

    function queueMinUpdateIntervalChange(uint256 _minUpdateIntervalSec) external onlyOwner {
        // Posting cooldown must stay within `maxAgeSec` so signers can
        // always refresh the oracle before its stored rates go stale. Validate
        // against the higher of the active and pending max age so both parameters
        // can be raised within one timelock window; `activateMinUpdateIntervalChange`
        // re-checks against the active value, so the pending max-age increase must
        // activate first, and cancelling it cannot yield an invalid config.
        uint256 effectiveMaxAge = maxAgeSec;
        PendingMaxAgeChange memory pendingMaxAge = pendingMaxAgeChange;
        if (pendingMaxAge.activationTime != 0 && pendingMaxAge.newMaxAgeSec > effectiveMaxAge) {
            effectiveMaxAge = pendingMaxAge.newMaxAgeSec;
        }
        if (_minUpdateIntervalSec == 0 || _minUpdateIntervalSec > effectiveMaxAge) {
            revert InvalidMinUpdateInterval();
        }
        if (pendingMinUpdateIntervalChange.activationTime != 0) revert ChangeAlreadyPending();

        uint256 activation = block.timestamp + SIGNER_TIMELOCK;
        pendingMinUpdateIntervalChange = PendingMinUpdateIntervalChange({
            newMinUpdateIntervalSec: _minUpdateIntervalSec,
            activationTime: activation
        });
        emit MinUpdateIntervalChangeQueued(_minUpdateIntervalSec, activation);
    }

    function activateMinUpdateIntervalChange() external onlyOwner {
        PendingMinUpdateIntervalChange memory pending = pendingMinUpdateIntervalChange;
        if (pending.activationTime == 0) revert NoPendingMinUpdateIntervalChange();
        if (block.timestamp < pending.activationTime) revert TimelockNotElapsed(pending.activationTime);
        // Re-check the `minUpdateIntervalSec <= maxAgeSec` invariant:
        // `maxAgeSec` may have been lowered by a separate change activated during
        // this timelock window, so a queue-time-valid value can be stale here.
        if (pending.newMinUpdateIntervalSec > maxAgeSec) revert InvalidMinUpdateInterval();

        uint256 oldValue = minUpdateIntervalSec;
        minUpdateIntervalSec = pending.newMinUpdateIntervalSec;
        emit MinUpdateIntervalChangeActivated(oldValue, pending.newMinUpdateIntervalSec);
        delete pendingMinUpdateIntervalChange;
    }

    function cancelMinUpdateIntervalChange() external onlyOwner {
        PendingMinUpdateIntervalChange memory pending = pendingMinUpdateIntervalChange;
        if (pending.activationTime == 0) revert NoPendingMinUpdateIntervalChange();
        emit MinUpdateIntervalChangeCancelled(pending.newMinUpdateIntervalSec);
        delete pendingMinUpdateIntervalChange;
    }

    // ============ ERC-165 ============

    /// @inheritdoc IERC165
    function supportsInterface(bytes4 interfaceId)
        public
        view
        virtual
        override(ERC165)
        returns (bool)
    {
        return interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(ITenorRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }

    // ============ Internal ============

    function _getRatesInternal(uint256[] memory tenorSeconds) internal view returns (int256[] memory rates, bool isValid) {
        return _getRatesInternalWith(tenorSeconds, _defaultPrevRate);
    }

    /// @dev Side-aware variant. Children with multiple rate vectors per tenor
    ///      (e.g. `RiskRateOracle.getLoRates`) call this with their lo accessor;
    ///      the inherited `getRateByTenor` / `getRates` surface uses
    ///      `_defaultPrevRate` and therefore reads through `_getStoredRate`.
    function _getRatesInternalWith(
        uint256[] memory tenorSeconds,
        function(uint256) internal view returns (int256, uint256) rateFn
    ) internal view returns (int256[] memory rates, bool isValid) {
        uint256 bucketLen = tenorBuckets.length;
        uint256 numTenors = tenorSeconds.length;
        rates = new int256[](numTenors);

        if (bucketLen == 0) return (rates, false);

        // Paused oracle always returns invalid
        if (isPaused) return (rates, false);

        // Single staleness check for the entire batch
        uint256 earliestUpdate = _getEarliestUpdateTimestampWith(rateFn);
        if (earliestUpdate == 0 || block.timestamp - earliestUpdate > maxAgeSec) {
            return (rates, false);
        }

        // Load tenor buckets and their rates into memory once. Stored rates that no
        // longer satisfy the currently active bounds (e.g. after a timelocked tightening)
        // invalidate the whole batch — governance bound changes take effect on the next
        // read rather than waiting for staleness or the next post.
        // Linear interpolation between two in-bounds anchors is itself in-bounds, and
        // flat extrapolation returns a stored bucket value verbatim, so checking the
        // stored anchors is sufficient to cover every value `_interpolateFromMemory`
        // can return. That first clause is load-bearing and is upheld on both sides:
        // `_validateTenorBuckets` rejects bucket geometry whose gaps cannot be
        // represented as a positive `int256`, and `_interpolateFromMemory` interpolates
        // on unsigned magnitudes so it cannot step outside its two anchors (guards the tenor-gap sign overflow).
        int256 minBound = minRateBoundWad;
        int256 maxBound = maxRateBoundWad;
        uint256[] memory memBuckets = new uint256[](bucketLen);
        int256[] memory memRates = new int256[](bucketLen);
        for (uint256 i = 0; i < bucketLen; i++) {
            memBuckets[i] = tenorBuckets[i];
            (memRates[i],) = rateFn(memBuckets[i]);
            if (memRates[i] < minBound || memRates[i] > maxBound) {
                return (rates, false);
            }
        }

        // Flat extrapolation beyond the longest bucket would return the last
        // bucket's rate verbatim and still mark it valid — silently quoting a
        // tenor the oracle has no posted data for. Fail closed instead.
        uint256 longestTenor = memBuckets[bucketLen - 1];
        for (uint256 i = 0; i < numTenors; i++) {
            if (tenorSeconds[i] > longestTenor) return (rates, false);
            rates[i] = _interpolateFromMemory(memBuckets, memRates, tenorSeconds[i]);
        }

        return (rates, true);
    }

    function _getEarliestUpdateTimestamp() internal view returns (uint256 earliest) {
        return _getEarliestUpdateTimestampWith(_defaultPrevRate);
    }

    function _getEarliestUpdateTimestampWith(
        function(uint256) internal view returns (int256, uint256) rateFn
    ) internal view returns (uint256 earliest) {
        uint256 len = tenorBuckets.length;
        earliest = type(uint256).max;
        for (uint256 i = 0; i < len; i++) {
            (, uint256 t) = rateFn(tenorBuckets[i]);
            if (t < earliest) earliest = t;
        }
        if (earliest == type(uint256).max) earliest = 0;
    }

    function _absDiff(int256 a, int256 b) internal pure returns (uint256) {
        return a > b ? uint256(a - b) : uint256(b - a);
    }

    /**
     * @notice Shape validation for a candidate tenor bucket set (guards the tenor-gap sign overflow).
     * @dev Shared by the constructor and `setTenorBuckets` so the deploy path and the
     *      timelocked governance path can never diverge. `activateTenorBucketsChange`
     *      installs the queued set verbatim and `setTenorBuckets` is the only writer of
     *      `_pendingTenorBucketsChange.newTenorBuckets`, so gating the queue gates
     *      activation too.
     *
     *      The per-bucket ceiling is what keeps `_interpolateFromMemory` honest: with a
     *      strictly ascending set bounded by `MAX_TENOR_SECONDS`, every adjacent gap — and
     *      therefore every query offset within one — is a positive, `int256`-representable
     *      value, so interpolation can never flip sign and extrapolate past its anchors.
     */
    function _validateTenorBuckets(uint256[] memory _tenorBuckets) internal pure {
        uint256 len = _tenorBuckets.length;
        if (len == 0) revert EmptyArray();
        if (len > MAX_TENOR_BUCKETS) revert TooManyTenorBuckets(len, MAX_TENOR_BUCKETS);
        for (uint256 i = 0; i < len; i++) {
            if (_tenorBuckets[i] > MAX_TENOR_SECONDS) {
                revert TenorBucketTooLarge(_tenorBuckets[i], MAX_TENOR_SECONDS);
            }
            if (i > 0 && _tenorBuckets[i] <= _tenorBuckets[i - 1]) revert TenorBucketsNotSorted();
        }
    }

    /**
     * @notice True when `candidate` is element-for-element identical (including length) to the
     *         currently active `tenorBuckets`.
     * @dev Element-wise rather than a hash comparison. `tenorBuckets` is a storage array, so
     *      hashing it would require copying it into memory first — no cheaper, and it would
     *      hinge on an encoding assumption. The element loop short-circuits on the first
     *      difference, so the accept path (a genuine change) usually costs one length read
     *      plus one element read; only the reject path walks the whole set, and it reverts.
     */
    function _sameAsActiveTenorBuckets(uint256[] calldata candidate) internal view returns (bool) {
        uint256 len = tenorBuckets.length;
        if (candidate.length != len) return false;
        for (uint256 i = 0; i < len; i++) {
            if (candidate[i] != tenorBuckets[i]) return false;
        }
        return true;
    }

    /**
     * @notice Validates a signer-attested observation timestamp at submission time.
     * @dev Rejects a post-dated `observedAt` (which would otherwise extend apparent freshness
     *      beyond the real observation) and any observation already older than `maxAgeSec`
     *      (which would land born-stale). Callers store `observedAt` — not the relay block —
     *      as the data freshness timestamp, so a payload delayed past `maxAgeSec` between
     *      observation and relay cannot masquerade as fresh.
     */
    function _requireFreshObservation(uint256 observedAt) internal view {
        if (observedAt > block.timestamp) revert ObservedAtInFuture(observedAt);
        if (block.timestamp - observedAt > maxAgeSec) revert ObservedAtTooStale(observedAt);
    }

    function _interpolateFromMemory(
        uint256[] memory buckets,
        int256[] memory bucketRates,
        uint256 tenorSeconds
    ) internal pure returns (int256) {
        uint256 len = buckets.length;

        uint256 lowerIdx;
        uint256 upperIdx;
        bool foundLower = false;
        bool foundUpper = false;

        for (uint256 i = 0; i < len; i++) {
            uint256 bucket = buckets[i];
            if (bucket == tenorSeconds) return bucketRates[i];
            if (bucket < tenorSeconds) {
                lowerIdx = i;
                foundLower = true;
            } else if (!foundUpper) {
                upperIdx = i;
                foundUpper = true;
            }
        }

        if (!foundLower) return bucketRates[0];
        if (!foundUpper) return bucketRates[len - 1];

        int256 lowerRate = bucketRates[lowerIdx];
        int256 upperRate = bucketRates[upperIdx];

        // Interpolate on unsigned magnitudes and reapply the sign explicitly (guards the tenor-gap sign overflow).
        // The previous form cast the bucket difference to `int256`, so a gap wider than
        // `type(int256).max` became a negative range and divided a positive offset by it —
        // silently converting interpolation into unbounded extrapolation and letting an
        // ordinary in-range query escape the active rate bounds with `isValid == true`.
        // `_validateTenorBuckets` now rejects that geometry, and this form makes the
        // property structural: `tenorOffset < tenorRange` holds by construction (the
        // caller only reaches here for a tenor strictly between two buckets), so the
        // interpolated step is at most the endpoint gap and the result always lands
        // within `[min(lowerRate, upperRate), max(lowerRate, upperRate)]`.
        uint256 tenorRange = buckets[upperIdx] - buckets[lowerIdx];
        uint256 tenorOffset = tenorSeconds - buckets[lowerIdx];
        uint256 step = Math.mulDiv(_absDiff(upperRate, lowerRate), tenorOffset, tenorRange);

        return upperRate >= lowerRate ? lowerRate + int256(step) : lowerRate - int256(step);
    }
}
