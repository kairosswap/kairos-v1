// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import "../../interfaces/External.sol";
import "./BaseUpgradableOracleWrapper.sol";

/**
 * @title UpgradableSidedPremiumOracle
 * @notice Upgradable wrapper around an `IDualSidedPremiumOracle`. SwapCore stores oracle
 *         addresses immutably at market creation; this wrapper is what each market side's
 *         `riskPremiumOracle` slot points at. The immutable `isUpperSide` flag picks which
 *         of the two co-posted premiums (upper for BUY_FIXED, lower for BUY_FLOATING) the
 *         wrapper exposes through `getRate()`.
 *
 *         A market pair therefore needs **one** `RiskRateOracle` plus **two** wrappers:
 *         one with `isUpperSide=true` for the BUY_FIXED side and one with
 *         `isUpperSide=false` for the BUY_FLOATING side. They share the downstream's
 *         posting cadence and signature pipeline — the side flag is purely a read-time
 *         routing concern.
 */
contract UpgradableSidedPremiumOracle is BaseUpgradableOracleWrapper, IRateOracle {
    /// @notice True → BUY_FIXED side (upper premium); false → BUY_FLOATING side (lower premium).
    bool public immutable isUpperSide;

    /// @dev Representative tenor used for `getRate()` reads and downstream health checks.
    uint256 public immutable defaultTenorSeconds;

    error InvalidTenor();

    constructor(
        bool _isUpperSide,
        uint256 _defaultTenorSeconds,
        address _downstream,
        address _owner
    ) BaseUpgradableOracleWrapper(_downstream, _owner) {
        if (_defaultTenorSeconds == 0) revert InvalidTenor();
        isUpperSide = _isUpperSide;
        defaultTenorSeconds = _defaultTenorSeconds;
    }

    /// @inheritdoc IRateOracle
    /// @dev Routes to the side-specific downstream view. SwapCore reads risk premiums
    ///      via `Utils.getRiskPremiumOracleRate`, which calls `getRate()` exclusively.
    ///      When the emergency cutoff is engaged, returns `(0, false)` without touching
    ///      the downstream — a stable invalid response even if the downstream is reverting.
    function getRate()
        external
        view
        override
        returns (int256 rate, bool isValid)
    {
        if (emergencyCutoff) return (0, false);
        if (isUpperSide) {
            (rate, isValid) = IDualSidedPremiumOracle(downstream).getUpRateByTenor(defaultTenorSeconds);
        } else {
            (rate, isValid) = IDualSidedPremiumOracle(downstream).getLoRateByTenor(defaultTenorSeconds);
        }
        // KAIRO risk premiums are unconditionally non-negative (consumer gate E612). A downstream
        // that turns negative post-activation is invalidated in the cutoff shape rather than
        // forwarded: `Utils.getRiskPremiumOracleRate` checks sign before validity, so the wrapper
        // guard surfaces as E605 (invalid premium) instead of E612 — entry is blocked either way,
        // and the negative value is never readable through the wrapper.
        if (isValid && rate < 0) return (0, false);
    }

    function _requiredDownstreamInterfaceId() internal pure override returns (bytes4) {
        return type(IDualSidedPremiumOracle).interfaceId;
    }

    /// @dev Probes only the SELECTED side: the opposite premium is served by this pair's other
    ///      wrapper and is that wrapper's concern. A negative selected-side probe is rejected
    ///      outright — KAIRO premiums are unconditionally non-negative (`RiskRateOracle` refuses
    ///      negative posts at source, `Utils.getRiskPremiumOracleRate` reverts E612 on read), so
    ///      activating a downstream that currently reports one would wedge every buy on this side
    ///      until yet another 3-day replacement delay elapses.
    function _validateDownstreamHealth(address newDownstream) internal view override {
        if (isUpperSide) {
            try IDualSidedPremiumOracle(newDownstream).getUpRateByTenor(defaultTenorSeconds) returns (int256 r, bool ok) {
                if (!ok) revert DownstreamUnhealthy();
                if (r < 0) revert NegativeDownstreamRate(defaultTenorSeconds, r);
            } catch {
                revert DownstreamUnhealthy();
            }
        } else {
            try IDualSidedPremiumOracle(newDownstream).getLoRateByTenor(defaultTenorSeconds) returns (int256 r, bool ok) {
                if (!ok) revert DownstreamUnhealthy();
                if (r < 0) revert NegativeDownstreamRate(defaultTenorSeconds, r);
            } catch {
                revert DownstreamUnhealthy();
            }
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
