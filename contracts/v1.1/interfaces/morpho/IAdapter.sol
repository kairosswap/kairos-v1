// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.34;

/**
 * @title IAdapter
 * @notice Interface that all Morpho Vault V2 adapters must implement
 * @dev This is the interface expected by Morpho Vault V2 for adapter interactions
 */
interface IAdapter {
    /// @notice Allocate assets to the underlying market(s)
    /// @param data Market-specific parameters (e.g., encoded marketId for Kairos)
    /// @param assets Amount of underlying asset to allocate
    /// @param selector Function selector for access control verification
    /// @param sender Original caller address
    /// @return ids Cap identifiers this allocation counts against — NOT market IDs. Kairos adapters
    ///         return their own adapterId, `keccak256(abi.encode("this", address(this)))`.
    /// @return change Change in the adapter's reported allocation. Usually positive here, but Kairos
    ///         adapters report a mark-to-market delta, so a deposit smaller than adverse MtM drift
    ///         since the last interaction yields a negative value.
    function allocate(
        bytes memory data,
        uint256 assets,
        bytes4 selector,
        address sender
    ) external returns (bytes32[] memory ids, int256 change);

    /// @notice Deallocate assets from the underlying market(s)
    /// @param data Market-specific parameters (e.g., encoded marketId for Kairos)
    /// @param assets Amount of underlying asset to deallocate
    /// @param selector Function selector for access control verification
    /// @param sender Original caller address
    /// @return ids Cap identifiers this deallocation counts against — NOT market IDs. Kairos adapters
    ///         return their own adapterId, and may return an empty array (see KairosBuyerAdapter).
    /// @return change Change in the adapter's reported allocation. Usually negative here, but Kairos
    ///         adapters report a mark-to-market delta, so a withdrawal smaller than favorable MtM
    ///         drift since the last interaction yields a positive value.
    function deallocate(
        bytes memory data,
        uint256 assets,
        bytes4 selector,
        address sender
    ) external returns (bytes32[] memory ids, int256 change);

    /// @notice Returns the current mark-to-market value of all positions held by this adapter
    /// @return assets Total value in underlying asset terms
    function realAssets() external view returns (uint256 assets);
}
