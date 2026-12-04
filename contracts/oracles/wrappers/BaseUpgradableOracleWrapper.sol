// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import "../../interfaces/External.sol";

/**
 * @title BaseUpgradableOracleWrapper
 * @notice Abstract base for thin upgradable indirection wrappers placed between SwapCore
 *         and a concrete oracle implementation.
 *
 *         SwapCore stores oracle addresses immutably at market creation. To allow the
 *         underlying oracle to be replaced (bug, deprecation, vendor change) without
 *         migrating every market, this wrapper is what SwapCore points at. Three
 *         governance levers, in escalating finality:
 *
 *           1. Timelocked downstream pointer update (3 days) — `queueDownstream` then
 *              `activateDownstream`. Mirrors the existing `BaseTimelockedOracle`
 *              `SIGNER_TIMELOCK` pattern.
 *           2. Instant emergency cutoff — `engageEmergencyCutoff` forces every read
 *              to return `isValid = false`, causing SwapCore to revert until cleared
 *              (or locked permanent for retirement).
 *           3. Timelocked upgradability renouncement (3 days) — `queueRenounceUpgradability`
 *              then `activateRenounceUpgradability` permanently disables the pointer
 *              update levers AND the emergency cutoff levers, freezing the wrapper at
 *              its current downstream and cutoff state.
 *
 * @dev `description()` forwards to the active downstream; `decimals()` returns a value
 *      snapshotted at construction and refreshed on each activation. Every
 *      state transition (constructor, queueDownstream, activateDownstream) requires the
 *      downstream to advertise the wrapper's required interface via ERC-165
 *      `supportsInterface` plus `IOracleMetadata`. The queue and activate paths enforce
 *      `decimals()` consistency against the cached value so upgrades cannot silently
 *      shift SwapCore's WAD normalization, and the downstream's actual read view is
 *      re-validated at activation to catch a downstream that bricked between queue and
 *      activate.
 */
