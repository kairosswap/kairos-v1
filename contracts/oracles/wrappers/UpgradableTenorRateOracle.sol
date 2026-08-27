// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import "../../interfaces/External.sol";
import "../../interfaces/Types.sol";
import "./BaseUpgradableOracleWrapper.sol";

/**
 * @title UpgradableTenorRateOracle
 * @notice Upgradable wrapper around an `ITenorRateOracle`. Suitable for SwapCore's
 *         `baseSwapRateOracle` slot, which is read both as `getRateByTenor`
 *         (entry / early-exit) and `getRates` (per-bucket LP MtM in
 *         `Utils.getBaseRateOracleBatch`).
 *
 *         Required downstream interface: `ITenorRateOracle` (= `IOracleMetadata` +
 *         `getRateByTenor` + `getRates`). The downstream must advertise
 *         `ITenorRateOracle` and `IOracleMetadata` via ERC-165 `supportsInterface`;
 *         the wrapper enforces this at construction, queue, and activate.
 */
contract UpgradableTenorRateOracle is BaseUpgradableOracleWrapper, IRateOracle, ITenorRateOracle {
    /// @dev Representative tenor used for risk premium reads via `getRate()` and for
    ///      the downstream health check on the base rate path.
    uint256 public defaultTenorSeconds;

    /// @dev Compounded-quote type, frozen at construction from the initial downstream. The wrapper
    ///      advertises this for its entire life; `_validateDownstreamHealth` check (C) rejects any
    ///      downstream whose quote type differs, so the value a market reads can never change once
    ///      swaps are priced against it — and it never depends on a live (possibly dead) downstream
    ///      read. See `ICompoundedTenorQuote`.
    bool private immutable _isCompoundedQuote;

    /// @dev Base-rate observation-ring identity, frozen at construction from the initial downstream
    ///      (`address(0)` when the downstream advertises none — e.g. a non-ring oracle). The wrapper
    ///      advertises this for its entire life; `_validateDownstreamHealth` check (D) rejects any
    ///      upgrade whose downstream resolves to a different ring, so the shared-ring relationship a
    ///      market pair validated at creation (`Utils.probeOraclesForMarketCreation`, E615) can never
    ///      be broken by a later retarget — and the answer never depends on a live (possibly dead)
    ///      downstream read. See `ISharedRingBaseRate`.
    address private immutable _baseRateRing;

    /// @notice Numeric-domain profile: the `RateConvention` of the markets this wrapper serves,
    ///         declared by the deployer and frozen for the wrapper's life. Consumers of a
    ///         Cumulative market reject negative projected base rates outright
    ///         (`Utils.requireNonNegativeCumulativeRate`, E512), so a Cumulative-profile wrapper
    ///         rejects any negative downstream probe at construction/activation (check (E) in
    ///         `_validateDownstreamHealth`) and invalidates negative forwarded reads at runtime.
    ///         Spot/SpotCompound profiles legitimately permit signed quotes (e.g.
    ///         `FixedRatePricingOracle` downstreams) and are not sign-gated. Immutable so an owner
    ///         cannot re-profile the wrapper to smuggle a signed downstream under a Cumulative
    ///         market.
    Types.RateConvention public immutable rateConvention;

    /// @notice Governance-maintained set of market tenors the downstream MUST serve, beyond the
    ///         default. SwapCore reads each live market's swapTerm (and bucket tenors) through
    ///         this wrapper, so recording them here makes the downstream health check reject any
    ///         candidate that drops or mis-orders a live market term.
    uint256[] public requiredTenors;

    event RequiredTenorsUpdated(uint256[] tenors);

    error InvalidTenor();
    /// @dev Downstream `getRates` returned an array whose length differs from the
    ///      requested tenor list. Positional consumers (`Utils.getBaseRateOracleBatch`)
    ///      rely on `rates[i]` being the rate for `tenors[i]`.
    error BatchLengthMismatch();
    /// @dev A queued downstream advertises a different compounded-quote type than the active one.
    ///      The quote type must stay constant while the wrapper backs live swaps (see check (C) in
    ///      `_validateDownstreamHealth`).
    error CompoundedQuoteMismatch();
    /// @dev A queued downstream resolves to a different base-rate observation ring than the one frozen
    ///      at construction. The ring must stay constant while the wrapper backs live swaps so the
    ///      shared-ring relationship a market pair validated at creation (E615) cannot be broken by a
    ///      retarget (see check (D) in `_validateDownstreamHealth`).
    error RingIdentityMismatch();

    constructor(
        uint256 _defaultTenorSeconds,
        Types.RateConvention _rateConvention,
        address _downstream,
        address _owner
    ) BaseUpgradableOracleWrapper(_downstream, _owner) {
        if (_defaultTenorSeconds == 0) revert InvalidTenor();
        defaultTenorSeconds = _defaultTenorSeconds;
        // Freeze the numeric-domain profile before the health probe so check (E) already
        // binds at construction: a Cumulative-profile wrapper cannot be deployed around a
        // downstream that is currently reporting a negative rate.
        rateConvention = _rateConvention;
        // Freeze the compounded-quote type from the initial downstream. Set before the health probe
        // so check (C) inside `_validateDownstreamHealth` compares the initial downstream against this
        // frozen value (trivially equal at construction) and against it on every later upgrade.
        _isCompoundedQuote = _compoundedFlag(_downstream);
        // Freeze the base-rate ring identity from the initial downstream (see `_baseRateRing`).
        _baseRateRing = _ringOf(_downstream);
        // Enforce the same read/batch-length health invariant at deployment that
        // `activateDownstream` enforces on upgrades. Runs after `defaultTenorSeconds`
        // is set because the probe depends on it.
        _validateDownstreamHealth(_downstream);
    }

    /// @notice Set the required-tenor coverage set, validated against the CURRENT downstream.
    /// @dev Owner-only; frozen once upgradability is renounced. Each tenor must be non-zero, and the
    ///      proposed set must pass the SAME full `_validateDownstreamHealth` invariant enforced on
    ///      every construction/queue/activate — not merely per-tenor single reads, but
    ///      the combined `getRates([default, ...requiredTenors])` batch: right length, isValid=true,
    ///      and positionally consistent with the single reads. Validating only single reads here
    ///      could record a set the live downstream serves individually yet mis-orders or
    ///      whole-batch-invalidates, leaving the wrapper in a state `_validateDownstreamHealth`
    ///      would reject and batch consumers (`Utils.getBaseRateOracleBatch` MtM) could break. The
    ///      set is written first so the health probe reads it; any revert rolls the write back, so a
    ///      rejected set never persists. Duplicates are harmless (redundant checks).
    function setRequiredTenors(uint256[] calldata tenors) external onlyOwner {
        if (upgradabilityRenounced) revert Renounced();
        for (uint256 i = 0; i < tenors.length; i++) {
            if (tenors[i] == 0) revert InvalidTenor();
        }
        requiredTenors = tenors;
        // Full batch-health check over [default + the new required set] against the live downstream.
        _validateDownstreamHealth(downstream);
        emit RequiredTenorsUpdated(tenors);
    }

    /// @notice Count of configured required tenors (read entries via `requiredTenors(i)`).
    function requiredTenorsCount() external view returns (uint256) {
        return requiredTenors.length;
    }

    /// @inheritdoc ITenorRateOracle
    function getRateByTenor(uint256 tenorSeconds)
        external
        view
        override
        returns (int256 rate, bool isValid)
    {
        return _getRateByTenor(tenorSeconds);
    }

    /// @inheritdoc ITenorRateOracle
    /// @dev When the emergency cutoff is engaged, returns a zero-filled array matching
    ///      the requested tenor count with `isValid = false`, without touching the
    ///      downstream — a stable invalid response even if the downstream is reverting.
    function getRates(uint256[] calldata tenorListSeconds)
        external
        view
        override
        returns (int256[] memory rates, bool isValid)
    {
        if (emergencyCutoff) return (new int256[](tenorListSeconds.length), false);
        (rates, isValid) = ITenorRateOracle(downstream).getRates(tenorListSeconds);
        if (rates.length != tenorListSeconds.length) revert BatchLengthMismatch();
        // Cumulative profile: a downstream that turns negative post-activation is invalidated in
        // the exact emergency-cutoff shape (zero-filled, right length, isValid=false) so the
        // negative curve can never be read out, even by a consumer that ignores `isValid`.
        // Invalidate-don't-revert keeps `Utils.tryBaseRateOracle`'s liquidation fallback alive.
        if (isValid && rateConvention == Types.RateConvention.Cumulative) {
            for (uint256 i = 0; i < rates.length; i++) {
                if (rates[i] < 0) return (new int256[](tenorListSeconds.length), false);
            }
        }
    }

    /// @notice The compounded-quote type this wrapper advertises, frozen at construction from the
    ///         initial downstream (see `_isCompoundedQuote`). A downstream upgrade cannot change it —
    ///         `_validateDownstreamHealth` check (C) rejects a candidate whose quote type differs — so
    ///         the answer is stable for the life of any swap this wrapper backs, never depends on a
    ///         live (possibly unhealthy) downstream read, and costs a single non-external read.
    function isCompoundedTenorQuote() external view returns (bool) {
        return _isCompoundedQuote;
    }

    /// @notice The base-rate observation-ring identity this wrapper advertises, frozen at construction
    ///         from the initial downstream (see `_baseRateRing`). A downstream upgrade cannot change it
    ///         — `_validateDownstreamHealth` check (D) rejects a candidate resolving to a different ring
    ///         — so the shared-ring relationship a market pair validated at creation (E615) is stable
    ///         for the life of every swap this wrapper backs, and never depends on a live (possibly
    ///         unhealthy) downstream read. See `ISharedRingBaseRate`.
    function baseRateRing() external view returns (address) {
        return _baseRateRing;
    }

    /// @inheritdoc IRateOracle
    function getRate()
        external
        view
        override
        returns (int256 rate, bool isValid)
    {
        return _getRateByTenor(defaultTenorSeconds);
    }

    /// @dev Shared by `getRateByTenor` and `getRate`. When the emergency cutoff is
    ///      engaged, returns `(0, false)` without touching the downstream. Under a
    ///      Cumulative profile a negative downstream read is invalidated the same way
    ///      (never forwarded, never a revert — see `getRates` for why): consumers see
    ///      the cutoff-identical E611 surface, and `Utils.tryBaseRateOracle` falls back
    ///      to the stored entry rate so liquidation stays live.
    function _getRateByTenor(uint256 tenorSeconds) internal view returns (int256 rate, bool isValid) {
        if (emergencyCutoff) return (0, false);
        (rate, isValid) = ITenorRateOracle(downstream).getRateByTenor(tenorSeconds);
        if (isValid && rate < 0 && rateConvention == Types.RateConvention.Cumulative) {
            return (0, false);
        }
    }

    function _requiredDownstreamInterfaceId() internal pure override returns (bytes4) {
        return type(ITenorRateOracle).interfaceId;
    }

    function _validateDownstreamHealth(address newDownstream) internal view override {
        ITenorRateOracle ds = ITenorRateOracle(newDownstream);
        uint256 n = requiredTenors.length;
        // (E) gate, applied inside (A) and (B): a Cumulative-profile wrapper rejects any negative
        //     probe value. Sign is decimals-invariant, so the raw downstream value is compared
        //     against zero directly. No separate batch scan is needed — (A)/(B) already force every
        //     batch entry positionally equal to its single-tenor read, so a negative batch entry
        //     implies a negative single, which is rejected here. Spot/SpotCompound profiles are
        //     deliberately not gated: their domain legitimately includes negative rates.
        bool cumulative = rateConvention == Types.RateConvention.Cumulative;

        // (A) Coverage + batch health over the tenors that MUST be valid — the default and every
        //     required market term. Each must read valid on the single path (so the downstream is
        //     never activated missing a live market term), AND getRates over them must
        //     return isValid=true, the right length, and each entry equal to its single-tenor read
        //     (positional). Requiring isValid=true on a probe of ONLY known-valid tenors rejects a
        //     downstream whose batch path is broken — e.g. one that always returns isValid=false —
        //     which would otherwise pass and then make wrapper.getRates propagate false into
        //     SwapCore's batch MtM.
        uint256[] memory validProbe = new uint256[](n + 1);
        validProbe[0] = defaultTenorSeconds;
        for (uint256 i = 0; i < n; i++) validProbe[i + 1] = requiredTenors[i];

        int256[] memory validSingles = new int256[](validProbe.length);
        for (uint256 i = 0; i < validProbe.length; i++) {
            (int256 r, bool ok) = _tryGetRateByTenor(ds, validProbe[i]);
            if (!ok) revert DownstreamUnhealthy();
            if (cumulative && r < 0) revert NegativeDownstreamRate(validProbe[i], r);
            validSingles[i] = r;
        }
        try ds.getRates(validProbe) returns (int256[] memory rates, bool ok) {
            if (!ok) revert DownstreamUnhealthy();
            if (rates.length != validProbe.length) revert DownstreamUnhealthy();
            for (uint256 i = 0; i < validProbe.length; i++) {
                if (rates[i] != validSingles[i]) revert DownstreamUnhealthy();
            }
        } catch {
            revert DownstreamUnhealthy();
        }

        // (B) Heterogeneous ORDERING probe. A position-blind downstream can still
        //     pass (A) when only the default is valid (no required tenors configured), so probe
        //     two DISTINCT tenors — the default plus a second distinct tenor — and require each
        //     batch entry to equal the single-tenor read for the SAME tenor. Position 0 is the
        //     validated default rate, so a transposition that moves the second tenor's value into
        //     slot 0 is caught.
        //
        //     The probe only runs when the second tenor itself reads VALID on the single path
        //     (`secondOk`). A second tenor outside the downstream's supported set is not a usable
        //     ordering reference: a downstream that legitimately whole-batch-invalidates (returns
        //     isValid=false, and may zero or otherwise alter every entry) once an unsupported tenor
        //     is present would be false-rejected by a positional equality check it never promised to
        //     satisfy. When the second tenor is valid, both reads are real, so we additionally
        //     require the batch isValid=true.
        uint256 secondTenor = defaultTenorSeconds > 1 ? defaultTenorSeconds / 2 : defaultTenorSeconds + 1;
        (int256 secondSingle, bool secondOk) = _tryGetRateByTenor(ds, secondTenor);
        if (secondOk) {
            if (cumulative && secondSingle < 0) revert NegativeDownstreamRate(secondTenor, secondSingle);
            uint256[] memory orderProbe = new uint256[](2);
            orderProbe[0] = defaultTenorSeconds;
            orderProbe[1] = secondTenor;
            try ds.getRates(orderProbe) returns (int256[] memory rates, bool ok) {
                if (!ok) revert DownstreamUnhealthy();
                if (rates.length != orderProbe.length) revert DownstreamUnhealthy();
                if (rates[0] != validSingles[0] || rates[1] != secondSingle) revert DownstreamUnhealthy();
            } catch {
                revert DownstreamUnhealthy();
            }
        }

        // (C) Compounded-quote continuity. Markets validate this wrapper's quote type once at
        //     creation (Utils.probeOraclesForMarketCreation, E613/E614) and thereafter accrue and
        //     settle every rate it serves on the curve that type implies. A downstream swap that
        //     flipped the quote type would keep passing gate-shaped markets rates of the other
        //     numeric shape (bumped vs un-bumped full-tenor quotes), mispricing new entries and
        //     early exits against how those markets value them — so the new downstream must
        //     advertise the same quote type as the one frozen at construction
        //     (`_isCompoundedQuote`) — the value markets validated. Comparing against the frozen
        //     value, not a live read of the outgoing downstream, means recovery from a fully dead
        //     (reverting) downstream is never blocked. A missing/reverting implementation reads as
        //     simple (false), so a simple→simple upgrade passes.
        //
        //     Only enforced on a genuine downstream CHANGE (`newDownstream != downstream`), i.e. the
        //     `activateDownstream` path — a queued candidate is always distinct (`SameDownstream`
        //     guard). At construction and on `setRequiredTenors` this is called with the current
        //     downstream, which is already consistent with the frozen value by construction, so the
        //     check is skipped — avoiding a redundant read that would otherwise revert if the live
        //     downstream had gone dead on its flag getter.
        if (newDownstream != downstream && _compoundedFlag(newDownstream) != _isCompoundedQuote) {
            revert CompoundedQuoteMismatch();
        }

        // (D) Base-rate ring continuity. A market pair validates at creation that its fixed and
        //     floating base oracles resolve to ONE shared observation ring (E615), the invariant that
        //     keeps the compounded quote ≥ the raw quote and the paired position loss-making.
        //     A downstream retarget to a different ring would let this wrapper begin serving quotes
        //     from a history that can diverge from its pair's, re-opening the inversion — so the new
        //     downstream must resolve to the same ring frozen at construction (`_baseRateRing`).
        //     Comparing against the frozen value, not a live read of the outgoing downstream, means
        //     recovery from a fully dead (reverting) downstream is never blocked. Skipped at
        //     construction / `setRequiredTenors` (called with the current downstream, already
        //     consistent by construction), same as check (C).
        if (newDownstream != downstream && _ringOf(newDownstream) != _baseRateRing) {
            revert RingIdentityMismatch();
        }
    }

    /// @dev Reads the compounded-quote capability defaulting to `false` when unimplemented —
    ///      matching the creation gate's treatment of unattested oracles
    ///      (`Utils.probeOraclesForMarketCreation`).
    function _compoundedFlag(address ds) private view returns (bool) {
        try ICompoundedTenorQuote(ds).isCompoundedTenorQuote() returns (bool c) {
            return c;
        } catch {
            return false;
        }
    }

    /// @dev Reads the downstream's base-rate ring identity, defaulting to `address(0)` when
    ///      unimplemented — matching the creation gate's treatment of a non-ring base oracle
    ///      (`Utils.probeOraclesForMarketCreation`, E615).
    function _ringOf(address ds) private view returns (address) {
        try ISharedRingBaseRate(ds).baseRateRing() returns (address r) {
            return r;
        } catch {
            return address(0);
        }
    }

    /// @dev try/catch wrapper around the downstream single-tenor read so a reverting
    ///      downstream surfaces as `(0, false)` instead of bubbling up.
    function _tryGetRateByTenor(ITenorRateOracle ds, uint256 tenorSeconds)
        private
        view
        returns (int256 rate, bool ok)
    {
        try ds.getRateByTenor(tenorSeconds) returns (int256 r, bool valid) {
            return (r, valid);
        } catch {
            return (0, false);
        }
    }

    function supportsInterface(bytes4 interfaceId)
        public
        view
        virtual
        override
        returns (bool)
    {
        return interfaceId == type(ITenorRateOracle).interfaceId
            || interfaceId == type(IRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }
}
