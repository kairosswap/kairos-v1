// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import "../../interfaces/External.sol";
import "./BaseUpgradableOracleWrapper.sol";

/**
 * @title UpgradableRateOracle
 * @notice Upgradable wrapper around an `IRateOracle`. Suitable for SwapCore's
 *         `riskPremiumOracle` slot and for the `referenceRateOracle` slot when
 *         the market's `RateConvention` is `SpotRate` or `SpotCompoundRate`.
 *
 *         Required downstream interface: `IRateOracle` (= `IOracleMetadata` +
 *         `getRate()`). The downstream must advertise `IRateOracle` and
 *         `IOracleMetadata` via ERC-165 `supportsInterface`; the wrapper
 *         enforces this at construction, queue, and activate.
 *
 * @dev Read overhead vs. directly pointing SwapCore at the downstream is one
 *      `SLOAD` (`downstream`) plus one `STATICCALL`.
 */
contract UpgradableRateOracle is BaseUpgradableOracleWrapper, IRateOracle {
    /// @notice Numeric-domain profile, declared by the deployer and frozen for the wrapper's life.
    ///         Set `true` when the wrapper fronts a slot whose consumers reject negative values —
    ///         e.g. the `riskPremiumOracle` slot (E612) — so a negative downstream probe is rejected
    ///         at activation and negative forwarded reads are invalidated at runtime.
    ///         Set `false` for slots whose domain legitimately includes signed rates, e.g. a
    ///         Spot/SpotCompound `referenceRateOracle`.
    bool public immutable requireNonNegative;

    constructor(bool _requireNonNegative, address _downstream, address _owner)
        BaseUpgradableOracleWrapper(_downstream, _owner)
    {
        requireNonNegative = _requireNonNegative;
    }

    /// @inheritdoc IRateOracle
    /// @dev When the emergency cutoff is engaged, returns `(0, false)` without
    ///      touching the downstream — a stable invalid response even if the
    ///      downstream has started reverting. Under a `requireNonNegative` profile
    ///      a negative downstream read is invalidated the same way (never forwarded,
    ///      never a revert).
    function getRate() external view override returns (int256 rate, bool isValid) {
        if (emergencyCutoff) return (0, false);
        (rate, isValid) = IRateOracle(downstream).getRate();
        if (requireNonNegative && isValid && rate < 0) return (0, false);
    }

    function _requiredDownstreamInterfaceId() internal pure override returns (bytes4) {
        return type(IRateOracle).interfaceId;
    }

    function _validateDownstreamHealth(address newDownstream) internal view override {
        try IRateOracle(newDownstream).getRate() returns (int256 r, bool ok) {
            if (!ok) revert DownstreamUnhealthy();
            // Tenor-less read — 0 marks "no tenor" in the shared error.
            if (requireNonNegative && r < 0) revert NegativeDownstreamRate(0, r);
        } catch {
            revert DownstreamUnhealthy();
        }
    }

    function supportsInterface(bytes4 interfaceId)
        public
        view
        virtual
        override
        returns (bool)
    {
        return interfaceId == type(IRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }
}
