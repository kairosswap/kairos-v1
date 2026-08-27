// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { SwapStore } from "./SwapStore.sol";

/// @dev Minimal probe of a SwapCore-shaped logic module. `admin` is a public immutable
///      on SwapCore, so every well-formed implementation answers this view.
interface ISwapCoreImplProbe {
    function admin() external view returns (address);
}

/**
 * @title SwapStoreGovernor
 * @notice Sole upgrade authority for a SwapStore. Deploys its store in the constructor
 *         (both cross-references are immutable; deployment is atomic, no bind step).
 *         Two governance levers, mirroring `BaseUpgradableOracleWrapper`:
 *
 *           1. Timelocked implementation repoint (3 days) — `queueImplementation` then
 *              `activateImplementation`, cancellable via `cancelPendingImplementation`.
 *           2. Timelocked upgradability renouncement (3 days, one-way) —
 *              `queueRenounceUpgradability` then `activateRenounceUpgradability`
 *              permanently disables the repoint lever, freezing the store at its
 *              current implementation forever (the store's only authority is this
 *              contract, bound immutably on both sides).
 *
 *         Two hardenings bound what a compromised owner key can do with those levers:
 *           - Every matured pending change (implementation, renouncement, ownership
 *             acceptance) expires `ACTIVATION_WINDOW` (14 days) after its eta — a queued
 *             change cannot be parked past the alarm cycle and activated months later;
 *             stale queues must be cancelled and re-queued, restarting the public clock.
 *           - A cancel-only `guardian` (an independent key) can veto any pending change
 *             but can never queue, activate, or renounce. Only the guardian can hand the
 *             role on; it retires automatically when upgradability is renounced.
 *
 *         Ownership is `Ownable2Step` behind Admin's 7-day transfer timelock: this
 *         contract governs the code that custodies all protocol funds, so its ownership
 *         must not be re-homeable faster than Admin itself. `renounceOwnership` is
 *         disabled (as in Admin and the oracle wrappers) — permanent freezing goes
 *         through the timelocked renounce flow so it is always deliberate and evented.
 *
 * @dev Implementation candidates are validated at BOTH queue and activate time
 *      (re-validation catches a candidate bricked between the two):
 *        - must have code (an empty-code implementation would turn every store call
 *          into a silent no-op success);
 *        - must report the SAME `admin()` as the active implementation. `admin` is an
 *          immutable baked into logic bytecode — without this pin, a "routine" logic
 *          upgrade could silently re-home fee/multisig/timelock authority. Rebinding
 *          Admin legitimately requires a new SwapStore deployment (the same doctrine as
 *          the monolithic SwapCore, see SwapCore.sol admin docs).
 */
