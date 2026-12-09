// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.34;

import "./KairosBuyerAdapter.sol";
import "../interfaces/morpho/IVaultV2.sol";
import "../../interfaces/ISwapCore.sol";
import "../../interfaces/Types.sol";

/**
 * @title KairosBuyerAdapterFactory
 * @notice Factory for deploying market-scoped KairosBuyerAdapter instances
 * @dev Each adapter is scoped to exactly one (vault, marketId) pair, tracked in
 *      vaultMarketToAdapter. Multiple adapters can exist per vault, but at most one
 *      per Kairos market for that vault — a second createAdapter() call for the same
 *      (vault, marketId) reverts AdapterAlreadyExistsForMarket. Scoping is per-vault,
 *      so multiple vaults may each deploy their own buyer adapter for the same Kairos market.
 *
 * Deployment pattern:
 * 1. Either the vault's curator() or its owner() calls createAdapter() with vault address
 *    and marketId (any other caller reverts NotVaultAuthority)
 * 2. Factory validates market exists and asset matches
 * 3. Factory deploys new KairosBuyerAdapter scoped to that market
 * 4. Curator adds adapter to vault via vault.addAdapter()
 * 5. Adapter can then buy swaps in the assigned Kairos market
 *
 * Note: This is separate from KairosMarketAdapterFactory which creates LP adapters.
 * A vault can have both an LP adapter and a Buyer adapter for the same market. The two
 * legs are valued independently and not netted: each adapter marks its own position on
 * its own basis, so the vault's NAV is simply their sum.
 */
contract KairosBuyerAdapterFactory {
    // ============ Immutables ============

    /// @notice The Kairos SwapCore contract
    address public immutable swapCore;

    // ============ State ============

    /// @notice All adapters created by this factory
    address[] public adapters;

    /// @notice Mapping from (vault, marketId) to its buyer adapter
    mapping(address => mapping(bytes32 => address)) public vaultMarketToAdapter;

    // ============ Events ============

    event AdapterCreated(address indexed vault, address indexed adapter, address indexed asset, bytes32 marketId);

    // ============ Errors ============

    error AdapterAlreadyExistsForMarket();
    error ZeroAddress();
    error ZeroMaxTrackedSwaps();
    error InvalidVault();
    error AssetMismatch();
    error MarketAssetMismatch();
    error MarketDoesNotExist();
    error NotVaultAuthority();

    // ============ Constructor ============

    /**
     * @param _swapCore The Kairos SwapCore contract address
     */
    constructor(address _swapCore) {
        if (_swapCore == address(0)) revert ZeroAddress();
        swapCore = _swapCore;
    }

    // ============ Factory Functions ============

    /**
     * @notice Creates a new KairosBuyerAdapter for a Morpho Vault V2 (or any contract implementing IVaultV2) scoped to a specific market
     * @dev Callable by either the vault's curator() or its owner(). Reverts
     *      AdapterAlreadyExistsForMarket if this vault already has an adapter for marketId;
     *      other vaults may still create their own adapter for the same market.
     * @param vault The Morpho Vault V2 (or IVaultV2-compatible) address
     * @param asset The underlying asset (must match vault's asset)
     * @param maxTrackedSwaps Maximum number of simultaneously tracked swaps
     * @param marketId The Kairos market to scope this adapter to
     * @return adapter The newly deployed adapter address
     */
    function createAdapter(
        address vault,
        address asset,
        uint256 maxTrackedSwaps,
        bytes32 marketId
    ) external returns (address adapter) {
        if (vault == address(0) || asset == address(0)) revert ZeroAddress();
        if (maxTrackedSwaps == 0) revert ZeroMaxTrackedSwaps();
        if (vaultMarketToAdapter[vault][marketId] != address(0)) revert AdapterAlreadyExistsForMarket();
        if (vault.code.length == 0) revert InvalidVault();
        if (IVaultV2(vault).asset() != asset) revert AssetMismatch();
        if (msg.sender != IVaultV2(vault).curator() && msg.sender != IVaultV2(vault).owner())
            revert NotVaultAuthority();

        // Validate market exists and its asset matches the vault's asset
        Types.Market memory market = ISwapCore(swapCore).markets(marketId);
        if (!market.exists) revert MarketDoesNotExist();
        if (market.swapToken != asset) revert MarketAssetMismatch();

        adapter = address(new KairosBuyerAdapter(vault, swapCore, asset, maxTrackedSwaps, marketId));

        adapters.push(adapter);
        vaultMarketToAdapter[vault][marketId] = adapter;

        emit AdapterCreated(vault, adapter, asset, marketId);
    }

    // ============ View Functions ============

    /**
     * @notice Returns the total number of adapters created
     */
    function adapterCount() external view returns (uint256) {
        return adapters.length;
    }

    /**
     * @notice Returns all adapter addresses
     * @dev Unbounded: createAdapter() is permissionless (any IVaultV2-compatible vault whose
     *      owner()/curator() is the caller, on any permissionlessly created market), so this
     *      array can grow without limit and this call can eventually exceed RPC return limits.
     *      Kept for backward compatibility; prefer {getAdapters} pagination or the
     *      AdapterCreated event for discovery.
     */
    function getAllAdapters() external view returns (address[] memory) {
        return adapters;
    }

    /**
     * @notice Returns a page of adapter addresses, in creation order
     * @param offset Starting index into the adapters array
     * @param limit Maximum number of adapters to return
     * @return page Page of adapter addresses
     * @return total Total number of adapters created (useful for pagination)
     * @dev Clamps instead of reverting: an out-of-range offset returns an empty page and a
     *      limit overrunning the end is truncated (overflow-safe for very large limits).
     */
    function getAdapters(uint256 offset, uint256 limit) external view returns (address[] memory page, uint256 total) {
        total = adapters.length;
        if (offset >= total) return (new address[](0), total);
        // offset < total here, so `total - offset` cannot underflow. Clamp instead of computing
        // `offset + limit` first, which would overflow and revert for a very large `limit`.
        uint256 count = limit > total - offset ? total - offset : limit;
        page = new address[](count);
        for (uint256 i = 0; i < count; i++) {
            page[i] = adapters[offset + i];
        }
    }

    /**
     * @notice Checks if an adapter exists for a given vault and market
     * @param vault The vault address to check
     * @param marketId The market ID to check
     */
    function hasAdapter(address vault, bytes32 marketId) external view returns (bool) {
        return vaultMarketToAdapter[vault][marketId] != address(0);
    }

    /**
     * @notice Returns the adapter address for a given vault and market
     * @param vault The vault address
     * @param marketId The market ID
     */
    function getAdapter(address vault, bytes32 marketId) external view returns (address) {
        return vaultMarketToAdapter[vault][marketId];
    }
}
