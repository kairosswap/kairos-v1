// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/SwapPositionWrapper.sol";
import "../contracts/interfaces/ISwapPositionWrapper.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";

/// @notice Test harness that exposes _creditKnownSettled for direct testing
contract SwapPositionWrapperHarness is SwapPositionWrapper {
    constructor(address _swapCore) SwapPositionWrapper(_swapCore) {}

    function exposed_creditKnownSettled(uint256 tokenId, bytes32 swapId) external {
        _creditKnownSettled(tokenId, swapId);
    }
}

/// @notice Base for callback-capable settlement tokens that reenter wrapper.settle() mid-transfer.
/// @dev Only public transfer() is hooked by subclasses, so the transferFrom pulls during buy/supply
///      do not trigger the reentry. 6 decimals to match the USDC-like default token.
abstract contract ReentrantTokenBase is ERC20 {
    SwapPositionWrapper public wrapper;
    uint256 public tokenIdToReenter;
    bool public armed;

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    /// @notice Arm a one-shot reentrant settle() on the next transfer to the wrapper.
    function arm(SwapPositionWrapper _wrapper, uint256 _tokenId) external {
        wrapper = _wrapper;
        tokenIdToReenter = _tokenId;
        armed = true;
    }
}

/// @notice Callback token whose armed transfer reenters settle() and then SUCCEEDS.
/// @dev Proves the wrapper defers crediting while a SwapCore call is in flight (isLocked()), so
///      the reentry neither locks the NFT at redeemable=0 nor credits from intermediate state — the
///      real payout is credited on the next (unlocked) call.
contract ReentrantSettleToken is ReentrantTokenBase {
    constructor() ERC20("Reentrant USDC", "rUSDC") {}

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (armed && to == address(wrapper)) {
            armed = false; // one-shot: avoid infinite recursion
            wrapper.settle(tokenIdToReenter);
        }
        return super.transfer(to, amount);
    }
}

/// @notice Worst-case callback token: the armed transfer reenters settle() and then returns false
///         WITHOUT moving tokens, forcing the escrow fallback.
/// @dev This is the scenario where a "write settlementPayouts before transfer" fix double-counts
///      (reentrant credit + escrow claim). Diff B must credit exactly once, via escrow, with no
///      double-count or wrapper insolvency.
contract ReentrantFailToken is ReentrantTokenBase {
    constructor() ERC20("Reentrant Fail", "rFAIL") {}

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (armed && to == address(wrapper)) {
            armed = false; // one-shot
            wrapper.settle(tokenIdToReenter);
            return false; // report failure after reentering, without moving tokens → escrow path
        }
        return super.transfer(to, amount);
    }
}

/// @notice Malicious NFT holder that runs code when it receives the redeem() payout.
/// @dev Models the I-09 attack: a contract holder uses the settlement-token transfer callback to
///      transfer the still-live NFT to a buyer mid-redeem. If the wrapper burns AFTER paying, the
///      trailing _burn destroys the token from the buyer (who paid for a now-worthless asset).
contract RedeemReentrant is IERC721Receiver {
    SwapPositionWrapper public immutable wrapper;
    uint256 public tokenId;
    address public victimBuyer;
    bool public attemptSale; // true: try to dump the NFT mid-payout; false: observe only
    bool public callbackFired;
    bool public nftExistedAtPayout;

    constructor(SwapPositionWrapper _wrapper) {
        wrapper = _wrapper;
    }

    function configure(uint256 _tokenId, address _victimBuyer, bool _attemptSale) external {
        tokenId = _tokenId;
        victimBuyer = _victimBuyer;
        attemptSale = _attemptSale;
    }

    function redeem() external {
        wrapper.redeem(tokenId);
    }

    /// @notice Invoked by the settlement token while delivering the redeem() payout.
    function onPayout() external {
        callbackFired = true;

        // Record whether the NFT still exists at the instant the payout is delivered.
        try wrapper.ownerOf(tokenId) returns (address) {
            nftExistedAtPayout = true;
        } catch {
            nftExistedAtPayout = false;
        }

        if (attemptSale) {
            // Sell the (pre-fix: still-live) NFT to a buyer. Post-fix the token is already
            // burned, so this reverts and unwinds the whole atomic redeem+sale.
            wrapper.transferFrom(address(this), victimBuyer, tokenId);
        }
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }
}

/// @notice ERC777-style settlement token: hands control to a contract recipient via onPayout()
///         after moving balances on transfer(). Models tokens that run payee code on receipt.
/// @dev Reuses ReentrantTokenBase only for the 6-decimal USDC-like shape and mint(); the redeem()
///      payout uses SafeERC20.safeTransfer -> transfer(), which is the hook point exercised here.
contract PayoutHookToken is ReentrantTokenBase {
    RedeemReentrant public hook;

    constructor() ERC20("Payout Hook", "rPHK") {}

    /// @notice Arm a one-shot recipient callback on the next transfer to `_hook`.
    function setHook(RedeemReentrant _hook) external {
        hook = _hook;
        armed = true;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        bool ok = super.transfer(to, amount);
        if (armed && address(hook) != address(0) && to == address(hook)) {
            armed = false; // one-shot
            hook.onPayout();
        }
        return ok;
    }
}

/// @notice Contract NFT holder for the L-13 test: when the settlement token hands it control during a
///         direct makePayment, it reenters redeem() while SwapCore is locked and records the outcome.
/// @dev The reentry is wrapped in try/catch so the outer settlement can still complete — letting the
///      test prove the position stays fully redeemable afterwards instead of being stranded.
contract LockedRedeemAttacker is IERC721Receiver {
    SwapPositionWrapper public immutable wrapper;
    uint256 public tokenId;
    bool public reentryAttempted;
    bool public reentryReverted;
    bytes4 public reentryRevertSelector;

    constructor(SwapPositionWrapper _wrapper) {
        wrapper = _wrapper;
    }

    function setTokenId(uint256 _tokenId) external {
        tokenId = _tokenId;
    }

    /// @notice Invoked by the settlement token mid-transfer (SwapCore.isLocked() == true).
    function reenterRedeem() external {
        reentryAttempted = true;
        try wrapper.redeem(tokenId) {
            reentryReverted = false;
        } catch (bytes memory reason) {
            reentryReverted = true;
            bytes4 sel;
            if (reason.length >= 4) {
                assembly {
                    sel := mload(add(reason, 0x20))
                }
            }
            reentryRevertSelector = sel;
        }
    }

    /// @notice Normal (post-settlement, unlocked) redemption by the holder.
    function redeem() external {
        wrapper.redeem(tokenId);
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }
}

