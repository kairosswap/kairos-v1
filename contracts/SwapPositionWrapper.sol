// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { ERC721 } from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { Strings } from "@openzeppelin/contracts/utils/Strings.sol";
import { Base64 } from "@openzeppelin/contracts/utils/Base64.sol";
import { ISwapPositionWrapper } from "./interfaces/ISwapPositionWrapper.sol";
import { ISwapCore } from "./interfaces/ISwapCore.sol";
import { Types } from "./interfaces/Types.sol";

/**
 * @title SwapPositionWrapper
 * @notice Wraps Kairos swap positions as ERC721 NFTs for transferability and DeFi composability
 * @dev Custodial model: the wrapper takes ownership of swap positions in SwapCore.
 *      NFT transfers are pure ERC721 — no per-user SwapCore authorization required after wrapping.
 *      Settlement funds flow to the wrapper and are redeemed by the NFT holder.
 *
 *      Lifecycle: wrap → transfer freely → settle → redeem (burns NFT)
 *      Only the original minter needs to call SwapCore.setAuthorization() before wrapping.
 */
contract SwapPositionWrapper is ERC721, ReentrancyGuard, ISwapPositionWrapper {
    using Strings for uint256;
    using Strings for int256;
    using SafeERC20 for IERC20;

    /// @notice Reference to the SwapCore contract
    ISwapCore public immutable swapCore;

    /// @notice Mapping from token ID to swap ID
    mapping(uint256 => bytes32) public tokenIdToSwapId;

    /// @notice Mapping from swap ID to token ID (0 if not wrapped)
    mapping(bytes32 => uint256) public swapIdToTokenId;

    /// @notice Funds available for redemption per token ID
    mapping(uint256 => uint256) public redeemable;

    /// @notice ERC20 token address per wrapped position
    mapping(uint256 => address) public positionToken;

    /// @notice Whether settlement payout has been credited to redeemable for this token
    mapping(uint256 => bool) private _credited;

    /// @notice Counter for token IDs (starts at 1, 0 means "not wrapped")
    uint256 private _nextTokenId;

    /// @notice WAD scale (1e18). Currently unreferenced: `_formatRate` / `_formatAmount` emit raw
    ///         integers rather than WAD-scaled decimals.
    uint256 private constant WAD = 1e18;

    /**
     * @notice Constructor
     * @param _swapCore Address of the SwapCore contract
     */
    constructor(address _swapCore) ERC721("Kairos Swap Position", "KSWAP") {
        if (_swapCore == address(0)) revert ZeroAddress();
        swapCore = ISwapCore(_swapCore);
        _nextTokenId = 1;
    }

    // ============ Core Functions ============

    /// @inheritdoc ISwapPositionWrapper
    /// @dev Permission-domain change: wrapping moves control of the position out of SwapCore's
    ///      authorization model and into ERC721 ownership. transferSwapPosition() below makes this
    ///      contract the swap's `userAddress`, and SwapCore keys `isAuthorized` on that address, so
    ///      every operator the original owner granted via `SwapCore.setAuthorization()` stops being
    ///      able to act on this position the moment it is wrapped.
    ///
    ///      The wrapped lifecycle actions — `unwrap()`, `exitEarly()` and `redeem()` — are gated on
    ///      `ownerOf(tokenId) == msg.sender` (`NotTokenOwner`). They deliberately do NOT honor
    ///      ERC721 `approve()` / `setApprovalForAll()` operators: an approval moves the NFT, it does
    ///      not manage the position. Integrators that need delegated management must hold the NFT
    ///      itself. (`settle()`, `settleBatch()` and `claimEscrow()` stay permissionless — they only
    ///      credit funds to the tokenId, never pay them out.)
    function wrap(bytes32 swapId) external nonReentrant returns (uint256 tokenId) {
        // Verify swap exists and caller owns it
        (
            bytes32 marketId,
            address userAddress,
            bool settled, // isEarlyExit
            ,
            ,
            ,
            ,
            ,
            // collateralBalance
            // notionalAmount
            // baseRate
            // swapRate
            uint256 entryTimestamp, // entryFloatingIndex
            ,
            ,
            ,
            ,
            // poolCollateralBacking
            // utilFee
            // riskPremium
            // liquidationBounty
        ) = swapCore.swapPositions(swapId);

        if (entryTimestamp == 0) revert SwapDoesNotExist();
        if (swapIdToTokenId[swapId] != 0) revert SwapAlreadyWrapped();
        if (userAddress != msg.sender) revert NotSwapOwner();
        if (settled) revert SwapSettled();

        // Check that wrapper is authorized to act on behalf of caller
        if (!swapCore.isAuthorized(msg.sender, address(this))) {
            revert WrapperNotAuthorized();
        }

        // Transfer swap ownership to this contract (custodial)
        swapCore.transferSwapPosition(swapId, address(this), msg.sender);

        // Cache the ERC20 token address for this position
        address token = swapCore.markets(marketId).swapToken;

        // Mint NFT
        tokenId = _nextTokenId++;
        tokenIdToSwapId[tokenId] = swapId;
        swapIdToTokenId[swapId] = tokenId;
        positionToken[tokenId] = token;

        _safeMint(msg.sender, tokenId);

        emit PositionWrapped(tokenId, swapId, msg.sender);
    }

    /// @inheritdoc ISwapPositionWrapper
    function unwrap(uint256 tokenId) external nonReentrant {
        if (ownerOf(tokenId) != msg.sender) revert NotTokenOwner();

        bytes32 swapId = tokenIdToSwapId[tokenId];
        if (swapId == bytes32(0)) revert SwapNotWrapped();

        // Verify swap is not settled
        (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        if (settled) revert SwapSettled();

        // Transfer swap back to NFT holder
        swapCore.transferSwapPosition(swapId, msg.sender, address(this));

        // Clear mappings
        delete tokenIdToSwapId[tokenId];
        delete swapIdToTokenId[swapId];
        delete positionToken[tokenId];
        delete _credited[tokenId];

        // Burn the NFT
        _burn(tokenId);

        emit PositionUnwrapped(tokenId, swapId, msg.sender);
    }

    /// @inheritdoc ISwapPositionWrapper
    function settle(uint256 tokenId) external nonReentrant {
        bytes32 swapId = tokenIdToSwapId[tokenId];
        if (swapId == bytes32(0)) revert SwapNotWrapped();

        // If not yet settled in SwapCore, trigger settlement
        (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        if (!settled) {
            bytes32[] memory swapIds = new bytes32[](1);
            swapIds[0] = swapId;
            swapCore.makePayment(swapIds);
        }

        // Credit payout (works for both wrapper-triggered and external settlement).
        // PositionSettled is emitted inside, once, when the credit actually lands.
        _creditKnownSettled(tokenId, swapId);
    }

    /// @inheritdoc ISwapPositionWrapper
    function settleBatch(uint256[] calldata tokenIds) external nonReentrant {
        uint256 len = tokenIds.length;

        // Discovery pass: collect unsettled swaps (single swapPositions read per token)
        bytes32[] memory unsettledIds = new bytes32[](len);
        uint256 unsettledCount;
        for (uint256 i = 0; i < len; i++) {
            if (_credited[tokenIds[i]]) continue;
            bytes32 swapId = tokenIdToSwapId[tokenIds[i]];
            if (swapId == bytes32(0)) continue;
            (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
            if (!settled) unsettledIds[unsettledCount++] = swapId;
        }

        // Batch settle all unsettled swaps in a single call
        if (unsettledCount > 0) {
            assembly { mstore(unsettledIds, unsettledCount) }
            swapCore.makePayment(unsettledIds);
        }

        // Credit pass: inline crediting to avoid re-reading swapPositions
        for (uint256 i = 0; i < len; i++) {
            uint256 tokenId = tokenIds[i];
            if (_credited[tokenId]) continue;
            bytes32 swapId = tokenIdToSwapId[tokenId];
            if (swapId == bytes32(0)) continue;

            _creditKnownSettled(tokenId, swapId);
        }
    }

    /// @inheritdoc ISwapPositionWrapper
    function exitEarly(uint256 tokenId, uint256 minExitAmount) external nonReentrant {
        if (ownerOf(tokenId) != msg.sender) revert NotTokenOwner();

        bytes32 swapId = tokenIdToSwapId[tokenId];
        if (swapId == bytes32(0)) revert SwapNotWrapped();

        // Wrapper is the swap owner, so auth passes (msg.sender == onBehalfOf)
        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest(swapId, minExitAmount);
        swapCore.exitSwapEarly(requests, address(this));

        _creditKnownSettled(tokenId, swapId);
    }

    /// @inheritdoc ISwapPositionWrapper
    function claimEscrow(uint256 tokenId) external nonReentrant {
        bytes32 swapId = tokenIdToSwapId[tokenId];
        if (swapId == bytes32(0)) revert SwapNotWrapped();

        uint256 amount = swapCore.claimEscrow(swapId);
        redeemable[tokenId] += amount;
    }

    /// @inheritdoc ISwapPositionWrapper
    function redeem(uint256 tokenId) external nonReentrant {
        if (ownerOf(tokenId) != msg.sender) revert NotTokenOwner();

        bytes32 swapId = tokenIdToSwapId[tokenId];
        if (swapId == bytes32(0)) revert SwapNotWrapped();

        // Fail closed while a SwapCore call is in flight (e.g. a callback-capable settlement
        // token reentering here during the buyer payout transfer of a direct makePayment).
        // Mid-settlement settlementPayouts is not yet written, so _creditKnownSettled() defers
        // and redeemable stays 0 — but the rest of redeem() would still delete the mappings and
        // burn the NFT, permanently stranding the payout the wrapper is about to receive. The
        // burn and crediting must stay atomic with a finalized payout, so refuse to redeem until
        // SwapCore releases its guard. Callback-capable swap tokens are documented unsupported
        // (SCOPE_ASSUMPTIONS.md §ERC20 Swap Tokens); the guard is retained as defense-in-depth.
        if (swapCore.isLocked()) revert CoreLocked();

        // Verify swap is settled
        (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        if (!settled) revert SwapNotSettled();

        // Auto-credit if settle() was never called (belt-and-suspenders)
        _creditKnownSettled(tokenId, swapId);

        // Prevent redeem if escrow is pending — holder must call claimEscrow() first
        if (swapCore.escrowedCollateral(swapId) > 0) revert EscrowPending();

        uint256 amount = redeemable[tokenId];
        address token = positionToken[tokenId];

        // Clear state
        delete redeemable[tokenId];
        delete tokenIdToSwapId[tokenId];
        delete swapIdToTokenId[swapId];
        delete positionToken[tokenId];
        delete _credited[tokenId];

        // Burn the NFT before the external transfer (checks-effects-interactions):
        // a callback-capable settlement token must not be able to transfer the
        // still-live NFT mid-redeem and leave a buyer holding a token that this
        // call then burns. Once burned, transferFrom/safeTransferFrom revert, so
        // the payout callback has nothing to sell.
        _burn(tokenId);

        // Transfer funds to holder
        if (amount > 0) {
            IERC20(token).safeTransfer(msg.sender, amount);
        }

        emit PositionRedeemed(tokenId, swapId, amount, msg.sender);
    }

    // ============ Internal Functions ============

    /**
     * @notice Credits settlement payout for a position the caller already verified/caused to be settled
     * @dev Fast path: when payout > 0 we know the position is settled (SwapCore only writes
     *      settlementPayouts during settlement), so we skip the swapPositions() read entirely.
     *      Slow path: when payout == 0 we cannot distinguish settled-for-0 from unsettled, so
     *      we fall back to swapPositions() to set _credited correctly and prevent duplicate
     *      PositionSettled events in settleBatch. This fallback only triggers for the rare
     *      zero-payout case (e.g. liquidated buyer) and keeps the function self-correcting
     *      against misuse on unsettled positions.
     *
     *      Emits PositionSettled on the credit transition, so the event covers EVERY crediting
     *      path — including redeem()'s auto-credit, which fires when settlement happened outside
     *      the wrapper (a keeper calling SwapCore.makePayment directly) and the holder redeems
     *      without ever calling settle(). Emitting here rather than at the call sites also makes
     *      the event exactly-once per token: the _credited guard above returns early on repeats,
     *      and the isLocked() deferral below keeps it silent until the payout is final.
     * @param tokenId The token ID to credit
     * @param swapId The swap ID (passed by caller to avoid a redundant mapping read)
     */
    function _creditKnownSettled(uint256 tokenId, bytes32 swapId) internal {
        if (_credited[tokenId]) return;

        // Defer crediting while a SwapCore call is in flight (e.g. a callback-capable settlement
        // token reentering during the buyer transfer). Mid-settlement, settlementPayouts/escrow
        // are not yet final, so recording a payout here could lock the NFT or double-count. The
        // credit completes on the next (unlocked) settle()/redeem() call. Same defense-in-depth
        // rationale as redeem().
        if (swapCore.isLocked()) return;

        uint256 payout = swapCore.settlementPayouts(swapId);
        if (payout > 0) {
            _credited[tokenId] = true;
            redeemable[tokenId] = payout;
            emit PositionSettled(tokenId, swapId, redeemable[tokenId]);
        } else {
            // Zero payout — fall back to settlement check so _credited is set
            // correctly for settled-for-0 positions without risking lockout on
            // unsettled ones.
            (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
            if (settled) {
                _credited[tokenId] = true;
                emit PositionSettled(tokenId, swapId, redeemable[tokenId]);
            }
        }
    }

    // ============ View Functions ============

    /// @inheritdoc ISwapPositionWrapper
    function isWrapped(bytes32 swapId) external view returns (bool) {
        return swapIdToTokenId[swapId] != 0;
    }

    /// @inheritdoc ISwapPositionWrapper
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
        )
    {
        swapId = tokenIdToSwapId[tokenId];
        if (swapId == bytes32(0)) revert SwapNotWrapped();

        (
            bytes32 mktId, // userAddress
            ,
            bool sett, // isEarlyExit
            ,
            uint256 collat,
            uint256 notional, // baseRate
            ,
            int256 rate,
            uint256 entry, // entryFloatingIndex
            ,
            ,
            ,
            ,
            // poolCollateralBacking
            // utilFee
            // riskPremium
            // liquidationBounty
        ) = swapCore.swapPositions(swapId);

        return (swapId, mktId, collat, notional, rate, entry, sett);
    }

    // ============ Metadata ============

    /**
     * @notice Returns the token URI with on-chain generated metadata
     * @param tokenId The token ID
     * @return Base64-encoded JSON metadata
     */
    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        bytes32 swapId = tokenIdToSwapId[tokenId];
        if (swapId == bytes32(0)) revert SwapNotWrapped();

        // Fetch swap details from SwapCore
        (
            bytes32 marketId, // userAddress
            ,
            bool settled, // isEarlyExit
            ,
            uint256 collateralBalance,
            uint256 notionalAmount,
            int256 baseRate,
            int256 swapRate,
            uint256 entryTimestamp, // entryFloatingIndex
            ,
            ,
            ,
            ,
            // poolCollateralBacking
            // utilFee
            // riskPremium
            // liquidationBounty
        ) = swapCore.swapPositions(swapId);

        // BUY_FLOATING positions store swapRate == 0 by convention — their floating leg is derived
        // from the index ratio at settlement — so the rate that describes the position is the fixed
        // leg held in baseRate. BUY_FIXED positions carry their traded rate in swapRate.
        bool isBuyFloating = swapCore.markets(marketId).rateType == Types.RateType.BUY_FLOATING;

        string memory attributes = string(
            abi.encodePacked(
                '{"trait_type":"Position Type","value":"',
                isBuyFloating ? "Buy Floating" : "Buy Fixed",
                '"},',
                '{"trait_type":"Notional","value":"',
                _formatAmount(notionalAmount),
                '"},',
                '{"trait_type":"Swap Rate","value":"',
                _formatRate(isBuyFloating ? baseRate : swapRate),
                '"},',
                '{"trait_type":"Collateral","value":"',
                _formatAmount(collateralBalance),
                '"},',
                '{"trait_type":"Entry Date","display_type":"date","value":',
                entryTimestamp.toString(),
                "},",
                '{"trait_type":"Status","value":"',
                settled ? "Settled" : "Active",
                '"}'
            )
        );

        // Build JSON metadata
        string memory json = string(
            abi.encodePacked(
                '{"name":"Kairos Swap #',
                tokenId.toString(),
                '","description":"Interest Rate Swap Position on Kairos Protocol","attributes":[',
                attributes,
                "]}"
            )
        );

        return string(abi.encodePacked("data:application/json;base64,", Base64.encode(bytes(json))));
    }

    function _formatAmount(uint256 amount) internal pure returns (string memory) {
        return amount.toString();
    }

    function _formatRate(int256 rate) internal pure returns (string memory) {
        if (rate < 0) {
            return string(abi.encodePacked("-", uint256(-rate).toString()));
        }
        return uint256(rate).toString();
    }
}
