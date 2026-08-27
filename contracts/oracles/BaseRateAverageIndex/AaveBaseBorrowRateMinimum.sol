// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { IBaseRateMinimum } from "./IBaseRateMinimum.sol";

/// @notice Minimal Aave V3 interfaces for reading the per-asset base variable borrow rate.
interface IAaveProtocolDataProvider {
    function getInterestRateStrategyAddress(address asset) external view returns (address);
}
interface IAaveRateStrategy {
    function getBaseVariableBorrowRate(address asset) external view returns (uint256); // RAY (1e27)
}

/**
 * @title AaveBaseBorrowRateMinimum
 * @notice `IBaseRateMinimum` adapter that returns Aave V3's per-asset base variable borrow
 *         rate (the IRM intercept — the rate the asset would pay at zero utilization, often
 *         called `R0` in Aave's whitepaper) as the lower-bound APR, in WAD. Reads through
 *         Aave's `ProtocolDataProvider` on every call so governance changes to the IRM
 *         strategy propagate automatically.
 *
 * @dev Failure modes are returned as `(0, false)` — this adapter itself never reverts — so the
 *      failure surfaces as a typed signal the caller can act on rather than an opaque bubbled
 *      revert, keeping the adapter composable:
 *        - Strategy address resolves to `address(0)` → `(0, false)`
 *        - `getInterestRateStrategyAddress` reverts → `(0, false)`
 *        - `getBaseVariableBorrowRate` reverts → `(0, false)`
 *
 *      **Non-reverting here is NOT a protocol-level liveness guarantee.** The `(0, false)` is
 *      propagated, not absorbed: `IndexBaseRateV1._readMinimum` → `_realizedTwar` (returns
 *      `(0, false)` when `minOk` is false) → `getRateByTenor` / `getRates` / `realizedTwar`, and
 *      `Utils.getBaseRateOracle` / `Utils.getBaseRateOracleBatch` convert `isValid == false` into
 *      a hard `Errors.E611` revert. A misbehaving or unavailable Aave data provider therefore
 *      still blocks every operation that requires a live base-rate quote — `buySwap` (both the
 *      own-side and twin-market quotes), early-exit settlement, and the fair-leg LP share price
 *      reached from `withdrawCollateral` — and `Utils.validateOracles` rejects the oracle at
 *      `createMarket` with `Errors.E603`. Operators must treat a stalled minimum source as a
 *      market outage, not a degraded read.
 *
 *      What the non-reverting contract does buy is that the paths designed to degrade gracefully
 *      can: `Utils.tryBaseRateOracle` swallows the invalid quote and falls back to the stored
 *      `swap.baseRate`, so permissionless liquidation is never bricked, and normal-expiry
 *      settlement uses the stored `swap.baseRate` without touching the oracle at all.
 */
contract AaveBaseBorrowRateMinimum is IBaseRateMinimum {
    IAaveProtocolDataProvider public immutable dataProvider;
    address public immutable asset;

    error ZeroAddress();

    constructor(address _dataProvider, address _asset) {
        if (_dataProvider == address(0)) revert ZeroAddress();
        if (_asset == address(0)) revert ZeroAddress();
        dataProvider = IAaveProtocolDataProvider(_dataProvider);
        asset = _asset;
    }

    /// @inheritdoc IBaseRateMinimum
    function getMinimumWad() external view returns (uint256 minWad, bool ok) {
        try dataProvider.getInterestRateStrategyAddress(asset) returns (address strategy) {
            if (strategy == address(0)) return (0, false);
            try IAaveRateStrategy(strategy).getBaseVariableBorrowRate(asset) returns (uint256 baseRay) {
                return (baseRay / 1e9, true); // RAY → WAD
            } catch {
                return (0, false);
            }
        } catch {
            return (0, false);
        }
    }
}
