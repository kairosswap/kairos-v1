// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { AbstractCumulativeIndex } from "./AbstractCumulativeIndex.sol";

/// @notice Minimal interface for Aave V3 Pool — projected and stored variable debt index
interface IAavePool {
    struct ReserveConfigurationMap {
        uint256 data;
    }

    /// @dev Aave V3 `DataTypes.ReserveDataLegacy`: the 15-field shape `getReserveData` has
    ///      returned since V3.0 (V3.1 renamed it when it extended the storage struct, keeping
    ///      this ABI for compatibility).
    struct ReserveDataLegacy {
        ReserveConfigurationMap configuration;
        uint128 liquidityIndex;
        uint128 currentLiquidityRate;
        uint128 variableBorrowIndex;
        uint128 currentVariableBorrowRate;
        uint128 currentStableBorrowRate;
        uint40 lastUpdateTimestamp;
        uint16 id;
        address aTokenAddress;
        address stableDebtTokenAddress;
        address variableDebtTokenAddress;
        address interestRateStrategyAddress;
        uint128 accruedToTreasury;
        uint128 unbacked;
        uint128 isolationModeTotalDebt;
    }

    /// @notice Returns the variable borrow index projected to the current block at the
    ///         current variable borrow rate.
    /// @dev Aave persists this projection on its next reserve update only while scaled
    ///      variable debt is nonzero (`ReserveLogic._updateIndexes`); see `getCumulativeIndex`.
    /// @param asset The address of the underlying borrow asset
    /// @return The cumulative variable borrow index in RAY (1e27)
    function getReserveNormalizedVariableDebt(address asset) external view returns (uint256);

    /// @notice Returns the reserve's stored state, including the last persisted
    ///         `variableBorrowIndex` and the variable debt token address.
    function getReserveData(address asset) external view returns (ReserveDataLegacy memory);
}

/// @notice Minimal interface for Aave V3 variable debt tokens (`IScaledBalanceToken`).
interface IAaveVariableDebtToken {
    function scaledTotalSupply() external view returns (uint256);
}

/// @title CumulativeIndexBorrowAave
/// @notice Adapter that exposes Aave V3's variable borrow index as a cumulative oracle.
///         Returns the index in RAY (1e27) — no conversion needed for RateIndexLib's Cumulative convention.
///
///         Reports the value Aave will persist, not merely what it projects. Aave's view
///         projects the stored `variableBorrowIndex` forward at the current borrow rate, but
///         `ReserveLogic._updateIndexes` writes that projection back only while the reserve's
///         scaled variable debt is nonzero; every reserve action still stamps
///         `lastUpdateTimestamp`, so at zero debt the projected growth is discarded rather than
///         accrued and the view rolls back to the stored index. Forwarding the projection there
///         would make this adapter non-monotone (a rollback the downstream high-water clamps would
///         mask into a frozen floating leg) and quote growth the index can never deliver. With
///         zero scaled debt the adapter therefore returns the stored index, which is the only
///         value Aave ever persists in that state; with nonzero debt the projection is exactly
///         what the next update writes, so it is forwarded as-is.
///
///         The reserve must be listed at construction: the variable debt token is resolved once
///         and fixed, so the hot path costs one debt-token read plus the projection. Aave keeps a
///         listing's debt token for its lifetime — only a drop-and-relist replaces it, which also
///         resets the index and is rejected downstream as a rollback.
contract CumulativeIndexBorrowAave is AbstractCumulativeIndex {
    IAavePool public immutable aavePool;
    address public immutable asset;
    IAaveVariableDebtToken public immutable variableDebtToken;

    constructor(address _aavePool, address _asset, string memory description_)
        AbstractCumulativeIndex(description_)
    {
        require(_aavePool != address(0), "Invalid pool");
        require(_asset != address(0), "Invalid asset");
        aavePool = IAavePool(_aavePool);
        asset = _asset;
        address debtToken = IAavePool(_aavePool).getReserveData(_asset).variableDebtTokenAddress;
        require(debtToken != address(0), "Reserve not listed");
        variableDebtToken = IAaveVariableDebtToken(debtToken);
    }

    function getCumulativeIndex() external view returns (uint256 cumulativeIndex, bool isValid) {
        try variableDebtToken.scaledTotalSupply() returns (uint256 scaledDebt) {
            if (scaledDebt == 0) return _storedIndex();
        } catch {
            return (0, false);
        }

        try aavePool.getReserveNormalizedVariableDebt(asset) returns (uint256 index) {
            return (index, index > 0);
        } catch {
            return (0, false);
        }
    }

    /// @dev The last index Aave persisted — the only value it reports for this reserve while
    ///      scaled debt is zero. A reserve that no longer resolves (zero struct) reads invalid.
    function _storedIndex() internal view returns (uint256 cumulativeIndex, bool isValid) {
        try aavePool.getReserveData(asset) returns (IAavePool.ReserveDataLegacy memory reserve) {
            return (reserve.variableBorrowIndex, reserve.variableBorrowIndex > 0);
        } catch {
            return (0, false);
        }
    }

    function decimals() external pure returns (uint8) {
        return 27;
    }
}
