// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.34;

/**
 * @title IVaultV2
 * @notice Interface for Morpho Vault V2
 * @dev Minimal interface for interacting with deployed Morpho vaults
 */
interface IVaultV2 {
    // ============ View Functions ============

    function asset() external view returns (address);
    function owner() external view returns (address);
    function curator() external view returns (address);
    function isAllocator(address account) external view returns (bool);
    function isSentinel(address account) external view returns (bool);

    /// @notice The forceDeallocate penalty for an adapter (WAD fraction of the assets forced out)
    function forceDeallocatePenalty(address adapter) external view returns (uint256);

    // ============ Owner Functions (Immediate) ============

    function setOwner(address newOwner) external;
    function setCurator(address newCurator) external;
    function setIsSentinel(address account, bool isSentinel) external;

    // ============ Curator Functions ============

    /// @notice Submit a timelocked action (pending actions are keyed by the full call data)
    function submit(bytes calldata data) external;

    /// @notice Revoke a pending timelocked action by its full call data
    function revoke(bytes calldata data) external;

    /// @notice Set allocator status (timelocked if timelock > 0)
    function setIsAllocator(address account, bool isAllocator) external;

    /// @notice Set the adapter registry
    function setAdapterRegistry(address registry) external;

    /// @notice Add an adapter to the vault
    function addAdapter(address adapter) external;

    /// @notice Remove an adapter from the vault
    function removeAdapter(address adapter) external;

    /// @notice Set the liquidity adapter and its configuration data
    function setLiquidityAdapterAndData(address adapter, bytes calldata data) external;

    /// @notice Increase the absolute cap for an adapter
    function increaseAbsoluteCap(bytes calldata idData, uint256 newAbsoluteCap) external;

    /// @notice Decrease the absolute cap for an adapter
    function decreaseAbsoluteCap(bytes calldata idData, uint256 newAbsoluteCap) external;

    /// @notice Increase the relative cap for an adapter
    function increaseRelativeCap(bytes calldata idData, uint256 newRelativeCap) external;

    /// @notice Decrease the relative cap for an adapter
    function decreaseRelativeCap(bytes calldata idData, uint256 newRelativeCap) external;

    /// @notice Set the force deallocate penalty for an adapter
    function setForceDeallocatePenalty(address adapter, uint256 penalty) external;

    /// @notice Increase timelock duration for a function selector
    function increaseTimelock(bytes4 selector, uint256 duration) external;

    /// @notice Abdicate a function (permanently disable curator control)
    function abdicate(bytes4 selector) external;

    // ============ Allocator Functions ============

    /// @notice Allocate assets to an adapter
    function allocate(address adapter, bytes calldata data, uint256 assets) external;

    /// @notice Deallocate assets from an adapter
    function deallocate(address adapter, bytes calldata data, uint256 assets) external;

    /// @notice Permissionless force-deallocation (caller pays penalty)
    function forceDeallocate(address adapter, bytes calldata data, uint256 assets, address onBehalf) external;

    // ============ ERC4626 Functions ============

    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares);
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);
    function totalAssets() external view returns (uint256);

    // ============ Function Selectors for Timelock ============

    // These are used with increaseTimelock() and abdicate()
    // selector = bytes4(keccak256("functionName(args)"))
}
