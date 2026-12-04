// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import {BaseTimelockedOracle} from "./BaseTimelockedOracle.sol";
import {IDualSidedPremiumOracle, ITenorRateOracle} from "../interfaces/External.sol";

/**
 * @title RiskRateOracle
 * @notice Oracle that stores tenor-bucketed LP risk premiums posted by the pricing engine.
 *         Each tenor stores **two** rates per post: an upper premium (charged on the
 *         BUY_FIXED side of a market pair) and a lower premium (charged on the
 *         BUY_FLOATING side). Both come from the same Monte Carlo TWAR distribution and
 *         must be co-posted to keep symmetric-quantile coherence.
 *
 *         Updates require EIP-712 signatures from N-of-M authorized signers.
 *         Admin and circuit breaker config inherits from BaseTimelockedOracle.
 *
 * @dev Two thin side-flagged wrappers (`UpgradableSidedPremiumOracle`) read either the up
 *      or lo rate via `getUpRateByTenor` / `getLoRateByTenor`. SwapCore points each
 *      market side at the appropriate wrapper. The inherited `ITenorRateOracle` surface
 *      (`getRateByTenor` / `getRates`) returns the up rate for back-compat.
 */
contract RiskRateOracle is BaseTimelockedOracle, IDualSidedPremiumOracle {

    // ============ Constants ============

    // H-02: the signed digest binds to `observedAt`, NOT to the on-chain
    // `forecastNonce`. A confirmation-dependent nonce let an untrusted relayer
    // holding two same-nonce quorum packets land the stale one and burn the
    // fresher correction (the nonce advances on whichever confirms first).
    // Replay/ordering is now enforced solely by strictly-increasing `observedAt`.
    bytes32 public constant RISK_PREMIUM_UPDATE_TYPEHASH = keccak256(
        "RiskPremiumUpdate(uint256 deadline,uint256 observedAt,bytes32 tenorsHash,bytes32 upRatesHash,bytes32 loRatesHash)"
    );

    // ============ Structs ============

    struct RiskPremium {
        int256 upRate;      // BUY_FIXED side premium (WAD)
        int256 loRate;      // BUY_FLOATING side premium (WAD)
        uint256 updatedAt;
    }

    // ============ State ============

    /// @notice Risk premiums keyed by tenor in seconds
    mapping(uint256 => RiskPremium) public riskPremiums;

    // ============ Events ============

    event RiskPremiumPosted(uint256 indexed tenorSeconds, int256 upRate, int256 loRate);

    // ============ Errors ============

    /// @notice A posted premium was negative on the up or lo side. The consumer
    ///         (Utils.getRiskPremiumOracleRate) reverts on a negative rate, so the
    ///         non-negativity it assumes is enforced here at the source.
    error NegativeRiskPremium(uint256 tenorSeconds, int256 rate);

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
        bool _isPausable
    )
        BaseTimelockedOracle(
            _description,
            _maxAgeSec,
            _maxRateChangeWad,
            _maxRateBoundWad,
            _minRateBoundWad,
            _absoluteMaxRate,
            _absoluteMinRate,
            _minUpdateIntervalSec,
            _tenorBuckets,
            _initialSigners,
            _requiredSignatures,
            _isPausable,
            "KairosRiskPremiumOracle",
            "1"
        )
    {}

    // ============ Storage Hooks ============

    /// @inheritdoc BaseTimelockedOracle
    /// @dev Default surface returns the up (BUY_FIXED side) rate. The lo side is read
    ///      via `getLoRateByTenor` / `getLoRates`; both wrappers route through the
    ///      side-specific accessors regardless.
    function _getStoredRate(uint256 tenorSeconds) internal view override returns (int256 rate, uint256 updatedAt) {
        RiskPremium storage r = riskPremiums[tenorSeconds];
        return (r.upRate, r.updatedAt);
    }

    function _getStoredUpRate(uint256 tenorSeconds) internal view returns (int256 rate, uint256 updatedAt) {
        RiskPremium storage r = riskPremiums[tenorSeconds];
        return (r.upRate, r.updatedAt);
    }

    function _getStoredLoRate(uint256 tenorSeconds) internal view returns (int256 rate, uint256 updatedAt) {
        RiskPremium storage r = riskPremiums[tenorSeconds];
        return (r.loRate, r.updatedAt);
    }

    /// @inheritdoc BaseTimelockedOracle
    /// @dev Both rate vectors share `updatedAt`, but we still check each side's value
    ///      against the new bounds — the up and lo rates can diverge enough that one
    ///      passes the new bounds while the other does not.
    function _allStoredRatesWithinBounds(int256 minBound, int256 maxBound)
        internal
        view
        override
        returns (bool ok, uint256 violatingTenor, int256 violatingRate)
    {
        uint256 len = tenorBuckets.length;
        for (uint256 i = 0; i < len; i++) {
            uint256 tenor = tenorBuckets[i];
            RiskPremium storage r = riskPremiums[tenor];
            if (r.updatedAt == 0) continue;
            if (r.upRate < minBound || r.upRate > maxBound) {
                return (false, tenor, r.upRate);
            }
            if (r.loRate < minBound || r.loRate > maxBound) {
                return (false, tenor, r.loRate);
            }
        }
        return (true, 0, 0);
    }

    /// @inheritdoc BaseTimelockedOracle
    /// @dev Wipe every tenor bucket so a forced bound activation leaves the oracle
    ///      in a "no-prior-post" state for both the up and lo sides. The next
    ///      `postRiskPremiums` will skip the delta check (prevUpdatedAt == 0) and
    ///      land any in-bounds curve observed after `highestObservedAt` in a single
    ///      transaction.
    function _resetStoredRates() internal override {
        uint256 len = tenorBuckets.length;
        for (uint256 i = 0; i < len; i++) {
            delete riskPremiums[tenorBuckets[i]];
        }
    }

    // ============ Side-Specific Read Surface ============

    /// @inheritdoc IDualSidedPremiumOracle
    function getUpRateByTenor(uint256 tenorSeconds) external view returns (int256 rate, bool isValid) {
        uint256[] memory tenors = new uint256[](1);
        tenors[0] = tenorSeconds;
        (int256[] memory rates, bool valid) = _getRatesInternalWith(tenors, _getStoredUpRate);
        return (rates[0], valid);
    }

    /// @inheritdoc IDualSidedPremiumOracle
    function getLoRateByTenor(uint256 tenorSeconds) external view returns (int256 rate, bool isValid) {
        uint256[] memory tenors = new uint256[](1);
        tenors[0] = tenorSeconds;
        (int256[] memory rates, bool valid) = _getRatesInternalWith(tenors, _getStoredLoRate);
        return (rates[0], valid);
    }

    /// @inheritdoc IDualSidedPremiumOracle
    function getUpRates(uint256[] calldata tenorListSeconds) external view returns (int256[] memory rates, bool isValid) {
        uint256[] memory tenors = _toMemory(tenorListSeconds);
        return _getRatesInternalWith(tenors, _getStoredUpRate);
    }

    /// @inheritdoc IDualSidedPremiumOracle
    function getLoRates(uint256[] calldata tenorListSeconds) external view returns (int256[] memory rates, bool isValid) {
        uint256[] memory tenors = _toMemory(tenorListSeconds);
        return _getRatesInternalWith(tenors, _getStoredLoRate);
    }

    function _toMemory(uint256[] calldata tenors) private pure returns (uint256[] memory out) {
        out = new uint256[](tenors.length);
        for (uint256 i = 0; i < tenors.length; i++) out[i] = tenors[i];
    }

    // ============ Risk Premium Posting ============

    /**
     * @notice Post upper and lower risk premiums for every tenor bucket in a single tx.
     *         The two rate vectors are validated independently (bounds, rate-change delta
     *         vs each side's own previous storage) but share one cadence check, one
     *         signed digest, and one nonce increment.
     * @param tenors Tenor durations in seconds; must equal `tenorBuckets` exactly.
     * @param upRates Upper premium per tenor (WAD), charged to BUY_FIXED side.
     * @param loRates Lower premium per tenor (WAD), charged to BUY_FLOATING side.
     * @param observedAt Signer-attested time the off-chain premiums were observed (unix seconds).
     *        Range-checked against `maxAgeSec` and stored as each bucket's data timestamp,
     *        so a payload delayed between observation and relay cannot read as fresh.
     * @param deadline Timestamp after which the signatures are no longer valid.
     * @param signatures EIP-712 signatures sorted by recovered signer address.
     */
    function postRiskPremiums(
        uint256[] calldata tenors,
        int256[] calldata upRates,
        int256[] calldata loRates,
        uint256 observedAt,
        uint256 deadline,
        bytes[] calldata signatures
    ) external {
        _requireFreshObservation(observedAt);

        if (upRates.length != tenors.length) revert ArrayLengthMismatch();
        if (loRates.length != tenors.length) revert ArrayLengthMismatch();

        bytes32 structHash = keccak256(abi.encode(
            RISK_PREMIUM_UPDATE_TYPEHASH,
            deadline,
            observedAt,
            keccak256(abi.encodePacked(tenors)),
            keccak256(abi.encodePacked(upRates)),
            keccak256(abi.encodePacked(loRates))
        ));
        bytes32 digest = _hashTypedDataV4(structHash);

        _verifySignatures(digest, deadline, signatures);

        _validateTenorsAndCadence(tenors, observedAt);
        _validateRateVector(tenors, upRates, _getStoredUpRate, observedAt);
        _validateRateVector(tenors, loRates, _getStoredLoRate, observedAt);

        // Risk premiums must be non-negative on both sides. The inherited rate bounds
        // (minRateBoundWad) may be negative, but the consumer Utils.getRiskPremiumOracleRate
        // reverts (E612) on a negative rate, so a negative premium posted here would brick
        // buySwap for every market using this oracle until a non-negative premium lands.
        // Enforce the sign the consumer assumes at the source.
        for (uint256 i = 0; i < tenors.length; i++) {
            if (upRates[i] < 0) revert NegativeRiskPremium(tenors[i], upRates[i]);
            if (loRates[i] < 0) revert NegativeRiskPremium(tenors[i], loRates[i]);
        }

        // `observedAt` is stored as the data freshness timestamp.
        for (uint256 i = 0; i < tenors.length; i++) {
            riskPremiums[tenors[i]] = RiskPremium({
                upRate: upRates[i],
                loRate: loRates[i],
                updatedAt: observedAt
            });
            emit RiskPremiumPosted(tenors[i], upRates[i], loRates[i]);
        }
    }

    // ============ ERC-165 ============

    function supportsInterface(bytes4 interfaceId)
        public
        view
        virtual
        override(BaseTimelockedOracle)
        returns (bool)
    {
        return interfaceId == type(IDualSidedPremiumOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }

}