contract SwapStoreGovernor is Ownable2Step {
    // ============ Constants ============

    uint256 public constant IMPLEMENTATION_TIMELOCK = 3 days;
    uint256 public constant OWNERSHIP_TIMELOCK = 7 days;

    /// @notice How long a matured pending change stays activatable. Each pending —
    ///         implementation, renouncement, ownership acceptance — is valid only in
    ///         `[eta, eta + ACTIVATION_WINDOW]`; past that it is stale and must be
    ///         cancelled and re-queued. Without this bound, a compromised owner could
    ///         queue a change, wait out the alarm cycle, and activate months later.
    uint256 public constant ACTIVATION_WINDOW = 14 days;

    // ============ Immutables ============

    /// @notice The store this governor controls. Deployed by this constructor.
    SwapStore public immutable store;

    // ============ Storage ============

    /// @notice Queued upgrade target. Becomes activatable after `pendingImplementationActivation`.
    address public pendingImplementation;

    /// @notice Unix timestamp at which the queued implementation becomes activatable. 0 = none pending.
    uint256 public pendingImplementationActivation;

    /// @notice Once true, the repoint lever is permanently disabled. Set via the
    ///         timelocked `queueRenounceUpgradability` → `activateRenounceUpgradability` flow.
    bool public upgradabilityRenounced;

    /// @notice Unix timestamp at which renouncement becomes activatable. 0 = no pending renouncement.
    uint256 public pendingRenouncementActivation;

    /// @notice Ownership-transfer timelock state (Admin.sol pattern). 0 = no pending transfer.
    uint256 public pendingOwnerActivationTime;

    /// @notice Monotonic logic generation: 1 = launch implementation, +1 per activated
    ///         upgrade. The implementation ADDRESS (ERC-1967 slot / `Upgraded` events) is
    ///         the precise identifier; this counter is the human/tooling-legible one.
    ///         Complements the per-release `CORE_VERSION()` convention (docs/UPGRADE_SAFETY.md).
    uint256 public implementationGeneration;

    /// @notice Cancel-only veto over every pending change (implementation, renouncement,
    ///         ownership transfer). Can never queue, activate, or renounce. Only the
    ///         guardian itself can hand the role on — the owner can never change or
    ///         remove it, so an owner-key compromise cannot delete the veto before
    ///         queueing. Zeroed permanently when upgradability is renounced.
    address public guardian;

    // ============ Events ============

    event ImplementationQueued(address indexed newImplementation, uint256 activationTime);
    event ImplementationActivated(
        address indexed oldImplementation,
        address indexed newImplementation,
        uint256 generation
    );
    event ImplementationCancelled(address indexed cancelledImplementation);
    event RenounceUpgradabilityQueued(uint256 activationTime);
    event RenounceUpgradabilityCancelled();
    event UpgradabilityRenounced();
    event OwnershipTransferQueued(address indexed newOwner, uint256 activationTime);
    event OwnershipTransferCancelled();
    event GuardianTransferred(address indexed oldGuardian, address indexed newGuardian);
    event GuardianRetired();

    // ============ Errors ============

    error ZeroAddress();
    error ChangeAlreadyPending();
    error NoPendingChange();
    error TimelockNotElapsed(uint256 activationTime);
    error SameImplementation();
    error Renounced();
    error AlreadyRenounced();
    error RenounceOwnershipDisabled();
    /// @dev Candidate has no code, or its `admin()` probe reverted / returned zero.
    error ImplementationUnhealthy();
    /// @dev Candidate's `admin()` differs from the active implementation's — see the
    ///      admin-pinning rationale in the contract docs.
    error AdminMismatch(address expected, address actual);
    error NoPendingTransfer();
    /// @dev The pending change matured but its activation window has closed; cancel and re-queue.
    error ActivationWindowExpired(uint256 windowEnd);
    error NotOwnerOrGuardian();
    error NotGuardian();

    // ============ Modifiers ============

    /// @dev Cancel paths only: the guardian may stop any pending change but start nothing.
    modifier onlyOwnerOrGuardian() {
        if (msg.sender != owner() && msg.sender != guardian) revert NotOwnerOrGuardian();
        _;
    }

    // ============ Constructor ============

    /// @param initialImplementation First SwapCore logic module (validated; no timelock —
    ///        matches the wrapper precedent of constructor-set initial state).
    /// @param owner_ Governance owner: the protocol multisig on live networks.
    /// @param guardian_ Cancel-only veto holder. Required non-zero: a deployment without
    ///        an independent veto must be an explicit choice (pass the owner address),
    ///        never an accidental zero.
    constructor(address initialImplementation, address owner_, address guardian_) Ownable(owner_) {
        if (guardian_ == address(0)) revert ZeroAddress();
        guardian = guardian_;
        emit GuardianTransferred(address(0), guardian_);
        _requireHealthyImplementation(initialImplementation);
        store = new SwapStore(initialImplementation, address(this));
        implementationGeneration = 1;
        emit ImplementationActivated(address(0), initialImplementation, 1);
    }

    // ============ Implementation Pointer (3-day timelock) ============

    /**
     * @notice Queue an implementation replacement. Fails fast at queue time if the
     *         candidate has no code, probes unhealthy, or would re-home the Admin binding.
     */
    function queueImplementation(address newImplementation) external onlyOwner {
        if (upgradabilityRenounced) revert Renounced();
        if (newImplementation == address(0)) revert ZeroAddress();
        if (newImplementation == store.kairosImplementation()) revert SameImplementation();
        // Pointing the store at itself would make every call an infinite delegatecall loop.
        if (newImplementation == address(store)) revert SameImplementation();
        if (pendingImplementationActivation != 0) revert ChangeAlreadyPending();

        _requireHealthyImplementation(newImplementation);
        _requireSameAdmin(newImplementation);

        uint256 activation = block.timestamp + IMPLEMENTATION_TIMELOCK;
        pendingImplementation = newImplementation;
        pendingImplementationActivation = activation;
        emit ImplementationQueued(newImplementation, activation);
    }

    /// @notice Cancel a queued implementation. Instant. Guardian-callable: the veto over
    ///         a compromised owner's queue.
    function cancelPendingImplementation() external onlyOwnerOrGuardian {
        if (upgradabilityRenounced) revert Renounced();
        if (pendingImplementationActivation == 0) revert NoPendingChange();
        address cancelled = pendingImplementation;
        delete pendingImplementation;
        delete pendingImplementationActivation;
        emit ImplementationCancelled(cancelled);
    }

    /**
     * @notice Activate a queued implementation after the timelock has elapsed.
     *         Re-validates the candidate (health + admin pin) to catch one that bricked
     *         or was redeployed between queue and activate.
     */
    function activateImplementation() external onlyOwner {
        if (upgradabilityRenounced) revert Renounced();
        uint256 activation = pendingImplementationActivation;
        if (activation == 0) revert NoPendingChange();
        if (block.timestamp < activation) revert TimelockNotElapsed(activation);
        if (block.timestamp > activation + ACTIVATION_WINDOW) {
            revert ActivationWindowExpired(activation + ACTIVATION_WINDOW);
        }

        address newImplementation = pendingImplementation;
        _requireHealthyImplementation(newImplementation);
        _requireSameAdmin(newImplementation);

        address oldImplementation = store.kairosImplementation();
        store.kairosUpgradeTo(newImplementation);
        delete pendingImplementation;
        delete pendingImplementationActivation;
        uint256 generation = ++implementationGeneration;
        emit ImplementationActivated(oldImplementation, newImplementation, generation);
    }

    // ============ Renounce Upgradability (3-day timelock, one-way) ============

    /**
     * @notice Queue permanent renouncement of the repoint lever. After the 3-day
     *         timelock and `activateRenounceUpgradability`, the store is frozen at its
     *         current implementation forever. Use this to return the protocol to full
     *         immutability once it has matured.
     */
    function queueRenounceUpgradability() external onlyOwner {
        if (upgradabilityRenounced) revert AlreadyRenounced();
        if (pendingRenouncementActivation != 0) revert ChangeAlreadyPending();

        uint256 activation = block.timestamp + IMPLEMENTATION_TIMELOCK;
        pendingRenouncementActivation = activation;
        emit RenounceUpgradabilityQueued(activation);
    }

    /// @notice Cancel a queued renouncement. Instant. Guardian-callable.
    function cancelRenounceUpgradability() external onlyOwnerOrGuardian {
        if (upgradabilityRenounced) revert AlreadyRenounced();
        if (pendingRenouncementActivation == 0) revert NoPendingChange();
        delete pendingRenouncementActivation;
        emit RenounceUpgradabilityCancelled();
    }

    /**
     * @notice Activate a queued renouncement after the timelock has elapsed. Sets
     *         `upgradabilityRenounced = true` permanently and strands any pending
     *         implementation change (which can never be activated post-renouncement).
     */
    function activateRenounceUpgradability() external onlyOwner {
        if (upgradabilityRenounced) revert AlreadyRenounced();
        uint256 activation = pendingRenouncementActivation;
        if (activation == 0) revert NoPendingChange();
        if (block.timestamp < activation) revert TimelockNotElapsed(activation);
        if (block.timestamp > activation + ACTIVATION_WINDOW) {
            revert ActivationWindowExpired(activation + ACTIVATION_WINDOW);
        }

        upgradabilityRenounced = true;
        delete pendingRenouncementActivation;

        // Strand any in-flight implementation change — it can never be activated post-renouncement.
        if (pendingImplementationActivation != 0) {
            address stranded = pendingImplementation;
            delete pendingImplementation;
            delete pendingImplementationActivation;
            emit ImplementationCancelled(stranded);
        }

        // Retire the guardian: the pointer is frozen, so there is nothing left to veto.
        guardian = address(0);
        emit GuardianRetired();

        emit UpgradabilityRenounced();
    }

    // ============ Ownership (Admin.sol 7-day timelock pattern) ============

    /// @dev Rejects address(0): a zero pending owner can never accept, so queueing it
    ///      only starts a misleading timer. Clearing a pending transfer goes through
    ///      `cancelOwnershipTransfer` (which calls Ownable2Step directly, bypassing this).
    function transferOwnership(address newOwner) public override onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        pendingOwnerActivationTime = block.timestamp + OWNERSHIP_TIMELOCK;
        super.transferOwnership(newOwner);
        emit OwnershipTransferQueued(newOwner, pendingOwnerActivationTime);
    }

    function acceptOwnership() public override {
        uint256 activation = pendingOwnerActivationTime;
        if (activation == 0) revert NoPendingTransfer();
        if (block.timestamp < activation) revert TimelockNotElapsed(activation);
        if (block.timestamp > activation + ACTIVATION_WINDOW) {
            revert ActivationWindowExpired(activation + ACTIVATION_WINDOW);
        }
        pendingOwnerActivationTime = 0;
        super.acceptOwnership();
    }

    /// @notice Cancel a queued ownership transfer. Guardian-callable.
    /// @dev A guardian cancel cannot clear Ownable2Step's private `_pendingOwner`
    ///      (its clearing path, `transferOwnership(address(0))`, is onlyOwner), so it
    ///      zeroes only `pendingOwnerActivationTime`. That leaves `pendingOwner()`
    ///      cosmetically stale but INERT: `acceptOwnership` above gates on the
    ///      activation time before ever reaching Ownable2Step, and the owner's next
    ///      `transferOwnership` overwrites `_pendingOwner`.
    function cancelOwnershipTransfer() external onlyOwnerOrGuardian {
        if (pendingOwnerActivationTime == 0) revert NoPendingTransfer();
        pendingOwnerActivationTime = 0;
        if (msg.sender == owner()) {
            super.transferOwnership(address(0));
        }
        emit OwnershipTransferCancelled();
    }

    /**
     * @notice Disabled. `Ownable.renounceOwnership` is a single-tx, no-timelock path to
     *         `owner() == address(0)` — it would instantly orphan the repoint lever and
     *         the renounce flow itself, leaving `upgradabilityRenounced` false with no
     *         `UpgradabilityRenounced` event. To permanently freeze the store, use
     *         `queueRenounceUpgradability` → `activateRenounceUpgradability` instead.
     */
    function renounceOwnership() public pure override {
        revert RenounceOwnershipDisabled();
    }

    // ============ Guardian ============

    /// @notice Hand the guardian role to a new address. Guardian-only — the owner can
    ///         never change or remove the guardian, so an owner-key compromise cannot
    ///         delete the veto before queueing a malicious change. One-step by design:
    ///         a guardian is an active, coordinated party, and abdication to zero is
    ///         not a silent path (the role retires only via renouncement).
    function transferGuardian(address newGuardian) external {
        if (msg.sender != guardian) revert NotGuardian();
        if (upgradabilityRenounced) revert Renounced();
        if (newGuardian == address(0)) revert ZeroAddress();
        emit GuardianTransferred(guardian, newGuardian);
        guardian = newGuardian;
    }

    // ============ Internal ============

    function _requireHealthyImplementation(address candidate) internal view {
        if (candidate == address(0)) revert ZeroAddress();
        if (candidate.code.length == 0) revert ImplementationUnhealthy();
        try ISwapCoreImplProbe(candidate).admin() returns (address adminAddr) {
            if (adminAddr == address(0)) revert ImplementationUnhealthy();
        } catch {
            revert ImplementationUnhealthy();
        }
    }

    function _requireSameAdmin(address candidate) internal view {
        address currentAdmin = ISwapCoreImplProbe(store.kairosImplementation()).admin();
        address candidateAdmin = ISwapCoreImplProbe(candidate).admin();
        if (candidateAdmin != currentAdmin) revert AdminMismatch(currentAdmin, candidateAdmin);
    }
}