abstract contract BaseUpgradableOracleWrapper is Ownable2Step, ERC165, IOracleMetadata {
    // ============ Constants ============

    uint256 public constant DOWNSTREAM_TIMELOCK = 3 days;

    // ============ Storage ============

    /// @notice Currently active downstream oracle. SwapCore reads ultimately resolve here.
    address public downstream;

    /// @notice Queued upgrade target. Becomes active after `pendingDownstreamActivation`.
    address public pendingDownstream;

    /// @notice Unix timestamp at which the queued downstream becomes activatable. 0 = no pending change.
    uint256 public pendingDownstreamActivation;

    /// @notice When true, every read returned by subclasses surfaces `isValid = false`.
    bool public emergencyCutoff;

    /// @notice One-way lock. When set, `releaseEmergencyCutoff` reverts. Used to retire a wrapper.
    bool public cutoffPermanent;

    /// @notice Once true, all upgrade and cutoff levers are permanently disabled. Set via
    ///         the timelocked `queueRenounceUpgradability` → `activateRenounceUpgradability`
    ///         flow. Freezes the wrapper at the current downstream and cutoff state.
    bool public upgradabilityRenounced;

    /// @notice Unix timestamp at which renouncement becomes activatable. 0 = no pending renouncement.
    uint256 public pendingRenouncementActivation;

    /// @notice Downstream `decimals()` snapshotted at construction and refreshed on each
    ///         activation. Candidate downstreams are matched against THIS cached value rather
    ///         than a live call to the current downstream, so a metadata-broken current
    ///         downstream cannot block governance from queueing/activating a healthy
    ///         replacement. The decimals-consistency invariant is preserved: a
    ///         candidate whose decimals differ from this value is always rejected.
    uint8 public cachedDownstreamDecimals;

    // ============ Events ============

    event DownstreamQueued(address indexed newDownstream, uint256 activationTime);
    event DownstreamActivated(address indexed oldDownstream, address indexed newDownstream);
    event DownstreamCancelled(address indexed cancelledDownstream);
    event EmergencyCutoffEngaged();
    event EmergencyCutoffReleased();
    event EmergencyCutoffLockedPermanent();
    event RenounceUpgradabilityQueued(uint256 activationTime);
    event UpgradabilityRenounced();
    event RenounceUpgradabilityCancelled();

    // ============ Errors ============

    error ZeroAddress();
    error ChangeAlreadyPending();
    error NoPendingChange();
    error TimelockNotElapsed(uint256 activationTime);
    error DecimalsMismatch(uint8 expected, uint8 actual);
    error DownstreamUnhealthy();
    error CutoffLocked();
    error CutoffNotEngaged();
    error SameDownstream();
    error Renounced();
    error AlreadyRenounced();
    error InterfaceNotSupported(bytes4 interfaceId);
    error CutoffAlreadyEngaged();
    error RenounceOwnershipDisabled();
    error DownstreamNotPokeable();
    /// @dev A downstream probe (at construction/activation) or forwarded read returned a negative
    ///      rate that the wrapper's numeric-domain profile forbids — e.g. a Cumulative-profile base
    ///      wrapper or a risk-premium wrapper, whose consumers reject negative values outright
    ///      (E512 / E612). Catching the sign at activation keeps a 3-day-timelocked downstream
    ///      swap from wedging every projected-rate consumer of a live market.
    ///      `tenorSeconds` is the probed tenor, or 0 for tenor-less `getRate()` wrappers.
    error NegativeDownstreamRate(uint256 tenorSeconds, int256 rate);

    // ============ Constructor ============

    /**
     * @param _downstream  Initial downstream oracle. Must support ERC-165 introspection
     *                     for `IOracleMetadata` and the wrapper's required read interface
     *                     (see `requiredDownstreamInterface()`).
     * @param _owner       Governance address that controls upgrades and the emergency cutoff.
     */
    constructor(address _downstream, address _owner) Ownable(_owner) {
        // _owner zero-check is enforced by Ownable's constructor before this body executes.
        if (_downstream == address(0)) revert ZeroAddress();
        _requireDownstreamInterface(_downstream);
        downstream = _downstream;
        // Snapshot decimals up front so recovery never depends on the (possibly later
        // broken) current downstream's metadata. A downstream whose metadata is already
        // unreadable at deploy time fails closed here — a wrapper must not be deployed
        // around a metadata-broken oracle.
        cachedDownstreamDecimals = IOracleMetadata(_downstream).decimals();
        // Mirror Ownable's constructor pattern: emit the lifecycle event with the
        // zero-address as the prior value so indexers can subscribe to a single
        // `DownstreamActivated` stream for the complete downstream history.
        emit DownstreamActivated(address(0), _downstream);
    }

    // ============ Metadata (forwarded to downstream) ============

    /// @notice Returns the decimals snapshotted at construction / last activation, so external
    ///         reads (and SwapCore's WAD normalization) never revert if the current downstream's
    ///         metadata breaks. The cache always equals the active downstream's decimals because
    ///         every activation enforces a decimals match.
    function decimals() external view override returns (uint8) {
        return cachedDownstreamDecimals;
    }

    /// @notice Forwards to the active downstream. Wrapper does not snapshot.
    function description() external view override returns (string memory) {
        return IOracleMetadata(downstream).description();
    }

    // ============ Keeper poke (forwarded to downstream) ============

    /// @notice Forwards a permissionless keeper poke to the active downstream oracle.
    /// @dev Pure passthrough: the wrapper advertises `IPokeable` exactly when the active
    ///      downstream does (see `supportsInterface`), and callers probe that live. The
    ///      guard here is the last line of defence for a caller that decided to poke before
    ///      a downstream swap landed: it reverts `DownstreamNotPokeable` (which
    ///      `OraclePokeLib.poke` treats as a completed no-op) rather than letting the
    ///      selector blindly reach an unrelated function on a non-pokeable downstream. Not
    ///      gated by `emergencyCutoff`: a poke only refreshes the downstream's own internal
    ///      state.
    function poke() external {
        if (!_downstreamSupportsPoke()) revert DownstreamNotPokeable();
        IPokeable(downstream).poke();
    }

    /// @dev Bounded-gas low-level staticcall, mirroring `OraclePokeLib.supportsPoke`.
    ///      Any of these is treated as not pokeable (without reverting):
    ///      revert / OOG within the 30k cap, returndata length != 32, non-canonical
    ///      bool encoding, EOA, or any other malformed response. The high-level
    ///      `try/catch` over a typed-return call is not equivalent — Solidity's
    ///      typed-return decoding can revert *outside* the try/catch on certain
    ///      malformed responses, and the high-level call would also forward all
    ///      remaining gas, which the spec caps at 30k.
    function _downstreamSupportsPoke() internal view returns (bool result) {
        address ds = downstream;
        bytes memory data = abi.encodeCall(IERC165.supportsInterface, (type(IPokeable).interfaceId));
        assembly ("memory-safe") {
            let ok := staticcall(
                30000, // ERC-165 spec-recommended gas cap.
                ds,
                add(data, 0x20),
                mload(data),
                0x00,
                0x20
            )
            if and(ok, eq(returndatasize(), 0x20)) {
                // Strict canonical bool: only `1` registers as pokeable.
                result := eq(mload(0x00), 1)
            }
        }
    }

    // ============ Downstream Pointer (3-day timelock) ============

    /**
     * @notice Queue a downstream replacement. Fails fast at queue time on three
     *         distinct grounds: the candidate doesn't advertise the required ERC-165
     *         interface; its `decimals()` doesn't match the cached downstream decimals
     *         (which would silently shift SwapCore's WAD normalization); or its
     *         metadata call reverts.
     */
    function queueDownstream(address newDownstream) external onlyOwner {
        if (upgradabilityRenounced) revert Renounced();
        if (newDownstream == address(0)) revert ZeroAddress();
        if (newDownstream == downstream) revert SameDownstream();
        if (pendingDownstreamActivation != 0) revert ChangeAlreadyPending();

        _requireDownstreamInterface(newDownstream);

        // Compare against the cached decimals (set at construction / last activation) rather
        // than live-calling the current downstream, so a metadata-broken current downstream
        // cannot block queueing a healthy replacement.
        uint8 newDecimals = IOracleMetadata(newDownstream).decimals();
        if (newDecimals != cachedDownstreamDecimals) revert DecimalsMismatch(cachedDownstreamDecimals, newDecimals);

        uint256 activation = block.timestamp + DOWNSTREAM_TIMELOCK;
        pendingDownstream = newDownstream;
        pendingDownstreamActivation = activation;
        emit DownstreamQueued(newDownstream, activation);
    }

    /// @notice Cancel a queued downstream. Instant; mirrors `BaseTimelockedOracle.cancel*` patterns.
    function cancelPendingDownstream() external onlyOwner {
        if (upgradabilityRenounced) revert Renounced();
        if (pendingDownstreamActivation == 0) revert NoPendingChange();
        address cancelled = pendingDownstream;
        delete pendingDownstream;
        delete pendingDownstreamActivation;
        emit DownstreamCancelled(cancelled);
    }

    /**
     * @notice Activate a queued downstream after the timelock has elapsed. Re-validates the
     *         downstream's read view via `_validateDownstreamHealth` (subclass-specific) to
     *         catch a downstream that bricked between queue and activate.
     */
    function activateDownstream() external onlyOwner {
        if (upgradabilityRenounced) revert Renounced();
        uint256 activation = pendingDownstreamActivation;
        if (activation == 0) revert NoPendingChange();
        if (block.timestamp < activation) revert TimelockNotElapsed(activation);

        address newDownstream = pendingDownstream;
        // Re-check ERC-165 conformance, decimals consistency, and the actual read
        // view in case the candidate was upgraded or bricked between queue and activate.
        _requireDownstreamInterface(newDownstream);

        // Compare against the cached decimals, not the (possibly broken) current
        // downstream. Refresh the cache after the swap so it always tracks the active
        // downstream — the match check above means it never actually drifts.
        uint8 newDecimals = IOracleMetadata(newDownstream).decimals();
        if (newDecimals != cachedDownstreamDecimals) revert DecimalsMismatch(cachedDownstreamDecimals, newDecimals);

        _validateDownstreamHealth(newDownstream);

        address oldDownstream = downstream;
        downstream = newDownstream;
        cachedDownstreamDecimals = newDecimals;
        delete pendingDownstream;
        delete pendingDownstreamActivation;
        emit DownstreamActivated(oldDownstream, newDownstream);
    }

    // ============ Emergency Cutoff (instant) ============

    /// @notice Force every read to surface `isValid = false`. Instant by design.
    /// @dev Reverts if cutoff is already engaged so off-chain monitors don't see a
    ///      no-op `EmergencyCutoffEngaged` event.
    ///
    ///      Subclass read functions check `emergencyCutoff` *before* calling the
    ///      downstream and short-circuit to a zeroed invalid response. This makes the
    ///      cutoff a true emergency lever: it produces a stable `(…, false)` regardless
    ///      of downstream state, including a downstream that has started reverting —
    ///      the exact failure mode an operator engages the cutoff to contain.
    ///
    ///      On a SpotRate/SpotCompoundRate reference slot, once the index has been cached
    ///      at timestamp `T`, the cutoff does not block further operations at `T` (they
    ///      reuse the cached index without reading `getRate()`); it takes effect once
    ///      `block.timestamp` advances.
    function engageEmergencyCutoff() external onlyOwner {
        if (upgradabilityRenounced) revert Renounced();
        if (emergencyCutoff) revert CutoffAlreadyEngaged();
        emergencyCutoff = true;
        emit EmergencyCutoffEngaged();
    }

    /// @notice Clear the emergency cutoff. Instant. Reverts if `cutoffPermanent`,
    ///         renounced, or already released (no no-op `EmergencyCutoffReleased`
    ///         events for off-chain monitors).
    function releaseEmergencyCutoff() external onlyOwner {
        if (upgradabilityRenounced) revert Renounced();
        if (cutoffPermanent) revert CutoffLocked();
        if (!emergencyCutoff) revert CutoffNotEngaged();
        emergencyCutoff = false;
        emit EmergencyCutoffReleased();
    }

    /**
     * @notice Lock the emergency cutoff one-way. Effectively retires the wrapper while
     *         keeping SwapCore's revert path live (E606/E610/E611). Requires the cutoff
     *         to already be engaged and not yet locked so retirement is an explicit
     *         two-step action that can't emit duplicate lock events.
     */
    function lockEmergencyCutoffPermanent() external onlyOwner {
        if (upgradabilityRenounced) revert Renounced();
        if (!emergencyCutoff) revert CutoffNotEngaged();
        if (cutoffPermanent) revert CutoffLocked();
        cutoffPermanent = true;
        emit EmergencyCutoffLockedPermanent();
    }

    // ============ Renounce Upgradability (3-day timelock, one-way) ============

    /**
     * @notice Queue permanent renouncement of all upgrade and cutoff levers. After the
     *         3-day timelock and `activateRenounceUpgradability`, the wrapper is frozen at
     *         its current downstream and cutoff state forever. Use this to prove to
     *         depositors that a market's oracle pointer cannot be redirected.
     */
    function queueRenounceUpgradability() external onlyOwner {
        if (upgradabilityRenounced) revert AlreadyRenounced();
        if (pendingRenouncementActivation != 0) revert ChangeAlreadyPending();

        uint256 activation = block.timestamp + DOWNSTREAM_TIMELOCK;
        pendingRenouncementActivation = activation;
        emit RenounceUpgradabilityQueued(activation);
    }

    /// @notice Cancel a queued renouncement. Instant.
    function cancelRenounceUpgradability() external onlyOwner {
        if (upgradabilityRenounced) revert AlreadyRenounced();
        if (pendingRenouncementActivation == 0) revert NoPendingChange();
        delete pendingRenouncementActivation;
        emit RenounceUpgradabilityCancelled();
    }

    /**
     * @notice Activate a queued renouncement after the timelock has elapsed. Sets
     *         `upgradabilityRenounced = true` permanently and clears any pending
     *         downstream change (which can never be activated post-renouncement).
     *         The current `downstream` and `emergencyCutoff` values are now permanent.
     */
    function activateRenounceUpgradability() external onlyOwner {
        if (upgradabilityRenounced) revert AlreadyRenounced();
        uint256 activation = pendingRenouncementActivation;
        if (activation == 0) revert NoPendingChange();
        if (block.timestamp < activation) revert TimelockNotElapsed(activation);

        upgradabilityRenounced = true;
        delete pendingRenouncementActivation;

        // Strand any in-flight downstream change — it can never be activated post-renouncement.
        if (pendingDownstreamActivation != 0) {
            address strandedDownstream = pendingDownstream;
            delete pendingDownstream;
            delete pendingDownstreamActivation;
            emit DownstreamCancelled(strandedDownstream);
        }

        emit UpgradabilityRenounced();
    }

    /**
     * @notice Disabled. OpenZeppelin's `Ownable.renounceOwnership` is a single-tx,
     *         no-timelock path to `owner() == address(0)` — it would instantly orphan
     *         every `onlyOwner` lever (downstream updates, emergency cutoff, the
     *         renouncement flow itself), bypassing the 3-day timelock and leaving
     *         `upgradabilityRenounced` false with no `UpgradabilityRenounced` event.
     *         To permanently freeze the wrapper, use `queueRenounceUpgradability` →
     *         `activateRenounceUpgradability` instead. Ownership remains transferable
     *         via the `Ownable2Step` two-step handshake.
     */
    function renounceOwnership() public pure override {
        revert RenounceOwnershipDisabled();
    }

    // ============ ERC-165 introspection ============

    /// @notice ERC-165 interfaceId of the downstream read interface this wrapper requires.
    ///         Public so indexers and governance UIs can self-discover what a wrapper
    ///         expects from its downstream.
    function requiredDownstreamInterface() external pure returns (bytes4) {
        return _requiredDownstreamInterfaceId();
    }

    /// @inheritdoc IERC165
    function supportsInterface(bytes4 interfaceId)
        public
        view
        virtual
        override(ERC165)
        returns (bool)
    {
        // Passthrough: `IPokeable` is advertised exactly when the active downstream
        // advertises it, so a wrapper never claims a capability its downstream lacks and
        // a timelocked downstream swap changes the answer the moment it activates.
        return interfaceId == type(IOracleMetadata).interfaceId
            || (interfaceId == type(IPokeable).interfaceId && _downstreamSupportsPoke())
            || super.supportsInterface(interfaceId);
    }

    // ============ Internal helpers ============

    /// @dev Reverts unless `candidate` advertises both `IOracleMetadata` (decimals/
    ///      description, used by SwapCore's WAD normalization) and the wrapper's
    ///      minimal SwapCore-facing read interface (e.g. `IRateOracle` /
    ///      `ITenorRateOracle` / `ICumulativeRateOracle`) via ERC-165. Each
    ///      `supportsInterface` call is wrapped in try/catch so a non-ERC-165
    ///      contract surfaces `DownstreamUnhealthy` cleanly.
    ///
    ///      Self-reference is rejected up front: a wrapper advertises both
    ///      `IOracleMetadata` and its read interface, so `address(this)` would
    ///      otherwise pass introspection. Pointing `downstream` at the wrapper
    ///      itself makes `description()` recurse to out-of-gas with no recovery path
    ///      (the read paths short-circuit on `emergencyCutoff` before touching the
    ///      downstream, but `description()` forwards unconditionally). This single
    ///      chokepoint guards every downstream assignment —
    ///      constructor, `queueDownstream`, `activateDownstream`.
    function _requireDownstreamInterface(address candidate) internal view {
        if (candidate == address(this)) revert SameDownstream();
        bytes4 metaId = type(IOracleMetadata).interfaceId;
        bytes4 readId = _requiredDownstreamInterfaceId();
        try IERC165(candidate).supportsInterface(metaId) returns (bool ok) {
            if (!ok) revert InterfaceNotSupported(metaId);
        } catch {
            revert DownstreamUnhealthy();
        }
        try IERC165(candidate).supportsInterface(readId) returns (bool ok) {
            if (!ok) revert InterfaceNotSupported(readId);
        } catch {
            revert DownstreamUnhealthy();
        }
    }

    /// @dev Subclasses return the ERC-165 interfaceId of the read interface they
    ///      require from their downstream (e.g. `type(IRateOracle).interfaceId`).
    function _requiredDownstreamInterfaceId() internal pure virtual returns (bytes4);

    /// @dev Subclasses validate the downstream's read view at activation time. Reverts
    ///      with `DownstreamUnhealthy` if the call reverts or returns `isValid = false`.
    function _validateDownstreamHealth(address newDownstream) internal view virtual;
}