/// @notice L-13 settlement token: during the buyer payout transfer of a DIRECT makePayment, it hands
///         control to a contract NFT holder so it can reenter redeem() while SwapCore holds its guard.
/// @dev At the reentry point swap.settled is already true but settlementPayouts is still 0 and
///      isLocked() == true. _creditKnownSettled() therefore defers (redeemable stays 0) — yet the rest
///      of redeem() would still delete the mappings and burn the NFT, permanently stranding the payout
///      the wrapper is about to receive. Deferral (I-03) alone does not cover this; redeem() must fail
///      closed while isLocked(). Reuses ReentrantTokenBase for the 6-decimal USDC-like shape + mint().
contract RedeemDuringSettlementToken is ReentrantTokenBase {
    LockedRedeemAttacker public attacker;

    constructor() ERC20("Redeem On Settle", "rRDS") {}

    /// @notice Arm a one-shot reentrant redeem() (via `_attacker`) on the next transfer to the wrapper.
    function armRedeem(SwapPositionWrapper _wrapper, LockedRedeemAttacker _attacker, uint256 _tokenId) external {
        wrapper = _wrapper;
        attacker = _attacker;
        tokenIdToReenter = _tokenId;
        armed = true;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (armed && to == address(wrapper)) {
            armed = false; // one-shot: avoid infinite recursion
            attacker.reenterRedeem();
        }
        return super.transfer(to, amount);
    }
}

