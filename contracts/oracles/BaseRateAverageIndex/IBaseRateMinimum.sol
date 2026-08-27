// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

/**
 * @title IBaseRateMinimum
 * @notice Pluggable minimum-rate source for `IndexBaseRateV1`. Returns a WAD-scaled APR
 *         that the realized TWAR is clamped UP to. Implementations are protocol-specific
 *         (e.g. `AaveBaseBorrowRateMinimum` reads Aave's IRM base borrow rate); the
 *         generic oracle has no protocol knowledge.
 *
 * @dev Implementations MUST return `(0, false)` rather than reverting on failure — the
 *      oracle propagates `isValid=false` upward when the read fails. Returning
 *      `(0, true)` is a valid "no minimum constrains the rate today" answer; reverting
 *      is not.
 */
interface IBaseRateMinimum {
    /// @notice Read the current minimum APR in WAD (1e18-scaled).
    /// @return minWad The lower-bound APR. The oracle clamps its realized TWAR up to
    ///                this value when the TWAR is below it.
    /// @return ok     `true` if the read succeeded; `false` propagates oracle invalidity.
    function getMinimumWad() external view returns (uint256 minWad, bool ok);
}
