// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

/**
 * @title ISwapPositionWrapper
 * @notice Interface for the SwapPositionWrapper NFT contract
 * @dev Custodial wrapper: the contract takes ownership of swap positions in SwapCore.
 *      NFT transfers are pure ERC721 — no per-user authorization required.
 *      Settlement funds flow to the wrapper and are redeemed by the NFT holder.
 */
interface ISwapPositionWrapper {
    // Events
    event PositionWrapped(uint256 indexed tokenId, bytes32 indexed swapId, address indexed owner);
    event PositionUnwrapped(uint256 indexed tokenId, bytes32 indexed swapId, address indexed owner);
    /// @dev Emitted exactly once per tokenId, on the transition that credits the payout — not per
    ///      settle() call. Deferred while SwapCore is locked mid-settlement. `amount` is the total
    ///      redeemable AT CREDIT TIME: it includes escrow only if `claimEscrow` already ran, since
    ///      that adds to `redeemable` without crediting or emitting anything. Escrow claimed AFTER
    ///      the credit is never reflected in any event, so this value is not a complete payout total.
    event PositionSettled(uint256 indexed tokenId, bytes32 indexed swapId, uint256 amount);
    event PositionRedeemed(uint256 indexed tokenId, bytes32 indexed swapId, uint256 amount, address indexed holder);

    // Errors
    error NotSwapOwner();
    error SwapAlreadyWrapped();
    error SwapNotWrapped();
    error SwapSettled();
    error SwapNotSettled();
    error SwapDoesNotExist();
    error NotTokenOwner();
    error WrapperNotAuthorized();
    error ZeroAddress();
    error EscrowPending();
    error CoreLocked();

    /**
     * @notice Wrap a swap position into an NFT (custodial)
     * @dev Caller must own the swap and have authorized this contract via SwapCore.setAuthorization().
     *      The wrapper takes ownership of the swap in SwapCore. Only the minter needs to authorize.
     * @param swapId The swap ID to wrap
     * @return tokenId The newly minted token ID
     */
    function wrap(bytes32 swapId) external returns (uint256 tokenId);

    /**
     * @notice Unwrap an NFT back to a direct swap position
     * @dev Only token owner. Swap must not be settled. Transfers swap back to caller and burns NFT.
     * @param tokenId The token ID to unwrap
     */
    function unwrap(uint256 tokenId) external;

    /**
     * @notice Settle a wrapped position and credit funds to the wrapper
     * @dev Permissionless. Calls SwapCore.makePayment(). Settlement funds are held by the wrapper
     *      and attributed to the tokenId. The NFT holder redeems later via redeem().
     * @param tokenId The token ID to settle
     */
    function settle(uint256 tokenId) external;

    /**
     * @notice Settle multiple wrapped positions in one transaction
     * @dev Permissionless. Skips tokenIds with no wrapped position or an already-credited payout.
     *      A swap settled outside the wrapper is NOT skipped — it is credited here (emitting
     *      PositionSettled) without a makePayment call.
     * @param tokenIds Array of token IDs to settle
     */
    function settleBatch(uint256[] calldata tokenIds) external;

    /**
     * @notice Exit a swap early and credit funds to the wrapper
     * @dev Only token owner can exit early.
     * @param tokenId The token ID to exit early
     * @param minExitAmount Minimum tokens the buyer must receive back (0 to skip check)
     */
    function exitEarly(uint256 tokenId, uint256 minExitAmount) external;

    /**
     * @notice Claim escrowed collateral from SwapCore for a wrapped position
     * @dev Permissionless. If settlement transferred tokens via _transferOrEscrow and the transfer
     *      failed (e.g. token blacklist), funds are escrowed in SwapCore. This function recovers
     *      them and credits to redeemable[tokenId].
     * @param tokenId The token ID whose escrow to claim
     */
    function claimEscrow(uint256 tokenId) external;

    /**
     * @notice Redeem settlement proceeds and burn the NFT
     * @dev Only token owner. Swap must be settled. Transfers redeemable funds and burns NFT.
     * @param tokenId The token ID to redeem
     */
    function redeem(uint256 tokenId) external;

    // View functions

    /// @notice Get the swap ID for a given token
    /// @return The swap ID (bytes32(0) if token has no wrapped swap)
    function tokenIdToSwapId(uint256 tokenId) external view returns (bytes32);

    /// @notice Get the token ID for a given swap (0 if not wrapped)
    /// @return The token ID (0 if swap is not wrapped)
    function swapIdToTokenId(bytes32 swapId) external view returns (uint256);

    /// @notice Check if a swap is currently wrapped
    function isWrapped(bytes32 swapId) external view returns (bool);

    /// @notice Get the redeemable amount for a token
    /// @return Settlement proceeds in swap token decimals (0 if not yet settled)
    function redeemable(uint256 tokenId) external view returns (uint256);

    /// @notice Get the ERC20 token address for a wrapped position
    /// @return The swap token address used for collateral and settlement
    function positionToken(uint256 tokenId) external view returns (address);

    /**
     * @notice Get swap details for a wrapped position
     * @dev `swapRate` is the raw stored position field: it is 0 for BUY_FLOATING positions, whose
     *      floating leg is only derived at settlement. Consumers that need a displayable rate should
     *      read `marketId`'s `rateType` from SwapCore and fall back to the position's `baseRate` for
     *      BUY_FLOATING — `tokenURI` does exactly that.
     * @param tokenId The token ID
     */
    function getWrappedSwapDetails(
        uint256 tokenId
    )
        external
        view
        returns (
            bytes32 swapId,
            bytes32 marketId,
            uint256 collateralBalance,
            uint256 notionalAmount,
            int256 swapRate,
            uint256 entryTimestamp,
            bool settled
        );
}