/// @title SwapPositionWrapperTest
/// @notice Tests for the custodial SwapPositionWrapper NFT contract
contract SwapPositionWrapperTest is BaseTest {
    SwapPositionWrapperHarness public wrapper;

    // Events to test
    event PositionWrapped(uint256 indexed tokenId, bytes32 indexed swapId, address indexed owner);
    event PositionUnwrapped(uint256 indexed tokenId, bytes32 indexed swapId, address indexed owner);
    event PositionSettled(uint256 indexed tokenId, bytes32 indexed swapId, uint256 amount);
    event PositionRedeemed(uint256 indexed tokenId, bytes32 indexed swapId, uint256 amount, address indexed holder);

    function setUp() public override {
        super.setUp();

        // Deploy wrapper (harness exposes _creditKnownSettled for direct testing)
        wrapper = new SwapPositionWrapperHarness(address(swapCore));

        // Supply liquidity to markets
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _supplyCollateral(lp1, floatingMarketId, 1_000_000e6);
    }

    // ============ Helper: wrap a swap ============

    function _wrapSwap(address buyer, bytes32 swapId) internal returns (uint256 tokenId) {
        vm.prank(buyer);
        swapCore.setAuthorization(address(wrapper), true);
        vm.prank(buyer);
        tokenId = wrapper.wrap(swapId);
    }

    // ============ Constructor Tests ============

    function test_constructor_setsSwapCore() public view {
        assertEq(address(wrapper.swapCore()), address(swapCore));
    }

    function test_constructor_setsNameAndSymbol() public view {
        assertEq(wrapper.name(), "Kairos Swap Position");
        assertEq(wrapper.symbol(), "KSWAP");
    }

    function test_constructor_revertsOnZeroAddress() public {
        vm.expectRevert(ISwapPositionWrapper.ZeroAddress.selector);
        new SwapPositionWrapper(address(0));
    }

    // ============ Wrap Tests ============

    function test_wrap_mintsNFTAndTakesCustody() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        uint256 tokenId = _wrapSwap(buyer1, swapId);

        // NFT minted to caller
        assertEq(tokenId, 1);
        assertEq(wrapper.ownerOf(tokenId), buyer1);
        assertEq(wrapper.tokenIdToSwapId(tokenId), swapId);
        assertEq(wrapper.swapIdToTokenId(swapId), tokenId);
        assertTrue(wrapper.isWrapped(swapId));

        // Wrapper now owns the swap in SwapCore (custodial)
        (, address userAddress, , , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        assertEq(userAddress, address(wrapper));
    }

    function test_wrap_cachesTokenAddress() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        uint256 tokenId = _wrapSwap(buyer1, swapId);

        assertEq(wrapper.positionToken(tokenId), address(token));
    }

    function test_wrap_emitsEvent() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        vm.prank(buyer1);
        swapCore.setAuthorization(address(wrapper), true);

        vm.expectEmit(true, true, true, true);
        emit PositionWrapped(1, swapId, buyer1);

        vm.prank(buyer1);
        wrapper.wrap(swapId);
    }

    function test_wrap_revertsIfNotOwner() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        vm.prank(buyer2);
        swapCore.setAuthorization(address(wrapper), true);

        vm.prank(buyer2);
        vm.expectRevert(ISwapPositionWrapper.NotSwapOwner.selector);
        wrapper.wrap(swapId);
    }

    function test_wrap_revertsIfNotAuthorized() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        vm.prank(buyer1);
        vm.expectRevert(ISwapPositionWrapper.WrapperNotAuthorized.selector);
        wrapper.wrap(swapId);
    }

    function test_wrap_revertsIfAlreadyWrapped() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        _wrapSwap(buyer1, swapId);

        vm.prank(buyer1);
        vm.expectRevert(ISwapPositionWrapper.SwapAlreadyWrapped.selector);
        wrapper.wrap(swapId);
    }

    function test_wrap_revertsIfSwapDoesNotExist() public {
        vm.prank(buyer1);
        swapCore.setAuthorization(address(wrapper), true);

        vm.prank(buyer1);
        vm.expectRevert(ISwapPositionWrapper.SwapDoesNotExist.selector);
        wrapper.wrap(bytes32(uint256(1)));
    }

    function test_wrap_revertsIfSwapSettled() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        vm.prank(buyer1);
        swapCore.setAuthorization(address(wrapper), true);

        vm.prank(buyer1);
        vm.expectRevert(ISwapPositionWrapper.SwapSettled.selector);
        wrapper.wrap(swapId);
    }

    // ============ Unwrap Tests ============

    function test_unwrap_returnsSwapAndBurnsNFT() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        vm.prank(buyer1);
        wrapper.unwrap(tokenId);

        // NFT burned
        vm.expectRevert();
        wrapper.ownerOf(tokenId);

        // Swap returned to buyer1
        (, address userAddress, , , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        assertEq(userAddress, buyer1);

        // Mappings cleared
        assertEq(wrapper.tokenIdToSwapId(tokenId), bytes32(0));
        assertFalse(wrapper.isWrapped(swapId));
    }

    function test_unwrap_emitsEvent() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        vm.expectEmit(true, true, true, true);
        emit PositionUnwrapped(tokenId, swapId, buyer1);

        vm.prank(buyer1);
        wrapper.unwrap(tokenId);
    }

    function test_unwrap_revertsIfNotOwner() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        vm.prank(buyer2);
        vm.expectRevert(ISwapPositionWrapper.NotTokenOwner.selector);
        wrapper.unwrap(tokenId);
    }

    function test_unwrap_revertsIfSettled() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle via wrapper
        wrapper.settle(tokenId);

        vm.prank(buyer1);
        vm.expectRevert(ISwapPositionWrapper.SwapSettled.selector);
        wrapper.unwrap(tokenId);
    }

    // ============ Transfer Tests (Pure ERC721) ============

    function test_transfer_pureERC721_noAuthRequired() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        // buyer2 does NOT need to authorize the wrapper
        vm.prank(buyer1);
        wrapper.transferFrom(buyer1, buyer2, tokenId);

        assertEq(wrapper.ownerOf(tokenId), buyer2);

        // Swap still owned by wrapper in SwapCore (custodial)
        (, address userAddress, , , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        assertEq(userAddress, address(wrapper));
    }

    function test_transfer_recipientCanTransferOnward() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        // Transfer to buyer2
        vm.prank(buyer1);
        wrapper.transferFrom(buyer1, buyer2, tokenId);

        // buyer2 can transfer to lp1 without authorizing the wrapper
        vm.prank(buyer2);
        wrapper.transferFrom(buyer2, lp1, tokenId);

        assertEq(wrapper.ownerOf(tokenId), lp1);
    }

    // ============ Settle Tests ============

    function test_settle_creditsFundsToWrapper() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Anyone can settle
        wrapper.settle(tokenId);

        // Funds credited to tokenId
        uint256 amount = wrapper.redeemable(tokenId);
        assertGt(amount, 0, "redeemable should be > 0");

        // Swap is settled in SwapCore
        (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        assertTrue(settled);

        // NFT still exists (not burned)
        assertEq(wrapper.ownerOf(tokenId), buyer1);
    }

    function test_settle_isPermissionless() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Random address can settle
        vm.prank(buyer2);
        wrapper.settle(tokenId);

        (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        assertTrue(settled);
    }

    function test_settle_emitsEventWithAmount() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Just check the event is emitted with the right tokenId and swapId
        vm.expectEmit(true, true, false, false);
        emit PositionSettled(tokenId, swapId, 0);

        wrapper.settle(tokenId);
    }

    // ============ External Settlement Tests ============

    function test_settle_worksWhenExternallySettled() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // External caller settles directly via SwapCore (LP/keeper scenario)
        _settleSwap(swapId);

        // Verify funds arrived at wrapper but redeemable is still 0
        assertEq(wrapper.redeemable(tokenId), 0, "redeemable should be 0 before settle()");

        // Verify swap is settled in SwapCore
        (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        assertTrue(settled, "swap should be settled");

        // Now call wrapper.settle() — should credit via settlementPayouts, not revert
        wrapper.settle(tokenId);

        // Funds now credited
        uint256 amount = wrapper.redeemable(tokenId);
        assertGt(amount, 0, "redeemable should be > 0 after settle()");

        // Verify it matches what SwapCore recorded
        uint256 recorded = swapCore.settlementPayouts(swapId);
        assertEq(amount, recorded, "redeemable should match settlementPayouts");
    }

    /// @dev Creates a market denominated in `tok`, seeds LP liquidity, opens a buyer position and
    ///      wraps it. Returns the swapId and wrapped tokenId. Buyer1 keeps the NFT.
    function _wrapPositionInCallbackToken(
        ReentrantTokenBase tok
    ) internal returns (bytes32 swapId, uint256 tokenId) {
        (bytes32 rMarketId, ) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(tok),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        tok.mint(lp1, 1_000_000e6);
        vm.prank(lp1);
        tok.approve(address(swapCore), 1_000_000e6);
        vm.prank(lp1);
        swapCore.supplyCollateral(rMarketId, 1_000_000e6, lp1, 0);

        uint256 notional = 100_000e6;
        tok.mint(buyer1, notional);
        vm.prank(buyer1);
        tok.approve(address(swapCore), notional);
        vm.prank(buyer1);
        swapId = swapCore.buySwap(rMarketId, notional, buyer1, type(int256).max, 0, type(uint256).max);

        vm.prank(buyer1);
        swapCore.setAuthorization(address(wrapper), true);
        vm.prank(buyer1);
        tokenId = wrapper.wrap(swapId);
    }

    /// @notice Reentrancy fix (I-03): a callback token that reenters settle() during the buyer
    ///         payout transfer (settled==true, transfer succeeds) must not lock the NFT.
    /// @dev The wrapper defers crediting while SwapCore.isLocked(), so the mid-settlement reentry
    ///      records nothing; the real payout is credited on the next (unlocked) call. Pre-fix, the
    ///      reentry observed settlementPayouts==0 and locked the NFT at redeemable=0 forever.
    function test_settle_reentrantDuringSettlementCreditsRealPayout() public {
        ReentrantSettleToken rtoken = new ReentrantSettleToken();
        (bytes32 swapId, uint256 tokenId) = _wrapPositionInCallbackToken(rtoken);

        // Arm the reentrancy, then settle externally (third-party makePayment, not via wrapper).
        rtoken.arm(wrapper, tokenId);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        uint256 expectedPayout = swapCore.settlementPayouts(swapId);
        assertGt(expectedPayout, 0, "payout should be positive");
        assertTrue(rtoken.armed() == false, "reentrancy should have fired");

        // The in-settlement reentry was deferred: the NFT is neither credited nor locked.
        assertEq(wrapper.redeemable(tokenId), 0, "credit deferred during settlement");

        // A normal settle() afterwards (no longer mid-settlement) credits the real payout.
        wrapper.settle(tokenId);
        assertEq(wrapper.redeemable(tokenId), expectedPayout, "credited real payout after settlement");

        // And the holder can actually withdraw the full amount.
        uint256 balBefore = rtoken.balanceOf(buyer1);
        vm.prank(buyer1);
        wrapper.redeem(tokenId);
        assertEq(rtoken.balanceOf(buyer1) - balBefore, expectedPayout, "holder redeems full payout");
    }

    /// @notice Reentrancy fix (I-03), escrow variant: a callback token that reenters settle() and
    ///         then returns false (forcing escrow) must credit the payout exactly once.
    /// @dev This is the case a "write settlementPayouts before transfer" fix would double-count
    ///      (reentrant credit + escrow claim). Deferral-on-isLocked() avoids it entirely: the
    ///      reentry records nothing, and the payout flows once through escrow.
    function test_settle_reentrantWithFailedTransfer_noDoubleCredit() public {
        ReentrantFailToken rtoken = new ReentrantFailToken();
        (bytes32 swapId, uint256 tokenId) = _wrapPositionInCallbackToken(rtoken);

        rtoken.arm(wrapper, tokenId);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        // Transfer "failed" → funds escrowed, not paid out; the reentry credited nothing.
        uint256 escrowed = swapCore.escrowedCollateral(swapId);
        assertGt(escrowed, 0, "funds should be escrowed");
        assertEq(swapCore.settlementPayouts(swapId), 0, "no direct payout recorded");
        assertEq(wrapper.redeemable(tokenId), 0, "reentry must not have credited");
        assertTrue(rtoken.armed() == false, "reentrancy should have fired");

        // Redeem is blocked until escrow is claimed; claiming credits the payout exactly once.
        vm.prank(buyer1);
        vm.expectRevert(ISwapPositionWrapper.EscrowPending.selector);
        wrapper.redeem(tokenId);

        wrapper.claimEscrow(tokenId);
        assertEq(wrapper.redeemable(tokenId), escrowed, "escrow credited exactly once (no double-count)");

        // Holder withdraws exactly the escrowed amount and the wrapper is left solvent (no leftover).
        uint256 balBefore = rtoken.balanceOf(buyer1);
        vm.prank(buyer1);
        wrapper.redeem(tokenId);
        assertEq(rtoken.balanceOf(buyer1) - balBefore, escrowed, "holder redeems escrowed amount once");
        assertEq(rtoken.balanceOf(address(wrapper)), 0, "wrapper left with no stranded balance");
    }

    /// @notice Reentrancy fix (I-03), liquidation path: liquidateSwap force-settles a wrapped
    ///         position and pays its owner (the wrapper) — the SAME settled-before-settlementPayouts-
    ///         write window as makePayment. A callback reentering settle() here must not lock the NFT.
    /// @dev liquidateSwap is also nonReentrant, so isLocked() covers it. The Diff A pre-write fix
    ///      lived only in Utils.settleSwap and would NOT have protected this path.
    function test_liquidate_reentrantDuringLiquidationCreditsRealPayout() public {
        ReentrantSettleToken rtoken = new ReentrantSettleToken();
        (bytes32 swapId, uint256 tokenId) = _wrapPositionInCallbackToken(rtoken);

        // BUY_FIXED buyer receives floating; spiking the reference rate makes the pool owe the buyer
        // enough to be pool-liquidatable, so the wrapper receives a payout — the reentrancy point.
        (bytes32 marketId, , , , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        _setOracleRate(referenceRateOracle, 0.95e18); // 5% → 95%
        swapCore.updateMarketRateIndex(marketId);

        // Arm the reentrancy and liquidate (permissionless third-party call, not via wrapper).
        rtoken.arm(wrapper, tokenId);
        swapCore.liquidateSwap(swapId);

        uint256 expectedPayout = swapCore.settlementPayouts(swapId);
        assertGt(expectedPayout, 0, "pool-liquidated buyer should receive a payout");
        assertTrue(rtoken.armed() == false, "reentrancy should have fired");

        // The in-liquidation reentry was deferred: the NFT is neither credited nor locked.
        assertEq(wrapper.redeemable(tokenId), 0, "credit deferred during liquidation");

        // A normal settle() afterwards (no longer mid-liquidation) credits the real payout.
        wrapper.settle(tokenId);
        assertEq(wrapper.redeemable(tokenId), expectedPayout, "credited real payout after liquidation");

        uint256 balBefore = rtoken.balanceOf(buyer1);
        vm.prank(buyer1);
        wrapper.redeem(tokenId);
        assertEq(rtoken.balanceOf(buyer1) - balBefore, expectedPayout, "holder redeems full payout");
    }

    /// @notice I-09: redeem() burns the NFT BEFORE paying out, so a callback-capable settlement
    ///         token cannot transfer the still-live NFT during the payout. With burn-after-pay, a
    ///         malicious holder could redeem the funds and atomically sell the NFT to a buyer, whom
    ///         the trailing _burn would then leave holding a destroyed token.
    function test_redeem_burnsBeforePayout_nftCannotBeSoldInCallback() public {
        PayoutHookToken htoken = new PayoutHookToken();
        (, uint256 tokenId) = _wrapPositionInCallbackToken(htoken);

        // Move the NFT to a malicious holder contract that will try to dump it mid-payout.
        RedeemReentrant attacker = new RedeemReentrant(wrapper);
        vm.prank(buyer1);
        wrapper.transferFrom(buyer1, address(attacker), tokenId);

        // Settle so there is a payout to redeem.
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        wrapper.settle(tokenId);
        assertGt(wrapper.redeemable(tokenId), 0, "should have a payout to redeem");

        // Arm the attack: during the payout callback, sell the NFT to buyer2.
        attacker.configure(tokenId, buyer2, true);
        htoken.setHook(attacker);

        // Post-fix: NFT is already burned when the payout fires, so the in-callback transferFrom
        // hits a nonexistent token and reverts the whole redeem(). Pre-fix this would succeed and
        // buyer2 would be left with a token that redeem()'s trailing _burn destroys.
        vm.expectRevert();
        attacker.redeem();

        // The atomic redeem+sale fully unwound: nothing moved.
        assertEq(wrapper.ownerOf(tokenId), address(attacker), "attacker still owns the NFT");
        assertEq(wrapper.balanceOf(buyer2), 0, "victim never received the NFT");
        assertEq(htoken.balanceOf(address(attacker)), 0, "no payout was delivered");
    }

    /// @notice I-09 (ordering proof): the redeem() payout callback observes the NFT already burned,
    ///         confirming checks-effects-interactions. An honest contract holder still redeems fully.
    function test_redeem_burnsBeforePayout_tokenAlreadyGoneAtCallback() public {
        PayoutHookToken htoken = new PayoutHookToken();
        (, uint256 tokenId) = _wrapPositionInCallbackToken(htoken);

        RedeemReentrant holder = new RedeemReentrant(wrapper);
        vm.prank(buyer1);
        wrapper.transferFrom(buyer1, address(holder), tokenId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        wrapper.settle(tokenId);
        uint256 payout = wrapper.redeemable(tokenId);
        assertGt(payout, 0, "should have a payout to redeem");

        // Observe-only: do not sell, just record NFT existence at payout time.
        holder.configure(tokenId, address(0), false);
        htoken.setHook(holder);

        holder.redeem();

        // The payout callback fired, and the NFT was already burned by then (CEI).
        assertTrue(holder.callbackFired(), "payout callback should have fired");
        assertFalse(holder.nftExistedAtPayout(), "NFT must be burned before the payout is delivered");

        // Honest redemption still completes end-to-end.
        assertEq(htoken.balanceOf(address(holder)), payout, "holder received the full payout");
        vm.expectRevert();
        wrapper.ownerOf(tokenId); // burned
    }

    /// @notice L-13: a callback-capable settlement token must not be able to reenter redeem() from a
    ///         contract NFT holder during a direct makePayment, burn the NFT while crediting is deferred,
    ///         and strand the payout. The isLocked() guard makes the in-settlement redeem() fail closed.
    /// @dev Distinct from the I-03 settle() reentry (which only defers crediting and mutates nothing
    ///      destructive): redeem() also deletes the mappings and burns the NFT, so deferral alone is
    ///      insufficient. Pre-fix, the reentrant redeem() would succeed (redeemable==0), burn the token,
    ///      and leave settlementPayouts>0 unrecoverable. Post-fix it reverts CoreLocked and the holder
    ///      redeems the full payout once SwapCore releases its guard.
    function test_redeem_reentrantDuringSettlementRevertsAndPreservesPayout() public {
        RedeemDuringSettlementToken rtoken = new RedeemDuringSettlementToken();
        (bytes32 swapId, uint256 tokenId) = _wrapPositionInCallbackToken(rtoken);

        // Move the NFT to a contract holder that will reenter redeem() mid-settlement.
        LockedRedeemAttacker attacker = new LockedRedeemAttacker(wrapper);
        attacker.setTokenId(tokenId);
        vm.prank(buyer1);
        wrapper.transferFrom(buyer1, address(attacker), tokenId);

        // Arm the reentrancy and settle externally (third-party makePayment, not via the wrapper, so
        // the wrapper's own nonReentrant guard is NOT held — only SwapCore.isLocked() stands between
        // the token callback and a destructive redeem()).
        rtoken.armRedeem(wrapper, attacker, tokenId);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        // The reentry fired and was rejected with CoreLocked — and settlement still completed.
        assertTrue(attacker.reentryAttempted(), "reentrant redeem should have fired");
        assertTrue(attacker.reentryReverted(), "reentrant redeem must revert while SwapCore is locked");
        assertEq(
            attacker.reentryRevertSelector(),
            ISwapPositionWrapper.CoreLocked.selector,
            "reentry must revert with CoreLocked"
        );
        assertTrue(rtoken.armed() == false, "reentrancy hook should have fired once");

        // The NFT and its mappings survived: nothing was burned or deleted mid-settlement.
        assertEq(wrapper.ownerOf(tokenId), address(attacker), "NFT must not be burned by the reentry");
        assertEq(wrapper.tokenIdToSwapId(tokenId), swapId, "tokenId->swapId mapping intact");
        assertEq(wrapper.swapIdToTokenId(swapId), tokenId, "swapId->tokenId mapping intact");

        // The real payout was recorded and is sitting in the wrapper, fully recoverable.
        uint256 expectedPayout = swapCore.settlementPayouts(swapId);
        assertGt(expectedPayout, 0, "settlement payout should be positive");

        // Now (unlocked) the holder redeems normally and receives the full payout; nothing stranded.
        uint256 balBefore = rtoken.balanceOf(address(attacker));
        attacker.redeem();
        assertEq(
            rtoken.balanceOf(address(attacker)) - balBefore,
            expectedPayout,
            "holder redeems full payout after settlement"
        );
        assertEq(rtoken.balanceOf(address(wrapper)), 0, "wrapper left with no stranded balance");

        // NFT now burned by the legitimate redeem.
        vm.expectRevert();
        wrapper.ownerOf(tokenId);
    }

    function test_settle_isIdempotent() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle once
        wrapper.settle(tokenId);
        uint256 firstAmount = wrapper.redeemable(tokenId);
        assertGt(firstAmount, 0);

        // Settle again — should not double-credit
        wrapper.settle(tokenId);
        uint256 secondAmount = wrapper.redeemable(tokenId);
        assertEq(firstAmount, secondAmount, "should not double-credit");
    }

    function test_redeem_autoCreditsIfSettleNeverCalled() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // External caller settles directly
        _settleSwap(swapId);

        // Skip calling wrapper.settle() entirely — go straight to redeem
        uint256 buyer1BalBefore = token.balanceOf(buyer1);

        vm.prank(buyer1);
        wrapper.redeem(tokenId);

        // Buyer received funds (auto-credited via _creditKnownSettled in redeem)
        uint256 buyer1BalAfter = token.balanceOf(buyer1);
        assertGt(buyer1BalAfter - buyer1BalBefore, 0, "buyer should receive funds");

        // NFT burned
        vm.expectRevert();
        wrapper.ownerOf(tokenId);
    }

    function test_settleBatch_handlesExternallySettled() public {
        bytes32 swapId1 = _buySwap(buyer1, fixedMarketId, 100_000e6);
        bytes32 swapId2 = _buySwap(buyer1, fixedMarketId, 100_000e6);

        uint256 tokenId1 = _wrapSwap(buyer1, swapId1);
        uint256 tokenId2 = _wrapSwap(buyer1, swapId2);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle swapId1 externally
        _settleSwap(swapId1);

        // Batch settle both — one externally settled, one not
        uint256[] memory tokenIds = new uint256[](2);
        tokenIds[0] = tokenId1;
        tokenIds[1] = tokenId2;

        wrapper.settleBatch(tokenIds);

        // Both should be credited
        assertGt(wrapper.redeemable(tokenId1), 0, "token1 redeemable");
        assertGt(wrapper.redeemable(tokenId2), 0, "token2 redeemable");
    }

    function test_settlementPayouts_setBySwapCore() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Verify payout is 0 before settlement
        assertEq(swapCore.settlementPayouts(swapId), 0);

        // Settle
        _settleSwap(swapId);

        // Verify payout is recorded
        uint256 payout = swapCore.settlementPayouts(swapId);
        assertGt(payout, 0, "settlementPayouts should be set after makePayment");
    }

    // ============ SettleBatch Tests ============

    function test_settleBatch_settlesMultiplePositions() public {
        bytes32 swapId1 = _buySwap(buyer1, fixedMarketId, 100_000e6);
        bytes32 swapId2 = _buySwap(buyer1, fixedMarketId, 200_000e6);
        bytes32 swapId3 = _buySwap(buyer1, fixedMarketId, 50_000e6);

        uint256 tokenId1 = _wrapSwap(buyer1, swapId1);
        uint256 tokenId2 = _wrapSwap(buyer1, swapId2);
        uint256 tokenId3 = _wrapSwap(buyer1, swapId3);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256[] memory tokenIds = new uint256[](3);
        tokenIds[0] = tokenId1;
        tokenIds[1] = tokenId2;
        tokenIds[2] = tokenId3;

        wrapper.settleBatch(tokenIds);

        // All positions settled with funds credited
        assertGt(wrapper.redeemable(tokenId1), 0, "token1 redeemable");
        assertGt(wrapper.redeemable(tokenId2), 0, "token2 redeemable");
        assertGt(wrapper.redeemable(tokenId3), 0, "token3 redeemable");

        // Larger notional should produce larger redeemable (same market, same term)
        assertGt(wrapper.redeemable(tokenId2), wrapper.redeemable(tokenId1), "token2 > token1");
    }

    function test_settleBatch_skipsInvalidAndAlreadySettled() public {
        bytes32 swapId1 = _buySwap(buyer1, fixedMarketId, 100_000e6);
        bytes32 swapId2 = _buySwap(buyer1, fixedMarketId, 100_000e6);

        uint256 tokenId1 = _wrapSwap(buyer1, swapId1);
        uint256 tokenId2 = _wrapSwap(buyer1, swapId2);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle tokenId1 individually first
        wrapper.settle(tokenId1);
        uint256 redeemable1 = wrapper.redeemable(tokenId1);

        // Batch includes: already-settled token, valid token, non-existent token (999)
        uint256[] memory tokenIds = new uint256[](3);
        tokenIds[0] = tokenId1; // already settled — should skip
        tokenIds[1] = tokenId2; // valid — should settle
        tokenIds[2] = 999; // not wrapped — should skip

        wrapper.settleBatch(tokenIds);

        // tokenId1 redeemable unchanged (skipped)
        assertEq(wrapper.redeemable(tokenId1), redeemable1, "token1 unchanged");
        // tokenId2 settled
        assertGt(wrapper.redeemable(tokenId2), 0, "token2 settled");
    }

    function test_settleBatch_creditsExternallySettledPayout() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle externally (not through the wrapper)
        _settleSwap(swapId);

        // Confirm SwapCore recorded a payout
        uint256 expectedPayout = swapCore.settlementPayouts(swapId);
        assertGt(expectedPayout, 0, "settlementPayouts should be non-zero");

        // Wrapper has not credited yet
        assertEq(wrapper.redeemable(tokenId), 0, "not yet credited");

        // settleBatch should pick up the externally-settled swap and credit it
        uint256[] memory tokenIds = new uint256[](1);
        tokenIds[0] = tokenId;
        wrapper.settleBatch(tokenIds);

        // Redeemable must match the payout recorded by SwapCore
        assertEq(wrapper.redeemable(tokenId), expectedPayout, "redeemable matches settlementPayouts");
    }

    function test_settleBatch_isPermissionless() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256[] memory tokenIds = new uint256[](1);
        tokenIds[0] = tokenId;

        // Random address can batch-settle
        vm.prank(buyer2);
        wrapper.settleBatch(tokenIds);

        assertGt(wrapper.redeemable(tokenId), 0);
    }

    // ============ ExitEarly Tests ============

    function test_exitEarly_creditsAndSettles() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        vm.prank(buyer1);
        wrapper.exitEarly(tokenId, 0);

        // Swap settled
        (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        assertTrue(settled);

        // NFT still exists
        assertEq(wrapper.ownerOf(tokenId), buyer1);

        // Funds credited
        assertGt(wrapper.redeemable(tokenId), 0);
    }

    function test_exitEarly_revertsIfNotOwner() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        vm.prank(buyer2);
        vm.expectRevert(ISwapPositionWrapper.NotTokenOwner.selector);
        wrapper.exitEarly(tokenId, 0);
    }

    // ============ ClaimEscrow Tests ============

    function test_claimEscrow_revertsIfNotWrapped() public {
        vm.expectRevert(ISwapPositionWrapper.SwapNotWrapped.selector);
        wrapper.claimEscrow(999);
    }

    function test_claimEscrow_revertsIfNoEscrow() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        // No escrow exists — SwapCore.claimEscrow should revert
        vm.expectRevert();
        wrapper.claimEscrow(tokenId);
    }

    function test_redeem_revertsIfEscrowPending() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle normally
        wrapper.settle(tokenId);

        // Mock escrowedCollateral to return non-zero (simulates failed transfer at settlement)
        vm.mockCall(
            address(swapCore),
            abi.encodeWithSelector(bytes4(keccak256("escrowedCollateral(bytes32)")), swapId),
            abi.encode(uint256(1000e6))
        );

        // Redeem should revert because escrow is pending
        vm.prank(buyer1);
        vm.expectRevert(ISwapPositionWrapper.EscrowPending.selector);
        wrapper.redeem(tokenId);

        // Clear mock
        vm.clearMockedCalls();

        // Now redeem should succeed (no escrow in real state)
        vm.prank(buyer1);
        wrapper.redeem(tokenId);
    }

    // ============ Redeem Tests ============

    function test_redeem_transfersFundsAndBurns() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle first
        wrapper.settle(tokenId);
        uint256 redeemableAmount = wrapper.redeemable(tokenId);
        assertGt(redeemableAmount, 0);

        uint256 buyer1BalBefore = token.balanceOf(buyer1);

        // Redeem
        vm.prank(buyer1);
        wrapper.redeem(tokenId);

        // Funds transferred
        uint256 buyer1BalAfter = token.balanceOf(buyer1);
        assertEq(buyer1BalAfter - buyer1BalBefore, redeemableAmount);

        // NFT burned
        vm.expectRevert();
        wrapper.ownerOf(tokenId);

        // Mappings cleared
        assertFalse(wrapper.isWrapped(swapId));
        assertEq(wrapper.redeemable(tokenId), 0);
    }

    function test_redeem_revertsIfNotOwner() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        wrapper.settle(tokenId);

        vm.prank(buyer2);
        vm.expectRevert(ISwapPositionWrapper.NotTokenOwner.selector);
        wrapper.redeem(tokenId);
    }

    function test_redeem_revertsIfNotSettled() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        vm.prank(buyer1);
        vm.expectRevert(ISwapPositionWrapper.SwapNotSettled.selector);
        wrapper.redeem(tokenId);
    }

    // ============ Full Bearer Flow ============

    function test_fullFlow_wrapTransferSettleRedeem() public {
        // 1. buyer1 wraps
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        // 2. Transfer to buyer2 (no authorization needed)
        vm.prank(buyer1);
        wrapper.transferFrom(buyer1, buyer2, tokenId);
        assertEq(wrapper.ownerOf(tokenId), buyer2);

        // 3. Advance to expiry and settle
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        wrapper.settle(tokenId);

        // Funds are in the wrapper, credited to tokenId
        uint256 redeemableAmount = wrapper.redeemable(tokenId);
        assertGt(redeemableAmount, 0);

        // 4. buyer2 redeems
        uint256 buyer1BalBefore = token.balanceOf(buyer1);
        uint256 buyer2BalBefore = token.balanceOf(buyer2);

        vm.prank(buyer2);
        wrapper.redeem(tokenId);

        // buyer2 received funds, buyer1 did not
        assertEq(token.balanceOf(buyer1), buyer1BalBefore, "buyer1 should not receive funds");
        assertEq(token.balanceOf(buyer2) - buyer2BalBefore, redeemableAmount, "buyer2 should receive redeemable");

        // NFT burned
        vm.expectRevert();
        wrapper.ownerOf(tokenId);
    }

    function test_fullFlow_wrapTransferExitEarlyRedeem() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        // Transfer to buyer2
        vm.prank(buyer1);
        wrapper.transferFrom(buyer1, buyer2, tokenId);

        // buyer2 exits early
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        vm.prank(buyer2);
        wrapper.exitEarly(tokenId, 0);

        // buyer2 redeems
        uint256 buyer2BalBefore = token.balanceOf(buyer2);
        vm.prank(buyer2);
        wrapper.redeem(tokenId);

        assertGt(token.balanceOf(buyer2) - buyer2BalBefore, 0, "buyer2 should receive funds");
    }

    // ============ View Functions Tests ============

    function test_getWrappedSwapDetails_returnsCorrectDetails() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        (
            bytes32 returnedSwapId,
            bytes32 marketId,
            uint256 collateralBalance,
            uint256 notionalAmount,
            int256 swapRate,
            uint256 entryTimestamp,
            bool settled
        ) = wrapper.getWrappedSwapDetails(tokenId);

        assertEq(returnedSwapId, swapId);
        assertEq(marketId, fixedMarketId);
        assertGt(collateralBalance, 0);
        assertEq(notionalAmount, 100_000e6);
        assertGt(swapRate, 0);
        assertEq(entryTimestamp, block.timestamp);
        assertFalse(settled);
    }

    // ============ TokenURI Tests ============

    function test_tokenURI_returnsBase64JSON() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        string memory uri = wrapper.tokenURI(tokenId);

        assertTrue(bytes(uri).length > 29);
        assertEq(_substring(uri, 0, 29), "data:application/json;base64,");
    }

    function test_tokenURI_revertsIfNotWrapped() public {
        vm.expectRevert(ISwapPositionWrapper.SwapNotWrapped.selector);
        wrapper.tokenURI(999);
    }

    /// @notice L-16: a BUY_FIXED position renders its traded rate from swapRate.
    function test_tokenURI_buyFixed_rendersSwapRate() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        (, , , , , , , int256 swapRate, , , , , , ) = swapCore.swapPositions(swapId);
        assertGt(swapRate, 0, "BUY_FIXED stores a live swapRate");

        string memory json = _decodeTokenURI(wrapper.tokenURI(tokenId));

        assertTrue(
            _contains(json, '{"trait_type":"Position Type","value":"Buy Fixed"}'),
            "metadata must identify the position as BUY_FIXED"
        );
        assertTrue(
            _contains(json, _rateAttribute(swapRate)),
            "BUY_FIXED Swap Rate must render the stored swapRate"
        );
    }

    /// @notice L-16: a BUY_FLOATING position stores swapRate == 0 (its floating leg is derived at
    ///         settlement), so the metadata must render the fixed leg held in baseRate instead of 0.
    function test_tokenURI_buyFloating_rendersBaseRateNotZero() public {
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        (, , , , , , int256 baseRate, int256 swapRate, , , , , , ) = swapCore.swapPositions(swapId);
        assertEq(swapRate, 0, "BUY_FLOATING stores swapRate == 0 by convention");
        assertGt(baseRate, 0, "BUY_FLOATING carries its fixed leg in baseRate");

        string memory json = _decodeTokenURI(wrapper.tokenURI(tokenId));

        assertTrue(
            _contains(json, '{"trait_type":"Position Type","value":"Buy Floating"}'),
            "metadata must identify the position as BUY_FLOATING"
        );
        assertTrue(
            _contains(json, _rateAttribute(baseRate)),
            "BUY_FLOATING Swap Rate must render baseRate"
        );
        assertFalse(
            _contains(json, '{"trait_type":"Swap Rate","value":"0"}'),
            "BUY_FLOATING must not report a zero Swap Rate"
        );
    }

    // ============ Balance Tests ============

    function test_balanceOf_tracksCorrectly() public {
        bytes32 swapId1 = _buySwap(buyer1, fixedMarketId, 100_000e6);
        bytes32 swapId2 = _buySwap(buyer1, floatingMarketId, 100_000e6);

        vm.prank(buyer1);
        swapCore.setAuthorization(address(wrapper), true);

        assertEq(wrapper.balanceOf(buyer1), 0);

        vm.prank(buyer1);
        wrapper.wrap(swapId1);
        assertEq(wrapper.balanceOf(buyer1), 1);

        vm.prank(buyer1);
        wrapper.wrap(swapId2);
        assertEq(wrapper.balanceOf(buyer1), 2);
    }

    // ============ _creditKnownSettled Path Tests ============
    // _creditKnownSettled is the single crediting helper for the wrapper.
    // Each caller (settle, exitEarly, redeem, settleBatch) already knows settlement
    // status, so the helper skips the redundant swapCore.swapPositions() read.

    function test_settle_creditsExactSettlementPayoutAmount() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        wrapper.settle(tokenId);

        uint256 redeemableAmount = wrapper.redeemable(tokenId);
        uint256 recorded = swapCore.settlementPayouts(swapId);
        assertEq(redeemableAmount, recorded, "settle: redeemable must match settlementPayouts exactly");
        assertGt(redeemableAmount, 0, "settle: payout should be non-zero");
    }

    function test_exitEarly_creditsExactSettlementPayoutAmount() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        vm.prank(buyer1);
        wrapper.exitEarly(tokenId, 0);

        uint256 redeemableAmount = wrapper.redeemable(tokenId);
        uint256 recorded = swapCore.settlementPayouts(swapId);
        assertEq(redeemableAmount, recorded, "exitEarly: redeemable must match settlementPayouts exactly");
        assertGt(redeemableAmount, 0, "exitEarly: payout should be non-zero");
    }

    function test_redeem_autoCreditsExactAmountWithoutSettle() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle externally — wrapper.settle() never called
        _settleSwap(swapId);

        uint256 recorded = swapCore.settlementPayouts(swapId);
        assertGt(recorded, 0, "settlement payout should be non-zero");

        uint256 buyer1BalBefore = token.balanceOf(buyer1);

        // redeem auto-credits via _creditKnownSettled
        vm.prank(buyer1);
        wrapper.redeem(tokenId);

        uint256 received = token.balanceOf(buyer1) - buyer1BalBefore;
        assertEq(received, recorded, "redeem: transferred amount must match settlementPayouts exactly");
    }

    function test_settleBatch_creditsExactAmountsForEachPosition() public {
        bytes32 swapId1 = _buySwap(buyer1, fixedMarketId, 100_000e6);
        bytes32 swapId2 = _buySwap(buyer1, fixedMarketId, 200_000e6);

        uint256 tokenId1 = _wrapSwap(buyer1, swapId1);
        uint256 tokenId2 = _wrapSwap(buyer1, swapId2);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256[] memory tokenIds = new uint256[](2);
        tokenIds[0] = tokenId1;
        tokenIds[1] = tokenId2;

        wrapper.settleBatch(tokenIds);

        assertEq(
            wrapper.redeemable(tokenId1),
            swapCore.settlementPayouts(swapId1),
            "batch token1: redeemable must match settlementPayouts"
        );
        assertEq(
            wrapper.redeemable(tokenId2),
            swapCore.settlementPayouts(swapId2),
            "batch token2: redeemable must match settlementPayouts"
        );
    }

    function test_settle_thenRedeem_noDoubleCredit() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // settle() credits via _creditKnownSettled
        wrapper.settle(tokenId);
        uint256 credited = wrapper.redeemable(tokenId);
        assertGt(credited, 0);

        // redeem() also calls _creditKnownSettled — must not double-credit
        uint256 buyer1BalBefore = token.balanceOf(buyer1);
        vm.prank(buyer1);
        wrapper.redeem(tokenId);

        uint256 received = token.balanceOf(buyer1) - buyer1BalBefore;
        assertEq(received, credited, "redeem should transfer exactly what settle credited, no more");
    }

    function test_exitEarly_thenSettle_noDoubleCredit() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        // exitEarly credits via _creditKnownSettled
        vm.prank(buyer1);
        wrapper.exitEarly(tokenId, 0);
        uint256 afterExit = wrapper.redeemable(tokenId);
        assertGt(afterExit, 0);

        // settle() on an already-settled/credited position — must be idempotent
        wrapper.settle(tokenId);
        assertEq(wrapper.redeemable(tokenId), afterExit, "settle after exitEarly should not change redeemable");
    }

    function test_settleBatch_skipsAlreadyCreditedFromIndividualSettle() public {
        bytes32 swapId1 = _buySwap(buyer1, fixedMarketId, 100_000e6);
        bytes32 swapId2 = _buySwap(buyer1, fixedMarketId, 100_000e6);

        uint256 tokenId1 = _wrapSwap(buyer1, swapId1);
        uint256 tokenId2 = _wrapSwap(buyer1, swapId2);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle token1 individually
        wrapper.settle(tokenId1);
        uint256 credited1 = wrapper.redeemable(tokenId1);

        // Batch settle both — token1 already credited, token2 fresh
        uint256[] memory tokenIds = new uint256[](2);
        tokenIds[0] = tokenId1;
        tokenIds[1] = tokenId2;
        wrapper.settleBatch(tokenIds);

        // token1 unchanged (skipped by _credited flag)
        assertEq(wrapper.redeemable(tokenId1), credited1, "token1 should not be double-credited by batch");
        // token2 credited
        assertGt(wrapper.redeemable(tokenId2), 0, "token2 should be credited by batch");
    }

    function test_exitEarly_thenRedeem_creditsExactAmount() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        vm.prank(buyer1);
        wrapper.exitEarly(tokenId, 0);

        uint256 credited = wrapper.redeemable(tokenId);
        uint256 recorded = swapCore.settlementPayouts(swapId);
        assertEq(credited, recorded, "exitEarly credited amount must match settlementPayouts");

        // Redeem should transfer exactly that amount
        uint256 buyer1BalBefore = token.balanceOf(buyer1);
        vm.prank(buyer1);
        wrapper.redeem(tokenId);

        uint256 received = token.balanceOf(buyer1) - buyer1BalBefore;
        assertEq(received, recorded, "redeem after exitEarly: transferred amount must match settlementPayouts");
    }

    // ============ _creditKnownSettled Safety Tests ============
    // Validates that calling _creditKnownSettled on an unsettled position does NOT
    // lock out the payout. The _credited flag stays false when payout == 0, so a
    // later call after real settlement still credits correctly.

    function test_creditKnownSettled_doesNotLockOutPayoutIfCalledBeforeSettlement() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        // Position is NOT settled yet — settlementPayouts returns 0
        assertEq(swapCore.settlementPayouts(swapId), 0, "no payout before settlement");

        // Simulate a mistaken call to _creditKnownSettled before settlement.
        // OLD behavior: _credited would be set to true here, permanently locking out the payout.
        // NEW behavior: _credited stays false because payout == 0.
        wrapper.exposed_creditKnownSettled(tokenId, swapId);

        // Verify redeemable is still 0 (nothing to credit)
        assertEq(wrapper.redeemable(tokenId), 0, "redeemable should be 0 before settlement");

        // Now actually settle the position
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        uint256 expectedPayout = swapCore.settlementPayouts(swapId);
        assertGt(expectedPayout, 0, "settlement should produce a payout");

        // Call _creditKnownSettled again — this MUST succeed and credit the payout.
        // With the old code (_credited was already true), this would be a no-op and
        // the payout would be permanently locked out.
        wrapper.exposed_creditKnownSettled(tokenId, swapId);

        assertEq(wrapper.redeemable(tokenId), expectedPayout, "payout must not be locked out");
    }

    function test_creditKnownSettled_settledForZeroIsIdempotent() public {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        uint256 payout = swapCore.settlementPayouts(swapId);

        // First call credits (fast path if payout > 0, fallback if payout == 0)
        wrapper.exposed_creditKnownSettled(tokenId, swapId);
        assertEq(wrapper.redeemable(tokenId), payout, "redeemable should match payout");

        // Second call is a no-op — _credited flag prevents re-processing
        wrapper.exposed_creditKnownSettled(tokenId, swapId);
        assertEq(wrapper.redeemable(tokenId), payout, "repeated call should not change redeemable");
    }

    function test_creditKnownSettled_zeroPayout_setsCreditedViaFallback() public {
        // Use floatingMarketId: buyer pays floating rate, so spiking the reference
        // rate makes the buyer's obligation exceed their collateral → liquidation → zero payout.
        _supplyCollateral(lp1, floatingMarketId, 1_000_000e6);
        bytes32 swapId = _buySwap(buyer1, floatingMarketId, 100_000e6);
        uint256 tokenId = _wrapSwap(buyer1, swapId);

        // Advance time to accrue payments, then spike the floating rate
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);
        _setOracleRate(referenceRateOracle, 0.95e18); // 5% → 95%
        swapCore.updateMarketRateIndex(floatingMarketId);

        // Liquidate — buyer's collateral is seized, settlementPayouts = 0
        // Wrapper is the swap owner (custodial), so liquidation settles the position
        // with the wrapper as the user.
        swapCore.liquidateSwap(swapId);

        // Confirm this is a genuine zero-payout settled position
        uint256 payout = swapCore.settlementPayouts(swapId);
        assertEq(payout, 0, "liquidated buyer should have zero payout");
        (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        assertTrue(settled, "position should be settled after liquidation");

        // _creditKnownSettled: payout == 0 triggers the fallback path which checks
        // swapPositions().settled and sets _credited = true
        wrapper.exposed_creditKnownSettled(tokenId, swapId);
        assertEq(wrapper.redeemable(tokenId), 0, "redeemable should be 0 for liquidated buyer");

        // Verify _credited was set by confirming settleBatch skips this position.
        // settleBatch checks _credited before calling _creditKnownSettled, so
        // a properly-set flag means no duplicate PositionSettled events.
        uint256[] memory tokenIds = new uint256[](1);
        tokenIds[0] = tokenId;

        vm.recordLogs();
        wrapper.settleBatch(tokenIds);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool foundSettledEvent = false;
        bytes32 settledSig = keccak256("PositionSettled(uint256,bytes32,uint256)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == settledSig) {
                foundSettledEvent = true;
            }
        }
        assertFalse(foundSettledEvent, "settleBatch must not re-emit for already-credited zero-payout position");
    }

    // ============ Helper Functions ============

    function _substring(string memory str, uint256 startIndex, uint256 length) internal pure returns (string memory) {
        bytes memory strBytes = bytes(str);
        bytes memory result = new bytes(length);
        for (uint256 i = 0; i < length; i++) {
            result[i] = strBytes[startIndex + i];
        }
        return string(result);
    }

    /// @notice Strip the `data:application/json;base64,` prefix and decode the payload back to JSON.
    function _decodeTokenURI(string memory uri) internal pure returns (string memory) {
        uint256 prefixLen = 29; // bytes("data:application/json;base64,").length
        return _decodeBase64(_substring(uri, prefixLen, bytes(uri).length - prefixLen));
    }

    function _decodeBase64(string memory data) internal pure returns (string memory) {
        bytes memory encoded = bytes(data);
        if (encoded.length == 0) return "";

        uint256 padding;
        if (encoded[encoded.length - 1] == "=") padding++;
        if (encoded[encoded.length - 2] == "=") padding++;

        uint256 outLen = (encoded.length / 4) * 3 - padding;
        bytes memory result = new bytes(outLen);

        uint256 j;
        for (uint256 i = 0; i < encoded.length; i += 4) {
            uint256 chunk = (_base64Value(encoded[i]) << 18) |
                (_base64Value(encoded[i + 1]) << 12) |
                (_base64Value(encoded[i + 2]) << 6) |
                _base64Value(encoded[i + 3]);

            if (j < outLen) result[j++] = bytes1(uint8(chunk >> 16));
            if (j < outLen) result[j++] = bytes1(uint8((chunk >> 8) & 0xFF));
            if (j < outLen) result[j++] = bytes1(uint8(chunk & 0xFF));
        }
        return string(result);
    }

    function _base64Value(bytes1 char) internal pure returns (uint256) {
        uint8 c = uint8(char);
        if (c >= 0x41 && c <= 0x5A) return c - 0x41; // A-Z
        if (c >= 0x61 && c <= 0x7A) return c - 0x61 + 26; // a-z
        if (c >= 0x30 && c <= 0x39) return c - 0x30 + 52; // 0-9
        if (c == 0x2B) return 62; // +
        if (c == 0x2F) return 63; // /
        return 0; // '=' padding
    }

    function _contains(string memory haystack, string memory needle) internal pure returns (bool) {
        bytes memory h = bytes(haystack);
        bytes memory n = bytes(needle);
        if (n.length == 0 || n.length > h.length) return false;

        for (uint256 i = 0; i <= h.length - n.length; i++) {
            bool matched = true;
            for (uint256 k = 0; k < n.length; k++) {
                if (h[i + k] != n[k]) {
                    matched = false;
                    break;
                }
            }
            if (matched) return true;
        }
        return false;
    }

    /// @notice The exact `Swap Rate` attribute the wrapper should emit for `rate`.
    function _rateAttribute(int256 rate) internal pure returns (string memory) {
        string memory formatted = rate < 0
            ? string(abi.encodePacked("-", vm.toString(uint256(-rate))))
            : vm.toString(uint256(rate));
        return string(abi.encodePacked('{"trait_type":"Swap Rate","value":"', formatted, '"}'));
    }
}
