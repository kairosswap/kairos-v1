// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { AbstractCumulativeIndex } from "./AbstractCumulativeIndex.sol";

/// @notice Minimal interface for Aave V3 Pool — projected variable debt index
interface IAavePool {
    /// @notice Returns the normalized variable debt index, projected to the current block
    /// @dev Uses the same binomial approximation as Aave's internal accrual logic,
    ///      so the returned value matches what Aave would store on the next state update.
    /// @param asset The address of the underlying borrow asset
    /// @return The cumulative variable borrow index in RAY (1e27)
    function getReserveNormalizedVariableDebt(address asset) external view returns (uint256);
}

/// @title CumulativeIndexBorrowAave
/// @notice Adapter that exposes Aave V3's projected variable borrow index as a cumulative oracle.
///         Returns the index in RAY (1e27) — no conversion needed for RateIndexLib's Cumulative convention.
contract CumulativeIndexBorrowAave is AbstractCumulativeIndex {
    IAavePool public immutable aavePool;
    address public immutable asset;

    constructor(address _aavePool, address _asset, string memory description_)
        AbstractCumulativeIndex(description_)
    {
        require(_aavePool != address(0), "Invalid pool");
        require(_asset != address(0), "Invalid asset");
        aavePool = IAavePool(_aavePool);
        asset = _asset;
    }

    function getCumulativeIndex() external view returns (uint256 cumulativeIndex, bool isValid) {
        try aavePool.getReserveNormalizedVariableDebt(asset) returns (uint256 index) {
            return (index, index > 0);
        } catch {
            return (0, false);
        }
    }

    function decimals() external pure returns (uint8) {
        return 27;
    }
}
